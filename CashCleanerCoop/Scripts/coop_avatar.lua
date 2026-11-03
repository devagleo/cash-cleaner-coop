-- The other players' figures. The player character has no body, only the arms the game draws at its camera for the
-- first-person view (sleeves, forearms, gloves); they start where shoulders would be. Each other player gets a figure
-- of engine shapes, without collision: torso, neck and head hang under PlayerViewRoot (the eyes, 80 above the capsule
-- center; crouching, the game lowers them to 40 and shrinks the capsule from 90 to 50 half height), the legs reach
-- from the hips to the floor with the knees bent forward and step while the character moves. Every frame the head
-- takes the view's pitch. The game's arms, on the camera, swung around the eyes and left the shoulders; they hang on a
-- pivot at the shoulders instead, which takes PlayerViewPitchDamping of the pitch, as what the hands hold does.
-- A player who left can stay behind as a character in another guest's game: the server removed it, that guest's game
-- did not (seen with two guests). The host lists who is in the game, and a guest hides the characters of the others.
local util = require("coop_util")
local net = require("coop_net")

local avatar = {}

local COLORS = {
    { R = 0.15, G = 0.45, B = 0.95, A = 1 },
    { R = 0.95, G = 0.45, B = 0.10, A = 1 },
    { R = 0.20, G = 0.75, B = 0.30, A = 1 },
    { R = 0.65, G = 0.30, B = 0.90, A = 1 },
}
local SKIN = { R = 0.95, G = 0.8, B = 0.65, A = 1 }
local PANTS = { R = 0.12, G = 0.14, B = 0.24, A = 1 }
local BLACK = { R = 0.05, G = 0.05, B = 0.05, A = 1 }

-- Below the eyes: where the game's arms start (their upperarm bones at pitch 0) and the hips.
local SHOULDERS = { X = -13, Y = 0, Z = -22 }
local HIP_X, HIP_Y, HIP_Z = -8, 10, -78
local THIGH, SHIN, ANKLE = 43, 43, 7
local WALK_SPEED = 400 -- MaxWalkSpeed: a full step from here on
local STRIDE, LIFT = 22, 10 -- how far a foot swings forward and back, and up while it comes forward
local CADENCE = 0.028 -- step phase (radians) per unit moved

local figures = {} -- character address -> its figure
local lastTick = nil

local function part(character, assets, parent, mesh, location, scale, color)
    local comp = character:AddComponentByClass(assets.mesh, true,
        { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = location, Scale3D = scale }, false)
    comp:K2_AttachToComponent(parent, FName("None"), 0, 0, 0, false) -- relative
    comp:SetStaticMesh(assets[mesh])
    comp:SetCollisionEnabled(0)
    comp:CreateDynamicMaterialInstance(0, assets.material, FName("None"))
        :SetVectorParameterValue(FName("Color"), color)
    return comp
end

local function pivot(character, assets, parent, location)
    local comp = character:AddComponentByClass(assets.scene, true,
        { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = location, Scale3D = { X = 1, Y = 1, Z = 1 } }, false)
    comp:K2_AttachToComponent(parent, FName("None"), 0, 0, 0, false)
    return comp
end

