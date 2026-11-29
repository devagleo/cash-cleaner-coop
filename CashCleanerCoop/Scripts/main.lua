-- CashCleanerCoop: co-op on top of Unreal's own networking.
-- Host: loading a save from the main menu starts a listen server.
-- Guest: the join key in the main menu (or "coop join <address>" in the console) connects to the host.

local config = require("config")

local GAMEPLAY_WORLD = "GasholderSandbox"
-- The options the game's TransitionSubsystem uses when it opens a save, plus "listen".
local HOST_URL = "/Game/Maps/GasholderSandbox/GasholderSandbox"
    .. "?game=/Game/Core/Rules/BP_TheMainGameMode.BP_TheMainGameMode_C?intermediate?listen"
local INIT_PHASES = { "Initialization.Phase.Construction", "Initialization.Phase.Linkage", "Initialization.Phase.Play" }
local HUD_CLASS = "/Game/Core/UI/HUD/W_GameplayHUD.W_GameplayHUD_C"
local HUD_LAYER = "UI.Layer.HUD"
local NOTIFICATIONS_CLASS = "/Game/Core/UI/HUD/Notifications/W_GlobalNotifications.W_GlobalNotifications_C"
local NOTIFICATIONS_LAYER = "UI.Layer.GlobalNotifications"

local util = require("coop_util")
local net = require("coop_net")
local objects = require("coop_objects")
local hands = require("coop_hands")
local actions = require("coop_actions")
local bag = require("coop_bag")
local state = require("coop_state")
local move = require("coop_move")
local partial = require("coop_partial")
local machines = require("coop_machines")
local content = require("coop_content")
local quests = require("coop_quests")
local market = require("coop_market")
local scanner = require("coop_scan")
local sources = require("coop_sources")
local phone = require("coop_phone")
local avatar = require("coop_avatar")
local steam = require("coop_steam")
local audio = require("coop_audio")

local log, loadObject, findAll, findInWorld = util.log, util.loadObject, util.findAll, util.findInWorld

local function ksl()
    return StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
end

local function localController()
    for _, pc in ipairs(findAll("PlayerController")) do
        if pc:IsLocalPlayerController() then return pc end
    end
    return nil
end

