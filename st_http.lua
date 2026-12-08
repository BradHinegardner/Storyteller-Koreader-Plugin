-- SPDX-License-Identifier: AGPL-3.0-or-later

local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")
local socketutil = require("socketutil")

local Models = require("st_models")

local Http = {}

local SUCCESS_STATUSES = {
    [200] = true,
    [201] = true,
    [204] = true,
}

local AUTH_ERROR_VALUES = {
    not_authenticated = true,
    unauthorized = true,
}

local function isTimeoutCode(code)
    return code == socketutil.TIMEOUT_CODE
        or code == socketutil.SSL_HANDSHAKE_CODE
        or code == socketutil.SINK_TIMEOUT_CODE
end

local function classifyAuthFailure(status, data)
    if status == 401 then
        return true
    end
    if status == 403 then return false end
    if type(data) == "table" then
        local err = data.error or data.code or data.message
        if type(err) == "string" and AUTH_ERROR_VALUES[string.lower(err)] then
            return true
        end
    end
    return false
end

local function decodeJson(raw_body)
    if not raw_body or raw_body == "" then
        return nil, nil
    end
    local ok, data_or_err = pcall(rapidjson.decode, raw_body)
    if ok and data_or_err ~= nil then
        -- rapidjson represents null as a truthy userdata. SimpleUI and the
        -- plugin's optional fields use Lua nil, not a JSON sentinel.
        local function removeNulls(value)
            if value == rapidjson.null then return nil end
            if type(value) == "table" then
                for key, item in pairs(value) do value[key] = removeNulls(item) end
            end
            return value
        end
        data_or_err = removeNulls(data_or_err)
        return data_or_err, nil
    end
    if ok then
        return nil, "invalid json"
    end
    return nil, data_or_err or "invalid json"
end

local function encodeJson(value)
    local ok, data_or_err = pcall(rapidjson.encode, value)
    if ok and data_or_err then
        return data_or_err, nil
    end
    if ok then
        return nil, "json encode failed"
    end
    return nil, data_or_err or "json encode failed"
end

local function requestJsonBody(body)
    local data, err = encodeJson(body)
    if data then
        return data, nil
    end
    return nil, tostring(err or "json encode failed")
end

local function contentType(headers)
    local value = Models.header(headers, "Content-Type")
    return type(value) == "string" and string.lower(value) or ""
end

local function contentLength(headers)
    local value = Models.header(headers, "Content-Length")
    return tonumber(value)
end

function Http:new(config, log)
    local obj = {
        config = config,
        log = log,
    }
    setmetatable(obj, { __index = self })
    return obj
end

function Http:baseUrl()
    local base_url = self.config:get("server_url")
    if type(base_url) ~= "string" or base_url == "" then
        return nil
    end
    if self.config.normalizeServerUrl then
        local normalized = self.config:normalizeServerUrl(base_url)
        if normalized and normalized ~= "" then
            base_url = normalized
        end
    end
    return base_url
end

function Http:makeUrl(path)
    local base_url = self:baseUrl()
    if not base_url then
        return nil
    end
    return base_url .. path
end

function Http:transportFor(url)
    if url:match("^https://") then
        return https
    end
    return http
end

