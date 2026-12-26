--[[
    Renders an excerpt with a layout + theme and saves it as a PNG.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Book = require("bookexcerpts/book")
local DataStorage = require("datastorage")
local Fonts = require("bookexcerpts/fonts")
local lfs = require("libs/libkoreader-lfs")

local Renderer = {}

Renderer.IMAGE_WIDTH = 900 -- constant width of every excerpt image

local function safeComponent(value, fallback)
    value = tostring(value or "")
    value = value:gsub("/", "-"):gsub("\\", "-")
    value = value:gsub("[%c:*?\"<>|]", "-")
    value = value:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    value = value:gsub("^[%. ]+", ""):gsub("[%. ]+$", "")
    value = value:gsub("%-+", "-")
    if value == "" then
        value = fallback
    end
    -- Keep individual path components well below common filesystem limits.
    if #value > 120 then
        value = value:sub(1, 120):gsub("[%. ]+$", "")
    end
    return value
end

-- Where images are stored: <koreader data dir>/excerpts
function Renderer.outputDir()
    return DataStorage:getDataDir() .. "/excerpts"
end

-- Renders `text` and returns the path of the saved PNG.
-- layout: { key, build(ctx, palette) }   theme: { key, palette }
-- Raises an error (with a readable message) if anything goes wrong.
function Renderer.render(ui, text, layout, theme, options)
    options = options or {}
    local cover_bb = Book.cover(ui)
    local info = Book.info(ui)
    if options.chapter ~= nil then
        info.chapter = options.chapter
    end
    local ctx = {
        ui = ui,
        text = text,
        info = info,
        cover_bb = cover_bb,
        width = Renderer.IMAGE_WIDTH,
        face = function(size, bold, italic)
            return Fonts.face(ui, size, bold, italic)
        end,
        uiFace = function(size, bold)
            return Fonts.uiFace(size, bold)
        end,
    }

    local ok, result = pcall(function()
        local widget, canvas_color = layout.build(ctx, theme.palette)
        local size = widget:getSize()
        local bb = Blitbuffer.new(size.w, size.h, Blitbuffer.TYPE_BBRGB32)
        bb:fill(canvas_color or Blitbuffer.COLOR_WHITE)
        widget:paintTo(bb, 0, 0)

        local dir = Renderer.outputDir()
        local date = options.date
        if type(date) ~= "string" or not date:match("^%d%d%d%d%-%d%d%-%d%d$") then
            date = os.date("%Y-%m-%d")
        end
        local book_name = safeComponent(info.title, "Untitled Book")
        local chapter_name = safeComponent(info.chapter, "No chapter")
        local date_dir = dir .. "/" .. date
        local book_dir = date_dir .. "/" .. book_name
        lfs.mkdir(dir)
        lfs.mkdir(date_dir)
        lfs.mkdir(book_dir)

        local max_counter = 0
        for filename in lfs.dir(book_dir) do
            local existing_chapter, counter = filename:match("^(.*)%-(%d+)%.png$")
            if existing_chapter == chapter_name then
                max_counter = math.max(max_counter, tonumber(counter))
            end
        end
        local counter = max_counter + 1
        local path = string.format("%s/%s-%d.png", book_dir, chapter_name, counter)
        while lfs.attributes(path) do
            counter = counter + 1
            path = string.format("%s/%s-%d.png", book_dir, chapter_name, counter)
        end
        bb:writePNG(path)

        bb:free()
        widget:free()
        return path
    end)

    if cover_bb then cover_bb:free() end
    if not ok then error(result, 0) end
    return result
end

local function excerptDate(filename)
    return filename:match("^excerpt_(%d%d%d%d%d%d%d%d)_%d%d%d%d%d%d_[%w_]+_[%w_]+_%d+%.png$")
        or filename:match("^excerpt_(%d%d%d%d%d%d%d%d)_%d%d%d%d%d%d_[%w_]+_[%w_]+%.png$")
end

local function cleanupDateFolder(date_dir, counts)
    for book_name in lfs.dir(date_dir) do
        local book_dir = date_dir .. "/" .. book_name
        if book_name ~= "." and book_name ~= ".."
                and lfs.attributes(book_dir, "mode") == "directory" then
            for filename in lfs.dir(book_dir) do
                local path = book_dir .. "/" .. filename
                if filename:match("^.+%-%d+%.png$")
                        and lfs.attributes(path, "mode") == "file" then
                    if os.remove(path) then
                        counts.deleted = counts.deleted + 1
                    else
                        counts.failed = counts.failed + 1
                    end
                end
            end
            lfs.rmdir(book_dir) -- succeeds only if no unrelated files remain
        end
    end
    lfs.rmdir(date_dir)
end

-- Delete only files matching BookExcerpts' own generated PNG filename format.
function Renderer.deleteExceptDate(keep_date)
    local dir = Renderer.outputDir()
    if not lfs.attributes(dir, "mode") then
        return 0, 0
    end

    local counts = { deleted = 0, failed = 0 }
    local keep_compact = keep_date:gsub("-", "")
    local ok, err = pcall(function()
        for filename in lfs.dir(dir) do
            local path = dir .. "/" .. filename
            local date = filename:match("^(%d%d%d%d%-%d%d%-%d%d)$")
            if date and date ~= keep_date and lfs.attributes(path, "mode") == "directory" then
                cleanupDateFolder(path, counts)
            else
                local legacy_date = excerptDate(filename)
                if legacy_date and legacy_date ~= keep_compact
                        and lfs.attributes(path, "mode") == "file" then
                        local removed = os.remove(path)
                        if removed then
                            counts.deleted = counts.deleted + 1
                        else
                            counts.failed = counts.failed + 1
                        end
                end
            end
        end
    end)
    if not ok then
        return counts.deleted, counts.failed, err
    end
    return counts.deleted, counts.failed
end
-- Delete only BookExcerpts-generated PNGs from dates other than `keep_date`.
-- Also clean up files made by the previous flat filename format.

return Renderer
