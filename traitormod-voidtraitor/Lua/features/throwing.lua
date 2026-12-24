-- Throwing and placing any item (client half: Void traitor pack Lua/client/throwing.lua). F starts winding up the
-- item in hand, or the one under the cursor in the inventory, and the left mouse button throws it; X reaches out with
-- it the same way and the left mouse button lets it go where the hand is. Grenades and other items the game throws
-- itself keep its controls and swing, but leave from the hand as any thrown item. A thrown item flies to the point the
-- player aims at with just the force that takes, as far as the wind-up reaches, below the ceiling. The server times
-- every wind-up itself and checks every request; nearby clients get a short start/stop message and animate the arms
-- themselves.
local NET_REQUEST = "VoidTraitor_Throw"
local NET_STATE = "VoidTraitor_ThrowState"

local ACTION_THROW, ACTION_PLACE, ACTION_RELEASE, ACTION_CANCEL = 0, 1, 2, 3
local ACTION_AIM, ACTION_AIM_THROW, ACTION_AIM_END = 4, 5, 6
-- one item per hand
local MAX_ITEMS = 2

local COOLDOWN = 0.4
-- the wind-up, the speed and the mass and arm penalties must match the trajectory the client draws
local CHARGE_TIME = 1
-- m/s of a light item at full wind-up: the speed the game gives a grenade (ThrowForce 3.5, impulse x3 in Throwable)
local MAX_SPEED = 10.5
-- share of the speed a throw gets without any wind-up
local MIN_CHARGE = 0.2
-- items up to the mass of a frag grenade fly at full speed; heavier ones lose speed with the square root of
-- their mass, so a crate (mass 7) still flies about half as fast
local LIGHT_MASS = 1.5
local MIN_MASS_FACTOR = 0.1
-- a fully injured throwing arm halves the speed; the game measures arm damage the same way for aim wobble
local ARM_DAMAGE_PENALTY = 0.5
-- NetConfig.MaxPhysicsBodyVelocity: the server reports an error for faster bodies when it syncs them
local MAX_BODY_VELOCITY = 64
-- the physics world's gravity in m/s^2, as the client's trajectory line
local GRAVITY = -9.82
-- Throwable: the impulse is the throw force times 3 per unit of mass
local GRENADE_IMPULSE = 3
-- a ceiling is looked for this far (m) above points this far (m) apart along the way, as far as MAX_CEILING_POINTS go,
-- so that a door's lintel is not missed; a thrown item stays CEILING_MARGIN (m) below it
local CEILING_SEARCH = 10
local CEILING_SPACING = 0.25
local MAX_CEILING_POINTS = 48
local CEILING_MARGIN = 0.1
-- under a ceiling the arc gets flatter by this angle at a time; throws less than MIN_ACROSS (m) across stay as they are
local ANGLE_STEP = math.rad(2)
local MIN_ACROSS = 0.1
-- how deep (m) in a wall the physics itself leaves an item that lies on it
local MAX_WALL_DEPTH = 0.01
-- a point a client may name as its aim, in world units: anything beyond is not a place in the level
local MAX_COORDINATE = 10000000
-- slack for the hand position the client measured a moment ago, in world units
local REACH_TOLERANCE = 100
-- clients farther away than this cannot see the character and get no arm animation
local VIEW_DISTANCE = 3000
-- after the click a grenade still finishes the game's swing before it leaves the hand
local GRENADE_SWING_TIME = 1
-- ServerLog.MessageType.ItemInteraction
local LOG_ITEM_INTERACTION = 1

local HANDS = {
    { Slot = InvSlotType.RightHand, Limb = LimbType.RightHand },
    { Slot = InvSlotType.LeftHand, Limb = LimbType.LeftHand },
}

-- client -> { Action, Character, Items, Start } between the key press and the click
local pending = {}
local lastStart = {}
-- thrown item -> { CollidesWith, DontCleanUp } as they were before the throw, given back once it hits something; without
-- them after that, and for a grenade the game threw itself. keepOutOfWalls keeps the item's last place here too
local flying = {}
local watchingFlight = false
-- client -> { Character, Item, Throwable, Start, Charge, Thrown, Target, Hand } while it aims a grenade
local aiming = {}
local watchingRelease = false
local flightCollisions = bit32.bor(Physics.CollisionWall, Physics.CollisionLevel)

