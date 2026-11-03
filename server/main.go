package main

import (
	"context"
	"flag"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
)

func main() {
	// Parse CLI flags and environment fallbacks
	portFlag := flag.String("port", getEnv("PORT", ":8765"), "Port to listen on (e.g. :8765)")
	bindFlag := flag.String("bind", getEnv("BIND_ADDR", "0.0.0.0"), "Bind IP address")
	tokenFlag := flag.String("token", getEnv("RELAY_AUTH_TOKEN", ""), "Secret authorization token")
	flag.Parse()

	// Ensure port has leading colon if only number provided
	port := *portFlag
	if !strings.HasPrefix(port, ":") {
		port = ":" + port
	}

	listenAddr := fmt.Sprintf("%s%s", *bindFlag, port)

	// Configure structured logger
	logger := slog.New(slog.NewTextHandler(os.Stdout, &slog.HandlerOptions{
		Level: slog.LevelInfo,
	}))
	slog.SetDefault(logger)

	hub := NewHub(*tokenFlag)

	mux := http.NewServeMux()
	mux.HandleFunc("/health", hub.HandleHealth)
	mux.HandleFunc("/ws", hub.HandleWS)

	server := &http.Server{
		Addr:              listenAddr,
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	// Channel to listen for OS interrupt / terminate signals
	stopChan := make(chan os.Signal, 1)
	signal.Notify(stopChan, os.Interrupt, syscall.SIGTERM)

	go func() {
		slog.Info("starting AirPaste Relay daemon",
			"addr", listenAddr,
			"auth_enabled", *tokenFlag != "",
		)
		if err := server.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			slog.Error("server fatal error", "err", err)
			os.Exit(1)
		}
	}()

	<-stopChan
	slog.Info("shutdown signal received, closing connections gracefully...")

	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	if err := server.Shutdown(shutdownCtx); err != nil {
		slog.Error("server forced shutdown", "err", err)
	}

	slog.Info("AirPaste Relay daemon stopped cleanly")
}

func getEnv(key, defaultVal string) string {
	if val := os.Getenv(key); val != "" {
		return val
	}
	return defaultVal
}
