-----------------------------------------------------------------------------------
-- КАМЕРА (режим «камерамэна») — серверная команда .rps camera
-----------------------------------------------------------------------------------
-- Подключает обзор игрока (seer) к другому персонажу или НИП без передачи
-- управления: ни possess, ни charm не выдаются, цель продолжает жить своей
-- жизнью, а игрок только смотрит её глазами.
--
-- Механика: на ЦЕЛЬ вешается аура SPELL_AURA_BIND_SIGHT (1), кастер — игрок.
-- AuraEffect::HandleBindSight
-- (RPS.WoWCore/src/server/game/Spells/Auras/SpellAuraEffects.cpp:5454) вызывает
-- Player::SetViewpoint(target, apply) -> SetSeer(target) — это ТОЛЬКО камера.
--
-- ВАЖНО (DB2 12.1.5): спелл 6277, который использует GM-команда `.bindsight`
-- (cs_misc.cpp:2541), в DB2 12.1.5 НЕ СУЩЕСТВУЕТ: sSpellMgr->GetSpellInfo(6277)
-- возвращает nullptr, поэтому CastSpell(target, 6277, true) молча ничего не
-- делает. Поэтому камера вешается напрямую через Unit:AddAura
-- (RPS.WoWCore/src/server/game/LuaEngine/methods/TrinityCore/UnitMethods.h:2244):
--     local aura = player:AddAura(spellId, target)
-- Здесь unit == player — это КАСТЕР (unit->AddAura(spell, target)),
-- target — цель. Unit::AddAura (Unit.cpp:12501) -> Aura::TryRefreshStackOrCreate
-- -> ApplyForTargets -> Unit::_ApplyAura -> AuraApplication::_HandleEffect
-- (AURA_EFFECT_HANDLE_REAL, true) -> HandleBindSight сразу переключает seer.
-- Spell::CheckCast при этом не выполняется вообще: нет ограничений по классу,
-- дальности, LOS, касту и движению — работает на любого игрока и любого НИПа.
--
-- BIND_SIGHT_SPELLS — проверенные по CSVData (DB2 12.1.5) спеллы, у которых
-- все эффекты APPLY_AURA (Effect = 6) со следующими EffectAura:
--   42129 — «От первого лица»:  Aura 1 (BIND_SIGHT) + Aura 4 (DUMMY) +
--           Aura 68 (MOD_STALKED); ImplicitTarget 25 (TARGET_UNIT_TARGET_ANY);
--           DurationIndex 21 => duration -1 (постоянная); Attributes[1] содержит
--           SPELL_ATTR1_NO_AURA_ICON (иконка ауры не показывается цели).
--           Это камера-спелл Blizzard («first person camera») — самый чистый.
--   2096  — «Внутреннее зрение» (Mind Vision): та же аура 1+4+68, target 25,
--           DurationIndex 3 => 60000 мс, поэтому длительность ПРИНУДИТЕЛЬНО
--           продлевается до -1 (см. makeAuraPermanent). Классический bind sight.
--   40789 — «Отдалить камеру»: аура 1+4+68, duration -1, target 38.
--   40792 — «Приблизить камеру»: аура 1+4+68, duration -1, target 5.
--
-- Проверено и ОТКЛОНЕНО (побочные ауры недопустимы для камеры):
--   30019 — Aura 6  = SPELL_AURA_MOD_CHARM (зачарует цель!) + Aura 226;
--   37754 — Aura 18 = SPELL_AURA_MOD_INVISIBILITY (цель станет невидимой),
--           Aura 12 = SPELL_AURA_MOD_STUN (цель будет оглушена).
--
-- Почему побочные ауры чистых спеллов безвредны:
--   Aura 4 = SPELL_AURA_DUMMY (SpellAuraDefines.h:91): AuraEffect::HandleAuraDummy
--     (SpellAuraEffects.cpp:5121) — switch по spell id; наших id там нет,
--     pet-аур тоже нет => no-op.
--   Aura 68 = SPELL_AURA_MOD_STALKED (SpellAuraDefines.h:155):
--     HandleAuraModStalked (SpellAuraEffects.cpp:2698) только ставит цели
--     UNIT_DYNFLAG_TRACK_UNIT (это ровно то, чем помечали цель Hunter's Mark и
--     Mind Vision) — для камеры безвредно.
--
-- Длительность. AddAura ставит m_duration = m_maxDuration спелла, поэтому 2096
-- истёк бы через 60 с и камера «слетела» бы. После успешного AddAura вызываем
-- aura:SetMaxDuration(-1) и aura:SetDuration(-1) (AuraMethods.h:122-144):
--   * Aura::Update (SpellAuras.cpp:861) уменьшает m_duration только при
--     `m_duration > 0`, значит -1 никогда не тикает;
--   * Aura::IsExpired() = !GetDuration(), а !(-1) == false => аура жива;
--   * клиент не рисует таймер, пока GetMaxDuration() <= 0 (AFLAG_DURATION
--     ставится только при maxDuration > 0, SpellAuras.cpp:251).
--
-- КРИТИЧНО: Player::SetViewpoint (Player.cpp:28916) при apply == true делает
-- TC_LOG_FATAL и НЕ подключает новую цель, если m_activePlayerData->FarsightObject
-- уже занят («cannot add new viewpoint!», Player.cpp:28923-28927). Поэтому ПЕРЕД
-- каждым новым подключением обязательно снимаем предыдущую привязку:
-- prev:RemoveAura(entry.spellId) на прежней цели вызывает
-- HandleBindSight(apply = false) -> SetViewpoint(prev, false), который
-- освобождает FarsightObject. Именно поэтому привязка всегда идёт через
-- DetachPrevious -> AddAura, а не «поверх» старой.
--
-- Поток: WORLD (GetStateMapId() == -1). Player events:
--   42 ON_COMMAND — (event, player, command); player == nil для консоли
--   4  ON_LOGOUT  — снятие камеры и очистка кэшей
--
-- Подкоманды:
--   .rps camera                 — к выбранной цели (или снять камеру, если цели нет)
--   .rps camera <ИмяИгрока>     — к онлайн-игроку на той же карте
--   .rps camera off|stop|reset|leave — вернуть камеру на персонажа
--   .rps camera status          — за кем сейчас следит камера
--   .rps camera help            — краткая справка
-----------------------------------------------------------------------------------

