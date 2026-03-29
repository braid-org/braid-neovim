-- braid-fuzz test controller for braid-neovim.
--
-- Implements the braid-fuzz JSON-lines protocol over stdin/stdout,
-- driving the simpleton client and raw braid HTTP in headless neovim.
--
-- Usage with braid-fuzz:
--   braid-fuzz "nvim --headless --cmd 'set rtp+=.' -l test/controller.lua" simpleton

local braid = require("braid")
local http = require("braid.http")
local cursors = require("braid.cursors")

local bufnr = nil        -- the neovim buffer used for text sync
local client_url = nil    -- full URL passed to sync-text
local pending_puts = 0
local ack_waiters = {}

-- Raw fetch state for open-http/close-http commands
local current_fetch = nil  -- { abort_fn }

-- Cursor state for connect-cursors/set-cursor/get-cursors commands
local cursor_client = nil

local function reply(id, data)
    data = data or {}
    data.id = id
    data.ok = true
    io.stdout:write(vim.json.encode(data) .. "\n")
    io.stdout:flush()
end

local function reply_error(id, msg)
    io.stdout:write(vim.json.encode({ id = id, error = msg }) .. "\n")
    io.stdout:flush()
end

-- Push an unsolicited event to stdout (no id)
local function push_event(event_type, data)
    io.stdout:write(vim.json.encode({ event = event_type, data = data }) .. "\n")
    io.stdout:flush()
end