function avatar.add(character, playerId)
    -- Looked up every time: the cube is not loaded by the game and goes away with the previous world.
    local assets = {
        mesh = StaticFindObject("/Script/Engine.StaticMeshComponent"),
        scene = StaticFindObject("/Script/Engine.SceneComponent"),
        cylinder = util.loadObject("/Engine/BasicShapes/Cylinder.Cylinder"),
        sphere = util.loadObject("/Engine/BasicShapes/Sphere.Sphere"),
        cube = util.loadObject("/Engine/BasicShapes/Cube.Cube"),
        material = util.loadObject("/Engine/BasicShapes/BasicShapeMaterial.BasicShapeMaterial"),
    }
    local color = COLORS[(playerId % #COLORS) + 1]
    local eyes, root = character.PlayerViewRoot, character.CapsuleComponent
    part(character, assets, eyes, "cylinder", { X = -8, Y = 0, Z = -47 }, { X = 0.22, Y = 0.40, Z = 0.62 }, color)
    part(character, assets, eyes, "cylinder", { X = -5, Y = 0, Z = -14 }, { X = 0.10, Y = 0.10, Z = 0.10 }, SKIN)
    for _, side in ipairs({ -1, 1 }) do
        part(character, assets, eyes, "sphere", { X = SHOULDERS.X, Y = side * 19, Z = SHOULDERS.Z },
            { X = 0.14, Y = 0.14, Z = 0.14 }, color)
    end
    local head = pivot(character, assets, eyes, { X = -3, Y = 0, Z = -2 })
    part(character, assets, head, "sphere", { X = 0, Y = 0, Z = 0 }, { X = 0.26, Y = 0.26, Z = 0.26 }, SKIN)
    part(character, assets, head, "cube", { X = 12, Y = 0, Z = 2 }, { X = 0.05, Y = 0.20, Z = 0.07 }, BLACK)

    -- The arms keep their place under the camera at pitch 0, now relative to the shoulders.
    local arms = pivot(character, assets, eyes, SHOULDERS)
    local at, camera = character.Arms.RelativeLocation, character.PlayerView.RelativeLocation
    local rest = { X = at.X + camera.X - SHOULDERS.X, Y = at.Y + camera.Y - SHOULDERS.Y, Z = at.Z + camera.Z - SHOULDERS.Z }
    character.Arms:K2_AttachToComponent(arms, FName("None"), 0, 0, 0, false)
    character.Arms:K2_SetRelativeLocation(rest, false, {}, true)

    local legs = {}
    for i, side in ipairs({ -1, 1 }) do
        legs[i] = {
            side = side,
            thigh = part(character, assets, root, "cylinder", { X = 0, Y = 0, Z = 0 },
                { X = 0.15, Y = 0.15, Z = THIGH / 100 }, PANTS),
            shin = part(character, assets, root, "cylinder", { X = 0, Y = 0, Z = 0 },
                { X = 0.12, Y = 0.12, Z = SHIN / 100 }, PANTS),
            foot = part(character, assets, root, "cube", { X = 0, Y = 0, Z = 0 }, { X = 0.24, Y = 0.10, Z = ANKLE / 100 },
                BLACK),
        }
    end
    figures[character:GetAddress()] = {
        path = util.pathOf(character), address = character:GetAddress(),
        eyes = eyes, root = root, head = head, arms = arms, legs = legs,
        damping = character.PlayerViewPitchDamping, phase = 0, pace = 0,
    }
end

-- Two segments from root toward target, the joint bent forward (+X): the joint and where the end reached.
local function bend(root, target, a, b)
    local dx, dy, dz = target.X - root.X, target.Y - root.Y, target.Z - root.Z
    local dist = math.max(0.01, math.sqrt(dx * dx + dy * dy + dz * dz))
    local ux, uy, uz = dx / dist, dy / dist, dz / dist
    local reach = math.max(math.abs(a - b) + 0.1, math.min(a + b - 0.1, dist))
    local along = (a * a - b * b + reach * reach) / (2 * reach)
    -- Forward without its part along the limb; straight up when the limb itself points forward.
    local wx, wy, wz = 1 - ux * ux, -ux * uy, -ux * uz
    local wl = math.sqrt(wx * wx + wy * wy + wz * wz)
    if wl < 0.01 then wx, wy, wz, wl = 0, 0, 1, 1 end
    local out = math.sqrt(math.max(0, a * a - along * along)) / wl
    return { X = root.X + ux * along + wx * out, Y = root.Y + uy * along + wy * out, Z = root.Z + uz * along + wz * out },
        { X = root.X + ux * reach, Y = root.Y + uy * reach, Z = root.Z + uz * reach }
end

-- A cylinder (upright, 100 tall before scaling) between two points.
local function place(comp, from, to)
    local dx, dy, dz = to.X - from.X, to.Y - from.Y, to.Z - from.Z
    comp:K2_SetRelativeLocationAndRotation(
        { X = (from.X + to.X) / 2, Y = (from.Y + to.Y) / 2, Z = (from.Z + to.Z) / 2 },
        { Pitch = -math.deg(math.atan(math.sqrt(dx * dx + dy * dy), dz)), Yaw = math.deg(math.atan(dy, dx)), Roll = 0 },
        false, {}, true)
end

local function pose(character, figure, dt)
    local pitch = character:GetBaseAimRotation().Pitch
    if pitch > 180 then pitch = pitch - 360 end
    if pitch ~= figure.pitch then
        figure.pitch = pitch
        figure.head:K2_SetRelativeRotation({ Pitch = pitch, Yaw = 0, Roll = 0 }, false, {}, true)
        figure.arms:K2_SetRelativeRotation({ Pitch = pitch * figure.damping, Yaw = 0, Roll = 0 }, false, {}, true)
    end

    -- The step follows the movement in the character's own axes (X forward, Y right).
    local velocity = character:GetVelocity()
    local yaw = math.rad(character:K2_GetActorRotation().Yaw)
    local forward = velocity.X * math.cos(yaw) + velocity.Y * math.sin(yaw)
    local right = velocity.Y * math.cos(yaw) - velocity.X * math.sin(yaw)
    local speed = math.sqrt(forward * forward + right * right)
    local pace = math.min(1, speed / WALK_SPEED)
    local eye, floor = figure.eyes.RelativeLocation.Z, -figure.root.CapsuleHalfHeight
    if pace == 0 and figure.pace < 0.01 and eye == figure.eye and floor == figure.floor then return end
    figure.eye, figure.floor = eye, floor
    figure.pace = figure.pace + (pace - figure.pace) * math.min(1, dt * 10)
    figure.phase = (figure.phase + speed * CADENCE * dt) % (2 * math.pi)
    if speed > 1 then figure.dirX, figure.dirY = forward / speed, right / speed end

    local hipZ = eye + HIP_Z
    -- Crouched, the hips are just above the floor: lift the feet only as far as the legs have room.
    local lift = LIFT * figure.pace * math.min(1, math.max(0, (hipZ - floor - ANKLE) / (THIGH + SHIN)))
    for i, leg in ipairs(figure.legs) do
        local phase = figure.phase + (i - 1) * math.pi
        local step = STRIDE * figure.pace * math.sin(phase)
        local hip = { X = HIP_X, Y = leg.side * HIP_Y, Z = hipZ }
        local target = {
            X = HIP_X + (figure.dirX or 1) * step,
            Y = leg.side * HIP_Y + (figure.dirY or 0) * step,
            Z = floor + ANKLE + lift * math.max(0, math.cos(phase)),
        }
        local knee, ankle = bend(hip, target, THIGH, SHIN)
        place(leg.thigh, hip, knee)
        place(leg.shin, knee, ankle)
        leg.foot:K2_SetRelativeLocation({ X = ankle.X + 6, Y = ankle.Y, Z = ankle.Z - ANKLE / 2 }, false, {}, true)
    end
end

function avatar.tick(now)
    local dt = math.min(0.1, now - (lastTick or now))
    lastTick = now
    for key, figure in pairs(figures) do
        local character = util.resolve(figure.path, figure.address)
        if character then pose(character, figure, dt) else figures[key] = nil end
    end
end

-- Host: the PlayerIds of the host and its guests, "id,id,...", sent to each guest when it changes.
local sentPresent = {} -- guest controller address -> what it got last

local function playerIdOf(pc)
    local ps = pc.PlayerState
    return ps and ps:IsValid() and ps:GetPlayerId() or nil
end

function avatar.hostTick(pc, guestControllers)
    util.forgetGone(sentPresent, guestControllers)
    local ids = {}
    for _, controller in ipairs(guestControllers) do ids[#ids + 1] = playerIdOf(controller) end
    ids[#ids + 1] = playerIdOf(pc)
    table.sort(ids)
    local text = table.concat(ids, ",")
    for _, guest in ipairs(guestControllers) do
        local key = guest:GetAddress()
        if sentPresent[key] ~= text then
            net.toGuest(guest, "PRESENT", text)
            sentPresent[key] = text
        end
    end
end

-- Guest: the characters of players the host does not list are hidden and lose their collision (an invisible capsule
-- would block the way); listed again (a newcomer before the host's list reaches here), they come back.
local present = nil -- PlayerId -> true, from the host; nil until its first list
local hiddenHere = {} -- character address -> { collision = what it had }

net.on("PRESENT", function(_, payload)
    present = {}
    for id in payload:gmatch("-?%d+") do present[tonumber(id)] = true end
end)

local function describe(character, ps)
    local function field(read)
        local ok, value = pcall(read)
        return ok and tostring(value) or "?"
    end
    return string.format("player %s, role %s, torn off %s",
        field(function() return ps and ps:IsValid() and ps:GetPlayerId() or "gone" end),
        field(function() return character.Role end), field(function() return character.bTearOff end))
end

function avatar.guestTick(characters)
    if not present then return end
    local still = {}
    for _, character in ipairs(characters) do
        if not character:IsLocallyControlled() then
            local key = character:GetAddress()
            local ps = character.PlayerState
            local id = ps and ps:IsValid() and ps:GetPlayerId() or nil
            local gone = not (id and present[id])
            local hidden = hiddenHere[key]
            if gone and not hidden then
                hidden = { collision = character:GetActorEnableCollision() }
                character:SetActorHiddenInGame(true)
                character:SetActorEnableCollision(false)
                util.log("hid the character of a player the host does not list (" .. describe(character, ps) .. ")")
            elseif not gone and hidden then
                character:SetActorHiddenInGame(false)
                character:SetActorEnableCollision(hidden.collision)
                hidden = nil
            end
            still[key] = hidden
        end
    end
    hiddenHere = still
end

function avatar.hiddenCount()
    local count = 0
    for _ in pairs(hiddenHere) do count = count + 1 end
    return count
end

function avatar.reset()
    figures = {}
    lastTick = nil
    sentPresent, present, hiddenHere = {}, nil, {}
end

return avatar
