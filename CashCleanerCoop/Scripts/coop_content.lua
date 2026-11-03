-- What containers hold, as the host's game draws it. Part of the content are objects of their own (Content), which
-- replicate; the rest are instances in instanced mesh components the container makes at runtime (InstanceCollections:
-- bills of one denomination each, coins of one kind, a statue), which never reach the guest: a box looked empty there
-- although F took bills out of it, and an open stash showed 15 of its 311 items. The host sends a container's instances
-- whenever their numbers, materials or a sample of their data change (see signature), and the guest gives its replica
-- instanced mesh components of its own with the same instances: mesh, material (one per denomination), transforms and
-- per-instance data (the bills' look).
local util = require("coop_util")
local net = require("coop_net")
local objects = require("coop_objects")

local content = {}

local SCAN_INTERVAL = 2.0 -- containers rarely come and go; between scans the host only reads the ones it found
local CHECKS_PER_TICK = 16 -- containers whose instance counts are read in one host tick (four ticks a second)
-- Bytes of snapshots a guest gets in one host tick. A container holds up to 4500 items (a bill's line is ~170 bytes),
-- so a snapshot streams over as many ticks as it takes, and the replication of everything else keeps its share.
local SEND_BUDGET = 12000
local RECHECK_INTERVAL = 2.0 -- how often the guest looks whether its replicas still have the components it made
local SAMPLED_INSTANCES = 6 -- instances of a collection whose data goes into its signature (see signature)

local function collections(container)
    local list = {}
    container.InstanceCollections:ForEach(function(_, element)
        local ism = element:get()
        if ism:IsValid() then list[#list + 1] = ism end
    end)
    return list
end

-- Host ------------------------------------------------------------------------------------------

-- containers found by the last scan; the next one to read; id -> what its collections looked like when last read;
-- guest controller address -> { sent = id -> the look that guest was sent, queue = lines on their way, at = the next }
local host = { list = {}, nextScan = 0, cursor = 1, signatures = {}, streams = {} }

local function scan(world)
    host.list = {}
    local sub = util.findInWorld("InteractiveObjectSubsystem", world)
    if not sub then return end
    sub.ObjectsList:ForEach(function(_, element)
        local obj = element:get()
        if obj:IsValid() and obj.ContainerComponent:IsValid() then
            host.list[#host.list + 1] = { path = util.pathOf(obj), address = obj:GetAddress() }
        end
    end)
end

local function num(value)
    if value == 0 then return "0" end
    return string.format("%.9g", value)
end

local function assetPath(asset)
    if not asset:IsValid() then return "-" end
    -- A material made at runtime cannot be loaded by path; its parent can.
    if util.className(asset) == "MaterialInstanceDynamic" and asset.Parent:IsValid() then asset = asset.Parent end
    return util.pathOf(asset)
end

-- Cheap enough for every container every second: per collection, how many instances it has, whether it shows, its
-- material, and the sum of the data of a few instances spread through it. The numbers alone missed a wash: the same bills
-- came out of the washer clean, as other per-instance data, and the guest's stayed dirty (28.10, in play).
local function signature(obj)
    local parts = {}
    for _, ism in ipairs(collections(obj.ContainerComponent)) do
        local count, custom = ism:GetInstanceCount(), ism.NumCustomDataFloats
        local sum = 0
        -- Without the sample (an array this cannot read) the counts still tell, as before.
        if custom > 0 and count > 0 then
            pcall(function()
                local data = ism.PerInstanceSMCustomData
                for i = 0, count - 1, math.max(1, count // SAMPLED_INSTANCES) do
                    for k = 1, custom do
                        local value = data[i * custom + k]
                        if type(value) == "userdata" then value = value:get() end
                        sum = sum + (tonumber(value) or 0)
                    end
                end
            end)
        end
        parts[#parts + 1] = string.format("%d%s %s %.9g", count, ism:IsVisible() and "" or "h", assetPath(ism:GetMaterial(0)), sum)
    end
    return table.concat(parts, ",")
end

-- The whole content as lines: H id, then per collection C (where it hangs, mesh, material, floats per instance, shown,
-- count) and an I line per instance (transform in the collection's space, then its floats), then E id.
local function snapshot(id, obj)
    local lines = { "H " .. id }
    for index, ism in ipairs(collections(obj.ContainerComponent)) do
        local count, custom, parent = ism:GetInstanceCount(), ism.NumCustomDataFloats, ism:GetAttachParent()
        lines[#lines + 1] = string.format("C %d %d %s|%s|%s|%d|%d|%d", id, index,
            parent:IsValid() and parent:GetFName():ToString() or "-", assetPath(ism.StaticMesh), assetPath(ism:GetMaterial(0)),
            custom, ism:IsVisible() and 1 or 0, count)
        local values = {}
        if custom > 0 and count > 0 then
            ism.PerInstanceSMCustomData:ForEach(function(_, element) values[#values + 1] = num(element:get()) end)
        end
        for i = 0, count - 1 do
            local t = {}
            ism:GetInstanceTransform(i, t, false)
            local l, q, s = t.Translation, t.Rotation, t.Scale3D
            local line = string.format("I %d %d %.2f %.2f %.2f %.5f %.5f %.5f %.5f %.4g %.4g %.4g", id, index, l.X, l.Y, l.Z,
                q.X, q.Y, q.Z, q.W, s.X, s.Y, s.Z)
            if custom > 0 and #values >= (i + 1) * custom then
                line = line .. " " .. table.concat(values, " ", i * custom + 1, (i + 1) * custom)
            end
            lines[#lines + 1] = line
        end
    end
    lines[#lines + 1] = "E " .. id
    return lines
end

function content.hostTick(world, guestControllers, now)
    if now >= host.nextScan then
        host.nextScan = now + SCAN_INTERVAL
        scan(world)
    end
    local count = #host.list
    for _ = 1, math.min(count, CHECKS_PER_TICK) do
        if host.cursor > count then host.cursor = 1 end
        local ref = host.list[host.cursor]
        host.cursor = host.cursor + 1
        local obj = util.resolve(ref.path, ref.address)
        local id = obj and objects.hostIdOf(obj)
        if id then
            local ok, current = pcall(signature, obj)
            if ok then host.signatures[id] = { text = current, path = ref.path, address = ref.address } end
        end
    end
    local present, built = {}, {}
    for _, pc in ipairs(guestControllers) do
        local key = pc:GetAddress()
        present[key] = true
        local stream = host.streams[key] or { sent = {}, queue = {}, at = 1 }
        host.streams[key] = stream
        -- What changed is queued once the last of the queue is out, as much as a tick sends (at least one container).
        if stream.at > #stream.queue then
            stream.queue, stream.at = {}, 1
            local size = 0
            for id, current in pairs(host.signatures) do
                if size >= SEND_BUDGET then break end
                if stream.sent[id] ~= current.text then
                    local obj = util.resolve(current.path, current.address)
                    if stream.sent[id] == nil and current.text == "" then
                        -- never had content to draw
                    elseif obj then
                        util.trace("content " .. id .. " sent: " .. current.text:sub(1, 120))
                        if not built[id] then
                            local ok, lines = pcall(snapshot, id, obj)
                            built[id] = ok and lines or false
                            if not ok then util.log("content of " .. id .. ": " .. tostring(lines)) end
                        end
                        for _, line in ipairs(built[id] or {}) do
                            stream.queue[#stream.queue + 1] = line
                            size = size + #line + 1
                        end
                    end
                    stream.sent[id] = current.text
                end
            end
        end
        local chunk, size = {}, 0
        while stream.at <= #stream.queue do
            local line = stream.queue[stream.at]
            if size > 0 and size + #line > SEND_BUDGET then break end
            chunk[#chunk + 1] = line
            size = size + #line + 1
            stream.at = stream.at + 1
        end
        if #chunk > 0 then net.toGuestBatched(pc, "CT", chunk, "\n") end
    end
    for key in pairs(host.streams) do
        if not present[key] then host.streams[key] = nil end
    end
end

-- Guest -----------------------------------------------------------------------------------------

-- id -> the snapshot coming in; id -> the last one, not given to its replica yet; id -> index -> the instanced mesh
-- component made for that collection { path, address }; id -> the last snapshot given to its replica
local guest = { building = {}, pending = {}, components = {}, applied = {}, nextCheck = 0 }
local ismClass, sceneClass = nil, nil
local IDENTITY = { Translation = { X = 0, Y = 0, Z = 0 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
local KEEP_RELATIVE = 0 -- EAttachmentRule::KeepRelative

local function componentNamed(obj, name)
    sceneClass = sceneClass or StaticFindObject("/Script/Engine.SceneComponent")
    for _, element in ipairs(obj:K2_GetComponentsByClass(sceneClass) or {}) do
        local ok, comp = pcall(function() return element:get() end)
        if not ok then comp = element end
        if comp:IsValid() and comp:GetFName():ToString() == name then return comp end
    end
    return obj:K2_GetRootComponent()
end

local function asset(path, current, loaded)
    if path == "-" then return nil end
    if current:IsValid() and util.pathOf(current) == path then return current end
    if loaded[path] == nil then
        util.trace("content " .. path)
        local ok, found = pcall(LoadAsset, path)
        loaded[path] = ok and found and found:IsValid() and found or false
    end
    return loaded[path] or nil
end

-- A component made earlier, if it still hangs on this replica: a destroyed one stays a valid object until garbage
-- collection, and one made for a replica the game has since replaced belongs to the old one.
local function liveComponent(ref, obj)
    local ism = ref and util.resolve(ref.path, ref.address)
    if not ism then return nil end
    local ok, alive = pcall(function()
        return ism:GetOwner():GetAddress() == obj:GetAddress() and ism:GetAttachParent():IsValid()
    end)
    return ok and alive and ism or nil
end

local function collectionComponent(id, obj, index, parent)
    local made = guest.components[id] or {}
    guest.components[id] = made
    local ism = liveComponent(made[index], obj)
    if ism then return ism end
    ismClass = ismClass or StaticFindObject("/Script/Engine.InstancedStaticMeshComponent")
    ism = obj:AddComponentByClass(ismClass, true, IDENTITY, false)
    ism:K2_AttachToComponent(componentNamed(obj, parent), FName("None"), KEEP_RELATIVE, KEEP_RELATIVE, KEEP_RELATIVE, false)
    ism:SetCastShadow(false)
    ism:SetCollisionEnabled(0)
    made[index] = { path = util.pathOf(ism), address = ism:GetAddress() }
    return ism
end

local function fill(ism, col, loaded)
    local mesh = asset(col.mesh, ism.StaticMesh, loaded)
    if mesh and (not ism.StaticMesh:IsValid() or ism.StaticMesh:GetAddress() ~= mesh:GetAddress()) then ism:SetStaticMesh(mesh) end
    local material = asset(col.material, ism:GetMaterial(0), loaded)
    if material then ism:SetMaterial(0, material) end
    if ism.NumCustomDataFloats ~= col.custom then ism:SetNumCustomDataFloats(col.custom) end
    ism:ClearInstances()
    if #col.transforms > 0 then ism:AddInstances(col.transforms, false, false, false) end
    local last = #col.values
    for k, value in ipairs(col.values) do
        local i, slot = (k - 1) // col.custom, (k - 1) % col.custom
        ism:SetCustomDataValue(i, slot, value, k == last)
    end
    ism:SetVisibility(col.visible, false)
end

local function apply(id)
    local obj = objects.guestObject(id)
    if not obj then return false end
    local shot = guest.pending[id]
    local loaded = {}
    for index, col in pairs(shot.cols) do
        if col.count > 0 then fill(collectionComponent(id, obj, index, col.parent), col, loaded) end
    end
    -- Collections the host no longer has, or has emptied, keep their component, emptied.
    for index, ref in pairs(guest.components[id] or {}) do
        local col = shot.cols[index]
        if not col or col.count == 0 then
            local ism = liveComponent(ref, obj)
            if ism then ism:ClearInstances() end
        end
    end
    guest.pending[id], guest.applied[id] = nil, shot
    return true
end

local function tryApply(id)
    local ok, done = pcall(apply, id)
    if not ok then
        util.log("content of " .. id .. ": " .. tostring(done))
        guest.pending[id] = nil
    end
end

net.on("CT", function(_, payload)
    for line in payload:gmatch("[^\n]+") do
        local kind, rest = line:match("^(%a) (.*)$")
        if kind == "H" then
            guest.building[tonumber(rest)] = { cols = {} }
        elseif kind == "C" then
            local id, index, parent, mesh, material, custom, visible, count =
                rest:match("^(%d+) (%d+) ([^|]*)|([^|]*)|([^|]*)|(%d+)|(%d)|(%d+)$")
            local shot = id and guest.building[tonumber(id)]
            if shot then
                shot.cols[tonumber(index)] = { parent = parent, mesh = mesh, material = material, custom = tonumber(custom),
                    visible = visible == "1", count = tonumber(count), transforms = {}, values = {} }
            end
        elseif kind == "I" then
            local id, index, numbers = rest:match("^(%d+) (%d+) (.*)$")
            local shot = id and guest.building[tonumber(id)]
            local col = shot and shot.cols[tonumber(index)]
            if col then
                local v = {}
                for value in numbers:gmatch("%S+") do v[#v + 1] = tonumber(value) end
                col.transforms[#col.transforms + 1] = { Translation = { X = v[1], Y = v[2], Z = v[3] },
                    Rotation = { X = v[4], Y = v[5], Z = v[6], W = v[7] }, Scale3D = { X = v[8], Y = v[9], Z = v[10] } }
                for k = 11, #v do col.values[#col.values + 1] = v[k] end
            end
        elseif kind == "E" then
            local id = tonumber(rest)
            local shot = guest.building[id]
            guest.building[id] = nil
            if shot then
                guest.pending[id] = shot
                tryApply(id)
            end
        end
    end
end)

-- Snapshots that came before their replica was bound are given to it here. A replica the game made anew (one that went
-- out of the guest's range and came back) has lost the components made for it; it gets them again from the last
-- snapshot, which the host would not send again unless the content changed.
function content.guestTick(now)
    if now >= guest.nextCheck then
        guest.nextCheck = now + RECHECK_INTERVAL
        for id, shot in pairs(guest.applied) do
            local obj = not guest.pending[id] and objects.guestObject(id)
            local made = guest.components[id] or {}
            for index, col in pairs(obj and shot.cols or {}) do
                if col.count > 0 and not liveComponent(made[index], obj) then guest.pending[id] = shot end
            end
        end
    end
    for id in pairs(guest.pending) do tryApply(id) end
end

function content.reset()
    host.list, host.nextScan, host.cursor, host.signatures, host.streams = {}, 0, 1, {}, {}
    guest.building, guest.pending, guest.components, guest.applied, guest.nextCheck = {}, {}, {}, {}, 0
end

return content
