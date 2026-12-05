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
--
-- ГРУППОВАЯ КАМЕРА — .rps group targetcam | selfcam | streamcam | stopcam
-- ---------------------------------------------------------------------------------
-- Вся группа смотрит глазами одной цели (targetcam) или из точки, где стоял
-- вызывающий (selfcam), либо группе транслируется камера вызывающего
-- (streamcam). Механика та же: на цель вешается аура BIND_SIGHT
-- кастером-участником. Особенности:
--   * ActionCam-фильтр (isActionCamEnabled): групповые команды трогают камеру
--     ТОЛЬКО у участников с включённым ActionCam (NobleNext.ActionCam.IsEnabled
--     / _G.NN_ACTIONCAM_API). Участники без ActionCam пропускаются и считаются
--     в skippedNoActionCam; их камера не изменяется. Если API ActionCam вообще
--     не загружен, isActionCamEnabled возвращает false (строго только с
--     включённым ActionCam), а личные `.rps camera` команды работают всегда.
--   * Несколько игроков могут держать ауру одного и того же spellId на ОДНОЙ
--     цели — это РАЗНЫЕ Aura (Unit::_TryStackingOrRefreshingExistingAura,
--     Unit.cpp:3504 — GetOwnedAura ищет по casterGUID). Поэтому снимать камеру
--     нужно точечно: aura:Remove() (AuraMethods.h:165) снимает только ауру
--     своего кастера, а Unit:RemoveAura(spellId) — сразу ВСЕ ауры этого id на
--     цели (Unit::RemoveAurasDueToSpell, Unit.cpp). Именно поэтому detachCamera
--     сначала пытается GetAura(spellId, player) -> aura:Remove().
--   * selfcam спавнит невидимый якорь: WorldObject:SpawnCreature(WORLD_TRIGGER_
--     ENTRY, x, y, z, o, TEMPSUMMON_MANUAL_DESPAWN, 0) (WorldObjectMethods.h:685)
--     и вешает ауры уже на него. Якорь хранится в groupAnchors[guid группы] и
--     деспавнится при off/переключении/когда наблюдателей не осталось.
--   * Права: лидер группы, помощник (рейд) или ГМ (Player:GetGMRank() > 0);
--     обязательное условие — игрок вообще в группе (Player:GetGroup()).
--   * streamcam транслирует группе ту цель, которую вызывающий уже
--     смотрит через `.rps camera` (activeCameras[playerKey(player)]), ничего не
--     выбирая заново. stopcam (как и targetcam|selfcam|streamcam off) снимает
--     показ, деспавнит якорь и возвращает камеру участникам.
--   * КРИТИЧНО (Eluna 12.1.5): Unit:GetGUIDLow() возвращает uint64 userdata
--     и НОВЫЙ объект на каждый вызов, поэтому ключи activeCameras/
--     lastCommandAt — только строки tostring(low) (см. guidLow/playerKey).
--   * Плавный переход клиента: при подключении участника шлётся
--     NobleNext.AIO.Handle(member, "NNActionCam", "SmoothFocus", true), при
--     остановке/личном off — SmoothFocus(false). Все вызовы под pcall, без AIO
--     просто пропускаются.
--   * `.rps group <любое другое>` модуль НЕ перехватывает (HandleCommand -> true).
--
-- Подкоманды группы:
--   .rps group targetcam [<Имя>|off|status|help]
--   .rps group selfcam [here|on|off|status|help]
--   .rps group streamcam [on|start|off|status|help]
--   .rps group stopcam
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

-- Невидимый якорь групповой камеры: WORLD_TRIGGER (creature entry 12999) —
-- триггер без модели, поэтому группа «смотрит» из его точки, не видя НИПа.
local WORLD_TRIGGER_ENTRY = 12999

-- TempSummonType: TEMPSUMMON_MANUAL_DESPAWN = 8
-- (WorldObjectMethods.h:672, case 8 -> TEMPSUMMON_MANUAL_DESPAWN на строке 719).
-- Якорь живёт, пока его не деспавнят вручную через
-- Creature:DespawnOrUnsummon() (CreatureMethods.h:1134).
local TEMPSUMMON_MANUAL_DESPAWN = 8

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
local GROUP_PREFIX = "|cff629404[Камера группы]|r "
local GROUP_ERROR_PREFIX = "|cffff4444[Камера группы]|r "

