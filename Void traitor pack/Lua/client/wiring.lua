if SERVER or not Game.IsMultiplayer then return end

local Common = select(2, ...)
local text = Common.Language.Wiring
local net = "VoidTraitor_Wiring"
local inventory = LuaUserData.CreateStatic("Barotrauma.Inventory")
local main = LuaUserData.CreateStatic("Barotrauma.GameMain")
local layout = LuaUserData.CreateStatic("Barotrauma.HUDLayoutSettings")
local connectionPanel = LuaUserData.CreateStatic("Barotrauma.Items.Components.ConnectionPanel")
local GHOST_STATE_KEY = "VoidTraitorGhostRolesGuiState"
local CONFIG, CUT, LINK, REPAIR, SHORT, BLOCKED, LIMIT, JOINT, UNJOINT = 0, 1, 2, 3, 4, 5, 6, 7, 8
local green, yellow, red = Color(119, 245, 193), Color(255, 215, 116), Color(255, 118, 92)
local background = Color(10, 19, 24, 230)
local ends = {vt_wireend = true, vt_powerjoint = true, vt_signaljoint = true, vt_powersplice = true, vt_signalsplice = true}
local spool, gap, extend, cutTime, tool, target, notice, working
local nearby, index, labels, placedJoints = {}, 1, {}, {}
local nextScan, nextStock, requested, untilTime = 0, 0, 0, 0
local supply, available, count, cutting, click, aside, placing, pressed
local wireType = "Barotrauma.Items.Components.Wire"
local descriptor = LuaUserData.RegisterType(wireType)
LuaUserData.MakeMethodAccessible(descriptor, "RoundNode")
LuaUserData.MakeFieldAccessible(descriptor, "canPlaceNode")
local wireClass = LuaUserData.CreateStatic(wireType)
local connectionType = "Barotrauma.Items.Components.Connection"
local connection = LuaUserData.CreateStatic(connectionType)

-- Without a tool the server answers with its limits, or takes the chosen wire down from the open panel.
local function send(item, choice)
    local msg = Networking.Start(net)
    msg.WriteUInt16(item and item.ID or 0)
    msg.WriteUInt16(choice and choice.item.ID or 0)
    if choice and (choice.points or choice.place) then
        msg.WriteSingle(choice.point.X)
        msg.WriteSingle(choice.point.Y)
        if choice.points then msg.WriteBoolean(choice.takeAll == true) end
    elseif item and choice then
        msg.WriteByte(choice.join and 1 or choice.joint and 2 or choice.undo and 3 or choice.joinJoint and 4 or choice.branch and 5 or 0)
    end
    Networking.Send(msg)
end

