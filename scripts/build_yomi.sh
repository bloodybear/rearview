#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${1:-$(cd "$ROOT" && swift build --show-bin-path)}"
# GUI-launched rebuilds may have a minimal PATH.
GO_BIN="${GO:-}"
if [[ -z "$GO_BIN" ]]; then
  GO_BIN="$(command -v go || true)"
  if [[ -z "$GO_BIN" ]]; then
    for candidate in /opt/homebrew/bin/go /usr/local/bin/go /usr/local/go/bin/go \
      "$HOME/.local/share/rearview/toolchains/go/bin/go"; do
      if [[ -x "$candidate" ]]; then
        GO_BIN="$candidate"
        break
      fi
    done
  fi
fi
if [[ -z "$GO_BIN" ]] || ! command -v "$GO_BIN" >/dev/null 2>&1; then
  echo "error: Go 1.27+ is required to build Yomi; install Go or set GO=/absolute/path/to/go." >&2
  exit 1
fi
mkdir -p "$DEST"
cd "$ROOT/tools/yomi-bridge"
"$GO_BIN" mod verify
CGO_ENABLED=1 "$GO_BIN" build -mod=readonly -trimpath -buildmode=c-shared -o "$DEST/librearview_yomi.dylib" .

python3 "$ROOT/tools/yomi-bridge/manifest.py" "$GO_BIN" "$DEST"
