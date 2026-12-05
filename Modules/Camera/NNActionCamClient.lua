--[[ Modules/Camera/NNActionCamClient.lua — клиентский AIO-скрипт ActionCam

    Рассылается клиенту через AIO.AddAddon() (см. 00_NobleNext.lua: список
    MODULES содержит "Modules.Camera.NNActionCamClient"). На сервере в main
    state AddAddon() регистрирует файл и возвращает true — тело ниже
    выполняется только на клиенте.

    ВАЖНО: до AIO.AddAddon() нельзя проверять NN_BOOTSTRAP_ACTIVE — на
    клиенте этого флага нет, иначе аддон не зарегистрируется на сервере.

    Канал: AIO "NNActionCam" / метод "Apply".
    Сервер (NNActionCamInit.lua) шлёт: Apply(<mode>[, <value>]):
        "basic"            — комфортный ActionCam (плечо 0.85)
        "full"             — кинематографичный ActionCam (фокус на цели)
        "off"              — камера по умолчанию (сброс тестовых CVar)
        "shoulder", <num>  — только test_cameraOverShoulder (-3..3)
        "status"           — вывести текущие CVar в чат

    WoW 12.1.5: `/console ActionCam on` не работает, поэтому основной
    механизм — прямые C_CVar.SetCVar (SetCVar в старых клиентах).
    ConsoleExec("ActionCam ...") вызывается лишь как best-effort дополнение.

    Публичный глобал для локальной интеграции/тестов:
        _G.NobleNextActionCam.Apply(mode, value)
]]

local AIO = AIO or require("AIO")
if AIO.AddAddon() then
    return
end

if _G.__NN_ACTIONCAM_AIO_CLIENT then
    return
end
_G.__NN_ACTIONCAM_AIO_CLIENT = true

local Handlers = AIO.AddHandlers("NNActionCam", {})

-- ---------------------------------------------------------------------------
-- Константы
-- ---------------------------------------------------------------------------
local COLOR_SUCCESS = "|cff629404"
local COLOR_ERROR   = "|cffff4444"
local PREFIX        = "[ActionCam]|r "

local MIN_SHOULDER = -3
local MAX_SHOULDER = 3

-- Порядок применения. Плечо идёт первым: остальные CVar пересчитываются
-- клиентом уже с новым значением test_cameraOverShoulder.
local PRESET_ORDER = {
    "test_cameraOverShoulder",
    "test_cameraDynamicPitch",
    "test_cameraDynamicPitchBaseFovPad",
    "test_cameraDynamicPitchBaseFovPadFlying",
    "test_cameraDynamicPitchSmartPivotCutoffDist",
    "test_cameraHeadMovementStrength",
    "test_cameraTargetFocusEnemyEnable",
    "test_cameraTargetFocusInteractEnable",
    "CameraKeepCharacterCentered",
    "CameraReduceUnexpectedMovement",
}

-- Пресеты CVar для WoW 12.1.5. Значения — всегда строки (как в C_CVar.SetCVar).
local PRESETS = {
    -- Комфортный ActionCam.
    basic = {
        test_cameraOverShoulder                    = "0.85",
        test_cameraDynamicPitch                    = "1",
        test_cameraDynamicPitchBaseFovPad          = "0.35",
        test_cameraDynamicPitchBaseFovPadFlying    = "0.55",
        test_cameraDynamicPitchSmartPivotCutoffDist = "10",
        test_cameraHeadMovementStrength            = "0.35",
        test_cameraTargetFocusEnemyEnable          = "0",
        test_cameraTargetFocusInteractEnable       = "0",
        CameraKeepCharacterCentered                = "0",
        CameraReduceUnexpectedMovement             = "0",
    },
    -- Кинематографичный ActionCam с фокусом на цели/интеракции.
    full = {
        test_cameraOverShoulder                    = "1.1",
        test_cameraDynamicPitch                    = "1",
        test_cameraDynamicPitchBaseFovPad          = "0.45",
        test_cameraDynamicPitchBaseFovPadFlying    = "0.65",
        test_cameraDynamicPitchSmartPivotCutoffDist = "10",
        test_cameraHeadMovementStrength            = "0.75",
        test_cameraTargetFocusEnemyEnable          = "1",
        test_cameraTargetFocusInteractEnable       = "1",
        CameraKeepCharacterCentered                = "0",
        CameraReduceUnexpectedMovement             = "0",
    },
    -- Сброс: все test_camera* в 0, кроме безопасных значений по умолчанию.
    off = {
        test_cameraOverShoulder                    = "0",
        test_cameraDynamicPitch                    = "0",
        test_cameraDynamicPitchBaseFovPad          = "0.4",
        test_cameraDynamicPitchBaseFovPadFlying    = "0.75",
        test_cameraDynamicPitchSmartPivotCutoffDist = "10",
        test_cameraHeadMovementStrength            = "0",
        test_cameraTargetFocusEnemyEnable          = "0",
        test_cameraTargetFocusInteractEnable       = "0",
        CameraKeepCharacterCentered                = "1",
        CameraReduceUnexpectedMovement             = "0",
    },
}

