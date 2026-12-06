--[[ Modules/Collection/NNCollectionClient.lua — окна коллекции объектов

    Этот файл уходит игроку через AIO и собирает окна из виджетов аддона NobleNextLib:
      - окно коллекции («сундук объектов»): поиск, избранное, плитки с моделями и кнопкой «Установить»;
      - панель правки поставленного объекта: сдвиг, поворот, размер, «Переставить», «Убрать в коллекцию».
    Если аддона NobleNextLib у игрока нет, вместо окна в чат выводится строка.

    Прицел. Указать точку на земле умеет только заклинание, а применять заклинания аддону
    запрещено. Поэтому «Установить» на плитке и «Переставить» - защищённые кнопки клиента с
    заклинанием 1500021. Перед заклинанием кнопка сообщает серверу, что именно ставить, и сервер
    присылает клиенту модель этого объекта: её клиент рисует у курсора. Клик по земле клиент
    отправляет ядру сам, итог приходит сюда сообщением Result.

    Бой. Окно с защищённой кнопкой клиент не даёт показывать, прятать и настраивать в бою.
    Поэтому в бою окна не открываются и не закрываются, а игрок видит об этом строку в чате.
    Плитки с такими кнопками в бою тоже не перекладываются: список обновится после боя.

    Вид. Окна украшены текстурами хаузинга («сундук дома»). Каждая текстура ставится, только
    если клиент её знает. Без них окна остаются в обычной теме NobleNextLib.

    Вертикальная черта. Клиент читает "|" как начало служебного кода (цвет, ссылка), а "||"
    показывает как одну черту. Названия объектов приходят с сервера с одиночными чертами и
    удваиваются здесь перед показом.

    Не проверять NN_BOOTSTRAP_ACTIVE до AddAddon - иначе клиент не получит этот файл.
]]

local AIO = AIO or require("AIO")
if AIO.AddAddon() then
    return
end

if _G.__NN_COLLECTION_AIO_CLIENT then
    return
end
_G.__NN_COLLECTION_AIO_CLIENT = true

local HANDLER_NAME = "NN_Collection"
-- Заклинание «Указать место»: прицел по земле. Ядро выдаёт его персонажу при входе.
local RETICLE_SPELL_ID = 1500021
local CHAT_PREFIX = "|cff66ccff[Коллекция]|r "
local CATALOG_WIDTH = 540
local CATALOG_HEIGHT = 560
-- Сетка плиток. Плиток собирается только на видимую часть списка: GRID_POOL_ROWS рядов.
-- В окно помещается два ряда с небольшим, при прокрутке видны края ещё двух.
local GRID_COLUMNS = 4
local GRID_POOL_ROWS = 4
local TILE_WIDTH = 116
local TILE_HEIGHT = 176
local TILE_GAP = 6
local ROW_HEIGHT = TILE_HEIGHT + TILE_GAP
local MODEL_SIZE = 92
-- Насколько бледнеет плитка объекта, которого в сундуке не осталось.
local DIMMED_ALPHA = 0.4
-- Значок плитки, пока модель не загрузилась или показать её нечем.
local FALLBACK_ICON = "Interface\\Icons\\INV_Crate_01"
-- Звезда избранного: текстуры аукциона, если клиент их знает, иначе общий значок избранного.
local STAR_ATLAS = "auctionhouse-icon-favorite"
local STAR_OFF_ATLAS = "auctionhouse-icon-favorite-off"
local STAR_TEXTURE = "Interface\\Common\\FavoritesIcon"
local EDITOR_WIDTH = 320
local EDITOR_HEIGHT = 480
local MOVE_STEPS = { 0.05, 0.25, 1 }
local ROTATE_STEPS = { 5, 15, 45 }
-- Пределы размера. Проверяет их сервер, здесь они только для подсказки игроку.
local SCALE_MIN, SCALE_MAX = 0.1, 3
local PICKUP_DIALOG = "NN_COLLECTION_PICKUP"

local Handlers = AIO.AddHandlers(HANDLER_NAME, {})

local catalog       -- собранное окно коллекции: mini, search, favorites, scroll, child, tiles, empty, status, footer
local editor        -- собранная панель правки: mini, name, info, scale, reticle, status
local buildProblems = {} -- [функция сборки окна] = почему окно не собралось; повторно его не собираем
local collectionState    -- сундук с сервера: { items = { { entry, name, fileDataId, stored, placed, favorite }, ... }, placedTotal, placedLimit }
local filteredItems = {} -- строки сундука, которые прошли поиск: их показывают плитки
local selectedEntry      -- entry выбранной плитки
local selectedObject     -- объект в панели правки: { entry, name, x, y, z, yaw, pitch, roll, scale, fromCollection }
local lastSource         -- окно, из которого ушло последнее действие: "catalog" или "editor". В нём покажется ответ
local confirmCallback    -- кому сообщить итог, если игрок подтвердит «Убрать в коллекцию»
local pickUpCallback     -- кому сообщить итог уже отправленного «Убрать в коллекцию»

local function EscapeBars(text)
    return (text:gsub("|", "||"))
end

local function Say(message)
    print(CHAT_PREFIX .. tostring(message))
end

local function Count(value)
    return tonumber(value) or 0
end

-- Убирает пробелы по краям. Класс %s здесь не годится: при некоторых системных кодировках
-- он принимает за пробел байт из середины русской буквы.
local function Trim(text)
    return text:match("^[ \t\r\n]*(.-)[ \t\r\n]*$")
end

-- Единая панель работы с ГОшками из аддона NobleNextGM. Она объявляет OpenForCollection только
-- при включённом GM: тогда правку объекта ведёт она, а встроенная панель BuildEditor остаётся
-- резервом для игроков без NobleNextGM.
local function GobMoverBridge()
    local bridge = _G.NobleNextGobMover
    if type(bridge) ~= "table" or type(bridge.OpenForCollection) ~= "function" then
        -- NobleNextGM is LoadOnDemand: load it before deciding to fall back to BuildEditor,
        -- so clicking «Переместить» right after login opens Пульт маппера immediately.
        if _G.C_AddOns and type(_G.C_AddOns.LoadAddOn) == "function" then
            pcall(_G.C_AddOns.LoadAddOn, "NobleNextGM")
        elseif type(_G.LoadAddOn) == "function" then
            pcall(_G.LoadAddOn, "NobleNextGM")
        end
        bridge = _G.NobleNextGobMover
    end
    if type(bridge) == "table" and type(bridge.OpenForCollection) == "function" then
        return bridge
    end
    return nil
