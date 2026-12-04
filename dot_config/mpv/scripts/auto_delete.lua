-- auto_delete.lua
-- Remove the played file when playback ends, if AT LEAST `percent` of it was
-- actually watched (accumulated playback time; seeks excluded), and only while
-- the feature is enabled. Moves to OS trash by default (trash=yes) or deletes
-- permanently (trash=no). When the OS trash is unusable (typical on network
-- mounts, where GIO requires a $topdir/.Trash-$uid owned by the current user),
-- moves into a fallback .Trash-<uid> folder on the same filesystem instead.
-- Toggle at runtime with Alt+x (OSD feedback).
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
        return true, nil, nil, res.stdout
    end
    local err_kind = res and res.error_string or "failed"
    local err = (res and ((res.stderr and res.stderr ~= "" and res.stderr)
        or (res.error_string and res.error_string ~= "" and res.error_string)
        or ("exit status " .. tostring(res.status)))) or "subprocess failed"
    return false, err:gsub("%s+$", ""), err_kind, res and res.stdout or nil
end

-- Fallback trash for filesystems the OS trash cannot handle: a .Trash-<uid>
-- folder with the standard info/ + files/ layout inside the highest writable
-- directory on the file's own filesystem. The move stays an atomic rename
-- (nothing is copied across filesystems), the original location is recorded in
-- info/<name>.trashinfo the way GIO writes it, and the caller logs where the
-- file went. Desktop trash apps do not list these folders, but the recorded
-- Path= makes manual recovery possible.
local fallback_uid = nil

local function abs_path(path)
    if path:sub(1, 1) == "/" then return path end
    return utils.join_path(utils.getcwd(), path)
end

