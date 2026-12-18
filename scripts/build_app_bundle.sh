#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> Building VeloApp (release)..."
swift build -c release --product VeloApp

BIN_DIR="$(swift build -c release --show-bin-path)"
BUILT_BIN="$BIN_DIR/VeloApp"
if [[ ! -x "$BUILT_BIN" ]]; then
    echo "ERROR: Built binary not found at $BUILT_BIN" >&2
    exit 1
fi

APP_DIR="$ROOT_DIR/build/VeloFS.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BUILT_BIN" "$MACOS_DIR/VeloFS"
chmod 755 "$MACOS_DIR/VeloFS"

printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>VeloFS</string>
    <key>CFBundleIdentifier</key>
    <string>com.velofs.VeloFS</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>VeloFS</string>
    <key>CFBundleDisplayName</key>
    <string>VeloFS</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
PLIST

METAL_SRC="$ROOT_DIR/Sources/VeloApp/Shaders/VeloShaders.metal"
if [[ -f "$METAL_SRC" ]]; then
    cp "$METAL_SRC" "$RESOURCES_DIR/VeloShaders.metal"
    TMP_AIR="$(mktemp /tmp/velo_shaders.XXXXXX).air"
    if xcrun -sdk macosx metal -c "$METAL_SRC" -o "$TMP_AIR" >/dev/null 2>&1 && \
       xcrun -sdk macosx metallib "$TMP_AIR" -o "$RESOURCES_DIR/default.metallib" >/dev/null 2>&1; then
        echo "==> Compiled Metal library: $RESOURCES_DIR/default.metallib"
    else
        echo "==> Note: xcrun metal toolchain unavailable; skipping default.metallib (runtime Metal shader compilation is active)"
        rm -f "$RESOURCES_DIR/default.metallib"
    fi
    rm -f "$TMP_AIR"
fi

echo "==> Ad-hoc signing $APP_DIR..."
codesign --force --deep --sign - "$APP_DIR"

echo "==> Verifying signature..."
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "==> Successfully assembled and verified: $APP_DIR"