if not _G.NN_BOOTSTRAP_ACTIVE then return end

local NobleNext = require("NobleNext")

if not NobleNext.IsMainState() then
    return {}
end

if _G.NN_MOD_CAMERA_BOOTSTRAPPED then
    return package.loaded["Modules.Camera.NNCameraInit"] or {}
end
_G.NN_MOD_CAMERA_BOOTSTRAPPED = true

local PLAYER_EVENT_ON_LOGOUT  = 4
local PLAYER_EVENT_ON_COMMAND = 42

-- Тип ауры, которую обрабатывает HandleBindSight (SpellAuraDefines.h:88).
local SPELL_AURA_BIND_SIGHT = 1

-- -1 = бессрочная аура (Aura::IsPermanent / Aura::Update не тикает).
local PERMANENT_DURATION = -1

-- Проверенные спеллы DB2 12.1.5 с EffectAura = 1 (BIND_SIGHT).
-- Первым идёт самый чистый; при `AddAura == nil` пробуем следующий по списку.
-- 6277 (старый `.bindsight`) сюда НЕ входит: в 12.1.5 такого спелла нет.
local BIND_SIGHT_SPELLS = {
    42129,  -- «От первого лица»:  1 + 4 (dummy) + 68 (stalked), permanent, NO_AURA_ICON
    2096,   -- «Внутреннее зрение»: 1 + 4 + 68, duration 60 s -> продлеваем до -1
    40789,  -- «Отдалить камеру»:   1 + 4 + 68, permanent
    40792,  -- «Приблизить камеру»: 1 + 4 + 68, permanent
}

-- Совместимость: раньше модуль экспортировал единственный id.
local SPELL_BIND_SIGHT = BIND_SIGHT_SPELLS[1]

local THROTTLE_MS = 300

local COLOR_PREFIX = "|cff629404[Камера]|r "

