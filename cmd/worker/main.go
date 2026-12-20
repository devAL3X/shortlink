// Команда worker — потребитель событий кликов из RabbitMQ:
// инкрементирует счётчики и пишет журнал событий в PostgreSQL.
package main

import (
	"context"
	"log/slog"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/devAL3X/shortlink/internal/config"
	"github.com/devAL3X/shortlink/internal/events"
	"github.com/devAL3X/shortlink/internal/store"
)

func main() {
	log := slog.New(slog.NewTextHandler(os.Stdout, nil))
	slog.SetDefault(log)

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	pg, err := store.New(ctx, config.Env("DATABASE_URL",
		"postgres://shortlink:shortlink@postgres-primary:5432/shortlink"))
	if err != nil {
		log.Error("connect postgres", "err", err)
		os.Exit(1)
	}
	defer pg.Close()

	rabbit := events.New(
		config.EnvList("RABBIT_ADDRS", "rabbitmq1:5672,rabbitmq2:5672,rabbitmq3:5672"),
		config.Env("RABBIT_USER", "app"),
		config.Env("RABBIT_PASS", "app"),
		log,
	)
	defer rabbit.Close()

	// Клики агрегируются по коду и записываются пачкой: одна транзакция
	// на каждые flushInterval или batch событий — иначе при высокой
	// нагрузке worker отстаёт от очереди (тысячи однорядных UPDATE в секунду).
	const (
		batch         = 2000
		flushInterval = 500 * time.Millisecond
	)
	clicks := make(chan string, batch)
	done := make(chan struct{})
	go func() {
		defer close(done)
		counts := map[string]int{}
		tick := time.NewTicker(flushInterval)
		defer tick.Stop()
		flush := func() {
			if err := pg.RecordClicks(ctx, counts); err != nil {
				log.Error("record clicks", "err", err)
			}
			clear(counts)
		}
		for {
			select {
			case <-ctx.Done():
				flush()
				return
			case code, ok := <-clicks:
				if !ok { // очередь закрыта — Consumer закончил работу
					flush()
					return
				}
				counts[code]++
				if len(counts) >= batch {
					flush()
				}
			case <-tick.C:
				flush()
			}
		}
	}()
	handle := func(_ context.Context, code string) {
		select {
		case clicks <- code:
		default:
			log.Warn("click dropped: worker queue is full")
		}
	}
	log.Info("worker started")
	err = rabbit.ConsumeClicked(ctx, handle)
	close(clicks)
	<-done // дожидаемся записи накопленных кликов
	if err != nil && ctx.Err() == nil {
		log.Error("worker stopped", "err", err)
		os.Exit(1)
	}
	log.Info("worker stopped")
}
