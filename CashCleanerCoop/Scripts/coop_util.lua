local util = {}

-- UE4SS.log starts over with every launch: what led to a crash was gone with the next start of the game. The mod also
-- appends its lines to its own log next to its scripts, and starts a new one when that has grown big.
local LOG_PATH = (debug.getinfo(1, "S").source:match("^@(.*[\\/])Scripts[\\/]") or "") .. "coop.log"
local LOG_LIMIT = 5 * 1024 * 1024

do
    local file = io.open(LOG_PATH, "rb")
    if file then
        local size = file:seek("end")
        file:close()
        if size > LOG_LIMIT then
            os.remove(LOG_PATH .. ".old")
            os.rename(LOG_PATH, LOG_PATH .. ".old")
        end
    end
end

function util.log(msg)
    print("[CashCleanerCoop] " .. msg .. "\n")
    local file = io.open(LOG_PATH, "ab")
    if file then
        file:write(os.date("%Y-%m-%d %H:%M:%S "), msg, "\n")
        file:close()
    end
end

-- A debug.txt next to the scripts' folder turns on trace lines before the calls into the game that can bring it down
-- (a crash leaves the last of them at the end of the log). The players' copies have none.
do
    local file = io.open(LOG_PATH:gsub("coop%.log$", "debug.txt"), "rb")
    util.debugging = file ~= nil
    if file then file:close() end
end

function util.trace(msg)
    if util.debugging then util.log("trace: " .. msg) end
end

-- The bill each particle of a money effect shows (a pile's, a dryer's): its Niagara component's "Denomination" array,
-- an index per particle (a pile of 3198 tens: 800 of 2). The guest's copies of those objects hold nothing, and their
-- arrays stayed empty: a pile of tens showed every kind of bill there, and a dryer flew none (P43, P45, 03.11).
local arrayLibrary, denominationName = nil, nil -- a native class default object and a name: they live as long as the engine

local function niagaraArrays()
    arrayLibrary = arrayLibrary or StaticFindObject("/Script/Niagara.Default__NiagaraDataInterfaceArrayFunctionLibrary")
    denominationName = denominationName or FName("Denomination")
    return arrayLibrary
end

