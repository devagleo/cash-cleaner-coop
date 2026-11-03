-- The phone's scanner on the guest. The game picks what to scan by the objects' gameplay tags and counts their money from
-- its object bank; the guest's replicas have neither (that state is the host's), so the guest's scanner found nothing and
-- its window stayed empty. The guest sends the host its view instead (SCAN seq a|p state x y z pitch yaw roll fov aspect
-- quest): a point scan four times a second while the scanner looks around (and the view moved, or a second passed), an
-- area scan when the scan button goes down. The host picks what that view shows the way the game does (checked on the
-- host's own view: 100 of the game's 101 objects): the scan data's tags, on screen, nothing on the scan's trace channel
-- between the camera and the object's center; an object hanging on another counts as the outermost one (a stack in a
-- counting machine's slot as the machine, which is not tagged itself); a point scan takes what its trace hits, a
-- container when something tagged hangs on it. It runs the game's own scan state over
-- them, one of its own that never starts, owned by the guest's character (nothing shows on the host), and sends the
-- result's text back (SCANR seq a|p text). The guest puts it into its scan state and refreshes the result window, which
-- the game redraws from that state. A point result does not replace an area result the guest is still looking at.
local util = require("coop_util")
local net = require("coop_net")
local export = require("coop_export")
local quests = require("coop_quests")

local scanner = {}

local SCAN_CLASS = "/Game/Core/Player/Character/States/BP_CharacterState_Scan.BP_CharacterState_Scan_C"
local SCAN_STATE = "BP_CharacterState_Scan_C"
local OVERLAY_STATE = "BP_CharacterState_ScanOverlay_C"
local INTERACTIVE_CLASS = "/Script/CashCleanerSim.InteractiveObject"
local POINT_REFRESH = 1.0 -- a point scan goes again this often while the view stays (what it looks at can change)
local NEAR = 25 -- a blocking hit this close before an object's center is what the object lies on or in, not a cover
local TINY = { Origin = { X = 0, Y = 0, Z = 0 }, BoxExtent = { X = 1, Y = 1, Z = 1 }, SphereRadius = 1 }
local NO_ROTATION = { X = 0, Y = 0, Z = 0, W = 1 }

local function localController()
    for _, pc in ipairs(util.findAll("PlayerController")) do
        if pc:IsLocalPlayerController() then return pc end
    end
    return nil
end

-- A character's scan state and scanner overlay state, while its scanner is open.
local function scanStates(pawn)
    local scan, overlay
    for _, comp in ipairs(util.findAll("StateCharacterComponent")) do
        if comp:GetOwner():GetAddress() == pawn:GetAddress() then
            comp.states:ForEach(function(_, element)
                local state = element:get()
                local name = state:IsValid() and util.className(state)
                if name == SCAN_STATE then scan = state elseif name == OVERLAY_STATE then overlay = state end
            end)
        end
    end
    if scan then util.keepClassLoaded(scan) end
    if overlay then util.keepClassLoaded(overlay) end
    return scan, overlay
end

-- Host ------------------------------------------------------------------------------------------

