# shortlink

Учебный проект курса «Безопасность высоконагруженных систем» (НИУ ВШЭ): микросервисный сокращатель ссылок на Go 1.27. Стенд разворачивается в Kubernetes (kind) одним скриптом и закрывает все десять этапов курса; каждое требование подтверждается демо-скриптом с проверками «прошло / не прошло».

## Архитектура

```mermaid
graph LR
    U["Браузер"] -->|"https :443"| HA["HAProxy<br/>TLS, ACL, WAF, балансировка"]
    HA --> FE["frontend ×2<br/>UI + reverse proxy"]
    FE --> API["api ×2<br/>REST, редиректы, RBAC"]
    API --> PG[("PostgreSQL ×2<br/>primary + standby")]
    API --> RDS[("Redis<br/>кэш ссылок, сессии")]
    API -->|"link.clicked"| RMQ[["RabbitMQ ×3<br/>quorum-очередь"]]
    RMQ --> WK["worker<br/>счётчик кликов"]
    WK --> PG
```

Поток клика: `GET /r/{code}` → api отдаёт 302 (URL из Redis, при промахе из PostgreSQL; заголовок `X-Cache` показывает источник) и публикует событие `link.clicked` → worker обновляет счётчик и пишет `link_events`. Редирект не ждёт записи в базу.

| Компонент | Назначение |
|---|---|
| haproxy (+coraza) | Единственная точка входа: TLS, редирект с 80, ACL по IP, лимит WAF, round-robin на поды frontend. Sidecar coraza — движок WAF с OWASP CRS, подключён по SPOE |
| frontend | Отдаёт встроенный UI, проксирует `/api/*`, `/r/*`, `/healthz` на api |
| api | REST: ссылки, вход, пользователи; `GET /healthz` проверяет postgres, redis, rabbitmq; `GET /metrics` |
| worker | Консьюмер очереди `link.clicked` |
| postgres | Primary и standby (streaming-репликация, слот `replica_1`). Сервис `postgres-primary` указывает на под с меткой `role=master` |
| redis | Кэш редиректов `link:<code>` (TTL 5 мин) и сессии (TTL 8 ч) |
| rabbitmq | Кластер из 3 узлов, quorum-очередь, `pause_minority` |
| monitoring | Prometheus, Grafana (дашборд настраивается сам), node-, postgres-, redis-exporter |
| logging | Fluent Bit → Graylog → OpenSearch (+ MongoDB), webhook для уведомлений |

## Быстрый старт

Нужны `docker`, `kind`, `kubectl`, `python3`, `openssl`; порты 80 и 443 свободны.

```bash
make reset                            # kind-кластер + сборка образов + деплой (~5 минут)
deploy/k8s/logging/graylog-setup.sh   # приёмник GELF, уведомление и два правила в Graylog
```

