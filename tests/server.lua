package.path = "./?.lua;./?/init.lua;" .. package.path

local App = require("veloce")
local socket = require("socket")

local app = App.new()
app.workers(tonumber(os.getenv("VELOCE_TEST_WORKERS")) or 4)

app.use(function(req, res, next)
    req.trace = "first"
    res.headers["x-powered-by"] = "veloce-test"

    if req.path == "/blocked" then
        return res.status(403).send("blocked")
    end

    next()
end)

app.use(function(req, res, next)
    req.trace = req.trace .. ",second"
    next()
end)

app.get("/", function(req, res)
    res.json({ ok = true, trace = req.trace })
end)

app.get("/json", function(req, res)
    res.json({ ok = true, count = 3, values = { 1, 2, 3 } })
end)

app.get("/query", function(req, res)
    res.json(req.query)
end)

app.get("/header", function(req, res)
    res.send(req.get("x-test") or "missing")
end)

app.get("/middleware", function(req, res)
    res.send(req.trace)
end)

app.get("/blocked", function()
    error("blocked route should not execute")
end)

app.get("/normalized/", function(req, res)
    res.send("normalized")
end)

app.get("/empty", function()
end)

app.get("/status", function(req, res)
    res.status(499).send("custom status")
end)

app.get("/invalid-status", function(req, res)
    res.status(700).send("invalid")
end)

app.get("/typed", function(req, res)
    res.type("html").send("<p>typed response</p>")
end)

app.get("/false-body", function(req, res)
    res.send(false)
end)

app.get("/finished-response", function(req, res)
    res.send("finished")
    local cycle = {}
    cycle.self = cycle
    assert(pcall(function()
        res.json(cycle)
        res.status("invalid")
        res.type(false)
        res.redirect("/ignored")
    end), "finished response methods must not evaluate new responses")
end)

app.get("/file-large-limit", function(req, res)
    return res.sendFile("tests/fixtures/page.HTML", { maxSize = 1e100 })
end)

app.get("/file", function(req, res)
    return res.sendFile("README.md")
end)

app.get("/file-missing", function(req, res)
    return res.sendFile("tests/nonexistent-send-file.txt")
end)

app.get("/file-binary", function(req, res)
    local name = os.tmpname()
    local file = assert(io.open(name, "wb"))
    file:write("binary\0\255\r\n")
    file:close()
    res.sendFile(name)
    os.remove(name)
end)

app.get("/file-html", function(req, res)
    return res.type("html").status(201).sendFile("LICENSE")
end)

app.get("/file-auto-type", function(req, res)
    return res.sendFile("tests/fixtures/page.HTML")
end)

app.get("/file-download", function(req, res)
    return res.sendFile("tests/fixtures/page.HTML", {
        download = 'page"\r\n.html', cacheControl = "public, max-age=60"
    })
end)

app.get("/file-limited", function(req, res)
    return res.sendFile("tests/fixtures/page.HTML", { maxSize = 2 })
end)

app.get("/file-invalid", function(req, res)
    return res.sendFile("bad\0path")
end)

app.head("/head-only", function(req, res)
    res.status(202).send("hidden")
end)

app.patch("/resource", function(req, res)
    res.send(req.body)
end)

app.get("/not-modified", function(req, res)
    res.status(304).send("discard this body")
end)

app.get("/reset-content", function(req, res)
    res.status(205).send("discard this body")
end)

app.get("/redirect", function(req, res)
    res.redirect("/json")
end)

app.get("/redirect-301", function(req, res)
    res.redirect("/json", 301)
end)

app.get("/error", function()
    error("expected test error")
end)

app.get("/bad-header", function(req, res)
    res.headers["x-invalid"] = "ok\r\nInjected: yes"
    res.send("should not be sent")
end)

app.get("/slow", function(req, res)
    socket.sleep(0.25)
    res.send("slow response")
end)

app.get("/fast", function(req, res)
    res.send(req.query.id or "missing")
end)

app.get("/users/:id", function(req, res)
    res.send(req.params.id)
end)

app.get("/users/me", function(req, res)
    res.send("static")
end)

app.post("/echo", function(req, res)
    res.status(201).send(req.body)
end)

app.put("/echo", function(req, res)
    res.status(202).send(req.body)
end)

app.delete("/resource", function(req, res)
    res.status(204).send("discard this body")
end)

app.listen(38081, "127.0.0.1")
