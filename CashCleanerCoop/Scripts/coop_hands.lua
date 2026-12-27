-- Lets the guest move objects with its own hands. While the guest holds an object the host stops simulating
-- and replicating its movement and follows the guest's stream; on release the host takes the object back
-- with the guest's final transform and velocity and replicates it again. What the character pulls along by a
-- physics constraint (a cart) is pulled on the host instead, by the guest's server-side character, and part of a
-- container or a pile is taken out there too, then handed to the guest's hands.
local util = require("coop_util")
local net = require("coop_net")
local objects = require("coop_objects")
local partial = require("coop_partial")
local audio = require("coop_audio")

local hands = {}

local NONE = FName("None")
local GROUP_PICKUP = 1 -- ECharacterPickupType::Group, "take several"
local HANDOVER_WAIT = 5.0 -- how long what the host took out for a guest waits for the guest's hands

local function transformText(obj)
    local l, r = obj:K2_GetActorLocation(), obj:K2_GetActorRotation()
    return string.format("%.2f %.2f %.2f %.2f %.2f %.2f", l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll)
end

local function velocityText(obj)
    local root = obj:K2_GetRootComponent()
    local ok, linear, angular = pcall(function()
        return root:GetPhysicsLinearVelocity(NONE), root:GetPhysicsAngularVelocityInDegrees(NONE)
    end)
    if not ok then return "0 0 0 0 0 0" end
    return string.format("%.2f %.2f %.2f %.2f %.2f %.2f", linear.X, linear.Y, linear.Z, angular.X, angular.Y, angular.Z)
end

