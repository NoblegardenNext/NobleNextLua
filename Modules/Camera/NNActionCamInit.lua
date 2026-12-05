-----------------------------------------------------------------------------------
-- ACTIONCAM — серверная команда .rps actioncam
-----------------------------------------------------------------------------------
-- Включает/настраивает/выключает режим ActionCam на клиенте WoW 12.1.5.
-- На 12.1.5 клиентская `/console ActionCam on` не работает, поэтому режим
-- задаётся прямыми CVar через клиентский AIO-скрипт:
--     Modules/Camera/NNActionCamClient.lua  (AIO "NNActionCam" / "Apply")
--
-- Поток: WORLD (GetStateMapId() == -1). Player events:
--   42 ON_COMMAND — (event, player, command); player == nil для консоли
--   4  ON_LOGOUT  — сброс троттлинга и запомненного режима
--
-- Команда доступна ВСЕМ игрокам (не только GM/DM).
-----------------------------------------------------------------------------------

if not _G.NN_BOOTSTRAP_ACTIVE then return end

local NobleNext = require("NobleNext")

if not NobleNext.IsMainState() then
    return {}
end

if _G.NN_MOD_ACTIONCAM_BOOTSTRAPPED then
    return package.loaded["Modules.Camera.NNActionCamInit"] or {}
end
_G.NN_MOD_ACTIONCAM_BOOTSTRAPPED = true

local PLAYER_EVENT_ON_LOGOUT  = 4
local PLAYER_EVENT_ON_COMMAND = 42

local THROTTLE_MS = 300

local HANDLER_NAME   = "NNActionCam"
local HANDLER_METHOD = "Apply"

local COLOR_ERROR   = "|cffff4444"
local COLOR_SUCCESS = "|cff629404"
local COLOR_INFO    = "|cff00ccff"

local PREFIX = "[ActionCam]|r "

local MIN_SHOULDER = -3
local MAX_SHOULDER = 3

local AIO = NobleNext.AIO

local M = {}

-- ---------------------------------------------------------------------------
-- Общие хелперы
-- ---------------------------------------------------------------------------
local function logError(details)
    if type(NobleNext.LogError) == "function" then
        NobleNext.LogError("ActionCam", tostring(details))
    end
end

local function logInfo(details)
    if type(NobleNext.Log) == "function" then
        NobleNext.Log("ActionCam", tostring(details))
    end
end

local function trim(text)
    return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function notify(player, message)
    if not player then return end
    if type(player.SendBroadcastMessage) == "function" then
        player:SendBroadcastMessage(message)
    elseif type(player.SendSysMessage) == "function" then
        player:SendSysMessage(message)
    end
end

-- ---------------------------------------------------------------------------
-- Троттлинг: 300 мс на игрока, GetCurrTime() в миллисекундах
-- ---------------------------------------------------------------------------
local lastCommandAt = {}
-- [guidLow] = "on" | "full" | "off" — для toggle без аргументов
local playerMode = {}

local function nowMs()
    if type(GetCurrTime) == "function" then
        local ok, value = pcall(GetCurrTime)
        if ok and type(value) == "number" then
            return value
        end
    end
    return os.time() * 1000
end

local function playerKey(player)
    if type(player.GetGUIDLow) == "function" then
        local ok, low = pcall(player.GetGUIDLow, player)
        if ok and low ~= nil then
            return low
        end
    end
    if type(player.GetGUID) == "function" then
        local ok, guid = pcall(player.GetGUID, player)
        if ok and guid ~= nil then
            return tostring(guid)
        end
    end
    if type(player.GetName) == "function" then
        local ok, name = pcall(player.GetName, player)
        if ok and name ~= nil then
            return tostring(name)
        end
    end
    return "unknown"
end

local function isThrottled(player)
    local key = playerKey(player)
    local now = nowMs()
    local last = lastCommandAt[key]
    if last and now >= last and (now - last) < THROTTLE_MS then
        return true
    end
    lastCommandAt[key] = now
    return false
end

-- ---------------------------------------------------------------------------
-- AIO-транспорт
-- ---------------------------------------------------------------------------
local function sendApply(player, mode, value)
    if not AIO or type(AIO.Handle) ~= "function" then
        logError("AIO unavailable; .rps actioncam cannot reach the client")
        return false
    end
    -- AIO.Handle assert'ит userdata и валидирует блок; pcall, чтобы сбой
    -- транспорта не ронял обработчик команды.
    local ok
    if value == nil then
        ok = pcall(AIO.Handle, player, HANDLER_NAME, HANDLER_METHOD, mode)
    else
        ok = pcall(AIO.Handle, player, HANDLER_NAME, HANDLER_METHOD, mode, value)
    end
    if not ok then
        logError("AIO.Handle failed for mode " .. tostring(mode))
        return false
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Справка
-- ---------------------------------------------------------------------------
local function sendHelp(player)
    notify(player, COLOR_INFO .. PREFIX .. "Команды (доступны всем игрокам):")
    notify(player, "  .rps actioncam — переключить ActionCam (вкл/выкл)")
    notify(player, "  .rps actioncam on | basic | 1 — базовый режим (комфортный)")
    notify(player, "  .rps actioncam full | 2 — полный режим (фокус на цели)")
    notify(player, "  .rps actioncam off | reset | default | 0 — камера по умолчанию")
    notify(player, "  .rps actioncam shoulder <число> — плечо камеры, от -3 до 3 (можно 0,5)")
    notify(player, "  .rps actioncam status — текущие параметры камеры")
    notify(player, "  .rps actioncam help — эта справка")
