// Package metrics — экспорт метрик приложения в формат Prometheus.
package metrics

import (
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promauto"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

var (
	requests = promauto.NewCounterVec(prometheus.CounterOpts{
		Name: "shortlink_http_requests_total",
		Help: "Обработанные HTTP-запросы по сервисам, маршрутам и кодам ответа.",
	}, []string{"service", "method", "route", "code"})
	duration = promauto.NewHistogramVec(prometheus.HistogramOpts{
		Name:    "shortlink_http_request_duration_seconds",
		Help:    "Время обработки HTTP-запроса.",
		Buckets: prometheus.DefBuckets,
	}, []string{"service", "route"})
)

// route сворачивает пути с параметрами (/r/abc -> /r/{code}),
// чтобы число значений метки не росло вместе с числом ссылок.
func route(path string) string {
	switch {
	case strings.HasPrefix(path, "/r/"):
		return "/r/{code}"
	case strings.HasPrefix(path, "/api/links/"), strings.HasPrefix(path, "/api/users/"):
		return path[:strings.LastIndexByte(path, '/')] + "/{name}"
	}
	return path
}

// Observe учитывает один обработанный запрос.
func Observe(service, method, path string, code int, took time.Duration) {
	r := route(path)
	requests.WithLabelValues(service, method, r, strconv.Itoa(code)).Inc()
	duration.WithLabelValues(service, r).Observe(took.Seconds())
}

// Handler отдаёт метрики на GET /metrics.
func Handler() http.Handler { return promhttp.Handler() }

// Middleware оборачивает handler и учитывает все его ответы.
func Middleware(service string, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &recorder{ResponseWriter: w, code: http.StatusOK}
		next.ServeHTTP(rec, r)
		Observe(service, r.Method, r.URL.Path, rec.code, time.Since(start))
	})
}

type recorder struct {
	http.ResponseWriter
	code int
}

func (r *recorder) WriteHeader(code int) {
	r.code = code
	r.ResponseWriter.WriteHeader(code)
}
