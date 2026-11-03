#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

OUTPUT_NAME="airpaste-relay-linux-amd64"

echo "=================================================="
echo "==> Building AirPaste Relay daemon (Linux amd64)..."
echo "=================================================="

# Zero CGO, strip symbols (-s -w), trim paths for reproducible static build
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build \
    -trimpath \
    -ldflags="-s -w" \
    -o "$OUTPUT_NAME" .

chmod +x "$OUTPUT_NAME"

echo "==> Build completed successfully!"
echo "    Artifact: $SCRIPT_DIR/$OUTPUT_NAME"
if command -v ls >/dev/null 2>&1; then
    ls -lh "$OUTPUT_NAME"
fi
