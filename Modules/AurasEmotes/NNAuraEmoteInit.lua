-----------------------------------------------------------------------------------
-- АУРЫ И ЭМОЦИИ - серверные команды .rps paura / .rps taura / .rps pemote / .rps temote
-----------------------------------------------------------------------------------
-- Применение/снятие идёт строго на самого игрока: выбранная цель игнорируется.
-- Белый список: Modules/AurasEmotes/NNAuraEmoteData.lua
--   Data.Auras[addonId]  = { spellId = <int>, name = <str> }
--   Data.Emotes[emoteId] = { name = <str> }
-- Игроку НИКОГДА не показывается spellId - только ID каталога и имя.
--
-- Поток: WORLD (GetStateMapId() == -1). Player events:
--   4  ON_LOGOUT  - очистка кэша троттлинга
-----------------------------------------------------------------------------------

if not _G.NN_BOOTSTRAP_ACTIVE then return end

local NobleNext = require("NobleNext")

if not NobleNext.IsMainState() then
    return {}
end

if _G.NN_MOD_AURAS_EMOTES_BOOTSTRAPPED then
    return package.loaded["Modules.AurasEmotes.NNAuraEmoteInit"] or {}
end
_G.NN_MOD_AURAS_EMOTES_BOOTSTRAPPED = true

local PLAYER_EVENT_ON_LOGOUT  = 4

local THROTTLE_MS = 300

local COLOR_ERROR   = "|cffff4444"
local COLOR_SUCCESS = "|cff629404"
local COLOR_INFO    = "|cff00ccff"

local function logError(details)
    if type(NobleNext.LogError) == "function" then
        NobleNext.LogError("AurasEmotes", tostring(details))
    end
end

local function logInfo(details)
    if type(NobleNext.Log) == "function" then
        NobleNext.Log("AurasEmotes", tostring(details))
    end
end

-- ---------------------------------------------------------------------------
-- Данные белого списка
-- ---------------------------------------------------------------------------
-- NNAuraEmoteData генерируется отдельно: pcall + пустые таблицы, чтобы
-- отсутствие/ошибка data-модуля не ломали общий bootstrap NobleNextLua.
local okData, loadedData = pcall(require, "Modules.AurasEmotes.NNAuraEmoteData")
if not okData or type(loadedData) ~= "table" then
    logError("NNAuraEmoteData: " .. tostring(loadedData))
    loadedData = nil
end

local Data = loadedData or {}
local AURAS = type(Data.Auras) == "table" and Data.Auras or {}
local EMOTES = type(Data.Emotes) == "table" and Data.Emotes or {}

local M = {}

-- ---------------------------------------------------------------------------
-- Общие хелперы
-- ---------------------------------------------------------------------------
local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function countKeys(tbl)
    local count = 0
    for _ in pairs(tbl) do count = count + 1 end
    return count
end

local function lookup(tbl, id)
    local entry = tbl[id]
    if entry == nil then
        -- страховка на случай строковых ключей в data-модуле
        entry = tbl[tostring(id)]
    end
    return entry
end

local function nameOf(entry)
    if type(entry) == "table" and type(entry.name) == "string" and entry.name ~= "" then
        return entry.name
    end
    return "?"
end

local function notify(player, message)
    if not player then return end
    if type(player.SendBroadcastMessage) == "function" then
        player:SendBroadcastMessage(message)
    elseif type(player.SendSysMessage) == "function" then
        player:SendSysMessage(message)
    end
end

-- Строгий разбор ID: только десятичные цифры, без знака и мусора.
-- minValue = 1 для аур (положительный) и 0 для эмоций.
local function parseId(text, minValue)
    local value = trim(text)
    if value == "" or not value:match("^%d+$") then
        return nil
    end
    local id = tonumber(value)
    if not id or id < minValue then
        return nil
    end
    return id
end

