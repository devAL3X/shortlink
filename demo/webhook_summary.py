# Кратко печатает уведомление, полученное webhook-приёмником (stdin — строка журнала).
import json
import sys

for line in sys.stdin:
    try:
        body = json.loads(line)["json"]
    except (ValueError, KeyError):
        continue
    print("    ", body.get("event_definition_title"), "| приоритет:", body.get("event_definition_priority"),
          "| сообщение:", (body.get("event_definition_description") or "")[:90])
