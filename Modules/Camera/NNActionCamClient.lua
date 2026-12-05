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

    Плавность поворота камеры (три дополнительных CVar: cameraYawSmoothSpeed,
    cameraPitchSmoothSpeed, cameraSmoothStyle) задаётся пресетами basic/full/off.
    Временный «особо плавный» переход — отдельный метод канала:
        SmoothFocus(<enabled>) — true: снимок текущих значений + 35/12/4,
                                 false: восстановить снимок и очистить его.

    WoW 12.1.5: `/console ActionCam on` не работает, поэтому основной
    механизм — прямые C_CVar.SetCVar (SetCVar в старых клиентах).
    ConsoleExec("ActionCam ...") вызывается лишь как best-effort дополнение,
    причём ТОЛЬКО ДО установки CVar из PRESETS: встроенная команда ActionCam
    перезаписывает test_camera* обратно в 0, поэтому наши значения обязаны
    применяться после неё (см. bugfix со скриншота: test_cameraOverShoulder=0).

    Публичный глобал для локальной интеграции/тестов:
        _G.NobleNextActionCam.Apply(mode, value)
        _G.NobleNextActionCam.SmoothFocus(enabled)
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
    -- Плавность поворота камеры (12.1.5): применяется последней, чтобы батч
    -- не влиял на уже пересчитанные клиентом test_camera* значения.
    "cameraYawSmoothSpeed",
    "cameraPitchSmoothSpeed",
    "cameraSmoothStyle",
}

-- Три CVar плавности. Для SmoothFocus(true) нужен их полный список, а для
-- восстановления — исходные значения, снятые до первого включения.
local SMOOTH_CVARS = {
    "cameraYawSmoothSpeed",
    "cameraPitchSmoothSpeed",
    "cameraSmoothStyle",
}

-- Особо плавный переход, который ставит Handlers.SmoothFocus(_, true).
local SMOOTH_FOCUS_VALUES = {
    cameraYawSmoothSpeed   = "35",
    cameraPitchSmoothSpeed = "12",
    cameraSmoothStyle      = "4",
}

-- Снимок CVar плавности на момент первого SmoothFocus(true); nil — снимка нет.
local savedSmooth = nil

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
        cameraYawSmoothSpeed                       = "55",
        cameraPitchSmoothSpeed                     = "18",
        cameraSmoothStyle                          = "4",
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
        cameraYawSmoothSpeed                       = "45",
        cameraPitchSmoothSpeed                     = "15",
        cameraSmoothStyle                          = "4",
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
        cameraYawSmoothSpeed                       = "180",
        cameraPitchSmoothSpeed                     = "45",
        cameraSmoothStyle                          = "1",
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

--- Best-effort консольная команда пресета.
---
--- ВАЖНО (bugfix со скриншота): вызывается ДО батча SetCVar. Встроенный
--- клиентский `ActionCam basic/full/off` перезаписывает
--- test_cameraOverShoulder / test_cameraHeadMovementStrength обратно в 0,
--- поэтому если выполнить его ПОСЛЕ наших SetCVar, пресет из PRESETS
--- проигрывает и на скриншоте получались 0 вместо 0.85 / 0.35. Теперь
--- консоль идёт первой, а значения из PRESETS[mode] применяются после и
--- всегда побеждают.
local function RunConsoleBestEffort(presetName)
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
    -- Порядок принципиален: console-best-effort ДО цикла, иначе встроенный
    -- ActionCam затрёт наши CVar нулями (см. комментарий у функции выше).
    RunConsoleBestEffort(presetName)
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
        Print(COLOR_SUCCESS .. PREFIX .. "Включён режим: базовый (плечо "
            .. tostring(shoulder or PRESETS.basic.test_cameraOverShoulder) .. ").")
        return true
    end

    if requested == "full" then
        ApplyPreset("full", nil)
        Print(COLOR_SUCCESS .. PREFIX .. "Включён режим: полный.")
        return true
    end

    if requested == "off" or requested == "reset" or requested == "default" then
        ApplyPreset("off", nil)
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
        Print("  cameraYawSmoothSpeed = "
            .. tostring(GetCVarSafe("cameraYawSmoothSpeed") or "?"))
        Print("  cameraPitchSmoothSpeed = "
            .. tostring(GetCVarSafe("cameraPitchSmoothSpeed") or "?"))
        Print("  cameraSmoothStyle = "
            .. tostring(GetCVarSafe("cameraSmoothStyle") or "?"))
        return true
    end

    Print(COLOR_ERROR .. PREFIX .. "Неизвестный режим: " .. tostring(mode) .. ".")
    return false
