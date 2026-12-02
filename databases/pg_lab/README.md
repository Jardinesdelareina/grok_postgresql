# pg-lab — Отказоустойчивый кластер PostgreSQL (HA, PITR, IaC, Observability)

Production-like стенд отказоустойчивого кластера **PostgreSQL 16** с автоматическим фейловером, синхронной репликацией (RPO=0), резервным копированием в S3 и развертыванием через **Ansible**.

---

## 🏗 Архитектура и стек

* **Стек:** PostgreSQL 16, Patroni 4.1.5 + etcd 3.5, HAProxy 2.9, PgBouncer, pgBackRest 2.60 + LocalStack S3, Ansible, Docker Compose, Prometheus + Grafana (дашборд ID `9628`) + Alertmanager.

---

## ⚙️ Инженерные решения и Trade-offs

* **Синхронная репликация (RPO=0):** Гарантирует нулевую потерю данных, с компромиссом в виде блокировки записи при недоступности реплик.
* **Безопасность репликации:** Использование слотов и `pg_rewind` предотвращает потерю WAL и избавляет от полной переинициализации узлов.
* **Изолированный PITR и динамика:** Восстановление на точку во времени вынесено в изолированный том на порт 5433, а скрипты `Makefile` динамически определяют лидера через Patroni API.

---

## 🚀 Быстрый старт и доступы

```bash
cp .env.example .env && make up
make ha-status
make load
```

* **PgBouncer:** `localhost:6432` | **HAProxy (RW/RO):** `localhost:5000` / `5001` | **Patroni API:** `8008..8010` | **Grafana / Alertmanager:** `localhost:3000` / `9093`.

---

## 🧪 Проверенные боевые сценарии (Runbook)

* **Switchover / Failover:** Плановый переход через `make ha-switchover TO=pg2` или автоматический фейловер при остановке лидера (`docker stop pg-lab-pg1`).
* **PITR:** Создание бэкапа (`make backup-now`), симуляция сбоя и восстановление на таймстемп в изолированную среду (`make restore-to-point`).

Полную структуру репозитория и конфигурации вы можете найти в исходных файлах проекта.


## Запуск (Windows 11 + Docker Desktop + WSL2)
1. Скопировать `.env.example` в `.env` (или `make setup`)
2. `make up` — поднять кластер через **Ansible** (Patroni выберет лидера, `post_bootstrap` накатит seed)
3. `make ha-status` — проверить роли (Leader / Replica / Sync Standby, lag)
4. `make load` — нагрузка 60 с (PgBouncer → HAProxy → primary)
5. Grafana: http://localhost:3000 (admin/admin) → datasource Prometheus http://prometheus:9090 → дашборд ID 9628

**Требования:** Docker Desktop (WSL2-интеграция включена), Ansible (`sudo apt install -y ansible`).

---

## Что есть сейчас (v0.5)

### HA-кластер
- **3 ноды PostgreSQL** (`pg1`, `pg2`, `pg3`) под **Patroni 4.1.5**
- **etcd 3.5** — DCS (состояние кластера)
- **HAProxy 2.9** — `:5000` → primary, `:5001` → standby (healthcheck на Patroni REST API)
- **Streaming replication** (`use_pg_rewind`, `use_slots`)
- **Автоматический failover** (TTL 30 с), **плановый switchover** (`patronictl switchover`)
- **Синхронная репликация** (strict, RPO=0): `synchronous_mode: on` + `synchronous_mode_strict: true` в `bootstrap.dcs`

### Ansible (v0.5) — IaC
- **`ansible/playbook.yml`** — декларативный «поднять кластер с нуля»
- **Роли:** `preflight` → `compose_etcd` → `perms` → `compose_all` → `patroni` → `seed` → `monitoring`
- **`make up`** → `ansible-playbook` (идемпотентно, `changed=0` при повторе)
- **`make reset`** → `ansible-playbook -e reset=true` (снести тома + etcd, поднять с нуля)
- **Структура:** `ansible/roles/<name>/tasks/main.yml` (стандарт Ansible)
- **Инвентарь:** `ansible/inventory/hosts.yml` (`localhost` для Docker, можно расширить на хосты)

