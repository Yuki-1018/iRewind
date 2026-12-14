#!/bin/sh
# Fetch the FairPlayed decryption core at build time instead of vendoring
# it: upstream (https://github.com/morzelowski/FairPlayed) publishes no
# license, so this repository does not redistribute its source. The
# pinned commit is cloned, fpcore.{c,h} are copied to
# ThirdParty/FairPlayed/ (gitignored), and patches/fairplayed.patch
# (iRewind's small deviations) is applied.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
DEST="$ROOT/ThirdParty/FairPlayed"
COMMIT="bad7df138839b5e0ac8b9f20cc4689140b8436fb"
if [ -f "$DEST/.fetched-$COMMIT" ] && [ "${1:-}" != "--force" ]; then
  echo "[*] FairPlayed core already fetched ($COMMIT)"
  exit 0
fi
TMP=$(mktemp -d "${TMPDIR:-/tmp}/irewind-fairplayed.XXXXXX")
trap 'rm -rf "$TMP"' EXIT HUP INT TERM
echo "[*] Cloning FairPlayed @ ${COMMIT}..."
git clone -q https://github.com/morzelowski/FairPlayed.git "$TMP/FairPlayed"
git -C "$TMP/FairPlayed" checkout -q "$COMMIT"
mkdir -p "$DEST"
cp "$TMP/FairPlayed/FairPlayed/FairPlayed/fpcore.c" "$TMP/FairPlayed/FairPlayed/FairPlayed/fpcore.h" "$DEST/"
echo "[*] Applying patches/fairplayed.patch..."
(cd "$DEST" && patch -p1 --no-backup-if-mismatch < "$ROOT/patches/fairplayed.patch")
touch "$DEST/.fetched-$COMMIT"
echo "[*] FairPlayed core ready in ThirdParty/FairPlayed/"
