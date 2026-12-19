local lanesModule = require("lanes")
local lanes = lanesModule.gen and lanesModule or lanesModule.configure()
local CANCEL_ERROR = lanes.cancel_error
local functions_ = require("veloce.core.functions")
local path_ = require("veloce.utils.path")
local status_ = require("veloce.utils.status")
local json_ = require("veloce.utils.json")
local socket = lanes.require("socket")

local mimeTypes = {
    html = "text/html; charset=utf-8",
    json = "application/json; charset=utf-8",
    txt = "text/plain; charset=utf-8",
    css = "text/css; charset=utf-8",
    js = "application/javascript; charset=utf-8"
}

local MAX_HEADER_SIZE = 16384
local fileMimeTypes = {
    html = mimeTypes.html, htm = mimeTypes.html, txt = mimeTypes.txt,
    css = mimeTypes.css, js = mimeTypes.js, json = mimeTypes.json,
    svg = "image/svg+xml", png = "image/png", jpg = "image/jpeg",
    jpeg = "image/jpeg", gif = "image/gif", webp = "image/webp",
    ico = "image/x-icon", pdf = "application/pdf", zip = "application/zip",
    wasm = "application/wasm", xml = "application/xml"
}
local MAX_BODY_SIZE = 1048576
local MAX_CLIENTS = 256
local MAX_ACCEPTS_PER_TICK = 64
local CLIENT_TIMEOUT = 30
local HEADER_TIMEOUT = 10
local READ_SIZE = 8192
local FILE_CHUNK_SIZE = 65536
local MAX_REQUESTS_PER_CONNECTION = 100
local KEEP_ALIVE_TIMEOUT = 10
local WORKER_WAKE_SIGNAL = "w"
local METHOD_ORDER = { "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE" }

local function hasToken(value, wanted)
    for token in (value or ""):lower():gmatch("[^,]+") do
        if token:match("^%s*(.-)%s*$") == wanted then return true end
    end
    return false
end