-- Root-first list of the directories containing `path`: { "/", "/mnt", ... }.
local function ancestors(path)
    local list = { "/" }
    local dir = (utils.split_path(abs_path(path))):gsub("/+$", "")
    for comp in dir:gmatch("[^/]+") do
        list[#list + 1] = (list[#list] == "/" and "/" or list[#list] .. "/") .. comp
    end
    return list
end

-- Root-first trash directories usable without copying across filesystems: the
-- home trash when the file lives on the home filesystem (GIO's own rule),
-- otherwise .Trash-<uid> in every ancestor directory on the same device as the
-- file's directory (the mount boundary GIO uses), highest first.
local function trash_candidates(path)
    local dirs = ancestors(path)
    local home = os.getenv("HOME")
    local xdg  = os.getenv("XDG_DATA_HOME")
    local home_trash = home and home ~= ""
        and ((xdg and xdg ~= "" and xdg or home .. "/.local/share") .. "/Trash") or nil
    -- -L: devices must come from the directories the path resolves to, not
    -- from a symlink component sitting on it (stat lstat()s by default).
    local argv = { "stat", "-L", "--format=%d", "--", dirs[#dirs] }
    for _, d in ipairs(dirs) do argv[#argv + 1] = d end
    local ok, err, _, out = run_cmd(argv)
    if not ok then return nil, "cannot locate a trash directory: " .. tostring(err) end
    local dev = {}
    for line in out:gmatch("[^\n]+") do dev[#dev + 1] = line end
    -- The home trash sits on the file's filesystem only when the Trash
    -- directory itself does: XDG_DATA_HOME may point anywhere, and a missing
    -- Trash dir just means no home branch. Stat it separately for both.
    if home_trash then
        local ok2, _, _, out2 = run_cmd({ "stat", "-L", "--format=%d", "--", home_trash })
        if ok2 and dev[1] == (out2:gsub("%s+$", "")) then
            return { home_trash }
        end
    end
    if not fallback_uid then
        local ok2, _, _, uid = run_cmd({ "id", "-u" })
        if ok2 and uid then
            uid = (uid:gsub("%s+$", ""))
            if uid ~= "" then fallback_uid = uid end
        end
    end
    if not fallback_uid then return nil, "cannot determine the current uid" end
    -- Per-directory device filter instead of a single boundary index: a
    -- symlinked component can leave ancestors on another filesystem even
    -- below the nominal boundary, and a wrong-device candidate could only
    -- fail its move with a cross-device error. dev[1] is the parent (the
    -- first operand), so dirs[i]'s device sits at dev[i + 1].
    local list = {}
    for i = 1, #dirs do
        if dev[i + 1] == dev[1] then
            list[#list + 1] = dirs[i] .. "/.Trash-" .. fallback_uid
        end
    end
    return list
end

-- Percent-encode like GIO's g_uri_escape_string(path, "/", FALSE): everything
-- outside the unreserved set and "/" becomes %XX.
local function uri_escape(s)
    return (s:gsub("[^%w%-._~/]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

local function write_trashinfo(file, orig_path)
    local f, err = io.open(file, "w")
    if not f then return nil, tostring(err or "cannot open " .. file) end
    local ok, werr = f:write("[Trash Info]\nPath=", uri_escape(orig_path),
        "\nDeletionDate=", os.date("%Y-%m-%dT%H:%M:%S"), "\n")
    if not ok then
        f:close()
        return nil, tostring(werr or "write failed: " .. file)
    end
    ok, err = f:close()  -- buffered data can fail only at close
    if not ok then return nil, tostring(err or "close failed: " .. file) end
    return true
end

-- A candidate is usable only when its files/ and info/ subdirs are actually
-- writable: mkdir -p alone also succeeds inside a foreign-owned .Trash-<uid>
-- (exactly the case GIO rejects), so probe-create and remove a directory in
-- each. mkdir is an exclusive create that fails on any existing name without
-- following it, so a planted .mpv-probe symlink can never redirect (let alone
-- truncate) something outside the trash.
local function usable(dir)
    local files, info = dir .. "/files", dir .. "/info"
    -- -m applies to the final component of each operand, so pass the container
    -- itself too: everything freshly created here gets 0700, like GIO's
    -- g_mkdir(..., 0700). Pre-existing foreign dirs are never chmod'ed.
    local ok, err = run_cmd({ "mkdir", "-p", "-m", "700", "--", dir, files, info })
    if not ok then return nil, err end
    local tag = tostring(os.time()) .. "-"
        .. string.format("%d", math.floor((os.clock() % 1) * 1e6))
    for _, p in ipairs({ files, info }) do
        local probe = p .. "/.mpv-probe-" .. tag
        local ok2 = run_cmd({ "mkdir", probe })
        if not ok2 then return nil, "cannot write inside " .. dir end
        os.remove(probe)  -- remove(3) rmdir's our own empty probe dir
    end
    return true
end

local function fallback_trash(path)
    local candidates, err = trash_candidates(path)
    if not candidates then return nil, err end
    local orig = abs_path(path)
    local last
    for _, dir in ipairs(candidates) do
        local ok, uerr = usable(dir)
        if ok then
            local files_dir = dir .. "/files"
            local base_name = orig:match("([^/\\]+)$") or "file"
            local stem, ext = base_name:match("^(.-)(%..*)$")
            stem, ext = stem or base_name, ext or ""
            -- No-replace move with collision retries in GIO's name.N.ext
            -- scheme: os.rename would silently replace an entry another mpv
            -- instance trashed under the same name, while mv -n leaves the
            -- source in place when the name is taken underneath us.
            local dest, name
            for n = 1, 9999 do
                local cand_name = n == 1 and base_name
                    or string.format("%s.%d%s", stem, n, ext)
                local cand = files_dir .. "/" .. cand_name
                local ok2, merr = run_cmd({ "mv", "-n", "--", orig, cand })
                if not ok2 then
                    -- A failed mv after the probe is the move itself failing
                    -- (not a collision); no other candidate directory fixes it.
                    return nil, "cannot move into " .. dir .. ": " .. tostring(merr)
                end
                if utils.file_info(orig) == nil then
                    dest, name = cand, cand_name
                    break
                end
            end
            if not dest then
                return nil, "cannot move into " .. dir .. ": no free name after 9999 collisions"
            end
            local ok4, terr = write_trashinfo(dir .. "/info/" .. name .. ".trashinfo", orig)
            if not ok4 then
                msg.warn("moved to " .. dest .. " but could not write its .trashinfo: "
                    .. tostring(terr))
            end
            return true, dest
        end
        last = uerr
    end
    return nil, "no writable trash directory on the filesystem of " .. orig
        .. " (" .. tostring(last) .. ")"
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
        if ok then
            return true
        end
        local failed = { tostring(err) }  -- gio's stderr is self-labeled
        if kind == "init" then  -- gio not installed, try trash-put
            local ok2, err2 = run_cmd({ "trash-put", "--", path })
            if ok2 then
                return true
            end
            failed[#failed + 1] = tostring(err2)
        end
        -- The OS trash is unavailable (typical on network mounts: GIO wants
        -- $topdir/.Trash-$uid and rejects it when it exists but belongs to
        -- another uid). Keep the safety net with a trash folder on the same
        -- filesystem instead of giving up or deleting permanently.
        local ok3, dest = fallback_trash(path)
        if ok3 then
            return true, dest
        end
        failed[#failed + 1] = "fallback: " .. tostring(dest)
        return false, table.concat(failed, "; ")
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
            -- err carries the destination when the fallback trash was used.
            msg.info(past .. ": " .. cur_path .. (err and (" -> " .. err) or ""))
            mp.osd_message("auto-delete: " .. past .. " " .. (cur_path:match("([^/\\]+)$") or cur_path))
        else
            msg.error(action .. " failed for " .. cur_path .. ": " .. tostring(err))
            mp.osd_message("auto-delete: " .. action .. " failed", 3)
        end
    end
end)
