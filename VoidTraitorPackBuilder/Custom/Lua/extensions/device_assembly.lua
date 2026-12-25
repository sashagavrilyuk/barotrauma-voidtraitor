-- devices are built from frames, as SS14's machine frames (pack items/assembly.xml), and come apart in the game's
-- deconstructor, as those of BaroCraftables do. A frame holds a board and the parts its device needs, and the frame's
-- window, the game's CustomInterface, turns it into the device with a screwdriver
if CLIENT and not Game.IsMultiplayer then return end

-- identifier -> what detachable_devices.lua has added to the device
local devices = ...

-- board -> the device it builds, the frame it goes into and the parts it needs (identifier or tag -> amount)
local BOARDS = {
    vt_board_junctionbox = { Device = "junctionbox", Frame = "vt_frame_wall", Parts = { wire = 2, vt_capacitor = 1 } },
}
-- devices that give a board and its parts back besides the one the board builds
local ALSO_FROM_BOARD = { junctionboxswappable = "vt_board_junctionbox" }

-- a device comes apart into steel by its size and the parts of what works in it; these hold something of their own
local PARTS = {
    battery = { steel = 1, wire = 2, batterycell = 2 },
    shuttlebattery = { steel = 1, wire = 1, batterycell = 1 },
    supercapacitor = { steel = 2, wire = 2, vt_capacitor = 3 },
    chargingdock = { steel = 1, wire = 1, vt_capacitor = 1 },
    dischargecoil = { steel = 2, wire = 1, copper = 2, vt_capacitor = 2 },
}
for board, recipe in pairs(BOARDS) do
    local parts = { steel = 1, [board] = 1 }
    for part, amount in pairs(recipe.Parts) do parts[part] = amount end
    PARTS[recipe.Device] = parts
end
for device, board in pairs(ALSO_FROM_BOARD) do PARTS[device] = PARTS[BOARDS[board].Device] end

local MOTORS = { "fabricator", "deconstructor", "pump", "engine" }
-- with a connection panel next to them; without one they are beds, toilets and food
local ELECTRONICS = {
    "fabricator", "deconstructor", "sonar", "sonartransducer", "minimap", "terminal", "outpostterminal",
    "powerdistributor", "custominterface", "itemcomponent", "controller",
}
-- a light with none of these is a lamp or a sign
local MORE_THAN_LIGHT = { "itemcontainer", "controller", "repairable", "pump", "itemcomponent", "outpostterminal" }
-- nothing builds these, and a crew is lost without them: they are only moved
local VITAL = { "reactor", "steering", "oxygengenerator" }
-- parts that a device worn by more than half no longer gives, and a wreck never does
local DELICATE = { fpgacircuit = true, batterycell = true, vt_capacitor = true }
for board in pairs(BOARDS) do DELICATE[board] = true end

local function partsOf(prefab, steel)
    if PARTS[prefab.Identifier.Value] ~= nil then return PARTS[prefab.Identifier.Value] end
    local config, components = prefab.ConfigElement, {}
    for element in config.Elements() do components[string.lower(element.Name.LocalName)] = true end
    local function hasAny(names)
        for _, name in ipairs(names) do
            if components[name] then return true end
        end
        return false
    end
    if hasAny(VITAL) then return nil end

    local category = string.lower(config.GetAttributeString("category", ""))
    local light = components.lightcomponent and not hasAny(MORE_THAN_LIGHT)
    if string.find(category, "alien", 1, true) then
        return { silicon = steel, titaniumaluminiumalloy = not light and 1 or nil }
    end
    if light then return { tin = 1, aluminium = 1 } end
    if components.controller and not components.connectionpanel and not components.itemcontainer then
        return { steel = 1, organicfiber = 1 }
    end
    local parts = { steel = steel }
    if hasAny(MOTORS) then parts.copper = 2 end
    if components.connectionpanel then
        parts.wire = 1
        if hasAny(ELECTRONICS) and not string.find(category, "wrecked", 1, true) then parts.fpgacircuit = 1 end
    end
    return parts
end

-- the game reads recipes only while it loads the items, so these are written into the loaded ones, on the server and on
-- every client alike. the type of the array is registered only for that: other scripts read such arrays as Lua tables
local itemPrefab = LuaUserData.RegisterType("Barotrauma.ItemPrefab")
for _, property in ipairs({ "DeconstructItems", "AllowDeconstruct", "DeconstructTime", "DeconstructTimeInOutposts" }) do
    LuaUserData.MakePropertyAccessible(itemPrefab, property)
end
local RECIPE_TYPE = "System.Collections.Immutable.ImmutableArray`1[[Barotrauma.DeconstructItem]]"
local deconstructItem = LuaUserData.CreateStatic("Barotrauma.DeconstructItem", true)
-- identifier -> the empty recipe the device had
local taught = {}

