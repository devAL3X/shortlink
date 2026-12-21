#!/usr/bin/env bash
# Этап 5: отказоустойчивость брокера. Очередь link.clicked — quorum на 3 узлах:
# при потере одного узла публикация и потребление продолжаются.
source demo/lib.sh

cluster() { k exec rabbitmq-0 -- rabbitmqctl cluster_status 2>/dev/null | sed -n '/Running Nodes/,/Versions/p' | grep -c 'rabbit@rabbitmq-[0-9]'; }
members() { k exec rabbitmq-0 -- rabbitmqctl list_queues name members 2>/dev/null | tail -1 | grep -o 'rabbitmq-[0-9]' | sort | tr '\n' ' '; }
clicks() { curl -sk -o /dev/null "$BASE/r/$CODE" -b "$C"; }

step "Кластер RabbitMQ"
info "узлов в кластере: $(cluster)"
C=$(mktemp); expect_ok "вход admin" login_wait admin adminadmin "$C"
CODE=$(new_link "$C"); info "создана ссылка /r/$CODE"

step "Узел rabbitmq-2 аварийно завершает работу"
k delete pod rabbitmq-2 --grace-period=5 >/dev/null
info "члены quorum-очереди link.clicked: $(members)"
for _ in $(seq 1 45); do [ "$(cluster)" = 2 ] && break; sleep 2; done   # нода признаётся отказавшей не сразу
info "узлов в кластере: $(cluster)"

step "Поток событий живёт"
for _ in $(seq 1 10); do clicks; done
sleep 3
C1=$(curl -sk -b "$C" "$BASE/api/links" | sed -E 's/.*"code":"'$CODE'","url":"[^"]*","clicks":([0-9]+).*/\1/')
for _ in $(seq 1 10); do clicks; done
sleep 3
C2=$(curl -sk -b "$C" "$BASE/api/links" | sed -E 's/.*"code":"'$CODE'","url":"[^"]*","clicks":([0-9]+).*/\1/')
info "кликов после отказа узла: $C1, ещё 10 переходов: $C2"
expect_ok "worker продолжает обрабатывать очередь (10 событий доставлены)" test "$((C2-C1))" = 10
info "переподключение клиента: $(k logs deploy/api --since=2m 2>/dev/null | grep -c 'rabbit connected') соединений"

step "Узел возвращается"
expect_ok "rabbitmq-2 снова в кластере" bash -c "kubectl -n $NS exec rabbitmq-0 -- rabbitmqctl cluster_status 2>/dev/null | grep -q rabbit@rabbitmq-2"
info "узлов в кластере: $(cluster)"
info "члены quorum-очереди: $(members)"
rm -f "$C"
summary
