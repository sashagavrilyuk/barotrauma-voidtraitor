-- Wiring in the sub editor, where there is no server: the choices client/wiring.lua offers are carried out here at once,
-- by the rules of the round (server features/wiring.lua), without rolls, lengths or other players. Loaded by wiring.lua
-- only in the sub editor.
local codes = ...
local LINK, BLOCKED, LIMIT, JOINT, UNJOINT = codes.LINK, codes.BLOCKED, codes.LIMIT, codes.JOINT, codes.UNJOINT
local ends = {vt_wireend = true, vt_powerjoint = true, vt_signaljoint = true, vt_powersplice = true, vt_signalsplice = true}
local splices = {vt_powersplice = true, vt_signalsplice = true}
-- The server's default of config.Wiring.SignalJoints, which the editor cannot ask for.
local SIGNAL_JOINTS = 32
local wireType = "Barotrauma.Items.Components.Wire"
local Editor = {gap = Submarine.GridSize.X}
local placed, leaving, pending = {}, {}, {}
local applying = false

local function live(item) return item ~= nil and not item.Removed end

local function nodes(w)
    local points = {}
    for p in w.GetNodes() do points[#points + 1] = p end
    return points
end

local function distance(a, b)
    local x, y = a.X - b.X, a.Y - b.Y
    return math.sqrt(x*x + y*y)
end

local function loose(w) return w.Connections[1] == nil or w.Connections[2] == nil end

local function wiresOn(c)
    local list = {}
    for w in c.Wires do list[#list + 1] = w end
    return list
end

local function contact(item, power)
    for c in item.GetComponentString("ConnectionPanel").Connections do
        if c.IsPower == power then return c end
    end
end

-- An open end offers only the side its own wire uses; a joint offers its single connection.
local function socket(item, pin)
    local open = item.Prefab.Identifier.Value == "vt_wireend"
    for c in item.GetComponentString("ConnectionPanel").Connections do
        if (not pin or c.IsPower == pin.IsPower) and (not open or #wiresOn(c) > 0) then return c end
    end
end

local function ending(item)
    if not live(item) then return end
    for c in item.GetComponentString("ConnectionPanel").Connections do
        for w in c.Wires do return w, c end
    end
end

local function sameColor(a, b)
    local c, d = a.SpriteColor, b.SpriteColor
    return a.Prefab == b.Prefab and c.R == d.R and c.G == d.G and c.B == d.B and c.A == d.A
end

-- With a network event asked for, the game also marks a wire held with one end connected as being run (Wire.Connect).
local function attach(w, pin)
    w.TryConnect(pin, false, true)
    pin.ConnectWire(w)
end

local function release(w)
    local inventory = w.Item.ParentInventory
    if inventory then inventory.RemoveItem(w.Item) end
end

-- position is in the boat's frame, as Item.Position; wire nodes leave out the boat's hidden offset.
local function spawn(id, position, sub)
    return Item.__new(ItemPrefab.Prefabs[id], position, sub)
end

local function openEnd(position, sub, w)
    local edge = spawn("vt_wireend", position, sub)
    -- The hanging tail takes the colour of its wire.
    edge.SpriteColor = w.Item.SpriteColor
    return edge
end

local function remove(item)
    if live(item) then item.Remove() end
end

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
            local t = math.max(0, math.min(((pos.X-a.X)*(b.X-a.X) + (pos.Y-a.Y)*(b.Y-a.Y)) / (d*d), 1))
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

local function branchPath(w, point)
    local c = w.Connections[1] or w.Connections[2]
    if not c then return {point}, 0 end
    local route = nodes(w)
    if #route == 0 or #route >= 255 then return end
    local start = c.Item.Position - c.Item.Submarine.HiddenSubPosition
    if distance(route[1], start) > distance(route[#route], start) then
        for i = 1, math.floor(#route / 2) do route[i], route[#route+1-i] = route[#route+1-i], route[i] end
    end
    if #route < 2 or distance(route[#route], point) > 0.01 then route[#route+1] = point end
    local total = 0
    for i = 2, #route do total = total + distance(route[i-1], route[i]) end
    return route, total
end

local function reaches(pin, roll, item)
    if pin.Item == item then return true end
    if pin.Item.Prefab.Identifier.Value ~= "vt_wireend" then return false end
    for _, x in ipairs(wiresOn(pin)) do
        local far = x ~= roll and not loose(x) and sameColor(x.Item, roll.Item) and x.OtherConnection(pin)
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

-- Wire a takes over the run of b and goes on to b's far end; the item where they met goes.
local function merge(a, b, c)
    local from, to = a.OtherConnection(c), b.OtherConnection(c)
    if not from or not to or from.Item == to.Item then return false end
    local first, last = oriented(a, from), oriented(b, c)
    if not first or not last then return false end
    first[#first] = nil
    for _, p in ipairs(last) do first[#first+1] = p end
    if #first > 255 then return false end
    b.RemoveConnection(to.Item)
    b.RemoveConnection(c.Item)
    a.RemoveConnection(c.Item)
    attach(a, to)
    a.SetNodes(first)
    remove(b.Item)
    remove(c.Item)
    return true
end

-- Open ends or a sleeve give way to a sleeve or joint that takes over their wires. Each wire is attached to the new
-- item before the old one goes: a wire left on nothing goes with a removed item in the editor (ConnectionPanel).
local function junction(items, c, list, sleeve)
    local kind = sleeve and (c.IsPower and "vt_powersplice" or "vt_signalsplice") or (c.IsPower and "vt_powerjoint" or "vt_signaljoint")
    local joint = spawn(kind, items[1].Position, items[1].Submarine)
    local pin = contact(joint, c.IsPower)
    for _, w in ipairs(list) do
        for _, item in ipairs(items) do
            if w.IsConnectedTo(item) then
                w.RemoveConnection(item)
                attach(w, pin)
            end
        end
    end
    for _, item in ipairs(items) do remove(item) end
    return joint, pin
end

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
local function settle(item)
    local id = live(item) and item.Prefab.Identifier.Value
    if id ~= "vt_wireend" and not splices[id] then return end
    local c = socket(item)
    local list = c and wiresOn(c) or {}
    for _, w in ipairs(list) do
        if loose(w) then return end
    end
    if splices[id] then
        if #list >= 3 then junction({item}, c, list, false) end
        return
    end
    if #list ~= 2 then return end
    if not sameColor(list[1].Item, list[2].Item)
        and (c.IsPower or not signalGroupFull({list[1].OtherConnection(c), list[2].OtherConnection(c)})) then
        junction({item}, c, list, true)
    else
        merge(list[2], list[1], c)
    end
end

-- A sleeve left with a single wire, or a joint taken back, gives way to the open end it was made on.
local function unjoint(joint)
    local w, c = ending(joint)
    if not w then return end
    local edge = openEnd(joint.Position, joint.Submarine, w)
    w.RemoveConnection(joint)
    attach(w, contact(edge, c.IsPower))
    remove(joint)
end

-- Each wire of a joint or sleeve keeps an open end of its own where the joint was, and the joint goes.
local function scatter(joint, c)
    for _, x in ipairs(wiresOn(c)) do
        local edge = openEnd(joint.Position, joint.Submarine, x)
        x.RemoveConnection(joint)
        attach(x, contact(edge, c.IsPower))
    end
    remove(joint)
end

-- Whatever takes a wire off an open end, sleeve or joint ends here: a joint stays as it is, an open end or sleeve left
-- without wires goes, a sleeve left with one wire becomes an open end, and the rest settle.
local function dropEnds(items)
    for _, item in ipairs(items) do
        local id = live(item) and item.Prefab.Identifier.Value
        if id == "vt_wireend" or splices[id] then
            local w, c = ending(item)
            if not w then
                remove(item)
            elseif splices[id] and #wiresOn(c) == 1 then
                unjoint(item)
            else
                settle(item)
            end
        end
    end
end

-- A free wire starts from an end, sleeve or joint; a wire already run from somewhere finishes on it, through a joint
-- there if asked.
local function link(w, target, viaJoint)
    local sub = target.Submarine
    local pin = w.Connections[1] or w.Connections[2]
    local c = socket(target, pin)
    if not c or #wiresOn(c) >= c.MaxWires or (pin and pin.Item == target) then return BLOCKED end
    local open = target.Prefab.Identifier.Value == "vt_wireend"
    local group = viaJoint and open and together(target, c.IsPower) or {target}
    local list, fars = {}, {}
    for _, item in ipairs(group) do
        local s = item == target and c or socket(item)
        for _, x in ipairs(wiresOn(s)) do
            local far = x.OtherConnection(s)
            if pin and far and reaches(pin, w, far.Item) then return BLOCKED end
            list[#list + 1] = x
            fars[#fars + 1] = far
        end
    end
    if not pin then
        attach(w, c)
        w.SetNodes({target.Position - sub.HiddenSubPosition})
        return LINK
    end
    if pin.Item.Submarine ~= sub or (viaJoint and not open) then return BLOCKED end
    local present = open and ending(target)
    if not c.IsPower and (viaJoint or not open or (present and not sameColor(present.Item, w.Item))) then
        local queue = {pin, c}
        for _, far in ipairs(fars) do queue[#queue + 1] = far end
        if signalGroupFull(queue) then return LIMIT end
    end
    local route = branchPath(w, target.Position - sub.HiddenSubPosition)
    if not route then return BLOCKED end
    local start = pin.Item
    if viaJoint then
        local _, slot = junction(group, c, list, false)
        attach(w, slot)
        release(w)
        w.SetNodes(route)
        settle(start)
        return LINK
    end
    attach(w, c)
    release(w)
    w.SetNodes(route)
    settle(start)
    settle(target)
    return LINK
end

-- A free wire turns an open end into a joint and runs on from it.
local function makeJoint(w, target)
    local c = target.Prefab.Identifier.Value == "vt_wireend" and socket(target)
    if not c then return BLOCKED end
    local group, list, queue = together(target, c.IsPower), {}, {}
    for _, item in ipairs(group) do
        local s = socket(item)
        for _, x in ipairs(wiresOn(s)) do
            list[#list + 1] = x
            queue[#queue + 1] = x.OtherConnection(s)
        end
    end
    if not c.IsPower and signalGroupFull(queue) then return LIMIT end
    local sub = target.Submarine
    local joint, slot = junction(group, c, list, false)
    -- Open ends lying together are only joined; the wire runs on from a joint made on a single end.
    if #group > 1 then return JOINT end
    attach(w, slot)
    w.SetNodes({joint.Position - sub.HiddenSubPosition})
    placed[joint] = {roll = w, count = #list}
    return JOINT, joint.ID
end

-- A run that has not yet left one of the open ends lying together, brought back to them through a joint, starts over
-- from a joint made of all of them.
local function rejoin(w, target)
    local pin = w.Connections[1] or w.Connections[2]
    local c = target.Prefab.Identifier.Value == "vt_wireend" and socket(target, pin)
    if not c then return end
    for _, item in ipairs(together(target, c.IsPower)) do
        if item == pin.Item then
            if #nodes(w) > 1 then return true, BLOCKED end
            w.RemoveConnection(pin.Item)
            w.SetNodes({})
            return true, makeJoint(w, target)
        end
    end
end

-- A joint placed in the middle of a run ends the run there, and the wire in hand keeps going from the joint. An open
-- end placed there finishes the wire.
local function place(w, point, asEnd)
    local pin = w.Connections[1] or w.Connections[2]
    if not pin or not loose(w) then return BLOCKED end
    local sub = pin.Item.Submarine
    if not asEnd and not pin.IsPower and signalGroupFull({pin}) then return LIMIT end
    local route, cost = branchPath(w, point)
    if not route then return BLOCKED end
    local position = point + sub.HiddenSubPosition
    if asEnd then
        local edge = openEnd(position, sub, w)
        attach(w, contact(edge, pin.IsPower))
        release(w)
        w.SetNodes(route)
        settle(pin.Item)
        return
    end
    local joint = spawn(pin.IsPower and "vt_powerjoint" or "vt_signaljoint", position, sub)
    local piece = spawn(w.Item.Prefab.Identifier.Value, position, sub)
    local c, run = contact(joint, pin.IsPower), piece.GetComponentString("Wire")
    piece.SpriteColor = w.Item.SpriteColor
    w.RemoveConnection(pin.Item)
    attach(run, pin)
    attach(run, c)
    run.SetNodes(route)
    attach(w, c)
    w.SetNodes({point})
    placed[joint] = {roll = w, piece = run, cost = cost}
    settle(pin.Item)
    return JOINT, joint.ID
end

-- A placed joint gives its piece back to the wire in hand, which goes on from where the piece began. A piece that has
-- become one wire with the wire it began on is cut off it again there, and the rest of that wire gets a new open end.
local function unplace(w, joint, pin, entry)
    local piece = entry.piece
    if #wiresOn(pin) ~= 2 or not live(piece.Item) or not piece.IsConnectedTo(joint) or piece.Length < entry.cost - 2 then return end
    local far = piece.OtherConnection(pin)
    local path = far and live(far.Item) and oriented(piece, pin)
    if not path then return end
    local taken, rest = split(path, entry.cost)
    local route = {}
    for i = #taken, 2, -1 do route[#route + 1] = taken[i] end
    placed[joint] = nil
    w.RemoveConnection(joint)
    if piece.Length > entry.cost + 2 then
        local sub = joint.Submarine
        local start = contact(openEnd(route[1] + sub.HiddenSubPosition, sub, piece), pin.IsPower)
        piece.RemoveConnection(joint)
        attach(piece, start)
        piece.SetNodes(rest)
        attach(w, start)
    else
        piece.RemoveConnection(far.Item)
        piece.RemoveConnection(joint)
        attach(w, far)
        remove(piece.Item)
    end
    w.SetNodes(route)
    remove(joint)
    return UNJOINT
end

-- The right button at the very start of a run takes back the joint the wire has just placed, made or cut in.
local function undo(w, joint)
    local pin = w.Connections[1] or w.Connections[2]
    local entry = placed[joint]
    if not pin or pin.Item ~= joint or not entry or entry.roll ~= w or #nodes(w) > 1 then return end
    if entry.piece then return unplace(w, joint, pin, entry) end
    local tapped, list = entry.tapped, wiresOn(pin)
    if #list ~= (tapped and 3 or entry.count + 1) then return end
    for _, x in ipairs(list) do
        if x ~= w and (loose(x) or (tapped and x ~= tapped[1] and x ~= tapped[2])) then return end
    end
    placed[joint] = nil
    w.RemoveConnection(joint)
    w.SetNodes({})
    if tapped then merge(tapped[2], tapped[1], pin) else unjoint(joint) end
    return UNJOINT
end

-- A wire in hand cuts a joint into an installed wire and runs on from it, or finishes there.
local function tap(roll, w, pos)
    local sub, a, b = w.Item.Submarine, w.Connections[1], w.Connections[2]
    local pin = roll.Connections[1] or roll.Connections[2]
    if not a or not b or not loose(roll) or (pin and (pin.IsPower ~= a.IsPower or pin.Item.Submarine ~= sub
        or reaches(pin, roll, a.Item) or reaches(pin, roll, b.Item))) then return BLOCKED end
    local points = oriented(w, a)
    if not points then return BLOCKED end
    local at, total = nearest(points, pos)
    if not at or total < 2 * Editor.gap then return BLOCKED end
    at = math.floor(math.max(Editor.gap, math.min(at, total - Editor.gap)) + 0.5)
    local first, last = split(points, at)
    local point = first[#first]
    if not a.IsPower and signalGroupFull({a, b, pin}) then return LIMIT end
    local route
    if pin then
        route = branchPath(roll, point)
        if not route then return BLOCKED end
    end
    local position = point + sub.HiddenSubPosition
    local joint = spawn(a.IsPower and "vt_powerjoint" or "vt_signaljoint", position, sub)
    local piece = spawn(w.Item.Prefab.Identifier.Value, position, sub)
    local c, rest = contact(joint, a.IsPower), piece.GetComponentString("Wire")
    piece.SpriteColor = w.Item.SpriteColor
    w.RemoveConnection(b.Item)
    attach(rest, c)
    attach(rest, b)
    attach(w, c)
    w.SetNodes(first)
    rest.SetNodes(last)
    attach(roll, c)
    if pin then
        release(roll)
        roll.SetNodes(route)
        settle(pin.Item)
        return LINK
    end
    roll.SetNodes({point})
    placed[joint] = {roll = roll, tapped = {w, rest}}
    return JOINT, joint.ID
end

local function deleteWire(w)
    local items = {}
    for i = 1, 2 do
        local c = w.Connections[i]
        if c and ends[c.Item.Prefab.Identifier.Value] then items[#items + 1] = c.Item end
    end
    remove(w.Item)
    dropEnds(items)
end

-- Delete takes a joint or sleeve out, its wires keep open ends; an open end goes with its wire.
local function removeTarget(item)
    local id = item.Prefab.Identifier.Value
    if not ends[id] then return deleteWire(item.GetComponentString("Wire")) end
    local _, c = ending(item)
    if not c then return remove(item) end
    if id == "vt_wireend" then
        for _, x in ipairs(wiresOn(c)) do deleteWire(x) end
        return
    end
    scatter(item, c)
    return UNJOINT, splices[id] and 1 or 0
end

local function dispatch(tool, choice)
    if choice.remove then return removeTarget(choice.item) end
    local w = tool.GetComponentString("Wire")
    if choice.place then return place(w, choice.point, choice.placeEnd) end
    local target = choice.item
    if choice.undo then return undo(w, target) end
    if ends[target.Prefab.Identifier.Value] then
        if choice.alt and not w.Connections[1] and not w.Connections[2] then return makeJoint(w, target) end
        if choice.alt then
            local handled, result = rejoin(w, target)
            if handled then return result end
        end
        return link(w, target, choice.alt)
    end
    return tap(w, target.GetComponentString("Wire"), choice.spot or choice.point)
end

-- The changes the editor makes itself are left alone by the patches below; the flag is cleared before the error goes on.
function Editor.apply(tool, choice)
    applying = true
    local ok, code, amount = pcall(dispatch, tool, choice)
    applying = false
    if not ok then error(code, 0) end
    return code, amount
end

-- What the editor itself takes away (a deleted wire, joint or selection, a wire dropped from the hand) leaves our ends,
-- sleeves and joints as the round would, once the editor's own removal is over.
function Editor.update()
    if #pending == 0 then return end
    local work = pending
    pending = {}
    applying = true
    local ok, err = pcall(function()
        for _, entry in ipairs(work) do
            if entry.items then
                dropEnds(entry.items)
            elseif live(entry.wire.Item) and not entry.wire.IsConnectedTo(entry.joint) and live(entry.sub)
                and (entry.wire.Connections[1] or entry.wire.Connections[2]) and loose(entry.wire) then
                attach(entry.wire, contact(openEnd(entry.position, entry.sub, entry.wire), entry.power))
            end
        end
    end)
    applying = false
    if not ok then error(err, 0) end
end

local function editing() return not applying and not Submarine.Unloading and Game.IsSubEditor end

Hook.Patch("VoidTraitor.WireEditorLeave", wireType, "ClearConnections", function(w)
    if not editing() then return end
    local items = {}
    for i = 1, 2 do
        local c = w.Connections[i]
        if c and ends[c.Item.Prefab.Identifier.Value] then items[#items + 1] = c.Item end
    end
    leaving[w] = #items > 0 and items or nil
end, Hook.HookMethodType.Before)

Hook.Patch("VoidTraitor.WireEditorRelease", wireType, "ClearConnections", function(w)
    local items = leaving[w]
    leaving[w] = nil
    if items then pending[#pending + 1] = {items = items} end
end, Hook.HookMethodType.After)

-- A joint, sleeve or end deleted in the editor leaves each of its wires an open end where it was.
Hook.Patch("VoidTraitor.WireEditorRemove", "Barotrauma.Item", "Remove", function(item)
    if not editing() or not ends[item.Prefab.Identifier.Value] then return end
    for c in item.GetComponentString("ConnectionPanel").Connections do
        for w in c.Wires do
            pending[#pending + 1] = {wire = w, joint = item, position = item.Position, sub = item.Submarine, power = c.IsPower}
        end
    end
end, Hook.HookMethodType.Before)

-- A run finished on a device through its panel, as in the game, settles where it started. A boat being loaded is left
-- as it was saved.
Hook.Patch("VoidTraitor.WireEditorFinish", wireType, "Connect", function(w)
    if not editing() or loose(w) or (w.Item.Submarine and w.Item.Submarine.Loading) then return end
    local a, b = w.Connections[1].Item, w.Connections[2].Item
    if ends[a.Prefab.Identifier.Value] or ends[b.Prefab.Identifier.Value] then pending[#pending + 1] = {items = {a, b}} end
end, Hook.HookMethodType.After)

return Editor
