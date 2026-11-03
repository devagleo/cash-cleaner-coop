-- Mirrors the guest's movement state to its server-side character. The game sprints and slows down under a
-- heavy load only in the local movement component (bSprinting, MovementSpeedScale); the server, moving the guest
-- at the plain walking speed, would keep pulling it back.
-- On the guest, the other players' characters get their view's tilt: the game tilts a character's camera (PlayerView:
-- what it holds hangs on it) and its damped view (DampedPitchPlayerView, PlayerViewPitchDamping of the tilt) only for
-- the character it controls, so the host's character here looked straight ahead and what the host held hung ~20 units
-- off (higher and farther when the host looked down). The tilt comes with the character (RemoteViewPitch, through
-- GetBaseAimRotation); set every frame.
local util = require("coop_util")
local net = require("coop_net")

local move = {}

local sent = nil
local others, nextLook = {}, 0 -- the other players' characters here, looked up again every second

function move.guestTick(pc)
    local pawn = pc.Pawn
    if not pawn or not pawn:IsValid() then return end
    local movement = pawn.CharacterMovement
    local state = string.format("%d %.3f", movement.bSprinting and 1 or 0, movement.MovementSpeedScale)
    if state ~= sent then
        net.toHost(pc, "MOVESTATE", state)
        sent = state
    end
end

net.on("MOVESTATE", function(sender, payload)
    local sprinting, scale = payload:match("^(%d) (%S+)$")
    local pawn = sender.Pawn
    if not sprinting or not pawn or not pawn:IsValid() then return end
    local movement = pawn.CharacterMovement
    movement.bSprinting = sprinting == "1"
    movement.MovementSpeedScale = tonumber(scale)
end)

function move.viewTick(now)
    if now >= nextLook then
        nextLook = now + 1.0
        others = {}
        for _, character in ipairs(util.findAll("BP_PlayerCharacter_C")) do
            if character:IsValid() and not character:IsLocallyControlled() then others[#others + 1] = character end
        end
    end
    for _, character in ipairs(others) do
        if character:IsValid() then
            local pitch = character:GetBaseAimRotation().Pitch
            if pitch > 180 then pitch = pitch - 360 end
            character.PlayerView:K2_SetRelativeRotation({ Pitch = pitch, Yaw = 0, Roll = 0 }, false, {}, true)
            character.DampedPitchPlayerView:K2_SetRelativeRotation(
                { Pitch = pitch * character.PlayerViewPitchDamping, Yaw = 0, Roll = 0 }, false, {}, true)
        end
    end
end

function move.reset()
    sent = nil
    others, nextLook = {}, 0
end

return move
