#!/usr/bin/env bash
# Открыть интерфейсы стенда (наружу они не опубликованы — только port-forward):
#   ui.sh grafana | prometheus | rabbitmq | graylog
set -euo pipefail
case "${1:-grafana}" in
  grafana)     kubectl -n monitoring port-forward svc/grafana 3000:3000 ;;
  rabbitmq)    kubectl -n shortlink port-forward svc/rabbitmq 15672:15672 ;;
  graylog)     kubectl -n logging port-forward svc/graylog 9000:9000 ;;
  *) echo "использование: ui.sh grafana|prometheus|rabbitmq|graylog"; exit 1 ;;
esac
