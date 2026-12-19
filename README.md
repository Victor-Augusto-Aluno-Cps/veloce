# Veloce

Veloce is a small HTTP server framework for Lua 5.1+, LuaSocket, Lua Lanes and
LuaFileSystem (used for public-directory checks).

Install the latest release with `luarocks install veloce`.

## Quick start

Create an application after installing the package with LuaRocks:

```lua
local app = require("veloce")()

app:get("/users/:id", function(req, res)
    res.json({ id = req.params.id, search = req.query.q })
end)

app:listen(3000, "127.0.0.1")
```

`require("veloce").new()` remains supported. Application methods accept both
dot syntax (`app.get(...)`) and colon syntax (`app:get(...)`). Route registration,
middleware and worker configuration return the application for chaining.
Response helpers keep dot syntax, for example `res.status(201).json(data)`.

Register multiple paths with the same handler using a Lua list (`{...}`):

```lua
app:get({ "/teste", "/ola" }, function(req, res)
    res.send("Olá!")
end)
```

Lists work with all supported HTTP registration methods, route parameters,
and multiple middleware/handlers. A single string remains supported.

Configure workers when creating the application:

```lua
local app = require("veloce")({ workers = 4, workerRequires = { "socket" } })

app:get("/health", function(req, res)
    res.json({ ok = true })
end):get("/hello/:name", function(req, res)
    res.send("Hello, " .. req.params.name)
end)
```

Unknown configuration options and routes without handlers fail immediately
with an explanatory error. Each application has its own routes and settings.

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

## Route groups

```lua
local api = app:group("/api", function(req, res, next)
    if req.get("x-api-key") ~= "example" then
        return res.status(401).send("Unauthorized")
    end
    next()
end)

api:group("/v1"):get({ "/users/:id", "/people/:id" }, function(req, res)
    res.json({ id = req.params.id })
end)
```

Groups support all HTTP registration methods, path lists, `group:use(...)`,
nested `group:group(...)` and `group:static(...)`. Middleware runs in order:
application, outer groups, inner groups, then route handlers. Register groups
and middleware before `listen`; group configuration is not a live runtime router.

## Public directories

```lua
app:static("/assets", "public", { index = "index.html", etag = false })
-- /assets/nested/style.css maps to public/nested/style.css
-- Disable directory indexes with { index = false }.
```

Public mounts support GET, HEAD and OPTIONS and use streaming. Explicit routes
take priority over mounts; more-specific mounts take priority over broader ones.
Traversal segments (including percent-encoded variants), dotfiles, absolute
paths, backslashes and symlinks in the resolved path are rejected. The root is
validated at registration; components are rechecked in the worker and before
the event loop opens the file. The current root validator uses POSIX paths.
Public trees must be controlled by the application, not writable by untrusted
local processes: these checks are not atomic OS-level `openat` isolation and
cannot prevent a hostile filesystem mutation between checking and opening.
There are no directory listings. Options: `index`, `maxSize`, `cacheControl`, `etag`.

## Sending files

```lua
app:get("/", function(req, res)
    return res.sendFile("public/index.html")
end)
```

`res.sendFile(path, options)` reads a file in binary mode and finishes the response.
Relative paths use the server's working directory; absolute paths also work.
Common extensions set the content type automatically, with
`application/octet-stream` as the fallback. An explicit `res.type(...)` takes
precedence. Missing files return `404`, permission errors return `403`, and
other I/O errors return `500` without exposing filesystem paths. `HEAD` sends
the content length without reading the file body. GET responses include a weak
content-based ETag and support `If-None-Match` with `304`. Computing that ETag
still requires reading the file; HEAD omits the ETag. Responses include
`X-Content-Type-Options: nosniff`. Files are streamed in 64 KiB blocks, respecting
socket backpressure; the worker queue carries only headers and file metadata.
The optional ETag scan also uses bounded blocks. Set `etag = false` to avoid
that initial scan and start large transfers sooner.
Without a root option, use application-controlled file paths. For a confined
relative path, use `res.sendFile("manual.pdf", { root = "public" })` with the
same checks and filesystem ownership assumptions as a public mount.

