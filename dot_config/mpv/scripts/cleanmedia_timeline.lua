-- cleanmedia_timeline.lua
-- Show the sections a cleanmedia scan flagged (profanity, nudity, violence) on
-- the OSC timeline. Reads the scan sidecar "<stem>.cleanmedia.json" next to the
-- playing file; for a rendered "<stem> (Clean).<ext>" it falls back to the
-- original's sidecar. The visible sections are broadcast to the OSC as
--   script-message cleanmedia-ranges <json>
--   {"alpha": 0-255, "ranges": [{"start": sec, "end": sec, "color": "BBGGRR"}]}
-- and re-sent whenever a script sends "script-message cleanmedia-ranges-request".
-- Toggle everything with c, single categories with alt+p / alt+n / alt+v.
-- Config: ~/.config/mpv/script-opts/cleanmedia_timeline.conf

local mp    = require 'mp'
local msg   = require 'mp.msg'
local opt   = require 'mp.options'
local utils = require 'mp.utils'

local DEFAULT_COLORS = { profanity = "FFC107", nudity = "FF4FD8", violence = "FF3B30" }

local opts = {
    enabled = true,
    show_profanity = true,
    show_nudity = true,
    show_violence = true,
    color_profanity = DEFAULT_COLORS.profanity,
    color_nudity = DEFAULT_COLORS.nudity,
    color_violence = DEFAULT_COLORS.violence,
    alpha = 48,
    clean_fallback = true,
}

-- Sidecar keys written by cleanmedia (ScanResult.to_dict). The order is also
-- the paint order: later categories draw on top where sections overlap.
local CATEGORIES = {
    { name = "profanity", key = "intervals" },
    { name = "nudity",    key = "nudity_intervals" },
    { name = "violence",  key = "violence_intervals" },
}

local sections = nil  -- { profanity = { {start, end}, ... }, ... } for the current file

-- "RRGGBB" (leading "#" optional) from the .conf -> "BBGGRR" for ASS \1c
local function ass_color(category)
    local raw = tostring(opts["color_" .. category])
    local rgb = raw:gsub("^#", "")
    if not rgb:match("^%x%x%x%x%x%x$") then
        msg.warn(string.format("color_%s=%s is not RRGGBB hex, using %s",
            category, raw, DEFAULT_COLORS[category]))
        rgb = DEFAULT_COLORS[category]
    end
    return rgb:sub(5, 6) .. rgb:sub(3, 4) .. rgb:sub(1, 2)
end

local function publish()
    local ranges = {}
    if opts.enabled and sections then
        for _, cat in ipairs(CATEGORIES) do
            if opts["show_" .. cat.name] then
                local color = ass_color(cat.name)
                for _, s in ipairs(sections[cat.name]) do
                    ranges[#ranges + 1] = { start = s[1], ["end"] = s[2], color = color }
                end
            end
        end
    end
    local alpha = math.floor(math.max(0, math.min(255, tonumber(opts.alpha) or 48)))
    -- local first: format_json returns (json, nil) on mpv 0.34, which would
    -- reach commandv as a nil 4th argument
    local payload = utils.format_json({ alpha = alpha, ranges = ranges })
    mp.commandv("script-message", "cleanmedia-ranges", payload)
end

local function local_path()
    local p = mp.get_property("path")
    if p == nil or p:match("^[%a][%w+.-]*://") then
        return nil  -- URLs/streams have no sidecar
    end
    local wd = mp.get_property("working-directory") or utils.getcwd()
    return wd and utils.join_path(wd, p) or p
end

-- Mirrors cleanmedia's Path.with_suffix(".cleanmedia.json"): the last
-- extension is replaced (appended when the name has none).
local function sidecar_candidates(path)
    local dir, name = utils.split_path(path)
    local stem = name:match("^(.+)%.[^.]+$") or name
    local list = { utils.join_path(dir, stem .. ".cleanmedia.json") }
    local original = opts.clean_fallback and stem:match("^(.+) %(Clean%)$")
    if original then
        list[#list + 1] = utils.join_path(dir, original .. ".cleanmedia.json")
    end
    return list
end

local function read_intervals(list)
    local out, skipped = {}, 0
    if type(list) ~= "table" then
        return out, skipped
    end
    for _, iv in ipairs(list) do
        local s = type(iv) == "table" and tonumber(iv.start) or nil
        local e = type(iv) == "table" and tonumber(iv["end"]) or nil
        if s and e and e > s then
            out[#out + 1] = { s, e }
        else
            skipped = skipped + 1
        end
    end
    return out, skipped
end

local function load_sidecar(path)
    local f, err = io.open(path, "rb")
    if not f then
        return nil, err
    end
    local text = f:read("*a")
    f:close()
    local data, perr = utils.parse_json(text or "")
    if type(data) ~= "table" then
        return nil, "invalid JSON (" .. tostring(perr) .. ")"
    end
    local result, counts = {}, {}
    for _, cat in ipairs(CATEGORIES) do
        local list, skipped = read_intervals(data[cat.key])
        result[cat.name] = list
        counts[#counts + 1] = cat.name .. " " .. #list
        if skipped > 0 then
            msg.verbose(string.format("%s: skipped %d malformed %s entries",
                path, skipped, cat.key))
        end
    end
    msg.info("loaded " .. path .. ": " .. table.concat(counts, ", "))
    return result
end

local function on_file_loaded()
    local path = local_path()
    if path == nil then
        return
    end
    for _, candidate in ipairs(sidecar_candidates(path)) do
        local info = utils.file_info(candidate)
        if info and info.is_file then
            local result, err = load_sidecar(candidate)
            if result then
                sections = result
            else
                msg.warn("cannot read " .. candidate .. ": " .. tostring(err))
            end
            publish()
            return
        end
    end
    msg.verbose("no cleanmedia sidecar for " .. path)
end

local function summary()
    if not sections then
        return "no scan sidecar for this file"
    end
    local parts = {}
    for _, cat in ipairs(CATEGORIES) do
        parts[#parts + 1] = string.format("%s %d%s", cat.name, #sections[cat.name],
            opts["show_" .. cat.name] and "" or " (hidden)")
    end
    return table.concat(parts, ", ")
end

local function toggle_timeline()
    opts.enabled = not opts.enabled
    publish()
    mp.osd_message("cleanmedia timeline: "
        .. (opts.enabled and ("ON | " .. summary()) or "OFF"))
end

local function toggle_category(name)
    return function()
        local key = "show_" .. name
        opts[key] = not opts[key]
        publish()
        local text = "cleanmedia " .. name .. ": " .. (opts[key] and "ON" or "OFF")
        if sections then
            text = text .. string.format(" (%d)", #sections[name])
        end
        if not opts.enabled then
            text = text .. " | timeline OFF"
        end
        mp.osd_message(text)
    end
end

opt.read_options(opts, "cleanmedia_timeline", function() publish() end)

mp.register_event("start-file", function()
    sections = nil
    publish()  -- clear the previous file's sections immediately
end)
mp.register_event("file-loaded", on_file_loaded)
mp.register_script_message("cleanmedia-ranges-request", publish)

mp.add_key_binding("c", "toggle-timeline", toggle_timeline)
mp.add_key_binding("alt+p", "toggle-profanity", toggle_category("profanity"))
mp.add_key_binding("alt+n", "toggle-nudity", toggle_category("nudity"))
mp.add_key_binding("alt+v", "toggle-violence", toggle_category("violence"))
