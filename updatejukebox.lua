-- Run "updatejukebox" from CraftOS to install or update the root player.
local url = "https://raw.githubusercontent.com/Nick76e/MC-Jukebox/main/jukebox.lua"
local player = "/jukebox.lua"
local backup = player .. ".bak"
local stamp = ("%.0f"):format(os.epoch("utc"))
local stage = "/.jukebox-" .. stamp .. ".new"

local function readAll(handle, reason)
    assert(handle, reason)
    local ok, data = pcall(handle.readAll)
    handle.close()
    assert(ok, data)
    return data or ""
end

local function version(source)
    return source:match("^%-%- MC%-Jukebox v(%d+%.%d+%.%d+[%w%.%-]*)\r?\n")
end

local function existing(path)
    if not fs.exists(path) then return nil end
    assert(not fs.isDir(path), path .. " is a directory. Move it first.")
    local data = readAll(fs.open(path, "rb"))
    assert(version(data), "Unrecognized file at " .. path .. ". Move it first.")
    return data
end

local function download()
    assert(http and http.get, "Enable HTTP and allow raw.githubusercontent.com.")
    print("Checking MC-Jukebox on GitHub...")
    local response, reason, failed = http.get(url .. "?t=" .. stamp, {
        ["Cache-Control"] = "no-cache",
    }, true)
    if not response then
        if failed then failed.close() end
        error("Download failed: " .. tostring(reason), 0)
    end
    local data = readAll(response)
    local release = version(data)
    assert(release and data:match("\n%-%- End MC%-Jukebox%s*$"),
        "Incomplete or unrecognized jukebox.lua download.")
    -- Compile without executing the downloaded program.
    assert(load(data, "@" .. player, "t", {}))
    return data, release
end

local function install(data, previous)
    local file = assert(fs.open(stage, "wb"))
    local written, reason = pcall(file.write, data)
    file.close()
    assert(written, reason)
    assert(readAll(fs.open(stage, "rb")) == data, "Incomplete write. Check disk space.")

    if previous then
        -- Rotate only a recognized MC-Jukebox backup, after verifying the new file.
        if existing(backup) then fs.delete(backup) end
        fs.move(player, backup)
    end
    local moved, message = pcall(fs.move, stage, player)
    if not moved then
        if previous and not pcall(fs.move, backup, player) then
            error("Install failed. Recover the previous player from " .. backup, 0)
        end
        error(message, 0)
    end
end

local data, release = download()
local previous = existing(player)
if previous == data then
    print("MC-Jukebox v" .. release .. " is current.")
    return
end

assert(not fs.exists(stage), "Temporary file already exists. Try again.")
local ok, reason = pcall(install, data, previous)
if not ok then
    if fs.exists(stage) then pcall(fs.delete, stage) end
    error("Update failed: " .. tostring(reason), 0)
end
print("Installed MC-Jukebox v" .. release .. ".")
if previous then print("Previous version saved to " .. backup) end
print("Run /jukebox to start.")
