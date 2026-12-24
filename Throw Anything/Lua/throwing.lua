-- What the server and every client work out the same way: who may throw, how fast an item leaves the hand and the arc it
-- takes. The line a client draws is the flight the server gives the item only as long as both use this file.
local T = {}

T.NET_REQUEST = "ThrowAnything_Request"
T.NET_STATE = "ThrowAnything_State"
T.THROW, T.PLACE, T.RELEASE, T.CANCEL = 0, 1, 2, 3
T.AIM, T.AIM_THROW, T.AIM_END = 4, 5, 6

T.COOLDOWN = 0.4
-- seconds of a full wind-up
T.CHARGE_TIME = 1
-- after the click a grenade still finishes the game's swing before it leaves the hand
T.GRENADE_SWING_TIME = 1
-- the physics world's gravity in m/s^2
T.GRAVITY = -9.82
T.FLIGHT_COLLISIONS = bit32.bor(Physics.CollisionWall, Physics.CollisionLevel)
T.HANDS = {
    { Slot = InvSlotType.RightHand, Limb = LimbType.RightHand },
    { Slot = InvSlotType.LeftHand, Limb = LimbType.LeftHand },
}

-- m/s of a light item at full wind-up: the speed the game gives a grenade (ThrowForce 3.5, impulse x3 in Throwable)
local MAX_SPEED = 10.5
-- share of the speed a throw gets without any wind-up
local MIN_CHARGE = 0.2
-- items up to the mass of a frag grenade fly at full speed; heavier ones lose speed with the square root of their mass,
-- so a crate (mass 7) still flies about half as fast
local LIGHT_MASS = 1.5
local MIN_MASS_FACTOR = 0.1
-- a fully injured throwing arm halves the speed; the game measures arm damage the same way for aim wobble
local ARM_DAMAGE_PENALTY = 0.5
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

-- Lua reaches a body's contacts only once their types are registered
LuaUserData.RegisterType("FarseerPhysics.Dynamics.Contacts.ContactEdge")
LuaUserData.RegisterType("FarseerPhysics.Dynamics.Contacts.Contact")

function T.canAct(character)
    return character ~= nil and not character.Removed and not character.IsDead and character.AllowInput
        and not character.IsKnockedDown and not character.LockHands and character.Inventory ~= nil
        and character.AnimController.GetLimb(LimbType.RightHand) ~= nil
end

function T.isHeld(character, item)
    for _, hand in ipairs(T.HANDS) do
        if character.Inventory.IsInLimbSlot(item, hand.Slot) then return true end
    end
    return false
end

-- grenades and the like, which the game throws itself
function T.throwableOf(item)
    return item.GetComponentString("Throwable")
end

-- whether the item touches something: in flight it collides with walls and the level alone
function T.touchesSomething(item)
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
function T.keepOutOfWalls(item, flight)
    local body = item.body
    local position = body.SimPosition
    if flight.Last ~= nil and flight.Submarine == item.Submarine then
        local half = body.Radius > 0 and body.Radius or math.min(body.Width, body.Height) / 2
        local move = position - flight.Last
        local length = move.Length()
        if length > half / 2 and Submarine.PickBody(flight.Last, position + move * (half / length), nil,
            T.FLIGHT_COLLISIONS) ~= nil then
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

local function armDamage(character, item)
    local health, anim = character.CharacterHealth, character.AnimController
    local damage, held = 0, false
    for _, hand in ipairs(T.HANDS) do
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

-- the share of a full wind-up reached since start
function T.charge(start, now)
    return math.min(1, (now - start) / T.CHARGE_TIME)
end

local function windUp(charge)
    return MIN_CHARGE + (1 - MIN_CHARGE) * charge
end

function T.throwSpeed(character, item, charge)
    local massFactor = math.max(MIN_MASS_FACTOR, math.min(1, math.sqrt(LIGHT_MASS / item.body.Mass)))
    return MAX_SPEED * windUp(charge) * massFactor * (1 - ARM_DAMAGE_PENALTY * armDamage(character, item))
end

-- The fastest a grenade may leave for this wind-up: at full wind-up what the game's own throw gives it.
function T.grenadeSpeed(throwable, charge)
    return throwable.ThrowForce * GRENADE_IMPULSE * windUp(charge)
end

-- The height (m) above the start of a flight with this velocity once it is across (m) from the start, slowed by the
-- body's damping as the physics does it; nil when it never gets that far.
local function heightAt(vx, vy, across, damping)
    local g = -T.GRAVITY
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
    local speed = across / math.cos(angle) * math.sqrt(-T.GRAVITY / (2 * (across * math.tan(angle) - up)))
    local time = across / (speed * math.cos(angle))
    return math.min(speed / math.max(0.5, 1 - damping * time / 2), maxSpeed)
end

-- The room (m) from the start's height up to the ceiling at points along the way to target, less half the item and a
-- margin, as { Across, Room } from the start; points with no ceiling within CEILING_SEARCH are left out.
local function ceilingsAlong(character, start, target, item)
    local offset = character.Submarine ~= nil and character.Submarine.SimPosition or Vector2(0, 0)
    local from = ConvertUnits.ToSimUnits(start) - offset
    local across = ConvertUnits.ToSimUnits(target.X - start.X)
    local below = ConvertUnits.ToSimUnits(math.max(item.Rect.Width, item.Rect.Height)) / 2 + CEILING_MARGIN
    local ceilings = {}
    local side = across >= 0 and 1 or -1
    for step = 1, math.min(math.floor(math.abs(across) / CEILING_SPACING), MAX_CEILING_POINTS) do
        local point = from + Vector2(side * step * CEILING_SPACING, 0)
        if Submarine.PickBody(point, point + Vector2(0, CEILING_SEARCH), nil, T.FLIGHT_COLLISIONS) ~= nil then
            ceilings[#ceilings + 1] = {
                Across = step * CEILING_SPACING, Room = Submarine.LastPickedPosition.Y - from.Y - below }
        end
    end
    return ceilings
end

-- The velocity (m/s) of the gentlest throw from start that reaches target (world positions): the nearer the point, the
-- softer the throw. It leaves half way between straight up and the point, at the speed that needs, made up for the
-- body's damping (an item's lineardamping) over the time it takes; the wind-up only limits that speed, and a point
-- beyond it is fallen short of. Where that arc would touch a ceiling it gets flatter and the throw harder until it
-- passes below.
function T.launchVelocity(character, item, start, target, maxSpeed)
    local damping = item.body.FarseerBody.LinearDamping
    local offset = ConvertUnits.ToSimUnits(target - start)
    local across = math.abs(offset.X)
    local rise = offset.Y + offset.Length()
    local angle = math.atan2(rise, across)
    local speed = math.sqrt(-T.GRAVITY * rise)
    local acrossSpeed = speed * math.cos(angle)
    local time = acrossSpeed > 0.01 and across / acrossSpeed or speed * math.sin(angle) / -T.GRAVITY
    speed = math.min(speed / math.max(0.5, 1 - damping * time / 2), maxSpeed)
    if across > MIN_ACROSS then
        local ceilings = ceilingsAlong(character, start, target, item)
        local lowest = math.atan2(offset.Y, across)
        while angle - ANGLE_STEP > lowest and not clearsCeilings(speed, angle, ceilings, damping) do
            angle = angle - ANGLE_STEP
            speed = speedAt(angle, across, offset.Y, maxSpeed, damping)
        end
    end
    return Vector2((offset.X >= 0 and 1 or -1) * math.cos(angle), math.sin(angle)) * speed
end

return T
