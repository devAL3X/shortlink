// Package store — реализация links.Store на PostgreSQL (pgx).
package store

import (
	"context"
	"errors"
	"fmt"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/devAL3X/shortlink/internal/links"
)

// PG — пул соединений к PostgreSQL.
type PG struct {
	pool *pgxpool.Pool
}

// New создаёт пул соединений и проверяет доступность БД.
func New(ctx context.Context, dsn string) (*PG, error) {
	pool, err := pgxpool.New(ctx, dsn)
	if err != nil {
		return nil, fmt.Errorf("create pg pool: %w", err)
	}
	if err := pool.Ping(ctx); err != nil {
		pool.Close()
		return nil, fmt.Errorf("ping pg: %w", err)
	}
	return &PG{pool: pool}, nil
}

func (p *PG) Close() { p.pool.Close() }

// Ping используется обработчиком /healthz.
func (p *PG) Ping(ctx context.Context) error { return p.pool.Ping(ctx) }

// withRetry выполняет запись, а если соединение оказалось к узлу, который после
// переключения стал standby ("read-only transaction", SQLSTATE 25006), — сбрасывает
// пул и повторяет попытку: следующее соединение уйдёт уже к текущему master.
func (p *PG) withRetry(write func() error) error {
	err := write()
	var pe *pgconn.PgError
	if errors.As(err, &pe) && pe.Code == "25006" {
		p.pool.Reset()
		err = write()
	}
	return err
}

// IsUniqueViolation сообщает, что ошибка — нарушение уникальности (занятый логин).
func IsUniqueViolation(err error) bool {
	var pe *pgconn.PgError
	return errors.As(err, &pe) && pe.Code == "23505"
}

// owner — кому принадлежит ссылка; 0 — без владельца.
func nullableID(v int64) *int64 {
	if v == 0 {
		return nil
	}
	return &v
}

// Create — INSERT новой ссылки со случайным кодом.
func (p *PG) Create(ctx context.Context, url string, owner int64) (links.Link, error) {
	var l links.Link
	// коллизии кодов практически невозможны, но одна повторная попытка дешёвая
	for range 3 {
		code := links.NewCode(6)
		err := p.withRetry(func() error {
			return p.pool.QueryRow(ctx,
				`INSERT INTO links (code, url, user_id)
				 VALUES ($1, $2, $3)
				 RETURNING code, url, clicks, created_at`,
				code, url, nullableID(owner),
			).Scan(&l.Code, &l.URL, &l.Clicks, &l.CreatedAt)
		})
		switch {
		case err == nil:
			return l, nil
		case IsUniqueViolation(err):
			continue
		}
		return links.Link{}, fmt.Errorf("insert link: %w", err)
	}
	return links.Link{}, errors.New("could not generate unique code")
}

// Get — SELECT одной ссылки по коду.
func (p *PG) Get(ctx context.Context, code string) (links.Link, error) {
	var l links.Link
	err := p.pool.QueryRow(ctx,
		`SELECT code, url, clicks, created_at FROM links WHERE code = $1`, code,
	).Scan(&l.Code, &l.URL, &l.Clicks, &l.CreatedAt)
	if errors.Is(err, pgx.ErrNoRows) {
		return links.Link{}, links.ErrNotFound
	}
	if err != nil {
		return links.Link{}, fmt.Errorf("select link: %w", err)
	}
	return l, nil
}

// List — SELECT ссылок пользователя (owner == 0 — всех), новые сверху.
func (p *PG) List(ctx context.Context, owner int64) ([]links.Link, error) {
	rows, err := p.pool.Query(ctx,
		`SELECT l.code, l.url, l.clicks, l.created_at, coalesce(u.login, '')
		   FROM links l LEFT JOIN users u ON u.id = l.user_id
		  WHERE $1 = 0 OR l.user_id = $1
		  ORDER BY l.created_at DESC`, owner)
	if err != nil {
		return nil, fmt.Errorf("select links: %w", err)
	}
	defer rows.Close()

	out := []links.Link{}
	for rows.Next() {
		var l links.Link
		if err := rows.Scan(&l.Code, &l.URL, &l.Clicks, &l.CreatedAt, &l.Owner); err != nil {
			return nil, fmt.Errorf("scan link: %w", err)
		}
		out = append(out, l)
	}
	return out, rows.Err()
}

