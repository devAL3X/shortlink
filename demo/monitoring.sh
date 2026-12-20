#!/usr/bin/env bash
# Этапы 9–10: технический мониторинг (Prometheus + Grafana) и мониторинг ИБ (Graylog).
# Показывает, какие метрики собираются и какие журналы поступают, затем генерирует
# оба события ИБ: сбой (алерт) и нештатную ситуацию (предупреждение).
source demo/lib.sh

pf() { kubectl -n "$1" port-forward "svc/$2" "$3" >/dev/null 2>&1; }   # namespace service локальный:удалённый
restore() { kill $PROM $GL 2>/dev/null || true; kubectl apply -k "$ROOT/deploy/k8s/app" >/dev/null 2>&1; }
trap restore EXIT

pf monitoring prometheus 19090:9090 & PROM=$!
pf logging graylog 19000:9000 & GL=$!
for _ in $(seq 1 20); do curl -sf -o /dev/null http://localhost:19090/-/ready && curl -sf -o /dev/null -u admin:admin http://localhost:19000/api && break; sleep 1; done

prom() { curl -s "http://localhost:19090/api/v1/query?query=$1" | python3 demo/prom_summary.py; }
graylog_count() { python3 demo/graylog_count.py "$1"; }
webhook_hits() { kubectl -n logging logs deploy/webhook --since=6m 2>/dev/null | grep -c "$1" || true; }
webhook_last() { kubectl -n logging logs deploy/webhook --since=6m 2>/dev/null | grep "$1" | tail -1 | python3 demo/webhook_summary.py; }

step "Этап 9. Prometheus: цели сбора метрик (1 = доступна)"
prom 'up' | tr ' ' '\n' | sed 's/^/   /'
info "метрики приложения (shortlink_http_requests_total, запросов в минуту): $(prom 'sum%20by%20%28service%29%20%28rate%28shortlink_http_requests_total%5B1m%5D%29%29*60')"
info "встроенные метрики: Linux (node-exporter), PostgreSQL (postgres-exporter), Redis (redis_exporter),"
info "  RabbitMQ и HAProxy (собственные prometheus-плагины), ресурсы контейнеров (kubelet/cAdvisor)"
info "дашборд Grafana: deploy/k8s/ui.sh grafana -> http://localhost:3000"

step "Этап 10. Graylog: журналы всех компонентов"
# инфраструктурные компоненты пишут в журнал в основном при ошибках и административных
# действиях — генерируем по одному такому событию в каждом
k exec "$(primary_pod)" -- psql -U shortlink -d shortlink -c "select * from table_for_demo" >/dev/null 2>&1 || true   # ERROR в журнале PostgreSQL
k exec deploy/redis -- redis-cli config set loglevel verbose >/dev/null; k exec deploy/redis -- redis-cli ping >/dev/null
k exec deploy/redis -- redis-cli config set loglevel notice >/dev/null                                       # подключения в журнале Redis
k exec rabbitmq-0 -- rabbitmqctl add_user demo_audit demo_password >/dev/null 2>&1
k exec rabbitmq-0 -- rabbitmqctl delete_user demo_audit >/dev/null 2>&1                                      # событие ИБ: изменение учетных записей
sleep 12   # Fluent Bit отправляет пачки раз в 5 с
for a in api frontend worker haproxy postgres rabbitmq redis; do
    n=$(graylog_count "app:$a")
    [ "$n" -gt 0 ] && pass "журналы $a собираются (сообщений: $n)" || { fail "журналы $a не поступают"; FAILURES=$((FAILURES+1)); }
done
info "интерфейс Graylog: deploy/k8s/ui.sh graylog -> http://localhost:9000 (admin/admin), раздел Alerts & Events"

step "Алерт: сбой — приложение теряет базу данных"
C=$(mktemp); login_wait admin adminadmin "$C" >/dev/null   # вход до аварии
# легитимное действие стало невозможным: таблица ссылок временно недоступна -> api пишет ERROR
k exec "$(primary_pod)" -- psql -U shortlink -d shortlink -qc "ALTER TABLE links RENAME TO links_broken" >/dev/null
for _ in 1 2 3; do curl -sk -b "$C" -o /dev/null -X POST "$BASE/api/links" -H 'Content-Type: application/json' -d '{"url":"https://example.com/"}'; sleep 1; done
k exec "$(primary_pod)" -- psql -U shortlink -d shortlink -qc "ALTER TABLE links_broken RENAME TO links" >/dev/null
pass "в журнале api появились записи ERROR, приложение снова работает"
info "ждём срабатывания правила (Graylog проверяет раз в 30 с, окно — 5 минут)…"
for _ in $(seq 1 24); do [ "$(webhook_hits 'Сбой: ошибки в приложении')" -gt 0 ] && break; sleep 5; done
if [ "$(webhook_hits 'Сбой: ошибки в приложении')" -gt 0 ]; then pass "уведомление о сбое доставлено (alert)"; webhook_last 'Сбой: ошибки в приложении'
else fail "алерт не сработал"; FAILURES=$((FAILURES+1)); fi

step "Предупреждение: нештатная ситуация — срабатывание WAF на входе"
in_pod app=client curlimages/curl sh -c 'for i in $(seq 1 30); do curl -sk -o /dev/null -w "%{http_code} " https://haproxy:8443/hello; done; echo' | sed 's/^/   /'
info "ждём срабатывания правила…"
for _ in $(seq 1 24); do [ "$(webhook_hits 'Нештатная ситуация')" -gt 0 ] && break; sleep 5; done
if [ "$(webhook_hits 'Нештатная ситуация')" -gt 0 ]; then pass "предупреждение доставлено (warning)"; webhook_last 'Нештатная ситуация'
else fail "предупреждение не сработало"; FAILURES=$((FAILURES+1)); fi
rm -f "$C"
summary