### Точки входа
- **HAProxy primary** — `localhost:5000` (запись)
- **HAProxy standby** — `localhost:5001` (чтение)
- **PgBouncer** — `localhost:6432` → HAProxy → primary (transaction pooling)
- **Patroni REST API** — `localhost:8008` (pg1), `:8009` (pg2), `:8010` (pg3)

### Наблюдаемость (v0.4)
- **Prometheus + postgres_exporter + Grafana**
- **Alertmanager** (`:9093`) — 10 правил: `PostgresDown`, `ReplicaLagHigh`, `ConnectionsHigh`, `LongRunningTransaction`, `ManyLocks`, `LowCacheHitRatio`, `FrequentCheckpoints`, `DatabaseSizeGrowing`, `HighWalGeneration`, `AlertmanagerDown`
- **UI:** `:9093/#/alerts` (алерты), `:9090/rules` (правила), `:9090/alerts` (активные), `:3000` (Grafana)
- **Тест:** `docker stop` всех трёх нод → `PostgresDown` firing через 90 с → `docker start` → inactive

### Синхронная репликация (v0.4)
- **Режим strict** (финансы): RPO=0 всегда, **простой** при падении sync-реплики
- **Patroni выбирает** sync-реплику (`Sync Standby` в `ha-status`)
- **Тест:** `docker stop` обеих реплик → `timeout 5 psql insert` → timeout → `docker start` → запись идёт
- **Три режима** (off / on+false / on+true) — в `patroni.yml` с комментариями

### Бэкапы (v0.2, проверено на кластере в v0.4)
- **pgBackRest 2.60** на каждой ноде (образ `pg-lab/postgres:16-pgbackrest`)
- **LocalStack S3** + бакет `pgbackrest`
- **Full backup + WAL-архив** (`archive-push`)
- **PITR** (restore в отдельный том `pgdata_restore`, не поверх живого primary)
- **Тест:** `make backup-now` → `T0` → `drop table` → `sleep 120` → `pgbackrest info` (WAL есть) → `restore-to-point T0` → `start-restore-check` → `count = N` → `stop-restore-check`

### Seed
- **`bootstrap.post_bootstrap`** — SQL из `app/seed/init.sql` (один файл) накатывается **автоматически** при bootstrap (только на лидере, один раз)
- **`init.sql`** — создание `shop` + `\c shop` + схема + данные (один `psql`, `\c` работает для всего файла)
- Меняете SQL — меняется то, что накатывается при следующем `make reset`

### Makefile (v0.5 — Ansible + параллельный v0.4)
- **`make up`** / **`make reset`** — через **Ansible** (`ansible-playbook`)
- **`make ha-status`**, **`make psql`**, **`make backup-now`**, **`make restore-to-point`** — **Docker** (быстрые команды, Ansible избыточен)
- **`make v04-up`**, **`make v04-ha-status`**, **`make v04-reset`** — **v0.4** (Docker, без Ansible), через **`Makefile.v04`**
- **`PATRONI_CTL`** / **`LEADER`** — **ленивые** (`define` + `$(call ...)`), **не** при старте `make` — лидер может смениться
- **`psql`**, **`backup-now`**, **`verify-backup`**, **`ha-*`** — на **текущем лидере** (динамически)
- **`restore-to-point`** — **чистый** том (`docker rm -f` + `volume rm` + `chown` + `restore`)
- **`reset`** — через **Ansible** (`compose_etcd` → `perms` → `compose_all` → `patroni` → `seed` → `monitoring`)


## Этапы
- [x] v0.1: 1 нода, PgBouncer, мониторинг, нагрузка
- [x] v0.2: pgBackRest + LocalStack S3 + WAL-архив + PITR
- [x] v0.3: etcd + Patroni (3 ноды) + HAProxy + failover/switchover + seed через `post_bootstrap`
- [x] v0.4: Alertmanager + 10 алертов + sync replication (strict) + PITR на кластере
- [x] v0.5: Ansible-роль (поднять с нуля) + `make up` из IaC + идемпотентность
- [ ] v0.6: k8s (CloudNativePG/Zalando)

## Полезные команды диагностики

