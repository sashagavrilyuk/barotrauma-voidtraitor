if CLIENT then return end

local config = Traitormod.Config.Wiring
local spool = math.floor(config.SpoolMeters * 100 + 0.5)
local gap = math.floor(config.CutMeters * 100 + 0.5)
local most = math.floor(config.CutMaxMeters * 100 + 0.5)
local remove = math.floor(config.RemoveMeters * 100 + 0.5)
local cutTime = math.floor(config.CutSeconds * 1000 + 0.5)
local net = "VoidTraitor_Wiring"
local componentEvent = LuaUserData.CreateStatic("Barotrauma.Item+ComponentStateEventData", true)
local main = LuaUserData.CreateStatic("Barotrauma.GameMain")
LuaUserData.RegisterType("Barotrauma.KarmaManager")
local effectEvent = LuaUserData.CreateStatic("Barotrauma.Item+ApplyStatusEffectEventData", true)
local busy, claims, lastRequest, placed = {}, {}, {}, {}
local surplus = {}
local HOLDER = "vt_wireend"
local splices = {vt_powersplice = true, vt_signalsplice = true}
local joints = {vt_powerjoint = true, vt_signaljoint = true}
local CONFIG, CUT, LINK, SHORT, BLOCKED, LIMIT, JOINT, UNJOINT, BUSY, HUNG = 0, 1, 2, 3, 4, 5, 6, 7, 8, 9
-- ServerLog.MessageType.Wiring
local LOG_WIRING = 5
LuaUserData.RegisterType("System.Collections.Generic.HashSet`1[[Barotrauma.Items.Components.Wire]], System.Collections")

local function reply(client, code, amount)
    local msg = Networking.Start(net)
    msg.WriteByte(code)
    msg.WriteUInt16(amount or 0)
    if code == CONFIG then
        msg.WriteUInt16(gap)
        msg.WriteUInt16(most)
        msg.WriteUInt16(remove)
        msg.WriteUInt16(cutTime)
    end
    Networking.Send(msg, client.Connection)
end

local function live(item)
    return item ~= nil and not item.Removed and not item.IsInRemoveQueue
end

local function held(user, item)
    return live(item) and item.ParentInventory == user.Inventory and not user.Inventory.Locked
        and (user.Inventory.IsInLimbSlot(item, InvSlotType.RightHand) or user.Inventory.IsInLimbSlot(item, InvSlotType.LeftHand))
end

local function ready(client, user)
    return Game.RoundStarted and client.InGame and user ~= nil and client.Character == user and not user.Removed
        and not user.IsDead and user.CanInteract and not user.LockHands and user.Inventory ~= nil and Game.ServerSettings.AllowRewiring
end

local function stock(item)
    return math.floor(item.ConditionPercentage * spool / 100 + 0.5)
end

local function setStock(item, length)
    item.Condition = item.MaxCondition * math.min(spool, length) / spool
    surplus[item] = length > spool and length - spool or nil
end

-- What a roll or a wire holds, the part beyond one roll included.
local function amount(item)
    return stock(item) + (surplus[item] or 0)
end