Networking.Receive(net, function(msg)
    local code, amount = msg.ReadByte(), msg.ReadUInt16()
    if code == CONFIG then
        spool, gap, extend, cutTime = amount, msg.ReadUInt16(), msg.ReadUInt16(), msg.ReadUInt16() / 1000
        return
    end
    nextScan, nextStock = 0, 0
    -- A joint placed on the run comes with its ID, so the right button can take it back.
    if code == JOINT and amount > 0 then placedJoints[#placedJoints + 1] = amount end
    notice = code == CUT and string.format(text.Received, amount/100) or code == LINK and text.Done
        or code == REPAIR and text.Repaired or code == SHORT and text.Short or code == LIMIT and text.Limit
        or code == JOINT and text.Joint or code == UNJOINT and text.JointRemoved or text.Blocked
    untilTime = Timer.GetTime() + 1.6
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

-- An open end offers only the side its own wire uses; a joint offers its single connection.
local function socket(item, pin)
    local open = item.Prefab.Identifier.Value == "vt_wireend"
    for c in item.GetComponentString("ConnectionPanel").Connections do
        if (not pin or c.IsPower == pin.IsPower) and (not open or wireCount(c) > 0) then return c end
    end
end

-- Only retain geometry inside arm's reach. The screen cursor is tested against these segments, not every item.
local function scan(user, wire)
    nearby = {}
    local pin = wire and (wire.Connections[1] or wire.Connections[2])
    local boat = user.Submarine or (pin and pin.Item.Submarine)
    local positions = {}
    if not Submarine.VisibleEntities then return end
    for i in Submarine.VisibleEntities do
        local sub = i.Submarine
        if sub and (not boat or sub == boat) and i ~= tool and not i.Removed and not i.IsHidden and LuaUserData.IsTargetType(i, "Barotrauma.Item") then
            local pos = positions[sub]
            if not pos then
                pos = user.WorldPosition - sub.Position - sub.HiddenSubPosition
                positions[sub] = pos
            end
            local id = i.Prefab.Identifier.Value
            if wire and ends[id] then
                local p = i.Position - sub.HiddenSubPosition
                local c = math.abs(pos.X-p.X) < 170 and math.abs(pos.Y-p.Y) < 170 and not (pin and pin.Item == i) and socket(i, pin)
                if c then
                    -- An open end of a cut keeps the cost of its gap in its condition. Wiring on from it takes the
                    -- line elsewhere; healing the cut, with or without a joint for more wires, keeps it.
                    local cut = id == "vt_wireend" and i.ConditionPercentage < 100
                    if not pin and cut then
                        nearby[#nearby+1] = {item=i, point=p, join=true, rank=1, label=string.format(text.Join, stock(i)/100)}
                        nearby[#nearby+1] = {item=i, point=p, joinJoint=true, rank=2, label=string.format(text.JoinJoint, stock(i)/100)}
                    end
                    -- A second wire between two points that one wire already joins is refused by the server.
                    local twin = false
                    if pin then
                        for x in c.Wires do
                            local far = x.OtherConnection(c)
                            if far and far.Item == pin.Item then twin = true end
                        end
                    end
                    if twin then
                        nearby[#nearby+1] = {item=i, point=p, blocked=true, label=text.Linked}
                    elseif wireCount(c) < c.MaxWires then
                        local label = pin and (cut and text.Redirect or text.Finish) or (cut and text.Reroute or text.Start)
                        nearby[#nearby+1] = {item=i, point=p, label=label}
                        if pin and cut then
                            nearby[#nearby+1] = {item=i, point=p, branch=true, rank=1, label=string.format(text.Branch, stock(i)/100)}
                        end
                    elseif id ~= "vt_wireend" then
                        nearby[#nearby+1] = {item=i, point=p, blocked=true, label=text.JointFull}
                    end
                    if not pin and id == "vt_wireend" and not cut then
                        nearby[#nearby+1] = {item=i, point=p, joint=true, rank=2, label=text.MakeJoint}
                    end
                end
            elseif cutting and ends[id] and id ~= "vt_wireend" then
                local p = i.Position - sub.HiddenSubPosition
                if math.abs(pos.X-p.X) < 170 and math.abs(pos.Y-p.Y) < 170 then
                    nearby[#nearby+1] = {item=i, point=p, removeJoint=true, label=text.RemoveJoint}
                end
            elseif (cutting or not pin) and i.HasTag("electricalwire") and not i.ParentInventory then
                local w = i.GetComponentString("Wire")
                if w and not w.Hidden and not w.HiddenInGame
                    and w.MinNodePosition.X <= pos.X+165 and w.MaxNodePosition.X >= pos.X-165
                    and w.MinNodePosition.Y <= pos.Y+165 and w.MaxNodePosition.Y >= pos.Y-165 then
                    local a, b = w.Connections[1], w.Connections[2]
                    local pin = a or b
                    if (not a or not a.Item.IsHidden) and (not b or not b.Item.IsHidden)
                        and ((a and b) or (cutting and (not a or not b) and i.body and not i.body.Enabled)) then
                        local points = {}
                        for p in w.GetNodes() do points[#points+1] = p end
                        local name = not pin and text.Loose or pin.IsPower and text.Power or text.Signal
                        -- As with the vanilla wiring overlay, the devices at both ends show only through electrician's goggles.
                        if connectionPanel.ShouldDebugDrawWiring and a and b then name = name .. "  " .. a.Item.Name .. " — " .. b.Item.Name end
                        nearby[#nearby+1] = {item=i, wire=w, points=points, name=name, blocked=not cutting or w.Locked, locked=w.Locked,
                            unplugged=not a or not b, detached=not pin}
                    end
                end
            end
        end
    end
end

-- Cutting next to an open cut widens it, as long as the gap stays below one roll.
local function cutLabel(hit)
    for _, c in ipairs(hit.unplugged and {} or {hit.wire.Connections[1], hit.wire.Connections[2]}) do
        local e = c.Item
        if e.Prefab.Identifier.Value == "vt_wireend" and e.ConditionPercentage < 100 and wireCount(c) == 1 then
            local p, first, last = e.Position - e.Submarine.HiddenSubPosition, hit.points[1], hit.points[#hit.points]
            local atStart = (first.X-p.X)^2 + (first.Y-p.Y)^2 < (last.X-p.X)^2 + (last.Y-p.Y)^2
            local remaining = atStart and hit.along or hit.total - hit.along
            local room = spool - 1 - stock(e)
            if remaining >= 1 and remaining <= extend and room > 0 then
                local taken = math.min(remaining, room)
                if hit.total - taken < gap then return string.format(text.Remove, hit.total/100) end
                return string.format(text.Widen, taken/100)
            end
        end
    end
    -- A piece shorter than a cut goes along with it.
    local start = math.floor(hit.along - gap/2 + 0.5)
    local finish = start + gap
    if start < gap then start = 0 end
    if hit.total - finish < gap then finish = hit.total end
    if start == 0 or finish == hit.total then return string.format(text.Remove, (finish - start)/100) end
    return string.format(text.Cut, gap/100)
end

local function choose(cursor, user)
    local hits = {}
    local sub, mouse, pos
    for _, entry in ipairs(nearby) do
        if not entry.item.Removed and entry.item.Submarine and (not user.Submarine or user.Submarine == entry.item.Submarine)
            and not (aside and (entry.points or entry.removeJoint)) then
            if sub ~= entry.item.Submarine then
                sub = entry.item.Submarine
                mouse = cursor - sub.DrawPosition - sub.HiddenSubPosition
                pos = user.WorldPosition - sub.Position - sub.HiddenSubPosition
            end
            local points, best = entry.points, 100
            if points then
                entry.point = nil
                local run = 0
                for j = 2, #points do
                    local a, b = points[j-1], points[j]
                    local x, y = b.X-a.X, b.Y-a.Y
                    local d = x*x+y*y
                    if d > 0 then
                        local f = math.max(0, math.min(1, ((mouse.X-a.X)*x+(mouse.Y-a.Y)*y)/d))
                        local dx, dy = a.X+f*x-mouse.X, a.Y+f*y-mouse.Y
                        if dx*dx+dy*dy < best then
                            best = dx*dx+dy*dy
                            entry.point = Vector2(a.X+f*x, a.Y+f*y)
                            entry.along = run + f*math.sqrt(d)
                        end
                        run = run + math.sqrt(d)
                    end
                end
                entry.total = run
            else
                best = (entry.point.X-mouse.X)^2 + (entry.point.Y-mouse.Y)^2
            end
            local p = entry.point
            -- The ends of a cut lie half a cut either side of the click, and the server wants them within reach too.
            local reach = (points and cutting) and 150 - gap/2 or 150
            if p and (points or best < 900) and (p.X-pos.X)^2 + (p.Y-pos.Y)^2 <= reach*reach then
                entry.delta = points and best or -1
                if not entry.detached then hits[#hits+1] = entry end
                -- Taking the whole wire is a choice of its own only where an ordinary cut would leave part of it.
                local start = points and entry.along - gap/2
                if cutting and points and not entry.locked and entry.total <= spool and math.min(entry.along, entry.total-entry.along) <= gap
                    and (entry.detached or start >= gap or entry.total - start - gap >= gap) then
                    hits[#hits+1] = {item=entry.item, point=p, points=points, delta=best, name=entry.name, total=entry.total, takeAll=true}
                end
            end
        end
    end
    if #hits == 0 then index = 1 return end
    table.sort(hits, function(a,b)
        if a.delta ~= b.delta then return a.delta < b.delta end
        if a.item ~= b.item then return a.item.ID < b.item.ID end
        if a.takeAll ~= b.takeAll then return b.takeAll == true end
        -- On an open end, starting or finishing a wire comes first, then healing a cut, then a joint.
        return (a.rank or 0) < (b.rank or 0)
    end)
    if index > #hits then index = 1 end
    if PlayerInput.MouseWheelUpClicked() then
        index = index % #hits + 1
    elseif PlayerInput.MouseWheelDownClicked() then
        index = (index - 2) % #hits + 1
    end
    local hit = hits[index]
    local label = hit.label
    if hit.points then
        local action = hit.takeAll and string.format(text.TakeAll, hit.total/100)
            or hit.blocked and (hit.locked and text.Locked or text.CutFirst) or cutLabel(hit)
        label = action .. "  ·  " .. hit.name
    end
    hit.hint = label .. (#hits > 1 and string.format(text.Cycle, index, #hits) or "")
    return hit
end

-- While a wire is being run, the wheel offers a joint at the cursor, which ends the run there.
local function placeHere(cursor, user, sub)
    local point = cursor - sub.DrawPosition - sub.HiddenSubPosition
    local pos = user.WorldPosition - sub.Position - sub.HiddenSubPosition
    local far = (point.X-pos.X)^2 + (point.Y-pos.Y)^2 > 150*150
    return {item=tool, sub=sub, point=point, place=true, blocked=far, hint=far and text.PointBack or text.PlaceJoint}
end

local function update()
    local user = Character.Controlled
    if not user or not user.Inventory then
        tool, target = nil, nil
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
        tool, target, supply, placing, working = item, nil, nil, false, nil
        nearby, index, nextScan, nextStock, placedJoints = {}, 1, 0, 0, {}
    end
    if not user.IsKeyDown(InputType.Aim) then pressed = nil end
    if not item then
        if not click then Hook.Remove("think", "VoidTraitor.Wiring") end
        return
    end
    if not user.CanInteract or not Game.ServerSettings.AllowRewiring then target = nil return end
    local now = Timer.GetTime()
    if not spool then
        if now >= requested then send(item) requested = now + 2 end
        return
    end
    -- The cutters work at the target for as long as the server takes to cut: the hands reach for it and a bar fills.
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
    if wire and now >= nextStock then
        supplies(user)
        nextStock = now + 0.3
    end
    target = nil
    -- With an item in the other hand, a screwdriver for a panel say, wires show nothing; the ends of a wire stay usable.
    aside = right ~= item and right or left ~= item and left
    if user.HasSelectedAnyItem or GUI.MouseOn or inventory.IsMouseOnInventory or GUI.InputBlockingMenuOpen
        or GUI.KeyboardDispatcher.Subscriber or GUI.DisableHUD then return end
    if now >= nextScan then
        scan(user, wire)
        nextScan = now + 0.2
    end
    local cursor = Game.GameScreen.Cam.ScreenToWorld(PlayerInput.MousePosition)
    target = choose(cursor, user)
    local pin = wire and (wire.Connections[1] or wire.Connections[2])
    if not pin then placing = false end
    if not target and pin and pin.Item.Submarine then
        if PlayerInput.MouseWheelUpClicked() or PlayerInput.MouseWheelDownClicked() then placing = not placing end
        if placing then target = placeHere(cursor, user, pin.Item.Submarine) end
    end
    if target and not target.blocked then
        -- Otherwise the same click also picks up or uses the item the game focuses under the cursor.
        user.DisableFocusingOnEntities = true
        if PlayerInput.PrimaryMouseButtonDown() and not working then
            click = item
            send(item, target)
            if target.place then placing = false end
            if cutting then
                local sub = target.item.Submarine
                working = {item=target.item, at=target.point + sub.Position + sub.HiddenSubPosition, finish=now + cutTime}
            end
        end
    end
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

-- The hanging tail of an open end takes the colour of its wire. The server does not send item colours, so each
-- client sets it when the end's wiring arrives.
local function tint(item)
    if item.Prefab.Identifier.Value ~= "vt_wireend" then return end
    for c in item.GetComponentString("ConnectionPanel").Connections do
        for w in c.Wires do
            item.SpriteColor = w.Item.SpriteColor
            return
        end
    end
end

-- The server finishes a wire that this inventory may still hold, e.g. an open end left when the roll is put away.
-- The game takes a connected wire out of the inventory only through its picker, which is unset here; otherwise
-- the delayed inventory sync drops the wire later and that drop clears its connections.
Hook.Patch("VoidTraitor.WireFinished", "Barotrauma.Items.Components.ConnectionPanel", "ClientEventRead", function(panel)
    for c in panel.Connections do
        for w in c.Wires do
            if w.Connections[1] and w.Connections[2] and w.DropOnConnect and w.Item.ParentInventory then
                w.Item.ParentInventory.RemoveItem(w.Item)
            end
        end
    end
    tint(panel.Item)
end, Hook.HookMethodType.After)

Hook.Patch("VoidTraitor.WireTap", wireType, "Use", function(w, args)
    if w.Item == tool and (target or click) then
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
    local top = 0
    for position in user.Inventory.SlotPositions do
        if position.Y > top then top = position.Y end
    end
    -- Item state bars are drawn above the slots.
    return top - layout.Padding / 2 - inventory.ContainedIndicatorHeight
end

Hook.Patch("VoidTraitor.WiringHUD", "Barotrauma.CharacterHUD", "Draw", function(_, args)
    if GUI.DisableHUD then return end
    local now = Timer.GetTime()
    local show = notice and now < untilTime
    if not show and (not tool or tool.Removed or not spool) then return end
    local user, cam, sb = args["character"], args["cam"], args["spriteBatch"]
    if user ~= Character.Controlled then return end
    local font = GUI.Style.SmallFont
    local y = hintBottom(user) - Common.GetGap() - font.LineHeight - 4
    local function line(label, color)
        GUI.DrawString(sb, Vector2(math.floor((main.GraphicsWidth-font.MeasureString(label).X)/2), math.floor(y)), label, color, background, 4, font)
        y = y - font.LineHeight - 10
    end
    if show then line(notice, yellow) end
    if not tool or tool.Removed or not spool then return end
    if not cutting and supply then
        line(supply, green)
        local w = tool.GetComponentString("Wire")
        local pin = w.Connections[1] or w.Connections[2]
        if pin and pin.Item.Submarine then
            local p, count = nil, 0
            for node in w.GetNodes() do p, count = node, count + 1 end
            if p then
                local sub = pin.Item.Submarine
                local delta = (target and target.point or user.WorldPosition - sub.Position - sub.HiddenSubPosition) - p
                local used = w.Length + math.sqrt(delta.X*delta.X+delta.Y*delta.Y)
                line(string.format(text.Route, used/100, math.max(0, available-used)/100), used > available and red or yellow)
                line(text.Anchor, yellow)
                if not target and not user.HasSelectedAnyItem then line(text.JointHint, yellow) end
                if count <= 1 and pin.Item.ID == placedJoints[#placedJoints] then line(text.UndoJoint, yellow) end
            end
        end
    end
    local sub = target and not target.item.Removed and (target.sub or target.item.Submarine)
    if sub then
        local color = target.takeAll and yellow or (cutting or target.blocked) and red or green
        local offset = sub.DrawPosition + sub.HiddenSubPosition
        local points = target.points
        if points then
            for i = 2, #points do
                GUI.DrawLine(sb, cam.WorldToScreen(points[i-1]+offset), cam.WorldToScreen(points[i]+offset), color, 0, 3)
            end
        end
        GUI.DrawRectangle(sb, cam.WorldToScreen(target.point+offset)-Vector2(7,7), Vector2(14,14), color, false, 0, 2)
        line(target.hint, color)
    elseif cutting and not aside and not user.HasSelectedAnyItem then
        line(text.CutHint, yellow)
    end
end, Hook.HookMethodType.Before)

-- The game hands a wire over from a panel only once its other end is free, which an end of ours never is. Let go
-- over the inventory, a wire that runs from the panel to our end is taken down by the server, up to one roll.
Hook.Patch("VoidTraitor.WireTakeDown", "Barotrauma.Items.Components.ConnectionPanel", "DrawConnections", function(panel)
    local w = connection.DraggingConnected
    if not w then return end
    local now = Timer.GetTime()
    if not spool then
        if now >= requested then send() requested = now + 2 end
        return
    end
    if PlayerInput.PrimaryMouseButtonHeld() or not inventory.IsMouseOnInventory or w.Locked then return end
    local device = panel.Item
    local function ours(c) return c and ends[c.Item.Prefab.Identifier.Value] and c end
    local a, b = w.Connections[1], w.Connections[2]
    local pin = ours(a) or ours(b)
    local other = a
    if pin == a then other = b end
    if not pin or (other and other.Item ~= device) then return end
    local hanging = other ~= nil
    for x in panel.DisconnectedWires do hanging = hanging or x == w end
    if not hanging then return end
    if math.floor(w.Length + 0.5) > spool then
        notice, untilTime = string.format(text.TooLong, spool/100), now + 2.5
    else
        send(nil, {item=w.Item})
    end
end, Hook.HookMethodType.Before)

-- A wire to one of our ends or joints is named after the devices it leads to beyond them.
Hook.Patch("VoidTraitor.WireLabel", connectionType, "GetWireLabel", function(_, ptable)
    local w, own = ptable["wire"], ptable["connection"]
    local recipient = w.OtherConnection(own)
    if not recipient or w.Item.IsDisabled or not ends[recipient.Item.Prefab.Identifier.Value] then return end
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
                        if ends[far.Item.Prefab.Identifier.Value] then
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
-- Ends that were already wired before this client joined have no wiring event to tint them.
local function tintAll()
    for item in Item.ItemList do tint(item) end
end
Hook.Add("roundStart", "VoidTraitor.Wiring", function()
    tintAll()
    start()
end)
Hook.Add("roundEnd", "VoidTraitor.Wiring", function()
    Hook.Remove("think", "VoidTraitor.Wiring")
    nearby, tool, target, click, notice, spool, requested, placing, labels, working = {}, nil, nil, nil, nil, nil, 0, false, {}, nil
end)
if Game.RoundStarted then
    tintAll()
    start()
end