-- ---------------------------------------------------------------------------
-- Троттлинг: 300 мс на игрока, GetCurrTime() в миллисекундах
-- ---------------------------------------------------------------------------
local lastCommandAt = {}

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
            return "low:" .. tostring(low)
        end
    end
    if type(player.GetGUID) == "function" then
        local ok, guid = pcall(player.GetGUID, player)
        if ok and guid ~= nil then
            return "guid:" .. tostring(guid)
        end
    end
    if type(player.GetName) == "function" then
        local ok, name = pcall(player.GetName, player)
        if ok and name ~= nil then
            return "name:" .. tostring(name)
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
-- Ауры
-- ---------------------------------------------------------------------------
local function auraEntry(id)
    local entry = lookup(AURAS, id)
    if type(entry) ~= "table" then return nil end
    local spellId = tonumber(entry.spellId)
    if not spellId or spellId <= 0 then return nil end
    return entry
end

local function spellIdOf(entry)
    return tonumber(entry.spellId)
end

local function unitHasAura(player, spellId)
    if type(player.HasAura) ~= "function" then return false end
    return player:HasAura(spellId) and true or false
end

local function unitRemoveAura(player, spellId)
    if type(player.RemoveAura) ~= "function" then return false end
    player:RemoveAura(spellId)
    return true
end

local function unitAddAura(player, spellId)
    if type(player.AddAura) ~= "function" then return false end
    player:AddAura(spellId, player)
    return true
end

local function sendAuraUnknown(player, arg)
    notify(player, COLOR_ERROR .. "[Ауры]|r Неизвестный ID ауры: " .. tostring(arg) .. ".")
end

local function targetDisplayName(unit)
    if unit and type(unit.GetName) == "function" then
        local ok, name = pcall(unit.GetName, unit)
        if ok and type(name) == "string" and name ~= "" then
            return name
        end
    end
    return "цель"
end

local function sendAuraHelp(player, targetMode)
    if targetMode then
        notify(player, COLOR_INFO .. "[Ауры]|r Команды (действуют на выбранную цель - игрока или НИП):")
        notify(player, "  .rps taura <ID> - применить или снять ауру на цели")
        notify(player, "  .rps taura off <ID> - снять ауру с цели")
        notify(player, "  .rps taura remove <ID> - снять ауру с цели")
        notify(player, "  .rps taura clear - снять все ауры из списка с цели")
        notify(player, "  .rps taura help - эта справка")
        return
    end
    notify(player, COLOR_INFO .. "[Ауры]|r Команды (действуют только на вас):")
    notify(player, "  .rps paura <ID> - применить или снять ауру из списка")
    notify(player, "  .rps paura off <ID> - снять ауру")
    notify(player, "  .rps paura remove <ID> - снять ауру")
    notify(player, "  .rps paura clear - снять все ауры из списка")
    notify(player, "  .rps taura <ID> - применить или снять ауру на выбранной цели")
    notify(player, "  .rps paura help - эта справка")
end

local function resolveAuraTarget(player, targetMode)
    if not targetMode then return player end
    local target = type(player.GetSelection) == "function" and player:GetSelection() or nil
    if not target then
        notify(player, COLOR_ERROR .. "[Ауры]|r Выберите цель (игрока или НИП).")
        return nil
    end
    return target
end

local function removeAuraById(player, target, targetMode, id, entry)
    unitRemoveAura(target, spellIdOf(entry))
    if targetMode then
        notify(player, COLOR_SUCCESS .. "[Ауры]|r Снята аура #" .. tostring(id) .. " (" .. nameOf(entry) .. ") с цели: " .. targetDisplayName(target) .. ".")
    else
        notify(player, COLOR_SUCCESS .. "[Ауры]|r Снята аура #" .. tostring(id) .. ": " .. nameOf(entry) .. ".")
    end
end

