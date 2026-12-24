if SERVER or not (Game.IsMultiplayer or Game.IsSubEditor) then return end

local packPath, Common = ...
local text = Common.Language.Wiring
local net = "VoidTraitor_Wiring"
local inventory = LuaUserData.CreateStatic("Barotrauma.Inventory")
local main = LuaUserData.CreateStatic("Barotrauma.GameMain")
local layout = LuaUserData.CreateStatic("Barotrauma.HUDLayoutSettings")
local connectionPanel = LuaUserData.CreateStatic("Barotrauma.Items.Components.ConnectionPanel")
local GHOST_STATE_KEY = "VoidTraitorGhostRolesGuiState"
local CONFIG, CUT, LINK, SHORT, BLOCKED, LIMIT, JOINT, UNJOINT, BUSY, HUNG = 0, 1, 2, 3, 4, 5, 6, 7, 8, 9
local green, yellow, red = Color(119, 245, 193), Color(255, 215, 116), Color(255, 118, 92)
local background = Color(10, 19, 24, 230)
-- Where wires meet; the holder joins a roll to the free end it is run from for as long as the run lasts (see lead in
-- features/wiring.lua).
local meets = {vt_powerjoint = true, vt_signaljoint = true, vt_powersplice = true, vt_signalsplice = true}
local splices = {vt_powersplice = true, vt_signalsplice = true}
local HOLDER = "vt_wireend"
local spool, gap, most, remove, cutTime, tool, target, notice, working, drag, tooLong, hovered
local nearby, chosen, labels, placedJoints = {}, nil, {}, {}
-- Runs put away here that the server has not hung on the wall yet.
local away = {}
local nextScan, nextStock, requested, untilTime = 0, 0, 0, 0
local supply, available, count, cutting, tapping, click, aside, pressed
-- What a click on an empty place does while a wire is being run, out of so many: a node (0), a joint, an end.
local placing, places = 0, 2
-- The game's own words for its free placement key, shown while a wire is being run.
local freePlacement
-- The sub editor has no server: there the same choices are carried out on this client at once, without rolls, reach or
-- a limit to a cut.
local editor
if Game.IsSubEditor then
    editor = assert(loadfile(packPath .. "/Lua/client/wiring_editor.lua"))({LINK = LINK, BLOCKED = BLOCKED, LIMIT = LIMIT, JOINT = JOINT, UNJOINT = UNJOINT})
    gap, most, remove = editor.gap, math.huge, math.huge
end
local wireType = "Barotrauma.Items.Components.Wire"
local descriptor = LuaUserData.RegisterType(wireType)
LuaUserData.RegisterType("System.Collections.Generic.HashSet`1[[Barotrauma.Items.Components.Wire]], System.Collections")
LuaUserData.MakeMethodAccessible(descriptor, "RoundNode")
LuaUserData.MakeFieldAccessible(descriptor, "canPlaceNode")
LuaUserData.MakeFieldAccessible(descriptor, "newNodePos")
local wireClass = LuaUserData.CreateStatic(wireType)
local connectionType = "Barotrauma.Items.Components.Connection"
local connection = LuaUserData.CreateStatic(connectionType)

-- One key goes round the variants: the game's key for the next character (Z by default), which it reads only in
-- singleplayer (CrewManager). The wheel zooms the free camera of the sub editor and of an admin ghost.
local function switched()
    return GameSettings.CurrentConfig.KeyMap.Bindings[InputType.SelectNextCharacter].IsHit()
end

local function modeKey()
    return GameSettings.CurrentConfig.KeyMap.KeyBindText(InputType.SelectNextCharacter).Value
end