-- Проверка прав для `.rps group targetcam|selfcam|streamcam|stopcam`:
-- сначала «в группе ли вообще», только потом лидер/помощник/ГМ.
local GROUP_NOT_IN_GROUP = "|cffff4444[Камера]|r Вы не находитесь в группе или рейде."
local GROUP_NO_PERMISSION =
    "|cffff4444[Камера]|r Команда доступна лидеру группы, помощнику рейда или ГМ."

-- [tostring(player:GetGUIDLow())] = {
--     targetGuid = ObjectGuid,
--     targetName = string,
--     mapId      = number,
--     spellId    = number,   -- какой именно id из BIND_SIGHT_SPELLS сработал
-- }
local activeCameras = {}
-- [tostring(Group:GetGUID())] = {
--     guid   = ObjectGuid,  -- GUID невидимого якоря (WORLD_TRIGGER_ENTRY)
--     mapId  = number,
--     unit   = Creature,    -- сам якорь (пока жив)
-- }
-- Якорь selfcam: к нему подключена вся группа; живёт до off/переключения/пока
-- есть наблюдатели.
local groupAnchors = {}
-- [tostring(player:GetGUIDLow())] = GetCurrTime() ms последней обработанной команды
local lastCommandAt = {}

local M = {
    BIND_SIGHT_SPELLS     = BIND_SIGHT_SPELLS,
    SPELL_BIND_SIGHT      = SPELL_BIND_SIGHT,
    SPELL_AURA_BIND_SIGHT = SPELL_AURA_BIND_SIGHT,
    PERMANENT_DURATION    = PERMANENT_DURATION,
    THROTTLE_MS           = THROTTLE_MS,
    WORLD_TRIGGER_ENTRY       = WORLD_TRIGGER_ENTRY,
    TEMPSUMMON_MANUAL_DESPAWN = TEMPSUMMON_MANUAL_DESPAWN,
    PLAYER_EVENT_ON_COMMAND = PLAYER_EVENT_ON_COMMAND,
    PLAYER_EVENT_ON_LOGOUT  = PLAYER_EVENT_ON_LOGOUT,
    activeCameras         = activeCameras,
    groupAnchors          = groupAnchors,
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

-- ВАЖНО (Eluna 12.1.5): Unit:GetGUIDLow() возвращает uint64 userdata, причём
-- НОВЫЙ объект-обёртку на каждый вызов. Такую обёртку нельзя ни сравнить как
-- число, ни положить ключом таблицы: у каждого вызова свой userdata-ключ,
-- поэтому activeCameras[low] и lastCommandAt[low] переставали бы находить
-- запись (а playerMode в NNActionCamInit — помнить режим). Стабильное
-- представление только одно — tostring(low): у uint64 есть __tostring, и для
-- одного и того же GUID строка всегда одна и та же. Поэтому guidLow() ВСЕГДА
-- возвращает строку (и числа из старых сборок/моков тоже приводятся к строке).
local function guidLow(unit)
    if unit == nil then return nil end
    local low = callMethod(unit, "GetGUIDLow")
    if low == nil then return nil end
    local text = tostring(low)
    if text == nil or text == "" then return nil end
    return text
end

-- Ключ игрока в activeCameras/lastCommandAt — ВСЕГДА строка tostring(low)
-- (никогда не userdata/число: см. guidLow выше).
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
-- ActionCam-фильтр групповых команд
-- ---------------------------------------------------------------------------
-- Групповые camera-команды трогают камеру ТОЛЬКО у участников с включённым
-- ActionCam (клиентский режим из NNActionCamInit). API ищется при каждом
-- вызове (модуль ActionCam может загрузиться позже/перезагрузиться):
--   1) NobleNext.ActionCam (основной канал, его публикует NNActionCamInit);
--   2) _G.NN_ACTIONCAM_API (fallback для сборок без NobleNext.ActionCam);
--   3) уже загруженный Modules.Camera.NNActionCamInit (совместимость).
-- Если ни одного источника нет — считаем ActionCam выключенным (строго false!).
local function actionCamApiSource(source)
    if source == nil then return nil end
    local ok, method = pcall(function() return source.IsEnabled end)
    if ok and type(method) == "function" then
        return source
    end
    return nil
end

local function resolveActionCamApi()
    local api = actionCamApiSource(NobleNext.ActionCam)
    if api ~= nil then return api end

    local fallback = rawget(_G, "NN_ACTIONCAM_API")
    if type(fallback) == "function" then
        -- Допускаем и прямой вид: _G.NN_ACTIONCAM_API(member) -> boolean.
        return { IsEnabled = fallback }
    end
    api = actionCamApiSource(fallback)
    if api ~= nil then return api end

    return actionCamApiSource(package.loaded["Modules.Camera.NNActionCamInit"])
