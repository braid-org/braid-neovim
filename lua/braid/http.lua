-- braid/http.lua
-- Braid HTTP client using curl for subscriptions and PUTs.
-- Parses the HTTP 209 multiresponse streaming format.
--
-- Neovim's jobstart on_stdout callback receives data split by \n:
--   { "line1", "line2", "" }  for "line1\nline2\n"
-- The last element is always "" if the chunk ended with \n, or a
-- partial line if the chunk was split mid-line.

local M = {}

-- Parse structured header values like: "peer-42", "server-7"
local function parse_version_header(value)
    if not value or value == "" then return {} end
    local versions = {}
    for v in value:gmatch('"([^"]*)"') do
        table.insert(versions, v)
    end
    return versions
end

-- Parse a Content-Range header.
-- Supports:  text [5:10]       -> { unit="text", start=5, stop=10 }
--            json ["peer-id"]  -> { unit="json", key="peer-id" }
local function parse_content_range(value)
    if not value then return nil end
    local unit, start, stop = value:match("(%w+)%s*%[(%d+):(%d+)%]")
    if unit then
        return { unit = unit, start = tonumber(start), stop = tonumber(stop) }
    end
    local junit, key = value:match("(%w+)%s*%[\"([^\"]+)\"%]")
    if junit then
        return { unit = junit, key = key }
    end
    return nil
end

-- Parse headers from a list of "Key: Value" strings
local function parse_headers(header_lines)
    local headers = {}
    for _, line in ipairs(header_lines) do
        local key, val = line:match("^([^:]+):%s*(.+)$")
        if key then
            headers[key:lower()] = val
        end
    end
    return headers
end

-- Parse a complete update block (headers + blank line + body).
-- `lines` is an array of strings (no trailing blank).
local function parse_update(lines)
    -- Find the blank line separating headers from body
    local header_lines = {}
    local body_start = nil
    for i, line in ipairs(lines) do
        if line == "" then
            body_start = i + 1
            break
        end
        table.insert(header_lines, line)
    end

    if #header_lines == 0 then return nil end

    local headers = parse_headers(header_lines)
    local version = parse_version_header(headers["version"])
    local parents = parse_version_header(headers["parents"])

    local update = {
        version = version,
        parents = parents,
        extra_headers = {},
    }

    for k, v in pairs(headers) do
        if k ~= "version" and k ~= "parents" and k ~= "content-length"
            and k ~= "content-range" and k ~= "patches" and k ~= "content-type" then
            update.extra_headers[k] = v
        end
    end

    local patches_count = headers["patches"] and tonumber(headers["patches"])

    if patches_count and patches_count == 0 then
        -- Patches: 0 — explicit empty patches list
        update.patches = {}
    elseif patches_count and patches_count > 0 and body_start then
        update.patches = {}
        local i = body_start
        while i <= #lines and #update.patches < patches_count do
            local sub_headers = {}
            while i <= #lines and lines[i] ~= "" do
                local key, val = lines[i]:match("^([^:]+):%s*(.+)$")
                if key then sub_headers[key:lower()] = val end
                i = i + 1
            end
            i = i + 1 -- skip blank line separator

            local cr = parse_content_range(sub_headers["content-range"])
            local cl = sub_headers["content-length"] and tonumber(sub_headers["content-length"]) or 0

            local content = ""
            if cl > 0 and i <= #lines then
                -- Content may span multiple lines (if it contains \n).
                -- Consume lines until we've read cl bytes.
                local parts = {}
                local bytes_read = 0
                while i <= #lines and bytes_read < cl do
                    if #parts > 0 then bytes_read = bytes_read + 1 end -- \n
                    table.insert(parts, lines[i])
                    bytes_read = bytes_read + #lines[i]
                    i = i + 1
                end
                content = table.concat(parts, "\n")
            elseif cl == 0 then
                -- empty content, don't consume a line
            end

            if cr then
                table.insert(update.patches, {
                    unit = cr.unit,
                    range = cr.key and cr.key or { cr.start, cr.stop },
                    content = content,
                })
            end

            -- Skip blank line between sub-patches
            if i <= #lines and lines[i] == "" then i = i + 1 end
        end
    elseif headers["content-range"] then
        local cr = parse_content_range(headers["content-range"])
        local content = ""
        if body_start and body_start <= #lines then
            local body_lines = {}
            for i = body_start, #lines do
                table.insert(body_lines, lines[i])
            end
            content = table.concat(body_lines, "\n")
            local cl = headers["content-length"] and tonumber(headers["content-length"])
            if cl and #content > cl then content = content:sub(1, cl) end
        end
        if cr then
            update.patches = {{
                unit = cr.unit,
                range = cr.key and cr.key or { cr.start, cr.stop },
                content = content,
            }}
        end
    elseif body_start then
        local body_lines = {}
        for i = body_start, #lines do
            table.insert(body_lines, lines[i])
        end
        local body = table.concat(body_lines, "\n")
        local cl = headers["content-length"] and tonumber(headers["content-length"])
        if cl and #body > cl then body = body:sub(1, cl) end
        update.body = body
    elseif headers["content-length"] and tonumber(headers["content-length"]) == 0 then
        -- Empty body (e.g., initial empty document)
        update.body = ""
    end

    return update