-- Best-effort консольные команды (основной путь — SetCVar, эта ветка может
-- быть отключена/сломана на 12.1.5, поэтому она идёт под pcall и не влияет
-- на результат).
local CONSOLE_COMMANDS = {
    basic = "ActionCam basic",
    full  = "ActionCam full",
    off   = "ActionCam off",
}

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

local function HasMethod(object, method)
    if object == nil then
        return false
    end
    local ok, value = pcall(function() return object[method] end)
    return ok and type(value) == "function"
end

--- Компактное представление числа: 1 -> "1", 0.85 -> "0.85", -1.5 -> "-1.5".
local function FormatNumber(value)
    local text = string.format("%.2f", value)
    text = text:gsub("0+$", ""):gsub("%.$", "")
    if text == "-0" then
        text = "0"
    end
    return text
end

-- ---------------------------------------------------------------------------
-- Безопасная работа с CVar
-- ---------------------------------------------------------------------------
local function GetCVarSafe(name)
    local getter
    if type(C_CVar) == "table" and type(C_CVar.GetCVar) == "function" then
        getter = C_CVar.GetCVar
    elseif type(GetCVar) == "function" then
        getter = GetCVar
    end
    if not getter then
        return nil
    end
    local ok, value = pcall(getter, name)
    if ok then
        return value
    end
    return nil
end

--- Единая точка записи CVar. pcall обязателен: на 12.1.5 часть CVar может
--- отсутствовать, но батч из-за одного имени падать не должен.
local function SetCVarSafe(name, value)
    if type(name) ~= "string" or name == "" then
        return false
    end
    if value == nil then
        return false
    end
    if type(value) ~= "string" then
        value = tostring(value)
    end
    local setter
    if type(C_CVar) == "table" and type(C_CVar.SetCVar) == "function" then
        setter = C_CVar.SetCVar
    elseif type(SetCVar) == "function" then
        setter = SetCVar
    end
    if not setter then
        return false
    end
    local ok = pcall(setter, name, value)
    return ok and true or false
end

-- ---------------------------------------------------------------------------
-- Подавление предупреждения EXPERIMENTAL_CVAR_WARNING
-- ---------------------------------------------------------------------------
-- Экспериментальные test_camera* CVar открывают подтверждающий попап на
-- каждый вызов. На время батча попап скрывается, а событие
-- EXPERIMENTAL_CVAR_CONFIRMATION_NEEDED временно снимается с UIParent и
-- возвращается на следующем кадре. Любой сбой UI здесь не должен ломать
-- применение режима, поэтому всё под pcall.
local function SuppressExperimentalCVarWarning()
    if type(StaticPopup_Hide) == "function" then
        pcall(StaticPopup_Hide, "EXPERIMENTAL_CVAR_WARNING")
    end

    local parent = _G.UIParent
    local restore = nil
    if parent ~= nil and HasMethod(parent, "IsEventRegistered")
        and HasMethod(parent, "UnregisterEvent")
        and HasMethod(parent, "RegisterEvent") then
        local ok, registered = pcall(parent.IsEventRegistered, parent,
            "EXPERIMENTAL_CVAR_CONFIRMATION_NEEDED")
        if ok and registered then
            local okUnregister = pcall(parent.UnregisterEvent, parent,
                "EXPERIMENTAL_CVAR_CONFIRMATION_NEEDED")
            if okUnregister then
                restore = function()
                    pcall(parent.RegisterEvent, parent, "EXPERIMENTAL_CVAR_CONFIRMATION_NEEDED")
                end
            end
        end
    end

    -- Возврат отложен на кадр: CVar применяются синхронно, а подтверждение
    -- (если клиент всё же его пошлёт) приходит после текущего обработчика.
    return function()
        if not restore then
            return
        end
        if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
            local ok = pcall(C_Timer.After, 0, restore)
            if ok then
                return
            end
        end
        restore()
    end
