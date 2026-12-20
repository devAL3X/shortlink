// Нагрузочный сценарий: переходы по короткой ссылке через вход HAProxy.
// Адрес каждого пода-генератора должен быть «вошедшим», иначе его режет WAF-лимит
// (10 запросов в минуту на анонимный адрес) — вход выполняется один раз в setup().
import http from 'k6/http';

export const options = {
  vus: 20,
  duration: '30s',
  insecureSkipTLSVerify: true, // самоподписанный сертификат стенда
};

const BASE = __ENV.BASE || 'https://haproxy:8443';

export function setup() {
  const r = http.post(`${BASE}/api/login`, JSON.stringify({login: 'admin', password: 'adminadmin'}), {
    headers: {'Content-Type': 'application/json'}, insecureSkipTLSVerify: true, redirects: 0,
  });
  return {code: __ENV.CODE, cookie: r.cookies.session?.[0]?.value || ''};
}

export default function (data) {
  http.get(`${BASE}/r/${data.code}`, {redirects: 0, headers: {Cookie: `session=${data.cookie}`}});
}
