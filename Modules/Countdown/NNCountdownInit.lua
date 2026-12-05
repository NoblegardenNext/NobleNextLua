-----------------------------------------------------------------------------------
-- COUNTDOWN — групповой/рейдовый отсчёт с нативным Blizzard-таймером (сервер)
-----------------------------------------------------------------------------------
-- Проблема WoW 12.1.5: клиент вне группы показывает отсчёт сам, но в группе/рейде
-- CMSG_DO_COUNTDOWN сервером не рассылается — остальные участники таймер не видят.
--
-- Поток:
--   клиент: `/countdown <n>` (Blizzard_ChatFrameBase/Shared/SlashCommands.lua:1616)
--           или кнопка «Обратный отсчёт» в рейде
--           (Blizzard_CompactRaidFrameManager.lua:1262, DoCountdown(10))
--           -> C_PartyInfo.DoCountdown
--           -> хук в Modules/Countdown/NNCountdownClient.lua
--           -> AIO.Handle("NNCountdown", "Start", seconds)
--   сервер (этот файл): Handlers.Start(player, seconds) валидирует значение,
--           троттлит по группе (1000 мс, отмена 0 — всегда сразу) и рассылает
--           каждому участнику:
--           AIO.Handle(member, "NNCountdown", "Show", seconds, name, guid)
--   клиенты: Handlers.Show -> TimerTracker_OnEvent(TimerTracker,
--           "START_PLAYER_COUNTDOWN" | "CANCEL_PLAYER_COUNTDOWN", ...) —
--           нативный Blizzard-таймер (Blizzard_FrameXML/Timer.lua:181-196).
--
-- Регистрация: 00_NobleNext.lua MODULES -> "Modules.Countdown.NNCountdownInit".
-- Дополнительных команд/событий нет: единственный вход — AIO-хендлер "Start".
-----------------------------------------------------------------------------------

if not _G.NN_BOOTSTRAP_ACTIVE then return end

local NobleNext = require("NobleNext")

if not NobleNext.IsMainState() then
    return {}
end

if _G.NN_MOD_COUNTDOWN_BOOTSTRAPPED then
    return package.loaded["Modules.Countdown.NNCountdownInit"] or {}
end
_G.NN_MOD_COUNTDOWN_BOOTSTRAPPED = true

local AIO = NobleNext.AIO

local M = {}

-- ---------------------------------------------------------------------------
-- Константы
-- ---------------------------------------------------------------------------
local HANDLER_NAME = "NNCountdown"
local HANDLER_METHOD = "Show"

-- Защита от спама: 1 сообщение на группу в секунду. Отмена (0) — вне лимита.
local THROTTLE_MS = 1000

-- Допустимые значения (как у клиента): целое 0..3600 секунд.
local MIN_SECONDS = 0
local MAX_SECONDS = 3600

M.HANDLER_NAME = HANDLER_NAME
M.THROTTLE_MS = THROTTLE_MS
M.MIN_SECONDS = MIN_SECONDS
M.MAX_SECONDS = MAX_SECONDS

-- ---------------------------------------------------------------------------
-- Логирование (NobleNext.Log* есть не во всех окружениях/тестах)
-- ---------------------------------------------------------------------------
local function logDebug(details)
    if type(NobleNext.LogDebug) == "function" then
        NobleNext.LogDebug("Countdown", tostring(details))
    end
end

local function logError(details)
    if type(NobleNext.LogError) == "function" then
        NobleNext.LogError("Countdown", tostring(details))
    end
end

-- ---------------------------------------------------------------------------
-- Время / ключ группы / валидация
-- ---------------------------------------------------------------------------
local function nowMs()
    if type(GetCurrTime) == "function" then
        local ok, value = pcall(GetCurrTime)
        if ok and type(value) == "number" and value == value
            and math.abs(value) ~= math.huge then
            return value
        end
    end
    return os.time() * 1000
end

--- Троттлинг ведётся на группу, чтобы 40 участников рейда не дали 40 рассылок.
local function groupKey(group)
    if group ~= nil and type(group.GetGUID) == "function" then
        local ok, guid = pcall(group.GetGUID, group)
        if ok and guid ~= nil then
            return tostring(guid)
        end
    end
    if group ~= nil and type(group.GetLeaderGUID) == "function" then
        local ok, guid = pcall(group.GetLeaderGUID, group)
        if ok and guid ~= nil then
            return "leader:" .. tostring(guid)
        end
    end
    return "unknown"
end

--- Принимает только конечное целое 0..3600; иначе nil. AIO-payload — недоверенный.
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

