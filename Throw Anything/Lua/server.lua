-- The server takes every client's requests, checks them and tells the clients nearby which arms to move. The game throws
-- grenades itself; with the setting GrenadeArc they leave along the same arc as any other item.
local T, loadRules, grenadeArc = ...

-- one item per hand
local MAX_ITEMS = 2
-- clients farther away than this cannot see the character and get no arm animation
local VIEW_DISTANCE = 3000
local GRENADE_HOOK = "ThrowAnything.GrenadeRelease"

-- client -> { Character, Item, Throwable, Start, Charge, Thrown, Target, Hand } while it aims a grenade
local aiming = {}
local watchingRelease = false

local function sendState(character, action, items)
    for _, client in pairs(Client.ClientList) do
        local viewer = client.Character
        if viewer == nil or viewer.IsDead
            or Vector2.Distance(viewer.WorldPosition, character.WorldPosition) < VIEW_DISTANCE then
            local message = Networking.Start(T.NET_STATE)
            message.WriteUInt16(character.ID)
            message.WriteByte(action)
            message.WriteByte(#items)
            for _, item in ipairs(items) do message.WriteUInt16(item.ID) end
            Networking.Send(message, client.Connection)
        end
    end
end

local rules = loadRules(function(client) return client.Character end, sendState)

local function findItem(id)
    local item = Entity.FindEntityByID(id)
    return item ~= nil and LuaUserData.IsTargetType(item, "Barotrauma.Item") and item or nil
end

-- The game lets a grenade go from the hand straight towards the cursor at full force (Throwable.Update, Holdable.Drop)
-- and the physics has already moved it a step. It is put back where the hand last held it, or at the shoulder when a
-- wall is in between, and sent along the arc to the point the client aimed at, as fast as the wind-up allows; the
-- game's own effects of the throw stay as they are.
local function launchGrenade(state)
    local character, item = state.Character, state.Item
    local anim = character.AnimController
    local start = rules.handPosition(character, item, state.Hand)
    local from = start ~= nil and state.Hand or anim.AimSourceWorldPos
    local velocity = T.launchVelocity(character, item, from, state.Target, T.grenadeSpeed(state.Throwable, state.Charge))
    item.SetTransform(start or anim.AimSourceSimPos, 0)
    item.body.LinearVelocity = velocity
    rules.watchLanding(item, {})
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
            if item.Removed or state.Character.Removed or now - state.Thrown > T.GRENADE_SWING_TIME then
                aiming[client] = nil
            elseif not T.isHeld(state.Character, item) then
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
        Hook.Remove("think", GRENADE_HOOK)
    end
end

local function startAim(client, item)
    local character = client.Character
    if not grenadeArc.Value or not T.canAct(character) or item == nil or item.Removed
        or not T.isHeld(character, item) then
        return
    end
    local throwable = T.throwableOf(item)
    if throwable == nil then return end
    aiming[client] = { Character = character, Item = item, Throwable = throwable, Start = Timer.GetTime() }
end

-- The click fixes the wind-up and names the point aimed at: the server knows only the aim's angle.
local function aimThrow(client, target)
    local state = aiming[client]
    if state == nil or state.Charge ~= nil then return end
    local now = Timer.GetTime()
    state.Charge = T.charge(state.Start, now)
    state.Thrown = now
    state.Target = rules.aimedAt(state.Character, target)
    state.Hand = state.Item.WorldPosition
    -- the server sends positions before Lua's think runs, so the game's own throw would reach the clients first:
    -- nothing goes out until the grenade is on its arc
    state.Item.DelayPositionUpdates(T.GRENADE_SWING_TIME)
    if not watchingRelease then
        watchingRelease = true
        Hook.Add("think", GRENADE_HOOK, watchRelease)
    end
end

local function readPoint(message)
    return Vector2(message.ReadSingle(), message.ReadSingle())
end

Networking.Receive(T.NET_REQUEST, function(message, client)
    if not Game.RoundStarted then return end
    local action = message.ReadByte()
    if action == T.THROW or action == T.PLACE then
        local count = message.ReadByte()
        if count < 1 or count > MAX_ITEMS then return end
        local items = {}
        for index = 1, count do
            items[index] = findItem(message.ReadUInt16())
            if items[index] == nil then return end
        end
        rules.start(client, action, items)
    elseif action == T.RELEASE then
        local points = {}
        for index = 1, rules.waiting(client) or 0 do points[index] = readPoint(message) end
        rules.release(client, points, readPoint(message))
    elseif action == T.CANCEL then
        rules.cancel(client)
    elseif action == T.AIM then
        startAim(client, findItem(message.ReadUInt16()))
    elseif action == T.AIM_THROW then
        aimThrow(client, readPoint(message))
    elseif action == T.AIM_END then
        if aiming[client] ~= nil and aiming[client].Charge == nil then aiming[client] = nil end
    end
end)

Hook.Add("roundEnd", "ThrowAnything.Server", function()
    aiming = {}
end)

Hook.Add("client.disconnected", "ThrowAnything.Server", function(client)
    rules.forget(client)
    aiming[client] = nil
end)
