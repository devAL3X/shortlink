#!/usr/bin/env bash
# Этапы 2–3: сборка, деплой в kind и smoke-проверка минимального сценария:
#   hello-world, CRUD в PostgreSQL, кэш Redis, брокер RabbitMQ + worker.
source demo/lib.sh

step "Сборка и деплой (deploy/k8s/up.sh)"
deploy/k8s/up.sh | tail -1
expect_ok "все компоненты готовы" k rollout status deploy/api deploy/frontend deploy/haproxy deploy/worker sts/postgres sts/rabbitmq --timeout=180s

step "Hello world (этап 2)"
expect_ok "GET /hello" curl -sk "$BASE/hello" -f
info "$(curl -sk "$BASE/hello")"

step "Вход admin и CRUD в PostgreSQL (этап 3)"
C=$(mktemp); expect_ok "POST /api/login" login_wait admin adminadmin "$C"
CODE=$(new_link "$C")
info "создана ссылка: /r/$CODE"
expect_ok "INSERT виден в БД" test "$(pg_count)" -ge 1
expect_status 200 "GET /api/links (SELECT)" "$BASE/api/links" -b "$C"
expect_status 204 "PATCH /api/links/$CODE (UPDATE)" "$BASE/api/links/$CODE" -b "$C" -X PATCH -H 'Content-Type: application/json' -d '{"url":"https://www.hse.ru/"}'
X_CACHE=$(curl -sk -o /dev/null -D - "$BASE/r/$CODE" -b "$C" | grep -i '^x-cache' | tr -d '\r')
info "первый переход: 302, $X_CACHE (URL взят из PostgreSQL)"
X_CACHE=$(curl -sk -o /dev/null -D - "$BASE/r/$CODE" -b "$C" | grep -i '^x-cache' | tr -d '\r')
info "повторный переход: 302, $X_CACHE (URL взят из Redis)"
expect_ok "ключ link:$CODE появился в Redis" k exec deploy/redis -- redis-cli exists "link:$CODE"
expect_ok "UPDATE: целевой URL изменился в БД" test "$(psql_primary "select url from links where code='$CODE'")" = "https://www.hse.ru/"

step "Брокер RabbitMQ и worker (этап 3)"
sleep 3   # worker успевает обработать клики
info "очередь: $(k exec rabbitmq-0 -- rabbitmqctl list_queues name type messages consumers 2>/dev/null | tail -1)"
CLICKS=$(curl -sk -b "$C" "$BASE/api/links" | sed -E 's/.*"code":"'$CODE'","url":"[^"]*","clicks":([0-9]+).*/\1/')
expect_ok "worker посчитал клики (clicks=$CLICKS >= 2)" test "$CLICKS" -ge 2

step "DELETE и инвалидация кэша"
expect_status 204 "DELETE /api/links/$CODE" "$BASE/api/links/$CODE" -b "$C" -X DELETE
expect_status 404 "GET /r/$CODE — ссылка удалена" "$BASE/r/$CODE"
expect_ok "ключ исчез из Redis" test "$(k exec deploy/redis -- redis-cli exists "link:$CODE")" = 0
rm -f "$C"
summary
