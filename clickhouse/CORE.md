# Основы ClickHouse

```sql
CREATE TABLE [IF NOT EXISTS] db.t
(
    col1 Type1 [DEFAULT|MATERIALIZED|ALIAS expr] [CODEC(...)] [TTL ...],
    ...
    INDEX idx_name expr TYPE minmax GRANULARITY 1,
    PROJECTION proj_name (SELECT ...)
)
ENGINE = MergeTree
PARTITION BY ...
ORDER BY ...
PRIMARY KEY ...
SAMPLE BY ...
TTL ...
SETTINGS ...
COMMENT '...';
```

Параметры:

* `ORDER BY` — обязателен. Физическая сортировка внутри парта + разреженный первичный индекс. Главный выбор при проектировании.
Правило: колонки, по которым фильтруем/группируем.

* `PARTITION BY` — обычно по месяцу/дню. Партиция = директория с партами.
<b>DROP PARTITION</b> — O(1), главный способ удаления старых данных.
Слишком мелко - «too many parts». Слишком крупно - неудобно удалять.

`PRIMARY KEY` — по умолчанию = ORDER BY. Можно задать префикс ORDER BY явно.

`SETTINGS index_granularity = 8192` — строк в грануле. Менять редко.

`TTL ts + INTERVAL 90 DAY` — автоудаление по возрасту.

`COMMENT` — комментарий к таблице/колонке.


### Семейство MergeTree

| Движок | Назначение |
|---|---|
| `MergeTree` | База, без доп. логики |
| `ReplacingMergeTree` | Дедупликация по ключу (upsert) |
| `SummingMergeTree` | Суммирование числовых колонок при merge |
| `AggregatingMergeTree` | Хранение `AggregateFunction`-состояний |
| `CollapsingMergeTree` | «Сворачивание» пар строк (sign) |
| `VersionedCollapsingMergeTree` | То же + версия |
| `ReplicatedMergeTree` | Репликация через Keeper |
| `Distributed` | Шардирование поверх локальных MergeTree |
| `Replicated*` варианты | Для всех выше |

### Прочие движки

- `Memory` — в RAM, для справочников/тестов.
- `Log`, `TinyLog`, `StripeLog` — простые, для маленьких таблиц.
- `Dictionary` — словари.
- `PostgreSQL`, `MySQL` — внешние таблицы (Модуль 5).
- `Kafka`, `RabbitMQ` — потоковые источники.
- `File`, `S3`, `HDFS` — внешние файлы/хранилища.
- `Null` — «чёрная дыра» (для тестов).
- `View`, `MaterializedView` — представления.
- `Buffer` — буферизация вставок.

### Табличные функции (аналог «таблиц без CREATE»)

- `numbers(N)` — `0..N-1` (аналог `generate_series`).
- `numbers(start, end)`.
- `remote(...)`, `clusterAllReplicas(...)` — удалённые таблицы.
- `file(...)`, `s3(...)`, `url(...)` — файлы/облака/HTTP.
- `postgresql(...)`, `mysql(...)` — внешние БД.
- `system.*` — системные таблицы.

---

## 5. Типы данных

### Целые

| CH | Диапазон | PG-аналог |
|---|---|---|
| `UInt8` | 0..255 | `smallint` (частично) |
| `UInt16` | 0..65535 | `integer` (частично) |
| `UInt32` | 0..4.29e9 | `bigint` (частично) |
| `UInt64` | 0..1.8e19 | `bigint` (частично) |
| `UInt128/256` | больше | — |
| `Int8..Int256` | знаковые | `smallint`/`integer`/`bigint` |

**Важно:** в CH **есть беззнаковые** целые. В PG — только знаковые.
Выбирайте по диапазону, а не «на всякий случай bigint»: меньше = лучше
сжатие и быстрее.

### Числа с плавающей точкой

- `Float32` (~7 знаков), `Float64` (~15 знаков).
- **Не для денег!** Ошибки округления. Для денег — `Decimal`.

### Decimal

- `Decimal(P, S)` — P до 76, S — масштаб. Фиксированная точность.
- `Decimal32(S)`, `Decimal64(S)`, `Decimal128(S)`, `Decimal256(S)`.
- PG-аналог: `numeric(p, s)`. Используйте для денег.

