--[[ Modules/WorldSettings/NNWorldSettingsClient.lua - окна режима настройки мира

    Этот файл уходит игроку через AIO и собирает окна из виджетов аддона NobleNextLib:
      - меню настройки своей гошки, из него же открываются коллекция объектов и панель правки
        (их окна собирает Modules/Collection/NNCollectionClient.lua);
      - редактор записки;
      - окно чтения записки (его видит любой игрок, кликнувший по гошке с запиской).
    Если аддона NobleNextLib у игрока нет, вместо окна в чат выводится строка.

    Пока режим включён, края экрана светятся голубым: режим видно сразу, а не только по
    иконке ауры. Свечению аддон NobleNextLib не нужен.

    Вертикальная черта. Клиент читает "|" как начало служебного кода (цвет, ссылка), а "||"
    показывает как одну черту. Сервер хранит заголовок и текст записки с одиночными чертами.
    Для показа он присылает их с удвоенными чертами, поэтому цвета и ссылки в записке не работают.
    В редактор заголовок и текст кладутся тоже с удвоенными чертами, а перед отправкой они снова
    становятся одиночными.

    Пустая строка между абзацами приходит с сервера строкой из одного пробела: пустую окно
    теряло. Окно чтения так её и показывает, а редактор возвращает пустую строку.

    Не проверять NN_BOOTSTRAP_ACTIVE до AddAddon - иначе клиент не получит этот файл.
]]

local AIO = AIO or require("AIO")
if AIO.AddAddon() then
    return
end

if _G.__NN_WORLDSETTINGS_AIO_CLIENT then
    return
end
_G.__NN_WORLDSETTINGS_AIO_CLIENT = true

local HANDLER_NAME = "NN_WorldSettings"
-- Аура «Режим настройки мира». Режим включён, пока она висит на игроке.
local MODE_AURA_SPELL_ID = 1500020
local CHAT_PREFIX = "|cff66ccff[Настройка мира]|r "
local NOTE_CHAT_PREFIX = "|cff66ccff[Записка]|r "
local WINDOW_WIDTH = 320
local WINDOW_HEIGHT = 334
local BUTTON_WIDTH = 240
local NOTE_WINDOW_WIDTH = 440
local NOTE_WINDOW_HEIGHT = 380
-- Лимит записки в символах. Проверяет его сервер, здесь он только для счётчика.
local NOTE_MAX_LENGTH = 1000
-- Сколько строк записки печатать в чат, когда окна нет.
local CHAT_NOTE_MAX_LINES = 20
-- Сколько секунд ждать, прежде чем закрыть окно из-за пропавшей ауры (см. auraWatcher).
local AURA_RECHECK_DELAY = 1

local Handlers = AIO.AddHandlers(HANDLER_NAME, {})

local menu          -- собранное окно меню: mini, name, behavior, status, clear, note, setTeleport, move, pickUp
local editor        -- собранный редактор записки: mini, title, edit, counter, status
local reader        -- собранное окно чтения: mini, scroll, child, text
local buildProblems = {} -- [функция сборки окна] = почему окно не собралось; повторно его не собираем
local menuState     -- состояние гошки, которое сейчас показывает меню
local savingNote = false -- редактор отправил текст и ждёт ответ сервера

local function EscapeBars(text)
    return (text:gsub("|", "||"))
end

local function UnescapeBars(text)
    return (text:gsub("||", "|"))
end

-- Название карты по её номеру. У карт, которых клиент не знает, показываем номер.
local function MapName(mapId)
    local name = GetRealZoneText(mapId)
    if name and name ~= "" then
        return name
    end
    return "карта " .. tostring(mapId)
end

-- state: { name = название гошки, behavior = "none", "teleport" или "note",
--          teleport = { map, x, y, z }, noteTitle, noteText = заголовок и текст записки с одиночными чертами,
--          canSetBehavior = false, если на гошку этого типа телепорт и записка не вешаются,
--          canPickUp = true, если гошку можно двигать и убирать в коллекцию }
local function BehaviorLine(state)
    local teleport = state.teleport
    if state.behavior == "teleport" and type(teleport) == "table" then
        return string.format("Поведение: телепорт, %s (%.0f, %.0f, %.0f)",
            MapName(teleport.map), teleport.x, teleport.y, teleport.z)
    end
    if state.behavior == "note" then
        return "Поведение: записка"
    end
    if state.behavior == "none" then
        return "Поведение: нет"
    end
    return "Поведение: " .. tostring(state.behavior)
