-- Wiring in the sub editor, where there is no server: the choices client/wiring.lua offers are carried out here at once,
-- by the rules of the round (server features/wiring.lua), without rolls, lengths or other players, and the cutters are
-- kept at hand. Loaded by wiring.lua only in the sub editor.
local codes = ...
local LINK, BLOCKED, LIMIT, JOINT, UNJOINT = codes.LINK, codes.BLOCKED, codes.LIMIT, codes.JOINT, codes.UNJOINT
local HOLDER = "vt_wireend"
local meets = {vt_powerjoint = true, vt_signaljoint = true, vt_powersplice = true, vt_signalsplice = true}
local splices = {vt_powersplice = true, vt_signalsplice = true}
-- The server's default of config.Wiring.SignalJoints, which the editor cannot ask for.
local SIGNAL_JOINTS = 32
local wireType = "Barotrauma.Items.Components.Wire"
local wireClass = LuaUserData.CreateStatic(wireType)
local mapEntity = LuaUserData.CreateStatic("Barotrauma.MapEntity")
local Editor = {gap = Submarine.GridSize.X}
local placed, leaving, pending = {}, {}, {}
local applying = false

local function live(item) return item ~= nil and not item.Removed end

local function nodes(w)
    local points = {}
    for p in w.GetNodes() do points[#points+1] = p end
    return points
end

local function distance(a, b)
    local x, y = a.X - b.X, a.Y - b.Y
    return math.sqrt(x*x + y*y)
end

local function loose(w) return w.Connections[1] == nil or w.Connections[2] == nil end
local function pinOf(w) return w.Connections[1] or w.Connections[2] end
local function slotOf(w, pin) return w.Connections[1] == pin and 1 or 2 end

local function wiresOn(item)
    local list, pin = {}, nil
    for c in item.GetComponentString("ConnectionPanel").Connections do
        for w in c.Wires do list[#list + 1], pin = w, c end
    end
    return list, pin
end

local function contact(item, power)
    for c in item.GetComponentString("ConnectionPanel").Connections do
        if c.IsPower == power then return c end
    end
end

local function onlyPin(item)
    for c in item.GetComponentString("ConnectionPanel").Connections do return c end
end

local function sameColor(a, b)
    local c, d = a.SpriteColor, b.SpriteColor
    return a.Prefab == b.Prefab and c.R == d.R and c.G == d.G and c.B == d.B and c.A == d.A
end

-- As on the server: power or a signal (false), or nil for a wire plugged into nothing.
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

-- With a network event asked for, the game also marks a wire held with one end connected as being run (Wire.Connect).
local function put(w, slot, pin)
    w.Connect(pin, slot - 1, false, true)
    pin.ConnectWire(w)
end

-- The body of a wire that is not plugged in at both ends would show it as a roll.
local function hang(w)
    if w.Item.body then w.Item.body.Enabled = false end
    w.IsActive = false
end

local function release(w)
    local inventory = w.Item.ParentInventory
    if inventory then inventory.RemoveItem(w.Item) end
    hang(w)
end

-- position is in the boat's frame, as Item.Position; wire nodes leave out the boat's hidden offset.
local function spawn(id, position, sub)
    return Item.__new(ItemPrefab.Prefabs[id], position, sub)
end

local function remove(item)
    if live(item) then item.Remove() end
end

local function reverse(p)
    for i = 1, math.floor(#p / 2) do p[i], p[#p+1-i] = p[#p+1-i], p[i] end
    return p
end

-- The points of a wire from one slot to the other: its first node is at the first slot, its last at the second.
local function course(w, slot)
    local p = nodes(w)
    p[2] = p[2] or p[1]
    return slot == 2 and reverse(p) or p
end

local function lay(w, slot, points)
    w.SetNodes(slot == 1 and points or reverse(points))
end

local function nearest(points, pos)
    local best, along, total = 12, nil, 0
    for i = 2, #points do
        local a, b = points[i-1], points[i]
        local d = distance(a, b)
        if d > 0 then
            local t = math.max(0, math.min(1, ((pos.X-a.X)*(b.X-a.X) + (pos.Y-a.Y)*(b.Y-a.Y)) / (d*d)))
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
    return left, right
end

-- The nodes of a run from where it starts to a point, and its length.
local function branchPath(w, point)
    local pin = pinOf(w)
    local route = nodes(w)
    if #route == 0 or #route >= 255 then return end
    if slotOf(w, pin) == 2 then reverse(route) end
    if #route < 2 or distance(route[#route], point) > 0.01 then route[#route+1] = point end
    local total = 0
    for i = 2, #route do total = total + distance(route[i-1], route[i]) end
    return route, total
end

local function reaches(pin, roll, item)
    if pin.Item == item then return true end
    if pin.Item.Prefab.Identifier.Value ~= HOLDER then return false end
    for x in pin.Wires do
        local far = x ~= roll and sameColor(x.Item, roll.Item) and x.OtherConnection(pin)
        if far and far.Item == item then return true end
    end
    return false
end

local function signalGroupFull(queue)
    local seen, count = {}, 0
    while #queue > 0 do
        local c = table.remove(queue)
        if not seen[c] and c.Item.GetComponentString("PowerTransfer") then
            seen[c] = true
            count = count + 1
            if count >= SIGNAL_JOINTS then return true end
            for r in c.Recipients do queue[#queue+1] = r end
        end
    end
    return false
end

-- The wires of an item that goes keep their ends there, free. The game would delete one whose other end is free too
-- (ConnectionPanel.RemoveComponentSpecific).
local function unplugAll(item)
    for _, w in ipairs(wiresOn(item)) do w.RemoveConnection(item) end
end

local function takeOut(item)
    unplugAll(item)
    remove(item)
end

-- Wires meet in a new joint or sleeve: members are {w = wire, slot = the slot that goes there}, each free there or on the
-- old item, which goes.
local function junction(sub, point, power, members, old, sleeve)
    local id = sleeve and (power and "vt_powersplice" or "vt_signalsplice") or (power and "vt_powerjoint" or "vt_signaljoint")
    local joint = spawn(id, point + sub.HiddenSubPosition, sub)
    local pin = contact(joint, power)
    for _, m in ipairs(members) do
        local c = m.w.Connections[m.slot]
        if c then m.w.RemoveConnection(c.Item) end
        put(m.w, m.slot, pin)
    end
    if old then remove(old) end
    return joint, pin
end

-- Two wires that meet end to end become one, a taking over the run of b, or meet in a sleeve if their colours differ.
local function fuse(a, b, old, power)
    local sub, first, last = a.w.Item.Submarine, course(a.w, 3 - a.slot), course(b.w, b.slot)
    local near, far = a.w.Connections[3 - a.slot], b.w.Connections[3 - b.slot]
    local queue = {near}
    queue[#queue + 1] = far
    local whole = #first + #last <= 256 and not (near and far and near.Item == far.Item)
        and (sameColor(a.w.Item, b.w.Item) or (not power and signalGroupFull(queue)))
    if not whole then return junction(sub, first[#first], power, {b, a}, old, true) end
    first[#first] = nil
    for _, p in ipairs(last) do first[#first+1] = p end
    if old then
        a.w.RemoveConnection(old)
        b.w.RemoveConnection(old)
        remove(old)
    end
    if far then b.w.RemoveConnection(far.Item) end
    remove(b.w.Item)
    if far then put(a.w, a.slot, far) end
    lay(a.w, 3 - a.slot, first)
    a.w.IsActive = false
end

-- As on the server: the holder of a run and a sleeve go by themselves, a joint stays until it is taken away.
local function settle(item)
    local id = live(item) and item.Prefab.Identifier.Value
    if id ~= HOLDER and not splices[id] then return end
    local list, pin = wiresOn(item)
    for _, w in ipairs(list) do
        if w.Item.ParentInventory then return end
    end
    if #list < 2 then return takeOut(item) end
    local members = {}
    for i, w in ipairs(list) do members[i] = {w = w, slot = slotOf(w, pin)} end
    if splices[id] then
        if #list >= 3 then junction(item.Submarine, item.Position - item.Submarine.HiddenSubPosition, pin.IsPower, members, item, false) end
        return
    end
    local power = kind(list[1])
    if power == nil then power = kind(list[2]) end
    if power == nil then power = pin.IsPower end
    fuse(members[2], members[1], item, power)
end

-- A run from pin ends: the wire goes from the hand to the wall along its route.
local function finish(w, pin, route)
    release(w)
    lay(w, slotOf(w, pin), route)
end

-- A free wire starts from a sleeve or joint; a wire already run from somewhere finishes on it.
local function link(w, target)
    local sub, point = target.Submarine, target.Position - target.Submarine.HiddenSubPosition
    local pin, c = pinOf(w), onlyPin(target)
    local list = wiresOn(target)
    if #list >= c.MaxWires or (pin and pin.Item == target) or mismatched(kind(w), c.IsPower) then return BLOCKED end
    for _, x in ipairs(list) do
        local far = x.OtherConnection(c)
        if pin and far and reaches(pin, w, far.Item) then return BLOCKED end
    end
    if not pin then
        put(w, 1, c)
        w.SetNodes({point})
        return LINK
    end
    if pin.Item.Submarine ~= sub then return BLOCKED end
    if not c.IsPower and signalGroupFull({pin, c}) then return LIMIT end
    local route = branchPath(w, point)
    if not route then return BLOCKED end
    put(w, 3 - slotOf(w, pin), c)
    finish(w, pin, route)
    settle(pin.Item)
    settle(target)
    return LINK
end

local function tipAt(w, point)
    local p = course(w, 1)
    for slot, at in ipairs(#p > 1 and {p[1], p[#p]} or {}) do
        if not w.Connections[slot] and distance(at, point) < 2 then return {w = w, slot = slot} end
    end
    return nil
end

local function together(sub, point, power)
    local group = {}
    for item in Item.ItemList do
        local w = item.Submarine == sub and live(item) and not item.ParentInventory and item.HasTag("electricalwire") and item.GetComponentString("Wire")
        if w and loose(w) and not mismatched(kind(w), power) then group[#group + 1] = tipAt(w, point) end
    end
    return group
end

local function fars(group)
    local queue = {}
    for _, tip in ipairs(group) do queue[#queue + 1] = tip.w.Connections[3 - tip.slot] end
    return queue
end

-- A free wire makes a joint on the free ends at a point and runs on from it. Several ends lying together are only joined.
local function makeJoint(w, group, point, power, old)
    local sub = group[1].w.Item.Submarine
    if not power and signalGroupFull(fars(group)) then return LIMIT end
    local joint, slot = junction(sub, point, power, group, old, false)
    if #group > 1 then return JOINT end
    put(w, 1, slot)
    w.SetNodes({point})
    placed[joint] = {roll = w, count = 1}
    return JOINT, joint.ID
end

-- A wire in hand at a free end: a free one starts there, joined to it by a holder for as long as the run lasts, one
-- already run from somewhere finishes there, and with a joint asked for it makes one, of all the ends lying there.
local function linkEnd(w, x, point, joint, power)
    local sub, pin, tip = x.Item.Submarine, pinOf(w), tipAt(x, point)
    if not tip then return BLOCKED end
    local own = kind(x)
    if own ~= nil then power = own end
    local group = joint and together(sub, point, power) or {tip}
    if #group > 5 then return BLOCKED end
    if not pin then
        if joint then return makeJoint(w, group, point, power) end
        local slot = contact(spawn(HOLDER, point + sub.HiddenSubPosition, sub), power)
        put(x, tip.slot, slot)
        put(w, 1, slot)
        w.SetNodes({point})
        return LINK
    end
    if pin.Item.Submarine ~= sub then return BLOCKED end
    local holder = pin.Item
    if joint and holder.Prefab.Identifier.Value == HOLDER and distance(holder.Position - sub.HiddenSubPosition, point) < 2 then
        if #nodes(w) > 1 or #group > 4 then return BLOCKED end
        w.RemoveConnection(holder)
        w.SetNodes({})
        local list, c = wiresOn(holder)
        for _, y in ipairs(list) do table.insert(group, 1, {w = y, slot = slotOf(y, c)}) end
        return makeJoint(w, group, point, power, holder)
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
    local route = branchPath(w, point)
    if not route then return BLOCKED end
    if joint then
        local _, slot = junction(sub, point, power, group, nil, false)
        put(w, 3 - slotOf(w, pin), slot)
        finish(w, pin, route)
    else
        finish(w, pin, route)
        fuse({w = w, slot = 3 - slotOf(w, pin)}, tip, nil, power)
    end
    settle(holder)
    return LINK
end

-- A joint placed in the middle of a run ends the run there, and the wire in hand keeps going from the joint. Without a
-- kind of joint the run just ends there, its end free.
local function place(w, point, power)
    local pin = pinOf(w)
    if not pin or not loose(w) then return BLOCKED end
    local sub, own = pin.Item.Submarine, kind(w)
    if power ~= nil and own ~= nil then power = own end
    if power == false and signalGroupFull({pin}) then return LIMIT end
    local route, cost = branchPath(w, point)
    if not route then return BLOCKED end
    if power == nil then
        finish(w, pin, route)
        settle(pin.Item)
        return
    end
    local position = point + sub.HiddenSubPosition
    local joint = spawn(power and "vt_powerjoint" or "vt_signaljoint", position, sub)
    local piece = spawn(w.Item.Prefab.Identifier.Value, position, sub)
    local c, run = contact(joint, power), piece.GetComponentString("Wire")
    piece.SpriteColor = w.Item.SpriteColor
    w.RemoveConnection(pin.Item)
    put(run, 1, pin)
    put(run, 2, c)
    run.SetNodes(route)
    put(w, 1, c)
    w.SetNodes({point})
    placed[joint] = {roll = w, piece = run, cost = cost}
    settle(pin.Item)
    return JOINT, joint.ID
end

-- A placed joint gives its piece back to the wire in hand, which goes on from where the piece began. A piece that has
-- become one wire with the wire it began on is cut off it again there, and a holder joins the two as before.
local function unplace(w, joint, pin, entry)
    local piece = entry.piece
    if #wiresOn(joint) ~= 2 or not live(piece.Item) or not piece.IsConnectedTo(joint) or piece.Length < entry.cost - 2 then return end
    local slot = slotOf(piece, pin)
    local path, far = course(piece, slot), piece.Connections[3 - slot]
    local merged = piece.Length > entry.cost + 2
    if not merged and not far then return end
    local taken, rest = split(path, entry.cost)
    local route = {}
    for i = #taken, 2, -1 do route[#route + 1] = taken[i] end
    placed[joint] = nil
    w.RemoveConnection(joint)
    piece.RemoveConnection(joint)
    if merged then
        local sub = joint.Submarine
        local start = contact(spawn(HOLDER, route[1] + sub.HiddenSubPosition, sub), pin.IsPower)
        put(piece, slot, start)
        lay(piece, slot, rest)
        put(w, 1, start)
    else
        piece.RemoveConnection(far.Item)
        put(w, 1, far)
        remove(piece.Item)
    end
    w.SetNodes(route)
    remove(joint)
    return UNJOINT
end

-- The right button at the very start of a run takes back the joint the wire has just placed, made or cut in.
local function undo(w, joint)
    local pin = pinOf(w)
    local entry = placed[joint]
    if not pin or pin.Item ~= joint or not entry or entry.roll ~= w or #nodes(w) > 1 then return end
    if entry.piece then return unplace(w, joint, pin, entry) end
    local tapped, list = entry.tapped, wiresOn(joint)
    if #list ~= (tapped and 3 or entry.count + 1) then return end
    for _, x in ipairs(list) do
        if x ~= w and tapped and x ~= tapped[1] and x ~= tapped[2] then return end
    end
    placed[joint] = nil
    w.RemoveConnection(joint)
    w.SetNodes({})
    if tapped then
        -- The wire is the one it was, with the nodes it had: joined end to end it would keep one where it was cut.
        local wire, rest = tapped[1], tapped[2]
        local far = rest.Connections[2]
        unplugAll(joint)
        if far then rest.RemoveConnection(far.Item) end
        remove(rest.Item)
        remove(joint)
        if far then put(wire, 2, far) end
        wire.SetNodes(entry.points)
        hang(wire)
    else
        takeOut(joint)
    end
    return UNJOINT
end

-- A wire in hand cuts a joint into an installed wire and runs on from it, or finishes there.
local function tap(roll, w, pos, power)
    local sub, a, b = w.Item.Submarine, w.Connections[1], w.Connections[2]
    local pin = pinOf(roll)
    if not sub or not loose(roll) or (pin and (mismatched(kind(roll), kind(w)) or pin.Item.Submarine ~= sub
        or w.IsConnectedTo(pin.Item) or (a and reaches(pin, roll, a.Item)) or (b and reaches(pin, roll, b.Item)))) then return BLOCKED end
    local own = kind(w)
    if own == nil then own = kind(roll) end
    if own ~= nil then power = own end
    local points = course(w, 1)
    local at, total = nearest(points, pos)
    if not at or total < 2 * Editor.gap then return BLOCKED end
    local first, last = split(points, math.max(Editor.gap, math.min(at, total - Editor.gap)))
    local point = first[#first]
    local queue = fars({{w = w, slot = 1}, {w = w, slot = 2}})
    queue[#queue + 1] = pin
    if not power and signalGroupFull(queue) then return LIMIT end
    local route
    if pin then
        route = branchPath(roll, point)
        if not route then return BLOCKED end
    end
    local position = point + sub.HiddenSubPosition
    local joint = spawn(power and "vt_powerjoint" or "vt_signaljoint", position, sub)
    local piece = spawn(w.Item.Prefab.Identifier.Value, position, sub)
    local c, rest = contact(joint, power), piece.GetComponentString("Wire")
    piece.SpriteColor = w.Item.SpriteColor
    hang(rest)
    if b then w.RemoveConnection(b.Item) end
    put(rest, 1, c)
    if b then put(rest, 2, b) end
    put(w, 2, c)
    w.SetNodes(first)
    rest.SetNodes(last)
    if not pin then
        put(roll, 1, c)
        roll.SetNodes({point})
        placed[joint] = {roll = roll, tapped = {w, rest}, points = points}
        return JOINT, joint.ID
    end
    put(roll, 3 - slotOf(roll, pin), c)
    finish(roll, pin, route)
    settle(pin.Item)
    return LINK
end

-- A panel keeps a wire unplugged in it hanging there and sparking; one cut off there no longer does.
local function unhook(w, point)
    local sub = w.Item.Submarine
    for item in Item.ItemList do
        local panel = item.Submarine == sub and item.GetComponentString("ConnectionPanel")
        if panel and panel.DisconnectedWires.Contains(w) and distance(item.Position - sub.HiddenSubPosition, point) < 100 then
            panel.DisconnectedWires.Remove(w)
        end
    end
end

-- Cutters take the piece between two places on a wire, and what is left keeps free ends there. As in the round, a wire
-- goes whole only when it is plugged into nothing.
local function cut(w, here, there, whole)
    local sub, a, b = w.Item.Submarine, w.Connections[1], w.Connections[2]
    local points = course(w, 1)
    local from, total = nearest(points, here)
    local to = nearest(points, there)
    if not from or not to then return BLOCKED end
    local s, e = math.min(from, to), math.max(from, to)
    if whole or s < 1 then s = 0 end
    if whole or e > total - 1 then e = total end
    if s == 0 and e == total then
        if a or b then return BLOCKED end
        remove(w.Item)
        return
    end
    local first, rest = split(points, s)
    local last = select(2, split(rest, e - s))
    if s == 0 or e == total then
        local slot = s == 0 and 1 or 2
        local c = w.Connections[slot]
        if c then w.RemoveConnection(c.Item) else unhook(w, course(w, slot)[1]) end
        w.SetNodes(slot == 1 and last or first)
        hang(w)
        if c then settle(c.Item) end
        return
    end
    local piece = spawn(w.Item.Prefab.Identifier.Value, first[#first] + sub.HiddenSubPosition, sub)
    local other = piece.GetComponentString("Wire")
    piece.SpriteColor = w.Item.SpriteColor
    -- A wire hanging from a panel stays the piece on that side, so the new one takes the side that is plugged in.
    local moved, slot = b, 2
    if a and not b then moved, slot = a, 1 end
    if moved then
        w.RemoveConnection(moved.Item)
        put(other, slot, moved)
    else
        unhook(w, points[#points])
    end
    w.SetNodes(slot == 2 and first or last)
    other.SetNodes(slot == 2 and last or first)
    hang(w)
    hang(other)
end

-- Delete takes a joint or sleeve out, its wires keep their ends there; a wire goes whole.
local function removeTarget(item)
    local id = item.Prefab.Identifier.Value
    if meets[id] then
        takeOut(item)
        return UNJOINT, splices[id] and 1 or 0
    end
    local w = item.GetComponentString("Wire")
    local a, b = w.Connections[1], w.Connections[2]
    remove(item)
    if a then settle(a.Item) end
    if b then settle(b.Item) end
end

local function dispatch(tool, choice)
    if choice.remove or choice.removeJoint then return removeTarget(choice.item) end
    local w, target = tool.GetComponentString("Wire"), choice.item
    if not w then
        return cut(target.GetComponentString("Wire"), choice.spot or choice.point, choice.edge or choice.point, choice.takeAll)
    end
    if choice.place then return place(w, choice.point, choice.power) end
    if choice.undo then return undo(w, target) end
    if meets[target.Prefab.Identifier.Value] then return link(w, target) end
    if choice.free then return linkEnd(w, target.GetComponentString("Wire"), choice.point, choice.alt, choice.power) end
    return tap(w, target.GetComponentString("Wire"), choice.spot or choice.point, choice.power)
end

-- The changes the editor makes itself are left alone by the patches below; the flag is cleared before the error goes on.
local function apart(action, ...)
    applying = true
    local ok, code, amount = pcall(action, ...)
    applying = false
    if not ok then error(code, 0) end
    return code, amount
end

function Editor.apply(tool, choice) return apart(dispatch, tool, choice) end

-- With an empty hand no run is under way, so a holder still there is one a boat was saved with.
function Editor.clean(item) apart(settle, item) end

local function spotOf(joint) return joint.Position - joint.Submarine.HiddenSubPosition end

-- The node a wire has at one of its slots, counted from 0 as the game does.
local function endNode(w, slot)
    local p = nodes(w)
    local index = slot == 1 and 1 or #p
    return index - 1, p[index]
end

-- The wires of a joint or sleeve end on it, wherever it is moved. A selected one the game may still be moving itself.
local function align(joint, selected)
    for _, w in ipairs(wiresOn(joint)) do
        local index, at = endNode(w, w.Connections[1] and w.Connections[1].Item == joint and 1 or 2)
        if at and (selected or not w.Item.IsSelected) then w.MoveNode(index, spotOf(joint) - at) end
    end
end

-- When an item is moved, the game takes along the wire ends inside its outline, looking at the first node of a wire
-- first. That is the wrong end if a joint is hidden behind the device the wire comes from.
local panelType = "Barotrauma.Items.Components.ConnectionPanel"
local resting
Hook.Patch("VoidTraitor.WireEditorRest", panelType, "MoveConnectedWires", function(panel)
    resting = {}
    for _, w in ipairs(wiresOn(panel.Item)) do
        for slot = 1, 2 do
            local c = w.Connections[slot]
            if c and c.Item ~= panel.Item and meets[c.Item.Prefab.Identifier.Value] then
                local _, at = endNode(w, slot)
                if at then resting[#resting + 1] = {wire = w, slot = slot, at = at} end
            end
        end
    end
end, Hook.HookMethodType.Before)

Hook.Patch("VoidTraitor.WireEditorMove", panelType, "MoveConnectedWires", function(panel, args)
    local amount = args["amount"]
    for _, rest in ipairs(resting) do
        local index, at = endNode(rest.wire, rest.slot)
        if distance(at, rest.at) > 0 then
            rest.wire.MoveNode(index, amount * -1)
            index = endNode(rest.wire, 3 - rest.slot)
            rest.wire.MoveNode(index, amount)
        end
    end
    if meets[panel.Item.Prefab.Identifier.Value] then align(panel.Item) end
end, Hook.HookMethodType.After)

local function jointAt(cursor, items)
    local best, joint = 12, nil
    for item in items do
        if meets[item.Prefab.Identifier.Value] and live(item) and not item.IsHidden and item.Submarine then
            local d = distance(cursor, item.WorldPosition)
            if d < best then best, joint = d, item end
        end
    end
    return joint
end

-- At a joint or sleeve the game would take the end of one wire off it, by the mouse or an arrow key. There it is the
-- joint that moves, with all its wires. Returns whether the game is to leave the wires alone in this update.
local grabbed
function Editor.steer()
    local cursor = Game.SubEditorScreen.Cam.ScreenToWorld(PlayerInput.MousePosition)
    local held = PlayerInput.PrimaryMouseButtonHeld()
    if grabbed and not (held and live(grabbed.joint)) then
        -- A click that moved nothing selects a wire, as in the game.
        local moved = grabbed.moved
        grabbed = nil
        return moved
    end
    if not grabbed then
        if GUI.MouseOn or wireClass.DraggingWire or PlayerInput.IsCtrlDown() then return false end
        local nudge = mapEntity.GetNudgeAmount(false)
        local nudged = nudge.X ~= 0 or nudge.Y ~= 0
        local joint
        if nudged or PlayerInput.PrimaryMouseButtonDown() then
            joint = jointAt(cursor, Item.ItemList)
        elseif held then
            -- Pressed elsewhere, the button takes hold of the selected wire once the cursor comes to its end.
            local ends = {}
            for entity in mapEntity.SelectedList do
                local w = LuaUserData.IsTargetType(entity, "Barotrauma.Item") and entity.GetComponentString("Wire")
                for slot = 1, w and 2 or 0 do
                    if w.Connections[slot] then ends[#ends + 1] = w.Connections[slot].Item end
                end
            end
            local index = 0
            joint = jointAt(cursor, function() index = index + 1 return ends[index] end)
        end
        if not joint then return false end
        if nudged then
            joint.Move(nudge, false)
            align(joint, true)
            return true
        end
        grabbed = {joint = joint, from = cursor}
    end
    Character.Controlled.DisableInteract = true
    Character.Controlled.ClearInputs()
    local joint, free = grabbed.joint, PlayerInput.IsShiftDown()
    -- As far as the game lets the cursor go before it starts to drag a node, and on the same half grid.
    if not grabbed.moved and not free and distance(cursor, grabbed.from) < 11 then return true end
    grabbed.moved = true
    local at = cursor - joint.Submarine.Position - joint.Submarine.HiddenSubPosition
    if not free then
        local step = Submarine.GridSize.X / 2
        at = Vector2(math.floor(at.X / step + 0.5) * step, math.floor(at.Y / step + 0.5) * step)
    end
    local off = at - spotOf(joint)
    if math.abs(off.X) >= 1 or math.abs(off.Y) >= 1 then
        joint.Move(off, false)
        align(joint, true)
    end
    return true
end

-- Wiring mode gives a screwdriver for the panels; the cutters wait in the first pocket and trade places with it in the
-- right hand. The left hand is the editor's: picking a wire there removes whatever it held (SubEditorScreen.SelectWire).
local swaps = {vt_wirecutters = "screwdriver", screwdriver = "vt_wirecutters"}
local function carried(user, id)
    for item in user.Inventory.AllItems do
        if item.Prefab.Identifier.Value == id then return item end
    end
end

-- After a double click the game still lets go of the item over its pocket (Inventory.UpdateDragging). With the other tool
-- in there by then it would trade them back, so they trade in the next update.
local asked
Hook.Patch("VoidTraitor.WireEditorTools", "Barotrauma.CharacterInventory", "QuickUseItem", function(_, args)
    local user, item = Character.Controlled, args["item"]
    if not swaps[item.Prefab.Identifier.Value] or not Game.IsSubEditor or not Game.SubEditorScreen.WiringMode or not user or item.ParentInventory ~= user.Inventory then return end
    args.PreventExecution = true
    asked = item
end, Hook.HookMethodType.Before)

local function trade(user, item)
    local inventory = user.Inventory
    local right = inventory.FindLimbSlot(InvSlotType.RightHand)
    if inventory.GetItemAt(right) == item then item = carried(user, swaps[item.Prefab.Identifier.Value]) end
    if not item then return end
    -- A wire in hand leads, so cutters asked for next to it could not cut.
    local held = inventory.GetItemInLimbSlot(InvSlotType.LeftHand)
    if item.Prefab.Identifier.Value == "vt_wirecutters" and held and held.HasTag("electricalwire") then
        held.Drop(nil)
        held.Remove()
    end
    inventory.TryPutItem(item, right, true, false, user)
end

-- What the editor itself takes away (a deleted wire, a wire dropped from the hand) leaves holders and sleeves as the
-- round would, once the editor's own removal is over.
function Editor.update()
    local user, item = Character.Controlled, asked
    asked = nil
    if user and user.Inventory and Game.SubEditorScreen.WiringMode then
        if live(item) and item.ParentInventory == user.Inventory then trade(user, item) end
        if not carried(user, "vt_wirecutters") then
            user.Inventory.TryPutItem(Item.__new(ItemPrefab.Prefabs["vt_wirecutters"], Vector2.Zero, nil), nil, {InvSlotType.Any})
        end
    end
    if #pending == 0 then return end
    local work = pending
    pending = {}
    for _, item in ipairs(work) do apart(settle, item) end
end

local function editing() return not applying and not Submarine.Unloading and Game.IsSubEditor end

Hook.Patch("VoidTraitor.WireEditorLeave", wireType, "ClearConnections", function(w)
    if not editing() then return end
    local items = {}
    for i = 1, 2 do
        local c = w.Connections[i]
        if c then items[#items + 1] = c.Item end
    end
    leaving[w] = items
end, Hook.HookMethodType.Before)

Hook.Patch("VoidTraitor.WireEditorRelease", wireType, "ClearConnections", function(w)
    for _, item in ipairs(leaving[w] or {}) do pending[#pending + 1] = item end
    leaving[w] = nil
end, Hook.HookMethodType.After)

-- A joint or sleeve deleted in the editor leaves its wires where they are.
Hook.Patch("VoidTraitor.WireEditorRemove", "Barotrauma.Item", "Remove", function(item)
    if editing() and meets[item.Prefab.Identifier.Value] then unplugAll(item) end
end, Hook.HookMethodType.Before)

-- A run finished on a device through its panel, as in the game, settles where it started. A boat being loaded is left
-- as it was saved.
Hook.Patch("VoidTraitor.WireEditorFinish", wireType, "Connect", function(w)
    if not editing() or loose(w) or (w.Item.Submarine and w.Item.Submarine.Loading) then return end
    pending[#pending + 1] = w.Connections[1].Item
    pending[#pending + 1] = w.Connections[2].Item
end, Hook.HookMethodType.After)

return Editor
