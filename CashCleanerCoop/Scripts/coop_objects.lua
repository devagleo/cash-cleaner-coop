-- Keeps the guest's world in line with the host's interactive objects.
-- Host: turns on Unreal replication for its active objects (existence, movement, visibility), binds each one
-- to the guest's replica under an id and streams what replication does not carry: mesh, materials and custom
-- primitive data. Guest: applies that visual state and hides the level's own copies of objects that the
-- host's save has replaced.
local util = require("coop_util")
local net = require("coop_net")
local export = require("coop_export")

local objects = {}

local EXCLUDED_CLASSES = { BP_CharacterHands_C = true }
local NET_UPDATE_FREQUENCY = 20
local BIND_DELAY = 0.3 -- replication needs a moment to create the guest's replica
local BIND_RETRY = 1.0
local BINDS_PER_TICK = 50
local VISUAL_CHECKS_PER_TICK = 40
local RETIRE_DELAY = 1.0 -- an object back in the pool keeps replicating this long so that the guest sees it hide
-- An object from the pool starts replicating once it has been on the host's lists this long. Making a darknet order's
-- money barrels, the game takes one bill out of the pool as a model and puts it back every 100-300 ms for seconds on
-- end: replicated in between, a replica of it stayed shown at the pool's place (0, 0, 0), the hiding never having
-- reached the guest. The level's own objects are tracked at once: the guest keeps its copies of those tracked when it
-- joins and hides the rest (held back, switches, machines and screens went missing there).
local TRACK_DELAY = 0.5

local function assetPath(obj)
    return obj:GetFullName():match("^%S+ (.+)$")
end

-- Actors loaded with a level keep their editor names (UAID_... or a small suffix); actors spawned at
-- runtime get numbers counted down from 2^31.
local function isLevelName(name)
    if name:find("UAID") then return true end
    local number = tonumber(name:match("_(%d+)$"))
    return number == nil or number < 1000000000
end

-- The scale the game draws an object at apart from its own (a dryer shrinks what it blows, SetVisualScaleOverTime): ""
-- when the object has none.
local function visualScaleText(obj)
    local ok, scale = pcall(function() return obj.VisualEffectsComponent.VisualScale end)
    return ok and type(scale) == "number" and string.format("%.2f", scale) or ""
end

-- How dirty, wet or burnt a pile is: floats by gameplay tag that its blueprint draws (UpdateModifiers, on its modifier
-- component's change event). The component takes them from what the pile holds (the composition's CollectedModifiers,
-- mixed from the bank), from its own SelfModifiers, or both, by its ModifierScope. The guest's empty copies had none, and
-- a dirty pile looked clean there (P52, 03.11). "tag=value;..." sorted, "" when none; a later map's value wins.
local SCOPE_SELF, SCOPE_COMPOSITION = 0, 1 -- EInteractiveObjectModifierScope

