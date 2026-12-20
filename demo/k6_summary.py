# Сводит итоги k6 из логов подов-генераторов (stdin) в три строки.
import re
import sys

reqs, failed, p95s = [], [], []
for line in sys.stdin:
    m = re.match(r"\s+(http_reqs|http_req_duration|http_req_failed)\.+: (.*)", line)
    if not m:
        continue
    name, value = m.groups()
    if name == "http_reqs":
        reqs.append(float(value.split()[0]))
    elif name == "http_req_failed":
        failed.append(float(value.split()[0].rstrip("%")) / 100)
    else:
        num, unit = re.search(r"p\(95\)=([\d.]+)(ms|s)", value).groups()
        p95s.append(float(num) * (1000 if unit == "s" else 1))

n = sum(reqs)
print(f"   запросов: {n:.0f} за 30 с ≈ {n/30:.0f} RPS")
print(f"   ошибок: {sum(f*r for f, r in zip(failed, reqs))*100/max(n,1):.2f}%")
print(f"   p95 времени ответа: {max(p95s):.0f} мс")
print(f"   подов-генераторов: {len(reqs)}, в среднем {n/max(len(reqs),1):.0f} запросов с пода")