-- [playerGuidLow] = {
--     targetGuid = ObjectGuid,
--     targetName = string,
--     mapId      = number,
--     spellId    = number,   -- какой именно id из BIND_SIGHT_SPELLS сработал
-- }
local activeCameras = {}
-- [playerGuidLow] = GetCurrTime() ms последней обработанной команды
local lastCommandAt = {}

local M = {
    BIND_SIGHT_SPELLS     = BIND_SIGHT_SPELLS,
    SPELL_BIND_SIGHT      = SPELL_BIND_SIGHT,
    SPELL_AURA_BIND_SIGHT = SPELL_AURA_BIND_SIGHT,
    PERMANENT_DURATION    = PERMANENT_DURATION,
    THROTTLE_MS           = THROTTLE_MS,
    PLAYER_EVENT_ON_COMMAND = PLAYER_EVENT_ON_COMMAND,
    PLAYER_EVENT_ON_LOGOUT  = PLAYER_EVENT_ON_LOGOUT,
    activeCameras         = activeCameras,
}

-- ---------------------------------------------------------------------------
-- Безопасные хелперы (модуль грузится и в тестовой песочнице с заглушками)
-- ---------------------------------------------------------------------------
local function hasMethod(object, name)
    if object == nil then return false end
    local ok, member = pcall(function() return object[name] end)
    return ok and type(member) == "function"
end

local function callMethod(object, name, ...)
    if not hasMethod(object, name) then return nil end
    local ok, value = pcall(object[name], object, ...)
    if not ok then return nil end
    return value
end

local function notify(player, message)
    if not player then return end
    if hasMethod(player, "SendBroadcastMessage") then
        pcall(player.SendBroadcastMessage, player, message)
    elseif hasMethod(player, "SendSysMessage") then
        pcall(player.SendSysMessage, player, message)
    end
end

local function logError(details)
    if type(NobleNext.LogError) == "function" then
        NobleNext.LogError("Camera", tostring(details))
    end
end

local function logWarn(details)
    if type(NobleNext.LogWarn) == "function" then
        NobleNext.LogWarn("Camera", tostring(details))
    elseif type(NobleNext.Log) == "function" then
        NobleNext.Log("Camera", tostring(details))
    end
end

local function trim(text)
    return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function nowMs()
    if type(GetCurrTime) == "function" then
        local ok, value = pcall(GetCurrTime)
        if ok and type(value) == "number" then
            return value
        end
    end
    return os.time() * 1000
end

-- Полный GUID в виде строки: ObjectGuid в Eluna имеет __tostring и __eq,
-- поэтому строки корректно сравниваются даже для разных userdata-обёрток.
local function guidString(unit)
    if unit == nil then return nil end
    local guid = callMethod(unit, "GetGUID")
    if guid == nil then return nil end
    return tostring(guid)
end

local function guidLow(unit)
    if unit == nil then return nil end
    local low = callMethod(unit, "GetGUIDLow")
    if type(low) == "number" then return low end
    return nil
end

local function playerKey(player)
    local low = guidLow(player)
    if low ~= nil then return low end
    local guid = guidString(player)
    if guid then return "guid:" .. guid end
    return "unknown"
end

local function sameUnit(first, second)
    if first == nil or second == nil then return false end
    if first == second then return true end
    local firstGuid, secondGuid = guidString(first), guidString(second)
    if firstGuid and secondGuid then
        return firstGuid == secondGuid
    end
    local firstLow, secondLow = guidLow(first), guidLow(second)
    return firstLow ~= nil and firstLow == secondLow
end

local function mapIdOf(unit)
    local mapId = callMethod(unit, "GetMapId")
    if type(mapId) == "number" then return mapId end
    return nil
end

local function sameMap(player, target)
    local playerMap, targetMap = mapIdOf(player), mapIdOf(target)
    if playerMap == nil or targetMap == nil then
        return false
    end
    return playerMap == targetMap
end

