#!/usr/bin/env bash
# Выпуск TLS-сертификата для входа (HAProxy) и загрузка его в Secret shortlink-tls.
# Свой учебный CA; замена/отзыв — docs/tls.md. Файлы out/ в git не попадают.
set -euo pipefail
cd "$(dirname "$0")"
DAYS=${1:-90}   # срок действия сертификата, дней

openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout out/ca-key.pem -out out/ca.pem \
  -subj "/CN=shortlink local CA" >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -keyout out/tls-key.pem -out out/tls.csr \
  -subj "/CN=localhost" >/dev/null 2>&1
openssl x509 -req -in out/tls.csr -CA out/ca.pem -CAkey out/ca-key.pem -CAcreateserial \
  -days "$DAYS" -out out/tls.pem \
  -extfile <(printf "subjectAltName=DNS:localhost,DNS:*.localhost\nbasicConstraints=CA:FALSE") >/dev/null 2>&1
cat out/tls.pem out/tls-key.pem > out/tls.pem+key   # формат, который ждёт HAProxy

kubectl -n shortlink create secret generic shortlink-tls \
  --from-file=tls.pem=out/tls.pem+key --from-file=ca.pem=out/ca.pem \
  --dry-run=client -o yaml | kubectl apply -f -
echo "сертификат выдан на $DAYS дней: $(openssl x509 -in out/tls.pem -noout -enddate)"