local function answer(code, amount)
    nextScan, nextStock = 0, 0
    -- A joint placed, made or cut in comes with its ID, so the right button can take it back.
    if code == JOINT and (amount or 0) > 0 then placedJoints[#placedJoints + 1] = amount end
    notice = code == CUT and string.format(text.Received, amount/100) or code == LINK and text.Done
        or code == SHORT and text.Short or code == LIMIT and text.Limit or code == JOINT and text.Joint
        or code == UNJOINT and (amount == 1 and text.SleeveRemoved or text.JointRemoved) or code == BUSY and text.Busy or text.Blocked
    untilTime = Timer.GetTime() + 1.6
end

-- Without a tool the server answers with its limits.
local function send(item, choice)
    if editor then
        local code, amount = editor.apply(item, choice)
        nextScan = 0
        if code then answer(code, amount) end
        return
    end
    local msg = Networking.Start(net)
    msg.WriteUInt16(item and item.ID or 0)
    msg.WriteUInt16(choice and choice.item.ID or 0)
    if choice and (choice.points or choice.place or choice.free) then
        -- A cut is sent as its two edges, a free end or a joint cut in as the place it is at.
        local p = choice.spot or choice.point
        msg.WriteSingle(p.X)
        msg.WriteSingle(p.Y)
        if choice.free or choice.tap then
            msg.WriteByte(choice.tap and 2 or choice.alt and 1 or 0)
            msg.WriteBoolean(choice.power == true)
        elseif choice.place then
            msg.WriteBoolean(choice.power == true)
        elseif choice.points then
            local q = choice.edge or p
            msg.WriteSingle(q.X)
            msg.WriteSingle(q.Y)
            msg.WriteBoolean(choice.takeAll == true)
        end
    elseif item and choice then
        msg.WriteByte(choice.undo and 3 or 0)
    end
    Networking.Send(msg)
end

local function pinOf(w) return w.Connections[1] or w.Connections[2] end
local function loose(w) return w.Connections[1] == nil or w.Connections[2] == nil end

local function nodesOf(w)
    local points = {}
    for p in w.GetNodes() do points[#points+1] = p end
    return points
end

-- A wire on the wall as the server has it: one made during the round arrives lying on the floor as a roll, and one plugged
-- in at one end has that end at its first slot (see turn in features/wiring.lua).
local function steady(w)
    if editor or w.Item.ParentInventory or w.Hidden or not w.Item.HasTag("electricalwire") then return end
    away[w] = nil
    if #nodesOf(w) < 2 then return end
    w.IsActive = false
    if w.Item.body then w.Item.body.Enabled = false end
    local c = w.Connections[2]
    if c and not w.Connections[1] then
        w.RemoveConnection(c)
        w.Connect(c, 0, false, false)
    end
end

Networking.Receive(net, function(msg)
    local code, amount = msg.ReadByte(), msg.ReadUInt16()
    if code == CONFIG then
        spool, gap, most, remove, cutTime = amount, msg.ReadUInt16(), msg.ReadUInt16(), msg.ReadUInt16(), msg.ReadUInt16() / 1000
        return
    end
    -- A roll put away mid-run hangs on the wall now. The game takes what the server says of an inventory this client has
    -- just changed only a second later, and would show the roll there until then.
    if code == HUNG then
        local item = Entity.FindEntityByID(amount)
        if item and item.ParentInventory then item.ParentInventory.RemoveItem(item) end
        if item then steady(item.GetComponentString("Wire")) end
        return
    end
    answer(code, amount)
end)

local function inHand(i)
    if i and (i.HasTag("electricalwire") or i.Prefab.Identifier.Value == "vt_wirecutters") then return i end
end

local function stock(item)
    return math.floor(item.ConditionPercentage * spool / 100 + 0.5)
end

local function supplies(user)
    available, count = stock(tool), 0
    for i in user.Inventory.AllItems do
        if i ~= tool and i.Prefab == tool.Prefab and i.Condition > 0 then
            local w = i.GetComponentString("Wire")
            if not w.Connections[1] and not w.Connections[2] then
                available, count = available + stock(i), count + 1
            end
        end
    end
    supply = string.format(text.Stock, stock(tool)/100, count, available/100)
end

local function wireCount(c)
    local n = 0
    for _ in c.Wires do n = n + 1 end
    return n
end

local function onlyPin(item)
    for c in item.GetComponentString("ConnectionPanel").Connections do return c end
end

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

-- Whether nothing may be plugged into a joint, and whether it may not be taken out either, as on the server.
local function panelLocked(item)
    local panel = item.GetComponentString("ConnectionPanel")
    return panel.Locked or panel.TemporarilyLocked
end
local function holdsLocked(item)
    for w in onlyPin(item).Wires do if w.Locked then return true end end
    return panelLocked(item)
end

-- Wires are the same colour when they are the same wire and none was recoloured in the editor.
local function sameColor(a, b)
    local c, d = a.SpriteColor, b.SpriteColor
    return a.Prefab == b.Prefab and c.R == d.R and c.G == d.G and c.B == d.B and c.A == d.A
end

-- Free ends lying in one place, as a removed joint leaves them, share this key.
local function spot(p)
    return math.floor(p.X/2 + 0.5) .. ":" .. math.floor(p.Y/2 + 0.5)
end

-- Whether a run from pin already reaches item: through a free end of the roll's colour also where that wire comes from.
-- The server refuses a second wire between such points.
local function reaches(pin, roll, item)
    if pin.Item == item then return true end
    if pin.Item.Prefab.Identifier.Value ~= HOLDER then return false end
    for x in pin.Wires do
        local far = x ~= roll and sameColor(x.Item, roll.Item) and x.OtherConnection(pin)
        if far and far.Item == item then return true end
    end
    return false
end

-- What a wire plugged into nothing is to carry is up to the player, where that matters: both are offered in turn.
local function choices(a, b)
    if a ~= nil then return {a} end
    if b ~= nil then return {b} end
    return {true, false}
end

-- Free ends in one place offer one joint for all of them. A joint takes five wires (maxwires in items/wiring.xml): one
-- made of five ends only joins them. A run that starts at one of them and has not left yet makes the joint of all of
-- them there; one that has left would join itself.
local function joinTips(tips, wire, pin, carried)
    local home
    if pin and pin.Item.Prefab.Identifier.Value == HOLDER and pin.Item.Submarine then
        home = spot(pin.Item.Position - pin.Item.Submarine.HiddenSubPosition)
    end
    local groups = {}
    for _, tip in ipairs(tips) do
        local key = spot(tip.point)
        groups[key] = groups[key] or {}
        table.insert(groups[key], tip)
    end
    for key, list in pairs(groups) do
        local own
        for _, tip in ipairs(list) do if own == nil then own = tip.kind end end
        for _, power in ipairs(choices(carried, own)) do
            local group = {free=true, alt=true, rank=1, lines={}, power=power}
            local n, twin = 0, false
            for _, tip in ipairs(list) do
                if not mismatched(tip.kind, power) then
                    n, twin = n + 1, twin or tip.twin
                    group.item, group.point = group.item or tip.item, group.point or tip.point
                    group.lines[#group.lines+1] = tip.item
                end
            end
            if twin then
                group.blocked, group.label = true, text.Linked
            elseif key == home then
                local count = #nodesOf(wire)
                n = n + 1
                group.blocked = count > 1
                group.label = count > 1 and text.Linked or n >= 5 and string.format(text.JoinAll, n) or string.format(text.MakeJointAll, n)
            elseif pin then
                group.blocked = n >= 5
                group.label = n >= 5 and text.JointFull or n > 1 and string.format(text.ViaJointAll, n) or text.ViaJoint
            else
                group.label = n >= 5 and string.format(text.JoinAll, n) or n > 1 and string.format(text.MakeJointAll, n) or text.MakeJoint
            end
            if carried == nil and own == nil then group.label = group.label .. "  ·  " .. (power and text.Power or text.Signal) end
            if n > 0 then nearby[#nearby+1] = group end
        end
    end
end

-- Only retain geometry inside arm's reach. The screen cursor is tested against these segments, not every item.
local function scan(user, wire)
    nearby = {}
    local pin = wire and pinOf(wire)
    local carried = wire and kind(wire)
    local boat = user.Submarine or (pin and pin.Item.Submarine)
    local positions, tips = {}, {}
    -- The sub editor does not cull entities.
    local list = editor and Item.ItemList or Submarine.VisibleEntities
    if not list then return end
    for i in list do
        local sub = i.Submarine
        if sub and (not boat or sub == boat) and i ~= tool and not i.Removed and not i.IsHidden and LuaUserData.IsTargetType(i, "Barotrauma.Item") then
            local pos = positions[sub]
            if not pos then
                pos = user.WorldPosition - sub.Position - sub.HiddenSubPosition
                positions[sub] = pos
            end
            local id = i.Prefab.Identifier.Value
            if meets[id] then
                local p = i.Position - sub.HiddenSubPosition
                if math.abs(pos.X-p.X) < 170 and math.abs(pos.Y-p.Y) < 170 and not (pin and pin.Item == i) then
                    if wire then
                        local c, twin = onlyPin(i), false
                        for x in c.Wires do
                            local far = x.OtherConnection(c)
                            twin = twin or (pin ~= nil and far ~= nil and reaches(pin, wire, far.Item))
                        end
                        local problem = panelLocked(i) and text.Locked or twin and text.Linked or mismatched(carried, c.IsPower) and text.Mismatch
                            or wireCount(c) >= c.MaxWires and text.JointFull or nil
                        nearby[#nearby+1] = {item=i, point=p, blocked=problem ~= nil,
                            label=problem or not pin and text.Start or splices[id] and text.FinishGrow or text.FinishJoint}
                    elseif cutting then
                        -- One a roll is being run from is taken until that run is over.
                        local problem = holdsLocked(i) and text.Locked or nil
                        for x in onlyPin(i).Wires do problem = problem or x.Item.ParentInventory and text.Busy or nil end
                        nearby[#nearby+1] = {item=i, point=p, removeJoint=true, blocked=problem ~= nil,
                            label=problem or splices[id] and text.RemoveSleeve or text.RemoveJoint}
                    end
                end
            elseif i.HasTag("electricalwire") and not i.ParentInventory then
                local w = i.GetComponentString("Wire")
                if w and not w.Hidden and not w.HiddenInGame
                    and w.MinNodePosition.X <= pos.X+165 and w.MaxNodePosition.X >= pos.X-165
                    and w.MinNodePosition.Y <= pos.Y+165 and w.MaxNodePosition.Y >= pos.Y-165 then
                    local a, b = w.Connections[1], w.Connections[2]
                    local points = nodesOf(w)
                    if (not a or not a.Item.IsHidden) and (not b or not b.Item.IsHidden) and #points > 1
                        and ((a and b) or editor or (i.body and not i.body.Enabled)) then
                        local own = kind(w)
                        local onPin = pin ~= nil and w.IsConnectedTo(pin.Item)
                        local problem = w.Locked and text.Locked or nil
                        for slot = 1, wire and 2 or 0 do
                            local p, far = slot == 1 and points[1] or points[#points], w.Connections[3 - slot]
                            if not w.Connections[slot] and math.abs(pos.X-p.X) < 170 and math.abs(pos.Y-p.Y) < 170 then
                                -- A second wire between two points that one wire already joins is refused by the server.
                                -- The wire shows with its free end, so it is clear which one the roll joins.
                                local twin = onPin or (pin ~= nil and far ~= nil and reaches(pin, wire, far.Item))
                                local same = sameColor(i, wire.Item)
                                local label = problem or twin and text.Linked or mismatched(carried, own) and text.Mismatch or nil
                                -- Finishing here says what the place becomes: one wire or a sleeve.
                                for _, power in ipairs(not label and not same and choices(carried, own) or {own ~= false}) do
                                    local hint = label or not pin and text.Start or same and text.FinishSame or text.FinishSleeve
                                    if not label and not same and carried == nil and own == nil then hint = hint .. "  ·  " .. (power and text.Power or text.Signal) end
                                    nearby[#nearby+1] = {item=i, free=true, point=p, lines={i}, power=power, blocked=label ~= nil, label=hint}
                                end
                                if not problem and not mismatched(carried, own) then tips[#tips+1] = {item=i, point=p, kind=own, twin=twin} end
                            end
                        end
                        if cutting or tapping or not pin then
                            local name = own == nil and text.Loose or own and text.Power or text.Signal
                            -- As with the vanilla wiring overlay, the devices at both ends show only through electrician's
                            -- goggles, and always in the editor.
                            if (editor or connectionPanel.ShouldDebugDrawWiring) and a and b then name = name .. "  " .. a.Item.Name .. " — " .. b.Item.Name end
                            if not cutting and not problem then
                                -- A roll cuts a joint into the wire, with cutters in the other hand.
                                problem = not tapping and text.NeedCutters or mismatched(carried, own) and text.Mismatch
                                    or pin and (onPin or (a and reaches(pin, wire, a.Item)) or (b and reaches(pin, wire, b.Item))) and text.Linked or nil
                            end
                            -- Cutters take a whole wire only when it is plugged into nothing, so they need to know at which
                            -- end a device, joint or sleeve holds it.
                            local heldBy = ((a and meets[a.Item.Prefab.Identifier.Value]) or (b and meets[b.Item.Prefab.Identifier.Value])) and text.HeldJoint or text.Held
                            for _, power in ipairs(not cutting and not problem and choices(own, carried) or {own ~= false}) do
                                local label = problem or (pin and text.TapFinish or text.Tap)
                                if not cutting and not problem and own == nil and carried == nil then label = label .. "  ·  " .. (power and text.Power or text.Signal) end
                                nearby[#nearby+1] = {item=i, points=points, name=name, locked=w.Locked, power=power, onFirst=a ~= nil,
                                    onLast=b ~= nil, held=a ~= nil or b ~= nil, heldBy=heldBy, tap=not cutting, blocked=problem ~= nil, label=label}
                            end
                        end
                    end
                end
            end
        end
    end
    joinTips(tips, wire, pin, carried)
end

-- The place on a polyline nearest to a point: that place, how far along the polyline it lies, the squared distance
-- to it and the polyline's length.
local function locate(points, mouse)
    local best, point, along, run = math.huge, nil, nil, 0
    for j = 2, #points do
        local a, b = points[j-1], points[j]
        local x, y = b.X-a.X, b.Y-a.Y
        local d = x*x+y*y
        if d > 0 then
            local f = math.max(0, math.min(1, ((mouse.X-a.X)*x+(mouse.Y-a.Y)*y)/d))
            local dx, dy = a.X+f*x-mouse.X, a.Y+f*y-mouse.Y
            if dx*dx+dy*dy < best then
                best, point, along = dx*dx+dy*dy, Vector2(a.X+f*x, a.Y+f*y), run + f*math.sqrt(d)
            end
            run = run + math.sqrt(d)
        end
    end
    return point, along, best, run
end

-- The part of a polyline from s to e along it.
local function between(points, s, e)
    local part, run = {}, 0
    for j = 2, #points do
        local a, b = points[j-1], points[j]
        local d = math.sqrt((b.X-a.X)^2 + (b.Y-a.Y)^2)
        if d > 0 and run + d >= s and run <= e then
            if #part == 0 then part[1] = a + (b-a)*((math.max(s, run) - run)/d) end
            part[#part+1] = a + (b-a)*((math.min(e, run + d) - run)/d)
        end
        run = run + d
    end
    return part
end

-- The piece the cutters take from where the button went down, a, towards b along a wire: at least the minimum cut and
-- at most the maximum, measured from a, so the far edge stops and the start stays put. A start close to an end of the
-- wire starts at that end, and a stub shorter than the minimum goes with the piece while the piece stays within the
-- maximum. The whole of a wire a device or joint holds stays, and the held side goes first, so that a stub left of it
-- is held by nothing and a click takes it. The server keeps the edges it is sent.
local function span(a, b, total, onFirst, onLast)
    if a < gap - 1 then a = 0 elseif total - a < gap - 1 then a = total end
    b = math.max(a - most, math.min(b, a + most))
    local s, e = math.min(a, b), math.max(a, b)
    if e - s < gap - 1 then
        local middle = math.max(gap/2, math.min((s + e)/2, total - gap/2))
        s, e = math.max(0, middle - gap/2), math.min(total, middle + gap/2)
    end
    local held = onFirst or onLast
    local function first() if s > 0 and s < gap - 1 and e <= most and not (held and e >= total) then s = 0 end end
    local function last() if e < total and total - e < gap - 1 and total - s <= most and not (held and s <= 0) then e = total end end
    if onLast then last() first() else first() last() end
    return s, e
end

-- Whether no wall keeps the player from a place, as the server checks it (reachable in features/wiring.lua): inside the
-- boat the wall a wire runs in does not hide it, any other does. The editor's dummy goes through walls.
local function visible(user, sub, p)
    if editor then return true end
    local pos, start = p + sub.HiddenSubPosition, user.WorldPosition - sub.Position
    if user.Submarine then return Submarine.CheckVisibility(pos * 0.01, start * 0.01, true) == nil end
    return Submarine.CheckVisibility(user.SimPosition, (pos + sub.Position) * 0.01, false, true) == nil
        and Submarine.CheckVisibility(start * 0.01, pos * 0.01, true) == nil
end

-- What the cutters would take between a and b along the hit wire, or where the roll would cut a joint into it, and
-- whether both places are within reach.
local function preview(hit, a, b, user)
    local sub = hit.item.Submarine
    local pos = user.WorldPosition - sub.Position - sub.HiddenSubPosition
    local s, e
    if hit.tap then
        s = math.max(gap, math.min(a, hit.total - gap))
        e = s
    else
        s, e = span(a, b, hit.total, hit.onFirst, hit.onLast)
    end
    hit.piece = between(hit.points, s, e)
    hit.spot, hit.edge = hit.piece[1], hit.piece[#hit.piece]
    local short = hit.tap and hit.total < 2*gap
    -- The server counts whole centimetres, so what is left of less than one is nothing.
    local all = not hit.tap and e - s > hit.total - 1
    local whole = all and hit.held
    local wall = false
    hit.far = short or whole or not hit.spot
    for _, p in ipairs(not editor and hit.spot and {hit.spot, hit.edge} or {}) do
        if (p.X-pos.X)^2 + (p.Y-pos.Y)^2 > 150*150 then
            hit.far = true
        elseif not visible(user, sub, p) then
            hit.far, wall = true, true
        end
    end
    local meters = (e - s)/100
    local action = hit.tap and hit.label
        or all and string.format(text.TakeOff, meters)
        or (s <= 0 or e >= hit.total) and string.format(text.Shorten, meters)
        or string.format(text.Cut, meters)
    if hit.far then action = short and text.Blocked or whole and hit.heldBy or wall and text.Wall or text.TooFar end
    hit.hint = action .. "  ·  " .. hit.name
end

local function choose(cursor, user)
    local hits = {}
    local sub, mouse, pos
    for _, entry in ipairs(nearby) do
        if not entry.item.Removed and entry.item.Submarine and (not user.Submarine or user.Submarine == entry.item.Submarine)
            and not (aside and not tapping and (entry.points or entry.removeJoint)) then
            if sub ~= entry.item.Submarine then
                sub = entry.item.Submarine
                mouse = cursor - sub.DrawPosition - sub.HiddenSubPosition
                pos = user.WorldPosition - sub.Position - sub.HiddenSubPosition
            end
            local best
            if entry.points then
                entry.point, entry.along, best, entry.total = locate(entry.points, mouse)
            else
                best = (entry.point.X-mouse.X)^2 + (entry.point.Y-mouse.Y)^2
            end
            local p = entry.point
            -- The place nearest to the cursor comes first; an end sitting on a wire wins over that wire.
            if p and best < (entry.points and 100 or 400) and (p.X-pos.X)^2 + (p.Y-pos.Y)^2 <= 150*150 then
                entry.delta = entry.points and best + 50 or best
                entry.far = not visible(user, sub, p)
                hits[#hits+1] = entry
                -- Taking a whole wire nothing holds is a choice of its own where a plain cut would leave part of it.
                if cutting and entry.points and not entry.locked and not entry.held and entry.total <= remove then
                    local s, e = span(entry.along, entry.along, entry.total)
                    if s > 0 or e < entry.total then
                        hits[#hits+1] = {item=entry.item, point=p, points=entry.points, delta=entry.delta, name=entry.name, total=entry.total, far=entry.far, takeAll=true}
                    end
                end
            end
        end
    end
    -- A red hint on a wire matters only where nothing under the cursor can be done.
    local actionable = false
    for _, hit in ipairs(hits) do
        if hit.far then
            hit.piece, hit.spot = nil, nil
            hit.hint = hit.points and text.Wall .. "  ·  " .. hit.name or text.Wall
        elseif hit.takeAll then
            hit.hint = string.format(text.TakeAll, hit.total/100) .. "  ·  " .. hit.name
        elseif hit.points and not hit.blocked then
            preview(hit, hit.along, hit.along, user)
        else
            hit.hint = hit.points and hit.label .. "  ·  " .. hit.name or hit.label
        end
        actionable = actionable or not (hit.blocked or hit.far)
    end
    if actionable then
        local kept = {}
        for _, hit in ipairs(hits) do
            if not (hit.points and (hit.blocked or hit.far)) then kept[#kept+1] = hit end
        end
        hits = kept
    end
    if #hits == 0 then chosen = nil return end
    table.sort(hits, function(a,b)
        if a.delta ~= b.delta then return a.delta < b.delta end
        if a.item ~= b.item then return a.item.ID < b.item.ID end
        if a.takeAll ~= b.takeAll then return b.takeAll == true end
        -- On a free end, starting or finishing a wire comes first, then the joint; power comes before a signal.
        if (a.rank or 0) ~= (b.rank or 0) then return (a.rank or 0) < (b.rank or 0) end
        return a.power == true and b.power ~= true
    end)
    -- The nearest place counts, or the variant switched to for as long as it stays under the cursor, whatever else comes
    -- and goes there.
    local index, kept = 1, nil
    for i, hit in ipairs(hits) do
        if chosen and hit.item == chosen.item and hit.free == chosen.free and hit.alt == chosen.alt and hit.takeAll == chosen.takeAll
            and hit.power == chosen.power and (not hit.free or hit.point == chosen.point) then index, kept = i, hit break end
    end
    if switched() then
        index = index % #hits + 1
        kept = hits[index]
    end
    chosen = kept
    local hit = hits[index]
    if #hits > 1 then hit.hint = hit.hint .. string.format(text.Cycle, modeKey(), index, #hits) end
    return hit
end

-- The game's free placement key (ShowInteractionLabels, Alt by default), which places an item being attached anywhere,
-- places the nodes of a run anywhere too. In the sub editor Alt is the game's ruler and Shift drops the grid.
local function freeRun(w)
    return not editor and w ~= nil and (w.Connections[1] == nil) ~= (w.Connections[2] == nil) and PlayerInput.KeyDown(InputType.ShowInteractionLabels)
end

-- With Shift held a wire runs straight: the next point lines up with the last node across or down.
local function straight(last, p)
    if math.abs(p.X - last.X) > math.abs(p.Y - last.Y) then return Vector2(p.X, last.Y) end
    return Vector2(last.X, p.Y)
end

-- While a wire is being run, that key offers a joint at the cursor, which ends the run there, and in the sub editor
-- also to leave the end there (power is nil), which finishes the wire. It stands on the half grid the game puts wire nodes on, anywhere with Alt
-- held (Shift in the editor).
local function placeHere(cursor, user, sub, power)
    local point = cursor - sub.DrawPosition - sub.HiddenSubPosition
    if not freeRun(tool.GetComponentString("Wire")) and not (editor and PlayerInput.IsShiftDown()) then
        local step = Submarine.GridSize.X / 2
        point = Vector2(math.floor(point.X / step + 0.5) * step, math.floor(point.Y / step + 0.5) * step)
    end
    if PlayerInput.IsShiftDown() then
        local last
        for node in tool.GetComponentString("Wire").GetNodes() do last = node end
        if last then point = straight(last, point) end
    end
    local pos = user.WorldPosition - sub.Position - sub.HiddenSubPosition
    local far = not editor and (point.X-pos.X)^2 + (point.Y-pos.Y)^2 > 150*150
    local wall = not far and not visible(user, sub, point)
    local hint = power == nil and text.PlaceEnd or far and text.TooFar or wall and text.Wall or text.PlaceJoint
    if power ~= nil and kind(tool.GetComponentString("Wire")) == nil then hint = hint .. "  ·  " .. (power and text.Power or text.Signal) end
    hint = hint .. string.format(text.Cycle, modeKey(), placing + 1, places)
    return {item=tool, sub=sub, point=point, place=true, placeEnd=power == nil, power=power, blocked=far or wall, hint=hint}
end

-- In the sub editor an empty hand points at a joint or sleeve, or at a wire, and Delete takes it away. The
-- editor does not cull entities, so the boat's items are looked through a few times a second, not every frame.
local function hover(cursor)
    local best, hit, stale = math.huge, nil, {}
    for i in Item.ItemList do
        local sub = i.Submarine
        if sub and not i.Removed and not i.ParentInventory and not i.IsHidden then
            local mouse = cursor - sub.DrawPosition - sub.HiddenSubPosition
            local id = i.Prefab.Identifier.Value
            if id == HOLDER then
                stale[#stale+1] = i
            elseif meets[id] then
                local p = i.Position - sub.HiddenSubPosition
                local d = (p.X-mouse.X)^2 + (p.Y-mouse.Y)^2
                if d < 144 and d < best then
                    best = d
                    hit = {item=i, point=p, remove=true, hint=splices[id] and text.DeleteSleeve or text.DeleteJoint,
                        move=splices[id] and text.MoveSleeve or text.MoveJoint}
                end
            elseif i.HasTag("electricalwire") then
                local w = i.GetComponentString("Wire")
                if w.MinNodePosition.X <= mouse.X+8 and w.MaxNodePosition.X >= mouse.X-8
                    and w.MinNodePosition.Y <= mouse.Y+8 and w.MaxNodePosition.Y >= mouse.Y-8 then
                    local points = {}
                    for p in w.GetNodes() do points[#points+1] = p end
                    local p, _, d = locate(points, mouse)
                    -- A joint sitting on a wire wins over that wire.
                    if p and d < 64 and d + 50 < best then
                        best = d + 50
                        hit = {item=i, point=p, points=points, remove=true, hint=text.DeleteWire}
                    end
                end
            end
        end
    end
    for _, item in ipairs(stale) do editor.clean(item) end
    return hit
end

local function idle(user)
    target = nil
    if user.HasSelectedAnyItem or GUI.MouseOn or GUI.KeyboardDispatcher.Subscriber or not Game.SubEditorScreen.WiringMode then
        hovered = nil
        return
    end
    local now = Timer.GetTime()
    if now >= nextScan then
        hovered = hover(Game.SubEditorScreen.Cam.ScreenToWorld(PlayerInput.MousePosition))
        nextScan = now + 0.1
    end
    if hovered and hovered.item.Removed then hovered = nil end
    target = hovered
    if target and PlayerInput.KeyHit(Keys.Delete) then
        send(nil, target)
        hovered, nextScan = nil, 0
    end
end

-- The hands work at the target for as long as the server takes to cut: they reach for it and a bar fills.
local function work(hit, now)
    local sub = hit.item.Submarine
    working = {item=hit.item, at=(hit.spot or hit.point) + sub.Position + sub.HiddenSubPosition, finish=now + cutTime}
end

local function update()
    -- The Lua of the sub editor runs on in a test of the boat, where wires are only the game's.
    if editor and not Game.IsSubEditor then
        tool, target = nil, nil
        return
    end
    if editor then editor.update() end
    local user = Character.Controlled
    if not user or not user.Inventory then
        tool, target, drag = nil, nil, nil
        return
    end
    local right = user.Inventory.GetItemInLimbSlot(InvSlotType.RightHand)
    local left = user.Inventory.GetItemInLimbSlot(InvSlotType.LeftHand)
    -- A roll in either hand is the tool, so cutters in the other hand do not stop a wire from being run.
    local roll = right and right.HasTag("electricalwire") and right or left and left.HasTag("electricalwire") and left
    local item = roll or inHand(right) or inHand(left)
    -- The game selects the focused item when the button is let go, and by then the wire under the cursor may have
    -- changed or the roll may have left the hand, so a click that acted on a wire keeps the focus away until released.
    if click then
        user.DisableFocusingOnEntities = true
        if not PlayerInput.PrimaryMouseButtonHeld() then click = nil end
    end
    if tool ~= item then
        tool, target, supply, placing, working, drag = item, nil, nil, 0, nil, nil
        nearby, chosen, nextScan, nextStock, placedJoints = {}, nil, 0, 0, {}
        if item and not editor then
            local words = RichString.Rich(TextManager.ParseInputTypes(TextManager.Get("Holdable.FreePlacement")))
            -- The colours are there only once the text has been read. The key comes first, in a colour of its own.
            freePlacement = {label=words.SanitizedValue}
            local key = words.RichTextData and words.RichTextData[1]
            if key then freePlacement.key, freePlacement.color = freePlacement.label:sub(1, key.EndIndex + 1), key.Color end
        end
    end
    if not user.IsKeyDown(InputType.Aim) then pressed = nil end
    if not item then
        if editor then
            idle(user)
        elseif not click then
            Hook.Remove("think", "VoidTraitor.Wiring")
        end
        return
    end
    if not user.CanInteract or (not editor and not Game.ServerSettings.AllowRewiring) then target, drag = nil, nil return end
    local now = Timer.GetTime()
    if not spool and not editor then
        if now >= requested then send(item) requested = now + 2 end
        return
    end
    if working then
        if now >= working.finish then
            working = nil
        else
            user.AnimController.UpdateUseItem(false, working.at, Vector2(0, 20 * (now * 4 % 1)))
            user.UpdateHUDProgressBar(working.item, working.at, 1 - (working.finish - now) / cutTime, red, green, "")
        end
    end
    local wire = tool.GetComponentString("Wire")
    cutting = not wire
    if wire and not editor and now >= nextStock then
        supplies(user)
        nextStock = now + 0.3
    end
    target = nil
    -- With an item in the other hand, a screwdriver for a panel say, wires show nothing; the ends of a wire stay usable.
    -- Cutters next to a roll are there to cut a joint into a wire; the editor needs no tool for it.
    aside = right ~= item and right or left ~= item and left
    tapping = wire and (editor or aside and aside.Prefab.Identifier.Value == "vt_wirecutters")
    local cursor = (editor and Game.SubEditorScreen or Game.GameScreen).Cam.ScreenToWorld(PlayerInput.MousePosition)
    -- Held down and moved along the wire, the cutters mark what they take, up to the longest cut, once let go.
    if drag then
        if PlayerInput.PrimaryMouseButtonHeld() and not drag.item.Removed then
            local sub = drag.item.Submarine
            local _, along = locate(drag.points, cursor - sub.DrawPosition - sub.HiddenSubPosition)
            preview(drag, drag.start, along, user)
            target = drag
            return
        end
        if not drag.far and not drag.item.Removed then
            send(item, drag)
            if not editor then work(drag, now) end
        end
        drag = nil
    end
    if user.HasSelectedAnyItem or GUI.MouseOn or inventory.IsMouseOnInventory or GUI.InputBlockingMenuOpen
        or GUI.KeyboardDispatcher.Subscriber or GUI.DisableHUD then return end
    if now >= nextScan then
        scan(user, wire)
        nextScan = now + 0.2
    end
    -- A run placed freely offers no ends or wires, only a joint being placed.
    target = not freeRun(wire) and choose(cursor, user) or nil
    local pin = wire and (wire.Connections[1] or wire.Connections[2])
    if not pin then placing = 0 end
    if not target and pin and pin.Item.Submarine then
        -- Nothing, a joint here, and in the editor the end here.
        local kinds = choices(kind(wire))
        places = #kinds + (editor and 2 or 1)
        if switched() then placing = (placing + 1) % places end
        if placing > 0 then target = placeHere(cursor, user, pin.Item.Submarine, kinds[placing]) end
    end
    if target then
        -- Otherwise the same click also picks up or uses the item the game focuses under the cursor, red hint or not.
        user.DisableFocusingOnEntities = true
        if PlayerInput.PrimaryMouseButtonDown() and not working then
            -- A click on a red hint does nothing, and the focus stays away until the button is let go.
            click = item
            if not target.blocked and not target.far then
                if cutting and target.points and not target.takeAll then
                    drag, target.start = target, target.along
                else
                    send(item, target)
                    if target.place then placing = 0 end
                    if not editor and (cutting or target.tap) then work(target, now) end
                end
            end
        end
    end
end

-- The game works out every frame where the next node of the roll in hand goes, on the half grid: placed freely it goes
-- exactly where the cursor is (Wire.GetAttachPosition without RoundNode, within the same 150 reach), with Shift held
-- it lines up.
Hook.Patch("VoidTraitor.WireStraight", wireType, "Update", function(w)
    local user = Character.Controlled
    if w.Item ~= tool or not user or w.Item.ParentInventory ~= user.Inventory then return end
    local last
    for node in w.GetNodes() do last = node end
    if not last then return end
    if freeRun(w) then
        local reach = user.CursorWorldPosition - user.WorldPosition
        local length = math.sqrt(reach.X*reach.X + reach.Y*reach.Y)
        if length > 150 then reach = reach * (150 / length) end
        local free = user.Position + reach
        w.newNodePos = w.newNodePos + free - wireClass.RoundNode(free)
    end
    if PlayerInput.IsShiftDown() then w.newNodePos = straight(last, w.newNodePos) end
end, Hook.HookMethodType.After)

-- A run placed freely has no grid, as an item being attached freely has none.
Hook.Patch("VoidTraitor.WireGrid", "Barotrauma.Submarine", "DrawGrid", function(_, args)
    if tool and not tool.Removed and freeRun(tool.GetComponentString("Wire")) then args.PreventExecution = true end
end, Hook.HookMethodType.Before)

-- A run counts as an item being placed, so the free placement key does not show the interaction labels then either.
Hook.Patch("VoidTraitor.WirePlacing", "Barotrauma.Items.Components.Holdable", "IsBeingPlacedBy", function(holdable, ptable)
    local w = holdable.Item == tool and tool.GetComponentString("Wire")
    if w and (w.Connections[1] == nil) ~= (w.Connections[2] == nil) then ptable.ReturnValue = true end
end, Hook.HookMethodType.After)

-- The game lets a wire fall off the wall once it is plugged into nothing any more (see Traitormod.WireStay in
-- features/wiring.lua). A wire on its way into an inventory is dropped without a transform. A roll being run, which is
-- active, has no inventory either while the game swaps it with another item.
local lifted
Hook.Patch("VoidTraitor.WireStay", "Barotrauma.Item", "Drop", function(item, args)
    if editor or item.ParentInventory or not item.HasTag("electricalwire") then return end
    local w = item.GetComponentString("Wire")
    if w.Hidden or w.IsActive or away[w] or #nodesOf(w) < 2 then return end
    if not args["setTransform"] then
        lifted = w
        return
    end
    -- Thrown out of a panel, it hangs there no longer; the panel tells the server when the button is let go.
    local user = args["dropper"]
    local panel = user and user.SelectedItem and user.SelectedItem.GetComponentString("ConnectionPanel")
    if panel then panel.DisconnectedWires.Remove(w) end
    args.PreventExecution = true
end, Hook.HookMethodType.Before)

Hook.Patch("VoidTraitor.WireLifted", "Barotrauma.Item", "Drop", function() lifted = nil end, Hook.HookMethodType.After)

-- A device taken off the wall or removed leaves its wires there, a run led from it too, on the server as well (letGo in
-- features/wiring.lua), which tells how they hang.
local function letGo(item, panel)
    if editor or not panel then return end
    local kept = {}
    for w in panel.GetAllWires() do
        local inventory = w.Item.ParentInventory
        local run = inventory and LuaUserData.IsTargetType(inventory.Owner, "Barotrauma.Character")
        if (run or not inventory and #nodesOf(w) > 1) and not w.Hidden and w.Item.HasTag("electricalwire") then kept[#kept+1] = w end
    end
    for _, w in ipairs(kept) do w.RemoveConnection(item) end
end
local panelType = "Barotrauma.Items.Components.ConnectionPanel"
Hook.Patch("VoidTraitor.WireDetach", "Barotrauma.Items.Components.Pickable", "DropConnectedWires", function(pickable)
    letGo(pickable.Item, pickable.Item.GetComponentString("ConnectionPanel"))
end, Hook.HookMethodType.Before)
Hook.Patch("VoidTraitor.WireRemoved", panelType, "RemoveComponentSpecific", function(panel) letGo(panel.Item, panel) end, Hook.HookMethodType.Before)

-- Putting the roll away mid-run leaves the wire on the wall on the server; the game would first clear the run here and
-- show the wire drop until the server's answer comes. A run still at its start is cleared on both sides. In the editor
-- a wire taken out of the hand goes, as in the game.
for _, method in ipairs({"Unequip", "Drop"}) do
    Hook.Patch("VoidTraitor.WireKeep" .. method, wireType, method, function(w, args)
        if editor or not w.Item.HasTag("electricalwire") or w == lifted or w.Length < 16 then return end
        w.IsActive = false
        away[w] = true
        -- Item.Drop has already let the roll fall at the player's feet.
        if w.Item.body then w.Item.body.Enabled = false end
        args.PreventExecution = true
    end, Hook.HookMethodType.Before)
end

-- The wire under the cursor, and the wires of a free end under it, are lit the way the game lights an item in focus:
-- drawn with the world, so walls and darkness hide them as they hide the wire itself. The game clears the light every
-- update, so it is set again right before each frame is drawn.
Hook.Patch("VoidTraitor.WireLight", editor and "Barotrauma.SubEditorScreen" or "Barotrauma.GameScreen", "Draw",
    {"System.Double", "Microsoft.Xna.Framework.Graphics.GraphicsDevice", "Microsoft.Xna.Framework.Graphics.SpriteBatch"}, function()
    if not target or target.item.Removed then return end
    if target.points then target.item.IsHighlighted = true end
    for _, item in ipairs(target.lines or {}) do
        if not item.Removed then item.IsHighlighted = true end
    end
end, Hook.HookMethodType.Before)

-- In the sub editor a click on a wire also selects it or drags its nodes. With cutters in hand it only cuts, and at a
-- joint an empty hand moves the joint.
if editor then
    Hook.Patch("VoidTraitor.WireEditing", wireType, "UpdateEditing", {"System.Collections.Generic.List`1[[Barotrauma.Items.Components.Wire]]"}, function(_, args)
        if tool and cutting or not tool and editor.steer() then args.PreventExecution = true end
    end, Hook.HookMethodType.Before)
end

-- The panel predicts a drop locally. Refuse before the wire leaves the hand.
Hook.Patch("VoidTraitor.WirePanel", wireType, "TryConnect", function(w, args)
    if not args["addNode"] or not args["sendNetworkEvent"] or not spool or w.Item ~= tool then return end
    local user, item = Character.Controlled, args["newConnection"].Item
    if not user or not item.Submarine or tool.ParentInventory ~= user.Inventory then return end
    local reason
    if not user.CanInteractWith(item) then
        reason = text.Blocked
    elseif w.Connections[1] or w.Connections[2] then
        local last
        for node in w.GetNodes() do last = node end
        if last then
            supplies(user)
            local delta = wireClass.RoundNode(item.Position) - item.Submarine.HiddenSubPosition - last
            local cost = math.floor(w.Length + math.sqrt(delta.X*delta.X + delta.Y*delta.Y) + 0.5)
            if cost > available then reason = text.Short end
        end
    end
    if reason then
        notice, untilTime = reason, Timer.GetTime() + 1.6
        args.PreventExecution = true
        return false
    end
end, Hook.HookMethodType.Before)

-- The server finishes a wire that this inventory may still hold. The game takes a connected wire out of the inventory
-- only through its picker, which is unset here; otherwise the delayed inventory sync drops the wire later and that drop
-- clears its connections.
Hook.Patch("VoidTraitor.WireFinished", panelType, "ClientEventRead", function(panel)
    for c in panel.Connections do
        for w in c.Wires do
            if w.Connections[1] and w.Connections[2] and w.DropOnConnect and w.Item.ParentInventory then
                w.Item.ParentInventory.RemoveItem(w.Item)
            end
            steady(w)
        end
    end
end, Hook.HookMethodType.After)

Hook.Patch("VoidTraitor.WireSteady", wireType, "ClientEventRead", steady, Hook.HookMethodType.After)

-- The game uses what both hands hold on a click, so one spent on a target places no node of a roll in the other hand.
Hook.Patch("VoidTraitor.WireTap", wireType, "Use", function(w, args)
    if target or click then
        args.PreventExecution = true
        return false
    end
    -- Wire.Update already computes a boat-relative node outside, but requires a background structure.
    local user = args["character"]
    if user and user == Character.Controlled and not user.Submarine and w.Item == tool and user.CanInteract
        and not w.Locked and Game.ServerSettings.AllowRewiring then
        local pin = w.Connections[1] or w.Connections[2]
        if pin and pin.Item.Submarine then w.canPlaceNode = true end
    end
end, Hook.HookMethodType.Before)

-- As the game takes back the last node, a new press of the right button then takes back the joint this roll has
-- just placed. The game calls this every frame the button is held, so only the first call of a press counts, and
-- before the game's own handler, which removes a node in the same call.
Hook.Patch("VoidTraitor.WireUndo", wireType, "SecondaryUse", function(w, args)
    local user = args["character"]
    if w.Item ~= tool or not user or user ~= Character.Controlled or pressed then return end
    pressed = true
    local pin = w.Connections[1] or w.Connections[2]
    if not pin or pin.Item.ID ~= placedJoints[#placedJoints] then return end
    local count = 0
    for _ in w.GetNodes() do count = count + 1 end
    if count <= 1 then
        placedJoints[#placedJoints] = nil
        send(tool, {item=pin.Item, undo=true})
    end
end, Hook.HookMethodType.Before)

-- The hints stack up from just above the hotbar, or above the buttons an admin ghost has there.
local function hintBottom(user)
    local ghost = Common.IsAdminGhost() and rawget(_G, GHOST_STATE_KEY)
    if ghost and not ghost.Disabled and ghost.ButtonRoot then return ghost.ButtonRoot.Rect.Top end
    -- Only the pockets count: the sub editor raises the hotbar, but not the slots of worn items (CreateDummyCharacter).
    local top, slot, types = 0, 0, user.Inventory.SlotTypes
    for position in user.Inventory.SlotPositions do
        slot = slot + 1
        if types[slot] == InvSlotType.Any and position.Y > top then top = position.Y end
    end
    -- Item state bars are drawn above the slots.
    return top - layout.Padding / 2 - inventory.ContainedIndicatorHeight
end

Hook.Patch("VoidTraitor.WiringHUD", "Barotrauma.CharacterHUD", "Draw", function(_, args)
    if GUI.DisableHUD then return end
    local now = Timer.GetTime()
    local show = notice and now < untilTime
    -- The editor knows no limits; there an empty hand may point at something to delete.
    local ready = tool and not tool.Removed and (spool or editor)
    if not show and not ready and not target then return end
    local user, cam, sb = args["character"], args["cam"], args["spriteBatch"]
    if user ~= Character.Controlled then return end
    local font = GUI.Style.SmallFont
    local y = hintBottom(user) - Common.GetGap() - font.LineHeight - 4
    local function line(label, color)
        GUI.DrawString(sb, Vector2(math.floor((main.GraphicsWidth-font.MeasureString(label).X)/2), math.floor(y)), label, color, background, 4, font)
        y = y - font.LineHeight - 10
    end
    if show then line(notice, yellow) end
    if ready and not editor and not Game.ServerSettings.AllowRewiring then return line(text.Forbidden, red) end
    -- A run placed freely shows no hints, as the game shows none for an item being attached freely.
    if ready and freeRun(tool.GetComponentString("Wire")) then line = function() end end
    if ready and not cutting then
        if supply then line(supply, green) end
        local w = tool.GetComponentString("Wire")
        local pin = w.Connections[1] or w.Connections[2]
        if pin and pin.Item.Submarine then
            local p, count = nil, 0
            for node in w.GetNodes() do p, count = node, count + 1 end
            if p then
                if supply then
                    local sub = pin.Item.Submarine
                    local delta = (target and (target.spot or target.point) or user.WorldPosition - sub.Position - sub.HiddenSubPosition) - p
                    local used = w.Length + math.sqrt(delta.X*delta.X+delta.Y*delta.Y)
                    line(string.format(text.Route, used/100, math.max(0, available-used)/100), used > available and red or yellow)
                    line(text.Anchor, yellow)
                end
                if not user.HasSelectedAnyItem and (not target or target.place) then
                    if not target then line(string.format(editor and text.EditorJointHint or text.JointHint, modeKey(), places), yellow) end
                    -- As for an item being attached (Holdable.DrawHUD): at the place it goes to, gone once the key is held.
                    if freePlacement and not freeRun(w) then
                        local sub = pin.Item.Submarine
                        local at = (target and target.point or w.newNodePos) + sub.DrawPosition + sub.HiddenSubPosition
                        at = cam.WorldToScreen(at - Vector2(2, GUI.yScale * 30))
                        GUI.DrawString(sb, at, freePlacement.label, GUI.Style.TextColorNormal.Value, Color.Black * 0.7, 2, font)
                        if freePlacement.key then GUI.DrawString(sb, at, freePlacement.key, freePlacement.color, nil, 0, font) end
                    end
                end
                if count <= 1 and pin.Item.ID == placedJoints[#placedJoints] then line(text.UndoJoint, yellow) end
            end
        end
    end
    local sub = target and not target.item.Removed and (target.sub or target.item.Submarine)
    if sub then
        -- The wire itself is lit in the world (VoidTraitor.WireLight); the cutters mark the piece they take in red.
        local piece = cutting and not target.takeAll and target.piece
        local color = (target.blocked or target.far) and red or (target.takeAll or piece) and yellow
            or (cutting or target.remove) and red or green
        local offset = sub.DrawPosition + sub.HiddenSubPosition
        local function polyline(points, c, width)
            for i = 2, #points do
                GUI.DrawLine(sb, cam.WorldToScreen(points[i-1]+offset), cam.WorldToScreen(points[i]+offset), c, 0, width)
            end
        end
        local function mark(p, c)
            GUI.DrawRectangle(sb, cam.WorldToScreen(p+offset)-Vector2(7,7), Vector2(14,14), c, false, 0, 2)
        end
        if piece then
            polyline(piece, red, 6)
            mark(target.edge, red)
        end
        mark(target.spot or target.point, piece and red or color)
        line(target.hint, color)
        if target.move then line(target.move, yellow) end
        if piece and not drag then line(editor and text.EditorDragHint or string.format(text.DragHint, most/100), yellow) end
    elseif ready and cutting and not aside and not user.HasSelectedAnyItem then
        line(text.CutHint, yellow)
    end
end, Hook.HookMethodType.Before)

-- As cutters do not take a long wire whole, none longer than one roll comes out of a panel, and the server refuses it.
-- The game carries a wire out only while it may be used (Inventory.UpdateDragging, Character.CanInteractWith), which a
-- locked one may not; the lock is this client's own, and lasts while the wire is dragged.
Hook.Patch("VoidTraitor.WirePull", panelType, "DrawConnections", function(panel)
    local w = connection.DraggingConnected
    if editor or tooLong or not w or w.Locked or not loose(w) or not w.Item.HasTag("electricalwire") or w.Item.ParentInventory then return end
    if not spool then
        local now = Timer.GetTime()
        if now >= requested then send() requested = now + 2 end
        return
    end
    if math.floor(w.Length + 0.5) <= spool then return end
    tooLong = w
    w.Locked = true
    notice, untilTime = string.format(text.TooLong, spool/100), Timer.GetTime() + 2.5
    Hook.Add("think", "VoidTraitor.WirePull", function()
        local user = Character.Controlled
        if connection.DraggingConnected == w and user and user.SelectedItem == panel.Item then return end
        w.Locked = false
        tooLong = nil
        Hook.Remove("think", "VoidTraitor.WirePull")
    end)
end, Hook.HookMethodType.Before)

-- A wire to a joint or sleeve is named after the devices it leads to beyond it, and one with a free end says so.
Hook.Patch("VoidTraitor.WireLabel", connectionType, "GetWireLabel", function(_, ptable)
    local w, own = ptable["wire"], ptable["connection"]
    local recipient = w.OtherConnection(own)
    if w.Item.IsDisabled then return end
    if not recipient then
        if not w.Locked and not w.Item.ParentInventory then ptable.ReturnValue = RawLString(text.Nowhere) end
        return
    end
    if not meets[recipient.Item.Prefab.Identifier.Value] then return end
    local now = Timer.GetTime()
    local cached = labels[w]
    if not cached or cached.own ~= own or now >= cached.time then
        local seen, queue, found = {[recipient.Item] = true}, {recipient.Item}, {}
        if own then seen[own.Item] = true end
        while #queue > 0 do
            for c in table.remove(queue).GetComponentString("ConnectionPanel").Connections do
                for x in c.Wires do
                    local far = x ~= w and x.OtherConnection(c)
                    if far and not seen[far.Item] then
                        seen[far.Item] = true
                        if meets[far.Item.Prefab.Identifier.Value] then
                            queue[#queue+1] = far.Item
                        else
                            found[#found+1] = far.Item.Name .. " (" .. far.DisplayName.Value .. ")"
                        end
                    end
                end
            end
        end
        local label = #found == 0 and text.Nowhere or table.concat(found, ", ", 1, math.min(2, #found))
        if #found > 2 then label = label .. string.format(text.More, #found - 2) end
        label = recipient.Item.Name .. " — " .. label
        if w.Locked then label = label .. "\n" .. TextManager.Get("ConnectionLocked").Value end
        cached = {own=own, time=now + 1, value=RawLString(label)}
        labels[w] = cached
    end
    ptable.ReturnValue = cached.value
end, Hook.HookMethodType.After)

local function start()
    Hook.Remove("think", "VoidTraitor.Wiring")
    Hook.Add("think", "VoidTraitor.Wiring", update)
end
Hook.Add("item.equip", "VoidTraitor.Wiring", function(item, user)
    if user == Character.Controlled and inHand(item) then start() end
end)
-- A boat is loaded with the body of a wire plugged into nothing on.
Hook.Add("roundStart", "VoidTraitor.Wiring", function()
    for item in Item.ItemList do
        local w = item.HasTag("electricalwire") and item.GetComponentString("Wire")
        if w and loose(w) then steady(w) end
    end
    start()
end)
Hook.Add("roundEnd", "VoidTraitor.Wiring", function()
    Hook.Remove("think", "VoidTraitor.Wiring")
    Hook.Remove("think", "VoidTraitor.WirePull")
    away, nearby, tool, target, click, notice, spool, requested, placing, labels, working, drag, tooLong = {}, {}, nil, nil, nil, nil, nil, 0, 0, {}, nil, nil, nil
    -- A test of the boat goes back to the sub editor, which has no start of its own.
    if editor then Timer.NextFrame(start) end
end)
-- The game works out the length of a loaded wire and what to draw of it only once it is plugged in somewhere (Wire.Load,
-- Connection.InitializeFromLoaded). One with both its ends free would be there unseen.
Hook.Patch("VoidTraitor.WireLoaded", wireType, "Load", function(w) w.UpdateSections() end, Hook.HookMethodType.After)
-- The editor has no round, and an empty hand there still points at things to delete.
if Game.RoundStarted or editor then start() end
