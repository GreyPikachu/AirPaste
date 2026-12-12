package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

func main() {
	if err := run(os.Args[1:], os.Stdout); err != nil {
		slog.Error("relay startup failed", "err", err)
		os.Exit(1)
	}
}

func run(args []string, out io.Writer) error {
	// Parse CLI flags and environment fallbacks.
	flags := flag.NewFlagSet("airpaste-relay", flag.ContinueOnError)
	flags.SetOutput(out)
	portFlag := flags.String("port", getEnv("PORT", ":8765"), "Port to listen on (e.g. :8765)")
	bindFlag := flags.String("bind", getEnv("BIND_ADDR", "0.0.0.0"), "Bind IP address")
	tokenFlag := flags.String("token", getEnv("RELAY_AUTH_TOKEN", ""), "Secret authorization token (prefer -token-file)")
	tokenFileFlag := flags.String("token-file", getEnv("RELAY_AUTH_TOKEN_FILE", ""), "File containing the secret authorization token")
	originsFlag := flags.String("allowed-origins", getEnv("RELAY_ALLOWED_ORIGINS", ""), "Comma-separated Origin host allowlist (e.g. relay.example.com,*.example.com)")
	if err := flags.Parse(args); err != nil {
		return err
	}

	// Fail closed: a relay without a configured token must never start.
	token, err := resolveAuthToken(*tokenFlag, *tokenFileFlag)
	if err != nil {
		return err
	}
	allowedOrigins, err := parseAllowedOrigins(*originsFlag)
	if err != nil {
		return err
	}

	// Ensure port has leading colon if only number provided
	port := *portFlag
	if !strings.HasPrefix(port, ":") {
		port = ":" + port
	}

	listenAddr := fmt.Sprintf("%s%s", *bindFlag, port)

	// Configure structured logger
	logger := slog.New(slog.NewTextHandler(out, &slog.HandlerOptions{
		Level: slog.LevelInfo,
	}))
	slog.SetDefault(logger)

	hub := NewHub(token, allowedOrigins...)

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
	defer signal.Stop(stopChan)

	serverErr := make(chan error, 1)
	go func() {
		slog.Info("starting AirPaste Relay daemon",
			"addr", listenAddr,
			"auth_enabled", true,
			"allowed_origins", len(allowedOrigins),
		)
		if err := server.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			serverErr <- err
		}
	}()

	select {
	case err := <-serverErr:
		return fmt.Errorf("server fatal error: %w", err)
	case <-stopChan:
	}

	slog.Info("shutdown signal received, closing connections gracefully...")

	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	if err := server.Shutdown(shutdownCtx); err != nil {
		slog.Error("server forced shutdown", "err", err)
	}

	slog.Info("AirPaste Relay daemon stopped cleanly")
	return nil
}

// resolveAuthToken returns a non-empty token from an explicit flag value or a
// token file. It fails closed when neither source provides a token.
func resolveAuthToken(flagToken, tokenFile string) (string, error) {
	if token := strings.TrimSpace(flagToken); token != "" {
		return token, nil
	}
	if strings.TrimSpace(tokenFile) == "" {
		return "", errors.New("relay auth token is required: set -token-file, -token, or RELAY_AUTH_TOKEN")
	}

	data, err := os.ReadFile(tokenFile)
	if err != nil {
		return "", fmt.Errorf("read auth token file %q: %w", tokenFile, err)
	}
	token := strings.TrimSpace(string(data))
	if token == "" {
		return "", fmt.Errorf("auth token file %q is empty", tokenFile)
	}
	return token, nil
}

// parseAllowedOrigins parses an explicit Origin host allowlist. Wildcards are
// limited to host patterns such as *.example.com; a bare "*" is rejected.
func parseAllowedOrigins(raw string) ([]string, error) {
	var origins []string
	for _, part := range strings.Split(raw, ",") {
		origin := strings.TrimSpace(part)
		if origin == "" {
			continue
		}
		if origin == "*" {
			return nil, errors.New(`wildcard origin "*" is not allowed; configure explicit Origin hosts`)
		}
		if strings.Contains(origin, "://") {
			u, err := url.Parse(origin)
			if err != nil || u.Host == "" {
				return nil, fmt.Errorf("invalid allowed origin %q", origin)
			}
			origin = u.Host
		}
		if _, err := filepath.Match(origin, "host.invalid"); err != nil {
			return nil, fmt.Errorf("invalid allowed origin pattern %q: %w", origin, err)
		}
		origins = append(origins, origin)
	}
	return origins, nil
}

func getEnv(key, defaultVal string) string {
	if val := os.Getenv(key); val != "" {
		return val
	}
	return defaultVal
}
