package.path = "./?.lua;./?/init.lua;" .. package.path

local App = require("veloce")
local lanesModule = require("lanes")
local lanes = lanesModule.gen and lanesModule or lanesModule.configure()
local socket = lanes.require("socket")
local json = require("veloce.utils.json")

local host = "127.0.0.1"
local port = 38081
local workerCount = tonumber(os.getenv("VELOCE_TEST_WORKERS")) or 4

local function connect()
    local lastError
    for _ = 1, 50 do
        local client = assert(socket.tcp())
        client:settimeout(2)
        local connected, err = client:connect(host, port)
        if connected then
            return client
        end

        lastError = err
        client:close()
        socket.sleep(0.1)
    end

    error("Test server did not start: " .. tostring(lastError))
end

local function sendRaw(raw, quiet)
    if not raw:lower():find("connection:", 1, true) then
        raw = raw:gsub("\r\n\r\n", "\r\nConnection: close\r\n\r\n", 1)
    end
    local start = socket.gettime()
    local client = connect()
    local sent, err, partial = client:send(raw)
    assert(sent or partial, err)

    local response, receiveErr, received = client:receive("*a")
    client:close()
    response = response or received
    assert(response and #response > 0, receiveErr or "empty HTTP response")

    local statusEnd = assert(response:find("\r\n", 1, true))
    local headerEnd = assert(response:find("\r\n\r\n", 1, true))
    local statusLine = response:sub(1, statusEnd - 1)
    local statusCode = tonumber(statusLine:match("^HTTP/1%.1 (%d%d%d)"))
    assert(statusCode, "invalid response status line: " .. statusLine)

    local headers = {}
    local headerBlock = response:sub(statusEnd + 2, headerEnd - 1)
    for line in headerBlock:gmatch("[^\r\n]+") do
        local name, value = line:match("^([^:]+):%s*(.*)$")
        assert(name, "invalid response header: " .. line)
        headers[name:lower()] = value
    end

    local parsedResponse = {
        status = statusCode,
        headers = headers,
        body = response:sub(headerEnd + 4),
        raw = response
    }

    local requestLine = raw:match("^([^\r\n]+)") or "raw request"
    if #requestLine > 70 then
        requestLine = requestLine:sub(1, 67) .. "..."
    end

    local bodyLog = parsedResponse.body:gsub("\r", "\\r"):gsub("\n", "\\n")
    if #bodyLog > 120 then
        bodyLog = bodyLog:sub(1, 117) .. "..."
    end

    local responseDetails = ""
    if headers.location then
        responseDetails = responseDetails .. " location=" .. headers.location
    end
    if headers["content-type"] then
        responseDetails = responseDetails .. " type=" .. headers["content-type"]
    end

    if not quiet then
        print(("%3d %6.1f ms %s%s body=%q"):format(
            statusCode,
            (socket.gettime() - start) * 1000,
            requestLine,
            responseDetails,
            bodyLog
        ))
    end

    return parsedResponse
end

local function request(method, path, headers, body, quiet)
    headers = headers or {}
    local lines = {
        method .. " " .. path .. " HTTP/1.1",
        "Host: localhost"
    }

    for name, value in pairs(headers) do
        lines[#lines + 1] = name .. ": " .. value
    end

    if body ~= nil and headers["Content-Length"] == nil then
        lines[#lines + 1] = "Content-Length: " .. #body
    end

    return sendRaw(
        table.concat(lines, "\r\n") .. "\r\n\r\n" .. (body or ""),
        quiet
    )
end

local function readPersistent(client, headOnly)
    local line = assert(client:receive("*l"))
    local status = assert(tonumber(line:match("^HTTP/1%.1 (%d%d%d)")))
    local headers = {}
    while true do
        local header = assert(client:receive("*l"))
        if header == "" then break end
        local name, value = header:match("^([^:]+):%s*(.*)$")
        headers[name:lower()] = value
    end
    local body = ""
    if not headOnly and status ~= 204 and status ~= 304 then
        local size = assert(tonumber(headers["content-length"]), "persistent response needs framing")
        if size > 0 then body = assert(client:receive(size)) end
    end
    return { status = status, headers = headers, body = body }
end

local persistent = connect()
for index = 1, 100 do
    assert(persistent:send("GET /fast?id=" .. index .. " HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    local reply = readPersistent(persistent)
    assert(reply.status == 200 and reply.body == tostring(index))
    assert(reply.headers.connection == (index == 100 and "close" or "keep-alive"))
end
local _, capError = persistent:receive(1)
assert(capError == "closed", "keep-alive request cap must close the connection")
persistent:close()

local pipeline = connect()
assert(pipeline:send("POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\na"))
socket.sleep(0.02)
assert(pipeline:send("bcdeGET /fast?id=next HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"))
assert(readPersistent(pipeline).body == "abcde")
assert(readPersistent(pipeline).body == "next")
pipeline:close()

local reused = connect()
assert(reused:send("HEAD /file-auto-type HTTP/1.1\r\nHost: localhost\r\n\r\n"
    .. "GET /file-binary HTTP/1.1\r\nHost: localhost\r\n\r\n"
    .. "GET /reset-content HTTP/1.1\r\nHost: localhost\r\n\r\n"
    .. "GET /fast?id=last HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"))
assert(readPersistent(reused, true).status == 200)
assert(readPersistent(reused).body == "binary\0\255\r\n")
assert(readPersistent(reused).status == 205)
assert(readPersistent(reused).body == "last")
reused:close()

local legacy = connect()
assert(legacy:send("GET /fast?id=legacy HTTP/1.0\r\n\r\n"))
assert(readPersistent(legacy).headers.connection == "close")
legacy:close()
legacy = connect()
assert(legacy:send("GET /fast?id=one HTTP/1.0\r\nConnection: Keep-Alive\r\n\r\n"))
assert(readPersistent(legacy).headers.connection == "keep-alive")
assert(legacy:send("GET /fast?id=two HTTP/1.0\r\nConnection: keep-alive, CLOSE\r\n\r\n"))
assert(readPersistent(legacy).headers.connection == "close")
legacy:close()

local streamPath = os.tmpname()
local streamFile = assert(io.open(streamPath, "wb"))
local streamChunk = string.rep("stream\0\255", 8192)
for _ = 1, 64 do assert(streamFile:write(streamChunk)) end
streamFile:close()
local streaming = connect()
assert(streaming:send("GET /stream-test?path=" .. streamPath .. " HTTP/1.1\r\nHost: localhost\r\n\r\n"))
local streamed = readPersistent(streaming)
assert(streamed.status == 200 and #streamed.body == #streamChunk * 64)
for index = 1, 64 do
    assert(streamed.body:sub((index - 1) * #streamChunk + 1, index * #streamChunk) == streamChunk)
end
assert(streaming:send("GET /fast?id=after-file HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"))
assert(readPersistent(streaming).body == "after-file")
streaming:close()
for _ = 1, 8 do
    local aborted = connect()
    assert(aborted:send("GET /stream-test?path=" .. streamPath .. " HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    assert(aborted:receive("*l"))
    aborted:close()
end
os.remove(streamPath)
assert(request("GET", "/fast?id=alive").body == "alive")
if workerCount == 1 then
    local idle = connect()
    assert(idle:send("GET /fast?id=idle HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    assert(readPersistent(idle).body == "idle")
    idle:settimeout(12)
    local _, idleError = idle:receive(1)
    assert(idleError == "closed", "idle keep-alive connection must expire")
    idle:close()
end

local response = request("GET", "/")
assert(response.status == 200 and json.decode(response.body).ok)
assert(response.headers["x-powered-by"] == "veloce-test")
for _, alias in ipairs({ "/api/v1/users/42", "/api/v1/people/42" }) do
    local groupResponse = request("GET", alias)
    local groupBody = json.decode(groupResponse.body)
    assert(groupBody.id == "42" and groupBody.trace == "first,second,api,v1")
end
assert(request("GET", "/public").body == "<h1>Public Veloce</h1>\n")
local css = request("GET", "/public/nested/style.css")
assert(css.status == 200 and css.headers["content-type"] == "text/css; charset=utf-8")
assert(request("GET", "/api/docs").body == "<h1>Public Veloce</h1>\n")
assert(request("GET", "/no-index").status == 404)
assert(request("GET", "/private/index.html").body == "private")
assert(request("GET", "/private/index.html", { ["X-Access"] = "ok" }).status == 200)
assert(request("HEAD", "/public/index.html").body == "")
assert(request("GET", "/public/explicit").body == "explicit route")
assert(request("GET", "/publicity/index.html").status == 404)
assert(request("GET", "/public/missing.txt").status == 404)
assert(request("POST", "/public/index.html").status == 405)
assert(request("OPTIONS", "/public/index.html").status == 204)
for _, attack in ipairs({ "../page.HTML", "%2e%2e/page.HTML", "%2e%2e%2fpage.HTML",
    ".secret", "%2esecret", "nested%5c..%5c.secret", "escape.html", "escape-dir/page.HTML" }) do
    assert(request("GET", "/public/" .. attack).status == 403, "public path must be blocked: " .. attack)
end
local falseResponse = request("GET", "/false-body")
assert(falseResponse.status == 200 and falseResponse.body == "false")
local finishedResponse = request("GET", "/finished-response")
assert(finishedResponse.status == 200 and finishedResponse.body == "finished")
local tinyFile = request("GET", "/file-large-limit")
assert(tinyFile.status == 200 and tinyFile.body == "<h1>Veloce</h1>\n")

local fixture = assert(io.open("README.md", "rb"))
local fixtureBody = fixture:read("*a")
fixture:close()
response = request("GET", "/file")
assert(response.status == 200 and response.body == fixtureBody)
assert(response.headers["content-type"] == "application/octet-stream")
assert(tonumber(response.headers["content-length"]) == #fixtureBody)
response = request("HEAD", "/file")
assert(response.status == 200 and response.body == "")
assert(tonumber(response.headers["content-length"]) == #fixtureBody)
response = request("GET", "/file-binary")
assert(response.status == 200 and response.body == "binary\0\255\r\n")
assert(response.headers["content-type"] == "application/octet-stream")
response = request("GET", "/file-html")
assert(response.status == 201 and response.headers["content-type"] == "text/html; charset=utf-8")
response = request("GET", "/file-auto-type")
assert(response.status == 200 and response.body == "<h1>Veloce</h1>\n")
assert(response.headers["content-type"] == "text/html; charset=utf-8")
response = request("GET", "/file-missing")
local cached = request("GET", "/file-auto-type")
assert(cached.headers.etag and cached.headers["x-content-type-options"] == "nosniff")
local conditional = request("GET", "/file-auto-type", { ["If-None-Match"] = cached.headers.etag })
assert(conditional.status == 304 and conditional.body == "")
conditional = request("GET", "/file-auto-type", { ["If-None-Match"] = '"different"' })
assert(conditional.status == 200 and conditional.body == cached.body)
conditional = request("GET", "/file-auto-type", { ["If-None-Match"] = "*" })
assert(conditional.status == 304)
local download = request("GET", "/file-download")
assert(download.status == 200)
assert(download.headers["content-disposition"] == 'attachment; filename="page___.html"')
assert(download.headers["cache-control"] == "public, max-age=60")
assert(request("GET", "/file-limited").status == 413)
assert(request("HEAD", "/file-limited").status == 413)
assert(response.status == 404 and not response.body:find("tests/", 1, true))
response = request("GET", "/file-invalid")
assert(response.status == 500)

response = request("GET", "/json")
local data = json.decode(response.body)
assert(response.status == 200 and data.ok and data.count == 3)
assert(data.values[1] == 1 and data.values[3] == 3)
assert(response.headers["content-type"] == "application/json; charset=utf-8")

response = request("GET", "/query?tag=one+two&tag=three")
data = json.decode(response.body)
assert(data.tag[1] == "one two" and data.tag[2] == "three")

response = request("GET", "/header", { ["X-Test"] = "value" })
assert(response.status == 200 and response.body == "value")

response = request("GET", "/middleware")
assert(response.body == "first,second")

response = request("GET", "/blocked")
assert(response.status == 403 and response.body == "blocked")

response = request("GET", "/normalized")
assert(response.status == 200 and response.body == "normalized")

response = request("GET", "/users/me")
assert(response.status == 200 and response.body == "static")

response = request("GET", "/users/a%20b")
assert(response.status == 200 and response.body == "a b")

response = request("HEAD", "/users/a%20b")
assert(response.status == 200 and response.body == "")
assert(tonumber(response.headers["content-length"]) == 3)

response = request("GET", "/users/a+b")
assert(response.status == 200 and response.body == "a+b")

response = request("GET", "/missing")
assert(response.status == 404 and response.body == "Cannot GET /missing")

response = request("GET", "/empty")
assert(response.status == 404 and response.body == "Not Found")

response = request("GET", "/status")
assert(response.status == 499 and response.body == "custom status")
assert(response.raw:find("HTTP/1.1 499 Unknown Status", 1, true))

response = request("GET", "/invalid-status")
assert(response.status == 500 and response.body == "Internal Server Error")

response = request("GET", "/typed")
assert(response.headers["content-type"] == "text/html; charset=utf-8")
assert(response.body == "<p>typed response</p>")

response = request("HEAD", "/typed")
assert(response.status == 200 and response.body == "")
assert(tonumber(response.headers["content-length"]) == #"<p>typed response</p>")

response = request("HEAD", "/head-only")
assert(response.status == 202 and response.body == "")
assert(tonumber(response.headers["content-length"]) == #"hidden")

response = request("POST", "/typed")
assert(response.status == 405 and response.headers.allow == "GET, HEAD, OPTIONS")

response = request("OPTIONS", "/typed")
assert(response.status == 204 and response.headers.allow == "GET, HEAD, OPTIONS")
assert(response.body == "" and response.headers["content-length"] == nil)

response = request("GET", "/not-modified")
assert(response.status == 304 and response.body == "")
assert(response.headers["content-length"] == nil)

response = request("GET", "/reset-content")
assert(response.status == 205 and response.body == "")

response = request("GET", "/redirect")
assert(response.status == 302 and response.headers.location == "/json")

response = request("GET", "/redirect-301")
assert(response.status == 301 and response.headers.location == "/json")

response = request("GET", "/error")
assert(response.status == 500 and response.body == "Internal Server Error")

response = request("GET", "/bad-header")
assert(response.status == 500 and not response.raw:find("Injected: yes", 1, true))

response = request("POST", "/echo", nil, "request body")
assert(response.status == 201 and response.body == "request body")

local fragmented = connect()
assert(fragmented:send("POST /echo HTTP/1.1\r\nHost: local"))
socket.sleep(0.01)
assert(fragmented:send("host\r\nConnection: close\r\nContent-Length: 11\r\n\r\nhello"))
socket.sleep(0.01)
assert(fragmented:send(" world"))
local fragmentedResponse, fragmentedErr, fragmentedPartial = fragmented:receive("*a")
fragmented:close()
fragmentedResponse = fragmentedResponse or fragmentedPartial
assert(fragmentedResponse and fragmentedResponse:find("\r\n\r\nhello world", 1, true),
    fragmentedErr)

local largeBody = string.rep("x", 100000)
local bounded = connect()
assert(bounded:send("POST /echo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Length: 5\r\n\r\na"))
socket.sleep(0.02)
assert(bounded:send("bcdeEXTRA-BYTES"))
local boundedFull, _, boundedPartial = bounded:receive("*a")
bounded:close()
local boundedResponse = boundedFull or boundedPartial
assert(boundedResponse and boundedResponse:match("\r\n\r\n(.*)$") == "abcde",
    "fragmented request must retain only its declared body")
response = request("POST", "/echo", nil, largeBody, true)
assert(response.status == 201 and response.body == largeBody)

response = request("PUT", "/echo", nil, "updated")
assert(response.status == 202 and response.body == "updated")

response = request("PATCH", "/resource", nil, "patched")
assert(response.status == 200 and response.body == "patched")

response = request("DELETE", "/resource")
assert(response.status == 204 and response.body == "")
assert(response.headers["content-length"] == nil)

response = sendRaw("not an HTTP request\r\n\r\n")
assert(response.status == 400)

response = sendRaw("GET / HTTP/1.1\r\n\r\n")
assert(response.status == 400)

response = sendRaw("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n")
assert(response.status == 400)

response = sendRaw("GET / HTTP/2.0\r\nHost: a\r\n\r\n")
assert(response.status == 505)

response = sendRaw("GET example.com HTTP/1.1\r\nHost: a\r\n\r\n")
assert(response.status == 400)

response = sendRaw("GET /bad%0dpath HTTP/1.1\r\nHost: a\r\n\r\n")
assert(response.status == 400)

response = sendRaw("GET /bad%zz HTTP/1.1\r\nHost: a\r\n\r\n")
assert(response.status == 400)

response = sendRaw("GET / HTTP/1.1\r\nHost: a,b\r\n\r\n")
assert(response.status == 400)

response = sendRaw(
    "POST /echo HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\n"
        .. "Transfer-Encoding: chunked\r\n\r\nx"
)
assert(response.status == 400)

response = sendRaw(
    "POST /echo HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\n\r\n"
)
assert(response.status == 417)

response = sendRaw("GET / HTTP/1.1\r\nHost: a\r\n\r\n")
assert(response.status == 200)

response = request("POST", "/echo", { ["Content-Length"] = "nope" }, "")
assert(response.status == 400)

response = sendRaw(
    "POST /echo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
        .. "Content-Length: 1\r\nContent-Length: 1\r\n\r\nx"
)
assert(response.status == 400)

response = sendRaw(
    "POST /echo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
        .. "Transfer-Encoding: chunked\r\n\r\n"
)
assert(response.status == 501)

response = sendRaw(
    "POST /echo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
        .. "Content-Length: 1048577\r\n\r\n"
)
assert(response.status == 413)

response = sendRaw(
    "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nX-Large: "
        .. string.rep("a", 17000)
        .. "\r\n\r\n"
)
assert(response.status == 431)

local burstWorker = lanes.gen(
    "*",
    { required = { "socket", "socket.core" } },
    function(targetHost, targetPort, requestPath)
        local clientSocket = require("socket")
        local client = assert(clientSocket.tcp())
        client:settimeout(5)
        assert(client:connect(targetHost, targetPort))
        assert(client:send(
            "GET " .. requestPath .. " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        ))
        local rawResponse, err, partial = client:receive("*a")
        client:close()
        rawResponse = rawResponse or partial
        assert(rawResponse and #rawResponse > 0, err)
        return rawResponse
    end
)

for attempt = 1, 2 do
    local burst = {}
    for index = 1, 64 do
        burst[index] = burstWorker(
            host, port, "/fast?id=" .. tostring(index)
        )
    end
    for index, clientLane in ipairs(burst) do
        local rawResponse = clientLane[1]
        local statusCode = tonumber(rawResponse:match("^HTTP/1%.1 (%d%d%d)"))
        local headerEnd = assert(rawResponse:find("\r\n\r\n", 1, true))
        local body = rawResponse:sub(headerEnd + 4)
        assert(statusCode == 200 and body == tostring(index),
            ("wake-up burst #%d returned an incorrect response for request #%d")
                :format(attempt, index))
    end
end

local abandonedClient = connect()
assert(abandonedClient:send(
    "GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
))
abandonedClient:close()
socket.sleep(0.3)
response = request("GET", "/", nil, nil, true)
assert(response.status == 200 and json.decode(response.body).ok)

local clientWorker = lanes.gen(
    "*",
    { required = { "socket", "socket.core" } },
    function(targetHost, targetPort)
        local clientSocket = require("socket")
        local started = clientSocket.gettime()
        local client = assert(clientSocket.tcp())
        client:settimeout(5)
        assert(client:connect(targetHost, targetPort))
        assert(client:send(
            "GET /slow HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        ))
        local response, err, partial = client:receive("*a")
        client:close()
        response = response or partial
        assert(response and response:find("slow response", 1, true), err)
        return response, clientSocket.gettime() - started
    end
)

local start = socket.gettime()
local requests = {}
for index = 1, 8 do
    requests[index] = clientWorker(host, port)
end
for index, worker in ipairs(requests) do
    local rawResponse = worker[1]
    local elapsedSeconds = worker[2]
    local statusCode = tonumber(rawResponse:match("^HTTP/1%.1 (%d%d%d)"))
    local headerEnd = assert(rawResponse:find("\r\n\r\n", 1, true))
    local body = rawResponse:sub(headerEnd + 4)

    assert(statusCode == 200 and body == "slow response")
    print(("%3d %6.1f ms parallel request #%d body=%q"):format(
        statusCode,
        elapsedSeconds * 1000,
        index,
        body
    ))
end
local elapsed = socket.gettime() - start
local expectedBatches = math.ceil(8 / workerCount)
local maxElapsed = expectedBatches * 0.25 + 0.75
assert(elapsed < maxElapsed,
    ("8 x 250 ms requests took %.2f seconds with %d workers; expected under %.2f seconds")
        :format(elapsed, workerCount, maxElapsed))

print(("Veloce integration tests passed (8 parallel requests in %.2fs)"):format(elapsed))
