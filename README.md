# NobleNextLua

Серверные Lua-скрипты для Eluna (worldserver). Клиент — `Addons/NobleNext/`.
Полный гайд: [Docs/NOBLENEXT.md](../Docs/NOBLENEXT.md).

## Слои

| Слой | Папка | Назначение |
|------|-------|------------|
| **Core** | `Core/` | DB, Batch, AIO helpers, права через `NobleNext` |
| **GM** | `GM/` | Инструменты GM/DM: Army, Master, GobMover, CustomNPC, POI |
| **Modules** | `Modules/` | AutoMount, камеры, внешность, коллекция и настройка мира |

Система 3d6: WORLD bootstrap
регистрирует AIO и подтверждённую запись, MAP bootstrap передаёт спеллы-кубы через
native очередь GUID. Модуль остаётся неактивным без соответствующих схем и bindings.

Точка входа — только `00_NobleNext.lua`. Init-модули в подпапках не регистрируют события сами.

## C++ vs Lua (2026)

Обучением Housing управляет ядро. Для пропуска обучения задайте
`Housing.TutorialsEnabled = 0` в активном `worldserver.conf` при поставке.
По умолчанию обучение включено. Eluna при входе и перезагрузке не меняет
квесты персонажа. Вызов `SetQuestStatus` не добавляет квест в список
полученных наград, который проверяет `HousingTutorialChainComplete`.

GM-команды чата (`.weather`, `.daytime`, `.gob tele`, `.movego`, `.wp*`, `.pet*`, battle, …) — **C++** `Custom/NobleNext/`. Lua: AIO UI (в т.ч. GobMover move/rotate) и bootstrap.

## POI (важно)

- **Мутации и sync** — C++ `Custom/Poi/` (`.poi*`, `RPC_POI_INFO`).
- **Список** — `.poi list` / `.poilist` (C++).
- При перезагрузке Lua для сотрудников повторно запрашивается `.poi sync`.

## Деплой

```powershell
.\scripts\deploy-noblenext.ps1 -ServerBin "<path-to-bin>"
.reload eluna
.nnstatus
```

SQL: `./docker/apply-noblenext-sql.sh` (см. `RPS.WoWCore/sql/custom/`).

## Структура

```
00_NobleNext.lua           — bootstrap Eluna
NobleNext.lua              — ядро (права, логи, registry)
Core/
  NNCoreInit.lua           — Batch, DB, RequireStaff, SendClient
GM/
  NNGmInit.lua             — bootstrap GM-слоя
  Army/, MasterPanel/, GobMover/, CustomNPC/, GobTele/, Status/, POI/
Modules/
  NNModulesInit.lua
  AutoMount/, Camera/, AurasEmotes/, PermanentAppearance/, WorldSettings/, Collection/
```

## Диагностика

`.nnstatus` — статус модулей и пути к Init-файлам.

## Логи

`NobleNext_audit.log`, `DeletedGobLog.txt` — cwd worldserver.