-- ---------------------------------------------------------------------------
-- Срок жизни ауры
-- ---------------------------------------------------------------------------
-- AddAura берёт длительность из DB2 (у 2096 это 60000 мс). SetMaxDuration и
-- SetDuration = -1 делают ауру бессрочной (см. пояснение в шапке файла).
-- SetMaxDuration вызываем первым: именно maxDuration участвует в пакете
-- обновления ауры (AFLAG_DURATION / таймер на клиенте).
local function makeAuraPermanent(aura)
    if aura == nil then return false end

    local touched = false
    if hasMethod(aura, "SetMaxDuration") then
        local ok = pcall(aura.SetMaxDuration, aura, PERMANENT_DURATION)
        touched = ok or touched
    end
    if hasMethod(aura, "SetDuration") then
        local ok = pcall(aura.SetDuration, aura, PERMANENT_DURATION)
        touched = ok or touched
    end
    return touched
end

-- Продление длительности с диагностикой (2096 по DB2 живёт 60 с).
local function ensureAuraPermanent(aura, spellId, targetName)
    if makeAuraPermanent(aura) then
        return true
    end
    logWarn(string.format(
        "aura %d on %s has no SetMaxDuration/SetDuration; it will expire with the DB2 duration",
        spellId or -1, tostring(targetName or "?")))
    return false
end

-- ---------------------------------------------------------------------------
-- Поиск цели предыдущей привязки по сохранённому GUID
-- ---------------------------------------------------------------------------
local function resolveCameraTarget(player, entry)
    if not entry or entry.targetGuid == nil then return nil end

    -- Сначала карта привязки (свой инстанс, если игрок всё ещё на ней).
    local map
    local currentMapId = mapIdOf(player)
    if currentMapId ~= nil and entry.mapId ~= nil and currentMapId == entry.mapId then
        map = callMethod(player, "GetMap")
    end
    if not map and entry.mapId ~= nil and type(GetMapById) == "function" then
        local ok, byId = pcall(GetMapById, entry.mapId)
        if ok then map = byId end
    end
    if map then
        local worldObject = callMethod(map, "GetWorldObject", entry.targetGuid)
        if worldObject then return worldObject end
    end

    -- Игроки находятся и без карты: GetPlayerByGUID доступен в WORLD state.
    if type(GetPlayerByGUID) == "function" then
        local ok, found = pcall(GetPlayerByGUID, entry.targetGuid)
        if ok and found ~= nil then return found end
    end

    return nil
end

-- ---------------------------------------------------------------------------
-- Снятие текущей привязки (главный guard от TC_LOG_FATAL в SetViewpoint)
-- ---------------------------------------------------------------------------
-- Аура bind sight висит НА ЦЕЛИ (кастер — игрок). RemoveAura(entry.spellId) на
-- цели вызывает HandleBindSight(apply = false) -> Player::SetViewpoint(target,
-- false) и очищает FarsightObject у игрока. Без этого следующее подключение
-- получит FATAL, и камера останется на прежней цели.
local function detachCamera(player)
    if not player then return false end

    local key = playerKey(player)
    local entry = activeCameras[key]
    if not entry then return false end

    local previous = resolveCameraTarget(player, entry)
    if previous then
        -- Снимаем ровно тот id, которым привязывались (fallback для старых
        -- записей без spellId — первый id списка).
        local spellId = entry.spellId or SPELL_BIND_SIGHT

        local removed = false
        if hasMethod(previous, "RemoveAura") then
            local ok = pcall(previous.RemoveAura, previous, spellId)
            removed = ok
        end

        -- Страховка: если аура почему-то осталась (или RemoveAura недоступна),
        -- снимаем все bind-sight ауры с цели.
        local stillBound = false
        if hasMethod(previous, "HasAura") then
            local ok, value = pcall(previous.HasAura, previous, spellId)
            stillBound = ok and value and true or false
        end
        if (not removed or stillBound) and hasMethod(previous, "RemoveBindSightAuras") then
            pcall(previous.RemoveBindSightAuras, previous)
        end
    else
        logWarn("detach: cached target is not resolvable (player="
            .. tostring(guidLow(player)) .. ", name=" .. tostring(entry.targetName) .. ")")
    end

    activeCameras[key] = nil
    return true
end

