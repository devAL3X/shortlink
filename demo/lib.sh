#!/usr/bin/env bash
# Общие функции демо-скриптов: доступ к кластеру kind и проверка ожиданий.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$(pwd)
NS=shortlink
BASE=${BASE:-https://localhost}   # вход через HAProxy (TLS, самоподписанный сертификат)

GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; BOLD='\033[1m'; OFF='\033[0m'

step() { echo -e "\n${CYAN}${BOLD}== $* ==${OFF}"; }
info() { echo -e "   $*"; }
pass() { echo -e "   ${GREEN}✔ $*${OFF}"; }
fail() { echo -e "   ${RED}✘ $*${OFF}"; }
note() { echo -e "   ${YELLOW}› $*${OFF}"; }

# expect_ok "описание" cmd...  — команда обязана завершиться успехом
expect_ok() {
    local desc=$1; shift
    if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; FAILURES=$((FAILURES+1)); fi
}

# expect_fail "описание" cmd... — команда обязана завершиться ошибкой (запрещённое действие)
expect_fail() {
    local desc=$1; shift
    if "$@" >/dev/null 2>&1; then fail "$desc (соединение прошло, а не должно было)"; FAILURES=$((FAILURES+1))
    else pass "$desc (отклонено, как и ожидалось)"; fi
}

# expect_status ОЖИДАЕМЫЙ_КОД "описание" url [доп. аргументы curl] — проверка HTTP-кода ответа
expect_status() {
    local want=$1 desc=$2 url=$3; shift 3
    local got
    got=$(curl -sk -o /dev/null -w '%{http_code}' "$@" "$url" || true)
    if [ "$got" = "$want" ]; then pass "$desc ($got)"; else fail "$desc (получен $got, ожидается $want)"; FAILURES=$((FAILURES+1)); fi
}

# expect_5xx "описание" url [аргументы curl] — серверная ошибка (код 5xx)
expect_5xx() {
    local desc=$1 url=$2; shift 2
    local got
    got=$(curl -sk -o /dev/null -w '%{http_code}' "$@" "$url" || true)
    case "$got" in 5*) pass "$desc ($got)";; *) fail "$desc (получен $got, ожидается 5xx)"; FAILURES=$((FAILURES+1));; esac
}

k() { kubectl -n "$NS" "$@"; }

# tcp pod-тесты: nc host port — 0, если соединение установлено
tcp_check() { nc -z -w 3 "$1" "$2"; }

# in_pod "метки" image cmd... — одноразовый под, печатает его вывод
# (поды демо помечены app=client — их сеть разрешает NetworkPolicy allow-clients)
in_pod() {
    local labels=$1 image=$2; shift 2
    local name=client-$RANDOM
    k run "$name" --restart=Never --image="$image" -l "$labels" --command -- "$@" >/dev/null
    k wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$name" --timeout=120s >/dev/null 2>&1 \
        || k wait --for=condition=Failed "pod/$name" --timeout=30s >/dev/null 2>&1 || true
    k logs "$name" 2>&1
    k delete pod "$name" --wait=false >/dev/null
}

# login логин пароль файл-cookie — вход; возвращает 0 при успехе
login() { curl -sk -c "$3" -o /dev/null -X POST "$BASE/api/login" -H 'Content-Type: application/json' -d "{\"login\":\"$1\",\"password\":\"$2\"}"; }

# login_wait — вход с ожиданием окна rate-limit (не более 10 анонимных запросов в минуту с адреса)
login_wait() {
    local try
    for try in 1 2 3; do
        if login "$1" "$2" "$3"; then return 0; fi
        note "ждём минуту: сработал rate-limit HAProxy"; sleep 62
    done
    return 1
}

# primary_pod — имя пода, который сейчас master PostgreSQL (по selector'у сервиса postgres-primary)
primary_pod() { kubectl -n "$NS" get endpointslices -l kubernetes.io/service-name=postgres-primary -o jsonpath='{.items[0].endpoints[0].targetRef.name}'; }
psql_primary() { k exec "$(primary_pod)" -- psql -U shortlink -d shortlink -tAc "$1"; }
pg_count() { psql_primary 'select count(*) from links' | tr -d '[:space:]'; }

wait_healthy() { # ждём HTTP 200 от /healthz
    for _ in $(seq 1 60); do
        if curl -sk -o /dev/null -w '%{http_code}' "$BASE/healthz" | grep -q '^200$'; then return 0; fi
        sleep 2
    done
    return 1
}

# new_link файл-cookie — создаёт ссылку и печатает её код
new_link() { curl -sk -b "$1" -X POST "$BASE/api/links" -H 'Content-Type: application/json' -d "{\"url\":\"https://example.com/$RANDOM\"}" | sed -E 's/.*"code":"([^"]+)".*/\1/'; }

summary() {
    echo -e ""
    if [ "${FAILURES:-0}" -eq 0 ]; then
        echo -e "${GREEN}${BOLD}ИТОГ: все проверки пройдены${OFF}"
    else
        echo -e "${RED}${BOLD}ИТОГ: ошибок — $FAILURES${OFF}"
        exit 1
    fi
}

FAILURES=0

# в начале демо: дождаться, пока после деплоя вход и приложение готовы принимать запросы
wait_healthy >/dev/null 2>&1 || true

# WAF режет анонимные запросы с одного адреса (10 в минуту). Если адрес ноутбука уже
# под лимитом — например, перед демо открывали интерфейс, — ждём, пока окно очистится.
wait_gate() {
    local i
    for i in 1 2; do
        [ "$(curl -sk -m 5 -o /dev/null -w '%{http_code}' "$BASE/healthz" || true)" = 429 ] || return 0
        note "адрес ноутбука под rate-limit WAF — ждём минуту"; sleep 62
    done
}
wait_gate
