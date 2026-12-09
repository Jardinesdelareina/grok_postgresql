# ClickHouse 

<div>
    <img src="https://github.com/devicons/devicon/blob/master/icons/clickhouse/clickhouse-plain.svg" width="80" height="80"/>&nbsp;
</div>


### Место ClickHouse в ландшафте СУБД

ClickHouse — колоночная OLAP-СУБД с открытым исходным кодом (Apache 2.0), изначально разработанная в Яндексе (2016, открытие кода) для Яндекс.Метрики. Сейчас развивается компанией ClickHouse Inc., имеет огромное комьюнити и используется в Cloudflare, Uber, eBay, Bloomberg, GitLab и тысячах других компаний.

Ключевая мысль: **ClickHouse — не замена PostgreSQL**. Это другой класс СУБД, решающий другую задачу. В современной архитектуре они часто сосуществуют: Postgres — OLTP и «источник истины», ClickHouse — аналитика и агрегаты по большим объёмам.

| | PostgreSQL | ClickHouse |
|---|---|---|
| Класс | OLTP (row-oriented) | OLAP (column-oriented) |
| Хранение | Строки, heap-таблицы | Колонки, MergeTree-семейство |
| Типичная нагрузка | Много мелких транзакций, точечные SELECT/INSERT/UPDATE | Массовые вставки, аналитические SELECT по миллиардам строк |
| UPDATE/DELETE | Полноценные, MVCC | Только через `ALTER ... UPDATE/DELETE` (мутации), асинхронные, дорогие |
| Транзакции | Полный ACID | Ограниченные (в основном атомарность вставки батча) |
| Индексы | B-tree, GiST, GIN, BRIN… | Разреженный первичный индекс + skip-индексы; индексов «как в PG» нет |
| JOIN | Любой, hash/merge/nested loop | Ограниченнее, hash join, порядок таблиц важен |
| Сжатие | Обычно слабое | Отличное (колоночное + кодек), часто 5–10× |
| Консистентность | Строгая | Eventual (реплики, распределённые таблицы) |
| Масштабирование | Вертикальное + реплики + шардинг вручную (Citus и др.) | Горизонтальное «из коробки» (шарды + реплики, Distributed) |

**Когда ClickHouse — плохой выбор:** точечные UPDATE/DELETE по одной строке, OLTP с короткими транзакциями, много мелких вставок по одной строке, сложные многотабличные JOIN’ы, требования строгого ACID на запись, «классический» веб-бэкенд с CRUD.

**Когда ClickHouse — идеальный выбор:** логи, метрики, события, трейсы, веб-аналитика, BI-дашборды, агрегаты по миллиардам строк, real-time аналитика, «потоковые» отчёты, CDC-репликация из Postgres для аналитики.


### Колоночное хранение — фундаментальное отличие

В PostgreSQL строка лежит на странице целиком (все колонки рядом). Запрос `SELECT sum(x) FROM t` прочитает все колонки страниц (даже если нужна одна), если не спасут index-only scan.

В ClickHouse каждая колонка хранится отдельным файлом (на самом деле — набором «партов»). Запрос `SELECT sum(x) FROM t` читает **только файл колонки x**. Плюсы:

- **Меньше I/O** — читаем только нужные колонки.
- **Лучшее сжатие** — однотипные данные в колонке жмутся прекрасно (LZ4/ZSTD + кодеки Delta, Gorilla, DoubleDelta и т.д.).
- **Векторизация** — обработка батчами по колонке, SIMD-инструкции, отличная утилизация CPU.
- **Параллелизм по партам/потокам** — «один запрос = много потоков».

Минусы: точечная запись/обновление одной строки — катастрофа (нужно переписать файлы колонок). Отсюда — батчинг вставок и мутации как исключение, а не правило.


### MergeTree — сердце ClickHouse

