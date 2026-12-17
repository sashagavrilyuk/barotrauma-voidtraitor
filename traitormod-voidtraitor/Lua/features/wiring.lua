if CLIENT then return end

local config = Traitormod.Config.Wiring
local spool = math.floor(config.SpoolMeters * 100 + 0.5)
local gap = math.floor(config.CutMeters * 100 + 0.5)
local extend = math.floor(config.ExtendMeters * 100 + 0.5)
local cutTime = math.floor(config.CutSeconds * 1000 + 0.5)
local net = "VoidTraitor_Wiring"
local componentEvent = LuaUserData.CreateStatic("Barotrauma.Item+ComponentStateEventData", true)
local effectEvent = LuaUserData.CreateStatic("Barotrauma.Item+ApplyStatusEffectEventData", true)
local cuts, busy, lastRequest, pending, placed = {}, {}, {}, {}, {}
local surplus = {}
local ends = {vt_wireend = true, vt_powerjoint = true, vt_signaljoint = true, vt_powersplice = true, vt_signalsplice = true}
local splices = {vt_powersplice = true, vt_signalsplice = true}
local CONFIG, CUT, LINK, REPAIR, SHORT, BLOCKED, LIMIT, JOINT, UNJOINT = 0, 1, 2, 3, 4, 5, 6, 7, 8
-- ServerLog.MessageType.Wiring
local LOG_WIRING = 5

local function reply(client, code, amount)
    local msg = Networking.Start(net)
    msg.WriteByte(code)
    msg.WriteUInt16(amount or 0)
    if code == CONFIG then
        msg.WriteUInt16(gap)
        msg.WriteUInt16(extend)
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

-- Material tops up a partial roll first, as combining two rolls does. Spawning straight into a full
-- inventory would put the rest in a hand and push the held tool back into its pocket.
local function give(user, prefab, length)
    for item in user.Inventory.AllItems do
        if length <= 0 then return end
        local w = item.Prefab == prefab and live(item) and item.Condition > 0 and not item.IsFullCondition and item.GetComponentString("Wire")
        if w and not w.Connections[1] and not w.Connections[2] then
            local add = math.min(length, spool - stock(item))
            setStock(item, stock(item) + add)
            length = length - add
        end
    end
    if length <= 0 then return end
    Entity.Spawner.AddItemToSpawnQueue(prefab, user.Position, user.Submarine, prefab.Health * length / spool, nil, function(item)
        if not user.Removed and user.Inventory.IsAnySlotAvailable(item) then
            user.Inventory.TryPutItem(item, user, {InvSlotType.Any})
        end
    end)
end

