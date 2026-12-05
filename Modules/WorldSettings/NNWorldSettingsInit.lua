--[[ Modules/WorldSettings/NNWorldSettingsInit.lua — режим настройки мира (C++: .worldsettings)

    Игрок включает режим командой .worldsettings и кликает правой кнопкой по своей гошке.
    Ядро проверяет клик, запоминает выбранную гошку и из тика мира вызывает OnCoreEvent.
    Этот файл открывает окно на клиенте (NNWorldSettingsClient.lua) и передаёт ядру нажатия
    кнопок меню. Все проверки (режим, авторство, место, текст записки) делает ядро.

    Клик по гошке с запиской вне режима тоже приходит сюда: ядро отдаёт заголовок записки и
    текст, а этот файл показывает их игроку в окне или, если окна нет, в чате.
]]

if not _G.NN_BOOTSTRAP_ACTIVE then return end

local NobleNext = require("NobleNext")
if not NobleNext.IsMainState() then
    return {}
end

if _G.NN_WORLDSETTINGS_BOOTSTRAPPED then
    return package.loaded["Modules.WorldSettings.NNWorldSettingsInit"] or {}
end
_G.NN_WORLDSETTINGS_BOOTSTRAPPED = true

local HANDLER_NAME = "NN_WorldSettings"
local CHAT_PREFIX = "|cff66ccff[Настройка мира]|r "
local NOTE_CHAT_PREFIX = "|cff66ccff[Записка]|r "
-- Сколько ждать от клиента подтверждение, что окно дошло.
local ACK_TIMEOUT_MS = 2000
-- Текст длиннее ядру не передаём: это 1000 символов по 4 байта с двойным запасом.
local MAX_NOTE_BYTES = 8000
-- То же для заголовка: 64 символа.
local MAX_TITLE_BYTES = 512
-- Сколько строк записки уходит в чат запасным путём. В записке из коротких строк их сотни.
local MAX_CHAT_NOTE_LINES = 20

-- Код ошибки ядра -> текст для игрока.
local ERROR_MESSAGES = {
    NO_MODE = "Режим настройки мира выключен.",
    NO_TARGET = "Объект больше не существует.",
    NOT_AUTHOR = "Этот объект может настраивать только его автор.",
    TYPE_NOT_ALLOWED = "Объекты этого типа настраивать нельзя.",
    BAD_PLACE = "Здесь нельзя ставить точку телепорта.",
    TEXT_EMPTY = "Записка пустая: напишите текст.",
    TEXT_TOO_LONG = "Текст слишком длинный: не больше 1000 символов.",
    TEXT_INVALID = "Текст не принят: в нём есть испорченные символы.",
    TITLE_TOO_LONG = "Заголовок слишком длинный: не больше 64 символов.",
    TITLE_INVALID = "Заголовок не принят: в нём есть испорченные символы.",
    DB_ERROR = "Не получилось сохранить. Попробуйте ещё раз чуть позже.",
}

local AIO = NobleNext.AIO

NobleNext.WorldSettings = {}

-- Окна, по которым ещё ждём подтверждение: pendingAcks[номер персонажа][номер отправки] = true.
local pendingAcks = {}
local lastToken = 0

-- Ключ персонажа в pendingAcks. GetGUIDLow отдаёт 64-битное число как userdata, и каждый вызов
-- создаёт новую: как ключ таблицы она не находится. Строка с тем же числом находится всегда.
local function PlayerKey(player)
    return tostring(player:GetGUIDLow())
end

-- Отправляет клиенту окно и ждёт подтверждение. Подтверждает клиентская часть модуля, а она
-- работает только с аддоном AIO_Client. Если за 2 секунды подтверждения нет, зовёт fallback(player).
local function SendWithAck(player, method, fallback, ...)
    lastToken = lastToken + 1
    local token = lastToken
    local guid = player:GetGUID()
    local key = PlayerKey(player)

    pendingAcks[key] = pendingAcks[key] or {}
    pendingAcks[key][token] = true
    AIO.Handle(player, HANDLER_NAME, method, token, ...)

    CreateLuaEvent(function()
        local pending = pendingAcks[key]
        if not pending then
            return
        end

        local unconfirmed = pending[token]
        pending[token] = nil
        if next(pending) == nil then
            pendingAcks[key] = nil
        end
        if not unconfirmed then
            return
        end

        local online = GetPlayerByGUID(guid)
        if online then
            fallback(online)
        end
    end, ACK_TIMEOUT_MS, 1)
end

-- В окне клиента пустая строка между абзацами пропадала. Поэтому в окна она уходит строкой
-- из одного пробела: такую клиент не теряет. Строк из одних пробелов в записке не бывает, ядро
-- их не хранит, так что редактор знает, что это пустая строка, и возвращает её как была.
-- Две пустые строки подряд ядро тоже не хранит, поэтому одной замены хватает.
local function KeepEmptyLines(text)
    return (text:gsub("\n\n", "\n \n"))
