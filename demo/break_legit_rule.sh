#!/usr/bin/env bash
# Этап 4: запретили нужное легитимное правило (app -> данные) — приложение ломается.
source demo/lib.sh

step "Исходное состояние: healthz 200"
wait_healthy; pass "healthz 200, все компоненты доступны"

step "Удаляем легитимное правило tier-app (app -> postgres/redis/rabbitmq)"
info "установленные соединения не рвутся мгновенно, поэтому api переподключается (restart)"
k delete networkpolicy tier-app --wait=true
k rollout restart deploy/api >/dev/null   # уже открытые соединения переживают смену правил — переподключаемся
sleep 3
expect_status 503 "healthz больше не 200 (postgres/redis/rabbitmq недоступны)" "$BASE/healthz"

step "Восстанавливаем правило"
kubectl apply -k deploy/k8s/app | grep tier-app
k rollout restart deploy/api >/dev/null
wait_healthy; pass "healthz 200 — приложение снова работает"

step "Только 80 и 443 наружу: обратиться к api в обход входа нельзя"
expect_fail "frontend:8080 с ноутбука не опубликован" curl -s -m 3 http://localhost:8080/hello
expect_fail "postgres с ноутбука не опубликован" bash -c "exec 3<>/dev/tcp/localhost/5432"
summary