end

local function isActionCamEnabled(member)
    if member == nil then return false end
    local api = resolveActionCamApi()
    if api == nil then
        return false
    end
    local ok, enabled = pcall(api.IsEnabled, member)
    if not ok then
        logWarn("NNActionCam.IsEnabled failed for player="
            .. tostring(guidLow(member)) .. ": " .. tostring(enabled))
        return false
    end
    return enabled == true
end

-- ---------------------------------------------------------------------------
-- Плавный переход клиентской камеры (AIO "NNActionCam" / "SmoothFocus")
-- ---------------------------------------------------------------------------
-- Клиент (NNActionCamClient.lua) плавно доводит ActionCam до нужного ракурса;
-- true — при подключении к камере, false — при остановке/возврате камеры.
-- AIO нет / Handle упал — тихо пропускаем: серверная камера от этого не
-- зависит, падать из-за клиентского транспорта нельзя.
local function sendSmoothFocus(player, enabled)
    if player == nil then return false end
    local AIO = NobleNext.AIO
    if AIO == nil or type(AIO.Handle) ~= "function" then
        return false
    end
    local flag = enabled == true
    local ok = pcall(AIO.Handle, player, "NNActionCam", "SmoothFocus", flag)
    if not ok then
        logWarn("AIO.Handle NNActionCam/SmoothFocus failed for player="
            .. tostring(guidLow(player)))
        return false
    end
    return true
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
--
-- НЕСКОЛЬКО наблюдателей на одной цели: у каждого своя Aura того же spellId
-- (разные casterGUID), поэтому Unit:RemoveAura(spellId) снял бы камеру ВСЕМ.
-- Снимаем точечно: GetAura(spellId, player) -> aura:Remove()
-- (Aura:Remove -> Aura::Remove, AuraMethods.h:165) — только аура этого кастера.
local function removeExactAura(previous, player, spellId)
    if not hasMethod(previous, "GetAura") then return false end

    -- В Eluna-биндинге Unit:GetAura (UnitMethods.h:1071) объявлен только
    -- spellID, кастер не передаётся. Второй аргумент передаём намеренно: если
    -- биндинг/форк его поддержит — получим именно свою ауру, а если нет, то
    -- ниже проверим кастера у возвращённой ауры и в случае чужой не тронем её.
    local aura = callMethod(previous, "GetAura", spellId, player)
    if aura == nil then return false end
    if not hasMethod(aura, "Remove") then return false end

    -- Aura:GetCaster (AuraMethods.h:29) / Aura:GetCasterGUID (:40) — страховка
    -- от снятия чужой камеры на общей цели.
    local casterUnit = callMethod(aura, "GetCaster")
    if casterUnit ~= nil and not sameUnit(casterUnit, player) then
        return false
    end
    local casterGuid = callMethod(aura, "GetCasterGUID")
    if casterGuid ~= nil then
        local playerGuid = callMethod(player, "GetGUID")
        if playerGuid ~= nil and tostring(casterGuid) ~= tostring(playerGuid) then
            return false
        end
    end

    local ok = pcall(aura.Remove, aura)
    return ok and true or false
end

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

        -- 1) Точечно: только аура этого игрока — не сбиваем камеру другим
        --    участникам группы, смотрящим на ту же цель.
        local removedOwnAura = removeExactAura(previous, player, spellId)

        if not removedOwnAura then
            -- 2) Fallback (как раньше), если GetAura недоступна/не нашла ауру по
            --    кастеру: снимаем ауры этого спелла, затем все bind-sight ауры.
            local removed = false
            if hasMethod(previous, "RemoveAura") then
                local ok = pcall(previous.RemoveAura, previous, spellId)
                removed = ok
            end

            local stillBound = false
            if hasMethod(previous, "HasAura") then
                local ok, value = pcall(previous.HasAura, previous, spellId)
                stillBound = ok and value and true or false
            end
            if (not removed or stillBound) and hasMethod(previous, "RemoveBindSightAuras") then
                pcall(previous.RemoveBindSightAuras, previous)
            end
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
-- ГРУППОВАЯ КАМЕРА
-- ---------------------------------------------------------------------------
-- Подключение участника без личного сообщения (групповые команды сами уведомляют
-- всех), но с обязательным detachCamera ПЕРЕД AddAura: Player::SetViewpoint
-- делает TC_LOG_FATAL, если FarsightObject уже занят (см. шапку файла).
local function attachMemberSilent(member, target)
    if member == nil or target == nil then return false end
    if sameUnit(member, target) then return false end

    detachCamera(member)

    local appliedSpellId = applyBindSight(member, target)
    if not appliedSpellId then
        return false
    end

    activeCameras[playerKey(member)] = {
        targetGuid = callMethod(target, "GetGUID"),
        targetName = callMethod(target, "GetName") or "?",
        mapId      = callMethod(member, "GetMapId"),
        spellId    = appliedSpellId,
    }

    -- Камера реально подключена — просим клиент плавно довести ActionCam
    -- (AIO под pcall; без AIO/Handle просто ничего не отправляется).
    sendSmoothFocus(member, true)
    return true
