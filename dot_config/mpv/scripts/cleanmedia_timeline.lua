-- cleanmedia_timeline.lua
-- Show the sections a cleanmedia scan flagged (profanity, nudity, violence) on
-- the OSC timeline, with the words that were matched, and jump between them.
-- Reads the scan sidecar "<stem>.cleanmedia.json" next to the playing file; for
-- a rendered "<stem> (Clean).<ext>" it falls back to the original's sidecar.
-- The visible sections are broadcast to the OSC as
--   script-message cleanmedia-ranges <json>
--   {"alpha": 0-255, "ranges": [{"start": sec, "end": sec, "color": "BBGGRR",
--                                 "label": "ASS-escaped text"}]}
-- and re-sent whenever a script sends "script-message cleanmedia-ranges-request".
-- An OSC may show a section's label while the pointer is over it; unmodified
-- OSCs draw nothing.
-- Keys: alt+right / alt+left jump to the next / previous section and caption
-- it, c shows/hides everything, alt+p / alt+n / alt+v single categories.
-- Config: ~/.config/mpv/script-opts/cleanmedia_timeline.conf

local mp    = require 'mp'
local msg   = require 'mp.msg'
local opt   = require 'mp.options'
local utils = require 'mp.utils'

local DEFAULT_COLORS = { profanity = "FFC107", nudity = "FF4FD8", violence = "FF3B30" }
local MAX_LABEL = 80      -- longest word list shown, longer ones end in "…"
local CAPTION_SECONDS = 4 -- how long the caption of a jump target stays
local EDGE = 0.05         -- closer than this to a section start counts as on it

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

local sections = nil  -- { profanity = { {start, stop, category, words, label}, ... }, ... }
local caption = mp.create_osd_overlay("ass-events")
local caption_timer = nil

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

-- Braces would open ASS override blocks. A backslash cannot be shown as text
-- (\\ renders as two, \N as a line break), so it is dropped.
local function ass_escape(text)
    return (text:gsub("\\", ""):gsub("{", "\\{"):gsub("}", "\\}"))
end

local function capitalize(word)
    return word:sub(1, 1):upper() .. word:sub(2)
end

local function clip(text)
    if #text <= MAX_LABEL then
        return text
    end
    local cut = MAX_LABEL - 2  -- leaves room for the 3-byte "…"
    -- never cut inside a UTF-8 character
    while cut > 0 and text:byte(cut + 1) >= 0x80 and text:byte(cut + 1) <= 0xBF do
        cut = cut - 1
    end
    return text:sub(1, cut) .. "…"
end

