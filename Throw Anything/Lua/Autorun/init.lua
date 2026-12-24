local path, mod = ...

local function setting(kind, name)
    local found, value = ConfigService.TryGetConfig(kind, mod.Package, name)
    assert(found, "Throw Anything: LuaCs did not load the setting " .. name)
    return value
end

local T = assert(loadfile(path .. "/Lua/throwing.lua"))()
local function loadRules(controlled, notify)
    return assert(loadfile(path .. "/Lua/rules.lua"))(T, controlled, notify)
end
local grenadeArc = setting(SettingBase.Boolean, "GrenadeArc")

if SERVER then
    assert(loadfile(path .. "/Lua/server.lua"))(T, loadRules, grenadeArc)
    return
end

-- in singleplayer the default place key, X, switches to the previous character of the crew
local placeKey = Game.IsMultiplayer and "PlaceKey" or "PlaceKeySingleplayer"
assert(loadfile(path .. "/Lua/client.lua"))(T, loadRules, grenadeArc,
    setting(SettingControl, "ThrowKey"), setting(SettingControl, placeKey))