local function spares(user, roll)
    local list = {}
    for item in user.Inventory.AllItems do
        if item ~= roll and item.Prefab == roll.Prefab and live(item) and item.Condition > 0 then
            local w = item.GetComponentString("Wire")
            if not w.Connections[1] and not w.Connections[2] then list[#list + 1] = item end
        end
    end
    return list
end

local function budget(user, roll)
    local total = stock(roll)
    for _, item in ipairs(spares(user, roll)) do total = total + stock(item) end
    return total
end

-- The equipped roll becomes the installed wire. Never change the condition of one item inside a stack.
local function payment(user, roll, cost)
    local rest = stock(roll) - cost
    local extra = {}
    if rest < 0 then
        for _, item in ipairs(spares(user, roll)) do
            extra[#extra + 1] = item
            rest = rest + stock(item)
            if rest >= 0 then break end
        end
    end
    if rest < 0 then return nil end
    return function(installed)
        for _, item in ipairs(extra) do Entity.Spawner.AddItemToRemoveQueue(item) end
        if installed then
            setStock(roll, cost)
            give(user, roll.Prefab, rest)
        elseif #extra == 0 and rest > 0 then
            setStock(roll, rest)
        else
            Entity.Spawner.AddItemToRemoveQueue(roll)
            give(user, roll.Prefab, rest)
        end
    end
end

-- A run that the roll in hand keeps going from takes its length from that roll. When the roll runs short it takes in
-- whole spare rolls, as combining rolls does, so that it keeps wire while there is any; the rest goes back.
local function consume(user, roll, cost)
    local rest = stock(roll) - cost
    if rest <= 0 then
        for _, item in ipairs(spares(user, roll)) do
            if rest > 0 then break end
            Entity.Spawner.AddItemToRemoveQueue(item)
            rest = rest + stock(item)
        end
    end
    setStock(roll, math.min(rest, spool))
    give(user, roll.Prefab, rest - spool)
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

-- The wire remains in its boat's frame even when the diver has no current hull.
local function reachable(user, sub, point)
    if not sub or (user.Submarine and user.Submarine ~= sub) then return false end
    local start = user.WorldPosition - sub.Position
    local pos = point + sub.HiddenSubPosition
    if distance(start, pos) > 150 then return false end
    if not user.Submarine and Submarine.CheckVisibility(user.SimPosition, (pos + sub.Position) * 0.01, false, true) then return false end
    return Submarine.CheckVisibility(start * 0.01, pos * 0.01, true) == nil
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

local function attach(w, pin)
    w.TryConnect(pin, false, false)
    pin.TryAddLink(w)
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
    return along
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

-- Wire a takes over the run of b and is attached to b's far end. The client can attach a wire only once it no longer
-- sees it on the old end, and the server skips a panel event while an identical one is still unsent (that one is
-- written later with the newest state but keeps its earlier place), so attach after the old end is gone and give the
-- far end of the older wire, whose panel has not changed recently, the role of b.
local function merge(a, left, b, right, middle, after)
    local from, to = a.OtherConnection(left), b.OtherConnection(right)
    if from.Item == to.Item then return false end
    local first, last = oriented(a, from), oriented(b, right)
    if not first or not last then return false end
    if middle then
        for i = 2, #middle-1 do first[#first+1] = middle[i] end
    else
        first[#first] = nil
    end
    for _, p in ipairs(last) do first[#first+1] = p end
    if #first > 255 then return false end
    b.RemoveConnection(to.Item)
    b.RemoveConnection(right.Item)
    a.RemoveConnection(left.Item)
    surplus[b.Item] = nil
    busy[a] = true
    Entity.Spawner.AddItemToRemoveQueue(b.Item)
    if right ~= left then Entity.Spawner.AddItemToRemoveQueue(right.Item) end
    Entity.Spawner.AddItemToRemoveQueue(left.Item, function()
        busy[a] = nil
        if not Game.RoundStarted or not live(a.Item) or not live(to.Item) then return end
        attach(a, to)
        a.SetNodes(first)
        setStock(a.Item, length(a))
        notify(to.Item)
        if live(from.Item) then notify(from.Item) end
        a.CreateNetworkEvent()
        if after then after() end
    end)
    return true
end

-- The removed middle of a cut runs from its left end to its right end.
local function across(pair, from)
    if from == pair.left then return pair.middle end
    local path = {}
    for i = #pair.middle, 1, -1 do path[#path + 1] = pair.middle[i] end
    return path
end

local function forget(pair)
    cuts[pair.left], cuts[pair.right] = nil, nil
    for _, item in ipairs({pair.left, pair.right}) do
        if live(item) and item.Prefab.Identifier.Value == "vt_wireend" then item.Condition = item.MaxCondition end
    end
end

-- Defined below: carrying a piece onto an open end leaves two wires there.
local settle
-- Defined below: healing a cut through a joint needs a joint first.
local throughJoint

-- The route of the piece on one half of a cut, carried on across the gap to the other half.
local function carried(b, right, pair)
    local route = oriented(b, b.OtherConnection(right))
    if not route then return end
    local path = across(pair, right.Item)
    for i = 2, #path do route[#route + 1] = path[i] end
    if #route <= 255 then return route end
end

-- Carries the remaining piece across the gap onto the other end, which keeps its own wires.
local function bridge(b, right, pair, target)
    local far = b.OtherConnection(right)
    local pin = socket(target, right)
    local route = carried(b, right, pair)
    if not pin or #wiresOn(pin) >= pin.MaxWires or not route then return false end
    b.RemoveConnection(right.Item)
    busy[b] = true
    -- As in merge: attach only after the old end is gone.
    Entity.Spawner.AddItemToRemoveQueue(right.Item, function()
        busy[b] = nil
        if not Game.RoundStarted or not live(b.Item) or not live(target) then return end
        attach(b, pin)
        b.SetNodes(route)
        setStock(b.Item, length(b))
        notify(target)
        if live(far.Item) then notify(far.Item) end
        b.CreateNetworkEvent()
        settle(target)
    end)
    return true
end

local function repair(user, roll, pair, from, withJoint)
    local sub = from.Submarine
    local other = from == pair.left and pair.right or pair.left
    local b, right = ending(from)
    if not installed(b, sub) or busy[b] or #wiresOn(right) ~= 1 or not live(other)
        or not reachable(user, sub, pair.left.Position - sub.HiddenSubPosition)
        or not reachable(user, sub, pair.right.Position - sub.HiddenSubPosition) then return BLOCKED end
    local a, left = ending(other)
    local single = left ~= nil and other.Prefab.Identifier.Value == "vt_wireend" and #wiresOn(left) == 1
    if single and (not installed(a, sub) or busy[a]) then return BLOCKED end
    -- Pieces of different colours meet in a joint instead of becoming one wire. A joint asked for stands where the
    -- roll was put; a joint or sleeve already on the other half takes the piece anyway.
    local tee = withJoint and single
    local same = single and a.Item.Prefab == b.Item.Prefab and not tee
    if not same and not right.IsPower
        and signalGroupFull({b.OtherConnection(right), socket(other, right), single and a.OtherConnection(left) or nil}) then return LIMIT end
    local pay = payment(user, roll, pair.cost)
    if not pay then return SHORT end
    if tee then
        throughJoint(pair, from)
    elseif same then
        if not merge(a, left, b, right, across(pair, other)) then return BLOCKED end
    elseif not bridge(b, right, pair, other) then
        return BLOCKED
    end
    -- The joint forgets the cut once the other half has been carried onto it.
    if not tee then forget(pair) end
    pay(false)
    report(user, "repaired", b.Item)
    return REPAIR
end

-- An open end becomes a sleeve where two wires of different colours meet, and an open end or a sleeve becomes a joint
-- where more wires meet or where the player asks for one. Half of a cut stays half of it, so the other half can still
-- come back as a branch. A carried piece is that other half brought across the gap at once: both old ends go before
-- the joint's wiring is sent, so the client finds every wire free to attach (see merge).
local function junction(item, c, list, pair, after, sleeve, carry)
    for _, w in ipairs(list) do busy[w] = true end
    if carry then busy[carry.wire] = true end
    local kind = sleeve and (c.IsPower and "vt_powersplice" or "vt_signalsplice") or (c.IsPower and "vt_powerjoint" or "vt_signaljoint")
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs[kind], item.Position, item.Submarine, nil, nil, function(joint)
        if not Game.RoundStarted or not live(item) or cuts[item] ~= pair
            or (carry and not (live(carry.from.Item) and carry.wire.IsConnectedTo(carry.from.Item))) then
            for _, w in ipairs(list) do busy[w] = nil end
            if carry then busy[carry.wire] = nil end
            return Entity.Spawner.AddItemToRemoveQueue(joint)
        end
        local pin, fars = contact(joint, c.IsPower), {}
        for _, w in ipairs(list) do
            if live(w.Item) and w.IsConnectedTo(item) then
                fars[#fars + 1] = w.OtherConnection(c)
                w.RemoveConnection(item)
                attach(w, pin)
            end
        end
        if carry then
            local w = carry.wire
            fars[#fars + 1] = w.OtherConnection(carry.from)
            w.RemoveConnection(carry.from.Item)
            attach(w, pin)
            w.SetNodes(carry.route)
            setStock(w.Item, length(w))
            list[#list + 1] = w
            forget(pair)
            Entity.Spawner.AddItemToRemoveQueue(carry.from.Item)
        else
            if pair then
                if pair.left == item then pair.left = joint else pair.right = joint end
            end
            cuts[item], cuts[joint] = nil, pair
        end
        Entity.Spawner.AddItemToRemoveQueue(item, function()
            for _, w in ipairs(list) do busy[w] = nil end
            if not Game.RoundStarted then return end
            notify(joint)
            for _, far in ipairs(fars) do
                if live(far.Item) then notify(far.Item) end
            end
            for _, w in ipairs(list) do
                if live(w.Item) then w.CreateNetworkEvent() end
            end
            if after then after() end
        end)
    end)
end

-- A joint takes the place of one half of a cut and the wire of the other half is carried across the gap onto it: the
-- line is whole again and the joint is there for more wires.
function throughJoint(pair, at)
    local other = at == pair.left and pair.right or pair.left
    local b, right = ending(other)
    local route = carried(b, right, pair)
    if not route then return settle(at) end
    local c = socket(at)
    junction(at, c, wiresOn(c), pair, nil, nil, {wire = b, from = right, route = route})
end

-- A joint left with a single wire is no more than an open end, and an open end is cheaper to keep.
local function unjoint(joint)
    local w, c = ending(joint)
    if not w or busy[w] then return end
    busy[w] = true
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], joint.Position, joint.Submarine, nil, nil, function(edge)
        if not Game.RoundStarted or not live(joint) or not live(w.Item) or #wiresOn(c) ~= 1 or not w.IsConnectedTo(joint) then
            busy[w] = nil
            return Entity.Spawner.AddItemToRemoveQueue(edge)
        end
        local pair = cuts[joint]
        if pair then
            if pair.left == joint then pair.left = edge else pair.right = edge end
            setStock(edge, pair.cost)
        end
        cuts[joint], cuts[edge] = nil, pair
        w.RemoveConnection(joint)
        -- As in merge: attach only after the old end is gone.
        Entity.Spawner.AddItemToRemoveQueue(joint, function()
            busy[w] = nil
            if not Game.RoundStarted or not live(w.Item) or not live(edge) then return end
            attach(w, contact(edge, c.IsPower))
            notify(edge)
            w.CreateNetworkEvent()
        end)
    end)
end

-- Cutters take a joint out: each of its wires keeps an open end where the joint was.
local function removeJoint(user, tool, joint)
    local sub = joint.Submarine
    local w, c = ending(joint)
    if joint.Prefab.Identifier.Value == "vt_wireend" or not w
        or not reachable(user, sub, joint.Position - sub.HiddenSubPosition) then return BLOCKED end
    local list = wiresOn(c)
    for _, x in ipairs(list) do
        if busy[x] then return BLOCKED end
    end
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
        -- As in unjoint: half of a cut stays half of it.
        local pair = cuts[joint]
        if pair then
            if pair.left == joint then pair.left = edges[1] else pair.right = edges[1] end
            setStock(edges[1], pair.cost)
        end
        cuts[joint], cuts[edges[1]] = nil, pair
        for _, x in ipairs(list) do x.RemoveConnection(joint) end
        -- As in merge: attach only after the old end is gone.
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
        Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], joint.Position, sub, nil, nil, spawned)
    end
    report(user, "removed a joint", joint)
    snip(user, tool)
    return UNJOINT
end

-- An open end left between two wires joins them back into one, which also ends a cut it was half of. Wires of
-- different colours meet in a sleeve instead, so that both keep their colours, and a third wire on a sleeve makes
-- it a joint.
function settle(item, after)
    after = after or function() end
    local id = live(item) and item.Prefab.Identifier.Value
    if id ~= "vt_wireend" and not splices[id] then return after() end
    local c = socket(item)
    local list = c and wiresOn(c) or {}
    if splices[id] then
        if #list < 3 then return after() end
        for _, w in ipairs(list) do
            if busy[w] then return after() end
        end
        return junction(item, c, list, cuts[item], after)
    end
    if #list ~= 2 then return after() end
    for _, w in ipairs(list) do
        if not live(w.Item) or loose(w) or busy[w] then return after() end
    end
    local pair = cuts[item]
    if list[1].Item.Prefab ~= list[2].Item.Prefab
        and (c.IsPower or not signalGroupFull({list[1].OtherConnection(c), list[2].OtherConnection(c)})) then
        return junction(item, c, list, pair, after, true)
    end
    -- The wire attached last keeps going; its far end was just described to the client.
    if not merge(list[2], c, list[1], c, nil, after) then return after() end
    if pair then forget(pair) end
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
    -- ServerEventRead changes the nodes without refreshing Wire.Length.
    if distance(route[#route], point) > 0.01 then route[#route+1] = point end
    local total = 0
    for i = 2, #route do total = total + distance(route[i-1], route[i]) end
    return route, math.max(1, math.floor(total + 0.5))
end

-- A free roll starts a new wire from an end; a wire already run from somewhere finishes on it.
local function link(user, roll, w, target, asBranch)
    local sub = target.Submarine
    local pin = w.Connections[1] or w.Connections[2]
    local c = socket(target, pin)
    if not c or busy[w] or #wiresOn(c) >= c.MaxWires or (pin and pin.Item == target)
        or not reachable(user, sub, target.Position - sub.HiddenSubPosition) then return BLOCKED end
    for _, x in ipairs(wiresOn(c)) do
        -- A second wire between two points that one wire already joins adds nothing.
        local far = x.OtherConnection(c)
        if busy[x] or (pin and far and far.Item == pin.Item) then return BLOCKED end
    end
    -- A branch heals the cut it is connected to, so the other half has to be there to be carried across.
    local pair, b, right
    if asBranch then
        pair = cuts[target]
        local other = pair and (target == pair.left and pair.right or pair.left)
        b, right = ending(other)
        if not pin or target.Prefab.Identifier.Value ~= "vt_wireend" or #wiresOn(c) ~= 1 or not installed(b, sub) or busy[b]
            or #wiresOn(right) ~= 1 or not reachable(user, sub, other.Position - sub.HiddenSubPosition) then return BLOCKED end
    end
    if not pin then
        attach(w, c)
        w.SetNodes({target.Position - sub.HiddenSubPosition})
        notify(target)
        w.CreateNetworkEvent()
        return LINK
    end
    if pin.Item.Submarine ~= sub then return BLOCKED end
    -- A joint grows its signal group; an open end turns into a joint when the colours differ or a branch is made.
    local open = target.Prefab.Identifier.Value == "vt_wireend"
    local present = open and ending(target)
    if not c.IsPower and (pair or not open or (present and present.Item.Prefab ~= w.Item.Prefab)) then
        local queue = {pin, c}
        for _, x in ipairs(wiresOn(c)) do queue[#queue + 1] = x.OtherConnection(c) end
        if pair then queue[#queue + 1] = b.OtherConnection(right) end
        if signalGroupFull(queue) then return LIMIT end
    end
    local route, cost = branchPath(w, target.Position - sub.HiddenSubPosition)
    if not route then return BLOCKED end
    -- A branch also pays for the gap it closes.
    local pay = payment(user, roll, cost + (pair and pair.cost or 0))
    if not pay then return SHORT end
    attach(w, c)
    w.SetNodes(route)
    pay(true)
    if pair then setStock(roll, cost) end
    notify(target)
    notify(pin.Item)
    w.CreateNetworkEvent()
    report(user, "connected", w.Item)
    settle(pin.Item, function()
        if pair then throughJoint(pair, target) else settle(target) end
    end)
    return LINK
end

-- The player can turn an open end into a joint to branch the line there.
local function makeJoint(user, target)
    local sub = target.Submarine
    local c = target.Prefab.Identifier.Value == "vt_wireend" and socket(target)
    local list = c and wiresOn(c) or {}
    if #list == 0 or not reachable(user, sub, target.Position - sub.HiddenSubPosition) then return BLOCKED end
    local queue = {}
    for _, x in ipairs(list) do
        if busy[x] then return BLOCKED end
        queue[#queue + 1] = x.OtherConnection(c)
    end
    if not c.IsPower and signalGroupFull(queue) then return LIMIT end
    junction(target, c, list, cuts[target])
    report(user, "made a joint at", target)
    return JOINT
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

-- As the game takes back the last node, the right button takes back a joint the roll has just placed: the piece
-- returns to the roll, which goes on from where the piece began.
local function unplace(client, user, w, joint)
    local pin = w.Connections[1] or w.Connections[2]
    local entry = placed[joint]
    if not pin or pin.Item ~= joint or not entry or entry.roll ~= w or busy[w] or #nodes(w) > 1 then return end
    local piece = entry.piece
    -- Two wires and the length it was placed with: nothing has been joined to it or merged into the piece since.
    if #wiresOn(pin) ~= 2 or not live(piece.Item) or busy[piece] or not piece.IsConnectedTo(joint)
        or math.abs(length(piece) - entry.cost) > 2 then return end
    local far = piece.OtherConnection(pin)
    local route = far and live(far.Item) and oriented(piece, far)
    if not route then return end
    route[#route] = nil
    placed[joint] = nil
    piece.RemoveConnection(far.Item)
    piece.RemoveConnection(joint)
    w.RemoveConnection(joint)
    busy[w] = true
    notify(joint)
    Entity.Spawner.AddItemToRemoveQueue(piece.Item)
    -- As in merge: attach only after the old end is gone.
    Entity.Spawner.AddItemToRemoveQueue(joint, function()
        busy[w] = nil
        if not Game.RoundStarted or not live(w.Item) or not live(far.Item) then return end
        attach(w, far)
        w.SetNodes(route)
        local back = math.min(entry.cost, spool - stock(w.Item))
        setStock(w.Item, stock(w.Item) + back)
        give(user, w.Item.Prefab, entry.cost - back)
        notify(far.Item)
        w.CreateNetworkEvent()
    end)
    report(user, "took back a joint", joint)
    reply(client, UNJOINT)
end

-- Cutting right next to an open cut widens that gap instead of starting another one.
local function widen(client, user, tool, w, near, points, pair, keep, total)
    local sub = w.Item.Submarine
    local kept, removed = split(points, keep)
    local p = kept[#kept]
    if not reachable(user, sub, p) then return BLOCKED end
    local taken = total - keep
    busy[w] = true
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], p + sub.HiddenSubPosition, sub, nil, nil, function(edge)
        if not ready(client, user) or not held(user, tool) or not installed(w, sub) or length(w) ~= total
            or not reachable(user, sub, p) or not w.IsConnectedTo(near.Item) or cuts[near.Item] ~= pair or #wiresOn(near) ~= 1 then
            busy[w] = nil
            Entity.Spawner.AddItemToRemoveQueue(edge)
            if client.InGame then reply(client, BLOCKED) end
            return
        end
        local far = w.OtherConnection(near)
        w.RemoveConnection(near.Item)
        attach(w, contact(edge, near.IsPower))
        w.SetNodes(kept)
        setStock(w.Item, keep)
        if near.Item == pair.left then
            for i = 2, #pair.middle do removed[#removed + 1] = pair.middle[i] end
            pair.middle, pair.left = removed, edge
        else
            local path = {}
            for i = 1, #pair.middle - 1 do path[#path + 1] = pair.middle[i] end
            for i = #removed, 1, -1 do path[#path + 1] = removed[i] end
            pair.middle, pair.right = path, edge
        end
        pair.cost = pair.cost + taken
        cuts[near.Item], cuts[edge] = nil, pair
        setStock(edge, pair.cost)
        local other = pair.left == edge and pair.right or pair.left
        if live(other) and other.Prefab.Identifier.Value == "vt_wireend" then setStock(other, pair.cost) end
        give(user, w.Item.Prefab, taken)
        Entity.Spawner.AddItemToRemoveQueue(near.Item, function()
            busy[w] = nil
            if not Game.RoundStarted or not live(w.Item) then return end
            notify(edge)
            if live(far.Item) then notify(far.Item) end
            w.CreateNetworkEvent()
        end)
        report(user, "cut", w.Item)
        snip(user, tool)
        reply(client, CUT, taken)
    end)
end

-- An open end or joint left without wires goes, and a joint left with one wire becomes an open end. An open end
-- that was half of a cut ends that cut.
local function dropEnds(items)
    for _, item in ipairs(items) do
        local id = live(item) and item.Prefab.Identifier.Value
        local w, c = ending(item)
        if id and ends[id] and not w then
            if cuts[item] then forget(cuts[item]) end
            Entity.Spawner.AddItemToRemoveQueue(item)
        elseif id and ends[id] and id ~= "vt_wireend" and #wiresOn(c) == 1 then
            unjoint(item)
        elseif id then
            notify(item)
        end
    end
end

-- A piece shorter than a cut does not stay behind: the cut takes it along. What is left of the wire ends in a new
-- open end, and an open end or joint left without wires on the other side goes as well.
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
            if keep == from then
                attach(rest, keep)
                attach(rest, pin)
            else
                attach(rest, pin)
                attach(rest, keep)
            end
            rest.SetNodes(route)
            setStock(piece, keep == from and start or total - finish)
            notify(keep.Item)
            notify(edge)
            rest.CreateNetworkEvent()
        end
        give(user, w.Item.Prefab, finish - start)
        local function cleanup()
            busy[w] = nil
            dropEnds(gone)
        end
        if edge and not keep then
            -- Keep the same wire in the device's DisconnectedWires set.
            attach(w, contact(edge, from.IsPower))
            w.SetNodes(route)
            setStock(w.Item, total - finish)
            notify(edge)
            w.CreateNetworkEvent()
            cleanup()
        else
            Entity.Spawner.AddItemToRemoveQueue(w.Item, cleanup)
        end
        report(user, "cut", w.Item)
        snip(user, tool)
        reply(client, CUT, finish - start)
    end
    if not point then return done() end
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], point + sub.HiddenSubPosition, sub, nil, nil, function(edge)
        if not keep then return done(edge) end
        Entity.Spawner.AddItemToSpawnQueue(w.Item.Prefab, point + sub.HiddenSubPosition, sub, nil, nil, function(piece) done(edge, piece) end)
    end)
end

local function cut(client, user, tool, w, pos, takeAll)
    local sub, a, b = w.Item.Submarine, w.Connections[1], w.Connections[2]
    local from, to = a or b, a and b
    local total = length(w)
    if busy[w] or not reachable(user, sub, pos) then return BLOCKED end
    local points = from and oriented(w, from) or nodes(w)
    local at = points and nearest(points, pos)
    if not at then return BLOCKED end
    if takeAll then
        if w.Length > spool or math.min(at, w.Length - at) > gap then return BLOCKED end
        return trim(client, user, tool, w, nil, 0, total, total)
    end
    if not from then return BLOCKED end
    -- An open end shows the cost of its gap in its condition, so a gap stays below one roll.
    for _, near in ipairs(to and {from, to} or {}) do
        local pair = cuts[near.Item]
        if pair and near.Item.Prefab.Identifier.Value == "vt_wireend" and #wiresOn(near) == 1 and pair.cost < spool - 1 then
            local points = oriented(w, w.OtherConnection(near))
            local at = points and nearest(points, pos)
            -- Measured against the exact length, as the client does for its hint.
            local rest = at and w.Length - at
            if rest and rest <= extend and rest >= 1 then
                local keep = math.floor(w.Length - math.min(rest, spool - 1 - pair.cost) + 0.5)
                if keep < gap then return trim(client, user, tool, w, nil, 0, total, total) end
                return widen(client, user, tool, w, near, points, pair, keep, total)
            end
        end
    end
    local take = gap
    local start = math.floor(at - take/2 + 0.5)
    local finish = start + take
    if start < gap then start = 0 end
    if total - finish < gap then finish = total end
    if start == 0 or finish == total then return trim(client, user, tool, w, points, start, finish, total) end
    local first, last = split(points, start)
    local middle
    middle, last = split(last, take)
    local p, q = first[#first], last[1]
    if not reachable(user, sub, p) or not reachable(user, sub, q) then return BLOCKED end
    local created = {}
    busy[w] = true
    local function abort(code)
        busy[w] = nil
        for _, item in ipairs(created) do Entity.Spawner.AddItemToRemoveQueue(item) end
        if client.InGame then reply(client, code) end
    end
    local function finish(newItem)
        local left, right = created[1], created[2]
        created[#created+1] = newItem
        if not ready(client, user) or not held(user, tool) or not installed(w, sub, true)
            or w.Connections[1] ~= a or w.Connections[2] ~= b or length(w) ~= total
            or not reachable(user, sub, p) or not reachable(user, sub, q) then return abort(BLOCKED) end
        local other = newItem.GetComponentString("Wire")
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
        setStock(lastWire.Item, total-start-take)
        local pair = {left=left, right=right, middle=middle, cost=take}
        cuts[left], cuts[right] = pair, pair
        setStock(left, take)
        setStock(right, take)
        give(user, w.Item.Prefab, take)
        if to then notify(to.Item) else notify(from.Item) end
        notify(left)
        notify(right)
        if to then notify(from.Item) end
        w.CreateNetworkEvent()
        other.CreateNetworkEvent()
        busy[w] = nil
        report(user, "cut", w.Item)
        snip(user, tool)
        reply(client, CUT, take)
    end
    -- Spawn events precede a panel event that refers to the new entities.
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], p + sub.HiddenSubPosition, sub, nil, nil, function(left)
        created[1] = left
        Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], q + sub.HiddenSubPosition, sub, nil, nil, function(right)
            created[2] = right
            Entity.Spawner.AddItemToSpawnQueue(w.Item.Prefab, p + sub.HiddenSubPosition, sub, nil, nil, finish)
        end)
    end)
end

-- The game hands a wire over from a panel only once its other end is free, and an end of ours cannot be freed in
-- a panel. Taken into the inventory, a wire comes off our end, up to one roll; a longer one has to be cut.
local function takeDown(client, user, item, edited)
    local w = item.GetComponentString("Wire")
    local device = user.SelectedItem
    local panel = device and device.GetComponentString("ConnectionPanel")
    if not w or not panel or item.ParentInventory or not item.HasTag("electricalwire") or busy[w] or w.Locked
        or not user.CanInteractWith(device) then return BLOCKED end
    local function ours(c) return c and ends[c.Item.Prefab.Identifier.Value] and c end
    local a, b = w.Connections[1], w.Connections[2]
    local pin = ours(a) or ours(b)
    local other = a
    if pin == a then other = b end
    if not pin or (other and other.Item ~= device) then return BLOCKED end
    if other then
        -- Pulled straight from the device: the panel edit that unplugs it arrives on its own and may fail the
        -- game's skill check, which leaves the wire in place.
        if not edited then pending[client] = {wire = w, time = Timer.GetTime() + 2} end
        return
    end
    local hanging = false
    for x in panel.DisconnectedWires do hanging = hanging or x == w end
    local taken = length(w)
    if not hanging or taken > spool then return BLOCKED end
    -- Whether a roll fits into a partial stack depends on its condition.
    setStock(item, taken)
    if not user.Inventory.IsAnySlotAvailable(item) then return BLOCKED end
    w.RemoveConnection(pin.Item)
    user.Inventory.TryPutItem(item, user, {InvSlotType.Any})
    report(user, "took down", item)
    reply(client, CUT, taken)
    dropEnds({pin.Item})
end

local function findItem(id)
    local i = Entity.FindEntityByID(id)
    if i and LuaUserData.IsTargetType(i, "Barotrauma.Item") and live(i) then return i end
end

-- Cutters work for as long as the client shows their progress. The cut happens when that time is up, if it still
-- can: the cutters are still in hand and the target is still there.
local function later(client, user, tool, action)
    Timer.Wait(function()
        if not client.InGame then return end
        if not ready(client, user) or not held(user, tool) or user.HasSelectedAnyItem then return reply(client, BLOCKED) end
        local result = action()
        if result then reply(client, result) end
    end, cutTime)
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
    if toolId == 0 then
        local result = target and takeDown(client, user, target)
        if result then reply(client, result) end
        return
    end
    local tool = findItem(toolId)
    if not held(user, tool) or tool.IsStuckInHandSlot then return end
    local cutting = tool.Prefab.Identifier.Value == "vt_wirecutters"
    if cutting then lastRequest[client] = now + cutTime / 1000 end
    local branch = tool.GetComponentString("Wire")
    if not cutting and (not branch or not loose(branch) or branch.Locked or not tool.HasTag("electricalwire")) then return end
    if target == tool and not cutting and not user.HasSelectedAnyItem then
        local x, y = msg.ReadSingle(), msg.ReadSingle()
        if not (math.abs(x) < 100000 and math.abs(y) < 100000) then return end
        local result = place(client, user, branch, Vector2(x, y))
        if result then reply(client, result) end
        return
    end
    if not target or not target.Submarine or user.HasSelectedAnyItem or tool.Condition <= 0
        or (user.Submarine and target.Submarine ~= user.Submarine) then return reply(client, BLOCKED) end
    local result
    if ends[target.Prefab.Identifier.Value] then
        local action = msg.ReadByte()
        if cutting then
            return later(client, user, tool, function()
                if not live(target) then return BLOCKED end
                return removeJoint(user, tool, target)
            end)
        elseif action == 3 then
            unplace(client, user, branch, target)
        elseif action == 5 then
            result = link(user, tool, branch, target, true)
        elseif action ~= 0 and (branch.Connections[1] or branch.Connections[2]) then
            return reply(client, BLOCKED)
        elseif action == 1 or action == 4 then
            if not cuts[target] then return reply(client, BLOCKED) end
            result = repair(user, tool, cuts[target], target, action == 4)
        elseif action == 2 then
            result = makeJoint(user, target)
        else
            result = link(user, tool, branch, target)
        end
    else
        local w = target.GetComponentString("Wire")
        if not cutting or not installed(w, target.Submarine, true) or not target.HasTag("electricalwire") or not target.IsInteractable(user) then return reply(client, BLOCKED) end
        local x, y = msg.ReadSingle(), msg.ReadSingle()
        if not (math.abs(x) < 100000 and math.abs(y) < 100000) then return end
        local whole = msg.ReadBoolean()
        return later(client, user, tool, function()
            if not live(target) or not installed(w, target.Submarine, true) then return BLOCKED end
            return cut(client, user, tool, w, Vector2(x, y), whole)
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
        pay(true)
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

-- A wire pulled into the inventory straight from a device comes off our end once this edit has unplugged it.
Hook.Patch("Traitormod.WireTakeDown", panelType, "ServerEventRead", function(_, args)
    local client = args["c"]
    local wait = pending[client]
    if not wait then return end
    pending[client] = nil
    local user = client.Character
    if Timer.GetTime() < wait.time and ready(client, user) and live(wait.wire.Item) then
        local result = takeDown(client, user, wait.wire.Item, true)
        if result then reply(client, result) end
    end
end, Hook.HookMethodType.After)

-- An installed wire longer than one roll gives the rest back when it is taken down.
Hook.Patch("Traitormod.WireRelease", "Barotrauma.Items.Components.Wire", "ClearConnections", function(w, args)
    local extra = surplus[w.Item]
    if not extra then return end
    surplus[w.Item] = nil
    if not Game.RoundStarted then return end
    local user = args["user"]
    if user and not user.Removed and user.Inventory and live(w.Item) then
        while extra > 0 do
            give(user, w.Item.Prefab, math.min(spool, extra))
            extra = extra - spool
        end
    end
end, Hook.HookMethodType.After)

-- A run too short to leave an end comes off with the roll, as in the game, and may leave a joint with one wire.
local function detach(w, user, pin)
    if not ends[pin.Item.Prefab.Identifier.Value] then return false end
    w.ClearConnections(user)
    dropEnds({pin.Item})
    return false
end

-- Putting the roll away mid-run leaves an open end at the last placed node instead of reeling the wire back in.
local function anchor(w, user)
    local pin = w.Connections[1] or w.Connections[2]
    if not Game.RoundStarted or not pin or (w.Connections[1] and w.Connections[2]) or not user or user.Removed
        or not user.Inventory or not w.Item.HasTag("electricalwire") or w.Locked then return false end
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
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs["vt_wireend"], kept[#kept] + sub.HiddenSubPosition, sub, nil, nil, function(edge)
        busy[w] = nil
        local pay = Game.RoundStarted and live(w.Item) and not user.Removed and (w.Connections[1] or w.Connections[2]) == pin
            and not (w.Connections[1] and w.Connections[2]) and payment(user, w.Item, math.max(1, math.floor(used + 0.5)))
        if not pay then
            Entity.Spawner.AddItemToRemoveQueue(edge)
            if live(w.Item) then
                w.ClearConnections(user)
                w.CreateNetworkEvent()
            end
            return
        end
        attach(w, contact(edge, pin.IsPower))
        -- A roll dropped on the floor stays queued for position updates, and sending one enables the body again.
        w.Item.PositionUpdateInterval = math.huge
        -- Moving the roll within the inventory resets its picker, so connecting it no longer takes it out of the inventory.
        local inventory = w.Item.ParentInventory
        if inventory then
            inventory.RemoveItem(w.Item)
            inventory.CreateNetworkEvent()
        end
        w.SetNodes(kept)
        pay(true)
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
    cuts, busy, lastRequest, edits, pending, placed = {}, {}, {}, {}, {}, {}
end)
Hook.Add("client.disconnected", "Traitormod.Wiring", function(client)
    lastRequest[client], pending[client] = nil, nil
end)
