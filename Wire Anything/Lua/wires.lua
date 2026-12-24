-- What the rules of a round (rules.lua), the hints of the client (client.lua) and the sub editor (editor.lua) share: the
-- names of things, the shape of a wire and what it carries. A wire has two slots, counted from 1 as Lua counts
-- Connections: its first node is at the first, its last node at the second, and an end is free when its slot is empty.
local Wires = {}

Wires.CUTTERS = "vt_wirecutters"
-- Nobody sees it: it joins a roll to the free end it is run from for as long as the run lasts (see lead in rules.lua).
Wires.HOLDER = "vt_wireend"
Wires.joints = {vt_powerjoint = true, vt_signaljoint = true}
Wires.splices = {vt_powersplice = true, vt_signalsplice = true}
Wires.meets = {vt_powerjoint = true, vt_signaljoint = true, vt_powersplice = true, vt_signalsplice = true}

Wires.REQUEST, Wires.ANSWER = "WireAnything_Request", "WireAnything_Answer"
-- What a player asks for where a place allows more than one thing.
Wires.CONNECT, Wires.VIA_JOINT, Wires.TAP, Wires.UNDO = 0, 1, 2, 3
-- What became of it.
Wires.CUT, Wires.LINK, Wires.SHORT, Wires.BLOCKED, Wires.LIMIT, Wires.JOINT, Wires.UNJOINT, Wires.BUSY, Wires.HUNG = 1, 2, 3, 4, 5, 6, 7, 8, 9

-- A signal joint needs PowerTransfer to relay signals, and on every rewiring PowerTransfer copies the whole connected
-- group to each member, so the cost grows with the square of its size.
local SIGNAL_JOINTS = 32

function Wires.jointId(power, sleeve)
    if sleeve then return power and "vt_powersplice" or "vt_signalsplice" end
    return power and "vt_powerjoint" or "vt_signaljoint"
end

function Wires.distance(a, b)
    local x, y = a.X - b.X, a.Y - b.Y
    return math.sqrt(x*x + y*y)
end
local distance = Wires.distance

function Wires.nodes(w)
    local points = {}
    for p in w.GetNodes() do points[#points + 1] = p end
    return points
end

function Wires.loose(w) return w.Connections[1] == nil or w.Connections[2] == nil end
function Wires.pinOf(w) return w.Connections[1] or w.Connections[2] end
function Wires.slotOf(w, pin) return w.Connections[1] == pin and 1 or 2 end

function Wires.wiresOn(item)
    local list, pin = {}, nil
    for c in item.GetComponentString("ConnectionPanel").Connections do
        for w in c.Wires do list[#list + 1], pin = w, c end
    end
    return list, pin
end

function Wires.contact(item, power)
    for c in item.GetComponentString("ConnectionPanel").Connections do
        if c.IsPower == power then return c end
    end
end

function Wires.onlyPin(item)
    for c in item.GetComponentString("ConnectionPanel").Connections do return c end
end

-- Whether nothing may be plugged into a joint: the game locks the panels of an outpost and those of some missions.
function Wires.panelLocked(item)
    local panel = item.GetComponentString("ConnectionPanel")
    return panel.Locked or panel.TemporarilyLocked
end

-- Whether a joint may not be taken out: it would take the end off a wire that is locked.
function Wires.holdsLocked(item)
    for _, w in ipairs(Wires.wiresOn(item)) do
        if w.Locked then return true end
    end
    return Wires.panelLocked(item)
end

-- Wires are the same colour when they are the same wire and none was recoloured in the editor.
function Wires.sameColor(a, b)
    local c, d = a.SpriteColor, b.SpriteColor
    return a.Prefab == b.Prefab and c.R == d.R and c.G == d.G and c.B == d.B and c.A == d.A
end

-- Whether a wire carries power or a signal (false): what it is plugged into tells, for a roll run from a free end what
-- that wire is plugged into. A wire plugged into nothing is neither (nil).
function Wires.kind(w, asked)
    local holder
    for i = 1, 2 do
        local c = w.Connections[i]
        if c and c.Item.Prefab.Identifier.Value ~= Wires.HOLDER then return c.IsPower end
        holder = holder or c
    end
    if not holder then return nil end
    for x in holder.Wires do
        if x ~= w and x ~= asked then return Wires.kind(x, w) end
    end
    return nil
end

function Wires.mismatched(a, b)
    return a ~= nil and b ~= nil and a ~= b
end

-- Whether a run from pin already reaches item. A run from a free end of its own colour becomes one wire with that wire,
-- so it also starts where that wire comes from: a second wire between two points that one wire already joins adds
-- nothing, and becoming one with it would attach the wire to an item whose panel event of this action is still unsent.
function Wires.reaches(pin, roll, item)
    if pin.Item == item then return true end
    if pin.Item.Prefab.Identifier.Value ~= Wires.HOLDER then return false end
    for x in pin.Wires do
        local far = x ~= roll and Wires.sameColor(x.Item, roll.Item) and x.OtherConnection(pin)
        if far and far.Item == item then return true end
    end
    return false
end

function Wires.reverse(p)
    for i = 1, math.floor(#p / 2) do p[i], p[#p+1-i] = p[#p+1-i], p[i] end
    return p
end

-- The points of a wire from one slot to the other. The game keeps a single node of a wire that ends where it began.
function Wires.course(w, slot)
    local p = Wires.nodes(w)
    p[2] = p[2] or p[1]
    return slot == 2 and Wires.reverse(p) or p
end

-- Lays a wire along points that start at a slot.
function Wires.lay(w, slot, points)
    w.SetNodes(slot == 1 and points or Wires.reverse(points))
end

-- How far along the polyline the point lies, if it lies on it, and the polyline's length.
function Wires.nearest(points, pos)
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

function Wires.split(points, at)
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

-- What the far ends of a group of {w = wire, slot = the slot that meets the others} are plugged into.
function Wires.fars(group)
    local queue = {}
    for _, tip in ipairs(group) do queue[#queue + 1] = tip.w.Connections[3 - tip.slot] end
    return queue
end

function Wires.signalGroupFull(queue)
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

return Wires
