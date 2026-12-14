#!/bin/sh
# Package .theos/obj/debug/iRewind.app as an unsigned IPA:
#   dist/iRewind-unsigned.ipa  (Payload/iRewind.app, _CodeSignature removed)
# Sign the result with your own tool (AltStore / Sideloadly / TrollStore …).
# Usage: make && make ipa     (optional: APP=/path/to/iRewind.app)
set -eu

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
APP=${APP:-"$ROOT/.theos/obj/debug/iRewind.app"}
OUT_DIR="$ROOT/dist"
OUT="$OUT_DIR/iRewind-unsigned.ipa"

[ -d "$APP" ] || { echo "app bundle not found: $APP (run make first)" >&2; exit 1; }
[ -x "$APP/iRewind" ] || { echo "executable missing: $APP/iRewind" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/irewind-ipa.XXXXXX")
trap 'rm -rf "$WORK"' EXIT HUP INT TERM
mkdir -p "$WORK/Payload" "$OUT_DIR"
cp -R "$APP" "$WORK/Payload/iRewind.app"
# Strip any signature/provisioning so the IPA is unsigned.
rm -rf "$WORK/Payload/iRewind.app/_CodeSignature" \
       "$WORK/Payload/iRewind.app/embedded.mobileprovision"

rm -f "$OUT"
if command -v zip >/dev/null 2>&1; then
  (cd "$WORK" && zip -qry "$OUT" Payload)
else
  python3 - "$WORK" "$OUT" <<'PYEOF'
import os, sys, zipfile
root, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for base, dirs, files in os.walk(root):
        for name in dirs + files:
            p = os.path.join(base, name)
            arc = os.path.relpath(p, root)
            if os.path.islink(p):
                zi = zipfile.ZipInfo(arc + ("/" if os.path.isdir(p) else ""))
                zi.external_attr = 0o120777 << 16
                z.writestr(zi, os.readlink(p))
            elif os.path.isdir(p):
                zi = zipfile.ZipInfo(arc + "/")
                zi.external_attr = 0o40755 << 16
                z.writestr(zi, "")
            else:
                zi = zipfile.ZipInfo(arc)
                zi.external_attr = (0o100755 if os.access(p, os.X_OK) else 0o100644) << 16
                z.writestr(zi, open(p, "rb").read())
PYEOF
fi
echo "unsigned IPA: $OUT"
ls -lh "$OUT"