end

local function groupOf(player)
    if player == nil then return nil end
    return callMethod(player, "GetGroup")
end

-- Ключ для groupAnchors — строка GUID группы (ObjectGuid сравнивать как ключ
-- таблицы нельзя: разные userdata-обёртки одного GUID не равны как ключи).
local function groupAnchorKey(group)
    if group == nil then return nil end
    local guid = callMethod(group, "GetGUID")
    if guid ~= nil then return tostring(guid) end
    return "group:unknown"
end

-- Доступ: ГМ (Player:GetGMRank > 0) ЛИБО лидер ЛИБО помощник рейда.
-- Group:IsLeader/IsAssistant принимают ObjectGuid (GroupMethods.h:21,91).
local function isGroupCommandAllowed(player, group)
    local gmRank = callMethod(player, "GetGMRank")
    if type(gmRank) == "number" and gmRank > 0 then
        return true
    end

    local guid = callMethod(player, "GetGUID")
    if guid == nil then return false end

    local isLeader = callMethod(group, "IsLeader", guid)
    if isLeader == true then return true end
    local isAssistant = callMethod(group, "IsAssistant", guid)
    if isAssistant == true then return true end

    return false
end

-- Возвращает группу, если игрок в группе и имеет право на групповые команды;
-- иначе уведомляет и возвращает nil.
local function requireGroupPermission(player)
    local group = groupOf(player)
    if group == nil then
        notify(player, GROUP_NOT_IN_GROUP)
        return nil
    end
    if not isGroupCommandAllowed(player, group) then
        notify(player, GROUP_NO_PERMISSION)
        return nil
    end
    return group
end

-- ---------------------------------------------------------------------------
-- Якорь selfcam (невидимый WORLD_TRIGGER)
-- ---------------------------------------------------------------------------
local function resolveAnchorUnit(anchorEntry)
    if anchorEntry == nil then return nil end
    if anchorEntry.unit ~= nil then return anchorEntry.unit end
    if anchorEntry.guid == nil then return nil end

    local map
    if anchorEntry.mapId ~= nil and type(GetMapById) == "function" then
        local ok, byId = pcall(GetMapById, anchorEntry.mapId)
        if ok then map = byId end
    end
    if map then
        local worldObject = callMethod(map, "GetWorldObject", anchorEntry.guid)
        if worldObject ~= nil then return worldObject end
    end
    return nil
end

local function despawnGroupAnchor(anchorKey)
    if anchorKey == nil then return false end
    local anchorEntry = groupAnchors[anchorKey]
    if anchorEntry == nil then return false end

    -- Сначала убираем запись: повторный вызов не должен деспавнить дважды.
    groupAnchors[anchorKey] = nil

    local anchor = resolveAnchorUnit(anchorEntry)
    if anchor == nil then return false end

    if hasMethod(anchor, "DespawnOrUnsummon") then
        pcall(anchor.DespawnOrUnsummon, anchor)
        return true
    end
    return false
end

local function groupMembers(group)
    local members = callMethod(group, "GetMembers")
    if type(members) ~= "table" then return {} end
    return members
end

-- Снять камеру у всех онлайн-участников группы; вернуть число снятых.
local function groupDetachAll(group)
    local detached = 0
    local members = groupMembers(group)
    for index = 1, #members do
        if detachCamera(members[index]) then
            detached = detached + 1
        end
    end
    return detached
end

