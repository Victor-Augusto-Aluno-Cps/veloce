package.path = "./?.lua;./?/init.lua;" .. package.path

local json = require("veloce.utils.json")
local path = require("veloce.utils.path")
local status = require("veloce.utils.status")
local middleware = require("veloce.core.functions")
local App = require("veloce")
local lfs = require("lfs")
-- Generate adversarial symlink fixtures at test time, not inside source rocks.
for name, target in pairs({ ["escape.html"] = "../page.HTML", ["escape-dir"] = ".." }) do
    local file = "tests/fixtures/public/" .. name
    if not lfs.symlinkattributes(file) then assert(lfs.link(target, file, true)) end
end

local function assertFails(callback, message)
    local ok = pcall(callback)
    assert(not ok, message or "expected the operation to fail")
end

local function newResponse()
    local response = { statuscode = 200, finished = false }

    function response.status(code)
        response.statuscode = code
        return response
    end

    function response.send(body)
        response.body = body
        response.finished = true
        return response
    end

    return response
end

assert(path.decodeUrl("a+b%20c") == "a b c")
assert(path.decodeUrl("%2F%zz") == "/%zz")
assert(path.normalize("a//b/") == "/a/b")
assert(path.normalize("") == "/")
local query = path.parseQuery("q=a+b", { query = {} })
assert(query.q == "a b")
query = path.parseQuery("q=one&q=two", { query = {} })
assert(query.q[1] == "one" and query.q[2] == "two")

