package.path = "./?.lua;./?/init.lua;" .. package.path
local app = require("veloce")({ workers = 2 })
local socket = require("socket")
local stop = app.stop -- capture only the shared shutdown control, not the app
app:get("/ready", function(req, res) res.send("ready") end)
app:get("/slow", function(req, res)
    socket.sleep(0.3)
    res.send("completed")
end)
app:get("/busy", function(req, res)
    local deadline = socket.gettime() + 2
    while socket.gettime() < deadline do end
    res.send("too late")
end)
app:get("/stop", function(req, res)
    assert(stop(tonumber(req.query.grace)))
    res.send("stopping")
end)
local ok = app:listen(39181, "127.0.0.1")
assert(ok)
print("shutdown completed")
