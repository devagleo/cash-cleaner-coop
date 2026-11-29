-- Forwards the guest's presses on object buttons and switches (pinpoint interactions) and its E near things with an
-- interaction area (opening a bag or a machine's door) to the host, where the guest's host-side character performs
-- them on the real objects, and the use of a held object on another (context manipulation: a tape roll on a
-- counting machine), which the held object's own handler performs there. The guest's own replicas still react
-- locally, except machines whose state the host sends (coop_machines); the host's results reach the guest through
-- replication.
local util = require("coop_util")
local net = require("coop_net")
local objects = require("coop_objects")
local machines = require("coop_machines")
local hands = require("coop_hands")

local actions = {}

local function componentNamed(actor, name)
    local ok, comp = pcall(function() return actor[name] end)
    if ok and comp and type(comp) == "userdata" and comp:IsValid() then return comp end
    for _, candidate in ipairs(util.findAll("PrimitiveComponent")) do
        if candidate:GetFName():ToString() == name and candidate:GetOwner():GetAddress() == actor:GetAddress() then
            return candidate
        end
    end
    return nil
end

local function interactionOf(pawn)
    for _, comp in ipairs(util.findAll("InteractionCharacterComponent")) do
        if comp:GetOwner():GetAddress() == pawn:GetAddress() then return comp end
    end
    return nil
end

-- Guest -----------------------------------------------------------------------------------------

local guestMode = false -- set by the session while this game is a guest

function actions.setGuest(isGuest)
    guestMode = isGuest
end

-- The guest's own character, the one whose component the hook is called on; nil for anyone else. Taken from the call,
-- not kept: a character kept from an earlier tick can be gone.
local function localOwner(component)
    if not guestMode then return nil end
    local pawn = component:GetOwner()
    return pawn:IsValid() and pawn:IsLocallyControlled() and pawn or nil
end

local function onPinpointInteract(ctx, object, component)
    local self = ctx:get()
    local pawn = localOwner(self)
    if not pawn then return end
    local obj, comp = object:get(), component:get()
    if not obj:IsValid() or not comp:IsValid() then return end
    local id = objects.guestIdOf(obj)
    if not id then return end
    if comp:GetFName():ToString():find("Handle") and hands.togglePull(pawn, obj) then return end -- a cart's handle
    local pc = pawn.Controller
    if pc and pc:IsValid() then net.toHost(pc, "PRESS", id .. " " .. comp:GetFName():ToString()) end
    -- A machine's replica follows the host's state; pressed here too, it would run ahead of the host or start what
    -- the host refuses. A component no interaction is registered for makes the game's own call do nothing.
    local inert = machines.inertComponent(obj)
    if inert and inert:IsValid() then component:set(inert) end
end

-- The game's own press (the left mouse button on a button) goes through AutoPinpointInteract, which reaches the object
-- without calling PinpointInteract: in play, no press of the guest's ever reached the host (the small counting machine's
-- START did nothing). The press is sent from here, for the replica and the component the pinpoint trace is on. A machine's
-- replica has that interaction taken away for the call and given back after it, so that it does not start on its own
-- what the host may refuse.
local PINPOINT_TRACE = "Trace.Specific.PinpointInteraction"
local suspended = nil -- the interaction taken away during the call: { pinpoint, id, comp }

local function aimedPinpoint(pc)
    local actor, comp = nil, nil
    pc.TraceComponent.AutoTraceHits:ForEach(function(key, value)
        if actor or key:get().TagName:ToString() ~= PINPOINT_TRACE then return end
        value:get().Hits:ForEach(function(_, element)
            local c = element:get().Component:Get()
            if not actor and c:IsValid() then actor, comp = c:GetOwner(), c end
        end)
    end)
    return actor, comp
end

local function onAutoPinpointInteract(ctx)
    local pawn = localOwner(ctx:get())
    if not pawn then return end
    local pc = pawn.Controller
    local actor, comp = aimedPinpoint(pc)
    local id = actor and objects.guestIdOf(actor)
    if not id then return end
    -- A cart's handle is taken by the guest's own attachment, not pressed on the host (see hands.togglePull).
    if comp:GetFName():ToString():find("Handle") and hands.togglePull(pawn, actor) then return end
    net.toHost(pc, "PRESS", id .. " " .. comp:GetFName():ToString())
    if not machines.inertComponent(actor) then return end
    local pinpoint = actor.PinpointInteractionComponent
    if not pinpoint:IsValid() then return end
    local found = nil
    pinpoint.Interactions:ForEach(function(key, value)
        if found then return end
        value:get().InteractionComponents:ForEach(function(_, element)
            if element:get():GetAddress() == comp:GetAddress() then found = key:get() end
        end)
    end)
    if found then
        pinpoint:UnregisterInteraction(found, { comp })
        suspended = { pinpoint = pinpoint, id = found, comp = comp }
    end
end

local function afterAutoPinpointInteract()
    if not suspended then return end
    pcall(function() suspended.pinpoint:RegisterInteraction(suspended.id, { suspended.comp }, false) end)
    suspended = nil
end

local AIM_TRACES = { ["Trace.Specific.PinpointInteraction"] = true, ["Trace.Specific.Pickup"] = true }

-- The first replica the view meets.
local function aimedReplica(pc)
    local found = nil
    pc.TraceComponent.AutoTraceHits:ForEach(function(key, value)
        if found or not AIM_TRACES[key:get().TagName:ToString()] then return end
        value:get().Hits:ForEach(function(_, element)
            local component = element:get().Component:Get()
            local actor = component:IsValid() and component:GetOwner()
            if not found and actor and objects.guestIdOf(actor) then found = actor end
        end)
    end)
    return found
