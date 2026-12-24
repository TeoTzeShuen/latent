#!/usr/bin/env bash
set -euo pipefail

# Packages the release SwiftPM build of Latent into a double-clickable macOS dist/Latent.app bundle
# (zero Xcode required), with latent-mcp, the server AI agents connect to, next to it in the bundle.
# LibRaw and the libraries it needs are bundled too (downloaded once), so the app runs without Homebrew.
#
# Usage:
#   ./scripts/bundle-app.sh             # build release + create dist/Latent.app
#   ./scripts/bundle-app.sh --no-build  # reuse existing .build/release/Latent and latent-mcp
#   ./scripts/bundle-app.sh --install   # also install to /Applications/Latent.app
#   ./scripts/bundle-app.sh --zip       # also create dist/Latent-<version>.zip for a GitHub release

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

DO_BUILD=1
DO_INSTALL=0
DO_ZIP=0
for arg in "$@"; do
    case "$arg" in
        --no-build) DO_BUILD=0 ;;
        --install)  DO_INSTALL=1 ;;
        --zip)      DO_ZIP=1 ;;
        -h|--help)
            sed -n '4,12p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

APP_NAME="Latent"
MCP_NAME="latent-mcp"
BUNDLE_ID="com.latent.filmsimulation"
VERSION="1.0.0-rc.1"
BUILD_NUM="1"
MIN_MACOS="26.0"
INSTALL_DIR="/Applications"
INSTALLED_APP="$INSTALL_DIR/${APP_NAME}.app"

# Homebrew's macOS 26 builds of LibRaw and the libraries it needs. The ones installed on this Mac are built for its own macOS version.
# Formula, version, library, SHA-256 of the arm64_tahoe bottle (from https://formulae.brew.sh/api/formula/<formula>.json).
LIBRAW_VERSION="0.22.3"
BUNDLED_LIBS=(
    "libraw $LIBRAW_VERSION libraw.25.dylib d1eb97ac93caeff19b655788fc2e57762f80e869ce30b5e0ff15fc787b42ed75"
    "little-cms2 2.20 liblcms2.2.dylib c434b974c1afdc696c5475a743081cda752c842a7645eed54235b874df2b8175"
    "libomp 23.1.8 libomp.dylib 211399390bff43a0e62f556f4d08bfea51662340f1474d0afc707d187d09e39f"
    "jpeg-turbo 3.2.2 libjpeg.8.dylib d867d0cb08cfb5cb393179bfff6ebb58ee3ba7e19d50c2023addd91ac6074ced"
)

# The app is compiled against the installed LibRaw's headers, which have to match the bundled library.
INSTALLED_LIBRAW="$(pkg-config --modversion libraw)"
if [[ "$INSTALLED_LIBRAW" != "$LIBRAW_VERSION" ]]; then
    echo "Error: Homebrew has LibRaw $INSTALLED_LIBRAW, this script bundles $LIBRAW_VERSION. Update LIBRAW_VERSION and BUNDLED_LIBS in $0." >&2
    exit 1
fi

# By path: a copy running from dist/ or elsewhere doesn't matter.
refuse_while_running() {
    if ps -axww -o comm= | grep -Fx "$INSTALLED_APP/Contents/MacOS/$APP_NAME" >/dev/null; then
        echo "Error: $INSTALLED_APP is running. Quit it, then run this again. Nothing was installed." >&2
        exit 1
    fi
}

if [[ "$DO_INSTALL" -eq 1 ]]; then
    refuse_while_running
fi

if [[ "$DO_BUILD" -eq 1 ]]; then
    echo "==> Building release binary (swift build -c release --product $APP_NAME)..."
    swift build -c release --product "$APP_NAME"
    echo "==> Building release binary (swift build -c release --product $MCP_NAME)..."
    swift build -c release --product "$MCP_NAME"
fi

BIN_PATH=".build/release/$APP_NAME"
if [[ ! -x "$BIN_PATH" ]]; then
    echo "Error: Release binary not found at $BIN_PATH" >&2
    exit 1
fi
MCP_PATH=".build/release/$MCP_NAME"
if [[ ! -x "$MCP_PATH" ]]; then
    echo "Error: Release binary not found at $MCP_PATH (run without --no-build)." >&2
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
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
LICENSES_DIR="$RESOURCES_DIR/Licenses"

echo "==> Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR" "$LICENSES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$MCP_PATH" "$MACOS_DIR/$MCP_NAME"
chmod +x "$MACOS_DIR/$MCP_NAME"

# The debug symbols hold the paths of the build folder, with the user's name.
strip -S "$MACOS_DIR/$APP_NAME" "$MACOS_DIR/$MCP_NAME"

