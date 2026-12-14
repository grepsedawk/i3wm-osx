#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET="${TARGET:-$(brew --prefix)/opt/i3wm-osx/i3wm-osx.app}"

if [[ ! -d "$TARGET" ]]; then
    echo "target bundle not found: $TARGET" >&2
    exit 1
fi

"$ROOT/build-app.sh"

# Stage beside the target so the swap is atomic on the same filesystem.
STAGE="${TARGET}.new.$$"
BACKUP="${TARGET}.old.$$"
trap 'rm -rf "$STAGE" "$BACKUP"' EXIT

cp -R "$ROOT/build/i3wm-osx.app" "$STAGE"
mv "$TARGET" "$BACKUP"
if ! mv "$STAGE" "$TARGET"; then
    mv "$BACKUP" "$TARGET"
    exit 1
fi
rm -rf "$BACKUP"

# i3-msg exits non-zero when the daemon execs in place before replying.
"$TARGET/Contents/MacOS/i3-msg" restart || true
