--[[ Modules/Countdown/NNCountdownClient.lua — клиентский AIO-скрипт группового отсчёта

    Рассылается клиенту через AIO.AddAddon() (см. 00_NobleNext.lua: список
    MODULES содержит "Modules.Countdown.NNCountdownClient"). На сервере в main
    state AddAddon() регистрирует файл и возвращает true — тело ниже выполняется
    только на клиенте.

    ВАЖНО: до AIO.AddAddon() нельзя проверять NN_BOOTSTRAP_ACTIVE — на клиенте
    этого флага нет, иначе файл не зарегистрируется на сервере.

    Зачем это нужно (WoW 12.1.5):
      • `/countdown <time>` (Blizzard_ChatFrameBase/Shared/SlashCommands.lua:1616)
        и кнопка «Обратный отсчёт» в рейде
        (Blizzard_CompactRaidFrameManager.lua:1262, DoCountdown(10)) вызывают
        C_PartyInfo.DoCountdown(number);
      • вне группы клиент показывает таймер сам (локальный solo-отсчёт), но в
        группе/рейде CMSG_DO_COUNTDOWN сервером не рассылается, поэтому
        остальные участники отсчёт не видят.

    Решение:
      1) хук C_PartyInfo.DoCountdown (идемпотентно, флаг NN_COUNTDOWN_HOOKED);
      2) если игрок в группе/рейде — AIO.Handle("NNCountdown", "Start", seconds)
         на сервер (NNCountdownInit.lua);
      3) сервер рассылает "Show" каждому участнику группы/рейда;
      4) каждый клиент запускает НАТИВНЫЙ Blizzard-таймер, вызывая
         TimerTracker_OnEvent с событием START_PLAYER_COUNTDOWN (или
         CANCEL_PLAYER_COUNTDOWN для 0) — ровно так, как это делает
         Blizzard_FrameXML/Timer.lua:181-196 при получении события от сервера.

    Канал: AIO "NNCountdown" / метод "Show":
        Show(seconds, senderName, senderGuid) — секунды, имя и GUID инициатора.
    Публичный глобал для локальной интеграции/тестов:
        _G.NobleNextCountdown.Show(seconds, senderName, senderGuid)
]]

local AIO = AIO or require("AIO")
if AIO.AddAddon() then
    return
end

-- Идемпотентность: AIO может повторно выполнить код аддона (reload init), а
-- повторный AddHandlers() для того же имени запрещён (assert в AIO.RegisterEvent).
if _G.NN_COUNTDOWN_HOOKED then
    return
end
_G.NN_COUNTDOWN_HOOKED = true

local Handlers = AIO.AddHandlers("NNCountdown", {})

local MIN_SECONDS = 0
local MAX_SECONDS = 3600

-- Fallback-тип таймера, если Enum.StartTimerType.PlayerCountdown недоступен.
local FALLBACK_PLAYER_COUNTDOWN_TYPE = 3

-- ---------------------------------------------------------------------------
-- Общие хелперы
-- ---------------------------------------------------------------------------
local function Print(message)
    message = tostring(message or "")
    local frame = _G.DEFAULT_CHAT_FRAME
    if frame and type(frame.AddMessage) == "function" then
        local ok = pcall(frame.AddMessage, frame, message)
        if ok then
            return
        end
    end
    if type(print) == "function" then
        pcall(print, message)
    end
end

local function HasCallable(table_, key)
    return type(table_) == "table" and type(table_[key]) == "function"
end

--- 12.1.5: IsInGroup() возвращает true и для группы, и для рейда. IsInRaid()
--- добавлен на всякий случай (и для клиентов/моков, где IsInGroup отсутствует).
local function IsInGroupOrRaid()
    if type(IsInGroup) == "function" then
        local ok, inGroup = pcall(IsInGroup)
        if ok and inGroup then
            return true
        end
    end
    if type(IsInRaid) == "function" then
        local ok, inRaid = pcall(IsInRaid)
        if ok and inRaid then
            return true
        end
    end
    return false
end