end

local function HasModeAura()
    local query = C_UnitAuras and C_UnitAuras.GetPlayerAuraBySpellID
    if type(query) ~= "function" then return false end
    local ok, aura = pcall(query, MODE_AURA_SPELL_ID)
    return ok and not (issecretvalue and issecretvalue(aura)) and aura ~= nil
end

-- Закрывает всё, что относится к настройке. Окно чтения записки остаётся: оно не про режим.
local function CloseMenu()
    if menu then
        menu.mini:Hide()
    end
    if editor then
        editor.mini:Hide()
    end
    savingNote = false
end

local function ShowState(state)
    menuState = state
    menu.name:SetText(tostring(state.name))
    menu.behavior:SetText(BehaviorLine(state))
    menu.clear:SetEnabled(state.behavior ~= "none")
    menu.note:SetText(state.behavior == "note" and "Изменить записку" or "Сделать запиской")
    -- Ядро без коллекции этих полей не присылает: тогда телепорт и записка работают как раньше,
    -- а кнопки коллекции выключены.
    menu.setTeleport:SetEnabled(state.canSetBehavior ~= false)
    menu.note:SetEnabled(state.canSetBehavior ~= false)
    menu.move:SetEnabled(state.canPickUp == true)
    menu.pickUp:SetEnabled(state.canPickUp == true)
end

local function SetStatus(label, ok, message)
    label:SetText(tostring(message))
    if ok then
        label:SetTextColor(0.4, 1, 0.4)
    else
        label:SetTextColor(1, 0.35, 0.35)
    end
end

-- Рамка с прокруткой: в ней живёт поле ввода редактора или текст записки.
local function CreateScrollArea(Lib, body, topOffset, bottomOffset)
    local shell = CreateFrame("Frame", nil, body, "BackdropTemplate")
    shell:SetPoint("TOPLEFT", body, "TOPLEFT", 8, -topOffset)
    shell:SetPoint("BOTTOMRIGHT", body, "BOTTOMRIGHT", -8, bottomOffset)
    Lib.Theme.Apply(shell, "input")

    local scroll = Lib.Scroll.CreateFrame(shell)
    scroll:SetPoint("TOPLEFT", shell, "TOPLEFT", 6, -6)
    scroll:SetPoint("BOTTOMRIGHT", shell, "BOTTOMRIGHT", -24, 6)
    return shell, scroll
end

-- Собирает окно при первом показе: build() возвращает его части. Если собрать его не из чего
-- или сборка упала, возвращает nil и причину. Причина запоминается, это окно больше не собирается.
local function Build(build)
    if not buildProblems[build] then
        if type(_G.NobleNextLib) ~= "table" then
            buildProblems[build] = "нужен аддон NobleNextLib"
        else
            -- pcall: аддон NobleNextLib ведёт другая команда, его виджеты могут измениться.
            local ok, result = pcall(build)
            if ok then
                return result
            end
            buildProblems[build] = "ошибка сборки окна: " .. tostring(result)
        end
    end

    return nil, buildProblems[build]
end

local function UpdateNoteCounter()
    -- Поле может сообщить об изменении ещё до того, как редактор собран целиком.
    if not editor then
        return
    end

    local length = strlenutf8(UnescapeBars(editor.edit:GetText() or ""))
    editor.counter:SetText(length .. " / " .. NOTE_MAX_LENGTH)
    if length > NOTE_MAX_LENGTH then
        editor.counter:SetTextColor(1, 0.35, 0.35)
    else
        editor.counter:SetTextColor(0.8, 0.8, 0.8)
    end
end

local function SaveNote()
    savingNote = true
    editor.status:SetText("")
    AIO.Handle(HANDLER_NAME, "SetNote", UnescapeBars(editor.title:GetText() or ""), UnescapeBars(editor.edit:GetText() or ""))
