#!/usr/bin/env bash
# Build DropShelf.app from the ShelfDemo SwiftPM target, sign with a valid identity,
# and package a DMG with an /Applications symlink.

set -euo pipefail

cd "$(dirname "$0")/.."

if [[ "${DROPSHELF_ACTIVITY_TESTING:-0}" == "1" && "${DROPSHELF_APP_ONLY:-0}" != "1" ]]; then
  echo "ERROR: Activity Test Lab cannot be included in a DMG." >&2
  exit 1
fi

# Sparkle EdDSA public key — embedded in Info.plist as SUPublicEDKey.
# Generated once via the Sparkle generate_keys tool and stored in
# scripts/.sparkle-public-key (gitignored). The matching private key
# lives in the macOS Keychain on the release machine.
if [ -f scripts/.sparkle-public-key ]; then
  # shellcheck disable=SC1091
  source scripts/.sparkle-public-key
fi
if [ -z "${SPARKLE_PUBLIC_KEY:-}" ]; then
  echo "ERROR: SPARKLE_PUBLIC_KEY is not set."
  echo "Run the Sparkle generate_keys tool and write"
  echo "  SPARKLE_PUBLIC_KEY=<key>"
  echo "into scripts/.sparkle-public-key."
  exit 1
fi

# Sparkle appcast feed — raw GitHub URL on main.
SPARKLE_FEED_URL="https://raw.githubusercontent.com/giteshkukreja19/DropShelf/main/appcast.xml"

APP_NAME="DropShelf"
BIN_NAME="ShelfDemo"
BUNDLE_ID="com.boski.dropshelf"
# VERSION drives both CFBundleShortVersionString and CFBundleVersion so the
# value Sparkle compares (sparkle:version vs CFBundleVersion) lines up with
# the same dotted form we publish in appcast.xml.
VERSION="2.6.5"
BUILD_VERSION="2.6.5"
MIN_OS="13.0"

# Fail before compiling if no valid persistent signing identity is available.
SIGN_IDENTITY="$(python3 scripts/signing-policy.py resolve)"
export DROPSHELF_SIGN_IDENTITY="$SIGN_IDENTITY"

APP_DIR="${DROPSHELF_TEMP_OUTPUT:-dist}/${APP_NAME}.app"
DMG_ROOT="${DROPSHELF_TEMP_OUTPUT:-dist}/dmgroot"
DMG_PATH="${APP_NAME}.dmg"

if [[ -n "${DROPSHELF_TEMP_OUTPUT:-}" ]]; then
  [[ "${DROPSHELF_APP_ONLY:-0}" == 1 && -d "$DROPSHELF_TEMP_OUTPUT" && ! -e "$APP_DIR" ]] || { echo "Invalid temporary output" >&2; exit 1; }
else
  echo "==> Cleaning dist/"
  rm -rf dist
fi
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"

echo "==> Regenerating AppIcon.icns"
ICONSET_TMP="$(mktemp -d)/AppIcon.iconset"
swift scripts/make-icon.swift "${ICONSET_TMP}"
iconutil -c icns -o "Sources/${BIN_NAME}/Resources/AppIcon.icns" "${ICONSET_TMP}"
rm -rf "${ICONSET_TMP%/*}"

echo "==> Building release binary"
HOST_ARCH="$(uname -m)"
if [[ "$(sysctl -in sysctl.proc_translated 2>/dev/null || true)" == 1 ]]; then
  echo "ERROR: Run the installer in a native Apple Silicon Terminal, not Rosetta." >&2
  exit 1
fi
case "$HOST_ARCH" in arm64|x86_64) ;; *) echo "Unsupported host: $HOST_ARCH" >&2; exit 1;; esac
# Local updates remain native unless explicitly requested; distribution builds
# default to universal. No silent fallback if a requested slice fails.
if [[ "${DROPSHELF_APP_ONLY:-0}" == 1 ]]; then
  UNIVERSAL="${DROPSHELF_UNIVERSAL:-0}"
else
  UNIVERSAL="${DROPSHELF_UNIVERSAL:-1}"