Откройте [https://localhost](https://localhost) — сертификат самоподписанный, CA лежит в `deploy/k8s/edge/tls/out/ca.pem`. Вход: `admin` / `adminadmin`. Интерфейсы наружу не опубликованы:

```bash
deploy/k8s/ui.sh grafana     # http://localhost:3000  (admin / admin)
deploy/k8s/ui.sh graylog     # http://localhost:9000  (admin / admin), Alerts & Events
deploy/k8s/ui.sh prometheus
deploy/k8s/ui.sh rabbitmq    # management UI (app / app)
```

Что делает `deploy/k8s/up.sh`: создаёт kind-кластер (одна нода, наружу только 80 и 443), поднимает `vm.max_map_count` для OpenSearch, собирает образы `shortlink/{api,frontend,worker,coraza}:local` и загружает их в kind, создаёт ConfigMap `pg-initdb` из `migrations/` и `haproxy-config` из `deploy/k8s/edge/`, выпускает сертификат в Secret `shortlink-tls`, применяет `kubectl apply -k` для `app`, `edge`, `monitoring`, `logging` и ждёт готовности. Повторный запуск обновляет только изменившееся (конфиг HAProxy — по контрольной сумме, образы — по аннотации `checksum/image`).

Остальное: `make up / down / reset / test`. Если менялись правила Graylog или уведомление — повторить `graylog-setup.sh`.

## Демо-сценарии

Все скрипты в `demo/` печатают список проверок и итог.

| Этап | Скрипт | Что доказывает |
|---|---|---|
| 2–3 | `run.sh` | Деплой, `/hello`, CRUD в PostgreSQL, кэш Redis (`X-Cache: MISS` → `HIT`), очередь и worker |
| 4 | `netcheck.sh` | Матрица NetworkPolicy: разрешённые пути проходят, запрещённые — нет; наружу только 80 и 443 |
| 4 | `break_legit_rule.sh` | Без правила app → данные `/healthz` отдаёт 503; возврат правила восстанавливает сервис |
| 5 | `db_failover.sh` | Fencing и потеря master, promote standby, RTO в секундах, возврат старого узла как standby |
| 5 | `broker_failover.sh` | Отказ узла RabbitMQ не прерывает поток событий |
| 5 | `backup_restore.sh` | `pg_dump` → `DROP TABLE` → восстановление |
| 6 | `load_test.sh` | 10 подов k6 × 20 VU; RPS, p95, распределение по подам frontend |
| 7 | `rbac_acl_tls.sh` | Роли, ACL по IP (403), TLS и редирект с http |
| 8 | `waf_test.sh` | Лимит, блокировки Coraza + OWASP CRS (путь, параметры, тело) — для каждого правила блокирующий и пропускающий запрос |
| 9–10 | `monitoring.sh` | Цели Prometheus, метрики приложения, журналы 7 компонентов в Graylog, алерт и предупреждение |

## Сегментация сети (этап 4)

Сегменты — метки `tier`: `edge` (frontend), `app` (api, worker), `data` (postgres, redis, rabbitmq). Политика `default-deny` закрывает всё; разрешают только правила в `deploy/k8s/app/netpol.yaml` и `deploy/k8s/edge/haproxy.yaml`:

| Откуда | Куда | Порт |
|---|---|---|
| HAProxy | frontend | 8080 |
| frontend | api | 8080 |
| api, worker | postgres, redis, rabbitmq | 5432, 6379, 5672 |
| postgres (standby) | postgres (master) | 5432 — репликация |
| rabbitmq | rabbitmq | все — обмен внутри кластера |
| monitoring | все поды | метрики |
| тестовые клиенты (`app=client`) | HAProxy, frontend | 8443, 8080 |
| все | kube-dns | 53 |

Репликация разрешена только роли `replicator` (`pg-hba.conf`), наружу из кластера не ходит ничего.

## Безопасность (этапы 7–8)

- **RBAC:** роли `admin` и `user`. Пароли — bcrypt, сессия — случайный токен в Redis, cookie `HttpOnly; Secure; SameSite=Lax`. User видит и меняет только свои ссылки, управление пользователями — только admin, анониму доступны `/r/` и `/healthz`. Защита от CSRF: проверка `Origin` и JSON-тело у изменяющих запросов.
- **ACL:** список адресов `deploy/k8s/edge/blacklist.lst` → 403.
- **TLS:** терминируется на HAProxy, порт 80 перенаправляет на https. Отзыв и замена — [docs/tls.md](docs/tls.md).
- **WAF:** лимит 10 запросов в минуту на адрес; движок Coraza + OWASP Core Rule Set (SQLi, XSS, path traversal, сканеры — в пути, параметрах, заголовках и теле); разрешённые методы. Правила и процедура проверки — [docs/waf.md](docs/waf.md).
- **Мониторинг ИБ:** Graylog считает события в журналах за 5 минут: `ERROR` в api/worker — сбой (уведомление-алерт), больше 5 ответов 403/429 от HAProxy — предупреждение.

Пароли и ключи лежат в манифестах открыто: стенд локальный и учебный. В проде — External Secrets или Vault, несколько узлов, mTLS между сервисами и автоматический failover. Подробно о надёжности и её параметрах — [docs/reliability.md](docs/reliability.md).

## Структура репозитория

```
cmd/{api,frontend,worker}/    точки входа сервисов
internal/
  api/      HTTP-обработчики, маршруты, CSRF-проверка
  auth/     пользователи, сессии, проверка ролей
  links/    бизнес-логика ссылок
  store/    PostgreSQL
  cache/    Redis
  events/   RabbitMQ
  metrics/  метрики Prometheus
  web/      встроенный UI
migrations/                   схема БД: links, link_events, роль репликации, users
deploy/k8s/
  up.sh, ui.sh, kind-config.yaml
  app/         сервисы приложения, данные, Secret, ConfigMap, NetworkPolicy
  edge/        HAProxy: конфиг, ACL, SPOE; coraza/: образ движка WAF с OWASP CRS; выпуск сертификата
  monitoring/  Prometheus, экспортеры, Grafana (генерируется build_grafana.py)
  logging/     Graylog, OpenSearch, MongoDB, Fluent Bit, graylog-setup.sh
  k6/          нагрузочный скрипт и Job
demo/                         демо-скрипты этапов
docs/                         tls.md, waf.md, reliability.md
Dockerfile                    три сервиса через build-arg SERVICE
```

## Соответствие этапам

| Этап | Где в проекте |
|---|---|
| 1. Каркас, контейнеризация | один модуль, `Dockerfile`, непривилегированный пользователь |
| 2. REST + база данных | `cmd/api`, `internal/api`, `internal/store`, `migrations/` |
| 3. Кэш и асинхронная обработка | `internal/cache`, `internal/events`, `cmd/worker` |
| 4. Сегментация сети | `deploy/k8s/app/netpol.yaml`, `demo/netcheck.sh` |
| 5. Отказоустойчивость, бэкапы | репликация PostgreSQL, кластер RabbitMQ, `demo/db_failover.sh`, `demo/broker_failover.sh`, `demo/backup_restore.sh` |
| 6. Балансировка, нагрузка | HAProxy, frontend ×2, api ×2, `deploy/k8s/k6/`, `demo/load_test.sh` |
| 7. RBAC, ACL, TLS | `internal/auth`, `blacklist.lst`, `deploy/k8s/edge/tls/`, `demo/rbac_acl_tls.sh` |
| 8. WAF | `deploy/k8s/edge/haproxy.cfg`, `deploy/k8s/edge/coraza/`, `demo/waf_test.sh` |
| 9. Prometheus + Grafana | `internal/metrics`, `deploy/k8s/monitoring/` |
| 10. Мониторинг ИБ | `deploy/k8s/logging/`, `demo/monitoring.sh` |
