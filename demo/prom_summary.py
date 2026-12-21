# Сводит результат запроса к API Prometheus (stdin) в строку "метка=значение".
import json
import sys

result = json.load(sys.stdin)["data"]["result"]
def fmt(v):
    f = float(v)
    return f"{f:,.0f}" if abs(f) >= 100 else f"{f:g}"


print(" ".join(sorted(set(   # одна строка на компонент, без повторов реплик
    f"{r['metric'].get('service') or r['metric'].get('job')}={fmt(r['value'][1])}" for r in result))))