### Строки

- **`String`** — без длины, UTF-8. Замена `VARCHAR`/`TEXT` в PG.
- **`FixedString(N)`** — фиксированная длина N байт. Для хэшей, UUID-строк,
  кодов стран. Осторожно: паддинг нулями.
- **`LowCardinality(String)`** — словарное кодирование для колонок с малым
  числом уникальных значений (host, method, country). Экономит место и
  ускоряет фильтры/группировки. Не для `path`/`user_agent`.
- **`Enum8('a'=1, 'b'=2)`**, **`Enum16(...)`** — перечисления.
- **`UUID`** — 16 байт, эффективнее `String`.

### Дата и время

- **`Date`** — дни с 1970-01-01, UInt16.
- **`Date32`** — расширенный диапазон.
- **`DateTime`** — секунды, UInt32. **Есть таймзона** (по умолчанию серверная
  или указанная в типе: `DateTime('UTC')`).
- **`DateTime64(P, 'TZ')`** — доли секунды (P = 3 → миллисекунды,
  6 → микросекунды, 9 → нано). Для трейсов/логов с высокой точностью.
- PG-аналог: `timestamp`/`timestamptz`. В CH таймзона — часть типа или
  сессии, а не «на колонке».

### Составные

- **`Array(T)`** — массив. First-class citizen: `arrayJoin`, `groupArray`,
  функции высшего порядка. Суперсила CH.
- **`Tuple(T1, T2, ...)`** — кортеж, именованный или позиционный.
- **`Map(K, V)`** — словарь (K — String/Int, V — любой).
- **`Nested(...)`** — устаревшее, сейчас = `Array(Tuple(...))`.
- **`JSON`** — новый тип (24.x), полуструктурированные данные. Пока
  экспериментальный, но развивается.

### Nullable

- **`Nullable(T)`** — обёртка, разрешает `NULL`.
- **Не по умолчанию!** По умолчанию колонки NOT NULL. Это хорошо:
  `Nullable` дороже (отдельный файл с null-маской), медленнее.
- **Запрещён в `ORDER BY`/`PARTITION BY`/ключах.**
- Используйте только там, где NULL реально возможен и важен.
  Альтернатива — sentinel-значения (`0`, `''`, `'1970-01-01'`).

### Специальные

- `IPv4`, `IPv6` — эффективное хранение.
- `Bool` — алиас `UInt8`.
- `AggregateFunction(...)`, `SimpleAggregateFunction(...)` — для MV
  и `AggregatingMergeTree`.
- `Interval*` — для арифметики времени (`toIntervalSecond` и т.д.).

### Ловушки

1. **`Float64` для денег** — ошибки. `Decimal(P,S)`.
2. **`Nullable` в ключах** — запрещено. Дизайн схемы с этим считается.
3. **`Nullable` везде «на всякий случай»** — дорого. Только где нужно.
4. **`String` vs `FixedString`** — `FixedString` только для фиксированной
   длины (хэши, UUID, ISO-коды), иначе — `String`.
5. **Таймзоны**: `DateTime` без TZ использует серверную TZ. Явно указывайте
   `DateTime('UTC')` или `DateTime64(3, 'UTC')` в проде.
6. **`DateTime64` vs `DateTime`** — миллисекунды/микро/нано — только
   `DateTime64`. Секунд — `DateTime`.
7. **Идентификаторы регистрозависимы** (в отличие от PG, где unquoted → lower).
   `ts` и `TS` — разные колонки.

---

## 6. DDL: особенности

### CREATE TABLE

```sql
CREATE TABLE [IF NOT EXISTS] db.t
(
    col1 Type1 [DEFAULT|MATERIALIZED|ALIAS expr] [CODEC(...)] [TTL ...],
    ...
    INDEX idx_name expr TYPE minmax GRANULARITY 1,
    PROJECTION proj_name (SELECT ...)
)
ENGINE = MergeTree
PARTITION BY ...
ORDER BY ...
PRIMARY KEY ...
SAMPLE BY ...
TTL ...
SETTINGS ...
COMMENT '...';