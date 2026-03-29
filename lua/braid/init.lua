-- braid/init.lua
-- Neovim plugin for collaborative text editing via the Braid/Simpleton protocol.
--
-- Usage:
--   :BraidOpen http://localhost:4000/my-document
--   Close the buffer to disconnect.

local simpleton = require("braid.simpleton")
local cursors = require("braid.cursors")

local M = {}

-- Active sessions keyed by buffer number
M.sessions = {}

-- Get buffer text as a single string
local function get_buffer_text(bufnr)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    return table.concat(lines, "\n")
end

-- Set buffer text from a single string, preserving cursor position
local function set_buffer_text(bufnr, text)
    local lines = vim.split(text, "\n", { plain = true })
    -- Temporarily detach to avoid triggering on_bytes during our own update
    local session = M.sessions[bufnr]
    if session then session.applying_remote = true end
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    if session then session.applying_remote = false end
end

-- Apply codepoint-offset patches to a neovim buffer
local function apply_patches_to_buffer(bufnr, patches)
    local session = M.sessions[bufnr]
    if session then session.applying_remote = true end

    local text = get_buffer_text(bufnr)
    local offset = 0

    for _, patch in ipairs(patches) do
        -- Convert codepoint offsets to byte offsets in current text
        local cp_start = patch.range[1]
        local cp_end = patch.range[2]

        -- Walk codepoints to find byte positions
        local function cp_to_byte(str, cp)
            local c = 0
            local i = 1
            while c < cp and i <= #str do
                local b = str:byte(i)
                if b < 0x80 then i = i + 1
                elseif b < 0xE0 then i = i + 2
                elseif b < 0xF0 then i = i + 3
                else i = i + 4 end
                c = c + 1
            end
            return i - 1
        end

        local byte_start = cp_to_byte(text, cp_start + offset)
        local byte_end = cp_to_byte(text, cp_end + offset)

        text = text:sub(1, byte_start) .. patch.content .. text:sub(byte_end + 1)

        local deleted_cps = cp_end - cp_start
        local inserted_cps = 0
        local pi = 1
        while pi <= #patch.content do
            local b = patch.content:byte(pi)
            if b < 0x80 then pi = pi + 1
            elseif b < 0xE0 then pi = pi + 2
            elseif b < 0xF0 then pi = pi + 3
            else pi = pi + 4 end
            inserted_cps = inserted_cps + 1
        end
        offset = offset + inserted_cps - deleted_cps
    end

    -- Set the whole buffer at once
    local lines = vim.split(text, "\n", { plain = true })
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)

    if session then session.applying_remote = false end
end

-- Connect the current buffer to a braid URL
function M.connect(url, opts)
    opts = opts or {}
    local bufnr = vim.api.nvim_get_current_buf()

    -- Force unix fileformat so \r is preserved as literal ^M in the buffer,
    -- not silently stripped by dos mode.
    vim.bo[bufnr].fileformat = "unix"

    -- Disconnect if already connected
    if M.sessions[bufnr] then
        M.disconnect(bufnr)
    end

    local session = {
        url = url,
        bufnr = bufnr,
        client = nil,
        applying_remote = false,
        change_timer = nil,
        cursor_handle = nil,
        transform_cursors = nil,  -- set by cursors.start()
    }

    M.sessions[bufnr] = session

    -- Create simpleton client
    session.client = simpleton.client(url, {
        get_state = function()
            return get_buffer_text(bufnr)
        end,

        on_patches = function(patches)
            apply_patches_to_buffer(bufnr, patches)
            if session.transform_cursors then
                session.transform_cursors(patches)
            end
        end,

        on_state = function(state)
            -- on_patches handles the update; on_state is called after
            -- for bookkeeping. We only use it if on_patches wasn't provided.
        end,

        on_error = function(err)
            vim.schedule(function()
                vim.notify("[braid] Error: " .. tostring(err), vim.log.levels.ERROR)
            end)
        end,

        on_online = function(is_online)
        end,

        on_ack = opts.on_ack or function() end,
    })

    -- Start collaborative cursors (if server supports them)
    if not opts.skip_cursors then
        local peer = session.client.get_peer()
        cursors.probe(url, function(supported)
            if supported and M.sessions[bufnr] then
                session.cursor_handle = cursors.start(session, peer)
            end
        end)
    end

    -- Debounce timer for batching rapid edits
    local debounce_ms = opts.debounce_ms or 50

    -- Watch for buffer changes
    vim.api.nvim_buf_attach(bufnr, false, {
        on_bytes = function(_, buf, _, start_row, start_col, byte_offset,
                            old_end_row, old_end_col, old_end_byte,
                            new_end_row, new_end_col, new_end_byte)
            local s = M.sessions[buf]
            if not s or s.applying_remote then return end

            -- on_bytes runs in a fast event context where most vim API
            -- calls are forbidden. Defer everything to the main loop.
            vim.schedule(function()
                if not s.client then return end
                if s.change_timer then
                    vim.fn.timer_stop(s.change_timer)
                end
                s.change_timer = vim.fn.timer_start(debounce_ms, function()
                    vim.schedule(function()
                        if s.client then
                            s.client.changed()
                        end
                    end)
                end)
            end)
        end,

        on_detach = function(_, buf)
            M.disconnect(buf)
        end,
    })

end

-- Disconnect a buffer
function M.disconnect(bufnr)
    bufnr = bufnr or vim.api.nvim_get_current_buf()
    local session = M.sessions[bufnr]
    if not session then return end

    if session.change_timer then
        vim.fn.timer_stop(session.change_timer)
    end
    if session.cursor_handle then
        session.cursor_handle.stop()
    end
    if session.client then
        session.client.abort()
    end

    M.sessions[bufnr] = nil
end

-- Exposed for test controller
M.get_buffer_text = get_buffer_text
M.apply_patches_to_buffer = apply_patches_to_buffer

-- Setup function for lazy.nvim / packer / etc.
function M.setup(opts)
    opts = opts or {}

    vim.api.nvim_create_user_command("BraidOpen", function(cmd)
        if cmd.args == "" then
            vim.notify("[braid] Usage: :BraidOpen <url>", vim.log.levels.ERROR)
            return
        end
        M.connect(cmd.args, opts)
    end, {
        nargs = 1,
        desc = "Connect current buffer to a Braid collaborative editing URL",
    })
end

return M