```lua
res.sendFile("reports/report.pdf", {
    download = "report.pdf", -- true uses the original filename
    maxSize = 10 * 1024 * 1024, -- optional byte limit; oversized files return 413
    cacheControl = "private, max-age=60",
    etag = false -- optional: skip the pre-transfer content scan
})
```

Download filenames are sanitized before writing the header. Last-Modified and
byte ranges are not provided by this helper.
The event loop reopens the file and checks its size before sending headers;
keep files present and unchanged until transfers complete. Changed size or
open failures return 500 before headers; read failures after headers close the
connection to avoid sending a truncated response followed by another response.
Disk reads are bounded but synchronous; this is not asynchronous disk I/O or
zero-copy sendfile. Each active transfer owns one file handle, closed on
completion, disconnect or timeout.

## Persistent connections

HTTP/1.1 keeps connections alive by default. `Connection: close` explicitly
disables reuse. HTTP/1.0 closes by default unless `Connection: keep-alive` is
requested. Connections handle up to 100 requests, with a 10-second idle timeout
between requests. Buffered pipelined requests are processed sequentially, so
responses stay in order, including after file transfers. Only one request per
connection executes at a time. Parse errors and internal transport errors close
the connection. Upgrade protocols and chunked request bodies are not supported.

## Graceful shutdown

```lua
local stop = app.stop
-- A trusted application controller can call stop(10), allowing 10 seconds
-- for in-flight requests. Capture this function, not the entire app, in workers.
local ok, pendingWorkers = app:listen(3000, "127.0.0.1")
-- listen returns after shutdown; app:stop(10) also works on the main app.
```

`stop(seconds)` defaults to 30 seconds, returns false when not running or when
a shutdown request is already queued, and wakes the event loop immediately.
Shutdown closes the listener and idle connections, drains active responses
(including file streams), disables connection reuse, then closes remaining
clients at the deadline. Queued work is discarded at completion/deadline and
workers are asked to stop cooperatively; OS threads are never force-killed.
Blocking native calls may outlive the deadline: `listen` returns their pending
worker count and retains their handles; a restart is rejected until they finish.
CPU Lua loops are cancellable, but native-call cancellation is not guaranteed.
OS signals such as SIGTERM are not intercepted automatically; connect your
process manager's signal handling to the stop function explicitly. Do not expose
an unauthenticated network shutdown endpoint.

## Concurrency

The server uses a pool of four OS threads by default, so up to four request
handlers execute at once. Additional requests wait in the bounded queue. Each
worker handles a request independently, so CPU-heavy handlers can run in
parallel. Change the pool size before starting the server with `app.workers(8)`
(valid range: 1–64).
For example, `local app = require("veloce")({ workers = 8 })` creates eight
handler threads. Worker count is not a throughput multiplier: lightweight
routes can perform better with fewer workers because of scheduling and queue
contention. Measure with your own workload before choosing a pool size.
Lua Lanes copies the routes, middleware and Lua handler closures into each
worker; mutable Lua state is therefore worker-local, not shared between threads.
Load Veloce before native modules used by handlers, then register those modules
with `app.workerRequires("module-name")` so Lanes can load them in each worker.

Workers publish responses to a bounded Lua Lanes Linda queue and signal the
event loop through a non-blocking UDP socket bound to loopback. The event loop
monitors that socket alongside client sockets with `socket.select`; each wake
drains all available results, so notifications may be coalesced without losing
responses. Results are drained in batches of up to 32 per queue operation;
requests cross the thread boundary without an extra wrapper table.
There is no timed polling for worker results, and the loop can sleep
until a socket event or the next client-idle deadline.

Request headers are limited to 16 KiB, request bodies to 1 MiB, and the server
keeps at most 256 clients active at a time. Headers must complete within 10
seconds; bodies and worker responses have a 30-second deadline. Slow output
connections have a 30-second idle timeout. HTTP/1.0 and HTTP/1.1 origin-form
requests are supported; chunked request bodies are not supported.

The app's routes and middleware must be registered before calling `listen`.

