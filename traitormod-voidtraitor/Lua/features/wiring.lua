if CLIENT then return end

local config = Traitormod.Config.Wiring
local spool = math.floor(config.SpoolMeters * 100 + 0.5)
local gap = math.floor(config.CutMeters * 100 + 0.5)
local net = "VoidTraitor_Wiring"
local componentEvent = LuaUserData.CreateStatic("Barotrauma.Item+ComponentStateEventData", true)
local cuts, busy, lastRequest = {}, {}, {}
local starts, surplus = {}, {}
local CONFIG, CUT, TAP, REPAIR, SHORT, BLOCKED = 0, 1, 2, 3, 4, 5
-- ServerLog.MessageType.Wiring
local LOG_WIRING = 5

local function reply(client, code, amount)
    local msg = Networking.Start(net)
    msg.WriteByte(code)
    msg.WriteUInt16(amount or 0)
    if code == CONFIG then msg.WriteUInt16(gap) end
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

local function give(user, prefab, length)
    if length > 0 then
        Entity.Spawner.AddItemToSpawnQueue(prefab, user.Inventory, prefab.Health * length / spool, nil, nil)
    end
end

-- The equipped roll becomes the installed wire. Never change the condition of one item inside a stack.
local function payment(user, roll, cost)
    local rest = stock(roll) - cost
    local extra = {}
    if rest < 0 then
        for item in user.Inventory.AllItems do
            if item ~= roll and item.Prefab == roll.Prefab and live(item) and item.Condition > 0 then
                local w = item.GetComponentString("Wire")
                if not w.Connections[1] and not w.Connections[2] then
                    extra[#extra + 1] = item
                    rest = rest + stock(item)
                    if rest >= 0 then break end
                end
            end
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

local function reachable(user, point)
    local pos = point + user.Submarine.HiddenSubPosition
    return distance(user.Position, pos) <= 150 and Submarine.CheckVisibility(user.SimPosition, pos * 0.01, true) == nil
end

local function installed(w, sub)
    if not w or not live(w.Item) or w.Item.Submarine ~= sub or w.Item.ParentInventory or w.Item.IsHidden
        or w.Hidden or w.HiddenInGame or w.Locked or not w.DropOnConnect or loose(w) then return false end
    local a, b = w.Connections[1], w.Connections[2]
    return live(a.Item) and live(b.Item) and a.Item.Submarine == sub and b.Item.Submarine == sub
        and a.Item ~= b.Item and not a.Item.IsHidden and not b.Item.IsHidden and a.IsPower == b.IsPower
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
    local a, b = start.Item.Position - offset, w.OtherConnection(start).Item.Position - offset
    if distance(p[1], a) + distance(p[#p], b) > distance(p[1], b) + distance(p[#p], a) then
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

local function ending(item)
    if not live(item) then return end
    for c in item.GetComponentString("ConnectionPanel").Connections do
        for w in c.Wires do return w, c end
    end
end

local function merge(a, left, b, right, middle)
    local from, to = a.OtherConnection(left), b.OtherConnection(right)
    if from.Item == to.Item or from.IsPower ~= to.IsPower then return false end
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
    attach(a, to)
    a.SetNodes(first)
    setStock(a.Item, length(a))
    surplus[b.Item] = nil
    -- The client has to release the old end before its new panel claims the same wire.
    busy[a] = true
    Entity.Spawner.AddItemToRemoveQueue(b.Item)
    if right ~= left then Entity.Spawner.AddItemToRemoveQueue(right.Item) end
    Entity.Spawner.AddItemToRemoveQueue(left.Item, function()
        busy[a] = nil
        if not Game.RoundStarted or not live(a.Item) then return end
        if live(to.Item) then notify(to.Item) end
        if live(from.Item) then notify(from.Item) end
        a.CreateNetworkEvent()
    end)
    return true
end

local function repair(user, roll, pair)
    local sub = user.Submarine
    local a, left = ending(pair.left)
    local b, right = ending(pair.right)
    if not installed(a, sub) or not installed(b, sub) or busy[a] or busy[b]
        or not reachable(user, pair.left.Position - sub.HiddenSubPosition)
        or not reachable(user, pair.right.Position - sub.HiddenSubPosition) then return BLOCKED end
    local pay = payment(user, roll, pair.cost)
    if not pay then return SHORT end
    if not merge(a, left, b, right, pair.middle) then return BLOCKED end
    cuts[pair.left], cuts[pair.right] = nil, nil
    pay(false)
    report(user, "repaired", a.Item)
    return REPAIR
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
    local extra = distance(route[#route], point)
    if extra > 0.01 then route[#route+1] = point end
    return route, math.max(1, math.floor(w.Length + extra + 0.5))
end

local function splice(client, user, tool, w, pos, cutting)
    local sub, from, to = user.Submarine, w.Connections[1], w.Connections[2]
    local points = oriented(w, from)
    local at = points and nearest(points, pos)
    local total = length(w)
    if not at or total < 17 or busy[w] then return BLOCKED end
    local take = cutting and math.min(gap, total-16) or 0
    local start = math.max(8, math.min(total-take-8, math.floor(at-take/2+0.5)))
    local first, last = split(points, start)
    local middle
    if cutting then middle, last = split(last, take) end
    local p, q = first[#first], last[1]
    if not reachable(user, p) or not reachable(user, q) then return BLOCKED end
    local branch = tool.GetComponentString("Wire")
    local pin = branch and (branch.Connections[1] or branch.Connections[2])
    if pin and (pin.IsPower ~= from.IsPower or pin.Item.Submarine ~= sub or pin == from or pin == to) then return BLOCKED end
    local id = cutting and "vt_wireend" or (from.IsPower and "vt_powerjoint" or "vt_signaljoint")
    local created = {}
    busy[w] = true
    local function abort(code)
        busy[w] = nil
        for _, item in ipairs(created) do Entity.Spawner.AddItemToRemoveQueue(item) end
        if client.InGame then reply(client, code) end
    end
    local function finish(newItem)
        local left, right = created[1], created[2] or created[1]
        created[#created+1] = newItem
        if not ready(client, user) or user.Submarine ~= sub or not held(user, tool) or not installed(w, sub)
            or w.Connections[1] ~= from or w.Connections[2] ~= to or length(w) ~= total
            or not reachable(user, p) or not reachable(user, q) then return abort(BLOCKED) end
        local route, pay
        if branch then
            if not loose(branch) or branch.Locked or (branch.Connections[1] or branch.Connections[2]) ~= pin then return abort(BLOCKED) end
            local cost
            route, cost = branchPath(branch, p)
            if not route then return abort(BLOCKED) end
            if cost > 0 then
                pay = payment(user, tool, cost)
                if not pay then return abort(SHORT) end
            end
        end
        local l, r = contact(left, from.IsPower), contact(right, to.IsPower)
        local other = newItem.GetComponentString("Wire")
        w.RemoveConnection(to.Item)
        attach(w, l)
        w.SetNodes(first)
        attach(other, r)
        attach(other, to)
        other.SetNodes(last)
        setStock(w.Item, start)
        setStock(newItem, total-start-take)
        if cutting then
            local pair = {left=left, right=right, middle=middle, cost=take}
            cuts[left], cuts[right] = pair, pair
            setStock(left, take)
            setStock(right, take)
            give(user, w.Item.Prefab, take)
        else
            attach(branch, l)
            branch.SetNodes(route)
            if pay then
                starts[branch] = nil
                pay(true)
            else
                starts[branch] = {a=w, b=other, pin=l}
            end
        end
        notify(to.Item)
        notify(left)
        if left ~= right then notify(right) end
        notify(from.Item)
        w.CreateNetworkEvent()
        other.CreateNetworkEvent()
        if branch then branch.CreateNetworkEvent() end
        busy[w] = nil
        report(user, cutting and "cut" or "tapped", w.Item)
        reply(client, cutting and CUT or TAP, take)
    end
    local function spawnWire()
        Entity.Spawner.AddItemToSpawnQueue(w.Item.Prefab, p + sub.HiddenSubPosition, sub, nil, nil, finish)
    end
    -- Spawn events precede a panel event that refers to the new entities.
    Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs[id], p + sub.HiddenSubPosition, sub, nil, nil, function(left)
        created[1] = left
        if not cutting then return spawnWire() end
        Entity.Spawner.AddItemToSpawnQueue(ItemPrefab.Prefabs[id], q + sub.HiddenSubPosition, sub, nil, nil, function(right)
            created[2] = right
            spawnWire()
        end)
    end)
end

local function findItem(id)
    local i = Entity.FindEntityByID(id)
    if i and LuaUserData.IsTargetType(i, "Barotrauma.Item") and live(i) then return i end
end

Networking.Receive(net, function(msg, client)
    local user = client.Character
    if not ready(client, user) then return end
    local now = Timer.GetTime()
    if now < (lastRequest[client] or 0) then return end
    lastRequest[client] = now + 0.25
    local tool = findItem(msg.ReadUInt16())
    if not held(user, tool) or tool.IsStuckInHandSlot then return end
    local cutting = tool.Prefab.Identifier.Value == "vt_wirecutters"
    local branch = tool.GetComponentString("Wire")
    if not cutting and (not branch or not loose(branch) or branch.Locked or not tool.HasTag("electricalwire")) then return end
    local id = msg.ReadUInt16()
    if id == 0 then return reply(client, CONFIG, spool) end
    local target = findItem(id)
    if not target or not user.Submarine or user.HasSelectedAnyItem or tool.Condition <= 0 or target.Submarine ~= user.Submarine then return end
    local result
    if cuts[target] and branch and not branch.Connections[1] and not branch.Connections[2] then
        result = repair(user, tool, cuts[target])
    else
        local w = target.GetComponentString("Wire")
        if not installed(w, user.Submarine) or not target.HasTag("electricalwire") or not target.IsInteractable(user) then return reply(client, BLOCKED) end
        local x, y = msg.ReadSingle(), msg.ReadSingle()
        if not (math.abs(x) < 100000 and math.abs(y) < 100000) then return end
        result = splice(client, user, tool, w, Vector2(x, y), cutting)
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
        starts[w] = nil
        pay(true)
    else
        w.ClearConnections()
        w.UpdateSections()
        w.CreateNetworkEvent()
        user.Inventory.TryPutItem(w.Item, user, {InvSlotType.Any}, true)
        reply(client, SHORT)
    end
end, Hook.HookMethodType.After)

-- Cancelling a run started on a cable must not leave an unused junction.
Hook.Patch("Traitormod.WireRelease", "Barotrauma.Items.Components.Wire", "ClearConnections", function(w, args)
    local tap, extra = starts[w], surplus[w.Item]
    if not tap and not extra then return end
    starts[w], surplus[w.Item] = nil, nil
    if not Game.RoundStarted then return end
    local user = args["user"]
    if extra and user and not user.Removed and user.Inventory and live(w.Item) then
        while extra > 0 do
            give(user, w.Item.Prefab, math.min(spool, extra))
            extra = extra - spool
        end
    end
    if tap and live(tap.pin.Item) then
        local sub = tap.pin.Item.Submarine
        if not installed(tap.a, sub) or not installed(tap.b, sub) then return end
        local count = 0
        for link in tap.pin.Wires do
            if link ~= tap.a and link ~= tap.b then return end
            count = count + 1
        end
        if count == 2 then merge(tap.a, tap.pin, tap.b, tap.pin) end
    end
end, Hook.HookMethodType.After)

Hook.Add("roundEnd", "Traitormod.Wiring", function()
    starts, surplus = {}, {}
    cuts, busy, lastRequest, edits = {}, {}, {}, {}
end)
Hook.Add("client.disconnected", "Traitormod.Wiring", function(client)
    lastRequest[client] = nil
end)
