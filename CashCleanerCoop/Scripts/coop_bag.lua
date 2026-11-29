-- The guest's bag lives on the host: the guest's host-side character keeps the real objects (states in the
-- host's bank), and the guest's own inventory only mirrors its slots (GUID + class) so that the game's bag
-- UI can show them; the shown stand-ins are painted with the real look. Storing and taking out are
-- forwarded to the host, and an object taken out is handed to the guest's hands as a replica.
local util = require("coop_util")
local net = require("coop_net")
local objects = require("coop_objects")
local hands = require("coop_hands")

local bag = {}

local INVENTORY_STATE = "BP_CharacterState_Inventory_C"

local function guidText(g)
    return string.format("%08X%08X%08X%08X", g.A & 0xFFFFFFFF, g.B & 0xFFFFFFFF, g.C & 0xFFFFFFFF, g.D & 0xFFFFFFFF)
end

local function guidStruct(text)
    local function part(i)
        local v = tonumber(text:sub(i, i + 7), 16)
        if v >= 0x80000000 then v = v - 0x100000000 end
        return v
    end
    return { A = part(1), B = part(9), C = part(17), D = part(25) }
end

local function assetPath(obj)
    return obj:GetFullName():match("^%S+ (.+)$")
end

local function setText(owner, propertyName, text)
    local property = owner:Reflection():GetProperty(propertyName)
    property:ImportText(text, property:ContainerPtrToValuePtr(owner), 0, owner)
end

-- Host ------------------------------------------------------------------------------------------

local host = { info = {}, sent = {}, pendingGive = {}, pendingTakes = {} }

local function classOfStored(world, guid)
    local bank = util.findInWorld("InteractiveObjectBank", world)
    local found = nil
    if bank then
        bank.StoredStates:ForEach(function(key, value)
            if not found and guidText(key:get()) == guid then
                local cls = value:get().LoadedObjectClass
                if cls and cls:IsValid() then found = assetPath(cls) end
            end
        end)
    end
    return found
end

local function findByGuid(world, guid)
    local sub = util.findInWorld("InteractiveObjectSubsystem", world)
    local found = nil
    if sub then
        sub.ObjectsList:ForEach(function(_, element)
            local obj = element:get()
            if not found and obj:IsValid() and guidText(obj.UniqueID) == guid then found = obj end
        end)
    end
    return found
end

-- Only what no one else holds: another guest's object, taken along by this guest's game a moment before the host refused
-- it (see coop_hands), stays with its holder.
net.on("PUSH", function(sender, payload)
    local id = tonumber(payload)
    local obj = id and objects.hostObject(id)
    local pawn = sender.Pawn
    if not obj or not pawn or not pawn:IsValid() or hands.heldByAnother(id, sender) then return end
    host.info[guidText(obj.UniqueID)] = { class = assetPath(obj:GetClass()), visual = objects.visualOf(id) }
    hands.forget(id)
    obj:SetReplicateMovement(true)
    pawn.InventoryComponent:Push(obj, true, false)
end)

-- One take per guest and tick: two guests taking out in the same tick both get theirs.
net.on("BAGTAKE", function(sender, payload)
    local guid = payload:match("^(%x+)$")
    if not guid then return end
    host.pendingTakes[sender:GetAddress()] = { guid = guid, guest = sender:GetAddress() }
end)

local function handOut(take, world, guestController)
    local pawn = guestController.Pawn
    if not pawn or not pawn:IsValid() then return end
    pawn.InventoryComponent:Pop(guidStruct(take.guid), true)
    local obj = findByGuid(world, take.guid)
    if not obj then
        util.log("bag: popped " .. take.guid .. " but it is not in the world")
        return
    end
    -- Hold it in front of the guest until the guest's hands take the replica.
    local view = pawn.PlayerView
    local location, forward = view:K2_GetComponentLocation(), view:GetForwardVector()
    obj:K2_SetActorLocation({ X = location.X + forward.X * 60, Y = location.Y + forward.Y * 60,
        Z = location.Z + forward.Z * 60 }, false, {}, true)
    pcall(function() obj:SetSimulatePhysics(false) end)
    -- Tracked now: the scan replicates new objects only after a while (see coop_objects).
    objects.hostTrack(obj)
    host.pendingGive[#host.pendingGive + 1] = { path = util.pathOf(obj), address = obj:GetAddress(), guest = take.guest }
end

-- Runs after objects.hostTick, so objects popped earlier already have ids. Pending takes and gives keep
-- addresses and paths, not objects (see util.resolve).
function bag.hostTick(world, guestControllers)
    util.forgetGone(host.sent, guestControllers)
    local controllers = {}
    for _, pc in ipairs(guestControllers) do controllers[pc:GetAddress()] = pc end
    local takes = host.pendingTakes
    host.pendingTakes = {}
    for key, take in pairs(takes) do
        if controllers[key] then handOut(take, world, controllers[key]) end
    end

    local waiting = {}
    for _, give in ipairs(host.pendingGive) do
        local obj, pc = util.resolve(give.path, give.address), controllers[give.guest]
        local id = obj and objects.hostIdOf(obj)
        if id and pc then
            net.toGuest(pc, "GIVE", tostring(id))
        elseif obj and pc then
            waiting[#waiting + 1] = give
        end
    end
    host.pendingGive = waiting

    for _, pc in ipairs(guestControllers) do
        local pawn = pc.Pawn
        if pawn and pawn:IsValid() then
            local slots = {}
            local inventory = pawn.InventoryComponent
            for i = 1, #inventory.Slots do slots[#slots + 1] = guidText(inventory.Slots[i]) end
            local key = table.concat(slots, ",")
            if host.sent[pc:GetAddress()] ~= key then
                host.sent[pc:GetAddress()] = key
                local lines = {}
                for _, guid in ipairs(slots) do
                    local info = host.info[guid]
                    if not info then
                        info = { class = classOfStored(world, guid) or "", visual = "" }
                        host.info[guid] = info
                    end
                    lines[#lines + 1] = guid .. "\t" .. info.class .. "\t" .. (info.visual or "")
                end
                net.toGuest(pc, "INV", table.concat(lines, "\n"))
            end
        end
    end
end

-- Guest -----------------------------------------------------------------------------------------

local guest = { order = {}, mirror = {}, dirty = false, painted = {}, giveId = nil, giveAt = 0, active = false,
    pushed = {} }
local SHOW_WAIT = 1.0 -- seconds a given replica may wait for replication to show it
local INVENTORY_PUSH = 1 -- EInteractiveObjectDropReason::InventoryPush

net.on("INV", function(_, payload)
    local order, mirror = {}, {}
    for line in payload:gmatch("[^\n]+") do
        local guid, class, visual = line:match("^(%x+)\t([^\t]*)\t(.*)$")
        if guid and class ~= "" then
            order[#order + 1] = guid
            mirror[guid] = { class = class, visual = visual }
        end
    end
    guest.order, guest.mirror, guest.painted, guest.dirty = order, mirror, {}, true
end)

net.on("GIVE", function(_, payload)
    guest.giveId, guest.giveAt = tonumber(payload), os.clock()
end)

-- The guest's own character, the one whose inventory the hook is called on; nil for anyone else. Taken from the call,
-- not kept: a character kept from an earlier tick can be gone.
local function localOwner(component)
    if not guest.active then return nil end
    local pawn = component:GetOwner()
    return pawn:IsValid() and pawn:IsLocallyControlled() and pawn or nil
end

local function heldReplicas(pawn)
    local ids = {}
    pawn.PickupComponent.PickedUpObjects:ForEach(function(key)
        local obj = key:get()
        local id = obj:IsValid() and objects.guestIdOf(obj)
        if id then ids[#ids + 1] = id end
    end)
    return ids
end

-- Kept out of this game's pool, a stored replica also stays in the hands, hidden: the hands looked full and took
-- nothing else (a pack could not be picked up until the invisible bill was thrown away). Let go of here as a drop into
-- the bag, with its physics kept off.
local function releaseStored(pawn)
    local pick = pawn.PickupComponent
    for _, id in ipairs(guest.pushed) do
        local replica = objects.guestObject(id)
        local inHands = false
        if replica then
            pick.PickedUpObjects:ForEach(function(key)
                if key:get():GetAddress() == replica:GetAddress() then inHands = true end
            end)
        end
        if inHands then
            pick:Drop(replica, false, true, INVENTORY_PUSH, false)
            pcall(function() replica:SetSimulatePhysics(false) end)
        end
    end
    guest.pushed = {}
end

local function afterPush(ctx)
    local pawn = localOwner(ctx:get())
    if pawn and #guest.pushed > 0 then releaseStored(pawn) end
end

function bag.registerHooks()
    -- The host stores the real object, and replication hides the replica. Returned to this game's own pool, the replica
    -- would be one of its free objects (sitting at the pool's spot), and given back from the bag it never got attached
    -- to the hand: it stayed there, out of sight. The game here refuses replicas anyway, so its own rule is checked
    -- first: only a single object goes into the bag, not what is grabbed with F (the host's game keeps that in hand).
    RegisterHook("/Script/CashCleanerSim.InventoryCharacterComponent:PushPickedUpObject", function(ctx, returnToPool)
        local pawn = localOwner(ctx:get())
        if not pawn or not pawn.PickupComponent:IsSingleObjectPickup(true) then return end
        local pc = pawn.Controller
        local ids = heldReplicas(pawn)
        for _, id in ipairs(ids) do net.toHost(pc, "PUSH", tostring(id)) end
        if #ids > 0 then returnToPool:set(false) end
        guest.pushed = ids
    end, afterPush)
    RegisterHook("/Script/CashCleanerSim.InventoryCharacterComponent:Push", function(ctx, object, returnToPool)
        local pawn = localOwner(ctx:get())
        if not pawn then return end
        local id = objects.guestIdOf(object:get())
        if id then
            net.toHost(pawn.Controller, "PUSH", tostring(id))
            returnToPool:set(false)
            guest.pushed = { id }
        end
    end, afterPush)
    -- The host takes it out and hands the replica over (GIVE). This game's own take-out would pull the hidden replica out
    -- of the bag here (it fell through the floor); without the slot it does nothing.
    RegisterHook("/Script/CashCleanerSim.InventoryCharacterComponent:Pickup", function(ctx, uniqueId)
        local component = ctx:get()
        local pawn = localOwner(component)
        if not pawn then return end
        local guid = guidText(uniqueId:get())
        net.toHost(pawn.Controller, "BAGTAKE", guid)
        component:Remove(guidStruct(guid), true)
    end)
end

local function applyMirror(world, pawn)
    local bank = util.findInWorld("InteractiveObjectBank", world)
    if not bank then return end
    local entries = {}
    for _, guid in ipairs(guest.order) do
        entries[#entries + 1] = string.format('(%s,(UniqueID=%s,objectClass="%s",Data=()))', guid, guid,
            guest.mirror[guid].class)
    end
    setText(bank, "StoredStates", "(" .. table.concat(entries, ",") .. ")")

    -- Slots change through Add/Remove so that the bag badge and prompts hear about it.
    local inventory = pawn.InventoryComponent
    local wanted, have = {}, {}
    for _, guid in ipairs(guest.order) do wanted[guid] = true end
    local current = {}
    for i = 1, #inventory.Slots do current[#current + 1] = guidText(inventory.Slots[i]) end
    for _, guid in ipairs(current) do
        if wanted[guid] then have[guid] = true else inventory:Remove(guidStruct(guid), false) end
    end
    for _, guid in ipairs(guest.order) do
        if not have[guid] then inventory:Add(guidStruct(guid), false) end
    end
    if #inventory.Slots ~= #guest.order then
        setText(inventory, "Slots", "(" .. table.concat(guest.order, ",") .. ")")
    end
end

local function bagOpen(pawn)
    local states = pawn.StateComponent.states
    for i = 1, #states do
        if util.className(states[i]) == INVENTORY_STATE then return true end
    end
    return false
end

-- A stand-in in its slot's mirrored look. The address remembers which slot it was painted as: a pooled stand-in comes
-- back as another one.
local function paintStandIn(obj, force)
    if not obj:IsValid() then return end
    local guid = guidText(obj.UniqueID)
    local info = guest.mirror[guid]
    if not info or info.visual == "" or (not force and guest.painted[obj:GetAddress()] == guid) then return end
    objects.applyVisual(obj, info.visual)
    guest.painted[obj:GetAddress()] = guid
end

local function paintShownItems(world)
    local sub = util.findInWorld("InteractiveObjectSubsystem", world)
    if not sub then return end
    for _, listName in ipairs({ "VisualObjectsList", "ObjectsList" }) do
        sub[listName]:ForEach(function(_, element) paintStandIn(element:get(), false) end)
    end
end

-- The bag's view while its handler has one; its stand-ins are its Objects. Fields read by name: the classes are kept.
local function shownInventory(pawn)
    local handler = pawn.InventoryHandler
    if not handler or not handler:IsValid() then return nil end
    util.keepClassLoaded(handler)
    local inventory = handler.Inventory
    if not inventory or not inventory:IsValid() then return nil end
    util.keepClassLoaded(inventory)
    return inventory
end

local function paintInventory(inventory, force)
    inventory.Objects:ForEach(function(_, element) paintStandIn(element:get(), force) end)
end

-- Painted only on the 250 ms tick once the bag's state showed, the stand-ins stood in their default looks for up to a
-- second (P53, 03.11). Hooks on blueprint functions run after the body: the stand-ins the view has just drawn are
-- painted before a frame shows them. Registered once their classes are known (and kept): for the life of the game.
local bagHooks = { open = false, draw = false }

local function onBagDrawn(inventory)
    if not guest.active or #guest.order == 0 or not inventory:IsValid() then return end
    util.keepClassLoaded(inventory) -- before its Objects are read by name (the opening's hook may come first)
    local ok, err = pcall(paintInventory, inventory, true)
    if not ok and not guest.paintFailed then
        guest.paintFailed = true
        util.log("bag: painting the shown items failed: " .. tostring(err))
    end
end

local function hookBag(pawn, inventory)
    local handler = pawn.InventoryHandler
    if not bagHooks.open and handler and handler:IsValid() then
        bagHooks.open = true
        local ok, err = pcall(RegisterHook, util.pathOf(handler:GetClass()) .. ":OpenInventory", function(ctx)
            local view = ctx:get().Inventory
            if view and view:IsValid() then onBagDrawn(view) end
        end)
        if not ok then util.log("bag: no hook on OpenInventory: " .. tostring(err)) end
    end
    if not bagHooks.draw and inventory then
        bagHooks.draw = true
        local ok, err = pcall(RegisterHook, util.pathOf(inventory:GetClass()) .. ":DrawObjects", function(ctx)
            onBagDrawn(ctx:get())
        end)
        if not ok then util.log("bag: no hook on DrawObjects: " .. tostring(err)) end
    end
end

-- The replica the host took out of the bag goes into the hands once replication shows it again.
local function takeGivenReplica(pawn)
    local replica = objects.guestObject(guest.giveId)
    if not replica then return end
    if replica.bHidden and os.clock() - guest.giveAt < SHOW_WAIT then return end
    pawn.PickupComponent:Pickup({ replica }, 0, true)
    guest.giveId = nil
end

function bag.guestTick(world, pawn)
    guest.active = true
    if guest.dirty then
        guest.dirty = false
        applyMirror(world, pawn)
    end
    if guest.giveId then takeGivenReplica(pawn) end
    if #guest.order == 0 then return end
    local ok, inventory = pcall(shownInventory, pawn)
    if ok then pcall(hookBag, pawn, inventory) end
    -- What the hooks did not see (a stand-in made after the drawing) is painted on the tick, as before.
    if ok and inventory then
        pcall(paintInventory, inventory, false)
    elseif bagOpen(pawn) then
        paintShownItems(world)
    end
end

function bag.reset()
    host.info, host.sent, host.pendingGive, host.pendingTakes = {}, {}, {}, {}
    guest.order, guest.mirror, guest.dirty, guest.painted, guest.giveId, guest.giveAt, guest.active = {}, {}, false, {}, nil, 0, false
    guest.pushed, guest.paintFailed = {}, nil
end

return bag
