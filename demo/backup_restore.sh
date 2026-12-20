#!/usr/bin/env bash
# Этап 5: резервное копирование и восстановление PostgreSQL (pg_dump / psql).
source demo/lib.sh

mkdir -p backups
FILE=backups/shortlink_$(date +%Y%m%d_%H%M%S).sql
step "Резервная копия master ($(primary_pod))"
C=$(mktemp); expect_ok "вход admin" login_wait admin adminadmin "$C"
N=$(pg_count); info "ссылок в БД: $N"
k exec "$(primary_pod)" -- pg_dump -U shortlink shortlink > "$FILE"
info "файл: $FILE ($(wc -l < "$FILE") строк)"

step "Повреждение: таблицы удалены"
psql_primary 'DROP TABLE link_events; DROP TABLE links; DROP TABLE users;' >/dev/null 2>&1
expect_status 401 "данные недоступны (таблица users удалена — сессия не подтверждается)" "$BASE/api/links" -b "$C"

step "Восстановление из копии"
k exec -i "$(primary_pod)" -- psql -U shortlink -d shortlink -q < "$FILE"
info "ссылок в БД: $(pg_count) (было $N)"
expect_ok "данные восстановлены" test "$(pg_count)" = "$N"
expect_ok "сеанс пользователя пережил восстановление" login admin adminadmin "$C"
expect_status 200 "приложение снова читает ссылки" "$BASE/api/links" -b "$C"
summary
