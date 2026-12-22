if CLIENT then return end

local config = Traitormod.Config.Wiring
local spool = math.floor(config.SpoolMeters * 100 + 0.5)
local gap = math.floor(config.CutMeters * 100 + 0.5)
local most = math.floor(config.CutMaxMeters * 100 + 0.5)
local remove = math.floor(config.RemoveMeters * 100 + 0.5)
local cutTime = math.floor(config.CutSeconds * 1000 + 0.5)
local net = "VoidTraitor_Wiring"
local componentEvent = LuaUserData.CreateStatic("Barotrauma.Item+ComponentStateEventData", true)
local effectEvent = LuaUserData.CreateStatic("Barotrauma.Item+ApplyStatusEffectEventData", true)
local busy, claims, lastRequest, placed = {}, {}, {}, {}
local surplus = {}
local ends = {vt_wireend = true, vt_powerjoint = true, vt_signaljoint = true, vt_powersplice = true, vt_signalsplice = true}
local splices = {vt_powersplice = true, vt_signalsplice = true}
local joints = {vt_powerjoint = true, vt_signaljoint = true}
local CONFIG, CUT, LINK, SHORT, BLOCKED, LIMIT, JOINT, UNJOINT, BUSY = 0, 1, 2, 3, 4, 5, 6, 7, 8
-- ServerLog.MessageType.Wiring
local LOG_WIRING = 5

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

-- A roll spawned in a free pocket is never seen falling out of the player. Spawned straight into an inventory without
-- one, it would go to a hand and push the held tool back into its pocket, so then it is laid at the player's feet.
local function spawnRoll(user, prefab, length)
    local condition, inventory = prefab.Health * length / spool, user.Inventory
    -- InvSlotType.Any is a plain number in Lua and would pick IsSlotEmpty(int), so each pocket is checked by its index.
    for i = 0, inventory.Capacity - 1 do
        if inventory.SlotTypes[i + 1] == InvSlotType.Any and inventory.IsSlotEmpty(i) then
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
        total = total - rest
    end
    table.sort(parts, function(a, b) return stock(a) > stock(b) end)
    for _, item in ipairs(parts) do
        local part = math.min(total, spool)
        if part > 0 then setStock(item, part) else Entity.Spawner.AddItemToRemoveQueue(item) end
        total = total - math.max(part, 0)
    end
    while total > 0 do
        local part = math.min(total, spool)
        spawnRoll(user, prefab, part)
        total = total - part
    end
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

-- A run that the roll in hand keeps going from is paid from the other rolls first, partial ones before full ones, and
-- from that roll only once they run out.
local function consume(user, roll, cost)
    local taken = math.min(cost, budget(user, roll) - amount(roll))
    restock(user, roll.Prefab, -taken, roll)
    setStock(roll, amount(roll) - (cost - taken))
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

-- How much wire an installed wire holds. One that runs to our ends, sleeves and joints holds what was paid for it, which
-- every change keeps whole, so rounding each new length never loses a centimetre; one the map put between devices holds
-- its length.
local function material(w)
    local a, b = w.Connections[1], w.Connections[2]
    if (a and ends[a.Item.Prefab.Identifier.Value]) or (b and ends[b.Item.Prefab.Identifier.Value]) then
        return stock(w.Item) + (surplus[w.Item] or 0)
    end
    return length(w)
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

local function installed(w, sub, allowHanging)
    if not w or not live(w.Item) or w.Item.Submarine ~= sub or w.Item.ParentInventory or w.Item.IsHidden
        or w.Hidden or w.HiddenInGame or w.Locked or not w.DropOnConnect then return false end
    local a, b = w.Connections[1], w.Connections[2]
    if not a or not b then
        local pin = a or b
        return allowHanging and w.Item.body and not w.Item.body.Enabled
            and (not pin or (live(pin.Item) and pin.Item.Submarine == sub and not pin.Item.IsHidden))
    end
    return live(a.Item) and live(b.Item) and a.Item.Submarine == sub and b.Item.Submarine == sub
        and a.Item ~= b.Item and not a.Item.IsHidden and not b.Item.IsHidden
end

-- ConnectWire, as the game's own panel uses it, also joins the power grids at both ends.
local function attach(w, pin)
    w.TryConnect(pin, false, false)
    pin.ConnectWire(w)
end

-- A roll that reaches its second end leaves the inventory. The game takes it out only through its picker, which a roll
-- that came into the inventory any other way than being picked up does not have, and left there, the next change of
-- hands clears the wire off both ends.
local function release(w)
    -- A roll dropped on the floor stays queued for position updates, and sending one enables the body again.
    w.Item.PositionUpdateInterval = math.huge
    local inventory = w.Item.ParentInventory
    if inventory then
        inventory.RemoveItem(w.Item)
        inventory.CreateNetworkEvent()
    end
end

-- Wires are the same colour when they are the same wire and none was recoloured in the editor.
local function sameColor(a, b)
    local c, d = a.SpriteColor, b.SpriteColor
    return a.Prefab == b.Prefab and c.R == d.R and c.G == d.G and c.B == d.B and c.A == d.A
end

-- A piece split off a wire keeps the colour the wire was given in the editor.
local function paint(piece, from)
    if sameColor(piece, from) then return end
    piece.SpriteColor = from.SpriteColor
    Networking.CreateEntityEvent(piece, Item.ChangePropertyEventData(piece.SerializableProperties[Identifier("SpriteColor")], piece))
end

local function contact(item, power)
    for c in item.GetComponentString("ConnectionPanel").Connections do
        if c.IsPower == power then return c end
    end
end

