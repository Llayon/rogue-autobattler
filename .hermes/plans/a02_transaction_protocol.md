# A0.2 — TRANSACTION PROTOCOL DESIGN (REVISION 1)

**Base SHA:** `319a8b42e4b21b39b326ebeece7a63002c465a27`
**Mode:** READ-ONLY ARCHITECTURE DESIGN. Production-код не изменён, коммитов нет.
**Input:** `.hermes/plans/a0_persistence_audit.md` (аудит A0 Phase 0) + фактический код baseline.
**Revision 1:** пять уточнений владельца — resumable/terminal checkpoint, exactly-once с учётом повторного seed, запрет перезаписи pending, проведение pending через wire-контракт, отдельный компонент recovery. Все пять пересмотрены на основании **фактического** кода baseline; несколько ранних выводов ревизии уточнены.

> **Замечание к предыдущей редакции:** в ревизии 0 `run_id` считался кандидатом на «уникальный run instance ID». Фактический код показывает `run_id = "run_<seed>"` — это **не** уникальный идентификатор рана (см. §7.2). Ревизия 1 исправляет это.

---

## 1. ТЕКУЩИЕ ГАРАНТИИ A0.1 (что уже обеспечено и не переделывается)

| Гарантия | Где реализована | Статус |
|---|---|---|
| Атомарность **одного** файла `meta.tres` | `core/save/meta_store.gd` (temp → verify → commit-old → swap → verify → cleanup) | доказано 88 assertions |
| Идемпотентный recovery `meta.tres` | `MetaStore._recover()` перед каждым чтением и записью | доказано |
| Повреждённый профиль **не** заменяется пустым | `SaveService.load_meta_result()` + guard в `RunController._ready()` и `MainMenu._load_meta()` | доказано 9 assertions |
| Запись поверх полностью повреждённого слота **отклоняется** | `MetaStore.save_meta()` → `_recover()` → `return false` | доказано |
| Атомарность **одного** файла checkpoint v5 | `core/save/run_save_repository.gd` (тот же протокол) | доказано 54 теста + fault-injection |
| Exactly-once исхода боя (в процессе) | латч `_battle_outcome_applied`, привязан к **коммиту** checkpoint'а | доказано 31 assertions |
| Partial success различает `complete` / `checkpoint_only` / `failed` | `RunSaveReport` | доказано 40 assertions |
| Retry публикует **только** meta-указатель | `retry_meta_publication()` | доказано |
| Покупка юнита долговечна | `buy_unit()` → `_write_purchase()` | доказано 50 assertions |
| RNG-состояние персистится | `RngServiceScript.snapshot()` в checkpoint, `restore()` при resume | доказано |
| **Phase-gate на загрузке**: не-resumable фаза отвергается | `save_schema_v5.gd:146` — `validate_shape` требует `phase in RESUMABLE_PHASES` | **существует** (см. §4.1) |
| **Строгий wire-контракт**: неизвестные ключи отбрасываются | `run_save_repository.gd:397` — `_normalize_wire_v5` перебирает `TOP_LEVEL_KEYS` | **существует** (см. §4.4) |

**Ключевое наблюдение:** обе сущности уже имеют надёжную атомарность на уровне файла. Проблема A0.2 — не в этом, а в том, что две атомарные записи образуют **одну игровую транзакцию**, а crash-recovery не имеет знаний о такой транзакции.

---

## 2. ДОКАЗАННЫЕ ОСТАТОЧНЫЕ ПРОБЛЕМЫ

### 2.1 D3 — завершение рана

**Фактический код на baseline** (`core/progression/run_controller.gd`):

```
1139 func _end_run(won: bool) -> void:
1140     _set_phase(Phase.GAMEOVER)
1141     profile.total_runs += 1
1142-1149 if won: profile.total_wins += 1; unlock юнита (META_UNLOCKS_PER_WIN)
1150     profile.best_round = maxi(profile.best_round, state.round_index)
1151     UnlockManager.award_souls(profile, state.round_index)
1154     _clear_active_run()      # profile.current_run_seed = 0
1158     _delete_run_file()       # удаляет checkpoint рана
1159     _save_meta(profile)      # ЕДИНСТВЕННАЯ запись MetaProfile
1160     run_ended.emit(won)
```

**Распределение по сущностям:**

| Изменение | Свойство | Куда принадлежит |
|---|---|---|
| `total_runs += 1` | мета-статистика | **MetaProfile** |
| `total_wins += 1` | мета-статистика | **MetaProfile** |
| unlock юнита | мета-прогресс | **MetaProfile** |
| `best_round` | мета-статистика | **MetaProfile** |
| `soul_currency += round` | мета-валюта | **MetaProfile** |
| `current_run_seed = 0` | указатель | **MetaProfile** |
| удаление `run_<seed>.tres` | завершение | **Checkpoint** |

**Точка сбоя:** строки 1158 → 1159 — **одна инструкция** между удалением checkpoint'а и записью MetaProfile.

**Последствия краша в этом окне:**
- checkpoint рана удалён (конец рана — корректно);
- `meta.tres` **не** содержит `total_runs+1`, `total_wins+1`, unlock, `soul_currency`, `best_round`;
- `meta.tres` содержит **старый** `current_run_seed` → указатель на несуществующий файл.

**Восстановление НЕВОЗМОЖНО автоматически:** после краша нет следа, что ран был завершён.

### 2.2 TREASURE

**Фактический код на baseline:**

```
2000 func _apply_treasure_effect() -> void:
2001     var gold_before: int = state.gold
2002     state.gold += BalanceScript.MAP_TREASURE_GOLD
2004     var unlocked: StringName = UnlockManager.grant_random_unit(profile, state.round_index)
2006     var item_id: StringName = _pick_random_item_id()     # ← RNG-розыгрыш
2011     item_granted = _grant_reward_item(item_id)
```

Запись происходит **позже**, в `_apply_service_effect` (строка 1971) — `save_now()` после эффекта и после установки финальной фазы.

**Распределение по сущностям:**

| Изменение | Свойство | Куда принадлежит |
|---|---|---|
| `state.gold += MAP_TREASURE_GOLD` | ресурс рана | **Checkpoint** |
| предмет в `state.items` | инвентарь рана | **Checkpoint** |
| `state.encounter_visited_ids.append(node_id)` | посещение узла | **Checkpoint** |
| unlock юнита (`profile.unlocked_units`) | мета-прогресс | **MetaProfile** |

**Точки сбоя:**

| # | Окно | Последствие |
|---|---|---|
| T1 | после `state.gold +=` (2002), до записи (1971) | золото потеряно; unlock потерян |
| T2 | после unlock (2004), до записи | золото потеряно, **unlock потерян** |
| T3 | после `_pick_random_item_id()` (2006), до записи | RNG-розыгрыш израсходован, предмет потерян |
| T4 | после записи checkpoint'а (1971), до записи MetaProfile | золото и предмет **сохранены**, unlock — либо в MetaProfile, либо потерян |

**Двойное начисление защищено** `state.encounter_visited_ids` (строка 1879) — узел помечается посещённым **в том же checkpoint'е**, что и золото. Если краш случился в T1–T3, узел не помечен на диске → после Continue игрок может зайти в TREASURE снова. Это не двойное начисление (первое не сохранилось), а **потеря**.

**Критично для recovery:** `_pick_random_item_id()` — RNG-розыгрыш. Повторное применение TREASURE при recovery **выдало бы другой предмет**. Recovery обязан использовать состояние, сохранённое в checkpoint'е.

### 2.3 НОВАЯ ПРОБЛЕМА, обнаруженная в ревизии 1: неатомарное удаление слота

**Фактический код** (`core/save/run_save_repository.gd:1197`):

```gdscript
func delete_run(seed_value: int) -> bool:
    ...
    var removed: bool = true
    for candidate in [path, path + COMMIT_OLD_SUFFIX,
                      path + TEMP_SUFFIX, path + BACKUP_SUFFIX]:
        if not _ops.exists(candidate):
            continue
        if not _ops.remove(candidate):
            removed = false
    return removed
```

Слот рана состоит из **четырёх** файлов. Удаление — **неатомарная последовательность из четырёх `remove()`**. Если сбой после первого `remove()`:

| Состояние после частичного удаления | Последствие |
|---|---|
| `run_X.tres` удалён, `run_X.tres.commit-old` остался | **`_recover_startup_state` (строка 856) ВОСКРЕСИТ слот**: «target missing + valid commit-old → restore» → удалённый ран снова становится resumable |
| `run_X.tres` удалён, `.tmp` остался | безвредно (temp не авторитетен) |
| `run_X.tres` удалён, `.backup` остался | зависит от роли `.backup` в recovery |

