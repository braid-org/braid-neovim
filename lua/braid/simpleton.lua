-- braid/simpleton.lua
-- Simpleton client algorithm for collaborative text editing.
-- Faithful port of the reference JS simpleton-sync.js implementation.

local http = require("braid.http")

local M = {}

-- Simple diff: find common prefix and suffix, return the changed range.
-- Returns byte-indexed range for Lua strings.
-- Advances by whole UTF-8 characters to avoid splitting multi-byte codepoints.
local function simple_diff(old_str, new_str)
    -- Prefix: advance by whole UTF-8 characters
    local prefix_len = 0
    local min_len = math.min(#old_str, #new_str)
    while prefix_len < min_len do
        local b = old_str:byte(prefix_len + 1)
        local char_len = 1
        if b >= 0xF0 then char_len = 4
        elseif b >= 0xE0 then char_len = 3
        elseif b >= 0xC0 then char_len = 2 end

        if prefix_len + char_len > min_len then break end
        if old_str:sub(prefix_len + 1, prefix_len + char_len) ~=
           new_str:sub(prefix_len + 1, prefix_len + char_len) then break end
        prefix_len = prefix_len + char_len
    end

    -- Suffix: advance backward by whole UTF-8 characters
    local suffix_len = 0
    min_len = math.min(#old_str, #new_str) - prefix_len
    while suffix_len < min_len do
        -- Find start of the character ending at this position
        local pos = 1
        while pos <= suffix_len do
            local b = old_str:byte(#old_str - suffix_len + pos - 1 + 1)
            if b < 0x80 or b >= 0xC0 then break end
            pos = pos + 1
        end
        -- pos-1 = number of continuation bytes we skipped, so char starts (pos-1) bytes earlier
        -- Actually, scan backward to find the lead byte
        local end_pos = #old_str - suffix_len
        local start_pos = end_pos
        while start_pos > prefix_len and old_str:byte(start_pos) >= 0x80 and old_str:byte(start_pos) < 0xC0 do
            start_pos = start_pos - 1
        end
        local char_len = end_pos - start_pos + 1

        if suffix_len + char_len > min_len then break end
        if old_str:sub(#old_str - suffix_len - char_len + 1, #old_str - suffix_len) ~=
           new_str:sub(#new_str - suffix_len - char_len + 1, #new_str - suffix_len) then break end
        suffix_len = suffix_len + char_len
    end

    return {
        range = { prefix_len, #old_str - suffix_len },
        content = new_str:sub(prefix_len + 1, #new_str - suffix_len),
    }
end

-- Count UTF-8 codepoints in a string
local function count_codepoints(str)
    local count = 0
    local i = 1
    while i <= #str do
        local b = str:byte(i)
        if b < 0x80 then i = i + 1
        elseif b < 0xE0 then i = i + 2
        elseif b < 0xF0 then i = i + 3
        else i = i + 4 end
        count = count + 1
    end
    return count
end

-- Convert byte offset to codepoint offset
local function byte_to_codepoint(str, byte_pos)
    local cp = 0
    local i = 1
    while i <= byte_pos and i <= #str do
        local b = str:byte(i)
        if b < 0x80 then i = i + 1
        elseif b < 0xE0 then i = i + 2
        elseif b < 0xF0 then i = i + 3
        else i = i + 4 end
        cp = cp + 1
    end
    return cp
end

-- Convert codepoint offset to byte offset (returns byte position,
-- where byte_pos is the 0-based offset BEFORE the codepoint at cp_pos)
local function codepoint_to_byte(str, cp_pos)
    local cp = 0
    local i = 1
    while cp < cp_pos and i <= #str do
        local b = str:byte(i)
        if b < 0x80 then i = i + 1
        elseif b < 0xE0 then i = i + 2
        elseif b < 0xF0 then i = i + 3
        else i = i + 4 end
        cp = cp + 1
    end
    return i - 1
end

-- Apply patches to a string. Patches have ABSOLUTE codepoint positions.
-- Must track cumulative offset when applying sequentially.
local function apply_patches(state, patches)
    local offset = 0
    for _, patch in ipairs(patches) do
        local start_byte = codepoint_to_byte(state, patch.range[1] + offset)
        local end_byte = codepoint_to_byte(state, patch.range[2] + offset)
        state = state:sub(1, start_byte) .. patch.content .. state:sub(end_byte + 1)
        local deleted_cps = patch.range[2] - patch.range[1]
        local inserted_cps = count_codepoints(patch.content)
        offset = offset + inserted_cps - deleted_cps
    end
    return state
end

local function versions_eq(a, b)
    if #a ~= #b then return false end
    for i, v in ipairs(a) do
        if v ~= b[i] then return false end
    end
    return true
end

-- Seed math.random once using high-resolution time + PID
do
    local seed = (vim.uv or vim.loop).hrtime() + (vim.fn.getpid and vim.fn.getpid() or os.time())
    math.randomseed(seed % 2^31)
    -- Discard first few values (LuaJIT's PRNG can have poor initial values)
    for _ = 1, 5 do math.random() end
end

function M.client(url, opts)
    local peer = string.format("%x", math.random(0, 0x7FFFFFFF))
        .. string.format("%x", math.random(0, 0x7FFFFFFF))
    local client_version = {}
    local client_state = ""
    local char_counter = -1
    local outstanding_changes = 0
    local max_outstanding_changes = 10
    local throttled = false
    local throttled_updates = {}
    local subscription = nil
    local aborted = false

    local on_patches = opts.on_patches
    local on_state = opts.on_state
    local get_state = opts.get_state
    local on_error = opts.on_error or function() end
    local on_online = opts.on_online or function() end
    local on_ack = opts.on_ack or function() end

    local function apply_update(update)
        local patches
        if update.patches then
            patches = {}
            for _, p in ipairs(update.patches) do
                table.insert(patches, {
                    range = { p.range[1], p.range[2] },
                    content = p.content,
                })
            end
            table.sort(patches, function(a, b) return a.range[1] < b.range[1] end)
        elseif update.body then
            patches = {{ range = { 0, 0 }, content = update.body }}
        else
            return
        end

        if on_patches then
            on_patches(patches)
            client_state = get_state()
        else
            client_state = apply_patches(client_state, patches)
        end

        -- Advance version SYNCHRONOUSLY (before any async yield)
        client_version = update.version
        table.sort(client_version)

        if on_state then
            on_state(client_state)
        end
    end

    -- Start subscription
    subscription = http.subscribe(url, {
        peer = peer,
        merge_type = "simpleton",
        parents = function() return #client_version > 0 and client_version or nil end,
        on_online = function(online) on_online(online) end,
        on_error = on_error,
        on_update = function(update)
            if aborted then return end

            local parents = update.parents or {}
            table.sort(parents)

            local last_queued
            if #throttled_updates > 0 then
                last_queued = vim.deepcopy(throttled_updates[#throttled_updates].version)
            else
                last_queued = vim.deepcopy(client_version)
            end
            table.sort(last_queued)

            if versions_eq(last_queued, parents) then
                if throttled then
                    table.insert(throttled_updates, update)
                else
                    apply_update(update)
                end
            end
        end,
    })

    local function get_change()
        local new_state = get_state()
        if new_state == client_state then return nil end
        local diff = simple_diff(client_state, new_state)
        return { patches = { diff }, new_state = new_state }
    end

    -- Mirrors the JS async IIFE loop: after each PUT ACK, re-diff
    -- and send again if more local edits accumulated.
    local function send_loop(change)
        local patches = change.patches
        local new_state = change.new_state

        -- Convert byte ranges to codepoint ranges for the wire
        local wire_patches = {}
        for _, p in ipairs(patches) do
            local cp_start = byte_to_codepoint(client_state, p.range[1])
            local cp_end = byte_to_codepoint(client_state, p.range[2])
            local content_cps = count_codepoints(p.content)
            char_counter = char_counter + (cp_end - cp_start) + content_cps

            table.insert(wire_patches, {
                unit = "text",
                range = { cp_start, cp_end },
                content = p.content,
            })
        end

        local version = { peer .. "-" .. char_counter }
        local parents = client_version

        -- Optimistic advance
        client_version = version
        client_state = new_state

        outstanding_changes = outstanding_changes + 1

        http.put(url, {
            version = version,
            parents = parents,
            patches = wire_patches,
            peer = peer,
            merge_type = "simpleton",
        }, function(ok, err)
            throttled = false
            outstanding_changes = outstanding_changes - 1

            if outstanding_changes <= 0 then
                outstanding_changes = 0
                on_ack()
            end

            if not ok and err and err:find("550") then
                on_error(err)
                return
            end

            -- Accumulation loop: check for more edits
            local more = get_change()
            if more then
                send_loop(more)
            end
        end)
    end

    return {
        abort = function()
            aborted = true
            if subscription then
                subscription.abort()
                subscription = nil
            end
        end,

        changed = function()
            local change = get_change()
            if not change then
                -- No local changes — drain throttled updates
                if throttled then
                    throttled = false
                    for _, update in ipairs(throttled_updates) do
                        if versions_eq(client_version, update.parents or {}) then
                            apply_update(update)
                        end
                    end
                    throttled_updates = {}
                end
                return
            end

            if outstanding_changes >= max_outstanding_changes then
                throttled = true
                return
            end

            send_loop(change)
        end,

        get_version = function() return client_version end,
        get_peer = function() return peer end,
    }
end

M.codepoint_to_byte = codepoint_to_byte

return M
