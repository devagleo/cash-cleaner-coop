-- Unreal's own text form of a property value (what ImportText reads back), written from the value Lua reads: UE4SS
-- has ImportText but no ExportText. Delegates are left out. UE4SS gives Lua no way to read a map's key and value types,
-- so a map's entries are written by what Lua reads in them (numbers, soft references, names, objects); a map holding
-- anything else is left out and keeps its default on the importing side. A reference to an object that lives inside
-- another (a subobject: its path has a ':') goes as None: the other game has no such object, and one reference it
-- cannot find stops ImportText for everything after it.
local export = {}

local systemLibrary = nil -- a native class default object: it lives as long as the engine, keeping it is safe

local function quote(s)
    return '"' .. s:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\r', '\\r'):gsub('\n', '\\n') .. '"'
end

local function softPath(value, class)
    systemLibrary = systemLibrary or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local text = class and systemLibrary:Conv_SoftClassReferenceToString(value) or systemLibrary:Conv_SoftObjectReferenceToString(value)
    text = text:ToString()
    return text == "" and "None" or quote(text)
end

local NUMBERS = { IntProperty = true, Int64Property = true, Int16Property = true, Int8Property = true, UInt16Property = true,
    UInt32Property = true, UInt64Property = true, ByteProperty = true, EnumProperty = true }

-- A date has no fields Lua can read: the text its own import reads, to the second.
function export.dateText(time)
    local kismet = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
    return string.format("%04d.%02d.%02d-%02d.%02d.%02d", kismet:GetYear(time), kismet:GetMonth(time), kismet:GetDay(time),
        kismet:GetHour(time), kismet:GetMinute(time), kismet:GetSecond(time))
end

-- Text of a map key or value by what Lua reads (its UE4SS type name for userdata); nil for what it cannot tell.
local function looseText(value)
    local kind = type(value)
    if kind == "number" then return math.type(value) == "integer" and string.format("%d", value) or string.format("%.9g", value) end
    if kind == "boolean" then return value and "True" or "False" end
    if kind ~= "userdata" then return nil end
    local name = tostring(value)
    if name:find("^TSoftClassPtr") then return softPath(value, true) end
    if name:find("^TSoftObjectPtr") then return softPath(value, false) end
    if name:find("^FName") then return quote(value:ToString()) end
    -- A gameplay tag (a machine's detergents are counted by tag).
    local okTag, tag = pcall(function() return value.TagName:ToString() end)
    if okTag and type(tag) == "string" then return "(TagName=" .. quote(tag) .. ")" end
    -- Any other struct (a scan's sums by currency, its quest rows): its name reads as the struct type's.
    local okStruct, structPath = pcall(function() return value:GetFullName():match("^ScriptStruct (.+)$") end)
    if okStruct and structPath then
        local struct = StaticFindObject(structPath)
        return struct and struct:IsValid() and export.fields(struct, value) or nil
    end
    local ok, path = pcall(function() return value:IsValid() and value:GetFullName():match("^%S+ (.+)$") end)
    if ok and path and not path:find(":", 1, true) then return quote(path) end
    return nil
end

-- Text of value, read through prop; nil for what is left out.
function export.value(prop, value)
    local kind = prop:GetClass():GetFName():ToString()
    if kind == "BoolProperty" then return value and "True" or "False" end
    if kind == "EnumProperty" then
        -- by name, as Unreal writes it (a quest row's Mandatory/Optional)
        local ok, name = pcall(function() return prop:GetEnum():GetNameByValue(value):ToString() end)
        if ok and name and name ~= "None" then return name end
    end
    if NUMBERS[kind] then return string.format("%d", value) end
    if kind == "FloatProperty" or kind == "DoubleProperty" then return string.format("%.9g", value) end
    if kind == "NameProperty" or kind == "StrProperty" then return quote(value:ToString()) end
    if kind == "TextProperty" then return "INVTEXT(" .. quote(value:ToString()) .. ")" end
    if kind == "SoftObjectProperty" then return softPath(value, false) end
    if kind == "SoftClassProperty" then return softPath(value, true) end
    if kind == "ObjectProperty" or kind == "ClassProperty" then
        local path = value:IsValid() and value:GetFullName():match("^%S+ (.+)$")
        return path and not path:find(":", 1, true) and quote(path) or "None"
    end
    if kind == "StructProperty" then
        local struct = prop:GetStruct()
        if struct:GetFName():ToString() == "DateTime" then return export.dateText(value) end
        return export.fields(struct, value)
    end
    if kind == "ArrayProperty" then
        local inner, items = prop:GetInner(), {}
        value:ForEach(function(_, element)
            local text = export.value(inner, element:get())
            if text then items[#items + 1] = text end
        end)
        -- An empty array as "()" followed by another field ended the struct it was in there: ImportText read nothing
        -- more (a finished quest with no rewards, a tag container with no tags). Written as nothing, it imports empty.
        return #items > 0 and "(" .. table.concat(items, ",") .. ")" or ""
    end
    if kind == "MapProperty" then
        local items, unknown = {}, false
        value:ForEach(function(key, element)
            local keyText, valueText = looseText(key:get()), looseText(element:get())
            if keyText and valueText then items[#items + 1] = "(" .. keyText .. "," .. valueText .. ")" else unknown = true end
        end)
        return not unknown and "(" .. table.concat(items, ",") .. ")" or nil
    end
    return nil
end

-- { {name, text}, ... } of the properties a struct or a class declares (with its parents'), read from container;
-- skip names properties to leave out.
function export.pairs(struct, container, skip)
    local items = {}
    local current = struct
    while current and current:IsValid() do
        current:ForEachProperty(function(prop)
            local name = prop:GetFName():ToString()
            if not (skip and skip[name]) then
                local ok, text = pcall(function() return export.value(prop, container[name]) end)
                if ok and text then items[#items + 1] = { name, text } end
            end
        end)
        current = current:GetSuperStruct()
    end
    return items
end

-- "(Name=value,...)": the text of a whole struct.
function export.fields(struct, container, skip)
    local items = {}
    for _, item in ipairs(export.pairs(struct, container, skip)) do items[#items + 1] = item[1] .. "=" .. item[2] end
    return "(" .. table.concat(items, ",") .. ")"
end

-- Whether a struct or a class, with its parents, declares a property of that name.
local function declares(struct, name)
    local current = struct
    while current and current:IsValid() do
        local found = false
        current:ForEachProperty(function(prop)
            if not found and prop:GetFName():ToString() == name then found = true end
        end)
        if found then return true end
        current = current:GetSuperStruct()
    end
    return false
end

-- Imports text into the property name of owner (an object). A name the class does not declare is an error here: UE4SS
-- hands back an empty property for it, and using that brought the game down (a blueprint variable with a space in its
-- name, cut at the space: the guest fell over on the quest the gasholder's explosion gives, 29.10).
function export.import(owner, name, text)
    local class = owner:GetClass()
    if not declares(class, name) then error("no property " .. name, 2) end
    local property = class:Reflection():GetProperty(name)
    property:ImportText(text, property:ContainerPtrToValuePtr(owner), 0, owner)
end

return export
