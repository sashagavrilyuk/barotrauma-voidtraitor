if SERVER then return end

-- Client half of throwing and placing (traitormod Lua/features/throwing.lua). F starts winding up the items in the
-- hands, or the one under the cursor in the inventory, and the left mouse button throws them; X reaches out with them
-- the same way and the left mouse button lets them go where they are. F, X or the right mouse button cancels.
-- Grenades and other items the game throws itself keep its controls and swing, but leave from the hand along the same
-- arc to the point aimed at. The server decides what happens; this file sends the keys, draws the own trajectories and
-- moves the arms of every nearby character the server reports.
local NET_REQUEST = "VoidTraitor_Throw"
local NET_STATE = "VoidTraitor_ThrowState"
local THINK_HOOK = "VoidTraitor.Throwing"
local PATCH_ID = "VoidTraitor.Throwing.Draw"
local POSE_PATCH_ID = "VoidTraitor.Throwing.Pose"
local INPUT_PATCH_ID = "VoidTraitor.Throwing.Input"

local ACTION_THROW, ACTION_PLACE, ACTION_RELEASE, ACTION_CANCEL = 0, 1, 2, 3
local ACTION_AIM, ACTION_AIM_THROW, ACTION_AIM_END = 4, 5, 6
local THROW_KEY, PLACE_KEY = Keys.F, Keys.X

-- the cooldown, the wind-up, the speed and the mass and arm penalties must match the server
local COOLDOWN = 0.4
local CHARGE_TIME = 1
local MAX_SPEED = 10.5
local MIN_CHARGE = 0.2
local LIGHT_MASS = 1.5
local MIN_MASS_FACTOR = 0.1
local ARM_DAMAGE_PENALTY = 0.5

-- the arm swings the item around the shoulder as in the game's grenade throw: from pointing down to straight up while
-- winding up, then forward on release
local WINDUP_START_ANGLE = -math.pi / 2
local WINDUP_END_ANGLE = math.pi / 2
local SWING_TIME = 0.2
local SWING_END_ANGLE = math.rad(-20)
-- where the hand holds the item relative to the shoulder, in sim units: Throwable's default aim position
local HOLD_OFFSET = Vector2(0.45, 0.1)
-- the arm speed limit the game's hold pose uses
local MAX_ARM_SPIN = 15
-- a thrown item counts as landed once it is this slow, as in the server's check
local REST_SPEED_SQUARED = 0.01
-- the drop reaches this client separately from the throw message: how long it is waited for
local DROP_MAX_TIME = 2
-- a thrown item gets its speed a moment after the drop, so it does not count as landed before
local FLIGHT_MIN_TIME = 0.3
-- after the click a grenade still finishes the game's swing before it leaves the hand
local GRENADE_SWING_TIME = 1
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
local TRAJECTORY_STEP = 0.05
-- the physics world's step, which applies gravity and then the body's damping
local PHYSICS_STEP = 1 / 60
local TRAJECTORY_TIME = 2.5
local GRAVITY = -9.82
local TRAJECTORY_COLOR = Color(255, 255, 255, 150)
local LANDING_SIZE = 8

local HANDS = {
    { Slot = InvSlotType.RightHand, Limb = LimbType.RightHand },
    { Slot = InvSlotType.LeftHand, Limb = LimbType.LeftHand },
}

local inventory = LuaUserData.CreateStatic("Barotrauma.Inventory")
local conversation = LuaUserData.CreateStatic("Barotrauma.ConversationAction")
-- each component type has its own Lua descriptor, so the field is opened on every type that holds items this way
LuaUserData.MakeFieldAccessible(LuaUserData.RegisterType("Barotrauma.Items.Components.Holdable"), "scaledHandlePos")
LuaUserData.MakeFieldAccessible(LuaUserData.RegisterType("Barotrauma.Items.Components.MeleeWeapon"), "handlePos")
LuaUserData.MakeFieldAccessible(LuaUserData.RegisterType("Barotrauma.Items.Components.Throwable"), "handlePos")
local zero = Vector2(0, 0)
local flightCollisions = bit32.bor(Physics.CollisionWall, Physics.CollisionLevel)

