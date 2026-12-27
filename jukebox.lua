-- MC-Jukebox v1.1.0
-- Standalone player for CC:Tweaked. Press Q to quit or R to resync.
local dfpwm = require("cc.audio.dfpwm")
local ROOT = "https://raw.githubusercontent.com/Nick76e/MC-Jukebox/main/"
local PART, POLL = 768000, 5
local BLOCK_SECONDS = 2
local SKEW, STALL = 0.15, 1.0 -- seconds of speaker skew or a missed controller heartbeat
local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max
local function clamp(n, lo, hi) return max(lo, min(hi, n)) end
local function now() return os.epoch("utc") / 1000 end
local function clock(t)
    t = floor(max(0, t))
    return ("%d:%02d"):format(floor(t / 60), t % 60)
end

local songs, selected, top, view = {}, 1, 1, "list"
local devices, screens = {}, {}
local controller = term.current()
local player = { mode = "idle" }
local loopMode, shuffle = "Off", false
local indexById, order, cursor = {}, {}, 0
local volume, running = 1, true
local connection, catalogURL, lastCatalog = "Loading", nil, nil
local requests, loading, cache = {}, {}, {}
local dirty, notice, noticeUntil = true, nil, 0
local function notify(msg)
    notice, noticeUntil, dirty = msg, now() + 2.5, true
end

-- Keep a permutation of song IDs and a cursor so Prev and Next retrace the
-- same path. Changing the selection in the library never moves this cursor.
local function mixRemaining()
    for i = #order, cursor + 2, -1 do
        local j = math.random(cursor + 1, i)
        order[i], order[j] = order[j], order[i]
    end
