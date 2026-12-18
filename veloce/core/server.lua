local lanesModule = require("lanes")
local lanes = lanesModule.gen and lanesModule or lanesModule.configure()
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
local MAX_BODY_SIZE = 1048576
local MAX_CLIENTS = 256
local MAX_ACCEPTS_PER_TICK = 64
local CLIENT_TIMEOUT = 30
local HEADER_TIMEOUT = 10
local READ_SIZE = 8192
local WORKER_WAKE_SIGNAL = "w"
local METHOD_ORDER = { "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE" }

local function newResponse(method)
    local res = {
        statuscode = 200,
        headers = {},
        finished = false
    }

    function res.status(code)
        if type(code) ~= "number" or code % 1 ~= 0 or code < 100 or code > 599 then
            error("O status code precisa ser um inteiro entre 100 e 599")
        end

        res.statuscode = code
        return res
    end

    function res.type(typeStr)
        res.headers["content-type"] = mimeTypes[typeStr] or typeStr
        return res
    end

    function res.json(data)
        res.type("json")
        return res.send(json_.encode(data))
    end

    function res.redirect(url, code)
        res.headers.location = url
        return res.status(code or 302).send("")
    end

    function res.send(body)
        if res.finished then
            return res
        end

        body = tostring(body or "")
        local noBody = res.statuscode < 200 or res.statuscode == 204
            or res.statuscode == 205
            or res.statuscode == 304
        if noBody then
            body = ""
            res.headers["content-type"] = nil
            res.headers["content-length"] = nil
        else
            res.headers["content-type"] =
                res.headers["content-type"] or "text/plain; charset=utf-8"
            res.headers["content-length"] = #body
        end
        res.headers.connection = "close"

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
        body = table.concat(state.bodyChunks):sub(1, head.contentLength)
    else
        if #buffer - head.bodyStart + 1 < head.contentLength then
            state.bodyChunks = { buffer:sub(head.bodyStart) }
            state.bodySize = #state.bodyChunks[1]
            state.input = nil
            return nil
        end
        body = buffer:sub(head.bodyStart, head.bodyStart + head.contentLength - 1)
    end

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

    local res = newResponse(req.method)
    local route = path_.findRoute(app, req)
    if not route and req.method == "HEAD" then
        local getRequest = { method = "GET", path = req.path, _normalized = true }
        route = path_.findRoute(app, getRequest)
        req.params = getRequest.params or {}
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

    return res.output
end

local function workerLoop(linda, app, wakeHost, wakePort)
    local workerSocket = require("socket")
    local wakeSender, socketErr = workerSocket.udp()
    if not wakeSender then
        linda:send("startupErrors", tostring(socketErr))
        return nil
    end
    wakeSender:settimeout(0)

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

        local ok, output = pcall(processRequest, app, job.request)
        if not ok then
            io.stderr:write("Veloce worker error:\n", tostring(output), "\n")
            output = INTERNAL_ERROR
        end

        local sent, sendErr = linda:send("results", {
            id = job.id,
            output = output
        })
        if not sent then
            wakeSender:close()
            error("Não foi possível retornar a resposta do worker: " .. tostring(sendErr))
        end

        local notified, notifyErr = wakeSender:send(WORKER_WAKE_SIGNAL)
        if not notified and notifyErr ~= "timeout" then
            wakeSender:close()
            error("Não foi possível acordar o event loop: " .. tostring(notifyErr))
        end
        -- Notifications can coalesce; the main loop drains the entire result queue per wake.
    end
end

local function listen(app, port, ...)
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
            for _, handler in ipairs(route.funcs) do
                stack[#stack + 1] = handler
            end
            route.stack = stack
        end
    end

    local server, err = socket.bind(host, port)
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

    local workerGenerator = lanes.gen(
        "*",
        { required = app._workerRequires },
        workerLoop
    )
    local workerApp = {
        _routeLookup = app._routeLookup,
        _dynamicRoutes = app._dynamicRoutes
    }
    local workers = {}
    for index = 1, app._workers do
        local ok, worker = pcall(
            workerGenerator, linda, workerApp, wakeHost, wakePort
        )
        if not ok then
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

    local function closeClient(client)
        local state = clients[client]
        if not state then return end
        if state.requestId then
            requestClients[state.requestId] = nil
        end
        clients[client] = nil
        clientCount = clientCount - 1
        client:close()
    end

    local function failServer(message)
        for client in pairs(clients) do
            closeClient(client)
        end
        wakeReceiver:close()
        server:close()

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

    local function collectResults()
        while true do
            local key, result = linda:receive(0, "results")
            if key ~= "results" then
                break
            end

            local client = requestClients[result.id]
            requestClients[result.id] = nil
            local state = client and clients[client]
            if state then
                if socket.gettime() >= state.deadline then
                    closeClient(client)
                else
                    state.pending = nil
                    state.requestId = nil
                    state.output = result.output
                    state.offset = 1
                    state.deadline = socket.gettime() + CLIENT_TIMEOUT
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
        collectResults()

        local readable = { server }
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
                            if state.bodyChunks then
                                state.bodyChunks[#state.bodyChunks + 1] = chunk
                                state.bodySize = state.bodySize + #chunk
                            else
                                state.input = state.input .. chunk
                            end
                            local ok, requestOrErrorCode, errorCode, errorMessage = pcall(
                                prepareRequest, ready, state
                            )

                            if not ok then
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
                                local queued = linda:send(0, "jobs", {
                                    id = requestId,
                                    request = requestOrErrorCode
                                })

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
                                    state.output = SERVER_BUSY
                                    state.offset = 1
                                    state.deadline = socket.gettime() + CLIENT_TIMEOUT
                                end
                            elseif errorCode then
                                local res = newResponse()
                                res.status(errorCode).send(errorMessage)
                                state.output = res.output
                                state.offset = 1
                                state.deadline = socket.gettime() + CLIENT_TIMEOUT
                            end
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
                        closeClient(client)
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
end

return listen