fi
case "$UNIVERSAL" in 0|1) ;; *) echo "Invalid DROPSHELF_UNIVERSAL (expected 0 or 1)" >&2; exit 1;; esac
ARCHES=("$HOST_ARCH")
OTHER_ARCH=""
if [[ "$UNIVERSAL" == 1 ]]; then
  if [[ "$HOST_ARCH" == arm64 ]]; then OTHER_ARCH=x86_64; else OTHER_ARCH=arm64; fi
  ARCHES+=("$OTHER_ARCH")
fi
verify_arch() {
  if ! /usr/bin/lipo -verify_arch "${ARCHES[@]}" "$1"; then
    echo "ERROR: Missing required architecture (${ARCHES[*]}): $1" >&2
    exit 1
  fi
}
verify_host_arch() {
  /usr/bin/lipo -verify_arch "$HOST_ARCH" "$1"
}

TEST_SWIFT_FLAGS=()
if [[ "${DROPSHELF_ACTIVITY_TESTING:-0}" == "1" ]]; then
  TEST_SWIFT_FLAGS=(-Xswiftc -DDROPSHELF_ACTIVITY_TESTING)
fi
swift build -c release ${TEST_SWIFT_FLAGS[@]+"${TEST_SWIFT_FLAGS[@]}"}
BUILD_DIR="$(swift build -c release ${TEST_SWIFT_FLAGS[@]+"${TEST_SWIFT_FLAGS[@]}"} --show-bin-path)"
verify_host_arch "$BUILD_DIR/$BIN_NAME"
# Separate executable target, with the same optimization and architecture policy.
swift build -c release --product DropShelfMediaWorker ${TEST_SWIFT_FLAGS[@]+"${TEST_SWIFT_FLAGS[@]}"}
verify_host_arch "$BUILD_DIR/DropShelfMediaWorker"
WORKER_BINARY="${APP_DIR}/Contents/MacOS/DropShelfMediaWorker"
cp "$BUILD_DIR/DropShelfMediaWorker" "$WORKER_BINARY"

echo "==> Assembling .app bundle"
APP_BINARY="${APP_DIR}/Contents/MacOS/${APP_NAME}"
cp "${BUILD_DIR}/${BIN_NAME}" "$APP_BINARY"
if [[ "$UNIVERSAL" == 1 ]]; then
  echo "==> Building additional $OTHER_ARCH slice"
  # Separate scratch directory: neither build can overwrite the other's
  # architecture-specific binary or generated SwiftPM resources.
  CROSS_FLAGS=(--scratch-path .build-universal --arch "$OTHER_ARCH" -c release)
  swift build "${CROSS_FLAGS[@]}" ${TEST_SWIFT_FLAGS[@]+"${TEST_SWIFT_FLAGS[@]}"}
  CROSS_DIR="$(swift build "${CROSS_FLAGS[@]}" ${TEST_SWIFT_FLAGS[@]+"${TEST_SWIFT_FLAGS[@]}"} --show-bin-path)"
  /usr/bin/lipo -verify_arch "$OTHER_ARCH" "$CROSS_DIR/$BIN_NAME"
  swift build "${CROSS_FLAGS[@]}" --product DropShelfMediaWorker ${TEST_SWIFT_FLAGS[@]+"${TEST_SWIFT_FLAGS[@]}"}
  /usr/bin/lipo -verify_arch "$OTHER_ARCH" "$CROSS_DIR/DropShelfMediaWorker"
  /usr/bin/lipo -create "$WORKER_BINARY" "$CROSS_DIR/DropShelfMediaWorker" -output "$WORKER_BINARY.universal"
  mv "$WORKER_BINARY.universal" "$WORKER_BINARY"
  /usr/bin/lipo "$APP_BINARY" -thin "$HOST_ARCH" -output "$APP_BINARY.native" 2>/dev/null || {
    # lipo -thin is only valid for fat input. A thin host build is expected.
    [[ "$(/usr/bin/lipo -archs "$APP_BINARY")" == "$HOST_ARCH" ]] || exit 1
    cp "$APP_BINARY" "$APP_BINARY.native"
  }
  /usr/bin/lipo "$CROSS_DIR/$BIN_NAME" -thin "$OTHER_ARCH" -output "$APP_BINARY.cross" 2>/dev/null || {
    [[ "$(/usr/bin/lipo -archs "$CROSS_DIR/$BIN_NAME")" == "$OTHER_ARCH" ]] || exit 1
    cp "$CROSS_DIR/$BIN_NAME" "$APP_BINARY.cross"
  }
  /usr/bin/lipo -create "$APP_BINARY.native" "$APP_BINARY.cross" -output "$APP_BINARY"
  rm -f "$APP_BINARY.native" "$APP_BINARY.cross"