end

local function BuildEditor()
    local Lib = _G.NobleNextLib
    -- Как и меню, редактор не закрывается по Escape: Escape только убирает курсор из поля.
    local mini = Lib.Window.CreateMini({
        name = "NNWorldSettingsNoteEditor",
        title = "Записка на объекте",
        width = NOTE_WINDOW_WIDTH,
        height = NOTE_WINDOW_HEIGHT,
    })
    local body = mini:GetContent()

    -- Заголовок одной строкой, как тема письма. Enter и Tab переводят курсор в текст.
    local titleLabel = Lib.Widgets.CreateLabel(body, { text = "Заголовок" })
    titleLabel:SetPoint("TOPLEFT", body, "TOPLEFT", 10, -14)

    local title = Lib.Widgets.CreateEditBox(body, { height = 22 })
    title:SetPoint("LEFT", titleLabel, "RIGHT", 8, 0)
    title:SetPoint("RIGHT", body, "RIGHT", -8, 0)
    title:SetTextInsets(6, 6, 0, 0)

    local shell, scroll = CreateScrollArea(Lib, body, 40, 64)
    shell:EnableMouse(true)

    local edit = CreateFrame("EditBox", nil, scroll)
    edit:SetMultiLine(true)
    edit:SetAutoFocus(false)
    edit:SetFontObject("GameFontHighlight")
    edit:SetWidth(NOTE_WINDOW_WIDTH - 60)
    -- Без лимита на клиенте: длину проверяет сервер, а счётчик ниже её показывает.
    edit:SetMaxLetters(0)
    edit:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    edit:SetScript("OnTextChanged", UpdateNoteCounter)
    edit:SetScript("OnCursorChanged", function(self, _, y, _, cursorHeight)
        ScrollingEdit_OnCursorChanged(self, 0, y, 0, cursorHeight)
    end)
    edit:SetScript("OnUpdate", function(self, elapsed)
        ScrollingEdit_OnUpdate(self, elapsed, scroll)
    end)
    scroll:SetScrollChild(edit)
    shell:SetScript("OnMouseDown", function() edit:SetFocus() end)
    title:SetScript("OnEnterPressed", function() edit:SetFocus() end)
    title:SetScript("OnTabPressed", function() edit:SetFocus() end)

    local counter = Lib.Widgets.CreateLabel(body, { text = "" })
    counter:SetPoint("TOPRIGHT", shell, "BOTTOMRIGHT", 0, -6)

    -- Ответ сервера, если текст не принят.
    local status = Lib.Widgets.CreateLabel(body, { text = "" })
    status:SetPoint("TOPLEFT", shell, "BOTTOMLEFT", 0, -6)
    status:SetPoint("RIGHT", counter, "LEFT", -8, 0)
    status:SetJustifyH("LEFT")
    status:SetWordWrap(false)

    local save = Lib.Widgets.CreateButton(body, { text = "Сохранить", width = 120, onClick = SaveNote })
    save:SetPoint("BOTTOMRIGHT", body, "BOTTOM", -4, 10)

    local cancel = Lib.Widgets.CreateButton(body, { text = "Отмена", width = 120, onClick = function() mini:Hide() end })
    cancel:SetPoint("BOTTOMLEFT", body, "BOTTOM", 4, 10)

    return { mini = mini, title = title, edit = edit, counter = counter, status = status }
end

local function BuildReader()
    local Lib = _G.NobleNextLib
    local mini = Lib.Window.CreateMini({
        name = "NNWorldSettingsNoteReader",
        title = "Записка",
        width = NOTE_WINDOW_WIDTH,
        height = NOTE_WINDOW_HEIGHT,
        closeOnEscape = true,
    })
    local body = mini:GetContent()

    local _, scroll = CreateScrollArea(Lib, body, 8, 44)

    local child = CreateFrame("Frame", nil, scroll)
    child:SetSize(NOTE_WINDOW_WIDTH - 60, 1)
    scroll:SetScrollChild(child)

    local text = Lib.Widgets.CreateLabel(child, { text = "" })
    text:SetPoint("TOPLEFT", child, "TOPLEFT", 0, 0)
    text:SetWidth(NOTE_WINDOW_WIDTH - 60)
    text:SetJustifyH("LEFT")
    text:SetJustifyV("TOP")

    local close = Lib.Widgets.CreateButton(body, { text = "Закрыть", width = 100, onClick = function() mini:Hide() end })
    close:SetPoint("BOTTOM", body, "BOTTOM", 0, 10)

    return { mini = mini, scroll = scroll, child = child, text = text }