local function modifiersText(maps)
    local values, parts = {}, {}
    for _, map in ipairs(maps) do
        map:ForEach(function(key, value) values[key:get().TagName:ToString()] = value:get() end)
    end
    for tag, value in pairs(values) do parts[#parts + 1] = string.format("%s=%.3g", tag, value) end
    table.sort(parts)
    return table.concat(parts, ";")
end

local function pileModifiers(obj)
    local modifier, composition = obj.ModifierObject, obj.CompositionObject
    if not modifier or not modifier:IsValid() then return "" end
    local scope, maps = modifier.ModifierScope, {}
    if scope ~= SCOPE_SELF and composition and composition:IsValid() then
        maps[#maps + 1] = composition.CollectedModifiers.Modifiers
    end
    if scope ~= SCOPE_COMPOSITION then maps[#maps + 1] = modifier.SelfModifiers end
    return modifiersText(maps)
end

-- A pile of loose money has no mesh: its size is a sphere radius that the host sets from what the pile holds, and
-- it shapes both the particle pile and the sensor that aiming hits. The guest's empty copies stay at nothing. The bills
-- its particles show come from what it holds too (see util.denominations), and so does its dirt (pileModifiers):
-- "pile|radius|denominations|visual scale|modifiers".
local function pileSignature(obj)
    local ok, radius = pcall(function() return obj.SphereRadius end)
    if not ok or type(radius) ~= "number" then return nil end
    local okBills, bills = pcall(function() return util.denominations(obj.Niagara) end)
    local okMods, mods = pcall(pileModifiers, obj)
    return string.format("pile|%.2f|%s|%s|%s", radius, okBills and bills or "", visualScaleText(obj),
        okMods and mods or "")
end

-- A dynamic material instance goes as its parent with the parameters set on it, "parent{name=value~name=r/g/b/a~
-- name=@texture}": a stack of bills draws the dirt of its top and bottom bills so, and sent as the parent alone, a dirty
-- stack was clean in the guest's hands (28.10, in play). Another material goes as its path.
local function materialText(material)
    if util.className(material) ~= "MaterialInstanceDynamic" then return assetPath(material) end
    local parent = material.Parent
    if not parent:IsValid() then return "" end
    local params = {}
    material.ScalarParameterValues:ForEach(function(_, element)
        local p = element:get()
        params[#params + 1] = p.ParameterInfo.Name:ToString() .. "=" .. string.format("%.3g", p.ParameterValue)
    end)
    material.VectorParameterValues:ForEach(function(_, element)
        local p = element:get()
        local c = p.ParameterValue
        params[#params + 1] = string.format("%s=%.3g/%.3g/%.3g/%.3g", p.ParameterInfo.Name:ToString(), c.R, c.G, c.B, c.A)
    end)
    material.TextureParameterValues:ForEach(function(_, element)
        local p = element:get()
        local texture = p.ParameterValue
        params[#params + 1] = p.ParameterInfo.Name:ToString() .. "=@" .. (texture:IsValid() and assetPath(texture) or "")
    end)
    return assetPath(parent) .. (#params > 0 and ("{" .. table.concat(params, "~") .. "}") or "")
end

-- "mesh|material;material|float,float|collision|scale|profile|visual scale", materials as materialText writes them.
-- Collision rides along because it does not replicate: the game turns it off for what it attaches to a carrier
-- (cargo on a cart or pallet, packs in a stash), and the guest's copies of those would stay solid. So does the scale:
-- a stack of bills grows by its scale as bills go in, and only the scale it was spawned with replicates. And the
-- collision profile, which the game sets when it initializes an object and the replicas never get: the guest's
-- pickup trace stopped at a counting machine's body (a physics actor lets it through) instead of reaching its tray.
local function visualSignature(obj)
    if not obj:IsValid() then return nil end
    local ok, data = pcall(function() return obj:ExtractVisualData() end)
    if not ok or type(data) ~= "table" or not data.Mesh:IsValid() then return pileSignature(obj) end
    local materials = {}
    for i = 1, #data.Materials do
        local material = data.Materials[i]:get()
        local okText, text = pcall(materialText, material)
        if not okText then
            -- the parent alone, as before parameters were sent
            if material:IsValid() and util.className(material) == "MaterialInstanceDynamic" then material = material.Parent end
            text = material:IsValid() and assetPath(material) or ""
        end
        materials[i] = text
    end
    local floats = {}
    for i = 1, #data.CustomPrimitiveData.Data do
        floats[i] = string.format("%.9g", data.CustomPrimitiveData.Data[i]:get())
    end
    local root = obj:K2_GetRootComponent()
    local hasCollision, collision = pcall(function() return root:GetCollisionEnabled() end)
    local s = root.RelativeScale3D
    local hasProfile, profile = pcall(function() return root:GetCollisionProfileName():ToString() end)
    return assetPath(data.Mesh) .. "|" .. table.concat(materials, ";") .. "|" .. table.concat(floats, ",")
        .. "|" .. (hasCollision and tostring(collision) or "") .. string.format("|%.3f,%.3f,%.3f", s.X, s.Y, s.Z)
        .. "|" .. (hasProfile and profile or "") .. "|" .. visualScaleText(obj)
end

-- Host ------------------------------------------------------------------------------------------

-- pending: address -> when an object not tracked yet was first seen on the lists (see TRACK_DELAY)
local host = { tracked = {}, byId = {}, list = {}, nextId = 1, cursor = 1, guests = {}, retiring = {}, pending = {} }

local function track(obj, now)
    util.keepClassLoaded(obj)
    local name = obj:GetFName():ToString()
    local entry = { obj = obj, path = util.pathOf(obj), address = obj:GetAddress(), id = host.nextId, name = name,
        level = isLevelName(name), since = now }
    host.nextId = host.nextId + 1
    obj:SetReplicates(true)
    obj:SetReplicateMovement(true)
    obj.NetUpdateFrequency = NET_UPDATE_FREQUENCY
    obj.bAlwaysRelevant = true
    host.tracked[obj:GetAddress()] = entry
    host.byId[entry.id] = entry
    return entry
end

local function scan(world, now)
    local sub = util.findInWorld("InteractiveObjectSubsystem", world)
    if not sub then return {}, {} end
    local current = {}
    for _, listName in ipairs({ "ObjectsList", "VisualObjectsList" }) do
        sub[listName]:ForEach(function(_, element)
            local obj = element:get()
            if obj:IsValid() and not EXCLUDED_CLASSES[util.className(obj)] then current[obj:GetAddress()] = obj end
        end)
    end
    local added, removed = {}, {}
    for address, obj in pairs(current) do
        local entry = host.tracked[address]
        if entry then
            entry.obj = obj
        else
            local since = host.pending[address]
            if not since and isLevelName(obj:GetFName():ToString()) then
                added[#added + 1] = track(obj, now)
            elseif not since then
                host.pending[address] = now
            elseif now - since >= TRACK_DELAY then
                host.pending[address] = nil
                added[#added + 1] = track(obj, now)
            end
        end
    end
    for address in pairs(host.pending) do
        if not current[address] then host.pending[address] = nil end
    end
    for address, entry in pairs(host.tracked) do
        if not current[address] then
            -- Back in the pool or destroyed. Replication runs a moment longer so that the guest's replica hides
            -- too, then stops until the pool hands the object out again (the replica is reused then).
            local obj = util.resolve(entry.path, address)
            if obj then
                obj:ForceNetUpdate()
                host.retiring[address] = { path = entry.path, at = now + RETIRE_DELAY }
            end
            entry.obj = nil
            host.tracked[address] = nil
            host.byId[entry.id] = nil
            removed[#removed + 1] = entry
        end
    end
    for address, retiring in pairs(host.retiring) do
        if current[address] then
            host.retiring[address] = nil
        else
            local obj = util.resolve(retiring.path, address)
            if not obj then
                host.retiring[address] = nil
            elseif now >= retiring.at then
                obj:SetReplicates(false)
                host.retiring[address] = nil
            else
                obj:ForceNetUpdate()
            end
        end
    end
    if #added > 0 or #removed > 0 then
        host.list = {}
        for _, entry in pairs(host.tracked) do host.list[#host.list + 1] = entry end
    end
    return added, removed
end

local function refreshVisuals()
    local count = #host.list
    for _ = 1, math.min(VISUAL_CHECKS_PER_TICK, count) do
        if host.cursor > count then host.cursor = 1 end
        local entry = host.list[host.cursor]
        host.cursor = host.cursor + 1
        if entry.obj:IsValid() then entry.visual = visualSignature(entry.obj) end
    end
end

local function guestState(pc)
    local key = pc:GetAddress()
    local state = host.guests[key]
    if not state then
        state = { pc = pc, bound = {}, bindSentAt = {}, sentVisual = {}, keepSent = false }
        host.guests[key] = state
    end
    return state
end

local function syncGuest(state, added, removed, now)
    local pc = state.pc
    -- The guest hides its own copies of level objects that are not on this list.
    if not state.keepSent then
        local names = {}
        for _, entry in pairs(host.tracked) do
            if entry.level then names[#names + 1] = entry.name end
        end
        net.toGuestBatched(pc, "K", names, ",")
        net.toGuest(pc, "KE", "")
        state.keepSent = true
    else
        for _, entry in ipairs(added) do
            if entry.level then net.toGuest(pc, "S", entry.name) end
        end
        for _, entry in ipairs(removed) do
            if entry.level then net.toGuest(pc, "H", entry.name) end
        end
    end
    for _, entry in ipairs(removed) do
        state.bound[entry.id], state.bindSentAt[entry.id], state.sentVisual[entry.id] = nil, nil, nil
    end

    local binds = 0
    for _, entry in ipairs(host.list) do
        if binds >= BINDS_PER_TICK then break end
        local id, sentAt = entry.id, state.bindSentAt[entry.id]
        if not state.bound[id] and now - entry.since >= BIND_DELAY and (not sentAt or now - sentAt >= BIND_RETRY)
            and entry.obj:IsValid() then
            net.bind(pc, id, entry.obj)
            state.bindSentAt[id] = now
            binds = binds + 1
        end
    end

    local visuals = {}
    for id in pairs(state.bound) do
        local entry = host.byId[id]
        if entry then
            entry.visual = entry.visual or visualSignature(entry.obj)
            if entry.visual and state.sentVisual[id] ~= entry.visual then
                visuals[#visuals + 1] = id .. "=" .. entry.visual
                state.sentVisual[id] = entry.visual
            end
        end
    end
    if #visuals > 0 then net.toGuestBatched(pc, "V", visuals, "\n") end
end

function objects.hostTick(world, guestControllers, now)
    local present = {}
    for _, pc in ipairs(guestControllers) do present[pc:GetAddress()] = true end
    for key, state in pairs(host.guests) do
        if not present[key] or not state.pc:IsValid() then host.guests[key] = nil end
    end
    if #guestControllers == 0 then return end
    local added, removed = scan(world, now)
    refreshVisuals()
    for _, pc in ipairs(guestControllers) do syncGuest(guestState(pc), added, removed, now) end
end

-- Message handlers run between ticks, so the object is looked up again rather than taken from the last scan.
function objects.hostObject(id)
    local entry = host.byId[id]
    return entry and util.resolve(entry.path, entry.address)
end

function objects.hostIdOf(obj)
    local entry = host.tracked[obj:GetAddress()]
    return entry and entry.id or nil
end

-- An object the host hands to a guest right now: tracked at once if the scan has not seen it yet or holds it back (see
-- TRACK_DELAY). Returns its id.
function objects.hostTrack(obj)
    if EXCLUDED_CLASSES[util.className(obj)] then return nil end
    local entry = host.tracked[obj:GetAddress()]
    if not entry then
        host.pending[obj:GetAddress()] = nil
        entry = track(obj, os.clock())
        host.list[#host.list + 1] = entry
    end
    return entry.id
end

-- Binds the guest's replica of id now, ahead of the bind the tick sends once replication has had a moment: a replica
-- the guest already has (an object back from the pool) binds at once; one that replication has not made yet is not
-- found there, and the tick's bind follows.
function objects.bindNow(pc, id)
    local entry = host.byId[id]
    if entry and entry.obj and entry.obj:IsValid() then net.bind(pc, id, entry.obj) end
end

-- Tracked objects within radius of a point, as { id, obj }. The objects come from this tick's scan: use them in this
-- tick only.
function objects.hostNear(location, radius)
    local list = {}
    for _, entry in ipairs(host.list) do
        local obj = entry.obj
        if obj and obj:IsValid() then
            local l = obj:K2_GetActorLocation()
            if (l.X - location.X) ^ 2 + (l.Y - location.Y) ^ 2 + (l.Z - location.Z) ^ 2 <= radius ^ 2 then
                list[#list + 1] = { id = entry.id, obj = obj }
            end
        end
    end
    return list
end

-- The look of an object whose state the host just changed (a guest let go of it), ahead of the round.
function objects.refreshVisual(id)
    local entry, obj = host.byId[id], objects.hostObject(id)
    if entry and obj then entry.visual = visualSignature(obj) end
end

function objects.visualOf(id)
    local entry, obj = host.byId[id], objects.hostObject(id)
    if not obj then return nil end
    entry.visual = entry.visual or visualSignature(obj)
    return entry.visual
end

function objects.hostStats()
    local guests = 0
    for _ in pairs(host.guests) do guests = guests + 1 end
    return string.format("tracked=%d guests=%d", #host.list, guests)
end

net.on("A", function(sender, payload)
    local state = host.guests[sender:GetAddress()]
    if not state then return end
    for id in payload:gmatch("%d+") do state.bound[tonumber(id)] = true end
end)

-- Guest -----------------------------------------------------------------------------------------

local guest = {
    refs = {}, idByAddress = {}, pendingVisual = {}, visuals = {}, acks = {}, keepNames = {}, keepComplete = false,
    hidden = {}, nextHideCheck = 0, parked = {}, cursor = 0, maxId = 0, restores = {}, restored = 0, restoredLogAt = 0,
}
local HIDE_CHECK_INTERVAL = 2.0
local RESTORES_PER_LOOK = 3 -- times a replica's look is put back before the host sends a new one (see restoreLook)
local RESTORED_LOG_INTERVAL = 10
local SYNC_PER_TICK = 60 -- replicas looked over per tick (see syncReplicas)
local SETTLE_DISTANCE = 3 -- how far a sleeping replica may lie from the host's sleeping body
local NONE = FName("None")
local staticMeshComponentClass, playerCharacterClass

-- The replica bound to id, looked up again on every use (see util.resolve).
local function boundObject(id)
    local ref = guest.refs[id]
    if not ref then return nil end
    local obj = util.resolve(ref.path, ref.address)
    if not obj then guest.refs[id] = nil end
    return obj
end

-- The asset at path for a replica's look, preferably the one the component already has. Right after joining,
-- the replicas' blueprints stream their own variants in, and UE4SS's StaticFindObject on a package that is
-- still loading can crash; LoadAsset goes through the engine's loader, which waits for it. loaded caches
-- assets for one batch only: nothing is collected in between.
local function loadVisual(path, loaded)
    if loaded[path] == nil then
        util.trace("look " .. path)
        local ok, asset = pcall(LoadAsset, path)
        loaded[path] = ok and asset and asset:IsValid() and asset or false
    end
    return loaded[path] or nil
end

local function visualAsset(path, current, loaded)
    if current:IsValid() then
        if util.pathOf(current) == path then return current end
        if util.className(current) == "MaterialInstanceDynamic" and current.Parent:IsValid()
            and util.pathOf(current.Parent) == path then
            return current.Parent
        end
    end
    return loadVisual(path, loaded)
end

-- The host's parameters (see materialText) on a dynamic instance of base in the slot: the one there already, if it is of
-- base, or a new one.
local function applyParameters(comp, slot, current, base, params, loaded)
    local instance = current
    if not (current:IsValid() and util.className(current) == "MaterialInstanceDynamic" and current.Parent:IsValid()
            and current.Parent:GetAddress() == base:GetAddress()) then
        instance = comp:CreateDynamicMaterialInstance(slot, base, NONE)
    end
    if not instance or not instance:IsValid() then return end
    for name, value in params:gmatch("([^=~]+)=([^~]*)") do
        local r, g, b, a = value:match("^([^/]+)/([^/]+)/([^/]+)/([^/]+)$")
        if value:sub(1, 1) == "@" then
            local texture = #value > 1 and loadVisual(value:sub(2), loaded)
            if texture then instance:SetTextureParameterValue(FName(name), texture) end
        elseif r then
            instance:SetVectorParameterValue(FName(name), { R = tonumber(r), G = tonumber(g), B = tonumber(b), A = tonumber(a) })
        elseif tonumber(value) then
            instance:SetScalarParameterValue(FName(name), tonumber(value))
        end
    end
end

local function applyVisualScale(obj, text)
    local wanted = tonumber(text)
    if not wanted then return end
    local comp = obj.VisualEffectsComponent
    if comp:IsValid() and math.abs(comp.VisualScale - wanted) > 0.01 then comp:SetVisualScale(wanted, 0, true) end
end

-- A pile's own tick sets its particles' size every frame: the radius times its visual scale (GetVisualSphereRadius), and
-- a dryer takes the scale to nothing over two seconds (03.11, trace). The replicas' tick does not run, so a received
-- scale changed nothing there: the size is set here instead.
local VISUAL_RADIUS, SPHERE_RADIUS = FName("VisualRadius"), FName("SphereRadius")

local function showPileSize(obj)
    local out = {}
    local visual = obj:GetVisualSphereRadius(out)
    if type(visual) ~= "number" then visual = out.VisualRadius end
    if type(visual) ~= "number" then return end
    obj.Niagara:SetVariableFloat(VISUAL_RADIUS, visual)
    pcall(function() obj.WetFX:SetVariableFloat(SPHERE_RADIUS, visual) end)
end

-- What a replica was given: its own modifiers once its scope is Self, none before (its composition is empty).
local function replicaModifiers(modifier)
    return modifier.ModifierScope == SCOPE_SELF and modifiersText({ modifier.SelfModifiers }) or ""
end

-- The host's modifiers become the replica's own: with the scope Self its component answers with them instead of its
-- empty composition, and the change event has the pile's own blueprint draw them (dirt, drips) as the host's game does.
local function showPileModifiers(obj, text)
    local modifier = obj.ModifierObject
    if not modifier or not modifier:IsValid() or replicaModifiers(modifier) == text then return end
    local entries = {}
    for tag, value in text:gmatch("([^=;]+)=([^;]*)") do
        entries[#entries + 1] = string.format('((TagName="%s"),%s)', tag, value)
    end
    export.import(modifier, "ModifierScope", "Self")
    export.import(modifier, "SelfModifiers", "(" .. table.concat(entries, ",") .. ")")
    util.trace("pile modifiers " .. text)
    modifier:NotifyOnModifiersChanged()
end

local function applyVisual(obj, signature, loaded)
    local radiusText, bills, pileScale, mods = signature:match("^pile|([^|]*)|?([^|]*)|?([^|]*)|?(.*)$")
    if radiusText then
        -- first: the pile's own update on a change of its modifiers may redo its size and bills, set again below
        pcall(showPileModifiers, obj, mods)
        local radius, current = tonumber(radiusText), obj.SphereRadius
        if radius and type(current) == "number" and math.abs(current - radius) > 0.005 then obj:SetSphereRadius(radius) end
        -- after the radius: the pile's own update may set its particles' bills again (and restarted, they show them)
        pcall(function() util.showDenominations(obj.Niagara, bills) end)
        pcall(applyVisualScale, obj, pileScale)
        pcall(showPileSize, obj)
        return
    end
    local meshPath, materialList, floatList, collision, scale, profile, visualScale =
        signature:match("^([^|]*)|([^|]*)|([^|]*)|(%d?)|([^|]*)|([^|]*)|?(.*)$")
    if not meshPath then return end
    staticMeshComponentClass = staticMeshComponentClass or StaticFindObject("/Script/Engine.StaticMeshComponent")
    local comp = obj:K2_GetRootComponent()
    if not comp:IsValid() or not comp:IsA(staticMeshComponentClass) then return end
    local current = comp.StaticMesh
    local mesh = visualAsset(meshPath, current, loaded)
    if mesh and (not current:IsValid() or current:GetAddress() ~= mesh:GetAddress()) then
        comp:SetStaticMesh(mesh)
    end
    local slot = 0
    for entry in (materialList .. ";"):gmatch("([^;]*);") do
        local path, params = entry:match("^([^{]*){(.*)}$")
        path = path or entry
        if path ~= "" then
            local current = comp:GetMaterial(slot)
            local material = visualAsset(path, current, loaded)
            if material and params then
                applyParameters(comp, slot, current, material, params, loaded)
            elseif material then
                comp:SetMaterial(slot, material)
            end
        end
        slot = slot + 1
    end
    local index = 0
    for value in (floatList .. ","):gmatch("([^,]*),") do
        if value ~= "" then comp:SetCustomPrimitiveDataFloat(index, tonumber(value)) end
        index = index + 1
    end
    local sx, sy, sz = scale:match("^([^,]+),([^,]+),([^,]+)$")
    local s = comp.RelativeScale3D
    sx, sy, sz = tonumber(sx), tonumber(sy), tonumber(sz)
    if sx and math.max(math.abs(s.X - sx), math.abs(s.Y - sy), math.abs(s.Z - sz)) > 0.001 then
        comp:SetRelativeScale3D({ X = sx, Y = sy, Z = sz })
    end
    -- What hangs on a player character is in someone's hands, and the game sets its collision there. The profile goes
    -- first: it brings a collision state of its own.
    local wanted = tonumber(collision)
    playerCharacterClass = playerCharacterClass or StaticFindObject("/Script/CashCleanerSim.PlayerCharacter")
    local parent = obj:GetAttachParentActor()
    local inHands = parent:IsValid() and parent:IsA(playerCharacterClass)
    if profile ~= "" and not inHands and comp:GetCollisionProfileName():ToString() ~= profile then
        comp:SetCollisionProfileName(FName(profile), false)
    end
    if wanted and not inHands and comp:GetCollisionEnabled() ~= wanted then
        comp:SetCollisionEnabled(wanted)
    end
    pcall(applyVisualScale, obj, visualScale)
end

local function setLevelObjectHidden(obj, hidden)
    obj:SetActorHiddenInGame(hidden)
    obj:SetActorEnableCollision(not hidden)
    if hidden then pcall(function() obj:SetSimulatePhysics(false) end) end
end

local function findLevelObject(name)
    for _, obj in ipairs(util.findAll("InteractiveObject")) do
        if obj:GetFName():ToString() == name then return obj end
    end
    return nil
end

net.onBind(function(id, obj)
    if not obj or not obj:IsValid() then return end -- not replicated yet; the host retries
    util.keepClassLoaded(obj)
    guest.refs[id] = { path = util.pathOf(obj), address = obj:GetAddress() }
    guest.idByAddress[obj:GetAddress()] = id
    guest.maxId = math.max(guest.maxId, id)
    guest.acks[#guest.acks + 1] = id
    local pending = guest.pendingVisual[id]
    if pending then
        guest.pendingVisual[id] = nil
        applyVisual(obj, pending, {})
    end
end)

net.on("V", function(_, payload)
    local loaded = {}
    for id, signature in payload:gmatch("(%d+)=([^\n]*)") do
        id = tonumber(id)
        guest.visuals[id], guest.restores[id] = signature, nil
        local obj = boundObject(id)
        if obj then applyVisual(obj, signature, loaded) else guest.pendingVisual[id] = signature end
    end
end)

net.on("K", function(_, payload)
    for name in payload:gmatch("[^,]+") do guest.keepNames[name] = true end
end)

-- The list can arrive while the guest is still loading the level, so hiding runs from the guest tick.
net.on("KE", function()
    guest.keepComplete = true
end)

local function hideStaleLevelObjects()
    local count = 0
    for _, obj in ipairs(util.findAll("InteractiveObject")) do
        local name = obj:GetFName():ToString()
        if isLevelName(name) and not guest.keepNames[name] and not guest.hidden[name] then
            setLevelObjectHidden(obj, true)
            guest.hidden[name] = util.pathOf(obj)
            count = count + 1
        end
    end
    if count > 0 then util.log("hid " .. count .. " level objects the host's save replaced") end
end

-- The guest's replicas of machines still run their own logic; whatever it spawns locally duplicates the
-- host's result, which arrives through replication.
local function hideLocalSpawns(world)
    local sub = util.findInWorld("InteractiveObjectSubsystem", world)
    if not sub then return end
    local count = 0
    sub.ObjectsList:ForEach(function(_, element)
        local obj = element:get()
        if obj:IsValid() and not obj.bHidden and not objects.guestIdOf(obj) and not EXCLUDED_CLASSES[util.className(obj)]
            and not isLevelName(obj:GetFName():ToString()) then
            setLevelObjectHidden(obj, true)
            count = count + 1
        end
    end)
    if count > 0 then util.log("hid " .. count .. " objects spawned only on this guest") end
end

-- Collision does not replicate: what the host hides (objects in its pool, stacks inside machines) has no
-- collision there but would stay solid, invisibly, here.
local function unparkShown()
    for address, path in pairs(guest.parked) do
        local obj = util.resolve(path, address)
        if not obj then
            guest.parked[address] = nil
        elseif not obj.bHidden then
            obj:SetActorEnableCollision(true)
            guest.parked[address] = nil
        end
    end
end

local function parkHidden(obj, ref)
    if not guest.parked[ref.address] and obj:GetActorEnableCollision() then
        obj:SetActorEnableCollision(false)
        guest.parked[ref.address] = ref.path
    end
end

-- Attachment replicates as a state, and a replica can come off locally after it arrived: the guest's own drop of
-- something the host has meanwhile put into a box as its visible content. Such a replica is attached again from the
-- replicated state, and its look applied again (collision is skipped while it hangs on a character).
local function syncAttachment(obj, id)
    local wanted = obj.AttachmentReplication.AttachParent
    local actual = obj:GetAttachParentActor()
    if wanted:IsValid() and (not actual:IsValid() or actual:GetAddress() ~= wanted:GetAddress()) then
        pcall(function() obj:OnRep_AttachmentReplication() end)
        local signature = guest.visuals[id]
        if signature then applyVisual(obj, signature, {}) end
    end
end

-- The machines' own cycles on the guest (coop_machines) set collision on the replicas inside them apart from the host
-- (a dryer turns it off for what it dries); the received look puts it back. What hangs on a character is skipped.
local function syncCollision(obj, id)
    local wanted = guest.visuals[id] and tonumber(guest.visuals[id]:match("^[^|]*|[^|]*|[^|]*|(%d)|"))
    if not wanted then return end
    playerCharacterClass = playerCharacterClass or StaticFindObject("/Script/CashCleanerSim.PlayerCharacter")
    local parent, comp = obj:GetAttachParentActor(), obj:K2_GetRootComponent()
    if not (parent:IsValid() and parent:IsA(playerCharacterClass)) and comp:IsValid()
        and comp:GetCollisionEnabled() ~= wanted then
        comp:SetCollisionEnabled(wanted)
    end
end

-- The guest's own game can undo the host's look of a replica, and that look comes again only when it changes there: a
-- washer's or a dryer's own cycle here wets, cleans or dries what it holds when it ends, after the host's look of those
-- bills arrived (28.10: wet and dirty bills not always as the host's). The look is put back when the replica's materials
-- or custom data differ from it, a few times per look (one that will not take stays as it is); in the hands too, where
-- applyVisual leaves the collision to the game. A pile is compared by the bills its particles show (see pileDiffers).
local function lookDiffers(comp, signature)
    local materialList, floatList = signature:match("^[^|]*|([^|]*)|([^|]*)|")
    if not materialList then return false end
    local slot = 0
    for entry in (materialList .. ";"):gmatch("([^;]*);") do
        if entry ~= "" then
            local ok, text = pcall(materialText, comp:GetMaterial(slot))
            if not ok or text ~= entry then return true end
        end
        slot = slot + 1
    end
    local data = comp.CustomPrimitiveDataInternal.Data -- what SetCustomPrimitiveDataFloat writes; the other is defaults
    local index = 1
    for value in (floatList .. ","):gmatch("([^,]*),") do
        if value ~= "" then
            local current = data[index]
            if type(current) == "userdata" then current = current:get() end
            if type(current) ~= "number" or string.format("%.9g", current) ~= value then return true end
        end
        index = index + 1
    end
    return false
end

-- A pile's particles get their bills set again by its own update (the replica's has none to set), and the guest's own
-- washer or dryer cycle changes the modifiers it was given: compared by both.
local function pileDiffers(obj, signature)
    local _, bills, _, mods = signature:match("^pile|([^|]*)|?([^|]*)|?([^|]*)|?(.*)$")
    if not bills then return false end
    if bills ~= "" then
        local ok, current = pcall(function() return util.denominations(obj.Niagara) end)
        if ok and current ~= bills then return true end
    end
    local ok, differs = pcall(function()
        local modifier = obj.ModifierObject
        return modifier ~= nil and modifier:IsValid() and replicaModifiers(modifier) ~= mods
    end)
    return ok and differs == true
end

local function restoreLook(obj, id)
    local signature = guest.visuals[id]
    if not signature or (guest.restores[id] or 0) >= RESTORES_PER_LOOK then return false end
    if signature:sub(1, 5) == "pile|" then
        if not pileDiffers(obj, signature) then return false end
    else
        staticMeshComponentClass = staticMeshComponentClass or StaticFindObject("/Script/Engine.StaticMeshComponent")
        local comp = obj:K2_GetRootComponent()
        if not comp:IsValid() or not comp:IsA(staticMeshComponentClass) or not lookDiffers(comp, signature) then return false end
    end
    applyVisual(obj, signature, {})
    guest.restores[id] = (guest.restores[id] or 0) + 1
    return true
end

-- A replica that simulates (its physics came on with a change of the host's) is pulled toward the host's body by
-- Unreal's physics replication, which lets it fall asleep wherever it settles: bills of a heap kicked apart came to
-- rest 10-17 units from the host's. Asleep here while the host's body sleeps too, it is put where the host's is and
-- kept asleep.
local function settle(obj)
    local movement = obj.ReplicatedMovement
    if not movement.bRepPhysics or not movement.bSimulatedPhysicSleep then return false end
    local comp = obj:K2_GetRootComponent()
    if not comp:IsSimulatingPhysics(NONE) or comp:IsAnyRigidBodyAwake() then return false end
    local l, here = movement.Location, obj:K2_GetActorLocation()
    if (l.X - here.X) ^ 2 + (l.Y - here.Y) ^ 2 + (l.Z - here.Z) ^ 2 <= SETTLE_DISTANCE ^ 2 then return false end
    local r = movement.Rotation
    obj:K2_SetActorLocationAndRotation({ X = l.X, Y = l.Y, Z = l.Z }, { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll },
        false, {}, true)
    comp:PutRigidBodyToSleep(NONE)
    return true
end

-- A slice of the replicas per tick, a round over all of them about every two seconds, instead of looking every one of
-- them up by its path four times a second (some 1700 lookups a second, from the moment of joining).
local function syncReplicas()
    unparkShown()
    local settled = 0
    for _ = 1, SYNC_PER_TICK do
        guest.cursor = guest.cursor % math.max(guest.maxId, 1) + 1
        local id = guest.cursor
        local ref = guest.refs[id]
        -- An object back from the host's pool comes under a new id and the same replica is bound again; the old id
        -- with its old look would undo the new one.
        if ref and guest.idByAddress[ref.address] ~= id then
            guest.refs[id], guest.visuals[id], ref = nil, nil, nil
        end
        local obj = ref and boundObject(id)
        if obj and obj.bHidden then
            parkHidden(obj, ref)
        elseif obj then
            syncAttachment(obj, id)
            syncCollision(obj, id)
            local okLook, restored = pcall(restoreLook, obj, id)
            if okLook and restored then
                guest.restored = guest.restored + 1
            elseif not okLook and not guest.restoreFailed then
                guest.restoreFailed = true
                util.log("putting back a look failed: " .. tostring(restored))
            end
            if settle(obj) then settled = settled + 1 end
        end
    end
    if settled > 0 then util.log("put " .. settled .. " sleeping replicas where the host's bodies sleep") end
    if guest.restored > 0 and os.clock() >= guest.restoredLogAt then
        util.log("put back the host's look of " .. guest.restored .. " replicas")
        guest.restored, guest.restoredLogAt = 0, os.clock() + RESTORED_LOG_INTERVAL
    end
end

net.on("H", function(_, name)
    local obj = findLevelObject(name)
    if obj then
        setLevelObjectHidden(obj, true)
        guest.hidden[name] = util.pathOf(obj)
    end
end)

net.on("S", function(_, name)
    local obj = util.resolve(guest.hidden[name])
    if obj then setLevelObjectHidden(obj, false) end
    guest.hidden[name] = nil
end)

function objects.guestTick(pc, now, world)
    if #guest.acks > 0 then
        net.toHost(pc, "A", table.concat(guest.acks, ","))
        guest.acks = {}
    end
    syncReplicas()
    if guest.keepComplete and now >= guest.nextHideCheck then
        guest.nextHideCheck = now + HIDE_CHECK_INTERVAL
        hideStaleLevelObjects()
        hideLocalSpawns(world)
    end
end

-- An object the host picks up is attached to the host's character, and the guest's engine attaches the replica
-- when the attachment arrives. A replica that lay on the floor is still simulating at that moment and refuses;
-- physics would only go off with the movement update right after, and the attachment is not sent again.
function objects.registerHooks()
    local interactiveObject = StaticFindObject("/Script/CashCleanerSim.InteractiveObject")
    RegisterHook("/Script/Engine.Actor:OnRep_AttachmentReplication", function(ctx)
        local actor = ctx:get()
        if actor:IsA(interactiveObject) and actor.AttachmentReplication.AttachParent:IsValid() then
            pcall(function() actor:SetSimulatePhysics(false) end)
        end
    end)
    -- Unreal's physics replication does not move a kinematic body: pushes, kicks and falls on the host would never
    -- show. A replica takes the host's position from each movement update instead, and never simulates: Unreal turns
    -- physics on for it when the host's body starts simulating, and the guest's own drop turns it on too, and then the
    -- replica ran its own physics against the corrections (a roll of tape rolled off and flew about the room, "back
    -- to its place"; a carried counting machine shook), and the game unfreezes whatever a simulating body touches (a
    -- delivery bag flew 3000 units).
    RegisterHook("/Script/Engine.Actor:OnRep_ReplicatedMovement", function() end, function(ctx)
        local actor = ctx:get()
        if not actor:IsA(interactiveObject) then return end
        local movement = actor.ReplicatedMovement
        if not movement.bRepPhysics or actor:GetAttachParentActor():IsValid() then return end
        if actor:K2_GetRootComponent():IsSimulatingPhysics(NONE) then
            pcall(function() actor:SetSimulatePhysics(false) end)
        end
        local l, r = movement.Location, movement.Rotation
        actor:K2_SetActorLocationAndRotation({ X = l.X, Y = l.Y, Z = l.Z },
            { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll }, false, {}, true)
    end)
end

function objects.guestObject(id)
    return boundObject(id)
end

function objects.applyVisual(obj, signature)
    applyVisual(obj, signature, {})
end

-- The look last received for a replica, again: collision is skipped while a replica hangs on a character.
function objects.reapplyVisual(obj)
    local id = objects.guestIdOf(obj)
    local signature = id and guest.visuals[id]
    if signature then applyVisual(obj, signature, {}) end
end

function objects.guestIdOf(obj)
    local address = obj:GetAddress()
    local id = guest.idByAddress[address]
    local ref = id and guest.refs[id]
    if ref and ref.address == address and ref.path == util.pathOf(obj) then return id end
    return nil
end

function objects.guestStats()
    local bound, pending = 0, 0
    for _ in pairs(guest.refs) do bound = bound + 1 end
    for _ in pairs(guest.pendingVisual) do pending = pending + 1 end
    return string.format("bound=%d pendingVisual=%d", bound, pending)
end

function objects.reset()
    host.tracked, host.byId, host.list, host.cursor, host.guests, host.retiring = {}, {}, {}, 1, {}, {}
    host.pending = {}
    guest.refs, guest.idByAddress, guest.pendingVisual, guest.acks, guest.keepNames, guest.hidden = {}, {}, {}, {}, {}, {}
    guest.visuals, guest.restores, guest.restored, guest.restoredLogAt = {}, {}, 0, 0
    guest.parked = {}
    guest.keepComplete, guest.nextHideCheck, guest.cursor, guest.maxId = false, 0, 0, 0
end

return objects