// UpdateURL — UPDATE целевого адреса (только своей ссылки, если owner != 0).
func (p *PG) UpdateURL(ctx context.Context, code, url string, owner int64) error {
	var tag pgconn.CommandTag
	err := p.withRetry(func() error {
		var err error
		tag, err = p.pool.Exec(ctx,
			`UPDATE links SET url = $2 WHERE code = $1 AND ($3 = 0 OR user_id = $3)`, code, url, owner)
		return err
	})
	if err != nil {
		return fmt.Errorf("update link: %w", err)
	}
	if tag.RowsAffected() == 0 {
		return links.ErrNotFound
	}
	return nil
}

// Delete — DELETE ссылки (только своей, если owner != 0).
func (p *PG) Delete(ctx context.Context, code string, owner int64) error {
	var tag pgconn.CommandTag
	err := p.withRetry(func() error {
		var err error
		tag, err = p.pool.Exec(ctx,
			`DELETE FROM links WHERE code = $1 AND ($2 = 0 OR user_id = $2)`, code, owner)
		return err
	})
	if err != nil {
		return fmt.Errorf("delete link: %w", err)
	}
	if tag.RowsAffected() == 0 {
		return links.ErrNotFound
	}
	return nil
}

// RecordClick инкрементирует счётчик кликов (UPDATE)
// и добавляет строку в журнал событий (INSERT).
// Вызывается воркером после получения сообщения из RabbitMQ.
func (p *PG) RecordClicks(ctx context.Context, counts map[string]int) error {
	if len(counts) == 0 {
		return nil
	}
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return fmt.Errorf("begin: %w", err)
	}
	defer tx.Rollback(ctx) //nolint:errcheck // если Commit прошёл, Rollback безвреден
	for code, n := range counts {
		if _, err := tx.Exec(ctx,
			`UPDATE links SET clicks = clicks + $2 WHERE code = $1`, code, n); err != nil {
			return fmt.Errorf("update clicks: %w", err)
		}
		if _, err := tx.Exec(ctx,
			`INSERT INTO link_events (code, event) VALUES ($1, $2)`, code, fmt.Sprintf("clicked x%d", n)); err != nil {
			return fmt.Errorf("insert link_event: %w", err)
		}
	}
	return tx.Commit(ctx)
}

// User — учётная запись приложения.
type User struct {
	ID       int64
	Login    string
	PassHash string
	Role     string
}

// CreateUser — INSERT пользователя.
func (p *PG) CreateUser(ctx context.Context, login, passHash, role string) (User, error) {
	var u User
	err := p.pool.QueryRow(ctx,
		`INSERT INTO users (login, pass_hash, role) VALUES ($1, $2, $3) RETURNING id`,
		login, passHash, role).Scan(&u.ID)
	if err != nil {
		return User{}, fmt.Errorf("insert user: %w", err)
	}
	u.Login, u.PassHash, u.Role = login, passHash, role
	return u, nil
}

// UserByLogin — SELECT пользователя по логину (для входа).
func (p *PG) UserByLogin(ctx context.Context, login string) (User, error) {
	return p.scanUser(p.pool.QueryRow(ctx,
		`SELECT id, login, pass_hash, role FROM users WHERE login = $1`, login))
}

// UserByID — SELECT пользователя по id (для каждого запроса по сессии).
func (p *PG) UserByID(ctx context.Context, id int64) (User, error) {
	return p.scanUser(p.pool.QueryRow(ctx,
		`SELECT id, login, pass_hash, role FROM users WHERE id = $1`, id))
}

// SetRole — UPDATE роли пользователя.
func (p *PG) SetRole(ctx context.Context, login, role string) error {
	tag, err := p.pool.Exec(ctx, `UPDATE users SET role = $2 WHERE login = $1`, login, role)
	if err != nil {
		return fmt.Errorf("update user role: %w", err)
	}
	if tag.RowsAffected() == 0 {
		return links.ErrNotFound
	}
	return nil
}

// ListUsers — SELECT всех пользователей.
func (p *PG) ListUsers(ctx context.Context) ([]User, error) {
	rows, err := p.pool.Query(ctx, `SELECT id, login, pass_hash, role FROM users ORDER BY id`)
	if err != nil {
		return nil, fmt.Errorf("select users: %w", err)
	}
	defer rows.Close()
	out := []User{}
	for rows.Next() {
		u, err := p.scanUser(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, u)
	}
	return out, rows.Err()
}

type rowScanner interface{ Scan(dest ...any) error }

func (p *PG) scanUser(r rowScanner) (User, error) {
	var u User
	err := r.Scan(&u.ID, &u.Login, &u.PassHash, &u.Role)
	if errors.Is(err, pgx.ErrNoRows) {
		return User{}, links.ErrNotFound
	}
	if err != nil {
		return User{}, fmt.Errorf("scan user: %w", err)
	}
	return u, nil
}
