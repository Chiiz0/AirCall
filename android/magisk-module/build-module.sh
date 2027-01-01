#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ANDROID_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"

APK_DEBUG="$ANDROID_DIR/app/build/outputs/apk/debug/app-debug.apk"
APK_RELEASE_SIGNED="$ANDROID_DIR/app/build/outputs/apk/release/app-release.apk"

if [ ! -f "$APK_DEBUG" ] && [ ! -f "$APK_RELEASE_SIGNED" ]; then
  echo "[*] Building signed CellBridge Android APK..."
  (cd "$ANDROID_DIR" && ./gradlew assembleDebug)
fi

# Note: NEVER package app-release-unsigned.apk into /system/priv-app (PackageManager rejects unsigned priv-apps).
SOURCE_APK="$APK_DEBUG"
if [ -f "$APK_RELEASE_SIGNED" ]; then
  SOURCE_APK="$APK_RELEASE_SIGNED"
fi

STAGE_DIR="$ANDROID_DIR/build/magisk-stage"
OUT_ZIP="$ANDROID_DIR/build/cellbridge-android-magisk.zip"

rm -rf "$STAGE_DIR" "$ANDROID_DIR/build/cellbridge-phb110-magisk.zip"
mkdir -p "$STAGE_DIR/system/priv-app/CellBridgeAgent"
mkdir -p "$STAGE_DIR/system/etc/permissions"

cp "$SCRIPT_DIR/module.prop" "$STAGE_DIR/"
cp "$SCRIPT_DIR/customize.sh" "$STAGE_DIR/"
cp "$SCRIPT_DIR/post-mount.sh" "$STAGE_DIR/"
cp "$SCRIPT_DIR/service.sh" "$STAGE_DIR/"
cp "$SCRIPT_DIR/sepolicy.rule" "$STAGE_DIR/"
cp "$SCRIPT_DIR/system/etc/permissions/privapp-permissions-com.cellbridge.agent.xml" \
   "$STAGE_DIR/system/etc/permissions/"
cp "$SOURCE_APK" "$STAGE_DIR/system/priv-app/CellBridgeAgent/CellBridgeAgent.apk"

chmod 0755 "$STAGE_DIR/customize.sh" "$STAGE_DIR/post-mount.sh" "$STAGE_DIR/service.sh"

rm -f "$OUT_ZIP"
(cd "$STAGE_DIR" && zip -qr "$OUT_ZIP" .)

echo "[+] Packaged Universal Android 13+ Magisk / KernelSU / APatch module: $OUT_ZIP"
