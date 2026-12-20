# Сводит результат запроса к API Prometheus (stdin) в строку "метка=значение".
import json
import sys

result = json.load(sys.stdin)["data"]["result"]
print(" ".join(sorted(
    f"{r['metric'].get('service') or r['metric'].get('job')}={r['value'][1]}" for r in result)))