### HA-кластер
- `make ha-status` — Member/Role/State/TL/Lag (Leader + Replica + Sync Standby)
- `make ha-failover` — принудительный failover (аварийный)
- `make ha-switchover TO=pg2` — плановое переключение (`--leader` = текущий, `--candidate` = `TO`)
- `make ha-restart` — `patronictl restart pg-lab`
- `psql ...:5000 -c "select pg_is_in_recovery();"` → `f` (primary)
- `psql ...:5001 -c "select pg_is_in_recovery();"` → `t` (replica)

### Ansible (v0.5)
- `sudo apt install -y ansible`
- `make up` — `ansible-playbook playbook.yml` (идемпотентно)
- `make reset` — `ansible-playbook playbook.yml -e reset=true` (снести тома + etcd)
- `make ansible-syntax` — `--syntax-check` (проверка синтаксиса, без выполнения)
- **`--check`** — **dry-run** (не выполняет `command`/`shell`) — **не** используйте для Docker
- **`ansible-playbook -vvv`** — подробный вывод (для диагностики)

### Seed и БД
- Seed — автоматически при bootstrap (`post_bootstrap`). Для «накатить поверх» — `make reset` (снести тома) или ручной `psql -f`.
- `docker logs pg-lab-pg1 --tail=50 | grep post_bootstrap` — проверить, что seed применился

### Клиенты
- `make psql` — в контейнер **текущего лидера** (динамически)
- `make pgb` — через PgBouncer (`:6432`)
- `make load` — 60 с через PgBouncer → HAProxy → primary
- `make stats` — bloat/autovacuum
- `make verify` — контейнеры, размеры, топ медленных запросов (через HAProxy)

### Бэкапы / PITR
- `make backup-now` — stanza-create + check + full backup **на текущем лидере**
- `make verify-backup` — `info` + `check`
- `make restore-to-point T='YYYY-MM-DD HH:MM:SS'` — PITR в **чистый** том `pgdata_restore` (`docker rm -f` + `volume rm` + `chown` + `restore`)
- `make start-restore-check` / `make stop-restore-check` — проверочный инстанс на `5433` (`-D /home/postgres/pgdata/data`)
- **PITR-сценарий:** `backup-now` → `T0` → `drop table` → `sleep 120` → `pgbackrest info` (WAL есть) → `restore-to-point T0` → `start-restore-check` → `count = N` → `stop-restore-check`

### Алерты (v0.4)
- `curl -s http://localhost:9090/api/v1/rules | python3 -m json.tool | grep -E '"name"|"state"'` — 10 правил, inactive
- `curl -s http://localhost:9093/api/v2/status` — `status: ready`
- **Тест:** `docker stop` всех трёх → `sleep 90` → `curl :9090/api/v1/alerts` → `PostgresDown` → `docker start` → inactive
- **UI:** `:9093/#/alerts`, `:9090/rules`, `:9090/alerts`

### Параллельный v0.4 (Docker, без Ansible)
- `make v04-up` — `docker compose up -d` (как v0.4)
- `make v04-ha-status` — `patronictl list` (v0.4)
- `make v04-reset` — `down -v` + `volume rm` + `up etcd` + `etcdctl del` + `init-perms` + `up -d` (v0.4)
- `make v04-psql` — `psql` в лидера (v0.4)
- `make v04-backup-now` — full backup (v0.4)
- **`Makefile.v04`** — старый `Makefile` (v0.4), вызывается через `make -f Makefile.v04 <target>` (или обёртки `v04-*` в `Makefile`)

## Grafana
http://localhost:3000 (admin / admin)
Connections → Data Sources → Prometheus → URL `http://prometheus:9090` → Save & test
Dashboards → Import → ID 9628 → datasource Prometheus → Import

## Ключевые решения и trade-off