Receive buffers are released before handing completed requests to workers and
when rejecting requests. Fragmented bodies keep their declared content length
separate from bounded trailing bytes for the next request; chunk references
are released after assembly. Workers drop references
to their previous request and response before waiting for new jobs. Lua's
garbage collector determines when unreachable memory is reclaimed; process RSS
may not immediately decrease. File responses use a bounded transfer buffer;
`sendFile`'s `maxSize` option additionally limits which files may be sent.
Response helpers become no-ops after completion,
avoiding redundant JSON encoding and preserving the completed response.
`res.send(false)` sends the literal text `false`; only nil means an empty body.
Middleware and worker-module registration validate the entire argument list
before applying changes, including rejecting nil gaps in module lists.

## Tests

Run the unit and HTTP integration tests from the project root:

```sh
sh tests/run.sh
```

Install project dependencies first. The shutdown integration tests also require
Python 3. For locally installed LuaRocks dependencies, export their search paths
with `eval "$(luarocks path --lua-version=5.1)"` before running the suite.

The integration suite runs with 1, 4 and 8 workers. It includes concurrent
response bursts, disconnects before a worker finishes, and the slow-handler
parallelism check.

For manual requests in VS Code's REST Client, start the example app with
`lua main.lua` and run the requests in [`tests/.http`](./tests/.http).

## Performance benchmark

Run from the project root (Node.js and npm are only needed for benchmarking):

```sh
npm install --prefix /tmp/veloce-perf express@5.3.0
NODE_PATH=/tmp/veloce-perf/node_modules node tests/benchmark.cjs
```

The client and the two servers run in separate processes. Both servers use
one connection per request, 32 concurrent clients, identical response bodies,
three alternating 3-second measurements per route, and per-route warmup.
The client checks status and body; results include errors, timeouts and p99.
Veloce uses Lua 5.1.5 with four workers; Express uses Node v24.22.2.
Express's optional ETag and identifying header are disabled for this comparison.

Recorded local medians (requests/second):

| Route | Veloce | Express 5.3.0 | Veloce / Express |
| --- | ---: | ---: | ---: |
| Text | 2,842 | 3,560 | 79.8% |
| JSON | 2,903 | 3,700 | 78.5% |
| Parameter | 2,941 | 3,584 | 82.1% |

All measured requests passed without errors or timeouts. Raw samples are in
[benchmark-results.json](tests/benchmark-results.json). New runs write to
`/tmp/veloce-benchmark.json`; override with `VELOCE_BENCH_OUTPUT`.
Results are environment-specific, short-run microbenchmarks, not a general
performance guarantee. The load generator shares the host and can limit throughput.
This does not measure Express's normal keep-alive advantage, file transfer,
TLS, large routing tables or application workloads. Those historical samples
predate keep-alive support. These samples alone cannot establish an optimization speedup
against an earlier Veloce version.

To explore thread counts, set `VELOCE_BENCH_WORKERS` to `1`, `4` or `8`.
`VELOCE_BENCH_SECONDS` and `VELOCE_BENCH_REPEATS` control measurement length
and repetitions (defaults: 3 seconds, 3 repetitions). Use distinct output paths
through `VELOCE_BENCH_OUTPUT` to preserve each configuration's results.
Set `VELOCE_BENCH_KEEPALIVE=1` to compare persistent connections on both servers;
the historical table above used closed connections.

Linux streaming memory probe (32 MiB file, one worker, ETag disabled):

```sh
python3 tests/stream-memory.py
```

A local sample measured 3,900 KiB baseline RSS and 4,328 KiB peak RSS while
transferring 32 MiB and successfully reusing the connection afterward. These
sampled measurements are environment-specific, not a per-process memory bound.

## Release

The current release is `1.0.7-1`, sourced from the `v1.0.7` Git tag. After
the tag is available on GitHub, publish both release artifacts with:

```sh
luarocks upload veloce-1.0.7-1.rockspec veloce-1.0.7-1.src.rock
```

The source rock contains the exact tagged source tree and can be installed
independently of the GitHub repository.