local function toggleAura(player, target, targetMode, id, entry)
    local spellId = spellIdOf(entry)
    if unitHasAura(target, spellId) then
        unitRemoveAura(target, spellId)
        if targetMode then
            notify(player, COLOR_SUCCESS .. "[Ауры]|r Снята аура #" .. tostring(id) .. " (" .. nameOf(entry) .. ") с цели: " .. targetDisplayName(target) .. ".")
        else
            notify(player, COLOR_SUCCESS .. "[Ауры]|r Снята аура #" .. tostring(id) .. ": " .. nameOf(entry) .. ".")
        end
    else
        unitAddAura(target, spellId)
        if targetMode then
            notify(player, COLOR_SUCCESS .. "[Ауры]|r Применена аура #" .. tostring(id) .. " (" .. nameOf(entry) .. ") на цель: " .. targetDisplayName(target) .. ".")
        else
            notify(player, COLOR_SUCCESS .. "[Ауры]|r Применена аура #" .. tostring(id) .. ": " .. nameOf(entry) .. ".")
        end
    end
end

local function clearAuras(player, target, targetMode)
    local removed = 0
    for _, entry in pairs(AURAS) do
        if type(entry) == "table" then
            local spellId = tonumber(entry.spellId)
            if spellId and spellId > 0 and unitHasAura(target, spellId) then
                if unitRemoveAura(target, spellId) then
                    removed = removed + 1
                end
            end
        end
    end
    if targetMode then
        notify(player, COLOR_SUCCESS .. "[Ауры]|r Снято аур с цели " .. targetDisplayName(target) .. ": " .. tostring(removed) .. ".")
    else
        notify(player, COLOR_SUCCESS .. "[Ауры]|r Снято аур: " .. tostring(removed) .. ".")
    end
end

local function handleAuraCommand(player, args, targetMode)
    local arg, rest = args:match("^(%S*)%s*(.*)$")
    arg = arg or ""
    rest = rest or ""
    local lowered = arg:lower()
    local cmdName = targetMode and "taura" or "paura"

    if arg == "" or lowered == "help" then
        sendAuraHelp(player, targetMode)
        return false
    end

    if lowered == "clear" then
        local target = resolveAuraTarget(player, targetMode)
        if not target then return false end
        clearAuras(player, target, targetMode)
        return false
    end

    if lowered == "off" or lowered == "remove" then
        if rest == "" then
            notify(player, COLOR_ERROR .. "[Ауры]|r Использование: .rps " .. cmdName .. " " .. lowered .. " <ID>.")
            return false
        end
        local id = parseId(rest, 1)
        local entry = id and auraEntry(id) or nil
        if not entry then
            sendAuraUnknown(player, trim(rest))
            return false
        end
        local target = resolveAuraTarget(player, targetMode)
        if not target then return false end
        removeAuraById(player, target, targetMode, id, entry)
        return false
    end

    local id = parseId(arg, 1)
    local entry = id and auraEntry(id) or nil
    if not entry then
        sendAuraUnknown(player, arg)
        return false
    end
    local target = resolveAuraTarget(player, targetMode)
    if not target then return false end
    toggleAura(player, target, targetMode, id, entry)
    return false
end

-- ---------------------------------------------------------------------------
-- Эмоции
-- ---------------------------------------------------------------------------
local function emoteEntry(id)
    local entry = lookup(EMOTES, id)
    if type(entry) ~= "table" then return nil end
    return entry
end

local function sendEmoteUnknown(player, arg)
    notify(player, COLOR_ERROR .. "[Эмоции]|r Неизвестный ID эмоции: " .. tostring(arg) .. ".")
end

local function sendEmoteHelp(player, targetMode)
    if targetMode then
        notify(player, "  .rps temote <ID> - временно применить эмоцию к выбранному НИП")
        notify(player, "  .rps temote clear - сбросить эмоцию НИП")
        return
    end
    notify(player, COLOR_INFO .. "[Эмоции]|r Команды (действуют только на вас):")
    notify(player, "  .rps pemote <ID> - применить эмоцию из списка")
    notify(player, "  .rps pemote clear - сбросить эмоцию")
    notify(player, "  .rps pemote reset - сбросить эмоцию")
    notify(player, "  .rps pemote help - эта справка")
