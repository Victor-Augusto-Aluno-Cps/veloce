local path = {}

function path.decodeUrl(str)
    if str == nil then
        return nil
    end

    str = tostring(str)
    if not str:find("[+%%]") then return str end
    str = str:gsub("%+", " ")
    str = str:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end)

    return str
end

function path.findRoute(app, req)
    local normalized = req._normalized and req.path or path.normalize(req.path)
    local routeLookup = app._routeLookup and app._routeLookup[req.method]
    if routeLookup then
        local route = routeLookup[normalized]
        if route then
            req.params = {}
            return route
        end
    end

    local routes = (app._dynamicRoutes and app._dynamicRoutes[req.method])
        or (app._routes and app._routes[req.method])

    if not routes or #routes == 0 then
        return nil
    end

    local requestSegments = {}
    for segment in normalized:gmatch("[^/]+") do
        requestSegments[#requestSegments + 1] = segment
    end

    for _, route in ipairs(routes) do
        local routeSegments = route.segments
        if not routeSegments then
            routeSegments = {}
            for segment in route.path:gmatch("[^/]+") do
                routeSegments[#routeSegments + 1] = segment
            end
        end

        if #routeSegments == #requestSegments then
            local params = {}
            local matches = true
            for index, segment in ipairs(routeSegments) do
                if segment:sub(1, 1) == ":" and #segment > 1 then
                    params[segment:sub(2)] = requestSegments[index]:gsub(
                        "%%(%x%x)",
                        function(hex)
                            return string.char(tonumber(hex, 16))
                        end
                    )
                elseif segment ~= requestSegments[index] then
                    matches = false
                    break
                end
            end
            if matches then
                req.params = params
                return route
            end
        end
    end

    return nil
end

function path.normalize(value)
    if value == nil or value == "" then
        return "/"
    end

    value = tostring(value)

    if value:sub(1, 1) == "/" and not value:find("[?#]")
        and not value:find("//", 1, true)
        and (value == "/" or value:sub(-1) ~= "/") then
        return value
    end

    value = value:gsub("[?#].*$", "")

    if value:sub(1, 1) ~= "/" then
        value = "/" .. value
    end

    value = value:gsub("/+", "/")

    if value ~= "/" then
        value = value:gsub("/+$", "")
    end

    return value ~= "" and value or "/"
end

function path.parseQuery(queryString, req)
    if not req then
        error("path.parseQuery: request object is required")
    end

    req.query = {}

    if not queryString or queryString == "" then
        return req.query
    end

    queryString = queryString:gsub("^%?", "")

    for parameter in queryString:gmatch("[^&]+") do
        local key, value = parameter:match("^([^=]*)=(.*)$")

        if key == nil then
            key = parameter
            value = ""
        end

        key = path.decodeUrl(key)
        value = path.decodeUrl(value)

        if key ~= "" then
            local current = req.query[key]

            if current == nil then
                req.query[key] = value

            elseif type(current) == "table" then
                table.insert(current, value)

            else
                req.query[key] = {
                    current,
                    value
                }
            end
        end
    end

    return req.query
end


return path
