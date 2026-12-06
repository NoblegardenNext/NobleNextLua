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
end

function Appearance.OnCoreCommand(player, input, targetGuid, targetName)
    if not ready then
        player:SendBroadcastMessage("Постоянная внешность сейчас недоступна.")
        return
    end

    local command, arguments = input:match("^(%S+)%s*(.*)$")
    local raw = arguments:match("^(%S+)%s*$") or ""
    local isScale = command == "scale" or command == "sscale"
    local value, column, literal
    if isScale then
        local limits = command == "scale" and PLAYER_SCALE or STAFF_SCALE
        if raw:match("^%d+%.?%d*$") or raw:match("^%.%d+$") then
            value = tonumber(raw)
        end
        if not value or value < limits.min or value > limits.max then
            player:SendBroadcastMessage(("Укажите один масштаб от %s до %s. Значение 1 сбрасывает масштаб.")
                :format(limits.min, limits.max))
            return
        end
        column, literal = "perm_scale", tostring(value)
    else
        value = raw:match("^%d+$") and tonumber(raw) or nil
        if not value or value > MAX_DISPLAY_ID or (value ~= 0 and not IsRpsMorphDisplay(value)) then
            player:SendBroadcastMessage("Укажите один существующий DisplayID. Значение 0 снимает постоянный морф.")
            return
        end
        column, literal = "perm_morph", ("%.0f"):format(value)
    end

    local issuerGuid = player:GetGUID()
    if not enqueue(targetGuid, function(id, done)
        local sql = ("INSERT INTO rps_character_appearance (guid, %s) VALUES (%s, %s) ON DUPLICATE KEY UPDATE %s = %s")
            :format(column, id, literal, column, literal)

        local function saved(ok)
            if ok then
                ApplyRpsPermanentAppearance(targetGuid, isScale and value or nil, not isScale and value or nil)
            end
            local issuer = GetPlayerByGUID(issuerGuid)
            if issuer then
                if ok then
                    local property = isScale and "Постоянный масштаб" or "Постоянный морф"
                    issuer:SendBroadcastMessage(("%s для персонажа %s: %s."):format(property, targetName, raw))
                else
                    issuer:SendBroadcastMessage("Не удалось сохранить постоянную внешность.")
                end
            end
            done()
        end

        local called = pcall(RpsCommitAsync, "characters", { sql }, saved)
        if not called then saved(false) end
    end) then
        player:SendBroadcastMessage("Не удалось определить ID персонажа.")
    end
end

if ready then
    RegisterPlayerEvent(PLAYER_EVENT_ON_LOGIN, loadAppearance)
end
NobleNext.RegisterModule("PermanentAppearance", { layer = "Modules", enabled = ready })

return Appearance