### Ansible (v0.5)
- **Ansible не заменяет Docker** — управляет им (`docker compose up -d` внутри ролей).
- **`make up` → `ansible-playbook`** — декларативно, идемпотентно, с проверками.
- **`roles/<name>/tasks/main.yml`** — стандарт Ansible (`main.yml` — главный, другие — через `include_tasks`).
- **`preflight` → `compose_etcd` → `perms` → `compose_all` → `patroni` → `seed` → `monitoring`** — порядок важен (`perms` до `up -d`, `etcd` до `patroni`).
- **`perms`** — `volume create` + `chown` **до** `up -d` (иначе `initdb: Permission denied` — `pgdata` от root).
- **`compose_etcd`** — `down -v`, `volume rm`, `up etcd`, `etcdctl del` (если `reset=true`).
- **`compose_all`** — `up -d` (всё, `pgdata` уже `postgres`).
- **`patroni`** — `until Leader` (120 с), **любая живая нода**.
- **`seed`** — `customers` на **лидере** (динамически), `until 1000` (60 с).
- **`monitoring`** — `uri` Prometheus `/api/v1/targets`, Alertmanager `/api/v2/status`.
- **`changed=0`** при повторе — `when` (`chown` только если не `postgres`, `etcd` только если не running, `del` только если ключи есть).
- **`changed=1`** — `compose_all` (Docker не даёт состояние) — честно нормально.
- **`backup`** — **удалён** из `up` (отдельная `make backup-now`), иначе `changed` каждый раз.

### Параллельный v0.4 (Docker)
- **`Makefile.v04`** — старый `Makefile` (v0.4), вызывается через `make -f Makefile.v04 <target>`.
- **Обёртки** `v04-*` в основном `Makefile` — `make v04-up`, `make v04-ha-status`.
- **Один стенд** (одни тома/контейнеры) — нельзя одновременно v0.4 и v0.5, переключаться (`make down` → `make v04-up`).

### HA (v0.3)
- **Patroni = PID 1** (`entrypoint: /bin/bash -c`, `command: exec patroni ...`), `user: postgres`. Entrypoint `postgres` **не участвует**.
- **Один путь в контейнере** (`/etc/patroni/patroni.yml`), **разные файлы снаружи**. `command` одинаковый, mount — разный.
- **`etcd3:`** (v3), не `etcd:` (v2). etcd 3.5 **удалил** v2.
- **`restapi.listen: 0.0.0.0:8008`** у всех трёх, наружу `8008`/`8009`/`8010`.
- **Лидер — кто первым захватил ключ в etcd** (CAS), не «pg1». `LEADER` динамический.
- **`init-perms`** — `chown postgres:postgres` на тома (`pg1data`/`pg2data`/`pg3data` + `pgdata_restore`).
- **Чистка etcd** (`etcdctl del --prefix /pg-lab/`) — если bootstrap «застрял».
- **`data_dir` пуст** для bootstrap.

### Seed (v0.3)
- **`bootstrap.post_bootstrap`** — **только на лидере**, **один раз** (не при restart/failover/switchover).
- **Все SQL-объекты — в `app/seed/init.sql`** (один файл, `\c shop` работает для всего).
- **Идемпотентность** (`IF NOT EXISTS`, `ON CONFLICT`) — страховка.
- **`chmod +x` в `setup`** — скрипт монтируется `:ro`, права сохраняются.

### Sync replication (v0.4)
- **Async** (off) — RPO > 0, максимальная доступность.
- **Sync + деградация** (on+false) — RPO=0 в норме, async в окне без sync (**большинство**).
- **Strict** (on+true) — RPO=0 всегда, **простой** при падении sync (**финансы**).
- **Patroni выбирает** sync-реплику (лучшую), **не** «фиксированную».

### Бэкапы (v0.2)
- **`repo1-s3-uri-style=path`** — LocalStack/MinIO не резолвят `<bucket>.host`.
- **`repo1-s3-endpoint=http://...`** — схема обязательна (иначе HTTPS, `[095]`).
- **`archive_timeout=60s`** — WAL архивируется не реже раза в минуту.
- **Restore в отдельный том** (`pgdata_restore`, `5433`) — **не** поверх живого primary.
- **`-u postgres` в `docker exec`** — pgBackRest запрещает root.
- **Проверочный контейнер монтирует `pgbackrest.conf`** — иначе `archive-get` не знает `pg1-path`.

### PITR (v0.4)
- **`T`** — **после** backup, **до** инцидента. **WAL до T** — **в** архиве (`pgbackrest info`).
- **`restore-to-point`** — **чистый** том (`docker rm -f` + `volume rm` + `chown` + `restore`).
- **`start-restore-check`** — `postgres -D /home/postgres/pgdata/data`, иначе `initdb` в дефолт.
- **Если `FATAL: recovery ended before target`** — WAL до `T` нет в архиве → `T` раньше или `backup-now` до drop.

