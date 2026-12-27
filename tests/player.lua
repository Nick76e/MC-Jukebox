-- From the repository root: lua tests/player.lua [path/to/cc/audio/dfpwm.lua]
-- Also works with texlua. Default decoder models eight PCM samples per byte.
local decoder = {make_decoder = function()
    return function(bytes)
        local out = {}
        for i = 1, #bytes * 8 do out[i] = (i % 256) - 128 end
        return out
    end
end}
if arg[1] then
    package.loaded["cc.expect"] = {expect = function(_, value, kind)
        assert(type(value) == kind)
    end}
    -- The reference decoder only masks and shifts by one bit.
    bit32 = bit32 or {
        band = function(x, mask) assert(mask == 1) return x % 2 end,
        arshift = function(x, n) return math.floor(x / 2^n) end,
    }
    decoder = dofile(arg[1])
end
package.loaded["cc.audio.dfpwm"] = decoder

local ms, timers, serial, problem = 0, {}, 0
-- Some peripheral calls use pcall. Keep failed checks visible to the driver.
local function check(ok, message)
    if not ok then problem = problem or message end
end
local function timer(seconds)
    serial = serial + 1
    timers[serial] = ms + math.ceil(seconds * 20) * 50
    return serial
end
local function noop() end
local function screen(w, h)
    local x, y, scale = 1, 1, 1
    local s = {
        kind = "monitor", rows = {}, getSize = function() return w, h end,
        isColor = function() return true end, setCursorBlink = noop,
        setTextColor = noop, setBackgroundColor = noop, setPaletteColor = noop,
        getPaletteColor = function() return 0, 0, 0 end,
        getTextScale = function() return scale end, setTextScale = function(n) scale = n end,
    }
    function s.clear() for i = 1, h do s.rows[i] = (" "):rep(w) end end
    function s.setCursorPos(a, b)
        check(a >= 1 and b >= 1 and a <= w and b <= h, "cursor outside screen")
        x, y = a, b
    end
    function s.blit(text, fg, bg)
        check(#text == #fg and #text == #bg and not (fg .. bg):find("[^0-9a-f]"), "invalid blit")
        check(x + #text - 1 <= w, "write outside screen")
        local row = s.rows[y]
        s.rows[y] = row:sub(1, x - 1) .. text .. row:sub(x + #text)
        x = x + #text
    end
    function s.has(text) return table.concat(s.rows, "\n"):find(text, 1, true) ~= nil end
    s.clear()
    return s
end
local function speaker()
    local s = {kind = "speaker", plays = 0, stops = 0}
    function s.playAudio(pcm, vol)
        if s.busy then s.busy = false return false end
        check(not s.buffer and #pcm > 0 and #pcm <= 128 * 1024 and #pcm % 8 == 0, "speaker overflow")
        check(vol >= 0 and vol <= 3, "invalid volume")
        for _, v in ipairs(pcm) do check(v >= -128 and v <= 127 and v%1 == 0, "bad PCM") end
        s.plays, s.buffer, s.at = s.plays + 1, pcm, ms
        return true
    end
    function s.stop() s.buffer, s.stops = nil, s.stops + 1 end
    return s
end

local host, small, large = screen(51, 19), screen(15, 10), screen(82, 40)
local a, b = speaker(), speaker()
local attached = {left = a, speaker_2 = b, top = small, monitor_1 = large}
local keys = setmetatable({}, {__index = function(_, name) return name end})
local urls, polls, downloads = {}, {}, {}
local function request(opts)
    local url = opts.url
    check(opts.binary and url:find("^https://raw%.githubusercontent%.com/Nick76e/MC%-Jukebox/main/"), "invalid URL")
    if url:find("/catalog%.json%?") then
        polls[#polls+1] = ms
        urls.list = url
    else
        downloads[#downloads+1] = url
        urls.audio = url
    end
    return true
end
local function catalog(body)
    if body == "invalid" then return nil end
    local list = {}
    for i, name in ipairs({"Amber", "Blue", "Cherry", "Dawn", "Echo", "Fives", "Glow", "Haze", "Ivy"}) do
        local rate = ({24000, 48000, 16000, 12000})[i] or 48000
        list[i] = {title = name, author = "Alex", id = name:lower(),
            samples = rate * 24, sampleRate = rate, parts = 1, revision = body}
    end
    list[2].samples, list[2].parts = 48000 * 129, 2
    return {version = 1, songs = list}
end
local env = setmetatable({
    term = setmetatable({current = function() return host end}, {__index = host}),
    keys = keys, http = {request = request}, textutils = {unserializeJSON = catalog},
    peripheral = {
        getNames = function()
            local names = {}
            for name in pairs(attached) do names[#names+1] = name end
            table.sort(names)
            return names
        end,
        wrap = function(n) return attached[n] end,
        getType = function(n) return attached[n].kind end,
    },
    os = {
        epoch = function() return 1700000000000 + ms end, startTimer = timer,
        cancelTimer = function(id) timers[id] = nil end, pullEventRaw = coroutine.yield,
    },
    printError = error,
}, {__index = _G})
local app = coroutine.create(assert(loadfile("jukebox.lua", "t", env)))
local function send(kind, ...)
    local ok, filter = coroutine.resume(app, kind, ...)
    if not ok then error(debug.traceback(app, tostring(filter))) end
    assert(not problem, problem)
    assert(not filter, "blocking on " .. tostring(filter))
    assert(coroutine.status(app) == "suspended" or select(1, ...) == keys.q, "unexpected exit")
end
local function advance(delta)
    local target = ms + delta
    while true do
        local id, due
        for k, t in pairs(timers) do
            if t <= target and (not due or t < due) then id, due = k, t end
        end
        if not id then break end
        ms, timers[id] = math.max(ms, due), nil
        send("timer", id)
    end
    ms = target
end
local function reply(kind, data)
    local url, closed = assert(urls[kind], "no pending " .. kind), false
    urls[kind] = nil
    local handle = {readAll = function() return data end, close = function() closed = true end}
    if data then send("http_success", url, handle) else send("http_failure", url, "offline", handle) end
    assert(closed, "response handle leaked")
end
local function empty(name)
    local device = attached[name]
    assert(device.buffer, "no queued audio on " .. name)
    device.buffer = nil
    send("speaker_audio_empty", name)
end
local function together()
    assert(a.buffer and a.buffer == b.buffer and a.at == b.at, "speakers out of sync")
    assert(#a.buffer == 96000, "unexpected block size after upsampling")
end
local function listed(expected)
    for _, s in ipairs({host, small, large}) do
        assert(s.has("Amber") and s.has("Blue") == expected, "wrong view:\n" .. table.concat(s.rows, "\n"))
    end
end

send()
assert(small.getTextScale() == 0.5 and large.getTextScale() > 1, "scales not independent")
reply("list", "1111111111111111")
listed(true)
send("monitor_touch", "top", 14, 8)
assert(small.has("Fives") and not small.has("Amber"), "narrow monitor did not scroll")
send("monitor_touch", "top", 1, 8)
send("key", keys.enter)
assert(urls.audio:find("/Songs/amber/0001.dfpwm?v=1111111111111111", 1, true))
listed(false)
-- Navigation remains live even while the download is pending.
send("monitor_touch", "top", 2, 1)
listed(true)
send("key", keys.n)
attached.monitor_1 = nil
send("peripheral_detach", "monitor_1")
large = screen(82, 40)
attached.monitor_1 = large
send("peripheral", "monitor_1")
send("monitor_resize", "monitor_1")
listed(false)
advance(150)
assert(a.plays == 0)
local data = ("\x56\x8e"):rep(36000)
reply("audio", data)
together()
advance(50)
empty("left")
send("key", keys.backspace)
listed(true)
assert(a.plays == 1 and b.plays == 1, "advanced before the whole group was ready")
empty("speaker_2")
together()
assert(a.plays == 2)
-- A late confirmation beyond the skew threshold must reset both speakers.
advance(1500)
empty("left")
advance(250)
local stops = a.stops
empty("speaker_2")
assert(a.stops > stops and not a.buffer and not b.buffer)
advance(150)
together()

-- A server stall can hide skew by delivering both events at once. Jump
-- over the heartbeat while the first acknowledged block is still audible.
empty("left")
empty("speaker_2")
stops = a.stops
ms = ms + 1200
advance(0)
assert(a.stops > stops and not a.buffer and not b.buffer and host.has("Auto sync"))
advance(150)
together()

send("key", keys.space)
local plays = a.plays
advance(5000 - ms)
assert(a.plays == plays and not a.buffer and not b.buffer, "pause kept streaming")
reply("list", nil) -- HTTP failure preserves the last good catalog
listed(true)
send("key", keys.space)
advance(150)
together()
empty("left")
attached.speaker_2 = nil
send("peripheral_detach", "speaker_2")
advance(150)
assert(a.buffer, "remaining speaker stuck after detach")
attached.speaker_2 = speaker()
b = attached.speaker_2
send("peripheral", "speaker_2")
advance(150)
together()
-- A rejected submission rolls back the speaker which accepted first.
empty("left")
b.busy = true
empty("speaker_2")
assert(not a.buffer and not b.buffer)
advance(150)
together()
empty("left")
advance(3500) -- second speaker never sends its acknowledgment
together()
stops = a.stops
send("key", keys.r)
advance(150)
assert(a.stops > stops)
together()

send("key", keys.backspace)
send("monitor_touch", "top", 5, 3)
listed(false)
advance(150)
together()
assert(#downloads == 1, "replay missed the compressed cache")
send("key", keys.space)
send("monitor_touch", "monitor_1", 2, 1)
listed(true)
advance(10000 - ms)
reply("list", "invalid")
listed(true)
advance(5000)
reply("list", "2222222222222222")
assert(table.concat(polls, ",") == "0,5000,10000,15000", "incorrect refresh cadence")
send("mouse_click", 1, 5, 4)
listed(false)
assert(#downloads == 2 and urls.audio:find("v=2222222222222222"), "stale audio after revision")
reply("audio", data)
advance(150)
together()
-- Seek close to the 128-second part boundary. Prefetch the next part and
-- verify that its final second is played before advancing to the next song.
send("key", keys.right)
assert(urls.audio:find("/blue/0001.dfpwm", 1, true))
reply("audio", ("p"):rep(768000))
advance(150)
send("mouse_click", 1, 51, 15)
advance(150)
assert(a.buffer == b.buffer and #a.buffer < 96000)
assert(urls.audio:find("/blue/0002.dfpwm", 1, true))
reply("audio", ("q"):rep(6000))
empty("left")
empty("speaker_2")
assert(a.buffer == b.buffer and #a.buffer == 48000)
advance(1500)
empty("left")
empty("speaker_2")
assert(not urls.audio)
advance(1350)
assert(urls.audio:find("/cherry/0001.dfpwm", 1, true))
reply("audio", "truncated")
assert(host.has("Download failed"))
send("key", keys.space)
reply("audio", ("c"):rep(48000)) -- 16 kHz
advance(150)
together()
send("key", keys.right)
reply("audio", ("d"):rep(36000)) -- 12 kHz
advance(150)
together()
-- The server can also freeze longer than the audible block. It should
-- immediately abandon stale events after that gap, even before a timeout.
empty("left")
empty("speaker_2")
stops = a.stops
ms = ms + 2600
empty("left")
assert(a.stops > stops and not a.buffer and not b.buffer)
send("speaker_audio_empty", "speaker_2")
advance(150)
together()
attached.top = nil
send("peripheral_detach", "top")
small = screen(15, 10)
attached.top = small
send("peripheral", "top")
assert(small.has("Dawn"), "new screen did not mirror playback")
send("monitor_resize", "top")
send("monitor_touch", "top", 14, 8)
assert(host.has("Syncing") and not a.buffer and not b.buffer)
advance(150)
together()
send("key", keys.q)
assert(coroutine.status(app) == "dead" and not a.buffer and not b.buffer)
assert(small.getTextScale() == 1 and large.getTextScale() == 1, "monitor scales not restored")

-- Start a fresh player with four 100 ms tracks to exercise complete passes.
ms, timers, urls = 0, {}, {}
local titles = {"Amber", "Blue", "Cherry", "Dawn"}
local draws = 0
env.math = setmetatable({random = function(...)
    draws = draws + 1
    return math.random(...)
end}, {__index = math})
env.textutils.unserializeJSON = function(body)
    local tracks = {}
    for i, title in ipairs(titles) do
        tracks[i] = {id = title:lower(), title = title, author = "Alex", revision = body,
            sampleRate = 48000, samples = 4800, parts = 1}
    end
    return {version = 1, songs = tracks}
end
local function modes(loop, shuffle)
    for _, s in ipairs({host, large}) do
        assert(s.has("Loop " .. loop) and s.has("Shuffle " .. shuffle),
            "mode state not mirrored:\n" .. table.concat(s.rows, "\n"))
    end
    assert(small.rows[9]:match(loop .. ".-" .. shuffle), "wrong compact mode row: " .. small.rows[9])
end
local function currentTrack()
    advance(150)
    if urls.audio then reply("audio", ("x"):rep(600)) end
    assert(a.buffer and a.buffer == b.buffer and a.at == b.at and #a.buffer == 4800,
        "expected one synchronized short track")
    for _, title in ipairs(titles) do
        if host.has(title) and small.has(title) and large.has(title) then return title end
    end
    error("missing track on a display")
end
local function finishTrack()
    empty("left")
    empty("speaker_2")
    advance(500)
end

app = coroutine.create(assert(loadfile("jukebox.lua", "t", env)))
send()
reply("list", "3333333333333333")
modes("Off", "Off")
send("monitor_touch", "top", 2, 9)
modes("One", "Off")
send("mouse_click", 1, 42, 18)
modes("One", "On")
send("monitor_touch", "top", 14, 9)
send("monitor_touch", "top", 2, 9)
modes("All", "Off")
send("mouse_click", 1, 5, 7)
assert(currentTrack() == "Dawn")
finishTrack()
assert(currentTrack() == "Amber", "Loop All did not wrap the library")
local block, stopsA, stopsB = a.buffer, a.stops, b.stops
send("monitor_touch", "top", 14, 9)
send("mouse_click", 1, 5, 18)
modes("Off", "On")
send("key", keys.backspace)
send("key", keys.l)
modes("One", "On")
send("key", keys.n)
modes("One", "On")
assert(a.buffer == block and b.buffer == block and a.stops == stopsA and b.stops == stopsB,
    "changing modes interrupted playback")
finishTrack()
assert(currentTrack() == "Amber", "Loop One must override automatic shuffle")
send("key", keys.right)
local second = currentTrack()
assert(second ~= "Amber", "Loop One blocked a manual skip")
send("key", keys.left)
assert(currentTrack() == "Amber", "Prev ignored shuffle history")
send("key", keys.right)
assert(currentTrack() == second, "Next discarded shuffle history")
send("key", keys.l)
send("key", keys.l)
modes("Off", "On")
local seen = {Amber = true, [second] = true}
for i = 3, #titles do
    finishTrack()
    local title = currentTrack()
    assert(not seen[title], "shuffle repeated " .. title)
    seen[title] = true
end
finishTrack()
assert(draws > 0, "shuffle never randomized the order")
assert(host.has("Finished") and not a.buffer and not b.buffer and not urls.audio,
    "shuffle failed to stop after one pass")

send("key", keys.backspace)
send("key", keys.l)
send("key", keys.l)
send("mouse_click", 1, 5, 7)
assert(currentTrack() == "Dawn", "shuffle ignored a manual choice")
modes("All", "On")
local last
for pass = 1, 2 do
    seen = {}
    for i = 1, #titles do
        local title = currentTrack()
        assert(title ~= last and not seen[title], "repeat in or between shuffled passes")
        last, seen[title] = title, true
        finishTrack()
    end
end
send("key", keys.h)
modes("All", "Off")
send("key", keys.q)

-- A refresh must not restart the shuffle pass or replay its earlier songs.
-- Remove the current song and add another one while the speakers are active.
ms, timers, urls = 0, {}, {}
app = coroutine.create(assert(loadfile("jukebox.lua", "t", env)))
send()
send("key", keys.h)
reply("list", "4444444444444444")
advance(4000) -- begin playback just before the next catalog poll
send("key", keys.space)
local first = currentTrack()
finishTrack()
local removed = currentTrack()
assert(first ~= removed)
block = a.buffer
advance(5000 - ms)
for i, name in ipairs(titles) do
    if name == removed then table.remove(titles, i) break end
end
table.insert(titles, 1, "Added")
reply("list", "5555555555555555")
assert(a.buffer == block and b.buffer == block, "catalog edit interrupted playback")
seen = {[first] = true}
for i = 2, #titles do
    finishTrack()
    local name = currentTrack()
    assert(not seen[name] and name ~= removed, "stale entry after refresh")
    seen[name] = true
end
assert(seen.Added, "new song never entered shuffle order")
finishTrack()
assert(host.has("Finished"))

-- The bundled one-song library should loop even when shuffle is enabled.
titles = {"Solo"}
advance(10000 - ms)
reply("list", "6666666666666666")
send("key", keys.l)
send("key", keys.l)
send("key", keys.space)
assert(currentTrack() == "Solo")
finishTrack()
assert(currentTrack() == "Solo")
send("key", keys.l)
send("key", keys.l, true) -- ignore keyboard auto-repeat
modes("Off", "On")
finishTrack()
assert(host.has("Finished"))
send("key", keys.q)
print("Player tests passed.")