end

local function TryConsoleExec(presetName)
    local command = CONSOLE_COMMANDS[presetName]
    if not command or type(ConsoleExec) ~= "function" then
        return false
    end
    local ok = pcall(ConsoleExec, command)
    return ok and true or false
end

--- Применяет пресет. shoulderOverride (строка) переопределяет только
--- test_cameraOverShoulder (ветка "on" с числовым значением).
local function ApplyPreset(presetName, shoulderOverride)
    local preset = PRESETS[presetName]
    if not preset then
        return false
    end
    local restore = SuppressExperimentalCVarWarning()
    local applied = false
    for index = 1, #PRESET_ORDER do
        local name = PRESET_ORDER[index]
        local value = preset[name]
        if value ~= nil then
            if name == "test_cameraOverShoulder" and shoulderOverride ~= nil then
                value = shoulderOverride
            end
            if SetCVarSafe(name, value) then
                applied = true
            end
        end
    end
    restore()
    return applied
end

-- ---------------------------------------------------------------------------
-- AIO-обработчики
-- ---------------------------------------------------------------------------
--- Handlers.Apply(player, mode, value) — вызывается сервером через AIO.
--- player на клиенте не нужен; первый аргумент присутствует по протоколу AIO.
function Handlers.Apply(_, mode, value)
    local requested = tostring(mode or ""):lower()
    if requested == "" then
        requested = "on"
    end

    if requested == "on" or requested == "basic" then
        local shoulder = nil
        local numeric = tonumber(value)
        if numeric ~= nil and numeric == numeric
            and numeric >= MIN_SHOULDER and numeric <= MAX_SHOULDER then
            shoulder = FormatNumber(numeric)
        end
        ApplyPreset("basic", shoulder)
        TryConsoleExec("basic")
        Print(COLOR_SUCCESS .. PREFIX .. "Включён режим: базовый (плечо "
            .. tostring(shoulder or PRESETS.basic.test_cameraOverShoulder) .. ").")
        return true
    end

    if requested == "full" then
        ApplyPreset("full", nil)
        TryConsoleExec("full")
        Print(COLOR_SUCCESS .. PREFIX .. "Включён режим: полный.")
        return true
    end

    if requested == "off" or requested == "reset" or requested == "default" then
        ApplyPreset("off", nil)
        TryConsoleExec("off")
        Print(COLOR_SUCCESS .. PREFIX .. "Режим отключён (камера по умолчанию).")
        return true
    end

    if requested == "shoulder" then
        local numeric = tonumber(value)
        if numeric == nil or numeric ~= numeric
            or numeric < MIN_SHOULDER or numeric > MAX_SHOULDER then
            Print(COLOR_ERROR .. PREFIX .. "Недопустимое значение плеча: "
                .. tostring(value) .. " (допустимо от -3 до 3).")
            return false
        end
        local text = FormatNumber(numeric)
        local restore = SuppressExperimentalCVarWarning()
        SetCVarSafe("test_cameraOverShoulder", text)
        restore()
        Print(COLOR_SUCCESS .. PREFIX .. "Плечо камеры: " .. text .. ".")
        return true
    end

    if requested == "status" then
        Print(COLOR_SUCCESS .. PREFIX .. "Статус:")
        Print("  test_cameraOverShoulder = "
            .. tostring(GetCVarSafe("test_cameraOverShoulder") or "?"))
        Print("  test_cameraDynamicPitch = "
            .. tostring(GetCVarSafe("test_cameraDynamicPitch") or "?"))
        Print("  test_cameraHeadMovementStrength = "
            .. tostring(GetCVarSafe("test_cameraHeadMovementStrength") or "?"))
        return true
    end

    Print(COLOR_ERROR .. PREFIX .. "Неизвестный режим: " .. tostring(mode) .. ".")
    return false
end

-- Публичный глобал: локальные тесты и интеграция без AIO-транспорта.
_G.NobleNextActionCam = _G.NobleNextActionCam or {}
_G.NobleNextActionCam.Apply = function(mode, value)
    return Handlers.Apply(nil, mode, value)
end
_G.NobleNextActionCam.Presets = PRESETS

return _G.NobleNextActionCam