-- The free rolls of one kind of wire a player carries.
local function rolls(user, prefab, except)
    local list = {}
    for item in user.Inventory.AllItems do
        local w = item ~= except and item.Prefab == prefab and live(item) and item.GetComponentString("Wire")
        if w and not w.Connections[1] and not w.Connections[2] then list[#list + 1] = item end
    end
    return list
end

local function budget(user, roll)
    local total = amount(roll)
    for _, item in ipairs(rolls(user, roll.Prefab, roll)) do total = total + amount(item) end
    return total
end

-- A roll spawned in a free pocket, or on a stack with room, is never seen falling out of the player. Spawned straight into
-- an inventory without one, it would go to a hand and push the held tool back into its pocket, so then it is laid at the
-- player's feet.
local function spawnRoll(user, prefab, length)
    local condition, inventory = prefab.Health * length / spool, user.Inventory
    for i = 0, inventory.Capacity - 1 do
        if inventory.SlotTypes[i + 1] == InvSlotType.Any and inventory.CanBePutInSlot(prefab, i, condition) then
            return Entity.Spawner.AddItemToSpawnQueue(prefab, inventory, condition, nil, nil, true, false, InvSlotType.Any)
        end
    end
    Entity.Spawner.AddItemToSpawnQueue(prefab, user.Position, user.Submarine, condition, nil, function(item)
        if not user.Removed and user.Inventory.IsAnySlotAvailable(item) then
            user.Inventory.TryPutItem(item, user, {InvSlotType.Any})
        end
    end)
end

-- The wire a player carries changes by delta and is laid out again as full rolls and at most one partial roll, so
-- partial rolls are the first to be used up and the first to be topped up. Full rolls may share a slot (only full rolls
-- stack), so they are only taken away or added whole. A rest too short to show on a roll stays with keep, the wire just
-- laid, or with a full roll, instead of becoming an empty-looking roll.
local function restock(user, prefab, delta, except, keep)
    local parts, fulls, total = {}, {}, delta
    for _, item in ipairs(rolls(user, prefab, except)) do
        if stock(item) < spool then
            parts[#parts + 1] = item
            total = total + amount(item)
        else
            fulls[#fulls + 1] = item
            total = total + (surplus[item] or 0)
            surplus[item] = nil
        end
    end
    while total < 0 and #fulls > 0 do
        Entity.Spawner.AddItemToRemoveQueue(table.remove(fulls))
        total = total + spool
    end
    local rest = total % spool
    local holder = keep or fulls[1]
    if rest > 0 and rest < spool / 100 and holder then
        setStock(holder, amount(holder) + rest)
        total, rest = total - rest, 0
    end
    -- The partial roll keeps only the rest. Filled up in its own pocket it would lie beside the stack of full rolls, one
    -- more with every run, so a full roll comes as a new one, which the game puts on the stack.
    for i, item in ipairs(parts) do
        if i == 1 and rest > 0 then setStock(item, rest) else Entity.Spawner.AddItemToRemoveQueue(item) end
    end
    if #parts == 0 and rest > 0 then spawnRoll(user, prefab, rest) end
    for _ = 1, math.floor(total / spool) do spawnRoll(user, prefab, spool) end
end

local function give(user, prefab, length)
    if length > 0 then restock(user, prefab, length) end
end

-- The equipped roll becomes the installed wire; what it held beyond the run goes back to the wire the player carries.
local function payment(user, roll, cost)
    if budget(user, roll) < cost then return nil end
    return function()
        local own = amount(roll)
        setStock(roll, cost)
        restock(user, roll.Prefab, own - cost, roll, roll)
    end
end

-- A run that the roll in hand keeps going from: a full one stays full for as long as the other rolls can pay, a partial
-- one stays the only partial roll the player has.
local function consume(user, roll, cost)
    local left = budget(user, roll) - cost
    local own = amount(roll) < spool and left % spool or spool
    if own < spool / 100 then own = own + spool end
    own = math.min(own, left)
    restock(user, roll.Prefab, amount(roll) - cost - own, roll)
    setStock(roll, own)
end

local function notify(item)
    Networking.CreateEntityEvent(item, componentEvent.__new(item.GetComponentString("ConnectionPanel"), nil))
end

local function nodes(w)
    local points = {}
    for p in w.GetNodes() do points[#points + 1] = p end
    return points
end

local function distance(a, b)
    local x, y = a.X - b.X, a.Y - b.Y
    return math.sqrt(x*x + y*y)
end

local function length(w)
    return math.max(1, math.floor(w.Length + 0.5))
end

local function loose(w)
    return w.Connections[1] == nil or w.Connections[2] == nil
end

-- How much wire a wire on the wall holds: what was paid for it, which every change keeps whole, so rounding each new
-- length never loses a centimetre. One the map put there, or one a boat's reset renewed, is at full condition whatever
-- its length, so where the two do not agree the length counts.
local function material(w)
    local held, run = amount(w.Item), length(w)
    return math.abs(held - run) <= 10 and held or run
end

-- The wire remains in its boat's frame even when the diver has no current hull. A ray does not hit the body it starts
-- in, so inside the boat it goes from the wire to the player: the wall a wire runs in does not hide it, any other does.
local function reachable(user, sub, point)
    if not sub or (user.Submarine and user.Submarine ~= sub) then return false end
    local start = user.WorldPosition - sub.Position
    local pos = point + sub.HiddenSubPosition
    if distance(start, pos) > 150 then return false end
    if user.Submarine then return Submarine.CheckVisibility(pos * 0.01, start * 0.01, true) == nil end
    return Submarine.CheckVisibility(user.SimPosition, (pos + sub.Position) * 0.01, false, true) == nil
        and Submarine.CheckVisibility(start * 0.01, pos * 0.01, true) == nil
end

-- A wire on the wall, its ends plugged in or free, and not a roll being run: the body of its item is off.
local function installed(w, sub)
    if not w or not live(w.Item) or w.Item.Submarine ~= sub or w.Item.ParentInventory or w.Item.IsHidden
        or w.Hidden or w.HiddenInGame or w.Locked or not w.DropOnConnect then return false end
    local a, b = w.Connections[1], w.Connections[2]
    for _, c in pairs({a, b}) do
        if not live(c.Item) or c.Item.Submarine ~= sub or c.Item.IsHidden then return false end
    end
    if a and b then return a.Item ~= b.Item end
    return w.Item.body ~= nil and not w.Item.body.Enabled and #nodes(w) > 1
end

-- A wire has two slots, counted from 1 as Lua counts Connections: its first node is at the first, its last node at the
-- second, and an end is free when its slot is empty. ConnectWire, as the game's own panel uses it, also joins the power
-- grids at both ends.
local function put(w, slot, pin)
    w.Connect(pin, slot - 1, false, false)
    pin.ConnectWire(w)
end

local function slotOf(w, pin)
    return w.Connections[1] == pin and 1 or 2
end

local function reverse(p)
    for i = 1, math.floor(#p / 2) do p[i], p[#p+1-i] = p[#p+1-i], p[i] end
    return p
end

-- A wire plugged in at one end has that end at its first slot. A client puts what a panel event names into the first
-- empty slot, and the free end would hang from the wrong node there.
local function turn(w)
    local c = w.Connections[2]
    if w.Connections[1] or not c then return end
    w.RemoveConnection(c)
    w.Connect(c, 0, false, false)
    w.SetNodes(reverse(nodes(w)))
    notify(c.Item)
end

-- The game leaves a wire on the wall alone, whatever its ends are plugged into, but for bots, which tidy up one that is
-- plugged into nothing, and for whoever carried it last, who may take it back into that inventory from anywhere
-- (Inventory.ServerEventRead). The wire's own event follows.
local function hang(w)
    local item = w.Item
    -- A roll dropped on the floor stays queued for position updates, and sending one enables the body again.
    item.PositionUpdateInterval = math.huge
    if item.body then item.body.Enabled = false end
    item.DontCleanUp = true
    item.PreviousParentInventory = nil
    w.IsActive = false
    turn(w)
end

-- A roll that becomes a wire on the wall leaves the inventory. The game takes it out only when both its ends are plugged
-- in, and only through its picker, which a roll that was not picked up from the floor does not have.
local function release(w)
    local inventory = w.Item.ParentInventory
    if inventory then
        inventory.RemoveItem(w.Item)
        inventory.CreateNetworkEvent()
    end
    hang(w)
end

-- A panel keeps a wire unplugged in it hanging there and sparking. One led on from there, cut off or thrown aside no
-- longer does.
local function unhook(w, point)
    local sub = w.Item.Submarine
    for item in Item.ItemList do
        if item.Submarine == sub and distance(item.Position - sub.HiddenSubPosition, point) < 100 then
            local panel = item.GetComponentString("ConnectionPanel")
            if panel and panel.DisconnectedWires.Contains(w) then
                panel.DisconnectedWires.Remove(w)
                notify(item)
            end
        end
    end
end

-- Wires are the same colour when they are the same wire and none was recoloured in the editor.
local function sameColor(a, b)
    local c, d = a.SpriteColor, b.SpriteColor
    return a.Prefab == b.Prefab and c.R == d.R and c.G == d.G and c.B == d.B and c.A == d.A
end

-- A piece split off a wire keeps the colour the wire was given in the editor, and if a player has run that wire it is no
-- more one of the boat's own, which a server may lock at the start of a round (GameSession.StartRound).
local function resemble(piece, from)
    piece.GetComponentString("Wire").NoAutoLock = from.GetComponentString("Wire").NoAutoLock
    if sameColor(piece, from) then return end
    piece.SpriteColor = from.SpriteColor
    Networking.CreateEntityEvent(piece, Item.ChangePropertyEventData(piece.SerializableProperties[Identifier("SpriteColor")], piece))
end

local function contact(item, power)
    for c in item.GetComponentString("ConnectionPanel").Connections do
        if c.IsPower == power then return c end
    end
end

-- The points of a wire from one slot to the other. The game keeps a single node of a wire that ends where it began.
local function course(w, slot)
    local p = nodes(w)
    p[2] = p[2] or p[1]
    return slot == 2 and reverse(p) or p
end

-- Lays a wire along points that start at a slot.
local function lay(w, slot, points)
    w.SetNodes(slot == 1 and points or reverse(points))
end

-- How far along the polyline the point lies, if it lies on it, and the polyline's length.
local function nearest(points, pos)
    local best, along, total = 12, nil, 0
    for i = 2, #points do
        local a, b = points[i-1], points[i]
        local d = distance(a, b)
        if d > 0 then
            local t = ((pos.X-a.X)*(b.X-a.X) + (pos.Y-a.Y)*(b.Y-a.Y)) / (d*d)
            t = math.max(0, math.min(t, 1))
            local delta = distance(a + (b-a)*t, pos)
            if delta < best then best, along = delta, total + d*t end
            total = total + d
        end
    end
    return along, total
end

local function split(points, at)
    local left, right = {points[1]}, {}
    for i = 2, #points do
        local a, b = points[i-1], points[i]
        local d = distance(a, b)
        if #right == 0 and d > 0 and at <= d then
            local p = a + (b-a)*(at/d)
            if at > 0 then left[#left+1] = p end
            right[1] = p
            if at < d then right[2] = b end
        elseif #right == 0 then
            left[#left+1] = b
            at = at - d
        else
            right[#right+1] = b
        end
    end
    -- Rounding along a polyline may put its very end a hair past the last point.
    if #right == 0 then right[1] = points[#points] end
    return left, right
end

local function report(user, action, item)
    Game.Log(user.Name .. " " .. action .. " " .. item.Name .. " #" .. item.ID, LOG_WIRING)
end

-- Everyone nearby hears the cutters snip: each client plays the sound of their OnSevered effect.
local function snip(user, tool)
    Networking.CreateEntityEvent(tool, effectEvent.__new(ActionType.OnSevered, tool.GetComponentString("Holdable"), user, nil, nil, nil))
end

local function wiresOn(item)
    local list, pin = {}, nil
    for c in item.GetComponentString("ConnectionPanel").Connections do
        for w in c.Wires do list[#list + 1], pin = w, c end
    end
    return list, pin
end

-- Whether nothing may be plugged into a joint: the game locks the panels of an outpost and those of some missions.
local function panelLocked(item)
    local panel = item.GetComponentString("ConnectionPanel")
    return panel.Locked or panel.TemporarilyLocked
end

-- As when a wire is unplugged in a panel, a player who takes many apart in a minute loses karma.
local function disconnected(user, w) main.Server.KarmaManager.OnWireDisconnected(user, w) end

-- Whether a wire carries power or a signal (false): what it is plugged into tells, for a roll run from a free end what
-- that wire is plugged into. A wire plugged into nothing is neither (nil).
local function kind(w, asked)
    local holder
    for i = 1, 2 do
        local c = w.Connections[i]
        if c and c.Item.Prefab.Identifier.Value ~= HOLDER then return c.IsPower end
        holder = holder or c
    end
    if not holder then return nil end
    for x in holder.Wires do
        if x ~= w and x ~= asked then return kind(x, w) end
    end
    return nil
end

local function mismatched(a, b)
    return a ~= nil and b ~= nil and a ~= b
end

-- A signal joint needs PowerTransfer to relay signals, and on every rewiring PowerTransfer
-- copies the whole connected group to each member, so the cost grows with the square of its size.
local function signalGroupFull(queue)
    local seen, count = {}, 0
    while #queue > 0 do
        local c = table.remove(queue)
        if not seen[c] and c.Item.GetComponentString("PowerTransfer") then
            seen[c] = true
            count = count + 1
            if count >= config.SignalJoints then return true end
            for r in c.Recipients do queue[#queue+1] = r end
        end
    end
    return false
end

-- The item its wires meet at goes, and each of them keeps its end there, free.
local function takeOut(item)
    local list = wiresOn(item)
    for _, w in ipairs(list) do w.RemoveConnection(item) end
    Entity.Spawner.AddItemToRemoveQueue(item, function()
        for _, w in ipairs(list) do
            if live(w.Item) then
                hang(w)
                w.CreateNetworkEvent()
            end
        end
    end)
end

-- Wires meet in a new joint or sleeve: members are {w = wire, slot = the slot that goes there}, each free there or on an
-- old item that goes, and join(connection) may attach one more wire. The new item's wiring is sent once, after the old
-- items are gone: the client can attach a wire only once it no longer sees it on the old item, and the server skips a
-- panel event while an identical one is still unsent (that one is written later with the newest state but keeps its
-- earlier place). after(joint, joined) follows, or after() if a wire or an old item went first.
local function junction(sub, point, power, members, olds, sleeve, join, after)
    local was = {}
    for _, item in ipairs(olds) do was[item] = true end
    for _, m in ipairs(members) do busy[m.w] = true end
    local function free()
        for _, m in ipairs(members) do busy[m.w] = nil end
    end
    local id = sleeve and (power and "vt_powersplice" or "vt_signalsplice") or (power and "vt_powerjoint" or "vt_signaljoint")
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs[id], point + sub.HiddenSubPosition, sub, nil, nil, function(joint)
        local intact = Game.RoundStarted
        for _, item in ipairs(olds) do intact = intact and live(item) end
        for _, m in ipairs(members) do
            local c = m.w.Connections[m.slot]
            intact = intact and live(m.w.Item) and (not c or was[c.Item])
        end
        if not intact then
            free()
            Entity.Spawner.AddItemToRemoveQueue(joint)
            if after then after() end
            return
        end
        local pin = contact(joint, power)
        for _, m in ipairs(members) do
            local c = m.w.Connections[m.slot]
            if c then m.w.RemoveConnection(c.Item) else unhook(m.w, point) end
            put(m.w, m.slot, pin)
        end
        local left = #olds
        local function gone()
            left = left - 1
            if left > 0 then return end
            free()
            if not Game.RoundStarted then return end
            for _, m in ipairs(members) do
                if live(m.w.Item) then turn(m.w) end
            end
            local joined = join and live(joint) and join(pin)
            notify(joint)
            for _, m in ipairs(members) do
                local far = live(m.w.Item) and m.w.OtherConnection(pin)
                if far and live(far.Item) then notify(far.Item) end
                if live(m.w.Item) then m.w.CreateNetworkEvent() end
            end
            if after then after(joint, joined) end
        end
        for _, item in ipairs(olds) do Entity.Spawner.AddItemToRemoveQueue(item, gone) end
        if left == 0 then gone() end
    end)
end

-- Two wires that meet end to end, free there or on an old item that goes, become one wire: a takes over the run of b and
-- goes on to its far end, attached there only after b is gone (see junction). They meet in a sleeve instead if their
-- colours differ, or if one wire cannot hold all their nodes.
local function fuse(a, b, old, power, after)
    after = after or function() end
    local sub, first, last = a.w.Item.Submarine, course(a.w, 3 - a.slot), course(b.w, b.slot)
    local near, far = a.w.Connections[3 - a.slot], b.w.Connections[3 - b.slot]
    local queue = {near}
    queue[#queue + 1] = far
    local whole = #first + #last <= 256 and not (near and far and near.Item == far.Item)
        and (sameColor(a.w.Item, b.w.Item) or (not power and signalGroupFull(queue)))
    if not whole then return junction(sub, first[#first], power, {b, a}, {old}, true, nil, after) end
    local total = material(a.w) + material(b.w)
    first[#first] = nil
    for _, p in ipairs(last) do first[#first+1] = p end
    -- An old item holds both until it is gone, so that no client sees them come apart in between.
    if not old then unhook(b.w, last[1]) end
    if far then b.w.RemoveConnection(far.Item) end
    surplus[b.w.Item] = nil
    busy[a.w] = true
    local left = old and 2 or 1
    local function gone()
        left = left - 1
        if left > 0 then return end
        busy[a.w] = nil
        if not Game.RoundStarted or not live(a.w.Item) then return end
        if far and live(far.Item) then
            put(a.w, a.slot, far)
            notify(far.Item)
        end
        lay(a.w, 3 - a.slot, first)
        setStock(a.w.Item, total)
        hang(a.w)
        if near and live(near.Item) then notify(near.Item) end
        a.w.CreateNetworkEvent()
        after()
    end
    Entity.Spawner.AddItemToRemoveQueue(b.w.Item, gone)
    if old then Entity.Spawner.AddItemToRemoveQueue(old, gone) end
end

-- What holds two wires together by itself also goes by itself: the holder a roll is run from a free end by makes one
-- wire or a sleeve of both once the run is over, a third wire on a sleeve makes it a joint, and either goes when only
-- one wire is left on it. A joint stays until it is taken away.
local settle
function settle(item, after)
    after = after or function() end
    local id = live(item) and item.Prefab.Identifier.Value
    if id ~= HOLDER and not splices[id] then return after() end
    local list, pin = wiresOn(item)
    for _, w in ipairs(list) do
        if not live(w.Item) or w.Item.ParentInventory then return after() end
        -- Another change of this wire is waiting for its new items.
        if busy[w] then return Timer.NextFrame(function() settle(item, after) end) end
    end
    if #list < 2 then
        takeOut(item)
        return after()
    end
    local members = {}
    for i, w in ipairs(list) do members[i] = {w = w, slot = slotOf(w, pin)} end
    if splices[id] then
        if #list < 3 then return after() end
        return junction(item.Submarine, item.Position - item.Submarine.HiddenSubPosition, pin.IsPower, members, {item}, false, nil, after)
    end
    local power = kind(list[1])
    if power == nil then power = kind(list[2]) end
    if power == nil then power = pin.IsPower end
    -- The wire attached last keeps going; the panel at the far end of the other has not changed recently.
    fuse(members[2], members[1], item, power, after)
end

-- Cutters take a joint or sleeve out: each of its wires keeps its end where it was. One a roll is being run from is
-- taken until that run is over.
local function removeJoint(user, tool, joint)
    if panelLocked(joint) or not reachable(user, joint.Submarine, joint.Position - joint.Submarine.HiddenSubPosition) then return BLOCKED end
    local list = wiresOn(joint)
    for _, x in ipairs(list) do
        if x.Locked then return BLOCKED end
        if busy[x] or x.Item.ParentInventory then return BUSY end
    end
    if #list > 0 then disconnected(user, list[1]) end
    takeOut(joint)
    report(user, "removed a joint", joint)
    snip(user, tool)
    return UNJOINT, splices[joint.Prefab.Identifier.Value] and 1 or 0
end

local function pinOf(w) return w.Connections[1] or w.Connections[2] end

-- The nodes of a run from where it starts to a point, and what it costs.
local function branchPath(w, point)
    local pin = pinOf(w)
    if not pin then return {point}, 0 end
    local route = nodes(w)
    if #route == 0 or #route >= 255 then return end
    if slotOf(w, pin) == 2 then reverse(route) end
    -- ServerEventRead changes the nodes without refreshing Wire.Length. A run keeps both its end nodes even where they
    -- meet, or it could not become one wire with another later.
    if #route < 2 or distance(route[#route], point) > 0.01 then route[#route+1] = point end
    local total = 0
    for i = 2, #route do total = total + distance(route[i-1], route[i]) end
    return route, math.max(1, math.floor(total + 0.5))
end

-- A run from pin ends: the roll goes from the hand to the wall along its route, paid for.
local function finish(w, pin, route, pay)
    release(w)
    lay(w, slotOf(w, pin), route)
    pay()
end

-- Whether a run from pin already reaches item. A run from a free end of its own colour becomes one wire with that wire,
-- so it also starts where that wire comes from: a second wire between two points that one wire already joins adds
-- nothing, and becoming one with it would attach the wire to an item whose panel event of this action is still unsent.
local function reaches(pin, roll, item)
    if pin.Item == item then return true end
    if pin.Item.Prefab.Identifier.Value ~= HOLDER then return false end
    for x in pin.Wires do
        local far = x ~= roll and sameColor(x.Item, roll.Item) and x.OtherConnection(pin)
        if far and far.Item == item then return true end
    end
    return false
end

-- A free roll starts a new wire from a sleeve or joint; a roll already run from somewhere finishes on it.
local function link(user, roll, w, target)
    local sub, point = target.Submarine, target.Position - target.Submarine.HiddenSubPosition
    local pin = pinOf(w)
    local c = contact(target, target.Prefab.Identifier.Value == "vt_powerjoint" or target.Prefab.Identifier.Value == "vt_powersplice")
    local list = wiresOn(target)
    if busy[w] or panelLocked(target) or #list >= c.MaxWires or (pin and pin.Item == target) or mismatched(kind(w), c.IsPower)
        or not reachable(user, sub, point) then return BLOCKED end
    for _, x in ipairs(list) do
        local far = x.OtherConnection(c)
        if pin and far and reaches(pin, w, far.Item) then return BLOCKED end
        if busy[x] then return BUSY end
    end
    if not pin then
        put(w, 1, c)
        w.SetNodes({point})
        notify(target)
        w.CreateNetworkEvent()
        return LINK
    end
    if pin.Item.Submarine ~= sub then return BLOCKED end
    if not c.IsPower and signalGroupFull({pin, c}) then return LIMIT end
    local route, cost = branchPath(w, point)
    if not route then return BLOCKED end
    local pay = payment(user, roll, cost)
    if not pay then return SHORT end
    put(w, 3 - slotOf(w, pin), c)
    finish(w, pin, route, pay)
    notify(target)
    notify(pin.Item)
    w.CreateNetworkEvent()
    report(user, "connected", w.Item)
    settle(pin.Item, function() settle(target) end)
    return LINK
end

-- The free end of a wire at a point, if it has one there.
local function tipAt(w, point)
    local p = course(w, 1)
    for slot, at in ipairs({p[1], p[#p]}) do
        if not w.Connections[slot] and distance(at, point) < 2 then return {w = w, slot = slot} end
    end
    return nil
end

-- The free ends lying together at a point, as a removed joint leaves them, of wires that carry the same.
local function together(sub, point, power)
    local group = {}
    for item in Item.ItemList do
        local w = item.Submarine == sub and item.HasTag("electricalwire") and item.GetComponentString("Wire")
        if w and loose(w) and installed(w, sub) and not mismatched(kind(w), power) then
            group[#group + 1] = tipAt(w, point)
        end
    end
    return group
end

local function fars(group)
    local queue = {}
    for _, tip in ipairs(group) do queue[#queue + 1] = tip.w.Connections[3 - tip.slot] end
    return queue
end

-- A free roll runs on from a free end. The game runs a wire only from something it is plugged into, so for as long as
-- the run lasts a holder nobody sees joins the two (see settle).
local function lead(client, user, roll, w, tip, power)
    local sub, x = tip.w.Item.Submarine, tip.w
    local p = course(x, tip.slot)
    local point = p[1]
    busy[w], busy[x] = true, true
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs[HOLDER], point + sub.HiddenSubPosition, sub, nil, nil, function(holder)
        busy[w], busy[x] = nil, nil
        if not ready(client, user) or not held(user, roll) or pinOf(w) or not installed(x, sub) or x.Connections[tip.slot] then
            Entity.Spawner.AddItemToRemoveQueue(holder)
            if client.InGame then reply(client, BLOCKED) end
            return
        end
        local pin = contact(holder, power)
        unhook(x, point)
        put(x, tip.slot, pin)
        turn(x)
        put(w, 1, pin)
        w.SetNodes({point})
        notify(holder)
        x.CreateNetworkEvent()
        w.CreateNetworkEvent()
        reply(client, LINK)
    end)
end

-- A free roll makes a joint on the free ends at a point and runs on from it. Taken back at once, it leaves them as they
-- were. Several ends lying together are only joined.
local function makeJoint(client, user, roll, w, group, point, power, olds)
    local sub, first = group[1].w.Item.Submarine, group[1].w.Item
    if not power and signalGroupFull(fars(group)) then return LIMIT end
    busy[w] = true
    junction(sub, point, power, group, olds, false, function(pin)
        if #group > 1 or not ready(client, user) or not held(user, roll) or pinOf(w) then return false end
        put(w, 1, pin)
        w.SetNodes({point})
        return true
    end, function(joint, joined)
        busy[w] = nil
        if joined then
            w.CreateNetworkEvent()
            placed[joint] = {roll = w, count = #group}
            if client.InGame then reply(client, JOINT, joint.ID) end
        elseif joint and #group == 1 then
            takeOut(joint)
        elseif joint and client.InGame then
            reply(client, JOINT)
        end
    end)
    report(user, "made a joint on", first)
end

-- A roll at a free end: a free one starts there, one already run from somewhere finishes there, and with a joint asked
-- for it makes one, of all the ends lying there.
local function linkEnd(client, user, roll, w, x, point, joint, power)
    local sub, pin, tip = x.Item.Submarine, pinOf(w), tipAt(x, point)
    if not tip or busy[w] or not reachable(user, sub, point) then return BLOCKED end
    if busy[x] then return BUSY end
    local own = kind(x)
    if own ~= nil then power = own end
    local group = joint and together(sub, point, power) or {tip}
    if #group > 5 then return BLOCKED end
    for _, t in ipairs(group) do
        if busy[t.w] then return BUSY end
    end
    if not pin then
        if joint then return makeJoint(client, user, roll, w, group, point, power, {}) end
        return lead(client, user, roll, w, tip, power)
    end
    if pin.Item.Submarine ~= sub then return BLOCKED end
    -- A run that has not yet left one of the ends lying together starts over from a joint made of all of them, as a
    -- free roll would; one that has left would join itself.
    local holder = pin.Item
    if joint and holder.Prefab.Identifier.Value == HOLDER and distance(holder.Position - sub.HiddenSubPosition, point) < 2 then
        if #nodes(w) > 1 or #group > 4 then return BLOCKED end
        w.RemoveConnection(holder)
        w.SetNodes({})
        -- Sent before the holder goes: see undo.
        notify(holder)
        w.CreateNetworkEvent()
        local list, c = wiresOn(holder)
        for _, y in ipairs(list) do table.insert(group, 1, {w = y, slot = slotOf(y, c)}) end
        return makeJoint(client, user, roll, w, group, point, power, {holder})
    end
    local carried = kind(w)
    if carried ~= nil then
        if mismatched(own, carried) then return BLOCKED end
        power = carried
    end
    if #group > 4 then return BLOCKED end
    for _, t in ipairs(group) do
        local far = t.w.Connections[3 - t.slot]
        if t.w.IsConnectedTo(holder) or (far and reaches(pin, w, far.Item)) then return BLOCKED end
    end
    if not power and (joint or not sameColor(x.Item, w.Item)) then
        local queue = fars(group)
        queue[#queue + 1] = pin
        if signalGroupFull(queue) then return LIMIT end
    end
    local route, cost = branchPath(w, point)
    if not route then return BLOCKED end
    local pay = payment(user, roll, cost)
    if not pay then return SHORT end
    report(user, joint and "connected through a joint" or "connected", w.Item)
    if not joint then
        finish(w, pin, route, pay)
        notify(holder)
        w.CreateNetworkEvent()
        fuse({w = w, slot = 3 - slotOf(w, pin)}, tip, nil, power, function() settle(holder) end)
        return LINK
    end
    busy[w] = true
    junction(sub, point, power, group, {}, false, function(slot)
        -- The roll had the time of a spawn to change.
        pay = not user.IsDead and held(user, roll) and pinOf(w) == pin and loose(w) and payment(user, roll, cost)
        if not pay then return false end
        put(w, 3 - slotOf(w, pin), slot)
        finish(w, pin, route, pay)
        return true
    end, function(made, joined)
        busy[w] = nil
        if joined then
            notify(holder)
            w.CreateNetworkEvent()
            settle(holder)
        elseif made then
            takeOut(made)
        end
        if client.InGame then reply(client, joined and LINK or BLOCKED) end
    end)
end

-- A joint placed in the middle of a run ends the run there, and the roll in hand keeps going from the joint.
local function place(client, user, w, point, power)
    local pin = pinOf(w)
    if not pin or not loose(w) or busy[w] or not live(pin.Item) then return BLOCKED end
    local sub, own = pin.Item.Submarine, kind(w)
    if own ~= nil then power = own end
    if not reachable(user, sub, point) then return BLOCKED end
    if not power and signalGroupFull({pin}) then return LIMIT end
    local route, cost = branchPath(w, point)
    if not route then return BLOCKED end
    if budget(user, w.Item) < cost then return SHORT end
    busy[w] = true
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs[power and "vt_powerjoint" or "vt_signaljoint"], point + sub.HiddenSubPosition, sub, nil, nil, function(joint)
        Entity.Spawner.AddItemToSpawnQueue(w.Item.Prefab, point + sub.HiddenSubPosition, sub, nil, nil, function(piece)
            busy[w] = nil
            if not ready(client, user) or not held(user, w.Item) or pinOf(w) ~= pin or not loose(w)
                or not live(pin.Item) or budget(user, w.Item) < cost then
                Entity.Spawner.AddItemToRemoveQueue(joint)
                Entity.Spawner.AddItemToRemoveQueue(piece)
                if client.InGame then reply(client, BLOCKED) end
                return
            end
            local c, run = contact(joint, power), piece.GetComponentString("Wire")
            resemble(piece, w.Item)
            w.RemoveConnection(pin.Item)
            put(run, 1, pin)
            put(run, 2, c)
            run.SetNodes(route)
            hang(run)
            setStock(piece, cost)
            consume(user, w.Item, cost)
            put(w, 1, c)
            w.SetNodes({point})
            notify(pin.Item)
            notify(joint)
            run.CreateNetworkEvent()
            w.CreateNetworkEvent()
            report(user, "placed a joint on", piece)
            placed[joint] = {roll = w, piece = run, cost = cost}
            reply(client, JOINT, joint.ID)
            settle(pin.Item)
        end)
    end)
end

-- A placed joint gives its piece back to the roll, which goes on from where the piece began. A piece that has become
-- one wire with the wire it began on is cut off it again there, and a holder joins the two as before (see lead).
local function unplace(client, user, w, joint, pin, entry)
    local piece = entry.piece
    -- The joint holds only the piece and the roll, and the piece still runs whole from the joint.
    if #wiresOn(joint) ~= 2 or not live(piece.Item) or busy[piece] or not piece.IsConnectedTo(joint)
        or length(piece) < entry.cost - 2 then return end
    local slot = slotOf(piece, pin)
    local path, far = course(piece, slot), piece.Connections[3 - slot]
    local taken, rest = split(path, entry.cost)
    local route = {}
    for i = #taken, 2, -1 do route[#route + 1] = taken[i] end
    local merged, stored = length(piece) > entry.cost + 2, material(piece)
    if not merged and not far then return end
    placed[joint] = nil
    if not merged then piece.RemoveConnection(far.Item) end
    piece.RemoveConnection(joint)
    w.RemoveConnection(joint)
    busy[w], busy[piece] = true, true
    notify(joint)
    local function resume(start)
        busy[w], busy[piece] = nil, nil
        if not Game.RoundStarted or not live(w.Item) or not live(start.Item) then return end
        put(w, 1, start)
        w.SetNodes(route)
        local back = math.min(entry.cost, spool - stock(w.Item))
        setStock(w.Item, stock(w.Item) + back)
        give(user, w.Item.Prefab, entry.cost - back)
        notify(start.Item)
        w.CreateNetworkEvent()
    end
    if not merged then
        Entity.Spawner.AddItemToRemoveQueue(piece.Item)
        -- As in junction: attach only after the old item is gone.
        Entity.Spawner.AddItemToRemoveQueue(joint, function() resume(far) end)
    else
        local sub = joint.Submarine
        Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs[HOLDER], route[1] + sub.HiddenSubPosition, sub, nil, nil, function(holder)
            Entity.Spawner.AddItemToRemoveQueue(joint, function()
                local start = contact(holder, pin.IsPower)
                if live(piece.Item) then
                    put(piece, slot, start)
                    lay(piece, slot, rest)
                    setStock(piece.Item, stored - entry.cost)
                    piece.CreateNetworkEvent()
                end
                resume(start)
            end)
        end)
    end
    report(user, "took back a joint", joint)
    reply(client, UNJOINT)
end

-- As the game takes back the last node, the right button at the very start of a run takes back the joint the roll has
-- just placed, made or cut in. Sent before the joint goes, its wiring without the roll keeps the game from dropping the
-- roll from the hand as a wire left on nothing.
local function undo(client, user, w, joint)
    local pin = pinOf(w)
    local entry = placed[joint]
    if not pin or pin.Item ~= joint or not entry or entry.roll ~= w or busy[w] or #nodes(w) > 1 then return end
    if entry.piece then return unplace(client, user, w, joint, pin, entry) end
    local tapped, list = entry.tapped, wiresOn(joint)
    if #list ~= (tapped and 3 or entry.count + 1) then return end
    for _, x in ipairs(list) do
        if busy[x] or (x ~= w and (x.Item.ParentInventory or (tapped and x ~= tapped[1] and x ~= tapped[2]))) then return end
    end
    placed[joint] = nil
    w.RemoveConnection(joint)
    w.SetNodes({})
    notify(joint)
    w.CreateNetworkEvent()
    if tapped then
        -- The piece cut off last keeps going and takes over the wire's own end, whose panel has not changed since.
        fuse({w = tapped[2], slot = slotOf(tapped[2], pin)}, {w = tapped[1], slot = slotOf(tapped[1], pin)}, joint, pin.IsPower)
    else
        takeOut(joint)
    end
    report(user, "took back a joint", joint)
    reply(client, UNJOINT)
end

-- The client shows the piece the cutters take and sends its two edges; the server keeps it between the minimum and the
-- maximum cut.
local function span(a, b, total)
    local s, e = math.min(a, b), math.max(a, b)
    if s < 1 then s = 0 end
    if e > total - 1 then e = total end
    e = math.min(e, s + most)
    if e - s < gap - 1 then
        local middle = math.max(gap/2, math.min((s + e)/2, total - gap/2))
        s, e = math.max(0, middle - gap/2), math.min(total, middle + gap/2)
    end
    return s, e
end

-- A cut that takes one end of the wire along shortens it: the end is free where the wire now stops, and what it no
-- longer reaches settles.
local function shorten(user, w, slot, points, kept)
    local c = w.Connections[slot]
    local taken = material(w) - kept
    if c then w.RemoveConnection(c.Item) else unhook(w, course(w, slot)[1]) end
    w.SetNodes(points)
    setStock(w.Item, kept)
    hang(w)
    if c then
        notify(c.Item)
        settle(c.Item)
    end
    w.CreateNetworkEvent()
    give(user, w.Item.Prefab, taken)
    return taken
end

-- Cutters take the piece between two places on a wire into the roll, or a whole short wire. A cut inside the wire leaves
-- both sides with free ends. As in the game, a wire comes away whole only when it is plugged into nothing: one in a
-- device is unplugged in its panel first, one in a joint or sleeve cut off there.
local function cut(client, user, tool, w, here, there, whole)
    local sub, a, b = w.Item.Submarine, w.Connections[1], w.Connections[2]
    if busy[w] then return BUSY end
    local points = course(w, 1)
    local s, total = nearest(points, here)
    local e = nearest(points, there)
    if not s or not e then return BLOCKED end
    local L, prefab = length(w), w.Item.Prefab
    if whole then
        if total > remove or not reachable(user, sub, here) then return BLOCKED end
        s, e = 0, total
    else
        s, e = span(s, e, total)
    end
    local first, rest = split(points, s)
    local last = select(2, split(rest, e - s))
    local p, q = first[#first], last[1]
    if not whole and (not reachable(user, sub, p) or not reachable(user, sub, q)) then return BLOCKED end
    local before = s > 0 and math.floor(s + 0.5) or 0
    local behind = e < total and math.floor(total - e + 0.5) or 0
    if before == 0 and behind == 0 then
        if a or b then return BLOCKED end
        local taken = material(w)
        unhook(w, points[1])
        unhook(w, points[#points])
        report(user, "cut", w.Item)
        snip(user, tool)
        surplus[w.Item] = nil
        Entity.Spawner.AddItemToRemoveQueue(w.Item)
        give(user, prefab, taken)
        return CUT, taken
    end
    -- Whether something it was plugged into goes without it now.
    local apart = a and b or before == 0 and a or behind == 0 and b
    if before == 0 or behind == 0 then
        if apart then disconnected(user, w) end
        report(user, "cut", w.Item)
        snip(user, tool)
        if before == 0 then return CUT, shorten(user, w, 1, last, behind) end
        return CUT, shorten(user, w, 2, first, before)
    end
    -- Both sides keep their length; the cutters take the rest of what the wire held.
    local taken = material(w) - before - behind
    busy[w] = true
    Entity.Spawner.AddItemToSpawnQueue(prefab, p + sub.HiddenSubPosition, sub, nil, nil, function(piece)
        busy[w] = nil
        if not ready(client, user) or not held(user, tool) or not installed(w, sub) or w.Connections[1] ~= a or w.Connections[2] ~= b
            or length(w) ~= L or not reachable(user, sub, p) or not reachable(user, sub, q) then
            Entity.Spawner.AddItemToRemoveQueue(piece)
            if client.InGame then reply(client, BLOCKED) end
            return
        end
        local other = piece.GetComponentString("Wire")
        resemble(piece, w.Item)
        -- A wire hanging from a panel stays the piece on that side, so the new one takes the side that is plugged in.
        local moved, slot = b, 2
        if a and not b then moved, slot = a, 1 end
        if moved then
            w.RemoveConnection(moved.Item)
            put(other, slot, moved)
        else
            unhook(w, points[#points])
        end
        local left, right = w, other
        if slot == 1 then left, right = other, w end
        left.SetNodes(first)
        right.SetNodes(last)
        setStock(left.Item, before)
        setStock(right.Item, behind)
        hang(w)
        hang(other)
        give(user, prefab, taken)
        if moved then notify(moved.Item) end
        w.CreateNetworkEvent()
        other.CreateNetworkEvent()
        if apart then disconnected(user, w) end
        report(user, "cut", w.Item)
        snip(user, tool)
        reply(client, CUT, taken)
    end)
end

-- With cutters in the other hand, a roll cuts into a wire and a joint joins both pieces there, all in one spawn
-- callback. A free roll then runs on from the joint, and a roll already run from somewhere finishes on it.
local function tap(client, user, tool, cutters, w, pos, power)
    local roll = tool.GetComponentString("Wire")
    local sub, a, b = w.Item.Submarine, w.Connections[1], w.Connections[2]
    local pin = pinOf(roll)
    if not installed(w, sub) or not loose(roll) or not reachable(user, sub, pos) or (pin and (mismatched(kind(roll), kind(w))
        or pin.Item.Submarine ~= sub or w.IsConnectedTo(pin.Item) or (a and reaches(pin, roll, a.Item)) or (b and reaches(pin, roll, b.Item)))) then return BLOCKED end
    if busy[w] or busy[roll] then return BUSY end
    local own = kind(w)
    if own == nil then own = kind(roll) end
    if own ~= nil then power = own end
    local points = course(w, 1)
    local at, total = nearest(points, pos)
    if not at or total < 2 * gap then return BLOCKED end
    at = math.floor(math.max(gap, math.min(at, total - gap)) + 0.5)
    local first, last = split(points, at)
    local point = first[#first]
    if not reachable(user, sub, point) then return BLOCKED end
    local queue = fars({{w = w, slot = 1}, {w = w, slot = 2}})
    queue[#queue + 1] = pin
    if not power and signalGroupFull(queue) then return LIMIT end
    local route, cost
    if pin then
        route, cost = branchPath(roll, point)
        if not route then return BLOCKED end
        if budget(user, tool) < cost then return SHORT end
    end
    local L, stored = length(w), material(w)
    busy[w], busy[roll] = true, true
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs[power and "vt_powerjoint" or "vt_signaljoint"], point + sub.HiddenSubPosition, sub, nil, nil, function(joint)
        Entity.Spawner.AddItemToSpawnQueue(w.Item.Prefab, point + sub.HiddenSubPosition, sub, nil, nil, function(piece)
            busy[w], busy[roll] = nil, nil
            local pay = pin and payment(user, tool, cost)
            if not ready(client, user) or not held(user, tool) or not held(user, cutters) or pinOf(roll) ~= pin
                or not loose(roll) or not installed(w, sub) or w.Connections[1] ~= a or w.Connections[2] ~= b
                or length(w) ~= L or (pin and not pay) then
                Entity.Spawner.AddItemToRemoveQueue(joint)
                Entity.Spawner.AddItemToRemoveQueue(piece)
                if client.InGame then reply(client, BLOCKED) end
                return
            end
            local c, rest = contact(joint, power), piece.GetComponentString("Wire")
            resemble(piece, w.Item)
            if b then w.RemoveConnection(b.Item) else unhook(w, points[#points]) end
            put(rest, 1, c)
            if b then put(rest, 2, b) end
            put(w, 2, c)
            w.SetNodes(first)
            rest.SetNodes(last)
            setStock(w.Item, at)
            setStock(piece, stored - at)
            hang(w)
            hang(rest)
            if pin then
                put(roll, 3 - slotOf(roll, pin), c)
                finish(roll, pin, route, pay)
            else
                put(roll, 1, c)
                roll.SetNodes({point})
                placed[joint] = {roll = roll, tapped = {w, rest}}
            end
            -- The far end lets go of the wire before the joint takes it.
            if b then notify(b.Item) end
            notify(joint)
            if pin then notify(pin.Item) end
            w.CreateNetworkEvent()
            rest.CreateNetworkEvent()
            roll.CreateNetworkEvent()
            report(user, "cut a joint into", w.Item)
            snip(user, cutters)
            if pin then
                reply(client, LINK)
                settle(pin.Item)
            else
                reply(client, JOINT, joint.ID)
            end
        end)
    end)
end

local function findItem(id)
    local i = Entity.FindEntityByID(id)
    if i and LuaUserData.IsTargetType(i, "Barotrauma.Item") and live(i) then return i end
end

-- Cutters work for as long as the client shows their progress. The cut happens when that time is up, if it still
-- can: the cutters are still in hand and the target is still there. Meanwhile the target is taken.
local function later(client, user, tool, target, action)
    claims[target] = client
    Timer.Wait(function()
        claims[target] = nil
        if not client.InGame then return end
        if not ready(client, user) or not held(user, tool) or user.HasSelectedAnyItem then return reply(client, BLOCKED) end
        local result, amount = action()
        if result then reply(client, result, amount) end
    end, cutTime)
end

local function readPoint(msg)
    local x, y = msg.ReadSingle(), msg.ReadSingle()
    if math.abs(x) < 100000 and math.abs(y) < 100000 then return Vector2(x, y) end
end

Networking.Receive(net, function(msg, client)
    local user = client.Character
    if not ready(client, user) then return end
    local now = Timer.GetTime()
    if now < (lastRequest[client] or 0) then return end
    local toolId, id = msg.ReadUInt16(), msg.ReadUInt16()
    -- The limits are public, and a client opening a panel needs them without a tool in hand.
    if id == 0 then return reply(client, CONFIG, spool) end
    lastRequest[client] = now + 0.25
    local target = findItem(id)
    local tool = findItem(toolId)
    if not held(user, tool) or tool.IsStuckInHandSlot then return end
    local cutting = tool.Prefab.Identifier.Value == "vt_wirecutters"
    local roll = tool.GetComponentString("Wire")
    if not cutting and (not roll or not loose(roll) or roll.Locked or not tool.HasTag("electricalwire")) then return end
    if target == tool and not cutting and not user.HasSelectedAnyItem then
        local point = readPoint(msg)
        if not point then return end
        local result = place(client, user, roll, point, msg.ReadBoolean())
        if result then reply(client, result) end
        return
    end
    if not target or not target.Submarine or user.HasSelectedAnyItem or tool.Condition <= 0
        or (user.Submarine and target.Submarine ~= user.Submarine) then return reply(client, BLOCKED) end
    if claims[target] and claims[target] ~= client then return reply(client, BUSY) end
    local result
    if joints[target.Prefab.Identifier.Value] or splices[target.Prefab.Identifier.Value] then
        local action = msg.ReadByte()
        if cutting then
            lastRequest[client] = now + cutTime / 1000
            return later(client, user, tool, target, function()
                if not live(target) then return BLOCKED end
                return removeJoint(user, tool, target)
            end)
        elseif action == 3 then
            undo(client, user, roll, target)
        else
            result = link(user, tool, roll, target)
        end
    else
        local w = target.GetComponentString("Wire")
        if not installed(w, target.Submarine) or not target.HasTag("electricalwire") or not target.IsInteractable(user) then return reply(client, BLOCKED) end
        local here = readPoint(msg)
        if not here then return end
        if cutting then
            local there = readPoint(msg)
            if not there then return end
            local whole = msg.ReadBoolean()
            lastRequest[client] = now + cutTime / 1000
            return later(client, user, tool, target, function()
                if not live(target) or not installed(w, target.Submarine) then return BLOCKED end
                return cut(client, user, tool, w, here, there, whole)
            end)
        end
        -- The wire's kind settles what a joint made there is; the choice counts only for a wire plugged into nothing.
        local action, power = msg.ReadByte(), msg.ReadBoolean()
        if action == 2 then
            -- A roll cuts into a wire only with cutters in the other hand.
            local cutters
            for item in user.HeldItems do
                if item.Prefab.Identifier.Value == "vt_wirecutters" and held(user, item) and item.Condition > 0 then cutters = item end
            end
            if not cutters then return reply(client, BLOCKED) end
            lastRequest[client] = now + cutTime / 1000
            return later(client, user, cutters, target, function()
                if not live(target) then return BLOCKED end
                return tap(client, user, tool, cutters, w, here, power)
            end)
        end
        result = linkEnd(client, user, tool, roll, w, here, action == 1, power)
    end
    if result then reply(client, result) end
end)

-- The game drops the wire from the hand while attaching the second end.
-- Remember the candidate only for the duration of this one panel edit.
local edits = {}
local panelType = "Barotrauma.Items.Components.ConnectionPanel"
Hook.Patch("Traitormod.WireStart", panelType, "ServerEventRead", function(panel, args)
    local client = args["c"]
    local user = client.Character
    if not ready(client, user) then return end
    for item in user.HeldItems do
        local w = item.GetComponentString("Wire")
        if w and item.HasTag("electricalwire") and loose(w) and pinOf(w) and not w.IsConnectedTo(panel.Item) then
            edits[panel] = w
            break
        end
    end
end, Hook.HookMethodType.Before)

Hook.Patch("Traitormod.WireFinish", panelType, "ServerEventRead", function(panel, args)
    local w = edits[panel]
    if not w then return end
    edits[panel] = nil
    if loose(w) or not w.IsConnectedTo(panel.Item) then return end
    local client = args["c"]
    local user = client.Character
    local a, b = w.Connections[1].Item, w.Connections[2].Item
    local pay = payment(user, w.Item, length(w))
    if pay then
        release(w)
        pay()
    else
        w.ClearConnections()
        w.UpdateSections()
        w.CreateNetworkEvent()
        user.Inventory.TryPutItem(w.Item, user, {InvSlotType.Any}, true)
        reply(client, SHORT)
    end
    settle(a, function() settle(b) end)
end, Hook.HookMethodType.After)

-- A wire unplugged at one end in a panel hangs from the other.
local plugged = {}
Hook.Patch("Traitormod.WirePlugged", panelType, "ServerEventRead", function(panel)
    local list = {}
    for w in panel.GetAllWires() do list[#list + 1] = w end
    plugged[panel] = list
end, Hook.HookMethodType.Before)

Hook.Patch("Traitormod.WireUnplugged", panelType, "ServerEventRead", function(panel)
    for _, w in ipairs(plugged[panel] or {}) do
        if live(w.Item) and not w.Item.ParentInventory and not w.Connections[1] and w.Connections[2] then
            turn(w)
            w.CreateNetworkEvent()
        end
    end
    plugged[panel] = nil
end, Hook.HookMethodType.After)

-- As cutters do not take a long wire whole, a player carries none longer than one roll out of a panel. Only inside this
-- read, so the answer takes no other access to the wire away.
local receiving, refused, taken
Hook.Patch("Traitormod.WirePullRead", "Barotrauma.Inventory", "ServerEventRead", function(_, args)
    receiving, refused, taken = args["sender"], nil, nil
end, Hook.HookMethodType.Before)

Hook.Patch("Traitormod.WirePull", "Barotrauma.Item", "CanClientAccess", function(item, ptable)
    if not ptable.ReturnValue or not receiving or ptable["c"] ~= receiving or item.ParentInventory or not item.HasTag("electricalwire") then return end
    local w = item.GetComponentString("Wire")
    if #nodes(w) > 1 and length(w) > spool then
        refused = w
        ptable.ReturnValue = false
    end
end, Hook.HookMethodType.After)

Hook.Patch("Traitormod.WirePulled", "Barotrauma.Inventory", "ServerEventRead", function()
    local client, back, item = receiving, refused, taken
    receiving, refused, taken = nil, nil, nil
    if not Game.RoundStarted then return end
    local user = client.Character
    if item and live(item) and item.ParentInventory then
        local gained = stock(item)
        if user and item.ParentInventory == user.Inventory then restock(user, item.Prefab, 0) end
        report(user, "took down", item)
        reply(client, CUT, gained)
    elseif back and live(back.Item) then
        -- The client already shows the wire in its inventory. These go out after the inventory event that takes it out
        -- there, and put the wire back where it is.
        hang(back)
        for i = 1, 2 do
            local c = back.Connections[i]
            if c then notify(c.Item) end
        end
        local device = user and user.SelectedItem
        if device and device.GetComponentString("ConnectionPanel") then notify(device) end
        back.CreateNetworkEvent()
    end
end, Hook.HookMethodType.After)

-- The game lets a wire fall off the wall once it is plugged into nothing any more, on the server and on every client
-- (client/wiring.lua). Here it stays, its ends free. A wire on its way into an inventory is dropped without a
-- transform. A roll being run, which is active, has no inventory either while the game swaps it with another item.
local lifted = {}
Hook.Patch("Traitormod.WireStay", "Barotrauma.Item", "Drop", function(item, args)
    if not Game.RoundStarted or item.ParentInventory or not item.HasTag("electricalwire") then return end
    local w = item.GetComponentString("Wire")
    if w.Hidden or w.IsActive or (item.body and item.body.Enabled) or #nodes(w) < 2 then return end
    if not args["setTransform"] then
        lifted[w] = material(w)
        return
    end
    hang(w)
    w.CreateNetworkEvent()
    -- Thrown out of a panel, it hangs there no longer.
    local user = args["dropper"]
    local device = user and user.SelectedItem
    local panel = device and device.GetComponentString("ConnectionPanel")
    if panel and panel.DisconnectedWires.Contains(w) then
        panel.DisconnectedWires.Remove(w)
        notify(device)
    end
    args.PreventExecution = true
end, Hook.HookMethodType.Before)

Hook.Patch("Traitormod.WireLifted", "Barotrauma.Item", "Drop", function(item)
    if next(lifted) then lifted[item.GetComponentString("Wire")] = nil end
end, Hook.HookMethodType.After)

-- A device taken off the wall drops its wires, those still plugged in elsewhere too, and one that is removed drops those
-- that are not. They all stay on the wall, and so does what a player has run from the device by then.
local anchor
local function letGo(item, panel)
    if not Game.RoundStarted or not panel then return end
    local kept, runs = {}, {}
    for w in panel.GetAllWires() do
        if w.Item.HasTag("electricalwire") and not w.Hidden then
            local inventory = w.Item.ParentInventory
            if not inventory then
                if #nodes(w) > 1 then kept[#kept + 1] = w end
            -- The wires inside a circuit box are in the inventory of the box.
            elseif LuaUserData.IsTargetType(inventory.Owner, "Barotrauma.Character") then
                runs[#runs + 1] = w
            end
        end
    end
    if #kept + #runs == 0 then return end
    for _, w in ipairs(runs) do
        if busy[w] or not anchor(w, w.Item.ParentInventory.Owner, true) then
            w.SetNodes({})
            w.CreateNetworkEvent()
        end
        w.RemoveConnection(item)
    end
    for _, w in ipairs(kept) do w.RemoveConnection(item) end
    if not item.Removed then notify(item) end
    for _, w in ipairs(kept) do
        -- A wire being changed here is laid anew once the item is gone (see fuse).
        if not busy[w] then
            hang(w)
            w.CreateNetworkEvent()
        end
    end
end
Hook.Patch("Traitormod.WireDetach", "Barotrauma.Items.Components.Pickable", "DropConnectedWires", function(pickable)
    letGo(pickable.Item, pickable.Item.GetComponentString("ConnectionPanel"))
end, Hook.HookMethodType.Before)
Hook.Patch("Traitormod.WireRemoved", panelType, "RemoveComponentSpecific", function(panel) letGo(panel.Item, panel) end, Hook.HookMethodType.Before)

-- Whatever takes a wire off a sleeve or a holder leaves that to settle, a wire pulled down or a roll put away included.
-- A wire taken off the wall becomes a roll of the length it had there, and what is over one roll comes as more rolls.
local leaving = {}
Hook.Patch("Traitormod.WireLeave", "Barotrauma.Items.Components.Wire", "ClearConnections", function(w, args)
    if not Game.RoundStarted or not (args["user"] or w.Item.ParentInventory) then return end
    local items = {}
    for i = 1, 2 do
        local c = w.Connections[i]
        if c then items[#items + 1] = c.Item end
    end
    leaving[w] = items
end, Hook.HookMethodType.Before)

Hook.Patch("Traitormod.WireRelease", "Barotrauma.Items.Components.Wire", "ClearConnections", function(w, args)
    local items, own = leaving[w], lifted[w]
    leaving[w] = nil
    if not Game.RoundStarted or not live(w.Item) then return end
    w.Item.DontCleanUp = false
    if own then
        setStock(w.Item, own)
        taken = receiving and w.Item
    end
    local extra, user = surplus[w.Item], args["user"]
    surplus[w.Item] = nil
    for _, item in ipairs(items or {}) do settle(item) end
    if extra and user and not user.Removed and user.Inventory then give(user, w.Item.Prefab, extra) end
end, Hook.HookMethodType.After)

-- Putting the roll away mid-run leaves the wire on the wall, its end free at the last placed node, instead of reeling it
-- back in. A run too short for that comes off with the roll, as in the game. gone: the device it starts from is going, and
-- the wire keeps both its ends free.
function anchor(w, user, gone)
    local pin = pinOf(w)
    if not Game.RoundStarted or not pin or not loose(w) or lifted[w] or not user
        or user.Removed or not user.Inventory or not w.Item.HasTag("electricalwire") or w.Locked then return false end
    local count = #nodes(w)
    if not pin.Item.Submarine or count < 2 or count >= 255 then return false end
    local route = course(w, slotOf(w, pin))
    -- The run stops where the wire the player carries runs out.
    local limit, used, kept = budget(user, w.Item), 0, {route[1]}
    for i = 2, #route do
        local d = distance(route[i-1], route[i])
        if used + d > limit then
            if d > 0 and limit - used >= 1 then
                kept[#kept + 1] = route[i-1] + (route[i] - route[i-1]) * ((limit - used) / d)
                used = limit
            end
            break
        end
        kept[#kept + 1] = route[i]
        used = used + d
    end
    if used < 16 then return false end
    busy[w] = true
    -- A roll dropped on the floor would lie at the player's feet, for everyone, until it hangs on the wall.
    w.Item.PositionUpdateInterval = math.huge
    if w.Item.body then w.Item.body.Enabled = false end
    -- The game is still moving the roll to where the player puts it.
    Timer.NextFrame(function()
        if not Game.RoundStarted or not live(w.Item) then busy[w] = nil return end
        local pay = not user.Removed and pinOf(w) == (not gone and pin or nil) and loose(w) and payment(user, w.Item, math.max(1, math.floor(used + 0.5)))
        if not pay then
            busy[w] = nil
            w.ClearConnections(user)
            w.CreateNetworkEvent()
            if not w.Item.ParentInventory then w.Item.Drop(user) end
            return
        end
        finish(w, pin, kept, pay)
        busy[w] = nil
        if not gone then notify(pin.Item) end
        w.CreateNetworkEvent()
        -- The owner's client puts off what the server says of an inventory it has just changed itself.
        for client in Client.ClientList do
            if client.Character == user then reply(client, HUNG, w.Item.ID) end
        end
        report(user, "left a free end on", w.Item)
        settle(pin.Item)
    end)
    return true
end

-- The argument table throws on a parameter name the method does not have.
for method, user in pairs({Unequip = "character", Drop = "dropper"}) do
    Hook.Patch("Traitormod.WireAnchor" .. method, "Barotrauma.Items.Components.Wire", method, function(w, args)
        if busy[w] or anchor(w, args[user]) then args.PreventExecution = true end
    end, Hook.HookMethodType.Before)
end

-- Rolls thrown away as a stack lie on the floor as one item, which shows and lets pick up only its first; the roll that
-- stays on the wall is none of them.
Hook.Patch("Traitormod.WireStack", "Barotrauma.Item", "CreateDroppedStack", function(_, args)
    local rest, hanging = {}, false
    for item in args["items"] do
        local w = item.GetComponentString("Wire")
        if w and busy[w] then hanging = true else rest[#rest + 1] = item end
    end
    if not hanging then return end
    args.PreventExecution = true
    if #rest > 1 then rest[1].CreateDroppedStack(rest, args["allowClientExecute"]) end
end, Hook.HookMethodType.Before)

-- The game works out the length of a loaded wire and what to draw of it only once it is plugged in somewhere (Wire.Load,
-- Connection.InitializeFromLoaded). One with both its ends free would be there unseen, without a length.
Hook.Patch("Traitormod.WireLoaded", "Barotrauma.Items.Components.Wire", "Load", function(w) w.UpdateSections() end, Hook.HookMethodType.After)

-- A boat is loaded with the body of a wire plugged into nothing on, with the ends of a wire either way round, and may
-- have been saved in the middle of a run.
Hook.Add("roundStart", "Traitormod.Wiring", function()
    local holders = {}
    for item in Item.ItemList do
        local w = item.HasTag("electricalwire") and not item.ParentInventory and item.GetComponentString("Wire")
        if w and not w.Hidden and loose(w) and #nodes(w) > 1 then
            local turned = not w.Connections[1] and pinOf(w)
            hang(w)
            if turned then w.CreateNetworkEvent() end
        end
        if item.Prefab.Identifier.Value == HOLDER then holders[#holders + 1] = item end
    end
    for _, holder in ipairs(holders) do settle(holder) end
end)
Hook.Add("roundEnd", "Traitormod.Wiring", function()
    surplus = {}
    busy, claims, lastRequest, edits, placed, leaving, lifted = {}, {}, {}, {}, {}, {}, {}
end)
Hook.Add("client.disconnected", "Traitormod.Wiring", function(client)
    lastRequest[client] = nil
end)
