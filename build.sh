#!/bin/bash
# One-step build: your ROM -> game library + assets -> signed Apple Vision Pro app (-> optional install).
#
#   ./build.sh --rom "/path/to/Super Mario 64 (USA).z64" --team ABCDE12345 --bundle-prefix com.yourname.mario64mr
#   ./build.sh ... --install <device UDID>       # also install it (see: xcrun devicectl list devices)
#   ./build.sh --team ... --skip-game            # rebuild only the app (game library already in build/)
#
# Everything is built under build/ (gitignored). Nothing ROM-derived ever leaves your Mac unless you install it.
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "$0")" && pwd)
cd "$REPO_ROOT"

ROM=""
TEAM=""
PREFIX=""
EMBED=1
DEVICE=""
SKIP_GAME=0
CONFIG=Release

usage() { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --rom) ROM="$2"; shift 2 ;;
        --team) TEAM="$2"; shift 2 ;;
        --bundle-prefix) PREFIX="$2"; shift 2 ;;
        --embed-data) EMBED="$2"; shift 2 ;;
        --install) DEVICE="$2"; shift 2 ;;
        --skip-game) SKIP_GAME=1; shift ;;
        --debug) CONFIG=Debug; shift ;;
        -h|--help) usage 0 ;;
        *) echo "Unknown option: $1" >&2; usage 1 ;;
    esac
done

die() { echo "error: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

# --- Requirements -----------------------------------------------------------------------------------------------
for tool in git make patch python3 xcodebuild xcrun; do
    command -v "$tool" >/dev/null || die "'$tool' not found. Install Xcode and its command line tools (xcode-select --install)."
done
command -v xcodegen >/dev/null || die "'xcodegen' not found. Install it with: brew install xcodegen"
xcrun --sdk xros --show-sdk-path >/dev/null 2>&1 || die "visionOS SDK not found. Install the visionOS platform in Xcode > Settings > Components."

# --- Signing config ---------------------------------------------------------------------------------------------
LOCAL=Config/Local.xcconfig
if [ -n "$TEAM" ] || [ -n "$PREFIX" ] || [ ! -f "$LOCAL" ]; then
    [ -n "$TEAM" ] || TEAM=$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' "$LOCAL" 2>/dev/null || true)
    [ -n "$PREFIX" ] || PREFIX=$(sed -n 's/^BUNDLE_ID_PREFIX *= *//p' "$LOCAL" 2>/dev/null || true)
    [ -n "$TEAM" ] || die "--team <Apple Developer Team ID> is required (Xcode > Settings > Accounts)."
    [ -n "$PREFIX" ] || die "--bundle-prefix <reverse-DNS prefix you own, e.g. com.yourname.mario64mr> is required."
    [ "$PREFIX" != "com.example.mario64mr" ] || die "Pick your own --bundle-prefix (com.example is not signable)."
    cat > "$LOCAL" <<EOF
// Written by build.sh (gitignored).
BUNDLE_ID_PREFIX = $PREFIX
DEVELOPMENT_TEAM = $TEAM
MARIO_EMBED_DATA = $EMBED
EOF
    echo "Wrote $LOCAL (bundle prefix $PREFIX, team $TEAM, embed data $EMBED)"
else
    sed -i '' "s/^MARIO_EMBED_DATA *=.*/MARIO_EMBED_DATA = $EMBED/" "$LOCAL"
fi

# --- Game library + assets from your ROM ------------------------------------------------------------------------
if [ "$SKIP_GAME" = 1 ]; then
    [ -d build/SM64Game.xcframework ] || die "--skip-game: build/SM64Game.xcframework not found; run once with --rom."
else
    [ -n "$ROM" ] || die "--rom <path to your Super Mario 64 (USA) .z64/.n64/.v64> is required."
    [ -f "$ROM" ] || die "ROM not found: $ROM"
    step "Fetching upstream Mario 64 MR (pinned revision)"
    tools/fetch_upstream.sh
    step "Building the game library and assets from your ROM (first run takes several minutes)"
    python3 tools/build_game.py --rom "$ROM" --platform all
fi
if [ "$EMBED" = 1 ] && [ ! -f build/base.zip ]; then
    die "build/base.zip not found (needed for --embed-data 1); run once with --rom."
fi

# --- App ----------------------------------------------------------------------------------------------------------
step "Generating the Xcode project"
xcodegen generate --quiet

step "Building the Vision Pro app ($CONFIG)"
xcodebuild -project Mario64MR.xcodeproj -scheme VisionHost -configuration "$CONFIG" \
    -destination 'generic/platform=visionOS' -derivedDataPath build/DerivedData-VisionOS \
    -allowProvisioningUpdates build -quiet
APP="build/DerivedData-VisionOS/Build/Products/$CONFIG-xros/Mario64MRVision.app"
[ -d "$APP" ] || die "Build finished but $APP is missing."
echo "Built $APP"

if [ -n "$DEVICE" ]; then
    step "Installing on $DEVICE"
    xcrun devicectl device install app --device "$DEVICE" "$APP"
fi

echo
echo "Done."
if [ -z "$DEVICE" ]; then
    echo "Install it with:  xcrun devicectl device install app --device <UDID> \"$APP\""
    echo "(list devices with: xcrun devicectl list devices)"
fi
if [ "$EMBED" = 0 ]; then
    echo "Then send build/base.zip to the headset (AirDrop / Files) and import it from the app's launcher window."
fi