--- Принимает только конечное целое 0..3600 (как `/countdown <time>`); иначе nil.
local function NormalizeSeconds(value)
    local seconds = tonumber(value)
    if seconds == nil or seconds ~= seconds then
        return nil
    end
    if seconds == math.huge or seconds == -math.huge then
        return nil
    end
    if seconds < MIN_SECONDS or seconds > MAX_SECONDS then
        return nil
    end
    if seconds ~= math.floor(seconds) then
        return nil
    end
    return seconds
end

local function GetPlayerCountdownTimerType()
    if type(Enum) == "table" and type(Enum.StartTimerType) == "table" then
        local value = Enum.StartTimerType.PlayerCountdown
        if type(value) == "number" then
            return value
        end
    end
    return FALLBACK_PLAYER_COUNTDOWN_TYPE
end

-- ---------------------------------------------------------------------------
-- AIO-обработчик: показать/отменить нативный Blizzard-таймер
-- ---------------------------------------------------------------------------
--- Handlers.Show(player, seconds, senderName, senderGuid) — вызывается сервером.
--- player на клиенте не нужен; первый аргумент присутствует по протоколу AIO.
function Handlers.Show(_, seconds, senderName, senderGuid)
    local value = NormalizeSeconds(seconds)
    if value == nil then
        return false
    end

    local tracker = _G.TimerTracker
    local onEvent = _G.TimerTracker_OnEvent
    if not tracker or type(onEvent) ~= "function" then
        -- Blizzard-таймер не загружен: показать нечего.
        return false
    end

    local name = tostring(senderName or "")
    local guid = tostring(senderGuid or "")

    -- seconds == 0 — отмена отсчёта (нативно это CANCEL_PLAYER_COUNTDOWN).
    if value == 0 then
        local ok = pcall(onEvent, tracker, "CANCEL_PLAYER_COUNTDOWN", guid, true, name)
        return ok
    end

    -- Основной путь: ровно то, что делает Blizzard_FrameXML/Timer.lua:191-193
    -- при получении START_PLAYER_COUNTDOWN от сервера.
    local ok = pcall(onEvent, tracker, "START_PLAYER_COUNTDOWN", guid, value, value, true, name)
    if ok then
        return true
    end

    -- Fallback: клиент без PlayerCountdown-события — общий таймер.
    -- (Enum.StartTimerType.PlayerCountdown или 3), timeSeconds, totalTime.
    local fallbackOk = pcall(onEvent, tracker, "START_TIMER",
        GetPlayerCountdownTimerType(), value, value)
    return fallbackOk
end

-- ---------------------------------------------------------------------------
-- Хук C_PartyInfo.DoCountdown
-- ---------------------------------------------------------------------------
--- Вне группы/рейда ничего не делает: нативный solo-отсчёт клиент запускает сам.
local function OnDoCountdown(seconds)
    if not IsInGroupOrRaid() then
        return
    end

    local value = NormalizeSeconds(seconds)
    if value == nil then
        return
    end

    if not HasCallable(AIO, "Handle") then
        return
    end

    local ok, err = pcall(AIO.Handle, "NNCountdown", "Start", value)
    if not ok then
        Print("|cffff4444[Countdown]|r не удалось отправить отсчёт: " .. tostring(err))
    end
end

local function InstallDoCountdownHook()
    if type(hooksecurefunc) ~= "function" then
        return false, "hooksecurefunc is unavailable"
    end
    if not HasCallable(_G.C_PartyInfo, "DoCountdown") then
        return false, "C_PartyInfo.DoCountdown is unavailable"
    end
    local ok, err = pcall(hooksecurefunc, _G.C_PartyInfo, "DoCountdown", OnDoCountdown)
    if not ok then
        return false, tostring(err)
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Инициализация
-- ---------------------------------------------------------------------------
local hooked, hookError = InstallDoCountdownHook()
if not hooked then
    Print("|cffff4444[Countdown]|r нативный отсчёт недоступен: " .. tostring(hookError))
end

-- Публичный глобал: локальные тесты и интеграция без AIO-транспорта.
_G.NobleNextCountdown = _G.NobleNextCountdown or {}
_G.NobleNextCountdown.Show = function(seconds, senderName, senderGuid)
    return Handlers.Show(nil, seconds, senderName, senderGuid)
end
_G.NobleNextCountdown.Handlers = Handlers
_G.NobleNextCountdown.Hooked = hooked

return _G.NobleNextCountdown