local function canAct(character)
    return character ~= nil and not character.Removed and not character.IsDead and character.AllowInput
        and not character.IsKnockedDown and not character.LockHands and character.Inventory ~= nil
        and character.AnimController.GetLimb(LimbType.RightHand) ~= nil
end

local function ownsItem(character, item)
    return not item.Removed and item.body ~= nil and item.ParentInventory ~= nil and not item.ParentInventory.Locked
        and not item.IsStuckInHandSlot and item.GetRootInventoryOwner() == character
end

local function isHeld(character, item)
    for _, hand in ipairs(HANDS) do
        if character.Inventory.IsInLimbSlot(item, hand.Slot) then return true end
    end
    return false
end

local function armDamage(character, item)
    local health, anim = character.CharacterHealth, character.AnimController
    local damage, held = 0, false
    for _, hand in ipairs(HANDS) do
        if character.Inventory.IsInLimbSlot(item, hand.Slot) then
            held = true
            damage = damage + health.GetLimbDamage(anim.GetLimb(hand.Limb), AfflictionPrefab.DamageType)
        end
    end
    if not held then
        damage = health.GetLimbDamage(anim.GetLimb(LimbType.RightHand), AfflictionPrefab.DamageType)
    end
    return math.min(damage, 1)
end

local function windUp(charge)
    return MIN_CHARGE + (1 - MIN_CHARGE) * charge
end

-- The height (m) above the start of a flight with this velocity once it is across (m) from the start, slowed by the
-- body's damping as the physics does it; nil when it never gets that far.
local function heightAt(vx, vy, across, damping)
    local g = -GRAVITY
    if damping < 0.001 then
        local time = across / vx
        return vy * time - g * time * time / 2
    end
    local slowed = damping * across / vx
    if slowed >= 1 then return nil end
    local time = -math.log(1 - slowed) / damping
    return (vy + g / damping) * slowed / damping - g * time / damping
end

-- Whether a throw at this speed and angle passes below every ceiling, given as { Across, Room } in m from the start.
local function clearsCeilings(speed, angle, ceilings, damping)
    local vx, vy = speed * math.cos(angle), speed * math.sin(angle)
    for _, ceiling in ipairs(ceilings) do
        local height = heightAt(vx, vy, ceiling.Across, damping)
        if height ~= nil and height > ceiling.Room then return false end
    end
    return true
end

-- The speed (m/s) a throw at this angle needs to reach the point across and up (m) from the start, made up for the
-- body's damping over the time it takes, as far as maxSpeed allows.
local function speedAt(angle, across, up, maxSpeed, damping)
    local speed = across / math.cos(angle) * math.sqrt(-GRAVITY / (2 * (across * math.tan(angle) - up)))
    local time = across / (speed * math.cos(angle))
    return math.min(speed / math.max(0.5, 1 - damping * time / 2), maxSpeed)
end

-- The velocity (m/s) of the gentlest throw from start that reaches target (world positions): the nearer the point, the
-- softer the throw. It leaves half way between straight up and the point, at the speed that needs, made up for the
-- body's damping (an item's lineardamping) over the time it takes; the wind-up only limits that speed, and a point
-- beyond it is fallen short of. Where that arc would touch a ceiling (ceilingsAlong) it gets flatter and the throw
-- harder until it passes below.
local function launchVelocity(start, target, maxSpeed, damping, ceilings)
    local offset = ConvertUnits.ToSimUnits(target - start)
    local across = math.abs(offset.X)
    local rise = offset.Y + offset.Length()
    local angle = math.atan2(rise, across)
    local speed = math.sqrt(-GRAVITY * rise)
    local acrossSpeed = speed * math.cos(angle)
    local time = acrossSpeed > 0.01 and across / acrossSpeed or speed * math.sin(angle) / -GRAVITY
    speed = math.min(speed / math.max(0.5, 1 - damping * time / 2), maxSpeed)
    if across > MIN_ACROSS then
        local lowest = math.atan2(offset.Y, across)
        while angle - ANGLE_STEP > lowest and not clearsCeilings(speed, angle, ceilings, damping) do
            angle = angle - ANGLE_STEP
            speed = speedAt(angle, across, offset.Y, maxSpeed, damping)
        end
    end
    return Vector2((offset.X >= 0 and 1 or -1) * math.cos(angle), math.sin(angle)) * speed
