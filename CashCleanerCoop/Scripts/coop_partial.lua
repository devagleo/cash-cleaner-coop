-- Taking part of an object: grabbing (F) from an open container, a washer, a cart or a pile, and picking up part of
-- a pile. Whether an object gives part of itself depends on what is inside it, and the guest's replicas hold nothing
-- (contents live in the host's bank), so the host asks the game about each such object and tells the guest which
-- ones do. The take itself runs on the host (see coop_hands).
local util = require("coop_util")
local net = require("coop_net")
local objects = require("coop_objects")

local partial = {}

local NEVER = 0 -- EInteractiveObjectPartialPickupRule::Never
local PICKUP_TRACE = "Trace.Specific.Pickup"

-- Counting machines hand out what is in their trays through a pickup sensor: a click on a tray's stack makes the sensor
-- take the bills out and put a stack into the player's hands. The replica's sensor was never set up (no trays), and its
-- trays hold nothing anyway.
local TRAY_SENSORS = {
    BP_MoneyCounter_C = "PickupSensor",
    BP_MoneyCounterTier2_C = "BP_PickupSensor_MoneyCounterTier2",
    BP_MoneyCounterTier2_Euro_C = "BP_PickupSensor_MoneyCounterTier2",
    BP_MoneyCounterTier2_Pounds_C = "BP_PickupSensor_MoneyCounterTier2",
    BP_MoneyCounterTier2_Yen_C = "BP_PickupSensor_MoneyCounterTier2",
    BP_MoneyCounterTier3_C = "BP_PickupSensor_MoneyCounterTier3",
}

-- Host ------------------------------------------------------------------------------------------

local sent = {} -- guest controller address -> the list it got last

function partial.traySensor(counter)
    local name = TRAY_SENSORS[util.className(counter)]
    return name and counter[name] or nil
end

-- The machine's trays (their stacks' meshes): one incoming, one or three outgoing.
local function trays(sensor)
    local list = { sensor["Incoming Stack"] }
    local outgoing = sensor["Outgoing Stack"]
    local isArray = pcall(function() return outgoing:GetArrayNum() end)
    if isArray then
        outgoing:ForEach(function(_, element) list[#list + 1] = element:get() end)
    else
        list[#list + 1] = outgoing
    end
    return list
end

-- "id=flags" for each object that gives part of itself now: g by grabbing, p by picking up, s from a counting machine's
-- tray through its sensor.
local function currentList(world)
    local sub = util.findInWorld("InteractiveObjectSubsystem", world)
    if not sub then return "" end
    local entries = {}
    sub.ObjectsList:ForEach(function(_, element)
        local obj = element:get()
        if not obj:IsValid() then return end
        local sensor = TRAY_SENSORS[util.className(obj)] and partial.traySensor(obj)
        if sensor and sensor:IsValid() then
            for _, mesh in ipairs(trays(sensor)) do
                local tray = mesh:IsValid() and mesh:GetOwner()
                local id = tray and not tray.bHidden and objects.hostIdOf(tray)
                if id and sensor:CanPickup({ mesh }) then entries[#entries + 1] = id .. "=s" end
            end
        end
        local pickup = obj.PickupComponent
        if not pickup:IsValid() or pickup.PartialPickupRule == NEVER then return end
        local id = objects.hostIdOf(obj)
        if not id then return end
        local flags = (pickup:IsPartialPickupPossible(true) and "g" or "")
            .. (pickup:IsPartialPickupPossible(false) and "p" or "")
        if flags ~= "" then entries[#entries + 1] = id .. "=" .. flags end
    end)
    table.sort(entries)
    return table.concat(entries, ",")
end

function partial.hostTick(world, guestControllers)
    local list = currentList(world)
    local present = {}
    for _, pc in ipairs(guestControllers) do
        local key = pc:GetAddress()
        present[key] = true
        if sent[key] ~= list then
            net.toGuest(pc, "PP", list)
            sent[key] = list
        end
    end
    for key in pairs(sent) do
        if not present[key] then sent[key] = nil end
    end
end

-- Guest -----------------------------------------------------------------------------------------

local flags = {} -- id -> "g", "p" or "gp"

net.on("PP", function(_, payload)
    flags = {}
    for id, value in payload:gmatch("(%d+)=(%a+)") do flags[tonumber(id)] = value end
end)

local function aimedActor(pc)
    local actor = nil
    pc.TraceComponent.AutoTraceHits:ForEach(function(key, value)
        if actor or key:get().TagName:ToString() ~= PICKUP_TRACE then return end
        value:get().Hits:ForEach(function(_, hit)
            local component = hit:get().Component:Get()
            if not actor and component:IsValid() then actor = component:GetOwner() end
        end)
    end)
    return actor
end

-- The replica under the crosshair, or nil.
function partial.aimed(pc)
    return aimedActor(pc)
end

-- The id of the replica under the crosshair, or of the one it lies in (a pack in a stash, a box on a cart), if that
-- gives part of itself by grabbing (grab) or by picking up.
function partial.target(pc, grab)
    local wanted = grab and "g" or "p"
    local actor = aimedActor(pc)
    for _ = 1, 2 do
        if not actor or not actor:IsValid() then return nil end
        local id = objects.guestIdOf(actor)
        if id and flags[id] and flags[id]:find(wanted, 1, true) then return id end
        actor = actor:GetAttachParentActor()
    end
    return nil
end

-- The id of the counting machine's tray under the crosshair, if there is something to take from it.
function partial.trayTarget(pc)
    local actor = aimedActor(pc)
    local id = actor and actor:IsValid() and objects.guestIdOf(actor)
    return id and flags[id] and flags[id]:find("s", 1, true) and id or nil
end

-- What the host flagged an id with (see the P54 probe in coop_hands).
function partial.flagsOf(id)
    return flags[id]
end

function partial.reset()
    sent, flags = {}, {}
end

return partial
