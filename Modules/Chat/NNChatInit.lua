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

RegisterPlayerEvent(42, function(_, player, command) return M.HandleCommand(player, command) end)
RegisterPlayerEvent(3, function(_, player) clear(player) end)
RegisterPlayerEvent(4, function(_, player) clear(player) end)
return M