local function handle(msg)
    local cmd = msg.cmd

    if cmd == "hello" then
        reply(msg.id)

    elseif cmd == "sync-text" then
        client_url = msg.url
        pending_puts = 0
        ack_waiters = {}

        -- Create a real neovim buffer and connect using the plugin
        bufnr = vim.api.nvim_create_buf(true, true)
        vim.api.nvim_set_current_buf(bufnr)

        braid.connect(msg.url, {
            debounce_ms = 0,
            skip_cursors = true,
            on_ack = function()
                pending_puts = pending_puts - 1
                if pending_puts <= 0 then
                    pending_puts = 0
                    local waiters = ack_waiters
                    ack_waiters = {}
                    for _, w in ipairs(waiters) do w() end
                end
            end,
        })
        reply(msg.id)

    elseif cmd == "edit" then
        local pos = msg.pos or 0
        local len = msg.len or 0
        local text = msg.text or ""

        -- Modify the real neovim buffer as a local edit.
        -- on_bytes fires → changed() is called → simpleton sends a PUT.
        local buf_text = braid.get_buffer_text(bufnr)
        local simpleton = require("braid.simpleton")
        local byte_start = simpleton.codepoint_to_byte(buf_text, pos)
        local byte_end = simpleton.codepoint_to_byte(buf_text, pos + len)
        local new_text = buf_text:sub(1, byte_start) .. text .. buf_text:sub(byte_end + 1)
        local lines = vim.split(new_text, "\n", { plain = true })
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
        pending_puts = pending_puts + 1
        reply(msg.id)

    elseif cmd == "send-text" then
        reply(msg.id, { state = bufnr and braid.get_buffer_text(bufnr) or "" })

    elseif cmd == "ack" then
        if pending_puts <= 0 then
            reply(msg.id)
        else
            table.insert(ack_waiters, function() reply(msg.id) end)
        end

    elseif cmd == "end-sync" then
        if bufnr then
            braid.disconnect(bufnr)
            bufnr = nil
        end
        reply(msg.id)

    elseif cmd == "kill-put" then
        reply(msg.id)

    -- ── Raw braid_fetch commands (for http/subscription/reliable-updates tests) ──

    elseif cmd == "open-http" then
        local method = (msg.method or "GET"):upper()

        if method == "PUT" then
            -- Build patches from msg.patches
            local patches = {}
            if msg.patches then
                for _, p in ipairs(msg.patches) do
                    -- Parse range string "[start:end]" to numeric
                    local s, e = p.range:match("%[(%d+):(%d+)%]")
                    table.insert(patches, {
                        unit = p.unit or "text",
                        range = { tonumber(s), tonumber(e) },
                        content = p.content,
                    })
                end
            end

            -- Build version/parents arrays
            local version = msg.version or {}
            local parents = msg.parents or {}

            -- Send the PUT
            http.put(msg.url, {
                version = version,
                parents = parents,
                patches = patches,
                peer = msg.peer or "",
                merge_type = "simpleton",
            }, function(ok, err)
                if ok then
                    push_event("ack", { status = 200 })
                else
                    push_event("error", { message = err or "PUT failed" })
                end
            end)

            reply(msg.id)

        else
            -- GET with subscribe
            local extra_headers = msg.headers or {}

            -- Build subscription options
            local sub_opts = {
                peer = msg.peer or "",
                merge_type = extra_headers["Merge-Type"] or "simpleton",
                on_online = function() end,
                on_error = function(e)
                    push_event("error", { message = tostring(e) })
                end,
                on_update = function(update)
                    local item = {
                        version = update.version or vim.NIL,
                        parents = update.parents or vim.NIL,
                    }
                    if update.patches then
                        item.patches = {}
                        for _, p in ipairs(update.patches) do
                            table.insert(item.patches, {
                                range = p.range,
                                content = p.content,
                                unit = p.unit or vim.NIL,
                            })
                        end
                    end
                    if update.body ~= nil then
                        item.body = update.body
                    end
                    if update.extra_headers and next(update.extra_headers) then
                        item.extra_headers = update.extra_headers
                    end
                    push_event("update", item)
                end,
            }

            -- Handle Parents from headers
            if extra_headers["Parents"] then
                local parent_versions = {}
                for v in extra_headers["Parents"]:gmatch('"([^"]*)"') do
                    table.insert(parent_versions, v)
                end
                if #parent_versions > 0 then
                    sub_opts.parents = function() return parent_versions end
                end
            end

            -- Handle heartbeats
            if msg.heartbeats then
                -- heartbeats are handled via the Heartbeats header in http.subscribe
                -- We pass them as part of the subscribe options
                sub_opts.heartbeats = msg.heartbeats
            end

            local sub = http.subscribe(msg.url, sub_opts)
            current_fetch = { abort_fn = function() sub.abort() end }

            reply(msg.id)
        end

    elseif cmd == "close-http" then
        if current_fetch then
            current_fetch.abort_fn()
            current_fetch = nil
        end
        reply(msg.id)

    -- ── Cursor commands ──

    elseif cmd == "connect-cursors" then
        local doc = msg.doc or ""
        local cursor_url
        if doc:match("^http") then
            cursor_url = doc
        elseif client_url then
            local base = client_url:match("^(https?://[^/]+)")
            cursor_url = base and (base .. doc) or doc
        else
            cursor_url = doc
        end
        local session = bufnr and braid.sessions[bufnr]
        local cursor_peer = session and session.client and session.client.get_peer()
            or string.format("%x%x", math.random(0, 0x7FFFFFFF), math.random(0, 0x7FFFFFFF))

        if cursor_client then cursor_client.abort() end

        cursor_client = cursors.client(cursor_url, cursor_peer)
        reply(msg.id)

    elseif cmd == "set-cursor" then
        local pos = msg.pos or 0
        local end_pos = msg["end"] or pos

        if pos == end_pos then
            -- Simple cursor (no selection) — pass through directly
            cursor_client.set_cursor({ { from = pos, to = pos } })
        else
            -- Selection: map edge positions to neovim character positions,
            -- enter visual mode, and use compute_selection to convert back.
            -- This exercises the same code path as real interactive use.
            --
            -- Edge positions are between characters:
            --   a  b  c  d  e  f  g  h  i  j
            --  0  1  2  3  4  5  6  7  8  9  10
            --
            -- Backward (pos=7, end=2): selects chars 2-6 ("cdefg")
            --   anchor char = pos-1 = 6 ('g'), cursor char = end = 2 ('c')
            -- Forward (pos=2, end=7): selects chars 2-6 ("cdefg")
            --   anchor char = pos = 2 ('c'), cursor char = end-1 = 6 ('g')
            local anchor_cp, cursor_cp
            if pos > end_pos then
                -- backward
                anchor_cp = pos - 1
                cursor_cp = end_pos
            else
                -- forward
                anchor_cp = pos
                cursor_cp = end_pos - 1
            end

            vim.api.nvim_set_current_buf(bufnr)

            vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)

            local r1, c1 = cursors.cp_to_rowcol(bufnr, anchor_cp)
            local r2, c2 = cursors.cp_to_rowcol(bufnr, cursor_cp)
            vim.api.nvim_win_set_cursor(0, { r1 + 1, c1 })
            vim.api.nvim_feedkeys("v", "nx", false)
            vim.api.nvim_win_set_cursor(0, { r2 + 1, c2 })

            local sel = cursors.compute_selection(bufnr)

            vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)

            cursor_client.set_cursor({ sel })
        end
        reply(msg.id)

    elseif cmd == "get-cursors" then
        reply(msg.id, { cursors = cursor_client and cursor_client.get_cursors() or {} })

    elseif cmd == "results" then
        reply(msg.id)
        if bufnr then pcall(function() braid.disconnect(bufnr) end) end
        if current_fetch then pcall(function() current_fetch.abort_fn() end) end
        if cursor_client then cursor_client.abort() end
        vim.defer_fn(function() os.exit(0) end, 200)

    else
        reply_error(msg.id, "unknown command: " .. tostring(cmd))
    end
end

-- Async stdin reading using vim.uv (libuv).
local stdin = vim.uv.new_pipe(false)
stdin:open(0) -- fd 0 = stdin

local line_buf = ""

stdin:read_start(function(err, data)
    if err then
        io.stderr:write("stdin error: " .. tostring(err) .. "\n")
        return
    end
    if data == nil then
        vim.schedule(function()
            if client then pcall(function() client.abort() end) end
            if current_fetch then pcall(function() current_fetch.abort_fn() end) end
            os.exit(0)
        end)
        return
    end

    line_buf = line_buf .. data
    while true do
        local nl = line_buf:find("\n")
        if not nl then break end
        local line = line_buf:sub(1, nl - 1)
        line_buf = line_buf:sub(nl + 1)
        if line:sub(-1) == "\r" then line = line:sub(1, -2) end
        line = vim.trim(line)
        if line ~= "" then
            vim.schedule(function()
                local ok, msg_or_err = pcall(vim.json.decode, line)
                if ok then
                    handle(msg_or_err)
                else
                    io.stderr:write("parse error: " .. tostring(msg_or_err) .. "\n")
                    io.stderr:flush()
                end
            end)
        end
    end
end)

vim.wait(math.huge, function() return false end)