-- Все участники группы, у которых сейчас есть активная камера.
local function groupWatchers(group)
    local watchers = {}
    local members = groupMembers(group)
    for index = 1, #members do
        local member = members[index]
        if member ~= nil then
            local entry = activeCameras[playerKey(member)]
            if entry ~= nil then
                watchers[#watchers + 1] = { member = member, entry = entry }
            end
        end
    end
    return watchers
end

-- ---------------------------------------------------------------------------
-- Остановка группового показа (общая для stopcam и targetcam|selfcam|streamcam off)
-- ---------------------------------------------------------------------------
-- Снимает камеру у КАЖДОГО онлайн-участника группы с активной камерой,
-- возвращает клиентам плавный переход (SmoothFocus(false)), деспавнит якорь
-- selfcam. ActionCam здесь намеренно НЕ проверяется: камеру надо вернуть и тем,
-- кто успел выключить ActionCam уже после подключения.
local function stopGroupCamera(player, group)
    local detached = 0
    local members = groupMembers(group)
    for index = 1, #members do
        local member = members[index]
        -- Отвязываем только тех, у кого действительно есть активная камера,
        -- чтобы не спамить клиенту лишними SmoothFocus(false).
        if member ~= nil and activeCameras[playerKey(member)] ~= nil then
            if detachCamera(member) then
                detached = detached + 1
                sendSmoothFocus(member, false)
            end
        end
    end

    despawnGroupAnchor(groupAnchorKey(group))
    notify(player, GROUP_PREFIX .. "Показ камеры остановлен. "
        .. "Камера возвращена участникам группы (" .. tostring(detached) .. ").")
    return false
end

-- ---------------------------------------------------------------------------
-- Итоги группового подключения: вызывающему явно сообщаем оба числа —
-- сколько участников подключено и сколько пропущено из-за выключенной ActionCam.
-- ---------------------------------------------------------------------------
local function notifyGroupAttachResult(player, attached, skippedNoActionCam, prefix, targetName)
    if attached > 0 then
        notify(player, GROUP_PREFIX .. prefix .. tostring(targetName)
            .. " (подключено: " .. tostring(attached)
            .. ", без ActionCam: " .. tostring(skippedNoActionCam) .. ").")
        return
    end
    if skippedNoActionCam > 0 then
        notify(player, GROUP_ERROR_PREFIX
            .. "Нет участников с включённой ActionCam (пропущено: "
            .. tostring(skippedNoActionCam)
            .. "). Игрокам нужно включить .rps actioncam on.")
        return
    end
    notify(player, GROUP_ERROR_PREFIX .. "Нет участников группы на карте цели.")
end

local function sendGroupHelp(player)
    notify(player, GROUP_PREFIX .. "Команды групповой камеры:")
    notify(player, "  .rps group targetcam — вся группа смотрит глазами выбранной цели")
    notify(player, "  .rps group targetcam <Имя игрока> — подключить группу к игроку")
    notify(player, "  .rps group targetcam off — вернуть камеру участникам группы")
    notify(player, "  .rps group selfcam — камера группы из текущей точки (невидимый якорь)")
    notify(player, "  .rps group selfcam off — вернуть камеру участникам группы")
    notify(player, "  .rps group streamcam — показать группе камеру, которую вы видите через .rps camera")
    notify(player, "  .rps group stopcam — остановить показ и вернуть камеру участникам")
    notify(player, "  .rps group targetcam|selfcam|streamcam status — кто и за чем наблюдает")
    notify(player, "  .rps camera off — личный выход из камеры")
    notify(player, "  Участвуют только игроки с включённой ActionCam: .rps actioncam on")
end

local function sendGroupStatus(player, group)
    local watchers = groupWatchers(group)
    if #watchers == 0 then
        notify(player, GROUP_PREFIX .. "Ни один участник группы не подключён к камере.")
        return
    end
    local targetName = watchers[1].entry.targetName or "?"
    notify(player, GROUP_PREFIX .. "Участников подключено: " .. tostring(#watchers)
        .. ". Цель: " .. tostring(targetName) .. ".")
end

-- ---------------------------------------------------------------------------
-- .rps group targetcam [<Имя>|off|status|help]
-- ---------------------------------------------------------------------------
local function handleGroupTargetCam(player, group, args)
    local trimmed = trim(args)
    local first = trimmed:match("^(%S*)") or ""
    local lowered = first:lower()

    if lowered == "help" then
        sendGroupHelp(player)
        return false
    end
    if lowered == "status" then
        sendGroupStatus(player, group)
        return false
    end
    if lowered == "off" or lowered == "stop" or lowered == "reset" or lowered == "leave" then
        return stopGroupCamera(player, group)
    end

    local target
    if trimmed == "" then
        target = callMethod(player, "GetSelection")
        if target == nil or sameUnit(target, player) then
            notify(player, GROUP_ERROR_PREFIX
                .. "Выберите цель (игрока или НИП) или укажите имя игрока.")
            return false
        end
    else
        -- Имя игрока: GetPlayerByName доступен только в WORLD state.
        if type(GetPlayerByName) == "function" then
            local ok, found = pcall(GetPlayerByName, first)
            if ok then target = found end
        end
        if target == nil then
            notify(player, GROUP_ERROR_PREFIX .. "Игрок не найден в сети: " .. first .. ".")
            return false
        end
        if not sameMap(player, target) then
            notify(player, GROUP_ERROR_PREFIX .. "Цель находится на другой карте.")
            return false
        end
    end

    -- Старый якорь selfcam больше не нужен.
    despawnGroupAnchor(groupAnchorKey(group))

    local targetName = callMethod(target, "GetName") or "?"
    local attached = 0
    local skippedNoActionCam = 0
    local members = groupMembers(group)
    for index = 1, #members do
        local member = members[index]
        -- target, если это игрок, не смотрит сам на себя; чужие карты — мимо.
        if member ~= nil
            and not sameUnit(member, target)
            and sameMap(member, target) then
            -- Камера участника без включённой ActionCam НЕ трогается.
            if not isActionCamEnabled(member) then
                skippedNoActionCam = skippedNoActionCam + 1
            elseif attachMemberSilent(member, target) then
                attached = attached + 1
                if not sameUnit(member, player) then
                    notify(member, GROUP_PREFIX .. "Камера подключена к: " .. tostring(targetName)
                        .. ". Личный выход: .rps camera off")
                end
            end
        end
    end

    notifyGroupAttachResult(player, attached, skippedNoActionCam, "Камера подключена к: ", targetName)
    return false
end

-- ---------------------------------------------------------------------------
-- .rps group selfcam [here|on|off|status|help]
-- ---------------------------------------------------------------------------
local function handleGroupSelfCam(player, group, args)
    local trimmed = trim(args)
    local first = trimmed:match("^(%S*)") or ""
    local lowered = first:lower()

    if lowered == "help" then
        sendGroupHelp(player)
        return false
    end
    if lowered == "status" then
        sendGroupStatus(player, group)
        return false
    end
    if lowered == "off" or lowered == "stop" or lowered == "reset" or lowered == "leave" then
        return stopGroupCamera(player, group)
    end
    if trimmed ~= "" and lowered ~= "here" and lowered ~= "on" then
        notify(player, GROUP_ERROR_PREFIX .. "Неизвестный параметр: " .. first
            .. ". Справка: .rps group selfcam help")
        return false
    end

    local anchorKey = groupAnchorKey(group)

    -- 1) Снимаем участников со старого якоря/цели и деспавним старый якорь.
    groupDetachAll(group)
    despawnGroupAnchor(anchorKey)

    -- 2) Спавним невидимый якорь WORLD_TRIGGER в точке вызывающего.
    local x = callMethod(player, "GetX") or 0
    local y = callMethod(player, "GetY") or 0
    local z = callMethod(player, "GetZ") or 0
    local o = callMethod(player, "GetO") or 0
    local anchor = callMethod(player, "SpawnCreature", WORLD_TRIGGER_ENTRY,
        x, y, z, o, TEMPSUMMON_MANUAL_DESPAWN, 0)

    local playerMapId = mapIdOf(player)
    local playerName = callMethod(player, "GetName") or "?"
    local members = groupMembers(group)
    local attached = 0
    local skippedNoActionCam = 0

    if anchor ~= nil then
        -- 3a) Якорь создан: подключаем ВСЕХ онлайн-участников на этой карте с
        -- включённой ActionCam, включая вызывающего (он может выйти лично:
        -- .rps camera off).
        groupAnchors[anchorKey] = {
            guid  = callMethod(anchor, "GetGUID"),
            mapId = playerMapId,
            unit  = anchor,
        }

        for index = 1, #members do
            local member = members[index]
            if member ~= nil and mapIdOf(member) == playerMapId then
                -- Камера участника без включённой ActionCam НЕ трогается.
                if not isActionCamEnabled(member) then
                    skippedNoActionCam = skippedNoActionCam + 1
                elseif attachMemberSilent(member, anchor) then
                    attached = attached + 1
                    if not sameUnit(member, player) then
                        notify(member, GROUP_PREFIX .. "Камера подключена к точке: "
                            .. tostring(playerName) .. ". Личный выход: .rps camera off")
                    end
                end
            end
        end

        notifyGroupAttachResult(player, attached, skippedNoActionCam,
            "Камера подключена к точке: ", playerName)
        return false
    end

    -- 3b) Якорь не создан (fallback): остальные участники смотрят глазами
    -- вызывающего. Сам вызывающий к себе подключиться не может.
    logWarn("group selfcam: SpawnCreature(" .. tostring(WORLD_TRIGGER_ENTRY)
        .. ") returned nil; attaching members to the caller instead")

    for index = 1, #members do
        local member = members[index]
        if member ~= nil
            and not sameUnit(member, player)
            and mapIdOf(member) == playerMapId then
            if not isActionCamEnabled(member) then
                skippedNoActionCam = skippedNoActionCam + 1
            elseif attachMemberSilent(member, player) then
                attached = attached + 1
                notify(member, GROUP_PREFIX .. "Камера подключена к: " .. tostring(playerName)
                    .. ". Личный выход: .rps camera off")
            end
        end
    end

    if attached > 0 then
        notify(player, GROUP_ERROR_PREFIX
            .. "Не удалось создать якорь камеры; участники подключены к вам (подключено: "
            .. tostring(attached) .. ", без ActionCam: " .. tostring(skippedNoActionCam) .. ").")
    elseif skippedNoActionCam > 0 then
        notify(player, GROUP_ERROR_PREFIX
            .. "Не удалось создать якорь камеры. Нет участников с включённой ActionCam (пропущено: "
            .. tostring(skippedNoActionCam) .. "). Игрокам нужно включить .rps actioncam on.")
    else
        notify(player, GROUP_ERROR_PREFIX
            .. "Не удалось создать якорь камеры; участников на карте нет.")
    end
    return false