end

-- ---------------------------------------------------------------------------
-- Разбор значения плеча: принимает "1", "1.2", "-2", "0,5"; границы -3..3.
-- ---------------------------------------------------------------------------
local function parseShoulder(text)
    local raw = trim(text):gsub(",", ".")
    if raw == "" then
        return nil
    end
    local value = tonumber(raw)
    if value == nil or value ~= value then
        return nil
    end
    if value == math.huge or value == -math.huge then
        return nil
    end
    if value < MIN_SHOULDER or value > MAX_SHOULDER then
        return nil
    end
    return value
end

-- ---------------------------------------------------------------------------
-- Обработчик подкоманд
-- ---------------------------------------------------------------------------
local function handleActionCamCommand(player, args)
    if type(args) ~= "string" then
        args = ""
    end
    args = trim(args)

    local sub, rest = args:match("^(%S*)%s*(.*)$")
    sub = (sub or ""):lower()
    rest = trim(rest or "")

    local key = playerKey(player)

    -- Без аргументов: переключатель off -> on -> off.
    if sub == "" then
        if playerMode[key] ~= nil and playerMode[key] ~= "off" then
            playerMode[key] = "off"
            sendApply(player, "off")
        else
            playerMode[key] = "on"
            sendApply(player, "basic")
        end
        return false
    end

    if sub == "on" or sub == "basic" or sub == "1" then
        playerMode[key] = "on"
        sendApply(player, "basic")
        return false
    end

    if sub == "full" or sub == "2" then
        playerMode[key] = "full"
        sendApply(player, "full")
        return false
    end

    if sub == "off" or sub == "reset" or sub == "default" or sub == "0" then
        playerMode[key] = "off"
        sendApply(player, "off")
        return false
    end

    if sub == "shoulder" then
        if rest == "" then
            notify(player, COLOR_ERROR .. PREFIX
                .. "Использование: .rps actioncam shoulder <число от -3 до 3>.")
            return false
        end
        local value = parseShoulder(rest)
        if value == nil then
            notify(player, COLOR_ERROR .. PREFIX .. "Недопустимое значение плеча: "
                .. rest .. " (допустимо от -3 до 3).")
            return false
        end
        sendApply(player, "shoulder", value)
        return false
    end

    if sub == "status" then
        sendApply(player, "status")
        return false
    end

    if sub == "help" then
        sendHelp(player)
        return false
    end

    notify(player, COLOR_ERROR .. PREFIX .. "Неизвестный режим: " .. sub .. ".")
    sendHelp(player)
    return false
end

-- ---------------------------------------------------------------------------
-- Единый обработчик (экспортируется для юнит-тестов)
-- ---------------------------------------------------------------------------
function M.HandleCommand(player, command)
    if type(command) ~= "string" then
        return true
    end

    local normalized = trim(command)
    if normalized == "" then
        return true
    end
    -- ChatCommand отдаёт строку уже без ведущей '.', но принимаем и с точкой.
    if normalized:sub(1, 1) == "." then
        normalized = trim(normalized:gsub("^%.+", ""))
    end
    if normalized == "" then
        return true
    end

    local head, tail = normalized:match("^(%S+)%s*(.*)$")
    if not head or head:lower() ~= "rps" then
        return true
    end

    local sub, args = (tail or ""):match("^(%S*)%s*(.*)$")
    if not sub or sub:lower() ~= "actioncam" then
        return true
    end

    -- Консоль: не наш случай, пусть команда идёт дальше.
    if not player then
        return true
    end

    if isThrottled(player) then
        return false
    end

    return handleActionCamCommand(player, args or "")
end

function M.ClearThrottle(player)
    if player then
        lastCommandAt[playerKey(player)] = nil
    end
end

-- ---------------------------------------------------------------------------
-- Player events
-- ---------------------------------------------------------------------------
local function OnPlayerCommand(_, player, command)
    return M.HandleCommand(player, command)
end

local function OnPlayerLogout(_, player)
    if not player then return end
    local key = playerKey(player)
    lastCommandAt[key] = nil
    playerMode[key] = nil
end

M.OnPlayerCommand = OnPlayerCommand
M.OnPlayerLogout = OnPlayerLogout

-- ---------------------------------------------------------------------------
-- РЕГИСТРАЦИЯ ТОЛЬКО В WORLD-ПОТОКЕ
-- ---------------------------------------------------------------------------
local function currentStateMapId()
    if type(GetStateMapId) == "function" then
        local ok, value = pcall(GetStateMapId)
        if ok and type(value) == "number" then
            return value
        end
    end
    return -1
end

if currentStateMapId() == -1 then
    if type(RegisterPlayerEvent) == "function" then
        RegisterPlayerEvent(PLAYER_EVENT_ON_COMMAND, OnPlayerCommand)
        RegisterPlayerEvent(PLAYER_EVENT_ON_LOGOUT, OnPlayerLogout)
        if type(NobleNext.RegisterModule) == "function" then
            NobleNext.RegisterModule("ActionCam", {
                layer   = "Modules",
                command = ".rps actioncam",
            })
        end
        logInfo(string.format(
            "ON_COMMAND (%d) / ON_LOGOUT (%d) registered in WORLD state; .rps actioncam ready.",
            PLAYER_EVENT_ON_COMMAND,
            PLAYER_EVENT_ON_LOGOUT
        ))
    else
        logError("RegisterPlayerEvent unavailable; .rps actioncam not registered")
    end
end

return M