local function numbers(text)
    local list = {}
    for value in text:gmatch("%S+") do list[#list + 1] = tonumber(value) end
    return list
end

-- Quaternions as Unreal's FQuat (A * B turns by B, then A); rotatorOf is FQuat::Rotator.
local function quatOf(q) return { X = q.X, Y = q.Y, Z = q.Z, W = q.W } end
local function quatInverse(q) return { X = -q.X, Y = -q.Y, Z = -q.Z, W = q.W } end
local function quatMul(a, b)
    return { X = a.W * b.X + a.X * b.W + a.Y * b.Z - a.Z * b.Y, Y = a.W * b.Y - a.X * b.Z + a.Y * b.W + a.Z * b.X,
        Z = a.W * b.Z + a.X * b.Y - a.Y * b.X + a.Z * b.W, W = a.W * b.W - a.X * b.X - a.Y * b.Y - a.Z * b.Z }
end
local function yawQuat(yaw)
    local half = math.rad(yaw) / 2
    return { X = 0, Y = 0, Z = math.sin(half), W = math.cos(half) }
end
local function rotatorOf(q)
    local test = q.Z * q.X - q.W * q.Y
    local yaw = math.deg(math.atan(2 * (q.W * q.Z + q.X * q.Y), 1 - 2 * (q.Y * q.Y + q.Z * q.Z)))
    if math.abs(test) > 0.4999995 then
        local sign = test > 0 and 1 or -1
        return { Pitch = 90 * sign, Yaw = yaw, Roll = sign * yaw - math.deg(2 * math.atan(q.X, q.W)) }
    end
    return { Pitch = math.deg(math.asin(2 * test)), Yaw = yaw,
        Roll = math.deg(math.atan(-2 * (q.W * q.X + q.Y * q.Z), 1 - 2 * (q.X * q.X + q.Y * q.Y))) }
end

local function heldList(pick)
    local list = {}
    pick.PickedUpObjects:ForEach(function(key)
        local obj = key:get()
        if obj:IsValid() then list[#list + 1] = obj end
    end)
    return list
end

-- Class default objects of the game's native libraries: they live as long as the engine, keeping them is safe.
local libraries = {}

local function library(name)
    libraries[name] = libraries[name] or StaticFindObject("/Script/CashCleanerSim.Default__" .. name)
    return libraries[name]
end

local function systemLibrary()
    libraries.KismetSystemLibrary = libraries.KismetSystemLibrary
        or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    return libraries.KismetSystemLibrary
end

-- Whether the game's rules combine the two, one of them taking in the other, as far as the blueprints alone tell: the
-- game's own check also asks each object whether it is ready, and the guest's uninitialized replicas never are. What
-- depends on state the replicas lack (a stack is full at a hundred, a roll's tape runs out) only the host knows (COMBO).
local function looksCombinable(a, b)
    local ok, yes = pcall(function() return a:CanHandleCombination(b, {}) end)
    if ok and yes == true then return true end
    ok, yes = pcall(function() return b:CanHandleCombination(a, {}) end)
    return ok and yes == true
end

-- Guest -----------------------------------------------------------------------------------------

local held = {} -- id -> address of the replica in the guest's hands
-- This game is a guest (the hooks act for the local character then). Components are taken from the character on every
-- use: a component kept from an earlier tick can be gone, and reading it crashes in UE4SS (a guest fell so right after
-- joining).
local guestMode = false

local function heldNow(pawn)
    local now, pick = {}, pawn.PickupComponent
    if pick:IsValid() then
        pick.PickedUpObjects:ForEach(function(key)
            local obj = key:get()
            if obj:IsValid() then now[obj:GetAddress()] = obj end
        end)
    end
    return now, pick
end

-- Grab mode (F) holds objects with physics, and the guest's replicas are kinematic: they would stay where they were
-- taken. The guest's hands hang them in a bundle attached to the view instead, where the game holds a bundle
-- (GrabTargetLocalTransform, plus the sag the host's physics shows, stacked), and let go of them when they leave the
-- hands. While the drop is previewed (right mouse button held) the game moves the bundle to GrabDropTargetLocalTransform
-- (90 ahead of the view) and lets go of it there: held over an open box or in front of a washer's door, it falls in.
local carried = {} -- address -> { path, index } of a grabbed replica hung in front of the view
local previewing = false
local KEEP_WORLD = 1 -- EAttachmentRule / EDetachmentRule::KeepWorld
local HOLD_SAG = 11

local function hangAt(view, obj, index, target)
    local l, f, r, u = view:K2_GetComponentLocation(), view:GetForwardVector(), view:GetRightVector(), view:GetUpVector()
    local ahead = target.X + ((index % 4) - 1.5) * 4
    local side = target.Y + ((index % 3) - 1) * 5
    local up = target.Z - math.floor(index / 12) * 3
    obj:K2_SetActorLocation({ X = l.X + f.X * ahead + r.X * side + u.X * up, Y = l.Y + f.Y * ahead + r.Y * side + u.Y * up,
        Z = l.Z + f.Z * ahead + r.Z * side + u.Z * up }, false, {}, true)
end

local function holdTarget(pick)
    local t = pick.GrabTargetLocalTransform.Translation
    return { X = t.X, Y = t.Y, Z = t.Z - HOLD_SAG }
end

local function dropTarget(pick)
    local t = pick.GrabDropTargetLocalTransform.Translation
    return { X = t.X, Y = t.Y, Z = t.Z }
end

-- Returns the addresses of the grabbed replicas let go of since the last call.
local function carryGrabbed(pick, current)
    local count, released = 0, {}
    local pawn = pick:GetOwner():GetAddress()
    for address, entry in pairs(carried) do
        if current[address] then
            count = math.max(count, entry.index + 1)
        else
            released[address] = true
            -- Only from the guest's own view: the host may have put the object somewhere else meanwhile.
            local obj = util.resolve(entry.path, address)
            local parent = obj and obj:GetAttachParentActor()
            if parent and parent:IsValid() and parent:GetAddress() == pawn then
                obj:K2_DetachFromActor(KEEP_WORLD, KEEP_WORLD, KEEP_WORLD)
                -- Its look skipped collision while it hung on a character.
                objects.reapplyVisual(obj)
            end
            carried[address] = nil
        end
    end
    local view = pick.PlayerViewRoot
    local nowPreviewing = pick:IsPreviewingDrop()
    local target = nowPreviewing and dropTarget(pick) or holdTarget(pick)
    for address, obj in pairs(current) do
        if not carried[address] and objects.guestIdOf(obj) and obj.PickupComponent:IsGrabbed() then
            hangAt(view, obj, count, target)
            obj:K2_AttachToComponent(view, NONE, KEEP_WORLD, KEEP_WORLD, KEEP_WORLD, false)
            carried[address] = { path = util.pathOf(obj), index = count }
            count = count + 1
        end
    end
    -- Attached to the view, the bundle only moves when the preview starts or ends.
    if nowPreviewing ~= previewing then
        for address, entry in pairs(carried) do hangAt(view, current[address], entry.index, target) end
    end
    previewing = nowPreviewing and next(carried) ~= nil
    return released
end

local handover = nil -- what the host took out for these hands: { mode, ids, deadline, replaces }
local REPLACED = 6 -- EInteractiveObjectDropReason::Replaced

-- The host took part of something for this guest (see takeFor), or combined what the guest held with something
-- (see combineFor; then the id of what the result replaces comes last). The replicas are bound a moment after the ids
-- arrive; the hands take them all at once.
net.on("HANDOVER", function(_, payload)
    local mode, list, replaces = payload:match("^(%a) ([%d,]+) ?(%d*)$")
    if not mode then return end
    local ids = {}
    for id in list:gmatch("%d+") do ids[#ids + 1] = tonumber(id) end
    handover = { mode = mode, ids = ids, deadline = os.clock() + HANDOVER_WAIT, replaces = tonumber(replaces) }
end)

local function takeHandover(pick)
    local replicas, missing = {}, false
    for _, id in ipairs(handover.ids) do
        local obj = objects.guestObject(id)
        if obj then replicas[#replicas + 1] = obj else missing = true end
    end
    if missing and os.clock() < handover.deadline then return end
    -- What the result replaces leaves the hand first, as the game swaps it for its own hands.
    local old = handover.replaces and objects.guestObject(handover.replaces)
    if old then
        for _, obj in ipairs(heldList(pick)) do
            if obj:GetAddress() == old:GetAddress() then
                pick:Drop(old, false, true, REPLACED, false)
                pcall(function() old:SetSimulatePhysics(false) end)
            end
        end
    end
    -- A part picked up into empty hands is held like any pickup; the rest joins the hands as a grab.
    local single = handover.mode == "p" and #replicas == 1 and #heldList(pick) == 0
    handover = nil
    if #replicas == 0 then return end
    if single then pick:Pickup(replicas, 0, true) else pick:Grab(replicas) end
end

-- The host joined what these hands held into something else and they hold nothing now (see combineFor): the copy leaves
-- the hands. Found by its id when the word comes, before the host's object goes back to its pool and the id with it.
local releases = {} -- { path, address } of copies to let go of

net.on("RELEASE", function(_, payload)
    local obj = objects.guestObject(tonumber(payload) or -1)
    if obj then releases[#releases + 1] = { path = util.pathOf(obj), address = obj:GetAddress() } end
end)

local function takeReleases(pick)
    for _, ref in ipairs(releases) do
        local obj = util.resolve(ref.path, ref.address)
        if obj then
            for _, held in ipairs(heldList(pick)) do
                if held:GetAddress() == obj:GetAddress() then
                    pick:Drop(obj, false, true, REPLACED, false)
                    pcall(function() obj:SetSimulatePhysics(false) end)
                end
            end
        end
    end
    releases = {}
end

-- Positions go out only when they change and at most MOVE_BUDGET bytes a tick, longest unsent first: the connection
-- carries 100 KB/s, and a hundred objects every tick would fill it and starve the character's own movement updates
-- (the server stopped moving the guest). A big bundle catches up over a few ticks.
local MOVE_BUDGET = 3000
local sentMove = {} -- id -> { text, at } of the last position sent

local function moveText(obj)
    local l, r = obj:K2_GetActorLocation(), obj:K2_GetActorRotation()
    return string.format("%.1f %.1f %.1f %.1f %.1f %.1f", l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll)
end

local homes = {} -- id -> where a replica lay when the hands took it
local lastHeld = {} -- id -> its transform in the hands at the last tick
local wasPreviewing = false

-- A throw (T): a replica takes no velocity and has not the host's mass, so its DROP went out still and the host let the
-- object fall from the hand (P51). What leaves the hands within a second of the game's Throw goes as "t" with how long
-- T was held and the view; the host throws its own object (see throwVelocity).
local THROW_WINDOW = 1.0
local throwing = nil -- { ids, deadline, text = "aim pitch yaw", used }
local aimStarted = nil

-- Let go of with the drop preview on (right mouse button held), an object is put down where the preview showed it. The
-- host's game carries what it holds out to where the player looks, level, and lets it fall from there, its dotted line
-- down to where it will land (a trace of the host's own placement in play). The game here leaves a replica in the hand,
-- the line under it at the guest's feet, so the hands carry it out themselves (see previewTick); the host sets it down
-- below that spot (see drop).
local PLACE_REACH = 250
local SURFACE_TRACE = "Trace.Specific.SurfaceScan"
local IDENTITY = { X = 0, Y = 0, Z = 0, W = 1 }
local preview = nil -- { id, address, yaw against the view's, location and rotation in the hand, carried, spot }
local previewPressed = false -- the game began a preview here; the hands carry the object out from the next frame

-- Where the game's preview puts the visual center of what is held (the center of its pickup body): the body's box goes
-- from the camera along the view, as far as the preview's trace reaches (DropPreviewTracePreset: 110, a channel that
-- floors and tables block), and stops where it touches. Measured on the host's own preview: within a unit of where its
-- game put the object. What is held is left out of the trace: the guest's view trace hit the replica it had just carried
-- out and pulled it toward the camera.
local function previewCenter(pc, pick, obj, extent)
    local hits = {}
    local traced = pcall(function()
        pc.TraceComponent:TraceBounds(hits, { Origin = { X = 0, Y = 0, Z = 0 }, BoxExtent = extent,
            SphereRadius = math.sqrt(extent.X ^ 2 + extent.Y ^ 2 + extent.Z ^ 2) }, IDENTITY, pick.DropPreviewTracePreset,
            { pc.Pawn, obj }, {})
    end)
    local finish = nil
    for _, wrapped in ipairs(traced and hits.Hits or {}) do
        local h = wrapped:get()
        if h.bBlockingHit and not h.bStartPenetrating then
            local l = h.Location
            return { X = l.X, Y = l.Y, Z = l.Z }
        end
        finish = finish or { X = h.TraceEnd.X, Y = h.TraceEnd.Y, Z = h.TraceEnd.Z }
    end
    if finish then return finish end
    local camera = pc.PlayerCameraManager
    local eye, view = camera:GetCameraLocation(), camera:GetCameraRotation()
    local ok, reach = pcall(function() return pick.DropPreviewTracePreset.Length end)
    reach = ok and type(reach) == "number" and reach > 0 and reach or PLACE_REACH
    local pitch, heading = math.rad(view.Pitch), math.rad(view.Yaw)
    return { X = eye.X + math.cos(pitch) * math.cos(heading) * reach, Y = eye.Y + math.cos(pitch) * math.sin(heading) * reach,
        Z = eye.Z + math.sin(pitch) * reach }
end

-- Every frame of the preview (see main.lua): level, its yaw against the view kept as it was in the hand, where the
-- game's preview would put it (see previewCenter). Canceled with the object still held, the preview leaves it back where
-- the hand holds it.
function hands.previewTick(pc)
    local pawn = pc.Pawn
    if not pawn or not pawn:IsValid() then return end
    local pick = pawn.PickupComponent
    if not pick:IsValid() then return end
    local obj, state, count = nil, nil, 0
    pick.PickedUpObjects:ForEach(function(key, value)
        count = count + 1
        obj, state = key:get(), value:get()
    end)
    local single = count == 1 and obj:IsValid() and not state.bGrab and objects.guestIdOf(obj)
    if not single or not pick:IsPreviewingDrop() then
        if preview and preview.carried and single and obj:GetAddress() == preview.address then
            obj:K2_GetRootComponent():K2_SetRelativeLocationAndRotation(preview.location, preview.rotation, false, {}, true)
        end
        if preview then preview.carried = false end
        previewPressed = false
        return
    end
    previewPressed = false
    local view = pc.PlayerCameraManager:GetCameraRotation()
    -- The rotate inputs turn the pickup's DropPreviewRotation (P51: the preview kept the object level at its yaw, and the
    -- guest's rotating did nothing); the turn given since the preview began goes on top of the yaw against the view.
    local turn = quatOf(pick.DropPreviewRotation)
    -- never set by the game (a zeroed FQuat): no turn, or the object would face the world's yaw 0
    if turn.X ^ 2 + turn.Y ^ 2 + turn.Z ^ 2 + turn.W ^ 2 < 1e-6 then turn = { X = 0, Y = 0, Z = 0, W = 1 } end
    if not preview or not preview.carried or preview.address ~= obj:GetAddress() then
        local root = obj:K2_GetRootComponent()
        local l, r = root.RelativeLocation, root.RelativeRotation
        preview = { id = objects.guestIdOf(obj), address = obj:GetAddress(), carried = true,
            yaw = obj:K2_GetActorRotation().Yaw - view.Yaw, untouched = quatInverse(turn),
            location = { X = l.X, Y = l.Y, Z = l.Z }, rotation = { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll } }
    end
    local rotation = rotatorOf(quatMul(quatMul(yawQuat(view.Yaw), quatMul(turn, preview.untouched)), yawQuat(preview.yaw)))
    obj:K2_SetActorRotation(rotation, false)
    local body = state.PickupBody
    if not body:IsValid() then body = obj:K2_GetRootComponent() end
    local origin, extent, radius = {}, {}, {}
    systemLibrary():GetComponentBounds(body, origin, extent, radius)
    local center = previewCenter(pc, pick, obj, { X = extent.X, Y = extent.Y, Z = extent.Z })
    local at = obj:K2_GetActorLocation()
    obj:K2_SetActorLocation({ X = center.X - origin.X + at.X, Y = center.Y - origin.Y + at.Y, Z = center.Z - origin.Z + at.Z },
        false, {}, true)
    local now = obj:K2_GetActorLocation()
    preview.spot = { X = now.X, Y = now.Y, Z = now.Z, pitch = rotation.Pitch, yaw = rotation.Yaw, roll = rotation.Roll }
end

function hands.previewing()
    return previewPressed or (preview ~= nil and preview.carried)
end

-- Where the guest looks, if the preview never carried the object out: what the surface trace hits within reach, else
-- that far ahead.
local function placeTarget(pc)
    local hit = nil
    pc.TraceComponent.AutoTraceHits:ForEach(function(key, value)
        if hit or key:get().TagName:ToString() ~= SURFACE_TRACE then return end
        value:get().Hits:ForEach(function(_, element)
            local result = element:get()
            if not hit and result.Distance > 0 and result.Distance <= PLACE_REACH then
                local p = result.ImpactPoint
                hit = { X = p.X, Y = p.Y, Z = p.Z }
            end
        end)
    end)
    if hit then return hit end
    local camera = pc.PlayerCameraManager
    local eye, view = camera:GetCameraLocation(), camera:GetCameraRotation()
    local pitch, yaw = math.rad(math.min(view.Pitch, 0)), math.rad(view.Yaw)
    return { X = eye.X + math.cos(pitch) * math.cos(yaw) * PLACE_REACH,
        Y = eye.Y + math.cos(pitch) * math.sin(yaw) * PLACE_REACH, Z = eye.Z + math.sin(pitch) * PLACE_REACH }
end

-- The guest's game hangs a picked-up replica a visual-center offset above where the host's game hangs the same object
-- (the root right at the pickup's local point, checked on a bank bag, a case, bags and a counting machine): a bank bag
-- covered the guest's view. Once the game has hung it, it goes where the host's would be.
local function holdLikeHost(pick)
    pick.PickedUpObjects:ForEach(function(key, value)
        local obj, state = key:get(), value:get()
        if not obj:IsValid() or state.bGrab or not state.bAttachVisualCenter then return end
        local c = state.VisualCenterLocalOffset
        if c.X == 0 and c.Y == 0 and c.Z == 0 then return end
        local root = obj:K2_GetRootComponent()
        local l, t = root.RelativeLocation, state.LocalTransform.Translation
        if math.abs(l.X - t.X - c.X) + math.abs(l.Y - t.Y - c.Y) + math.abs(l.Z - t.Z - c.Z) < 1 then
            root:K2_SetRelativeLocation({ X = t.X, Y = t.Y, Z = t.Z }, false, {}, true)
        end
    end)
end

-- What the host counts in these hands (see sendBills), shown on the game's counter in the hand while the hands hold just
-- what it counted.
local bills = nil -- { count, ids }

net.on("BILLS", function(_, payload)
    local count, ids = payload:match("^(%d+) ?(.*)$")
    bills = count and { count = tonumber(count), ids = ids } or nil
end)

local function showBills(pawn, current)
    if not bills then return end
    local ids = {}
    for _, obj in pairs(current) do ids[#ids + 1] = objects.guestIdOf(obj) or -1 end
    table.sort(ids)
    if table.concat(ids, ",") ~= bills.ids then return end
    local widget = pawn.MoneyCountingWidget
    if widget:IsValid() and widget.MoneyNumberInHand ~= bills.count then widget:UpdateMoneyCount(bills.count) end
end

-- P54 probe: what each pickup check says about the replica under the crosshair, once per class, when the game here sees
-- nothing to pick up there (always for both block classes, to compare): a block wrapped in cling film would not come up.
local PROBE_CLASSES = { BP_MoneyWrappedBlock_C = true, BP_MoneyBlock_C = true }
local probed = {}

local function probePickup(pc, pick)
    if #heldList(pick) > 0 then return end
    local obj = partial.aimed(pc)
    local id = obj and obj:IsValid() and objects.guestIdOf(obj)
    local name = id and util.className(obj)
    if not name or probed[name] or not (PROBE_CLASSES[name] or not pick.bThereIsSomethingToPickUp) then return end
    probed[name] = true
    local function ask(f) local ok, v = pcall(f); return ok and tostring(v) or "error" end
    local comp, root, parent = obj.PickupComponent, obj:K2_GetRootComponent(), obj:GetAttachParentActor()
    local parentId = parent:IsValid() and objects.guestIdOf(parent)
    util.log(string.format("pickup probe %s id=%d ready=%s flags=%s parent=%s/%s init=%s frozen=%s blocked=%s held=%s "
        .. "canBe=%s canPickup=%s heavy=%s rule=%s forceGrab=%s root=%s %s c%s actor=%s", name, id,
        tostring(pick.bThereIsSomethingToPickUp), tostring(partial.flagsOf(id)),
        parent:IsValid() and util.className(parent) or "-", tostring(parentId and partial.flagsOf(parentId)),
        ask(function() return obj.bInitialized end), ask(function() return obj:IsFrozen() end),
        ask(function() return comp.bPickUpBlocked end), ask(function() return comp:IsPickedUp() end),
        ask(function() return comp:CanBePickedUp() end), ask(function() return pick:CanPickup(obj, false, true) end),
        ask(function() return comp:CanBeHeavyLifted() end), ask(function() return comp.PartialPickupRule end),
        ask(function() return comp.bForceGrabOnSinglePickup end), util.className(root),
        ask(function() return root:GetCollisionProfileName():ToString() end),
        ask(function() return root:GetCollisionEnabled() end), ask(function() return obj:GetActorEnableCollision() end)))
end

function hands.guestTick(pc)
    guestMode = true
    if throwing and os.clock() > throwing.deadline then
        if not throwing.used then util.log("the game here threw nothing on T") end
        throwing = nil
    end
    local pawn = pc.Pawn
    if not pawn or not pawn:IsValid() then return end
    local current, pick = heldNow(pawn)
    local released = {}
    if pick:IsValid() then
        if handover then takeHandover(pick) end
        if #releases > 0 then takeReleases(pick) end
        released = carryGrabbed(pick, current)
        holdLikeHost(pick)
        hands.previewTick(pc)
        pcall(probePickup, pc, pick)
    end
    -- Only the counter: what goes wrong there must not stop the hands, nor fill the log 20 times a second.
    local shown, err = pcall(showBills, pawn, current)
    if not shown and bills and not bills.failed then
        bills.failed = true
        util.log("bill counter: " .. tostring(err))
    end
    local takes, changed, moves, drops = {}, {}, {}, {}
    for address, obj in pairs(current) do
        local id = objects.guestIdOf(obj)
        if id then
            if not held[id] then
                takes[#takes + 1] = tostring(id)
                -- Where it lay: the host has not moved it yet, so its last movement from there is still that.
                local home = obj.ReplicatedMovement.Location
                homes[id] = { home.X, home.Y, home.Z }
            end
            held[id] = address
            lastHeld[id] = transformText(obj)
            local text, sent = moveText(obj), sentMove[id]
            if not sent or sent.text ~= text then changed[#changed + 1] = { id = id, text = text, at = sent and sent.at or 0 } end
        end
    end
    table.sort(changed, function(a, b) return a.at < b.at end)
    local size, now = 0, os.clock()
    for _, change in ipairs(changed) do
        local entry = change.id .. " " .. change.text
        if size + #entry > MOVE_BUDGET then break end
        moves[#moves + 1] = entry
        size = size + #entry + 1
        sentMove[change.id] = { text = change.text, at = now }
    end
    -- A single object let go of while the drop was previewed (right mouse button held) is placed by the host below where
    -- the preview carried it (see previewTick), or where the guest looks if it never got there. The host's own view of the
    -- place would be its trace from the guest's server-side character, with no limit of distance.
    local placing = wasPreviewing
    wasPreviewing = pick:IsValid() and pick:IsPreviewingDrop() or false
    for id, address in pairs(held) do
        if not current[address] then
            local obj = objects.guestObject(id)
            local entry = obj and (id .. " " .. transformText(obj) .. " " .. velocityText(obj)) or tostring(id)
            -- Gone into the game's pool here (hidden, or far below the hand): the host put a guest's box at Z -1039, under
            -- the floor (04.11, in play). Such a drop goes out from the hand, still.
            local hand = lastHeld[id] and numbers(lastHeld[id])
            if obj and hand and (obj.bHidden or obj:K2_GetActorLocation().Z < hand[3] - 300) then
                entry = id .. " " .. lastHeld[id] .. " 0 0 0 0 0 0"
            end
            -- Let go of over a table, the game here puts the replica back where it was taken from (it will not drop onto
            -- an uninitialized table, it seems), and the host put its object back there too: a roll of tape would not
            -- stay on a table. Such a drop goes out from where the hand let go of it.
            local home, from = homes[id], lastHeld[id] and numbers(lastHeld[id])
            if obj and home and from then
                local l = obj:K2_GetActorLocation()
                local back = (l.X - home[1]) ^ 2 + (l.Y - home[2]) ^ 2 + (l.Z - home[3]) ^ 2 < 3 ^ 2
                local away = (from[1] - home[1]) ^ 2 + (from[2] - home[2]) ^ 2 + (from[3] - home[3]) ^ 2 > 30 ^ 2
                if back and away then
                    entry = id .. " " .. lastHeld[id] .. " " .. velocityText(obj)
                    util.log("the game here put " .. util.className(obj) .. " back where it was taken; dropped where the hand let go")
                end
            end
            local spot = preview and preview.id == id and preview.spot
            if obj and throwing and throwing.ids[id] then
                entry = "t " .. entry .. " " .. throwing.text
                throwing.used = true
            elseif placing and not released[address] then
                if spot then
                    entry = string.format("a %d %.2f %.2f %.2f %.2f %.2f %.2f", id, spot.X, spot.Y, spot.Z, spot.pitch,
                        spot.yaw, spot.roll)
                else
                    local target = placeTarget(pc)
                    entry = string.format("p %d %.2f %.2f %.2f 0 %.2f 0", id, target.X, target.Y, target.Z,
                        from and from[5] or 0)
                end
            end
            if preview and preview.id == id then preview = nil end
            homes[id], lastHeld[id] = nil, nil
            drops[#drops + 1] = entry
            held[id], sentMove[id] = nil, nil
            -- The game's own drop here turned the replica's physics on and changed its collision: the host's body moves
            -- it from here on (see coop_objects), and the host's look rules (it sends a new one when the object settles
            -- differently there).
            if obj then
                pcall(function() obj:SetSimulatePhysics(false) end)
                objects.reapplyVisual(obj)
            end
        end
    end
    -- A grab or a throw of a whole bundle is one message, not one per object.
    net.toHostBatched(pc, "TAKE", takes, " ")
    net.toHostBatched(pc, "MOVE", moves, ";")
    net.toHostBatched(pc, "DROP", drops, ";")
end

-- Host ------------------------------------------------------------------------------------------

local owned = {} -- id -> address of the guest controller holding it
local hadCollision = {} -- id -> the object's collision before the guest took it
local handedAt = {} -- id -> when the host handed it to a guest whose hands have not taken it yet
local markedHeld = {} -- id -> true for what a guest holds, marked as held here
local successors = {} -- id of what a combination used up in a guest's hand -> { id = what replaced it, at }
local SUCCESSOR_LIFETIME = 5.0

-- What is let go of falls as dropped from hands: a stack of bills scatters, as it does for the host. What the guest placed
-- (the drop preview on) is let go of as the game lets go of what it places: a stack stays a stack.
local function unmarkHeld(id, obj, placed)
    if markedHeld[id] and obj then
        pcall(function()
            local pickup = obj.PickupComponent
            if placed then pickup:SetIsPreviewingDrop(true) end
            pickup:SetIsPickedUp(false, false)
            if placed then pickup:SetIsPreviewingDrop(false) end
        end)
    end
    markedHeld[id] = nil
end

local function release(id, obj, placed)
    owned[id], handedAt[id] = nil, nil
    unmarkHeld(id, obj, placed)
    local collision = hadCollision[id]
    hadCollision[id] = nil
    if not obj then return end
    if collision then obj:SetActorEnableCollision(true) end
    pcall(function() obj:SetSimulatePhysics(true) end)
    obj:SetReplicateMovement(true)
    objects.refreshVisual(id)
end

local hostPawn = nil

local function heldBy(pawn, obj)
    if not pawn or not pawn:IsValid() then return false end
    local found = false
    pawn.PickupComponent.PickedUpObjects:ForEach(function(key)
        if key:get():GetAddress() == obj:GetAddress() then found = true end
    end)
    local attached = pawn.PhysicsAttachComponent.AttachedObject
    return found or (attached:IsValid() and attached:GetAddress() == obj:GetAddress())
end

-- First come, first served: an object already in someone's hands stays there. Returns the refusal for the guest, if any.
local function take(sender, id)
    local obj = objects.hostObject(id)
    if not obj then return nil end
    if (owned[id] and owned[id] ~= sender:GetAddress()) or heldBy(hostPawn, obj) then
        -- The guest's own pickup already moved its replica; replication only resends what changes here.
        return id .. " " .. transformText(obj)
    end
    handedAt[id] = nil
    -- What the host took out for this guest is owned already, its collision noted before it was turned off.
    if owned[id] ~= sender:GetAddress() then
        owned[id] = sender:GetAddress()
        -- The game turns collision off for what is in hands. The copy here sits right against the guest's
        -- server-side capsule (a big box is held close), and with collision on the server would not let it walk.
        hadCollision[id] = obj:GetActorEnableCollision()
    end
    -- Marked as in hands, so that the game here leaves it alone: an open box it hangs over would swallow it before
    -- the guest lets go, a pile would merge with it, the host's hands would grab it.
    if not markedHeld[id] then
        pcall(function() obj.PickupComponent:SetIsPickedUp(true, false) end)
        markedHeld[id] = true
    end
    -- Its movement keeps replicating while it follows the guest's hands (the replica there hangs on the hands and pays
    -- no heed): with it off, the replica's last movement from here stayed where the object was taken from, and the
    -- guest's drop, turning the replica's physics on, pulled it back there (a roll of tape went "back to its place").
    pcall(function() obj:SetSimulatePhysics(false) end)
    obj:SetActorEnableCollision(false)
    return nil
end

-- The refusals go back together: a bundle another guest holds, grabbed whole, was a hundred reliable messages at once.
net.on("TAKE", function(sender, payload)
    local denied = {}
    for id in payload:gmatch("%d+") do denied[#denied + 1] = take(sender, tonumber(id)) end
    net.toGuestBatched(sender, "DENY", denied, ";")
end)

net.on("MOVE", function(sender, payload)
    for entry in payload:gmatch("[^;]+") do
        local v = numbers(entry)
        local obj = owned[v[1]] == sender:GetAddress() and objects.hostObject(v[1])
        if obj then
            obj:K2_SetActorLocationAndRotation({ X = v[2], Y = v[3], Z = v[4] },
                { Pitch = v[5], Yaw = v[6], Roll = v[7] }, false, {}, true)
        end
    end
end)

local PLACE_LIFT = 5 -- put this much above the point the guest looked at, then let down onto what is below
local PLACE_DEPTH = 200

-- A guest's throw the game's way: along its view raised by ThrowPitch, as fast as the pickup's ThrowStrengthFromMass
-- gives for the host object's mass times ThrowStrengthScaleFromTime for the charge, tumbling by the angular curves
-- (measured 29.11: 957/s, as the host's own throw of the same box). The curves are soft references the game loads at its
-- own first throw: before the host's first one they were not there, and the guest's throws only fell (0/s). Found or
-- loaded by their paths once per message (not kept); without them, the replica's velocity.
local THROW_CURVES = { "ThrowStrengthFromMass", "ThrowStrengthScaleFromTime", "ThrowAngularSpeedFromMass",
    "ThrowAngularSpeedScaleFromTime" }

local function throwCurves(sender)
    local found = {}
    local pick = sender.Pawn.PickupComponent
    for _, field in ipairs(THROW_CURVES) do
        pcall(function()
            local path = systemLibrary():Conv_SoftObjectReferenceToString(pick[field]):ToString()
            if path == "" then return end
            local curve = StaticFindObject(path)
            if not curve:IsValid() then curve = LoadAsset(path) end
            if curve and curve:IsValid() then found[field] = curve end
        end)
    end
    return found
end

local function curveAt(curves, name, x)
    local curve = curves and curves[name]
    if not curve or not curve:IsValid() or type(x) ~= "number" then return nil end
    local ok, value = pcall(function() return curve:GetFloatValue(x) end)
    return ok and type(value) == "number" and value or nil
end

local function throwVelocity(sender, obj, curves, aim, pitch, yaw, linear, angular)
    local okMass, mass = pcall(function() return obj:GetMass() end)
    local strength = okMass and curveAt(curves, "ThrowStrengthFromMass", mass)
    local scale = curveAt(curves, "ThrowStrengthScaleFromTime", aim)
    if not strength or not scale then return linear, angular end
    local raise = 0
    pcall(function() raise = sender.Pawn.PickupComponent.ThrowPitch end)
    local p, h, speed = math.rad(pitch + raise), math.rad(yaw), strength * scale
    local spin = (curveAt(curves, "ThrowAngularSpeedFromMass", mass) or 0)
        * (curveAt(curves, "ThrowAngularSpeedScaleFromTime", aim) or 0)
    return { X = math.cos(p) * math.cos(h) * speed, Y = math.cos(p) * math.sin(h) * speed, Z = math.sin(p) * speed },
        { X = -math.sin(h) * spin, Y = math.cos(h) * spin, Z = 0 } -- about the view's right axis
end

-- On the body the game simulates, once it simulates (on a kinematic body the velocity is lost). A throw lets players
-- through for a moment, as the game's does, or the object would hit the guest's own character here.
local function launch(obj, linear, angular, thrown)
    local ok, body = pcall(function() return obj:GetSimulationRoot() end)
    if not ok or not body or not body:IsValid() then body = obj:K2_GetRootComponent() end
    pcall(function()
        if thrown and not body:IsSimulatingPhysics(NONE) then body:SetSimulatePhysics(true) end
        body:SetPhysicsLinearVelocity(linear, false, NONE)
        body:SetPhysicsAngularVelocityInDegrees(angular, false, NONE)
    end)
    if thrown then
        pcall(function()
            local collision = obj.CollisionComponent
            collision:ScheduleNoPlayerCollisionInterval(collision.NoPlayerCollisionOnThrowInterval)
        end)
    end
end

local function drop(sender, v, mode, curves)
    local id = v[1]
    local obj = objects.hostObject(id)
    if owned[id] ~= sender:GetAddress() then
        if obj then util.log("guest's drop of " .. util.className(obj) .. " ignored: not in its hands here") end
        return
    end
    -- Placed where the guest's preview showed it (see previewTick): there, level, and let go of, as the game lets go of
    -- what its own preview carried out; it falls from there along the dotted line. A stack let down onto the floor of an
    -- empty box from there went through it to the ground: nothing in the box stopped the sweep.
    if mode == "a" and obj and #v >= 7 then
        obj:K2_SetActorLocationAndRotation({ X = v[2], Y = v[3], Z = v[4] }, { Pitch = v[5], Yaw = v[6], Roll = v[7] }, false,
            {}, true)
        util.log(string.format("guest placed %s at %.0f %.0f %.0f", util.className(obj), v[2], v[3], v[4]))
        release(id, obj, true)
        return
    end
    -- Placed where the guest looked, the preview never having carried the object out (see placeTarget): upright as the
    -- game puts what it places (a box set down with the tilt it had in hand fell over), its bottom just above the point,
    -- and let down onto what is below before physics takes it.
    if mode == "p" and obj and #v >= 7 then
        obj:K2_SetActorRotation({ Pitch = 0, Yaw = v[6], Roll = 0 }, true)
        if hadCollision[id] then obj:SetActorEnableCollision(true) end
        local origin, extent = {}, {}
        obj:GetActorBounds(hadCollision[id] == true, origin, extent, false)
        local bottom = origin.Z - extent.Z - obj:K2_GetActorLocation().Z
        obj:K2_SetActorLocation({ X = v[2], Y = v[3], Z = v[4] - bottom + PLACE_LIFT }, false, {}, true)
        if hadCollision[id] then
            obj:K2_SetActorLocation({ X = v[2], Y = v[3], Z = v[4] - bottom - PLACE_DEPTH }, true, {}, true)
        end
        util.log(string.format("guest placed %s on %.0f %.0f %.0f where it looked, set down at %.0f",
            util.className(obj), v[2], v[3], v[4], obj:K2_GetActorLocation().Z + bottom))
        release(id, obj, true)
        return
    end
    if obj and #v >= 13 then
        obj:K2_SetActorLocationAndRotation({ X = v[2], Y = v[3], Z = v[4] },
            { Pitch = v[5], Yaw = v[6], Roll = v[7] }, false, {}, true)
    end
    release(id, obj)
    if obj and #v >= 13 then
        local thrown = mode == "t" and #v >= 16
        local linear, angular = { X = v[8], Y = v[9], Z = v[10] }, { X = v[11], Y = v[12], Z = v[13] }
        if thrown then linear, angular = throwVelocity(sender, obj, curves, v[14], v[15], v[16], linear, angular) end
        launch(obj, linear, angular, thrown)
        util.log(string.format("guest %s %s at %.0f %.0f %.0f, %.0f/s", thrown and "threw" or "dropped",
            util.className(obj), v[2], v[3], v[4], math.sqrt(linear.X ^ 2 + linear.Y ^ 2 + linear.Z ^ 2)))
    end
end

net.on("DROP", function(sender, payload)
    local curves = nil -- looked up once per message
    for entry in payload:gmatch("[^;]+") do
        local mode, rest = entry:match("^([apt]) (.*)$")
        if mode == "t" then curves = curves or throwCurves(sender) end
        drop(sender, numbers(rest or entry), mode, curves)
    end
end)

-- What the guest pulls along (a cart) its server-side character pulls here, and the guest sees it move
-- through replication; the guest's own attachment only drives requests.
local function pulledBy(pawn, obj)
    local current = pawn.PhysicsAttachComponent.AttachedObject
    return current:IsValid() and current:GetAddress() == obj:GetAddress()
end

-- One cart, one puller: another guest's character or the host's may pull it already.
local function pulledByAnother(sender, obj)
    for _, pc in ipairs(util.findAll("PlayerController")) do
        local pawn = pc.Pawn
        if pc:GetAddress() ~= sender:GetAddress() and pawn and pawn:IsValid() and pulledBy(pawn, obj) then return true end
    end
    return false
end

net.on("ATTACH", function(sender, payload)
    local id, socket = payload:match("^(%d+) (%S+)$")
    local obj = id and objects.hostObject(tonumber(id))
    local pawn = sender.Pawn
    if not obj or not pawn or not pawn:IsValid() or heldBy(hostPawn, obj) or pulledBy(pawn, obj)
        or pulledByAnother(sender, obj) then
        return
    end
    pawn.PhysicsAttachComponent:AttachObject(obj, FName(socket))
    util.log("guest takes " .. util.className(obj) .. " by " .. socket)
end)

net.on("DETACH", function(sender, payload)
    local obj = objects.hostObject(tonumber(payload))
    local pawn = sender.Pawn
    if obj and pawn and pawn:IsValid() and pulledBy(pawn, obj) then
        pawn.PhysicsAttachComponent:DetachObject()
        util.log("guest lets go of " .. util.className(obj))
    end
end)

-- Part of a container, a washer, a cart or a pile (see coop_partial): the object's own handler takes it out by the
-- game's rules (what fits the hands, what comes out first, one bill or a stack of them), as it does for the host's
-- hands, and the guest's hands get it. The game's pickup of the guest's server-side character cannot do it: it aims
-- with what it highlights, and it highlights only for the local player.
local function heldVolume(guestAddress)
    local volume = 0
    for id, owner in pairs(owned) do
        local obj = owner == guestAddress and objects.hostObject(id)
        if obj then
            local ok, value = pcall(function() return obj.VolumeComponent:GetObjectVolume() end)
            if ok and type(value) == "number" then volume = volume + value end
        end
    end
    return volume
end

-- The id of the one object a guest holds, nil when it holds nothing or several.
local function singleHeld(guestAddress)
    local found = nil
    for id, owner in pairs(owned) do
        if owner == guestAddress then
            if found then return nil end
            found = id
        end
    end
    return found
end

-- What goes to a guest's hands is held here at once: the game takes back what is not in hands by the next frame (a pile
-- swallows it, a stack scatters), and it appears inside what it came out of. It is tracked and bound right away too, so
-- that the guest's hands take it without waiting for the next scan: a click on the next bill while the new stack was on
-- its way still went to the bill it replaces, and was lost. The guest's hands take what came all at once (mode g: a
-- grab, p: a pickup), in place of what it replaces (the held object a combination used up).
local function handOverNow(sender, mode, objs, replaces)
    local guest, ids, now = sender:GetAddress(), {}, os.clock()
    for _, obj in ipairs(objs) do
        local collision = obj:GetActorEnableCollision()
        obj.PickupComponent:SetIsPickedUp(true, mode == "g")
        pcall(function() obj:SetSimulatePhysics(false) end)
        obj:SetActorEnableCollision(false)
        local id = objects.hostTrack(obj)
        if id then
            owned[id], hadCollision[id], handedAt[id], markedHeld[id] = guest, collision, now, true
            objects.bindNow(sender, id)
            ids[#ids + 1] = id
        else
            pcall(function() obj.PickupComponent:SetIsPickedUp(false, false) end)
            if collision then obj:SetActorEnableCollision(true) end
            pcall(function() obj:SetSimulatePhysics(true) end)
        end
    end
    if #ids > 0 then
        net.toGuest(sender, "HANDOVER", mode .. " " .. table.concat(ids, ",") .. (replaces and (" " .. replaces) or ""))
    end
    if replaces and #ids == 1 then successors[replaces] = { id = ids[1], at = now } end
end

local function liveObjects(world)
    local set = {}
    local sub = util.findInWorld("InteractiveObjectSubsystem", world)
    if sub then
        sub.ObjectsList:ForEach(function(_, element)
            local obj = element:get()
            if obj:IsValid() then set[obj:GetAddress()] = obj end
        end)
    end
    return set
end

-- Combines what a guest holds with another object here by the game's own rules, in the roles its pickup gives them (the
-- one that can take in the other does: a bill and a bill make a stack, a stack takes in a bill, a roll of tape bands a
-- stack): combined on the guest, the result would exist only there. Returns whether they combined and, when the held
-- object is gone, what the hand holds instead (what took it in or what the combination made). That is found by the
-- object list: an out parameter's array read from Lua would point into memory freed after the call.
local function combine(heldId, held, other)
    local utils = library("InteractiveObjectUtils")
    local handler, subject = held, other
    if not utils:CanCombineObjects(held, other, {}) then
        if not utils:CanCombineObjects(other, held, {}) then return false end
        handler, subject = other, held
    end
    local names = util.className(handler) .. " + " .. util.className(subject)
    local world = held:GetWorld()
    local before = liveObjects(world)
    library("InteractiveObjectTasks"):CombineObjects({}, handler, subject, {}, true)
    local after = liveObjects(world)
    if after[held:GetAddress()] then
        objects.refreshVisual(heldId)
        util.log("guest combined " .. names .. ", still holds " .. util.className(held))
        return true, nil, false
    end
    local now = after[other:GetAddress()] and other or nil
    for address, obj in pairs(after) do
        if not before[address] then now = obj end
    end
    unmarkHeld(heldId, nil)
    owned[heldId], hadCollision[heldId], handedAt[heldId] = nil, nil, nil
    util.log("guest combined " .. names .. ", holds " .. (now and util.className(now) or "nothing") .. " now")
    return true, now, true
end

-- What the host took out for a guest goes to its hands. Picked up with one thing in hand, it joins that, as the game's
-- pickup joins them: a bill in hand and a click on a pile make a stack of two, a long press a stack of a hundred.
local function giveToGuest(sender, mode, results)
    local heldId = mode == "p" and #results == 1 and singleHeld(sender:GetAddress())
    local held = heldId and objects.hostObject(heldId)
    local replaces = nil
    if held then
        local combined, now, gone = combine(heldId, held, results[1])
        if combined then
            if not now then -- it went into what is in hand, or both into nothing the hand holds
                if gone then net.toGuest(sender, "RELEASE", tostring(heldId)) end
                return
            end
            results, replaces = { now }, heldId
        end
    end
    handOverNow(sender, mode, results, replaces)
end

local function takeFor(sender, id, grab, group)
    local target = objects.hostObject(id)
    local pawn = sender.Pawn
    if not target or not target.PickupComponent:IsValid() or not pawn or not pawn:IsValid() then return end
    -- What another player holds stays with them: a pile in one guest's hands looked free to another.
    if (owned[id] and owned[id] ~= sender:GetAddress()) or heldBy(hostPawn, target) then return end
    local volume = heldVolume(sender:GetAddress())
    -- The request's count of what the hands hold by class stays empty: its keys are soft class pointers, which
    -- cannot be passed from Lua.
    local request = { bGrab = grab, GrabVolume = grab and math.max(0, pawn.PickupComponent.MaxGrabVolume - volume) or 0,
        bGroup = group, PickedUpVolume = volume }
    local taken = target.PickupComponent:HandlePartialPickupRequest(request, true)
    local results = {}
    for _, param in ipairs(type(taken) == "table" and taken or {}) do
        local obj = param:get()
        if obj:IsValid() then results[#results + 1] = obj end
    end
    -- A pile that fits the hands whole gives no part: the grab takes the pile itself.
    if grab and #results == 0 and not target.ContainerComponent:IsValid() then
        local ok, size = pcall(function() return target.VolumeComponent:GetObjectVolume() end)
        if ok and type(size) == "number" and size <= request.GrabVolume then results[1] = target end
    end
    giveToGuest(sender, grab and "g" or "p", results)
end

-- The guest clicked a counting machine's tray (see coop_partial): the machine's pickup sensor here takes the bills out
-- by the game's rules and puts the stack into the host's hands, as it serves the local player; from there it goes to the
-- guest's. What it made is found by the object list.
local function trayTakeFor(sender, trayId)
    local tray = objects.hostObject(trayId)
    local counter = tray and tray:GetAttachParentActor()
    local sensor = counter and counter:IsValid() and partial.traySensor(counter)
    if not sensor or not sensor:IsValid() then return end
    local world = tray:GetWorld()
    local before = liveObjects(world)
    -- While the host's hands hold something the sensor still says yes but hands out nothing (P57: "took 0"): that leaves
    -- them for the moment of the take and comes back after it.
    local pick = hostPawn and hostPawn:IsValid() and hostPawn.PickupComponent
    local held = pick and heldList(pick) or {}
    local grabbed = #held > 0 and pick:IsGrabbedAnything()
    -- With the host's phone open its hands are switched off: the sensor hands out nothing and a grab puts nothing back
    -- (issue #2 on GitHub). They are on for the moment of the take; the phone stays as it is.
    local pickupOn, grabOn
    if pick then
        pickupOn, grabOn = pick.PickupEnabledStat.Value, pick.GrabEnabledStat.Value
        pick.PickupEnabledStat.Value, pick.GrabEnabledStat.Value = true, true
    end
    for _, obj in ipairs(held) do pick:Drop(obj, false, true, REPLACED, false) end
    sensor:Pickup({ tray:K2_GetRootComponent() })
    local made = {}
    for address, obj in pairs(liveObjects(world)) do
        if not before[address] then made[#made + 1] = obj end
    end
    for _, obj in ipairs(made) do
        if heldBy(hostPawn, obj) then hostPawn.PickupComponent:Drop(obj, false, true, REPLACED, false) end
    end
    -- What was grabbed goes back by a grab: a pickup takes one bill out of a pile and leaves the rest on the floor.
    if grabbed or #held > 1 then pick:Grab(held) elseif #held == 1 then pick:Pickup(held, 0, true) end
    if pick then pick.PickupEnabledStat.Value, pick.GrabEnabledStat.Value = pickupOn, grabOn end
    -- Nothing made (P57, 04.11: fifteen clicks on a Tier2 tray, nothing out): what the sensor answers and what the host's
    -- own hands hold, which it serves.
    local why = ""
    if #made == 0 then
        pcall(function()
            local can = sensor:CanPickup({ tray:K2_GetRootComponent() })
            why = string.format(" (can: %s, host holds %d)", tostring(can), #heldList(hostPawn.PickupComponent))
        end)
    end
    if #held > 0 then why = why .. ", the host's " .. #held .. " held object(s) put back" end
    util.log("guest took " .. #made .. " object(s) from " .. util.className(counter) .. why)
    giveToGuest(sender, "p", made)
end

net.on("TRAY", function(sender, payload)
    local id = tonumber(payload)
    if id then trayTakeFor(sender, id) end
end)

-- The guest clicked something that the object in its hand combines with (by the host's list, see COMBO). Whatever is in
-- hand afterwards goes to the guest's hand, in place of what it held. A click sent while what replaced the object in its
-- hand was still on its way (clicking bill after bill, the first two make a new stack) goes to what replaced it.
local function combineFor(sender, heldId, targetId)
    local clock, successor = os.clock(), successors[heldId]
    while owned[heldId] ~= sender:GetAddress() and successor and clock - successor.at < SUCCESSOR_LIFETIME do
        heldId, successor = successor.id, successors[successor.id]
    end
    local held, target = objects.hostObject(heldId), objects.hostObject(targetId)
    if not held or not target or owned[heldId] ~= sender:GetAddress() or owned[targetId] or heldBy(hostPawn, target) then
        util.log("guest's combination of " .. heldId .. " with " .. targetId .. " refused: not in its hand, or taken")
        return
    end
    local combined, now, gone = combine(heldId, held, target)
    if not combined then
        util.log("guest's " .. util.className(held) .. " does not combine with " .. util.className(target))
    elseif now then
        handOverNow(sender, "p", { now }, heldId)
    elseif gone then
        -- The held object went into the other one and the hand holds nothing now (two tape rolls joined): the copy in the
        -- guest's hand is let go of there; it stayed in the hand hidden and blocked the next pickup (29.11).
        net.toGuest(sender, "RELEASE", tostring(heldId))
    end
    return combined
end

-- E with what a guest holds on something the two combine into (a roll of tape bands a stack): combined at once, as its
-- click does (see combineFor), and the guest hears the combination's sounds. The game's own way, the held object's
-- context manipulation, runs as a state of the local player's character, the host's: its view played the banding for a
-- second and a half, and the pack fell where the stack was, at the guest's feet. Returns false when the two do not
-- combine, for the manipulation to go the game's way.
function hands.manipulateFor(sender, heldId, targetId)
    local held, target = objects.hostObject(heldId), objects.hostObject(targetId)
    if not held or not target then return false end
    local utils = library("InteractiveObjectUtils")
    local handler, subject = held, target
    if not utils:CanCombineObjects(held, target, {}) then
        if not utils:CanCombineObjects(target, held, {}) then return false end
        handler, subject = target, held
    end
    local sounds = audio.combinationSounds(handler, subject)
    if combineFor(sender, heldId, targetId) then audio.sendCombination(sender, sounds) end
    return true
end

net.on("COMBINE", function(sender, payload)
    local heldId, targetId = payload:match("^(%d+) (%d+)$")
    if heldId then combineFor(sender, tonumber(heldId), tonumber(targetId)) end
end)

net.on("PGRAB", function(sender, payload)
    local id = tonumber(payload)
    if id then takeFor(sender, id, true, false) end
end)

net.on("PPICK", function(sender, payload)
    local id, pickupType = payload:match("^(%d+) (%d+)$")
    if id then takeFor(sender, tonumber(id), false, tonumber(pickupType) == GROUP_PICKUP) end
end)


-- The object left the guest's hands some other way (e.g. into the bag); ignore its late DROP. Its collision
-- is the pool's business from here on.
function hands.forget(id)
    unmarkHeld(id, objects.hostObject(id))
    owned[id], hadCollision[id], handedAt[id] = nil, nil, nil
end

-- Whether a player other than the sender holds the object: another guest, by the record here, or the host's own hands.
function hands.heldByAnother(id, sender)
    if owned[id] and owned[id] ~= sender:GetAddress() then return true end
    local obj = objects.hostObject(id)
    return obj ~= nil and heldBy(hostPawn, obj)
end

-- The guest's game refuses every combination: its replicas are not initialized. So the host tells a guest what the one
-- object in its hand combines with nearby, by the rules here: "heldId id,id,...", or "" when its hands hold nothing or
-- several things. Sent when it changes; right after a handover, in the same tick.
local COMBINE_RADIUS = 350 -- a little beyond the reach of the pickup trace
local sentCombos = {} -- guest controller address -> what it got last

local function combinableNear(pc, hostHeld)
    local heldId = singleHeld(pc:GetAddress())
    local held, pawn = heldId and objects.hostObject(heldId), pc.Pawn
    if not held or not pawn or not pawn:IsValid() then return "" end
    -- A stack in hand grows as it takes bills in: its look goes out every tick, not only in the round.
    objects.refreshVisual(heldId)
    local utils, ids = library("InteractiveObjectUtils"), {}
    for _, near in ipairs(objects.hostNear(pawn:K2_GetActorLocation(), COMBINE_RADIUS)) do
        local obj = near.obj
        if near.id ~= heldId and not owned[near.id] and not hostHeld[obj:GetAddress()] and not obj.bHidden then
            local ok, yes = pcall(function()
                return utils:CanCombineObjects(held, obj, {}) or utils:CanCombineObjects(obj, held, {})
            end)
            if ok and yes then ids[#ids + 1] = near.id end
        end
    end
    table.sort(ids)
    return heldId .. " " .. table.concat(ids, ",")
end

local function sendCombos(guestControllers, pawn)
    if #guestControllers == 0 then
        sentCombos = {}
        return
    end
    local hostHeld, present = {}, {}
    if pawn and pawn:IsValid() then
        pawn.PickupComponent.PickedUpObjects:ForEach(function(key) hostHeld[key:get():GetAddress()] = true end)
    end
    for _, pc in ipairs(guestControllers) do
        local key = pc:GetAddress()
        present[key] = true
        local text = combinableNear(pc, hostHeld)
        if sentCombos[key] ~= text then
            net.toGuest(pc, "COMBO", text)
            sentCombos[key] = text
        end
    end
    for key in pairs(sentCombos) do
        if not present[key] then sentCombos[key] = nil end
    end
end

-- What other guests hold, for each guest. Their replicas hang on nothing there (the host moves them as the holder's hands
-- report), so a grab (F) took them along, only for the host to refuse them. Sent when it changes.
local sentTaken = {} -- guest controller address -> what it got last

local function sendTaken(guestControllers)
    local present = {}
    for _, pc in ipairs(guestControllers) do
        local key = pc:GetAddress()
        present[key] = true
        local ids = {}
        for id, owner in pairs(owned) do
            if owner ~= key then ids[#ids + 1] = id end
        end
        table.sort(ids)
        local text = table.concat(ids, ",")
        if sentTaken[key] ~= text then
            net.toGuest(pc, "TAKEN", text)
            sentTaken[key] = text
        end
    end
    for key in pairs(sentTaken) do
        if not present[key] then sentTaken[key] = nil end
    end
end

-- The guest's game counts no bills in a stack in its hand (W_MoneyCounting): the replica's composition is empty. So the
-- host counts them by the rule of its own counter (measured): a bill counts one, a stack or a pack the bills in it,
-- anything else (coins, a block of packs, a bag) nothing. "count id,id,..." for what a guest holds, sent when it changes.
local BILL_HOLDERS = { BP_MoneyStack_C = true, BP_MoneyPack_C = true }
local sentBills = {} -- guest controller address -> what it got last

local function billCount(obj)
    local name = util.className(obj)
    if name == "BP_MoneyBill_C" then return 1 end
    if not BILL_HOLDERS[name] then return 0 end
    local ok, count = pcall(function() return #obj.CompositionComponent.InnerStates end)
    return ok and count or 0
end

local function sendBills(guestControllers)
    local present = {}
    for _, pc in ipairs(guestControllers) do
        local key = pc:GetAddress()
        present[key] = true
        local count, ids = 0, {}
        for id, owner in pairs(owned) do
            local obj = owner == key and objects.hostObject(id)
            if obj then
                count = count + billCount(obj)
                ids[#ids + 1] = id
            end
        end
        table.sort(ids)
        local text = count .. " " .. table.concat(ids, ",")
        if sentBills[key] ~= text then
            net.toGuest(pc, "BILLS", text)
            sentBills[key] = text
        end
    end
    for key in pairs(sentBills) do
        if not present[key] then sentBills[key] = nil end
    end
end

-- Objects held by a guest that left go back to the host, and so does what a guest's hands did not take in time;
-- the host's hands let go of what a guest holds.
function hands.hostTick(guestControllers, pawn)
    hostPawn = pawn
    local now = os.clock()
    local present = {}
    for _, pc in ipairs(guestControllers) do present[pc:GetAddress()] = pc end
    for id, owner in pairs(owned) do
        local obj = objects.hostObject(id)
        if not present[owner] or (handedAt[id] and now - handedAt[id] > HANDOVER_WAIT) then
            release(id, obj)
        elseif obj and heldBy(pawn, obj) then
            pawn.PickupComponent:Drop(obj, false, false, 0, false)
        end
    end
    for id, successor in pairs(successors) do
        if now - successor.at >= SUCCESSOR_LIFETIME then successors[id] = nil end
    end
    sendCombos(guestControllers, pawn)
    sendBills(guestControllers)
    sendTaken(guestControllers)
end

-- Guest: the host refused the takes, the objects are in someone else's hands.
net.on("DENY", function(pc, payload)
    local pawn = pc.Pawn
    for entry in payload:gmatch("[^;]+") do
        local v = numbers(entry)
        local obj = held[v[1]] and objects.guestObject(v[1])
        held[v[1]] = nil
        if obj then
            if pawn and pawn:IsValid() then pawn.PickupComponent:Drop(obj, false, false, 0, false) end
            pcall(function() obj:SetSimulatePhysics(false) end)
            if #v >= 7 then
                obj:K2_SetActorLocationAndRotation({ X = v[2], Y = v[3], Z = v[4] },
                    { Pitch = v[5], Yaw = v[6], Roll = v[7] }, false, {}, true)
            end
        end
    end
end)

-- Guest: what other guests hold (see sendTaken).
local taken = {}

net.on("TAKEN", function(_, payload)
    taken = {}
    for id in payload:gmatch("%d+") do taken[tonumber(id)] = true end
end)

-- Guest: picking up more than one thing. The guest's replicas are not initialized as game objects nor registered
-- with the object subsystem, so the game refuses to combine what is in hand with anything (a stack) and its grab mode
-- (F) finds nothing. The pickup component still narrows a given list to the view cone (LimitGrab), applies the grab
-- rules (FilterGrab) and grabs it (Grab): the readiness checks are answered from that list and the actions done with it.
local SEARCH_RADIUS = 450
local CHOICE_LIFETIME = 0.15

-- What the host says the one object in hand combines with nearby (see sendCombos).
local combo = { held = nil, ids = {} }

net.on("COMBO", function(_, payload)
    local heldId, list = payload:match("^(%d+) ?(.*)$")
    combo = { held = tonumber(heldId), ids = {} }
    for id in (list or ""):gmatch("%d+") do combo.ids[tonumber(id)] = true end
end)

local function asObjects(list)
    local result = {}
    for _, item in pairs(list or {}) do
        local ok, obj = pcall(function() return item:get() end)
        if not ok or not obj then obj = item end
        if obj:IsValid() then result[#result + 1] = obj end
    end
    return result
end

local function nearbyReplicas(pawn, held)
    local skip, here, list = {}, pawn:K2_GetActorLocation(), {}
    for _, obj in ipairs(held) do skip[obj:GetAddress()] = true end
    for _, obj in ipairs(util.findAll("InteractiveObject")) do
        if not skip[obj:GetAddress()] then
            local l = obj:K2_GetActorLocation()
            local id = objects.guestIdOf(obj)
            if (l.X - here.X) ^ 2 + (l.Y - here.Y) ^ 2 + (l.Z - here.Z) ^ 2 < SEARCH_RADIUS ^ 2 and not obj.bHidden
                and not obj:GetAttachParentActor():IsValid() and id and not taken[id] then
                list[#list + 1] = obj
            end
        end
    end
    return list
end

-- The replica under the crosshair, if the one object in hand (picked up, not grabbed) combines with it: by the host's
-- list for that object, or by the blueprints' rules until the list for it arrives. The game's pickup combines only
-- that way: with something else in hand, or with a bundle, the click takes nothing.
local function combineTarget(pick, held)
    if #held ~= 1 or pick:IsGrabbedAnything() then return nil end
    local heldId = objects.guestIdOf(held[1])
    local actor = partial.aimed(pick:GetOwner().Controller)
    local id = actor and actor:IsValid() and objects.guestIdOf(actor)
    if not heldId or not id or id == heldId then return nil end
    if combo.held == heldId then return combo.ids[id] and actor or nil end
    return looksCombinable(held[1], actor) and actor or nil
end

local choice = { at = -1 }

local function choose(pick)
    local now = os.clock()
    if choice.at > now - CHOICE_LIFETIME then return choice end
    local pawn = pick:GetOwner()
    local held = heldList(pick)
    choice = { at = now, grab = {}, stack = nil, part = nil, tray = nil }
    if not pick:IsCarryingLargeObject() then choice.part = partial.target(pawn.Controller, pick.bGrabEnabled) end
    if not pick.bGrabEnabled then choice.tray = partial.trayTarget(pawn.Controller) end
    choice.stack = combineTarget(pick, held)
    local pool = nearbyReplicas(pawn, held)
    if #pool == 0 then return choice end
    choice.grab = asObjects(pick:FilterGrab(
        asObjects(pick:LimitGrab(pool, pick.DefaultGrabAngleLimits, pick.DefaultGrabDistanceLimit)), false))
    return choice
end

local function isOwnPickup(comp)
    return guestMode and comp:GetOwner():IsLocallyControlled()
end

-- Grabs what the game's own call left out, once that call is over.
local function grabRest(pick, targets)
    if #targets == 0 then return end
    ExecuteInGameThread(function()
        local inHand = {}
        for _, obj in ipairs(heldList(pick)) do inHand[obj:GetAddress()] = true end
        local rest = {}
        for _, obj in ipairs(targets) do
            if obj:IsValid() and not inHand[obj:GetAddress()] then rest[#rest + 1] = obj end
        end
        if #rest > 0 then pick:Grab(rest) end
    end)
end

-- With grab mode on (F held) the click takes everything in the cone; without it the replica under the crosshair that
-- the one object in hand combines with is combined with it by the host (see combineFor; an empty hand picks up on its
-- own). Part of a container or a pile, and what a counting machine's tray holds, is asked of the host, which joins it
-- with what is in hand; returns that replica.
local function act(pick, pickupType)
    choice.at = -1
    local current = choose(pick)
    if current.tray then
        net.toHost(pick:GetOwner().Controller, "TRAY", tostring(current.tray))
        return objects.guestObject(current.tray)
    end
    if current.part then
        local pc = pick:GetOwner().Controller
        if pick.bGrabEnabled then
            net.toHost(pc, "PGRAB", tostring(current.part))
        else
            net.toHost(pc, "PPICK", current.part .. " " .. (pickupType or 0))
        end
        return objects.guestObject(current.part)
    end
    if pick.bGrabEnabled then
        grabRest(pick, current.grab)
    elseif current.stack then
        local inHand = heldList(pick)
        local heldId, targetId = inHand[1] and objects.guestIdOf(inHand[1]), objects.guestIdOf(current.stack)
        if heldId and targetId then net.toHost(pick:GetOwner().Controller, "COMBINE", heldId .. " " .. targetId) end
    end
    return nil
end

local function registerPickupHooks()
    local base = "/Script/CashCleanerSim.PickupCharacterComponent:"
    RegisterHook(base .. "IsReadyToGrab", function() end, function(ctx)
        local pick = ctx:get()
        if not isOwnPickup(pick) then return end
        local current = choose(pick)
        if pick.bGrabEnabled and (current.part or #current.grab > 0) then return true end
    end)
    RegisterHook(base .. "IsReadyToPickUp", function() end, function(ctx)
        local pick = ctx:get()
        if not isOwnPickup(pick) then return end
        local current = choose(pick)
        if current.stack or current.tray or (current.part and not pick.bGrabEnabled) then return true end
    end)
    -- A counting machine's tray hands out through the machine's sensor, which the replica never set up: the game here
    -- would not even try (see coop_partial).
    RegisterHook(base .. "CanPickupBySensor", function() end, function(ctx)
        local pick = ctx:get()
        if isOwnPickup(pick) and choose(pick).tray then return true end
    end)
    RegisterHook(base .. "AutoGrab", function(ctx)
        local pick = ctx:get()
        if isOwnPickup(pick) then act(pick) end
    end)
    -- The game's own pickup would take the whole replica of a pile the host is taking part of.
    local blocked = nil
    RegisterHook(base .. "AutoPickUp", function(ctx, pickupType)
        local pick = ctx:get()
        if not isOwnPickup(pick) then return end
        local part = act(pick, pickupType:get())
        if part and not part.PickupComponent.bPickUpBlocked then
            part.PickupComponent:SetPickupBlocked(true)
            blocked = part
        end
    end, function()
        if blocked and blocked:IsValid() then blocked.PickupComponent:SetPickupBlocked(false) end
        blocked = nil
    end)
end

-- A cart's handle: the replica lacks the cart's handle interaction (registered when it initializes), and the host
-- running the press ran the cart's own handler, which took the host's character, not the guest's (P55, 04.11). The
-- guest's own physics attachment takes it or lets go instead; its hooks below have the host's copy of the guest pull
-- the real cart (P6). Returns whether it did.
local PULL_SOCKET = FName("Handle")

function hands.togglePull(pawn, obj)
    local ok, attachable = pcall(function() return obj.PhysicsAttachComponent:IsValid() end)
    if not ok or not attachable then return false end
    local before = pawn.PhysicsAttachComponent.AttachedObject
    local wasPulling = before:IsValid() and before:GetAddress() == obj:GetAddress()
    ExecuteInGameThread(function() -- after the game's own call
        if not pawn:IsValid() or not obj:IsValid() then return end
        local attach = pawn.PhysicsAttachComponent
        local current = attach.AttachedObject
        local pulling = current:IsValid() and current:GetAddress() == obj:GetAddress()
        if pulling ~= wasPulling then return end -- the game here did it itself
        if pulling then
            attach:DetachObject()
        elseif not current:IsValid() and #heldList(pawn.PickupComponent) == 0 then
            attach:AttachObject(obj, PULL_SOCKET)
        end
    end)
    return true
end

-- Whether what id is the host's object of is in that guest's hands (see coop_actions' AREA).
function hands.inHandsOf(id, sender)
    return owned[id] == sender:GetAddress()
end

-- The guest's own physics attachment holds a kinematic replica that only follows the host, so attaching and
-- letting go are passed to the host.
local function isOwnAttach(comp)
    return guestMode and comp:GetOwner():IsLocallyControlled()
end

function hands.registerHooks()
    registerPickupHooks()
    -- The preview starts carrying the object out at once, not at the next 20 Hz tick.
    RegisterHook("/Script/CashCleanerSim.PickupCharacterComponent:PreviewDrop", function() end, function(ctx)
        if not guestMode then return end
        local owner = ctx:get():GetOwner()
        if owner:IsValid() and owner:IsLocallyControlled() then previewPressed = true end
    end)
    RegisterHook("/Script/CashCleanerSim.PickupCharacterComponent:Aim", function(ctx)
        if isOwnPickup(ctx:get()) then aimStarted = os.clock() end
    end)
    -- Before the game's Throw: what is thrown, how long T was held (AimTime, else since Aim), where the guest looks.
    RegisterHook("/Script/CashCleanerSim.PickupCharacterComponent:Throw", function(ctx)
        local pick = ctx:get()
        if not isOwnPickup(pick) then return end
        local ids = {}
        for _, obj in ipairs(heldList(pick)) do
            local id = objects.guestIdOf(obj)
            if id then ids[id] = true end
        end
        local aim = pick.AimTime
        if (type(aim) ~= "number" or aim <= 0) and aimStarted then aim = os.clock() - aimStarted end
        aimStarted = nil
        local view = pick:GetOwner().Controller.PlayerCameraManager:GetCameraRotation()
        throwing = { ids = ids, deadline = os.clock() + THROW_WINDOW,
            text = string.format("%.2f %.2f %.2f", aim or 0, view.Pitch, view.Yaw) }
    end)
    RegisterHook("/Script/CashCleanerSim.PhysicsAttachCharacterComponent:AttachObject", function(ctx, object, socket)
        local comp = ctx:get()
        if not isOwnAttach(comp) then return end
        local obj = object:get()
        local id = obj:IsValid() and objects.guestIdOf(obj)
        local pc = id and comp:GetOwner().Controller
        if pc and pc:IsValid() then net.toHost(pc, "ATTACH", id .. " " .. socket:get():ToString()) end
    end)
    RegisterHook("/Script/CashCleanerSim.PhysicsAttachCharacterComponent:DetachObject", function(ctx)
        local comp = ctx:get()
        if not isOwnAttach(comp) then return end
        local obj = comp.AttachedObject
        local id = obj:IsValid() and objects.guestIdOf(obj)
        local pc = id and comp:GetOwner().Controller
        if pc and pc:IsValid() then net.toHost(pc, "DETACH", tostring(id)) end
    end)
end

function hands.reset()
    held, owned, hadCollision, carried, previewing, sentMove = {}, {}, {}, {}, false, {}
    wasPreviewing, guestMode, homes, lastHeld, preview, previewPressed = false, false, {}, {}, nil, false
    handedAt, markedHeld, handover, successors, releases = {}, {}, nil, {}, {}
    combo, sentCombos = { held = nil, ids = {} }, {}
    bills, sentBills = nil, {}
    taken, sentTaken = {}, {}
    throwing, aimStarted, probed = nil, nil, {}
end

return hands
