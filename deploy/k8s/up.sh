#!/usr/bin/env bash
# Подъём стенда в kind: кластер, сборка образов, применение манифестов.
# Повторный запуск безопасен: обновляет только изменённое.
set -euo pipefail
cd "$(dirname "$0")/../.."
NAME=shortlink

kind get clusters | grep -qx "$NAME" || kind create cluster --name "$NAME" --config deploy/k8s/kind-config.yaml

for s in api frontend worker; do
  echo "сборка shortlink/$s"; docker build -q --build-arg SERVICE=$s -t "shortlink/$s:local" . >/dev/null
done
kind load docker-image shortlink/{api,frontend,worker}:local --name "$NAME" >/dev/null

kubectl apply -f deploy/k8s/app/namespace.yaml
# конфиги, которые удобнее держать обычными файлами (SQL-схема, конфиг HAProxy)
kubectl -n $NAME create configmap pg-initdb --from-file=migrations \
  --dry-run=client -o yaml | kubectl apply -f -
# при изменении конфига HAProxy его под нужно перезапустить — сравниваем контрольную сумму
SUM=$(cat deploy/k8s/edge/haproxy.cfg deploy/k8s/edge/blacklist.lst deploy/k8s/edge/waf-signatures.lst | sha256sum)
PREV=$(kubectl -n $NAME get configmap haproxy-config -o jsonpath='{.metadata.annotations.checksum}' 2>/dev/null || true)
kubectl -n $NAME create configmap haproxy-config \
  --from-file=deploy/k8s/edge/haproxy.cfg --from-file=deploy/k8s/edge/blacklist.lst \
  --from-file=deploy/k8s/edge/waf-signatures.lst --dry-run=client -o yaml \
  | sed "/^  name: haproxy-config$/a\  annotations:\n    checksum: $SUM" | kubectl apply -f -
[ "$PREV" != "$SUM" ] && kubectl -n $NAME rollout restart deploy/haproxy
[ -f deploy/k8s/edge/tls/out/tls.pem+key ] || deploy/k8s/edge/tls/gen-certs.sh

for dir in app edge monitoring logging; do
  [ -d deploy/k8s/$dir ] && kubectl apply -k deploy/k8s/$dir
done
kubectl -n $NAME rollout status deploy/haproxy --timeout=180s
echo "готово: https://localhost  (самоподписанный сертификат, CA — deploy/k8s/edge/tls/out/ca.pem)"
