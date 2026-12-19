-- core
local listen = require("veloce.core.aplication")
local path_ = require("veloce.utils.path")




local App = {}


function App.new(options)
    if options ~= nil and type(options) ~= "table" then
        error("As opções da aplicação precisam ser uma tabela")
    end
    options = options or {}
    for name in pairs(options) do
        if name ~= "workers" and name ~= "workerRequires" then
            error("Opção de aplicação desconhecida: " .. tostring(name))
        end
    end

    local app = {}

    app._middlewares = {}
    app._staticMounts = {}
    local lifecycle = {}
    app._lifecycle = lifecycle
    app._workers = 4
    app._workerRequires = { "socket", "socket.core" }

    app._routes = {
        GET = {},
        HEAD = {},
        POST = {},
        PUT = {},
        PATCH = {},
        DELETE = {},
    }
    app._routeLookup = {
        GET = {},
        HEAD = {},
        POST = {},
        PUT = {},
        PATCH = {},
        DELETE = {},
    }
    app._dynamicRoutes = {
        GET = {}, HEAD = {}, POST = {}, PUT = {}, PATCH = {}, DELETE = {}
    }

    function app.use(...)
        local args = { ... }

        for i = 1, select("#", ...) do
            local func = args[i]

            if type(func) ~= "function" then
                error(
                    ("Middleware #%d precisa ser uma function"):format(i)
                )
            end

        end
        for _, func in ipairs(args) do
            table.insert(app._middlewares, func)
        end
        return app
    end

    function app.workers(count)
        if type(count) ~= "number"
            or count % 1 ~= 0
            or count < 1
            or count > 64
        then
            error("A quantidade de workers precisa ser um inteiro entre 1 e 64")
        end

        app._workers = count
        return app
    end

    function app.workerRequires(...)
        local modules = { ... }
        for index = 1, select("#", ...) do
            local moduleName = modules[index]
            if type(moduleName) ~= "string" or moduleName == "" then
                error(("Módulo worker #%d precisa ser um nome não vazio"):format(index))
            end
        end
        for _, moduleName in ipairs(modules) do
            local alreadyRequired = false
            for _, requiredModule in ipairs(app._workerRequires) do
                if requiredModule == moduleName then
                    alreadyRequired = true
                    break
                end
            end

            if not alreadyRequired then
                app._workerRequires[#app._workerRequires + 1] = moduleName
            end
        end

        return app
    end

    local function buildRoute(method, path, ...)
        if type(path) ~= "string" then
            error("Path precisa ser uma string")
        end

        local args = { ... }

        if select("#", ...) == 0 then
            error("A rota precisa de pelo menos um handler")
        end

        local normalizedPath = path_.normalize(path)
        local route = {
            method = method,
            path = normalizedPath,
            funcs = {}
        }
        local segments = {}
        local dynamic = false
        for segment in normalizedPath:gmatch("[^/]+") do
            if segment:sub(1, 1) == ":" then
                if not segment:sub(2):match("^[%a_][%w_]*$") then
                    error("Nome de parâmetro de rota inválido: " .. segment)
                end
                dynamic = true
            end
            segments[#segments + 1] = segment
        end
        if dynamic then
            route.segments = segments
        end

        for i = 1, select("#", ...) do
            local func = args[i]
            if type(func) ~= "function" then
                error(
                    ("Middleware/handler #%d precisa ser uma function"):format(i)
                )
            end

            table.insert(route.funcs, func)
        end

        return route
    end

    local function register(method, paths, groups, ...)
        if type(paths) == "string" then
            paths = { paths }
        elseif type(paths) ~= "table" then
            error("Path precisa ser uma string ou uma lista de strings")
        end

        local count = 0
        for key in pairs(paths) do
            if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
                error("Os caminhos precisam ser uma lista contínua de strings")
            end
            count = count + 1
        end
        if count == 0 then
            error("A lista de caminhos não pode estar vazia")
        end

        -- Validate every alias before modifying the routing tables.
        local routes = {}
        for index = 1, count do
            routes[index] = buildRoute(method, paths[index], ...)
            routes[index].groups = groups
        end
        for _, route in ipairs(routes) do
            table.insert(app._routes[method], route)
            if route.segments then
                table.insert(app._dynamicRoutes[method], route)
            end
            if not app._routeLookup[method][route.path] then
                app._routeLookup[method][route.path] = route
            end
        end
        return app
    end

    function app.get(path, ...)
        return register("GET", path, nil, ...)
    end

    function app.post(path, ...)
        return register("POST", path, nil, ...)
    end

    function app.head(path, ...)
        return register("HEAD", path, nil, ...)
    end

    function app.put(path, ...)
        return register("PUT", path, nil, ...)
    end

    function app.patch(path, ...)
        return register("PATCH", path, nil, ...)
    end

    function app.delete(path, ...)
        return register("DELETE", path, nil, ...)
    end

    function app.listen(port, ...)
        return listen(app, port, ...)
    end

    function app.stop(first, seconds)
        if type(first) ~= "table" or first._lifecycle ~= lifecycle then seconds = first end
        seconds = seconds == nil and 30 or seconds
        if type(seconds) ~= "number" or seconds < 0 or seconds ~= seconds
            or seconds == math.huge then error("O prazo de encerramento precisa ser finito e não negativo") end
        if not lifecycle.control then return false end
        local sent = lifecycle.control:send(0, "shutdown", seconds)
        if sent then
            local udp = require("socket").udp()
            if udp then
                udp:settimeout(0)
                udp:sendto("s", lifecycle.host, lifecycle.port)
                udp:close()
            end
        end
        return sent and true or false
    end

    function app.static(prefix, root, options, groups)
        if type(prefix) ~= "string" then error("O prefixo público precisa ser uma string") end
        if options == nil then options = {} end
        if type(options) ~= "table" then error("As opções públicas precisam ser uma tabela") end
        for name in pairs(options) do
            if name ~= "index" and name ~= "maxSize" and name ~= "cacheControl" and name ~= "etag" then
                error("Opção pública desconhecida: " .. tostring(name))
            end
        end
        if options.index ~= nil and options.index ~= false
            and (type(options.index) ~= "string" or not options.index:match("^[%w_-][%w_.-]*$")) then
            error("index precisa ser false ou um nome de arquivo simples")
        end
        if options.etag ~= nil and type(options.etag) ~= "boolean" then
            error("etag precisa ser um booleano")
        end
        if options.maxSize ~= nil and (type(options.maxSize) ~= "number"
            or options.maxSize < 0 or options.maxSize % 1 ~= 0 or options.maxSize == math.huge) then
            error("maxSize precisa ser um inteiro não negativo")
        end
        if options.cacheControl ~= nil and (type(options.cacheControl) ~= "string"
            or options.cacheControl:find("[%z\1-\31\127]")) then
            error("cacheControl precisa ser um valor de header válido")
        end
        require("lanes").require("lfs")
        local files = require("veloce.utils.files")
        local mount = { prefix = path_.normalize(prefix), root = files.root(root),
            index = options.index == nil and "index.html" or options.index, groups = groups,
            options = { maxSize = options.maxSize, cacheControl = options.cacheControl, etag = options.etag } }
        app.workerRequires("lfs")
        app._staticMounts[#app._staticMounts + 1] = mount
        table.sort(app._staticMounts, function(a, b) return #a.prefix > #b.prefix end)
        return app
    end

    local function makeGroup(prefix, ancestors, ...)
        if type(prefix) ~= "string" then error("O prefixo de grupo precisa ser uma string") end
        local group = { _middlewares = {} }
        local groups = {}
        for _, parent in ipairs(ancestors or {}) do groups[#groups + 1] = parent end
        groups[#groups + 1] = group._middlewares
        prefix = path_.normalize(prefix)
        local function join(path)
            if type(path) ~= "string" then error("Path precisa ser uma string") end
            return path_.normalize(prefix .. "/" .. path)
        end
        function group.use(...)
            local handlers = { ... }
            for index = 1, select("#", ...) do
                if type(handlers[index]) ~= "function" then error("Middleware de grupo precisa ser uma function") end
            end
            for _, handler in ipairs(handlers) do group._middlewares[#group._middlewares + 1] = handler end
            return group
        end
        for _, method in ipairs({ "get", "head", "post", "put", "patch", "delete" }) do
            group[method] = function(paths, ...)
                if type(paths) == "table" then
                    local mapped = {}
                    for key, path in pairs(paths) do mapped[key] = join(path) end
                    paths = mapped
                else paths = join(paths) end
                register(method:upper(), paths, groups, ...)
                return group
            end
        end
        function group.group(path, ...) return makeGroup(join(path), groups, ...) end
        function group.static(path, root, options)
            app.static(join(path), root, options, groups)
            return group
        end
        for _, name in ipairs({ "use", "get", "head", "post", "put", "patch", "delete", "group", "static" }) do
            local method = group[name]
            group[name] = function(first, ...)
                if first == group then return method(...) end
                return method(first, ...)
            end
        end
        if select("#", ...) > 0 then group.use(...) end
        return group
    end
    function app.group(prefix, ...) return makeGroup(prefix, nil, ...) end


    -- Accept both Lua's colon syntax and the original dot syntax.
    for _, name in ipairs({ "use", "workers", "workerRequires", "get", "post",
        "head", "put", "patch", "delete", "listen", "group", "static" }) do
        local method = app[name]
        app[name] = function(first, ...)
            if first == app then
                return method(...)
            end
            return method(first, ...)
        end
    end

    if options.workers ~= nil then
        app.workers(options.workers)
    end
    if options.workerRequires ~= nil then
        if type(options.workerRequires) ~= "table" then
            error("workerRequires precisa ser uma lista de nomes de módulos")
        end
        local count = 0
        for index in pairs(options.workerRequires) do
            if type(index) ~= "number" or index < 1 or index % 1 ~= 0 then
                error("workerRequires precisa ser uma lista contínua")
            end
            count = count + 1
        end
        for index = 1, count do
            local moduleName = options.workerRequires[index]
            if type(moduleName) ~= "string" or moduleName == "" then
                error("workerRequires precisa ser uma lista contínua de nomes não vazios")
            end
        end
        for index = 1, count do
            app.workerRequires(options.workerRequires[index])
        end
    end
    return app
end


return setmetatable(App, {
    __call = function(_, options)
        return App.new(options)
    end
})
