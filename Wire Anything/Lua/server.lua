-- The server takes what the clients ask for, tells them what became of it, and watches what the game itself lets a player
-- do with a wire in a panel.
local Wires, limits, loadRules = ...

local componentEvent = LuaUserData.CreateStatic("Barotrauma.Item+ComponentStateEventData", true)
local main = LuaUserData.CreateStatic("Barotrauma.GameMain")
LuaUserData.RegisterType("Barotrauma.KarmaManager")
local effectEvent = LuaUserData.CreateStatic("Barotrauma.Item+ApplyStatusEffectEventData", true)
LuaUserData.RegisterType("System.Collections.Generic.HashSet`1[[Barotrauma.Items.Components.Wire]], System.Collections")
-- ServerLog.MessageType.Wiring
local LOG_WIRING = 5

local net = {}
-- The wire carried out of a panel within the read under way.
local taken

function net.controlled(client) return client.InGame and client.Character or nil end

function net.allowed() return Game.RoundStarted and Game.ServerSettings.AllowRewiring end

function net.reply(client, code, amount)
    if not client.InGame then return end
    local msg = Networking.Start(Wires.ANSWER)
    msg.WriteByte(code)
    msg.WriteUInt16(amount or 0)
    Networking.Send(msg, client.Connection)
end

-- What is plugged into an item has changed.
function net.panel(item)
    Networking.CreateEntityEvent(item, componentEvent.__new(item.GetComponentString("ConnectionPanel"), nil))
end

-- The nodes of a wire have changed.
function net.wire(w) w.CreateNetworkEvent() end

-- The game tells the clients of a condition only once it has changed by more than one percent (Item.SetCondition), half
-- a metre of a roll of fifty.
function net.state(item) item.CreateStatusEvent(false) end

function net.colour(item)
    Networking.CreateEntityEvent(item, Item.ChangePropertyEventData(item.SerializableProperties[Identifier("SpriteColor")], item))
end

-- As when a wire is unplugged in a panel, a player who takes many apart in a minute loses karma.
function net.disconnected(user, w) main.Server.KarmaManager.OnWireDisconnected(user, w) end

-- Everyone nearby hears the cutters snip: each client plays the sound of their OnSevered effect.
function net.snip(user, tool)
    Networking.CreateEntityEvent(tool, effectEvent.__new(ActionType.OnSevered, tool.GetComponentString("Holdable"), user, nil, nil, nil))
end

-- A roll put away mid-run hangs on the wall: its owner's client puts off what the server says of an inventory it has just
-- changed itself.
function net.hung(user, item)
    for client in Client.ClientList do
        if client.Character == user then net.reply(client, Wires.HUNG, item.ID) end
    end
end

function net.tookDown(item) taken = item end

function net.log(line) Game.Log(line, LOG_WIRING) end

local Rules = loadRules(net)

local function findItem(id)
    local item = Entity.FindEntityByID(id)
    return item and LuaUserData.IsTargetType(item, "Barotrauma.Item") and item or nil
end

local function readPoint(msg)
    local x, y = msg.ReadSingle(), msg.ReadSingle()
    if math.abs(x) < 100000 and math.abs(y) < 100000 then return Vector2(x, y) end
end

Networking.Receive(Wires.REQUEST, function(msg, client)
    local tool, target = findItem(msg.ReadUInt16()), findItem(msg.ReadUInt16())
    local action, power, whole = msg.ReadByte(), msg.ReadBoolean(), msg.ReadBoolean()
    local point, edge = readPoint(msg), readPoint(msg)
    if not point or not edge then return end
    Rules.request(client, {tool = tool, target = target, action = action, power = power, whole = whole, point = point, edge = edge})
end)

-- The game drops the wire from the hand while attaching the second end.
-- Remember the candidate only for the duration of this one panel edit.
local edits, plugged = {}, {}
local panelType = "Barotrauma.Items.Components.ConnectionPanel"
Hook.Patch("WireAnything.PanelRead", panelType, "ServerEventRead", function(panel, args)
    edits[panel] = Rules.runInHand(args["c"], panel.Item)
    local list = {}
    for w in panel.GetAllWires() do list[#list + 1] = w end
    plugged[panel] = list
end, Hook.HookMethodType.Before)

Hook.Patch("WireAnything.PanelDone", panelType, "ServerEventRead", function(panel, args)
    local w, list = edits[panel], plugged[panel] or {}
    edits[panel], plugged[panel] = nil, nil
    if w and not Wires.loose(w) and w.IsConnectedTo(panel.Item) then Rules.finishInPanel(args["c"], w) end
    for _, x in ipairs(list) do Rules.unplugged(x) end
end, Hook.HookMethodType.After)

-- A wire too long to be carried out of a panel is refused only inside this read, so the answer takes no other access to
-- the wire away.
local receiving, refused
Hook.Patch("WireAnything.PullRead", "Barotrauma.Inventory", "ServerEventRead", function(_, args)
    receiving, refused, taken = args["sender"], nil, nil
end, Hook.HookMethodType.Before)

Hook.Patch("WireAnything.Pull", "Barotrauma.Item", "CanClientAccess", function(item, ptable)
    if not ptable.ReturnValue or not receiving or ptable["c"] ~= receiving or item.ParentInventory or not item.HasTag("electricalwire") then return end
    local w = item.GetComponentString("Wire")
    if Rules.tooLong(w) then
        refused = w
        ptable.ReturnValue = false
    end
end, Hook.HookMethodType.After)

Hook.Patch("WireAnything.Pulled", "Barotrauma.Inventory", "ServerEventRead", function()
    local client, back, item = receiving, refused, taken
    receiving, refused, taken = nil, nil, nil
    if not Game.RoundStarted then return end
    if item and not item.Removed and item.ParentInventory then
        Rules.tookDown(client, item)
    elseif back then
        Rules.putBack(client, back)
    end
end, Hook.HookMethodType.After)

Hook.Add("roundEnd", "WireAnything.Server", function() edits, plugged = {}, {} end)
Hook.Add("client.disconnected", "WireAnything.Server", Rules.forget)
