-- Пользователи и роли (RBAC, этап 7): admin управляет всеми ссылками и учётными записями,
-- user — только своими ссылками. Пароли хранятся хэшами bcrypt.
CREATE TABLE IF NOT EXISTS users (
    id         BIGSERIAL PRIMARY KEY,
    login      TEXT        UNIQUE NOT NULL,
    pass_hash  TEXT        NOT NULL,
    role       TEXT        NOT NULL DEFAULT 'user' CHECK (role IN ('admin', 'user')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE links ADD COLUMN IF NOT EXISTS user_id BIGINT REFERENCES users (id);
CREATE INDEX IF NOT EXISTS idx_links_user ON links (user_id);

-- первый администратор (пароль "adminadmin")
INSERT INTO users (login, pass_hash, role) VALUES ('admin', '$2a$10$ojNYcsxSzMO/22ryHaTfeOlG64QC6h0IdLqAQ.IvG.Etr/xtWvlVi', 'admin')
ON CONFLICT (login) DO NOTHING;
