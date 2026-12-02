-- =============================================================================
-- Dynamic Tables Lua Filter
-- =============================================================================

local TAG = "dynamic-tables.lua"
local SCRIPT_DIR = (PANDOC_SCRIPT_FILE and PANDOC_SCRIPT_FILE:match("(.*[/\\])")) or ""

local U
do
    local orig_path = package.path
    package.path = SCRIPT_DIR .. "../?.lua;" .. orig_path
    local ok, mod = pcall(require, "shared-utils")
    package.path = orig_path
    if not ok then
        error(string.format("[%s] Error: Required module 'shared-utils.lua' not found: %s", TAG, tostring(mod)))
    end
    U = mod
end

local DEFAULTS = {
    searchable = true,
    sortable   = true,
    per_page   = 15,
    auto_type  = true,
    show_biblio = "hidden"
}

local BIBLIO_ATTRIBUTES = { expanded = " open", collapsed = "", hidden = " hidden" }

local has_dynamic_table = false
local has_table_math = false
local inspire_keys = {}
local inspire_keys_seen = {}
local table_bibliographies = {}

-- Percent-encodes URL query strings
local function url_encode(str)
    return (str:gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

-- Splits bare INSPIRE keys separated by commas or semicolons.
local function split_citation_keys(raw)
    local keys = {}
    for token in (raw or ""):gmatch("[^,;]+") do
        local key = U.trim(token)
        if key ~= "" then table.insert(keys, key) end
    end
    return keys
end

-- Records unique INSPIRE citation keys in initial CSV row order
local function register_inspire_key(key)
    if not inspire_keys_seen[key] then
        inspire_keys_seen[key] = true
        table.insert(inspire_keys, key)
    end
end

-- Indexes BibTeX entries by citation key using balanced-brace matching
local function index_bibtex_entries(raw_bib, entries_by_key)
    local pos, len = 1, #raw_bib
    while pos <= len do
        local start_idx, end_idx = raw_bib:find("@[%w_%-]+%s*%b{}", pos)
        if not start_idx then break end

        local entry_text = U.trim(raw_bib:sub(start_idx, end_idx))
        local entry_key = entry_text:match("^@[%w_%-]+%s*{%s*([^,%s]+)%s*,")
        if entry_key then
            entries_by_key[entry_key] = entry_text
        end
        pos = end_idx + 1
    end
end

-- Fetches the BibTeX records once per document, in batches.
local function fetch_inspire_entries(keys)

    local entries_by_key = {}
    local batch_size = 50

    -- Batch API requests to respect INSPIRE-HEP rate limits
    for i = 1, #keys, batch_size do
        local query_parts = {}
        local upper = math.min(i + batch_size - 1, #keys)
        for j = i, upper do
            table.insert(query_parts, 'texkey:"' .. keys[j] .. '"')
        end
        local query = table.concat(query_parts, " OR ")
        local api_url = "https://inspirehep.net/api/literature?q=" .. url_encode(query) .. "&size=" .. tostring(batch_size) .. "&format=bibtex"

        local ok, _, body = pcall(pandoc.mediabag.fetch, api_url)
        if ok and body and body:match("@%w+%s*{") then
            index_bibtex_entries(body, entries_by_key)
        else
            io.stderr:write(string.format("[%s] Warning: Failed to fetch INSPIRE BibTeX batch (%d-%d).\n", TAG, i, upper))
        end
    end

    return entries_by_key
end

local function render_citations(table_data, entries, meta, index)
    local records, keys_by_id = {}, {}
    local prefix = "dynamic-table-" .. index .. "-"
    for _, key in ipairs(table_data.keys) do
        if entries[key] then
            table.insert(records, entries[key])
            keys_by_id[prefix .. key] = key
        end
    end
    if #records == 0 then return {} end

    local references = pandoc.read(table.concat(records, "\n\n"), "bibtex").meta.references
    for _, reference in ipairs(references) do
        reference.id = prefix .. pandoc.utils.stringify(reference.id)
    end

    local cells = pandoc.Blocks{}
    for _, cell in ipairs(table_data.cells) do
        local inlines = pandoc.Inlines{}
        for i, key in ipairs(cell.keys) do
            if i > 1 then inlines:extend({pandoc.Str(","), pandoc.Space()}) end
            local label = pandoc.Str(key)
            local id = prefix .. key
            inlines:insert(keys_by_id[id] and pandoc.Cite({label}, {pandoc.Citation(id, "NormalCitation")}) or label)
        end
        cells:insert(pandoc.Div({pandoc.Plain(inlines)}, pandoc.Attr("", {}, {
            ["data-citation-cell"] = cell.id
        })))
    end

    local table_doc = pandoc.utils.citeproc(pandoc.Pandoc(cells, {
        references = references,
        ["link-citations"] = true,
        csl = meta.csl,
        lang = meta.lang,
        ["link-bibliography"] = meta["link-bibliography"]
    }))

    local bibliography, bibliography_index = table_doc.blocks:find_if(function(block)
        return block.t == "Div" and block.identifier == "refs"
    end)
    if not bibliography then return {} end
    table_doc.blocks:remove(bibliography_index)
    bibliography.identifier = ""

    -- Preserve citeproc's links and citation metadata while displaying only the key.
    table_doc = table_doc:walk({Cite = function(cite)
        local id = cite.citations[1].id
        local label = pandoc.Str(keys_by_id[id])
        local target
        cite:walk({Link = function(link)
            if link.target == "#ref-" .. id then target = link end
        end})
        if not target then return label end
        target.content = {label}
        target.attributes["data-tippy-popperoptions"] = '{"strategy":"fixed"}'
        cite.content = {target}
        return cite
    end})

    -- Quarto scans these links at page load. Tabulator moves the same nodes into cells.
    -- The raw HTML keeps this table's citations out of the main document's citeproc pass.
    return pandoc.RawBlock("html", table.concat({
        '<details class="dynamic-table-refs quarto-appendix-contents"' .. BIBLIO_ATTRIBUTES[table_data.show_biblio] .. '>',
        '<summary class="fw-semibold py-2">Table references</summary>',
        pandoc.write(pandoc.Pandoc({bibliography}), "html"),
        '<div class="dynamic-table-citations" hidden>',
        pandoc.write(pandoc.Pandoc(table_doc.blocks), "html"),
        '</div>',
        '</details>'
    }, "\n"))
end

-- Reports a malformed CSV record at its source line
local function csv_error(src, line, message)
    error(string.format("[%s] %s:%d: %s", TAG, src, line, message), 0)
end

-- Yields CSV records and their starting lines, including multiline quoted fields
local function csv_records(file, src)
    local lines = file:lines()
    local line_number = 0
    local function read_line()
        local line = lines()
        if line == nil then return end
        line_number = line_number + 1
        return (line:gsub("\r$", ""))
    end

    local function read_quoted_field(line, pos)
        local chunks, start_line = {}, line_number
        while true do
            local quote = line:find('"', pos, true)
            if not quote then
                chunks[#chunks + 1] = line:sub(pos) .. "\n"
                line = read_line()
                if not line then csv_error(src, start_line, "unterminated quoted field") end
                pos = 1
            elseif line:sub(quote + 1, quote + 1) == '"' then
                chunks[#chunks + 1] = line:sub(pos, quote)
                pos = quote + 2
            else
                chunks[#chunks + 1] = line:sub(pos, quote - 1)
                pos = line:match("^[ \t]*()", quote + 1)
                if pos <= #line and line:sub(pos, pos) ~= "," then
                    csv_error(src, line_number, "expected a comma or end of record after the closing quote")
                end
                return table.concat(chunks), line, pos
            end
        end
    end

    return function()
        local line
        repeat line = read_line() until not line or line:match("%S")
        if not line then return end

        local fields, pos, start_line = {}, 1, line_number
        while true do
            local value
            local quoted_start = line:match('^[ \t]*"()', pos)
            if quoted_start then
                value, line, pos = read_quoted_field(line, quoted_start)
            else
                local comma = line:find(",", pos, true) or #line + 1
                value = line:sub(pos, comma - 1)
                if value:find('"', 1, true) then
                    csv_error(src, line_number, "unexpected double quote in an unquoted field")
                end
                value = U.trim(value)
                pos = comma
            end
            fields[#fields + 1] = value
            if pos > #line then return fields, start_line end
            pos = pos + 1
        end
    end
end

-- Infers numeric vs string column type from non-empty cell values
local function auto_detect_column_type(rows, col_index)
    local has_numeric = false
    for _, r in ipairs(rows) do
        local val = U.trim(r["col_" .. tostring(col_index - 1)] or "")
        if val ~= "" then
            if not tonumber(val) then return "string" end
            has_numeric = true
        end
    end
    return has_numeric and "number" or "string"
end

-- Parses named dropdown choices and their alternative match values
local function parse_dropdown_choices(body, line)
    local choices = {}
    local function invalid()
        error(string.format("[%s] Expected dropdown(Label: value | alternative, ...) in '%s'", TAG, line), 0)
    end
    for choice in (body .. ","):gmatch("(.-),") do
        local label, raw_values = choice:match("^(.-):(.*)$")
        label = U.trim(label)
        if label == "" then invalid() end
        local values = {}
        for raw in (raw_values .. "|"):gmatch("(.-)|") do
            local value = U.trim(raw)
            if value == "" then invalid() end
            values[#values + 1] = value
        end
        choices[#choices + 1] = { label = label, values = values }
    end
    return choices
end

-- Parses per-column directives (header, unit conversions, dropdown choices, and formatting tags)
local function parse_column_rule(line)
    local col_idx = tonumber(line:match("^col%a*%s+(%d+)"))
    if not col_idx then return nil end
    local body = U.trim(line:match(":%s*(.*)$") or "")
    local rule = { index = col_idx }

    -- A quoted header can contain commas. Remove its entire option before splitting tags.
    local first, last, header = body:find('header%s*=%s*(%b"")%s*,?')
    if not first then
        first, last, header = body:find("header%s*=%s*(%b'')%s*,?")
    end
    if not first then
        first, last, header = body:find("header%s*=%s*([^,]*),?")
    end
    if first then
        local title = U.strip_quotes(U.trim(header))
        if title ~= "" then rule.header = title end
        body = body:sub(1, first - 1) .. body:sub(last + 1)
    end

    -- Extract unit conversion map
    local units_str = body:match("units%((.-)%)")
    if units_str then
        local map, units = {}, {}
        for pair in units_str:gmatch("[^,]+") do
            local u, f = pair:match("^%s*(.-)%s*:%s*([%d%.eE%-%+]+)%s*$")
            if u and f then map[u] = tonumber(f); table.insert(units, u) end
        end
        rule.units = units
        rule.map = map
        rule.type = "number"
        body = body:gsub("units%((.-)%)", "")
    end

    local dropdown_start, dropdown_end, dropdown = body:find("%f[%w]dropdown%s*(%b())")
    if dropdown then
        rule.dropdown = parse_dropdown_choices(dropdown:sub(2, -2), line)
        body = body:sub(1, dropdown_start - 1) .. body:sub(dropdown_end + 1)
    end
    if body:find("%f[%w]dropdown%s*%(") then
        error(string.format("[%s] Invalid dropdown configuration in '%s'", TAG, line), 0)
    end

    for tag in body:gmatch("[^,]+") do
        tag = U.trim(tag)
        if tag == "unsortable" then
            rule.sortable = false
        elseif tag == "sortable" then
            rule.sortable = true
        elseif tag == "dropdown" then
            rule.dropdown = rule.dropdown or true
        elseif tag == "string" then
            rule.type = "string"
        elseif tag == "number" then
            rule.type = "number"
        elseif tag == "latex" then
            rule.latex = true
        elseif tag == "latexnum" then
            rule.latexnum = true
            rule.latex = true
            rule.type = "number"
        elseif tag == "inspire" then
            rule.inspire = true
            rule.type = "string"
        end
    end

    return rule
end

-- Creates default table configuration options
local function default_table_options()
    return {
        searchable  = DEFAULTS.searchable,
        per_page    = DEFAULTS.per_page,
        sortable    = DEFAULTS.sortable,
        show_biblio = DEFAULTS.show_biblio
    }
end

-- Applies a key-value option to a table options object
local function apply_table_option(opts, key, val)
    key = U.trim(key):lower()
    val = U.trim(val)
    if val == "" then return end
    if key == "src" then opts.src = val
    elseif key == "searchable" then opts.searchable = val ~= "false"
    elseif key == "per-page" then opts.per_page = tonumber(val:match("^[+-]?%d+"))
    elseif key == "sortable" then opts.sortable = val ~= "false"
    elseif key == "show-biblio" then
        if not BIBLIO_ATTRIBUTES[val] then
            error(string.format("[%s] show-biblio must be 'expanded', 'collapsed', or 'hidden'", TAG), 0)
        end
        opts.show_biblio = val
    end
end

-- Builds the HTML mount container and optional bibliography placeholder for a CSV table
local function render_table(opts, columns_meta)
    local file <close> = U.open_data_file(opts.src, SCRIPT_DIR)
    if not file then
        error(string.format("[%s] Error: Cannot open CSV file at '%s'. Check file path.", TAG, opts.src))
    end

    local records = csv_records(file, opts.src)
    local headers = records()
    if not headers then return nil end

    local rows = {}
    for fields, line in records do
        if #fields ~= #headers then
            csv_error(opts.src, line, string.format("expected %d fields from the header, found %d", #headers, #fields))
        end
        local row = {id = #rows}
        for j, value in ipairs(fields) do
            row["col_" .. tostring(j - 1)] = value
        end
        rows[#rows + 1] = row
    end

    has_dynamic_table = true

    local meta_by_index = {}
    for _, m in ipairs(columns_meta or {}) do meta_by_index[m.index] = m end

    -- Resolve column types and collect INSPIRE citation keys
    local inspire_fields = {}
    local final_columns_meta = {}
    for j = 1, #headers do
        local idx = j - 1
        local col_rule = meta_by_index[idx] or { index = idx }

        if not col_rule.type and DEFAULTS.auto_type then
            col_rule.type = auto_detect_column_type(rows, j)
        end

        has_table_math = has_table_math or col_rule.latex == true

        if col_rule.inspire then
            table.insert(inspire_fields, "col_" .. tostring(idx))
        end

        table.insert(final_columns_meta, col_rule)
    end

    local html = string.format(
        '<div class="tabulator-container-wrap" data-headers="%s" data-rows="%s" data-columns="%s" data-searchable="%s" data-perpage="%s" data-sortable="%s"></div>',
        U.html_escape(pandoc.json.encode(headers)),
        U.html_escape(pandoc.json.encode(rows)),
        U.html_escape(pandoc.json.encode(final_columns_meta)),
        tostring(opts.searchable),
        tostring(opts.per_page),
        tostring(opts.sortable)
    )

    local table_block = pandoc.RawBlock("html", html)
    if #inspire_fields == 0 then return table_block end

    local keys, seen, cells = {}, {}, {}
    for row_index, row in ipairs(rows) do
        for _, field in ipairs(inspire_fields) do
            local cell_keys = split_citation_keys(row[field])
            if #cell_keys > 0 then
                table.insert(cells, {id = (row_index - 1) .. "-" .. field, keys = cell_keys})
            end
            for _, key in ipairs(cell_keys) do
                if not seen[key] and key:match("^[^%s@%[%]]+$") then
                    seen[key] = true
                    table.insert(keys, key)
                    register_inspire_key(key)
                end
            end
        end
    end
    if #keys == 0 then return table_block end

    table.insert(table_bibliographies, {keys = keys, cells = cells, show_biblio = opts.show_biblio})
    local marker = pandoc.Div({}, pandoc.Attr("", {}, {["dynamic-table-bibliography"] = tostring(#table_bibliographies)}))
    return {table_block, marker}
end

-- Pandoc filter hook for shorthand '!dynamic-table: path.csv' paragraphs
function Para(p)
    local src = U.directive(p, "dynamic-table")
    if not src then return nil end
    local opts = default_table_options()
    opts.src = src
    return render_table(opts, {})
end

-- Pandoc filter hook for literal table configuration blocks.
function CodeBlock(el)
    if not el.classes:includes("dynamic-table") then return nil end
    local opts = default_table_options()
    local columns_meta = {}

    for k, v in pairs(el.attributes) do
        apply_table_option(opts, k, v)
    end

    for _, line in ipairs(U.literal_lines(el.text)) do
        if not line:match("^#") then
            local key, val = line:match("^([%w_%-]+):%s*(.*)$")
            if key and val then
                apply_table_option(opts, key, val)
            elseif line:lower():match("^col") then
                local col_rule = parse_column_rule(line)
                if col_rule then table.insert(columns_meta, col_rule) end
            end
        end
    end

    return (opts.src and opts.src ~= "") and render_table(opts, columns_meta) or nil
end

-- Renders each table bibliography independently, then injects the shared client assets.
function Pandoc(doc)
    if #table_bibliographies > 0 then
        local entries = fetch_inspire_entries(inspire_keys)
        local meta = doc.meta
        -- Request Pandoc's citation styles for bibliographies emitted as raw HTML.
        if next(entries) and meta["csl-css"] == nil then meta["csl-css"] = true end
        doc = doc:walk({
            Div = function(div)
                local index = tonumber(div.attributes["dynamic-table-bibliography"])
                if index and table_bibliographies[index] then
                    return render_citations(table_bibliographies[index], entries, meta, index)
                end
            end
        })
        table_bibliographies = {}
        inspire_keys = {}
        inspire_keys_seen = {}
    end

    if has_dynamic_table then
        if has_table_math then
            U.ensure_quarto_math(doc)
        end
        U.inject_widget(doc, "dynamic-tables", SCRIPT_DIR, {
            shared = true,
            head = '<link rel="stylesheet" href="https://unpkg.com/tabulator-tables@5.5.2/dist/css/tabulator.min.css">',
            body_prefix = '<script src="https://unpkg.com/tabulator-tables@5.5.2/dist/js/tabulator.min.js"></script>'
        })
        has_dynamic_table = false
        has_table_math = false
    end
    return doc
end