end

-- ---------------------------------------------------------------------------
-- .rps group streamcam | streamcam — показать группе СВОЮ текущую камеру
-- ---------------------------------------------------------------------------
-- Берём не selection, а уже активную personal-камеру вызывающего
-- (activeCameras[playerKey(player)] — то, что он видит через `.rps camera`),
-- резолвим цель её GUID/карту и вешаем такую же bind sight ауру всем
-- онлайн-участникам группы на этой карте с включённой ActionCam. Сама цель и
-- вызывающий повторную ауру не получают (вызывающий уже смотрит на неё, ему
-- только шлётся SmoothFocus(true) для клиентского плавного перехода).
local function handleGroupStreamCam(player, group, args)
    local trimmed = trim(args)
    local first = trimmed:match("^(%S*)") or ""
    local lowered = first:lower()

    if lowered == "help" then
        sendGroupHelp(player)
        return false
    end
    if lowered == "status" then
        sendGroupStatus(player, group)
        return false
    end
    if lowered == "off" or lowered == "stop" or lowered == "reset" or lowered == "leave" then
        return stopGroupCamera(player, group)
    end
    if trimmed ~= "" and lowered ~= "on" and lowered ~= "start" then
        notify(player, GROUP_ERROR_PREFIX .. "Неизвестный параметр: " .. first
            .. ". Справка: .rps group streamcam help")
        return false
    end

    -- 1) Камера вызывающего: без неё транслировать нечего.
    local key = playerKey(player)
    local entry = activeCameras[key]
    if entry == nil then
        notify(player, GROUP_ERROR_PREFIX
            .. "Сначала подключитесь к цели через .rps camera.")
        return false
    end

    -- 2) Цель могла умереть/уйти/уехать на другую карту — чистим запись.
    local target = resolveCameraTarget(player, entry)
    if target == nil then
        activeCameras[key] = nil
        notify(player, GROUP_ERROR_PREFIX .. "Цель вашей камеры больше недоступна.")
        return false
    end

    -- 3) Групповой якорь selfcam больше не нужен (streamcam — трансляция цели).
    despawnGroupAnchor(groupAnchorKey(group))

    local targetName = callMethod(target, "GetName") or entry.targetName or "?"
    local attached = 0
    local skippedNoActionCam = 0
    local members = groupMembers(group)
    for index = 1, #members do
        local member = members[index]
        if member ~= nil
            and not sameUnit(member, target)
            and sameMap(member, target) then
            if not isActionCamEnabled(member) then
                skippedNoActionCam = skippedNoActionCam + 1
            elseif sameUnit(member, player) then
                -- Вызывающий уже смотрит на цель: ауру не дублируем, только
                -- просим клиент плавно перестроить камеру.
                sendSmoothFocus(member, true)
                attached = attached + 1
            elseif attachMemberSilent(member, target) then
                attached = attached + 1
                notify(member, GROUP_PREFIX .. "Камера подключена к: " .. tostring(targetName)
                    .. ". Личный выход: .rps camera off")
            end
        end
    end

    notifyGroupAttachResult(player, attached, skippedNoActionCam,
        "Камера подключена к: ", targetName)
    return false