-- "fuck, shit": the matched words, or the matched text for profanity sidecars
-- written before the word list existed. Detector labels such as
-- FEMALE_BREAST_EXPOSED are read as words; one that only repeats the category
-- is left out.
local function words_of(category, iv)
    local seen, out = {}, {}
    for _, w in ipairs(type(iv.matched_words) == "table" and iv.matched_words or {}) do
        if type(w) == "string" then
            w = w:match("^[%u_]+$") and w:lower():gsub("_", " ") or w
            w = w:match("^%s*(.-)%s*$") or ""
            if w ~= "" and w ~= category and not seen[w:lower()] then
                seen[w:lower()] = true
                out[#out + 1] = w
            end
        end
    end
    if #out == 0 and category == "profanity" and type(iv.matched_text) == "string" then
        out[1] = iv.matched_text:match("^%s*(.-)%s*$")
    end
    return clip(table.concat(out, ", "))
end

local function read_intervals(category, list)
    local out, skipped = {}, 0
    if type(list) ~= "table" then
        return out, skipped
    end
    for _, iv in ipairs(list) do
        local s = type(iv) == "table" and tonumber(iv.start) or nil
        local e = type(iv) == "table" and tonumber(iv["end"]) or nil
        if s and e and e > s then
            local name = capitalize(category)
            local words = ass_escape(words_of(category, iv))
            out[#out + 1] = {
                start = s, stop = e, category = category, words = words,
                label = words ~= "" and (name .. ": " .. words) or name,
            }
        else
            skipped = skipped + 1
        end
    end
    return out, skipped
end

-- The sections on the timeline, by start time
local function visible_sections()
    local list = {}
    if opts.enabled and sections then
        for _, cat in ipairs(CATEGORIES) do
            if opts["show_" .. cat.name] then
                for _, s in ipairs(sections[cat.name]) do
                    list[#list + 1] = s
                end
            end
        end
        table.sort(list, function(a, b) return a.start < b.start end)
    end
    return list
end

local function publish()
    local colors, ranges = {}, {}
    for _, cat in ipairs(CATEGORIES) do
        colors[cat.name] = ass_color(cat.name)
    end
    for _, s in ipairs(visible_sections()) do
        ranges[#ranges + 1] = { start = s.start, ["end"] = s.stop, color = colors[s.category], label = s.label }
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
        local list, skipped = read_intervals(cat.name, data[cat.key])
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

local function fmt_time(t)
    local h, m, s = math.floor(t / 3600), math.floor(t % 3600 / 60), math.floor(t % 60)
    if h > 0 then
        return string.format("%d:%02d:%02d", h, m, s)
    end
    return string.format("%d:%02d", m, s)
end

-- Two lines at the top of the video: "2/8 Profanity 0:13-0:14" and the
-- section's words in its band color
local function show_caption(index, s, total)
    local w, h = mp.get_property_number("osd-width") or 0, mp.get_property_number("osd-height") or 0
    if w <= 0 or h <= 0 then
        return  -- no video output
    end
    local size = math.max(16, math.min(40, math.floor(h * 0.035 + 0.5)))
    local words = s.words ~= "" and ("\\N{\\1c&H" .. ass_color(s.category) .. "&}" .. s.words) or ""
    caption.res_x, caption.res_y = w, h
    caption.data = string.format("{\\an8\\pos(%d,%d)\\fs%d\\bord1\\shad0\\1c&HFFFFFF&}%d/%d %s %s-%s%s",
        math.floor(w / 2 + 0.5), size, size, index, total, capitalize(s.category),
        fmt_time(s.start), fmt_time(s.stop), words)
    caption:update()
    if caption_timer then
        caption_timer:kill()
    end
    caption_timer = mp.add_timeout(CAPTION_SECONDS, function() caption:remove() end)
end

-- alt+right / alt+left: jump to the next / previous visible section and
-- caption it. Left first rewinds to the start of the section under the
-- playhead, so leaving a section backwards takes two presses.
local function jump(step)
    local list = visible_sections()
    if #list == 0 then
        mp.osd_message("cleanmedia: " .. (opts.enabled and summary() or "timeline OFF"))
        return
    end
    local pos = mp.get_property_number("time-pos") or 0
    local index
    if step > 0 then
        for i, s in ipairs(list) do
            if s.start > pos + EDGE then
                index = i
                break
            end
        end
    else
        for i = #list, 1, -1 do
            if list[i].start < pos - EDGE then
                index = i
                break
            end
        end
    end
    if not index then
        mp.osd_message(step > 0 and "cleanmedia: no later section" or "cleanmedia: no earlier section")
        return
    end
    local s = list[index]
    mp.commandv("seek", s.start, "absolute+exact")
    show_caption(index, s, #list)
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
    caption:remove()
    publish()  -- clear the previous file's sections immediately
end)
mp.register_event("file-loaded", on_file_loaded)
mp.register_script_message("cleanmedia-ranges-request", publish)

mp.add_key_binding("c", "toggle-timeline", toggle_timeline)
mp.add_key_binding("alt+p", "toggle-profanity", toggle_category("profanity"))
mp.add_key_binding("alt+n", "toggle-nudity", toggle_category("nudity"))
mp.add_key_binding("alt+v", "toggle-violence", toggle_category("violence"))
mp.add_key_binding("alt+right", "next-section", function() jump(1) end)
mp.add_key_binding("alt+left", "prev-section", function() jump(-1) end)
