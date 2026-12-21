# Число сообщений в Graylog, соответствующих поисковому запросу (за сутки). Аргумент: запрос.
import base64
import json
import sys
import urllib.parse
import urllib.request

query = urllib.parse.quote(sys.argv[1])
request = urllib.request.Request(
    f"http://localhost:19000/api/search/universal/relative?query={query}&range=86400&limit=1&fields=message&sort=timestamp:desc",
    headers={"Accept": "application/json", "X-Requested-By": "demo",
             "Authorization": "Basic " + base64.b64encode(b"admin:admin").decode()})
print(json.load(urllib.request.urlopen(request))["total_results"])
