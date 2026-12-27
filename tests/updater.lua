-- From repository root: lua tests/updater.lua (Lua 5.2+).
local player = "/jukebox.lua"
local backup = player .. ".bak"
local stage = "/.jukebox-1234567890123.new"
local function source(version)
    return "-- MC-Jukebox v" .. version .. "\nerror('must never execute')\n-- End MC-Jukebox\n"
end
local old, new = source("1.0.0"), source("1.1.0")
local function run(files, body, fault)
    local writes, opened, closed, messages = 0, 0, 0, {}
    local function handle(data)
        opened = opened + 1
        return {
            readAll = function()
                if fault == "read" then error("read failed") end
                return data
            end,
            close = function() closed = closed + 1 end,
        }
    end
    local fs = {
        exists = function(path) return files[path] ~= nil end,
        isDir = function(path) return files[path] == true end,
        open = function(path, mode)
            if mode == "rb" then return handle(assert(files[path])) end
            assert(mode == "wb" and path == stage and not files[path])
            if fault == "open" then return nil, "open failed" end
            writes = writes + 1
            files[path] = ""
            local h = handle()
            h.write = function(data)
                if fault == "write" then error("disk full") end
                files[path] = fault == "short" and data:sub(1, 8) or data
            end
            return h
        end,
        delete = function(path)
            assert(path == backup or path == stage)
            files[path] = nil
        end,
        move = function(from, to)
            if from == fault or (fault == "rollback" and to == player) then
                error("move failed")
            end
            assert(not files[to])
            files[to], files[from] = assert(files[from]), nil
        end,
    }
    local http = {
        get = function(url, headers, binary)
            assert(url == "https://raw.githubusercontent.com/Nick76e/MC-Jukebox/main/jukebox.lua?t=1234567890123")
            assert(headers["Cache-Control"] == "no-cache" and binary)
            if fault == "http" then return nil, "404", handle("") end
            return handle(body)
        end,
    }
    if fault == "disabled" then http = false end
    local env = setmetatable({
        http = http, fs = fs, os = { epoch = function() return 1234567890123 end },
        print = function(s) messages[#messages + 1] = s end,
    }, { __index = _G })
    local ok, err = pcall(assert(loadfile("updatejukebox.lua", "t", env)))
    assert(opened == closed, "leaked handle")
    assert(not files[stage], "left a staging file")
    return ok, err or table.concat(messages, "\n"), writes
end

local files = {}
assert(run(files, old))
assert(files[player] == old and not files[backup])
local ok, text, writes = run(files, old)
assert(ok and text:find("current") and writes == 0)
assert(run(files, new))
assert(files[player] == new and files[backup] == old)
local patch = new:gsub("must never execute", "fixed")
assert(run(files, patch))
assert(files[player] == patch and files[backup] == new)
for _, problem in ipairs({"disabled", "http", "read", "open", "write", "short", player, stage}) do
    files = {[player] = old}
    assert(not run(files, new, problem), problem)
    assert(files[player] == old and not files[backup], problem)
end
for _, data in ipairs({"", "<html>error</html>", "-- MC-Jukebox v1.1.0\nreturn", (new:gsub("error", "if !", 1))}) do
    assert(not run(files, data))
    assert(files[player] == old)
end
for _, path in ipairs({player, backup}) do
    for _, item in ipairs({"unrelated", true}) do
        files = {[player] = old, [path] = item}
        assert(not run(files, new))
        assert(files[path] == item)
        if path == backup then assert(files[player] == old) end
    end
end
files = {[player] = old}
ok, text = run(files, new, "rollback")
assert(not ok and text:find(backup, 1, true) and files[backup] == old)

-- Make sure the release script in this checkout passes the actual update checks.
local actual = io.open("jukebox.lua", "rb")
if actual then
    local data = actual:read("*a")
    actual:close()
    files = {}
    assert(run(files, data))
    assert(files[player] == data)
end
print("Updater tests passed.")
