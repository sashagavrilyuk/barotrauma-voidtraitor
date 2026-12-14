if SERVER or not Game.IsMultiplayer then return end

local text = select(2, ...).Language.Wiring
local net = "VoidTraitor_Wiring"
local inventory = LuaUserData.CreateStatic("Barotrauma.Inventory")
local main = LuaUserData.CreateStatic("Barotrauma.GameMain")
local CONFIG, CUT, TAP, REPAIR, SHORT, BLOCKED = 0, 1, 2, 3, 4, 5
local green, yellow, red = Color(119, 245, 193), Color(255, 215, 116), Color(255, 118, 92)
local background = Color(10, 19, 24, 230)
local spool, gap, tool, target, notice
local nearby, index = {}, 1
local nextScan, nextStock, requested, untilTime = 0, 0, 0, 0
local supply, available, count, cutting, click
local wireType = "Barotrauma.Items.Components.Wire"
LuaUserData.MakeMethodAccessible(LuaUserData.RegisterType(wireType), "RoundNode")
local wireClass = LuaUserData.CreateStatic(wireType)

local function send(item, choice)
    local msg = Networking.Start(net)
    msg.WriteUInt16(item.ID)
    msg.WriteUInt16(choice and choice.item.ID or 0)
    if choice then
        msg.WriteSingle(choice.point.X)
        msg.WriteSingle(choice.point.Y)
    end
    Networking.Send(msg)
end