end
local function newPass(first, avoid)
    order, cursor = {}, 0
    if not shuffle then return end
    if first and indexById[first] then order[1], cursor = first, 1 end
    for _, song in ipairs(songs) do
        if song.id ~= first then order[#order + 1] = song.id end
    end
    mixRemaining()
    if avoid and #order > 1 and order[1] == avoid then
        local j = math.random(2, #order)
        order[1], order[j] = order[j], order[1]
    end
end
local function refreshPass()
    if not shuffle then return end
    -- Keep both history and upcoming tracks across five-second refreshes.
    -- A deleted current track can finish. Its successor takes its old slot.
    local kept, seen, played = {}, {}, 0
    for i, id in ipairs(order) do
        if indexById[id] then
            kept[#kept + 1], seen[id] = id, true
            if i <= cursor then played = played + 1 end
        end
    end
    local current = player.song and player.song.id
    if current and indexById[current] and not seen[current] then
        played = played + 1
        table.insert(kept, played, current)
        seen[current] = true
    end
    order, cursor = kept, played
    if #kept < #songs then
        for _, song in ipairs(songs) do
            if not seen[song.id] then order[#order + 1] = song.id end
        end
        mixRemaining()
    end
end

-- Never wait for GitHub inside the input or speaker handlers.
local function request(url, job)
    if not http or not http.request then return false end
    local ok, queued = pcall(http.request, {
        url = url, binary = true, timeout = 15,
        headers = { ["Cache-Control"] = "no-cache" },
    })
    if not ok or not queued then return false end
    requests[url] = job
    return true
end

local function refresh()
    if catalogURL then return end
    local url = ROOT .. "catalog.json?t=" .. ("%.0f"):format(os.epoch("utc"))
    if request(url, {list = true}) then
        catalogURL = url
    else
        connection, dirty = "HTTP off", true
    end
end

local rates = { [48000] = true, [24000] = true, [16000] = true, [12000] = true }
-- JSON is Unicode, but a CC terminal draws exactly one glyph per byte.
local function displayText(text)
    return (text:gsub("[\194-\244][\128-\191]+", function(ch)
        local a, b = ch:byte(1, 2)
        if a == 195 or (a == 194 and b >= 160) then
            return string.char((a - 194) * 64 + b)
        end
        if ch == "\226\128\147" or ch == "\226\128\148" then return "-" end
        if ch == "\226\128\153" then return "'" end
        return "?"
    end))
end
local function applyCatalog(body)
    if not body then return false end
    if lastCatalog == body then return true end
    local data = textutils.unserializeJSON(body)
    if type(data) ~= "table" or data.version ~= 1 or type(data.songs) ~= "table" then return false end
    local ids, previous = {}, songs[selected]
    local index = 1
    for i, s in ipairs(data.songs) do
        if type(s) ~= "table" or type(s.id) ~= "string" or #s.id > 64
            or not s.id:match("^[a-z0-9][a-z0-9%-]*$") or ids[s.id]
            or type(s.revision) ~= "string" or not s.revision:match("^%x+$")
            or type(s.title) ~= "string" or type(s.author) ~= "string"
            or not rates[s.sampleRate] or type(s.samples) ~= "number" or s.samples < 1
            or s.samples % 1 ~= 0 or s.parts ~= ceil(s.samples / (8 * PART))
            or s.parts > 9999 then return false end
        ids[s.id] = i
        s.duration = s.samples / s.sampleRate
        s.title, s.author = displayText(s.title), displayText(s.author)
        if previous and s.id == previous.id then index = i end
    end
    -- The currently playing track keeps its original metadata and decoder.
    top, dirty = clamp(top + index - selected, 1, index), true
    songs, lastCatalog, selected = data.songs, body, index
    indexById = ids
    refreshPass()
    return true
end

-- Keep only three compressed parts in RAM, independent of song length.
local function audioKey(song, n)
    return ("%s/%04d.dfpwm?v=%s"):format(song.id, n, song.revision)
end
local function cached(key)
    for i, item in ipairs(cache) do
        if item.key == key then
            table.remove(cache, i)
            table.insert(cache, 1, item)
            return item.body
        end
    end
end
local function fetchPart(song, n)
    local key = audioKey(song, n)
    if loading[key] or cached(key) then return true end
    local job = {key = key, size = min(PART, ceil(song.samples / 8) - (n - 1) * PART)}
    if not request(ROOT .. "Songs/" .. key, job) then return false end
    loading[key] = true
    return true
end

-- delivered is the end of the last block dispatched by ALL speakers to clients.
-- A queued block is not yet part of that clock. This matters on pause and seek.
local function position()
    local p = player
    if not p.song then return 0 end
    if not p.ends then return p.offset end
    return clamp(p.delivered - max(0, p.ends - now()), p.offset, p.song.duration)
end
local function stopDevices()
    for _, d in ipairs(devices) do pcall(d.api.stop) end
end
local function reset(song, at, mode)
    if player.mode == "playing" or mode == "playing" then stopDevices() end
    at = clamp(at, 0, song.duration)
    local byte = floor(at * song.sampleRate / 8)
    if mode == "playing" and at >= song.duration then byte, at = 0, 0 end
    player = {
        song = song, mode = mode, offset = at, byte = byte, delivered = at,
        -- Speaker.stop is applied by Minecraft on its next tick. Leave it time
        -- to clear the old buffer before submitting any replacement audio.
        gate = mode == "playing" and os.startTimer(0.1) or nil,
        failures = 0,
    }
    dirty, notice = true, nil
end
local function fault(reason)
    local at = position()
    reset(player.song, at, "error")
    player.problem = reason
end
local function sync(reason, failed)
    if player.mode ~= "playing" then return end
    local n = failed and player.failures + 1 or 0
    if n > 3 then return fault("Speaker busy") end
    local t, song = position(), player.song
    if t >= song.duration then return end
    reset(song, t, "playing")
    player.failures = n
    notify(reason or "Syncing")
end

local function response(url, handle, success)
    local job = requests[url]
    if not job then return end
    requests[url] = nil
    local body
    if handle then
        if success then
            local ok, result = pcall(handle.readAll)
            if ok then body = result end
        end
        pcall(handle.close)
    end
    if job.list then
        catalogURL = nil
        local ok, valid = pcall(applyCatalog, body)
        connection = ok and valid and "Online" or (body and "Bad list" or "Offline")
        dirty = true
    else
        loading[job.key] = nil
        if body and #body == job.size then
            table.insert(cache, 1, {key = job.key, body = body})
            cache[4] = nil
        elseif player.waiting == job.key then
            fault("Download failed")
        end
    end
end

local function start(i, show, fromOrder)
    local song = songs[i]
    if not song then return end
    if shuffle and not fromOrder then newPass(song.id) end
    selected = i
    reset(song, 0, "playing")
    if show then view = "now" end
end
local function step(delta, automatic)
    local current = player.song and player.song.id
    local index = indexById[current]
    local target
    if automatic and loopMode == "One" and index then
        -- Repeating a track does not consume the rest of the shuffle order.
        reset(songs[index], 0, "playing")
        return
    elseif shuffle and #order > 0 then
        local nextPos = cursor + delta
        if delta < 0 and not index then nextPos = cursor end
        if nextPos < 1 then nextPos = #order end
        if nextPos > #order and (not automatic or loopMode == "All") then
            if automatic then newPass(nil, current) end
            nextPos = 1
        end
        if order[nextPos] then
            cursor = nextPos
            target = indexById[order[cursor]]
        end
    elseif #songs > 0 then
        if not automatic or loopMode == "All" or (index and index < #songs) then
            target = index and ((index - 1 + delta) % #songs + 1) or selected
        end
    end
    if target then
        start(target, false, true)
    elseif automatic then
        reset(player.song, player.song.duration, "ended")
    end
end
local function toggle()
    if shuffle and (not player.song or player.mode == "ended") and #songs > 0 then
        if player.song then newPass(nil, player.song.id) end
        cursor = 1
        return start(indexById[order[1]], true, true)
    end
    if not player.song then return start(selected, true) end
    reset(player.song, position(), player.mode == "playing" and "paused" or "playing")
end

-- Decode only once per group. Integer upsampling keeps compressed exports in
-- tune. A short preroll rebuilds the adaptive predictor after a random seek.
local function decode(p, data, offset, count)
    local factor = 48000 / p.song.sampleRate
    if not p.decoder then
        p.decoder = dfpwm.make_decoder()
        if offset > 0 then
            local warm = p.decoder(data:sub(max(1, offset - 511), offset))
            p.last = warm[#warm]
        end
    end
    local src = p.decoder(data:sub(offset + 1, offset + count))
    local pcm = src
    if factor > 1 then
        local prev, k = p.last or src[1], 0
        pcm = {}
        for i = 1, #src do
            local value = src[i]
            for j = 1, factor do
                k = k + 1
                pcm[k] = floor(prev + (value - prev) * j / factor + 0.5)
            end
            prev = value
        end
        p.last = prev
    end
    -- CC encodes complete groups of eight samples.
    local size = ceil(min(#pcm, (p.song.samples - p.byte * 8) * factor) / 8) * 8
    for i = #pcm, size + 1, -1 do pcm[i] = nil end
    local peaks = {}
    for i = 1, 80 do
        local v = 0
        for j = floor((i - 1) * size / 80) + 1, floor(i * size / 80), 13 do
            v = max(v, math.abs(pcm[j]))
        end
        peaks[i] = v / 128
    end
    return pcm, peaks
end

local function pump()
    local p = player
    if p.mode ~= "playing" or #devices == 0 then return end
    if p.batch then
        if now() > p.batch.deadline then sync("Sync timeout", true) end
        return
    end
    local song = p.song
    if p.byte >= ceil(song.samples / 8) then
        if p.ends and now() >= p.ends then step(1, true) end
        return
    end
    local n, offset = floor(p.byte / PART) + 1, p.byte % PART
    local key = audioKey(song, n)
    local data = cached(key)
    if not data then
        if not p.waiting then p.waiting, dirty = key, true end
        if not fetchPart(song, n) then fault("HTTP failed") end
        return
    end
    if p.gate then return end
    p.waiting = nil
    local count = min(#data - offset, song.sampleRate * BLOCK_SECONDS / 8)
    local pcm, peaks = decode(p, data, offset, count)
    local batch = {pending = {}, deadline = now() + BLOCK_SECONDS + 1, peaks = peaks}
    for _, d in ipairs(devices) do
        local ok, accepted = pcall(d.api.playAudio, pcm, volume)
        if not ok or not accepted then
            -- Roll the entire group back. Never replay a block to only a
            -- subset of speakers, even when the first few took it already.
            return sync("Sync retry", true)
        end
        batch.pending[d.name] = true
    end
    p.byte, p.batch = p.byte + count, batch
    batch.finish = min(song.duration, p.byte * 8 / song.sampleRate)
    if n < song.parts and #data - offset <= song.sampleRate * 4 then
        fetchPart(song, n + 1) -- 32 seconds of headroom
    end
end

local function acknowledged(name)
    local p = player
    local b = p.batch
    if not b or not b.pending[name] then return end
    local t = now()
    b.first = b.first or t
    b.pending[name] = nil
    if next(b.pending) then return end
    if #devices > 1 and t - b.first > SKEW then
        return sync("Auto sync", true)
    end
    local length = b.finish - p.delivered
    p.ends = max(p.ends or t, t) + length
    p.delivered, p.batch, p.failures = b.finish, nil, 0
    p.peaks, dirty = b.peaks, true
end

-- Each screen has its own scale, layout, previous frame and touch targets.
-- Shared selection, view and player keep all of them in step.
local palette = {
    [1] = 0xf2f5f0, [32] = 0xc1fa62, [128] = 0x252b32, [256] = 0xa7b1b9,
    [512] = 0x344337, [2048] = 0x191e23, [16384] = 0xff966f, [32768] = 0x101316,
}
local white, lime, gray, dim, green, slate, orange, black = "0","5","7","8","9","b","e","f"
local function setup(api, name)
    local screen = {api = api, name = name, saved = {}, color = api.isColor()}
    if name then screen.scale = api.getTextScale() end
    if screen.color then
        for id, rgb in pairs(palette) do
            screen.saved[id] = {api.getPaletteColor(id)}
            api.setPaletteColor(id, rgb)
        end
    end
    api.setCursorBlink(false)
    return screen
end
local function resize(s)
    local a = s.api
    local w, h = a.getSize()
    if s.name then
        local scale = a.getTextScale()
        -- Choose the largest half-step with room for a desktop layout, or
        -- use 0.5 and switch to compact controls on small/skinny monitors.
        local target = clamp(floor(min(w / 46, h / 17) * scale * 2 + 0.05) / 2, 0.5, 5)
        if target < scale and w >= 45 and h >= 16 then target = scale end
        if scale ~= target then
            a.setTextScale(target)
            w, h = a.getSize()
        end
    end
    s.w, s.h, s.frame, dirty = w, h, {}, true
end
local function restore(s)
    local a = s.api
    for id, rgb in pairs(s.saved) do a.setPaletteColor(id, rgb[1], rgb[2], rgb[3]) end
    if s.scale then a.setTextScale(s.scale) end
    a.setBackgroundColor(32768)
    a.setTextColor(1)
    a.clear()
    a.setCursorPos(1, 1)
end
local function scan()
    local nextScreens, nextDevices = {term = screens.term}, {}
    local names = peripheral.getNames()
    table.sort(names)
    for _, name in ipairs(names) do
        local kind = peripheral.getType(name)
        if kind == "monitor" then
            if screens[name] then
                nextScreens[name] = screens[name]
            else
                local ok, s = pcall(function()
                    local screen = setup(peripheral.wrap(name), name)
                    resize(screen)
                    return screen
                end)
                if ok then nextScreens[name] = s end
            end
        elseif kind == "speaker" then
            local api = peripheral.wrap(name)
            if api then nextDevices[#nextDevices + 1] = {name = name, api = api} end
        end
    end
    local changed = #devices ~= #nextDevices
    for i, d in ipairs(nextDevices) do
        if not devices[i] or d.name ~= devices[i].name then changed = true end
    end
    screens, devices, dirty = nextScreens, nextDevices, true
    if changed then sync("Speakers changed") end
end

local function fit(text, len)
    text = tostring(text):gsub("[%c]", " ")
    if #text <= len then return text end
    if len < 4 then return text:sub(1, max(0, len)) end
    return text:sub(1, len - 2) .. ".."
end
local function label()
    local p = player
    if p.mode == "error" then return p.problem end
    if #devices == 0 then return "No speaker" end
    if notice and now() < noticeUntil then return notice end
    if p.mode == "playing" then
        if p.waiting or not p.ends then return "Buffering" end
        return "Playing"
    end
    return ({idle = "Ready", ended = "Finished", paused = "Paused", stopped = "Stopped"})[p.mode]
end
local function moveSelection(i, rows)
    selected = clamp(i, 1, max(1, #songs))
    top = clamp(top, max(1, selected - rows + 1), selected)
    top = min(top, max(1, #songs - rows + 1))
    dirty = true
end
local function layout(s)
    local w, h, rows = s.w, s.h, {}
    local wide = w >= 32 and h >= 13
    local song, playing = player.song, player.mode == "playing"
    local hits = {}
    local function put(x, y, text, fg, bg, action, arg)
        if y < 1 or y > h or x < 1 or x > w then return end
        text = text:sub(1, w - x + 1)
        local len = #text
        if len == 0 then return end
        if not s.color then
            local bright = bg == lime or bg == white or bg == orange or bg == dim
            bg = bright and white or (bg == black and black or gray)
            fg = bright and black or white
        end
        local r = rows[y]
        local function splice(str, chunk)
            return str:sub(1, x - 1) .. chunk .. str:sub(x + len)
        end
        r[1], r[2], r[3] = splice(r[1], text), splice(r[2], fg:rep(len)), splice(r[3], bg:rep(len))
        if action then hits[#hits + 1] = {x, y, x + len - 1, action, arg} end
    end
    local function box(x, y, width, str, fg, bg, action, arg)
        if width < 1 then return end
        local t = fit(str, width)
        local pad = floor((width - #t) / 2)
        put(x, y, (" "):rep(pad) .. t .. (" "):rep(width - #t - pad), fg, bg, action, arg)
    end
    local function line(y, text, fg, bg, action, arg)
        box(1, y, w, text, fg, bg, action, arg)
    end
    local function transport(y)
        -- The same two touch targets sit above playback on every display.
        local left = floor((w - 1) / 2)
        if w >= 15 then left = min(left, w - 9) end -- room for "Shuf Off"
        local right = w - left - 1
        local hints = not s.name and w >= 36
        local loopText = (left >= 8 and "Loop " or left >= 6 and "Lp " or "L ") .. loopMode
        local mixText = (right >= 11 and "Shuffle " or right >= 8 and "Shuf " or
            right >= 7 and "Mix " or "H ") .. (shuffle and "On" or "Off")
        if hints then loopText, mixText = "[L] " .. loopText, "[H] " .. mixText end
        box(1, y - 1, left, loopText, loopMode == "Off" and white or black,
            loopMode == "Off" and slate or lime, "loop")
        box(w - right + 1, y - 1, right, mixText, shuffle and black or white,
            shuffle and lime or gray, "shuffle")
        local size = floor(w / 5)
        local pause = playing and (w >= 28 and "Pause" or "II") or
            (player.mode == "error" and w >= 28 and "Retry" or (w >= 28 and "Play" or ">"))
        box(1, y, size, w >= 28 and "Prev" or "<<", white, gray, "prev")
        box(size + 1, y, w - 3 * size, pause, black, lime, "toggle")
        box(w - 2 * size + 1, y, size, w >= 28 and "Next" or ">>", white, gray, "next")
        box(w - size + 1, y, size, w >= 28 and "Stop" or "X", white, slate, "stop")
    end
    for y = 1, h do rows[y] = {(" "):rep(w), white:rep(w), black:rep(w)} end
    if w < 12 or h < 8 then
        line(1, "MC-Jukebox", lime, black)
        line(2, song and song.title or label(), white, gray, "toggle")
        line(3, "Resize", white, black)
    elseif view == "list" or not song then
        local right = w >= 30 and 15 or 5
        box(1, 1, w - right, wide and "|||  MC-JUKEBOX" or "JUKEBOX", black, lime)
        box(w - right + 1, 1, right, song and (wide and "Now playing >" or "Now >")
            or (wide and "Refresh" or "Load"), white, gray, song and "now" or "refresh")
        local info = connection ~= "Online" and connection or
            (#devices == 0 and "No speaker" or tostring(#devices) ..
            (wide and (#devices == 1 and " speaker" or " speakers") or " spk"))
        if wide then
            local titleEnd = floor(w * 0.55)
            line(2, "", dim, slate)
            put(2, 2, #songs == 1 and "1 track" or ("%d tracks"):format(#songs), white, slate)
            put(w - #info, 2, info, connection == "Online" and dim or orange, slate)
            put(4, 3, "TITLE", dim, black)
            put(titleEnd + 1, 3, "AUTHOR", dim, black)
            put(w - 5, 3, "TIME", dim, black)
        else
            line(2, #songs .. "  /  " .. info, dim, black)
        end
        local first = wide and 4 or 3
        local capacity = h - first - 3
        local base = min(top, selected, max(1, #songs - capacity + 1))
        base = max(base, selected - capacity + 1)
        s.capacity, s.base = capacity, base
        if #songs == 0 then
            line(first + floor((capacity - 1) / 2), connection == "Online" and
                (wide and "Add songs with MC-Jukebox Studio" or "No songs yet") or connection,
                white, slate, "refresh")
        end
        for j = 0, capacity - 1 do
            local i, y = base + j, first + j
            local track = songs[i]
            if track then
                local active = song and song.id == track.id
                local bg = i == selected and (s.color and green or white) or (j % 2 == 0 and slate or black)
                local fg = (active or selected == i) and lime or white
                local prefix = active and (playing and ">" or "=") or (i == selected and "+" or " ")
                line(y, "", fg, bg, "song", i)
                put(1, y, prefix, fg, bg)
                if wide then
                    local titleEnd = floor(w * 0.55)
                    put(4, y, fit(track.title, titleEnd - 4), fg, bg)
                    put(titleEnd + 1, y, fit(track.author, w - titleEnd - 8), dim, bg)
                    local duration = fit(clock(track.duration), 7)
                    put(w - #duration, y, duration, dim, bg)
                else
                    put(3, y, fit(track.title, w - 2), fg, bg)
                end
            end
        end
        local side = floor(w * 0.24)
        box(1, h - 2, side, wide and "^ Up" or "^", white, gray, "page", -1)
        local range = ("%d-%d / %d"):format(#songs > 0 and base or 0, min(#songs, base + capacity - 1), #songs)
        box(side + 1, h - 2, w - side * 2, wide and range or (min(selected,#songs).."/"..#songs), dim, black)
        box(w - side + 1, h - 2, side, wide and "Down v" or "v", white, gray, "page", 1)
        if song then
            local text = label() .. "  " .. song.title
            if wide then text = clock(position()) .. "   " .. text end
            line(h - 3, text, lime, slate, "now")
        else
            line(h - 3, wide and "Select a track to play" or "Pick a track", dim, slate)
        end
        transport(h)
    else
        local left = wide and 13 or 6
        box(1, 1, left, wide and "< Library" or "< List", black, lime, "list")
        box(left + 1, 1, w - left, wide and "NOW PLAYING" or "Track", white, gray)
        local state = label()
        if wide then
            state = ("%s  /  %d %s  /  %g kHz"):format(state, #devices,
                #devices == 1 and "speaker" or "speakers", song.sampleRate/1000)
        end
        line(2, state, (player.problem or #devices == 0) and orange or dim, black)
        local titleY = h >= 15 and 4 or 3
        line(titleY, song.title, white, slate)
        line(titleY + 1, song.author, lime, slate)
        local barY, pos = h - 4, position()
        local height = barY - titleY - 2
        if height > 0 then
            local peaks = player.peaks or {}
            local head = floor((pos % BLOCK_SECONDS) / BLOCK_SECONDS * w)
            for y = 1, height do
                local bg = {}
                local v = math.abs(2 * y - height - 1) / height
                for x = 1, w do
                    local peak = peaks[floor((x - 1) * 80 / w) + 1] or 0
                    bg[x] = v <= peak and (x <= head and lime or green) or black
                end
                if s.color then rows[titleY + 1 + y][3] = table.concat(bg) end
            end
        end
        local fill = floor(pos / song.duration * w)
        line(barY, "", white, gray, "seek")
        if fill > 0 then put(1, barY, (" "):rep(fill), black, lime) end
        line(barY + 1, clock(pos) .. " / " .. clock(song.duration), dim, black)
        local btn = max(2, floor(w / 6))
        local syncW = max(4, floor(w / 4))
        box(1, h - 2, btn, "-", white, gray, "volume", -1)
        local vol = ("%d%%"):format(floor(volume * 100 + 0.5))
        box(btn + 1, h - 2, w - 2*btn - syncW, wide and "Vol "..vol or vol, white, slate)
        box(w - btn - syncW + 1, h - 2, btn, "+", white, gray, "volume", 1)
        box(w - syncW + 1, h - 2, syncW, "Sync", lime, green, "sync")
        if not s.name and w >= 42 and titleY > 3 then
            line(3, "Backspace: list   R: sync   Q: quit", dim, black)
        end
        transport(h)
    end
    s.hits = hits
    for y, row in ipairs(rows) do
        local old = s.frame[y]
        if not old or old[1] ~= row[1] or old[2] ~= row[2] or old[3] ~= row[3] then
            s.api.setCursorPos(1, y)
            s.api.blit(row[1], row[2], row[3])
        end
    end
    s.frame = rows
end

local function action(s, what, arg, x)
    local song = player.song
    if what == "song" then start(arg, true)
    elseif what == "toggle" then toggle()
    elseif what == "loop" then
        loopMode = ({Off = "One", One = "All", All = "Off"})[loopMode]
    elseif what == "shuffle" then
        shuffle = not shuffle
        newPass(song and song.id)
    elseif what == "stop" and song then reset(song, 0, "stopped")
    elseif what == "next" then step(1)
    elseif what == "prev" then step(-1)
    elseif what == "now" and song then view = "now"
    elseif what == "list" then view = "list"
    elseif what == "refresh" then refresh()
    elseif what == "sync" then
        if player.mode == "playing" then sync() else notify("Sync on play") end
    elseif what == "volume" then
        volume = clamp(floor(volume * 10 + 0.5) + arg, 1, 30) / 10
        sync("Volume "..floor(volume * 100 + 0.5).."%")
    elseif what == "seek" and song then
        reset(song, (x - 1) / s.w * song.duration, player.mode == "playing" and "playing" or "paused")
    elseif what == "page" then
        local count = s.capacity or 1
        local first = clamp((s.base or 1) + arg * count, 1, max(1, #songs - count + 1))
        top, selected = first, first
    end
    dirty = true
end
local function click(s, x, y)
    if not s then return end
    for _, hit in ipairs(s.hits or {}) do
        if x >= hit[1] and x <= hit[3] and y == hit[2] then
            return action(s, hit[4], hit[5], x)
        end
    end
end
local function keyboard(k)
    local s = screens.term
    if k == keys.q then running = false
    elseif k == keys.space then toggle()
    elseif k == keys.enter then
        if view == "list" then start(selected, true) else toggle() end
    elseif k == keys.backspace then action(s, "list")
    elseif k == keys.n then action(s, "now")
    elseif k == keys.l then action(s, "loop")
    elseif k == keys.h then action(s, "shuffle")
    elseif k == keys.r then action(s, "sync")
    elseif k == keys.s then action(s, "stop")
    elseif k == keys.left then step(-1)
    elseif k == keys.right then step(1)
    elseif k == keys.minus or k == keys.equals then action(s, "volume", k == keys.minus and -1 or 1)
    elseif view == "list" then
        if k == keys.up or k == keys.down then
            moveSelection(selected + (k == keys.up and -1 or 1), s.capacity or 1)
        elseif k == keys.pageUp or k == keys.pageDown then
            action(s, "page", k == keys.pageUp and -1 or 1)
        end
    end
end
local function draw()
    if not dirty then return end
    dirty = false
    layout(screens.term)
    for name, s in pairs(screens) do
        if name ~= "term" then pcall(layout, s) end
    end
end
local function main()
    screens.term = setup(controller)
    resize(screens.term)
    scan()
    refresh()
    local tick, poll = os.startTimer(0.25), os.startTimer(POLL)
    local last, cooldown = now(), 0
    while running do
        pump()
        draw()
        local e, a, b, c = os.pullEventRaw()
        local t = now()
        -- Events may all arrive in a burst after a server stall. In that case
        -- their arrival skew alone cannot tell us whether clients stayed in sync.
        if t - last > STALL and t > cooldown and #devices > 1
            and player.mode == "playing" and (player.batch or (player.ends and t < player.ends)) then
            sync("Auto sync")
            cooldown = t + 5
        end
        last = t
        if e == "terminate" then break
        elseif e == "http_success" then response(a, b, true)
        elseif e == "http_failure" then response(a, c, false)
        elseif e == "speaker_audio_empty" then acknowledged(a)
        elseif e == "timer" then
            if a == poll then
                poll = os.startTimer(POLL)
                refresh()
            elseif a == tick then
                tick = os.startTimer(0.25)
                if player.mode == "playing" or notice then dirty = true end
                if t >= noticeUntil then notice = nil end
            elseif a == player.gate then player.gate = nil end
        elseif e == "monitor_touch" then click(screens[a], b, c)
        elseif e == "mouse_click" and a == 1 then click(screens.term, b, c)
        elseif e == "mouse_scroll" and view == "list" then
            local count = screens.term.capacity or 1
            top = clamp((screens.term.base or 1) + a, 1, max(1, #songs - count + 1))
            selected, dirty = clamp(selected, top, top + count - 1), true
        elseif e == "key" and not (b and (a == keys.l or a == keys.h)) then keyboard(a)
        elseif e == "peripheral" or e == "peripheral_detach" then scan()
        elseif e == "term_resize" then resize(screens.term)
        elseif e == "monitor_resize" and screens[a] then pcall(resize, screens[a]) end
    end
end
local ok, reason = pcall(main)
if player.mode == "playing" then stopDevices() end
for _, screen in pairs(screens) do pcall(restore, screen) end
if not ok then error(reason, 0) end
-- End MC-Jukebox