end

local function OpenEditor()
    local problem
    if not editor then
        editor, problem = Build(BuildEditor)
    end
    if not editor then
        SetStatus(menu.status, false, "Редактор не открылся: " .. problem)
        return
    end

    local isNote = menuState and menuState.behavior == "note"
    local title = isNote and menuState.noteTitle or ""
    local text = isNote and menuState.noteText or ""
    editor.title:SetText(EscapeBars(tostring(title)))
    -- Строка из пробела - это пустая строка, см. шапку файла.
    editor.edit:SetText(EscapeBars((tostring(text):gsub("\n \n", "\n\n"))))
    editor.status:SetText("")
    savingNote = false
    UpdateNoteCounter()
    editor.mini:Show()
    editor.title:SetFocus()
end

-- Коллекция объектов - отдельный модуль (Modules/Collection). Его клиентская часть отдаёт меню
-- свои действия таблицей NobleNextCollection. Если тот файл до клиента не дошёл, таблицы нет.
local function Collection()
    local collection = _G.NobleNextCollection
    if type(collection) == "table" then
        return collection
    end
    SetStatus(menu.status, false, "Коллекция объектов сейчас недоступна.")
    return nil
end

local function OpenCollection()
    local collection = Collection()
    if collection then
        collection.RequestOpen()
    end
end

-- Открывает панель правки выбранной гошки: сдвиг, поворот, размер, перестановка прицелом.
local function OpenMover()
    local collection = Collection()
    if collection then
        collection.OpenEditor()
    end
end

-- Убирает выбранную гошку в коллекцию. Игрока переспрашивает модуль коллекции, он же сообщает итог.
local function PickUpToCollection()
    local collection = Collection()
    if not collection then
        return
    end

    collection.ConfirmPickUp(menuState.name, function(ok, message)
        if ok then
            -- Гошки больше нет в мире: настраивать нечего.
            CloseMenu()
            print(CHAT_PREFIX .. tostring(message))
        elseif menu.mini:IsShown() then
            SetStatus(menu.status, false, message)
        else
            print(CHAT_PREFIX .. tostring(message))
        end
    end)
end

