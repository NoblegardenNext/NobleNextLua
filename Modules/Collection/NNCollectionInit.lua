--[[ Modules/Collection/NNCollectionInit.lua — коллекция объектов игрока (C++: .collection)

    У Battle.net-аккаунта есть «сундук»: какие гошки в нём лежат и по сколько штук. Игрок
    открывает окно коллекции и кнопкой «Установить» на плитке ставит объект в мир прицелом по
    земле (заклинание 1500021 «Указать место»). Поставленный
    объект автор двигает, поворачивает, меняет в размере и убирает обратно в сундук.

    Сундук, объекты и все проверки (автор, место, лимит, частота) живут в ядре. Этот файл
    открывает окна на клиенте (NNCollectionClient.lua) и передаёт ядру нажатия кнопок.
    Клик прицелом по земле обрабатывает само ядро: сюда приходит только итог, через OnCoreEvent.

    Номер объекта в мире клиенту не отправляется и от клиента не принимается: ядро само
    помнит, какой объект выбрал игрок.
]]

if not _G.NN_BOOTSTRAP_ACTIVE then return end

local NobleNext = require("NobleNext")
if not NobleNext.IsMainState() then
    return {}
end

if _G.NN_COLLECTION_BOOTSTRAPPED then
    return package.loaded["Modules.Collection.NNCollectionInit"] or {}
end
_G.NN_COLLECTION_BOOTSTRAPPED = true

local HANDLER_NAME = "NN_Collection"
local CHAT_PREFIX = "|cff66ccff[Коллекция]|r "
-- Сколько ждать от клиента подтверждение, что окно дошло.
local ACK_TIMEOUT_MS = 2000
-- Пределы значений от клиента. Ядро проверяет их ещё раз: здесь отсекается явный мусор.
local MIN_STEP, MAX_STEP = 0.01, 5
local MAX_ROTATION = 180
local MIN_SCALE, MAX_SCALE = 0.1, 3
-- Номер шаблона гошки - целое число в 32 бита без знака.
local MAX_ENTRY = 4294967295
local NUDGE_DIRECTIONS = { F = true, B = true, L = true, R = true, UP = true, DOWN = true }

-- Код ошибки ядра -> текст для игрока.
local ERROR_MESSAGES = {
    NO_MODE = "Режим настройки мира выключен. Включите его командой .worldsettings.",
    NO_TARGET = "Объект не выбран или больше не существует.",
    NOT_AUTHOR = "Этот объект может двигать и забирать только его автор.",
    TYPE_NOT_ALLOWED = "Объекты этого типа в коллекцию не кладутся.",
    NOT_OWNED = "Такого объекта в вашем сундуке нет.",
    BAD_PLACE = "Здесь ставить объекты нельзя.",
    TOO_FAR = "Слишком далеко от вас. Выберите место ближе.",
    LIMIT = "Достигнут лимит объектов в мире. Уберите что-нибудь в коллекцию.",
    TOO_FAST = "Слишком часто. Подождите пару секунд.",
    BAD_VALUE = "Значение не принято.",
    NO_MODEL = "У этого объекта нет модели, поставить его нельзя.",
    DB_ERROR = "Не получилось сохранить. Попробуйте ещё раз чуть позже.",
}

local AIO = NobleNext.AIO

NobleNext.Collection = {}

-- Окна, по которым ещё ждём подтверждение: pendingAcks[номер персонажа][номер отправки] = true.
local pendingAcks = {}
local lastToken = 0

-- Ключ персонажа в pendingAcks. GetGUIDLow отдаёт 64-битное число как userdata, и каждый вызов
-- создаёт новую: как ключ таблицы она не находится. Строка с тем же числом находится всегда.
local function PlayerKey(player)
    return tostring(player:GetGUIDLow())
end

-- Отправляет клиенту окно и ждёт подтверждение, как это делает модуль WorldSettings. Подтверждает
-- клиентская часть модуля, а она работает только с аддоном AIO_Client. Если за 2 секунды
-- подтверждения нет, зовёт fallback(player).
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

local function SayWindowNeedsAddon(player)
    player:SendBroadcastMessage(CHAT_PREFIX .. "Для окна коллекции нужен аддон AIO_Client.")
end

-- Методы Player:Collection* появились в ядре вместе с коллекцией. Если ядро старше этих
-- скриптов, метода нет: игрок получает строку в чат, а действие не выполняется.
local function CoreHas(player, method)
    if type(player[method]) == "function" then
        return true
    end
    player:SendBroadcastMessage(CHAT_PREFIX .. "Коллекция пока недоступна: сервер нужно обновить.")
    return false
end