Основной движок таблиц — **MergeTree**. Идея: данные вставляются партами (parts) в отсортированном по ключу сортировки виде, а фоновый процесс периодически **сливает** (merge) парты в более крупные. Это LSM-подобный подход.

- `ORDER BY` — ключ сортировки (физическая сортировка внутри парта). Создаёт **разреженный первичный индекс** (одна запись на ~8192 строк по умолчанию — гранула). Это не B-tree: поиск идёт по гранулам, потом скан внутри гранулы.
- `PARTITION BY` — партиционирование по значению (обычно по месяцу/дню). Партиция = директория с партами. Удаление партиции — O(1) (`DROP PARTITION`), это главный способ «удаления» старых данных.
- `PRIMARY KEY` — подмножество `ORDER BY`, по умолчанию совпадает.
- `TTL` — автоматическая ротация/удаление данных по возрасту.
- Семейство: `ReplacingMergeTree` (дедупликация по ключу), `SummingMergeTree`, `AggregatingMergeTree`, `CollapsingMergeTree`, `ReplicatedMergeTree`, `Distributed` и др.

**Ключевая мантра:** «вставляй батчами, сортируй по тому, по чему фильтруешь, партиционируй по тому, что удаляешь/архивируешь».


### Индексы и почему их «нет»

В ClickHouse нет B-tree. Есть:
- **Разреженный первичный индекс** по `ORDER BY` — главный инструмент.
- **Skip-индексы** (`INDEX ... TYPE minmax/set/bloom_filter/ngrambf_v1/tokenbf_v1`) — помогают пропускать гранулы. Не «ускоряют поиск», а «уменьшают объём чтения».
- **Проекции** (projections) — материализованные «подтаблицы» внутри таблицы.
- **Materialized Views** — главный инструмент предагрегации.

Из этого следует иная дисциплина проектирования: вместо «добавим индекс» — «правильно выберем ORDER BY, партиции, кодеки, MV/проекции».


### Вставки и мутации

- Вставка — только батчами (сотни тысяч–миллионы строк за раз). Каждая вставка = новый парт. Много мелких вставок → «too many parts» → проблемы с merge.
- `INSERT ... VALUES` построчно — антипаттерн (кроме отладки).
- `ALTER TABLE ... UPDATE/DELETE` — **мутация**: перезапись партов в фоне, дорого, асинхронно, не для OLTP-паттернов. `DELETE FROM` (лёгкое удаление) — тоже мутация.
- Для «дедупликации/upsert» используют `ReplacingMergeTree` + `FINAL` или `argMax`, а не UPDATE.


### Транзакции, консистентность, репликация

- Атомарность — на уровне одного INSERT-батча (вставка либо вся, либо нет). Межтабличных транзакций нет.
- Репликация — асинхронная, через `ReplicatedMergeTree` + Keeper (или встроенный Keeper в новых версиях). Eventual consistency.
- Шардинг — `Distributed` движок поверх локальных `MergeTree` на шардах.


### SQL-диалект и отличия от PostgreSQL

