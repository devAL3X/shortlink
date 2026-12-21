#!/usr/bin/env bash
# Настройка Graylog (этап 10) через REST API: приёмник GELF, HTTP-уведомление и два
# правила корреляции журналов. Повторный запуск обновляет существующие объекты.
set -euo pipefail

kubectl -n logging port-forward svc/graylog 19000:9000 >/dev/null 2>&1 &
FORWARD=$!
trap 'kill $FORWARD 2>/dev/null || true' EXIT

for _ in $(seq 1 30); do curl -s -o /dev/null http://localhost:19000/api && break; sleep 1; done

python3 - <<'PY'
import base64, json, urllib.error, urllib.request

API = "http://localhost:19000/api"
HDR = {"Content-Type": "application/json", "Accept": "application/json", "X-Requested-By": "shortlink-setup",
       "Authorization": "Basic " + base64.b64encode(b"admin:admin").decode()}


def api(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    try:
        with urllib.request.urlopen(urllib.request.Request(API + path, data=data, headers=HDR, method=method)) as r:
            raw = r.read()
            return json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raise SystemExit(f"Graylog API {method} {path}: {e.code} {e.read().decode()[:300]}")


# 1. Приёмник: GELF TCP 12201 (сюда шлёт Fluent Bit)
inputs = api("GET", "/system/inputs")["inputs"]
if not any(i["type"] == "org.graylog2.inputs.gelf.tcp.GELFTCPInput" for i in inputs):
    api("POST", "/system/inputs", {
        "title": "gelf-tcp (Fluent Bit)", "type": "org.graylog2.inputs.gelf.tcp.GELFTCPInput", "global": True,
        "configuration": {"bind_address": "0.0.0.0", "port": 12201, "decompress_size_limit": 8388608,
                          "max_message_size": 131072, "use_null_delimiter": True}})
    print("создан приёмник GELF TCP :12201")

# 2. Уведомление: HTTP POST на приёмник webhook (kubectl -n logging logs deploy/webhook).
# Адрес нужно внести в белый список Graylog (защита от SSRF), иначе отправка запрещена.
api("PUT", "/system/urlwhitelist", {"disabled": False, "entries": [
    {"id": "1", "type": "regex", "title": "webhook стенда", "value": r"http://webhook[.]logging[.]svc:8080/.*"}]})
notes = api("GET", "/events/notifications")["notifications"]
note = next((n for n in notes if n["title"] == "Webhook стенда"), None)
note_body = {"title": "Webhook стенда",
             "description": "HTTP POST на приёмник webhook.logging (kubectl -n logging logs deploy/webhook)",
             "config": {"type": "http-notification-v2", "url": "http://webhook.logging.svc:8080/"}}
note_id = note["id"] if note else api("POST", "/events/notifications", note_body)["id"]

# 3. Правила: считать сообщения за 5 минут; если больше порога — создать событие и отправить уведомление
def rule(title, description, query, priority, alert, threshold):
    return {
        "title": title, "description": description, "priority": priority, "alert": alert,
        "key_spec": [], "field_spec": {},
        "notification_settings": {"grace_period_ms": 300000, "backlog_size": 0},   # не чаще раза в 5 мин
        "config": {"type": "aggregation-v1", "query": query, "streams": ["000000000000000000000001"], "search_within_ms": 300000,
                   "execute_every_ms": 30000, "event_limit": 100, "group_by": [],
                   "series": [{"type": "count", "id": "count", "field": None}],
                   "conditions": {"expression": {"expr": ">", "left": {"expr": "number-ref", "ref": "count"},
                                                 "right": {"expr": "number", "value": threshold}}}},
        "notifications": [{"notification_id": note_id, "notification_parameters": None}],
    }


RULES = [
    rule("Сбой: ошибки в приложении (api, worker)",
         "В журналах api или worker за 5 минут появилась запись уровня ERROR — например, "
         "недоступна база данных. Это сбой: требуется вмешательство.",
         '(app:api OR app:worker) AND ERROR', priority=4, alert=True, threshold=0),
    rule("Нештатная ситуация: срабатывание WAF/ACL на входе",
         "HAProxy за 5 минут отклонил больше 5 запросов с кодами 403 (ACL, сигнатуры, методы) "
         "или 429 (rate limit) — сканирование или подбор пароля. Сервис работает, но нужно внимание.",
         "app:haproxy AND (403 OR 429)", priority=2, alert=False, threshold=5),
]

existing = {e["title"]: e["id"] for e in api("GET", "/events/definitions")["event_definitions"]}
for body in RULES:
    if body["title"] in existing:
        api("PUT", "/events/definitions/" + existing[body["title"]], {**body, "id": existing[body["title"]]})
        print("обновлено правило:", body["title"])
    else:
        api("POST", "/events/definitions", body)
        print("создано правило:", body["title"])
PY