fi
verify_arch "$APP_BINARY"
verify_arch "$WORKER_BINARY"
/usr/bin/strip -S "$WORKER_BINARY"
chmod +x "$WORKER_BINARY"
# Remove only debugger symbols from the packaged copy, not the build product.
# Retain ordinary symbols for sample/crash diagnostics; do not strip frameworks.
BEFORE_BYTES="$(/usr/bin/stat -f %z "$APP_BINARY")"
/usr/bin/strip -S "$APP_BINARY"
AFTER_BYTES="$(/usr/bin/stat -f %z "$APP_BINARY")"
echo "==> Main executable bytes before/after debug stripping: $BEFORE_BYTES -> $AFTER_BYTES"
verify_arch "$APP_BINARY"
chmod +x "$APP_BINARY"

# Swift Package Manager builds a binary that doesn't know it'll live inside
# an .app bundle, so it doesn't add the standard Frameworks rpath. Without
# this, dyld can't find Sparkle.framework at runtime and the app won't launch.
install_name_tool -add_rpath @executable_path/../Frameworks "${APP_DIR}/Contents/MacOS/${APP_NAME}"

if [ -d "Sources/${BIN_NAME}/Resources" ]; then
  cp -R "Sources/${BIN_NAME}/Resources/." "${APP_DIR}/Contents/Resources/" 2>/dev/null || true
fi

# Keep SwiftPM resources in the conventional signed app resource directory.
echo "==> Embedding SwiftPM resource bundle"
RESOURCE_BUNDLE="${BUILD_DIR}/${BIN_NAME}_${BIN_NAME}.bundle"
if [ ! -d "${RESOURCE_BUNDLE}" ]; then
  echo "ERROR: SwiftPM resource bundle missing: ${RESOURCE_BUNDLE}"
  exit 1
fi
# Also provide the conventional macOS resource location for SDK variants.
cp -R "${RESOURCE_BUNDLE}" "${APP_DIR}/Contents/Resources/"

echo "==> Embedding Sparkle.framework"
# The Sparkle xcframework artifact ships in .build/artifacts/ after `swift
# build` resolves the SPM dependency. Prefer the xcframework's macos slice
# (canonical, fully-signed by the Sparkle project) over a per-arch debug
# copy that swift build might leave under .build/<triple>/.
SPARKLE_FRAMEWORK_SRC=".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
if [ ! -d "${SPARKLE_FRAMEWORK_SRC}" ]; then
  # Fall back to whatever swift build left behind.
  SPARKLE_FRAMEWORK_SRC="$(find .build -type d -name 'Sparkle.framework' -not -path '*xcframework*' | head -1)"
fi
if [ -z "${SPARKLE_FRAMEWORK_SRC}" ] || [ ! -d "${SPARKLE_FRAMEWORK_SRC}" ]; then
  echo "ERROR: Sparkle.framework not found under .build — run 'swift build -c release' first."
  exit 1
fi
mkdir -p "${APP_DIR}/Contents/Frameworks"
verify_arch "${SPARKLE_FRAMEWORK_SRC}/Versions/Current/Sparkle"
cp -R "${SPARKLE_FRAMEWORK_SRC}" "${APP_DIR}/Contents/Frameworks/"

cat > "${APP_DIR}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>${APP_NAME}</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>${MIN_OS}</string>
  <key>NSAppleEventsUsageDescription</key><string>Show and control currently playing media when Dynamic Island is enabled.</string>
  <key>NSCalendarsUsageDescription</key><string>Show upcoming calendar events in Dynamic Island when enabled.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Read upcoming events for optional Dynamic Island calendar activities.</string>
  <key>NSFocusStatusUsageDescription</key><string>Show optional shared Focus status changes in Dynamic Island.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Show optional Bluetooth accessory connection alerts in Dynamic Island.</string>
  <key>NSCameraUsageDescription</key><string>Record your camera bubble or set up or verify an optional local face profile before system authentication.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Transcribe your microphone while recording when live speech recognition is enabled.</string>
  <key>NSMicrophoneUsageDescription</key><string>Record your voice when enabled.</string>
  <key>LSUIElement</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>SUFeedURL</key><string>${SPARKLE_FEED_URL}</string>
  <key>SUPublicEDKey</key><string>${SPARKLE_PUBLIC_KEY}</string>
  <key>SUEnableInstallerLauncherService</key><false/>