end

-- Панель GobMover сейчас показывает объект, пришедший из коллекции.
local function BridgeCollectionActive(bridge)
    return bridge ~= nil and type(bridge.IsCollectionMode) == "function" and bridge.IsCollectionMode() == true
end

-- Ответ сервера в строку статуса единой панели: в этом режиме встроенная строка не видна.
local function BridgeStatus(ok, message)
    local bridge = GobMoverBridge()
    if BridgeCollectionActive(bridge) and type(bridge.SetCollectionStatus) == "function" then
        bridge.SetCollectionStatus(tostring(message), ok == false)
    end
end

-- Строчные буквы для поиска без учёта регистра. string.lower не знает кириллицу в UTF-8, а при
-- некоторых системных кодировках портит её байты. Поэтому латиница и кириллица переводятся
-- вручную. В UTF-8 «А»-«П» это байты 208 144-159, «Р»-«Я» 208 160-175, «Ё» 208 129;
-- «а»-«п» 208 176-191, «р»-«я» 209 128-143, «ё» 209 145.
local function LowerText(text)
    text = text:gsub("[A-Z]", function(letter)
        return string.char(letter:byte() + 32)
    end)
    text = text:gsub("\208([\129\144-\175])", function(second)
        local byte = second:byte()
        if byte == 129 then
            return "\209\145"
        end
        if byte < 160 then
            return "\208" .. string.char(byte + 32)
        end
        return "\209" .. string.char(byte - 32)
    end)
    return text
end

-- label показывает ответ сервера: зелёным, если получилось, красным, если нет.
-- ok == nil - это подсказка, а не ответ: она серая.
local function SetStatus(label, ok, message)
    -- label бывает nil: в режиме единой панели встроенное окно не собрано, ответ идёт в мост.
    if label then
        label:SetText(tostring(message))
        if ok == nil then
            label:SetTextColor(0.8, 0.8, 0.8)
        elseif ok then
            label:SetTextColor(0.4, 1, 0.4)
        else
            label:SetTextColor(1, 0.35, 0.35)
        end
    end
    -- Единая панель GobMover показывает собственный статус: дублируем ответ туда же.
    BridgeStatus(ok, message)
end

local function IsOpen(window)
    return window ~= nil and window.mini:IsShown()
end

-- Показывает или прячет окно. В бою клиент этого не даёт (см. шапку файла): тогда окно
-- остаётся как было, игрок получает строку в чат, а функция возвращает false.
local function SetWindowShown(window, shown)
    if window.mini:IsShown() == shown then
        return true
    end
    if InCombatLockdown() then
        Say("В бою окна коллекции не открываются и не закрываются. Повторите после боя.")
        return false
    end
    window.mini:SetShown(shown)
    return true
end

-- Отправляет серверу действие игрока и запоминает, из какого окна оно ушло.
local function Send(source, method, ...)
    lastSource = source
    -- Ответ на прежнее «Убрать в коллекцию» так и не пришёл: следующий ответ уже не про него.
    pickUpCallback = nil
    AIO.Handle(HANDLER_NAME, method, ...)
end

-- Знает ли клиент текстуру хаузинга с таким именем.
local function HasAtlas(atlas)
    return C_Texture ~= nil and C_Texture.GetAtlasInfo ~= nil and C_Texture.GetAtlasInfo(atlas) ~= nil
end

-- Текстура хаузинга на frame. Если клиент её не знает, возвращает nil и ничего не создаёт.
local function AddArt(frame, layer, atlas)
    if not HasAtlas(atlas) then
        return nil
    end
    local texture = frame:CreateTexture(nil, layer)
    texture:SetAtlas(atlas)
    return texture
end

-- Выучено ли заклинание-прицел. Без него защищённая кнопка ничего не применит.
local function ReticleKnown()
    if C_SpellBook and C_SpellBook.IsSpellKnown then
        return C_SpellBook.IsSpellKnown(RETICLE_SPELL_ID) == true
    end
    if IsSpellKnown then
        return IsSpellKnown(RETICLE_SPELL_ID) == true
    end
    -- Спросить не у кого: кнопка остаётся включённой.
    return true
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

-- Кнопка-прицел: защищённая кнопка клиента, которая применяет заклинание «Указать место».
-- Тип действия и заклинание задаются один раз при сборке окна и больше не меняются: в бою
-- клиент не даёт их трогать. prepare() срабатывает перед заклинанием и сообщает серверу,
-- что ставить или переставлять. preview() срабатывает, когда курсор ложится на кнопку: модель
-- для прицела должна дойти до клиента раньше клика, иначе у курсора будет прежняя.
local function CreateReticleButton(parent, text, width, hint, prepare, preview)
    local button = CreateFrame("Button", nil, parent, "SecureActionButtonTemplate,UIPanelButtonTemplate")
    button:SetSize(width, 22)
    button:SetText(text)
    -- Клиент применяет заклинание по нажатию или по отпусканию кнопки мыши: это настройка игрока.
    -- Кнопка ловит оба события, тогда прицел включается при любой настройке.
    button:RegisterForClicks("AnyUp", "AnyDown")
    button:SetAttribute("type", "spell")
    button:SetAttribute("spell", RETICLE_SPELL_ID)
    -- PreClick приходит дважды: на нажатие и на отпускание. Серверу хватит первого раза:
    -- до клика по земле он в любом случае успеет.
    button:SetScript("PreClick", function(_, _, down)
        if down ~= false then
            prepare()
        end
    end)

    -- Подсказка нужна и на выключенной кнопке: она объясняет, почему прицел недоступен.
    button:SetMotionScriptsWhileDisabled(true)
    button.hint = hint
    button.tooltip = hint
    button:SetScript("OnEnter", function(self)
        if self:IsEnabled() then
            preview()
        end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine(self.tooltip, 1, 0.82, 0, true)
        GameTooltip:Show()
    end)
    button:SetScript("OnLeave", function()
        GameTooltip:Hide()
    end)
    return button
end

