package config

import (
	"os"
	"strings"
)

// Env возвращает обязательную переменную окружения: без неё сервис не запускается.
func Env(key string) string {
	v := os.Getenv(key)
	if v == "" {
		panic("env " + key + " is required")
	}
	return v
}

// EnvList — переменная со списком значений через запятую.
func EnvList(key string) []string {
	out := []string{}
	for _, part := range strings.Split(Env(key), ",") {
		if p := strings.TrimSpace(part); p != "" {
			out = append(out, p)
		}
	}
	return out
}