### PgBouncer (v0.1)
- **Transaction pooling** — ломает `SET` на сессию, prepared statements, advisory locks.
- **PgBouncer → HAProxy** (`haproxy:5000`), не на ноду — при failover не перенастраивать.

## Типовые проблемы и фикс (v0.5)

| Симптом | Причина | Фикс |
|---|---|---|
| `docker: command not found` в Ansible | WSL-интеграция Docker Desktop выключена | Docker Desktop → Settings → Resources → WSL Integration → включить |
| `pull access denied for pg-lab/postgres` | образ удалён, `init-perms` до `build` | `make build` перед `make up`, или `init-perms: build` в Makefile |
| `port is already allocated` на 5432 | локальный PostgreSQL Windows | остановить службу или сменить порт на `55432` |
| `Can not find suitable configuration` | `etcd:` вместо `etcd3:` / CRLF / `command` на несуществующий файл | `etcd3:`; `sed -i 's/\r$//'`; `command: patroni /etc/patroni/patroni.yml` у всех |
| `initdb: Permission denied` | том принадлежит root | `perms` роль (`volume create` + `chown` **до** `up -d`); `make init-perms` |
| `waiting for leader to bootstrap` | `data_dir` не пуст / etcd «помнит» bootstrap | `make reset` (тома + etcd); `rm -rf /home/postgres/pgdata/data` |
| `docker exec requires at least 2 arguments` | `\n` в `shell` (`docker exec pg1\npsql`) | `shell: >` (folded) или `command: argv` (массив) |
| `seed FAILED` — `customers` нет | seed на `pg1` (replica), не на лидере | `seed` роль — лидер (динамически); `until customers` |
| HAProxy `Exited (1)`, `Missing LF on last line` | нет `\n` в конце `haproxy.cfg` | `printf '\n' >> config/haproxy/haproxy.cfg` |
| `connection refused` на 5000/5001 | HAProxy мёртв | `docker logs pg-lab-haproxy`, фикс конфига, restart |
| `database "shop" does not exist` | seed не применён / в `postgres`, а не в `shop` | `post_bootstrap` + `init.sql` (`\c shop`); `chmod +x` |
| `switchover --leader pg3`: `Member X is not the leader` | `--leader` — текущий, не цель | `--leader $(LEADER) --candidate $(TO)` |
| `patronictl` на `pg1` падает после failover | `pg1` остановлен | `PATRONI_CTL` (любая живая нода) |
| `PostgresDown` не firing | остановлена одна нода (HAProxy переключился) | остановить **все три** (`pg_up=0`) |
| `synchronous_standby_names` пуст | `edit-config` не применил / не в корень DCS | `bootstrap.dcs` (`synchronous_mode: on` + `strict: true`), `make reset` |
| Запись не встаёт при strict | остановлена одна реплика (sync ещё есть) | остановить **обе** реплики, `timeout 5 psql insert` |
| `[040] unable to restore ... contains files` | том `pgdata_restore` не удалён | `docker rm -f` + `volume rm` перед `restore` (в Makefile) |
| `[047] Permission denied` при restore | том `pgdata_restore` от root | `chown postgres:postgres` после `create` |
| `FATAL: recovery ended before target` | WAL до `T` нет в архиве | `make backup-now` **до** drop; `T` после backup, до drop; `sleep 120` |
| `database "shop" does not exist` на 5433 | `postgres` без `-D` (initdb в `/var/lib/postgresql/data`) | `postgres -D /home/postgres/pgdata/data` в `start-restore-check` |
| `changed=8` при повторе `make up` | `command`/`shell` всегда `changed` | `changed_when: false` / `when` (уже в ролях v0.5) |


### FAQ

<b>Q:</b> Как работает связка Patroni + etcd + HAProxy?

<b>R:</b> Как только мастер перестает обновлять ключ в etcd (истекает ttl), Patroni выбирает новую реплику лидером, а HAProxy перенаправляет на неё трафик.


<b>Q:</b> Что такое `split-brain`?

<b>R:</b> Это ситуация, когда в кластере с репликацией две или более ноды одновременно считают себя primary и принимают записи независимо друг от друга.
