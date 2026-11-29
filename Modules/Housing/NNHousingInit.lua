--[[
    Housing Unlock — завершение tutorial-квестов жилья

    Что делает:
      • При логине и перезагрузке Eluna завершает tutorial-квесты жилья (91863, 91968, 91969),
        чтобы не появлялся сплэш-скрин «Начать обучение».

    Примечания:
      • Mirror vars (`housingServiceEnabled`, `housingMarketEnabled` и др.) отправляются
        нативно ядром C++ в AuthHandler::SendMirrorVars().
      • Клиентские addon-сообщения `SKIP_HOUSING_TUTORIALS` / `OPEN_HOUSING_DASHBOARD` и
        устаревший пакет SMSG_MIRROR_VARS удалены (в ядре 12.1.5 опкод сменился, а
        собственный Housing UI в клиентских TOC отсутствует).
]]

if not _G.NN_BOOTSTRAP_ACTIVE then return end

local NobleNext = require("NobleNext")

if _G.NN_MOD_HOUSING_BOOTSTRAPPED then
    return package.loaded["Modules.Housing.NNHousingInit"] or {}
end
_G.NN_MOD_HOUSING_BOOTSTRAPPED = true

-- ---------------------------------------------------------------------------
-- Constants
-- ---------------------------------------------------------------------------
local PLAYER_EVENT_ON_LOGIN = 3
local QUEST_STATUS_REWARDED = 6
local HOUSING_TUTORIAL_QUESTS = { 91863, 91968, 91969 }

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
local function completeHousingTutorialQuests(player)
    if not player then return end
    for _, questId in ipairs(HOUSING_TUTORIAL_QUESTS) do
        if player:GetQuestStatus(questId) ~= QUEST_STATUS_REWARDED then
            player:SetQuestStatus(questId, QUEST_STATUS_REWARDED)
        end
    end
end

-- ---------------------------------------------------------------------------
-- Events
-- ---------------------------------------------------------------------------
local function OnLogin(_, player)
    completeHousingTutorialQuests(player)
end

local function OnLuaStateOpen()
    local online = GetPlayersInWorld()
    if type(online) ~= "table" then return end
    for i = 1, #online do
        completeHousingTutorialQuests(online[i])
    end
end

NobleNext.OnReload("HousingUnlock", OnLuaStateOpen)

-- ---------------------------------------------------------------------------
-- Register (WORLD state only)
-- ---------------------------------------------------------------------------
if GetStateMapId() == -1 then
    RegisterPlayerEvent(PLAYER_EVENT_ON_LOGIN, OnLogin)
    NobleNext.RegisterModule("HousingUnlock", { layer = "Modules", tutorialQuests = #HOUSING_TUTORIAL_QUESTS })
    NobleNext.Log("HousingUnlock", string.format(
        "ON_LOGIN (%d), OnReload registered; tutorial quests=%d.",
        PLAYER_EVENT_ON_LOGIN,
        #HOUSING_TUTORIAL_QUESTS
    ))
end