end

local function handleGroupCommand(player, action, args)
    local group = requireGroupPermission(player)
    if group == nil then
        return false
    end
    if action == "targetcam" then
        return handleGroupTargetCam(player, group, args)
    end
    if action == "selfcam" then
        return handleGroupSelfCam(player, group, args)
    end
    if action == "streamcam" then
        return handleGroupStreamCam(player, group, args)
    end
    if action == "stopcam" then
        return stopGroupCamera(player, group)
    end
    return false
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
            -- Возврат камеры: сбрасываем клиентский плавный переход, но только
            -- если камера действительно была (иначе лишнего AIO-вызова нет).
            sendSmoothFocus(player, false)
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
        local hadCamera = activeCameras[playerKey(player)] ~= nil
        detachCamera(player)
        if hadCamera then
            sendSmoothFocus(player, false)
        end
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
    if not subcommand or subcommand == "" then
        return true
    end
    local subLower = subcommand:lower()

    -- `.rps group targetcam|selfcam|streamcam|stopcam` — групповая
    -- камера. ВАЖНО: любое ДРУГОЕ `.rps group ...` (и `.rps group` без action)
    -- возвращает true, иначе мы перехватили бы чужие групповые команды.
    if subLower == "group" then
        -- Консоль: не наш случай, пусть команда идёт дальше.
        if not player then
            return true
        end
        local action, rest = (args or ""):match("^(%S*)%s*(.*)$")
        local actionLower = (action or ""):lower()
        if actionLower ~= "targetcam" and actionLower ~= "selfcam"
            and actionLower ~= "streamcam"
            and actionLower ~= "stopcam" then
            return true
        end
        -- Групповые команды не троттлятся: один вызов намеренно вешает ауры
        -- многим участникам, а серия команд подряд должна срабатывать.
        return handleGroupCommand(player, actionLower, rest or "")
    end

    if subLower ~= "camera" then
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

