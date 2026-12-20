// Package api — HTTP API сокращателя ссылок.
package api

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/devAL3X/shortlink/internal/auth"
	"github.com/devAL3X/shortlink/internal/links"
	"github.com/devAL3X/shortlink/internal/metrics"
	"github.com/devAL3X/shortlink/internal/store"
)

// pinger — компонент, чьё здоровье можно проверить (для /healthz).
type pinger interface {
	Ping(context.Context) error
}

// Server — HTTP-обработчики API.
type Server struct {
	svc  *links.Service
	auth *auth.Service
	log  *slog.Logger
}

// New собирает маршрутизатор API. Публичны только hello, healthz, metrics и /r/;
// остальное требует входа, управление пользователями — роли admin.
func New(svc *links.Service, as *auth.Service, log *slog.Logger) http.Handler {
	s := &Server{svc: svc, auth: as, log: log}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /hello", s.hello)     // заглушка этапа 2
	mux.HandleFunc("GET /healthz", s.healthz) // здоровье компонентов
	mux.HandleFunc("GET /metrics", metrics.Handler().ServeHTTP)
	mux.HandleFunc("GET /r/{code}", s.redirect) // редирект с кэшем и событием клика
	mux.HandleFunc("POST /api/login", s.login)
	mux.HandleFunc("POST /api/logout", s.logout)
	mux.HandleFunc("GET /api/me", auth.RequireRole(auth.RoleUser, s.me))

	mux.Handle("POST /api/links", s.user(s.create))                    // INSERT
	mux.Handle("GET /api/links", s.user(s.list))                       // SELECT
	mux.Handle("PATCH /api/links/{code}", s.user(s.update))            // UPDATE
	mux.Handle("DELETE /api/links/{code}", s.user(s.delete))           // DELETE + инвалидация кэша
	mux.Handle("GET /api/links/{code}/resolve", s.user(s.resolveInfo)) // данные редиректа без 302 (для UI)

	mux.Handle("GET /api/users", s.admin(s.users))
	mux.Handle("POST /api/users", s.admin(s.createUser))
	mux.Handle("PATCH /api/users/{login}", s.admin(s.setRole))

	// таймаут на запрос: соединение с отказавшим узлом БД не должно висеть
	// до системного TCP-таймаута (минуты) — ошибка возвращается сразу
	return http.TimeoutHandler(s.middleware(as.Middleware(sameOrigin(mux))), 10*time.Second, "request timeout")
}

// user пускает любого вошедшего, admin — только администратора.
func (s *Server) user(h func(http.ResponseWriter, *http.Request, auth.User)) http.Handler {
	return auth.RequireRole(auth.RoleUser, func(w http.ResponseWriter, r *http.Request) {
		h(w, r, auth.FromContext(r.Context()))
	})
}

func (s *Server) admin(h func(http.ResponseWriter, *http.Request)) http.Handler {
	return auth.RequireRole(auth.RoleAdmin, h)
}

// sameOrigin — защита от CSRF: изменяющий запрос обязан прийти с того же сайта
// (заголовок Origin) и с JSON-телом — межсайтовая форма такое не отправит.
func sameOrigin(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			if o := r.Header.Get("Origin"); o != "" {
				// за прокси (frontend, HAProxy) адрес сайта — тот, что увидел браузер
				host := r.Header.Get("X-Forwarded-Host")
				if host == "" {
					host = r.Host
				}
				if u, err := url.Parse(o); err != nil || u.Host != host {
					httpError(w, http.StatusForbidden, "cross-site request rejected")
					return
				}
			}
			// тело разрешено только в JSON: межсайтовая HTML-форма так отправить не может,
			// а PATCH/DELETE без заголовка Origin возможны лишь при явном CORS-разрешении
			if ct := r.Header.Get("Content-Type"); ct != "" && !strings.HasPrefix(ct, "application/json") {
				httpError(w, http.StatusUnsupportedMediaType, "Content-Type must be application/json")
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) hello(w http.ResponseWriter, _ *http.Request) {
	_, _ = w.Write([]byte("hello from shortlink api\n"))
}

func (s *Server) healthz(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second) // зависший компонент = сбой
	defer cancel()
	type component struct {
		OK    bool   `json:"ok"`
		Error string `json:"error,omitempty"`
	}
	checks := map[string]component{}
	healthy := true
	check := func(name string, err error) {
		c := component{OK: err == nil}
		if err != nil {
			c.Error = err.Error()
			healthy = false
		}
		checks[name] = c
	}
	if p, ok := s.svc.Store.(pinger); ok {
		check("postgres", p.Ping(ctx))
	}
	if p, ok := s.svc.Cache.(pinger); ok {
		check("redis", p.Ping(ctx))
	}
	if p, ok := s.svc.Pub.(interface{ Status(context.Context) error }); ok {
		check("rabbitmq", p.Status(ctx))
	}

	status := http.StatusOK
	if !healthy {
		status = http.StatusServiceUnavailable
	}
	writeJSON(w, status, map[string]any{"status": checks})
}