end

-- ---------------------------------------------------------------------------
-- Плавность поворота: временный снимок CVar
-- ---------------------------------------------------------------------------
--- Нормализует AIO-аргумент к true/false. AIO обычно передаёт boolean, но
--- строки/числа из /script-вызовов тоже принимаем.
local function NormalizeFlag(enabled)
    if enabled == true or enabled == 1 then
        return true
    end
    if enabled == false or enabled == 0 then
        return false
    end
    if type(enabled) == "string" then
        local text = enabled:lower()
        if text == "true" or text == "1" or text == "on" then
            return true
        end
        if text == "false" or text == "0" or text == "off" then
            return false
        end
    end
    return nil
end

--- Снимок CVar плавности для SmoothFocus: берётся
--- один раз, повторные вызовы не затирают исходные значения значениями
--- временного режима (иначе restore вернул бы 30/12/4 или 35/12/4).
local function SnapshotSmoothValues()
    if savedSmooth ~= nil then
        return savedSmooth
    end
    local snapshot = {}
    for index = 1, #SMOOTH_CVARS do
        local name = SMOOTH_CVARS[index]
        local current = GetCVarSafe(name)
        if current ~= nil then
            snapshot[name] = current
        end
    end
    savedSmooth = snapshot
    return snapshot
end

--- Восстанавливает снимок (если он был) и очищает его. Возвращает true,
--- если хотя бы одно значение удалось записать обратно.
local function RestoreSmoothValues()
    if savedSmooth == nil then
        return false
    end
    local snapshot = savedSmooth
    local restore = SuppressExperimentalCVarWarning()
    local restored = false
    for index = 1, #SMOOTH_CVARS do
        local name = SMOOTH_CVARS[index]
        local value = snapshot[name]
        if value ~= nil and SetCVarSafe(name, value) then
            restored = true
        end
    end
    restore()
    savedSmooth = nil
    return restored
end

--- Handlers.SmoothFocus(player, enabled) — AIO "NNActionCam" / "SmoothFocus".
--- true:  один раз сохраняет текущие cameraYawSmoothSpeed/PitchSmoothSpeed/
---        SmoothStyle и ставит особо плавный переход 35/12/4.
--- false: восстанавливает снимок (если он был) и очищает его.
--- player не нужен; первый аргумент присутствует по протоколу AIO.
function Handlers.SmoothFocus(_, enabled)
    local requested = NormalizeFlag(enabled)
    if requested == nil then
        Print(COLOR_ERROR .. PREFIX .. "SmoothFocus: ожидается true или false.")
        return false
    end

    if requested then
        -- Снимок делается один раз: повторный true не должен затирать
        -- исходные значения значениями самого SmoothFocus.
        SnapshotSmoothValues()

        local restore = SuppressExperimentalCVarWarning()
        local applied = false
        for index = 1, #SMOOTH_CVARS do
            local name = SMOOTH_CVARS[index]
            if SetCVarSafe(name, SMOOTH_FOCUS_VALUES[name]) then
                applied = true
            end
        end
        restore()

        Print(COLOR_SUCCESS .. PREFIX .. "Плавный поворот включён (yaw "
            .. SMOOTH_FOCUS_VALUES.cameraYawSmoothSpeed .. ", pitch "
            .. SMOOTH_FOCUS_VALUES.cameraPitchSmoothSpeed .. ", стиль "
            .. SMOOTH_FOCUS_VALUES.cameraSmoothStyle .. ").")
        return applied
    end

    -- false: восстанавливаем именно снимок, а не хардкод пресета.
    if savedSmooth == nil then
        return true
    end
    local restored = RestoreSmoothValues()

    Print(COLOR_SUCCESS .. PREFIX .. "Плавный поворот: восстановлены прежние значения.")
    return restored
end

-- Публичный глобал: локальные тесты и интеграция без AIO-транспорта.
_G.NobleNextActionCam = _G.NobleNextActionCam or {}
_G.NobleNextActionCam.Apply = function(mode, value)
    return Handlers.Apply(nil, mode, value)
end
_G.NobleNextActionCam.SmoothFocus = function(enabled)
    return Handlers.SmoothFocus(nil, enabled)
end
_G.NobleNextActionCam.Presets = PRESETS

return _G.NobleNextActionCam
