#!/bin/sh
# App icons are stored as base64 text (Resources/Icon-*.png.b64) so the
# repository stays text-only; decode them before building.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
for f in "$ROOT"/Resources/Icon-*.png.b64; do
  out=${f%.b64}
  if [ ! -f "$out" ]; then
    if base64 --decode < "$f" > "$out" 2>/dev/null; then :; else base64 -D < "$f" > "$out"; fi
    echo "[*] decoded $(basename "$out")"
  fi
done