-- Состояние сундука для окна: { items = { { entry, name, fileDataId, stored, placed, favorite }, ... },
-- placedTotal, placedLimit }. Таблица ядра уходит клиенту как есть: в ней только номера
-- шаблонов и счётчики. Названия идут с одиночными чертами, удваивает их клиент при показе.
local function CollectionState(player)
    if type(player.CollectionGetState) ~= "function" then
        return nil
    end
    local state = player:CollectionGetState()
    return type(state) == "table" and state or nil
end

-- Объект, выбранный игроком в режиме настройки: то, что показывает панель правки.
-- nil значит, что править нечего: режим выключен, объект не выбран или удалён.
-- Поля перечислены явно, чтобы номер объекта в мире не ушёл клиенту, даже если ядро его отдаст.
local function SelectedState(player)
    if type(player.CollectionGetSelected) ~= "function" then
        return nil
    end
    local selected = player:CollectionGetSelected()
    if type(selected) ~= "table" then
        return nil
    end
    return {
        entry = selected.entry,
        name = selected.name,
        x = selected.x,
        y = selected.y,
        z = selected.z,
        yaw = selected.yaw,
        pitch = selected.pitch,
        roll = selected.roll,
        scale = selected.scale,
        fromCollection = selected.fromCollection,
    }
end

local function SendOpen(player)
    if not CoreHas(player, "CollectionGetState") then
        return
    end
    local state = CollectionState(player)
    if state then
        SendWithAck(player, "Open", SayWindowNeedsAddon, state)
    end
end

-- Ответ на действие игрока: получилось ли, текст для игрока, сундук и выбранный объект.
-- withState: действие могло изменить сундук, клиенту нужно его новое состояние. Сдвиг и поворот
-- сундук не меняют, и гонять весь список на каждый шаг незачем.
-- Вместо пропущенного значения уходит false, а не nil: nil в середине сообщения AIO может потерять.
local function SendResult(player, ok, errorCode, successMessage, withState)
    local message = successMessage
    if not ok then
        message = ERROR_MESSAGES[errorCode] or ("Не получилось: " .. tostring(errorCode))
    end
    AIO.Handle(player, HANDLER_NAME, "Result", ok and true or false, message,
        withState and CollectionState(player) or false, SelectedState(player) or false)
end

-- Зовёт действие ядра player:<method>(...) и отправляет клиенту итог.
local function Act(player, method, successMessage, withState, ...)
    if not CoreHas(player, method) then
        return
    end
    local ok, errorCode = player[method](player, ...)
    SendResult(player, ok, errorCode, successMessage, withState)
end

-- Число от min до max. NaN и бесконечность не проходят: любое сравнение с NaN ложно.
local function IsNumberBetween(value, min, max)
    return type(value) == "number" and value >= min and value <= max
end

local function IsEntry(value)
    return IsNumberBetween(value, 1, MAX_ENTRY) and value == math.floor(value)
end

-- Ядро зовёт эту функцию из тика мира (custom_collection_scripts.cpp):
--   kind "open"   - игрок набрал .collection;
--   kind "placed" - игрок кликнул прицелом по земле, чтобы поставить объект из сундука;
--   kind "moved"  - игрок кликнул прицелом, чтобы переставить выбранный объект.
-- ok и errorCode - итог клика прицелом. После удачной установки объект уже выбран, и клиент
-- по этому ответу открывает панель правки.
function NobleNext.Collection.OnCoreEvent(player, kind, ok, errorCode)
    if kind == "open" then
        SendOpen(player)
    elseif kind == "placed" then
        SendResult(player, ok, errorCode, "Объект поставлен. Теперь его можно поправить.", true)
    elseif kind == "moved" then
        SendResult(player, ok, errorCode, "Объект переставлен.", true)
    end
end

local Handlers = AIO.AddHandlers(HANDLER_NAME, {})

-- Клиент получил окно коллекции.
function Handlers.Shown(player, token)
    -- token == token отсекает NaN: таким ключом таблицу трогать нельзя.
    local pending = pendingAcks[PlayerKey(player)]
    if pending and type(token) == "number" and token == token then
        pending[token] = nil
    end
end

-- Игрок набрал /collection или нажал «Коллекция» в меню настройки мира.
function Handlers.RequestOpen(player)
    SendOpen(player)
end

-- Игрок нажал «Установить» на плитке. Ядро запоминает, что ставить, на 60 секунд:
-- само заклинание-прицел номер объекта не несёт. Если всё ок, клиенту отвечать нечего: итог
-- придёт после клика по земле.
function Handlers.PrepareNew(player, entry)
    if type(entry) ~= "number" then
        return
    end
    if not IsEntry(entry) then
        SendResult(player, false, "BAD_VALUE")
        return
    end
    if not CoreHas(player, "CollectionPrepareNew") then
        return
    end

    local ok, errorCode = player:CollectionPrepareNew(entry)
    if not ok then
        SendResult(player, false, errorCode, nil, true)
    end