local function BuildMenu()
    local Lib = _G.NobleNextLib
    -- Окно не закрывается по Escape: с открытым меню игрок идёт к точке телепорта.
    local mini = Lib.Window.CreateMini({
        name = "NNWorldSettingsMenu",
        title = "Настройка объекта",
        width = WINDOW_WIDTH,
        height = WINDOW_HEIGHT,
    })
    local body = mini:GetContent()

    local name = Lib.Widgets.CreateLabel(body, { text = "", outline = true })
    -- Две верхние точки задают только ширину: высоту надпись берёт по тексту.
    name:SetPoint("TOPLEFT", body, "TOPLEFT", 10, -10)
    name:SetPoint("TOPRIGHT", body, "TOPRIGHT", -10, -10)
    name:SetJustifyH("LEFT")
    name:SetWordWrap(false)

    local behavior = Lib.Widgets.CreateLabel(body, { text = "" })
    behavior:SetPoint("TOPLEFT", name, "BOTTOMLEFT", 0, -8)
    behavior:SetPoint("TOPRIGHT", name, "BOTTOMRIGHT", 0, -8)
    behavior:SetJustifyH("LEFT")

    local close = Lib.Widgets.CreateButton(body, { text = "Закрыть", width = 118, onClick = CloseMenu })
    close:SetPoint("BOTTOMLEFT", body, "BOTTOM", 2, 10)

    local collection = Lib.Widgets.CreateButton(body, {
        text = "Коллекция",
        width = 118,
        tooltip = "Открыть сундук объектов",
        onClick = OpenCollection,
    })
    collection:SetPoint("BOTTOMRIGHT", body, "BOTTOM", -2, 10)

    local pickUp = Lib.Widgets.CreateButton(body, {
        text = "Убрать в коллекцию",
        width = BUTTON_WIDTH,
        tooltip = "Объект исчезнет из мира и вернётся в ваш сундук",
        onClick = PickUpToCollection,
    })
    pickUp:SetPoint("BOTTOM", body, "BOTTOM", 0, 46)

    local move = Lib.Widgets.CreateButton(body, {
        text = "Переместить",
        width = BUTTON_WIDTH,
        tooltip = "Сдвинуть, повернуть, изменить размер или переставить объект",
        onClick = OpenMover,
    })
    move:SetPoint("BOTTOM", pickUp, "TOP", 0, 6)

    local clear = Lib.Widgets.CreateButton(body, {
        text = "Убрать поведение",
        width = BUTTON_WIDTH,
        onClick = function() AIO.Handle(HANDLER_NAME, "Clear") end,
    })
    clear:SetPoint("BOTTOM", move, "TOP", 0, 14)

    -- Подпись кнопки меняет ShowState: «Сделать запиской» или «Изменить записку».
    local note = Lib.Widgets.CreateButton(body, {
        text = "Сделать запиской",
        width = BUTTON_WIDTH,
        tooltip = "Игрок, кликнувший по объекту, увидит ваш текст",
        onClick = OpenEditor,
    })
    note:SetPoint("BOTTOM", clear, "TOP", 0, 6)

    local setTeleport = Lib.Widgets.CreateButton(body, {
        text = "Задать точку телепорта здесь",
        width = BUTTON_WIDTH,
        tooltip = "Точкой станет место, где вы стоите",
        onClick = function() AIO.Handle(HANDLER_NAME, "SetTeleportHere") end,
    })
    setTeleport:SetPoint("BOTTOM", note, "TOP", 0, 6)

    -- Ответ сервера на последнее нажатие.
    local status = Lib.Widgets.CreateLabel(body, { text = "" })
    status:SetPoint("BOTTOM", setTeleport, "TOP", 0, 8)
    status:SetWidth(WINDOW_WIDTH - 40)

    return {
        mini = mini, name = name, behavior = behavior, status = status, clear = clear, note = note,
        setTeleport = setTeleport, move = move, pickUp = pickUp,
    }
end

-- Записка в чат, если окно чтения собрать не удалось. Длинную записку показываем не целиком,
-- чтобы не залить чат сотнями строк.
local function PrintNote(title, text)
    print(NOTE_CHAT_PREFIX .. title)

    local printed = 0
    for line in (text .. "\n"):gmatch("(.-)\n") do
        if printed == CHAT_NOTE_MAX_LINES then
            print(NOTE_CHAT_PREFIX .. "Это начало записки. Целиком её показывает окно, для него нужен аддон NobleNextLib.")
            return
        end
        print(line)
        printed = printed + 1
    end
end

-- token - номер отправки: сервер ждёт его обратно и так узнаёт, что окно дошло до клиента.
function Handlers.OpenMenu(player, token, state)
    AIO.Handle(HANDLER_NAME, "Shown", token)

    -- Меню могло прийти уже после того, как игрок снял ауру режима.
    if type(state) ~= "table" or not HasModeAura() then
        return
    end

    local problem
    if not menu then
        menu, problem = Build(BuildMenu)
    end
    if not menu then
        print(CHAT_PREFIX .. "Объект «" .. tostring(state.name) .. "». " .. BehaviorLine(state)
            .. ". Окно настройки не открылось: " .. problem .. ".")
        return
    end

    -- Меню открыли для другой гошки: незаконченный текст относился к прежней.
    if editor then
        editor.mini:Hide()
    end
    savingNote = false

    ShowState(state)
    menu.status:SetText("")
    menu.mini:Show()
end