-- Экспорт для тестов: запись якоря selfcam { guid, mapId, unit } или nil.
function M.GetGroupAnchor(group)
    if group == nil then return nil end
    local key = groupAnchorKey(group)
    if key == nil then return nil end
    return groupAnchors[key]
end

-- Диагностика/тесты: включён ли клиентский ActionCam у участника. Именно этот
-- предикат решает, трогать ли камеру в групповых командах (см. шапку файла).
M.IsActionCamEnabled = isActionCamEnabled

-- Диагностика/тесты: ключ игрока — ВСЕГДА строка tostring(GetGUIDLow()).
-- В Eluna 12.1.5 GetGUIDLow() возвращает новый uint64 userdata на каждый
-- вызов, поэтому ключом таблицы он быть не может (см. guidLow).
M.PlayerKey = playerKey

-- Общая остановка группового показа: `.rps group stopcam` и
-- `.rps group targetcam|selfcam|streamcam off|stop|reset|leave`.
function M.StopGroupCamera(player, group)
    if group == nil then return false end
    return stopGroupCamera(player, group)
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

    -- 3) Групповой якорь (selfcam): если на нём не осталось ни одного активного
    --    наблюдателя — деспавним, чтобы не копить WORLD_TRIGGER в мире.
    for anchorKey, anchorEntry in pairs(groupAnchors) do
        local anchorGuid = anchorEntry and anchorEntry.guid
        local hasWatcher = false
        if anchorGuid ~= nil then
            local anchorGuidText = tostring(anchorGuid)
            for _, entry in pairs(activeCameras) do
                if entry and entry.targetGuid ~= nil
                    and tostring(entry.targetGuid) == anchorGuidText then
                    hasWatcher = true
                    break
                end
            end
        end
        if not hasWatcher then
            -- Удаление текущего ключа внутри pairs допустимо в Lua.
            despawnGroupAnchor(anchorKey)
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
                    .. "bind sight spells [%s] applied via Unit:AddAura (view only); "
                    .. ".rps group targetcam/selfcam/streamcam/stopcam enabled "
                    .. "(ActionCam-gated, anchor entry %d, TempSummonType %d).",
                PLAYER_EVENT_ON_COMMAND,
                PLAYER_EVENT_ON_LOGOUT,
                table.concat(parts, ", "),
                WORLD_TRIGGER_ENTRY,
                TEMPSUMMON_MANUAL_DESPAWN
            ))
        end
    else
        logError("RegisterPlayerEvent unavailable; .rps camera not registered")
    end
end

return M