local app = App.new()
assert(app._workers == 4)
assert(app.workers(2) == app and app._workers == 2)
assertFails(function() app.workers(65) end, "worker count must be capped")
assertFails(function() app.workers(1.5) end, "worker count must be an integer")
app.workerRequires("socket", "socket", "test.native")
assert(#app._workerRequires == 3)
assertFails(function() app.workerRequires("") end, "worker module cannot be empty")
assertFails(function() app.use("not a function") end, "middleware must be callable")
local handler = function() end
local grouped = App()
local group = grouped:group("/prefix")
assert(group:get({ "/one", "/two" }, handler) == group)
assert(path.findRoute(grouped, { method = "GET", path = "/prefix/one" }))
assert(group:group("/nested"):post("/item/:id", handler))
assert(path.findRoute(grouped, { method = "POST", path = "/prefix/nested/item/42" }))
assertFails(function() group:use(handler, false) end)
assert(#group._middlewares == 0)
assertFails(function() grouped:stop(-1) end)
assert(grouped:stop() == false)
assertFails(function() grouped:static("/bad", "tests/fixtures/public", { index = "../secret" }) end)
assertFails(function() grouped:static("/bad", "tests/fixtures/public", { maxSize = -1 }) end)
assertFails(function() grouped:static("/bad", "tests/fixtures/public", { etag = "yes" }) end)
assert(#grouped._staticMounts == 0)
local simple = App({ workers = 2, workerRequires = { "socket" } })
assert(simple._workers == 2 and #simple._workerRequires == 2)
assert(simple:use(handler) == simple)
assert(simple:get("/simple", handler):post("/simple", handler) == simple)
assert(simple.get("/dot", handler) == simple)
assert(simple:workers(3):workerRequires("socket") == simple)
assert(simple._workers == 3)
assert(path.findRoute(simple, { method = "GET", path = "/simple" }))
assert(path.findRoute(simple, { method = "POST", path = "/simple" }))
assertFails(function() App("invalid") end)
assertFails(function() App({ worker = 2 }) end)
assertFails(function() App({ workerRequires = "socket" }) end)
assertFails(function() simple:get("/empty") end)
assertFails(function() simple:get("/nil", nil, handler) end)
assertFails(function() simple:use(nil, handler) end)
local previousMiddlewares = #simple._middlewares
assertFails(function() simple:use(handler, false) end)
assert(#simple._middlewares == previousMiddlewares, "middleware registration must be atomic")
local previousModules = #simple._workerRequires
assertFails(function() simple:workerRequires("not-added", nil, "also-not-added") end)
assert(#simple._workerRequires == previousModules, "module registration must be atomic")
assertFails(function() App({ workerRequires = { [1] = "socket", [3] = "hole" } }) end)
assertFails(function() App({ workerRequires = { name = "socket" } }) end)
for _, method in ipairs({ "get", "post", "head", "put", "patch", "delete" }) do
    assert(simple[method]({ "/teste/", "/ola", "/people/:id" }, handler) == simple)
    for _, alias in ipairs({ "/teste", "/ola", "/people/42" }) do
        local req = { method = method:upper(), path = alias }
        assert(path.findRoute(simple, req).funcs[1] == handler)
        if alias == "/people/42" then assert(req.params.id == "42") end
    end
end
assert(simple:get({ "/colon-a", "/colon-b" }, handler) == simple)
local routeCount = #simple._routes.GET
for _, invalid in ipairs({ {}, { "/valid", 42 }, { "/valid", "/:bad-name" },
    { [1] = "/valid", [3] = "/hole" }, { named = "/invalid" } }) do
    assertFails(function() simple:get(invalid, handler) end)
    assert(#simple._routes.GET == routeCount, "invalid aliases must not register partially")
end
assertFails(function() simple:get({ "/no-handler" }) end)
app.get("/normalized/", handler)
app.get("/normalized", function() end)
assert(path.findRoute(app, { method = "GET", path = "/normalized" }).funcs[1] == handler)
assert(path.findRoute(app, { method = "POST", path = "/normalized" }) == nil)
app.get("/users/:id", handler)
app.get("/users/me", function() end)
local dynamicRequest = { method = "GET", path = "/users/a%20b" }
assert(path.findRoute(app, dynamicRequest).funcs[1] == handler)
assert(dynamicRequest.params.id == "a b")
assert(path.findRoute(app, { method = "GET", path = "/users/me" }).path == "/users/me")
assertFails(function() app.get(42, handler) end, "route path must be a string")
assertFails(function() app.get("/invalid", "not a function") end,
    "route handler must be callable")
assertFails(function() app.get("/users/:bad-name", handler) end,
    "route parameter names must be validated")

assert(json.decode("0") == 0)
assert(json.decode("-12.5e+2") == -1250)
local decoded = json.decode(json.encode({
    ok = true,
    values = { 1, 2, 3 },
    text = "line\n" .. string.char(0)
}))
assert(decoded.ok and decoded.values[2] == 2)
assert(decoded.text == "line\n" .. string.char(0))
assertFails(function() json.decode("01") end, "leading zero must be rejected")
assertFails(function() json.decode("1.") end, "empty fraction must be rejected")
assertFails(function() json.decode("1e") end, "empty exponent must be rejected")
assertFails(function() json.decode("1e999") end, "overflow must be rejected")
assertFails(function() json.decode('"' .. string.char(1) .. '"') end,
    "unescaped control characters must be rejected")
assertFails(function() json.decode("[1,]") end, "trailing commas must be rejected")
assertFails(function() json.decode('{"key":}') end, "missing values must be rejected")
assertFails(function() json.encode(0 / 0) end, "NaN must not be encoded")
assert(json.decode("null") == json.null)
assert(json.encode(json.decode("{}")) == "{}")
assert(json.encode(json.object()) == "{}")
assert(json.encode({}) == "[]")
local withNull = json.decode('[null,{"value":null},1]')
assert(withNull[1] == json.null and withNull[2].value == json.null)
assert(json.encode(withNull):find('null', 1, true))
assert(json.decode('"\\uD83D\\uDE00"') == "\240\159\152\128")
assertFails(function() json.decode('"\\uD83D"') end)
assertFails(function() json.decode('"\\uDE00"') end)
local cyclic = {}
cyclic.self = cyclic
assertFails(function() json.encode(cyclic) end)
assertFails(function() json.decode(string.rep("[", 129) .. "0" .. string.rep("]", 129)) end)

assert(status.code(499) == "Unknown Status")
assert(status.code(200) == "OK")

local request = {}
local response = newResponse()
local sequence = {}
middleware.exe({
    function(req, res, next)
        sequence[#sequence + 1] = "first"
        next()
    end,
    function(req, res, next)
        sequence[#sequence + 1] = "second"
        next()
    end,
    function(req, res)
        res.send("handled")
    end
}, request, response)
assert(table.concat(sequence, ",") == "first,second")
assert(response.finished and response.body == "handled")

response = newResponse()
middleware.exe({}, {}, response)
assert(response.statuscode == 404 and response.body == "Not Found")

local wasSkipped = false
response = newResponse()
middleware.exe({
    function(req, res)
        res.status(403).send("blocked")
    end,
    function()
        wasSkipped = true
    end
}, {}, response)
assert(response.statuscode == 403 and not wasSkipped)

local previousStderr = io.stderr
local logged = {}
io.stderr = {
    write = function(_, ...)
        for index = 1, select("#", ...) do
            logged[#logged + 1] = tostring(select(index, ...))
        end
    end
}
response = newResponse()
local errorCallbackCalled = false
response.onError = function()
    errorCallbackCalled = true
end
local ok, middlewareErr = pcall(function()
    middleware.exe({
        function()
            error("handler failed")
        end
    }, {}, response)
end)
io.stderr = previousStderr
assert(ok, middlewareErr)
assert(response.statuscode == 500 and response.body == "Internal Server Error")
assert(errorCallbackCalled and table.concat(logged):find("handler failed", 1, true))

print("Veloce tests passed")