-- character -> { Action, Items, Start, Charge, Swing } for every character whose arms move, the own one included
local posers = {}
-- the own action between the key press and the click
local own = nil
local lastStart = -COOLDOWN
-- the click that threw or placed keeps away from the game until the button is released
local holdingClick = false
-- the own grenade while aiming: { Item, Throwable, Start, Charge, Thrown, Target, Hand }; the click fixes Charge,
-- Thrown and Target, and Hand follows the hand until the grenade leaves it
local aim = nil
-- thrown item -> { Since, CollidesWith, Ended } until it lies still: CollidesWith, what it collided with before, once it
-- has left the inventory; Ended, whether it has that back
local flying = {}

local function canAct(character)
    return character ~= nil and not character.Removed and not character.IsDead and character.AllowInput
        and not character.IsKnockedDown and not character.LockHands and character.Inventory ~= nil
        and character.AnimController.GetLimb(LimbType.RightHand) ~= nil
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

-- The room (m) from the start's height up to the ceiling at points along the way to target, less half the item and a
-- margin, as { Across, Room } from the start; points with no ceiling within CEILING_SEARCH are left out. The server
-- asks the same.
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

local function throwSpeed(character, item, charge)
    local massFactor = math.max(MIN_MASS_FACTOR, math.min(1, math.sqrt(LIGHT_MASS / item.body.Mass)))
    return MAX_SPEED * windUp(charge) * massFactor * (1 - ARM_DAMAGE_PENALTY * armDamage(character, item))
end

-- The aim as the server knows it: the game sends only the cursor's angle from the shoulder (Character.AimRefPosition).
local function aimDirection(character)
    local direction = character.CursorWorldPosition - character.AnimController.AimSourceWorldPos
    if direction.LengthSquared() < 1 then return Vector2(0, 1) end
    return Vector2.Normalize(direction)
end

-- Where the server lets an item go that is at this point in the hand: there, or at the shoulder when a wall is in
-- between.
local function handStart(character, point)
    local target = ConvertUnits.ToSimUnits(point)
    if character.Submarine ~= nil then target = target - character.Submarine.SimPosition end
    if Submarine.PickBody(character.SimPosition, target, nil, Physics.CollisionWall) ~= nil then
        return character.AnimController.AimSourceWorldPos
    end
    return point
end

-- The fastest a grenade may leave for this wind-up: what the game's throw gives it at full force.
local function grenadeSpeed(throwable, charge)
    return throwable.ThrowForce * GRENADE_IMPULSE * windUp(charge)
end

-- The game lets the own grenade go from the hand straight towards the cursor at full force, on this client as on the
-- server; both put it back where the hand last held it and send it along the arc to the point aimed at, so the own
-- screen agrees.
local function launchGrenade(character, state)
    local item = state.Item
    local start = handStart(character, state.Hand)
    local velocity = launchVelocity(start, state.Target, grenadeSpeed(state.Throwable, state.Charge),
        item.body.FarseerBody.LinearDamping, ceilingsAlong(character, start, state.Target, item))
    local position = ConvertUnits.ToSimUnits(start)
    if character.Submarine ~= nil then position = position - character.Submarine.SimPosition end
    item.SetTransform(position, 0)
    item.body.LinearVelocity = velocity
end

local function chargeOf(state, now)
    return math.min(1, (now - state.Start) / CHARGE_TIME)
end

local function send(action, item)
    local message = Networking.Start(NET_REQUEST)
    message.WriteByte(action)
    if item ~= nil then message.WriteUInt16(item.ID) end
    Networking.Send(message)
end