local function newResponse(method, requestHeaders, keepAlive)
    local fileLength
    local filePathToSend
    local fileRoot
    local fileRelative
    local res = {
        statuscode = 200,
        headers = {},
        finished = false
    }

    function res.status(code)
        if res.finished then return res end
        if type(code) ~= "number" or code % 1 ~= 0 or code < 100 or code > 599 then
            error("O status code precisa ser um inteiro entre 100 e 599")
        end

        res.statuscode = code
        return res
    end

    function res.type(typeStr)
        if res.finished then return res end
        if type(typeStr) ~= "string" or typeStr == "" then
            error("O tipo de conteúdo precisa ser uma string não vazia")
        end
        res.headers["content-type"] = mimeTypes[typeStr] or typeStr
        return res
    end

    function res.json(data)
        if res.finished then return res end
        res.type("json")
        return res.send(json_.encode(data))
    end

    function res.redirect(url, code)
        if res.finished then return res end
        res.headers.location = url
        return res.status(code or 302).send("")
    end

    function res.sendFile(filePath, options)
        if res.finished then
            return res
        end
        if type(filePath) ~= "string" or filePath == "" or filePath:find("%z") then
            error("O caminho do arquivo precisa ser uma string não vazia sem bytes nulos")
        end
        if options == nil then options = {} end
        if type(options) ~= "table" then
            error("As opções de sendFile precisam ser uma tabela")
        end
        for name in pairs(options) do
            if name ~= "download" and name ~= "maxSize" and name ~= "cacheControl"
                and name ~= "etag" and name ~= "root" then
                error("Opção de sendFile desconhecida: " .. tostring(name))
            end
        end
        if options.etag ~= nil and type(options.etag) ~= "boolean" then
            error("etag precisa ser um booleano")
        end
        if options.root ~= nil then
            local files = require("veloce.utils.files")
            fileRoot = files.root(options.root)
            fileRelative = filePath
            local resolved, attrs = files.resolve(fileRoot, fileRelative)
            if not resolved then return res.status(attrs).send(attrs == 403 and "Forbidden" or "Not Found") end
            if attrs.mode ~= "file" then return res.status(404).send("Not Found") end
            filePath = resolved
        end
        if options.maxSize ~= nil and (type(options.maxSize) ~= "number"
            or options.maxSize < 0 or options.maxSize % 1 ~= 0
            or options.maxSize == math.huge) then
            error("maxSize precisa ser um inteiro não negativo")
        end
        if options.download ~= nil and options.download ~= true
            and type(options.download) ~= "string" then
            error("download precisa ser true ou um nome de arquivo")
        end
        if options.cacheControl ~= nil and (type(options.cacheControl) ~= "string"
            or options.cacheControl:find("[%z\1-\31\127]")) then
            error("cacheControl precisa ser um valor de header válido")
        end

        local file, _, code = io.open(filePath, "rb")
        if not file then
            if code == 2 or code == 20 then
                return res.status(404).send("Not Found")
            elseif code == 13 then
                return res.status(403).send("Forbidden")
            end
            return res.status(500).send("Internal Server Error")
        end

        local size = file:seek("end")
        if not size or not file:seek("set", 0) then
            file:close()
            return res.status(500).send("Internal Server Error")
        end
        if options.maxSize and size > options.maxSize then
            file:close()
            return res.status(413).send("Content Too Large")
        end
        local etag
        if method == "GET" and res.statuscode == 200 and options.etag ~= false then
            local first, second, remaining = 1, 0, size
            while remaining > 0 do
                local chunk = file:read(math.min(FILE_CHUNK_SIZE, remaining))
                if not chunk or #chunk == 0 then
                    file:close()
                    return res.status(500).send("Internal Server Error")
                end
                remaining = remaining - #chunk
                for index = 1, #chunk do
                    first = (first + chunk:byte(index)) % 65521
                    second = (second + first) % 65521
                end
            end
            etag = ('W/"%x-%x-%x"'):format(size, second, first)
        end
        file:close()

        local extension = filePath:match("%.([^./\\]+)$")
        res.headers["content-type"] = res.headers["content-type"]
            or fileMimeTypes[extension and extension:lower()]
            or "application/octet-stream"
        res.headers["x-content-type-options"] = "nosniff"
        if options.cacheControl then
            res.headers["cache-control"] = options.cacheControl
        end
        if options.download then
            local name = options.download == true
                and filePath:match("[^/\\]+$") or options.download
            name = name:gsub("[%z\1-\31\127/\\]", "_")
                :gsub('"', "_")
            res.headers["content-disposition"] = 'attachment; filename="' .. name .. '"'
        end
        if etag then
            res.headers.etag = etag
            local condition = requestHeaders and requestHeaders["if-none-match"]
            if condition then
                for value in condition:gmatch("[^,]+") do
                    value = value:match("^%s*(.-)%s*$")
                    if value == "*" or value:gsub("^W/", "") == etag:sub(3) then
                        return res.status(304).send("")
                    end
                end
            end
        end
        fileLength = size
        filePathToSend = filePath
        return res.send("")
    end

    function res.send(body)
        if res.finished then
            return res
        end

        body = body == nil and "" or tostring(body)
        local noBody = res.statuscode < 200 or res.statuscode == 204
            or res.statuscode == 205
            or res.statuscode == 304
        if noBody then
            body = ""
            res.headers["content-type"] = nil
            res.headers["content-length"] = nil
            if res.statuscode == 205 then res.headers["content-length"] = 0 end
        else
            res.headers["content-type"] =
                res.headers["content-type"] or "text/plain; charset=utf-8"
            res.headers["content-length"] = fileLength or #body
        end
        res.keepAlive = keepAlive and res.statuscode >= 200
            and not hasToken(res.headers.connection, "close") or false
        res.headers.connection = res.keepAlive and "keep-alive" or "close"
        if res.keepAlive then
            res.headers["keep-alive"] = "timeout=" .. KEEP_ALIVE_TIMEOUT
        end

        local statusMessage = status_.code(res.statuscode) or "Unknown Status"
        local response = {
            ("HTTP/1.1 %d %s\r\n"):format(res.statuscode, statusMessage)
        }
        local headers = {}

        for name, value in pairs(res.headers) do
            name = tostring(name)
            value = tostring(value)
            local normalizedName = name:lower()

            if not name:match("^[%w!#$%%&'*+.^_`|~-]+$")
                or value:find("[%z\1-\8\10-\31\127]")
            then
                error("Nome ou valor de header HTTP inválido")
            end

            if headers[normalizedName] ~= nil then
                error("Header HTTP duplicado: " .. normalizedName)
            end
            headers[normalizedName] = value
        end

        for name, value in pairs(headers) do
            response[#response + 1] = name .. ": " .. value .. "\r\n"
        end

        response[#response + 1] = "\r\n"
        response[#response + 1] = method == "HEAD" and "" or body
        res.output = table.concat(response)
        if filePathToSend and not noBody and method ~= "HEAD" then
            res.output = { headers = res.output, path = filePathToSend, size = fileLength,
                root = fileRoot, relative = fileRelative }
        end
        res.finished = true

        return res
    end

    return res
end

local SERVICE_UNAVAILABLE = newResponse().status(503).send("Service Unavailable").output
local SERVER_BUSY = newResponse().status(503).send("Server Busy").output
local INTERNAL_ERROR = newResponse().status(500).send("Internal Server Error").output

local function prepareRequest(client, state)
    local buffer = state.input
    local head = state.head
    if not head then
        local headerEnd = buffer:find("\r\n\r\n", 1, true)

        if not headerEnd then
            if #buffer > MAX_HEADER_SIZE then
                return nil, 431, "Request Header Fields Too Large"
            end
            return nil
        end

        if headerEnd - 1 > MAX_HEADER_SIZE then
            return nil, 431, "Request Header Fields Too Large"
        end

        local headerBlock = buffer:sub(1, headerEnd - 1)
        local requestLine, headerLines = headerBlock:match("^([^\r\n]+)\r\n(.*)$")
        if not requestLine then
            requestLine = headerBlock
            headerLines = ""
        end

        local method, requestTarget, version =
            requestLine:match("^([%w!#$%%&'*+.^_`|~-]+) ([^%s]+) (HTTP/%d%.%d)$")

        if not method or requestTarget:sub(1, 1) ~= "/"
            or requestTarget:find("[%z\1-\31\127#]") then
            return nil, 400, "Bad Request"
        end
        local percent = 1
        while true do
            percent = requestTarget:find("%", percent, true)
            if not percent then break end
            local hex = requestTarget:sub(percent + 1, percent + 2)
            if not hex:match("^%x%x$") then
                return nil, 400, "Bad Request"
            end
            local byte = tonumber(hex, 16)
            if byte < 32 or byte == 127 then
                return nil, 400, "Bad Request"
            end
            percent = percent + 3
        end
        if version ~= "HTTP/1.1" and version ~= "HTTP/1.0" then
            return nil, 505, "HTTP Version Not Supported"
        end

        local headers = {}
        if headerLines ~= "" then
            for line in (headerLines .. "\r\n"):gmatch("(.-)\r\n") do
                local key, value = line:match("^([%w!#$%%&'*+.^_`|~-]+):[ \t]*(.*)$")
                if not key or value:find("[%z\1-\8\10-\31\127]") then
                    return nil, 400, "Bad Request"
                end

                key = key:lower()
                if headers[key] and (key == "content-length" or key == "host") then
                    return nil, 400, "Bad Request"
                end
                headers[key] = headers[key] and (headers[key] .. ", " .. value) or value
            end
        end

        if version == "HTTP/1.1" and (not headers.host or headers.host == "") then
            return nil, 400, "Bad Request"
        end
        if headers.host and headers.host:find("[%s/,#@\\]") then
            return nil, 400, "Bad Request"
        end

        if headers["transfer-encoding"] and headers["content-length"] then
            return nil, 400, "Bad Request"
        end
        if headers["transfer-encoding"] then
            return nil, 501, "Not Implemented"
        end
        if headers.expect then
            return nil, 417, "Expectation Failed"
        end

        local contentLength = 0
        if headers["content-length"] then
            if not headers["content-length"]:match("^%d+$") then
                return nil, 400, "Bad Request"
            end

            contentLength = tonumber(headers["content-length"])
            if not contentLength then
                return nil, 400, "Bad Request"
            elseif contentLength > MAX_BODY_SIZE then
                return nil, 413, "Content Too Large"
            end
        end
        head = {
            method = method, target = requestTarget, version = version,
            headers = headers, bodyStart = headerEnd + 4,
            contentLength = contentLength
        }
        state.head = head
        state.deadline = socket.gettime() + CLIENT_TIMEOUT
    end

    local body
    if state.bodyChunks then
        if state.bodySize < head.contentLength then
            return nil
        end
        body = table.concat(state.bodyChunks)
        state.bodyChunks = nil
        state.bodySize = nil
    else
        if #buffer - head.bodyStart + 1 < head.contentLength then
            state.bodyChunks = { buffer:sub(head.bodyStart) }
            state.bodySize = #state.bodyChunks[1]
            state.input = nil
            return nil
        end
        body = buffer:sub(head.bodyStart, head.bodyStart + head.contentLength - 1)
        state.remainder = buffer:sub(head.bodyStart + head.contentLength)
    end

    -- Release receive buffers before copying the request into a worker.
    state.input = nil
    state.head = nil
    local req = {
        method = head.method,
        path = head.target,
        version = head.version,
        headers = head.headers,
        query = {},
        params = {},
        body = body,
        ip = client:getpeername()
    }
    state.requests = (state.requests or 0) + 1
    req._keepAlive = state.requests < MAX_REQUESTS_PER_CONNECTION
        and not hasToken(head.headers.connection, "close")
        and (head.version == "HTTP/1.1" or hasToken(head.headers.connection, "keep-alive"))

    local routePath, queryString = req.path:match("^([^?]*)%?(.*)$")
    if routePath then
        req.path = routePath
        path_.parseQuery(queryString, req)
    end

    req.path = path_.normalize(req.path)
    req._normalized = true
    req.hostname = head.headers.host or ""
    return req
end

local function processRequest(app, req)
    function req.get(name)
        if type(name) ~= "string" then
            error("O nome do header precisa ser uma string")
        end
        return req.headers[name:lower()]
    end

    local res = newResponse(req.method, req.headers, req._keepAlive)
    local route = path_.findRoute(app, req)
    if not route and req.method == "HEAD" then
        local getRequest = { method = "GET", path = req.path, _normalized = true }
        route = path_.findRoute(app, getRequest)
        req.params = getRequest.params or {}
    end

    if not route then
        for _, mount in ipairs(app._staticMounts or {}) do
            if mount.prefix == "/" or req.path == mount.prefix
                or req.path:sub(1, #mount.prefix + 1) == mount.prefix .. "/" then
                route = mount
                break
            end
        end
    end
    if not route then
        local allowed = {}
        for _, method in ipairs(METHOD_ORDER) do
            if path_.findRoute(app,
                { method = method, path = req.path, _normalized = true }) then
                allowed[#allowed + 1] = method
                if method == "GET" and not path_.findRoute(app,
                    { method = "HEAD", path = req.path, _normalized = true }) then
                    allowed[#allowed + 1] = "HEAD"
                end
            end
        end
        if #allowed == 0 then
            res.status(404).send("Cannot " .. req.method .. " " .. req.path)
        else
            allowed[#allowed + 1] = "OPTIONS"
            res.headers.allow = table.concat(allowed, ", ")
            if req.method == "OPTIONS" then
                res.status(204).send("")
            else
                res.status(405).send("Method Not Allowed")
            end
        end
    else
        functions_.exe(route.stack, req, res)
    end

    return res.output, res.keepAlive
end

local function workerLoop(linda, app, wakeHost, wakePort)
    local workerSocket = require("socket")
    local wakeSender, socketErr = workerSocket.udp()
    if not wakeSender then
        linda:send("startupErrors", tostring(socketErr))
        return nil
    end
    wakeSender:settimeout(0)
    if set_finalizer then
        set_finalizer(function() pcall(wakeSender.close, wakeSender) end)
    end

    local connected, connectErr = wakeSender:setpeername(wakeHost, wakePort)
    if not connected then
        wakeSender:close()
        linda:send("startupErrors", tostring(connectErr))
        return nil
    end

    linda:send("ready", true)

    while true do
        local key, job = linda:receive("jobs", "stop")
        if key == "stop" then
            wakeSender:close()
            return true
        end

        local requestId = job._requestId
        job._requestId = nil
        local ok, output, keepAlive = pcall(processRequest, app, job)
        if not ok then
            if output == CANCEL_ERROR then error(output, 0) end
            io.stderr:write("Veloce worker error:\n", tostring(output), "\n")
            output = INTERNAL_ERROR
            keepAlive = false
        end

        local sent, sendErr = linda:send("results", {
            id = requestId,
            output = output,
            keepAlive = keepAlive
        })
        if not sent then
            wakeSender:close()
            error("Não foi possível retornar a resposta do worker: " .. tostring(sendErr))
        end
        -- Do not retain the previous request/response while waiting for work.
        job = nil
        output = nil

        local notified, notifyErr = wakeSender:send(WORKER_WAKE_SIGNAL)
        if not notified and notifyErr ~= "timeout" then
            wakeSender:close()
            error("Não foi possível acordar o event loop: " .. tostring(notifyErr))
        end
        -- Notifications can coalesce; the main loop drains the entire result queue per wake.
    end
end

local function listen(app, port, ...)
    if app._lifecycle.control then error("A aplicação já está em execução") end
    for _, worker in ipairs(app._lifecycle.workers or {}) do
        local status = worker.status
        if status ~= "done" and status ~= "error" and status ~= "cancelled" then
            error("Ainda há workers encerrando chamadas nativas da execução anterior")
        end
    end
    app._lifecycle.workers = nil
    local args = { ... }
    local host

    if type(args[1]) == "string" then
        host = table.remove(args, 1)
    end

    host = host or "*"

    for index, callback in ipairs(args) do
        if type(callback) ~= "function" then
            error(("Argumento #%d precisa ser uma function"):format(index))
        end
    end

    for _, routes in pairs(app._routes) do
        for _, route in ipairs(routes) do
            local stack = {}
            for _, handler in ipairs(app._middlewares) do
                stack[#stack + 1] = handler
            end
            for _, group in ipairs(route.groups or {}) do
                for _, handler in ipairs(group) do stack[#stack + 1] = handler end
            end
            for _, handler in ipairs(route.funcs) do
                stack[#stack + 1] = handler
            end
            route.stack = stack
        end
    end

    for _, mount in ipairs(app._staticMounts) do
        mount.stack = {}
        for _, handler in ipairs(app._middlewares) do mount.stack[#mount.stack + 1] = handler end
        for _, group in ipairs(mount.groups or {}) do
            for _, handler in ipairs(group) do mount.stack[#mount.stack + 1] = handler end
        end
        -- Capture only immutable configuration, not the mount's stack itself.
        local prefix, root, index, options = mount.prefix, mount.root, mount.index, mount.options
        mount.stack[#mount.stack + 1] = function(req, res)
            if req.method ~= "GET" and req.method ~= "HEAD" then
                res.headers.allow = "GET, HEAD, OPTIONS"
                return res.status(req.method == "OPTIONS" and 204 or 405).send("")
            end
            local relative = prefix == "/" and req.path:sub(2) or req.path:sub(#prefix + 1):gsub("^/", "")
            relative = relative:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
            local files = require("veloce.utils.files")
            local resolved, attrs = files.resolve(root, relative)
            if not resolved then return res.status(attrs).send(attrs == 403 and "Forbidden" or "Not Found") end
            if attrs.mode == "directory" then
                if not index then return res.status(404).send("Not Found") end
                relative = (relative == "" and "" or relative .. "/") .. index
            end
            return res.sendFile(relative, { root = root, maxSize = options.maxSize,
                cacheControl = options.cacheControl, etag = options.etag })
        end
    end

    local server, err = socket.bind(host, port, MAX_CLIENTS * 2)
    if not server then
        error(("Não foi possível iniciar o servidor em %s:%s: %s")
            :format(host, tostring(port), tostring(err)))
    end

    server:setoption("reuseaddr", true)
    server:settimeout(0)

    local wakeReceiver, udpErr = socket.udp()
    if not wakeReceiver then
        server:close()
        error("Não foi possível criar o socket de wake-up: " .. tostring(udpErr))
    end
    local wakeBound, wakeErr = wakeReceiver:setsockname("127.0.0.1", 0)
    if not wakeBound then
        wakeReceiver:close()
        server:close()
        error("Não foi possível criar o socket de wake-up: " .. tostring(wakeErr))
    end
    wakeReceiver:settimeout(0)
    local wakeHost, wakePort = wakeReceiver:getsockname()
    if not wakeHost or not wakePort then
        wakeReceiver:close()
        server:close()
        error("Não foi possível consultar o socket de wake-up")
    end

    for _, moduleName in ipairs(app._workerRequires) do
        local ok, moduleErr = pcall(lanes.require, moduleName)
        if not ok then
            wakeReceiver:close()
            server:close()
            error(("Não foi possível registrar o módulo worker '%s': %s")
                :format(moduleName, tostring(moduleErr)))
        end
    end

    local linda = lanes.linda("veloce-http")
    linda:limit("jobs", MAX_CLIENTS)
    linda:limit("results", MAX_CLIENTS)
    linda:limit("shutdown", 1)
    app._lifecycle.control = linda
    app._lifecycle.host, app._lifecycle.port = wakeHost, wakePort

    local workerGenerator = lanes.gen(
        "*",
        { required = app._workerRequires },
        workerLoop
    )
    local workerApp = {
        _routeLookup = app._routeLookup,
        _dynamicRoutes = app._dynamicRoutes,
        _staticMounts = app._staticMounts
    }
    local workers = {}
    for index = 1, app._workers do
        local ok, worker = pcall(
            workerGenerator, linda, workerApp, wakeHost, wakePort
        )
        if not ok then
            app._lifecycle.control = nil
            for _ = 1, #workers do
                linda:send("stop", true)
            end
            wakeReceiver:close()
            server:close()
            error(("Não foi possível iniciar o worker #%d: %s")
                :format(index, tostring(worker)))
        end
        workers[#workers + 1] = worker
    end

    for _ = 1, #workers do
        local key, startupErr = linda:receive(
            10, "ready", "startupErrors"
        )
        if key ~= "ready" then
            app._lifecycle.control = nil
            for _ = 1, #workers do
                linda:send("stop", true)
            end
            wakeReceiver:close()
            server:close()
            if key == "startupErrors" then
                error("Não foi possível iniciar o wake-up dos workers: "
                    .. tostring(startupErr))
            end
            error("Timeout ao iniciar os workers do servidor")
        end
    end

    local clients = {}
    local clientCount = 0
    local requestClients = {}
    local nextRequestId = 0
    local shutdownDeadline

    local function closeClient(client)
        local state = clients[client]
        if not state then return end
        if state.requestId then
            requestClients[state.requestId] = nil
        end
        if state.file then state.file:close() end
        clients[client] = nil
        clientCount = clientCount - 1
        client:close()
    end

    local function failServer(message)
        for client in pairs(clients) do
            closeClient(client)
        end
        wakeReceiver:close()
        if server then server:close() end
        app._lifecycle.control = nil

        for _ = 1, #workers do
            local stopped, stopErr = linda:send("stop", true)
            if not stopped then
                io.stderr:write(
                    "Veloce could not stop a worker: ",
                    tostring(stopErr),
                    "\n"
                )
            end
        end

        error(message, 0)
    end

    local function consumeInput(ready, state, chunk)
        if state.bodyChunks then
            local remaining = state.head.contentLength - state.bodySize
            if #chunk > remaining then
                state.remainder = chunk:sub(remaining + 1)
                chunk = chunk:sub(1, remaining)
            end
            state.bodyChunks[#state.bodyChunks + 1] = chunk
            state.bodySize = state.bodySize + #chunk
        else
            state.input = state.input .. chunk
        end
        local ok, requestOrErrorCode, errorCode, errorMessage = pcall(
            prepareRequest, ready, state
        )

        if not ok then
            state.input = nil
            state.head = nil
            state.bodyChunks = nil
            state.bodySize = nil
            io.stderr:write(
                "Veloce request processing error:\n",
                tostring(requestOrErrorCode),
                "\n"
            )
            state.output = INTERNAL_ERROR
            state.offset = 1
            state.deadline = socket.gettime() + CLIENT_TIMEOUT
        elseif requestOrErrorCode then
            nextRequestId = nextRequestId + 1
            local requestId = nextRequestId
            requestOrErrorCode._requestId = requestId
            local queued = linda:send(0, "jobs", requestOrErrorCode)

            if queued then
                requestClients[requestId] = ready
                state.pending = true
                state.requestId = requestId
                state.input = nil
                state.head = nil
                state.bodyChunks = nil
                state.bodySize = nil
                state.deadline = socket.gettime() + CLIENT_TIMEOUT
            else
                state.input = nil
                state.head = nil
                state.bodyChunks = nil
                state.bodySize = nil
                state.output = SERVER_BUSY
                state.offset = 1
                state.deadline = socket.gettime() + CLIENT_TIMEOUT
            end
        elseif errorCode then
            state.input = nil
            state.head = nil
            state.bodyChunks = nil
            state.bodySize = nil
            local res = newResponse()
            res.status(errorCode).send(errorMessage)
            state.output = res.output
            state.offset = 1
            state.deadline = socket.gettime() + CLIENT_TIMEOUT
        end
    end

    local function collectResults()
        while true do
            local batch = { linda:receive(0, linda.batched, "results", 1, 32) }
            if batch[1] ~= "results" then
                break
            end
            local now = socket.gettime()
            for index = 2, #batch do
                local result = batch[index]
                local client = requestClients[result.id]
                requestClients[result.id] = nil
                local state = client and clients[client]
                if state then
                    if now >= state.deadline then
                        closeClient(client)
                    else
                        state.pending = nil
                        state.requestId = nil
                        state.output = result.output
                        state.keepAlive = result.keepAlive and not shutdownDeadline
                        if type(state.output) == "table" then
                            local descriptor = state.output
                            local safePath = descriptor.path
                            if descriptor.root then
                                safePath = require("veloce.utils.files").resolve(descriptor.root, descriptor.relative)
                            end
                            local file = safePath and io.open(safePath, "rb")
                            local size = file and file:seek("end")
                            if not file or size ~= descriptor.size or not file:seek("set", 0) then
                                if file then file:close() end
                                state.output = INTERNAL_ERROR
                                state.keepAlive = false
                            else
                                state.file = file
                                state.fileRemaining = size
                                state.output = descriptor.headers
                            end
                        end
                        state.offset = 1
                        state.deadline = now + CLIENT_TIMEOUT
                    end
                end
            end
        end
    end

    local function drainWakeSignals()
        while true do
            local signal, receiveErr = wakeReceiver:receivefrom(1)
            if signal then
                -- Wake signals are coalesced; the Linda results queue is authoritative.
            elseif receiveErr == "timeout" then
                break
            else
                failServer("Falha ao receber sinal de wake-up: "
                    .. tostring(receiveErr))
            end
        end
    end

    for _, callback in ipairs(args) do
        local ok, callbackErr = pcall(callback, port, host)
        if not ok then
            failServer("Falha no callback de inicialização: "
                .. tostring(callbackErr))
        end
    end

    while true do
        local shutdownKey, grace = linda:receive(0, "shutdown")
        if shutdownKey == "shutdown" and not shutdownDeadline then
            shutdownDeadline = socket.gettime() + grace
            server:close()
            server = nil
            for client, state in pairs(clients) do
                state.keepAlive = false
                if not state.pending and not state.output then closeClient(client) end
            end
        end
        if shutdownDeadline then
            if socket.gettime() >= shutdownDeadline then
                for client in pairs(clients) do closeClient(client) end
            end
            if clientCount == 0 then break end
        end
        collectResults()

        local readable = {}
        if server then readable[#readable + 1] = server end
        local writable = {}

        readable[#readable + 1] = wakeReceiver
        for client, state in pairs(clients) do
            if state.output then
                writable[#writable + 1] = client
            elseif not state.pending then
                readable[#readable + 1] = client
            end
        end

        local selectTimeout
        local now = socket.gettime()
        for _, state in pairs(clients) do
            local untilTimeout = state.deadline - now
            if selectTimeout == nil or untilTimeout < selectTimeout then
                selectTimeout = math.max(0, untilTimeout)
            end
        end
        if shutdownDeadline then
            selectTimeout = math.min(selectTimeout or math.huge,
                math.max(0, shutdownDeadline - socket.gettime()))
        end

        local readyRead, readyWrite, selectErr =
            socket.select(readable, writable, selectTimeout)
        if not readyRead then
            if selectErr ~= "timeout" then
                failServer("Falha no loop de I/O: " .. tostring(selectErr))
            end
        else
            for _, ready in ipairs(readyRead) do
                if ready == server then
                    for _ = 1, MAX_ACCEPTS_PER_TICK do
                        local client, acceptErr = server:accept()
                        if not client then
                            if acceptErr ~= "timeout" then
                                failServer("Falha ao aceitar conexão: "
                                    .. tostring(acceptErr))
                            end
                            break
                        end

                        client:settimeout(0)
                        if clientCount >= MAX_CLIENTS then
                            client:send(SERVICE_UNAVAILABLE)
                            client:close()
                        else
                            clients[client] = {
                                input = "",
                                deadline = socket.gettime() + HEADER_TIMEOUT
                            }
                            clientCount = clientCount + 1
                        end
                    end
                elseif ready == wakeReceiver then
                    drainWakeSignals()
                else
                    local state = clients[ready]
                    if state and socket.gettime() >= state.deadline then
                        closeClient(ready)
                        state = nil
                    end
                    if state then
                        local data, receiveErr, partial = ready:receive(READ_SIZE)
                        local chunk = data or partial

                        if chunk and #chunk > 0 then
                            consumeInput(ready, state, chunk)
                        elseif receiveErr ~= "timeout" then
                            closeClient(ready)
                        end
                    end
                end
            end

            collectResults()

            for _, client in ipairs(readyWrite) do
                local state = clients[client]
                if state then
                    local lastSent, sendErr, partial =
                        client:send(state.output, state.offset)
                    lastSent = lastSent or partial

                    if lastSent and lastSent >= state.offset then
                        state.offset = lastSent + 1
                        state.deadline = socket.gettime() + CLIENT_TIMEOUT
                    end

                    if state.offset > #state.output then
                        if state.file and state.fileRemaining > 0 then
                            local chunk = state.file:read(math.min(FILE_CHUNK_SIZE, state.fileRemaining))
                            if not chunk or #chunk == 0 then
                                closeClient(client)
                            else
                                state.fileRemaining = state.fileRemaining - #chunk
                                state.output = chunk
                                state.offset = 1
                            end
                        else
                            if state.file then
                                state.file:close()
                                state.file = nil
                                state.fileRemaining = nil
                            end
                            if state.keepAlive and not shutdownDeadline then
                                state.keepAlive = nil
                                state.output = nil
                                state.offset = nil
                                state.input = ""
                                state.deadline = socket.gettime() + KEEP_ALIVE_TIMEOUT
                                local buffered = state.remainder
                                state.remainder = nil
                                if buffered and #buffered > 0 then
                                    consumeInput(client, state, buffered)
                                end
                            else
                                closeClient(client)
                            end
                        end
                    elseif sendErr and sendErr ~= "timeout" then
                        closeClient(client)
                    end
                end
            end

        end

        local now = socket.gettime()
        for client, state in pairs(clients) do
            if now >= state.deadline then
                closeClient(client)
            end
        end
    end
    -- Never force-kill OS threads: native calls may need to return before
    -- cooperative cancellation can take effect.
    linda:set("jobs")
    for _ = 1, #workers do linda:send(0, "stop", true) end
    local pendingWorkers = 0
    for _, worker in ipairs(workers) do
        worker:join(0.01)
        if worker.status ~= "done" and worker.status ~= "error" and worker.status ~= "cancelled" then
            worker:cancel("count", 1000, 0)
            pendingWorkers = pendingWorkers + 1
        end
    end
    wakeReceiver:close()
    app._lifecycle.control = nil
    app._lifecycle.workers = pendingWorkers > 0 and workers or nil
    return true, pendingWorkers
end

return listen
