# Генерирует deploy/k8s/monitoring/grafana.yaml: Grafana с заранее настроенным
# источником данных Prometheus и дашбордом стенда (provisioning, без ручных действий).
import json

DS = """apiVersion: 1
datasources:
  - name: Prometheus
    type: prometheus
    uid: prom   # на него ссылаются панели дашборда
    url: http://prometheus:9090
    isDefault: true
"""

def panel(title, exprs, unit="short", x=0, y=0, w=12, h=7, kind="timeseries", legend="{{service}}"):
    return {
        "type": kind, "title": title, "datasource": {"type": "prometheus", "uid": "prom"},
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "fieldConfig": {"defaults": {"unit": unit}, "overrides": []},
        "targets": [{"refId": chr(65 + i), "expr": e, "legendFormat": legend} for i, e in enumerate(exprs)],
    }

panels = [
    panel("Запросы в секунду (RPS), по сервисам",
          ['sum by (service) (rate(shortlink_http_requests_total[1m]))'], "reqps", 0, 0),
    panel("p95 времени ответа приложения",
          ['histogram_quantile(0.95, sum by (le, service) (rate(shortlink_http_request_duration_seconds_bucket[5m])))'], "s", 12, 0),
    panel("Ошибки 5xx в приложении",
          ['sum by (service) (rate(shortlink_http_requests_total{code=~"5.."}[1m]))'], "reqps", 0, 7),
    panel("HAProxy: запросы по подам frontend",
          ['sum by (server) (rate(haproxy_server_http_requests_total[1m]))'], "reqps", 12, 7, legend="{{server}}"),
    panel("HAProxy: ответы 4xx/5xx (в т.ч. WAF-блокировки 403/429)",
          ['sum by (code) (rate(haproxy_server_http_responses_total{code=~"4xx|5xx"}[1m]))'], "reqps", 0, 14, legend="{{code}}"),
    panel("Доступность компонентов (1 = up)",
          ['up{job=~"pods|node|postgres|redis|kubelet"}'], "none", 12, 14, 12, 7, "timeseries", "{{instance}}"),
    panel("PostgreSQL: соединения по состоянию",
          ['sum by (state) (pg_stat_activity_count{datname="shortlink"})'], "short", 0, 21, legend="{{state}}"),
    panel("Redis: операции в секунду",
          ['sum(rate(redis_commands_processed_total[1m]))'], "reqps", 12, 21),
    panel("RabbitMQ: очередь link.clicked, готовых сообщений",
          ['sum(rabbitmq_queue_messages_ready)'], "short", 0, 28),
    panel("Память подов shortlink, МиБ",
          ['sum by (pod) (container_memory_working_set_bytes{namespace="shortlink", container=""}) / 1024 / 1024'], "MiB", 12, 28),
    panel("Диск: операции ввода-вывода в секунду (IOPS)",
          ['sum by (device) (rate(node_disk_reads_completed_total[1m]) + rate(node_disk_writes_completed_total[1m]))'], "iops", 0, 35, legend="{{device}}"),
    panel("Диск: занятость (%)",
          ['sum by (device) (rate(node_disk_io_time_seconds_total[1m])) * 100'], "percent", 12, 35, legend="{{device}}"),
]

dashboard = {
    "uid": "shortlink",
    "title": "Shortlink — стенд",
    "schemaVersion": 40,
    "refresh": "5s",
    "time": {"from": "now-15m", "to": "now"},
    "panels": panels,
}

grafana_yaml = '''# Grafana (этап 9): источник данных и дашборд настраиваются автоматически при старте.
# Доступ: deploy/k8s/ui.sh grafana → http://localhost:3000 (admin / admin).
apiVersion: v1
kind: ConfigMap
metadata:
  name: grafana-datasources
data:
  datasource.yml: |
''' + "".join("    " + l + "\n" for l in DS.rstrip("\n").split("\n")) + '''---
apiVersion: v1
kind: ConfigMap
metadata:
  name: grafana-dashboards
data:
  dashboard.yml: |
    apiVersion: 1
    providers:
      - name: shortlink
        type: file
        options: {path: /etc/grafana/provisioning/dashboards}
  shortlink.json: |
''' + "".join("    " + l + "\n" for l in json.dumps(dashboard, ensure_ascii=False, indent=1).split("\n")) + '''---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: grafana
spec:
  replicas: 1
  selector:
    matchLabels: {app: grafana}
  template:
    metadata:
      labels: {app: grafana}
    spec:
      containers:
        - name: grafana
          image: grafana/grafana:12.2.0
          env:
            - {name: GF_SECURITY_ADMIN_PASSWORD, value: admin}
          ports: [{containerPort: 3000}]
          volumeMounts:
            - {name: datasources, mountPath: /etc/grafana/provisioning/datasources}
            - {name: dashboards, mountPath: /etc/grafana/provisioning/dashboards}
      volumes:
        - {name: datasources, configMap: {name: grafana-datasources}}
        - {name: dashboards, configMap: {name: grafana-dashboards}}
---
apiVersion: v1
kind: Service
metadata:
  name: grafana
spec:
  selector: {app: grafana}
  ports: [{port: 3000}]
'''
open("deploy/k8s/monitoring/grafana.yaml", "w").write(grafana_yaml)
print("ok")
