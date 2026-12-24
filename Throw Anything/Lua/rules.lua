-- Carries out throws and placements and decides whether they are allowed: on the server for every client, in singleplayer
-- on the player's own machine. A player is whatever the caller tells its players apart by.
--   controlled(player)                  the character the player controls now
--   notify(character, action, items)    tells whoever draws the character's arms and the items it lets go
local T, controlled, notify = ...

-- NetConfig.MaxPhysicsBodyVelocity: the server reports an error for faster bodies when it syncs them
local MAX_BODY_VELOCITY = 64
-- a point a player may name as the aim, in world units: anything beyond is not a place in the level
local MAX_COORDINATE = 10000000
-- slack for the hand position the player's client measured a moment ago, in world units
local REACH_TOLERANCE = 100
-- ServerLog.MessageType.ItemInteraction
local LOG_ITEM_INTERACTION = 1
local FLIGHT_HOOK = "ThrowAnything.Flight"

local rules = {}

-- player -> { Action, Character, Items, Start } between the key press and the click
local pending = {}
local lastStart = {}
-- thrown item -> { CollidesWith, DontCleanUp } as they were before the throw, given back once it hits something; without
-- them after that, and for a grenade the game threw itself. T.keepOutOfWalls keeps the item's last place here too
local flying = {}
local watchingFlight = false

local function ownsItem(character, item)
    return not item.Removed and item.body ~= nil and item.ParentInventory ~= nil and not item.ParentInventory.Locked
        and not item.IsStuckInHandSlot and item.GetRootInventoryOwner() == character
end

local function endFlight(item, flight)
    if flight.CollidesWith == nil then return end
    item.body.CollidesWith = flight.CollidesWith
    item.body.FarseerBody.IsBullet = false
    item.DontCleanUp = flight.DontCleanUp
    flight.CollidesWith = nil
end

-- Every frame while something flies, so that an item that has hit a wall stops on the very next platform below. An
-- item that leaves the submarine's rooms has no platform left to pass and could sink in the open sea for a long while,
-- so it is no longer watched there.
local function watchFlight()
    for item, flight in pairs(flying) do
        if item.Removed or item.body == nil then
            flying[item] = nil
        elseif item.CurrentHull == nil and item.ParentInventory == nil then
            endFlight(item, flight)
            flying[item] = nil
        elseif item.ParentInventory ~= nil
            or (item.body.LinearVelocity.LengthSquared() < 0.01 and T.touchesSomething(item)) then
            endFlight(item, flight)
            if item.ParentInventory == nil then
                -- the game sends the place of a lying item only every half a minute (Item.UpdateNetPosition), and until
                -- then a player whose own bounce went another way would see it elsewhere
                item.PositionUpdateInterval = 0
                -- for other mods
                Hook.Call("ThrowAnything.ItemLanded", item)
            end
            flying[item] = nil
        else
            T.keepOutOfWalls(item, flight)
            if flight.CollidesWith ~= nil and T.touchesSomething(item) then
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
        Hook.Remove("think", FLIGHT_HOOK)
    end
end

-- flight: what endFlight gives back
function rules.watchLanding(item, flight)
    flying[item] = flight
    if not watchingFlight then
        watchingFlight = true
        Hook.Add("think", FLIGHT_HOOK, watchFlight)
    end
end

-- The point the player names as the aim, or the game's own idea of it when that is no place in the level.
function rules.aimedAt(character, target)
    -- written as "not <" so that a NaN is refused too
    if not (math.abs(target.X) < MAX_COORDINATE and math.abs(target.Y) < MAX_COORDINATE) then
        return character.CursorWorldPosition
    end
    return target
end

-- A point in the hand, in sim units, if it is within arm's reach and no wall is in between. It comes from the player's
-- client, as the server's own arm is not in the wind-up or placing pose.
function rules.handPosition(character, item, point)
    local anim = character.AnimController
    local torso = anim.GetLimb(LimbType.Torso) or anim.MainLimb
    -- the held item's centre may stick out past the hand by half its length; a plain Lua number would go to the
    -- overload for whole numbers
    local reach = ConvertUnits.ToDisplayUnits(Single(anim.ArmLength)) + math.max(item.Rect.Width, item.Rect.Height) / 2
        + REACH_TOLERANCE
    -- written as "not <=" so that a NaN is refused too
    if not (Vector2.Distance(point, torso.WorldPosition) <= reach) then return nil end
    local target = ConvertUnits.ToSimUnits(point)
    if character.Submarine ~= nil then target = target - character.Submarine.SimPosition end
    if Submarine.PickBody(character.SimPosition, target, nil, Physics.CollisionWall) ~= nil then return nil end
    return target
