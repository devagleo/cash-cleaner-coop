-- Machines: washers, dryers and counting machines work on the host. The guest's replicas are empty and get none of
-- the host's machine state (it lives in blueprint fields and components that do not replicate), so they showed a
-- closed door, a still drum and a blank screen whatever the host's machine did. The host reads each machine's state
-- and sends it when it changes; the guest drives its replica with the machine's own blueprint functions, so that the
-- animation, the sound and the timer come from the game.
-- Washers and dryers: the door, the mode (the length of a cycle) and the cycle itself. The replica runs its own cycle,
-- started when the host's starts, with its timers moved to the host's time into the cycle, and stopped when the
-- host's stops. Counting machines: counts, money, settings and tape go into the replica's fields and its screen and
-- buttons are redrawn; counting on and off turns its rollers and plays its sounds. Light switches: the switch's own
-- event sets the handle, the indicator and the lamps it drives (the replica never ran its setup: its handle stood at
-- 0, neither on nor off).
-- Big washers run their own cycle the same way (the replica's start takes a share of coins and detergent of its own;
-- the host's balance and detergent are put back), with the door, the mode, the coins and the detergent. Furnaces: the
-- lever, the heating and each fire and smoke effect as the host's show them, and the fire's light; the furnace's own
-- cycle would burn the replicas inside. Conveyors: on or off, the belt's rollers turning; the replica moves nothing on
-- its belt itself (the host's objects move there); their computer's monitor as the host's game sets it. Pneumatic mail:
-- whether the system works, the door, a flight and the device's own capsule (the one that flies is the host's,
-- replicated). The money pig it feeds: its money and goal on its counters. UV lamps, the big one and the hand lamp: on
-- or off, and a lit one lights up the UV ink here as on the host (see shineLamp); switched with the lamp in the guest's
-- hands, the host's lamp is switched too.
-- The guest's own presses on these machines do nothing locally (see coop_actions): the host acts on them, and the
-- result comes back here.
local util = require("coop_util")
local net = require("coop_net")
local objects = require("coop_objects")
local export = require("coop_export")

local machines = {}

local SCAN_INTERVAL = 2.0 -- machines rarely come and go; between scans the host only reads the ones it found
local DOOR_SPEED = 1.0
local DOOR_SPEED_INSTANT = 100.0
local ELAPSED_TOLERANCE = 1.0 -- seconds the replica's cycle may run apart from the host's
local MODE_PRESSES = 4 -- the mode knob steps through the modes; at most this many presses to reach the host's

local CYCLE = {
    BP_Washer_C = {
        button = "SM_WasherButton", knob = "SM_WasherRotator", timers = { "DurationTimerId", "AlmostTimerId" },
        isOpen = function(obj) return not obj.ContainerObject.bClosed end,
        setOpen = function(obj, open) obj.ContainerObject.bClosed = not open end,
    },
    BP_Dryer_C = {
        button = "SM_DryerButton", knob = "SM_DryerRotator", timers = { "DurationTimerId", "SlowdownTimerId" },
        -- the money it flies while it blows: bills of what it blows, which the replica's own cycle finds none of, and
        -- how many fly (an int of the effect's)
        money = "Niagara", moneyCount = FName("MaxBills"),
        isOpen = function(obj) return obj.bOpened end,
        setOpen = function(obj, open) obj.bOpened = open end,
    },
}

local COUNTER_TIER1 = {
    fields = { "IncomingBillsCount", "OutgoingBillsCount", "CountingBillsCount", "OutgoingMoneyValue", "CountSettingIndex",
        "DenominationSettingIndex", "bMaxTriggered", "bCountSettingTriggered" },
    redraw = { "UpdateCountAndMoneyOnTheScreen", "UpdateButtons", "RedrawButtonWidgets" },
    -- The screen: the count it shows stays at the last count after the tray is emptied, while the replica's redraw counts
    -- what the tray holds, so the host's number is sent too; and the denomination looked for.
    screen = "Widget",
}
local COUNTER_TIER2 = {
    fields = { "bEnabled", "bWarningVisible", "IncomingBillsCount", "OutgoingBillsCount", "CountingBillsCount",
        "OutgoingMoneyValue", "OutgoingMoneyCount", "CountSettingIndex", "DenominationSettingIndex", "FilterFakeBillsOn" },
    tape = true,
    redraw = { "Update Countand Moneyonthe Screen", "UpdateButtons", "RedrawButtonWidgets", "UpdateTapeVisual",
        "UpdateFakeFilterSwitcherState" },
    -- The denomination looked for, on the screen as on the small machine's; the count it redraws from its fields.
    denominationScreen = "Widget",
}
-- Three slots: settings and totals are arrays.
local COUNTER_TIER3 = {
    fields = { "bEnabled", "bWarningVisible", "IncomingBillsCount", "CountingBillsCount", "FilterFakeBillsOn" },
    arrays = { "CountSettingIndex", "DenominationSettingIndex", "CurrencySettingsIndex", "OutgoingMoneyValue",
        "OutgoingMoneyCount" },
    tape = true,
    redraw = { "UpdateCountAndMoneyOnTheScreen", "RefreshDisplays", "UpdateButtons", "RedrawButtonWidgets",
        "UpdateTapeVisual", "UpdateFakeFilterSwitcherState" },
    currencySlots = 3, -- each slot counts a currency of its own (see applyCounter)
}
local COUNTERS = {
    BP_MoneyCounter_C = COUNTER_TIER1,
    BP_MoneyCounterTier2_C = COUNTER_TIER2,
    BP_MoneyCounterTier2_Euro_C = COUNTER_TIER2,
    BP_MoneyCounterTier2_Pounds_C = COUNTER_TIER2,
    BP_MoneyCounterTier2_Yen_C = COUNTER_TIER2,
    BP_MoneyCounterTier3_C = COUNTER_TIER3,
}

local SWITCHES = { BP_StorageSwitcher_C = true }

local BIG_WASHERS = { BP_BigWasher_C = true }
local BIG_WASHER_TIMERS = { "DurationTimerId", "AlmostTimerId", "LateStageTimerId", "FoamAddTimerId" }
-- Coins and detergent enough for the replica's own start: the host's are what is left after it paid.
local BIG_WASHER_FUNDS = "(Value=100000,SubValue=0)"
local BIG_WASHER_DETERGENT = '(((TagName="Object.Property.Detergent.A"),99),((TagName="Object.Property.Detergent.B"),99),'
    .. '((TagName="Object.Property.Detergent.C"),99))'
local FURNACES = { BP_Furnace_C = true }
local CONVEYORS = { BP_Conveyor_C = true }
local MAILS = { BP_PneumaticMail_C = true }
local LAMPS = { BP_UVLamp_Big_C = true, BP_UVLamp_C = true }
-- A button, whose press goes to the host, and the monitor above it (see computerState).
local CONSOLES = { BP_ConveyorComputer_C = true }
-- An area's unlock computer (P48): its screen says what the area needs and costs, filled when the computer initializes,
-- which the replica never does (it showed the widget's placeholders). The host's texts are shown instead, with the
-- colors the host's screen gave them, its panels and icons (green: enough, red: not); the "requirements" and "cost"
-- labels are the widget's own.
local UNLOCKERS = { BP_UnlockComputer_C = true }
local UNLOCK_SCREEN = { { "Header", "text" }, { "Reputation", "text" }, { "Crypto", "text" },
    { "RequirementsBorder", "panel" }, { "CostBorder", "panel" }, { "ReputationIcon", "icon" }, { "CryptoIcon", "icon" } }
-- A mesh of each machine without a button on it: a press of the guest's goes there instead (see inertComponent).
local INERT_PARTS = { BP_BigWasher_C = "base", BP_Furnace_C = "RootFurnaceMesh", BP_Conveyor_C = "SM_Conveyor",
    BP_ConveyorComputer_C = "SM_ConveerComputer", BP_PneumaticMail_C = "SM_MailCorpus", BP_UVLamp_Big_C = "StaticMesh",
    BP_UnlockComputer_C = "Mesh" }
-- The money pig the pneumatic mail feeds: its money and goal (P49).
local PIGS = { BP_MoneyPig_C = true }
local CAPSULE_UPDATE_FREQUENCY = 60 -- the flying capsule crosses the room in seconds

local function isMachine(class)
    return CYCLE[class] or COUNTERS[class] or SWITCHES[class] or BIG_WASHERS[class] or FURNACES[class] or CONVEYORS[class]
        or MAILS[class] or LAMPS[class] or CONSOLES[class] or PIGS[class] or UNLOCKERS[class]
end

local niagaraClass = nil

local function niagaraComponents(obj)
    niagaraClass = niagaraClass or StaticFindObject("/Script/Niagara.NiagaraComponent")
    local list = {}
    for _, element in ipairs(obj:K2_GetComponentsByClass(niagaraClass) or {}) do
        local ok, comp = pcall(function() return element:get() end)
        if not ok then comp = element end
        if comp:IsValid() then list[#list + 1] = comp end
    end
    return list
end

-- Seconds into a timer and its length, if it runs.
local function timerElapsed(ts, id)
    if not ts:IsTimerValid(id) then return nil end
    local elapsed, rate = {}, {}
    ts:CheckTimer(id, elapsed, rate)
    return elapsed.ElapsedTime, rate.Rate
end

local function setText(owner, propertyName, text)
    local property = owner:Reflection():GetProperty(propertyName)
    property:ImportText(text, property:ContainerPtrToValuePtr(owner), 0, owner)
end

-- Host ------------------------------------------------------------------------------------------

local host = { sent = {}, list = {}, nextScan = 0, interactions = {}, sentInteractions = {}, monitors = {} }

-- "open,running,elapsed,length", for a dryer "|bills it flies" (see util.denominations)
local function cycleState(obj, kind, ts)
    local running = obj.bRunning
    local elapsed = running and timerElapsed(ts, obj.DurationTimerId) or 0
    local state = string.format("%d,%d,%.1f,%.0f", kind.isOpen(obj) and 1 or 0, running and 1 or 0, elapsed, obj.Duration)
    if kind.money then
        local ok, bills = pcall(function() return util.denominations(obj[kind.money]) end)
        state = state .. "|" .. (ok and bills or "")
    end
    return state
end

-- "counting;field;...;array;...;uses", arrays as "a,b,c"
local function counterState(obj, kind)
    local values = { obj.bCounting and "1" or "0" }
    for _, name in ipairs(kind.fields) do
        local value = obj[name]
        if type(value) == "boolean" then value = value and 1 or 0 end
        values[#values + 1] = tostring(value)
    end
    for _, name in ipairs(kind.arrays or {}) do
        local array, items = obj[name], {}
        for i = 1, #array do items[i] = tostring(array[i]) end
        values[#values + 1] = table.concat(items, ",")
    end
    if kind.tape then values[#values + 1] = tostring(obj.ConsumableObject.usesLeft) end
    if kind.screen then
        local text = obj[kind.screen]:GetUserWidgetObject().Count:GetText():ToString()
        values[#values + 1] = text:gsub("%D", "")
    end
    return table.concat(values, ";")
end

-- "on,broken"
local function switchState(obj)
    return string.format("%d,%d", obj.SwitchIsOn and 1 or 0, obj.IsBroken and 1 or 0)
end

-- "open,running,elapsed,length,mode|balance|detergent", the last two as ImportText reads them
local function bigWasherState(obj, ts)
    local running = obj.bRunning
    local elapsed, length = 0, 0
    if running then
        local e, l = timerElapsed(ts, obj.DurationTimerId)
        elapsed, length = e or 0, l or 0
    end
    local reflection = obj:GetClass():Reflection()
    return string.format("%d,%d,%.1f,%.0f,%d|%s|%s", obj.ContainerObject.bClosed and 0 or 1, running and 1 or 0, elapsed, length,
        obj.WashingMode, export.value(reflection:GetProperty("Balance"), obj.Balance),
        export.value(reflection:GetProperty("FilledDetergent"), obj.FilledDetergent))
end

-- "lever,heating,light|effect=0/1,..."
local function furnaceState(obj)
    local effects = {}
    for _, comp in ipairs(niagaraComponents(obj)) do
        effects[#effects + 1] = comp:GetFName():ToString() .. "=" .. (comp:IsActive() and 1 or 0)
    end
    table.sort(effects)
    -- blueprint components read by name (see util.keepClassLoaded)
    util.keepClassLoaded(obj.Lever)
    util.keepClassLoaded(obj.FurnaceHeatingVolume)
    return string.format("%d,%d,%d|%s", obj.Lever.bActivated and 1 or 0, obj.FurnaceHeatingVolume.bActive and 1 or 0,
        math.floor(obj.SpotFireLight.Intensity / 10 + 0.5) * 10, table.concat(effects, ","))
end

-- "active,coefficient": the coefficient turns the rollers (see machines.spinTick)
local function conveyorState(obj)
    return string.format("%d,%.2f", obj.bActive and 1 or 0, obj.MoveObjectsCoef)
end

-- "system,closed,running,capsule shown,cap shown"
local function mailState(obj)
    return string.format("%d,%d,%d,%d,%d", obj.IsSystemActive and 1 or 0, obj.ContainerObject.bClosed and 1 or 0,
        obj.bRunning and 1 or 0, obj.SM_MailCapsule:IsVisible() and 1 or 0, obj.SM_MailCapsuleCap:IsVisible() and 1 or 0)
end

-- The capsule that carries the money up the tube is a plain actor the mail spawns for each flight, not an interactive
-- object: coop_objects never replicated it and the guest saw nothing leave (P49). Replicated while it flies, the guest
-- sees the host's capsule, and loses it when the host's game destroys it.
local function shareCapsule(obj)
    local capsule = obj.TravelingCapsule
    if not capsule:IsValid() then return end
    util.keepClassLoaded(capsule) -- read and written by name
    if capsule.bReplicates then return end
    capsule.bAlwaysRelevant = true
    capsule.NetUpdateFrequency = CAPSULE_UPDATE_FREQUENCY
    capsule:SetReplicates(true)
    capsule:SetReplicateMovement(true)
    capsule:ForceNetUpdate()
end

-- "money,goal"
local function pigState(obj)
    return string.format("%d,%d", obj.CurrentMoneyAmount, obj.MoneyGoal)
end

local function monitorOf(computer)
    local widget = computer.Widget:GetUserWidgetObject()
    if not widget or not widget:IsValid() then return nil end
    util.keepClassLoaded(widget) -- its Switcher is read by name
    return widget
end

-- "pushed,calls,page": the monitor's last SetPushed, how many the host's game made (see hookMonitor), the page shown
local function computerState(obj, id)
    local widget = monitorOf(obj)
    if not widget then error("no monitor widget") end
    local m = host.monitors[id]
    return string.format("%d,%d,%d", m and m.pushed and 1 or 0, m and m.calls or 0, widget.Switcher:GetActiveWidgetIndex())
end

local function lampState(obj)
    return obj.bLightEnabled and "1" or "0"
end

local function unlockScreenOf(computer)
    local widget = computer.Widget:GetUserWidgetObject()
    if not widget or not widget:IsValid() then return nil end
    util.keepClassLoaded(widget) -- its texts are read by name
    return widget
end

local function colorText(c)
    return string.format("%.3f,%.3f,%.3f,%.3f", c.R, c.G, c.B, c.A)
end

local function linearColor(text)
    local r, g, b, a = text:match("^([^,|]+),([^,|]+),([^,|]+),([^,|]+)$")
    return r and { R = tonumber(r), G = tonumber(g), B = tonumber(b), A = tonumber(a) } or nil
end

-- One part per UNLOCK_SCREEN element, tab-separated: a text "text|r,g,b,a" (a line break goes as \r), a panel
-- "r,g,b,a|visibility", an icon "r,g,b,a".
local function unlockScreenState(obj)
    local widget = unlockScreenOf(obj)
    if not widget then error("no screen widget") end
    local parts = {}
    for _, element in ipairs(UNLOCK_SCREEN) do
        local part, kind = widget[element[1]], element[2]
        if kind == "text" then
            local text = part:GetText():ToString():gsub("\n", "\r")
            parts[#parts + 1] = text .. "|" .. colorText(part.ColorAndOpacity.SpecifiedColor)
        elseif kind == "panel" then
            parts[#parts + 1] = colorText(part.BrushColor) .. "|" .. part:GetVisibility()
        else
            parts[#parts + 1] = colorText(part.ColorAndOpacity)
        end
    end
    return table.concat(parts, "\t")
end

-- "ID:component,component/pickup component,...;..." of the button interactions a machine registered (see the guest side).
local function interactionsText(obj)
    local pinpoint = obj.PinpointInteractionComponent
    if not pinpoint:IsValid() then return "" end
    local function names(array)
        local list = {}
        array:ForEach(function(_, element)
            local comp = element:get()
            if comp:IsValid() then list[#list + 1] = comp:GetFName():ToString() end
        end)
        return table.concat(list, ",")
    end
    local entries = {}
    pinpoint.Interactions:ForEach(function(key, value)
        local data = value:get()
        entries[#entries + 1] = key:get():ToString() .. ":" .. names(data.InteractionComponents) .. "/"
            .. names(data.PickupComponents)
    end)
    table.sort(entries)
    return table.concat(entries, ";")
end

local function scan(world)
    host.list = {}
    local sub = util.findInWorld("InteractiveObjectSubsystem", world)
    if not sub then return end
    sub.ObjectsList:ForEach(function(_, element)
        local obj = element:get()
        if not obj:IsValid() then return end
        local class = util.className(obj)
        if isMachine(class) then
            host.list[#host.list + 1] = { path = util.pathOf(obj), address = obj:GetAddress(), class = class }
        end
    end)
end

local function currentStates(world, now)
    if now >= host.nextScan then
        host.nextScan = now + SCAN_INTERVAL
        scan(world)
    end
    local ts = util.findInWorld("LucidTimeSubsystem", world)
    local states = {}
    if not ts then return states end
    for _, ref in ipairs(host.list) do
        local obj = util.resolve(ref.path, ref.address)
        local id = obj and objects.hostIdOf(obj)
        if id then
            local class = ref.class
            local cycle = CYCLE[class]
            local ok, state
            if cycle then
                ok, state = pcall(cycleState, obj, cycle, ts)
            elseif SWITCHES[class] then
                ok, state = pcall(switchState, obj)
            elseif COUNTERS[class] then
                ok, state = pcall(counterState, obj, COUNTERS[class])
            elseif BIG_WASHERS[class] then
                ok, state = pcall(bigWasherState, obj, ts)
            elseif FURNACES[class] then
                ok, state = pcall(furnaceState, obj)
            elseif CONVEYORS[class] then
                ok, state = pcall(conveyorState, obj)
            elseif MAILS[class] then
                ok, state = pcall(mailState, obj)
                pcall(shareCapsule, obj)
            elseif LAMPS[class] then
                ok, state = pcall(lampState, obj)
            elseif PIGS[class] then
                ok, state = pcall(pigState, obj)
            elseif CONSOLES[class] then
                ok, state = pcall(computerState, obj, id)
            elseif UNLOCKERS[class] then
                ok, state = pcall(unlockScreenState, obj)
            else
                ok = false
            end
            if ok then states[id] = state end
            if not host.interactions[id] then
                local okText, text = pcall(interactionsText, obj)
                host.interactions[id] = okText and text or ""
            end
        end
    end
    return states
end

-- The monitor changes only through its own SetPushed (it has no other event, animation or tick), which the computer
-- makes; nobody makes it on the replica (P50). Recorded on the host, made again on the guest. The class stays loaded,
-- and the hook with it.
local monitorHooked, nextMonitorLook = false, 0

local function hookMonitor()
    local computer = util.findAll("BP_ConveyorComputer_C")[1]
    local widget = computer and monitorOf(computer)
    if not widget then return end
    monitorHooked = true
    local ok, err = pcall(RegisterHook, util.pathOf(widget:GetClass()) .. ":SetPushed", function(ctx, pushed)
        local self = ctx:get()
        for _, ref in ipairs(host.list) do
            local obj = CONSOLES[ref.class] and util.resolve(ref.path, ref.address)
            local mine = obj and monitorOf(obj)
            local id = mine and mine:GetAddress() == self:GetAddress() and objects.hostIdOf(obj)
            if id then
                local last = host.monitors[id]
                host.monitors[id] = { pushed = pushed:get() == true, calls = (last and last.calls or 0) + 1 }
                util.trace("conveyor monitor SetPushed " .. tostring(pushed:get()))
            end
        end
    end)
    if not ok then util.log("conveyor monitor not hooked: " .. tostring(err)) end
end

function machines.hostTick(world, guestControllers, now)
    if not monitorHooked and now >= nextMonitorLook then
        nextMonitorLook = now + 5.0
        pcall(hookMonitor)
    end
    local states = currentStates(world, now)
    local present = {}
    for _, pc in ipairs(guestControllers) do
        local key = pc:GetAddress()
        present[key] = true
        local sent = host.sent[key] or {}
        host.sent[key] = sent
        local entries = {}
        for id, state in pairs(states) do
            if sent[id] ~= state then
                entries[#entries + 1] = id .. "=" .. state
                sent[id] = state
            end
        end
        if #entries > 0 then net.toGuestBatched(pc, "MS", entries, "\n") end
        local sentInteractions = host.sentInteractions[key] or {}
        host.sentInteractions[key] = sentInteractions
        local registered = {}
        for id, text in pairs(host.interactions) do
            if text ~= "" and not sentInteractions[id] then
                registered[#registered + 1] = id .. "=" .. text
                sentInteractions[id] = true
            end
        end
        if #registered > 0 then net.toGuestBatched(pc, "PI", registered, "\n") end
    end
    for key in pairs(host.sent) do
        if not present[key] then host.sent[key], host.sentInteractions[key] = nil, nil end
    end
end

-- A UV lamp the guest switched in its hands (see the guest's hook).
net.on("LAMP", function(_, payload)
    local id, on = payload:match("^(%d+) ([01])$")
    local obj = id and objects.hostObject(tonumber(id))
    if obj and LAMPS[util.className(obj)] then
        obj:SetLightEnabled(on == "1")
        util.log("guest switched " .. util.className(obj) .. (on == "1" and " on" or " off"))
    end
end)

-- Guest -----------------------------------------------------------------------------------------

-- id -> { state = the host's state, at = when it came }; id -> what the replica was given; ids whose state the replica
-- has not been given yet (its replica was not bound when it came) -> since when; id -> the host's button interactions
-- not given to the replica yet
local guest = { desired = {}, records = {}, dirty = {}, interactions = {}, belts = {} } -- belts: id -> running replica
local UNBOUND_REPORT = 10.0 -- a state that finds no replica this long goes into the log, once

local primitiveClass = nil

local function componentOf(obj, name)
    local ok, comp = pcall(function() return obj[name] end)
    if ok and type(comp) == "userdata" and comp:IsValid() then return comp end
    primitiveClass = primitiveClass or StaticFindObject("/Script/Engine.PrimitiveComponent")
    for _, element in ipairs(obj:K2_GetComponentsByClass(primitiveClass) or {}) do
        local okGet, candidate = pcall(function() return element:get() end)
        if not okGet then candidate = element end
        if candidate:IsValid() and candidate:GetFName():ToString() == name then return candidate end
    end
    return nil
end

-- A machine registers its buttons with its pinpoint interaction component when it initializes, which the replicas never
-- do: the guest's game found nothing to press on the small counting machine (its START did nothing). The replica gets
-- the interactions it lacks from the host's list; a press still only goes to the host (see coop_actions).
local function registerInteractions(obj, text)
    local pinpoint = obj.PinpointInteractionComponent
    if not pinpoint:IsValid() then return end
    local have, added = {}, {}
    pinpoint.Interactions:ForEach(function(key) have[key:get():ToString()] = true end)
    for id, interact, pickup in text:gmatch("([^:;]+):([^/;]*)/([^;]*)") do
        if not have[id] then
            for _, group in ipairs({ { names = interact, pickup = false }, { names = pickup, pickup = true } }) do
                local comps = {}
                for name in group.names:gmatch("[^,]+") do comps[#comps + 1] = componentOf(obj, name) end
                if #comps > 0 then pinpoint:RegisterInteraction(FName(id), comps, group.pickup) end
            end
            added[#added + 1] = id
        end
    end
    if #added > 0 then util.log("gave " .. util.className(obj) .. " its buttons " .. table.concat(added, ", ")) end
end

local function applyInteractions()
    for id, text in pairs(guest.interactions) do
        local obj = objects.guestObject(id)
        if obj then
            local ok, err = pcall(registerInteractions, obj, text)
            if not ok then util.log("machine " .. id .. " buttons: " .. tostring(err)) end
            guest.interactions[id] = nil
        end
    end
end

net.on("PI", function(_, payload)
    for id, text in payload:gmatch("(%d+)=([^\n]*)") do guest.interactions[tonumber(id)] = text end
    applyInteractions()
end)

local function syncElapsed(obj, kind, elapsed, ts)
    local mine = timerElapsed(ts, obj.DurationTimerId)
    if not mine or math.abs(mine - elapsed) <= ELAPSED_TOLERANCE then return end
    for _, name in ipairs(kind.timers) do
        local id = obj[name]
        local _, rate = timerElapsed(ts, id)
        if rate then ts:ForceTimer(id, math.max(rate - elapsed, 0.01)) end
    end
end

local function applyCycle(obj, kind, desired, record, ts, now)
    local open, running, elapsed, length, bills = desired.state:match("^(%d),(%d),([%d%.]+),(%d+)|?(.*)$")
    if not open then return end
    open, running, length = open == "1", running == "1", tonumber(length)
    elapsed = tonumber(elapsed) + (now - desired.at)
    -- The drum, the timer and the speakers run in the blueprint's tick, which the replica never got.
    if record.open == nil then obj:SetActorTickEnabled(true) end

    -- The replica's door starts closed.
    if open ~= (record.open or false) then
        local speed = record.open == nil and DOOR_SPEED_INSTANT or DOOR_SPEED
        if open then obj:OpenDoor(speed) else obj:CloseDoor(speed) end
    end
    if record.open ~= open then kind.setOpen(obj, open) end
    record.open = open

    if record.length ~= length and not obj.bRunning then
        local knob = obj[kind.knob]
        for _ = 1, MODE_PRESSES do
            if math.abs(obj.Duration - length) < 0.5 then break end
            obj.PinpointInteractionObject:Interact(knob)
        end
    end
    record.length = length

    if running and not record.running then
        if not obj.bRunning then obj.PinpointInteractionObject:Interact(obj[kind.button]) end
    elseif not running and record.running ~= false and obj.bRunning then
        ts:StopTimersByCallbackTarget(obj)
        obj:OnDurationEnded()
    end
    record.running = running
    if running and obj.bRunning then syncElapsed(obj, kind, elapsed, ts) end
    -- Every state of a running cycle (it comes every tick): the replica's own start set its money to none, maybe after.
    if kind.money and running and obj.bRunning then util.showDenominations(obj[kind.money], bills, kind.moneyCount) end
end

local function applyCounter(obj, kind, desired, record)
    local state = desired.state
    if record.state == state then return end
    local values = {}
    for value in (state .. ";"):gmatch("([^;]*);") do values[#values + 1] = value end
    local counting = values[1] == "1"
    if counting ~= (record.counting or false) then
        if counting then
            obj:StartRotation()
            obj:PlayStartCountingSound()
        else
            obj:StopRotation()
            obj:PlayStopCountingSound()
        end
    end
    record.counting = counting
    obj.bCounting = counting
    local i = 2
    for _, name in ipairs(kind.fields) do
        if type(obj[name]) == "boolean" then obj[name] = values[i] == "1" else obj[name] = tonumber(values[i]) end
        i = i + 1
    end
    for _, name in ipairs(kind.arrays or {}) do
        setText(obj, name, "(" .. values[i] .. ")")
        i = i + 1
    end
    if kind.tape then
        local uses = tonumber(values[i])
        if uses and obj.ConsumableObject.usesLeft ~= uses then obj.ConsumableObject:SetUsesLeft(uses, true) end
        i = i + 1
    end
    for _, name in ipairs(kind.redraw) do pcall(function() obj[name](obj) end) end
    -- The denomination looked for shows only when the machine's own setting handler runs, which the replica's never
    -- does: the index alone left it at 0 (and the guest's VAL on the middle machine changed nothing it could see).
    local screenName = kind.screen or kind.denominationScreen
    if screenName then
        pcall(function()
            local screen = obj[screenName]:GetUserWidgetObject()
            local count = kind.screen and tonumber(values[i])
            if count then screen:Update(count, obj.OutgoingMoneyValue) end
            local out = {}
            local denomination = obj:GetDenominationSetting(out)
            if type(denomination) ~= "number" then denomination = out.DenominationSetting end
            screen:SetValueSetting(denomination)
        end)
    end
    -- A slot's currency shows on its screen and its denomination button only when the machine's own setting handler
    -- runs (HandleCurrencySetting, which also steps it on): the host took the guest's press, the guest's screens kept the
    -- old currency (P58, 04.11). Each slot's is read back from the index set above and drawn.
    for slot = 0, (kind.currencySlots or 0) - 1 do
        pcall(function()
            local out, screenOut = {}, {}
            obj:GetCurrencySetting(slot, out)
            obj:GetScreenWidgetBySlotIndex(slot, screenOut)
            -- a struct out parameter comes back as its fields in the table itself (the tag's TagName)
            screenOut.Component:GetUserWidgetObject():SetCurrencySettings({ TagName = out.TagName })
            obj["Update Denomitaion Btn Currency"](obj, slot) -- the blueprint's own name, spaces and typo included
        end)
    end
    record.state = state
end

-- Silent the first time: that only puts the replica where the host's switch already is.
local function applySwitch(obj, desired, record)
    local on, broken = desired.state:match("^(%d),(%d)$")
    if not on then return end
    on, broken = on == "1", broken == "1"
    if record.on ~= on then obj:PublicSwitchEvent(on, record.on == nil) end
    if record.broken ~= broken and (record.broken ~= nil or broken) then
        if broken then obj:BreakSwitcher() else obj:FixSwitcher() end
    end
    record.on, record.broken = on, broken
end

local function importField(obj, name, text)
    local property = obj:GetClass():Reflection():GetProperty(name)
    property:ImportText(text, property:ContainerPtrToValuePtr(obj), 0, obj)
end

local function applyBigWasher(obj, desired, record, ts, now)
    local flags, balance, detergent = desired.state:match("^([^|]*)|([^|]*)|(.*)$")
    local open, running, elapsed, length, mode = (flags or ""):match("^(%d),(%d),([%d%.]+),(%d+),(%d+)$")
    if not open then return end
    open, running, mode = open == "1", running == "1", tonumber(mode)
    elapsed = tonumber(elapsed) + (now - desired.at)
    if record.open == nil then obj:SetActorTickEnabled(true) end

    if open ~= (record.open or false) then
        local speed = record.open == nil and DOOR_SPEED_INSTANT or DOOR_SPEED
        if open then obj:OpenDoor(speed) else obj:CloseDoor(speed) end
    end
    if record.open ~= open then obj.ContainerObject.bClosed = not open end
    record.open = open

    if record.mode ~= mode and not obj.bRunning then
        obj.WashingMode = mode
        obj:UpdateWashingMode()
        record.mode = mode
    end

    if running and not record.running then
        if not obj.bRunning then
            importField(obj, "Balance", BIG_WASHER_FUNDS)
            importField(obj, "FilledDetergent", BIG_WASHER_DETERGENT)
            obj:OnStartButtonClicked()
            record.balance, record.detergent = nil, nil -- the host's go back below
        end
    elseif not running and record.running ~= false and obj.bRunning then
        ts:StopTimersByCallbackTarget(obj)
        obj:OnDurationEnded()
    end
    record.running = running
    if running and obj.bRunning then syncElapsed(obj, { timers = BIG_WASHER_TIMERS }, elapsed, ts) end

    if record.balance ~= balance then
        importField(obj, "Balance", balance)
        obj:UpdateCoins()
        record.balance = balance
    end
    if record.detergent ~= detergent then
        importField(obj, "FilledDetergent", detergent)
        obj:UpdateCanisterIndicator()
        record.detergent = detergent
    end
end

local function applyFurnace(obj, desired, record)
    if record.state == desired.state then return end
    local lever, heating, light, effects = desired.state:match("^(%d),(%d),(%d+)|(.*)$")
    if not lever then return end
    lever, heating = lever == "1", heating == "1"
    util.keepClassLoaded(obj.Lever)
    util.keepClassLoaded(obj.FurnaceHeatingVolume)
    if record.lever ~= lever then obj.Lever:SetupState(lever) end
    if record.heating ~= heating then
        if heating then obj.FurnaceHeatingVolume:ActivateHeating() else obj.FurnaceHeatingVolume:DeactivateHeating() end
    end
    obj.SpotFireLight:SetIntensity(tonumber(light))
    for name, flag in effects:gmatch("([^,=]+)=(%d)") do
        local comp = componentOf(obj, name)
        local on = flag == "1"
        if comp and comp:IsActive() ~= on then
            if on then comp:Activate(false) else comp:Deactivate() end
        end
    end
    record.lever, record.heating, record.state = lever, heating, desired.state
end

local function localController()
    for _, pc in ipairs(util.findAll("PlayerController")) do
        if pc:IsLocalPlayerController() then return pc end
    end
    return nil
end

-- The rollers turn in the conveyor's own tick (RotateMeshes over RotatingMeshes), and the game switches the tick with
-- the belt. The replica's tick came on, but its rollers stood (P50): the list is collected when the conveyor initializes,
-- which a replica never does, and RotateMeshes turns them by MoveObjectsCoef, which also moves what lies on the belt.
-- That stays the host's to move (the replica's coefficient 0): machines.spinTick turns the rollers with the host's.
local function applyConveyor(obj, desired, record, id)
    local active, coef = desired.state:match("^(%d),?([%d%.]*)$")
    if not active then return end
    active = active == "1"
    util.keepClassLoaded(obj) -- spinTick writes its coefficient by name every frame
    guest.belts[id] = active and { path = util.pathOf(obj), address = obj:GetAddress(), coef = tonumber(coef) or 0 } or nil
    if record.active == active then return end
    obj.MoveObjectsCoef = 0
    if active and obj.RotatingMeshes:GetArrayNum() == 0 then
        obj:CollectRotatingMeshes()
        util.log("conveyor replica collected " .. obj.RotatingMeshes:GetArrayNum() .. " rollers")
    end
    if active then obj:ActivateConveyorImpl() else obj:StopConveyor() end
    if obj:IsActorTickEnabled() ~= active then obj:SetActorTickEnabled(active) end
    record.active = active
end

-- Each SetPushed of the host's monitor is made on the replica's (the text and the blinking are that event's); a page
-- the host's shows without one seen here is set as is.
local function applyComputer(obj, desired, record)
    local pushed, calls, page = desired.state:match("^(%d),(%d+),(%d+)$")
    if not pushed then return end
    local widget = monitorOf(obj)
    if not widget then error("no monitor widget") end
    if record.calls ~= calls then
        widget:SetPushed(pushed == "1")
        record.calls = calls
    end
    page = tonumber(page)
    if record.page ~= page and widget.Switcher:GetActiveWidgetIndex() ~= page then widget.Switcher:SetActiveWidgetIndex(page) end
    record.page = page
end

local function applyUnlockScreen(obj, desired, record)
    if record.state == desired.state then return end
    local widget = unlockScreenOf(obj)
    if not widget then error("no screen widget") end
    local i = 0
    for value in (desired.state .. "\t"):gmatch("([^\t]*)\t") do
        i = i + 1
        local element = UNLOCK_SCREEN[i]
        local part = element and widget[element[1]]
        local kind = element and element[2]
        if kind == "text" then
            local text, color = value:match("^(.*)|([^|]*)$")
            color = color and linearColor(color)
            if color then
                text = text:gsub("\r", "\n")
                part:SetText(FText and FText(text) or text)
                part:SetColorAndOpacity({ SpecifiedColor = color, ColorUseRule = 0 })
            end
        elseif kind == "panel" then
            local color, visibility = value:match("^([^|]*)|(%d+)$")
            color = color and linearColor(color)
            if color then
                part:SetBrushColor(color)
                if part:GetVisibility() ~= tonumber(visibility) then part:SetVisibility(tonumber(visibility)) end
            end
        elseif kind == "icon" then
            local color = linearColor(value)
            if color then part:SetColorAndOpacity(color) end
        end
    end
    record.state = desired.state
end

local function applyMail(obj, desired, record)
    local system, closed, running, capsule, cap = desired.state:match("^(%d),(%d),?(%d?),?(%d?),?(%d?)$")
    if not system then return end
    system, closed = system == "1", closed == "1"
    obj.IsSystemActive = system
    obj.bRunning = running == "1" -- the hint reads it; the flight is the host's capsule (shareCapsule)
    -- The host's Close/Open moves the door and the capsule cap together.
    if record.closed ~= closed and obj.ContainerObject.bClosed ~= closed then
        if closed then obj:CloseDoor(); obj:CloseCap() else obj:OpenDoor(); obj:OpenCap() end
        obj.ContainerObject.bClosed = closed
    end
    record.closed = closed
    -- The device's own capsule shows as the host's does: while the host's flies, the guest saw two.
    if capsule ~= "" then
        for name, shown in pairs({ SM_MailCapsule = capsule == "1", SM_MailCapsuleCap = cap == "1" }) do
            local comp = obj[name]
            if comp:IsVisible() ~= shown then comp:SetVisibility(shown, false) end
        end
    end
    pcall(function() obj:UpdateHintWidgetVisibility() end)
end

-- The UV ink on money (marks, a real bill's strip) shows where a lit UV lamp shines: the game's UltravioletHub writes the
-- lit lamps' places and reach into a material parameter collection (MPC_Ultraviolet) that the money's materials read. A
-- lamp hands its emitter to the hub when it initializes, and the emitter takes its reach from the lamp's light (580 x
-- 1.5 = 870); a replica never initializes, so the guest's hub knew no lamp and the emitter had no light: no mark lit up
-- for a guest (P62, issue #1 on GitHub; 07.12 on the stand: the hub held 2 emitters on the host, none here). While a
-- lamp is lit here, its emitter has its light and is in this world's hub; it is taken out when the lamp goes off or out
-- of sight (a replica is hidden for a while before it goes), so that the hub never keeps one that is gone.
local hubClass = nil -- the hub's class default object: native, it lives as long as the engine
local lampIds = {} -- id -> true for each lamp whose state came here
local litLamps = {} -- id -> { path, address } of a lamp whose emitter is in the hub here

local function uvHubOf(obj)
    hubClass = hubClass or StaticFindObject("/Script/CashCleanerSim.Default__UltravioletHub")
    local hub = hubClass:Get(obj)
    return hub and hub:IsValid() and hub or nil
end

local function hubHolds(hub, emitter)
    local address, found = emitter:GetAddress(), false
    hub.Emitters:ForEach(function(_, element)
        local e = element:get()
        if e:IsValid() and e:GetAddress() == address then found = true end
    end)
    return found
end

-- A lamp put out of sight still lit is darkened first and taken out on the next look: taken out shining, it left its
-- place lit in the collection (the hub writes only what it holds).
local function shineLamp(obj, id, lit)
    local emitter = obj.UltravioletEmitter
    local hub = emitter:IsValid() and uvHubOf(obj)
    if not hub then return end
    if lit then
        if not emitter.ReferenceLightSource:IsValid() then emitter.ReferenceLightSource = obj.PointLight end
        if not emitter.bEmissionEnabled then emitter:SetEmissionEnabled(true) end
        if not hubHolds(hub, emitter) then hub:RegisterEmitter(emitter) end
        litLamps[id] = { path = util.pathOf(obj), address = obj:GetAddress() }
    elseif emitter.bEmissionEnabled and hubHolds(hub, emitter) then
        emitter:SetEmissionEnabled(false)
    else
        if hubHolds(hub, emitter) then hub:UnregisterEmitter(emitter) end
        litLamps[id] = nil
    end
end

local function applyLamp(obj, desired, record, id)
    local on = desired.state == "1"
    if record.on ~= on or obj.bLightEnabled ~= on then obj:SetLightEnabled(on) end
    record.on = on
    lampIds[id] = true
    shineLamp(obj, id, on and not obj.bHidden)
end

-- The pig's money comes in on the host (AddMoneyStates: bank states the guest has none of): its amount and goal come
-- from there, and its own counters show them (P49). Only shown here: what reaching a goal sets off (effects, messages,
-- an achievement) stays the host's game's.
local function applyPig(obj, desired, record)
    local money, goal = desired.state:match("^(-?%d+),(-?%d+)$")
    if not money then return end
    money, goal = tonumber(money), tonumber(goal)
    if record.money ~= money or record.goal ~= goal then
        obj.CurrentMoneyAmount, obj.MoneyGoal = money, goal
        obj:UpdateCounters()
        record.money, record.goal = money, goal
    end
    -- The counters show while a player looks at the pig (PlayerProximity, its event bound on the replica too); the
    -- replica's proximity never knew the guest's controller.
    if not record.proximity then
        local proximity = obj.PlayerProximity
        if proximity:IsValid() and not proximity.PlayerController:IsValid() then
            local pc = localController()
            if pc then proximity.PlayerController = pc end
        end
        record.proximity = true
    end
end

-- False while the replica is not bound yet.
local function apply(id, ts, now)
    local obj = objects.guestObject(id)
    if not obj then return false end
    local record = guest.records[id]
    if not record or record.address ~= obj:GetAddress() then
        record = { address = obj:GetAddress() }
        guest.records[id] = record
    end
    local class = util.className(obj)
    local ok, err = true, nil
    if CYCLE[class] then
        ok, err = pcall(applyCycle, obj, CYCLE[class], guest.desired[id], record, ts, now)
    elseif COUNTERS[class] then
        ok, err = pcall(applyCounter, obj, COUNTERS[class], guest.desired[id], record)
    elseif SWITCHES[class] then
        ok, err = pcall(applySwitch, obj, guest.desired[id], record)
    elseif BIG_WASHERS[class] then
        ok, err = pcall(applyBigWasher, obj, guest.desired[id], record, ts, now)
    elseif FURNACES[class] then
        ok, err = pcall(applyFurnace, obj, guest.desired[id], record)
    elseif CONVEYORS[class] then
        ok, err = pcall(applyConveyor, obj, guest.desired[id], record, id)
    elseif MAILS[class] then
        ok, err = pcall(applyMail, obj, guest.desired[id], record)
    elseif LAMPS[class] then
        ok, err = pcall(applyLamp, obj, guest.desired[id], record, id)
    elseif PIGS[class] then
        ok, err = pcall(applyPig, obj, guest.desired[id], record)
    elseif CONSOLES[class] then
        ok, err = pcall(applyComputer, obj, guest.desired[id], record)
    elseif UNLOCKERS[class] then
        ok, err = pcall(applyUnlockScreen, obj, guest.desired[id], record)
    end
    if not ok then util.log("machine " .. id .. " (" .. class .. "): " .. tostring(err)) end
    return true
end

local timeSubsystem = nil -- path and address of the guest's, from the last tick

-- A state is applied when it comes (a running cycle's comes every tick, its time into the cycle changing); the
-- replicas are not touched in between: the mod's loops also run while the game tears a world down.
net.on("MS", function(_, payload)
    local ts = timeSubsystem and util.resolve(timeSubsystem.path, timeSubsystem.address)
    local now = os.clock()
    for id, state in payload:gmatch("(%d+)=([^\n]*)") do
        id = tonumber(id)
        guest.desired[id] = { state = state, at = now }
        if ts and apply(id, ts, now) then
            guest.dirty[id] = nil
        else
            guest.dirty[id] = guest.dirty[id] or now
        end
    end
end)

-- A UV lamp in the guest's hands is switched by a key, through its own ToggleLight (a blueprint function: the hook runs
-- once it is done). The hook is registered when a lamp's class is first seen: blueprint classes load with the world. The
-- class stays loaded once a replica of it is bound (see util.keepClassLoaded), and the hook with it.
local lampHooks, nextLampLook = {}, 0 -- lamp class -> hooked

local function hookLampToggles()
    for class in pairs(LAMPS) do
        local lamp = not lampHooks[class] and util.findAll(class)[1]
        if lamp then
            lampHooks[class] = true
            local path = util.pathOf(lamp:GetClass())
            local ok, err = pcall(RegisterHook, path .. ":ToggleLight", function(ctx)
                local obj = ctx:get()
                local id = obj:IsValid() and objects.guestIdOf(obj)
                local pc = id and localController()
                if pc then net.toHost(pc, "LAMP", id .. " " .. (obj.bLightEnabled and "1" or "0")) end
            end)
            if not ok then util.log(class .. " switch not hooked: " .. tostring(err)) end
        end
    end
end

-- A lamp's sight changes without a state saying so: a lit lamp taken into a bag leaves the hub here, and comes back
-- into it when it is taken out still lit.
local function watchLamps()
    for id in pairs(lampIds) do
        local obj = objects.guestObject(id)
        local desired = guest.desired[id]
        local lit = obj and desired and desired.state == "1" and obj.bLightEnabled and not obj.bHidden
        if lit and not litLamps[id] then
            shineLamp(obj, id, true)
        elseif not lit and litLamps[id] then
            local ref = litLamps[id]
            local shown = obj or util.resolve(ref.path, ref.address)
            if shown then shineLamp(shown, id, false) else litLamps[id] = nil end
        end
    end
end

-- States that came before their replica was bound (or before the time subsystem was known) are applied here.
-- The boards that close an area off are the level's own actors on each side: the host's unlocker (BP_AreaUnlocker)
-- drops them and lets them vanish when the area is bought, and nothing of it reached the guest, who kept the wall
-- (P48). The guest's unlocker does the same once the area is open here: its world event came from the host (see
-- coop_state), or its computer is gone (the host destroys it after the unlock, and the replica goes with it). Its tick
-- lets the dropped boards vanish only when it is marked unlocked.
local AREA_LOOK_INTERVAL = 1.0
local nextAreaLook = 0
local areaTags = {} -- unlocker path -> its computer's area tag, remembered while the computer is there
local kismet = nil -- a native class default object: it lives as long as the engine

-- Not destroyed, nor being destroyed: reading a dying object by name crashed UE4SS (see util.resolve).
local function alive(obj)
    kismet = kismet or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    return obj:IsValid() and kismet:IsValid(obj)
end

local function unlockAreas(world)
    local open = nil
    for _, unlocker in ipairs(util.findAll("BP_AreaUnlocker_C")) do
        util.keepClassLoaded(unlocker) -- read by name
        -- (findAll leaves out what is being destroyed; an unlocker's GetWorld is its sublevel's, not the world's)
        if not unlocker.bUnlocked then
            local key = util.pathOf(unlocker)
            local panel = unlocker.UnlockPanel
            local hasPanel = alive(panel)
            if hasPanel then
                util.keepClassLoaded(panel)
                areaTags[key] = panel.AreaTag.TagName:ToString()
            end
            if not open then
                open = {}
                local subsystem = util.findInWorld("WorldStateSubsystem", world)
                local list = subsystem and subsystem.WorldEvents.GameplayTags or {}
                for i = 1, #list do open[list[i].TagName:ToString()] = true end
            end
            local tag = areaTags[key]
            if (tag and open[tag]) or not hasPanel then
                unlocker:HandeUnlock()
                unlocker.bUnlocked = true
                util.log("area " .. (tag or key) .. " unlocked here as on the host")
            end
        end
    end
end

function machines.guestTick(world, now)
    if now >= nextLampLook then
        nextLampLook = now + 5.0
        pcall(hookLampToggles)
    end
    if next(lampIds) ~= nil then
        local ok, err = pcall(watchLamps)
        if not ok and not guest.lampsFailed then
            guest.lampsFailed = true
            util.log("UV lamps: " .. tostring(err))
        end
    end
    if now >= nextAreaLook then
        nextAreaLook = now + AREA_LOOK_INTERVAL
        local ok, err = pcall(unlockAreas, world)
        if not ok and not guest.areasFailed then
            guest.areasFailed = true
            util.log("area unlock: " .. tostring(err))
        end
    end
    if next(guest.interactions) ~= nil then applyInteractions() end
    if next(guest.dirty) == nil then return end
    local ts = util.findInWorld("LucidTimeSubsystem", world)
    if not ts then return end
    timeSubsystem = { path = util.pathOf(ts), address = ts:GetAddress() }
    for id, since in pairs(guest.dirty) do
        if apply(id, ts, now) then
            guest.dirty[id] = nil
        elseif since ~= true and now - since > UNBOUND_REPORT then
            util.log("machine " .. id .. ": its state has found no replica here for " .. math.floor(now - since) .. " s")
            guest.dirty[id] = true
        end
    end
end

-- For an object whose state the host sends: a component of it that no interaction is registered for, to hand the
-- game's own press handling instead of the pressed one (see coop_actions). Nil for anything else. Machines have a
-- mesh at the root; a switch's root is a plain scene component, and the press needs a primitive one.
function machines.inertComponent(obj)
    local class = util.className(obj)
    if CYCLE[class] or COUNTERS[class] then return obj:K2_GetRootComponent() end
    if SWITCHES[class] then return obj.LabelWidget end
    if INERT_PARTS[class] then return componentOf(obj, INERT_PARTS[class]) end
    return nil
end

-- Every frame on the guest (see main.lua): the running belts' rollers turned as the host's turn — RotateMeshes with the
-- host's coefficient for the call, 0 again after it (the replica's own tick moves nothing).
local lastSpin = nil

function machines.spinTick(now)
    local dt = lastSpin and math.min(0.1, now - lastSpin) or 0
    lastSpin = now
    if dt <= 0 then return end
    for id, belt in pairs(guest.belts) do
        local obj = util.resolve(belt.path, belt.address)
        if not obj then
            guest.belts[id] = nil
        elseif belt.coef > 0 then
            obj.MoveObjectsCoef = belt.coef
            obj:RotateMeshes(dt)
            obj.MoveObjectsCoef = 0
        end
    end
end

function machines.reset()
    host.sent, host.list, host.nextScan, host.interactions, host.sentInteractions, host.monitors = {}, {}, 0, {}, {}, {}
    guest.desired, guest.records, guest.dirty, guest.interactions, guest.belts = {}, {}, {}, {}, {}
    timeSubsystem, lastSpin = nil, nil
    guest.areasFailed, areaTags, nextAreaLook = nil, {}, 0
    lampIds, litLamps, guest.lampsFailed = {}, {}, nil -- the hub goes with its world
end

return machines
