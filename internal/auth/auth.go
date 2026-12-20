// Package auth — аутентификация по сессиям и RBAC: пользователи, роли и права.
//
// Роли: admin — управляет ссылками всех пользователей и учётными записями;
// user — работает только со своими ссылками. Аноним может лишь переходить по /r/.
package auth

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"time"

	"golang.org/x/crypto/bcrypt"

	"github.com/devAL3X/shortlink/internal/cache"
	"github.com/devAL3X/shortlink/internal/links"
	"github.com/devAL3X/shortlink/internal/store"
)

// Роли приложения.
const (
	RoleAdmin = "admin"
	RoleUser  = "user"
)

// CookieName — имя cookie с токеном сессии.
const CookieName = "session"

// ErrForbidden — у пользователя нет права на операцию.
var ErrForbidden = errors.New("forbidden")

// Sessions — хранилище сессий (Redis).
type Sessions interface {
	NewSession(ctx context.Context, userID int64, ttl time.Duration) (string, error)
	SessionUser(ctx context.Context, token string) (int64, error)
	EndSession(ctx context.Context, token string) error
}

// Service — вход, выход, управление пользователями.
type Service struct {
	db       *store.PG
	sessions Sessions
	ttl      time.Duration
	log      *slog.Logger
}

func New(db *store.PG, sessions Sessions, ttl time.Duration, log *slog.Logger) *Service {
	return &Service{db: db, sessions: sessions, ttl: ttl, log: log}
}

type ctxKey struct{}

// User — пользователь, от имени которого выполняется запрос.
type User struct {
	ID    int64  `json:"id"`
	Login string `json:"login"`
	Role  string `json:"role"`
}

// IsAdmin сообщает, есть ли у пользователя роль admin.
func (u User) IsAdmin() bool { return u.Role == RoleAdmin }

// LinkOwner — идентификатор владельца для запросов к ссылкам: 0 — все ссылки.
func (u User) LinkOwner() int64 {
	if u.IsAdmin() {
		return 0
	}
	return u.ID
}

// WithUser кладёт пользователя в контекст (нужен в тестах обработчиков).
func WithUser(ctx context.Context, u User) context.Context {
	return context.WithValue(ctx, ctxKey{}, u)
}

// FromContext возвращает пользователя запроса.
func FromContext(ctx context.Context) User {
	u, _ := ctx.Value(ctxKey{}).(User)
	return u
}

// SessionTTL — срок жизни сессии.
func (s *Service) SessionTTL() time.Duration { return s.ttl }

// Login проверяет логин и пароль и создаёт сессию.
func (s *Service) Login(ctx context.Context, login, password string) (User, string, error) {
	su, err := s.db.UserByLogin(ctx, login)
	if err != nil {
		return User{}, "", err
	}
	u := User{ID: su.ID, Login: su.Login, Role: su.Role}
	// одинаковая работа при неверном логине и пароле: внешне неотличимо
	if bcrypt.CompareHashAndPassword([]byte(su.PassHash), []byte(password)) != nil {
		return User{}, "", links.ErrNotFound
	}
	token, err := s.sessions.NewSession(ctx, u.ID, s.ttl)
	return u, token, err
}

// Authenticate восстанавливает пользователя по cookie сессии.
// Пользователь берётся из БД на каждом запросе, чтобы смена роли действовала сразу.
func (s *Service) Authenticate(ctx context.Context, r *http.Request) (User, error) {
	c, err := r.Cookie(CookieName)
	if err != nil {
		return User{}, links.ErrNotFound
	}
	id, err := s.sessions.SessionUser(ctx, c.Value)
	if errors.Is(err, cache.ErrNoSession) {
		return User{}, links.ErrNotFound
	}
	if err != nil {
		return User{}, fmt.Errorf("session lookup: %w", err) // хранилище сессий недоступно — не «аноним»
	}
	su, err := s.db.UserByID(ctx, id)
	if err != nil {
		return User{}, err // нет пользователя — ErrNotFound, недоступна база — другая ошибка
	}
	return User{ID: su.ID, Login: su.Login, Role: su.Role}, nil
}

// Logout удаляет сессию.
func (s *Service) Logout(ctx context.Context, token string) error {
	return s.sessions.EndSession(ctx, token)
}

// CreateUser — создание пользователя (вызывать только для admin).
func (s *Service) CreateUser(ctx context.Context, login, password, role string) (User, error) {
	if role != RoleAdmin && role != RoleUser {
		return User{}, errors.New("role must be admin or user")
	}
	if len(password) < 8 {
		return User{}, errors.New("password must be at least 8 characters")
	}
	h, err := bcrypt.GenerateFromPassword([]byte(password), bcrypt.DefaultCost)
	if err != nil {
		return User{}, err
	}
	u, err := s.db.CreateUser(ctx, login, string(h), role)
	return User{ID: u.ID, Login: login, Role: role}, err
}

// SetRole — смена роли пользователя.
func (s *Service) SetRole(ctx context.Context, login, role string) error {
	if role != RoleAdmin && role != RoleUser {
		return errors.New("role must be admin or user")
	}
	return s.db.SetRole(ctx, login, role)
}

// ListUsers — список пользователей без хэшей паролей.
func (s *Service) ListUsers(ctx context.Context) ([]User, error) {
	us, err := s.db.ListUsers(ctx)
	if err != nil {
		return nil, err
	}
	out := make([]User, 0, len(us))
	for _, u := range us {
		out = append(out, User{ID: u.ID, Login: u.Login, Role: u.Role})
	}
	return out, nil
}

// Middleware кладёт пользователя запроса в контекст, если cookie сессии валиден.
func (s *Service) Middleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		u, err := s.Authenticate(r.Context(), r)
		switch {
		case err == nil:
			r = r.WithContext(WithUser(r.Context(), u))
			// HAProxy снимает лимит WAF с адреса только по этому заголовку: его ставит
			// сервер после проверки сессии, подделать cookie в запросе недостаточно
			w.Header().Set("X-Session", "valid")
		case !errors.Is(err, links.ErrNotFound):
			// сессия есть, но проверить её нельзя (база или Redis недоступны): это сбой,
			// а не «не вошёл» — иначе отказ БД выглядит как 401 и остаётся незамеченным
			writeError(w, http.StatusServiceUnavailable, "session store unavailable")
			return
		}
		next.ServeHTTP(w, r)
	})
}

// RequireRole не пускает дальше пользователей с ролью ниже role:
// 401 для анонимов, 403 для вошедших без права. admin проходит любое требование.
func RequireRole(role string, next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		u := FromContext(r.Context())
		if u.Login == "" {
			writeError(w, http.StatusUnauthorized, "authentication required")
			return
		}
		if role == RoleAdmin && !u.IsAdmin() {
			writeError(w, http.StatusForbidden, "forbidden")
			return
		}
		next(w, r)
	}
}

func writeError(w http.ResponseWriter, status int, msg string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": msg})
}
