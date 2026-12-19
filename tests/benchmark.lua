package.path = "./?.lua;./?/init.lua;" .. package.path
local app = require("veloce")({ workers = tonumber(os.getenv("VELOCE_BENCH_WORKERS")) or 4 })
app:get("/text", function(req, res) res.send("Hello, World!") end)
app:get("/json", function(req, res) res.json({ message = "Hello, World!" }) end)
app:get("/users/:id", function(req, res) res.send(req.params.id) end)
app:listen(tonumber(os.getenv("VELOCE_BENCH_PORT")) or 38082, "127.0.0.1")