-- "index:count,..." in index order, "" when empty.
function util.denominations(niagara)
    local values = niagaraArrays():GetNiagaraArrayInt32(niagara, denominationName)
    local counts, order = {}, {}
    local function add(value)
        if type(value) ~= "number" then return end
        if not counts[value] then
            counts[value] = 0
            order[#order + 1] = value
        end
        counts[value] = counts[value] + 1
    end
    if type(values) == "table" then
        for _, value in ipairs(values) do add(type(value) == "number" and value or value:get()) end
    elseif values then
        values:ForEach(function(_, element) add(element:get()) end)
    end
    table.sort(order)
    local parts = {}
    for _, value in ipairs(order) do parts[#parts + 1] = value .. ":" .. counts[value] end
    return table.concat(parts, ",")
end

-- The array from such text, as long as the host's, its kinds spread through it evenly. Returns its length.
function util.setDenominations(niagara, text)
    local kinds, total = {}, 0
    for value, count in text:gmatch("(-?%d+):(%d+)") do
        kinds[#kinds + 1] = { tonumber(value), tonumber(count) }
        total = total + tonumber(count)
    end
    local values, used = {}, {}
    for i = 1, total do
        local best, lag = 1, nil
        for k, kind in ipairs(kinds) do
            local behind = kind[2] * i / total - (used[k] or 0)
            if not lag or behind > lag then best, lag = k, behind end
        end
        used[best] = (used[best] or 0) + 1
        values[i] = kinds[best][1]
    end
    niagaraArrays():SetNiagaraArrayInt32(niagara, denominationName, values)
    return total
end

-- Sets them if they differ and restarts the effect, its particles born again with them. countName, if given, is the
-- effect's int parameter for how many bills it shows, set to theirs: a dryer flies at most "MaxBills", which the
-- replica's own start set to the none it blows, and with the array alone it flew nothing. True if they were set.
function util.showDenominations(niagara, text, countName)
    if text == "" or util.denominations(niagara) == text then return false end
    local total = util.setDenominations(niagara, text)
    if countName then niagara:SetIntParameter(countName, total) end
    niagara:ResetSystem()
    return true
end

-- A title and many lines at once, into the mod's log only.
function util.logBlock(title, lines)
    print("[CashCleanerCoop] " .. title .. " (" .. #lines .. " lines in coop.log)\n")
    local file = io.open(LOG_PATH, "ab")
    if not file then return end
    file:write(os.date("%Y-%m-%d %H:%M:%S "), title, "\n")
    for _, line in ipairs(lines) do file:write("    ", line, "\n") end
    file:close()
end

-- Lua holds UObjects as raw pointers: one kept across ticks can be freed by garbage collection, and even
-- IsValid() on it then reads freed memory. Long-lived references are kept as paths and looked up again.
function util.pathOf(obj)
    return obj:GetFullName():match("^%S+ (.+)$")
end

-- The live object at path, if it is still the one that was at address (when given). An object the engine is
-- destroying counts as gone: the mod's loops run inside the game's own calls, also while a world is torn down, and
-- reading such an object crashed UE4SS (FFieldClassVariant::GetFName).
local systemLibrary = nil -- a native class default object: it lives as long as the engine, keeping it is safe

function util.resolve(path, address)
    if not path then return nil end
    local obj = StaticFindObject(path)
    if not obj:IsValid() or (address and obj:GetAddress() ~= address) then return nil end
    systemLibrary = systemLibrary or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    if not systemLibrary:IsValid(obj) then return nil end
    return obj
end

-- UE4SS 3.0.1 remembers each property it has looked up by name (obj.Name, Reflection():GetProperty) under the address
-- of the object's class and never forgets it. A blueprint class goes with its world and is loaded anew with the next
-- one; when the new class lands where an old one was, UE4SS hands out a property of the freed class: reads crashed it
-- (FFieldClassVariant::GetFName) and writes went into whatever had taken that memory (a quest's property written as a
-- counting machine's field, then a fatal error in UObjectHash). A class that stays loaded never moves, so the classes
-- of the objects the mod reads and writes by name stay loaded for the life of the game, in the engine's own list of
-- objects a game instance keeps alive. Native classes never go.
local keptClasses = {} -- class address -> true once the class is kept (or native)

function util.keepClassLoaded(obj)
    local class = obj:GetClass()
    local address = class:GetAddress()
    if keptClasses[address] then return end
    local full = class:GetFullName()
    if not full:match("^Class ") then
        local gameInstance = FindFirstOf("GameInstance")
        if not gameInstance:IsValid() then return end
        -- UE4SS's TArray cannot append (it writes past the end), so the list is imported whole.
        local paths = {}
        gameInstance.ReferencedObjects:ForEach(function(_, element)
            local kept = element:get()
            if kept:IsValid() then paths[#paths + 1] = util.pathOf(kept) end
        end)
        paths[#paths + 1] = full:match("^%S+ (.+)$")
        local property = gameInstance:Reflection():GetProperty("ReferencedObjects")
        property:ImportText("(" .. table.concat(paths, ",") .. ")", property:ContainerPtrToValuePtr(gameInstance), 0,
            gameInstance)
        if gameInstance.ReferencedObjects:GetArrayNum() ~= #paths then util.log("could not keep " .. full .. " loaded") end
    end
    keptClasses[address] = true
end

function util.loadObject(path)
    util.trace("find " .. path)
    local obj = StaticFindObject(path)
    if not obj:IsValid() then
        util.trace("load " .. path)
        obj = LoadAsset(path) or CreateInvalidObject()
    end
    return obj
end

-- Live objects of a class. FindAllOf also returns what is left of the previous world until garbage collection purges
-- it, and a class can go before its last objects: reading such an object right after joining crashed UE4SS.
function util.findAll(className)
    local list = {}
    local found = FindAllOf(className)
    if found then
        systemLibrary = systemLibrary or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        for _, obj in ipairs(found) do
            if obj:IsValid() and systemLibrary:IsValid(obj) then list[#list + 1] = obj end
        end
    end
    return list
end

-- World subsystems of the previous world can outlive a travel for a moment; their outer is the world.
function util.findInWorld(className, world)
    for _, obj in ipairs(util.findAll(className)) do
        local ok, same = pcall(function() return obj:GetOuter():GetAddress() == world:GetAddress() end)
        if ok and same then return obj end
    end
    return nil
end

function util.className(obj)
    return obj:GetClass():GetFName():ToString()
end

-- Drops the entries of a table kept per guest (keyed by its controller's address) whose guest is gone: a guest joining
-- later can get a controller at the freed address and would inherit what was "already sent".
function util.forgetGone(byGuest, guestControllers)
    local present = {}
    for _, pc in ipairs(guestControllers) do present[pc:GetAddress()] = true end
    for key in pairs(byGuest) do
        if not present[key] then byGuest[key] = nil end
    end
end

return util
