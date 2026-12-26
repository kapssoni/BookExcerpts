--[[
    Renders excerpt previews and stores retained highlights as pages in a PDF.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Book = require("bookexcerpts/book")
local DataStorage = require("datastorage")
local Fonts = require("bookexcerpts/fonts")
local Pdf = require("bookexcerpts/pdf")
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

local function ensureDir(path)
    if not lfs.attributes(path, "mode") then
        local ok, err = lfs.mkdir(path)
        if not ok and not lfs.attributes(path, "mode") then error(err) end
    end
end

-- Renders `text` to a temporary PNG for preview. The page is added to its
-- book PDF only when committed by the preview or the batch-generation flow.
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

    local widget, bb, path
    local ok, result = pcall(function()
        local canvas_color
        widget, canvas_color = layout.build(ctx, theme.palette)
        local size = widget:getSize()
        bb = Blitbuffer.new(size.w, size.h, Blitbuffer.TYPE_BBRGB24)
        bb:fill(canvas_color or Blitbuffer.COLOR_WHITE)
        widget:paintTo(bb, 0, 0)

        local dir = Renderer.outputDir()
        local date = options.date
        if type(date) ~= "string" or not date:match("^%d%d%d%d%-%d%d%-%d%d$") then
            date = os.date("%Y-%m-%d")
        end
        local book_name = safeComponent(info.title, "Untitled Book")
        local date_dir = dir .. "/" .. date
        local book_dir = date_dir .. "/" .. book_name
        local pages_dir = dir .. "/.bookexcerpts-pages/" .. date
        ensureDir(dir)
        ensureDir(date_dir)
        ensureDir(dir .. "/.bookexcerpts-pages")
        ensureDir(pages_dir)

        local temp_base = os.tmpname()
        os.remove(temp_base)
        path = temp_base .. ".png"
        local pdf_path = date_dir .. "/" .. book_name .. ".pdf"
        local archive_path = pages_dir .. "/" .. book_name .. ".pages"
        bb:writePNG(path)

        return {
            preview_path = path,
            pdf_path = pdf_path,
            archive_path = archive_path,
            legacy_dir = book_dir,
        }
    end)

    if bb then bb:free() end
    if widget then widget:free() end
    if cover_bb then cover_bb:free() end
    if not ok then
        if path then os.remove(path) end
        error(result, 0)
    end
    return result
end

local function getLegacyPages(legacy_dir)
    if lfs.attributes(legacy_dir, "mode") ~= "directory" then return {}, {} end
    local names, paths = {}, {}
    for filename in lfs.dir(legacy_dir) do
        if filename ~= "." and filename ~= ".."
                and filename:match("^.+%-%d+%.png$")
                and lfs.attributes(legacy_dir .. "/" .. filename, "mode") == "file" then
            names[#names + 1] = filename
        end
    end
    table.sort(names, function(a, b)
        local chapter_a, counter_a = a:match("^(.*)%-(%d+)%.png$")
        local chapter_b, counter_b = b:match("^(.*)%-(%d+)%.png$")
        if chapter_a == chapter_b then return tonumber(counter_a) < tonumber(counter_b) end
        return chapter_a < chapter_b
    end)
    for _, filename in ipairs(names) do
        paths[#paths + 1] = legacy_dir .. "/" .. filename
    end
    return paths, names
end

-- Adds one or more rendered highlights to their shared book PDF. Existing
-- legacy per-highlight PNGs are imported on the first successful write.
function Renderer.commit(records)
    if #records == 0 then return 0 end
    local first = records[1]
    local pages = Pdf.loadPages(first.archive_path)
    local replaying_unpublished_archive = #pages > 0
        and lfs.attributes(first.pdf_path, "mode") ~= "file"
    local legacy_paths, legacy_names = {}, {}
    if #pages == 0 then
        if lfs.attributes(first.pdf_path, "mode") == "file" then
            error("A PDF already exists but its saved pages are missing; it was left unchanged.")
        end
        legacy_paths, legacy_names = getLegacyPages(first.legacy_dir)
        for _, path in ipairs(legacy_paths) do
            pages[#pages + 1] = Pdf.readPng(path)
        end
    end

    local seen_pages = {}
    if replaying_unpublished_archive then
        for _, page in ipairs(pages) do seen_pages[page] = true end
    end
    local added = 0
    for _, record in ipairs(records) do
        if record.pdf_path ~= first.pdf_path or record.archive_path ~= first.archive_path then
            error("Cannot combine excerpts from different books or dates.")
        end
        local page = Pdf.readPng(record.preview_path)
        if not replaying_unpublished_archive or not seen_pages[page] then
            pages[#pages + 1] = page
            seen_pages[page] = true
        end
        added = added + 1
    end

    -- Validate all pages before updating the persisted page archive or PDF.
    local prepared = Pdf.preparePages(pages)
    local archive_ok, archive_err = pcall(Pdf.savePages, first.archive_path, pages)
    if not archive_ok then error(archive_err, 0) end
    local ok, err = pcall(Pdf.writePrepared, first.pdf_path, prepared)
    if not ok then error(err, 0) end

    for _, record in ipairs(records) do os.remove(record.preview_path) end
    for _, filename in ipairs(legacy_names) do
        os.remove(first.legacy_dir .. "/" .. filename)
    end
    if #legacy_names > 0 then lfs.rmdir(first.legacy_dir) end
    return added
end

function Renderer.discard(record)
    if record and record.preview_path then os.remove(record.preview_path) end
end

local function excerptDate(filename)
    return filename:match("^excerpt_(%d%d%d%d%d%d%d%d)_%d%d%d%d%d%d_[%w_]+_[%w_]+_%d+%.png$")
        or filename:match("^excerpt_(%d%d%d%d%d%d%d%d)_%d%d%d%d%d%d_[%w_]+_[%w_]+%.png$")
end

local function cleanupDateFolder(date_dir, counts)
    for book_name in lfs.dir(date_dir) do
        local book_dir = date_dir .. "/" .. book_name
        if book_name ~= "." and book_name ~= ".." then
            if book_name:match("^.+%.pdf$")
                    and lfs.attributes(book_dir, "mode") == "file" then
                if os.remove(book_dir) then
                    counts.deleted = counts.deleted + 1
                else
                    counts.failed = counts.failed + 1
                end
            elseif lfs.attributes(book_dir, "mode") == "directory" then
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
    end
    lfs.rmdir(date_dir)
end

local function cleanupPageArchives(dir, keep_date, counts)
    local root = dir .. "/.bookexcerpts-pages"
    if lfs.attributes(root, "mode") ~= "directory" then return end
    for date in lfs.dir(root) do
        local date_dir = root .. "/" .. date
        if date ~= "." and date ~= ".." and date ~= keep_date
                and lfs.attributes(date_dir, "mode") == "directory" then
            for filename in lfs.dir(date_dir) do
                local path = date_dir .. "/" .. filename
                if filename:match("^.+%.pages$") and lfs.attributes(path, "mode") == "file" then
                    if os.remove(path) then
                        counts.deleted = counts.deleted + 1
                    else
                        counts.failed = counts.failed + 1
                    end
                end
            end
            lfs.rmdir(date_dir)
        end
    end
    lfs.rmdir(root)
end

-- Delete only files matching BookExcerpts' own generated PNG filename format.
function Renderer.deleteExceptDate(keep_date)
    local dir = Renderer.outputDir()
    if not lfs.attributes(dir, "mode") then
        return 0, 0
    end

    keep_date = keep_date:gsub("^(%d%d%d%d)(%d%d)(%d%d)$", "%1-%2-%3")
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
        cleanupPageArchives(dir, keep_date, counts)
    end)
    if not ok then
        return counts.deleted, counts.failed, err
    end
    return counts.deleted, counts.failed
end
-- Delete generated book PDFs and legacy PNGs from dates other than `keep_date`.

return Renderer
