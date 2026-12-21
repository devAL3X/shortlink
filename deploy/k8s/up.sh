#!/usr/bin/env bash
# Подъём стенда в kind: кластер, сборка образов, применение манифестов.
# Повторный запуск безопасен: обновляет только изменённое.
set -euo pipefail
cd "$(dirname "$0")/../.."
NAME=shortlink

kind get clusters | grep -qx "$NAME" || kind create cluster --name "$NAME" --config deploy/k8s/kind-config.yaml

# OpenSearch (хранение логов) требует большого числа mmap-областей на узле
docker exec "$NAME-control-plane" sysctl -w vm.max_map_count=262144 >/dev/null

for s in api frontend worker; do
  echo "сборка shortlink/$s"; docker build -q --build-arg SERVICE=$s -t "shortlink/$s:local" . >/dev/null
done
echo "сборка shortlink/coraza"; docker build -q -t shortlink/coraza:local deploy/k8s/edge/coraza >/dev/null
# образы стенд берёт из кэша docker ноутбука, а не тянет с Docker Hub: узел kind
# качает 20 образов по медленной сети больше 10 минут, из кэша это около минуты
# (четыре потока: большие образы Graylog и OpenSearch грузятся параллельно)
grep -rhoE 'image: *\S+' deploy/k8s --include='*.yaml' | awk '{print $2}' | sort -u \
  | { cat; echo shortlink/{api,frontend,worker,coraza}:local; } \
  | xargs -P 4 -I{} sh -c 'docker image inspect {} >/dev/null 2>&1 || docker pull -q {} >/dev/null;
      docker save {} | docker exec --privileged -i '"$NAME"'-control-plane \
        ctr --namespace=k8s.io images import --digests --snapshotter=overlayfs - >/dev/null'

kubectl apply -f deploy/k8s/app/namespace.yaml
# конфиги, которые удобнее держать обычными файлами (SQL-схема, конфиг HAProxy)
kubectl -n $NAME create configmap pg-initdb --from-file=migrations \
  --dry-run=client -o yaml | kubectl apply -f -
# при изменении конфига HAProxy его под нужно перезапустить — сравниваем контрольную сумму
SUM=$(cat deploy/k8s/edge/haproxy.cfg deploy/k8s/edge/blacklist.lst deploy/k8s/edge/coraza.cfg | sha256sum)
PREV=$(kubectl -n $NAME get configmap haproxy-config -o jsonpath='{.metadata.annotations.checksum}' 2>/dev/null || true)
kubectl -n $NAME create configmap haproxy-config \
  --from-file=deploy/k8s/edge/haproxy.cfg --from-file=deploy/k8s/edge/blacklist.lst \
  --from-file=deploy/k8s/edge/coraza.cfg --dry-run=client -o yaml \
  | sed "/^  name: haproxy-config$/a\  annotations:\n    checksum: $SUM" | kubectl apply -f -
[ -n "$PREV" ] && [ "$PREV" != "$SUM" ] && kubectl -n $NAME rollout restart deploy/haproxy
# сертификат выпускается один раз, в новом кластере он только загружается в Secret
[ -f deploy/k8s/edge/tls/out/tls.pem+key ] || (cd deploy/k8s/edge/tls && ./gen-certs.sh)
kubectl -n $NAME get secret shortlink-tls >/dev/null 2>&1 || (cd deploy/k8s/edge/tls && kubectl -n shortlink create secret generic shortlink-tls \
  --from-file=tls.pem=out/tls.pem+key --from-file=ca.pem=out/ca.pem >/dev/null)

for dir in app edge monitoring logging; do
  [ -d deploy/k8s/$dir ] && kubectl apply -k deploy/k8s/$dir
done
# первый запуск кластера: master становится pod 0 (после переключения метка уже на другом поде)
[ -z "$(kubectl -n $NAME get pod postgres-0 -o jsonpath='{.metadata.labels.role}' 2>/dev/null)" ] \
  && kubectl -n $NAME label pod postgres-0 role=master --overwrite >/dev/null 2>&1 || true
# тег образа не меняется, поэтому пересоздаём поды при изменении содержимого образов
IMGSUM=$(docker image inspect shortlink/{api,frontend,worker}:local --format '{{.Id}}' | sha256sum)
for d in api frontend worker; do
  kubectl -n $NAME patch deploy $d --type merge -p \
    "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"checksum/image\":\"$IMGSUM\"}}}}}" >/dev/null
done
kubectl -n $NAME rollout status deploy/haproxy deploy/api deploy/frontend --timeout=180s
echo "готово: https://localhost  (самоподписанный сертификат, CA — deploy/k8s/edge/tls/out/ca.pem)"