function Http:request(args)
    local Async = require("st_async")
    if Async:current() then
        return Async:await(function() return self:request(args) end, (args.timeout_total or socketutil.LARGE_TOTAL_TIMEOUT) + 15)
    end
    local path = args.path or ""
    local url = self:makeUrl(path)
    if not url then
        return { ok = false, kind = "server_url_missing" }
    end

    local authenticated = args.authenticated ~= false
    local token = args.token or self.config:get("access_token")
    if authenticated and (type(token) ~= "string" or token == "") then
        return { ok = false, kind = "not_authenticated" }
    end

    local headers = {
        ["Accept"] = "application/json",
        ["Accept-Encoding"] = "identity",
    }
    if authenticated then
        headers["Authorization"] = "Bearer " .. token
    end
    if args.probe_hash then
        headers["Accept"] = "application/epub+zip,application/octet-stream"
        headers["Range"] = "bytes=0-0"
    end

    local body_json
    if args.body ~= nil then
        local encoded, err = requestJsonBody(args.body)
        if not encoded then
            return { ok = false, kind = "decode_error", raw_body = tostring(err or "json encode failed") }
        end
        body_json = encoded
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#body_json)
    end

    local sink = {}
    local response_sink = socketutil.table_sink(sink)
    local received, ended = 0, false
    local function bounded_sink(chunk, err)
        received = received + (chunk and #chunk or 0)
        -- Never buffer a whole EPUB if a proxy/server ignores Range. Leave
        -- enough room for ordinary JSON authentication/error responses.
        if args.probe_hash and received > 4096 then return nil, "response_too_large" end
        if not chunk and not err then ended = true end
        return response_sink(chunk, err)
    end
    socketutil:set_timeout(args.timeout_block or socketutil.LARGE_BLOCK_TIMEOUT,
        args.timeout_total or socketutil.LARGE_TOTAL_TIMEOUT)
    local request = {
        url = url,
        method = args.method or "GET",
        headers = headers,
        redirect = false,
        sink = bounded_sink,
    }
    if body_json then
        request.source = ltn12.source.string(body_json)
    end

    self.log:info("http_request", {
        method = request.method,
        path = path,
        authenticated = authenticated,
    })

    local ok, completed, code, response_headers, status_line = pcall(function()
        return self:transportFor(url).request(request)
    end)
    socketutil:reset_timeout()

    if not ok then
        return { ok = false, kind = "network_error", status_line = tostring(completed) }
    end
    if isTimeoutCode(code) then
        return { ok = false, kind = "timeout", status_line = status_line }
    end
    if not completed or type(code) ~= "number" then
        return { ok = false, kind = "network_error", status_line = tostring(code) }
    end

    local raw_body = table.concat(sink)
    if args.probe_hash and code == 206 then
        local hash = Models.header(response_headers, "X-Storyteller-Hash")
        local range = Models.header(response_headers, "Content-Range")
        local size = type(range) == "string" and tonumber(range:match("^bytes 0%-0/(%d+)$"))
        if not ended or #raw_body ~= 1 or not size or size < 1
                or contentLength(response_headers) ~= 1
                or type(hash) ~= "string" or #hash ~= 64 or not hash:match("^%x+$") then
            return { ok = false, kind = "invalid_file_probe", status = code }
        end
        return { ok = true, kind = "success", status = code, hash = hash:lower(), size = size }
    end
    local data, decode_err = decodeJson(raw_body)
    if classifyAuthFailure(code, data) then
        return {
            ok = false,
            status = code,
            kind = "not_authenticated",
            data = data,
            raw_body = raw_body,
            headers = response_headers,
            status_line = status_line,
        }
    end

    if code == 403 then
        return { ok = false, status = code, kind = "permission_denied", data = data }
    end
    if args.probe_hash and SUCCESS_STATUSES[code] then
        return { ok = false, kind = "invalid_file_probe", status = code }
    end
    if data == nil and decode_err and raw_body ~= "" then
        return {
            ok = false,
            status = code,
            kind = "decode_error",
            raw_body = raw_body,
            headers = response_headers,
            status_line = status_line,
        }
    end
    if SUCCESS_STATUSES[code] then
        return {
            ok = true,
            status = code,
            kind = "success",
            data = data,
            raw_body = raw_body,
            headers = response_headers,
            status_line = status_line,
        }
    end

    if args.handled_statuses and args.handled_statuses[code] then
        return {
            ok = false,
            status = code,
            kind = "handled_error",
            data = data,
            raw_body = raw_body,
            headers = response_headers,
            status_line = status_line,
        }
    end

    return {
        ok = false,
        status = code,
        kind = "http_error",
        data = data,
        raw_body = raw_body,
        headers = response_headers,
        status_line = status_line,
    }
end

function Http:download(args)
    local Async = require("st_async")
    if Async:current() then
        return Async:await(function() return self:download(args) end, (args.timeout_total or 1800) + 15)
    end
    local url = self:makeUrl(args.path)
    if not url then
        return { ok = false, kind = "server_url_missing" }
    end

    local token = args.token or self.config:get("access_token")
    if type(token) ~= "string" or token == "" then
        return { ok = false, kind = "not_authenticated" }
    end

    local file, err = io.open(args.filepath, "wb")
    if not file then
        return { ok = false, kind = "network_error", status_line = err }
    end
    local function fail(result)
        pcall(function()
            file:close()
        end)
        os.remove(args.filepath)
        return result
    end

    local headers = {
        ["Accept"] = args.accept or "application/epub+zip,application/octet-stream",
        ["Accept-Encoding"] = "identity",
        ["Authorization"] = "Bearer " .. token,
    }
    socketutil:set_timeout(args.timeout_block or socketutil.FILE_BLOCK_TIMEOUT,
        args.timeout_total or 1800)
    local bytes = 0
    local digest = require("ffi/sha2").sha256()
    local started = os.time()
    local closed = false
    local function sink(chunk, sink_error)
        if sink_error then return nil, sink_error end
        if not chunk then
            if not file:flush() or not require("ffi/util").fsyncOpenedFile(file) then
                return nil, "download storage sync failed"
            end
            local close_ok, close_error = file:close()
            closed = true
            return close_ok and 1 or nil, close_error
        end
        if socketutil.total_timeout >= 0 and os.time() - started > socketutil.total_timeout then
            return nil, socketutil.SINK_TIMEOUT_CODE
        end
        local written, write_error = file:write(chunk)
        if not written then return nil, write_error end
        bytes = bytes + #chunk
        digest(chunk)
        return 1
    end
    local request = {
        url = url,
        method = "GET",
        headers = headers,
        redirect = false,
        sink = sink,
    }

    self.log:info("http_download", { path = args.path })

    local ok, completed, code, response_headers, status_line = pcall(function()
        return self:transportFor(url).request(request)
    end)
    socketutil:reset_timeout()

    if not ok then
        return fail{ ok = false, kind = "network_error", status_line = tostring(completed) }
    end
    if isTimeoutCode(code) then
        return fail{ ok = false, kind = "timeout", status_line = status_line }
    end
    if not completed or type(code) ~= "number" then
        return fail{ ok = false, kind = "network_error", status_line = tostring(code) }
    end
    if classifyAuthFailure(code) then
        return fail{
            ok = false,
            status = code,
            kind = "not_authenticated",
            headers = response_headers,
            status_line = status_line,
        }
    end
    if code == 403 then
        return fail{ ok = false, status = code, kind = "permission_denied" }
    end
    -- This is a full download: a 206 response is never safe to commit.
    if code == 200 then
        local ctype = contentType(response_headers)
        if ctype:match("^text/html") or ctype:find("application/json", 1, true) then
            return fail{
                ok = false,
                status = code,
                kind = "unexpected_content_type",
                headers = response_headers,
                status_line = status_line,
            }
        end
        local expected_length = contentLength(response_headers)
        if bytes == 0 then
            return fail{
                ok = false,
                status = code,
                kind = "empty_download",
                headers = response_headers,
                status_line = status_line,
            }
        end
        if not closed or (expected_length and bytes ~= expected_length) then
            return fail{ ok = false, status = code, kind = "incomplete_download" }
        end
        local expected_hash = Models.header(response_headers, "X-Storyteller-Hash")
        if type(expected_hash) ~= "string" or #expected_hash ~= 64
                or not expected_hash:match("^%x+$") or digest() ~= expected_hash:lower() then
            return fail{ ok = false, status = code, kind = "hash_mismatch" }
        end
        return {
            ok = true,
            status = code,
            kind = "success",
            headers = response_headers,
            status_line = status_line,
            downloaded_hash = Models.header(response_headers, "X-Storyteller-Hash"),
        }
    end
    return fail{
        ok = false,
        status = code,
        kind = "http_error",
        headers = response_headers,
        status_line = status_line,
    }
end

local function isImageHeader(bytes)
    if type(bytes) ~= "string" or #bytes < 4 then
        return false
    end
    -- JPEG (FF D8 FF), PNG (89 50 4E 47), GIF (GIF8), WebP (RIFF....WEBP)
    if bytes:sub(1, 3) == "\255\216\255" then
        return true
    end
    if bytes:sub(1, 4) == "\137PNG" then
        return true
    end
    if bytes:sub(1, 4) == "GIF8" then
        return true
    end
    if #bytes >= 12 and bytes:sub(1, 4) == "RIFF" and bytes:sub(9, 12) == "WEBP" then
        return true
    end
    return false
end

local function sameOrigin(url_a, url_b)
    local a = tostring(url_a or ""):match("^(https?://[^/]+)")
    local b = tostring(url_b or ""):match("^(https?://[^/]+)")
    return a ~= nil and b ~= nil and string.lower(a) == string.lower(b)
end

local function resolveRedirectUrl(base_url, current_url, location)
    if type(location) ~= "string" or location == "" then
        return nil
    end
    if location:match("^https?://") then
        return location
    end
    local origin = tostring(current_url or base_url or ""):match("^(https?://[^/]+)")
    if not origin then
        return nil
    end
    if location:sub(1, 1) == "/" then
        return origin .. location
    end
    return origin .. "/" .. location
end

function Http:downloadCover(args)
    local Async = require("st_async")
    if Async:current() then
        return Async:await(function() return self:downloadCover(args) end, (args.timeout_total or 20) + 10)
    end
    local base_url = self:baseUrl()
    local url = self:makeUrl(args.path)
    if not url then
        return { ok = false, kind = "server_url_missing" }
    end
    local token = args.token or self.config:get("access_token")
    if type(token) ~= "string" or token == "" then
        return { ok = false, kind = "not_authenticated" }
    end
    local tmp_path = args.filepath .. ".tmp"
    local max_bytes = args.max_bytes or (5 * 1024 * 1024)
    local current_url = url
    local code, response_headers, status_line, bytes, header_probe, closed

    for _hop = 1, 4 do
        local file, err = io.open(tmp_path, "wb")
        if not file then
            return { ok = false, kind = "io_error", status_line = err }
        end
        local function fail(result)
            pcall(function() file:close() end)
            os.remove(tmp_path)
            return result
        end
        local headers = {
            ["Accept"] = "image/*",
            ["Accept-Encoding"] = "identity",
        }
        if sameOrigin(base_url, current_url) then
            headers["Authorization"] = "Bearer " .. token
        end
        bytes = 0
        header_probe = ""
        closed = false
        socketutil:set_timeout(args.timeout_block or 5, args.timeout_total or 15)
        local function sink(chunk, sink_error)
            if sink_error then return nil, sink_error end
            if not chunk then
                local close_ok, close_error = file:close()
                closed = true
                return close_ok and 1 or nil, close_error
            end
            bytes = bytes + #chunk
            if bytes > max_bytes then
                return nil, "cover_too_large"
            end
            if #header_probe < 12 then
                header_probe = header_probe .. chunk:sub(1, 12 - #header_probe)
            end
            local written, write_error = file:write(chunk)
            if not written then return nil, write_error end
            return 1
        end
        local ok, completed
        ok, completed, code, response_headers, status_line = pcall(function()
            return self:transportFor(current_url).request{
                url = current_url,
                method = "GET",
                headers = headers,
                redirect = false,
                sink = sink,
            }
        end)
        socketutil:reset_timeout()
        if not ok then
            return fail{ ok = false, kind = "network_error", status_line = tostring(completed) }
        end
        if isTimeoutCode(code) then
            return fail{ ok = false, kind = "timeout", status_line = status_line }
        end
        if not completed or type(code) ~= "number" then
            return fail{ ok = false, kind = "network_error", status_line = tostring(code) }
        end
        if code == 301 or code == 302 or code == 303 or code == 307 or code == 308 then
            pcall(function() file:close() end)
            os.remove(tmp_path)
            local loc = Models.header(response_headers, "Location")
            local next_url = resolveRedirectUrl(base_url, current_url, loc)
            if not next_url then
                break
            end
            current_url = next_url
        else
            if code ~= 200 or not closed or bytes == 0 or not isImageHeader(header_probe) then
                self.log:info("cover_download_failed", {
                    status = code,
                    bytes = bytes,
                    closed = closed,
                    content_type = contentType(response_headers),
                    valid_header = isImageHeader(header_probe),
                })
                return fail{ ok = false, status = code, kind = "cover_unavailable" }
            end
            os.remove(args.filepath)
            if not os.rename(tmp_path, args.filepath) then
                return fail{ ok = false, kind = "io_error" }
            end
            self.log:info("cover_download_ok", { status = 200, bytes = bytes, content_type = contentType(response_headers) })
            return { ok = true, status = 200, kind = "success", path = args.filepath, bytes = bytes }
        end
    end
    os.remove(tmp_path)
    self.log:info("cover_download_failed", {
        status = code,
        bytes = bytes or 0,
        closed = closed or false,
        content_type = contentType(response_headers),
        valid_header = false,
    })
    return { ok = false, status = code, kind = "cover_unavailable" }
end

return Http