Networking.Receive(net, function(msg)
    local code, amount = msg.ReadByte(), msg.ReadUInt16()
    if code == CONFIG then
        spool, gap = amount, msg.ReadUInt16()
        return
    end
    nextScan, nextStock = 0, 0
    notice = code == CUT and string.format(text.Received, amount/100) or code == TAP and text.Done
        or code == REPAIR and text.Repaired or code == SHORT and text.Short or text.Blocked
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

-- Only retain geometry inside arm's reach. The screen cursor is tested against these segments, not every item.
local function scan(user, sub, wire)
    nearby = {}
    local pos = user.Position - sub.HiddenSubPosition
    local free = wire and not wire.Connections[1] and not wire.Connections[2]
    if not Submarine.VisibleEntities then return end
    for i in Submarine.VisibleEntities do
        if i.Submarine == sub and i ~= tool and not i.Removed and not i.IsHidden and LuaUserData.IsTargetType(i, "Barotrauma.Item") then
            if free and i.Prefab.Identifier.Value == "vt_wireend" then
                local p = i.Position - sub.HiddenSubPosition
                if math.abs(pos.X-p.X) < 170 and math.abs(pos.Y-p.Y) < 170 then
                    nearby[#nearby+1] = {item=i, point=p, label=string.format(text.Join, stock(i)/100)}
                end
            elseif i.HasTag("electricalwire") and not i.ParentInventory then
                local w = i.GetComponentString("Wire")
                if w and not w.Hidden and not w.HiddenInGame and not w.Locked and w.Length >= 17
                    and w.MinNodePosition.X <= pos.X+165 and w.MaxNodePosition.X >= pos.X-165
                    and w.MinNodePosition.Y <= pos.Y+165 and w.MaxNodePosition.Y >= pos.Y-165 then
                    local a, b = w.Connections[1], w.Connections[2]
                    if a and b and a.IsPower == b.IsPower and not a.Item.IsHidden and not b.Item.IsHidden then
                        local points = {}
                        for p in w.GetNodes() do points[#points+1] = p end
                        local name = (a.IsPower and text.Power or text.Signal) .. "  " .. a.Item.Name .. " — " .. b.Item.Name
                        local action = cutting and string.format(text.Cut, math.min(gap, math.floor(w.Length+0.5)-16)/100) or text.Tap
                        nearby[#nearby+1] = {item=i, points=points, label=action .. "  ·  " .. name}
                    end
                end
            end
        end
    end
end

local function choose(mouse, pos)
    local hits = {}
    for _, entry in ipairs(nearby) do
        local points, best = entry.points, 100
        if points then
            entry.point = nil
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
                    end
                end
            end
        else
            best = (entry.point.X-mouse.X)^2 + (entry.point.Y-mouse.Y)^2
        end
        local p = entry.point
        if p and not entry.item.Removed and (points or best < 900) and (p.X-pos.X)^2 + (p.Y-pos.Y)^2 <= 22500 then
            entry.delta = points and best or -1
            hits[#hits+1] = entry
        end
    end
    if #hits == 0 then index = 1 return end
    table.sort(hits, function(a,b)
        if a.delta == b.delta then return a.item.ID < b.item.ID end
        return a.delta < b.delta
    end)
    if index > #hits then index = 1 end
    if PlayerInput.MouseWheelUpClicked() then
        index = index % #hits + 1
    elseif PlayerInput.MouseWheelDownClicked() then
        index = (index - 2) % #hits + 1
    end
    local hit = hits[index]
    hit.hint = hit.label .. (#hits > 1 and string.format(text.Cycle, index, #hits) or "")
    return hit
end

local function update()
    local user = Character.Controlled
    if not user or not user.Inventory then
        tool, target = nil, nil
        return
    end
    local item = inHand(user.Inventory.GetItemInLimbSlot(InvSlotType.RightHand)) or inHand(user.Inventory.GetItemInLimbSlot(InvSlotType.LeftHand))
    if tool ~= item then
        tool, target, click, supply = item, nil, nil, nil
        nearby, index, nextScan, nextStock = {}, 1, 0, 0
    end
    if not item then
        Hook.Remove("think", "VoidTraitor.Wiring")
        return
    end
    if not user.CanInteract or not Game.ServerSettings.AllowRewiring then target = nil return end
    local now = Timer.GetTime()
    if not spool then
        if now >= requested then send(item) requested = now + 2 end
        return
    end
    local wire = tool.GetComponentString("Wire")
    cutting = not wire
    if wire and now >= nextStock then
        supplies(user)
        nextStock = now + 0.3
    end
    if not PlayerInput.PrimaryMouseButtonHeld() then click = nil end
    target = nil
    local sub = user.Submarine
    if not sub or user.HasSelectedAnyItem or GUI.MouseOn or inventory.IsMouseOnInventory or GUI.InputBlockingMenuOpen
        or GUI.KeyboardDispatcher.Subscriber or GUI.DisableHUD then return end
    if now >= nextScan then
        scan(user, sub, wire)
        nextScan = now + 0.2
    end
    local mouse = Game.GameScreen.Cam.ScreenToWorld(PlayerInput.MousePosition) - sub.DrawPosition - sub.HiddenSubPosition
    target = choose(mouse, user.Position - sub.HiddenSubPosition)
    if target and PlayerInput.PrimaryMouseButtonDown() then
        click = item
        send(item, target)
    end
end

-- The panel predicts a drop locally. Refuse before the wire leaves the hand.
Hook.Patch("VoidTraitor.WirePanel", wireType, "TryConnect", function(w, args)
    if not args["addNode"] or not args["sendNetworkEvent"] or not spool or w.Item ~= tool then return end
    local user, item = Character.Controlled, args["newConnection"].Item
    if not user or not user.Submarine or tool.ParentInventory ~= user.Inventory then return end
    local reason
    if not user.CanInteractWith(item) then
        reason = text.Blocked
    elseif w.Connections[1] or w.Connections[2] then
        local last
        for node in w.GetNodes() do last = node end
        if last then
            supplies(user)
            local delta = wireClass.RoundNode(item.Position) - user.Submarine.HiddenSubPosition - last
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

Hook.Patch("VoidTraitor.WireTap", wireType, "Use", function(w, args)
    if w.Item == tool and (target or click) then
        args.PreventExecution = true
        return false
    end
end, Hook.HookMethodType.Before)

Hook.Patch("VoidTraitor.WiringHUD", "Barotrauma.CharacterHUD", "Draw", function(_, args)
    if GUI.DisableHUD then return end
    local now = Timer.GetTime()
    local show = notice and now < untilTime
    if not show and (not tool or tool.Removed or not spool) then return end
    local user, cam, sb = args["character"], args["cam"], args["spriteBatch"]
    if user ~= Character.Controlled or not user.Submarine then return end
    local font = GUI.Style.SmallFont
    local y = main.GraphicsHeight * 0.72
    local function line(label, color)
        GUI.DrawString(sb, Vector2(math.floor((main.GraphicsWidth-font.MeasureString(label).X)/2), math.floor(y)), label, color, background, 4, font)
        y = y - font.LineHeight - 10
    end
    if show then line(notice, yellow) end
    if not tool or tool.Removed or not spool then return end
    if not cutting and supply then
        line(supply, green)
        local w = tool.GetComponentString("Wire")
        if w.Connections[1] or w.Connections[2] then
            local p
            for node in w.GetNodes() do p = node end
            if p then
                local delta = (target and target.point or user.Position-user.Submarine.HiddenSubPosition) - p
                local used = w.Length + math.sqrt(delta.X*delta.X+delta.Y*delta.Y)
                line(string.format(text.Route, used/100, math.max(0, available-used)/100), used > available and red or yellow)
            end
        end
    end
    if target and not target.item.Removed then
        local color = cutting and red or green
        local offset = user.Submarine.DrawPosition + user.Submarine.HiddenSubPosition
        local points = target.points
        if points then
            for i = 2, #points do
                GUI.DrawLine(sb, cam.WorldToScreen(points[i-1]+offset), cam.WorldToScreen(points[i]+offset), color, 0, 3)
            end
        end
        GUI.DrawRectangle(sb, cam.WorldToScreen(target.point+offset)-Vector2(7,7), Vector2(14,14), color, false, 0, 2)
        line(target.hint, color)
    elseif cutting and not user.HasSelectedAnyItem then
        line(text.CutHint, yellow)
    end
end, Hook.HookMethodType.Before)

local function start()
    Hook.Remove("think", "VoidTraitor.Wiring")
    Hook.Add("think", "VoidTraitor.Wiring", update)
end
Hook.Add("item.equip", "VoidTraitor.Wiring", function(item, user)
    if user == Character.Controlled and inHand(item) then start() end
end)
Hook.Add("roundStart", "VoidTraitor.Wiring", start)
Hook.Add("roundEnd", "VoidTraitor.Wiring", function()
    Hook.Remove("think", "VoidTraitor.Wiring")
    nearby, tool, target, click, notice, spool, requested = {}, nil, nil, nil, nil, nil, 0
end)
if Game.RoundStarted then start() end