LuaUserData.RegisterType(RECIPE_TYPE)
for identifier, device in pairs(devices) do
    local prefab = ItemPrefab.Prefabs[identifier]
    local parts = not prefab.AllowDeconstruct and partsOf(prefab, device.Class.Steel) or nil
    if parts ~= nil then
        local recipe = prefab.DeconstructItems
        taught[identifier] = recipe
        for part, amount in pairs(parts) do
            recipe = recipe.Add(deconstructItem.__new(XElement.Parse(string.format(
                '<Item identifier="%s" amount="%d" mincondition="%s"/>', part, amount, DELICATE[part] and "0.5" or "0")),
                prefab.Identifier))
        end
        prefab.DeconstructItems = recipe
        prefab.AllowDeconstruct = true
        prefab.DeconstructTime = device.Class.Time
        prefab.DeconstructTimeInOutposts = device.Class.Time
    end
end
LuaUserData.UnregisterType(RECIPE_TYPE, true)

Hook.Add("stop", "VoidTraitorPack.DeviceAssembly", function()
    for identifier, recipe in pairs(taught) do
        local prefab = ItemPrefab.Prefabs[identifier]
        prefab.DeconstructItems = recipe
        prefab.AllowDeconstruct = false
        prefab.DeconstructTime = 1
        prefab.DeconstructTimeInOutposts = 1
    end
    taught = {}
end)

local function isEmpty(item)
    for component in item.Components do
        if LuaUserData.IsTargetType(component, "Barotrauma.Items.Components.ItemContainer")
            and not component.Inventory.IsEmpty() then
            return false
        end
    end
    return true
end

-- what may be deconstructed the game's bots take off the wall with bare hands, linked or not, so a device may be only
-- while it is loose
Hook.Patch("VoidTraitorPack.DeviceAssembly.Attached", "Barotrauma.Items.Components.Holdable", "AttachToWall",
    function(holdable)
        if taught[holdable.Item.Prefab.Identifier.Value] ~= nil then holdable.Item.AllowDeconstruct = false end
    end, Hook.HookMethodType.After)
Hook.Patch("VoidTraitorPack.DeviceAssembly.Loose", "Barotrauma.Items.Components.Holdable", "DeattachFromWall",
    function(holdable)
        if taught[holdable.Item.Prefab.Identifier.Value] ~= nil then
            holdable.Item.AllowDeconstruct = isEmpty(holdable.Item)
        end
    end, Hook.HookMethodType.After)

-- a deconstructor empties what it takes apart, and so would open a locked cabinet: a device goes in empty. returns the
-- one it does not start on
local function refused(deconstructor)
    for item in deconstructor.InputContainer.Inventory.AllItems do
        if taught[item.Prefab.Identifier.Value] ~= nil then
            item.AllowDeconstruct = isEmpty(item)
            if not item.AllowDeconstruct then return item end
        end
    end
end