local function remoteControllers()
    local list = {}
    for _, pc in ipairs(findAll("PlayerController")) do
        if not pc:IsLocalPlayerController() then list[#list + 1] = pc end
    end
    return list
end

local function netMode(ctx)
    local k = ksl()
    if k:IsStandalone(ctx) then return "standalone" end
    if k:IsServer(ctx) then return "host" end
    return "guest"
end

local function exec(pc, command)
    ksl():ExecuteConsoleCommand(pc, command, pc)
end

-- Host ------------------------------------------------------------------------------------------

local hostHookRegistered = false

local function registerHostHook()
    -- TransitToSaveData has already queued the save data; "open" only swaps the URL of the pending
    -- travel, so the save still gets restored, now in a listen world.
    local ok, err = pcall(RegisterHook, "/Script/CashCleanerSim.SaveSubsystem:TransitToSaveData",
        function() end,
        function()
            if not config.Host then return end
            local pc = localController()
            if pc then
                log("opening the save as a listen server")
                exec(pc, "open " .. HOST_URL)
            end
        end)
    hostHookRegistered = ok
    if not ok then log("host hook failed: " .. tostring(err)) end
end

local function placeNearHost(guestPawn, hostPawn)
    local base = hostPawn:K2_GetActorLocation()
    local rad = math.rad(hostPawn:K2_GetActorRotation().Yaw)
    -- behind, right, left, in front, further behind
    for _, offset in ipairs({ { -150, 0 }, { 0, 150 }, { 0, -150 }, { 150, 0 }, { -300, 0 } }) do
        local x = base.X + offset[1] * math.cos(rad) - offset[2] * math.sin(rad)
        local y = base.Y + offset[1] * math.sin(rad) + offset[2] * math.cos(rad)
        local faceHost = { Pitch = 0, Yaw = math.deg(math.atan(base.Y - y, base.X - x)), Roll = 0 }
        if guestPawn:K2_TeleportTo({ X = x, Y = y, Z = base.Z }, faceHost) then
            -- The view rotation belongs to the guest's client, so turn it there.
            local controller = guestPawn.Controller
            if controller and controller:IsValid() then controller:ClientSetRotation(faceHost, true) end
            return true
        end
    end
    return false
end

-- Guest -----------------------------------------------------------------------------------------

local savesBlocked = false

local function setupGuest(pc, world)
    -- The character caches its controller only in PossessedBy, which runs on the server; blueprints such
    -- as the bag silently bail out without it.
    pcall(function() pc.Pawn.PlayerController = pc end)

    local saves = FindFirstOf("SaveSubsystem")
    if saves:IsValid() then
        saves:BlockSave()
        savesBlocked = true
    end

    -- Only the host's GameMode runs the initialization phases; replay them for the guest's own objects.
    local targets = {}
    local phone = findInWorld("BP_SmartphoneSubsystem_C", world)
    if phone then targets[#targets + 1] = phone end
    targets[#targets + 1] = pc.Pawn
    targets[#targets + 1] = pc
    for _, phase in ipairs(INIT_PHASES) do
        local tag = { TagName = FName(phase) }
        for _, obj in ipairs(targets) do
            local ok, err = pcall(function() obj:ExecuteInitialization(tag) end)
            if not ok then log(phase .. " on " .. obj:GetFName():ToString() .. " failed: " .. tostring(err)) end
        end
    end

    local hudClass = loadObject(HUD_CLASS)
    local ui = FindFirstOf("LucidUISubsystem")
    if hudClass:IsValid() and ui:IsValid() then
        local hud = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):Create(pc, hudClass, pc)
        ui:AttachWidgetToOverlay(hud, { TagName = FName(HUD_LAYER) }, true)
        hud:ActivateWidget()
    end
    -- The banner on top for the phone's notifications: the host's comes with its gameplay UI manager, which the guest's
    -- game does not start; made, it handles the smartphone subsystem's notifications by itself (see coop_phone).
    local notificationsClass = loadObject(NOTIFICATIONS_CLASS)
    if notificationsClass:IsValid() and ui:IsValid() then
        local notifications = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):Create(pc, notificationsClass, pc)
        ui:AttachWidgetToOverlay(notifications, { TagName = FName(NOTIFICATIONS_LAYER) }, true)
    end
    log("guest ready")
end

local function join(address)
    local pc = localController()
    if not pc then return "no local player yet" end
    if pc:GetWorld():GetFName():ToString() == GAMEPLAY_WORLD then
        return "leave to the main menu first, joining drops the current game"
    end
    exec(pc, "open " .. address)
    return "joining " .. address
end

-- Session loop ----------------------------------------------------------------------------------

local session = { world = nil, guestReady = false, decorated = {} }

local function tick()
    if not hostHookRegistered then registerHostHook() end

    local pc = localController()
    if not pc then return end
    local world = pc:GetWorld()
    if session.world ~= world:GetAddress() then
        session = { world = world:GetAddress(), guestReady = false, decorated = {} }
        objects.reset()
        hands.reset()
        bag.reset()
        state.reset()
        move.reset()
        partial.reset()
        machines.reset()
        content.reset()
        quests.reset()
        scanner.reset()
        sources.reset()
        phone.reset()
        avatar.reset()
        steam.reset(pc)
        audio.reset()
        actions.setGuest(false)
        market.setGuest(false)
        quests.setGuest(false)
        scanner.setGuest(false)
        sources.setGuest(false)
        phone.setGuest(false)
    end

    local mode = netMode(pc)
    if mode ~= "guest" and savesBlocked then
        FindFirstOf("SaveSubsystem"):UnblockSave()
        savesBlocked = false
    end
    -- Steam invitations reach a guest before it is connected: in the main menu or in its own game. Any player may get
    -- one, a host too: one config for everybody.
    if mode ~= "guest" and steam.enabled() then
        steam.guestTick(world:GetFName():ToString() ~= GAMEPLAY_WORLD, join, os.clock())
    end
    if world:GetFName():ToString() ~= GAMEPLAY_WORLD or mode == "standalone" then return end
    util.keepClassLoaded(pc)

    if mode == "guest" and not session.guestReady and pc.Pawn and pc.Pawn:IsValid() then
        session.guestReady = true
        setupGuest(pc, world)
    end

    for _, character in ipairs(findAll("BP_PlayerCharacter_C")) do
        util.keepClassLoaded(character)
        local key = character:GetAddress()
        local ps = character.PlayerState
        if not session.decorated[key] and not character:IsLocallyControlled() and ps and ps:IsValid() then
            session.decorated[key] = true
            avatar.add(character, ps:GetPlayerId())
            if mode == "host" and pc.Pawn and pc.Pawn:IsValid() then
                local placed = placeNearHost(character, pc.Pawn)
                log("guest joined, placed near host: " .. tostring(placed))
            end
        end
    end

    if mode == "host" then
        if steam.enabled() then steam.hostTick(pc, os.clock()) end
        audio.hostTick()
        local guests = remoteControllers()
        objects.hostTick(world, guests, os.clock())
        hands.hostTick(guests, pc.Pawn)
        -- Once more on the tick the last guest is gone, so that every module forgets it: a guest joining later can get a
        -- controller at its freed address and would inherit what was "already sent".
        if #guests > 0 or session.hadGuests then
            bag.hostTick(world, guests)
            state.hostTick(world, pc, guests)
            partial.hostTick(world, guests)
            machines.hostTick(world, guests, os.clock())
            content.hostTick(world, guests, os.clock())
            quests.hostTick(world, guests, os.clock())
            sources.hostTick(guests, os.clock())
            phone.hostTick(world, guests, os.clock())
            local ok, err = pcall(avatar.hostTick, pc, guests)
            if not ok and not session.presentFailed then
                session.presentFailed = true
                log("players list error: " .. tostring(err))
            end
        end
        session.hadGuests = #guests > 0
    elseif session.guestReady then
        actions.setGuest(true)
        market.setGuest(true)
        quests.setGuest(true)
        scanner.setGuest(true)
        sources.setGuest(true)
        phone.setGuest(true)
        objects.guestTick(pc, os.clock(), world)
        -- Logged once and kept out of the rest of the tick: an error here would stop the guest's whole tick.
        local ok, err = pcall(avatar.guestTick, findAll("BP_PlayerCharacter_C"))
        if not ok and not session.presentFailed then
            session.presentFailed = true
            log("players list error: " .. tostring(err))
        end
        if pc.Pawn and pc.Pawn:IsValid() then bag.guestTick(world, pc.Pawn) end
        state.guestTick(world, pc)
        machines.guestTick(world, os.clock())
        content.guestTick(os.clock())
        quests.guestTick(world, os.clock())
        scanner.guestTick(os.clock())
    end
end

-- Game-thread loops: hooks run Lua on the game thread too, and a Lua state must not be entered from two
-- threads at once (LoopAsync callbacks run on their own thread).
LoopInGameThreadWithDelay(250, function()
    local ok, err = xpcall(tick, debug.traceback)
    if not ok then log("tick error: " .. tostring(err)) end
end)

-- Objects in the guest's hands and its movement state are streamed to the host at 20 Hz; a canister or coins in its
-- hands look for a big washer's tray or slot as often. The hits the host heard go to the guests as often.
LoopInGameThreadWithDelay(50, function()
    if audio.queued() then
        local ok, err = xpcall(audio.flush, debug.traceback, remoteControllers())
        if not ok then log("sound error: " .. tostring(err)) end
    end
    if not session.guestReady then return end
    local pc = localController()
    if not pc then return end
    -- The loops also run inside the game's own calls while it loads another map: the session must still be this
    -- world's, and connected.
    if pc:GetWorld():GetAddress() ~= session.world or netMode(pc) ~= "guest" then return end
    local ok, err = xpcall(audio.guestTick, debug.traceback, pc)
    if not ok then log("sound error: " .. tostring(err)) end
    ok, err = xpcall(hands.guestTick, debug.traceback, pc)
    if not ok then log("hands error: " .. tostring(err)) end
    ok, err = xpcall(move.guestTick, debug.traceback, pc)
    if not ok then log("movement error: " .. tostring(err)) end
    ok, err = xpcall(sources.guestTick, debug.traceback, pc, os.clock())
    if not ok then log("held source error: " .. tostring(err)) end
end)

-- Every frame the other players' figures move their head, arms and legs (a figure looks its character up by itself), on
-- the guest the other players' characters tilt their view with their looks (what they hold hangs on it), and running
-- conveyors' rollers turn (see machines.spinTick). Errors are logged once: it runs sixty times a second.
LoopInGameThreadWithDelay(16, function()
    local ok, err = xpcall(avatar.tick, debug.traceback, os.clock())
    if not ok and not session.avatarFailed then
        session.avatarFailed = true
        log("figure error: " .. tostring(err))
    end
    if not session.guestReady then return end
    local pc = localController()
    if not pc or pc:GetWorld():GetAddress() ~= session.world or netMode(pc) ~= "guest" then return end
    ok, err = xpcall(move.viewTick, debug.traceback, os.clock())
    if not ok and not session.viewFailed then
        session.viewFailed = true
        log("view tilt error: " .. tostring(err))
    end
    ok, err = xpcall(machines.spinTick, debug.traceback, os.clock())
    if not ok and not session.spinFailed then
        session.spinFailed = true
        log("conveyor rollers error: " .. tostring(err))
    end
end)

-- What the guest's hands carry out for a drop preview follows the view every frame, not at 20 Hz.
LoopInGameThreadWithDelay(10, function()
    if not session.guestReady or not hands.previewing() then return end
    local pc = localController()
    if not pc or pc:GetWorld():GetAddress() ~= session.world or netMode(pc) ~= "guest" then return end
    local ok, err = xpcall(hands.previewTick, debug.traceback, pc)
    if not ok then log("preview error: " .. tostring(err)) end
end)

RegisterConsoleCommandHandler("coop", function(fullCommand, parameters)
    local action = parameters[1] or "status"
    if action == "join" then
        log(join(parameters[2] or config.HostAddress))
    else
        local pc = localController()
        local mode = pc and netMode(pc) or "?"
        local hidden = avatar.hiddenCount()
        log("host=" .. tostring(config.Host) .. " mode=" .. mode .. " players=" .. #findAll("BP_PlayerCharacter_C")
            .. (hidden > 0 and (" hidden=" .. hidden) or "") .. " objects: " .. (mode == "host" and objects.hostStats() or objects.guestStats()))
    end
    return true
end)

net.registerHooks()
objects.registerHooks()
hands.registerHooks()
actions.registerHooks()
bag.registerHooks()
market.registerHooks()
quests.registerHooks()
phone.registerHooks()

RegisterKeyBind(Key[config.JoinKey], function()
    ExecuteInGameThread(function() log(join(config.HostAddress)) end)
end)

log("loaded, host=" .. tostring(config.Host) .. ", join key " .. config.JoinKey .. " -> " .. config.HostAddress)