end

-- То же для «Переставить»: прицел перенесёт выбранный объект.
function Handlers.PrepareMove(player)
    if not CoreHas(player, "CollectionPrepareMove") then
        return
    end

    local ok, errorCode = player:CollectionPrepareMove()
    if not ok then
        SendResult(player, false, errorCode)
    end
end

-- Курсор игрока лёг на кнопку-прицел. Клиент рисует у курсора ту модель, что знает в момент
-- начала прицела, поэтому модель шлётся заранее. entry - объект плитки, без него - объект,
-- выбранный для правки («Переставить»). Ответа нет; на старом ядре просто ничего не происходит:
-- о старом ядре игрок узнает при нажатии кнопки.
function Handlers.ShowModel(player, entry)
    if entry ~= nil and not IsEntry(entry) then
        return
    end
    if type(player.CollectionShowReticleModel) ~= "function" then
        return
    end
    player:CollectionShowReticleModel(entry or 0)
end

-- dir - куда сдвинуть относительно взгляда игрока: F, B, L, R, UP, DOWN. step - на сколько.
function Handlers.Nudge(player, dir, step)
    if type(dir) ~= "string" or type(step) ~= "number" then
        return
    end
    if not NUDGE_DIRECTIONS[dir] or not IsNumberBetween(step, MIN_STEP, MAX_STEP) then
        SendResult(player, false, "BAD_VALUE")
        return
    end
    Act(player, "CollectionNudge", "Объект сдвинут.", false, dir, step)
end

-- Поворот в градусах вокруг трёх осей. Три нуля ядру не передаём: поворот ни на сколько - не действие.
function Handlers.Rotate(player, dYaw, dPitch, dRoll)
    if type(dYaw) ~= "number" or type(dPitch) ~= "number" or type(dRoll) ~= "number" then
        return
    end
    local inLimits = IsNumberBetween(dYaw, -MAX_ROTATION, MAX_ROTATION)
        and IsNumberBetween(dPitch, -MAX_ROTATION, MAX_ROTATION)
        and IsNumberBetween(dRoll, -MAX_ROTATION, MAX_ROTATION)
    if not inLimits or (dYaw == 0 and dPitch == 0 and dRoll == 0) then
        SendResult(player, false, "BAD_VALUE")
        return
    end
    Act(player, "CollectionRotate", "Объект повёрнут.", false, dYaw, dPitch, dRoll)
end

function Handlers.ResetRotation(player)
    Act(player, "CollectionResetRotation", "Поворот сброшен.", false)
end

function Handlers.Scale(player, value)
    if type(value) ~= "number" then
        return
    end
    if not IsNumberBetween(value, MIN_SCALE, MAX_SCALE) then
        SendResult(player, false, "BAD_VALUE")
        return
    end
    Act(player, "CollectionSetScale", "Размер изменён.", false, value)
end

-- Выбранный объект уходит из мира в сундук. Его телепорт или записку ядро удаляет вместе с ним.
function Handlers.PickUp(player)
    Act(player, "CollectionPickUp", "Объект убран в коллекцию.", true)
end

-- Игрок нажал звезду на плитке: объект попадает в избранное или уходит из него. Клиент звезду
-- уже переключил, поэтому при удаче отвечать нечего. При отказе клиент получает состояние
-- сундука и возвращает звезду на место.
function Handlers.SetFavorite(player, entry, favorite)
    if type(entry) ~= "number" or type(favorite) ~= "boolean" then
        return
    end
    if not IsEntry(entry) then
        SendResult(player, false, "BAD_VALUE", nil, true)
        return
    end
    if not CoreHas(player, "CollectionSetFavorite") then
        return
    end

    local ok, errorCode = player:CollectionSetFavorite(entry, favorite)
    if not ok then
        SendResult(player, false, errorCode, nil, true)
    end
end

-- Игрок нажал «Переместить» в меню настройки мира: открыть панель правки выбранного объекта.
function Handlers.OpenEditor(player)
    if not CoreHas(player, "CollectionGetSelected") then
        return
    end

    local selected = SelectedState(player)
    if not selected then
        SendResult(player, false, "NO_TARGET")
        return
    end
    AIO.Handle(player, HANDLER_NAME, "Editor", selected)
end

NobleNext.RegisterModule("Collection", { layer = "Modules", aio = HANDLER_NAME, core = "Custom/NobleNext/Collection" })
NobleNext.Log("Collection", "registered (C++ .collection + AIO catalog and edit panel)")

return {}
