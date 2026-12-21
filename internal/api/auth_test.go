package api

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/devAL3X/shortlink/internal/auth"
)

func ok(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusNoContent) }

func TestRequireRole(t *testing.T) {
	tests := []struct {
		name string
		user *auth.User
		want int
	}{
		{"аноним не проходит", nil, http.StatusUnauthorized},
		{"роль user не допускается к admin", &auth.User{Login: "bob", Role: auth.RoleUser}, http.StatusForbidden},
		{"admin проходит", &auth.User{Login: "root", Role: auth.RoleAdmin}, http.StatusNoContent},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r := httptest.NewRequest(http.MethodGet, "/api/users", nil)
			if tt.user != nil {
				r = r.WithContext(auth.WithUser(r.Context(), *tt.user))
			}
			w := httptest.NewRecorder()
			auth.RequireRole(auth.RoleAdmin, ok)(w, r)
			if w.Code != tt.want {
				t.Errorf("status = %d, want %d", w.Code, tt.want)
			}
		})
	}
}

// LinkOwner: admin видит все ссылки (0), user — только свои.
func TestLinkOwner(t *testing.T) {
	if got := (&auth.User{ID: 7, Role: auth.RoleAdmin}).LinkOwner(); got != 0 {
		t.Errorf("admin owner = %d, want 0", got)
	}
	if got := (&auth.User{ID: 7, Role: auth.RoleUser}).LinkOwner(); got != 7 {
		t.Errorf("user owner = %d, want 7", got)
	}
}

func TestSameOriginRejectsCrossSiteAndNonJSON(t *testing.T) {
	tests := []struct {
		name, method, origin, ctype, fwdHost string
		want                                 int
	}{
		{"json со своего сайта", http.MethodPost, "https://localhost", "application/json", "localhost", http.StatusNoContent},
		{"json без Origin (curl)", http.MethodPost, "", "application/json", "", http.StatusNoContent},
		{"Origin чужого сайта", http.MethodPost, "https://evil.example", "application/json", "", http.StatusForbidden},
		{"форма вместо json", http.MethodPost, "", "application/x-www-form-urlencoded", "", http.StatusUnsupportedMediaType},
		{"DELETE без тела и заголовка Content-Type", http.MethodDelete, "", "", "", http.StatusNoContent},
		{"GET без ограничений", http.MethodGet, "https://evil.example", "", "", http.StatusNoContent},
		{"за прокси: сайт по X-Forwarded-Host", http.MethodPost, "https://site.example", "application/json", "site.example", http.StatusNoContent},
		{"за прокси: Origin не совпадает с сайтом", http.MethodPost, "https://evil.example", "application/json", "site.example", http.StatusForbidden},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r := httptest.NewRequest(tt.method, "https://api:8080/api/links", strings.NewReader("{}"))
			if tt.origin != "" {
				r.Header.Set("Origin", tt.origin)
			}
			if tt.fwdHost != "" {
				r.Header.Set("X-Forwarded-Host", tt.fwdHost)
			}
			if tt.ctype != "" {
				r.Header.Set("Content-Type", tt.ctype)
			}
			w := httptest.NewRecorder()
			sameOrigin(http.HandlerFunc(ok)).ServeHTTP(w, r)
			if w.Code != tt.want {
				t.Errorf("status = %d, want %d", w.Code, tt.want)
			}
		})
	}
}
