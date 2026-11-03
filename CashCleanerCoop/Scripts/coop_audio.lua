-- Sounds the guest's game does not make by itself.
-- Hits. The game sounds a hit from physics: an object's audio component (UAudioObjectComponent) takes its collision,
--   pulls a BP_AudioHitEmitter from the audio subsystem's pool, puts it at the point of impact and calls its Post (owner,
--   the object's hit event, force, mass, speed), which plays the event with those numbers and goes back to the pool when
--   it ends. The guest's replicas never simulate physics (see coop_objects), so nothing hits anything there: boxes landed
--   and bills scattered without a sound. All physics runs on the host, and so do all hits: the host's hook on Post queues
--   each, and every 50 ms the queue goes to the guests ("SND"), which play each hit the game's own way, with an emitter
--   from their own pool, at the same point, with the same event and numbers, owned by their replica of the object.
--   (Pickups sound by themselves on the guest: the component hears its replica's pickup status change there too.)
-- Combinations made with E (a roll of tape banding a stack). The game plays the handler's combination sounds around its
--   manipulation; the host combines at once for the guest instead (coop_hands) and sends it those sounds ("SNDC"),
--   which it plays at its view: the start, and the finish a moment later. The start is long: the game's finish cuts it,
--   both playing on one Wwise object there, while the guest's play on separate ones, and a start went on for 30-40 s
--   (28.10, in play). So the guest stops every start of the kind before the finish, its own game's too: that one may
--   begin its manipulation as well, start sound included, and never finishes it.
local util = require("coop_util")
local net = require("coop_net")
local objects = require("coop_objects")

local audio = {}

local QUEUE_LIMIT = 12 -- hits per send (50 ms): a scattering stack makes many at once, and the game limits its voices too
local FINISH_DELAY = 0.5 -- seconds from a combination's start sound to its finish
local STOP, FADE_MS, LINEAR = 0, 100, 4 -- AkActionOnEventType.Stop; its fade (ms); EAkCurveInterpolation.Linear
local MANIPULATION_STATE = "BP_CharacterState_Manipulation_C"
local EVENTS = "/Game/WwiseAudio/Events/"

local hooked = false
local queue = {} -- host: "id event x y z force mass speed" since the last send

-- Events go short: "MON/Pack/Play_MON_Pack_Hit" for "/Game/WwiseAudio/Events/MON/Pack/Play_MON_Pack_Hit.Play_MON_Pack_Hit".
local function shortPath(path)
    local rest = path:sub(1, #EVENTS) == EVENTS and path:sub(#EVENTS + 1)
    local folder, name, again = (rest or ""):match("^(.-)([^/.]+)%.([^/.]+)$")
    if folder and name == again then return folder .. name end
    return path
end

local function fullPath(text)
    if text:sub(1, 1) == "/" then return text end
    return EVENTS .. text .. "." .. text:match("[^/]+$")
end

-- Events for one message only: nothing is collected in between.
local function eventAt(text, loaded)
    if loaded[text] == nil then
        util.trace("sound " .. text)
        local ok, event = pcall(LoadAsset, fullPath(text))
        loaded[text] = ok and event and event:IsValid() and event or false
    end
    return loaded[text] or nil
end

-- Host -------------------------------------------------------------------------------------------

local function onPost(ctx, ownerParam, eventParam, force, mass, speed)
    if #queue >= QUEUE_LIMIT then return end
    local event = eventParam:get()
    if not event or not event:IsValid() then return end
    local owner = ownerParam:get()
    local id = owner and owner:IsValid() and objects.hostIdOf(owner) or 0
    local at = ctx:get():K2_GetActorLocation()
    queue[#queue + 1] = string.format("%d %s %.0f %.0f %.0f %.4g %.4g %.4g", id, shortPath(util.pathOf(event)), at.X, at.Y,
        at.Z, force:get(), mass:get(), speed:get())
end

-- Hooked once the emitter's blueprint is loaded: the audio subsystem fills its pool as the world starts, and its own
-- blueprint refers to the class, which stays loaded (and is kept, as the mod keeps the classes it touches).
function audio.hostTick()
    if hooked then return end
    local emitter = util.findAll("BP_AudioHitEmitter_C")[1]
    if not emitter then return end
    util.keepClassLoaded(emitter)
    RegisterHook(util.pathOf(emitter:GetClass()) .. ":Post", onPost)
    hooked = true
end

function audio.queued()
    return #queue > 0
end

function audio.flush(guestControllers)
    local entries = queue
    queue = {}
    for _, pc in ipairs(guestControllers) do net.toGuestBatched(pc, "SND", entries, ";") end
end

local systemLibrary = nil -- a native class default object: it lives as long as the engine, keeping it is safe

-- The combination sounds of handler with subject, asked before they combine (it may use either up): "start finish",
-- "-" where there is none; nil when it has none at all.
function audio.combinationSounds(handler, subject)
    local ok, start, finish = pcall(function()
        systemLibrary = systemLibrary or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        local sounds = handler:ProvideCombinationSounds(subject, {})
        return systemLibrary:Conv_SoftObjectReferenceToString(sounds.StartEvent):ToString(),
            systemLibrary:Conv_SoftObjectReferenceToString(sounds.FinishEvent):ToString()
    end)
    if not ok then
        util.log("combination sounds of " .. util.className(handler) .. ": " .. tostring(start))
        return nil
    end
    if start == "" and finish == "" then return nil end
    return (start == "" and "-" or shortPath(start)) .. " " .. (finish == "" and "-" or shortPath(finish))
end

-- They go to the guest that combined the objects.
function audio.sendCombination(pc, sounds)
    if sounds then net.toGuest(pc, "SNDC", sounds) end
end

-- Guest ------------------------------------------------------------------------------------------

net.on("SND", function(pc, payload)
    local sub = util.findInWorld("AudioSubsystem", pc:GetWorld())
    if not sub then return end
    local loaded = {}
    for entry in payload:gmatch("[^;]+") do
        local id, text, x, y, z, force, mass, speed = entry:match("^(%d+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)$")
        local event = text and eventAt(text, loaded)
        local emitter = event and sub:PullAudioHitEmitter()
        if emitter and emitter:IsValid() then
            emitter:K2_SetActorLocation({ X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }, false, {}, true)
            emitter:Post(objects.guestObject(tonumber(id)), event, tonumber(force), tonumber(mass), tonumber(speed))
        end
    end
end)

local finishing = nil -- { start, finish, at }: a combination's start sound to stop and its finish to play, due at
local LINGER_CHECK = 2.0 -- seconds after the finish: by then this game's own manipulation (1.5 s at the host) is over
local lingerAt = nil

local function playAtView(pc, text)
    local event = text ~= "-" and eventAt(text, {})
    local camera = pc.PlayerCameraManager
    if not event or not camera:IsValid() then return end
    StaticFindObject("/Script/AkAudio.Default__AkGameplayStatics"):PostEventAtLocation(event, camera:GetCameraLocation(),
        camera:GetCameraRotation(), pc)
end

-- Every sound of the event playing here, on any object: no actor and no playing id.
local function stopEverywhere(text)
    local event = text ~= "-" and eventAt(text, {})
    if event then event:ExecuteAction(STOP, nil, 0, FADE_MS, LINEAR) end
end

-- This game's own manipulation for the same E, if it began one: its start sound plays already.
local function manipulating(pc)
    local pawn = pc.Pawn
    if not pawn or not pawn:IsValid() then return false end
    local states = pawn.StateComponent.states
    for i = 1, #states do
        if util.className(states[i]) == MANIPULATION_STATE then return true end
    end
    return false
end

net.on("SNDC", function(pc, payload)
    local start, finish = payload:match("^(%S+) (%S+)$")
    if not start then return end
    if not manipulating(pc) then playAtView(pc, start) end
    finishing = { start = start, finish = finish, at = os.clock() + FINISH_DELAY }
end)

-- Guest, with its hands (20 times a second).
function audio.guestTick(pc)
    if finishing and os.clock() >= finishing.at then
        local due = finishing
        finishing = nil
        local ok, err = pcall(stopEverywhere, due.start)
        if not ok then util.log("stopping " .. due.start .. ": " .. tostring(err)) end
        playAtView(pc, due.finish)
        lingerAt = os.clock() + LINGER_CHECK
    end
    -- Whether this game's own manipulation outlives the combination (it held the hands for as long as its start sound
    -- played): the test's E is not the player's, and only play shows it.
    if lingerAt and os.clock() >= lingerAt then
        lingerAt = nil
        if manipulating(pc) then util.log("this game still manipulates " .. LINGER_CHECK .. " s after the host's combination") end
    end
end

function audio.reset()
    queue, finishing, lingerAt = {}, nil, nil
end

return audio