</dict>
</plist>
PLIST

echo "==> Embedding BSD-licensed Now Playing adapter"
ADAPTER_TMP="$(mktemp -d)"
/usr/bin/unzip -q scripts/third-party/MediaRemoteAdapter.zip -d "$ADAPTER_TMP"
mkdir -p "${APP_DIR}/Contents/Resources/MediaRemoteAdapter"
/usr/bin/ditto "$ADAPTER_TMP/MediaRemoteAdapter.framework" "${APP_DIR}/Contents/Frameworks/MediaRemoteAdapter.framework"
cp "$ADAPTER_TMP/mediaremote-adapter.pl" "$ADAPTER_TMP/LICENSE" "${APP_DIR}/Contents/Resources/MediaRemoteAdapter/"
rm -rf "$ADAPTER_TMP"
verify_arch "${APP_DIR}/Contents/Frameworks/MediaRemoteAdapter.framework/MediaRemoteAdapter"
codesign --force --sign "$SIGN_IDENTITY" "${APP_DIR}/Contents/Frameworks/MediaRemoteAdapter.framework"
codesign --verify --strict "${APP_DIR}/Contents/Frameworks/MediaRemoteAdapter.framework"

echo "==> Verifying packaged Mach-O architectures (${ARCHES[*]})"
while IFS= read -r -d '' binary; do
  case "$(/usr/bin/file -b "$binary")" in
    *Mach-O*) verify_arch "$binary" ;;
  esac
done < <(find "${APP_DIR}/Contents" -type f -print0)

echo "==> Code signing (inner-out)"
SPARKLE_FX="${APP_DIR}/Contents/Frameworks/Sparkle.framework"
# Sparkle 2.x framework contains XPC services and helper apps that must each
# be signed before the outer framework is sealed. `codesign --deep` does the
# right thing for ad-hoc signing because we don't have an entitlement profile
# that varies per nested binary.
codesign --force --deep --sign "$SIGN_IDENTITY" "${SPARKLE_FX}/Versions/Current/XPCServices/Installer.xpc" 2>/dev/null || true
codesign --force --deep --sign "$SIGN_IDENTITY" "${SPARKLE_FX}/Versions/Current/XPCServices/Downloader.xpc" 2>/dev/null || true
codesign --force --deep --sign "$SIGN_IDENTITY" "${SPARKLE_FX}/Versions/Current/Updater.app" 2>/dev/null || true
codesign --force --deep --sign "$SIGN_IDENTITY" "${SPARKLE_FX}/Versions/Current/Autoupdate" 2>/dev/null || true
codesign --force --deep --sign "$SIGN_IDENTITY" "${SPARKLE_FX}"
codesign --force --sign "$SIGN_IDENTITY" "$WORKER_BINARY"
codesign --verify --strict "$WORKER_BINARY"
codesign --force --deep --sign "$SIGN_IDENTITY" "${APP_DIR}"
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"
python3 scripts/signing-policy.py verify "$APP_DIR" "$SIGN_IDENTITY"
# All temporary installer builds must preserve the installed app's identity.
# Only the deliberate v2.5.28 migration may replace an ad-hoc signed app.
if [[ -n "${DROPSHELF_TEMP_OUTPUT:-}" && -d /Applications/DropShelf.app ]]; then
  MIGRATION_FLAGS=()
  if [[ "${DROPSHELF_ALLOW_SIGNING_MIGRATION:-0}" == 1 ]]; then
    MIGRATION_FLAGS=(--allow-ad-hoc-migration)
  fi
  python3 scripts/signing-policy.py verify-upgrade /Applications/DropShelf.app "$APP_DIR" "$SIGN_IDENTITY" ${MIGRATION_FLAGS[@]+"${MIGRATION_FLAGS[@]}"}
fi

if [[ "${DROPSHELF_APP_ONLY:-0}" == "1" ]]; then
  echo "Preview app built (no DMG)."
  exit 0
fi
echo "==> Building release DMG"
python3 scripts/build-release-installer.py "$APP_DIR" "$DMG_PATH"
