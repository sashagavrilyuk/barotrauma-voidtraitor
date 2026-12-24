-- Singleplayer, a test of the sub editor included: there is no server, so the client carries the rules of a round out
-- itself, for whichever character is played.
local Wires, limits, loadRules = ...

-- What the rules take for the client who asks.
local PLAYER = "singleplayer"
local alone = {}

local function nothing() end
local net = {panel = nothing, wire = nothing, state = nothing, colour = nothing, disconnected = nothing, hung = nothing, log = nothing}
function net.controlled() return Character.Controlled end
function net.allowed() return Game.RoundStarted end
function net.reply(_, code, amount) alone.answer(code, amount) end
function net.snip(user, tool) tool.ApplyStatusEffects(ActionType.OnSevered, 1, user) end

local Rules
-- The game is still moving the wire to where the player puts it.
function net.tookDown(item)
    Timer.NextFrame(function() Rules.tookDown(PLAYER, item) end)
end
Rules = loadRules(net)

function alone.request(ask) Rules.request(PLAYER, ask) end

-- A run ends in a panel: the game drops the roll from the hand while it plugs the second end in, and joins the grids at
-- both ends after that (Connection.DrawWires).
local running
Hook.Patch("WireAnything.PanelRun", "Barotrauma.Items.Components.Wire", "TryConnect", function(w, args)
    running = args["sendNetworkEvent"] and Rules.runInHand(PLAYER, args["newConnection"].Item) == w
end, Hook.HookMethodType.Before)

Hook.Patch("WireAnything.PanelDone", "Barotrauma.Items.Components.Wire", "TryConnect", function(w)
    if running and not Wires.loose(w) then
        Timer.NextFrame(function()
            if Character.Controlled and not w.Item.Removed and not Wires.loose(w) then Rules.finishInPanel(PLAYER, w) end
        end)
    end
    running = false
end, Hook.HookMethodType.After)

return alone