local host = { sent = {} } -- guest controller address -> { state = its scan state's token, p = the last point result }

local function trace(world, from, to, channel, ignore)
    local hits = {}
    StaticFindObject("/Script/CashCleanerSim.Default__ProjectUtils"):TraceBounds(hits, world, TINY, from, to, NO_ROTATION,
        { Channel = channel, bTraceComplex = false, bFindInitialOverlaps = false, bUseVisualCenter = false,
            TraceOffset = { X = 0, Y = 0 } }, { ignore }, {})
    for i = 1, #(hits.Hits or {}) do
        local hit = hits.Hits[i]:get()
        if hit.bBlockingHit then
            local comp = hit.Component:Get()
            return hit, comp and comp:IsValid() and comp:GetOwner() or nil
        end
    end
    return nil, nil
end

local function hangsOn(actor, base)
    while actor and actor:IsValid() do
        if actor:GetAddress() == base:GetAddress() then return true end
        actor = actor:GetAttachParentActor()
    end
    return false
end

local function outermost(obj, interactive)
    local parent = obj:GetAttachParentActor()
    while parent and parent:IsValid() and parent:IsA(interactive) do
        obj, parent = parent, parent:GetAttachParentActor()
    end
    return obj
end

local function scannable(obj, tags)
    local holder = obj.GameplayTags
    return holder and holder:IsValid() and holder:HasAny(tags, false)
end

-- A container the game scans for what is in it: a counting machine is not tagged, the stacks in its slots are.
local function holdsScannable(obj, tags, interactive)
    local attached = {}
    obj:GetAttachedActors(attached, true, true)
    for _, element in ipairs(attached) do
        local actor = element:get()
        if actor:IsValid() and actor:IsA(interactive) and scannable(actor, tags) then return true end
    end
    return false
end

local function centerOf(obj)
    local ok, center = pcall(function() return obj:GetCenter() end)
    if ok and center and center.X then return center end
    return obj:K2_GetActorLocation()
end

-- The guest's view: camera, its axes, and a test for a point being on screen (or in the scan's ellipse).
local function viewOf(v, scanType)
    local kml = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
    local rotation = { Pitch = v.pitch, Yaw = v.yaw, Roll = v.roll }
    local F, R, U = kml:GetForwardVector(rotation), kml:GetRightVector(rotation), kml:GetUpVector(rotation)
    local cam = { X = v.x, Y = v.y, Z = v.z }
    local t = math.tan(math.rad(v.fov) / 2)
    -- an ellipse (DA_ScanSystem's: the whole screen) or the whole-screen type, which has no fields
    local ok, all, w, h = pcall(function() return scanType.bAllScreen, scanType.WidthPercent, scanType.HeightPercent end)
    if not ok or type(w) ~= "number" then all, w, h = true, 1, 1 end
    if w > 1 then w, h = w / 100, h / 100 end
    local function onScreen(p)
        local dx, dy, dz = p.X - cam.X, p.Y - cam.Y, p.Z - cam.Z
        local depth = dx * F.X + dy * F.Y + dz * F.Z
        if depth <= 0 then return false end
        local u = 0.5 + 0.5 * (dx * R.X + dy * R.Y + dz * R.Z) / (depth * t)
        local s = 0.5 - 0.5 * (dx * U.X + dy * U.Y + dz * U.Z) / (depth * t / v.aspect)
        if all then return u >= 0 and u <= 1 and s >= 0 and s <= 1 end
        return ((u - 0.5) / (w / 2)) ^ 2 + ((s - 0.5) / (h / 2)) ^ 2 <= 1
    end
    return { cam = cam, F = F, onScreen = onScreen }
end

-- Some corner of the actor's bounds on screen.
local function partOnScreen(obj, view)
    local origin, extent = {}, {}
    obj:GetActorBounds(false, origin, extent, false)
    if not origin.X then return false end
    for _, sx in ipairs({ -1, 1 }) do
        for _, sy in ipairs({ -1, 1 }) do
            for _, sz in ipairs({ -1, 1 }) do
                if view.onScreen({ X = origin.X + sx * extent.X, Y = origin.Y + sy * extent.Y, Z = origin.Z + sz * extent.Z }) then
                    return true
                end
            end
        end
    end
    return false
end

local function pickArea(world, view, context, pawn, interactive)
    -- on screen (its center; a container's, any part: the game took a counting machine just above the screen's edge, but
    -- no loose pack there), and nothing in the way but what it lies on or in, its own container, or what the guest holds
    local function shows(obj, top, anyPart)
        local center = centerOf(obj)
        if not (view.onScreen(center) or anyPart and partOnScreen(obj, view)) then return false end
        local hit, owner = trace(world, view.cam, center, context.TraceChannel, pawn)
        local length = math.sqrt((center.X - view.cam.X) ^ 2 + (center.Y - view.cam.Y) ^ 2 + (center.Z - view.cam.Z) ^ 2)
        return not hit or not owner or hit.Distance >= length - NEAR or hangsOn(owner, top) or hangsOn(owner, pawn)
    end
    local picked, done, containerTried = {}, {}, {}
    for _, obj in ipairs(util.findAll("InteractiveObject")) do
        if obj:IsValid() and not obj.bHidden and scannable(obj, context.TagsToScan) then
            local top = outermost(obj, interactive)
            local key = top:GetAddress()
            if not done[key] then
                -- an object in a container counts as the container; either one in view is enough
                local inView = shows(obj, top, false)
                if not inView and top ~= obj and not containerTried[key] then
                    containerTried[key] = true
                    inView = shows(top, top, true)
                end
                if inView then
                    done[key] = true
                    picked[#picked + 1] = top
                end
            end
        end
    end
    return picked
end

local function pickPoint(world, view, context, pawn, interactive)
    local from, F = view.cam, view.F
    local distance = context.PointScanDistance
    for _ = 1, 4 do
        local to = { X = from.X + F.X * distance, Y = from.Y + F.Y * distance, Z = from.Z + F.Z * distance }
        local hit, owner = trace(world, from, to, context.PointScanTraceChannel, pawn)
        if not hit or not owner then return {} end
        if not hangsOn(owner, pawn) then
            if not owner:IsA(interactive) then return {} end
            local top = outermost(owner, interactive)
            local tags = context.TagsToScan
            if scannable(owner, tags) or scannable(top, tags) or holdsScannable(top, tags, interactive) then return { top } end
            return {}
        end
        -- what the guest holds: look on past it
        local step = hit.Distance + 1
        from = { X = from.X + F.X * step, Y = from.Y + F.Y * step, Z = from.Z + F.Z * step }
        distance = distance - step
        if distance <= 0 then return {} end
    end
    return {}
end

-- The game's scan over these objects, in a scan state of its own owned by the guest's character.
local function resultText(pawn, class, dataText, picked, area, quest)
    local state = StaticConstructObject(class, pawn)
    util.keepClassLoaded(state)
    state.Character = pawn
    if quest then state.TrackingQuest = quest end
    export.import(state, "ScanData", dataText)
    state.bAreaScan = area
    state:CreateRecommendations()
    for i, obj in ipairs(picked) do state.FoundObjects[i] = obj end
    for _, obj in ipairs(picked) do state:ProcessObject(obj) end
    state:OnScanCompleted()
    return export.value(class:Reflection():GetProperty("ScanResult"), state.ScanResult)
end

net.on("SCAN", function(sender, payload)
    local seq, mode, token, numbers, questId = payload:match("^(%d+) ([ap]) (%S+) (.+) (%S+)$")
    if not seq then return end
    local v = {}
    for _, key in ipairs({ "x", "y", "z", "pitch", "yaw", "roll", "fov", "aspect" }) do
        local value
        value, numbers = numbers:match("^(%S+) ?(.*)$")
        v[key] = tonumber(value)
        if not v[key] then return end
    end
    local pawn, world = sender.Pawn, sender:GetWorld()
    if not pawn or not pawn:IsValid() then return end
    local class = util.loadObject(SCAN_CLASS)
    if not class:IsValid() then return end
    local cdo = class:GetCDO()
    util.keepClassLoaded(cdo)
    local dataText = export.value(class:Reflection():GetProperty("ScanData"), cdo.ScanData)
    local data = util.loadObject(dataText:sub(2, -2))
    if not data:IsValid() then return end
    local context = data.Context
    local interactive = StaticFindObject(INTERACTIVE_CLASS)
    local view = viewOf(v, context.ScanType)
    local area = mode == "a"
    local picked = area and pickArea(world, view, context, pawn, interactive) or pickPoint(world, view, context, pawn, interactive)
    local quest = quests.hostQuest(world, questId ~= "-" and questId or nil)
    local text = resultText(pawn, class, dataText, picked, area, quest)
    -- By the controller's address, checked by its name: a guest joining later can get the memory of one gone.
    local key, name = sender:GetAddress(), sender:GetFName():ToString()
    local sent = host.sent[key]
    if not sent or sent.state ~= token or sent.name ~= name then
        sent = { state = token, name = name }
        host.sent[key] = sent
    end
    if area then
        sent.p = nil -- the next point result goes again: the area result is the one the guest's window holds then
    elseif sent.p == text then
        return
    else
        sent.p = text
    end
    net.toGuest(sender, "SCANR", seq .. " " .. mode .. " " .. text)
end)

-- Guest -----------------------------------------------------------------------------------------

local guest = { seq = 0, view = nil, nextPoint = 0, pointApplied = 0, hooked = false, nextHookLook = 0 }
local guestMode = false

function scanner.setGuest(isGuest)
    guestMode = isGuest
end

local function viewNow(pc)
    local cm = pc.PlayerCameraManager
    local cam, rot = cm:GetCameraLocation(), cm:GetCameraRotation()
    local size = StaticFindObject("/Script/UMG.Default__WidgetLayoutLibrary"):GetViewportSize(pc)
    return { x = cam.X, y = cam.Y, z = cam.Z, pitch = rot.Pitch, yaw = rot.Yaw, roll = rot.Roll, fov = cm:GetFOVAngle(),
        aspect = size.Y > 0 and size.X / size.Y or 16 / 9 }
end

local function moved(a, b)
    if not a or not b then return true end
    local function angle(x, y) return math.abs((x - y + 180) % 360 - 180) end
    return math.abs(a.x - b.x) > 2 or math.abs(a.y - b.y) > 2 or math.abs(a.z - b.z) > 2 or angle(a.pitch, b.pitch) > 0.5
        or angle(a.yaw, b.yaw) > 0.5 or math.abs(a.fov - b.fov) > 0.5
end

local function request(pc, mode, scan, v)
    guest.seq = guest.seq + 1
    local quest = scan.TrackingQuest
    local questId = quest and quest:IsValid() and quests.idOf(quest) or "-"
    net.toHost(pc, "SCAN", string.format("%d %s %d %.1f %.1f %.1f %.2f %.2f %.2f %.2f %.4f %s", guest.seq, mode,
        scan:GetAddress() % 1000000007, v.x, v.y, v.z, v.pitch, v.yaw, v.roll, v.fov, v.aspect, questId))
end

-- The scan button starts an area scan (its blueprint, so it is hooked once the scanner has been opened).
local function hookScanButton(overlay)
    guest.hooked = true
    local ok, err = pcall(RegisterHook, util.pathOf(overlay:GetClass()) .. ":ScanPressed", function()
        if not guestMode then return end
        local pc = localController()
        local scan = pc and pc.Pawn and pc.Pawn:IsValid() and scanStates(pc.Pawn)
        if scan then request(pc, "a", scan, viewNow(pc)) end
    end)
    if not ok then util.log("scan button not hooked: " .. tostring(err)) end
end

function scanner.guestTick(now)
    local pc = localController()
    local pawn = pc and pc.Pawn
    if not pawn or not pawn:IsValid() then return end
    local scan, overlay = scanStates(pawn)
    if not scan or not overlay then
        guest.view = nil
        return
    end
    if not guest.hooked and now >= guest.nextHookLook then
        guest.nextHookLook = now + 5.0
        hookScanButton(overlay)
    end
    local widget = overlay.ScanOverlay
    if not widget or not widget:IsValid() then return end
    util.keepClassLoaded(widget)
    if widget.bArea then return end -- an area scan or its result is on screen
    local v = viewNow(pc)
    if moved(v, guest.view) or now >= guest.nextPoint then
        guest.view, guest.nextPoint = v, now + POINT_REFRESH
        request(pc, "p", scan, v)
    end
end

net.on("SCANR", function(_, payload)
    local seq, mode, text = payload:match("^(%d+) ([ap]) (.*)$")
    seq = tonumber(seq)
    if not seq then return end
    local pc = localController()
    if not pc or not pc.Pawn or not pc.Pawn:IsValid() then return end
    local scan, overlay = scanStates(pc.Pawn)
    local widget = overlay and overlay.ScanOverlay
    if not scan or not widget or not widget:IsValid() then return end
    util.keepClassLoaded(widget)
    -- a point result after a newer one, or while an area result shows; an area result after the scan was let go of
    if mode == "p" and (seq < guest.pointApplied or widget.bArea) then return end
    if mode == "a" and not widget.bArea then return end
    if mode == "p" then guest.pointApplied = seq end
    export.import(scan, "ScanResult", text)
    local window = widget.ScanObjectsResult
    if window and window:IsValid() then
        util.keepClassLoaded(window)
        window:SetScanResult(scan.ScanResult, window.bShowQuestInfo, mode == "a")
    end
end)

function scanner.reset()
    host.sent = {}
    guest.seq, guest.view, guest.nextPoint, guest.pointApplied = 0, nil, 0, 0
end

return scanner