end

-- Like Throwable: drop the item and push it; until it hits something it flies through platforms. It leaves from the
-- hand, or from the shoulder when the hand is beyond a wall, towards the point aimed at: the same start and arc as the
-- line the player sees.
local function throw(character, item, charge, point, target)
    local anim = character.AnimController
    local start = rules.handPosition(character, item, point)
    local from = start ~= nil and point or anim.AimSourceWorldPos
    local velocity = T.launchVelocity(character, item, from, target, T.throwSpeed(character, item, charge))
    start = start or anim.AimSourceSimPos

    item.Drop(character)
    if item.ParentInventory ~= nil then return false end
    item.SetTransform(start, 0)
    rules.watchLanding(item, { CollidesWith = item.body.CollidesWith, DontCleanUp = item.DontCleanUp })
    item.body.CollidesWith = T.FLIGHT_COLLISIONS
    item.body.FarseerBody.IsBullet = true
    -- bots tidying up would catch it in the air
    item.DontCleanUp = true
    item.body.ApplyLinearImpulse(velocity * item.body.Mass, MAX_BODY_VELOCITY)
    if SERVER then Game.Log(character.Name .. " threw " .. item.Name, LOG_ITEM_INTERACTION) end
    return true
end

-- Lets the item go where the player saw it in the hand.
local function place(character, item, point)
    local target = rules.handPosition(character, item, point)
    if target == nil then return false end

    item.Drop(character)
    if item.ParentInventory ~= nil then return false end
    item.SetTransform(target, 0)
    return true
end

function rules.start(player, action, items)
    local character = controlled(player)
    local now = Timer.GetTime()
    if not T.canAct(character) or now - (lastStart[player] or -T.COOLDOWN) < T.COOLDOWN then return end
    for index, item in ipairs(items) do
        if not ownsItem(character, item) or (index > 1 and item == items[1]) then return end
        -- only a single item comes straight from the inventory; two items need them in the hands
        if #items > 1 and not T.isHeld(character, item) then return end
        if action == T.THROW and T.throwableOf(item) ~= nil then return end
    end

    if pending[player] ~= nil then notify(pending[player].Character, T.CANCEL, {}) end
    lastStart[player] = now
    pending[player] = { Action = action, Character = character, Items = items, Start = now }
    notify(character, action, items)
end

-- how many items the player's action waits to let go, nil without one
function rules.waiting(player)
    return pending[player] ~= nil and #pending[player].Items or nil
end

-- Throws or lets go every item of the action from the point the player saw it in the hand (points in item order).
function rules.release(player, points, target)
    local state = pending[player]
    if state == nil then return end
    pending[player] = nil
    local character = state.Character
    local done = {}
    if controlled(player) == character and T.canAct(character) then
        local charge = T.charge(state.Start, Timer.GetTime())
        target = rules.aimedAt(character, target)
        for index, item in ipairs(state.Items) do
            if ownsItem(character, item) then
                if state.Action == T.THROW then
                    if throw(character, item, charge, points[index], target) then done[#done + 1] = item end
                elseif place(character, item, points[index]) then
                    done[#done + 1] = item
                end
            end
        end
    end
    if #done == 0 then
        notify(character, T.CANCEL, {})
    else
        -- clients make thrown items fly through platforms too
        notify(character, T.RELEASE, state.Action == T.THROW and done or {})
    end
end

function rules.cancel(player)
    local state = pending[player]
    if state == nil then return end
    pending[player] = nil
    notify(state.Character, T.CANCEL, {})
end

function rules.forget(player)
    pending[player] = nil
    lastStart[player] = nil
end

Hook.Add("roundEnd", "ThrowAnything.Rules", function()
    pending = {}
    lastStart = {}
    flying = {}
end)

return rules
