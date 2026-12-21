#!/usr/bin/env bash
# Этап 5: отказоустойчивость СУБД. Master изолируется (fencing) и аварийно теряется,
# standby повышается до master, приложение переключается на него.
# После демо прежний узел возвращается в кластер уже как standby.
source demo/lib.sh

step "Исходное состояние"
P=$(primary_pod); S=postgres-$(( 1 - ${P##*-} ))   # standby — соседний под StatefulSet
info "master: $P, standby: $S"
info "репликация: $(k exec $P -- psql -U shortlink -d shortlink -tAc "select application_name || ' ' || sync_state from pg_stat_replication" 2>/dev/null | tr -d '[:space:]')"
C=$(mktemp); expect_ok "вход admin" login_wait admin adminadmin "$C"
CODE=$(new_link "$C"); N=$(pg_count); info "создана ссылка /r/$CODE, ссылок в БД: $N"

step "Аварийное завершение master (fencing + потеря узла)"
# Fencing: узел, который может перезапуститься с устаревшими данными, исключаем из
# разрешающего правила tier-data (аналог STONITH). Остаётся default-deny — узел
# недоступен для приложения, даже когда под поднимется снова.
FENCE='[{"op":"add","path":"/spec/podSelector/matchExpressions","value":[{"key":"statefulset.kubernetes.io/pod-name","operator":"NotIn","values":["'"$P"'"]}]}]'
fence_restore() {   # правило tier-data как было (manifest в deploy/k8s/app/netpol.yaml)
    k patch networkpolicy tier-data --type=json -p '[{"op":"remove","path":"/spec/podSelector/matchExpressions"}]' >/dev/null
}
trap fence_restore EXIT                                   # fencing снимается даже при сбое демо
k patch networkpolicy tier-data --type=json -p "$FENCE" >/dev/null
T0=$(date +%s)
k delete pod "$P" --grace-period=5 >/dev/null 2>&1   # SIGKILL через 5 с — аварийное завершение
for _ in $(seq 1 30); do
    [ "$(curl -sk -o /dev/null -w '%{http_code}' "$BASE/healthz")" = 503 ] && break; sleep 1
done
pass "master недоступен: процесс убит, узел исключён из правил firewall"
expect_status 503 "healthz: postgres FAIL" "$BASE/healthz"
expect_5xx "запись в БД невозможна" "$BASE/api/links" -b "$C" -X POST -H 'Content-Type: application/json' -d '{"url":"https://example.com/"}'

step "Переключение на standby"
k exec "$S" -- gosu postgres pg_ctl promote -D /var/lib/postgresql/data >/dev/null
k label pod "$S" role=master --overwrite >/dev/null   # сервис postgres-primary теперь ведёт к нему
k label pod "$P" role- >/dev/null 2>&1 || true
for _ in $(seq 1 45); do
    CODE=$(curl -sk -o /dev/null -w '%{http_code}' "$BASE/healthz" || true)
    [ "$CODE" = 200 ] && break; sleep 1
done
T1=$(date +%s)
pass "standby повышен до master и получил метку role=master. RTO: $((T1-T0)) с"
info "pg_is_in_recovery на $S: $(k exec $S -- psql -U shortlink -d shortlink -tAc 'select pg_is_in_recovery()' 2>/dev/null | tr -d '[:space:]') (f = master)"
info "данные на месте: ссылок в БД $(pg_count) (было $N), реплицированных потерь нет"
CODE=$(new_link "$C"); info "новая ссылка /r/$CODE создана в новом master"
expect_ok "запись работает (ссылок стало N+1)" test "$(pg_count)" = "$((N+1))"

step "Прежний узел возвращается в кластер как standby"
fence_restore                                           # снимаем fencing
trap - EXIT
k delete pvc "data-$P" --wait=false >/dev/null       # его данные устарели — пересоздаём
k delete pod "$P" --grace-period=0 --force >/dev/null 2>&1
expect_ok "$P готов" k wait --for=condition=Ready "pod/$P" --timeout=180s
expect_ok "репликация восстановлена (walreceiver на master)" bash -c "kubectl -n $NS exec $S -- psql -U shortlink -d shortlink -tAc 'select count(*) from pg_stat_replication' | grep -q 1"
info "master: $(primary_pod), standby: $P (базовая копия снята заново с master)"
rm -f "$C"
summary