end

-- Subscribe to a braid resource via curl -sN (streaming).
-- on_update(update) called for each received update.
-- Returns { abort = function() }
function M.subscribe(url, opts)
    local on_update = opts.on_update
    local on_error = opts.on_error or function() end
    local on_online = opts.on_online or function() end
    local on_disconnect = opts.on_disconnect  -- optional, called on connection loss before retry
    local peer = opts.peer or ""
    local parents_fn = opts.parents
    local merge_type = opts.merge_type
    local accept = opts.accept or "text/plain"
    local heartbeats = opts.heartbeats or 20
    local extra_headers = opts.extra_headers or {}
    local reconnect = opts.reconnect ~= false  -- default true

    local aborted = false
    local job_id = nil
    local retry_count = 0

    local function start_subscription()
        if aborted then return end

        local curl_headers = {
            "Subscribe: true",
            "Accept: " .. accept,
            "Heartbeats: " .. heartbeats,
        }

        if merge_type then
            table.insert(curl_headers, "Merge-Type: " .. merge_type)
        end

        for _, h in ipairs(extra_headers) do
            table.insert(curl_headers, h)
        end

        if parents_fn then
            local parents = parents_fn()
            if parents and #parents > 0 then
                local parts = {}
                for _, p in ipairs(parents) do
                    table.insert(parts, '"' .. p .. '"')
                end
                table.insert(curl_headers, "Parents: " .. table.concat(parts, ", "))
            end
        end

        if peer ~= "" then
            table.insert(curl_headers, "Peer: " .. peer)
        end

        local curl_args = { "curl", "-sN" }
        for _, h in ipairs(curl_headers) do
            table.insert(curl_args, "-H")
            table.insert(curl_args, h)
        end
        table.insert(curl_args, url)

        -- Parsing strategy:
        -- Each sub-response starts with "HTTP <status>" and contains:
        --   headers, blank line, body, trailing blank line(s).
        -- For multi-patch updates (Patches: N), the body contains N
        -- sub-sections separated by blank lines. We detect the Patches
        -- header during accumulation to know how many body sections to expect.
        local accumulated = {}
        local partial = ""
        local have_headers = false  -- seen the blank line after headers
        local patches_expected = -1 -- -1 = unknown, 0+ = multi-patch count
        local body_blanks = 0       -- count of blank lines in body
        local content_length = -1   -- -1 = unknown, 0+ = expected body bytes
        local body_bytes = 0        -- bytes accumulated in body so far

        local function flush_update()
            if #accumulated > 0 then
                local ok, update = pcall(parse_update, accumulated)
                if ok and update then
                    vim.schedule(function()
                        if not aborted then on_update(update) end
                    end)
                end
            end
            accumulated = {}
            have_headers = false
            patches_expected = -1
            body_blanks = 0
            content_length = -1
            body_bytes = 0
        end

        local function process_line(line)
            if line:sub(-1) == "\r" then line = line:sub(1, -2) end

            if line:match("^HTTP%s") then
                -- Start of a new sub-response — flush any pending update
                flush_update()
                return
            end

            -- Skip blank lines before any headers have been accumulated
            -- (heartbeats or inter-update separators)
            if line == "" and #accumulated == 0 then
                return
            end

            if not have_headers then
                if line == "" then
                    -- Blank line = end of headers
                    have_headers = true
                    table.insert(accumulated, "")

                    -- If Patches: 0, flush immediately (no body expected)
                    if patches_expected == 0 then
                        flush_update()
                    end
                else
                    table.insert(accumulated, line)
                    -- Check for Patches header
                    local patches_val = line:match("^[Pp]atches:%s*(%d+)")
                    if patches_val then
                        patches_expected = tonumber(patches_val)
                    end
                    -- Track Content-Length for body byte counting
                    local cl_val = line:match("^[Cc]ontent%-[Ll]ength:%s*(%d+)")
                    if cl_val then
                        content_length = tonumber(cl_val)
                    end
                end
            else
                -- In body section
                if line == "" then
                    -- If we're reading a single body with known Content-Length
                    -- and haven't read enough bytes yet, this blank is part of content.
                    if patches_expected < 0 and content_length > 0 and body_bytes < content_length then
                        table.insert(accumulated, "")
                        body_bytes = body_bytes + 1 -- \n
                    else
                        table.insert(accumulated, "")
                        body_blanks = body_blanks + 1

                        if patches_expected > 0 then
                            -- Multi-patch body: each sub-patch has a blank after
                            -- sub-headers and a blank after content = 2 blanks per patch.
                            -- Flush after seeing 2 * patches_expected blanks.
                            if body_blanks >= patches_expected * 2 then
                                flush_update()
                            end
                        else
                            -- Single-body or single-patch: blank after body = end
                            flush_update()
                        end
                    end
                else
                    table.insert(accumulated, line)
                    if patches_expected < 0 and content_length > 0 then
                        -- Track bytes read (line + the \n that was stripped)
                        body_bytes = body_bytes + #line + 1
                    end
                end
            end
        end

        job_id = vim.fn.jobstart(curl_args, {
            on_stdout = function(_, data)
                if aborted then return end
                retry_count = 0

                -- Neovim splits by \n. data is a list of strings.
                -- The last element is "" if the chunk ended with \n,
                -- or a partial line otherwise. We need to handle partials.
                for idx, segment in ipairs(data) do
                    if idx == 1 then
                        -- Concatenate with any partial from previous callback
                        segment = partial .. segment
                        partial = ""
                    end
                    if idx == #data then
                        -- Last element: might be partial
                        partial = segment
                    else
                        process_line(segment)
                    end
                end
            end,
            on_stderr = function() end,
            on_exit = function(_, exit_code)
                if aborted then return end
                -- Flush any remaining accumulated data
                if #accumulated > 0 then
                    flush_update()
                end
                vim.schedule(function()
                    on_online(false)
                    if on_disconnect then on_disconnect() end
                    if reconnect then
                        retry_count = retry_count + 1
                        local delay = math.min(retry_count, 3) * 1000
                        vim.defer_fn(function()
                            if not aborted then start_subscription() end
                        end, delay)
                    end
                end)
            end,
        })

        if job_id and job_id > 0 then
            vim.schedule(function() on_online(true) end)
        end
    end

    start_subscription()

    return {
        abort = function()
            aborted = true
            if job_id and job_id > 0 then
                pcall(vim.fn.jobstop, job_id)
                job_id = nil
            end
        end,
    }
