#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/.build/EdgeSpotify.app"
INSTALL="/Applications/EdgeSpotify.app"

"$ROOT/Scripts/build.sh"

# Prefer a lasting install so login items survive reboot (/tmp and .build do not).
# The app ignores SIGTERM, so ask it to quit and only force it if it hangs.
if pgrep -x boringNotch >/dev/null; then
  osascript -e 'tell application id "com.byralf.edgespotify" to quit' >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5; do pgrep -x boringNotch >/dev/null || break; sleep 1; done
  pkill -9 -x boringNotch 2>/dev/null || true
fi
rm -rf "$INSTALL"
cp -R "$APP" "$INSTALL"
open "$INSTALL"

echo "Installed and launched $INSTALL"