-- Включает кнопку-прицел, если она сейчас нужна (wanted) и заклинание выучено.
-- В бою защищённую кнопку трогать нельзя: её состояние обновится после боя, см. reticleWatcher.
local function UpdateReticleButton(button, wanted)
    if InCombatLockdown() then
        return
    end

    local known = ReticleKnown()
    button.tooltip = known and button.hint or "Прицел недоступен"
    button:SetEnabled(wanted and known)
end

-- ---------------------------------------------------------------- окно коллекции

local function Items()
    local items = collectionState and collectionState.items
    return type(items) == "table" and items or {}
end

-- Строка сундука для выбранной плитки. Объект, которого в сундуке не осталось, выбранным не считается.
local function SelectedItem()
    local items = Items()
    for index = 1, #items do
        local item = items[index]
        if item.entry == selectedEntry then
            return Count(item.stored) > 0 and item or nil
        end
    end
    return nil
end

-- Выбранная плитка выделена: своей текстурой хаузинга или золотой рамкой темы NobleNextLib.
local function StyleTile(tile, selected)
    if tile.selected == selected then
        return
    end
    tile.selected = selected

    if not tile.art then
        _G.NobleNextLib.Theme.Apply(tile, selected and "rowSelected" or "card")
        return
    end

    tile.art:SetAtlas(selected and tile.activeAtlas or "house-chest-list-item-default")
    if selected then
        tile.art:SetVertexColor(1, 0.9, 0.55)
    else
        tile.art:SetVertexColor(1, 1, 1)
    end
end

-- Ставит на рамку модель объекта плитки (tile.fileDataId). Под моделью лежит значок: он
-- прячется, когда клиент загрузил модель. Файл, который рамка PlayerModel показать не умеет
-- (WMO), не загрузится, и плитка останется со значком.
-- Зовётся, только пока рамка модели видна: модель, поставленную на скрытую рамку, клиент теряет.
local function ApplyTileModel(tile)
    tile.icon:Show()
    local accepted = pcall(function()
        tile.model:ClearModel()
        tile.model:SetModel(tile.fileDataId)
    end)
    if not accepted then
        tile.model:Hide()
    elseif not tile.tracksLoading then
        -- Клиент не сообщает о загрузке модели: тогда значок убирается сразу.
        tile.icon:Hide()
    end
end

-- Меняет модель на плитке, когда плитка переходит к другому объекту.
-- Скрытая рамка клиентом очищается: закрыли окно, плитка ушла за край списка. Поэтому модель
-- ставится заново каждый раз, когда рамка становится видимой: см. OnShow в CreateTile.
local function ShowTileModel(tile, fileDataId)
    if tile.fileDataId == fileDataId then
        return
    end
    tile.fileDataId = fileDataId

    tile.icon:Show()
    if type(fileDataId) ~= "number" or fileDataId <= 0 then
        -- Модели нет: прежняя на плитке остаться не должна.
        tile.model:Hide()
        pcall(tile.model.ClearModel, tile.model)
        return
    end

    if tile.model:IsVisible() then
        ApplyTileModel(tile)
    else
        -- Модель поставит OnShow: сразу, если видна сама плитка, или когда плитку и окно покажут.
        tile.model:Show()
    end
end

-- Звезда избранного в углу плитки: яркая у объекта в избранном, бледная у остальных.
local function StyleStar(star, favorite)
    star.favorite = favorite
    if star.onAtlas then
        star.texture:SetAtlas((favorite or not star.offAtlas) and star.onAtlas or star.offAtlas)
    end
    -- Когда отдельной текстуры «не в избранном» нет, та же звезда становится серой и прозрачной.
    local faded = not favorite and not star.offAtlas
    star.texture:SetDesaturated(faded)
    star.texture:SetAlpha(faded and 0.45 or 1)
end

-- Игрок нажал звезду. Она меняется сразу, сервер отвечает, только если отказал: тогда придёт
-- состояние сундука и звезда вернётся. Список здесь не пересобирается, чтобы плитки не прыгали
-- под курсором: порядок и фильтр «Только избранное» обновятся со следующим состоянием сундука.
local function ToggleFavorite(tile)
    local item = tile.item
    item.favorite = not item.favorite
    StyleStar(tile.star, item.favorite)
    Send("catalog", "SetFavorite", item.entry, item.favorite)
end

local function ShowTile(tile, item)
    tile.item = item
    tile.entry = item.entry
    tile.itemName = EscapeBars(tostring(item.name))
    tile.name:SetText(tile.itemName)
    tile.stored:SetText("в сундуке: " .. Count(item.stored))
    tile.placed:SetText("в мире: " .. Count(item.placed))

    local available = Count(item.stored) > 0
    tile:SetEnabled(available)
    tile:SetAlpha(available and 1 or DIMMED_ALPHA)
    StyleTile(tile, item.entry == selectedEntry)
    UpdateReticleButton(tile.install, available)

    -- Ядро без избранного поле favorite не присылает: тогда звезды на плитке нет.
    local knowsFavorite = type(item.favorite) == "boolean"
    tile.star:SetShown(knowsFavorite)
    if knowsFavorite then
        StyleStar(tile.star, item.favorite)
    end

    ShowTileModel(tile, item.fileDataId)
    tile:Show()
end

-- Раскладывает плитки по видимой части списка. Плиток мало (GRID_COLUMNS x GRID_POOL_ROWS),
-- при прокрутке они переезжают на новые ряды и показывают другие объекты. Так в окне с
-- сотнями объектов не живут сотни 3D-моделей.
-- В бою плитки с защищённой кнопкой не двигаются: раскладка подождёт конца боя, см. reticleWatcher.
local function LayoutTiles()
    if InCombatLockdown() then
        return
    end

    local firstRow = math.max(0, math.floor((catalog.scroll:GetVerticalScroll() or 0) / ROW_HEIGHT))
    catalog.firstRow = firstRow

    for index = 1, #catalog.tiles do
        local tile = catalog.tiles[index]
        local item = filteredItems[firstRow * GRID_COLUMNS + index]
        if item then
            local row = firstRow + math.floor((index - 1) / GRID_COLUMNS)
            local column = (index - 1) % GRID_COLUMNS
            tile:ClearAllPoints()
            tile:SetPoint("TOPLEFT", catalog.child, "TOPLEFT", column * (TILE_WIDTH + TILE_GAP), -row * ROW_HEIGHT)
            ShowTile(tile, item)
        else
            tile:Hide()
        end
    end