end

-- Send a PUT request with braid headers via curl.
-- callback(ok, err) called on completion.
-- Retries on connection failure and non-550 HTTP errors with backoff.
function M.put(url, opts, callback)
    local version = opts.version or {}
    local parents = opts.parents or {}
    local patches = opts.patches or {}
    local peer = opts.peer or ""
    local merge_type = opts.merge_type or "simpleton"

    local headers = {
        "Merge-Type: " .. merge_type,
        "Content-Type: text/plain",
    }

    if #version > 0 then
        local parts = {}
        for _, v in ipairs(version) do table.insert(parts, '"' .. v .. '"') end
        table.insert(headers, "Version: " .. table.concat(parts, ", "))
    end

    if #parents > 0 then
        local parts = {}
        for _, p in ipairs(parents) do table.insert(parts, '"' .. p .. '"') end
        table.insert(headers, "Parents: " .. table.concat(parts, ", "))
    else
        -- curl strips "Header: " (empty value), so use "Header;" syntax
        -- to send the header with an empty value. The server needs this
        -- to properly track version parentage for rebasing.
        table.insert(headers, "Parents;")
    end

    if peer ~= "" then
        table.insert(headers, "Peer: " .. peer)
    end

    local curl_args = { "curl", "-s", "-X", "PUT", "-o", "/dev/null", "-w", "%{http_code}" }

    if #patches == 1 then
        local patch = patches[1]
        table.insert(headers, "Content-Range: text [" .. patch.range[1] .. ":" .. patch.range[2] .. "]")
        for _, h in ipairs(headers) do
            table.insert(curl_args, "-H")
            table.insert(curl_args, h)
        end
        table.insert(curl_args, "--data-binary")
        table.insert(curl_args, patch.content)
        table.insert(curl_args, url)
    elseif #patches > 1 then
        table.insert(headers, "Patches: " .. #patches)
        local body_parts = {}
        for _, patch in ipairs(patches) do
            table.insert(body_parts, "Content-Range: text [" .. patch.range[1] .. ":" .. patch.range[2] .. "]")
            table.insert(body_parts, "Content-Length: " .. #patch.content)
            table.insert(body_parts, "")
            table.insert(body_parts, patch.content)
            table.insert(body_parts, "")
        end
        local body = table.concat(body_parts, "\r\n")
        for _, h in ipairs(headers) do
            table.insert(curl_args, "-H")
            table.insert(curl_args, h)
        end
        table.insert(curl_args, "--data-binary")
        table.insert(curl_args, body)
        table.insert(curl_args, url)
    else
        if callback then callback(true) end
        return
    end

    local retry_count = 0
    local aborted = false

    local function attempt()
        if aborted then return end

        local called = false
        -- Copy args (jobstart might mutate)
        local args = {}
        for _, a in ipairs(curl_args) do table.insert(args, a) end

        vim.fn.jobstart(args, {
            on_stdout = function(_, data)
                if called then return end
                local status = table.concat(data, "")
                local code = tonumber(status)
                vim.schedule(function()
                    if called or aborted then return end
                    called = true
                    if code == 550 then
                        -- Repr-digest mismatch — do not retry
                        if callback then callback(false, "repr-digest mismatch (550)") end
                    elseif code and code >= 200 and code < 300 then
                        if callback then callback(true) end
                    else
                        -- Server error (503, 500, etc.) — retry
                        retry_count = retry_count + 1
                        local delay = math.min(retry_count, 3) * 1000
                        vim.defer_fn(function()
                            if not aborted then attempt() end
                        end, delay)
                    end
                end)
            end,
            on_exit = function(_, exit_code)
                vim.schedule(function()
                    if called or aborted then return end
                    called = true
                    if exit_code ~= 0 then
                        -- Connection failure — retry
                        retry_count = retry_count + 1
                        local delay = math.min(retry_count, 3) * 1000
                        vim.defer_fn(function()
                            if not aborted then attempt() end
                        end, delay)
                    else
                        if callback then callback(true) end
                    end
                end)
            end,
        })
    end

    attempt()
end

-- Simple PUT with custom headers and body (no braid patch framing).
-- Used for cursor updates and other non-text PUTs.
function M.put_raw(url, opts)
    local headers = opts.headers or {}
    local body = opts.body or ""

    local curl_args = { "curl", "-s", "-X", "PUT", "-o", "/dev/null", "-w", "%{http_code}" }
    for _, h in ipairs(headers) do
        table.insert(curl_args, "-H")
        table.insert(curl_args, h)
    end
    table.insert(curl_args, "--data-binary")
    table.insert(curl_args, body)
    table.insert(curl_args, url)

    vim.fn.jobstart(curl_args, {
        on_stdout = function(_, data)
            local status = table.concat(data, "")
            if status:match("425") and opts.on_retry then
                opts.on_retry()
            end
        end,
        on_exit = function() end,
    })
end

return M