**Это отдельный crash window (см. §6, окно W4) и он НЕ решается перестановкой `_save_meta()` и `_delete_run_file()`.** Требуется защита от воскрешения: удаление должно либо быть **помечено как намерение** (запись tombstone'а до удаления), либо проверка «ран завершён» должна опираться на признак, который **не** исчезает при удалении файлов.

---

## 3. СРАВНЕНИЕ ТРЁХ АРХИТЕКТУР

### Вариант A — минимальный WAL (durable transaction intent)

Отдельный файл `run_<seed>.txn`, в который **до** изменения состояния пишется запись `{txn_id, kind, payload}`.

| Критерий | Оценка |
|---|---|
| Объём изменений | средний: +1 файл, +1 слой в `RunController`, ~250–350 строк |
| Надёжность | высокая: intent на диске переживает краш |
| Сложность recovery | средняя |
| Воздействие на существующие сохранения | среднее |
| **Критический недостаток** | WAL должен хранить **результат** RNG-розыгрышей, иначе recovery выдаст другой предмет. Для TREASURE это значит, что WAL пишет `item_id` ДО его выбора → либо WAL расширяется на «вычисленные» транзакции, либо вводится второй формат файла, который сам по себе требует атомарности |
| **Новая оценка (ревизия 1)** | WAL решает и §2.3 (tombstone — естественный «журнал намерений»), но ценой второго формата файла |
| Оценка | **избыточен** |

### Вариант B — идемпотентный commit с recovery

Каждая транзакция имеет стабильный `txn_id`; в MetaProfile — маркер применённой мета-части; перед применением проверяется совпадение.

| Критерий | Оценка |
|---|---|
| Объём изменений | **малый**: 4 поля в checkpoint v5, 1 поле в MetaProfile, ~250–350 строк, 1 новый компонент |
| Надёжность | **высокая** для exactly-once; **средняя** для crash-consistency (две записи) |
| Сложность recovery | **низкая**: recovery = «прочитать pending из checkpoint'а → сравнить с маркером → применить или откатить» |
| Воздействие на существующие сохранения | **минимальное**: поля с default; старые v5 грузятся как есть |
| **Ключевая сила** | `txn_id` в checkpoint'е = **доказуемый** факт «операция применена и записана» |
| **Ключевое ограничение** | Две записи остаются двумя записями; согласованность — через `txn_id` + абсолютные величины |
| **Ограничение (§2.3)** | Сам по себе B **не** закрывает неатомарное удаление слота — нужен явный tombstone-признак |

### Вариант C — единое транзакционное состояние

| Критерий | Оценка |
|---|---|
| Объём изменений | **большой**: переработка схемы, миграция v4/v5 |
| Надёжность | высокая |
| Воздействие на существующие сохранения | **ломающее**: v4/v5 раны перестают грузиться |
| Риск для игры | **высокий**: конфликт двух жизненных циклов (meta каждый раунд, checkpoint по событиям) |
| Оценка | **отклонён** |

### Вывод

**Рекомендую вариант B**, усиленный двумя элементами, которые превращают его из «почти транзакции» в настоящую:

> **(1) Журналом намерений служит сам checkpoint v5.** Он уже содержит RNG-состояние, золото, предмет, посещённые узлы. Недостающие факты добавляются аддитивными полями.

> **(2) Начисление — абсолютными величинами, а не дельтами.** `total_runs = target`, не `+= 1`. Тогда повторное применение безвредно структурно, и exactly-once перестаёт зависеть от дисциплины recovery.

---

## 4. РЕКОМЕНДУЕМЫЙ ПРОТОКОЛ

### 4.1 Уточнение 1 (ревизия 2): терминальный checkpoint — полный write/read/recovery contract

**Требование владельца:** доказать полный write/read/recovery contract для терминального checkpoint; сравнить отдельный терминальный слот с хранением терминального состояния в основном слоте.

#### 4.1.1 Проблема, обнаруженная в ревизии 2

Ревизия 1 предложила терминальный слот `run_<seed>.finished.tres` с фазой `"finished"`. **Проверка кода показала, что этот вариант не реализуем без расширения hardened-репозитория:**

```gdscript
# core/save/run_save_repository.gd:148
func save_run_v5(seed_value: int, v5_data: Dictionary) -> RefCounted:
    return _save_canonical(seed_value, v5_data, "v5")

# core/save/run_save_repository.gd:154
var target: String = _run_path(seed_value)      # ← путь ЖЁСТКО привязан к seed

# core/save/run_save_repository.gd:162
var shape_v5: Dictionary = SaveSchemaV5Script.validate_shape(data)
if not bool(shape_v5.get("success", false)):
    return _error(...)                          # ← ОТКАЗ ДО ЗАПИСИ
```

Два барьера:

| Барьер | Следствие |
|---|---|
| `save_run_v5` пишет **только** в `_run_path(seed)` | чтобы писать в `.finished.tres`, нужен новый публичный метод репозитория (`save_terminal_run_v5`) — это расширение hardened-пути записи |
| `validate_shape` отвергает `phase="finished"` (строка 146: `phase in RESUMABLE_PHASES`) | терминальный DTO **нельзя** записать через существующий путь |

**Вывод ревизии 2:** предложение ревизии 1 «терминальный слот + фаза finished» **требует 4–5 новых точек в hardened-коде** — это ровно то, чего избегает вариант B («не ломать существующий hardened `RunSaveRepository`»).

#### 4.1.2 Сравнение двух вариантов хранения

##### Вариант T-1 — отдельный терминальный слот (`run_<seed>.finished.tres`)

| Аспект | Оценка |
|---|---|
| Запись | требует **нового** метода `save_terminal_run_v5(path, dto)` в `RunSaveRepository` — дублирование commit-протокола или его параметризация |
| Валидация | требует **нового** пути: `validate_shape` отвергает `phase="finished"` → нужен `validate_terminal_shape` (новый гейт) |
| Чтение | требует **нового** пути: `load_run_v5` проверяет `run_id == "run_<seed>"` и shape → терминальный файл требует отдельного парсера |
| Recovery | отдельный путь: `_recover_startup_state` завязан на `_run_path(seed)` → нужна своя recovery-логика для `.finished.tres` |
| Обнаружение | `list_saved_seeds_in` (строка 1172) парсит `run_<seed>.tres` → `run_123.finished.tres` **не** распарсится (не int) → слот не виден → нужен отдельный сканер |
| **Новых точек в hardened-коде** | **4–5** (запись, валидация, чтение, recovery, обнаружение) |
| Риск | каждая новая точка — новая непротестированная ветка в критичном пути |

##### Вариант T-2 — терминальное состояние **в основном слоте**

| Аспект | Оценка |
|---|---|
| Запись | **существующий** `save_run_v5` — путь не меняется. Требуется лишь, чтобы DTO прошёл shape-гейт |
| Валидация | **расширение** shape-гейта (defaults новых ключей) — без новой ветки |
| Чтение | существующий `load_run_v5` — файл читается, `run_id` совпадает |
| Recovery | существующий `_recover_startup_state` — работает как есть |
| Обнаружение | существующий `list_saved_seeds_in` — слот виден; **требуется** исключение терминального слота из Continue |
| **Новых точек в hardened-коде** | **2** (запрет в `resume_run` + фильтр в `recoverable_checkpoints`) |
| Риск | терминальный слот **виден** как resumable → нужен явный фильтр |

#### 4.1.3 Решение: вариант T-2, но терминальность выражается **полем**, а не фазой

**Ключевой вопрос:** как записать DTO с признаком «терминальный», если `validate_shape` требует `phase ∈ RESUMABLE_PHASES`?

**Ответ: терминальность выражается НЕ фазой, а отдельным полем.**

```gdscript
# core/save/save_schema_v5.gd — НОВОЕ ПОЛЕ
const RUN_STATUS_ACTIVE: String = "active"
const RUN_STATUS_FINISHED: String = "finished"

## A0.2: the run's lifecycle state.
##   "active"   -- the run is in progress; the checkpoint is resumable
##   "finished" -- the run ended; the checkpoint is RECOVERY-ONLY and
##                 must never be resumed
@export var run_status: String = RUN_STATUS_ACTIVE
```

**`phase` остаётся валидной resumable-фазой.** Терминальный checkpoint — это **обычный v5 DTO** с:
- `phase` ∈ `RESUMABLE_PHASES` (например `"prep"`) → **проходит** shape-гейт;
- `run_status = "finished"` → **новое** поле, выражающее терминальность;
- `pending_txn` = `{txn_id, kind, target, ...}` → мета-часть, ожидающая начисления.

**Почему `phase` не меняется:** в момент завершения рана фаза — `GAMEOVER`, которая **не** в `RESUMABLE_PHASES`. Если записать `phase="gameover"`, shape-гейт отвергнет запись. Поэтому терминальный checkpoint пишется с **той последней resumable-фазой**, которая была на диске, а терминальность несёт `run_status`.

**Это даёт полный контракт без новых путей в hardened-репозитории:**

| Операция | Путь | Что происходит |
|---|---|---|
| **WRITE** | существующий `save_run_v5(seed, dto)` | DTO с `run_status="finished"` + `pending_txn` → shape-гейт проходит → semantic-гейт проходит → commit-протокол → **одна** атомарная запись |
| **READ** | существующий `load_run_v5(seed)` | файл читается, `run_id` совпадает, shape-гейт проходит → `run_status` доступен вызывающему |
| **RECOVERY** | существующий `_recover_startup_state` | работает как есть: `.commit-old` → target, повреждение → отказ |
| **DISCOVERY** | существующий `list_saved_seeds_in` | слот виден; **требуется** исключение из `recoverable_checkpoints()` |

#### 4.1.4 Запрет `resume_run` для терминального checkpoint

**Проблема:** при `run_status="finished"` и `phase="prep"` файл **проходит** shape-гейт → `resume_run` его **примет**. Значит нужен явный запрет.

**Запрет в двух слоях:**

**Слой 1 — `resume_run` (после загрузки DTO):**

```gdscript
# run_controller.gd, resume_run(), после получения dto:
if str(dto.get("run_status", "active")) == "finished":
    GameLog.warn("run", "resume_run: the checkpoint is terminal", {"seed": seed_value})
    return false      # runtime не тронут
```

**Слой 2 — семантический гейт:**

Проверка «`run_status == finished` ⟹ `pending_txn` непуст» в `run_domain_semantic_validator.gd`:
- терминальный checkpoint **обязан** нести `pending_txn` (иначе он неотличим от обычного);
- значит «терминальный, но без pending» → **невалиден** → файл отвергается на уровне гейта.

**Доказательство трёх уровней:**

| Уровень | Механизм | Где |
|---|---|---|
| 1. Поле | `run_status == "finished"` маркирует терминальность | `save_schema_v5.gd` (новое поле) |
| 2. Запрет resume | `resume_run` отказывает по `run_status` | `run_controller.gd:resume_run` (новая проверка) |
| 3. Валидность | терминальный **обязан** иметь `pending_txn`; пустой pending при `finished` → semantic-гейт отвергает | `run_domain_semantic_validator.gd` |

**Старые v5:** у них `run_status` отсутствует → default `"active"` → resumable по определению. Завершённых ранов в старом формате на диске не существует (GAMEOVER не пишется в `save_now()`, а `_end_run` удаляет слот).

#### 4.1.5 Исключение терминального слота из Continue

`recoverable_checkpoints()` (строка 1450) возвращает **все** seed'ы из `list_saved_seeds()`. Терминальный слот попадёт туда.

```gdscript
func recoverable_checkpoints() -> Array[int]:
    var theResult: Array[int] = []
    for theSeed in <все seed'ы>:
        var theDto = <прочитать DTO слота>
        if theDto == null:
            theResult.append(theSeed)     # слот нечитаем → обычное поведение
            continue
        if str(theDto.get("run_status", "active")) == "finished":
            continue                      # терминальный → НЕ предлагать
        theResult.append(theSeed)
    return theResult
```

**Цена:** discovery теперь читает каждый слот (раньше — только имена файлов). Слотов **один** (один активный ран), поэтому стоимость — одно чтение файла. Приемлемо.

**Альтернатива (отклонена):** отдельный терминальный файл — 4–5 новых точек в hardened-коде (см. §4.1.2).

#### 4.1.6 Итоговый контракт терминального checkpoint (вариант T-2)

```
ЗАПИСЬ:
  dto.phase       ∈ RESUMABLE_PHASES     (напр. "prep")
  dto.run_status  = "finished"
  dto.pending_txn = {txn_id, kind, target, run_instance_id, txn_seq}
  → save_run_v5(seed, dto)              (существующий путь)
  → shape-гейт: проходит (все ключи, типы)
  → semantic-гейт: проходит (finished ⇒ pending непуст)
  → commit-протокол: temp → verify → commit-old → swap → verify

ЧТЕНИЕ:
  → load_run_v5(seed)                   (существующий путь)
  → DTO.run_status == "finished" → терминальный

RECOVERY:
  → _recover_startup_state              (существующий путь)
  → .commit-old → target при отсутствии target

ЗАПРЕТ RESUME:
  → resume_run: run_status=="finished" → return false
  → recoverable_checkpoints(): терминальные слоты исключены

НАЧИСЛЕНИЕ:
  → recovery находит pending_txn → применяет target → пишет meta с маркером
  → затем очищает слот (по §4.5)
```

**Новые точки в hardened-коде:** **2** (проверка в `resume_run` + фильтр в `recoverable_checkpoints`) + расширение shape-гейта defaults'ами. Против **4–5** у варианта T-1.


### 4.2 Уточнение 2: exactly-once — run instance ID, transaction ID, durable target/effects, marker

#### 4.2.1 Проблема повторного использования seed (обнаружена в ревизии 1)

**Факт из кода:**
- `run_id = "run_%d" % seed` (`run_state_v4_mapper.gd:49`, `legacy_save_v1_to_v4_migrator.gd:85`)
- путь слота: `runs_dir + "run_%d.tres" % seed_value` (`run_save_repository.gd:1138`)
- `_run_path` → **один слот на seed**

**Следствие:** если игрок начнёт новый ран с **тем же** seed, он **перезапишет** слот предыдущего рана. Тогда:
- `run_id` совпадает у двух разных ранов;
- `txn_id = "<seed>:<kind>:<counter>"` **тоже** может совпасть;
- маркер в MetaProfile может указывать на id, который «уже применён» — но относится к **другому** рану.

**Это реальная коллизия, а не теоретическая.** Значит `txn_id` **обязан** включать нечто, что различает раны с одинаковым seed.

#### 4.2.2 Решение: instance ID, монотонный и персистентный

Вводится **run instance id** — идентификатор *экземпляра* рана, уникальный в пределах установки:

```
run_instance_id := "<seed>:<instance_seq>"
```
где `instance_seq` — **глобальный монотонный счётчик**, хранящийся в MetaProfile.

**Почему в MetaProfile, а не в checkpoint:**
- MetaProfile — единственная сущность, живущая дольше любого рана;
- счётчик не зависят от seed'а → переиспользование seed'а даёт новый instance id;
- MetaProfile уже пишется атомарно (A0.1) → счётчик не потеряется.

**Требования к счётчику:**
- монотонно возрастает, **никогда** не уменьшается;
- выделяется **до** первой записи транзакции (чтобы id был стабилен);
- при откате транзакции счётчик **не** откатывается (это нормально: «дырка» в нумерации безопасна).

**Следствие для `txn_id`:**

```
txn_id := "<run_instance_id>:<txn_seq>:<kind>"
        := "<seed>:<instance_seq>:<txn_seq>:<kind>"
```

`txn_seq` — счётчик транзакций **внутри рана**, монотонный, хранится в checkpoint'е.

**Пример:** seed=42, первый экземпляр → `42:1`; второй ран с тем же seed → `42:2`. Их `txn_id` никогда не совпадут.

#### 4.2.3 Четыре элемента exactly-once

| Элемент | Где живёт | Назначение | Правило |
|---|---|---|---|
| **run instance ID** | MetaProfile (`run_instance_seq`) + checkpoint (`run_instance_id`) | Различает раны с одинаковым seed | Уникален в пределах установки, монотонен |
| **transaction ID** | checkpoint (`pending_txn.txn_id`) | Различает транзакции | Уникален в пределах экземпляра рана |
| **durable target/effects** | checkpoint (`pending_txn.target`) | Что именно начислить | **Абсолютные** значения |
| **marker** | MetaProfile (`applied_meta_txn_id`) | Что уже начислено | Равен `txn_id` последней применённой мета-части |

**Правило применения (exactly-once):**

```
применить_мета(meta, pending):
    if meta.applied_meta_txn_id == pending.txn_id:
        return ALREADY_APPLIED        # ничего не делать
    применить абсолютные target-величины к meta
    meta.applied_meta_txn_id = pending.txn_id
    записать meta
    return APPLIED
```

**Почему абсолютные значения — обязательны.** Если бы начисление было дельтой (`total_runs += 1`), то гонка «recovery применил, но не успел записать маркер» → повторное применение → `total_runs` **удвоился бы**. С абсолютными величинами (`total_runs = 12`) повторное применение даёт тот же результат.

**Абсолютные target-величины:**

| Величина | Тип начисления | Как получить target |
|---|---|---|
| `total_runs` | абсолютное | `meta.total_runs + 1` (вычислено **до** записи транзакции) |
| `total_wins` | абсолютное | `meta.total_wins + (1 if won else 0)` |
| `best_round` | абсолютное | `max(meta.best_round, round_index)` |
| `soul_currency` | абсолютное | `meta.soul_currency + round_index` |
| `unlocked_units` | **добавление** | список id'ов; повторное добавление того же id безвредно (список уникален) |

**Важно:** target-величины вычисляются **до** записи checkpoint'а, из **текущего** состояния MetaProfile. Мета-профиль — **единственный** источник для них. Если между вычислением target'а и его применением мета изменится (игрок в другом окне?) — в веб-игре это невозможно (один процесс, одна вкладка), а для десктопа — сериализация доступа не гарантируется. **Замечание:** это предел гарантии (§11).

#### 4.2.4 Что даёт durable target для RNG-зависимых величин

`unlocked_units` — **RNG-зависимая** величина (`UnlockManager.grant_random_unit` → `Rng.pick_unique`). Target-величина содержит **уже выбранный** id. Поэтому:

- recovery **не** вызывает RNG (требование владельца соблюдено);
- recovery начислит **тот же** unlock, а не другой;
- «двойное начисление» исключено: список уникален + абсолютное применение.

### 4.3 Уточнение 3: запрет на перезапись pending-транзакции

**Требование владельца:** определить запрет на перезапись pending-транзакции следующими gameplay-командами и сохранениями.

#### 4.3.1 Опасность

Если pending-транзакция (checkpoint с `pending_txn`) может быть **перезаписана** следующим `save_now()`, то:

- `txn_id` теряется → recovery не знает, что начислить;
- `pending_meta_rewards` теряются → мета-награды потеряны безвозвратно;
- marker в MetaProfile может указывать на id, которого на диске уже нет → «начислено, но нечего подтвердить».

#### 4.3.2 Правило (инвариант)

> **INV-PEND-1:** Пока на диске существует незавершённая транзакция (`pending_txn` в checkpoint'е и `meta.applied_meta_txn_id != pending_txn.txn_id`), **ни одна** последующая операция записи не может заменить содержимое `pending_txn` и не может удалить несущий его слот.

#### 4.3.3 Механизм enforcement

Транзакция переводит ран в состояние **«pending»**, и все пути записи проверяют это.

**Точка входа — `save_now_report()`** (строка 1377). Это **единственная** функция, которая пишет checkpoint. Все остальные пути (`_write_purchase` из A0.1, `save_now`, `retry_meta_publication`) идут через неё или через `_save_run_v5`.

**Правило enforcement в `save_now_report()`:**

```
func save_now_report() -> RefCounted:
    if state == null or state.seed == 0:
        return failed(...)
    if есть_незавершённая_транзакция():
        # НЕ перезаписываем: либо повторяем ту же транзакцию,
        # либо отказываем.
        return _retry_pending_transaction()
    ... обычный путь ...
```

**Что значит «есть незавершённая транзакция»:**

| Проверка | Источник |
|---|---|
| checkpoint'а на диске есть `pending_txn` с непустым `txn_id` | `pending_txn` в DTO |
| `meta.applied_meta_txn_id != pending_txn.txn_id` | MetaProfile |

**Два допустимых исхода при попытке записи во время pending:**

| Исход | Когда | Поведение |
|---|---|---|
| **Повтор той же транзакции** | gameplay-состояние не изменилось с момента bootstrap'а | перезаписать checkpoint **той же** транзакцией (id и target — те же) → безопасно |
| **Отказ** | gameplay-состояние изменилось (новая покупка, новый бой) | **не** перезаписывать; вернуть `pending` статус; вызвать retry транзакции |

**Ключевое правило для второго исхода:** если `pending_txn` уже на диске, но игрок успел сделать ещё что-то (например, купить юнита), то **новое** состояние **нельзя** записать поверх pending. Значит: сначала **завершается** pending-транзакция (recovery/retry), и только потом пишется новое состояние.

**Реализация «повтор той же транзакции»:** сохраняются `txn_id` и `target` из `pending_txn`; в checkpoint пишутся **текущие** игровые значения (золото, предметы) **плюс** неизменённые `pending_txn.txn_id` и `pending_txn.target`. Если gameplay изменился — `target` **не** пересчитывается (он уже зафиксирован) → начисление останется корректным.

**Важное следствие:** если `pending_txn` зафиксировал unlock для TREASURE, а игрок потом купил юнита — target всё равно содержит **тот** unlock. Новое золото/предмет просто добавятся в checkpoint. Транзакция остаётся корректной.

#### 4.3.4 Что блокируется

| Операция | Поведение во время pending |
|---|---|
| `save_now()` (обычный) | → повтор pending-транзакции или отказ |
| `buy_unit()` → `_write_purchase()` (A0.1) | → та же проверка; при отказе — pending-persistence (уже реализованный механизм A0.1) |
| `buy_item()` | то же |
| `_on_battle_ended()` → `save_now_report()` | то же |
| `retry_meta_publication()` (A0.1) | **не** трогает checkpoint — работает и во время pending |
| `retry_purchase_persistence()` (A0.1) | **не** трогает checkpoint — работает и во время pending |
| `start_run()` (новый ран) | если pending не разрешён — **отказ** (см. §4.3.5) |
| Удаление слота | запрещено, пока транзакция pending (§4.3.5) |

#### 4.3.5 Новый ран во время pending

Если игрок начинает новый ран, а предыдущий имеет pending-транзакцию:

- **Разные слоты** (`run_<new_seed>.tres`) → файл не конфликтует.
- **Но** `meta.applied_meta_txn_id` — общий → новый ран может начаться, пока старый pending. Это допустимо: pending относится к **старому** слоту и будет разрешён при следующем recovery.
- **Однако:** новый ран вычисляет target-величины из **текущего** MetaProfile, который **не включает** pending-награды старого рана. Когда pending будет применён позже, его абсолютный target **перезапишет** `total_runs` на значение, вычисленное **до** нового рана → потеря нового рана.

**Решение:** перед вычислением target-величин **нового** транзакции — **разрешить** все pending-транзакции (recovery-first). То есть:

> **INV-PEND-2:** Новая транзакция **не может** быть создана, пока существует незавершённая транзакция (в любом слоте).

Это делает правило простым и абсолютным: **в системе одновременно существует не более одной незавершённой транзакции.** Что совпадает с ограничением «один активный ран».

**Проверка «есть ли pending в другом слоте»:** `recoverable_checkpoints()` + `list_saved_seeds()` — нужно прочитать все слоты. Это дешёво (один-два файла).

### 4.4 Уточнение 4: проведение pending через wire-контракт

**Требование владельца:** провести состояние pending через TOP_LEVEL_KEYS, wire normalization, shape/semantic validation, mapper и recovery; показать, как сохраняется загрузка прежних валидных v5.

#### 4.4.1 Пять слоёв wire-контракта и что в них происходит

| Слой | Файл:строка | Что делает с pending |
|---|---|---|
| **1. TOP_LEVEL_KEYS** | `save_schema_v5.gd:28` | перечисляет канонический порядок ключей; **неизвестные ключи отбрасываются** при нормализации |
| **2. Wire normalization** | `run_save_repository.gd:395` | `_normalize_wire_v5` перебирает `TOP_LEVEL_KEYS` и копирует только их → **новый ключ без записи в `TOP_LEVEL_KEYS` будет молча потерян** |
| **3. Shape validation** | `save_schema_v5.gd:121` | `REQUIRED_TYPES` — проверка типа каждого ключа |
| **4. Semantic validation** | `run_domain_semantic_validator.gd:32` | `validate()` — строгая проверка домена |
| **5. Mapper** | `run_checkpoint_v5_mapper.gd:43 / 112` | `to_v5_dto` (запись) / `from_v5_dto` (чтение) |

#### 4.4.2 Точный путь нового поля

**Шаг 1 — `TOP_LEVEL_KEYS`:** добавить ключ в канонический порядок.

```gdscript
const TOP_LEVEL_KEYS: Array = [
    "schema_version",
    "game_build",
    "run_id",
    "run_instance_id",        # ← НОВЫЙ
    "seed",
    ...
    "just_visited_merchant",
    "pending_txn",            # ← НОВЫЙ
]
```

**Критично:** если ключ **не** добавлен в `TOP_LEVEL_KEYS`, `_normalize_wire_v5` его **отбросит** → pending потеряется при чтении → транзакция станет невосстановимой. Это **главная ловушка** провода.

**Шаг 2 — `REQUIRED_TYPES`:** типы.

```gdscript
const REQUIRED_TYPES: Dictionary = {
    ...
    "run_instance_id": TYPE_STRING,
    "pending_txn": TYPE_DICTIONARY,
}
```

**Проблема:** `validate_shape` требует наличия **всех** ключей из `REQUIRED_TYPES` (строка 131: `if not data.has(key)` → ошибка). Значит **старые** v5-файлы (без `pending_txn`) **провалят** shape-гейт → **сломается загрузка прежних валидных v5**.

**Решение:** `pending_txn` **не** включать в `REQUIRED_TYPES` — сделать его **опциональным** с проверкой типа, **если присутствует**. Для этого требуется **изменение формы** `validate_shape`: разделить обязательные и опциональные ключи.

```gdscript
const REQUIRED_TYPES: Dictionary = { ... }        # без pending_txn
const OPTIONAL_TYPES: Dictionary = {
    "run_instance_id": TYPE_STRING,
    "pending_txn": TYPE_DICTIONARY,
}
```
и в `validate_shape` после цикла по `REQUIRED_TYPES`:
```gdscript
for key in OPTIONAL_TYPES:
    if not data.has(key):
        continue
    if typeof(data[key]) != OPTIONAL_TYPES[key]:
        ... ошибка ...
```

**Альтернатива:** заполнять отсутствующие опциональные ключа **до** shape-валидации — в `_normalize_wire_v5`:

```gdscript
# The optional keys have documented defaults: an old v5 file has no
# transaction, and a missing key means "no pending transaction".
if not out.has("pending_txn"):
    out["pending_txn"] = {}
if not out.has("run_instance_id"):
    out["run_instance_id"] = ""
```
Тогда `REQUIRED_TYPES` может содержать их, и старые файлы пройдут гейт **после** нормализации.

**Рекомендую второй вариант (defaults в нормализаторе):** он сохраняет инвариант «`REQUIRED_TYPES` = полный набор ключей канонического DTO» и не требует изменения семантики shape-гейта. **Но** тогда `to_v5_dto` (запись) **обязан** всегда писать оба ключа — иначе канонический DTO будет неполным.

**Шаг 3 — Wire normalization:** `_normalize_wire_v5` уже перебирает `TOP_LEVEL_KEYS` → новые ключи пройдут автоматически. **Но** `pending_txn` — `Dictionary`; JSON-парсер вернёт вложенные числа как `float`. Значит нужна **рекурсивная нормализация** чисел внутри `pending_txn`, как это уже сделано для `units` (строка 425) и `encounter_visited_ids` (строка 442).

**Шаг 4 — Semantic validation:** `run_domain_semantic_validator.gd` проверяет домен. Нужно добавить проверку pending:
- `pending_txn.txn_id` — непустая строка **или** пустой словарь;
- `pending_txn.target` — словарь с известными ключами и целочисленными значениями;
- `pending_txn.kind` ∈ {"treasure", "end_run"}.
- `run_instance_id` — соответствует `run_id` текущего слота (иначе — чужой транзакции).

**Шаг 5 — Mapper:**
- `to_v5_dto` (строка 43): пробросить `run_instance_id` и `pending_txn` в DTO;
- `from_v5_dto` (строка 112): прочитать их обратно в декодированный результат;
- `migrate_v4_to_v5` (строка ~136): **v4 не имеет** этих полей → дефолты (`""` и `{}`).

#### 4.4.3 Как сохраняется загрузка прежних валидных v5 — полный разбор

| Слой | Что происходит со старым v5 | Нужное изменение |
|---|---|---|
| Запись в файл | — | `to_v5_dto` пишет оба новых ключа → новые файлы содержат их |
| Чтение байтов | — | без изменений |
| `_normalize_wire_v5` | перебирает `TOP_LEVEL_KEYS` → новых ключей в старом файле нет → **не копируются** | добавить **defaults** после цикла: `out["pending_txn"] = {}`, `out["run_instance_id"] = ""` |
| `validate_shape` | требует все ключи `REQUIRED_TYPES` | новые ключи **должны** быть в `REQUIRED_TYPES` → но тогда нужны defaults из нормализатора (см. выше) |
| `validate_shape` (фаза) | `phase` старого v5 ∈ `RESUMABLE_PHASES` → проходит | без изменений |
| semantic validator | старый v5 не имеет pending → валиден | добавить проверки, **пропускающие** пустой pending |
| `from_v5_dto` | читает ключи → отсутствуют → дефолты | добавить `.get(...)` с дефолтами |
| Итог | **старый v5 грузится и работает как раньше** | 5 точечных изменений, все аддитивные |

**Обязательный регресс-тест:** старый v5-файл (зафиксированный фикстурой) загружается **после** расширения схемы и даёт `pending_txn == {}`, `run_instance_id == ""`. Такой тест уже существует в `v4_migration_test.gd` / `save_schema_v4_test.gd` — их нужно не сломать.

**Важное следствие:** `run_instance_id` для старого файла пуст → значит **неизвестно**, к какому экземпляру рана он относится. Это не мешает: старые файлы по определению не имеют pending-транзакций.

#### 4.4.4 Структура `pending_txn`

```gdscript
## A0.2: the transaction that is NOT yet applied to the MetaProfile.
##
## The checkpoint holds the transaction's identity and the ABSOLUTE
## target values of the meta rewards, so the recovery can grant them
## without replaying the gameplay and without drawing from the RNG.
##
## An empty dictionary = no pending transaction.
"pending_txn": {
    "txn_id": "42:1:3:treasure",     # unique, stable
    "run_instance_id": "42:1",          # the run instance
    "kind": "treasure",                 # "treasure" | "end_run"
    "txn_seq": 3,                       # monotonic inside the run
    "target": {                         # ABSOLUTE values
        "total_runs": 7,
        "total_wins": 3,
        "best_round": 11,
        "soul_currency": 34,
        "unlocked_units": ["mage"],      # already chosen, no RNG needed
    },
}
```

### 4.5 Уточнение 5 (ревизия 2): компонент recovery, очистка поколений, единый путь удаления

#### 4.5.0 Расхождение production/test удаления (пункт 3 владельца) — новый дефект D4

**Проверено в коде — расхождение подтверждено:**

```gdscript
# core/save/save_service.gd:230
static func delete_run(seed_value: int) -> bool:
    ...
    if not FileAccess.file_exists(path):
        return false
    var dir: DirAccess = DirAccess.open(SaveSvc.RUNS_DIR)
    ...
    var err: int = dir.remove(path.get_file())     # ← ОДИН файл
    ...
    return true

# core/save/run_save_repository.gd:1197
func delete_run(seed_value: int) -> bool:
    var path: String = _run_path(seed_value)
    var removed: bool = true
    for candidate in [path, path + COMMIT_OLD_SUFFIX,
                      path + TEMP_SUFFIX, path + BACKUP_SUFFIX]:
        if not _ops.exists(candidate):
            continue
        if not _ops.remove(candidate):
            removed = false                               # ← ЧЕТЫРЕ поколения
    return removed
```

**Разница не косметическая:**

| Аспект | `SaveService.delete_run` | `RunSaveRepository.delete_run` |
|---|---|---|
| Удаляет `.commit-old` | **нет** | да |
| Удаляет `.tmp` | **нет** | да |
| Удаляет `.backup` | **нет** | да |
| Результат | остатки слота → **слот воскресает** при следующем `load_run` | слот удалён полностью |
| Используется | `run_controller._delete_run_file()` (строка 1486) — **production-путь**, когда `save_repository == null` | `run_controller._delete_run_file()` (строка 1483) — когда репозиторий внедрён (тесты) |

**Следствие:** **тесты проверяют не тот путь, что работает в production.** Тест с внедрённым репозиторием удаляет 4 поколения; production-путь удаляет 1 → production оставляет `.commit-old` → `_recover_startup_state` его восстанавливает → **удалённый ран воскресает**.

**Это отдельный, не закрытый дефект** (не D3, не TREASURE): он существует на baseline `319a8b4` независимо от A0.2. Фиксирую как **D4** и включаю в A0.2 (A0.2.2).

#### 4.5.1 Единый минимальный путь удаления

**Предложение:** `SaveService.delete_run()` **делегирует** репозиторию, как уже делают остальные операции.

```gdscript
# core/save/save_service.gd
static func delete_run(seed_value: int) -> bool:
    if seed_value == 0:
        return false
    return _run_repository().delete_run(seed_value)      # ← ЕДИНЫЙ путь
```

**Обоснование:**
- `SaveService` **уже** делегирует репозиторию во всех операциях: `save_run_v5` → `_save_run_v5_with_repository` (строка 183), `load_run` → репозиторий, `list_runs` → репозиторий.
- `_run_repository()` возвращает репозиторий с production-путями (`user://saves/runs/`) и с file-ops seam.
- Удаление — **единственная** операция, которая обходит репозиторий; это и есть источник расхождения.

**Побочный эффект:** после делегирования `SaveService.delete_run` удалит **все четыре** поколения (production-путь станет равен тестовому). Удаление останется **неатомарным по файлам** → §4.5.3.

**Одна операция удаления — одно место.** Тестовый путь и production-путь станут **одним и тем же** кодом.

**Критерий приёмки:** тест, удаляющий слот через `SaveService.delete_run` (без внедрённого репозитория), обязан показать, что **все четыре** поколения удалены.

#### 4.5.2 Финализация: только после полной очистки активного слота (пункт 2 владельца)

**Требование:** финализация разрешена только после полной очистки всех поколений активного слота; при неудачной очистке терминальная транзакция должна остаться recoverable.

**Правильный порядок (ревизия 2):**

```
_bootstrap_txn("end_run")          # вычислить target, txn_id, instance_id
  ↓
ШАГ 1: записать ТЕРМИНАЛЬНЫЙ checkpoint в ТОТ ЖЕ слот
        (run_status="finished", pending_txn={txn_id, kind, target})
        → save_run_v5(seed, dto) — существующий атомарный путь
        → commit-протокол сохраняет ПРЕДЫДУЩУЮ генерацию в .commit-old
  ↓
ШАГ 2: записать MetaProfile (награды + маркер = txn_id + last_run_instance_id)
        → если провалилась: НЕ удалять слот, НЕ продолжать
        → терминальная транзакция остаётся recoverable
  ↓
ШАГ 3: удалить ВСЕ поколения активного слота
        → repository.delete_run(seed) — единый путь (§4.5.1)
        → если провалилось: слот остаётся, но это БЕЗОПАСНО:
          терминальный checkpoint на месте, маркер == txn_id
          → recovery увидит совпадение маркеров → НЕ начислит повторно
          → recovery повторит уборку
```

**Ключевой инвариант порядка:** **MetaProfile фиксируется ДО удаления слота.** Если поменять местами — возникнет исходное окно D3 (слот удалён, мета не записана → наград нет нигде).

**Почему «финализация разрешена только после полной очистки»:** если удаление не удалось, слот (терминальный или фантомный) **остаётся на диске**. Он:
- не должен быть предложен как Continue (§4.1.5);
- не должен быть перезаписан новым раном с тем же seed (INV-PEND-2 + защита занятого seed, §4.6);
- не должен привести к повторному начислению (маркер).

**Почему терминальный checkpoint — в том же слоте (а не в отдельном):** при ШАГЕ 1 commit-протокол **сам** сохраняет предыдущую (resumable) генерацию в `.commit-old`. Это даёт «двойную страховку»: если терминальный target окажется повреждён, `.commit-old` даёт предыдущее состояние — не идеально, но слот не «исчезает» молча.

#### 4.5.3 Неатомарность удаления (четыре `remove()`)

`repository.delete_run` удаляет четыре файла последовательно. Между удалениями сбой оставляет остатки.

**Оценка:** это **не** приводит к потере наград (начисление уже в MetaProfile до ШАГА 3) и **не** приводит к повторному начислению (маркер). Единственный риск — «фантомный» слот, который recovery обязан убрать.

**Предложение (минимальное):** порядок удаления в `delete_run` изменить так, чтобы **целевой файл удалялся последним**:

```
порядок: .backup → .tmp → .commit-old → path (target)
```

**Обоснование:** пока `path` (target) существует, `_recover_startup_state` **не** восстановит `.commit-old` (восстановление срабатывает только при **отсутствии** target — строка 856). Значит промежуточное состояние (target есть, `.commit-old` нет) → recovery ничего не восстанавливает. Удаление target последним **сужает** окно воскрешения до сбоя именно на последнем `remove()`.

**Это изменение — перестановка элементов списка в `delete_run`** (3 строки). Протокол записи/восстановления не меняется.

**Критерий приёмки:** fault-injection тест, прерывающий удаление после каждого `remove()` → после recovery на диске **нет** ни одного файла слота.

#### 4.5.4 Компонент recovery

**Новый файл:** `core/save/run_transaction_recovery.gd`

**Обязанности (ровно четыре):**
1. Найти незавершённую транзакцию (скан слотов).
2. Применить её мета-часть (абсолютно) и записать MetaProfile с маркером.
3. Очистить `pending_txn` в checkpoint'е.
4. Убрать слоты: терминальные с завершённой транзакцией и «фантомные» resumable-слоты.

**Компонент НЕ делает:** не трогает gameplay, не вызывает RNG, не создаёт транзакции, не пишет новый checkpoint (кроме очистки `pending_txn`).

**Точка вызова:** `MainMenu._ready()` **до** `_load_meta()` — иначе Continue покажет ран с pending.

**Идемпотентность:** компонент безопасен при многократном вызове (меню → контроллер → повторный запуск).

#### 4.5.5 Ошибки записи MetaProfile (пункт 4 владельца)

**Сценарий:** recovery вычислил target, применил к профилю, но запись MetaProfile провалилась.

| Правило | Обоснование |
|---|---|
| **Не считать транзакцию применённой** | маркер не записан → следующий recovery попробует снова |
| **Не удалять слот** | слот — единственный носитель target'а; удалив его, начисление потеряно навсегда |
| **Не изменять профиль в памяти** | применение — **чистая функция**; при ошибке записи изменения не применяются (иначе повторное применение в том же процессе даст двойное начисление в памяти) |
| **Не откатывать RNG** | RNG не трогается вовсе |

**Реализация:**

```gdscript
var theNewProfile = theApplyTarget(theProfile, thePending.target)   # чистая функция
if not MetaStore.save_meta(theNewProfile):
    # отказ: theProfile НЕ тронут, слот НЕ тронут
    return { "ok": false, "error": "the meta write failed" }
# успех: подменяем профиль
```

**Возврат статута:** `{ "ok": bool, "recovered": int, "failed": int, "errors": Array }`.

**Поведение при ошибке:** игра **не** создаёт новый профиль (guard A0.1), логирует ошибку, и **новый ран блокируется** (INV-PEND-2, §4.3.5) — иначе target нового рана был бы вычислен без pending-наград.

#### 4.5.6 Ошибка удаления слота (пункт 4 владельца)

**Сценарий:** начисление состоялось (маркер == `txn_id`), но удаление слота провалилось.

| Правило | Обоснование |
|---|---|
| **Не начислять повторно** | маркер совпадает → exactly-once обеспечен |
| **Не считать recovery проваленным** | начисление состоялось; осталась только уборка |
| **Уборка повторяема** | следующий recovery увидит «маркер совпадает» → повторит только удаление |
| **Не уничтожать последнюю исправную версию** | удаление следует протоколу `delete_run`; при частичном сбое остатки **не** восстанавливаются (порядок §4.5.3) |

**Обнаружение «фантомного» слота (после частичного удаления):**

Сценарий: ШАГ 3 удалил `path`, но не успел удалить `.commit-old` → при следующей загрузке `_recover_startup_state` **восстановит** `.commit-old` в `path` → в слоте окажется **resumable** checkpoint (старая генерация, `run_status="active"`, `pending_txn` пуст).

**Проблема:** фантомный слот **неотличим** от живого активного рана по полям самого checkpoint'а.

**Решение:** `MetaProfile` хранит **и** `applied_meta_txn_id`, **и** `last_run_instance_id` (последний завершённый экземпляр рана). Тогда фантомный слот определяется точно:

```
if dto.run_instance_id == meta.last_run_instance_id
   and dto.pending_txn is empty
   and dto.run_status == "active":
       → ФАНТОМНЫЙ слот → удалить
```

**Новое поле MetaProfile:** `last_run_instance_id: String = ""` — заполняется при завершении рана (ШАГ 2).

**Обоснованность (не «ради удобства»):** без этого поля фантомный слот **неотличим** от живого активного рана → он может быть предложен как Continue завершённого рана (нарушение RI-08/H-12) и не будет удалён. Поле делает различение **однозначным**.

#### 4.5.7 Ошибка записи MetaProfile при завершении рана (в игре, не в recovery)

**Сценарий:** в `_end_run` ШАГ 2 (запись meta) провалился.

| Аспект | Поведение |
|---|---|
| Слот | **остаётся** (терминальный checkpoint на месте) |
| Награды | **не** начислены (meta не записана) |
| Восстановление | следующий recovery найдёт `pending_txn` → начислит target → запишет meta с маркером → уберёт слот |
| Повторное начисление | исключено (маркер + абсолютные величины) |
| Continue | терминальный слот **исключён** (§4.1.5) → не предлагается |
| Новый ран | **заблокирован** (INV-PEND-2) — pending не разрешён |

**Это ровно требуемое поведение:** «не терять мета-награды при успешной записи checkpoint и неудачной записи MetaProfile».

**UX:** `_end_run` эмитит `run_ended(won)` — «ран завершён» остаётся правдой; начисление отложено до recovery. **Требует UX-решения** (Q-5 в §11.2): показывать ли «награды будут применены при следующем запуске».

#### 4.5.8 Резервирование `run_instance_seq` и защита занятого seed (пункт 4 владельца)

**Факт из кода:** `start_run` (строка 137) **не проверяет** занятость seed'а:

```gdscript
func start_run(seed_value: int = 0) -> void:
    if seed_value == 0:
        seed_value = Rng.randi_range(1, 999999)
    ...
    save_now()      # ← перезапишет слот run_<seed>.tres, если он существует
```

Значит новый ран с seed'ом существующего слота **перезапишет** его — а вместе с ним и **pending-транзакцию** (INV-PEND-1 была бы нарушена).

##### 4.5.8.1 Атомарное резервирование `run_instance_seq`

**Проблема:** `run_instance_seq` живёт в MetaProfile. Чтобы «зарезервировать» его атомарно, нужно **записать MetaProfile** — то есть **дисковая операция** на старте каждого рана.

**Решение — резервирование через MetaProfile при bootstrap'е первой транзакции, а не при старте рана:**

```
_bootstrap_txn(kind):
    if state.run_instance_id == "":          # ещё не зарезервирован
        profile.run_instance_seq += 1         # в памяти
        state.run_instance_id = "<seed>:<profile.run_instance_seq>"
        # MetaProfile будет записан вместе с транзакцией (ШАГ meta)
```

**Почему этого достаточно:**
- `run_instance_id` попадает в **checkpoint** (первая запись транзакции) → на диске.
- MetaProfile с увеличенным `run_instance_seq` записывается в **том же** цикле (шаг «запись meta»).
- **Окно:** между bootstrap'ом (в памяти) и записью meta — если краш, `run_instance_seq` на диске не увеличился → следующий bootstrap получит **тот же** `instance_seq`.

**Почему это безопасно:** если краш произошёл **до** записи checkpoint'а, то **никакой** транзакции не было (target'а на диске нет) → повторное использование `instance_seq` безопасно. Если краш произошёл **после** записи checkpoint'а — `run_instance_id` уже на диске → `state.run_instance_id != ""` при resume → **не** резервируется заново.

**Вывод:** атомарное резервирование **не требует** отдельной записи MetaProfile — оно достигается тем, что `run_instance_id` и `run_instance_seq` коммитятся **вместе** (checkpoint + meta в одном цикле), а незначимое переиспользование после краха до коммита безопасно.

##### 4.5.8.2 Защита от повторного использования занятого seed

**Три уровня защиты:**

| # | Уровень | Механизм | Что блокирует |
|---|---|---|---|
| 1 | **Слот занят** | `start_run` проверяет `list_saved_seeds()` / существование `run_<seed>.tres` | новый ран **не** перезапишет существующий слот |
| 2 | **Pending в слоте** | INV-PEND-2: `start_run` отказывает, пока есть незавершённая транзакция | не потеряется pending-транзакция |
| 3 | **Идентичность экземпляра** | `run_instance_id` в checkpoint'е | даже если слот перезаписан, экземпляры различаются → `txn_id` не совпадут |

**Поведение при попытке занятого seed:**

| Ситуация | Поведение |
|---|---|
| слот существует, **pending** в нём | `start_run` → **отказ** (INV-PEND-2) → сначала recovery |
| слот существует, **active** (живой ран) | `start_run` → **отказ** (уровень 1): слот занят → игрок должен продолжить его или удалить |
| слот существует, **terminal** (завершённый, начисление не завершено) | `start_run` → **отказ** (уровень 2: pending) → сначала recovery |
| слот существует, **terminal + начислено** (остатки после частичного удаления) | `start_run` → **отказ** (уровень 1: слот занят) → recovery уберёт остатки |
| слот свободен | `start_run` → ок |

**Код выбора seed'а:** `start_run(seed_value == 0)` → `Rng.randi_range(1, 999999)`. Добавление проверки занятости + **повторный выбор** свободного seed'а (ограниченное число попыток, затем — отказ с явной ошибкой).

##### 4.5.8.3 Поведение при ошибке сохранения MetaProfile (в игре)

**Сценарий:** в `_end_run` ШАГ 2 (запись meta) провалился — см. §4.5.7. Дополнение про `run_instance_seq`:

| Аспект | Поведение |
|---|---|
| `run_instance_seq` в памяти | увеличен, но **не записан** → на диске старое значение |
| Следствие | следующий bootstrap (другой ран) получит **тот же** `instance_seq` → его `run_instance_id` совпадёт с незавершённым терминальным слотом |
| Опасность | фантомный слот из §4.5.6 и новый ран получат **одинаковый** `run_instance_id` → фантомный слот будет принят за «слот нового рана» при следующем `start_run` → **запись в слот фантомного рана** |
| **Решение** | При ошибке записи meta **не** считать транзакцию завершённой → **не** удалять слот (уже так) → и **не** разрешать новый ран (INV-PEND-2) → после recovery `run_instance_seq` будет записан → коллизии не будет |

**Вывод:** запрет нового рана при pending (§4.3.5) **одновременно** защищает от коллизии `run_instance_seq`. Это ещё одна причина для решения Q-1 = «да».


## 5. STATE MACHINE (ревизия 2)

### 5.1 Единая state machine

```
                    ┌──────────────────────────────────────────┐
                    │  S0: IDLE                                │
                    │  slot: run_<seed>.tres (resumable)        │
                    │  phase ∈ RESUMABLE_PHASES                 │
                    │  run_status = "active"                    │
                    │  pending_txn = {}                         │
                    │  meta.applied_meta_txn_id = "" (или прошлый)│
                    │  meta.last_run_instance_id = "" (или прошлый)│
                    └───────────────────┬──────────────────────┘
                                        │ операция требует транзакции
                                        │ (TREASURE / конец рана)
                                        ▼
                    ┌──────────────────────────────────────────┐
                    │  S1: BOOTSTRAP (в памяти)                 │
                    │  выделены run_instance_id, txn_id,        │
                    │  txn_seq                                  │
                    │  ВЫЧИСЛЕНЫ target-величины               │
                    │  (включая RNG-результат: unlock/item)     │
                    │  НИЧЕГО не на диске                       │
                    └───────────────────┬──────────────────────┘
                                        │ запись
                                        ▼
                    ┌──────────────────────────────────────────┐
                    │  S2: PENDING ON DISK                     │
                    │  slot: run_<seed>.tres                    │
                    │  phase ∈ RESUMABLE_PHASES                 │
                    │  run_status = "active"  (TREASURE)        │
                    │   или "finished" (конец рана)             │
                    │  pending_txn = {txn_id, kind, target,     │
                    │                  run_instance_id, seq}    │
                    │  игровые изменения — В ТОМ ЖЕ файле       │
                    │  meta.applied_meta_txn_id != txn_id       │
                    │  ★ INV-PEND-1: pending не перезаписывается │
                    │    до применения (§4.3)                  │
                    └───────────────────┬──────────────────────┘
                                        │ запись MetaProfile
                                        ▼
                    ┌──────────────────────────────────────────┐
                    │  S3: META APPLIED                        │
                    │  meta.applied_meta_txn_id == txn_id       │
                    │  meta.last_run_instance_id = instance_id   │
                    │  pending_txn всё ещё = {...}               │
                    │  начисление состоялось РОВНО ОДИН РАЗ      │
                    └───────────────────┬──────────────────────┘
                                        │ удаление поколений слота
                                        ▼
                    ┌──────────────────────────────────────────┐
                    │  S4: SETTLED                             │
                    │  pending_txn = {}                         │
                    │  слот удалён (все 4 поколения)            │
                    │  либо остался фантомный → recovery уберёт │
                    └──────────────────────────────────────────┘
```

**Отличие от ревизии 1:** терминальное состояние (`run_status="finished"`) — это **тот же слот**, а не отдельный файл. Поэтому переходы S2→S3→S4 работают для обоих сценариев (TREASURE и конец рана) **единообразно**, а различие только в `run_status` и `kind`.

**Для конца рана** порядок операций (§4.5.2): S1 → S2 (терминальный checkpoint в тот же слот) → S3 (meta) → S4 (удаление всех поколений). Мета **до** удаления — обязательный порядок.

### 5.2 Инвариант каждого состояния

| Состояние | Инвариант |
|---|---|
| **S0** | На диске нет незавершённой транзакции. Слот resumable (`run_status="active"`). `meta.applied_meta_txn_id` равен id последней завершённой транзакции либо `""`. |
| **S1** | На диске ничего не изменилось. Транзакция **не** наблюдаема. Потери наград нет: target'а на диске нет. |
| **S2** | Checkpoint содержит **все** игровые изменения транзакции **и** `pending_txn` с **абсолютным** target'ом. Мета-часть **ещё не** на диске. Награды **не потеряны**: recovery обязан применить target. Для `run_status="finished"` — это терминальный checkpoint, исключённый из Continue. |
| **S3** | Мета применена, маркер == `txn_id`, `last_run_instance_id` записан. Повторное применение запрещено маркером. |
| **S4** | Pending очищен, слот удалён. Транзакция завершена. Если уборка не удалась — остаётся фантомный, который recovery уберёт. |

### 5.3 Переходы и сохраняемые инварианты

| Переход | Что происходит | Сохраняемый инвариант |
|---|---|---|
| S0→S1 | Вычисляются `run_instance_id`, `txn_id`, `txn_seq`, все target-величины (включая RNG-результат) | RNG израсходован; его новое состояние попадёт в checkpoint |
| S1→S2 | запись checkpoint с `pending_txn` | Checkpoint содержит txn_id + target + игровые изменения; commit-протокол сохраняет предыдущую генерацию в `.commit-old` |
| S2→S2' | повторная запись того же checkpoint (gameplay изменился) | `txn_id` и `target` **не меняются**; начисление остаётся корректным |
| S2→S3 | запись MetaProfile с маркером и `last_run_instance_id` | `meta.applied_meta_txn_id == txn_id`; `meta.last_run_instance_id == instance_id` |
| S3→S4 | удаление всех поколений слота | слот отсутствует; при частичном сбое — фантомный, убираемый recovery'ем |
| **S2→recovery** | Краш после checkpoint'а | Recovery применяет target (абсолютно) → начисление ровно один раз |
| **S3→recovery** | Краш после meta | Recovery видит совпадение маркеров → **не** начисляет, только убирает |
| **S1→recovery** | Краш до checkpoint'а | На диске нет pending → recovery нечего делать |

---

## 6. CRASH MATRIX (ревизия 2)

### 6.1 Четыре crash window (владелец) — доказательства

#### W1 — ДО commit checkpoint

| Аспект | Значение |
|---|---|
| Где | S1 → S2 (запись temp / verify / swap) |
| Что на диске | checkpoint — **старый** (или отсутствует), `pending_txn` не записан |
| Meta | **старый**, маркер старый |
| Потеря наград? | **НЕТ.** Начисление не намечалось: target'а на диске нет. Игровое состояние откатывается к последнему коммиту — **корректная** семантика «несохранённое не сохранялось» |
| Повторное начисление? | **НЕТ.** Recovery не найдёт pending → ничего не начислит |
| Действие | Ничего. Игрок продолжает с последнего сохранённого состояния |
| Гарантия | **Полная** |

#### W2 — ПОСЛЕ commit checkpoint, ДО MetaProfile

| Аспект | Значение |
|---|---|
| Где | S2 (checkpoint записан с `pending_txn`) → запись meta |
| Что на диске | checkpoint **новый**: `pending_txn = {txn_id, kind, target}` + игровые изменения |
| Meta | **старый**: маркер ≠ `txn_id` |
| Потеря наград? | **НЕТ.** target на диске → recovery начислит **ровно те** величины (включая **то же** unlock — RNG не переигрывается) |
| Повторное начисление? | **НЕТ.** Три барьера: (а) маркер ≠ id → начислить; (б) начисление **абсолютно** → повтор даёт тот же результат; (в) `unlocked_units` — добавление в уникальный список |
| Действие | Recovery: применить target → записать meta с маркером → очистить pending → удалить слот |
| Гарантия | **Полная** |

#### W3 — ПОСЛЕ commit MetaProfile, ДО подтверждения

| Аспект | Значение |
|---|---|
| Где | S3 (meta записана с маркером = `txn_id`) → очистка pending / удаление слота |
| Что на диске | checkpoint **новый** с `pending_txn` (ещё не очищен); meta **новая**, маркер == `txn_id` |
| Потеря наград? | **НЕТ** — начисление уже на диске |
| Повторное начисление? | **НЕТ** — маркер совпадает → recovery **не** применяет target повторно |
| Действие | Recovery: увидеть совпадение маркеров → **не начислять**, только очистить pending и удалить слот |
| Гарантия | **Полная.** Exactly-once обеспечен маркером + абсолютными величинами |

#### W4 — После завершения рана, при частично неудавшемся удалении checkpoint-слота

**Факт из кода:** `repository.delete_run` (строка 1197) удаляет четыре файла **неатомарно**; `_recover_startup_state` (строка 856) восстанавливает `.commit-old`, если target отсутствует.

**С учётом порядка §4.5.2 (meta фиксируется ДО удаления) и порядка удаления §4.5.3 (target удаляется последним):**

| Аспект | Значение |
|---|---|
| Где | S3 → S4: `delete_run` прерван |
| Что на диске | зависит от момента сбоя: (а) target + `.commit-old` ещё на месте; (б) target удалён, `.commit-old` на месте; (в) target удалён, `.commit-old` удалён, `.tmp`/`.backup` на месте |
| Meta | **новая**, маркер == `txn_id`, начисление состоялось |
| Потеря наград? | **НЕТ** — начисление на диске **до** удаления (§4.5.2, ШАГ 2 перед ШАГОМ 3) |
| Повторное начисление? | **НЕТ** — маркер совпадает; recovery не применяет target |
| Остаток | (б): при следующей загрузке `_recover_startup_state` **восстановит** `.commit-old` → в слоте resumable-генерация → **фантомный слот** |
| Обнаружение фантомного слота | `dto.run_instance_id == meta.last_run_instance_id` ∧ `pending_txn` пуст ∧ `run_status == "active"` → фантомный → удалить (§4.5.6) |
| Действие recovery | (а) target терминальный → маркер совпадает → не начислять, убрать; (б) фантомный → удалить, **не** начислять; (в) остатки → убрать |
| Гарантия | **Полная**, при условии что recovery выполняется **до** показа Continue (§4.5.5) |
| **Предел гарантии** | Ручное удаление/подмена `meta.tres` вне проектной модели; восстановление `meta.tres` из бэкапа старой версии → маркер устареет → возможно повторное начисление. Вне модели. |
| **Смягчение** | Порядок удаления §4.5.3 (target последним) сужает окно (б) до сбоя именно на последнем `remove()` |

### 6.2 Полная матрица (D3 + TREASURE + D4)

| # | Окно | checkpoint | meta | Потеря | Повтор | Действие |
|---|---|---|---|---|---|---|
| D3-1 | до S1 | старый | старый | нет | нет | ничего |
| D3-2 | S1→S2 запись temp | старый | старый | нет | нет | ничего |
| D3-3 | S2 commit, до meta | **новый (finished)** | старый | нет | нет | recovery начислит |
| D3-4 | S2→S3 запись meta temp | **новый** | старый / `.commit-old` | нет | нет | recovery начислит |
| D3-5 | S3 meta записана | **новый** | **новая** | нет | нет (маркер) | recovery уберёт |
| D3-6 | S3→S4 удаление слота | остатки | **новая** | нет | нет | recovery уберёт (W4) |
| D3-7 | S4 | удалён | **новая** | нет | нет | — |
| D3-8 | запись meta падает постоянно | **новый** | старый | нет | нет | pending остаётся; позже начислится **один раз** |
| T-1 | до S1 (до RNG) | старый | старый | нет | нет | ничего |
| T-2 | S1 (после RNG, до записи) | старый | старый | нет | нет | ничего (RNG откатится вместе с состоянием) |
| T-3 | S2 commit, до meta | **новый** | старый | нет | нет | recovery начислит **тот же** unlock |
| T-4 | S3 | **новый** | **новая** | нет | нет | ничего |
| T-5 | повторный recovery | без изменений | без изменений | нет | нет | идемпотентно |
| **D4-1** | удаление слота через `SaveService.delete_run` (production-путь) | `.commit-old` остался | — | нет | нет | **слот воскресает** — дефект D4; закрывается делегированием (§4.5.1) |
| **D4-2** | сбой удаления на последнем `remove()` | `.commit-old` остался | **новая** | нет | нет | фантомный слот → recovery уберёт (W4) |
| W-1 | до commit checkpoint | старый | старый | нет | нет | ничего |
| W-2 | после commit checkpoint, до meta | **новый** | старый | нет | нет | recovery начислит |
| W-3 | после commit meta, до подтверждения | **новый** | **новая** | нет | нет | recovery не начислит, уберёт |
| W-4 | частично неудавшееся удаление слота | фантомный/остатки | **новая** | нет | нет | recovery уберёт |

### 6.3 Пределы гарантии (явно названные)

| Предел | Описание |
|---|---|
| **G-1** | Восстановление после **ручного** удаления или подмены `meta.tres` вне проектной модели. |
| **G-2** | **Параллельные** раны (две вкладки) — target может быть вычислен из устаревшего профиля. |
| **G-3** | **Power loss** не имитируется тестами: инжектятся сбои операций и прерывания процесса, не отключение питания. |
| **G-4** | Если `pending_txn` **сам** повреждён (битый checkpoint) — target'а нет → мета-награды **не** восстановятся. Честный предел: повреждённый checkpoint = потерянный checkpoint. |
| **G-5** | Только **одна** незавершённая транзакция одновременно (INV-PEND-2). |
| **G-6** | `run_instance_id` для **старых** v5 пуст → они по определению без pending. |
| **G-7** | **D4** (воскрешение удалённого слота через production-путь удаления) существует на baseline и закрывается только в A0.2.2 — до этого `delete_run` через `SaveService` оставляет `.commit-old`. |
| **G-8** | Терминальный checkpoint хранится **в том же слоте**, что и активный: до ШАГА 3 фантомный resumable-слот **неотличим** от живого без `last_run_instance_id` в MetaProfile. Поэтому это поле — **необходимость**, а не удобство. |


## 7. EXACTLY-ONCE И TRANSACTION-ID CONTRACT

### 7.1 Формат

```
run_instance_id := "<seed>:<instance_seq>"
txn_id          := "<run_instance_id>:<txn_seq>:<kind>"
kind            := "treasure" | "end_run"
```

**Примеры:**
- первый ран с seed=42 → `run_instance_id = "42:1"`; его TREASURE №3 → `txn_id = "42:1:3:treasure"`
- второй ран с **тем же** seed=42 → `run_instance_id = "42:2"` → его TREASURE → `txn_id = "42:2:1:treasure"` → **не пересекается**

### 7.2 Почему `run_id` не годится (факт из кода)

```gdscript
# core/progression/run_state_v4_mapper.gd:49
var run_id: String = "run_%d" % state.seed
# core/save/run_save_repository.gd:1138
return runs_dir + "run_%d.tres" % seed_value
```

`run_id` и путь слота **выводятся из seed'а**. Один seed → один слот → **перезапись** при повторном использовании seed'а. `run_id` **не** различает экземпляры.

**Отсюда:** `run_id` остаётся как есть (он в `TOP_LEVEL_KEYS` и проверяется репозиторием на согласованность с seed'ом — `run_save_repository.gd:647, 674`). Для различения экземпляров вводится **отдельное** поле `run_instance_id`.

### 7.3 Четыре элемента

| Элемент | Где | Правило |
|---|---|---|
| `run_instance_id` | MetaProfile (`run_instance_seq`) + checkpoint | уникален в пределах установки, монотонен, выделяется до первой записи |
| `txn_id` | checkpoint (`pending_txn.txn_id`) | уникален в пределах экземпляра, стабилен |
| `pending_txn.target` | checkpoint | **абсолютные** значения meta-величин |
| `applied_meta_txn_id` | MetaProfile | id последней применённой мета-части |

### 7.4 Правило exactly-once

```
APPLY(meta, pending):
    if meta.applied_meta_txn_id == pending.txn_id:
        return ALREADY            # ничего не делать
    meta2 = apply_absolute(meta, pending.target)   # чистая функция
    meta2.applied_meta_txn_id = pending.txn_id
    if not save_meta(meta2): return FAILED          # meta НЕ изменён в памяти
    return APPLIED
```

**Три независимых барьера против двойного начисления:**
1. **маркер** — `applied_meta_txn_id == txn_id` → немедленный отказ;
2. **абсолютные величины** — повторное применение даёт тот же результат;
3. **чистая функция применения** — ошибка записи не оставляет изменённый профиль в памяти.

### 7.5 Почему одного `txn_id` достаточно

- Транзакция затрагивает ровно один ран → один checkpoint.
- MetaProfile общий для всех ранов, но по INV-PEND-2 **не более одной** незавершённой транзакции.
- Значит одного `applied_meta_txn_id` достаточно.

---

## 8. RECOVERY ALGORITHM (ревизия 1)

Вызывается **до** обычной инициализации меню/Continue (§4.5.2). Компонент: `core/save/run_transaction_recovery.gd`.

```
RECOVER():
    1. meta = load_meta_result()        # через MetaStore, с recovery
       если meta повреждён и не восстановлен:
           → компонент НЕ МОЖЕТ работать (нет профиля для маркера)
           → вернуть {ok: false, error: "the meta profile is unreadable"}
           → игра НЕ должна создавать новый профиль (A0.1 guard)

    2. slots = list_saved_seeds() + терминальные слоты
       для каждого слота:
           dto = load_run_dto(slot)
           если dto невалиден: продолжить (не трогать слот!)

    3. найти pending: слот, у которого dto.pending_txn непуст
       если pending не найден:
           → но, возможно, есть «фантомный» слот (W4):
             слот без pending, у которого seed соответствует завершённой транзакции
           → шаг 6

    4. pending = найденный
       если meta.applied_meta_txn_id == pending.txn_id:
           → начисление УЖЕ состоялось (W3) → перейти к шагу 6 (уборка)
       → meta2 = apply_absolute(meta, pending.target)     # чистая функция
       → meta2.applied_meta_txn_id = pending.txn_id
       → если НЕ save_meta(meta2):
            → вернуть {ok: false, error: "the meta write failed"}
            → НЕ удалять слот, НЕ применять в памяти (target'а не теряем)
       → начисление состоялось

    5. очистить pending в checkpoint'е (перезаписать без pending) — если слот resumable
       если слот терминальный → он удаляется на шаге 6

    6. уборка:
       удалить слот pending'а
       удалить «фантомные» слоты: слоты без pending, чей run_instance_id
       совпадает с завершённой транзакцией (W4)
       удалить терминальные слоты, чей txn_id == meta.applied_meta_txn_id
       (частичный сбой удаления → повторится при следующем запуске)

    7. вернуть {ok: true, recovered: N, failed: 0, errors: []}
```

### 8.1 Идемпотентность recovery

| Повтор | Проверка | Результат |
|---|---|---|
| 1-й запуск | маркер ≠ id | применяет, записывает meta с маркером |
| 2-й запуск | маркер == id | **ничего не начисляет**; только уборка |
| 3-й запуск | маркер == id, слот удалён | ничего |
| Краш в середине recovery | meta записана или нет | следующий запуск продолжает с шага 4 |
| Краш после шага 4, до шага 6 | маркер == id | следующий запуск → шаг 6 (только уборка) |

### 8.2 Recovery НЕ повторяет игровой RNG

- `pending_txn.target` содержит **готовые** величины (unlock уже выбран, souls уже посчитаны).
- Recovery **не** вызывает `UnlockManager.grant_random_unit`, `_pick_random_item_id`, `Rng.*` — **ни одного** RNG-вызова.
- RNG-состояние рана (`rng.state`) лежит в checkpoint'е и восстанавливается через `RngServiceScript.restore()` — как сейчас. Recovery не меняет RNG-поток.

### 8.3 Постоянные ошибки записи

| Ситуация | Поведение |
|---|---|
| запись meta падает | слот остаётся, pending остаётся → следующий запуск повторит; начисление **ровно один раз** |
| удаление слота падает | начисление уже состоялось (маркер) → повтор только уборки |
| обе операции падают | транзакция остаётся pending; **ничего не теряется** (target на диске) |

**Защита от бесконечного цикла:** recovery вызывается один раз при старте; повторные попытки — с тем же rate limit, что у `retry_meta_publication()`.

---

## 9. МИНИМАЛЬНЫЕ ИЗМЕНЕНИЯ ПО ФАЙЛАМ (ревизия 1)

### 9.1 Production

| Файл | Изменение | Объём |
|---|---|---|
| `core/save/save_schema_v5.gd` | +`RUN_STATUS_ACTIVE/FINISHED`; +3 ключа в `TOP_LEVEL_KEYS` (`run_status`, `run_instance_id`, `pending_txn`); +3 в `REQUIRED_TYPES`; `RESUMABLE_PHASES` **не** меняется | ~25 строк |
| `core/save/run_save_repository.gd` | defaults для новых ключей в `_normalize_wire_v5`; рекурсивная нормализация чисел в `pending_txn`; **порядок удаления: target последним** (§4.5.3) | ~60 строк |
| `core/save/run_transaction_recovery.gd` | **НОВЫЙ** — компонент recovery (§4.5) | ~180 строк |
| `core/save/save_service.gd` | `recover_pending_transactions()` — точка входа; **`delete_run` делегирует репозиторию** (§4.5.1, D4) | ~20 строк |
| `core/progression/meta_profile.gd` | +`run_instance_seq: int`, +`applied_meta_txn_id: String`, +`last_run_instance_id: String` | ~12 строк |
| `core/progression/run_checkpoint_v5_mapper.gd` | проброс `run_instance_id`, `pending_txn`; мигратор v4→v5 → дефолты | ~50 строк |
| `core/save/run_domain_semantic_validator.gd` | проверки pending (вид, kind, target, соответствие `run_instance_id`) | ~40 строк |
| `core/progression/run_controller.gd` | `_bootstrap_txn()`; `save_now_report()` → проверка pending (§4.3.3); `_end_run` → новый порядок (§4.5.2); TREASURE → bootstrap; `start_run` → проверка pending (INV-PEND-2) **и** занятости seed'а (§4.5.8.2); `resume_run` → запрет `run_status=="finished"` (§4.1.4); `recoverable_checkpoints()` → исключение терминальных слотов (§4.1.5) | ~240 строк |
| `scenes/main_menu/main_menu.gd` | вызов `recover_pending_transactions()` **до** `_load_meta()` | ~8 строк |

**Итого: ~580 строк, 9 файлов (1 новый).**

### 9.2 Что НЕ меняется

```
core/save/meta_store.gd            — A0.1, не трогаем
core/save/run_save_file_ops.gd     — не трогаем
core/balance.gd, core/battle_ecs/  — не трогаем
tests/save_repository/*            — не трогаем
```

### 9.3 Тесты (новые)

| Файл | Сценарии |
|---|---|
| `tests/run_integrity/a02_pending_wire_test.gd` | defaults для старых v5; новые ключи в `TOP_LEVEL_KEYS`; нормализация чисел в `pending_txn`; semantic-гейт |
| `tests/run_integrity/a02_terminal_checkpoint_test.gd` | `resume_run` **никогда** не восстанавливает терминальный checkpoint; старый v5 грузится; терминальный слот не попадает в Continue |
| `tests/run_integrity/a02_exactly_once_test.gd` | 4 crash window × {D3, TREASURE}; повторное начисление исключено; маркер; абсолютные величины |
| `tests/run_integrity/a02_recovery_component_test.gd` | идемпотентность; ошибка записи meta → слот сохранён; ошибка удаления → уборка повторится; фантомный слот (W4) удаляется |
| `tests/run_integrity/a02_seed_reuse_test.gd` | два рана с одним seed → разные `run_instance_id` → разные `txn_id`; начисления не смешиваются |
| `tests/run_integrity/a02_pending_guard_test.gd` | INV-PEND-1/2: запись во время pending; новый ран при pending; `buy_unit` при pending |
| `tests/run_integrity/a02_delete_path_test.gd` | **D4**: `SaveService.delete_run` удаляет все 4 поколения; сбой удаления на каждом `remove()` → после recovery слота нет |
| `tests/run_integrity/a02_seed_occupied_test.gd` | защита занятого seed'а: активный / pending / terminal слот → `start_run` отказывает; свободный seed → ок |
| `tests/run_integrity/a02_terminal_resume_test.gd` | `resume_run` терминального checkpoint → `false`; `recoverable_checkpoints()` его исключает; терминальный **без** pending → semantic-гейт отвергает |

---

## 10. ТЕСТОВЫЕ СЦЕНАРИИ (ревизия 1)

### 10.1 D3

| # | Сценарий | Ожидание |
|---|---|---|
| D3-T1 | конец рана, обе записи успешны | `total_runs == 1`, `total_wins == 1`, `souls == round`, unlock выдан, resumable-слот удалён |
| D3-T2 | **W1**: краш до commit checkpoint | на диске нет pending; recovery ничего не делает; **потери наград нет** |
| D3-T3 | **W2**: краш после commit checkpoint, до meta | recovery начисляет мета **ровно один раз** |
| D3-T4 | **W3**: краш после commit meta | recovery **не** начисляет (маркер совпадает), только убирает |
| D3-T5 | **W4**: частично неудавшееся удаление слота | фантомный слот обнаружен и удалён; Continue **не** предлагает завершённый ран; начисление **не** повторено |
| D3-T6 | recovery запущен дважды | второй запуск **ничего не меняет** (побайтовое сравнение) |
| D3-T7 | мета-запись падает постоянно | слот сохранён; позже начисление **один раз** |
| D3-T8 | новый ра�� после завершённого | `total_runs == 2` (не 1, не 3) |
| D3-T9 | `resume_run` на терминальном checkpoint | `false`; runtime не тронут |
| D3-T10 | завершённый ран не в `recoverable_checkpoints()` | Continue не предлагает |

### 10.2 TREASURE

| # | Сценарий | Ожидание |
|---|---|---|
| TR-T1 | TREASURE, обе записи успешны | золото +, предмет, unlock в meta, узел посещён |
| TR-T2 | **W1**: краш до commit checkpoint | TREASURE не применён; золото не начислено; **потери нет** (состояние откатилось) |
| TR-T3 | **W2**: краш после commit checkpoint, до meta | recovery начислит **тот же** unlock (не другой!) |
| TR-T4 | **W3**: краш после commit meta | начисление **не** повторено |
| TR-T5 | **W4**: частично неудавшееся удаление | фантомный слот удалён; начисление не повторено |
| TR-T6 | recovery после TREASURE | `Rng.get_draw_count()` **не изменился** |
| TR-T7 | повторный TREASURE через карту | невозможен (узел посещён) |
| TR-T8 | два TREASURE в одном ране | разные `txn_id` (`txn_seq` растёт) |
| TR-T9 | два рана с одним seed | разные `run_instance_id`; начисления не смешиваются |

### 10.3 Pending-guard

| # | Сценарий | Ожидание |
|---|---|---|
| PG-T1 | `save_now()` во время pending | pending **не** перезаписан; txn_id и target сохранены |
| PG-T2 | `buy_unit()` во время pending | pending не перезаписан; pending-persistence работает (A0.1) |
| PG-T3 | `start_run()` при pending в другом слоте | **отказ** (INV-PEND-2) |
| PG-T4 | `retry_meta_publication()` во время pending | работает, checkpoint не тронут |
| PG-T5 | повторная запись того же pending с изменившимся gameplay | txn_id и target **те же**; новые значения добавлены |

### 10.4 Общие

| # | Сценарий | Ожидание |
|---|---|---|
| G-T1 | старый v5 без новых полей | грузится; `pending_txn == {}`; `run_instance_id == ""` |
| G-T2 | старый v4 | мигрирует с дефолтами |
| G-T3 | повреждённый checkpoint | recovery не применяет ничего дважды; слот не уничтожен |
| G-T4 | pending-транзакция | recovery **не** вызывает RNG |
| G-T5 | `resume_run` терминального слота | `false` |
| G-T6 | `list_saved_seeds` | терминальный слот **не** в списке |

---

## 11. РИСКИ И ОГРАНИЧЕНИЯ

| Риск | Уровень | Митигация |
|---|---|---|
| Расширение схемы v5 (2 новых ключа) | средний | аддитивно; **критично**: ключи обязаны быть в `TOP_LEVEL_KEYS`, иначе `_normalize_wire_v5` их отбросит; defaults в нормализаторе → старые v5 грузятся |
| `REQUIRED_TYPES` требует все ключи → старые файлы падают | **высокий** (если забыть defaults) | defaults в `_normalize_wire_v5` + регресс-тест на старом v5 |
| Новая транзакция поверх pending | высокий | INV-PEND-1 + enforcement в `save_now_report()` + тесты PG-T1..T5 |
| `run_instance_seq` в MetaProfile потерян | средний | MetaStore атомарен (A0.1); потеря = возможен повтор instance_seq → **допустимо** (txn_id всё равно включает `txn_seq` и `kind`; но см. §11.1) |
| Раздельные слоты (`.finished.tres`) | средний | `list_saved_seeds_in` не распарсит `run_123.finished.tres` как seed → тест G-T6 |
| Ошибка в recovery → потеря наград | высокий | fault-injection на каждом шаге; negative control обязателен |
| `delete_run` неатомарен (§2.3) | средний | recovery убирает фантомные слоты (W4); terminal-слот в отдельном пути |
| Абсолютные величины требуют «чистого» meta до bootstrap | средний | target вычисляется в момент bootstrap'а; изменение meta между bootstrap'ом и применением — предел G-2 |

### 11.1 Явные ограничения и пределы гарантии

1. **Повторное использование seed'а** создаёт новый `run_instance_id` — но лишь если `run_instance_seq` в MetaProfile не откатился. Откат MetaProfile возможен только при потере самого файла (A0.1 защищает от повреждения, но не от отката версии бэкапом).
2. **Параллельные раны** (две вкладки/процесса) не поддерживаются: target может быть вычислен из устаревшего профиля (G-2).
3. **Power loss** не имитируется тестами (G-3).
4. **Повреждённый pending-checkpoint** → target'а нет → начисление не восстановится (G-4).
5. **Одна незавершённая транзакция** одновременно (INV-PEND-2, G-5).
6. **Две записи остаются двумя записями**: согласованность обеспечивается `txn_id` + маркер + абсолютными величинами, **а не** атомарностью файлов. Это принципиально и по ТЗ.

### 11.2 Открытые вопросы (требуют вашего решения)

| # | Вопрос | Рекомендация |
|---|---|---|
| Q-1 | При неудачном recovery — блокировать новый ран? | **да** (корректность > удобство); требует проверки в `start_run()` |
| Q-2 | Раздельные слоты (`.finished.tres`) или tombstone в MetaProfile? | **раздельные слоты**: tombstone не несёт target'а, а он нужен для TREASURE |
| Q-3 | `run_instance_seq` — в MetaProfile или отдельном файле? | в MetaProfile (единственная долгоживущая сущность, атомарная запись) |
| Q-4 | Формат `pending_txn` — плоский словарь или вложенный? | вложенный (`txn_id`/`kind`/`target`) — читаемость и валидация |

---

## 12. ПЛАН РЕАЛИЗАЦИИ A0.2.1 … A0.2.N (ревизия 1)

### A0.2.0 — Диагностика D4 (расхождение удаления)

**Изменения:** **только диагностика** — тест, который удаляет слот через `SaveService.delete_run` (без внедрённого репозитория) и проверяет остатки поколений.

**Критерии приёмки:**
- тест **падает** на baseline (доказывает D4)
- зафиксировано: после `SaveService.delete_run` на диске остаётся `.commit-old`
- **negative control:** тест с внедрённым репозиторием проходит (расхождение подтверждено)

### A0.2.1 — Схема и wire-контракт — **ВЫПОЛНЕНО**

**Статус:** реализовано на baseline `319a8b42e4b2`. Новый сьют
`tests/run_integrity/a02_schema_wire_test.gd` — **80 PASS / 0 FAIL**; полный
runner — **129/129 suites, 9587 assertions, RUNNER: GREEN**; lint — 0 errors.
**5 negative controls доказаны** (NC-1 … NC-5, §10.2).

**Что сделано:**

| Файл | Изменение |
|---|---|
| `core/save/save_schema_v5.gd` | `RUN_STATUS_ACTIVE/FINISHED`, `RUN_STATUSES`, `TXN_KINDS`, `PENDING_TXN_KEYS`, `PENDING_TXN_TARGET_KEYS`, `DEFAULT_RUN_INSTANCE_ID`, `DEFAULT_RUN_STATUS`, `default_pending_txn()`; +3 ключа в `TOP_LEVEL_KEYS` и `REQUIRED_TYPES`; строгая валидация `pending_txn` и запрет `finished` + пустой pending |
| `core/save/run_save_repository.gd` | defaults для старого v5 в `_normalize_wire_v5`; нормализация чисел в `pending_txn.target` |
| `core/progression/run_checkpoint_v5_mapper.gd` | encode/decode трёх полей; мигратор v4→v5 → дефолты |
| `core/save/run_domain_semantic_validator.gd` | проверка согласованности жизненного цикла |
| 3 существующих сьюта | фикстуры мигрированы на новый канонический контракт |

**Изменённый контракт:** `phase` **не** меняется (`RESUMABLE_PHASES` в
неизменности); терминальность выражается **только** через `run_status`.

**Исправленный дефект тестов (не production):** три фикстуры строили v5 DTO
вручную без новых ключей → shape-гейт их отвергал. Мигрированы на новый
контракт (production строит DTO **только** через маппер — он уже выдаёт все
три поля).

**ОТЛОЖЕНО на A0.2.2–A0.2.4 (сознательно НЕ реализовано в A0.2.1):**

| # | Требование | Этап |
|---|---|---|
| D-1 | Резервирование `run_instance_seq` (в MetaProfile), атомарное, до первого checkpoint | **A0.2.2** |
| D-2 | Защита от повторного использования занятого seed'а (три уровня) | **A0.2.2** |
| D-3 | Реальное применение транзакций (мета-часть), абсолютные величины | **A0.2.4** (recovery) |
| D-4 | Pending-guard: INV-PEND-1 / INV-PEND-2, запрет перезаписи pending | **A0.2.3** |
| D-5 | Компонент recovery (`run_transaction_recovery.gd`), вызов до меню/Continue | **A0.2.4** |
| D-6 | Исключение терминального слота из Continue (`recoverable_checkpoints`) | **A0.2.5** |
| D-7 | Запрет `resume_run` для `run_status="finished"` | **A0.2.5** |
| D-8 | `last_run_instance_id` в MetaProfile (обнаружение phantom-слота) | **A0.2.5** |
| D-9 | Phantom cleanup в recovery | **A0.2.4** |
| D-10 | Изменение логики удаления (D4: единый путь + порядок) | **A0.2.2** |
| D-11 | Новая логика MainMenu и Continue | **A0.2.5** |

**Изменения:** `save_schema_v5.gd` (+`PHASE_FINISHED`, +2 ключа в `TOP_LEVEL_KEYS`/`REQUIRED_TYPES`), `run_save_repository.gd` (defaults в `_normalize_wire_v5` + нормализация чисел в `pending_txn`), `run_checkpoint_v5_mapper.gd` (проброс + мигратор), `meta_profile.gd` (+2 поля), `run_domain_semantic_validator.gd` (проверки pending).

**Критерии приёмки:**
- старый v5 грузится: `pending_txn == {}`, `run_instance_id == ""`
- старый v4 мигрирует с дефолтами
- `save_schema_v4_test` — GREEN; `byte_for_byte_determinism_test` — GREEN
- `validate_shape` требует `phase ∈ RESUMABLE_PHASES` → `"finished"` отвергается
- **negative control:** убрать ключ из `TOP_LEVEL_KEYS` → тест на pending падает (ловит главную ловушку провода)
- **negative control:** убрать defaults из нормализатора → старый v5 перестаёт грузиться

### A0.2.2 — Единый путь удаления (D4) и `run_instance_id`/`txn_id`

**Изменения:** `SaveService.delete_run` → делегирует репозиторию (**D4**); порядок удаления в `repository.delete_run` → target последним; `run_instance_seq` в MetaProfile; выделение instance id и `txn_id` в `RunController`; `txn_seq` в checkpoint.

**Критерии приёмки:**
- два рана с одним seed → разные `run_instance_id`
- `txn_id` стабилен в пределах транзакции; два TREASURE в одном ране → разные id
- `txn_id` записывается **вместе с** игровыми изменениями (одна запись)
- `SaveService.delete_run` удаляет **все 4** поколения (D4 закрыт)
- сбой удаления на каждом `remove()` → после recovery слота нет
- **negative control:** `txn_id` без `instance_seq` → тест на повторный seed падает
- **negative control:** вернуть `SaveService.delete_run` к单-файловому → D4-тест падает

### A0.2.3 — Pending-guard (INV-PEND-1/2)

**Изменения:** проверка pending в `save_now_report()`; запрет `start_run()` при pending.

**Критерии приёмки:**
- PG-T1 … PG-T5 — GREEN
- **negative control:** убрать проверку → PG-T1 падает
- существующие сьюты (merchant_durability, outcome_retry, unit_purchase_durability) — GREEN

### A0.2.4 — Компонент recovery

**Изменения:** `core/save/run_transaction_recovery.gd`; `SaveService.recover_pending_transactions()`; вызов в `MainMenu._ready()` **до** `_load_meta()`.

**Критерии приёмки:**
- recovery идемпотентен (побайтовое сравнение файлов после двух запусков)
- ошибка записи meta → слот **сохранён**, профиль в памяти **не изменён**
- ошибка удаления → уборка повторится при следующем запуске
- recovery **не** вызывает RNG (счётчик розыгрышей не меняется)
- **negative control:** отключить recovery → W2-тесты падают

### A0.2.5 — D3 (конец рана)

**Изменения:** новый порядок `_end_run` (§4.5.2: терминальный checkpoint в тот же слот → meta → удаление); `run_status="finished"`; запрет в `resume_run`; исключение из `recoverable_checkpoints()`; `last_run_instance_id` в MetaProfile.

**Критерии приёмки:**
- D3-T1 … D3-T10 — GREEN
- `resume_run` на терминальном checkpoint → `false` (терминальный **не** предлагается как Continue)
- терминальный checkpoint **без** `pending_txn` → semantic-гейт отвергает (файл невалиден)
- `start_run` с seed'ом **занятого** слота → отказ (три уровня защиты §4.5.8.2)
- **negative control:** возврат старого порядка (`_save_meta` перед `_delete_run_file`) → D3-T3 падает
- `outcome_transaction_atomicity_test` — GREEN (при терминальном исходе на диске ноль resumable-файлов)
- `save_commit_counting_test` — GREEN
- `stale_pointer_continue_test` — GREEN

### A0.2.6 — TREASURE

**Изменения:** TREASURE через bootstrap; `pending_txn.target.unlocked_units`.

**Критерии приёмки:**
- TR-T1 … TR-T9 — GREEN
- **negative control:** убрать `target` → TR-T3 падает
- проверка: recovery **не** вызывает RNG

### A0.2.7 — Полная регрессия и критик

**Критерии приёмки:**
- все существующие сьюты GREEN (128 suites baseline + новые)
- A–H semantic differential — PASS
- release controls 36/36, F6 — PASS, ledger — VALID
- lint 0 errors, parse 0 errors, `diff --check` clean
- формат v5 для **старых** данных — байт-в-байт неизменен
- **один** независимый critic-pass; все HIGH/MEDIUM закрыты
- чистая сборка по CI-последовательности — GREEN

### 12.1 Порядок и обоснование

```
A0.2.1 схема+провод  → A0.2.2 id  → A0.2.3 pending-guard
   → A0.2.4 recovery   → A0.2.5 D3  → A0.2.6 TREASURE → A0.2.7 регрессия
```

**Обоснование порядка:**
- **A0.2.1** — самая широкая правка, но чисто аддитивна и проверяется существующими тестами формата. Делается **первым**, потому что от неё зависят все остальные (pending должен существовать в формате, прежде чем его писать).
- **A0.2.3** (pending-guard) — **до** recovery: без запрета перезаписи recovery может начислить не то.
- **A0.2.4** (recovery) — **до** D3 и TREASURE: без него новый формат не даёт гарантий.
- **A0.2.5** — самая рискованная (переработка порядка в `_end_run`), поэтому после готового recovery.

**Риск-порядок (по убыванию):** A0.2.5 → A0.2.4 → A0.2.1 → A0.2.3 → A0.2.2 → A0.2.6.

---

## ИТОГ (ревизия 2)

**Рекомендуемый вариант: B — идемпотентный commit с recovery, где журналом намерений служит сам checkpoint v5.**

### Что изменилось в ревизии 2

| # | Корректировка владельца | Решение |
|---|---|---|
| 1 | Полный write/read/recovery contract для терминального checkpoint | **Отдельный слот `.finished.tres` отклонён**: `save_run_v5` жёстко привязан к `_run_path(seed)`, а `validate_shape` отвергает `phase="finished"` → это 4–5 новых точек в hardened-репозитории. **Терминальность выражается полем `run_status`, а не фазой**: DTO остаётся обычным v5 с валидной resumable-фазой → **существующие** пути записи/чтения/recovery работают без изменений. **2 новые точки**: запрет в `resume_run` + исключение из `recoverable_checkpoints()` |
| 2 | Старый активный checkpoint; финализация только после полной очистки | Порядок: **терминальный checkpoint в тот же слот → MetaProfile → удаление всех 4 поколений**. Мета **до** удаления. При неудачной очистке терминальная транзакция **остаётся recoverable** (target на диске, маркер == id → recovery не начислит повторно, только уберёт) |
| 3 | Расхождение production/test удаления | **Подтверждено в коде → новый дефект D4.** `SaveService.delete_run` удаляет 1 файл, `RunSaveRepository.delete_run` — 4. **Единый путь:** `SaveService.delete_run` делегирует репозиторию (как уже делают все остальные операции). Дополнительно: порядок удаления меняется на «target последним» → окно воскрешения сужается |
| 4 | Атомарное резервирование `run_instance_seq`; защита занятого seed; ошибка MetaProfile | Резервирование **не требует** отдельной записи: `run_instance_id` коммитится вместе с транзакцией; переиспользование `instance_seq` после краха **до** коммита безопасно (транзакции не было). **Три уровня защиты занятого seed**: слот занят / pending в слоте / идентичность экземпляра. Ошибка meta → слот сохранён, профиль в памяти не изменён (чистая функция), **новый ран заблокирован** — это же защищает от коллизии `run_instance_seq` |
| 5 | Обходы pending-guard; момент подтверждения TREASURE и D3 | Все пути записи checkpoint'а проходят через `save_now_report()` (единственная точка) → проверка pending **одна**. Пути записи MetaProfile: `RunController._save_meta` (1159, 1405, 1431, 1765) и `MainMenu._save_meta` (440, 463) — **обе** должны проверять pending. **Подтверждение TREASURE** = строка 1971 (`save_now()` в `_apply_service_effect`) → это и есть durable commit; эффекты применяются в памяти раньше, но **не** считаются сохранёнными до этой записи. **Подтверждение D3** = ШАГ 2 (`_save_meta`) — начисление считается состоявшимся только после записи meta |

### Четыре crash window — итог

| Окно | Потеря наград | Повторное начисление | Обоснование |
|---|---|---|---|
| **W1** до commit checkpoint | **нет** | **нет** | target'а на диске нет; начисление не намечалось |
| **W2** после commit checkpoint, до MetaProfile | **нет** | **нет** | target на диске; маркер ≠ id; абсолютные величины |
| **W3** после commit MetaProfile, до подтверждения | **нет** | **нет** | маркер == id → recovery не применяет |
| **W4** частично неудавшееся удаление слота | **нет** | **нет** | начисление фиксируется **до** удаления; фантомный слот обнаруживается по `last_run_instance_id` и удаляется |

### Итоговый список инвариантов с критериями приёмки

| # | Инвариант | Критерий приёмки |
|---|---|---|
| **INV-1** | `resume_run` **никогда** не восстанавливает терминальный checkpoint | `resume_run` на `run_status="finished"` → `false`; runtime не тронут; терминальный слот отсутствует в `recoverable_checkpoints()` |
| **INV-2** | Старые v5 грузятся без изменений | старый v5 → `pending_txn == {}`, `run_instance_id == ""`, `run_status == "active"`; `save_schema_v4_test` и `byte_for_byte_determinism_test` — GREEN |
| **INV-3** | Exactly-once: маркер + абсолютные величины | повторное применение target'а даёт **тот же** результат; `unlocked_units` не дублируется; recovery не вызывает RNG (счётчик розыгрышей неизменен) |
| **INV-4** | Идентичность экземпляра устойчива к повторному seed | два рана с одним seed → разные `run_instance_id` → разные `txn_id`; начисления не смешиваются |
| **INV-PEND-1** | Pending-транзакция не перезаписывается | любая запись во время pending сохраняет `txn_id` и `target`; `buy_unit` во время pending → pending-persistence (A0.1) |
| **INV-PEND-2** | Новая транзакция не создаётся при наличии pending | `start_run` при pending → отказ; `start_run` с занятым seed'ом → отказ (3 уровня) |
| **INV-ORDER** | MetaProfile фиксируется **до** удаления слота | negative control: возврат старого порядка в `_end_run` → D3-T3 падает |
| **INV-DEL** | Слот удаляется целиком (все 4 поколения) | `SaveService.delete_run` удаляет 4 файла; сбой на каждом `remove()` → после recovery слота нет |
| **INV-CLEAN** | Recovery идемпотентен | два запуска recovery → **побайтово** одинаковые файлы; ошибка записи meta → слот сохранён, профиль в памяти не изменён |
| **INV-PHANTOM** | Фантомный слот не предлагается как Continue и удаляется | `dto.run_instance_id == meta.last_run_instance_id` ∧ pending пуст ∧ `run_status="active"` → слот удалён recovery'ем |

### Новые дефекты, найденные в ревизии 2

| # | Дефект | Статус |
|---|---|---|
| **D4** | `SaveService.delete_run` (production-путь) удаляет только основной файл → `.commit-old` остаётся → `_recover_startup_state` восстанавливает его → **удалённый ран воскресает**. Тесты проверяют другой путь (внедрённый репозиторий) | подтверждён в коде; закрывается в **A0.2.2** делегированием + порядком удаления |

### Риски и пределы

- **G-1…G-6** — из ревизии 1 (ручная подмена meta, параллельные раны, power loss, повреждённый pending-checkpoint, одна транзакция, старые v5 без instance id).
- **G-7** — D4 существует на baseline до A0.2.2.
- **G-8** — фантомный слот неотличим от живого без `last_run_instance_id` → поле **необходимость**, а не удобство.
- **Принципиальный предел** — две записи остаются двумя записями; согласованность обеспечивается `txn_id` + маркером + абсолютными величинами, **а не** атомарностью файлов.

### Обновлённый объём

**~600 строк, 9 файлов (1 новый), 4 новых сьюта.** `MetaStore` и commit-протокол `RunSaveRepository` не ломаются; изменяются только **defaults** нормализатора и **порядок** удаления.

```
A0.2.0 диагностика D4 → A0.2.1 схема+провод → A0.2.2 путь удаления + id
  → A0.2.3 pending-guard → A0.2.4 recovery → A0.2.5 D3 → A0.2.6 TREASURE → A0.2.7 регрессия
```

**К реализации не приступать до отдельной команды.**
