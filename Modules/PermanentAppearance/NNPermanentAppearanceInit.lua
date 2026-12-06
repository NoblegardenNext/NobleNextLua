if not _G.NN_BOOTSTRAP_ACTIVE or GetStateMapId() ~= -1 then return end

local NobleNext = require("NobleNext")
local Appearance = {}
NobleNext.PermanentAppearance = Appearance

local PLAYER_SCALE = { min = 0.5, max = 1.3 }
local STAFF_SCALE = { min = 0.1, max = 10 }
local PLAYER_EVENT_ON_LOGIN = 3
local MAX_DISPLAY_ID = 4294967295

local enabled = type(IsRpsPermanentAppearanceEnabled) == "function" and IsRpsPermanentAppearanceEnabled()
local ready = enabled and type(RpsCommitAsync) == "function" and type(ApplyRpsPermanentAppearance) == "function"
local slotsSupported = ready and type(ApplyRpsAppearanceSlot) == "function"
local slotFields = { morph = "SMorph", size = "SSize", effect = "SEffect" }
local slotColumns = {}
for slot = 1, 3 do
    for _, property in ipairs({ "morph", "size", "effect" }) do
        slotColumns[#slotColumns + 1] = "COALESCE(a." .. slotFields[property] .. slot .. ", 0)"
    end
end
local slotSelect = "SELECT " .. table.concat(slotColumns, ", ")
    .. " FROM characters c LEFT JOIN rps_character_appearance a ON a.guid = c.guid WHERE c.guid = "
local effects, waitingForEffects = nil, {}
local pending = {}

-- Serialize reads and writes for each character, including a login during an offline edit.
local function enqueue(guid, operation)
    local id = tostring(GetGUIDLow(guid))
    if not id:match("^[1-9]%d*$") then return false end

    local queue = pending[id]
    if queue then
        queue[#queue + 1] = operation
        return true
    end

    queue = { operation }
    pending[id] = queue
    local function run()
        queue[1](id, function()
            table.remove(queue, 1)
            if queue[1] then
                run()
            else
                pending[id] = nil
            end
        end)
    end
    run()
    return true
end

local function loadSlots(guid)
    enqueue(guid, function(id, done)
        CharDBQueryAsync(slotSelect .. id, function(row)
            if row then
                for slot = 1, 3 do
                    local offset = (slot - 1) * 3
                    local effect = effects[row:GetUInt32(offset + 2)]
                    ApplyRpsAppearanceSlot(guid, slot, row:GetUInt32(offset), row:GetDouble(offset + 1), effect and effect.kit or 0)
                end
            end
            done()
        end)
    end)
end

local function loadAppearance(_, player)
    local guid = player:GetGUID()
    enqueue(guid, function(id, done)
        local sql = "SELECT perm_scale, perm_morph FROM rps_character_appearance WHERE guid = " .. id
        CharDBQueryAsync(sql, function(row)
            if row then
                local scale, morph = row:GetDouble(0), row:GetUInt32(1)
                local scaleArg = (scale and scale > 0 and scale ~= 1) and scale or nil
                local morphArg = (morph and morph > 0) and morph or nil
                if scaleArg or morphArg then
                    ApplyRpsPermanentAppearance(guid, scaleArg, morphArg)
                end
            end
            done()
        end)
    end)
    if slotsSupported then
        if effects then
            loadSlots(guid)
        else
            waitingForEffects[tostring(GetGUIDLow(guid))] = guid
        end
    end
end

local function save(player, targetGuid, column, literal, message, apply)
    local issuerGuid = player:GetGUID()
    if not enqueue(targetGuid, function(id, done)
        local sql = ("INSERT INTO rps_character_appearance (guid, %s) VALUES (%s, %s) ON DUPLICATE KEY UPDATE %s = %s")
            :format(column, id, literal, column, literal)

        local function saved(ok)
            if ok then apply() end
            local issuer = GetPlayerByGUID(issuerGuid)
            if issuer then
                issuer:SendBroadcastMessage(ok and message or "Не удалось сохранить постоянную внешность.")
            end
            done()
        end

        local called = pcall(RpsCommitAsync, "characters", { sql }, saved)
        if not called then saved(false) end
    end) then
        player:SendBroadcastMessage("Не удалось определить ID персонажа.")
    end
end

local function parseId(raw)
    local value = raw:match("^%d+$") and tonumber(raw) or nil
    return value and value <= MAX_DISPLAY_ID and value or nil
end

local function parseScale(raw, limits, allowInherit)
    if not (raw:match("^%d+%.?%d*$") or raw:match("^%.%d+$")) then return nil end
    local value = tonumber(raw)
    if value and ((value >= limits.min and value <= limits.max) or (allowInherit and value == 0)) then
        return value
    end
end

local function listSlots(player)
    local guid = player:GetGUID()
    enqueue(guid, function(id, done)
        CharDBQueryAsync(slotSelect .. id, function(row)
            local current = GetPlayerByGUID(guid)
            if current and row then
                local active = GetRpsActiveAppearanceSlot(guid)
                for slot = 1, 3 do
                    local offset = (slot - 1) * 3
                    local morph, size, effectId = row:GetUInt32(offset), row:GetDouble(offset + 1), row:GetUInt32(offset + 2)
                    local effect = effects[effectId]
                    local label = effect and effect.name or (effectId == 0 and "нет" or "недоступен")
                    current:SendBroadcastMessage(("Облик %d%s. Модель: %d. Размер: %s. Эффект: %d (%s).")
                        :format(slot, active == slot and " (активен)" or "", morph, size == 0 and "обычный" or tostring(size), effectId, label))
                end
            elseif current then
                current:SendBroadcastMessage("Не удалось загрузить список обликов.")
            end
            done()
        end)
    end)
end

local function handleSlotCommand(player, command, arguments, targetGuid, targetName)
    if not effects then
        player:SendBroadcastMessage("Слоты обликов сейчас недоступны.")
        return
    end
    if command == "slots" then
        listSlots(player)
        return
    end
    if command == "effects" then
        player:SendBroadcastMessage("Эффекты превращения. 0 — без эффекта.")
        local ids = {}
        for id in pairs(effects) do ids[#ids + 1] = id end
        table.sort(ids)
        for _, id in ipairs(ids) do
            player:SendBroadcastMessage(("%d. %s"):format(id, effects[id].name))
        end
        return
    end

    local slot, property, raw = arguments:match("^([1-3])%s+(%a+)%s+(%S+)%s*$")
    if not slot or not slotFields[property] then
        player:SendBroadcastMessage("Укажите слот от 1 до 3, параметр morph, size или effect и одно значение.")
        return
    end

    local value, kit
    if property == "size" then
        local limits = command == "sslot" and STAFF_SCALE or PLAYER_SCALE
        value = parseScale(raw, limits, true)
        if not value then
            player:SendBroadcastMessage(("Размер облика от %s до %s. Значение 0 возвращает обычный масштаб."):format(limits.min, limits.max))
            return
        end
    else
        value = parseId(raw)
        local valid = value == 0 or (value and ((property == "morph" and IsRpsMorphDisplay(value)) or (property == "effect" and effects[value])))
        if not valid then
            player:SendBroadcastMessage(property == "morph" and "Укажите существующий DisplayID или 0."
                or "Укажите номер из .rps pperm effects или 0.")
            return
        end
        if property == "effect" then kit = value == 0 and 0 or effects[value].kit end
    end

    save(player, targetGuid, slotFields[property] .. slot, property == "size" and raw or ("%.0f"):format(value),
        ("Настройка облика %s для персонажа %s сохранена."):format(slot, targetName), function()
            ApplyRpsAppearanceSlot(targetGuid, tonumber(slot), property == "morph" and value or nil,
                property == "size" and value or nil, kit)
        end)
end

function Appearance.OnCoreCommand(player, input, targetGuid, targetName)
    if not ready then
        player:SendBroadcastMessage("Постоянная внешность сейчас недоступна.")
        return
    end

    local command, arguments = input:match("^(%S+)%s*(.*)$")
    if command == "slot" or command == "sslot" or command == "slots" or command == "effects" then
        handleSlotCommand(player, command, arguments, targetGuid, targetName)
        return
    end

    local raw = arguments:match("^(%S+)%s*$") or ""
    local isScale = command == "scale" or command == "sscale"
    local value, column, literal
    if isScale then
        local limits = command == "scale" and PLAYER_SCALE or STAFF_SCALE
        value = parseScale(raw, limits, false)
        if not value then
            player:SendBroadcastMessage(("Укажите один масштаб от %s до %s. Значение 1 сбрасывает масштаб.")
                :format(limits.min, limits.max))
            return
        end
        column, literal = "perm_scale", tostring(value)
    else
        value = parseId(raw)
        if not value or (value ~= 0 and not IsRpsMorphDisplay(value)) then
            player:SendBroadcastMessage("Укажите один существующий DisplayID. Значение 0 снимает постоянный морф.")
            return
        end
        column, literal = "perm_morph", ("%.0f"):format(value)
    end

    local property = isScale and "Постоянный масштаб" or "Постоянный морф"
    save(player, targetGuid, column, literal, ("%s для персонажа %s: %s."):format(property, targetName, raw), function()
        ApplyRpsPermanentAppearance(targetGuid, isScale and value or nil, not isScale and value or nil)
    end)
end

if ready then
    RegisterPlayerEvent(PLAYER_EVENT_ON_LOGIN, loadAppearance)
end
if slotsSupported then
    WorldDBQueryAsync("SELECT id, name, visual_kit FROM rps_appearance_effect ORDER BY id", function(row)
        effects = {}
        if row then
            repeat
                local id, kit = row:GetUInt32(0), row:GetUInt32(2)
                if id > 0 and kit > 0 and IsRpsAppearanceVisualKit(kit) then
                    effects[id] = { name = row:GetString(1), kit = kit }
                end
            until not row:NextRow()
        end
        -- Rehydrate slots for online players after reloading Eluna without changing the active slot.
        for _, player in ipairs(GetPlayersInWorld()) do
            local guid = player:GetGUID()
            waitingForEffects[tostring(GetGUIDLow(guid))] = guid
        end
        for _, guid in pairs(waitingForEffects) do loadSlots(guid) end
        waitingForEffects = {}
    end)
end
NobleNext.RegisterModule("PermanentAppearance", { layer = "Modules", enabled = ready })

return Appearance