echo "==> Bundling LibRaw and the libraries it needs..."
BOTTLES_DIR=".build/bottles"
mkdir -p "$BOTTLES_DIR"
cp LICENSE "$LICENSES_DIR/Latent.txt"
for entry in "${BUNDLED_LIBS[@]}"; do
    read -r formula version library sha <<< "$entry"
    bottle="$BOTTLES_DIR/$formula-$version-$sha.tar.gz"
    if [[ ! -f "$bottle" ]]; then
        # "QQ==" is the public token for Homebrew's downloads.
        curl -fsSL -H "Authorization: Bearer QQ==" -o "$bottle.part" "https://ghcr.io/v2/homebrew/core/$formula/blobs/sha256:$sha"
        mv "$bottle.part" "$bottle"
    fi
    if ! echo "$sha  $bottle" | shasum -a 256 -c - >/dev/null; then
        echo "Error: $bottle is damaged. Delete it and run this again." >&2
        exit 1
    fi
    unpacked="$(mktemp -d)"
    tar -xzf "$bottle" -C "$unpacked"
    cp -L "$unpacked/$formula/$version/lib/$library" "$FRAMEWORKS_DIR/$library"
    chmod 755 "$FRAMEWORKS_DIR/$library"
    for license in "$unpacked/$formula/$version"/{COPYRIGHT,LICENSE}*; do
        if [[ -f "$license" ]]; then
            cp "$license" "$LICENSES_DIR/$formula-$(basename "$license")"
        fi
    done
    rm -rf "$unpacked"
done
cat > "$LICENSES_DIR/README.txt" <<EOF
Latent is under the MIT License (Latent.txt).

Contents/Frameworks holds these libraries as built by Homebrew. Only the paths where they look for each other were changed.
They can be replaced with other builds of the same versions; sign the app again afterwards.

$(for entry in "${BUNDLED_LIBS[@]}"; do read -r formula version library _ <<< "$entry"; echo "- $formula $version ($library)"; done)

LibRaw is used under the LGPL 2.1. Its source code: https://www.libraw.org/data/LibRaw-$LIBRAW_VERSION.tar.gz
This software is based in part on the work of the Independent JPEG Group.
EOF

# Points the app and the libraries at the bundled copies instead of Homebrew's folders.
linked_libraries() { otool -L "$1" | awk 'NR > 1 {print $1}'; }
for binary in "$MACOS_DIR/$APP_NAME" "$FRAMEWORKS_DIR"/*.dylib; do
    changes=()
    for linked in $(linked_libraries "$binary"); do
        if [[ -f "$FRAMEWORKS_DIR/$(basename "$linked")" ]]; then
            changes+=(-change "$linked" "@executable_path/../Frameworks/$(basename "$linked")")
        fi
    done
    if [[ "$binary" == *.dylib ]]; then
        changes+=(-id "@executable_path/../Frameworks/$(basename "$binary")")
    fi
    # The app is signed again below.
    install_name_tool "${changes[@]}" "$binary" 2> >(grep -v "will invalidate the code signature" >&2)
done

# The app must start on any Mac with $MIN_MACOS, so nothing may be missing from the bundle or need a newer macOS.
for binary in "$MACOS_DIR"/* "$FRAMEWORKS_DIR"/*.dylib; do
    for linked in $(linked_libraries "$binary"); do
        case "$linked" in
            /usr/lib/*|/System/Library/*) ;;
            @executable_path/../Frameworks/*) [[ -f "$FRAMEWORKS_DIR/$(basename "$linked")" ]] || { echo "Error: $linked is missing." >&2; exit 1; } ;;
            *) echo "Error: $binary needs $linked, which isn't bundled." >&2; exit 1 ;;
        esac
    done
    needs="$(vtool -show-build "$binary" | awk '/ minos / {print $2; exit}')"
    if [[ "$(printf '%s\n' "$needs" "$MIN_MACOS" | sort -V | tail -1)" != "$MIN_MACOS" ]]; then
        echo "Error: $binary needs macOS $needs; the app supports $MIN_MACOS and later." >&2
        exit 1
    fi
done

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
    <string>${MIN_MACOS}</string>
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

codesign --verify --deep --strict "$APP_DIR"

echo "==> Created $APP_DIR"

if [[ "$DO_ZIP" -eq 1 ]]; then
    ZIP_PATH="$ROOT_DIR/dist/${APP_NAME}-${VERSION}.zip"
    rm -f "$ZIP_PATH"
    ditto -c -k --norsrc --noextattr --keepParent "$APP_DIR" "$ZIP_PATH"
    echo "==> Created $ZIP_PATH"
fi

if [[ "$DO_INSTALL" -eq 1 ]]; then
    echo "==> Installing to $INSTALLED_APP..."
    # The new app is copied next to the old one first, so a failed copy changes nothing and the swap is two renames.
    STAGING="$(mktemp -d "$INSTALL_DIR/.${APP_NAME}-install.XXXXXX")"
    # Runs however the script ends: puts the old app back if the new one didn't get there.
    finish_install() {
        if [[ -e "$STAGING/old.app" && ! -e "$INSTALLED_APP" ]] && ! mv "$STAGING/old.app" "$INSTALLED_APP"; then
            echo "Error: could not put the old app back. It is in $STAGING/old.app." >&2
            return
        fi
        rm -rf "$STAGING"
    }
    trap finish_install EXIT
    trap 'exit 130' INT TERM HUP
    cp -R "$APP_DIR" "$STAGING/new.app"
    # The build takes minutes; the app may have been opened meanwhile.
    refuse_while_running
    if [[ -e "$INSTALLED_APP" ]]; then
        mv "$INSTALLED_APP" "$STAGING/old.app"
    fi
    mv "$STAGING/new.app" "$INSTALLED_APP"
    echo "==> Installed $INSTALLED_APP"
fi
