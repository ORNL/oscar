-- Pandoc's pipe-table default can allocate uneven or unwrapped column widths
-- that extend past the PDF page boundary. Give every documentation table
-- explicit relative widths so Typst wraps prose cleanly in all 11 locales while
-- keeping labels and numeric defaults readable.

local widths_by_count = {
  [2] = { 0.34, 0.66 },
  [3] = { 0.31, 0.15, 0.54 },
  [4] = { 0.22, 0.18, 0.18, 0.42 },
}

local mono_font_stack = '("Noto Sans Mono", "Noto Sans", "Noto Sans CJK SC", "Noto Sans Devanagari", "Noto Sans Bengali", "Noto Naskh Arabic")'

local function first_header(table_block)
  if not table_block.head or not table_block.head.rows[1] then
    return ""
  end
  local cell = table_block.head.rows[1].cells[1]
  return cell and pandoc.text.lower(pandoc.utils.stringify(cell.contents)) or ""
end

local function escape_typst_string(text)
  return (text:gsub("\\", "\\\\"):gsub('"', '\\"'))
end

local function add_slash_breaks(inline)
  if not inline.text:find("/", 1, true) then
    return nil
  end

  local result = {}
  local start = 1
  while true do
    local position = inline.text:find("/", start, true)
    if not position then
      if start <= #inline.text then
        table.insert(result, pandoc.Str(inline.text:sub(start)))
      end
      break
    end
    table.insert(result, pandoc.Str(inline.text:sub(start, position)))
    -- Zero-width spacing break point in Typst (emits ZERO U+200B characters
    -- into the PDF text layer so pdftotext and copy/paste stay exact).
    table.insert(result, pandoc.RawInline("typst", "#h(0pt)"))
    start = position + 1
  end
  return result
end

-- Long slash-separated phrases occur in prose, paths, and localized labels.
-- Allow Typst to wrap after "/" without injecting U+200B into the text layer.
function Str(inline)
  return add_slash_breaks(inline)
end

-- Inline code spans containing long paths, URLs, or snake_case/kebab-case
-- tokens inside narrow table cells need clean break points without inserting
-- U+200B characters into the PDF text layer, and must stay LTR even inside
-- RTL (Arabic/Urdu) manuals while preserving non-ASCII fallback glyphs.
function Code(inline)
  local text = inline.text
  if #text < 18 or not text:find("[/_=&?-]") then
    return nil
  end

  local pieces = {}
  local idx = 1
  local len = #text
  while idx <= len do
    local next_pos = text:find("[/_=&?-]", idx)
    if not next_pos then
      table.insert(pieces, string.format('#("%s")', escape_typst_string(text:sub(idx))))
      break
    end
    table.insert(pieces, string.format('#("%s")', escape_typst_string(text:sub(idx, next_pos))))
    idx = next_pos + 1
  end

  -- Render each segment in the monospace fallback stack joined by #h(0pt)
  -- break opportunities so long tokens wrap cleanly with zero U+200B.
  local expr = "#text(font: " .. mono_font_stack .. ", size: 8.6pt, dir: ltr)["
    .. table.concat(pieces, "#h(0pt)")
    .. "]"
  return pandoc.RawInline("typst", expr)
end

-- Clamp embedded screenshots to <=100% line width and <=70% page height via
-- the template's oscar-image helper without ever upscaling small PNGs.
function Image(img)
  local src = escape_typst_string(img.src or "")
  local alt_text = pandoc.utils.stringify(img.caption or {})
  if alt_text ~= "" then
    return pandoc.RawInline(
      "typst",
      string.format('#oscar-image("%s", alt: "%s")', src, escape_typst_string(alt_text))
    )
  end
  return pandoc.RawInline("typst", string.format('#oscar-image("%s")', src))
end

function Table(table_block)
  local count = #table_block.colspecs
  local widths = widths_by_count[count]

  if count == 2 then
    local header = first_header(table_block)
    if header == "symptom" or header == "síntoma" or
       header == "symptôme" or header == "σύμπτωμα" or
       header == "sintoma" or header == "симптом" or
       header == "故障现象" or header == "लक्षण" or
       header == "উপসর্গ" or header == "العَرَض" or
       header:find("علامت", 1, true) then
      widths = { 0.43, 0.57 }
    elseif header == "group" or header == "grupo" or
           header == "groupe" or header == "ομάδα" or
           header == "группа" or header == "分组" or
           header == "समूह" or header == "গ্রুপ" or
           header == "المجموعة" or header == "گروپ" then
      widths = { 0.24, 0.76 }
    elseif header:find("type", 1, true) or
           header:find("tipo", 1, true) or
           header:find("τύπος", 1, true) or
           header:find("тип", 1, true) or
           header:find("类型", 1, true) or
           header:find("प्रकार", 1, true) or
           header:find("ধরন", 1, true) or
           header:find("نوع", 1, true) or
           header:find("قسم", 1, true) then
      widths = { 0.22, 0.78 }
    end
  end

  if not widths then
    widths = {}
    for index = 1, count do
      widths[index] = 1 / count
    end
  end

  for index, colspec in ipairs(table_block.colspecs) do
    table_block.colspecs[index] = { colspec[1], widths[index] }
  end

  return table_block
end

-- CSV schemas are long by design (up to 286 chars/line) and contain no spaces
-- where Typst can wrap. Split each record on commas and join with #h(0pt)
-- inside a breakable, strictly LTR monospace block so every record wraps
-- cleanly inside the 0.72in page margins with ZERO U+200B characters and
-- preserved left-to-right column order in Arabic/Urdu manuals.
function CodeBlock(block)
  local is_csv = false
  for _, class_name in ipairs(block.classes) do
    if class_name == "csv" then
      is_csv = true
      break
    end
  end
  if not is_csv then
    return nil
  end

  local lines = {}
  for line in (block.text .. "\n"):gmatch("(.-)\n") do
    if line ~= "" then
      local fields = {}
      local start = 1
      while true do
        local comma = line:find(",", start, true)
        if not comma then
          local seg = line:sub(start)
          if seg ~= "" then
            table.insert(fields, string.format('#box[#("%s")]', escape_typst_string(seg)))
          end
          break
        end
        local seg = line:sub(start, comma)
        table.insert(fields, string.format('#box[#("%s")]#h(0pt)', escape_typst_string(seg)))
        start = comma + 1
      end
      table.insert(lines, "  " .. table.concat(fields, "") .. "\\")
    end
  end

  local typst_block = table.concat({
    '#block(fill: rgb("#F6F8FA"), stroke: 0.45pt + rgb("#CFD8DC"), inset: 7pt, radius: 3pt, width: 100%, breakable: true)[',
    '  #set text(font: ' .. mono_font_stack .. ', size: 8.0pt, fill: rgb("#263238"), dir: ltr)',
    '  #set par(justify: false, leading: 0.52em, spacing: 0.35em)',
    '  #set align(left)',
    table.concat(lines, "\n"),
    "]",
  }, "\n")

  return pandoc.RawBlock("typst", typst_block)
end
