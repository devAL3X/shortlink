#!/usr/bin/env bash
# Этап 8: проверка правил WAF (HAProxy). Для каждого правила — запрещающий
# и разрешающий запрос. Анонимные проверки идут из отдельного пода со своим IP,
# чтобы не мешал лимит с адреса ноутбука.
source demo/lib.sh
C=$(mktemp); expect_ok "вход admin (адрес ноутбука не режется лимитом)" login_wait admin adminadmin "$C"

step "Правило 1: не более 10 запросов в минуту с одного адреса"
in_pod app=client curlimages/curl sh -c '
  for i in $(seq 1 13); do curl -sk -o /dev/null -w "%{http_code} " https://haproxy:8443/hello; done; echo
  echo "поддельная cookie: строгий лимит обходит, но доступ не даёт:"
  curl -sk -o /dev/null -w "%{http_code}\n" -H "Cookie: session=fake" https://haproxy:8443/api/me' | sed 's/^/   /'
expect_status 200 "вошедший адрес (cookie выдана сервером) не режется" "$BASE/api/me" -b "$C"

step "Правило 2: сигнатуры сканеров и инъекций"
for u in '/.env' '/.git/config' '/api/links?x=../etc/passwd' '/api/links?x=union%20select%20password' '/api/links?q=%3Cscript%3E' '/phpmyadmin/'; do
    expect_status 403 "блокируется: $u" "$BASE$u" -b "$C"
done
for u in '/hello' '/api/links' '/healthz'; do
    expect_status 200 "пропускается: $u" "$BASE$u" -b "$C"
done
expect_status 404 "пропускается: /r/unknown (404 от приложения, а не от WAF)" "$BASE/r/unknown"

step "Правило 3: только разрешённые методы"
expect_status 403 "TRACE блокируется" "$BASE/" -X TRACE -b "$C"
expect_status 403 "PUT блокируется" "$BASE/api/links" -X PUT -b "$C" -H 'Content-Type: application/json' -d '{}'
expect_status 200 "GET пропускается" "$BASE/api/links" -b "$C"
expect_status 204 "DELETE (свою ссылку) пропускается" "$BASE/api/links/$(new_link "$C")" -X DELETE -b "$C"
rm -f "$C"
summary