-- Ответ сервера на кнопку меню или на «Сохранить» в редакторе. Без state настраивать больше
-- нечего: режим выключен или объект удалён. Тогда окна закрываются, а текст уходит в чат.
function Handlers.Result(player, ok, message, state)
    local fromEditor = savingNote
    savingNote = false

    if type(state) ~= "table" then
        CloseMenu()
        print(CHAT_PREFIX .. tostring(message))
        return
    end

    if fromEditor and editor and editor.mini:IsShown() then
        if ok then
            editor.mini:Hide()
        else
            SetStatus(editor.status, false, message)
        end
    end

    if not menu or not menu.mini:IsShown() then
        print(CHAT_PREFIX .. tostring(message))
        return
    end

    ShowState(state)
    SetStatus(menu.status, ok, message)
end

-- Записка на гошке, по которой кликнул игрок. title и text уже с удвоенными чертами.
function Handlers.ShowNote(player, token, title, text)
    AIO.Handle(HANDLER_NAME, "Shown", token)

    if type(title) ~= "string" or type(text) ~= "string" then
        return
    end

    reader = reader or Build(BuildReader)
    if not reader then
        PrintNote(title, text)
        return
    end

    reader.mini:SetTitle(title)
    reader.text:SetText(text)
    reader.child:SetHeight(math.max(1, reader.text:GetStringHeight()))
    reader.scroll:SetVerticalScroll(0)
    reader.mini:Show()
end

-- Свечение по краям экрана. Текстура та же, что у красной рамки при низком здоровье:
-- здесь она обесцвечена и покрашена в голубой цвет режима.
local GLOW_TEXTURE = "Interface\\FullScreenTextures\\LowHealth"
local glow

local function BuildGlow()
    local frame = CreateFrame("Frame", "NNWorldSettingsGlow", UIParent)
    frame:SetAllPoints(UIParent)
    -- Самый нижний слой: свечение не перекрывает окна и не ловит клики.
    frame:SetFrameStrata("BACKGROUND")
    frame:EnableMouse(false)
    frame:Hide()

    local texture = frame:CreateTexture(nil, "BACKGROUND")
    texture:SetAllPoints(frame)
    texture:SetTexture(GLOW_TEXTURE)
    texture:SetDesaturated(true)
    texture:SetVertexColor(0.35, 0.8, 1)
    texture:SetBlendMode("ADD")

    -- Свечение плавно «дышит», чтобы не выглядеть застывшей рамкой.
    local pulse = frame:CreateAnimationGroup()
    pulse:SetLooping("BOUNCE")
    local fade = pulse:CreateAnimation("Alpha")
    fade:SetFromAlpha(0.35)
    fade:SetToAlpha(0.8)
    fade:SetDuration(1.5)
    fade:SetSmoothing("IN_OUT")
    frame:SetScript("OnShow", function() pulse:Play() end)
    frame:SetScript("OnHide", function() pulse:Stop() end)

    return frame
end

-- Показывает свечение, пока на игроке аура режима.
local function UpdateGlow()
    local active = HasModeAura()
    if active and not glow then
        glow = BuildGlow()
    end
    if glow then
        glow:SetShown(active)
    end
end

-- Аура может пропасть без команды: игрок снял её правым кликом. Тогда окна настройки закрываются.
-- Закрываем не сразу, а после повторной проверки: при переходе на другую карту клиент заново
-- получает список аур, а меню должно дожить до точки телепорта.
local auraRecheckPending = false
local auraWatcher = CreateFrame("Frame")
auraWatcher:RegisterUnitEvent("UNIT_AURA", "player")
auraWatcher:SetScript("OnEvent", function()
    UpdateGlow()

    local settingsShown = (menu and menu.mini:IsShown()) or (editor and editor.mini:IsShown())
    if auraRecheckPending or not settingsShown or HasModeAura() then
        return
    end

    auraRecheckPending = true
    C_Timer.After(AURA_RECHECK_DELAY, function()
        auraRecheckPending = false
        if not HasModeAura() then
            CloseMenu()
        end
    end)
end)

-- Интерфейс могли перезагрузить (/reload) при включённом режиме.
UpdateGlow()
