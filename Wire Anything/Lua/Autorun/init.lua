local path, mod = ...

local function setting(kind, name)
    local found, value = ConfigService.TryGetConfig(kind, mod.Package, name)
    assert(found, "Wire Anything: LuaCs did not load the setting " .. name)
    return value
end

-- The game merges two items of a kind that are not full only where their prefab says so. The wires stay the game's own,
-- or those of a mod that replaces them, so this is set on whatever is loaded.
local function mergeRolls(prefab)
    for element in prefab.ConfigElement.Elements() do
        if element.Name.LocalName:lower() == "holdable" then
            element.Element.SetAttributeValue("canbecombined", "true")
            element.Element.SetAttributeValue("removeoncombined", "true")
        end
    end
end
for prefab in ItemPrefab.Prefabs do
    for tag in prefab.Tags do
        if tag.Value == "electricalwire" then mergeRolls(prefab) end
    end
end

local Wires = assert(loadfile(path .. "/Lua/wires.lua"))()

local function limit(name, factor)
    local value = setting(SettingBase.Int32, name)
    return function() return value.Value * factor end
end
-- Lengths in centimetres, which is what the rules count wire in, and the time of a cut in milliseconds. They are read
-- where they are needed, so what the host changes counts at once.
local limits = {spool = limit("RollLength", 100), gap = limit("ShortestCut", 1), remove = limit("WholeLength", 100), cutTime = limit("CutTime", 1)}
local longest = limit("LongestCut", 1)
function limits.most() return math.max(longest(), limits.gap()) end

if SERVER then
    assert(loadfile(path .. "/Lua/server.lua"))(Wires, limits, function(net)
        return assert(loadfile(path .. "/Lua/rules.lua"))(Wires, limits, net)
    end)
    return
end

local editor
if Game.IsSubEditor then
    editor = assert(loadfile(path .. "/Lua/editor.lua"))(Wires)
    limits = {gap = function() return editor.gap end, most = function() return math.huge end, remove = function() return math.huge end}
elseif not Game.IsMultiplayer then
    return
end
assert(loadfile(path .. "/Lua/client.lua"))(Wires, limits, setting(SettingControl, "VariantKey"), editor)
