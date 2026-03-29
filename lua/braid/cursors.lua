-- braid/cursors.lua
-- Collaborative cursor display using the braid text-cursors protocol.
-- Subscribes to cursor updates, renders remote cursors as extmarks,
-- and broadcasts the local cursor position.

local M = {}

local CURSOR_NS = vim.api.nvim_create_namespace("braid_cursors")
local CONTENT_TYPE = "application/text-cursors+json"

-- Colors for remote cursors (cycle through these)
local CURSOR_COLORS = {
    { cursor = "#FF6B6B", selection = "#4D2020", name = "BraidCursor1" },
    { cursor = "#4ECDC4", selection = "#1A3D3A", name = "BraidCursor2" },
    { cursor = "#FFE66D", selection = "#4D4420", name = "BraidCursor3" },
    { cursor = "#A78BFA", selection = "#322A4D", name = "BraidCursor4" },
    { cursor = "#F97316", selection = "#4D2308", name = "BraidCursor5" },
    { cursor = "#EC4899", selection = "#4D1730", name = "BraidCursor6" },
}

local hl_initialized = false
local function ensure_highlights()
    if hl_initialized then return end
    hl_initialized = true
    for _, c in ipairs(CURSOR_COLORS) do
        vim.api.nvim_set_hl(0, c.name, { bg = c.cursor })
        vim.api.nvim_set_hl(0, c.name .. "Sel", { bg = c.selection })
    end
end

