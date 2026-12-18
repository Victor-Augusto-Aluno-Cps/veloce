# Veloce

Veloce is a small HTTP server framework for Lua 5.1+, LuaSocket and Lua Lanes.

Install this release with `luarocks install victor/veloce`. The unqualified
name `veloce` currently belongs to another LuaRocks uploader and resolves to
an older release.

## Quick start

Create an application after installing the package with LuaRocks:

```lua
local App = require("veloce")
local app = App.new()

app.get("/users/:id", function(req, res)
    res.json({ id = req.params.id, search = req.query.q })
end)

app.listen(3000, "127.0.0.1")
```

Pass an explicit host to `listen` when you want to restrict the bind address;
without one, the server listens on all interfaces.

Routes support `GET`, `HEAD`, `POST`, `PUT`, `PATCH` and `DELETE`. `HEAD`
falls back to `GET` when no explicit `HEAD` route exists; the response includes
the representation's content length but no body. Static routes take precedence
over parameterized routes. `req.params` holds decoded named segments,
`req.query` holds query-string values (repeated keys become arrays), and
`req.body` is a raw string. Other methods on a known path return `405` with
an `Allow` header; `OPTIONS` returns that header with status `204`.

`res.status(code)`, `res.type(mime)`, `res.send(body)`, `res.json(value)` and
`res.redirect(url, code)` can be chained. JSON `null` is represented by
`require("veloce.utils.json").null`, including when decoding arrays or objects.
An empty Lua table encodes as `[]`; use `json.object()` to encode `{}`.

## Concurrency

The server uses a pool of four OS threads by default, so up to four request
handlers execute at once. Additional requests wait in the bounded queue. Each
worker handles a request independently, so CPU-heavy handlers can run in
parallel. Change the pool size before starting the server with `app.workers(8)`
(valid range: 1–64).
Lua Lanes copies the routes, middleware and Lua handler closures into each
worker; mutable Lua state is therefore worker-local, not shared between threads.
Load Veloce before native modules used by handlers, then register those modules
with `app.workerRequires("module-name")` so Lanes can load them in each worker.

Workers publish responses to a bounded Lua Lanes Linda queue and signal the
event loop through a non-blocking UDP socket bound to loopback. The event loop
monitors that socket alongside client sockets with `socket.select`; each wake
drains all available results, so notifications may be coalesced without losing
responses. There is no timed polling for worker results, and the loop can sleep
until a socket event or the next client-idle deadline.

Request headers are limited to 16 KiB, request bodies to 1 MiB, and the server
keeps at most 256 clients active at a time. Headers must complete within 10
seconds; bodies and worker responses have a 30-second deadline. Slow output
connections have a 30-second idle timeout. HTTP/1.0 and HTTP/1.1 origin-form
requests are supported;
chunked request bodies and persistent connections are not supported.

The app's routes and middleware must be registered before calling `listen`.

## Tests

Run the unit and HTTP integration tests from the project root:

```sh
sh tests/run.sh
```

The integration suite runs with 1, 4 and 8 workers. It includes concurrent
response bursts, disconnects before a worker finishes, and the slow-handler
parallelism check.

For manual requests in VS Code's REST Client, start the example app with
`lua main.lua` and run the requests in [`tests/.http`](./tests/.http).

## Release

The current release is `1.0.4-1`, sourced from the `v1.0.4` Git tag. After
the tag is available on GitHub, publish both release artifacts with:

```sh
luarocks upload veloce-1.0.4-1.rockspec veloce-1.0.4-1.src.rock
```

The source rock contains the exact tagged source tree and can be installed
independently of the GitHub repository.
