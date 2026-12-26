-- Minimal PDF writer for rasterized excerpt pages.
local ffi = require("ffi")
local Png = require("ffi/png")
local Zlib = require("ffi/zlib")
require("ffi/posix_h")

local Pdf = {}

local ARCHIVE_HEADER = "BOOKEXCERPTS-PAGES-1\n"

local function readFile(path)
    local file = assert(io.open(path, "rb"))
    local data = file:read("*a")
    file:close()
    return data
end

local function writeAtomically(path, data)
    local temp_path = path .. ".tmp"
    local file, err = io.open(temp_path, "wb")
    if not file then error(err) end
    local ok, write_err = file:write(data)
    file:close()
    if not ok then
        os.remove(temp_path)
        error(write_err)
    end
    local renamed, rename_err = os.rename(temp_path, path)
    if not renamed then
        os.remove(temp_path)
        error(rename_err)
    end
end

local function normalizePng(data)
    local temp_path = os.tmpname()
    os.remove(temp_path)
    temp_path = temp_path .. ".png"
    local file, err = io.open(temp_path, "wb")
    if not file then error(err) end
    local wrote, write_err = file:write(data)
    file:close()
    if not wrote then
        os.remove(temp_path)
        error(write_err)
    end

    local called, success, decoded, decode_err = pcall(Png.decodeFromFile, temp_path, 3)
    os.remove(temp_path)
    if not called then error(success, 0) end
    if not success then
        error(decoded or decode_err or "Could not decode excerpt PNG.")
    end

    local raw = ffi.string(decoded.data, decoded.width * decoded.height * 3)
    ffi.C.free(decoded.data)
    return {
        width = decoded.width,
        height = decoded.height,
        compressed = Zlib.zlib_compress(raw),
    }
end

function Pdf.loadPages(path)
    local file = io.open(path, "rb")
    if not file then return {} end
    local data = file:read("*a")
    file:close()
    if data:sub(1, #ARCHIVE_HEADER) ~= ARCHIVE_HEADER then
        error("The saved page archive is invalid; leaving the existing PDF unchanged.")
    end
    local pages, offset = {}, #ARCHIVE_HEADER + 1
    while offset <= #data do
        local newline = data:find("\n", offset, true)
        if not newline then error("The saved page archive is incomplete.") end
        local length = tonumber(data:sub(offset, newline - 1))
        if not length or length < 0 then error("The saved page archive is invalid.") end
        offset = newline + 1
        local last = offset + length - 1
        if last > #data then error("The saved page archive is incomplete.") end
        pages[#pages + 1] = data:sub(offset, last)
        offset = last + 1
    end
    return pages
end

function Pdf.savePages(path, pages)
    local parts = { ARCHIVE_HEADER }
    for _, page in ipairs(pages) do
        parts[#parts + 1] = string.format("%012d\n", #page)
        parts[#parts + 1] = page
    end
    writeAtomically(path, table.concat(parts))
end

function Pdf.preparePages(png_pages)
    if #png_pages == 0 then error("Cannot create a PDF without pages.") end
    local images = {}
    for i, png in ipairs(png_pages) do
        images[i] = normalizePng(png)
    end
    return images
end

function Pdf.writePrepared(path, images)
    if #images == 0 then error("Cannot create a PDF without pages.") end
    local objects = {}
    objects[1] = "<< /Type /Catalog /Pages 2 0 R >>"
    local kids = {}
    for i, image in ipairs(images) do
        local page_id = 3 + (i - 1) * 3
        local image_id, content_id = page_id + 1, page_id + 2
        local page_width = image.width * 0.6
        local page_height = image.height * 0.6
        kids[#kids + 1] = string.format("%d 0 R", page_id)
        objects[page_id] = string.format(
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %.3f %.3f] "
                .. "/Resources << /XObject << /Im0 %d 0 R >> >> /Contents %d 0 R >>",
            page_width, page_height, image_id, content_id)
        objects[image_id] = string.format(
            "<< /Type /XObject /Subtype /Image /Width %d /Height %d "
                .. "/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode "
                .. "/Length %d >>\nstream\n%s\nendstream",
            image.width, image.height, #image.compressed, image.compressed)
        local content = string.format("q\n%.3f 0 0 %.3f 0 0 cm\n/Im0 Do\nQ\n",
            page_width, page_height)
        objects[content_id] = string.format("<< /Length %d >>\nstream\n%sendstream", #content, content)
    end
    objects[2] = string.format("<< /Type /Pages /Kids [%s] /Count %d >>", table.concat(kids, " "), #images)

    local chunks, offsets, position = { "%PDF-1.5\n%\226\227\207\211\n" }, {}, 0
    for _, chunk in ipairs(chunks) do position = position + #chunk end
    for id = 1, #objects do
        offsets[id] = position
        local object = string.format("%d 0 obj\n%s\nendobj\n", id, objects[id])
        chunks[#chunks + 1] = object
        position = position + #object
    end
    local xref_offset = position
    local xref = { string.format("xref\n0 %d\n0000000000 65535 f \n", #objects + 1) }
    for id = 1, #objects do
        xref[#xref + 1] = string.format("%010d 00000 n \n", offsets[id])
    end
    xref[#xref + 1] = string.format(
        "trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n",
        #objects + 1, xref_offset)
    chunks[#chunks + 1] = table.concat(xref)
    writeAtomically(path, table.concat(chunks))
end

function Pdf.write(path, png_pages)
    Pdf.writePrepared(path, Pdf.preparePages(png_pages))
end

function Pdf.readPng(path)
    return readFile(path)
end

return Pdf