-- Convert a 0-based codepoint offset to (0-based row, 0-based col_bytes)
local function cp_to_rowcol(bufnr, cp_offset)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local cp = 0
    for row, line in ipairs(lines) do
        local i = 1
        while i <= #line do
            if cp == cp_offset then
                return row - 1, i - 1
            end
            local b = line:byte(i)
            if b < 0x80 then i = i + 1
            elseif b < 0xE0 then i = i + 2
            elseif b < 0xF0 then i = i + 3
            else i = i + 4 end
            cp = cp + 1
        end
        if cp == cp_offset then
            return row - 1, #line
        end
        cp = cp + 1 -- \n
    end
    local last_row = math.max(#lines - 1, 0)
    local last_col = #(lines[last_row + 1] or "")
    return last_row, last_col
end

-- Convert (0-based row, 0-based col_bytes) to 0-based codepoint offset
local function rowcol_to_cp(bufnr, row, col_bytes)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local cp = 0
    for r = 1, math.min(row, #lines - 1) do
        local line = lines[r]
        local i = 1
        while i <= #line do
            local b = line:byte(i)
            if b < 0x80 then i = i + 1
            elseif b < 0xE0 then i = i + 2
            elseif b < 0xF0 then i = i + 3
            else i = i + 4 end
            cp = cp + 1
        end
        cp = cp + 1 -- \n
    end
    if row < #lines then
        local line = lines[row + 1]
        local i = 1
        while i <= math.min(col_bytes, #line) do
            local b = line:byte(i)
            if b < 0x80 then i = i + 1
            elseif b < 0xE0 then i = i + 2
            elseif b < 0xF0 then i = i + 3
            else i = i + 4 end
            cp = cp + 1
        end
    end
    return cp
end

-- Transform a cursor position after a text edit
local function transform_pos(pos, del_start, del_len, ins_len)
    if del_len == 0 then
        if pos < del_start then return pos end
        return pos + ins_len
    end
    if pos <= del_start then return pos end
    if pos <= del_start + del_len then return del_start + ins_len end
    return pos - del_len + ins_len
end

-- Render remote cursors as extmarks
local function render_cursors(bufnr, remote_cursors, peer_colors)
    vim.api.nvim_buf_clear_namespace(bufnr, CURSOR_NS, 0, -1)
    local line_count = vim.api.nvim_buf_line_count(bufnr)

    for peer_id, selections in pairs(remote_cursors) do
        local color = peer_colors[peer_id]
        if not color then goto continue end

        for _, sel in ipairs(selections) do
            local from_row, from_col = cp_to_rowcol(bufnr, sel.from)
            local to_row, to_col = cp_to_rowcol(bufnr, sel.to)

            from_row = math.min(from_row, line_count - 1)
            to_row = math.min(to_row, line_count - 1)

            if sel.from == sel.to then
                -- Highlight the character at the cursor position with a background
                local line = vim.api.nvim_buf_get_lines(bufnr, from_row, from_row + 1, false)[1] or ""
                if from_col < #line then
                    -- Find the end of this character (handle multibyte)
                    local b = line:byte(from_col + 1)
                    local char_len = 1
                    if b and b >= 0xC0 and b < 0xE0 then char_len = 2
                    elseif b and b >= 0xE0 and b < 0xF0 then char_len = 3
                    elseif b and b >= 0xF0 then char_len = 4 end
                    pcall(vim.api.nvim_buf_set_extmark, bufnr, CURSOR_NS, from_row, from_col, {
                        end_col = from_col + char_len,
                        hl_group = color.name,
                    })
                else
                    -- Cursor is at end of line — use a virtual text block
                    pcall(vim.api.nvim_buf_set_extmark, bufnr, CURSOR_NS, from_row, from_col, {
                        virt_text = { { " ", color.name } },
                        virt_text_pos = "overlay",
                    })
                end
            else
                local r1, c1, r2, c2 = from_row, from_col, to_row, to_col
                if r1 > r2 or (r1 == r2 and c1 > c2) then
                    r1, c1, r2, c2 = r2, c2, r1, c1
                end
                pcall(vim.api.nvim_buf_set_extmark, bufnr, CURSOR_NS, r1, c1, {
                    end_row = r2,
                    end_col = c2,
                    hl_group = color.name .. "Sel",
                })
                -- Highlight the last character inside the selection at the cursor end.
                -- "to" is an edge position (after the last char), so step back one codepoint.
                -- For backward selections (from > to), the cursor end is the left side,
                -- so step forward would be wrong — we want the char just inside.
                local cursor_cp
                if sel.from < sel.to then
                    cursor_cp = sel.to - 1  -- forward: last char before right edge
                else
                    cursor_cp = sel.to      -- backward: first char after left edge
                end
                local cr, cc = cp_to_rowcol(bufnr, cursor_cp)
                cr = math.min(cr, line_count - 1)
                local cline = vim.api.nvim_buf_get_lines(bufnr, cr, cr + 1, false)[1] or ""
                if cc < #cline then
                    local cb = cline:byte(cc + 1)
                    local clen = 1
                    if cb and cb >= 0xC0 and cb < 0xE0 then clen = 2
                    elseif cb and cb >= 0xE0 and cb < 0xF0 then clen = 3
                    elseif cb and cb >= 0xF0 then clen = 4 end
                    pcall(vim.api.nvim_buf_set_extmark, bufnr, CURSOR_NS, cr, cc, {
                        end_col = cc + clen,
                        hl_group = color.name,
                    })
                else
                    pcall(vim.api.nvim_buf_set_extmark, bufnr, CURSOR_NS, cr, cc, {
                        virt_text = { { " ", color.name } },
                        virt_text_pos = "overlay",
                    })
                end
            end
        end
        ::continue::
    end
end

-- Check if the server supports cursors via HEAD probe
local function probe_cursors(url, callback)
    -- Use -sS -X HEAD and capture headers + write-out on separate lines
    local curl_args = {
        "curl", "-sS", "-X", "HEAD",
        "-H", "Accept: " .. CONTENT_TYPE,
        "-w", "\n%{http_code}\n%{content_type}",
        url,
    }
    vim.fn.jobstart(curl_args, {
        on_stdout = function(_, data)
            -- The last meaningful lines from -w are: http_code, content_type
            local all = table.concat(data, "\n")
            local code, ct
            -- Walk lines from the end to find the -w output
            local lines = vim.split(all, "\n", { trimempty = false })
            for i = #lines, 1, -1 do
                local line = vim.trim(lines[i])
                if not ct and line ~= "" then
                    ct = line
                elseif ct and not code and line:match("^%d+$") then
                    code = line
                    break
                end
            end
            vim.schedule(function()
                local supported = (code == "200") and ct and ct:find("text%-cursors", 1, false)
                callback(supported and true or false)
            end)
        end,
        on_exit = function(_, exit_code)
            if exit_code ~= 0 then
                vim.schedule(function() callback(false) end)
            end
        end,
    })
end

-- Cursor protocol client (no UI). Subscribes for cursor updates,
-- tracks remote cursors, and provides a method to send cursor PUTs.
-- Used by both the plugin (M.start) and the test controller.
function M.client(url, peer, opts)
    local http = require("braid.http")
    opts = opts or {}
    local on_update = opts.on_update or function() end

    local remote_cursors = {}   -- peer_id -> [{from, to}]
    local last_sent = nil
    local aborted = false

    local function handle_update(update)
        if aborted then return end

        if update.patches and #update.patches > 0 then
            for _, patch in ipairs(update.patches) do
                local peer_id = type(patch.range) == "string" and patch.range or nil
                if peer_id then
                    if patch.content == "" then
                        remote_cursors[peer_id] = nil
                    else
                        local ok, sels = pcall(vim.json.decode, patch.content)
                        if ok and type(sels) == "table" and peer_id ~= peer then
                            remote_cursors[peer_id] = sels
                        end
                    end
                end
            end
        elseif update.body then
            if update.body ~= "" then
                local ok, data = pcall(vim.json.decode, update.body)
                if ok and type(data) == "table" then
                    remote_cursors = {}
                    for pid, sels in pairs(data) do
                        if pid ~= peer and type(sels) == "table" then
                            remote_cursors[pid] = sels
                        end
                    end
                end
            end
        end

        on_update(remote_cursors)
    end

    local subscription = http.subscribe(url, {
        accept = CONTENT_TYPE,
        peer = peer,
        heartbeats = 10,
        on_update = handle_update,
        on_disconnect = function()
            last_sent = nil
        end,
        on_online = function() end,
        on_error = function() end,
    })

    return {
        get_cursors = function() return remote_cursors end,

        set_cursor = function(selections)
            if aborted then return end
            local encoded = vim.json.encode(selections)
            if encoded == last_sent then return end
            last_sent = encoded
            http.put_raw(url, {
                headers = {
                    "Content-Type: " .. CONTENT_TYPE,
                    'Content-Range: json ["' .. peer .. '"]',
                    "Peer: " .. peer,
                },
                body = encoded,
            })
        end,

        transform = function(patches)
            for _, cursor_sels in pairs(remote_cursors) do
                for _, sel in ipairs(cursor_sels) do
                    for _, patch in ipairs(patches) do
                        local del_start = patch.range[1]
                        local del_len = patch.range[2] - patch.range[1]
                        local ins_len = 0
                        local pi = 1
                        while pi <= #patch.content do
                            local b = patch.content:byte(pi)
                            if b < 0x80 then pi = pi + 1
                            elseif b < 0xE0 then pi = pi + 2
                            elseif b < 0xF0 then pi = pi + 3
                            else pi = pi + 4 end
                            ins_len = ins_len + 1
                        end
                        sel.from = transform_pos(sel.from, del_start, del_len, ins_len)
                        sel.to = transform_pos(sel.to, del_start, del_len, ins_len)
                    end
                end
            end
        end,

        abort = function()
            aborted = true
            if subscription then subscription.abort() end
        end,
    }
end

-- Start cursor collaboration for a session (with neovim UI).
function M.start(session, peer)
    ensure_highlights()

    local url = session.url
    local bufnr = session.bufnr
    local peer_colors = {}
    local color_idx = 0
    local cursor_timer = nil

    local function assign_color(peer_id)
        if not peer_colors[peer_id] then
            color_idx = color_idx + 1
            peer_colors[peer_id] = CURSOR_COLORS[((color_idx - 1) % #CURSOR_COLORS) + 1]
        end
        return peer_colors[peer_id]
    end

    local cursor_client = M.client(url, peer, {
        on_update = function(remote_cursors)
            if not vim.api.nvim_buf_is_valid(bufnr) then return end
            for pid, _ in pairs(remote_cursors) do
                assign_color(pid)
            end
            render_cursors(bufnr, remote_cursors, peer_colors)
        end,
    })

    -- Send local cursor position
    local function send_cursor()
        if not vim.api.nvim_buf_is_valid(bufnr) then return end
        if vim.api.nvim_get_current_buf() ~= bufnr then return end

        local sel = M.compute_selection(bufnr)
        cursor_client.set_cursor({ sel })
    end

    -- Broadcast on cursor movement
    local augroup = vim.api.nvim_create_augroup("BraidCursors_" .. bufnr, { clear = true })
    vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "ModeChanged" }, {
        group = augroup,
        buffer = bufnr,
        callback = function()
            if cursor_timer then vim.fn.timer_stop(cursor_timer) end
            cursor_timer = vim.fn.timer_start(50, function()
                vim.schedule(send_cursor)
            end)
        end,
    })

    -- Transform remote cursors when text patches arrive
    session.transform_cursors = function(patches)
        cursor_client.transform(patches)
        if vim.api.nvim_buf_is_valid(bufnr) then
            vim.schedule(function()
                local remote_cursors = cursor_client.get_cursors()
                render_cursors(bufnr, remote_cursors, peer_colors)
            end)
        end
    end

    return {
        stop = function()
            cursor_client.abort()
            if cursor_timer then
                vim.fn.timer_stop(cursor_timer)
            end
            pcall(vim.api.nvim_del_augroup_by_id, augroup)
            if vim.api.nvim_buf_is_valid(bufnr) then
                vim.api.nvim_buf_clear_namespace(bufnr, CURSOR_NS, 0, -1)
            end
        end,
    }
end

M.probe = probe_cursors
M.cp_to_rowcol = cp_to_rowcol

-- Compute the current selection for testing purposes.
-- Returns the {from, to} that send_cursor would transmit.
function M.compute_selection(bufnr)
    local cursor = vim.api.nvim_win_get_cursor(0)
    local row = cursor[1] - 1
    local col = cursor[2]

    local mode = vim.fn.mode()

    if mode:find("[vV\22]") then
        local vs = vim.fn.getpos("v")
        local ve = vim.fn.getpos(".")
        local from_cp = rowcol_to_cp(bufnr, vs[2] - 1, vs[3] - 1)
        local to_cp = rowcol_to_cp(bufnr, ve[2] - 1, ve[3] - 1)
        -- Visual mode includes the character under both endpoints.
        -- "from" is the anchor (v mark), "to" is the cursor (. mark).
        -- Bump the anchor side +1 to include the char under it.
        -- from > to is valid (backward selection per the cursors spec).
        if from_cp <= to_cp then
            to_cp = to_cp + 1
        else
            from_cp = from_cp + 1
        end
        return { from = from_cp, to = to_cp }
    else
        local cp = rowcol_to_cp(bufnr, row, col)
        return { from = cp, to = cp }
    end
end

return M
