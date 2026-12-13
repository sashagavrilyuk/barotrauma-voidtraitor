local extension = {}

extension.Identifier = "servermessageutf8fix"

local function getUtf8CharSize(value, index)
    local code = string.unicode(value, index)

    if code <= 0x7F then
        return 1, 1
    elseif code <= 0x7FF then
        return 2, 1
    elseif code >= 0xD800 and code <= 0xDBFF and index < #value then
        local low = string.unicode(value, index + 1)
        if low >= 0xDC00 and low <= 0xDFFF then
            return 4, 2
        end
    elseif code > 0xFFFF then
        return 4, 1
    end

    return 3, 1
end

extension.Init = function ()
    if not LuaUserData.IsRegistered("Steamworks.SteamServer") then
        LuaUserData.RegisterType("Steamworks.SteamServer")
    end

    local steamServer = LuaUserData.CreateStatic("Steamworks.SteamServer")
    local publishing = false
    local logged = false

    Hook.Patch(
        "Traitormod.ServerMessageUTF8Fix",
        "Steamworks.SteamServer",
        "SetKey",
        {"System.String", "System.String"},
        function (_, ptable)
            if publishing then return end

            local key = ptable["Key"] or ptable["key"]
            if key == nil then return end

            if key ~= "message" and key ~= "message0" then
                if string.match(key, "^message%d+$") then
                    ptable.PreventExecution = true
                end
                return
            end

            local value = (Game.ServerSettings and Game.ServerSettings.ServerMessageText)
                or ptable["Value"]
                or ptable["value"]
                or ""

            local chunkStart = 1
            local charIndex = 1
            local chunkBytes = 0
            local chunkIndex = 0

            publishing = true

            while charIndex <= #value do
                local charBytes, charLength = getUtf8CharSize(value, charIndex)

                if chunkBytes + charBytes > 127 then
                    steamServer.SetKey(
                        "message" .. chunkIndex,
                        string.sub(value, chunkStart, charIndex - 1)
                    )
                    chunkIndex = chunkIndex + 1
                    chunkStart = charIndex
                    chunkBytes = 0
                else
                    chunkBytes = chunkBytes + charBytes
                    charIndex = charIndex + charLength
                end
            end

            if chunkStart <= #value then
                steamServer.SetKey("message" .. chunkIndex, string.sub(value, chunkStart))
                chunkIndex = chunkIndex + 1
            end

            steamServer.SetKey("message" .. chunkIndex, "")
            publishing = false
            ptable.PreventExecution = true

            if not logged then
                logged = true
                Traitormod.Log("[ServerMessageUTF8Fix] Published server message in " .. tostring(chunkIndex) .. " UTF-8-safe chunks")
            end
        end,
        Hook.HookMethodType.Before
    )
end

return extension