end

local function setEmote(player, id, entry, targetMode)
    local unit = player
    if targetMode then
        local selected = player:GetSelection()
        unit = selected and selected:ToCreature()
        if not unit then
            notify(player, COLOR_ERROR .. "[Эмоции]|r Выберите НИП.")
            return
        end
    end
    unit:EmoteState(id)
    if targetMode then
        local action = id == 0 and "Эмоция сброшена" or ("Применена эмоция #" .. id)
        notify(player, COLOR_SUCCESS .. "[Эмоции]|r " .. action .. " (" .. targetDisplayName(unit) .. ").")
    elseif id == 0 then
        notify(player, COLOR_SUCCESS .. "[Эмоции]|r Эмоция сброшена.")
    else
        notify(player, COLOR_SUCCESS .. "[Эмоции]|r Применена эмоция #" .. tostring(id) .. ": " .. nameOf(entry) .. ".")
    end
end

local function handleEmoteCommand(player, args, targetMode)
    local arg = args:match("^(%S*)") or ""
    local lowered = arg:lower()

    if arg == "" or lowered == "help" then
        sendEmoteHelp(player, targetMode)
        return false
    end

    if lowered == "clear" or lowered == "reset" then
        setEmote(player, 0, emoteEntry(0), targetMode)
        return false
    end

    local id = parseId(arg, 0)
    local entry = id and emoteEntry(id) or nil
    if not entry then
        sendEmoteUnknown(player, arg)
        return false
    end
    setEmote(player, id, entry, targetMode)
    return false
end

-- ---------------------------------------------------------------------------
-- Вход из ядра после проверки RBAC
-- ---------------------------------------------------------------------------
function M.OnCoreCommand(player, command)
    if type(command) ~= "string" then
        return true
    end

    -- Ядро передаёт каноническое имя команды и аргументы после проверки RBAC.
    local normalized = trim(command)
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
    if not sub then
        return true
    end
    local subLower = sub:lower()
    if subLower ~= "paura" and subLower ~= "taura" and subLower ~= "pemote" and subLower ~= "temote" then
        return true
    end

    -- Консоль: не наш случай, пусть команда идёт дальше.
    if not player then
        return true
    end

    if isThrottled(player) then
        return false
    end

    if subLower == "paura" then
        return handleAuraCommand(player, args or "", false)
    end
    if subLower == "taura" then
        return handleAuraCommand(player, args or "", true)
    end
    return handleEmoteCommand(player, args or "", subLower == "temote")
end

function M.ClearThrottle(player)
    if player then
        lastCommandAt[playerKey(player)] = nil
    end
end

-- ---------------------------------------------------------------------------
-- Player events
-- ---------------------------------------------------------------------------
local function OnPlayerLogout(_, player)
    if not player then return end
    lastCommandAt[playerKey(player)] = nil
end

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
    NobleNext.AurasEmotes = M
    if type(RegisterPlayerEvent) == "function" then
        RegisterPlayerEvent(PLAYER_EVENT_ON_LOGOUT, OnPlayerLogout)
        if type(NobleNext.RegisterModule) == "function" then
            NobleNext.RegisterModule("AurasEmotes", {
                layer  = "Modules",
                auras  = countKeys(AURAS),
                emotes = countKeys(EMOTES),
            })
        end
        logInfo(string.format(
            "RBAC commands ready; ON_LOGOUT (%d) registered in WORLD state; %d auras, %d emotes from whitelist.",
            PLAYER_EVENT_ON_LOGOUT,
            countKeys(AURAS),
            countKeys(EMOTES)
        ))
    else
        logError("RegisterPlayerEvent unavailable; .rps paura/.rps pemote not registered")
    end
end

return M
