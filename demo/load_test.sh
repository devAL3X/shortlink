#!/usr/bin/env bash
# Этап 6: балансировка и нагрузочное тестирование. 10 подов k6 по 20 VU (200 пользователей)
# 30 секунд ходят по короткой ссылке через HAProxy, который распределяет запросы
# между подами frontend (а Kubernetes Service — между подами api).
source demo/lib.sh

haproxy_stat() {   # сервер, всего запросов, 2xx, 3xx, 4xx, 5xx — накопительные счётчики HAProxy
    k exec deploy/haproxy -- sh -c 'echo "show stat" | nc -w 2 127.0.0.1 9999' 2>/dev/null \
      | awk -F, 'NR==1{for(i=1;i<=NF;i++)h[$i]=i} $2 ~ /^web-[0-9]$/ {print $2, $h["req_tot"], $h["hrsp_2xx"], $h["hrsp_3xx"], $h["hrsp_4xx"], $h["hrsp_5xx"]}'
}

step "Подготовка"
C=$(mktemp); expect_ok "вход admin" login_wait admin adminadmin "$C"
CODE=$(new_link "$C"); info "ссылка для нагрузки: /r/$CODE"
case "$CODE" in *[!A-Za-z0-9]*) fail "не удалось создать ссылку: $CODE"; summary;; esac
info "frontend: $(k get pods -l app=frontend --no-headers | awk '{print $1}' | tr '\n' ' ')"
info "api:      $(k get pods -l app=api --no-headers | awk '{print $1}' | tr '\n' ' ')"
BEFORE=$(haproxy_stat)

step "Нагрузка: 10 подов k6 × 20 VU, 30 с"
JOB=k6-$(date +%s)   # имя Job неизменяемо — каждый запуск под новым именем
kubectl -n $NS create configmap k6-script --from-file=load.js=deploy/k8s/k6/load.js --dry-run=client -o yaml | kubectl apply -f - >/dev/null
sed -e "s/CODE_PLACEHOLDER/$CODE/" -e "s/name: k6$/name: $JOB/" deploy/k8s/k6/job.yaml | kubectl apply -f - >/dev/null
k wait --for=condition=Complete job/$JOB --timeout=300s >/dev/null && pass "нагрузка завершена без ошибок" || fail "часть подов k6 завершилась с ошибкой"

step "Результаты"
for pod in $(k get pods -l job-name=$JOB -o name); do k logs ${pod#pod/} 2>/dev/null; done \
  | grep -E '^\s+http_req' | python3 demo/k6_summary.py

step "Балансировка между подами (прирост за время нагрузки)"
AFTER=$(haproxy_stat)
paste <(echo "$BEFORE") <(echo "$AFTER") | awk '{printf "   HAProxy -> %-8s запросов: %-7s 2xx: %-6s 3xx: %-7s 4xx: %-5s 5xx: %s\n", $1, $7-$2, $8-$3, $9-$4, $10-$5, $11-$6}'
for p in $(k get pods -l app=api -o name); do
    info "  ${p#pod/}: $(k logs ${p#pod/} --since=120s 2>/dev/null | grep -c "path=/r/$CODE" || true) переходов"
done
k delete job $JOB --wait=false >/dev/null
rm -f "$C"
summary