func (s *Server) create(w http.ResponseWriter, r *http.Request, u auth.User) {
	var req struct {
		URL string `json:"url"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if !validURL(req.URL) {
		httpError(w, http.StatusBadRequest, "url must be an absolute http(s) URL")
		return
	}
	l, err := s.svc.Create(r.Context(), req.URL, u.LinkOwner())
	if err != nil {
		s.log.ErrorContext(r.Context(), "create link", "err", err)
		httpError(w, http.StatusInternalServerError, "storage error")
		return
	}
	writeJSON(w, http.StatusCreated, l)
}

func (s *Server) list(w http.ResponseWriter, r *http.Request, u auth.User) {
	ls, err := s.svc.List(r.Context(), u.LinkOwner())
	if err != nil {
		s.log.ErrorContext(r.Context(), "list links", "err", err)
		httpError(w, http.StatusInternalServerError, "storage error")
		return
	}
	writeJSON(w, http.StatusOK, ls)
}

func (s *Server) update(w http.ResponseWriter, r *http.Request, u auth.User) {
	code := r.PathValue("code")
	var req struct {
		URL string `json:"url"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	if !validURL(req.URL) {
		httpError(w, http.StatusBadRequest, "url must be an absolute http(s) URL")
		return
	}
	switch err := s.svc.Update(r.Context(), code, req.URL, u.LinkOwner()); {
	case err == nil:
		w.WriteHeader(http.StatusNoContent)
	case errors.Is(err, links.ErrNotFound):
		httpError(w, http.StatusNotFound, "link not found")
	default:
		s.log.ErrorContext(r.Context(), "update link", "code", code, "err", err)
		httpError(w, http.StatusInternalServerError, "storage error")
	}
}

func (s *Server) delete(w http.ResponseWriter, r *http.Request, u auth.User) {
	code := r.PathValue("code")
	switch err := s.svc.Delete(r.Context(), code, u.LinkOwner()); {
	case err == nil:
		w.WriteHeader(http.StatusNoContent)
	case errors.Is(err, links.ErrNotFound):
		httpError(w, http.StatusNotFound, "link not found")
	default:
		s.log.ErrorContext(r.Context(), "delete link", "code", code, "err", err)
		httpError(w, http.StatusInternalServerError, "storage error")
	}
}

func (s *Server) login(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Login    string `json:"login"`
		Password string `json:"password"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	u, token, err := s.auth.Login(r.Context(), req.Login, req.Password)
	if err != nil {
		// неудачный вход — событие ИБ, его ловит мониторинг (этап 10)
		s.log.WarnContext(r.Context(), "login failed", "login", req.Login)
		httpError(w, http.StatusUnauthorized, "invalid login or password")
		return
	}
	s.setSession(w, token, s.auth.SessionTTL())
	s.log.InfoContext(r.Context(), "login ok", "login", u.Login)
	writeJSON(w, http.StatusOK, u)
}

func (s *Server) logout(w http.ResponseWriter, r *http.Request) {
	if c, err := r.Cookie(auth.CookieName); err == nil {
		if err := s.auth.Logout(r.Context(), c.Value); err != nil {
			s.log.ErrorContext(r.Context(), "logout", "err", err)
		}
	}
	s.setSession(w, "", -1) // удалить cookie
	w.WriteHeader(http.StatusNoContent)
}

// setSession выставляет cookie сессии: HttpOnly (недоступна JS), Secure (только https).
func (s *Server) setSession(w http.ResponseWriter, token string, ttl time.Duration) {
	http.SetCookie(w, &http.Cookie{
		Name:     auth.CookieName,
		Value:    token,
		Path:     "/",
		MaxAge:   int(ttl.Seconds()),
		HttpOnly: true,
		Secure:   true,
		SameSite: http.SameSiteLaxMode,
	})
}

func (s *Server) me(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, auth.FromContext(r.Context()))
}

func (s *Server) users(w http.ResponseWriter, r *http.Request) {
	us, err := s.auth.ListUsers(r.Context())
	if err != nil {
		s.log.ErrorContext(r.Context(), "list users", "err", err)
		httpError(w, http.StatusInternalServerError, "storage error")
		return
	}
	writeJSON(w, http.StatusOK, us)
}

func (s *Server) createUser(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Login    string `json:"login"`
		Password string `json:"password"`
		Role     string `json:"role"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	u, err := s.auth.CreateUser(r.Context(), req.Login, req.Password, req.Role)
	switch {
	case err == nil:
		s.log.InfoContext(r.Context(), "user created", "login", u.Login, "role", u.Role)
		writeJSON(w, http.StatusCreated, u)
	case store.IsUniqueViolation(err):
		httpError(w, http.StatusConflict, "login already exists")
	default:
		httpError(w, http.StatusBadRequest, err.Error())
	}
}

func (s *Server) setRole(w http.ResponseWriter, r *http.Request) {
	login := r.PathValue("login")
	var req struct {
		Role string `json:"role"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "invalid json body")
		return
	}
	switch err := s.auth.SetRole(r.Context(), login, req.Role); {
	case err == nil:
		s.log.InfoContext(r.Context(), "user role changed", "login", login, "role", req.Role)
		w.WriteHeader(http.StatusNoContent)
	case errors.Is(err, links.ErrNotFound):
		httpError(w, http.StatusNotFound, "user not found")
	default:
		httpError(w, http.StatusBadRequest, err.Error())
	}
}

// redirect — GET /r/{code}: берёт URL из кэша или БД, публикует клик
// и отвечает 302. Заголовок X-Cache показывает, откуда взят адрес.
func (s *Server) redirect(w http.ResponseWriter, r *http.Request) {
	code := r.PathValue("code")
	target, fromCache, err := s.svc.Resolve(r.Context(), code)
	if errors.Is(err, links.ErrNotFound) {
		http.NotFound(w, r)
		return
	}
	if err != nil {
		s.log.ErrorContext(r.Context(), "resolve link", "code", code, "err", err)
		httpError(w, http.StatusInternalServerError, "resolve error")
		return
	}
	if fromCache {
		w.Header().Set("X-Cache", "HIT")
	} else {
		w.Header().Set("X-Cache", "MISS")
	}
	http.Redirect(w, r, target, http.StatusFound)
}

// resolveInfo — тот же путь разрешения кода (кэш -> БД), но JSON без 302.
// Используется UI: браузерный fetch не даёт прочитать заголовки непроследованного редиректа.
func (s *Server) resolveInfo(w http.ResponseWriter, r *http.Request, _ auth.User) {
	code := r.PathValue("code")
	target, fromCache, err := s.svc.Resolve(r.Context(), code)
	if errors.Is(err, links.ErrNotFound) {
		httpError(w, http.StatusNotFound, "link not found")
		return
	}
	if err != nil {
		s.log.ErrorContext(r.Context(), "resolve link", "code", code, "err", err)
		httpError(w, http.StatusInternalServerError, "resolve error")
		return
	}
	cache := "MISS"
	if fromCache {
		cache = "HIT"
	}
	writeJSON(w, http.StatusOK, map[string]string{"code": code, "target": target, "cache": cache})
}

func validURL(raw string) bool {
	u, err := url.Parse(raw)
	return err == nil && (u.Scheme == "http" || u.Scheme == "https") && u.Host != ""
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func httpError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}

// middleware логирует запросы, учитывает метрики и гасит паники.
func (s *Server) middleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		defer func() {
			if v := recover(); v != nil {
				s.log.Error("panic recovered", "err", v, "path", r.URL.Path)
				httpError(rec, http.StatusInternalServerError, "internal error")
			}
			took := time.Since(start)
			metrics.Observe("api", r.Method, r.URL.Path, rec.status, took)
			s.log.InfoContext(r.Context(), "request",
				"method", r.Method,
				"path", r.URL.Path,
				"status", rec.status,
				"duration", took.Round(time.Microsecond),
			)
		}()
		next.ServeHTTP(rec, r)
	})
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}
