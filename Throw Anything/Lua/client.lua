-- The throw key winds up the items in the hands, or the one under the cursor in the inventory, and the left mouse button
-- throws them; the place key reaches out with them the same way and the left mouse button lets them go where they are.
-- Either key or the right mouse button cancels. The server decides what happens, in singleplayer the same rules on this
-- machine; this file reads the keys, draws the own trajectory and moves the arms of every character throwing nearby.
-- With the setting GrenadeArc, grenades and other items the game throws itself keep its controls and swing, but leave
-- from the hand along the same arc to the point aimed at.
local T, loadRules, grenadeArc, throwKey, placeKey = ...

local THINK_HOOK = "ThrowAnything.Client"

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
local TRAJECTORY_STEP = 0.05
-- the physics world's step, which applies gravity and then the body's damping
local PHYSICS_STEP = 1 / 60
local TRAJECTORY_TIME = 2.5
local TRAJECTORY_COLOR = Color(255, 255, 255, 150)
local LANDING_SIZE = 8

local inventory = LuaUserData.CreateStatic("Barotrauma.Inventory")
local conversation = LuaUserData.CreateStatic("Barotrauma.ConversationAction")
-- each component type has its own Lua descriptor, so the field is opened on every type that holds items this way
LuaUserData.MakeFieldAccessible(LuaUserData.RegisterType("Barotrauma.Items.Components.Holdable"), "scaledHandlePos")
LuaUserData.MakeFieldAccessible(LuaUserData.RegisterType("Barotrauma.Items.Components.MeleeWeapon"), "handlePos")
LuaUserData.MakeFieldAccessible(LuaUserData.RegisterType("Barotrauma.Items.Components.Throwable"), "handlePos")
local zero = Vector2(0, 0)

-- character -> { Action, Items, Start, Charge, Swing } for every character whose arms move, the own one included
local posers = {}
-- the own action between the key press and the click
local own = nil
local lastStart = -T.COOLDOWN
-- the click that threw or placed keeps away from the game until the button is released
local holdingClick = false
-- the own grenade while aiming: { Item, Throwable, Start, Charge, Thrown, Target, Hand }; the click fixes Charge,
-- Thrown and Target, and Hand follows the hand until the grenade leaves it
local aim = nil
-- thrown item -> { Since, CollidesWith, Ended } until it lies still: CollidesWith, what it collided with before, once it
-- has left the inventory; Ended, whether it has that back
local flying = {}