end

-- Состояние выбранной гошки для окна меню: { name, behavior, teleport, noteTitle, noteText,
-- canSetBehavior, canPickUp } или nil. nil значит, что настраивать нечего: режим выключен или гошку удалили.
-- canSetBehavior - на гошку можно повесить телепорт или записку; canPickUp - её можно двигать и
-- убирать в коллекцию (Modules/Collection). Ядро без коллекции этих полей не отдаёт.
-- Номер гошки клиенту не отправляется: сервер сам помнит, какую гошку выбрал игрок.
local function MenuState(player)
    local state = player:WorldSettingsGetState()
    if not state then
        return nil
    end
    return {
        name = state.name,
        behavior = state.behavior,
        teleport = state.teleport,
        noteTitle = state.noteTitle,
        noteText = state.noteText and KeepEmptyLines(state.noteText),
        canSetBehavior = state.canSetBehavior,
        canPickUp = state.canPickUp,
    }
end

local function SayMenuNeedsAddon(player)
    player:SendBroadcastMessage(CHAT_PREFIX .. "Для настройки нужен аддон AIO_Client.")
end

-- Запасной показ записки: заголовок и текст по строкам в чат.
-- Текст приходит из ядра уже готовым к показу: одиночные черты в нём удвоены.
local function SayNote(player, title, text)
    player:SendBroadcastMessage(NOTE_CHAT_PREFIX .. title)

    local sent = 0
    for line in (text .. "\n"):gmatch("(.-)\n") do
        if sent == MAX_CHAT_NOTE_LINES then
            player:SendBroadcastMessage(NOTE_CHAT_PREFIX .. "Это начало записки. Целиком её показывает окно, для него нужен аддон AIO_Client.")
            return
        end

        -- Пустую строку чат не показывает, поэтому вместо неё уходит пробел.
        player:SendBroadcastMessage(line ~= "" and line or " ")
        sent = sent + 1
    end
end

-- Ядро зовёт эту функцию из тика мира (custom_worldsettings_scripts.cpp):
--   kind "menu" - игрок в режиме настройки кликнул по своей гошке;
--   kind "note" - игрок вне режима кликнул по гошке с запиской, title и text - что показать.
--     Заголовок ядро даёт всегда: у записки без заголовка это «Записка».
function NobleNext.WorldSettings.OnCoreEvent(player, kind, title, text)
    if kind == "menu" then
        -- Если игрок успел выключить режим, состояния нет и окно не открывается.
        local state = MenuState(player)
        if state then
            SendWithAck(player, "OpenMenu", SayMenuNeedsAddon, state)
        end
    elseif kind == "note" then
        SendWithAck(player, "ShowNote", function(online) SayNote(online, title, text) end, title, KeepEmptyLines(text))
    end
end

-- Ответ на нажатие кнопки меню: получилось ли, текст для игрока и новое состояние гошки.
local function SendResult(player, ok, errorCode, successMessage)
    local message = successMessage
    if not ok then
        message = ERROR_MESSAGES[errorCode] or ("Не получилось: " .. tostring(errorCode))
    end
    AIO.Handle(player, HANDLER_NAME, "Result", ok, message, MenuState(player))
end

local Handlers = AIO.AddHandlers(HANDLER_NAME, {})

-- Клиент получил окно меню или записки.
function Handlers.Shown(player, token)
    -- token == token отсекает NaN: таким ключом таблицу трогать нельзя.
    local pending = pendingAcks[PlayerKey(player)]
    if pending and type(token) == "number" and token == token then
        pending[token] = nil
    end
end

-- Точка телепорта - место, где игрок стоит сейчас, вместе с его RP-фазой.
function Handlers.SetTeleportHere(player)
    local ok, errorCode = player:WorldSettingsSetTeleportHere()
    SendResult(player, ok, errorCode, "Точка телепорта задана.")
end

-- Заголовок и текст проверяет и приводит в порядок ядро. Сюда они приходят как есть, с одиночными чертами.
function Handlers.SetNote(player, title, text)
    if type(title) ~= "string" or type(text) ~= "string" then
        return
    end

    if #title > MAX_TITLE_BYTES then
        SendResult(player, false, "TITLE_TOO_LONG")
        return
    end
    if #text > MAX_NOTE_BYTES then
        SendResult(player, false, "TEXT_TOO_LONG")
        return
    end

    local ok, errorCode = player:WorldSettingsSetNote(title, text)
    SendResult(player, ok, errorCode, "Записка сохранена.")
end

function Handlers.Clear(player)
    local ok, errorCode = player:WorldSettingsClear()
    SendResult(player, ok, errorCode, "Объект снова работает как обычно.")
end

NobleNext.RegisterModule("WorldSettings", { layer = "Modules", aio = HANDLER_NAME, core = "Custom/NobleNext/WorldSettings" })
NobleNext.Log("WorldSettings", "registered (C++ .worldsettings + AIO menu)")

return {}
