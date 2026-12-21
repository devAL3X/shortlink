#!/usr/bin/env bash
# Этап 4: запретили нужное легитимное правило (app -> данные) — приложение ломается.
source demo/lib.sh

step "Исходное состояние: healthz 200"
wait_healthy; pass "healthz 200, все компоненты доступны"

step "Удаляем легитимное правило tier-app (app -> postgres/redis/rabbitmq)"
info "установленные соединения не рвутся мгновенно, поэтому api переподключается (restart)"
k delete networkpolicy tier-app --wait=true
k delete pod -l app=api --wait=false >/dev/null   # открытые соединения переживают смену правил — пересоздаём поды; новые без правила не проходят readiness
for _ in $(seq 1 60); do   # старые поды отвечают, пока завершаются
    [ "$(curl -sk -m 3 -o /dev/null -w '%{http_code}' "$BASE/healthz")" = 503 ] && break; sleep 1
done
expect_status 503 "healthz больше не 200 (postgres/redis/rabbitmq недоступны)" "$BASE/healthz"

step "Восстанавливаем правило"
kubectl apply -k deploy/k8s/app | grep tier-app
k delete pod -l app=api --wait=false >/dev/null
wait_healthy; pass "healthz 200 — приложение снова работает"

step "Только 80 и 443 наружу: обратиться к api в обход входа нельзя"
expect_fail "frontend:8080 с ноутбука не опубликован" curl -s -m 3 http://localhost:8080/hello
expect_fail "postgres с ноутбука не опубликован" bash -c "exec 3<>/dev/tcp/localhost/5432"
summary
