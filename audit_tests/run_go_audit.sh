#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/airpaste-go-audit.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

cp "$ROOT"/server/*.go "$ROOT"/server/go.mod "$ROOT"/server/go.sum "$TMP_DIR"/
cp "$ROOT"/audit_tests/go/relay_audit_test.go "$TMP_DIR"/

cd "$TMP_DIR"
go test -race -count=1 "$@" ./...
