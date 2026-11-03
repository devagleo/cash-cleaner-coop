-- What the guest pours or drops into a big washer from its hands: a canister's detergent into the tray, coins into the
-- coin slot. The game does both through a "source" component of the held object (BP_DetergentSourceComponent,
-- BP_CoinSourceComponent): its tick finds a receiver the player looks at (a big washer: the only class with
-- BPI_DetergentReceiver and BPI_CoinReceiver), and the receiver's change turns the object's own input on (the canister's
-- IA_Canister_Pour on LMB, "Налить"; the coin's IA_Coin_Insert), whose Pour / Insert then fill the receiver. On the guest
-- the replica's source never ticks (the replica is not initialized): no prompt, no input, and LMB dropped the canister.
-- The guest finds the receiver itself (a tray or coin slot of a big washer near the camera's ray, within reach), sets it
-- on the held object's source and calls the object's own receiver-changed handler, which turns its input on as in the
-- game. Each Pour / Insert the game then runs here (filling only the replica) goes to the host (POUR / COIN id receiver
-- pinpoint), which sets the same receiver on its object and runs the same call; the big washer's state comes back with
-- coop_machines. A canister's detergent and uses come from the host (CAN id tag uses): the replica had none and showed
-- empty.
local util = require("coop_util")
local net = require("coop_net")
local export = require("coop_export")
local objects = require("coop_objects")
local hands = require("coop_hands")

local sources = {}

local SOURCES = {
    BP_Canister_C = { component = "DetergentSource", pinpoints = "GetDetergentPinpoints", action = "Pour", message = "POUR",
        changed = "BndEvt__BP_Canister_DetergentSource_K2Node_ComponentBoundEvent_2_OnReceiverChangedEvent__DelegateSignature" },
    BP_MoneyCoin_C = { component = "CoinSource", pinpoints = "GetCoinPinpoints", action = "Insert", message = "COIN",
        changed = "BndEvt__BP_MoneyCoin_CoinSource_K2Node_ComponentBoundEvent_0_OnReceiverChangedEvent__DelegateSignature" },
}
local RECEIVER_CLASS = "BP_BigWasher_C"
local REACH = 200 -- from the camera to the tray or slot
local AIM = 25 -- how far from the camera's ray a tray or slot still counts as looked at
local SCAN_INTERVAL = 1.0

local function localController()
    for _, pc in ipairs(util.findAll("PlayerController")) do
        if pc:IsLocalPlayerController() then return pc end
    end
    return nil
end

-- Host ------------------------------------------------------------------------------------------

-- guest controller address -> id -> the canister state it was sent; id -> when a coin of a guest's went into a slot
local host = { sent = {}, nextScan = 0, spent = {} }

-- A coin put into a slot goes back to its pool: no longer the guest's, so its drop of the hidden replica does nothing.
local function forgetSpent(now)
    for id, at in pairs(host.spent) do
        local obj = objects.hostObject(id)
        if not obj or obj.bHidden then
            hands.forget(id)
            host.spent[id] = nil
        elseif now - at > 2.0 then
            host.spent[id] = nil
        end
    end
end

function sources.hostTick(guestControllers, now)
    util.forgetGone(host.sent, guestControllers)
    if next(host.spent) then forgetSpent(now) end
    if now < host.nextScan then return end
    host.nextScan = now + SCAN_INTERVAL
    local states = {}
    for _, can in ipairs(util.findAll("BP_Canister_C")) do
        local id = can:IsValid() and not can.bHidden and objects.hostIdOf(can)
        if id then
            util.keepClassLoaded(can)
            local source = can.DetergentSource
            util.keepClassLoaded(source)
            states[id] = source.Detergent.TagName:ToString() .. " " .. can.ConsumableObject.usesLeft
        end
    end
    for _, pc in ipairs(guestControllers) do
        local key = pc:GetAddress()
        local sent = host.sent[key] or {}
        host.sent[key] = sent
        local lines = {}
        for id, state in pairs(states) do
            if sent[id] ~= state then
                sent[id] = state
                lines[#lines + 1] = id .. " " .. state
            end
        end
        if #lines > 0 then net.toGuestBatched(pc, "CAN", lines, "\n") end
    end
end

-- The guest's Pour / Insert, done here by the same object into the same receiver.
local function act(kind, payload)
    local id, receiverId, part = payload:match("^(%d+) (%d+) (%S+)$")
    local obj = id and objects.hostObject(tonumber(id))
    local receiver = receiverId and objects.hostObject(tonumber(receiverId))
    if not obj or not receiver then return end
    local def = SOURCES[util.className(obj)]
    if not def or def.message ~= kind or util.className(receiver) ~= RECEIVER_CLASS then return end
    util.keepClassLoaded(obj)
    util.keepClassLoaded(receiver)
    local pinpoint = receiver[part]
    if not pinpoint or not pinpoint:IsValid() then return end
    local source = obj[def.component]
    util.keepClassLoaded(source)
    source.Receiver = receiver
    source.pinpoint = pinpoint
    obj[def.action](obj)
    if def.message == "COIN" then
        host.spent[tonumber(id)] = os.clock()
        forgetSpent(os.clock())
    end
    host.nextScan = 0 -- the canister's uses go to the guest with the next tick
end

net.on("POUR", function(_, payload) act("POUR", payload) end)
net.on("COIN", function(_, payload) act("COIN", payload) end)

-- Guest -----------------------------------------------------------------------------------------

-- the held object and the receiver last set on it ({ address, obj, def, aim }); class name -> hooked; id -> canister
-- state to apply
local guest = { held = nil, hooked = {}, nextHookLook = 0, canisters = {} }
local guestMode = false

function sources.setGuest(isGuest)
    guestMode = isGuest
end

local function heldSource(pawn)
    local found, def
    pawn.PickupComponent.PickedUpObjects:ForEach(function(key)
        local obj = key:get()
        if not found and obj:IsValid() then
            def = SOURCES[util.className(obj)]
            if def then found = obj end
        end
    end)
    return found, def
end

-- The receiver's tray or slot nearest along the camera's ray, within reach.
local function aimed(pc, def)
    local cm = pc.PlayerCameraManager
    local cam = cm:GetCameraLocation()
    local F = StaticFindObject("/Script/Engine.Default__KismetMathLibrary"):GetForwardVector(cm:GetCameraRotation())
    local best, bestReceiver, bestDepth
    for _, receiver in ipairs(util.findAll(RECEIVER_CLASS)) do
        if receiver:IsValid() and not receiver.bHidden and objects.guestIdOf(receiver) then
            util.keepClassLoaded(receiver)
            local list = {}
            receiver[def.pinpoints](receiver, list)
            for _, element in ipairs(list) do
                local comp = element:get()
                if comp:IsValid() then
                    local p = comp:K2_GetComponentLocation()
                    local dx, dy, dz = p.X - cam.X, p.Y - cam.Y, p.Z - cam.Z
                    local depth = dx * F.X + dy * F.Y + dz * F.Z
                    local off = dx * dx + dy * dy + dz * dz - depth * depth
                    if depth > 0 and depth <= REACH and off <= AIM * AIM and (not bestDepth or depth < bestDepth) then
                        best, bestReceiver, bestDepth = comp, receiver, depth
                    end
                end
            end
        end
    end
    return bestReceiver, best
end

-- Pour / Insert run by the game here go to the host (the hook runs after the blueprint).
local function hookAction(className, def, sample)
    guest.hooked[className] = true
    local ok, err = pcall(RegisterHook, util.pathOf(sample:GetClass()) .. ":" .. def.action, function(ctx)
        if not guestMode then return end
        local obj = ctx:get()
        local id = obj:IsValid() and objects.guestIdOf(obj)
        if not id then return end
        local source = obj[def.component]
        local receiver, pinpoint = source.Receiver, source.pinpoint
        local receiverId = receiver and receiver:IsValid() and objects.guestIdOf(receiver)
        local pc = receiverId and pinpoint and pinpoint:IsValid() and localController()
        if pc then net.toHost(pc, def.message, id .. " " .. receiverId .. " " .. pinpoint:GetFName():ToString()) end
    end)
    if not ok then util.log(className .. " " .. def.action .. " not hooked: " .. tostring(err)) end
end

net.on("CAN", function(_, payload)
    for line in payload:gmatch("[^\n]+") do
        local id, tag, uses = line:match("^(%d+) (%S+) (%d+)$")
        if id then guest.canisters[tonumber(id)] = { tag = tag, uses = tonumber(uses) } end
    end
end)

local function applyCanisters()
    for id, state in pairs(guest.canisters) do
        local can = objects.guestObject(id)
        if can then
            util.keepClassLoaded(can)
            local source = can.DetergentSource
            util.keepClassLoaded(source)
            export.import(source, "Detergent", '(TagName="' .. state.tag .. '")')
            if can.ConsumableObject.usesLeft ~= state.uses then can.ConsumableObject:SetUsesLeft(state.uses, true) end
            pcall(function() can:UpdateVisuals() end)
            guest.canisters[id] = nil
        end
    end
end

-- The game's own handler of a new receiver: it turns the object's input and prompt on, or off for none.
local function setReceiver(obj, def, receiver, pinpoint)
    if receiver then
        local source = obj[def.component]
        util.keepClassLoaded(source)
        source.Receiver = receiver
        source.pinpoint = pinpoint
    end
    obj[def.changed](obj, receiver, pinpoint)
end

local function release()
    local last = guest.held
    guest.held, guest.aim = nil, nil
    if last and last.obj:IsValid() and last.aim ~= "none" then pcall(setReceiver, last.obj, last.def, nil, nil) end
end

-- A coin the host put into a slot is hidden here (back in the host's pool): the hands let go of it.
local function dropSpent(pawn)
    local spent = {}
    pawn.PickupComponent.PickedUpObjects:ForEach(function(key)
        local obj = key:get()
        if obj:IsValid() and obj.bHidden and SOURCES[util.className(obj)] then spent[#spent + 1] = obj end
    end)
    for _, obj in ipairs(spent) do pawn.PickupComponent:Drop(obj, false, false, 0, false) end
end

-- Twenty times a second: what the guest holds and looks at.
function sources.guestTick(pc, now)
    if next(guest.canisters) then
        local ok, err = pcall(applyCanisters)
        if not ok then util.log("canister state not applied: " .. tostring(err)) end
    end
    local pawn = pc.Pawn
    if not pawn or not pawn:IsValid() then return end
    dropSpent(pawn)
    local obj, def = heldSource(pawn)
    if not obj then
        if guest.held then release() end
        return
    end
    local className = util.className(obj)
    if not guest.hooked[className] and now >= guest.nextHookLook then
        guest.nextHookLook = now + 5.0
        hookAction(className, def, obj)
    end
    util.keepClassLoaded(obj)
    local receiver, pinpoint = aimed(pc, def)
    local aim = receiver and (receiver:GetAddress() .. ":" .. pinpoint:GetFName():ToString()) or "none"
    local held = guest.held
    if held and held.address == obj:GetAddress() and held.aim == aim then return end
    if held and held.address ~= obj:GetAddress() then release() end
    guest.held = { address = obj:GetAddress(), obj = obj, def = def, aim = aim }
    setReceiver(obj, def, receiver, pinpoint)
end

function sources.reset()
    host.sent, host.nextScan = {}, 0
    guest.held, guest.canisters = nil, {}
end

return sources