-- ---------------------------------------------------------------------------
-- Подключение камеры к цели
-- ---------------------------------------------------------------------------
-- Возвращает (appliedSpellId, aura) либо nil. Перебирает BIND_SIGHT_SPELLS,
-- пока Unit:AddAura не вернёт объект ауры и HasAura не подтвердит, что она
-- действительно легла на цель.
local function applyBindSight(player, target)
    if not hasMethod(player, "AddAura") then
        logError("Unit:AddAura is unavailable; bind sight cannot be applied")
        return nil
    end

    local targetName = callMethod(target, "GetName") or "?"

    for index = 1, #BIND_SIGHT_SPELLS do
        local spellId = BIND_SIGHT_SPELLS[index]

        -- НЕ CastSpell: каст проверяет CheckCast и 6277 в 12.1.5 не существует.
        local ok, aura = pcall(player.AddAura, player, spellId, target)
        if not ok then
            logWarn(string.format("AddAura(%d) on %s raised: %s", spellId, targetName, tostring(aura)))
        elseif aura ~= nil then
            -- Аура создана; HandleBindSight уже вызвал SetViewpoint(target, true).
            local applied = true
            if hasMethod(target, "HasAura") then
                local hasOk, has = pcall(target.HasAura, target, spellId)
                if hasOk then
                    applied = has and true or false
                end
            end

            if applied then
                ensureAuraPermanent(aura, spellId, targetName)
                return spellId, aura
            end

            logWarn(string.format(
                "AddAura(%d) returned an aura but HasAura(%d) is false on %s; trying next spell",
                spellId, spellId, targetName))
        else
            logWarn(string.format("AddAura(%d) returned nil on %s; trying next spell", spellId, targetName))
        end
    end

    return nil
end

local function attachCamera(player, target)
    if not player or not target then return false end

    if sameUnit(player, target) then
        notify(player, COLOR_PREFIX .. "Нельзя подключиться к самому себе.")
        return false
    end

    if not sameMap(player, target) then
        notify(player, COLOR_PREFIX .. "Цель находится на другой карте.")
        return false
    end

    local targetName = callMethod(target, "GetName") or "?"
    local targetGuid = callMethod(target, "GetGUID")
    if targetGuid == nil then
        notify(player, COLOR_PREFIX .. "Не удалось подключить камеру к цели.")
        return false
    end

    -- ВАЖНО: всегда отвязываем предыдущую цель ДО нового AddAura, иначе
    -- SetViewpoint(target, true) упрётся в занятый FarsightObject (FATAL).
    detachCamera(player)

    local appliedSpellId = applyBindSight(player, target)
    if not appliedSpellId then
        notify(player, COLOR_PREFIX .. "Не удалось подключить камеру к цели.")
        return false
    end

    activeCameras[playerKey(player)] = {
        targetGuid = targetGuid,
        targetName = targetName,
        mapId      = callMethod(player, "GetMapId"),
        spellId    = appliedSpellId,
    }

    notify(player, COLOR_PREFIX .. "Подключено к: " .. tostring(targetName)
        .. ". Для возврата: .rps camera off")
    return true
end

-- ---------------------------------------------------------------------------
-- Ответы
-- ---------------------------------------------------------------------------
local function sendStatus(player)
    local entry = activeCameras[playerKey(player)]
    if not entry then
        notify(player, COLOR_PREFIX .. "Камера на вашем персонаже.")
        return
    end
    local suffix = ""
    if type(entry.mapId) == "number" then
        suffix = " (карта " .. tostring(entry.mapId) .. ")"
    end
    notify(player, COLOR_PREFIX .. "Наблюдение за: " .. tostring(entry.targetName or "?") .. suffix .. ".")
end

local function sendHelp(player)
    notify(player, COLOR_PREFIX .. "Команды камеры:")
    notify(player, "  .rps camera — подключить камеру к выбранной цели")
    notify(player, "  .rps camera <Имя игрока> — подключить камеру к игроку")
    notify(player, "  .rps camera off — вернуть камеру на персонажа")
    notify(player, "  .rps camera status — за кем сейчас следит камера")
    notify(player, "  .rps camera help — эта справка")
end

local function sendNoSelectionHint(player)
    notify(player, COLOR_PREFIX
        .. "Выберите цель или укажите имя игрока: .rps camera <Имя>. Справка: .rps camera help.")
end

