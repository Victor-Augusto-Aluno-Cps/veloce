local lfs = require("lfs")
local files = {}

local function checked(path)
    local current = path:sub(1, 1) == "/" and "/" or ""
    for part in path:gmatch("[^/]+") do
        current = current == "/" and current .. part
            or (current == "" and part or current .. "/" .. part)
        local attrs = lfs.symlinkattributes(current)
        if not attrs then return nil, 404 end
        if attrs.mode == "link" then return nil, 403 end
    end
    return lfs.attributes(path)
end

function files.root(path)
    if type(path) ~= "string" or path == "" or path:find("[%z\1-\31\\]") then
        error("A raiz pública precisa ser um caminho válido")
    end
    if path:sub(1, 1) ~= "/" then path = lfs.currentdir() .. "/" .. path end
    local parts = {}
    for part in path:gmatch("[^/]+") do
        if part == ".." then
            if #parts == 0 then error("Raiz inválida") end
            parts[#parts] = nil
        elseif part ~= "." then parts[#parts + 1] = part end
    end
    path = "/" .. table.concat(parts, "/")
    local attrs = checked(path)
    if not attrs or attrs.mode ~= "directory" then
        error("A raiz pública precisa ser um diretório existente sem links simbólicos")
    end
    return path
end

function files.resolve(root, relative)
    if type(relative) ~= "string" or relative:find("[%z\1-\31\127\\:]")
        or relative:sub(1, 1) == "/" then return nil, 403 end
    for part in relative:gmatch("[^/]+") do
        if part == ".." or part:sub(1, 1) == "." then return nil, 403 end
    end
    local name = root .. (root == "/" and "" or "/") .. relative
    local attrs, code = checked(name)
    if not attrs then return nil, code or 404 end
    return name, attrs
end

return files
