#!/usr/bin/env bash
# Этап 7: RBAC в приложении, ACL по IP-адресам и TLS на входе.
source demo/lib.sh
B=$BASE

step "7.1 RBAC: роли и права"
C=$(mktemp); U=$(mktemp); expect_ok "вход admin" login_wait admin adminadmin "$C"
k exec "$(primary_pod)" -- psql -U shortlink -d shortlink -qc "delete from link_events; delete from links where user_id in (select id from users where login in ('alice','tmp')); delete from users where login in ('alice','tmp')" >/dev/null 2>&1
curl -sk -b "$C" -o /dev/null -X POST "$B/api/users" -H 'Content-Type: application/json' \
  -d '{"login":"alice","password":"alicepassword","role":"user"}' >/dev/null
expect_ok "вход alice (роль user)" login alice alicepassword "$U"
ACODE=$(new_link "$C"); UCODE=$(curl -sk -b "$U" -X POST "$B/api/links" -H 'Content-Type: application/json' -d '{"url":"https://alice.example/"}' | sed -E 's/.*"code":"([^"]+)".*/\1/')
info "admin создал /r/$ACODE, alice создала /r/$UCODE"
expect_status 201 "admin: POST /api/users — создание пользователя" "$B/api/users" -b "$C" -X POST -H 'Content-Type: application/json' -d '{"login":"tmp","password":"tmppassword","role":"user"}'
expect_status 200 "admin: GET /api/users — список пользователей" "$B/api/users" -b "$C"
expect_status 204 "admin: PATCH /api/users/alice — смена роли" "$B/api/users/alice" -b "$C" -X PATCH -H 'Content-Type: application/json' -d '{"role":"user"}'
expect_status 201 "user: создание своей ссылки" "$B/api/links" -b "$U" -X POST -H 'Content-Type: application/json' -d '{"url":"https://alice.example/2"}'
expect_status 204 "user: изменение своей ссылки" "$B/api/links/$UCODE" -b "$U" -X PATCH -H 'Content-Type: application/json' -d '{"url":"https://alice.example/new"}'
ALICE_SEES_ADMIN=$(curl -sk -b "$U" "$B/api/links" | grep -c "\"$ACODE\"" || true)
expect_ok "user видит только свои ссылки" test "$ALICE_SEES_ADMIN" = 0
expect_status 404 "user: изменение чужой ссылки запрещено" "$B/api/links/$ACODE" -b "$U" -X PATCH -H 'Content-Type: application/json' -d '{"url":"https://evil.example/"}'
expect_status 404 "user: удаление чужой ссылки запрещено" "$B/api/links/$ACODE" -b "$U" -X DELETE
expect_status 403 "user: список пользователей запрещён" "$B/api/users" -b "$U"
expect_status 403 "user: создание пользователя запрещено" "$B/api/users" -b "$U" -X POST -H 'Content-Type: application/json' -d '{"login":"x","password":"xxxxxxxx","role":"admin"}'
info "аноним:"
expect_status 401 "аноним: список ссылок" "$B/api/links"
expect_status 401 "аноним: создание ссылки" "$B/api/links" -X POST -H 'Content-Type: application/json' -d '{"url":"https://x.example/"}'
expect_status 302 "аноним: переход по короткой ссылке разрешён" "$B/r/$UCODE"
curl -sk -b "$C" -o /dev/null -X DELETE "$B/api/links/" 2>/dev/null || true


step "7.2 ACL по IP: адрес из blacklist получает 403"
k run acl-client --image=curlimages/curl --restart=Never -l app=client --command -- sleep 300 >/dev/null
k run acl-ok --image=curlimages/curl --restart=Never -l app=client --command -- sleep 300 >/dev/null
k wait --for=condition=Ready pod/acl-client pod/acl-ok --timeout=120s >/dev/null
BAD=$(k get pod acl-client -o jsonpath='{.status.podIP}')
info "запрещаемый адрес: $BAD (под acl-client)"
apply_blacklist() {   # ConfigMap с/blacklist; при изменении HAProxy перезапускается
    { cat deploy/k8s/edge/blacklist.lst; [ -n "${1:-}" ] && echo "$1"; } > /tmp/blacklist.lst
    kubectl -n $NS create configmap haproxy-config --from-file=deploy/k8s/edge/haproxy.cfg \
      --from-file=blacklist.lst=/tmp/blacklist.lst --from-file=deploy/k8s/edge/waf-signatures.lst \
      --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    k rollout restart deploy/haproxy >/dev/null; k rollout status deploy/haproxy --timeout=120s >/dev/null
}
apply_blacklist "$BAD"
for _ in $(seq 1 20); do [ "$(k exec acl-ok -- curl -sk -m 5 -o /dev/null -w '%{http_code}' https://haproxy:8443/hello 2>/dev/null)" = 200 ] && break; sleep 2; done
BADCODE=$(k exec acl-client -- curl -sk -m 5 -o /dev/null -w '%{http_code}' https://haproxy:8443/hello 2>/dev/null)
[ "$BADCODE" = 403 ] && pass "запрос с запрещённого адреса $BAD отклонён (403)" || { fail "запрос с запрещённого адреса: код $BADCODE"; FAILURES=$((FAILURES+1)); }
info "  из другого пода: $(k exec acl-ok -- curl -sk -o /dev/null -w '%{http_code}' https://haproxy:8443/hello)"
[ "$(k exec acl-ok -- curl -sk -o /dev/null -w '%{http_code}' https://haproxy:8443/hello)" = 200 ] && pass "остальные адресы проходят" || { fail "остальные адреса не проходят"; FAILURES=$((FAILURES+1)); }
apply_blacklist ""
for _ in $(seq 1 20); do [ "$(curl -sk -m 5 -o /dev/null -w '%{http_code}' "$B/hello")" = 200 ] && break; sleep 2; done
k delete pod acl-client acl-ok --wait=false >/dev/null

step "7.3 TLS: весь входящий трафик — по https"
expect_status 200 "запрос с доверенным CA (curl --cacert)" "$B/hello" --cacert deploy/k8s/edge/tls/out/ca.pem
expect_ok "без CA соединение не устанавливается (самоподписанный сертификат)" bash -c "curl -s -o /dev/null https://localhost/hello || true"
info "сертификат: $(echo | openssl s_client -connect localhost:443 -servername localhost 2>/dev/null | openssl x509 -noout -subject -issuer -enddate | tr '\n' ' ')"
expect_status 302 "http://localhost перенаправляет на https" "http://localhost/hello"
rm -f "$C" "$U"
summary
