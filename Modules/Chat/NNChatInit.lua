if not _G.NN_BOOTSTRAP_ACTIVE then return end
local N = require("NobleNext")
if not N.IsMainState() then return {} end
if _G.NN_MOD_CHAT_BOOTSTRAPPED then return end
_G.NN_MOD_CHAT_BOOTSTRAPPED = true

local spells = { common = 4000000, emote = 4000001, yell = 4000002, ad = 4000003 }
local M = {}
local function clear(player, keep)
    for _, id in pairs(spells) do
        if id ~= keep then player:RemoveAura(id) end
    end
end

function M.HandleCommand(player, command)
    if not player or type(command) ~= "string" then return true end
    local normalized = command:lower():match("^%s*%.?(.-)%s*$")
    local tail = normalized:match("^rps%s+chat%s+(.-)$")
    if normalized == "rps chat" then tail = "" end
    if tail == nil then return true end
    local mode, action = tail:match("^(%a+)%s+(%a+)$")
    local id = spells[mode]
    if not id or (action ~= "on" and action ~= "off") then
        player:SendBroadcastMessage(".rps chat common|yell|emote|ad on|off")
        return false
    end
    if action == "off" then
        player:RemoveAura(id)
    else
        clear(player, id)
        local aura = player:GetAura(id) or player:AddAura(id, player)
        -- Client renews the lease while the editor remains active. A dropped
        -- connection or UI reload must not leave a permanent typing indicator.
        if aura then aura:SetDuration(30000) end
    end
    return false
end

local function ensureWhispersOpen(player)
    if not player or type(player.SetAcceptWhispers) ~= "function" then return end
    if type(player.IsGMVisible) == "function" then
        local ok, visible = pcall(player.IsGMVisible, player)
        if ok and visible == false then return end
    end
    if type(player.IsAcceptingWhispers) == "function" then
        local ok, accepting = pcall(player.IsAcceptingWhispers, player)
        if ok and accepting == true then return end
    end
    pcall(player.SetAcceptWhispers, player, true)
end
M.EnsureWhispersOpen = ensureWhispersOpen

RegisterPlayerEvent(42, function(_, player, command) return M.HandleCommand(player, command) end)
RegisterPlayerEvent(3, function(_, player)
    clear(player)
    ensureWhispersOpen(player)
end)
RegisterPlayerEvent(4, function(_, player) clear(player) end)

-- On .reload eluna in WORLD state, restore whisper reception for already-online
-- staff characters whose extra_flags lacked PLAYER_EXTRA_ACCEPT_WHISPERS (0x0004).
if (type(GetStateMapId) ~= "function" or GetStateMapId() == -1) and type(GetPlayersInWorld) == "function" then
    local ok, players = pcall(GetPlayersInWorld)
    if ok and type(players) == "table" then
        for _, player in ipairs(players) do
            ensureWhispersOpen(player)
        end
    end
end
return M