end

-- E with something in hand that can be used on things (ContextManipulate).
local function onContextManipulate(ctx)
    local pawn = localOwner(ctx:get())
    if not pawn then return end
    local held = nil
    pawn.PickupComponent.PickedUpObjects:ForEach(function(key)
        local obj = key:get()
        if not held and obj:IsValid() and obj.ContextManipulationComponent:IsValid() and objects.guestIdOf(obj) then held = obj end
    end)
    local pc = pawn.Controller
    local target = held and pc and pc:IsValid() and aimedReplica(pc)
    if target then net.toHost(pc, "MANIP", objects.guestIdOf(held) .. " " .. objects.guestIdOf(target)) end
end

-- What the hands hold, if it is one container replica with an interaction area: the game opens what is in the local
-- player's hands through its own area, the focus forced to it, and a replica's area never takes that focus here (P56: a
-- box in the guest's hands would not open or close). Containers only: a speaker or a manual in hand keeps E as it was.
local areaClass = nil -- a native class: it lives as long as the engine

local function heldArea(pawn)
    local held, count = nil, 0
    pawn.PickupComponent.PickedUpObjects:ForEach(function(key) count = count + 1; held = key:get() end)
    if count ~= 1 or not held:IsValid() or not objects.guestIdOf(held) or not held.ContainerComponent:IsValid() then
        return nil
    end
    areaClass = areaClass or StaticFindObject("/Script/CashCleanerSim.AreaInteractionObjectComponent")
    for _, element in ipairs(held:K2_GetComponentsByClass(areaClass) or {}) do
        local ok, area = pcall(function() return element:get() end)
        if not ok then area = element end
        if area:IsValid() then return area end
    end
    return nil
end

-- E near something with an interaction area: opening and closing a bag, a box, a machine's door. The game picks the
-- area in focus by the view, and only for the local player, so the guest names it.
local function onAutoAreaInteract(ctx)
    local self = ctx:get()
    local pawn = localOwner(self)
    if not pawn then return end
    local area = heldArea(pawn) or self.FocusedAreaInteraction
    local id = area:IsValid() and objects.guestIdOf(area:GetOwner())
    local pc = pawn.Controller
    if id and pc and pc:IsValid() then net.toHost(pc, "AREA", id .. " " .. area:GetFName():ToString()) end
end

function actions.registerHooks()
    RegisterHook("/Script/CashCleanerSim.InteractionCharacterComponent:PinpointInteract", onPinpointInteract)
    RegisterHook("/Script/CashCleanerSim.InteractionCharacterComponent:AutoPinpointInteract", onAutoPinpointInteract,
        afterAutoPinpointInteract)
    RegisterHook("/Script/CashCleanerSim.InteractionCharacterComponent:ContextManipulate", onContextManipulate)
    RegisterHook("/Script/CashCleanerSim.InteractionCharacterComponent:AutoAreaInteract", onAutoAreaInteract)
end

-- Host ------------------------------------------------------------------------------------------

net.on("PRESS", function(sender, payload)
    local id, componentName = payload:match("^(%d+) (%S+)$")
    local obj = id and objects.hostObject(tonumber(id))
    if not obj or not sender.Pawn:IsValid() then return end
    local comp = componentNamed(obj, componentName)
    local interaction = interactionOf(sender.Pawn)
    if comp and interaction then
        interaction:PinpointInteract(obj, comp)
        util.log("guest pressed " .. componentName .. " on " .. obj:GetFName():ToString())
    end
end)

-- The guest's game already checked distance and angle.
net.on("AREA", function(sender, payload)
    local id, name = payload:match("^(%d+) (%S+)$")
    local obj = id and objects.hostObject(tonumber(id))
    if not obj then return end
    local inHands = hands.inHandsOf(tonumber(id), sender)
    for _, area in ipairs(util.findAll("AreaInteractionObjectComponent")) do
        if area:GetOwner():GetAddress() == obj:GetAddress() and area:GetFName():ToString() == name then
            local can = area:CanInteract(true)
            -- What the guest holds: forced, as the game does for what is in hands (here it is held by no character).
            if inHands then area:ForceInteract() elseif can then area:Interact(true) end
            local container = obj.ContainerComponent
            util.log(string.format("guest used %s%s (could: %s), closed: %s", util.className(obj),
                inHands and " in its hands" or "", tostring(can), container:IsValid() and tostring(container.bClosed) or "-"))
            return
        end
    end
end)

-- The held object must be in the guest's hands (marked as held here, see coop_hands). What the two combine into goes to
-- the guest's hands (see hands.manipulateFor); otherwise its handler, which needs no character.
net.on("MANIP", function(sender, payload)
    local heldId, targetId = payload:match("^(%d+) (%d+)$")
    local held = heldId and objects.hostObject(tonumber(heldId))
    local target = targetId and objects.hostObject(tonumber(targetId))
    if not held or not target or not held.PickupComponent:IsPickedUp() or hands.heldByAnother(tonumber(heldId), sender) then
        return
    end
    if hands.manipulateFor(sender, tonumber(heldId), tonumber(targetId)) then return end
    local manipulation = held.ContextManipulationComponent
    if manipulation:IsValid() and manipulation:CanManipulate(target) then
        manipulation:Manipulate(target)
        util.log("guest used " .. held:GetFName():ToString() .. " on " .. target:GetFName():ToString())
    end
end)

return actions
