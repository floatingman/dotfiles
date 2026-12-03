-- auto_delete.lua
-- Remove the played file when playback ends, if AT LEAST `percent` of it was
-- actually watched (accumulated playback time; seeks excluded), and only while
-- the feature is enabled. Moves to OS trash by default (trash=yes) or deletes
-- permanently (trash=no). Toggle at runtime with Alt+x (OSD feedback).
-- Config: ~/.config/mpv/script-opts/auto_delete.conf

local mp    = require 'mp'
local msg   = require 'mp.msg'
local opt   = require 'mp.options'
local utils = require 'mp.utils'

local opts = { enabled = false, percent = 75, trash = true }
opt.read_options(opts, "auto_delete")

local watched  = 0.0  -- seconds actually played (seeks excluded)
local last_pos = nil  -- last observed time-pos
local cur_path = nil  -- path of the file currently loaded
local duration = nil  -- seconds, cached at file-loaded

local function on_start_file()
    watched  = 0.0
    last_pos = nil
    duration = nil
    local p = mp.get_property("path")
    if p == nil or p:match("^[%a][%w+.-]*://") then
        cur_path = nil
    else
        local wd = mp.get_property("working-directory") or utils.getcwd()
        cur_path = wd and utils.join_path(wd, p) or p
    end
end

local function on_file_loaded()
    duration = mp.get_property_number("duration")
end

mp.register_event("start-file", on_start_file)
mp.register_event("file-loaded", on_file_loaded)

-- time-pos advances < 1s per observer callback during normal playback, even at
-- high --speed (deltas are media-time, not wall-time). A larger jump either
-- direction is a seek and counts as nothing watched. Paused time never fires
-- the observer, so it accumulates nothing.
mp.observe_property("time-pos", "number", function(_, pos)
    if pos == nil then return end
    if last_pos ~= nil then
        local delta = pos - last_pos
        if delta > 0 and delta <= 1.0 then
            watched = watched + delta
        end
    end
    last_pos = pos
end)

local function toggle()
    opts.enabled = not opts.enabled
    mp.osd_message("auto-delete: " .. (opts.enabled and "ON" or "OFF"))
    msg.info("toggled: enabled=" .. tostring(opts.enabled))
end

mp.add_key_binding("alt+x", "toggle-auto-delete", toggle)

local function detect_platform()
    local p = mp.get_property("platform")
    if p and p ~= "" then return p end
    if package.config:sub(1, 1) == "\\" then return "windows" end
    if utils.file_info("/System/Library/CoreServices/SystemVersion.plist") then
        return "darwin"
    end
    return "linux"
end

local function run_cmd(args, stdin_data)
    local res = mp.command_native({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        stdin_data = stdin_data,
        args = args,
    })
    if res and res.error_string == "" and res.status == 0 then
        return true, nil, nil
    end
    local err_kind = res and res.error_string or "failed"
    local err = (res and ((res.stderr and res.stderr ~= "" and res.stderr)
        or (res.error_string and res.error_string ~= "" and res.error_string)
        or ("exit status " .. tostring(res.status)))) or "subprocess failed"
    return false, err:gsub("%s+$", ""), err_kind
end

local function move_to_trash(path)
    local platform = detect_platform()
    if platform == "windows" then
        local ps = "$ErrorActionPreference='Stop';"
            .. "$r=New-Object System.IO.StreamReader([Console]::OpenStandardInput(),[System.Text.Encoding]::UTF8);"
            .. "$p=[System.IO.Path]::GetFullPath($r.ReadToEnd());"
            .. "$r.Dispose();"
            .. "Add-Type -AssemblyName Microsoft.VisualBasic;"
            .. "[Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($p,'OnlyErrorDialogs','SendToRecycleBin')"
        local ok, err = run_cmd({
            "powershell", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", ps,
        }, path)
        return ok, err
    elseif platform == "darwin" then
        if utils.file_info("/usr/bin/trash") then
            local ok, err = run_cmd({ "/usr/bin/trash", path })
            return ok, err
        end
        local ok, err = run_cmd({
            "osascript",
            "-e", "on run argv",
            "-e", 'tell application "Finder" to delete (POSIX file (item 1 of argv) as alias)',
            "-e", "end run",
            "--", path,
        })
        return ok, err
    else
        local ok, err, kind = run_cmd({ "gio", "trash", "--", path })
        if ok or kind ~= "init" then
            return ok, err
        end
        local ok2, err2, kind2 = run_cmd({ "trash-put", "--", path })
        if ok2 or kind2 ~= "init" then
            return ok2, err2
        end
        return false, "neither 'gio' nor 'trash-put' found on PATH"
    end
end

mp.register_event("end-file", function(ev)
    if not opts.enabled then return end
    if ev.reason ~= "eof" and ev.reason ~= "stop" and ev.reason ~= "quit" then
        return  -- never delete on load errors or playlist redirects
    end
    if cur_path == nil then
        return  -- URLs/streams are not local files
    end
    if duration == nil or duration <= 0 then return end
    local pct = math.min(100, watched / duration * 100)
    msg.info(string.format("end-file (%s): watched %.1f%% of %s", ev.reason, pct, cur_path))
    if pct >= opts.percent then
        local ok, err
        local action = opts.trash and "trash" or "delete"
        local past   = opts.trash and "trashed" or "deleted"
        if opts.trash then
            ok, err = move_to_trash(cur_path)
        else
            ok, err = os.remove(cur_path)
        end
        if ok then
            msg.info(past .. ": " .. cur_path)
            mp.osd_message("auto-delete: " .. past .. " " .. (cur_path:match("([^/\\]+)$") or cur_path))
        else
            msg.error(action .. " failed for " .. cur_path .. ": " .. tostring(err))
            mp.osd_message("auto-delete: " .. action .. " failed", 3)
        end
    end
end)