-- ---------------------------------------------------------------------------
-- Обработчик подкоманд .rps camera
-- ---------------------------------------------------------------------------
local function handleCameraCommand(player, args)
    local trimmed = trim(args)
    if trimmed == "" then
        local selection = callMethod(player, "GetSelection")
        -- Цель выбрана и это не сам игрок — подключаемся/переключаемся.
        if selection ~= nil and not sameUnit(selection, player) then
            attachCamera(player, selection)
            return false
        end
        -- Нет цели (или выбран сам игрок): активную камеру снимаем.
        if activeCameras[playerKey(player)] then
            detachCamera(player)
            notify(player, COLOR_PREFIX .. "Камера возвращена на персонажа.")
        else
            sendNoSelectionHint(player)
        end
        return false
    end

    local first = trimmed:match("^(%S*)") or ""
    local lowered = first:lower()

    if lowered == "help" then
        sendHelp(player)
        return false
    end

    if lowered == "status" then
        sendStatus(player)
        return false
    end

    if lowered == "off" or lowered == "stop" or lowered == "reset" or lowered == "leave" then
        detachCamera(player)
        notify(player, COLOR_PREFIX .. "Камера возвращена на персонажа.")
        return false
    end

    -- Имя игрока: ищем только в WORLD state через GetPlayerByName.
    local target
    if type(GetPlayerByName) == "function" then
        local ok, found = pcall(GetPlayerByName, trimmed)
        if ok then target = found end
    end
    if target == nil then
        notify(player, COLOR_PREFIX .. "Игрок не найден в сети: " .. trimmed .. ".")
        return false
    end

    attachCamera(player, target)
    return false
end

-- ---------------------------------------------------------------------------
-- Троттлинг: 300 мс на игрока
-- ---------------------------------------------------------------------------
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
-- Публичный API (экспортируется для тестов)
-- ---------------------------------------------------------------------------
function M.HandleCommand(player, command)
    if type(command) ~= "string" then
        return true
    end

    -- ChatCommand отдаёт строку уже без ведущей '.', но принимаем и с точкой.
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

    local subcommand, args = (tail or ""):match("^(%S*)%s*(.*)$")
    if not subcommand or subcommand:lower() ~= "camera" then
        return true
    end

    -- Консоль: не наш случай, пусть команда идёт дальше.
    if not player then
        return true
    end

    if isThrottled(player) then
        return false
    end

    return handleCameraCommand(player, args or "")
end

function M.DetachCamera(player)
    return detachCamera(player)
end

function M.ClearThrottle(player)
    if player then
        lastCommandAt[playerKey(player)] = nil
    end
end

function M.GetActive(player)
    if not player then return nil end
    return activeCameras[playerKey(player)]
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

    -- 1) Уходящий игрок мог следить за кем-то: снимаем bind sight с той цели,
    --    иначе FarsightObject останется занятым (и следующий вход получит FATAL
    --    при подключении камеры).
    detachCamera(player)
    lastCommandAt[key] = nil

    -- 2) За уходящим игроком могли следить: его запись в кэше больше не нужна.
    local leavingGuid = guidString(player)
    if leavingGuid then
        for watcherKey, entry in pairs(activeCameras) do
            if entry and entry.targetGuid ~= nil and tostring(entry.targetGuid) == leavingGuid then
                activeCameras[watcherKey] = nil
                lastCommandAt[watcherKey] = nil
            end
        end
    end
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
            NobleNext.RegisterModule("Camera", {
                layer = "Modules",
                spell = SPELL_BIND_SIGHT,
                spells = BIND_SIGHT_SPELLS,
            })
        end
        if type(NobleNext.Log) == "function" then
            local parts = {}
            for index = 1, #BIND_SIGHT_SPELLS do
                parts[index] = tostring(BIND_SIGHT_SPELLS[index])
            end
            NobleNext.Log("Camera", string.format(
                "ON_COMMAND (%d) / ON_LOGOUT (%d) registered in WORLD state; "
                    .. "bind sight spells [%s] applied via Unit:AddAura (view only).",
                PLAYER_EVENT_ON_COMMAND,
                PLAYER_EVENT_ON_LOGOUT,
                table.concat(parts, ", ")
            ))
        end
    else
        logError("RegisterPlayerEvent unavailable; .rps camera not registered")
    end
end

return M