end

local function throwSpeed(character, item, charge)
    local massFactor = math.max(MIN_MASS_FACTOR, math.min(1, math.sqrt(LIGHT_MASS / item.body.Mass)))
    return MAX_SPEED * windUp(charge) * massFactor * (1 - ARM_DAMAGE_PENALTY * armDamage(character, item))
end

local function sendState(character, action, items)
    for _, client in pairs(Client.ClientList) do
        local viewer = client.Character
        if viewer == nil or viewer.IsDead
            or Vector2.Distance(viewer.WorldPosition, character.WorldPosition) < VIEW_DISTANCE then
            local message = Networking.Start(NET_STATE)
            message.WriteUInt16(character.ID)
            message.WriteByte(action)
            message.WriteByte(#items)
            for _, item in ipairs(items) do message.WriteUInt16(item.ID) end
            Networking.Send(message, client.Connection)
        end
    end
end

-- Lua reaches a body's contacts only once their types are registered
LuaUserData.RegisterType("FarseerPhysics.Dynamics.Contacts.ContactEdge")
LuaUserData.RegisterType("FarseerPhysics.Dynamics.Contacts.Contact")
-- whether the item touches something: in flight it collides with walls and the level alone
local function touchesSomething(item)
    local edge = item.body.FarseerBody.ContactList
    while edge ~= nil do
        if edge.Contact.IsTouching and edge.Contact.Enabled then return true end
        edge = edge.Next
    end
    return false
end

-- A fast item gets into a wall by up to a step of its flight before the physics pushes it out. Rooms often end right at
-- the floor, so its centre may be below the room by then, and the game takes such an item for overboard and moves it out
-- to sea (Item.FindHull, Item.UpdateTransform). Called every frame, after the physics step and before the items update,
-- this puts the centre back to where an item that only touches the wall has it; the bounce stays with the physics.
--   flight    remembers where the item was a frame ago: Last, Submarine
local function keepOutOfWalls(item, flight)
    local body = item.body
    local position = body.SimPosition
    if flight.Last ~= nil and flight.Submarine == item.Submarine then
        local half = body.Radius > 0 and body.Radius or math.min(body.Width, body.Height) / 2
        local move = position - flight.Last
        local length = move.Length()
        if length > half / 2 and Submarine.PickBody(flight.Last, position + move * (half / length), nil,
            flightCollisions) ~= nil then
            local normal, offset = Submarine.LastPickedNormal, position - Submarine.LastPickedPosition
            local depth = half - (offset.X * normal.X + offset.Y * normal.Y)
            if depth > MAX_WALL_DEPTH then
                position = position + normal * depth
                body.SetTransform(position, body.Rotation)
            end
        end
    end
    flight.Last, flight.Submarine = position, item.Submarine
end

local function endFlight(item, flight)
    if flight.CollidesWith == nil then return end
    item.body.CollidesWith = flight.CollidesWith
    item.body.FarseerBody.IsBullet = false
    item.DontCleanUp = flight.DontCleanUp
    flight.CollidesWith = nil
end

-- Every frame while something flies, so that an item that has hit a wall stops on the very next platform below. An
-- item that leaves the station's rooms has no platform left to pass and could sink in the open sea for a long while,
-- so it is no longer watched there.
local function watchFlight()
    for item, flight in pairs(flying) do
        if item.Removed or item.body == nil then
            flying[item] = nil
        elseif item.CurrentHull == nil and item.ParentInventory == nil then
            endFlight(item, flight)
            flying[item] = nil
        elseif item.ParentInventory ~= nil
            or (item.body.LinearVelocity.LengthSquared() < 0.01 and touchesSomething(item)) then
            endFlight(item, flight)
            if item.ParentInventory == nil then
                -- the game sends the place of a lying item only every half a minute (Item.UpdateNetPosition), and until
                -- then a player whose own bounce went another way would see it elsewhere
                item.PositionUpdateInterval = 0
                -- SS14's artifacts react to landing after a throw (gamemodes/station/xenoarch.lua)
                Hook.Call("VoidTraitor.ThrownItemLanded", item)
            end
            flying[item] = nil
        else
            keepOutOfWalls(item, flight)
            if flight.CollidesWith ~= nil and touchesSomething(item) then
                -- past the first wall it falls as anything does, onto the next platform
                endFlight(item, flight)
            elseif flight.CollidesWith ~= nil and item.InWater then
                -- water holds a bullet body back ten times less (Item.ApplyWaterForces); in water it moves as any item
                item.body.FarseerBody.IsBullet = false
            end
        end
    end
    if next(flying) == nil then
        watchingFlight = false
        Hook.Remove("think", "Traitormod.Throwing.Flight")
    end
end

-- flight: what endFlight gives back, empty for a grenade the game threw itself
local function watchLanding(item, flight)
    flying[item] = flight
    if not watchingFlight then
        watchingFlight = true
        Hook.Add("think", "Traitormod.Throwing.Flight", watchFlight)
    end
end

-- A point in the hand, in sim units, if it is within arm's reach and no wall is in between. F and X take it from the
-- client, as the server's own arm is not in their wind-up or placing pose; a grenade's comes from the game's swing.
local function handPosition(character, item, point)
    local anim = character.AnimController
    local torso = anim.GetLimb(LimbType.Torso) or anim.MainLimb
    -- the held item's centre may stick out past the hand by half its length; a plain Lua number would go to the
    -- overload for whole numbers
    local reach = ConvertUnits.ToDisplayUnits(Single(anim.ArmLength)) + math.max(item.Rect.Width, item.Rect.Height) / 2
        + REACH_TOLERANCE
    -- written as "not <=" so that a NaN from the client is refused too
    if not (Vector2.Distance(point, torso.WorldPosition) <= reach) then return nil end
    local target = ConvertUnits.ToSimUnits(point)
    if character.Submarine ~= nil then target = target - character.Submarine.SimPosition end
    if Submarine.PickBody(character.SimPosition, target, nil, Physics.CollisionWall) ~= nil then return nil end
    return target
end

-- The room (m) from the start's height up to the ceiling at points along the way to target, less half the item and a
-- margin, as { Across, Room } from the start; points with no ceiling within CEILING_SEARCH are left out. The client's
-- line asks the same.
local function ceilingsAlong(character, start, target, item)
    local offset = character.Submarine ~= nil and character.Submarine.SimPosition or Vector2(0, 0)
    local from = ConvertUnits.ToSimUnits(start) - offset
    local across = ConvertUnits.ToSimUnits(target.X - start.X)
    local below = ConvertUnits.ToSimUnits(math.max(item.Rect.Width, item.Rect.Height)) / 2 + CEILING_MARGIN
    local ceilings = {}
    local side = across >= 0 and 1 or -1
    for step = 1, math.min(math.floor(math.abs(across) / CEILING_SPACING), MAX_CEILING_POINTS) do
        local point = from + Vector2(side * step * CEILING_SPACING, 0)
        if Submarine.PickBody(point, point + Vector2(0, CEILING_SEARCH), nil, flightCollisions) ~= nil then
            ceilings[#ceilings + 1] = {
                Across = step * CEILING_SPACING, Room = Submarine.LastPickedPosition.Y - from.Y - below }
        end
    end
    return ceilings
end

-- Like Throwable: drop the item and push it; until it hits something it flies through platforms. It leaves from the
-- hand, or from the shoulder when the hand is beyond a wall, towards the point the client aims at: the same start and
-- arc as the line the client draws.
local function throw(character, item, charge, point, target)
    local anim = character.AnimController
    local start = handPosition(character, item, point)
    local from = start ~= nil and point or anim.AimSourceWorldPos
    local velocity = launchVelocity(from, target, throwSpeed(character, item, charge),
        item.body.FarseerBody.LinearDamping, ceilingsAlong(character, from, target, item))
    start = start or anim.AimSourceSimPos

    item.Drop(character)
    if item.ParentInventory ~= nil then return false end
    item.SetTransform(start, 0)
    watchLanding(item, { CollidesWith = item.body.CollidesWith, DontCleanUp = item.DontCleanUp })
    item.body.CollidesWith = flightCollisions
    item.body.FarseerBody.IsBullet = true
    -- bots tidying up would catch it in the air
    item.DontCleanUp = true
    item.body.ApplyLinearImpulse(velocity * item.body.Mass, MAX_BODY_VELOCITY)
    Game.Log(character.Name .. " threw " .. item.Name, LOG_ITEM_INTERACTION)
    return true
end

-- Lets the item go where the client saw it in the hand.
local function place(character, item, point)
    local target = handPosition(character, item, point)
    if target == nil then return false end

    item.Drop(character)
    if item.ParentInventory ~= nil then return false end
    item.SetTransform(target, 0)
    return true
end

local function start(client, action, ids)
    local character = client.Character
    local now = Timer.GetTime()
    if not canAct(character) or now - (lastStart[client] or -COOLDOWN) < COOLDOWN then return end
    local items = {}
    for _, id in ipairs(ids) do
        local item = Entity.FindEntityByID(id)
        if item == nil or not LuaUserData.IsTargetType(item, "Barotrauma.Item") or not ownsItem(character, item)
            or item == items[1] then
            return
        end
        -- only a single item comes straight from the inventory; two items need them in the hands
        if #ids > 1 and not isHeld(character, item) then return end
        -- the game throws grenades itself; F leaves them to it
        if action == ACTION_THROW and item.GetComponentString("Throwable") ~= nil then return end
        items[#items + 1] = item
    end

    if pending[client] ~= nil then sendState(pending[client].Character, ACTION_CANCEL, {}) end
    lastStart[client] = now
    pending[client] = { Action = action, Character = character, Items = items, Start = now }
    sendState(character, action, items)
end

-- Throws or lets go every item of the action from the point the client saw it in the hand (points in item order).
local function release(client, state, points, target)
    local character = state.Character
    local done = {}
    if client.Character == character and canAct(character) then
        local charge = math.min(1, (Timer.GetTime() - state.Start) / CHARGE_TIME)
        for index, item in ipairs(state.Items) do
            if ownsItem(character, item) then
                if state.Action == ACTION_THROW then
                    if throw(character, item, charge, points[index], target) then done[#done + 1] = item end
                elseif place(character, item, points[index]) then
                    done[#done + 1] = item
                end
            end
        end
    end
    if #done == 0 then
        sendState(character, ACTION_CANCEL, {})
    else
        -- clients make thrown items fly through platforms too
        sendState(character, ACTION_RELEASE, state.Action == ACTION_THROW and done or {})
    end
end

-- The game lets a grenade go from the hand straight towards the cursor at full force (Throwable.Update, Holdable.Drop)
-- and the physics has already moved it a step. It is put back where the hand last held it, or at the shoulder when a
-- wall is in between, and sent along the arc to the point the client aimed at, as fast as the wind-up allows; the
-- game's own effects of the throw stay as they are.
local function launchGrenade(state)
    local character, item = state.Character, state.Item
    local anim = character.AnimController
    local start = handPosition(character, item, state.Hand)
    local from = start ~= nil and state.Hand or anim.AimSourceWorldPos
    local maxSpeed = state.Throwable.ThrowForce * GRENADE_IMPULSE * windUp(state.Charge)
    local velocity = launchVelocity(from, state.Target, maxSpeed, item.body.FarseerBody.LinearDamping,
        ceilingsAlong(character, from, state.Target, item))
    item.SetTransform(start or anim.AimSourceSimPos, 0)
    item.body.LinearVelocity = velocity
    watchLanding(item, {})
end

-- Every frame from the click to the end of the game's swing, so that the grenade is caught in the frame it leaves the
-- hand, and where the hand held it until then. A grenade the game has just thrown moves; one dropped any other way
-- lies still.
local function watchRelease()
    local now = Timer.GetTime()
    local waiting = false
    for client, state in pairs(aiming) do
        if state.Target ~= nil then
            local item = state.Item
            if item.Removed or state.Character.Removed or now - state.Thrown > GRENADE_SWING_TIME then
                aiming[client] = nil
            elseif not isHeld(state.Character, item) then
                if item.ParentInventory == nil and item.body.LinearVelocity.LengthSquared() > 1 then
                    launchGrenade(state)
                end
                item.DelayPositionUpdates(0)
                aiming[client] = nil
            else
                state.Hand = item.WorldPosition
                waiting = true
            end
        end
    end
    if not waiting then
        watchingRelease = false
        Hook.Remove("think", "Traitormod.Throwing.GrenadeRelease")
    end
end

local function startAim(client, itemId)
    local character = client.Character
    local item = Entity.FindEntityByID(itemId)
    if not canAct(character) or item == nil or not LuaUserData.IsTargetType(item, "Barotrauma.Item")
        or item.Removed or not isHeld(character, item) then
        return
    end
    local throwable = item.GetComponentString("Throwable")
    if throwable == nil then return end
    aiming[client] = { Character = character, Item = item, Throwable = throwable, Start = Timer.GetTime() }
end

-- The click fixes the wind-up and names the point aimed at: the server knows only the aim's angle.
local function aimThrow(client, target)
    local state = aiming[client]
    if state == nil or state.Charge ~= nil then return end
    -- written as "not <" so that a NaN is refused too; then the game's own idea of the aim is used
    if not (math.abs(target.X) < MAX_COORDINATE and math.abs(target.Y) < MAX_COORDINATE) then
        target = state.Character.CursorWorldPosition
    end
    local now = Timer.GetTime()
    state.Charge = math.min(1, (now - state.Start) / CHARGE_TIME)
    state.Thrown = now
    state.Target = target
    state.Hand = state.Item.WorldPosition
    -- the server sends positions before Lua's think runs, so the game's own throw would reach the clients first:
    -- nothing goes out until the grenade is on its arc
    state.Item.DelayPositionUpdates(GRENADE_SWING_TIME)
    if not watchingRelease then
        watchingRelease = true
        Hook.Add("think", "Traitormod.Throwing.GrenadeRelease", watchRelease)
    end
end

Networking.Receive(NET_REQUEST, function(message, client)
    if not Game.RoundStarted then return end
    local action = message.ReadByte()
    if action == ACTION_THROW or action == ACTION_PLACE then
        local count = message.ReadByte()
        if count < 1 or count > MAX_ITEMS then return end
        local ids = {}
        for index = 1, count do ids[index] = message.ReadUInt16() end
        start(client, action, ids)
        return
    elseif action == ACTION_AIM then
        startAim(client, message.ReadUInt16())
        return
    elseif action == ACTION_AIM_THROW then
        aimThrow(client, Vector2(message.ReadSingle(), message.ReadSingle()))
        return
    elseif action == ACTION_AIM_END then
        if aiming[client] ~= nil and aiming[client].Charge == nil then aiming[client] = nil end
        return
    end
    local state = pending[client]
    if state == nil then return end
    pending[client] = nil
    if action == ACTION_RELEASE then
        local points = {}
        for index = 1, #state.Items do points[index] = Vector2(message.ReadSingle(), message.ReadSingle()) end
        local target = Vector2(message.ReadSingle(), message.ReadSingle())
        -- written as "not <" so that a NaN is refused too; then the game's own idea of the aim is used
        if not (math.abs(target.X) < MAX_COORDINATE and math.abs(target.Y) < MAX_COORDINATE) then
            target = state.Character.CursorWorldPosition
        end
        release(client, state, points, target)
    else
        sendState(state.Character, ACTION_CANCEL, {})
    end
end)

Hook.Add("roundEnd", "Traitormod.Throwing.RoundEnd", function()
    pending = {}
    lastStart = {}
    flying = {}
    aiming = {}
end)

Hook.Add("client.disconnected", "Traitormod.Throwing.Disconnect", function(client)
    pending[client] = nil
    lastStart[client] = nil
    aiming[client] = nil
end)
