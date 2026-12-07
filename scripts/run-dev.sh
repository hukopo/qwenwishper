#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT_DIR/dist/QwenWhisper.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
EXECUTABLE_NAME="QwenWhisperApp"
BUNDLE_ID="com.hukopo.qwenwhisper"

# MLX Metal shader library – required for Qwen (GPU inference).
# Cached in .build/ so it survives swift build cleans but not git cleans.
MLX_METALLIB_CACHE="$ROOT_DIR/.build/mlx.metallib"
# Version must match mlx-swift in Package.resolved.
MLX_VERSION="0.32.2"
MLX_WHEEL_URL="https://files.pythonhosted.org/packages/f7/ab/ba1952908c5d2a5070cf1cfbfea0161c4751ea62299e2776819810917483/mlx_metal-${MLX_VERSION}-py3-none-macosx_14_0_arm64.whl"

ensure_mlx_metallib() {
  if [[ -f "$MLX_METALLIB_CACHE" ]]; then
    echo "✓ mlx.metallib cached at .build/mlx.metallib"
    return
  fi

  # Check if full Xcode is available – it can compile shaders natively.
  if xcrun -sdk macosx metal --version &>/dev/null; then
    echo "Xcode metal compiler found – skipping PyPI download."
    return
  fi

  echo "Downloading mlx.metallib v${MLX_VERSION} from PyPI (one-time, ~37 MB)…"
  local TMP_WHEEL
  TMP_WHEEL="$(mktemp /tmp/mlx_metal_XXXXXX.whl)"
  curl -fsSL "$MLX_WHEEL_URL" -o "$TMP_WHEEL"
  unzip -p "$TMP_WHEEL" "mlx/lib/mlx.metallib" > "$MLX_METALLIB_CACHE"
  rm -f "$TMP_WHEEL"
  echo "✓ mlx.metallib saved to .build/mlx.metallib ($(du -sh "$MLX_METALLIB_CACHE" | cut -f1))"
}

# Ensure MLX Metal shaders are available before building the bundle.
ensure_mlx_metallib

# Build (debug by default; pass --release for optimised build)
cd "$ROOT_DIR"
BUILD_FLAGS=()
if [[ "${1:-}" == "--release" ]]; then
  BUILD_FLAGS+=(-c release)
fi
if xcrun -sdk macosx metal --version &>/dev/null; then
  BUILD_FLAGS+=(--build-system swiftbuild)
fi
swift build "${BUILD_FLAGS[@]}"
BIN_DIR="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)"

# Assemble a minimal app bundle in dist/
pkill -x "$EXECUTABLE_NAME" 2>/dev/null && sleep 0.5 || true
mkdir -p "$MACOS_DIR" "$CONTENTS_DIR/Resources"
cp "$ROOT_DIR/scripts/macos/AppIcon.icns" "$CONTENTS_DIR/Resources/"
cp "$BIN_DIR/$EXECUTABLE_NAME" "$MACOS_DIR/$EXECUTABLE_NAME"
cp "$BIN_DIR/libonnxruntime.dylib" "$MACOS_DIR/"
chmod +x "$MACOS_DIR/$EXECUTABLE_NAME"

# Copy MLX Metal shaders next to the executable so MLX can load them.
if [[ -f "$MLX_METALLIB_CACHE" ]]; then
  cp "$MLX_METALLIB_CACHE" "$MACOS_DIR/mlx.metallib"
fi

# SwiftBuild's Bundle.module accessor looks in Contents/Resources. Native dev
# builds can also find the resources at their original build path.
for bundle in "$BIN_DIR"/*.bundle(N); do
  ditto "$bundle" "$CONTENTS_DIR/Resources/$(basename "$bundle")"
  echo "✓ bundled $(basename "$bundle")"
done

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>        <string>$EXECUTABLE_NAME</string>
  <key>CFBundleIdentifier</key>        <string>$BUNDLE_ID</string>
  <key>CFBundleName</key>              <string>QwenWhisper</string>
  <key>CFBundleIconFile</key>          <string>AppIcon.icns</string>
  <key>CFBundlePackageType</key>       <string>APPL</string>
  <key>CFBundleShortVersionString</key><string>dev</string>
  <key>LSMinimumSystemVersion</key>    <string>14.0</string>
  <key>LSUIElement</key>               <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>QwenWhisper records microphone audio for local dictation.</string>
</dict>
</plist>
EOF

# Stable identity keeps TCC grants across rebuilds; fall back to ad-hoc (grants reset every build).
DEV_IDENTITY="QwenWhisper Dev"
if security find-certificate -c "$DEV_IDENTITY" >/dev/null 2>&1; then
  # metallib sits in Contents/MacOS, so codesign treats it as nested code that must be signed first.
  [[ -f "$MACOS_DIR/mlx.metallib" ]] && codesign --force --sign "$DEV_IDENTITY" "$MACOS_DIR/mlx.metallib"
  codesign --force --sign "$DEV_IDENTITY" "$MACOS_DIR/libonnxruntime.dylib"
  codesign --force --sign "$DEV_IDENTITY" --identifier "$BUNDLE_ID" "$APP_DIR"
else
  echo "⚠ No '$DEV_IDENTITY' cert — run scripts/make-dev-cert.sh once, or permissions reset every build."
  [[ -f "$MACOS_DIR/mlx.metallib" ]] && codesign --force --sign - "$MACOS_DIR/mlx.metallib"
  codesign --force --sign - "$MACOS_DIR/libonnxruntime.dylib"
  codesign --force --sign - "$APP_DIR"
fi

# Invalidate the system icon cache after updating an existing bundle in place.
touch -m "$APP_DIR"
echo "Launching $APP_DIR …"
open "$APP_DIR"