local function playerName(player)
    if type(player.GetName) == "function" then
        local ok, name = pcall(player.GetName, player)
        if ok and name ~= nil then
            return tostring(name)
        end
    end
    return ""
end

local function playerGuid(player)
    if type(player.GetGUID) == "function" then
        local ok, guid = pcall(player.GetGUID, player)
        if ok and guid ~= nil then
            return tostring(guid)
        end
    end
    return ""
end

local function playerGroup(player)
    if type(player.GetGroup) == "function" then
        local ok, group = pcall(player.GetGroup, player)
        if ok then
            return group
        end
    end
    return nil
end

local function groupMembers(group)
    if type(group.GetMembers) == "function" then
        local ok, members = pcall(group.GetMembers, group)
        if ok and type(members) == "table" then
            return members
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- AIO-обработчик "Start" (вызывается клиентом)
-- ---------------------------------------------------------------------------
local Handlers
if AIO and type(AIO.AddHandlers) == "function" then
    Handlers = AIO.AddHandlers(HANDLER_NAME, {})
else
    -- Без AIO рассылать некуда; модуль всё равно возвращаем, чтобы bootstrap
    -- не падал (M.Handlers останется nil — тесты это проверяют отдельно).
    Handlers = nil
    logError("AIO is unavailable; group countdown broadcast is disabled")
end

M.Handlers = Handlers

-- [groupKey] = последний успешный Start в миллисекундах
local lastSentAt = {}

local function sendToPlayer(member, seconds, senderName, senderGuid)
    if member == nil then
        return false
    end
    if not AIO or type(AIO.Handle) ~= "function" then
        return false
    end
    -- AIO.Handle assert'ит userdata и валидирует блок; pcall, чтобы сбой одного
    -- участника не прерывал рассылку остальным.
    local ok = pcall(AIO.Handle, member, HANDLER_NAME, HANDLER_METHOD,
        seconds, senderName, senderGuid)
    return ok
end

--- Handlers.Start(player, seconds) — запускает/отменяет отсчёт у всей группы/рейда.
--- @return boolean sent true, если хотя бы одному участнику сообщение ушло.
local function StartCountdown(player, seconds)
    if player == nil then
        return false
    end

    local group = playerGroup(player)
    if not group then
        -- Вне группы: нативный solo-отсчёт клиента работает сам.
        return false
    end

    local value = NormalizeSeconds(seconds)
    if value == nil then
        logDebug("ignored invalid countdown value: " .. tostring(seconds))
        return false
    end

    local key = groupKey(group)
    local now = nowMs()

    if value == 0 then
        -- Отмена всегда проходит сразу и не занимает троттл-слот: следующий
        -- запуск отсчёта не должен упираться в отмену.
        lastSentAt[key] = nil
    else
        local last = lastSentAt[key]
        if last ~= nil and now >= last and (now - last) < THROTTLE_MS then
            logDebug(string.format("throttled countdown for group %s", key))
            return false
        end
        lastSentAt[key] = now
    end

    local members = groupMembers(group)
    if not members then
        logError("group:GetMembers() is unavailable; countdown not broadcast")
        return false
    end

    local senderName = playerName(player)
    local senderGuid = playerGuid(player)

    local sent = 0
    for index = 1, #members do
        -- GetMembers() на сервере отдаёт только участников с активной сессией
        -- (in World), т.е. онлайн-игроков.
        if sendToPlayer(members[index], value, senderName, senderGuid) then
            sent = sent + 1
        end
    end

    logDebug(string.format("countdown=%d sender=%s group=%s members=%d sent=%d",
        value, senderName, key, #members, sent))

    return sent > 0
end

if Handlers ~= nil then
    function Handlers.Start(player, seconds)
        return StartCountdown(player, seconds)
    end
end

-- Удобный алиас для тестов/локальной интеграции.
M.Start = StartCountdown

--- Сброс троттлинга: без аргумента — весь, с группой/ключом — только для неё.
function M.ClearThrottle(group)
    if group == nil then
        for key in pairs(lastSentAt) do
            lastSentAt[key] = nil
        end
        return
    end
    if type(group) == "table" and type(group.GetGUID) == "function" then
        lastSentAt[groupKey(group)] = nil
        return
    end
    lastSentAt[tostring(group)] = nil
end

-- ---------------------------------------------------------------------------
-- Регистрация
-- ---------------------------------------------------------------------------
if type(NobleNext.RegisterModule) == "function" then
    NobleNext.RegisterModule("Countdown", {
        layer = "Modules",
        aio   = HANDLER_NAME,
    })
end

return M