local function sendStart(action, items)
    local message = Networking.Start(NET_REQUEST)
    message.WriteByte(action)
    message.WriteByte(#items)
    for _, item in ipairs(items) do message.WriteUInt16(item.ID) end
    Networking.Send(message)
end

-- The release sends where each item was in the hand, in the order the start named them, and the point aimed at: the
-- server knows only the aim's angle.
local function sendRelease(points, target)
    local message = Networking.Start(NET_REQUEST)
    message.WriteByte(ACTION_RELEASE)
    for _, point in ipairs(points) do
        message.WriteSingle(point.X)
        message.WriteSingle(point.Y)
    end
    message.WriteSingle(target.X)
    message.WriteSingle(target.Y)
    Networking.Send(message)
end

local function sendAimThrow(target)
    local message = Networking.Start(NET_REQUEST)
    message.WriteByte(ACTION_AIM_THROW)
    message.WriteSingle(target.X)
    message.WriteSingle(target.Y)
    Networking.Send(message)
end

local function windUpAngle(charge)
    return WINDUP_START_ANGLE + (WINDUP_END_ANGLE - WINDUP_START_ANGLE) * charge
end

-- The arm angle from facing forward: towards the cursor when placing, along the wind-up and the swing when throwing.
local function poseAngle(character, state, now)
    if state.Action == ACTION_PLACE then
        local direction = aimDirection(character)
        local angle = math.atan2(direction.Y, direction.X * character.AnimController.Dir)
        return math.max(WINDUP_START_ANGLE, math.min(WINDUP_END_ANGLE, angle))
    end
    if state.Swing ~= nil then
        local from = windUpAngle(state.Charge)
        return from + (SWING_END_ANGLE - from) * math.min(1, (now - state.Swing) / SWING_TIME)
    end
    return windUpAngle(chargeOf(state, now))
end

local function holdableOf(item)
    for component in item.Components do
        if LuaUserData.IsTargetType(component, "Barotrauma.Items.Components.Holdable") then return component end
    end
    return nil
end

-- A held item is posed through the game's own hold pose, as a grenade is while it is thrown: its hands stay on its
-- handles. An empty hand (an item thrown from the inventory) is moved along the same arc.
local function pose(character, state, angle, deltaTime)
    local anim = character.AnimController
    for _, item in ipairs(state.Items) do
        local holdable = not item.Removed and isHeld(character, item) and holdableOf(item) or nil
        -- an item that follows the hand's rotation gets no arm pose from the game, so its hand is moved below
        if holdable ~= nil and not holdable.UseHandRotationForHoldAngle then
            -- melee weapons and grenades are held by their unscaled handles and never fill the scaled ones
            -- (MeleeWeapon.Update, Throwable.Update)
            local unscaled = LuaUserData.IsTargetType(holdable, "Barotrauma.Items.Components.MeleeWeapon")
                or LuaUserData.IsTargetType(holdable, "Barotrauma.Items.Components.Throwable")
            local handles = unscaled and holdable.handlePos or holdable.scaledHandlePos
            -- placing holds the item at the end of the straight arm, as far as the hand reaches
            local offset = state.Action == ACTION_PLACE and Vector2(anim.ArmLength, HOLD_OFFSET.Y) or HOLD_OFFSET
            anim.HoldItem(deltaTime, item, handles, offset, false, angle)
        else
            local leftOnly = character.Inventory.IsInLimbSlot(item, InvSlotType.LeftHand)
                and not character.Inventory.IsInLimbSlot(item, InvSlotType.RightHand)
            local params = anim.CurrentAnimationParams
            anim.HandIK(anim.GetLimb(leftOnly and LimbType.LeftHand or LimbType.RightHand),
                anim.AimSourceSimPos + Vector2(anim.Dir * math.cos(angle), math.sin(angle)) * anim.ArmLength,
                params.ArmIKStrength, params.HandIKStrength, MAX_ARM_SPIN)
        end
    end
end

-- The items in the hands; one held in both hands counts once.
local function heldItems(character)
    local items = {}
    for _, hand in ipairs(HANDS) do
        local item = character.Inventory.GetItemInLimbSlot(hand.Slot)
        if item ~= nil and item ~= items[1] then items[#items + 1] = item end
    end
    return items
end

local function hoveredItem(character)
    local slot = inventory.SelectedSlot
    local item = slot ~= nil and slot.Item or nil
    if item ~= nil and item.GetRootInventoryOwner() == character then return item end
    return nil
end

local function heldThrowable(character)
    for _, hand in ipairs(HANDS) do
        local item = character.Inventory.GetItemInLimbSlot(hand.Slot)
        local throwable = item ~= nil and item.GetComponentString("Throwable") or nil
        if throwable ~= nil then return item, throwable end
    end
    return nil, nil
end

local function begin(character, action, candidates, now)
    local items = {}
    for _, item in ipairs(candidates) do
        -- the game throws grenades itself; F leaves them to it
        if item.body ~= nil and not (action == ACTION_THROW and item.GetComponentString("Throwable") ~= nil) then
            items[#items + 1] = item
        end
    end
    if #items == 0 then return end
    lastStart = now
    own = { Action = action, Items = items, Start = now, Character = character }
    posers[character] = own
    sendStart(action, items)
end

-- Where an item is during the action: in the hand, or drawn there when it is thrown straight from the inventory.
local function itemPoint(character, item)
    if isHeld(character, item) then return item.WorldPosition end
    return character.AnimController.GetLimb(LimbType.RightHand).WorldPosition
end

-- Where the server lets a thrown item go: from the hand, or from the shoulder when a wall is in between.
local function throwStart(character, item)
    return handStart(character, itemPoint(character, item))
end

local function finish(character, now)
    local points = {}
    for index, item in ipairs(own.Items) do points[index] = itemPoint(character, item) end
    if own.Action == ACTION_THROW then
        own.Charge = chargeOf(own, now)
        own.Swing = now
    else
        posers[character] = nil
    end
    sendRelease(points, character.CursorWorldPosition)
    own = nil
    holdingClick = true
end

local function cancel(character)
    posers[character] = nil
    own = nil
    send(ACTION_CANCEL)
end

local function lostItem(character, items)
    for _, item in ipairs(items) do
        if item.Removed or item.GetRootInventoryOwner() ~= character then return true end
    end
    return false
end

local function updateKeys(character, now)
    -- the game takes no input for the character then either (Character.ControlLocalPlayer)
    local menu = GUI.InputBlockingMenuOpen or conversation.IsDialogOpen
    local busy = menu or GUI.KeyboardDispatcher.Subscriber ~= nil
    if own == nil then
        if busy or not canAct(character) or now - lastStart < COOLDOWN then return end
        local action = PlayerInput.KeyHit(THROW_KEY) and ACTION_THROW or PlayerInput.KeyHit(PLACE_KEY) and ACTION_PLACE
        if action then
            local hovered = hoveredItem(character)
            begin(character, action, hovered ~= nil and { hovered } or heldItems(character), now)
        end
        return
    end
    if not canAct(character) or lostItem(character, own.Items) or PlayerInput.SecondaryMouseButtonDown()
        or (not busy and (PlayerInput.KeyHit(THROW_KEY) or PlayerInput.KeyHit(PLACE_KEY))) then
        cancel(character)
    elseif PlayerInput.PrimaryMouseButtonDown() and not menu and GUI.MouseOn == nil and not inventory.IsMouseOnInventory then
        finish(character, now)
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

-- As on the server: a fast item gets into a wall before the physics pushes it out, and the game would take it for
-- overboard there, so its centre goes back to where an item that only touches the wall has it.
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
    if flight.Ended then return end
    item.body.CollidesWith = flight.CollidesWith
    item.body.FarseerBody.IsBullet = false
    flight.Ended = true
end

local function updateFlying(now)
    for item, flight in pairs(flying) do
        if item.Removed or item.body == nil then
            flying[item] = nil
        elseif flight.CollidesWith == nil then
            if item.ParentInventory == nil then
                -- only now: a melee weapon takes its usual collisions back as it leaves the hand (MeleeWeapon.Drop)
                flight.CollidesWith = item.body.CollidesWith
                flight.Since = now
                item.body.CollidesWith = flightCollisions
                item.body.FarseerBody.IsBullet = true
            elseif now - flight.Since > DROP_MAX_TIME then
                flying[item] = nil
            end
        elseif item.ParentInventory ~= nil or item.CurrentHull == nil
            or (now - flight.Since > FLIGHT_MIN_TIME and item.body.LinearVelocity.LengthSquared() < REST_SPEED_SQUARED) then
            -- out at sea there is no platform left to pass
            endFlight(item, flight)
            flying[item] = nil
        else
            keepOutOfWalls(item, flight)
            if touchesSomething(item) then
                -- as on the server: past the first wall it falls as anything does, onto the next platform
                endFlight(item, flight)
            elseif item.InWater then
                -- as on the server: in water the item moves as any item, not with a bullet's tenth of the drag
                item.body.FarseerBody.IsBullet = false
            end
        end
    end
end

-- The click fixes the wind-up and the point aimed at; when the game lets the grenade go, it is sent along the arc to
-- that point, as the server does.
local function updateAim(character, now)
    if aim == nil then
        if not character.IsKeyDown(InputType.Aim) or not character.CanAim then return end
        local item, throwable = heldThrowable(character)
        if item == nil then return end
        aim = { Item = item, Throwable = throwable, Start = now }
        send(ACTION_AIM, item)
        return
    end
    if aim.Item.Removed then
        aim = nil
    elseif aim.Charge ~= nil then
        if not isHeld(character, aim.Item) then
            -- a grenade the game has just thrown moves; one dropped any other way lies still
            if aim.Item.ParentInventory == nil and aim.Item.body.LinearVelocity.LengthSquared() > 1 then
                launchGrenade(character, aim)
            end
            aim = nil
        elseif now - aim.Thrown > GRENADE_SWING_TIME then
            aim = nil
        else
            aim.Hand = aim.Item.WorldPosition
        end
    elseif not isHeld(character, aim.Item) or not character.IsKeyDown(InputType.Aim) then
        aim = nil
        send(ACTION_AIM_END)
    elseif character.IsKeyDown(InputType.Shoot) then
        aim.Charge, aim.Thrown, aim.Target = chargeOf(aim, now), now, character.CursorWorldPosition
        aim.Hand = aim.Item.WorldPosition
        sendAimThrow(aim.Target)
    end
end

local function think()
    local now = Timer.GetTime()
    local character = Character.Controlled
    if own ~= nil and character ~= own.Character then cancel(own.Character) end
    if holdingClick and not PlayerInput.PrimaryMouseButtonHeld() then holdingClick = false end
    if character ~= nil then
        updateKeys(character, now)
        updateAim(character, now)
        -- the game selects what is under the cursor when the button is released, before the inputs are cleared below
        if own ~= nil or holdingClick then character.DisableFocusingOnEntities = true end
    else
        aim = nil
    end
    if next(flying) ~= nil then updateFlying(now) end
end

-- While a throw or a placement waits for the click, the click must not shoot or use anything too. The game
-- resets the same inputs itself while the cursor is over the inventory (Character.ControlLocalPlayer).
Hook.Patch(INPUT_PATCH_ID, "Barotrauma.Character", "ControlLocalPlayer", function(instance)
    if own == nil and not holdingClick then return end
    instance.ClearInput(InputType.Shoot)
    instance.ClearInput(InputType.Use)
    instance.ClearInput(InputType.Select)
end, Hook.HookMethodType.After)

-- Items queue their hold pose while they update and the game applies it after the physics step; queuing the throw
-- pose here, once every item has updated, replaces theirs for the characters that are throwing or placing.
Hook.Patch(POSE_PATCH_ID, "Barotrauma.Character", "UpdateAnimAll", function(instance, ptable)
    if next(posers) == nil then return end
    local now = Timer.GetTime()
    for character, state in pairs(posers) do
        if character.Removed or character.IsDead or (state.Swing ~= nil and now - state.Swing > SWING_TIME) then
            posers[character] = nil
        else
            pose(character, state, poseAngle(character, state, now), ptable["deltaTime"])
        end
    end
end, Hook.HookMethodType.After)

-- The flight every throw takes: from the start along the velocity (in m/s), slowed by the body's damping as the
-- physics does it every step, through platforms, until the first wall.
local function drawTrajectory(spriteBatch, cam, character, start, velocity, damping)
    velocity = ConvertUnits.ToDisplayUnits(velocity)
    -- a plain Lua number would go to the overload for whole numbers
    local fall = Vector2(0, ConvertUnits.ToDisplayUnits(Single(GRAVITY)) * PHYSICS_STEP)
    local substeps = math.floor(TRAJECTORY_STEP / PHYSICS_STEP + 0.5)
    local offset = character.Submarine ~= nil and character.Submarine.SimPosition or zero
    local previous = start
    for _ = 1, math.floor(TRAJECTORY_TIME / TRAJECTORY_STEP) do
        local point = previous
        for _ = 1, substeps do
            velocity = (velocity + fall) / (1 + PHYSICS_STEP * damping)
            point = point + velocity * PHYSICS_STEP
        end
        if Submarine.PickBody(ConvertUnits.ToSimUnits(previous) - offset, ConvertUnits.ToSimUnits(point) - offset,
            nil, flightCollisions) ~= nil then
            point = ConvertUnits.ToDisplayUnits(Submarine.LastPickedPosition + offset)
            GUI.DrawLine(spriteBatch, cam.WorldToScreen(previous), cam.WorldToScreen(point), TRAJECTORY_COLOR, 0, 2)
            local landing = cam.WorldToScreen(point)
            GUI.DrawRectangle(spriteBatch, landing - Vector2(LANDING_SIZE / 2, LANDING_SIZE / 2),
                Vector2(LANDING_SIZE, LANDING_SIZE), TRAJECTORY_COLOR, true)
            return
        end
        GUI.DrawLine(spriteBatch, cam.WorldToScreen(previous), cam.WorldToScreen(point), TRAJECTORY_COLOR, 0, 2)
        previous = point
    end
end

-- An item thrown or placed straight from the inventory is not in the hand, so it is drawn there until it leaves.
local function drawItemsInHand(spriteBatch, cam)
    for character, state in pairs(posers) do
        if state.Swing == nil then
            for _, item in ipairs(state.Items) do
                if item.Sprite ~= nil and not isHeld(character, item) then
                    local hand = character.AnimController.GetLimb(LimbType.RightHand)
                    item.Sprite.Draw(spriteBatch, cam.WorldToScreen(hand.DrawPosition), item.SpriteColor,
                        -hand.Rotation, item.Scale * cam.Zoom)
                end
            end
        end
    end
end

-- Runs before the HUD, so the drawing covers the world but not the interface. Thrown items start from the hand, where
-- the server lets them go.
Hook.Patch(PATCH_ID, "Barotrauma.CharacterHUD", "Draw", function (instance, ptable)
    local aiming = aim ~= nil and aim.Charge == nil
    if next(posers) == nil and not aiming then return end
    local spriteBatch, cam, character = ptable["spriteBatch"], ptable["cam"], ptable["character"]
    drawItemsInHand(spriteBatch, cam)
    if own ~= nil and own.Action == ACTION_THROW and own.Character == character then
        local charge = chargeOf(own, Timer.GetTime())
        for _, item in ipairs(own.Items) do
            local start = throwStart(character, item)
            local damping = item.body.FarseerBody.LinearDamping
            drawTrajectory(spriteBatch, cam, character, start,
                launchVelocity(start, character.CursorWorldPosition, throwSpeed(character, item, charge), damping,
                    ceilingsAlong(character, start, character.CursorWorldPosition, item)), damping)
        end
    elseif aiming then
        local start = handStart(character, aim.Item.WorldPosition)
        local damping = aim.Item.body.FarseerBody.LinearDamping
        local speed = grenadeSpeed(aim.Throwable, chargeOf(aim, Timer.GetTime()))
        drawTrajectory(spriteBatch, cam, character, start,
            launchVelocity(start, character.CursorWorldPosition, speed, damping,
                ceilingsAlong(character, start, character.CursorWorldPosition, aim.Item)), damping)
    end
end, Hook.HookMethodType.Before)

Networking.Receive(NET_STATE, function(message)
    local character = Entity.FindEntityByID(message.ReadUInt16())
    local action = message.ReadByte()
    local items = {}
    for _ = 1, message.ReadByte() do
        local item = Entity.FindEntityByID(message.ReadUInt16())
        if item ~= nil then items[#items + 1] = item end
    end
    local now = Timer.GetTime()
    if action == ACTION_RELEASE then
        for _, item in ipairs(items) do
            if item.body ~= nil then flying[item] = { Since = now } end
        end
    end
    if character == nil or character == Character.Controlled then return end
    if action == ACTION_THROW or action == ACTION_PLACE then
        if #items > 0 then posers[character] = { Action = action, Items = items, Start = now } end
    elseif action == ACTION_RELEASE and posers[character] ~= nil and posers[character].Action == ACTION_THROW then
        posers[character].Charge = chargeOf(posers[character], now)
        posers[character].Swing = now
    else
        posers[character] = nil
    end
end)

local function stop()
    Hook.Remove("think", THINK_HOOK)
    posers = {}
    own = nil
    holdingClick = false
    aim = nil
    flying = {}
end

Hook.Add("roundStart", THINK_HOOK, function()
    stop()
    Hook.Add("think", THINK_HOOK, think)
end)
Hook.Add("roundEnd", THINK_HOOK, stop)
if Game.RoundStarted then Hook.Add("think", THINK_HOOK, think) end
