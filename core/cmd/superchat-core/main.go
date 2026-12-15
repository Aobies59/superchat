// superchat-core runs Beeper's bridge connectors in one local process and serves the Superchat app
// over a Unix socket (see service/rpc.go for the protocol).
package main

import (
	"context"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/rs/zerolog"

	"superchat/core/service"
)

func defaultDataDir() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, "Library", "Application Support", "Superchat")
}

func main() {
	dataDir := flag.String("data", defaultDataDir(), "data folder")
	verbose := flag.Bool("v", false, "also log to stderr")
	flag.Parse()

	if err := os.MkdirAll(filepath.Join(*dataDir, "logs"), 0o700); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	logFile, err := os.OpenFile(filepath.Join(*dataDir, "logs", "core.log"), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	var out io.Writer = logFile
	if *verbose {
		out = zerolog.MultiLevelWriter(logFile, zerolog.ConsoleWriter{Out: os.Stderr, TimeFormat: time.TimeOnly})
	}
	log := zerolog.New(out).With().Timestamp().Logger().Level(zerolog.DebugLevel)
	zerolog.DefaultContextLogger = &log

	svc, err := service.New(*dataDir, log, networks)
	if err != nil {
		log.Fatal().Err(err).Msg("Failed to initialize")
	}
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer cancel()

	server := service.NewServer(svc)
	socketPath := filepath.Join(*dataDir, "core.sock")
	serveErr := make(chan error, 1)
	go func() { serveErr <- server.Serve(ctx, socketPath) }()
	log.Info().Str("socket", socketPath).Msg("Listening")

	svc.Start(ctx)
	log.Info().Msg("All networks started")

	select {
	case <-ctx.Done():
	case err = <-serveErr:
		if err != nil {
			log.Err(err).Msg("Server failed")
		}
	}
	log.Info().Msg("Shutting down")
	svc.Stop()
}
