local json = {}
json.null = {}

local MAX_DEPTH = 128
local objectMarker = {}

function json.object(value)
    value = value or {}
    if type(value) ~= "table" then
        error("json.object expects a table")
    end
    return setmetatable(value, objectMarker)
end

local controlEscapes = {
    ["\b"] = "\\b",
    ["\f"] = "\\f",
    ["\n"] = "\\n",
    ["\r"] = "\\r",
    ["\t"] = "\\t"
}

local function escapeString(value)
    if not value:find('[%z\1-\31\\"]') then return value end
    return value
        :gsub("\\", "\\\\")
        :gsub('"', '\\"')
        :gsub("[%z\1-\31]", function(char)
            return controlEscapes[char] or ("\\u%04x"):format(char:byte())
        end)
end

local function isArray(value)
    local count = 0

    for key in pairs(value) do
        if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
            return false
        end

        count = count + 1
    end

    for i = 1, count do
        if value[i] == nil then
            return false
        end
    end

    return true
end

local function encodeValue(value, active, depth)
    local valueType = type(value)

    if value == nil or value == json.null then
        return "null"
    end

    if valueType == "string" then
        return '"' .. escapeString(value) .. '"'
    end

    if valueType == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            error("Cannot encode NaN or Infinity as JSON")
        end

        return tostring(value)
    end

    if valueType == "boolean" then
        return value and "true" or "false"
    end

    if valueType == "table" then
        if active[value] then
            error("Cannot encode circular table as JSON")
        end
        if depth >= MAX_DEPTH then
            error("JSON nesting limit exceeded")
        end
        active[value] = true
        local result = {}

        if getmetatable(value) ~= objectMarker and isArray(value) then
            for i = 1, #value do
                result[#result + 1] = encodeValue(value[i], active, depth + 1)
            end

            active[value] = nil
            return "[" .. table.concat(result, ",") .. "]"
        end

        for key, item in pairs(value) do
            if type(key) ~= "string" then
                error("JSON object keys must be strings")
            end

            result[#result + 1] =
                '"' .. escapeString(key) .. '":' .. encodeValue(item, active, depth + 1)
        end

        active[value] = nil
        return "{" .. table.concat(result, ",") .. "}"
    end

    error("Unsupported type: " .. valueType)
end

function json.encode(value)
    return encodeValue(value, {}, 0)
end

function json.decode(input)
    if type(input) ~= "string" then
        error("json.decode expects a string")
    end

    local position = 1
    local length = #input
    local depth = 0

    local function skipWhitespace()
        while position <= length do
            local char = input:sub(position, position)

            if char == " "
                or char == "\t"
                or char == "\n"
                or char == "\r"
            then
                position = position + 1
            else
                break
            end
        end
    end

    local parseValue

    local function parseString()
        position = position + 1

        local result = {}

        while position <= length do
            local char = input:sub(position, position)

            if char == '"' then
                position = position + 1
                return table.concat(result)
            end

            if char == "\\" then
                position = position + 1

                if position > length then
                    error("Invalid JSON string")
                end

                local escaped = input:sub(position, position)

                local replacements = {
                    ['"'] = '"',
                    ["\\"] = "\\",
                    ["/"] = "/",
                    ["b"] = "\b",
                    ["f"] = "\f",
                    ["n"] = "\n",
                    ["r"] = "\r",
                    ["t"] = "\t"
                }

                if replacements[escaped] then
                    result[#result + 1] = replacements[escaped]
                    position = position + 1

                elseif escaped == "u" then
                    local hex = input:sub(position + 1, position + 4)

                    if not hex:match("^%x%x%x%x$") then
                        error("Invalid Unicode escape")
                    end

                    local code = tonumber(hex, 16)

                    if code >= 0xD800 and code <= 0xDBFF then
                        if input:sub(position + 5, position + 6) ~= "\\u" then
                            error("Missing low surrogate in JSON string")
                        end
                        local lowHex = input:sub(position + 7, position + 10)
                        if not lowHex:match("^%x%x%x%x$") then
                            error("Invalid low surrogate in JSON string")
                        end
                        local low = tonumber(lowHex, 16)
                        if low < 0xDC00 or low > 0xDFFF then
                            error("Invalid low surrogate in JSON string")
                        end
                        local point = 0x10000 + (code - 0xD800) * 0x400
                            + (low - 0xDC00)
                        result[#result + 1] = string.char(
                            0xF0 + math.floor(point / 0x40000),
                            0x80 + math.floor(point / 0x1000) % 0x40,
                            0x80 + math.floor(point / 0x40) % 0x40,
                            0x80 + point % 0x40
                        )
                        position = position + 6
                    elseif code >= 0xDC00 and code <= 0xDFFF then
                        error("Unexpected low surrogate in JSON string")
                    elseif code < 0x80 then
                        result[#result + 1] = string.char(code)

                    elseif code < 0x800 then
                        result[#result + 1] = string.char(
                            0xC0 + math.floor(code / 0x40),
                            0x80 + code % 0x40
                        )

                    else
                        result[#result + 1] = string.char(
                            0xE0 + math.floor(code / 0x1000),
                            0x80 + math.floor(code / 0x40) % 0x40,
                            0x80 + code % 0x40
                        )
                    end

                    position = position + 5

                else
                    error("Invalid escape sequence: \\" .. escaped)
                end

            else
                if char:byte() < 0x20 then
                    error("Unescaped control character in JSON string")
                end

                result[#result + 1] = char
                position = position + 1
            end
        end

        error("Unterminated JSON string")
    end

    local function parseNumber()
        local start = position
        local char = input:sub(position, position)

        if char == "-" then
            position = position + 1
        end

        char = input:sub(position, position)
        if char == "0" then
            position = position + 1
            if input:sub(position, position):match("%d") then
                error("Invalid JSON number at position " .. start)
            end
        elseif char:match("[1-9]") then
            repeat
                position = position + 1
                char = input:sub(position, position)
            until not char:match("%d")
        else
            error("Invalid JSON number at position " .. start)
        end

        if input:sub(position, position) == "." then
            position = position + 1
            if not input:sub(position, position):match("%d") then
                error("Invalid JSON number at position " .. start)
            end
            repeat
                position = position + 1
            until not input:sub(position, position):match("%d")
        end

        char = input:sub(position, position)
        if char == "e" or char == "E" then
            position = position + 1
            char = input:sub(position, position)
            if char == "+" or char == "-" then
                position = position + 1
            end
            if not input:sub(position, position):match("%d") then
                error("Invalid JSON number at position " .. start)
            end
            repeat
                position = position + 1
            until not input:sub(position, position):match("%d")
        end

        local number = input:sub(start, position - 1)

        local value = tonumber(number)

        if value == nil or value == math.huge or value == -math.huge then
            error("Invalid JSON number")
        end

        return value
    end

    local function parseArray()
        depth = depth + 1
        if depth > MAX_DEPTH then error("JSON nesting limit exceeded") end
        position = position + 1

        local result = {}

        skipWhitespace()

        if input:sub(position, position) == "]" then
            position = position + 1
            depth = depth - 1
            return result
        end

        while true do
            skipWhitespace()

            result[#result + 1] = parseValue()

            skipWhitespace()

            local char = input:sub(position, position)

            if char == "]" then
                position = position + 1
                depth = depth - 1
                return result
            end

            if char ~= "," then
                error("Expected ',' or ']' at position " .. position)
            end

            position = position + 1
        end
    end

    local function parseObject()
        depth = depth + 1
        if depth > MAX_DEPTH then error("JSON nesting limit exceeded") end
        position = position + 1

        local result = json.object()

        skipWhitespace()

        if input:sub(position, position) == "}" then
            position = position + 1
            depth = depth - 1
            return result
        end

        while true do
            skipWhitespace()

            if input:sub(position, position) ~= '"' then
                error("Expected string key at position " .. position)
            end

            local key = parseString()

            skipWhitespace()

            if input:sub(position, position) ~= ":" then
                error("Expected ':' at position " .. position)
            end

            position = position + 1

            skipWhitespace()

            result[key] = parseValue()

            skipWhitespace()

            local char = input:sub(position, position)

            if char == "}" then
                position = position + 1
                depth = depth - 1
                return result
            end

            if char ~= "," then
                error("Expected ',' or '}' at position " .. position)
            end

            position = position + 1
        end
    end

    local function parseLiteral(literal, value)
        if input:sub(position, position + #literal - 1) ~= literal then
            error("Invalid JSON at position " .. position)
        end

        position = position + #literal

        return value
    end

    parseValue = function()
        skipWhitespace()

        local char = input:sub(position, position)

        if char == '"' then
            return parseString()
        end

        if char == "{" then
            return parseObject()
        end

        if char == "[" then
            return parseArray()
        end

        if char == "t" then
            return parseLiteral("true", true)
        end

        if char == "f" then
            return parseLiteral("false", false)
        end

        if char == "n" then
            return parseLiteral("null", json.null)
        end

        if char:match("[%d%-]") then
            return parseNumber()
        end

        error("Unexpected character at position " .. position)
    end

    local result = parseValue()

    skipWhitespace()

    if position <= length then
        error("Unexpected data at position " .. position)
    end

    return result
end


return json
