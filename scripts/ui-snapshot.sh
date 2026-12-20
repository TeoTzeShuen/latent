#!/bin/bash
# Screenshot every Latent window for UI before/after comparisons.
#
#   scripts/ui-snapshot.sh <out-dir> [file-to-open] [--keep]
#
# Launches dist/Latent.app (build it first with scripts/bundle-app.sh) with a throwaway catalog
# (LATENT_CATALOG_DIR), so the real Light Table is never touched. Opens the given file
# (default samples/sampleiPhone.dng), waits for it to decode, saves one PNG per window, then quits
# that instance unless --keep is passed (to set up a state by hand, then run with --none to capture).
# UI_SNAPSHOT_WAIT=<s> waits longer; UI_SNAPSHOT_ADDONS_DIR=<dir> uses that add-ons folder.
set -euo pipefail

cd "$(dirname "$0")/.."
OUT="${1:?usage: scripts/ui-snapshot.sh <out-dir> [file-to-open] [--keep]}"
FILE="${2:-samples/sampleiPhone.dng}"
KEEP="${3:-}"
APP="$PWD/dist/Latent.app"
WAIT="${UI_SNAPSHOT_WAIT:-6}"
mkdir -p "$OUT"

list_windows() {
    swift - <<'EOF'
import CoreGraphics
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
for w in list where (w["kCGWindowOwnerName"] as? String) == "Latent" && (w["kCGWindowLayer"] as? Int) == 0 {
    print("\(w["kCGWindowNumber"]!)\t\(w["kCGWindowName"] as? String ?? "window")")
}
EOF
}

STARTED_PID=""
if [[ "$FILE" != "--none" ]]; then
    if pgrep -f "$APP/Contents/MacOS/Latent" >/dev/null; then
        echo "A dist/Latent.app instance is already running; quit it first." >&2
        exit 1
    fi
    CATALOG="$(mktemp -d -t latent-ui-snapshot)"
    ENV_ARGS=(--env "LATENT_CATALOG_DIR=$CATALOG")
    # Optional: a throwaway add-ons folder (e.g. many stocks for a load test) instead of the real one.
    [[ -n "${UI_SNAPSHOT_ADDONS_DIR:-}" ]] && ENV_ARGS+=(--env "LATENT_ADDONS_DIR=$UI_SNAPSHOT_ADDONS_DIR")
    open -n "${ENV_ARGS[@]}" -a "$APP" "$FILE"
    sleep "$WAIT"
    STARTED_PID="$(pgrep -n -f "$APP/Contents/MacOS/Latent" || true)"
fi

COUNT=0
while IFS=$'\t' read -r ID NAME; do
    [[ -z "$ID" ]] && continue
    SAFE="$(echo "$NAME" | tr -c 'A-Za-z0-9._-' '_' | sed 's/_*$//')"
    if screencapture -x -o -l "$ID" "$OUT/${SAFE:-window}.png"; then
        echo "saved $OUT/${SAFE:-window}.png"
        COUNT=$((COUNT + 1))
    else
        echo "could not capture window $ID ($NAME)" >&2
    fi
done < <(list_windows)
[[ $COUNT -eq 0 ]] && echo "No Latent windows found." >&2

if [[ -n "$STARTED_PID" && "$KEEP" != "--keep" ]]; then
    kill "$STARTED_PID" 2>/dev/null || true
    rm -rf "$CATALOG"
fi