end

-- Подходит ли строка сундука под строку поиска. query уже в строчных буквах и без пробелов
-- по краям. Ищется и по названию, и по entry: игрок может ввести номер объекта (180123) или его
-- часть - например, скопировав ID со страницы сайта коллекции. Тогда плитка находится сразу.
local function MatchesQuery(item, query)
    if query == "" then
        return true
    end
    if LowerText(tostring(item.name or "")):find(query, 1, true) then
        return true
    end
    return tostring(item.entry or ""):find(query, 1, true) ~= nil
end

-- Обновляет окно по collectionState и строке поиска. resetScroll: список возвращается к началу.
-- После ответа сервера список остаётся на месте, чтобы плитки не прыгали под рукой.
local function RefreshCatalog(resetScroll)
    if not SelectedItem() then
        selectedEntry = nil
    end

    local query = LowerText(Trim(catalog.search:GetText() or ""))
    local items = Items()
    -- Ядро без избранного поле favorite не присылает: тогда флажка «Только избранное» нет.
    local knowsFavorites = #items > 0 and type(items[1].favorite) == "boolean"
    catalog.favorites:SetShown(knowsFavorites)
    local onlyFavorites = knowsFavorites and catalog.favorites:GetChecked()

    -- Порядок строк - как прислал сервер: избранное первым, дальше по названию.
    local favoritesPassed = 0
    filteredItems = {}
    for index = 1, #items do
        local item = items[index]
        if not onlyFavorites or item.favorite == true then
            favoritesPassed = favoritesPassed + 1
            if MatchesQuery(item, query) then
                filteredItems[#filteredItems + 1] = item
            end
        end
    end

    local rows = math.ceil(#filteredItems / GRID_COLUMNS)
    if not InCombatLockdown() then
        catalog.child:SetHeight(math.max(1, rows * ROW_HEIGHT))
        if resetScroll then
            catalog.scroll:SetVerticalScroll(0)
        end
    end
    LayoutTiles()

    if #items == 0 then
        catalog.empty:SetText("В сундуке пока пусто.")
    elseif favoritesPassed == 0 then
        catalog.empty:SetText("В избранном пока пусто.")
    else
        catalog.empty:SetText("Ничего не найдено.")
    end
    catalog.empty:SetShown(#filteredItems == 0)

    catalog.footer:SetText("Поставлено: " .. Count(collectionState.placedTotal) .. " / " .. Count(collectionState.placedLimit))
end

local function SelectEntry(entry)
    selectedEntry = entry
    LayoutTiles()
end

local function CreateTile(Lib, parent)
    local tile = CreateFrame("Button", nil, parent, "BackdropTemplate")
    tile:SetSize(TILE_WIDTH, TILE_HEIGHT)
    -- Подсказка с полным названием нужна и на бледной плитке.
    tile:SetMotionScriptsWhileDisabled(true)

    tile.art = AddArt(tile, "BACKGROUND", "house-chest-list-item-default")
    if tile.art then
        tile.art:SetAllPoints(tile)
        tile.activeAtlas = HasAtlas("house-chest-list-Item-active") and "house-chest-list-Item-active"
            or "house-chest-list-item-default"
    else
        Lib.Theme.Apply(tile, "card")
    end
    tile.selected = false

    local hover = tile:CreateTexture(nil, "HIGHLIGHT")
    hover:SetAllPoints(tile)
    hover:SetColorTexture(1, 1, 1, 0.08)

    local icon = tile:CreateTexture(nil, "ARTWORK")
    icon:SetSize(56, 56)
    icon:SetPoint("TOP", tile, "TOP", 0, -24)
    icon:SetTexture(FALLBACK_ICON)
    tile.icon = icon

    local model = CreateFrame("PlayerModel", nil, tile)
    model:SetSize(MODEL_SIZE, MODEL_SIZE)
    model:SetPoint("TOP", tile, "TOP", 0, -6)
    -- Клик по модели должен доставаться плитке.
    model:EnableMouse(false)
    -- Рамка появится вместе с первым объектом плитки, у которого есть модель.
    model:Hide()
    tile.model = model
    -- pcall: не у каждой версии клиента рамка модели сообщает о загрузке.
    -- Модель может догрузиться, когда плитка уже показывает объект без модели: тогда значок остаётся.
    tile.tracksLoading = pcall(model.SetScript, model, "OnModelLoaded", function()
        if model:IsShown() then
            icon:Hide()
        end
    end)
    -- Рамка модели стала видимой: показали её саму, плитку или всё окно. Модель ставится заново.
    model:SetScript("OnShow", function()
        ApplyTileModel(tile)
    end)

    local star = CreateFrame("Button", nil, tile)
    star:SetSize(20, 20)
    star:SetPoint("TOPRIGHT", tile, "TOPRIGHT", -3, -3)
    -- Звезда лежит поверх модели и ловит клик сама: плитка от него не выбирается.
    -- Она работает и на бледной плитке, которую выбрать нельзя.
    star:SetFrameLevel(model:GetFrameLevel() + 2)
    star.texture = star:CreateTexture(nil, "ARTWORK")
    star.texture:SetAllPoints(star)
    if HasAtlas(STAR_ATLAS) then
        star.onAtlas = STAR_ATLAS
        star.offAtlas = HasAtlas(STAR_OFF_ATLAS) and STAR_OFF_ATLAS or nil
    else
        star.texture:SetTexture(STAR_TEXTURE)
        -- Звезда занимает левый верхний угол файла.
        star.texture:SetTexCoord(0.03125, 0.59375, 0.03125, 0.59375)
    end
    star:SetScript("OnClick", function()
        ToggleFavorite(tile)
    end)
    star:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine(self.favorite and "Убрать из избранного" or "Добавить в избранное", 1, 0.82, 0, true)
        GameTooltip:Show()
    end)
    star:SetScript("OnLeave", function()
        GameTooltip:Hide()
    end)
    tile.star = star

    -- «Установить» внизу плитки: прицел по земле для объекта этой плитки.
    -- Объект плитке достаётся в ShowTile: плитки переезжают на другие объекты при прокрутке.
    local install = CreateReticleButton(tile, "Установить", TILE_WIDTH - 12,
        "Прицел по земле: объект встанет в указанное место",
        function()
            SelectEntry(tile.entry)
            Send("catalog", "PrepareNew", tile.entry)
            SetStatus(catalog.status, nil, "Кликните по земле, куда поставить объект. Отмена - Escape.")
        end,
        function()
            AIO.Handle(HANDLER_NAME, "ShowModel", tile.entry)
        end)
    install:SetPoint("BOTTOM", tile, "BOTTOM", 0, 6)
    install:SetFrameLevel(model:GetFrameLevel() + 2)
    tile.install = install

    local function SmallLabel(offset)
        local label = Lib.Widgets.CreateLabel(tile, { text = "" })
        label:SetFontObject("GameFontHighlightSmall")
        label:SetPoint("TOPLEFT", tile, "TOPLEFT", 5, -offset)
        label:SetPoint("TOPRIGHT", tile, "TOPRIGHT", -5, -offset)
        label:SetJustifyH("CENTER")
        label:SetWordWrap(false)
        return label
    end
    tile.name = SmallLabel(MODEL_SIZE + 10)
    tile.stored = SmallLabel(MODEL_SIZE + 26)
    tile.placed = SmallLabel(MODEL_SIZE + 40)
    tile.placed:SetTextColor(0.8, 0.8, 0.8)

    tile:SetScript("OnClick", function(self)
        SelectEntry(self.entry)
    end)
    tile:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine(self.itemName, 1, 0.82, 0, true)
        GameTooltip:Show()
    end)
    tile:SetScript("OnLeave", function()
        GameTooltip:Hide()
    end)
    tile:Hide()
    return tile
end

local function BuildCatalog()
    local Lib = _G.NobleNextLib
    local mini = Lib.Window.CreateMini({
        name = "NNCollectionCatalog",
        title = "Коллекция объектов",
        width = CATALOG_WIDTH,
        height = CATALOG_HEIGHT,
        x = -150,
        closeOnEscape = true,
    })
    local body = mini:GetContent()

    -- Вид «сундука дома»: общий фон и полоса под поиском.
    local background = AddArt(body, "BACKGROUND", "house-chest-container-bg")
    if background then
        background:SetAllPoints(body)
    end
    local header = AddArt(body, "BORDER", "house-chest-header-bg")
    if header then
        header:SetPoint("TOPLEFT", body, "TOPLEFT", 2, -2)
        header:SetPoint("TOPRIGHT", body, "TOPRIGHT", -2, -2)
        header:SetHeight(40)
    end

    local searchLabel = Lib.Widgets.CreateLabel(body, { text = "Поиск" })
    searchLabel:SetPoint("TOPLEFT", body, "TOPLEFT", 12, -15)

    -- clearable: у поля появляется кнопка «x», ею найденное сбрасывается одним нажатием.
    local search = Lib.Widgets.CreateEditBox(body, { width = 240, height = 22, clearable = true })
    search:SetPoint("LEFT", searchLabel, "RIGHT", 8, 0)
    -- Справа оставляем место под кнопку «x», иначе текст уезжает под неё. Старый виджет
    -- NobleNextLib кнопку очистки не рисует: тогда отступ остаётся прежним.
    search:SetTextInsets(6, search.ClearButton and 26 or 6, 0, 0)

    -- Подсказка внутри пустого поля: сам CreateEditBox placeholder не ставит. Это отдельная
    -- надпись, а не текст поля, поэтому поиск по ней не срабатывает.
    local searchHint = search:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    searchHint:SetPoint("LEFT", search, "LEFT", 8, 0)
    searchHint:SetText("Поиск по названию или ID...")
    search:SetScript("OnTextChanged", function(self)
        searchHint:SetShown((self:GetText() or "") == "")
        -- Поле может сообщить об изменении ещё до того, как окно собрано целиком.
        if catalog then
            RefreshCatalog(true)
        end
    end)
    -- Подсказка у поля: она объясняет, что искать можно и по ID.
    if Lib.Widgets.SetTooltip then
        Lib.Widgets.SetTooltip(search, "Поиск по коллекции", "Название объекта или его ID, например 180123.", "ANCHOR_TOP")
    end

    -- Флажок работает вместе с поиском и помнит себя между сеансами: значение лежит в
    -- _G.NobleNextDB (SavedVariables аддона NobleNext). Чужой или старый сохранённый файл без
    -- этого поля считается выключенным флажком.
    local favorites = CreateFrame("CheckButton", nil, body, "UICheckButtonTemplate")
    favorites:SetSize(24, 24)
    favorites:SetPoint("LEFT", search, "RIGHT", 12, 0)
    favorites:SetChecked(_G.NobleNextDB and _G.NobleNextDB.collectionFavoritesOnly == true)
    favorites:SetScript("OnClick", function(self)
        local checked = self:GetChecked() == true
        _G.NobleNextDB = _G.NobleNextDB or {}
        _G.NobleNextDB.collectionFavoritesOnly = checked
        RefreshCatalog(true)
    end)
    local favoritesLabel = Lib.Widgets.CreateLabel(favorites, { text = "Только избранное" })
    favoritesLabel:SetPoint("LEFT", favorites, "RIGHT", 2, 0)

    -- Рамка с прокруткой, в ней список плиток.
    local shell = CreateFrame("Frame", nil, body, "BackdropTemplate")
    shell:SetPoint("TOPLEFT", body, "TOPLEFT", 8, -44)
    shell:SetPoint("BOTTOMRIGHT", body, "BOTTOMRIGHT", -8, 52)
    Lib.Theme.Apply(shell, "input")

    local scroll = Lib.Scroll.CreateFrame(shell)
    scroll:SetPoint("TOPLEFT", shell, "TOPLEFT", 6, -6)
    scroll:SetPoint("BOTTOMRIGHT", shell, "BOTTOMRIGHT", -24, 6)

    local child = CreateFrame("Frame", nil, scroll)
    child:SetSize(GRID_COLUMNS * (TILE_WIDTH + TILE_GAP) - TILE_GAP, 1)
    scroll:SetScrollChild(child)
    scroll:HookScript("OnVerticalScroll", function(self, offset)
        if catalog and math.max(0, math.floor((offset or 0) / ROW_HEIGHT)) ~= catalog.firstRow then
            LayoutTiles()
        end
    end)

    local tiles = {}
    for index = 1, GRID_COLUMNS * GRID_POOL_ROWS do
        tiles[index] = CreateTile(Lib, child)
    end

    local empty = Lib.Widgets.CreateLabel(body, { text = "" })
    empty:SetPoint("CENTER", shell, "CENTER", 0, 0)

    -- Ответ сервера на последнее действие.
    local status = Lib.Widgets.CreateLabel(body, { text = "" })
    status:SetPoint("BOTTOMLEFT", body, "BOTTOMLEFT", 12, 30)
    status:SetPoint("BOTTOMRIGHT", body, "BOTTOMRIGHT", -12, 30)
    status:SetJustifyH("LEFT")
    status:SetWordWrap(false)

    local footer = Lib.Widgets.CreateLabel(body, { text = "" })
    footer:SetPoint("BOTTOMLEFT", body, "BOTTOMLEFT", 12, 10)
    footer:SetTextColor(0.8, 0.8, 0.8)

    return {
        mini = mini, search = search, favorites = favorites, scroll = scroll, child = child, tiles = tiles, empty = empty,
        status = status, footer = footer,
    }
end

-- ---------------------------------------------------------------- панель правки

-- Спрашивает игрока и отправляет серверу «Убрать в коллекцию». onResult(ok, message) получит
-- ответ сервера. Без onResult ответ покажется в окнах коллекции или в чате.
local function ConfirmPickUp(name, onResult)
    if not StaticPopupDialogs[PICKUP_DIALOG] then
        StaticPopupDialogs[PICKUP_DIALOG] = {
            text = "Убрать «%s» в коллекцию?\n\nТелепорт или записка объекта удалятся. Поворот и размер не сохранятся.",
            button1 = "Убрать",
            button2 = "Отмена",
            OnAccept = function()
                Send("editor", "PickUp")
                pickUpCallback = confirmCallback
                confirmCallback = nil
            end,
            timeout = 0,
            whileDead = true,
            hideOnEscape = true,
            preferredIndex = 3,
        }
    end

    confirmCallback = onResult
    StaticPopup_Show(PICKUP_DIALOG, EscapeBars(tostring(name)))
end

local function ScaleText(scale)
    return string.format("%.2f", tonumber(scale) or 1)
end

-- Отправляет новый размер. Число вне пределов до сервера не доходит: игрок сразу видит, что не так.
local function SendScale(value)
    -- Условие записано через «не (в пределах)», чтобы NaN тоже не прошёл.
    if not (value and value >= SCALE_MIN and value <= SCALE_MAX) then
        -- В режиме единой панели GobMover встроенная панель не собрана: editor == nil.
        SetStatus(editor and editor.status, false, "Размер - число от " .. SCALE_MIN .. " до " .. SCALE_MAX .. ".")
        return
    end
    Send("editor", "Scale", value)
end

-- Меняет текущий размер на долю: 1.1 - на 10% больше, 0.9 - на 10% меньше.
local function ScaleBy(factor)
    local scale = (tonumber(selectedObject and selectedObject.scale) or 1) * factor
    scale = math.floor(scale * 100 + 0.5) / 100
    SendScale(math.min(SCALE_MAX, math.max(SCALE_MIN, scale)))
end

-- Описание объекта для единой панели GobMover: те же действия и те же запросы серверу, что у
-- встроенной панели BuildEditor. Кнопки панели зовут эти обработчики вместо своих.
local function BuildCollectionSpec(selected)
    selected = type(selected) == "table" and selected or {}
    return {
        name = EscapeBars(tostring(selected.name or "")),
        scale = tonumber(selected.scale) or 1,
        yaw = tonumber(selected.yaw) or 0,
        pitch = tonumber(selected.pitch) or 0,
        roll = tonumber(selected.roll) or 0,
        onNudge = function(dir, step) Send("editor", "Nudge", dir, step) end,
        onRotate = function(dYaw, dPitch, dRoll) Send("editor", "Rotate", dYaw, dPitch, dRoll) end,
        onResetRotation = function() Send("editor", "ResetRotation") end,
        onScale = function(value) SendScale(value) end,
        onPickUp = function() ConfirmPickUp(selectedObject and selectedObject.name) end,
        onPrepareMove = function()
            Send("editor", "PrepareMove")
            local bridge = GobMoverBridge()
            if bridge and type(bridge.SetCollectionStatus) == "function" then
                bridge.SetCollectionStatus("Кликните по земле, куда переставить объект. Отмена - Escape.", false)
            end
        end,
        onShowModel = function() AIO.Handle(HANDLER_NAME, "ShowModel") end,
    }
end

-- Ряд кнопок-переключателей с подписью: одна из них нажата. Возвращает функцию, которая отдаёт
-- выбранное значение.
local function CreateChoice(Lib, body, top, caption, values, selected)
    local label = Lib.Widgets.CreateLabel(body, { text = caption })
    label:SetPoint("TOPLEFT", body, "TOPLEFT", 12, top - 5)

    local buttons = {}
    local function Mark()
        for index = 1, #buttons do
            if values[index] == selected then
                buttons[index]:LockHighlight()
            else
                buttons[index]:UnlockHighlight()
            end
        end
    end

    for index = 1, #values do
        local value = values[index]
        buttons[index] = Lib.Widgets.CreateButton(body, {
            text = tostring(value),
            width = 60,
            onClick = function()
                selected = value
                Mark()
            end,
        })
        buttons[index]:SetPoint("TOPLEFT", body, "TOPLEFT", 106 + (index - 1) * 64, top)
    end
    Mark()

    return function()
        return selected
    end
end

-- Кнопки панели стоят в три колонки: 10, 106 и 202 от левого края, каждая шириной 92.
local function AddButton(Lib, body, x, top, width, text, onClick, tooltip)
    local button = Lib.Widgets.CreateButton(body, { text = text, width = width, tooltip = tooltip, onClick = onClick })
    button:SetPoint("TOPLEFT", body, "TOPLEFT", x, top)
    return button
end

local function BuildEditor()
    local Lib = _G.NobleNextLib
    -- Панель не закрывается по Escape: с ней игрок ходит вокруг объекта и отменяет прицел.
    local mini = Lib.Window.CreateMini({
        name = "NNCollectionEditor",
        title = "Правка объекта",
        width = EDITOR_WIDTH,
        height = EDITOR_HEIGHT,
        x = 330,
    })
    local body = mini:GetContent()

    local background = AddArt(body, "BACKGROUND", "housing-basic-container")
    if background then
        background:SetAllPoints(body)
    end

    local name = Lib.Widgets.CreateLabel(body, { text = "", outline = true })
    name:SetPoint("TOPLEFT", body, "TOPLEFT", 12, -10)
    name:SetPoint("TOPRIGHT", body, "TOPRIGHT", -12, -10)
    name:SetJustifyH("LEFT")
    name:SetWordWrap(false)

    -- Текущий поворот в градусах: разворот / наклон / крен.
    local info = Lib.Widgets.CreateLabel(body, { text = "" })
    info:SetPoint("TOPLEFT", name, "BOTTOMLEFT", 0, -6)
    info:SetTextColor(0.8, 0.8, 0.8)

    local step = CreateChoice(Lib, body, -56, "Шаг", MOVE_STEPS, MOVE_STEPS[2])
    local function Nudge(dir)
        return function()
            Send("editor", "Nudge", dir, step())
        end
    end
    AddButton(Lib, body, 10, -84, 92, "Вперёд", Nudge("F"), "От вас, по направлению взгляда")
    AddButton(Lib, body, 106, -84, 92, "Назад", Nudge("B"), "К вам")
    AddButton(Lib, body, 202, -84, 92, "Вверх", Nudge("UP"))
    AddButton(Lib, body, 10, -110, 92, "Влево", Nudge("L"), "Влево от вашего взгляда")
    AddButton(Lib, body, 106, -110, 92, "Вправо", Nudge("R"), "Вправо от вашего взгляда")
    AddButton(Lib, body, 202, -110, 92, "Вниз", Nudge("DOWN"))

    local angle = CreateChoice(Lib, body, -144, "Угол", ROTATE_STEPS, ROTATE_STEPS[2])
    -- axis: 1 - разворот вокруг вертикали, 2 - наклон вперёд и назад, 3 - крен вбок.
    local function Rotate(axis, sign)
        return function()
            local delta = { 0, 0, 0 }
            delta[axis] = sign * angle()
            Send("editor", "Rotate", delta[1], delta[2], delta[3])
        end
    end
    local axisNames = { "Разворот", "Наклон", "Крен" }
    for axis = 1, #axisNames do
        local top = -172 - (axis - 1) * 26
        local label = Lib.Widgets.CreateLabel(body, { text = axisNames[axis] })
        label:SetPoint("TOPLEFT", body, "TOPLEFT", 12, top - 5)
        AddButton(Lib, body, 106, top, 92, "-", Rotate(axis, -1))
        AddButton(Lib, body, 202, top, 92, "+", Rotate(axis, 1))
    end
    AddButton(Lib, body, 10, -250, 284, "Сбросить поворот", function()
        Send("editor", "ResetRotation")
    end)

    local scaleLabel = Lib.Widgets.CreateLabel(body, { text = "Размер" })
    scaleLabel:SetPoint("TOPLEFT", body, "TOPLEFT", 12, -289)

    local scale = Lib.Widgets.CreateEditBox(body, { width = 52, height = 22 })
    scale:SetPoint("TOPLEFT", body, "TOPLEFT", 74, -284)
    scale:SetTextInsets(6, 6, 0, 0)
    local function ApplyScale()
        -- Запятая вместо точки тоже годится.
        local text = (scale:GetText() or ""):gsub(",", ".")
        SendScale(tonumber(text))
        scale:ClearFocus()
    end
    scale:SetScript("OnEnterPressed", ApplyScale)
    AddButton(Lib, body, 130, -284, 60, "Задать", ApplyScale, "От " .. SCALE_MIN .. " до " .. SCALE_MAX)
    AddButton(Lib, body, 194, -284, 48, "-10%", function() ScaleBy(0.9) end)
    AddButton(Lib, body, 246, -284, 48, "+10%", function() ScaleBy(1.1) end)

    local reticle = CreateReticleButton(body, "Переставить", 284,
        "Прицел по земле: объект переедет в указанное место",
        function()
            Send("editor", "PrepareMove")
            SetStatus(editor.status, nil, "Кликните по земле, куда переставить объект. Отмена - Escape.")
        end,
        function()
            AIO.Handle(HANDLER_NAME, "ShowModel")
        end)
    reticle:SetPoint("TOPLEFT", body, "TOPLEFT", 10, -318)

    AddButton(Lib, body, 10, -344, 284, "Убрать в коллекцию", function()
        ConfirmPickUp(selectedObject and selectedObject.name)
    end, "Объект исчезнет из мира и вернётся в ваш сундук")

    -- Ответ сервера на последнее действие.
    local status = Lib.Widgets.CreateLabel(body, { text = "" })
    status:SetPoint("TOPLEFT", body, "TOPLEFT", 12, -374)
    status:SetPoint("TOPRIGHT", body, "TOPRIGHT", -12, -374)
    status:SetJustifyH("LEFT")

    local done = Lib.Widgets.CreateButton(body, {
        text = "Готово",
        width = 100,
        onClick = function()
            SetWindowShown(editor, false)
            -- Режим единой панели мог остаться с прошлого показа: закрытие панели правки его завершает.
            local bridge = GobMoverBridge()
            if BridgeCollectionActive(bridge) and type(bridge.ClearCollectionTarget) == "function" then
                bridge.ClearCollectionTarget()
            end
        end,
    })
    done:SetPoint("BOTTOM", body, "BOTTOM", 0, 10)

    return { mini = mini, name = name, info = info, scale = scale, reticle = reticle, status = status }
end

-- Показывает объект в панели правки и открывает её, если она закрыта.
-- Если GM включён, правку ведёт единая панель GobMover, а встроенная панель - запасной вариант.
local function ShowEditor(selected)
    local bridge = GobMoverBridge()
    if bridge then
        -- false панель возвращает сама, когда открыться нельзя (бой): встроенная панель тут
        -- не запасной вариант, а второй способ с той же защищённой кнопкой, и он тоже недоступен.
        if bridge.OpenForCollection(BuildCollectionSpec(selected)) then
            selectedObject = selected
            -- Встроенную панель мог открыть прошлый режим без GM: она больше не нужна.
            if IsOpen(editor) then
                SetWindowShown(editor, false)
            end
            return
        end
        return
    end

    local problem
    if not editor then
        -- Собирать окно с защищённой кнопкой в бою нельзя.
        if InCombatLockdown() then
            Say("В бою панель правки не открывается. Откройте её после боя.")
            return
        end
        editor, problem = Build(BuildEditor)
    end
    if not editor then
        Say("Панель правки не открылась: " .. problem .. ".")
        return
    end

    selectedObject = selected
    editor.name:SetText(EscapeBars(tostring(selected.name)))
    editor.info:SetText(string.format("Поворот: %.0f / %.0f / %.0f", tonumber(selected.yaw) or 0,
        tonumber(selected.pitch) or 0, tonumber(selected.roll) or 0))
    -- Пока игрок печатает размер, поле не трогаем.
    if not editor.scale:HasFocus() then
        editor.scale:SetText(ScaleText(selected.scale))
    end
    UpdateReticleButton(editor.reticle, true)

    if not editor.mini:IsShown() and SetWindowShown(editor, true) then
        editor.status:SetText("")
    end
end

-- ---------------------------------------------------------------- сообщения сервера

-- token - номер отправки: сервер ждёт его обратно и так узнаёт, что окно дошло до клиента.
function Handlers.Open(player, token, state)
    AIO.Handle(HANDLER_NAME, "Shown", token)

    if type(state) ~= "table" then
        return
    end
    collectionState = state

    local problem
    if not catalog then
        -- Собирать окно с защищённой кнопкой в бою нельзя.
        if InCombatLockdown() then
            Say("В бою окно коллекции не открывается. Откройте его после боя: /collection")
            return
        end
        catalog, problem = Build(BuildCatalog)
    end
    if not catalog then
        Say("В сундуке объектов: " .. #Items() .. ". Окно коллекции не открылось: " .. problem .. ".")
        return
    end

    RefreshCatalog(false)
    if SetWindowShown(catalog, true) then
        catalog.status:SetText("")
    end
end

-- Ответ сервера на действие игрока и на клик прицелом по земле.
--   state    - новое состояние сундука. Не таблица значит, что сундук не менялся.
--   selected - объект, выбранный для правки. Не таблица значит, что править нечего: панель закрывается.
-- После удачного действия панель правки открывается сама: так игрок сразу поправляет то, что поставил.
function Handlers.Result(player, ok, message, state, selected)
    local source = lastSource

    if type(state) == "table" then
        collectionState = state
        if catalog then
            RefreshCatalog(false)
        end
    end

    if type(selected) == "table" then
        -- Панель единого режима уже открыта: обновляем её цель, не открывая заново.
        local bridge = GobMoverBridge()
        local updated = false
        if BridgeCollectionActive(bridge) and type(bridge.UpdateCollectionTarget) == "function" then
            selectedObject = selected
            bridge.UpdateCollectionTarget(BuildCollectionSpec(selected))
            updated = true
        end
        if not updated and (ok or IsOpen(editor)) then
            ShowEditor(selected)
        end
    else
        selectedObject = nil
        if IsOpen(editor) then
            SetWindowShown(editor, false)
        end
        -- Правка из единой панели закончена: её цель и режим убираем.
        local bridge = GobMoverBridge()
        if BridgeCollectionActive(bridge) and type(bridge.ClearCollectionTarget) == "function" then
            bridge.ClearCollectionTarget()
        end
    end

    -- «Убрать в коллекцию» из меню настройки мира: ответ ждёт меню.
    local callback = pickUpCallback
    pickUpCallback = nil
    if callback then
        callback(ok, message)
        return
    end

    -- Ответ показывает окно, из которого ушло действие. Если оно закрыто - другое окно, иначе чат.
    local first, second = catalog, editor
    if source == "editor" then
        first, second = editor, catalog
    end
    if IsOpen(first) then
        SetStatus(first.status, ok, message)
    elseif IsOpen(second) then
        SetStatus(second.status, ok, message)
    elseif BridgeCollectionActive(GobMoverBridge()) then
        -- Встроенных окон нет: ответ показывает строка статуса единой панели.
        BridgeStatus(ok, message)
    else
        Say(message)
    end
end

-- Сервер просит открыть панель правки (кнопка «Переместить» в меню настройки мира).
-- Без selected панель закрывается.
function Handlers.Editor(player, selected)
    if type(selected) == "table" then
        -- Always go through ShowEditor so a closed Пульт маппера (closed via X)
        -- is reliably reopened when the player clicks «Переместить» again.
        ShowEditor(selected)
    else
        if IsOpen(editor) then
            SetWindowShown(editor, false)
        end
        local bridge = GobMoverBridge()
        if BridgeCollectionActive(bridge) and type(bridge.ClearCollectionTarget) == "function" then
            bridge.ClearCollectionTarget()
        end
    end
end

-- Кнопки-прицелы и плитки с ними нельзя трогать в бою, а заклинание может выучиться уже после
-- сборки окна. Поэтому после боя и после смены списка заклинаний плитки раскладываются заново.
local reticleWatcher = CreateFrame("Frame")
reticleWatcher:RegisterEvent("PLAYER_REGEN_ENABLED")
reticleWatcher:RegisterEvent("SPELLS_CHANGED")
reticleWatcher:SetScript("OnEvent", function()
    if catalog and collectionState then
        RefreshCatalog(false)
    end
    if editor then
        UpdateReticleButton(editor.reticle, true)
    end
end)

-- Что этот файл даёт меню настройки мира (NNWorldSettingsClient.lua).
_G.NobleNextCollection = {
    -- Открыть окно коллекции.
    RequestOpen = function() AIO.Handle(HANDLER_NAME, "RequestOpen") end,
    -- Открыть панель правки объекта, выбранного в меню.
    OpenEditor = function() AIO.Handle(HANDLER_NAME, "OpenEditor") end,
    -- Спросить игрока и убрать выбранный объект в коллекцию: ConfirmPickUp(name, onResult).
    ConfirmPickUp = ConfirmPickUp,
}

SLASH_NNCOLLECTION1 = "/collection"
SlashCmdList["NNCOLLECTION"] = function()
    AIO.Handle(HANDLER_NAME, "RequestOpen")
end