-- the board in a frame and the other items in it
local function contents(frame)
    local board, items = nil, {}
    for item in frame.OwnInventory.AllItems do
        if BOARDS[item.Prefab.Identifier.Value] ~= nil then board = item else items[#items + 1] = item end
    end
    return board, items
end

local function matches(item, part)
    return item.Prefab.Identifier.Value == part or item.HasTag(part)
end

-- part -> how many more the board needs; empty once the frame is complete
local function shortage(recipe, items)
    local need = {}
    for part, amount in pairs(recipe.Parts) do
        local have = 0
        for _, item in ipairs(items) do
            if matches(item, part) then have = have + 1 end
        end
        if have < amount then need[part] = amount - have end
    end
    return need
end

if SERVER then
    local componentEvent = LuaUserData.CreateStatic("Barotrauma.Item+ComponentStateEventData", true)
    -- ServerLog.MessageType.ItemInteraction
    local LOG_ITEM_INTERACTION = 1
    -- items already turning into something else, so a second click does nothing
    local busy = {}

    -- a created item is loose, so it is hung where the old one hung and the clients are told
    local function hangInPlace(identifier, at)
        local function hang(item)
            local holdable = item.GetComponentString("Holdable")
            holdable.AttachToWall()
            Networking.CreateEntityEvent(item, componentEvent.__new(holdable, nil))
        end
        local prefab = ItemPrefab.Prefabs[identifier]
        if at.Submarine ~= nil then
            Entity.Spawner.AddItemToSpawnQueue(prefab, at.Position, at.Submarine, nil, nil, hang)
        else
            Entity.Spawner.AddItemToSpawnQueue(prefab, at.WorldPosition, nil, nil, hang)
        end
    end

    local function assemble(frame, user)
        local board, items = contents(frame)
        local recipe = board ~= nil and BOARDS[board.Prefab.Identifier.Value] or nil
        if recipe == nil or recipe.Frame ~= frame.Prefab.Identifier.Value or next(shortage(recipe, items)) ~= nil
            or not frame.GetComponentString("Holdable").Attached then
            return
        end
        busy[frame] = true
        -- the device takes what its board needs; anything else falls out, the rest goes with the frame
        local left = {}
        for part, amount in pairs(recipe.Parts) do left[part] = amount end
        for _, item in ipairs(items) do
            local taken = false
            for part, amount in pairs(left) do
                if not taken and amount > 0 and matches(item, part) then
                    left[part] = amount - 1
                    taken = true
                end
            end
            if not taken then item.Drop(user) end
        end
        hangInPlace(recipe.Device, frame)
        Entity.Spawner.AddEntityToRemoveQueue(frame)
        Game.Log(user.Name .. " assembled " .. ItemPrefab.Prefabs[recipe.Device].Name.Value, LOG_ITEM_INTERACTION)
    end

    -- the game has checked that the client can reach the frame; the screwdriver and the rest are checked here
    Hook.Patch("VoidTraitorPack.DeviceAssembly.Button", "Barotrauma.Items.Components.CustomInterface", "ButtonClicked",
        function(interface, ptable)
            local item, user = interface.Item, ptable["user"]
            if not item.HasTag("vt_frame") or busy[item] or item.Removed or user == nil or user.IsDead
                or user.IsIncapacitated or not interface.HasRequiredItems(user, false) then
                return
            end
            assemble(item, user)
        end, Hook.HookMethodType.After)

    Hook.Patch("VoidTraitorPack.DeviceAssembly.Start", "Barotrauma.Items.Components.Deconstructor", "SetActive",
        function(deconstructor, ptable)
            if ptable["active"] and refused(deconstructor) ~= nil then ptable["active"] = false end
        end, Hook.HookMethodType.Before)

    -- the game logs only that a deconstructor was started
    Hook.Add("item.deconstructed", "VoidTraitorPack.DeviceAssembly", function(item, _, user, allowRemove)
        if taught[item.Prefab.Identifier.Value] == nil or not allowRemove or not item.AllowDeconstruct then return end
        Game.Log((user ~= nil and user.Name or "?") .. " took apart " .. item.Name, LOG_ITEM_INTERACTION)
    end)

    Hook.Add("roundEnd", "VoidTraitorPack.DeviceAssembly", function()
        busy = {}
    end)
    return
end

-- the game marks the slot of what a deconstructor does not take; this says why
local notEmpty, vital = TextManager.Get("vt.assembly.notempty"), TextManager.Get("vt.assembly.vital")

Hook.Patch("VoidTraitorPack.DeviceAssembly.Refused", "Barotrauma.Items.Components.Deconstructor",
    "OnActivateButtonClicked", function(deconstructor)
        if deconstructor.IsActive or deconstructor.DeconstructItemsSimultaneously then return end
        local text, item = notEmpty, refused(deconstructor)
        if item == nil then
            text = vital
            for other in deconstructor.InputContainer.Inventory.AllItems do
                if devices[other.Prefab.Identifier.Value] ~= nil and not other.AllowDeconstruct then item = other end
            end
        end
        if item == nil then return end
        GUI.AddMessage(string.gsub(text.Value, "%[name%]", function() return item.Name end), Color.Red)
    end, Hook.HookMethodType.Before)

-- the hint over a frame says what it still needs
local needBoard = TextManager.Get("vt.assembly.needboard")
local ready = TextManager.Get("vt.assembly.ready")
local need = TextManager.Get("vt.assembly.need")

Hook.Patch("VoidTraitorPack.DeviceAssembly.Hint", "Barotrauma.Item", "GetHUDTexts", function(item, ptable)
    if not ptable["recreateHudTexts"] or not item.HasTag("vt_frame") then return end
    local container = item.GetComponentString("ItemContainer")
    local board, items = contents(item)
    local recipe = board ~= nil and BOARDS[board.Prefab.Identifier.Value] or nil
    if recipe == nil then
        container.DisplayMsg = needBoard
        return
    end
    local parts = {}
    for part, amount in pairs(shortage(recipe, items)) do
        parts[#parts + 1] = amount .. " × " .. ItemPrefab.Prefabs[part].Name.Value
    end
    if #parts == 0 then
        container.DisplayMsg = ready
    else
        container.DisplayMsg = RawLString((string.gsub(need.Value, "%[parts%]", table.concat(parts, ", "))))
    end
end, Hook.HookMethodType.Before)
