#!/usr/bin/env bash
set -euo pipefail

# Packages the release SwiftPM build of Latent into a double-clickable macOS dist/Latent.app bundle
# (zero Xcode required).
#
# Usage:
#   ./scripts/bundle-app.sh             # build release + create dist/Latent.app
#   ./scripts/bundle-app.sh --no-build  # reuse existing .build/release/Latent
#   ./scripts/bundle-app.sh --install   # also install to /Applications/Latent.app

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

DO_BUILD=1
DO_INSTALL=0
for arg in "$@"; do
    case "$arg" in
        --no-build) DO_BUILD=0 ;;
        --install)  DO_INSTALL=1 ;;
        -h|--help)
            sed -n '3,10p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

APP_NAME="Latent"
BUNDLE_ID="com.latent.filmsimulation"
VERSION="0.3.0"
BUILD_NUM="1"

if [[ "$DO_BUILD" -eq 1 ]]; then
    echo "==> Building release binary (swift build -c release --product $APP_NAME)..."
    swift build -c release --product "$APP_NAME"
fi

BIN_PATH=".build/release/$APP_NAME"
if [[ ! -x "$BIN_PATH" ]]; then
    echo "Error: Release binary not found at $BIN_PATH" >&2
    exit 1
fi

# macOS runs an app stamped with an SDK older than 26 in the pre-Liquid Glass look, without any warning.
SDK_STAMP="$(vtool -show-build "$BIN_PATH" | awk '/ sdk / {print $2; exit}')"
if [[ "${SDK_STAMP%%.*}" -lt 26 ]]; then
    echo "Error: $BIN_PATH is stamped sdk $SDK_STAMP; Liquid Glass needs 26 or later (see docs/specs/liquid-glass.md)." >&2
    exit 1
fi

APP_DIR="$ROOT_DIR/dist/${APP_NAME}.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

# Copy SwiftPM resource bundles so Bundle.module resolves natively inside Contents/Resources/.
for bundle in .build/release/*.bundle; do
    if [[ -d "$bundle" ]]; then
        cp -R "$bundle" "$RESOURCES_DIR/"
    fi
done

# FilmSimCore's bundle holds the Metal shaders and core profiles; the app cannot run without it.
CORE_BUNDLE="FilmSimulation_FilmSimCore.bundle"
if [[ ! -d ".build/release/$CORE_BUNDLE" ]]; then
    echo "Error: $CORE_BUNDLE not found in .build/release (run without --no-build)." >&2
    exit 1
fi
if [[ ! -d "$RESOURCES_DIR/$CORE_BUNDLE" ]]; then
    echo "Error: $CORE_BUNDLE was not copied into $RESOURCES_DIR." >&2
    exit 1
fi

# The layered Liquid Glass icon, compiled by scripts/make_icon.py and committed so this script needs no Xcode.
cp "Assets/Assets.car" "$RESOURCES_DIR/Assets.car"

# Copy AppIcon.icns (or generate from AppIcon.png if only PNG is present).
ICON_ICNS="Sources/Latent/Resources/AppIcon.icns"
ICON_PNG="Sources/Latent/Resources/AppIcon.png"
if [[ -f "$ICON_ICNS" ]]; then
    cp "$ICON_ICNS" "$RESOURCES_DIR/AppIcon.icns"
elif [[ -f "$ICON_PNG" ]]; then
    echo "==> Generating AppIcon.icns from $ICON_PNG..."
    ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$ICONSET_DIR"
    for size in 16 32 128 256 512; do
        sips -z "$size" "$size" "$ICON_PNG" --out "$ICONSET_DIR/icon_${size}x${size}.png" >/dev/null
        size2=$((size * 2))
        sips -z "$size2" "$size2" "$ICON_PNG" --out "$ICONSET_DIR/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"
    rm -rf "$(dirname "$ICONSET_DIR")"
fi

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUM}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.photography</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Camera RAW Image</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.camera-raw-image</string>
                <string>com.adobe.raw-image</string>
                <string>com.sony.arw-raw-image</string>
                <string>com.canon.cr2-raw-image</string>
                <string>com.canon.cr3-raw-image</string>
                <string>com.nikon.raw-image</string>
                <string>com.fuji.raw-image</string>
                <string>com.olympus.raw-image</string>
                <string>com.panasonic.rw2-raw-image</string>
                <string>com.ilm.openexr-image</string>
                <string>public.tiff</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
EOF

echo -n "APPL????" > "$CONTENTS_DIR/PkgInfo"

echo "==> Ad-hoc code signing $APP_DIR..."
codesign --force --deep --sign - "$APP_DIR"

echo "==> Created $APP_DIR"

if [[ "$DO_INSTALL" -eq 1 ]]; then
    echo "==> Installing to /Applications/${APP_NAME}.app..."
    rm -rf "/Applications/${APP_NAME}.app"
    cp -R "$APP_DIR" "/Applications/${APP_NAME}.app"
    echo "==> Installed /Applications/${APP_NAME}.app"
fi