-- What the player asks for: of the server, or of the rules on this machine where there is none.
local ask = {}
if Game.IsMultiplayer then
    local function request(action)
        local message = Networking.Start(T.NET_REQUEST)
        message.WriteByte(action)
        return message
    end

    local function writePoint(message, point)
        message.WriteSingle(point.X)
        message.WriteSingle(point.Y)
    end

    function ask.start(action, items)
        local message = request(action)
        message.WriteByte(#items)
        for _, item in ipairs(items) do message.WriteUInt16(item.ID) end
        Networking.Send(message)
    end

    -- where each item was in the hand, in the order the start named them, and the point aimed at: the server knows only
    -- the aim's angle
    function ask.release(points, target)
        local message = request(T.RELEASE)
        for _, point in ipairs(points) do writePoint(message, point) end
        writePoint(message, target)
        Networking.Send(message)
    end

    function ask.cancel()
        Networking.Send(request(T.CANCEL))
    end

    function ask.aim(item)
        local message = request(T.AIM)
        message.WriteUInt16(item.ID)
        Networking.Send(message)
    end

    function ask.aimThrow(target)
        local message = request(T.AIM_THROW)
        writePoint(message, target)
        Networking.Send(message)
    end

    function ask.aimEnd()
        Networking.Send(request(T.AIM_END))
    end
else
    local PLAYER = "player"
    local function nothing() end
    local rules = loadRules(function() return Character.Controlled end, nothing)

    function ask.start(action, items) rules.start(PLAYER, action, items) end
    function ask.release(points, target) rules.release(PLAYER, points, target) end
    function ask.cancel() rules.cancel(PLAYER) end
    -- a grenade is sent along its arc below, on this machine as on the server
    ask.aim, ask.aimThrow, ask.aimEnd = nothing, nothing, nothing
end

-- The aim as the server knows it: the game sends only the cursor's angle from the shoulder (Character.AimRefPosition).
local function aimDirection(character)
    local direction = character.CursorWorldPosition - character.AnimController.AimSourceWorldPos
    if direction.LengthSquared() < 1 then return Vector2(0, 1) end
    return Vector2.Normalize(direction)
end

-- Where an item is let go that is at this point in the hand: there, or at the shoulder when a wall is in between.
local function handStart(character, point)
    local target = ConvertUnits.ToSimUnits(point)
    if character.Submarine ~= nil then target = target - character.Submarine.SimPosition end
    if Submarine.PickBody(character.SimPosition, target, nil, Physics.CollisionWall) ~= nil then
        return character.AnimController.AimSourceWorldPos
    end
    return point
end

-- The game lets the own grenade go from the hand straight towards the cursor at full force, on this client as on the
-- server; both put it back where the hand last held it and send it along the arc to the point aimed at, so the own
-- screen agrees.
local function launchGrenade(character, state)
    local item = state.Item
    local start = handStart(character, state.Hand)
    local velocity = T.launchVelocity(character, item, start, state.Target, T.grenadeSpeed(state.Throwable, state.Charge))
    local position = ConvertUnits.ToSimUnits(start)
    if character.Submarine ~= nil then position = position - character.Submarine.SimPosition end
    item.SetTransform(position, 0)
    item.body.LinearVelocity = velocity
end

local function windUpAngle(charge)
    return WINDUP_START_ANGLE + (WINDUP_END_ANGLE - WINDUP_START_ANGLE) * charge
end

-- The arm angle from facing forward: towards the cursor when placing, along the wind-up and the swing when throwing.
local function poseAngle(character, state, now)
    if state.Action == T.PLACE then
        local direction = aimDirection(character)
        local angle = math.atan2(direction.Y, direction.X * character.AnimController.Dir)
        return math.max(WINDUP_START_ANGLE, math.min(WINDUP_END_ANGLE, angle))
    end
    if state.Swing ~= nil then
        local from = windUpAngle(state.Charge)
        return from + (SWING_END_ANGLE - from) * math.min(1, (now - state.Swing) / SWING_TIME)
    end
    return windUpAngle(T.charge(state.Start, now))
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
        local holdable = not item.Removed and T.isHeld(character, item) and holdableOf(item) or nil
        -- an item that follows the hand's rotation gets no arm pose from the game, so its hand is moved below
        if holdable ~= nil and not holdable.UseHandRotationForHoldAngle then
            -- melee weapons and grenades are held by their unscaled handles and never fill the scaled ones
            -- (MeleeWeapon.Update, Throwable.Update)
            local unscaled = LuaUserData.IsTargetType(holdable, "Barotrauma.Items.Components.MeleeWeapon")
                or LuaUserData.IsTargetType(holdable, "Barotrauma.Items.Components.Throwable")
            local handles = unscaled and holdable.handlePos or holdable.scaledHandlePos
            -- placing holds the item at the end of the straight arm, as far as the hand reaches
            local offset = state.Action == T.PLACE and Vector2(anim.ArmLength, HOLD_OFFSET.Y) or HOLD_OFFSET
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
    for _, hand in ipairs(T.HANDS) do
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
    for _, item in ipairs(heldItems(character)) do
        local throwable = T.throwableOf(item)
        if throwable ~= nil then return item, throwable end
    end
    return nil, nil
end

local function begin(character, action, candidates, now)
    local items = {}
    for _, item in ipairs(candidates) do
        if item.body ~= nil and not (action == T.THROW and T.throwableOf(item) ~= nil) then items[#items + 1] = item end
    end
    if #items == 0 then return end
    lastStart = now
    own = { Action = action, Items = items, Start = now, Character = character }
    posers[character] = own
    ask.start(action, items)
end

-- Where an item is during the action: in the hand, or drawn there when it is thrown straight from the inventory.
local function itemPoint(character, item)
    if T.isHeld(character, item) then return item.WorldPosition end
    return character.AnimController.GetLimb(LimbType.RightHand).WorldPosition
end

local function finish(character, now)
    local action = own
    local points = {}
    for index, item in ipairs(action.Items) do points[index] = itemPoint(character, item) end
    if action.Action == T.THROW then
        action.Charge = T.charge(action.Start, now)
        action.Swing = now
    else
        posers[character] = nil
    end
    own = nil
    holdingClick = true
    ask.release(points, character.CursorWorldPosition)
end

local function cancel(character)
    posers[character] = nil
    own = nil
    ask.cancel()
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
    -- a key typed into a text box or pressed in the settings to bind it is not meant for the character
    local busy = menu or GUI.KeyboardDispatcher.Subscriber ~= nil
    if own == nil then
        if busy or not T.canAct(character) or now - lastStart < T.COOLDOWN then return end
        local action = throwKey.IsHit() and T.THROW or placeKey.IsHit() and T.PLACE
        if action then
            local hovered = hoveredItem(character)
            begin(character, action, hovered ~= nil and { hovered } or heldItems(character), now)
        end
        return
    end
    if not T.canAct(character) or lostItem(character, own.Items) or PlayerInput.SecondaryMouseButtonDown()
        or (not busy and (throwKey.IsHit() or placeKey.IsHit())) then
        cancel(character)
    elseif PlayerInput.PrimaryMouseButtonDown() and not menu and GUI.MouseOn == nil and not inventory.IsMouseOnInventory then
        finish(character, now)
    end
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
                item.body.CollidesWith = T.FLIGHT_COLLISIONS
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
            T.keepOutOfWalls(item, flight)
            if T.touchesSomething(item) then
                -- as in the rules: past the first wall it falls as anything does, onto the next platform
                endFlight(item, flight)
            elseif item.InWater then
                -- as in the rules: in water the item moves as any item, not with a bullet's tenth of the drag
                item.body.FarseerBody.IsBullet = false
            end
        end
    end
end

-- The click fixes the wind-up and the point aimed at; when the game lets the grenade go, it is sent along the arc to
-- that point, as the server does.
local function updateAim(character, now)
    if aim == nil then
        if not grenadeArc.Value or not character.IsKeyDown(InputType.Aim) or not character.CanAim
            or character.Inventory == nil then
            return
        end
        local item, throwable = heldThrowable(character)
        if item == nil then return end
        aim = { Item = item, Throwable = throwable, Start = now }
        ask.aim(item)
        return
    end
    if aim.Item.Removed then
        aim = nil
    elseif aim.Charge ~= nil then
        if not T.isHeld(character, aim.Item) then
            -- a grenade the game has just thrown moves; one dropped any other way lies still
            if aim.Item.ParentInventory == nil and aim.Item.body.LinearVelocity.LengthSquared() > 1 then
                launchGrenade(character, aim)
            end
            aim = nil
        elseif now - aim.Thrown > T.GRENADE_SWING_TIME then
            aim = nil
        else
            aim.Hand = aim.Item.WorldPosition
        end
    elseif not T.isHeld(character, aim.Item) or not character.IsKeyDown(InputType.Aim) then
        aim = nil
        ask.aimEnd()
    elseif character.IsKeyDown(InputType.Shoot) then
        aim.Charge, aim.Thrown, aim.Target = T.charge(aim.Start, now), now, character.CursorWorldPosition
        aim.Hand = aim.Item.WorldPosition
        ask.aimThrow(aim.Target)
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
Hook.Patch("ThrowAnything.Input", "Barotrauma.Character", "ControlLocalPlayer", function(instance)
    if own == nil and not holdingClick then return end
    instance.ClearInput(InputType.Shoot)
    instance.ClearInput(InputType.Use)
    instance.ClearInput(InputType.Select)
end, Hook.HookMethodType.After)

-- Items queue their hold pose while they update and the game applies it after the physics step; queuing the throw
-- pose here, once every item has updated, replaces theirs for the characters that are throwing or placing.
Hook.Patch("ThrowAnything.Pose", "Barotrauma.Character", "UpdateAnimAll", function(_, ptable)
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

-- The flight of an item let go at this point in the hand towards the cursor, slowed by the body's damping as the physics
-- does it every step, through platforms, until the first wall.
local function drawTrajectory(spriteBatch, cam, character, item, point, maxSpeed)
    local start = handStart(character, point)
    local velocity = ConvertUnits.ToDisplayUnits(
        T.launchVelocity(character, item, start, character.CursorWorldPosition, maxSpeed))
    local damping = item.body.FarseerBody.LinearDamping
    -- a plain Lua number would go to the overload for whole numbers
    local fall = Vector2(0, ConvertUnits.ToDisplayUnits(Single(T.GRAVITY)) * PHYSICS_STEP)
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
            nil, T.FLIGHT_COLLISIONS) ~= nil then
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
                if item.Sprite ~= nil and not T.isHeld(character, item) then
                    local hand = character.AnimController.GetLimb(LimbType.RightHand)
                    item.Sprite.Draw(spriteBatch, cam.WorldToScreen(hand.DrawPosition), item.SpriteColor,
                        -hand.Rotation, item.Scale * cam.Zoom)
                end
            end
        end
    end
end

-- Runs before the HUD, so the drawing covers the world but not the interface.
Hook.Patch("ThrowAnything.Draw", "Barotrauma.CharacterHUD", "Draw", function(_, ptable)
    local aiming = aim ~= nil and aim.Charge == nil
    if next(posers) == nil and not aiming then return end
    local spriteBatch, cam, character = ptable["spriteBatch"], ptable["cam"], ptable["character"]
    drawItemsInHand(spriteBatch, cam)
    if own ~= nil and own.Action == T.THROW and own.Character == character then
        local charge = T.charge(own.Start, Timer.GetTime())
        for _, item in ipairs(own.Items) do
            drawTrajectory(spriteBatch, cam, character, item, itemPoint(character, item), T.throwSpeed(character, item, charge))
        end
    elseif aiming then
        drawTrajectory(spriteBatch, cam, character, aim.Item, aim.Item.WorldPosition,
            T.grenadeSpeed(aim.Throwable, T.charge(aim.Start, Timer.GetTime())))
    end
end, Hook.HookMethodType.Before)

Networking.Receive(T.NET_STATE, function(message)
    local character = Entity.FindEntityByID(message.ReadUInt16())
    local action = message.ReadByte()
    local items = {}
    for _ = 1, message.ReadByte() do
        local item = Entity.FindEntityByID(message.ReadUInt16())
        if item ~= nil then items[#items + 1] = item end
    end
    local now = Timer.GetTime()
    if action == T.RELEASE then
        for _, item in ipairs(items) do
            if item.body ~= nil then flying[item] = { Since = now } end
        end
    end
    if character == nil or character == Character.Controlled then return end
    if action == T.THROW or action == T.PLACE then
        if #items > 0 then posers[character] = { Action = action, Items = items, Start = now } end
    elseif action == T.RELEASE and posers[character] ~= nil and posers[character].Action == T.THROW then
        posers[character].Charge = T.charge(posers[character].Start, now)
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