- **Типы:** `UInt8/16/32/64`, `Int8..Int256`, `Float32/64`, `Decimal(P,S)`, `String` (без длины!), `FixedString(N)`, `Date`, `Date32`, `DateTime`, `DateTime64`, `UUID`, `Enum8/16`, `Array(T)`, `Tuple`, `Map`, `Nullable(T)`, `LowCardinality(String)`, `JSON` (новый тип), `IPv4/6`, `AggregateFunction(...)`, `SimpleAggregateFunction(...)`.
- **Нет `SERIAL`/`IDENTITY`**, нет `RETURNING`, нет `ON CONFLICT` в привычном виде (есть `ReplacingMergeTree`), нет `UPDATE ... FROM`.
- **`Nullable` — не по умолчанию**. По умолчанию колонки NOT NULL, и это хорошо (Nullable дороже). Nullable в ключах `ORDER BY` запрещён.
- **Строки** — `String`, длина не указывается. `CHAR/VARCHAR` нет.
- **JOIN** — hash join, **правая таблица** (та, что в `JOIN`) должна быть меньше/справочник; порядок важен. Есть `GLOBAL JOIN` для распределённых. Нет `FULL OUTER` в некоторых движках (в новых версиях есть).
- **GROUP BY** — очень быстрый, есть `WITH TOTALS`, `ROLLUP`, `CUBE`, `GROUPING SETS`. Агрегатные функции расширены: `uniq`, `uniqExact`, `quantile`, `topK`, `groupArray`, `argMax`, `any`, `anyLast`, комбинаторы `-If`, `-Array`, `-State`, `-Merge`.
- **Оконные функции** есть (с 21.x), но исторически ClickHouse «мыслит» агрегатами, а не окнами.
- **Массивы** — first-class citizen: `arrayJoin`, `groupArray`, функции высшего порядка. Это суперсила CH.
- **Настройки** — множество session/query-level настроек (`max_threads`, `max_memory_usage`, `join_algorithm`, `distributed_product_mode`...).
- **EXPLAIN** — `EXPLAIN`, `EXPLAIN AST`, `EXPLAIN SYNTAX`, `EXPLAIN PIPELINE`, `EXPLAIN ESTIMATE`. Читать план надо иначе, чем в PG.
- **`system.*` таблицы** — `system.query_log`, `system.parts`, `system.merges`, `system.processes`, `system.mutations`, `system.replicas`, `system.metrics`, `system.events`, `system.asynchronous_metrics` — основной инструмент диагностики.
- **`FORMAT`** — `FORMAT JSON`, `CSV`, `TSV`, `Parquet`, `Native`, `Pretty`, `Vertical` и десятки других — прямо в SQL.
- **`clickhouse-client`** и **`clickhouse-local`** — CLI и «CH без сервера» (для обработки файлов).
- **Идентификаторы** — регистрозависимы (в отличие от PG, где unquoted → lowercase). В CH `SELECT Foo` и `select foo` — разные идентификаторы. Привыкайте.
- **Строки в PG vs CH:** `'abc'` — String, `NULL` — надо `Nullable`, `true/false` — `Bool` (или UInt8).


### Архитектура и деплой

- **Single-node** — для разработки и небольших объёмов.
- **Shard + Replica** — горизонтальное масштабирование. `ReplicatedMergeTree` + `Distributed`.
- **ClickHouse Keeper** — замена ZooKeeper (встроен, начиная с 21.x).
- **clickhouse-local** — однобинaрный «CH для файлов».
- **clickhouse-keeper**, **clickhouse-server**, **clickhouse-client** — три бинаря.


### Концептуальные отличия ClickHouse от PostgreSQL

1. **Другая модель мышления:** «агрегируй и предагрегируй», а не «нормализуй и джойни».
2. **Другая дисциплина записи:** батчи, парты, merge, TTL, MV — вместо `INSERT/UPDATE/DELETE` и автоинкрементов.
3. **Другая дисциплина чтения:** `ORDER BY` + партиции + skip-индексы + кодек + проекции — вместо B-tree/GIN.
4. **Другие гарантии:** eventual consistency, атомарность батча, отсутствие multi-statement транзакций.
5. **Другой инструментарий:** `system.*`, `EXPLAIN PIPELINE`, `query_log`, `clickhouse-local`.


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


## Типы данных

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
Выбирать по диапазону, а не «на всякий случай bigint»: меньше = лучше
сжатие и быстрее.

### Числа с плавающей точкой

- `Float32` (~7 знаков), `Float64` (~15 знаков).
- **Не для денег!** Ошибки округления. Для денег — `Decimal`.

### Decimal

- `Decimal(P, S)` — P до 76, S — масштаб. Фиксированная точность.
- `Decimal32(S)`, `Decimal64(S)`, `Decimal128(S)`, `Decimal256(S)`.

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
- Использовать только там, где NULL реально возможен и важен.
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