-- A split must not change the direction of the polyline, even if the client numbered the ends differently.
local function oriented(w, start)
    local p = nodes(w)
    if #p < 2 then return nil end
    local offset = start.Item.Submarine.HiddenSubPosition
    local a = start.Item.Position - offset
    local other = w.OtherConnection(start)
    local b = other and other.Item.Position - offset
    local flip = distance(p[1], a) > distance(p[#p], a)
    if b then flip = distance(p[1], a) + distance(p[#p], b) > distance(p[1], b) + distance(p[#p], a) end
    if flip then
        for i = 1, math.floor(#p / 2) do p[i], p[#p+1-i] = p[#p+1-i], p[i] end
    end
    return p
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

local function ending(item)
    if not live(item) then return end
    for c in item.GetComponentString("ConnectionPanel").Connections do
        for w in c.Wires do return w, c end
    end
end

local function wiresOn(c)
    local list = {}
    for w in c.Wires do list[#list + 1] = w end
    return list
end

-- An open end offers only the side its own wire uses; a joint offers its single connection.
local function socket(item, pin)
    local open = item.Prefab.Identifier.Value == "vt_wireend"
    for c in item.GetComponentString("ConnectionPanel").Connections do
        if (not pin or c.IsPower == pin.IsPower) and (not open or #wiresOn(c) > 0) then return c end
    end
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

-- Wire a takes over the run of b and is attached to b's far end; the item where they met goes. The client can attach a
-- wire only once it no longer sees it on the old item, and the server skips a panel event while an identical one is
-- still unsent (that one is written later with the newest state but keeps its earlier place), so attach after the old
-- item is gone and give the far end of the older wire, whose panel has not changed recently, the role of b.
-- Every compound change keeps to this: it happens in one spawn callback, old items go before the first panel event of a
-- new joint, and that panel event is sent once, after the removals.
local function merge(a, b, c, after)
    local from, to = a.OtherConnection(c), b.OtherConnection(c)
    if from.Item == to.Item then return false end
    local first, last = oriented(a, from), oriented(b, c)
    if not first or not last then return false end
    first[#first] = nil
    for _, p in ipairs(last) do first[#first+1] = p end
    if #first > 255 then return false end
    local total = material(a) + material(b)
    b.RemoveConnection(to.Item)
    b.RemoveConnection(c.Item)
    a.RemoveConnection(c.Item)
    surplus[b.Item] = nil
    busy[a] = true
    Entity.Spawner.AddItemToRemoveQueue(b.Item)
    Entity.Spawner.AddItemToRemoveQueue(c.Item, function()
        busy[a] = nil
        if not Game.RoundStarted or not live(a.Item) or not live(to.Item) then return end
        attach(a, to)
        a.SetNodes(first)
        setStock(a.Item, total)
        notify(to.Item)
        if live(from.Item) then notify(from.Item) end
        a.CreateNetworkEvent()
        if after then after() end
    end)
    return true
end

-- Open ends or a sleeve give way to a sleeve or joint that takes over their wires, and join(connection) may attach one
-- more wire to it. The new item's wiring is sent once all the old items are gone (see merge); after(joint, joined)
-- follows, or after() if an old item went first.
local function junction(items, c, list, sleeve, join, after)
    for _, w in ipairs(list) do busy[w] = true end
    local kind = sleeve and (c.IsPower and "vt_powersplice" or "vt_signalsplice") or (c.IsPower and "vt_powerjoint" or "vt_signaljoint")
    local first = items[1]
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs[kind], first.Position, first.Submarine, nil, nil, function(joint)
        local intact = Game.RoundStarted
        for _, item in ipairs(items) do intact = intact and live(item) end
        if not intact then
            for _, w in ipairs(list) do busy[w] = nil end
            Entity.Spawner.AddItemToRemoveQueue(joint)
            if after then after() end
            return
        end
        local pin, fars = contact(joint, c.IsPower), {}
        for _, w in ipairs(list) do
            for _, item in ipairs(items) do
                if live(w.Item) and w.IsConnectedTo(item) then
                    local a, b = w.Connections[1], w.Connections[2]
                    fars[#fars + 1] = (a and a.Item == item) and b or a
                    w.RemoveConnection(item)
                    attach(w, pin)
                end
            end
        end
        local left = #items
        local function gone()
            left = left - 1
            if left > 0 then return end
            for _, w in ipairs(list) do busy[w] = nil end
            if not Game.RoundStarted then return end
            local joined = join and live(joint) and join(pin)
            notify(joint)
            for _, far in ipairs(fars) do
                if live(far.Item) then notify(far.Item) end
            end
            for _, w in ipairs(list) do
                if live(w.Item) then w.CreateNetworkEvent() end
            end
            if after then after(joint, joined) end
        end
        for _, item in ipairs(items) do Entity.Spawner.AddItemToRemoveQueue(item, gone) end
    end)
end

-- Open ends that lie together, as a removed joint leaves them, go into one joint made there.
local function together(target, power)
    local group, sub, pos = {target}, target.Submarine, target.Position
    for item in Item.ItemList do
        if item ~= target and item.Prefab.Identifier.Value == "vt_wireend" and item.Submarine == sub and live(item)
            and math.abs(item.Position.X - pos.X) < 2 and math.abs(item.Position.Y - pos.Y) < 2 then
            local c = socket(item)
            if c and c.IsPower == power then group[#group + 1] = item end
        end
    end
    return group
end

-- Two wires that meet at an open end become one wire, or meet in a sleeve if their colours differ, and a third wire on a
-- sleeve makes it a joint. Nothing else changes by itself.
local function settle(item, after)
    after = after or function() end
    local id = live(item) and item.Prefab.Identifier.Value
    if id ~= "vt_wireend" and not splices[id] then return after() end
    local c = socket(item)
    local list = c and wiresOn(c) or {}
    for _, w in ipairs(list) do
        if not live(w.Item) or loose(w) or busy[w] then return after() end
    end
    if splices[id] then
        if #list < 3 then return after() end
        return junction({item}, c, list, false, nil, after)
    end
    if #list ~= 2 then return after() end
    if not sameColor(list[1].Item, list[2].Item)
        and (c.IsPower or not signalGroupFull({list[1].OtherConnection(c), list[2].OtherConnection(c)})) then
        return junction({item}, c, list, true, nil, after)
    end
    -- The wire attached last keeps going; its far end was just described to the client.
    if not merge(list[2], list[1], c, after) then return after() end
end

-- A sleeve left with a single wire, or a joint taken back, gives way to the open end it was made on.
local function unjoint(joint)
    local w, c = ending(joint)
    if not w or busy[w] then return end
    busy[w] = true
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], joint.Position, joint.Submarine, nil, nil, function(edge)
        if not Game.RoundStarted or not live(joint) or not live(w.Item) or #wiresOn(c) ~= 1 or not w.IsConnectedTo(joint) then
            busy[w] = nil
            return Entity.Spawner.AddItemToRemoveQueue(edge)
        end
        w.RemoveConnection(joint)
        -- As in merge: attach only after the old item is gone.
        Entity.Spawner.AddItemToRemoveQueue(joint, function()
            busy[w] = nil
            if not Game.RoundStarted or not live(w.Item) or not live(edge) then return end
            attach(w, contact(edge, c.IsPower))
            notify(edge)
            w.CreateNetworkEvent()
        end)
    end)
end

-- Each wire of a joint or sleeve keeps an open end of its own where the joint was, and the joint goes.
local function scatter(joint, c, list)
    for _, x in ipairs(list) do busy[x] = true end
    local edges = {}
    local function spawned(edge)
        edges[#edges + 1] = edge
        if #edges < #list then return end
        local intact = Game.RoundStarted and live(joint) and #wiresOn(c) == #list
        for _, x in ipairs(list) do intact = intact and live(x.Item) and x.IsConnectedTo(joint) end
        if not intact then
            for _, x in ipairs(list) do busy[x] = nil end
            for _, e in ipairs(edges) do Entity.Spawner.AddItemToRemoveQueue(e) end
            return
        end
        for _, x in ipairs(list) do x.RemoveConnection(joint) end
        -- As in merge: attach only after the old item is gone.
        Entity.Spawner.AddItemToRemoveQueue(joint, function()
            for _, x in ipairs(list) do busy[x] = nil end
            if not Game.RoundStarted then return end
            for i, x in ipairs(list) do
                if live(x.Item) and live(edges[i]) then
                    attach(x, contact(edges[i], c.IsPower))
                    notify(edges[i])
                    x.CreateNetworkEvent()
                end
            end
        end)
    end
    for _ = 1, #list do
        Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], joint.Position, joint.Submarine, nil, nil, spawned)
    end
end

-- Cutters take a joint or sleeve out: each of its wires keeps an open end where it was.
local function removeJoint(user, tool, joint)
    local sub = joint.Submarine
    if joint.Prefab.Identifier.Value == "vt_wireend"
        or not reachable(user, sub, joint.Position - sub.HiddenSubPosition) then return BLOCKED end
    local _, c = ending(joint)
    local list = c and wiresOn(c) or {}
    for _, x in ipairs(list) do
        if busy[x] then return BUSY end
    end
    if c then scatter(joint, c, list) else Entity.Spawner.AddItemToRemoveQueue(joint) end
    report(user, "removed a joint", joint)
    snip(user, tool)
    return UNJOINT, splices[joint.Prefab.Identifier.Value] and 1 or 0
end

-- Whatever takes a wire off an open end, sleeve or joint ends here: a joint stays as it is, an open end or sleeve left
-- without wires goes, a sleeve left with one wire becomes an open end, and the rest settle.
local function dropEnds(items)
    for _, item in ipairs(items) do
        local id = live(item) and item.Prefab.Identifier.Value
        local w, c = ending(item)
        if id and ends[id] and not joints[id] and not w then
            Entity.Spawner.AddItemToRemoveQueue(item)
        elseif splices[id] and #wiresOn(c) == 1 then
            unjoint(item)
        elseif id then
            notify(item)
            settle(item)
        end
    end
end

local function branchPath(w, point)
    local c = w.Connections[1] or w.Connections[2]
    if not c then return {point}, 0 end
    local route = nodes(w)
    if #route == 0 or #route >= 255 then return end
    local start = c.Item.Position - c.Item.Submarine.HiddenSubPosition
    if distance(route[1], start) > distance(route[#route], start) then
        for i = 1, math.floor(#route / 2) do route[i], route[#route+1-i] = route[#route+1-i], route[i] end
    end
    -- ServerEventRead changes the nodes without refreshing Wire.Length. A run keeps both its end nodes even where they
    -- meet, or it could not be merged later.
    if #route < 2 or distance(route[#route], point) > 0.01 then route[#route+1] = point end
    local total = 0
    for i = 2, #route do total = total + distance(route[i-1], route[i]) end
    return route, math.max(1, math.floor(total + 0.5))
end

-- Whether a run from pin already reaches item. A run from an open end of its own colour becomes one wire with that end's
-- wire, so it also starts where that wire comes from: a second wire between two points that one wire already joins adds
-- nothing, and merging into one would attach the wire to an item whose panel event of this action is still unsent.
local function reaches(pin, roll, item)
    if pin.Item == item then return true end
    if pin.Item.Prefab.Identifier.Value ~= "vt_wireend" then return false end
    for _, x in ipairs(wiresOn(pin)) do
        local far = x ~= roll and not loose(x) and sameColor(x.Item, roll.Item) and x.OtherConnection(pin)
        if far and far.Item == item then return true end
    end
    return false
end

-- A free roll starts a new wire from an end, sleeve or joint; a roll already run from somewhere finishes on it, through
-- a joint there if asked.
local function link(client, user, roll, w, target, viaJoint)
    local sub = target.Submarine
    local pin = w.Connections[1] or w.Connections[2]
    local c = socket(target, pin)
    if not c or busy[w] or #wiresOn(c) >= c.MaxWires or (pin and pin.Item == target)
        or not reachable(user, sub, target.Position - sub.HiddenSubPosition) then return BLOCKED end
    local open = target.Prefab.Identifier.Value == "vt_wireend"
    local group = viaJoint and open and together(target, c.IsPower) or {target}
    local list, fars = {}, {}
    for _, item in ipairs(group) do
        local s = item == target and c or socket(item)
        for _, x in ipairs(wiresOn(s)) do
            local far = x.OtherConnection(s)
            if pin and far and reaches(pin, w, far.Item) then return BLOCKED end
            if busy[x] then return BUSY end
            list[#list + 1] = x
            fars[#fars + 1] = far
        end
    end
    if not pin then
        attach(w, c)
        w.SetNodes({target.Position - sub.HiddenSubPosition})
        notify(target)
        w.CreateNetworkEvent()
        return LINK
    end
    if pin.Item.Submarine ~= sub or (viaJoint and not open) then return BLOCKED end
    -- A joint grows its signal group, and so does an open end that becomes a sleeve or a joint.
    local present = open and ending(target)
    if not c.IsPower and (viaJoint or not open or (present and not sameColor(present.Item, w.Item))) then
        local queue = {pin, c}
        for _, far in ipairs(fars) do queue[#queue + 1] = far end
        if signalGroupFull(queue) then return LIMIT end
    end
    local route, cost = branchPath(w, target.Position - sub.HiddenSubPosition)
    if not route then return BLOCKED end
    local pay = payment(user, roll, cost)
    if not pay then return SHORT end
    local start = pin.Item
    if viaJoint then
        busy[w] = true
        junction(group, c, list, false, function(slot)
            -- The roll had the time of a spawn to change, and a joint has room for five wires.
            pay = not user.IsDead and held(user, roll) and (w.Connections[1] or w.Connections[2]) == pin and loose(w)
                and #wiresOn(slot) < slot.MaxWires and payment(user, roll, cost)
            if not pay then return false end
            attach(w, slot)
            release(w)
            w.SetNodes(route)
            pay()
            return true
        end, function(joint, joined)
            busy[w] = nil
            if joined then
                notify(start)
                w.CreateNetworkEvent()
                settle(start)
            elseif joint and #list == 1 then
                unjoint(joint)
            end
            if client.InGame then reply(client, joined and LINK or BLOCKED) end
        end)
        report(user, "connected through a joint", w.Item)
        return
    end
    attach(w, c)
    release(w)
    w.SetNodes(route)
    pay()
    notify(target)
    notify(start)
    w.CreateNetworkEvent()
    report(user, "connected", w.Item)
    settle(start, function() settle(target) end)
    return LINK
end

-- A free roll turns an open end into a joint and runs on from it. Taken back at once, it leaves the end as it was.
local function makeJoint(client, user, roll, w, target)
    local sub = target.Submarine
    local c = target.Prefab.Identifier.Value == "vt_wireend" and socket(target)
    if not c or busy[w] or not reachable(user, sub, target.Position - sub.HiddenSubPosition) then return BLOCKED end
    local group, list, queue = together(target, c.IsPower), {}, {}
    for _, item in ipairs(group) do
        local s = socket(item)
        for _, x in ipairs(wiresOn(s)) do
            if busy[x] then return BUSY end
            list[#list + 1] = x
            queue[#queue + 1] = x.OtherConnection(s)
        end
    end
    if not c.IsPower and signalGroupFull(queue) then return LIMIT end
    busy[w] = true
    junction(group, c, list, false, function(slot)
        -- Open ends lying together are only joined; the roll runs on from a joint made on a single end.
        if #group > 1 or not ready(client, user) or not held(user, roll) or w.Connections[1] or w.Connections[2] then return false end
        attach(w, slot)
        w.SetNodes({slot.Item.Position - sub.HiddenSubPosition})
        return true
    end, function(joint, joined)
        busy[w] = nil
        if joined then
            w.CreateNetworkEvent()
            placed[joint] = {roll = w, count = #list}
            if client.InGame then reply(client, JOINT, joint.ID) end
        elseif joint and #list == 1 then
            unjoint(joint)
        elseif joint and client.InGame then
            reply(client, JOINT)
        end
    end)
    report(user, "made a joint at", target)
end

-- A run that has not yet left one of the open ends lying together, brought back to them through a joint, starts over
-- from a joint made of all of them, as a free roll would; one that has left them would join itself.
local function rejoin(client, user, roll, w, target)
    local pin = w.Connections[1] or w.Connections[2]
    local c = target.Prefab.Identifier.Value == "vt_wireend" and socket(target, pin)
    if not c then return end
    for _, item in ipairs(together(target, c.IsPower)) do
        if item == pin.Item then
            if busy[w] or #nodes(w) > 1 then return true, BLOCKED end
            w.RemoveConnection(pin.Item)
            w.SetNodes({})
            notify(pin.Item)
            w.CreateNetworkEvent()
            return true, makeJoint(client, user, roll, w, target)
        end
    end
end

-- A joint placed in the middle of a run ends the run there, and the roll in hand keeps going from the joint.
local function place(client, user, w, point)
    local pin = w.Connections[1] or w.Connections[2]
    if not pin or not loose(w) or busy[w] or not live(pin.Item) then return BLOCKED end
    local sub = pin.Item.Submarine
    if not reachable(user, sub, point) then return BLOCKED end
    if not pin.IsPower and signalGroupFull({pin}) then return LIMIT end
    local route, cost = branchPath(w, point)
    if not route then return BLOCKED end
    if budget(user, w.Item) < cost then return SHORT end
    busy[w] = true
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs[pin.IsPower and "vt_powerjoint" or "vt_signaljoint"], point + sub.HiddenSubPosition, sub, nil, nil, function(joint)
        Entity.Spawner.AddItemToSpawnQueue(w.Item.Prefab, point + sub.HiddenSubPosition, sub, nil, nil, function(piece)
            busy[w] = nil
            if not ready(client, user) or not held(user, w.Item) or (w.Connections[1] or w.Connections[2]) ~= pin or not loose(w)
                or not live(pin.Item) or budget(user, w.Item) < cost then
                Entity.Spawner.AddItemToRemoveQueue(joint)
                Entity.Spawner.AddItemToRemoveQueue(piece)
                if client.InGame then reply(client, BLOCKED) end
                return
            end
            local c, run = contact(joint, pin.IsPower), piece.GetComponentString("Wire")
            paint(piece, w.Item)
            w.RemoveConnection(pin.Item)
            attach(run, pin)
            attach(run, c)
            run.SetNodes(route)
            setStock(piece, cost)
            consume(user, w.Item, cost)
            attach(w, c)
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
-- one wire with the wire it began on is cut off it again there, and the rest of that wire gets a new open end.
local function unplace(client, user, w, joint, pin, entry)
    local piece = entry.piece
    -- The joint holds only the piece and the roll, and the piece still runs whole from the joint.
    if #wiresOn(pin) ~= 2 or not live(piece.Item) or busy[piece] or not piece.IsConnectedTo(joint)
        or length(piece) < entry.cost - 2 then return end
    local far = piece.OtherConnection(pin)
    local path = far and live(far.Item) and oriented(piece, pin)
    if not path then return end
    local taken, rest = split(path, entry.cost)
    local route = {}
    for i = #taken, 2, -1 do route[#route + 1] = taken[i] end
    local merged, stored = length(piece) > entry.cost + 2, material(piece)
    placed[joint] = nil
    if not merged then piece.RemoveConnection(far.Item) end
    piece.RemoveConnection(joint)
    w.RemoveConnection(joint)
    busy[w], busy[piece] = true, true
    notify(joint)
    local function resume(start)
        busy[w], busy[piece] = nil, nil
        if not Game.RoundStarted or not live(w.Item) or not live(start.Item) then return end
        attach(w, start)
        w.SetNodes(route)
        local back = math.min(entry.cost, spool - stock(w.Item))
        setStock(w.Item, stock(w.Item) + back)
        give(user, w.Item.Prefab, entry.cost - back)
        notify(start.Item)
        w.CreateNetworkEvent()
    end
    if not merged then
        Entity.Spawner.AddItemToRemoveQueue(piece.Item)
        -- As in merge: attach only after the old item is gone.
        Entity.Spawner.AddItemToRemoveQueue(joint, function() resume(far) end)
    else
        local sub = joint.Submarine
        Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], route[1] + sub.HiddenSubPosition, sub, nil, nil, function(edge)
            Entity.Spawner.AddItemToRemoveQueue(joint, function()
                local start = contact(edge, pin.IsPower)
                if live(piece.Item) then
                    attach(piece, start)
                    piece.SetNodes(rest)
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
    local pin = w.Connections[1] or w.Connections[2]
    local entry = placed[joint]
    if not pin or pin.Item ~= joint or not entry or entry.roll ~= w or busy[w] or #nodes(w) > 1 then return end
    if entry.piece then return unplace(client, user, w, joint, pin, entry) end
    local tapped, list = entry.tapped, wiresOn(pin)
    if #list ~= (tapped and 3 or entry.count + 1) then return end
    for _, x in ipairs(list) do
        if busy[x] or (x ~= w and (loose(x) or (tapped and x ~= tapped[1] and x ~= tapped[2]))) then return end
    end
    placed[joint] = nil
    w.RemoveConnection(joint)
    w.SetNodes({})
    notify(joint)
    w.CreateNetworkEvent()
    if tapped then
        -- The piece cut off last keeps going and takes over the wire's own end, whose panel has not changed since.
        merge(tapped[2], tapped[1], pin)
    else
        unjoint(joint)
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

-- As in the game, a wire comes away whole only when nothing holds its other end: an open end holds nothing, while a
-- device, joint or sleeve does. One plugged into a device is unplugged in its panel first, one in a joint cut off there.
local function holds(c)
    return c ~= nil and c.Item.Prefab.Identifier.Value ~= "vt_wireend"
end

-- A cut that reaches an end of the wire shortens it: what is left ends in a new open end, and the item the wire no
-- longer reaches goes or settles (see dropEnds).
local function trim(client, user, tool, w, points, start, finish, total)
    local sub, a, b = w.Item.Submarine, w.Connections[1], w.Connections[2]
    local from, to = a or b, a and b
    local keep, route, point
    if start > 0 then
        keep, route = from, split(points, start)
        point = route[#route]
    elseif finish < total then
        keep, route = to, select(2, split(points, finish))
        point = route[1]
    end
    if point and not reachable(user, sub, point) then return BLOCKED end
    local gone = {}
    for _, c in ipairs({from, to}) do
        if c ~= keep then gone[#gone + 1] = c.Item end
    end
    -- What is left keeps its length; the cutters take the rest of what the wire held.
    local kept = start > 0 and start or total - finish
    local taken = material(w) - kept
    busy[w] = true
    local function done(edge, piece)
        if not ready(client, user) or not held(user, tool) or not installed(w, sub, true)
            or w.Connections[1] ~= a or w.Connections[2] ~= b or length(w) ~= total
            or (point and not reachable(user, sub, point)) then
            busy[w] = nil
            if edge then Entity.Spawner.AddItemToRemoveQueue(edge) end
            if piece then Entity.Spawner.AddItemToRemoveQueue(piece) end
            if client.InGame then reply(client, BLOCKED) end
            return
        end
        if from then w.RemoveConnection(from.Item) end
        if to then w.RemoveConnection(to.Item) end
        if piece then
            local rest, pin = piece.GetComponentString("Wire"), contact(edge, keep.IsPower)
            paint(piece, w.Item)
            if keep == from then
                attach(rest, keep)
                attach(rest, pin)
            else
                attach(rest, pin)
                attach(rest, keep)
            end
            rest.SetNodes(route)
            setStock(piece, kept)
            notify(keep.Item)
            notify(edge)
            rest.CreateNetworkEvent()
        end
        give(user, w.Item.Prefab, taken)
        local function cleanup()
            busy[w] = nil
            dropEnds(gone)
        end
        if edge and not keep then
            -- Keep the same wire in the device's DisconnectedWires set.
            attach(w, contact(edge, from.IsPower))
            w.SetNodes(route)
            setStock(w.Item, kept)
            notify(edge)
            w.CreateNetworkEvent()
            cleanup()
        else
            Entity.Spawner.AddItemToRemoveQueue(w.Item, cleanup)
        end
        report(user, "cut", w.Item)
        snip(user, tool)
        reply(client, CUT, taken)
    end
    if not point then return done() end
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], point + sub.HiddenSubPosition, sub, nil, nil, function(edge)
        if not keep then return done(edge) end
        Entity.Spawner.AddItemToSpawnQueue(w.Item.Prefab, point + sub.HiddenSubPosition, sub, nil, nil, function(piece) done(edge, piece) end)
    end)
end

-- Cutters take the piece between two places on a wire into the roll, or a whole wire held only by open ends. A cut
-- inside the wire leaves both sides with new open ends.
local function cut(client, user, tool, w, here, there, whole)
    local sub, a, b = w.Item.Submarine, w.Connections[1], w.Connections[2]
    local from, to = a or b, a and b
    if busy[w] then return BUSY end
    local points = from and oriented(w, from) or nodes(w)
    local s, total = nearest(points, here)
    local e = nearest(points, there)
    if not s or not e then return BLOCKED end
    local L = length(w)
    if whole then
        if total > remove or holds(from) or holds(to) or not reachable(user, sub, here) then return BLOCKED end
        return trim(client, user, tool, w, nil, 0, L, L)
    end
    if not from then return BLOCKED end
    s, e = span(s, e, total)
    if s <= 0 and e >= total and (holds(from) or holds(to)) then return BLOCKED end
    local first, rest = split(points, s)
    local last = select(2, split(rest, e - s))
    local p, q = first[#first], last[1]
    if not reachable(user, sub, p) or not reachable(user, sub, q) then return BLOCKED end
    local start = s > 0 and math.floor(s + 0.5) or 0
    local finish = e < total and L - math.floor(total - e + 0.5) or L
    if start == 0 or finish == L then return trim(client, user, tool, w, points, start, finish, L) end
    -- Both sides keep their length; the cutters take the rest of what the wire held.
    local taken = material(w) - start - (L - finish)
    local created = {}
    busy[w] = true
    local function done(newItem)
        local left, right = created[1], created[2]
        created[#created+1] = newItem
        if not ready(client, user) or not held(user, tool) or not installed(w, sub, true)
            or w.Connections[1] ~= a or w.Connections[2] ~= b or length(w) ~= L
            or not reachable(user, sub, p) or not reachable(user, sub, q) then
            busy[w] = nil
            for _, item in ipairs(created) do Entity.Spawner.AddItemToRemoveQueue(item) end
            if client.InGame then reply(client, BLOCKED) end
            return
        end
        local other = newItem.GetComponentString("Wire")
        paint(newItem, w.Item)
        -- The original wire stays on the unplugged panel. The new piece owns the connected side.
        local firstWire, lastWire = w, other
        if to then
            w.RemoveConnection(to.Item)
            attach(other, to)
        else
            w.RemoveConnection(from.Item)
            attach(other, from)
            firstWire, lastWire = other, w
        end
        attach(firstWire, contact(left, from.IsPower))
        attach(lastWire, contact(right, from.IsPower))
        firstWire.SetNodes(first)
        lastWire.SetNodes(last)
        setStock(firstWire.Item, start)
        setStock(lastWire.Item, L - finish)
        give(user, w.Item.Prefab, taken)
        if to then notify(to.Item) else notify(from.Item) end
        notify(left)
        notify(right)
        if to then notify(from.Item) end
        w.CreateNetworkEvent()
        other.CreateNetworkEvent()
        busy[w] = nil
        report(user, "cut", w.Item)
        snip(user, tool)
        reply(client, CUT, taken)
    end
    -- Spawn events precede a panel event that refers to the new entities.
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], p + sub.HiddenSubPosition, sub, nil, nil, function(left)
        created[1] = left
        Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], q + sub.HiddenSubPosition, sub, nil, nil, function(right)
            created[2] = right
            Entity.Spawner.AddItemToSpawnQueue(w.Item.Prefab, p + sub.HiddenSubPosition, sub, nil, nil, done)
        end)
    end)
end

-- With cutters in the other hand, a roll cuts into a whole wire and a joint joins both pieces there, all in one spawn
-- callback. A free roll then runs on from the joint, and a roll already run from somewhere finishes on it.
local function tap(client, user, tool, cutters, w, pos)
    local roll = tool.GetComponentString("Wire")
    local sub, a, b = w.Item.Submarine, w.Connections[1], w.Connections[2]
    local pin = roll.Connections[1] or roll.Connections[2]
    if not installed(w, sub) or not loose(roll) or not reachable(user, sub, pos) or (pin and (pin.IsPower ~= a.IsPower
        or pin.Item.Submarine ~= sub or reaches(pin, roll, a.Item) or reaches(pin, roll, b.Item))) then return BLOCKED end
    if busy[w] or busy[roll] then return BUSY end
    local points = oriented(w, a)
    if not points then return BLOCKED end
    local at, total = nearest(points, pos)
    if not at or total < 2 * gap then return BLOCKED end
    at = math.floor(math.max(gap, math.min(at, total - gap)) + 0.5)
    local first, last = split(points, at)
    local point = first[#first]
    if not reachable(user, sub, point) then return BLOCKED end
    if not a.IsPower and signalGroupFull({a, b, pin}) then return LIMIT end
    local route, cost
    if pin then
        route, cost = branchPath(roll, point)
        if not route then return BLOCKED end
        if budget(user, tool) < cost then return SHORT end
    end
    local L, stored = length(w), material(w)
    busy[w], busy[roll] = true, true
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs[a.IsPower and "vt_powerjoint" or "vt_signaljoint"], point + sub.HiddenSubPosition, sub, nil, nil, function(joint)
        Entity.Spawner.AddItemToSpawnQueue(w.Item.Prefab, point + sub.HiddenSubPosition, sub, nil, nil, function(piece)
            busy[w], busy[roll] = nil, nil
            local pay = pin and payment(user, tool, cost)
            if not ready(client, user) or not held(user, tool) or not held(user, cutters) or (roll.Connections[1] or roll.Connections[2]) ~= pin
                or not loose(roll) or not installed(w, sub) or w.Connections[1] ~= a or w.Connections[2] ~= b
                or length(w) ~= L or (pin and not pay) then
                Entity.Spawner.AddItemToRemoveQueue(joint)
                Entity.Spawner.AddItemToRemoveQueue(piece)
                if client.InGame then reply(client, BLOCKED) end
                return
            end
            local c, rest = contact(joint, a.IsPower), piece.GetComponentString("Wire")
            paint(piece, w.Item)
            w.RemoveConnection(b.Item)
            attach(rest, c)
            attach(rest, b)
            attach(w, c)
            w.SetNodes(first)
            rest.SetNodes(last)
            setStock(w.Item, at)
            setStock(piece, stored - at)
            attach(roll, c)
            if pin then
                release(roll)
                roll.SetNodes(route)
                pay()
            else
                roll.SetNodes({point})
                placed[joint] = {roll = roll, tapped = {w, rest}}
            end
            -- The far end lets go of the wire before the joint takes it.
            notify(b.Item)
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

-- The game lets a wire out of a device's panel into an inventory only when nothing holds its other end, and an open
-- end of ours does. While the wire is dragged out, the client lets go of that end (client/wiring.lua), so the game
-- itself carries the wire as an item; here the server lets it in, up to one roll, and the open end goes when the wire
-- leaves it (Traitormod.WireLeave). A wire in a joint or sleeve stays there, as one plugged into another device does.
local function pullable(client, item)
    local user = client.Character
    local w = item.GetComponentString("Wire")
    local device = user and user.SelectedItem
    local panel = device and device.GetComponentString("ConnectionPanel")
    if not w or not panel or item.ParentInventory or not item.HasTag("electricalwire") then return end
    local a, b = w.Connections[1], w.Connections[2]
    local function open(c) return c and c.Item.Prefab.Identifier.Value == "vt_wireend" and c end
    local pin = open(a) or open(b)
    if not pin then return end
    local other = a
    if pin == a then other = b end
    if other then
        if other.Item ~= device then return end
    else
        local hanging = false
        for x in panel.DisconnectedWires do hanging = hanging or x == w end
        if not hanging then return end
    end
    local allowed = ready(client, user) and user.CanInteractWith(device) and not w.Locked and not busy[w]
        and not claims[item] and length(w) <= spool
    return {wire = w, pin = pin.Item, device = device, amount = material(w)}, allowed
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
        local result = place(client, user, roll, point)
        if result then reply(client, result) end
        return
    end
    if not target or not target.Submarine or user.HasSelectedAnyItem or tool.Condition <= 0
        or (user.Submarine and target.Submarine ~= user.Submarine) then return reply(client, BLOCKED) end
    if claims[target] and claims[target] ~= client then return reply(client, BUSY) end
    local result
    if ends[target.Prefab.Identifier.Value] then
        local action = msg.ReadByte()
        if cutting then
            lastRequest[client] = now + cutTime / 1000
            return later(client, user, tool, target, function()
                if not live(target) then return BLOCKED end
                return removeJoint(user, tool, target)
            end)
        elseif action == 3 then
            undo(client, user, roll, target)
        elseif action == 1 and not roll.Connections[1] and not roll.Connections[2] then
            result = makeJoint(client, user, tool, roll, target)
        else
            local handled
            if action == 1 then handled, result = rejoin(client, user, tool, roll, target) end
            if not handled then result = link(client, user, tool, roll, target, action == 1) end
        end
    else
        local w = target.GetComponentString("Wire")
        if not installed(w, target.Submarine, cutting) or not target.HasTag("electricalwire") or not target.IsInteractable(user) then return reply(client, BLOCKED) end
        local here = readPoint(msg)
        if not here then return end
        lastRequest[client] = now + cutTime / 1000
        if cutting then
            local there = readPoint(msg)
            if not there then return end
            local whole = msg.ReadBoolean()
            return later(client, user, tool, target, function()
                if not live(target) or not installed(w, target.Submarine, true) then return BLOCKED end
                return cut(client, user, tool, w, here, there, whole)
            end)
        end
        -- A roll cuts into a wire only with cutters in the other hand.
        local cutters
        for item in user.HeldItems do
            if item.Prefab.Identifier.Value == "vt_wirecutters" and held(user, item) and item.Condition > 0 then cutters = item end
        end
        if not cutters then return reply(client, BLOCKED) end
        return later(client, user, cutters, target, function()
            if not live(target) then return BLOCKED end
            return tap(client, user, tool, cutters, w, here)
        end)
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
        if w and item.HasTag("electricalwire") and loose(w) and (w.Connections[1] or w.Connections[2]) and not w.IsConnectedTo(panel.Item) then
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
    local pay = payment(user, w.Item, length(w))
    if pay then
        release(w)
        pay()
        local a, b = w.Connections[1], w.Connections[2]
        settle(a.Item, function() settle(b.Item) end)
    else
        w.ClearConnections()
        w.UpdateSections()
        w.CreateNetworkEvent()
        user.Inventory.TryPutItem(w.Item, user, {InvSlotType.Any}, true)
        reply(client, SHORT)
    end
end, Hook.HookMethodType.After)

-- A client carrying a wire out of a panel puts it into an inventory, and the game asks whether it may (pullable). Only
-- inside this read, so the answer gives no other access to the wire.
local receiving, pull
Hook.Patch("Traitormod.WirePullRead", "Barotrauma.Inventory", "ServerEventRead", function(_, args)
    receiving, pull = args["sender"], nil
end, Hook.HookMethodType.Before)

Hook.Patch("Traitormod.WirePull", "Barotrauma.Item", "CanClientAccess", function(item, ptable)
    if ptable.ReturnValue or not receiving or ptable["c"] ~= receiving then return end
    local candidate, allowed = pullable(receiving, item)
    if not candidate then return end
    pull = candidate
    if allowed then ptable.ReturnValue = true end
end, Hook.HookMethodType.After)

Hook.Patch("Traitormod.WirePulled", "Barotrauma.Inventory", "ServerEventRead", function()
    local client, taken = receiving, pull
    receiving, pull = nil, nil
    if not taken or not Game.RoundStarted then return end
    local item, user = taken.wire.Item, client.Character
    if live(item) and item.ParentInventory then
        if user and item.ParentInventory == user.Inventory then restock(user, item.Prefab, 0) end
        report(user, "took down", item)
        reply(client, CUT, taken.amount)
    elseif live(item) then
        -- The client already shows the wire in its inventory. These go out after the inventory event that drops it there,
        -- and put the wire back where it is.
        item.PositionUpdateInterval = math.huge
        if live(taken.pin) then notify(taken.pin) end
        if live(taken.device) then notify(taken.device) end
        taken.wire.CreateNetworkEvent()
    end
end, Hook.HookMethodType.After)

-- Whatever takes a wire off our ends for a player, the game included (a wire carried into an inventory, a roll put
-- away), leaves them to settle (see dropEnds). An installed wire longer than one roll gives the rest back.
local leaving = {}
Hook.Patch("Traitormod.WireLeave", "Barotrauma.Items.Components.Wire", "ClearConnections", function(w, args)
    if not Game.RoundStarted or not args["user"] then return end
    local items = {}
    for i = 1, 2 do
        local c = w.Connections[i]
        if c and ends[c.Item.Prefab.Identifier.Value] then items[#items + 1] = c.Item end
    end
    leaving[w] = #items > 0 and items or nil
end, Hook.HookMethodType.Before)

Hook.Patch("Traitormod.WireRelease", "Barotrauma.Items.Components.Wire", "ClearConnections", function(w, args)
    local items, extra = leaving[w], surplus[w.Item]
    leaving[w], surplus[w.Item] = nil, nil
    if not Game.RoundStarted then return end
    if items then dropEnds(items) end
    local user = args["user"]
    if extra and user and not user.Removed and user.Inventory and live(w.Item) then
        give(user, w.Item.Prefab, extra)
    end
end, Hook.HookMethodType.After)

-- A run too short to leave an end comes off with the roll, as in the game.
local function detach(w, user, pin)
    if not ends[pin.Item.Prefab.Identifier.Value] then return false end
    w.ClearConnections(user)
    return false
end

-- Putting the roll away mid-run leaves an open end at the last placed node instead of reeling the wire back in.
local function anchor(w, user)
    local pin = w.Connections[1] or w.Connections[2]
    -- A hanging wire carried out of a panel into the inventory is no roll being run.
    if not Game.RoundStarted or not pin or (w.Connections[1] and w.Connections[2]) or (pull and pull.wire == w) or not user
        or user.Removed or not user.Inventory or not w.Item.HasTag("electricalwire") or w.Locked then return false end
    local sub = pin.Item.Submarine
    local route = nodes(w)
    if not sub or #route < 2 or #route >= 255 then return detach(w, user, pin) end
    local start = pin.Item.Position - sub.HiddenSubPosition
    if distance(route[1], start) > distance(route[#route], start) then
        for i = 1, math.floor(#route / 2) do route[i], route[#route+1-i] = route[#route+1-i], route[i] end
    end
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
    if used < 16 then return detach(w, user, pin) end
    busy[w] = true
    -- A roll dropped on the floor would lie at the player's feet, for everyone, until its end is in place.
    w.Item.PositionUpdateInterval = math.huge
    if w.Item.body then w.Item.body.Enabled = false end
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], kept[#kept] + sub.HiddenSubPosition, sub, nil, nil, function(edge)
        busy[w] = nil
        local pay = Game.RoundStarted and live(w.Item) and not user.Removed and (w.Connections[1] or w.Connections[2]) == pin
            and not (w.Connections[1] and w.Connections[2]) and payment(user, w.Item, math.max(1, math.floor(used + 0.5)))
        if not pay then
            Entity.Spawner.AddItemToRemoveQueue(edge)
            if live(w.Item) then
                w.ClearConnections(user)
                w.CreateNetworkEvent()
                if not w.Item.ParentInventory then w.Item.Drop(user) end
            end
            return
        end
        attach(w, contact(edge, pin.IsPower))
        release(w)
        w.SetNodes(kept)
        pay()
        notify(edge)
        notify(pin.Item)
        w.CreateNetworkEvent()
        report(user, "left an open end on", w.Item)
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

Hook.Add("roundEnd", "Traitormod.Wiring", function()
    surplus = {}
    busy, claims, lastRequest, edits, placed, leaving = {}, {}, {}, {}, {}, {}
end)
Hook.Add("client.disconnected", "Traitormod.Wiring", function(client)
    lastRequest[client] = nil
end)
