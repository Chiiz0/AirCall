#!/system/bin/sh
# Fallback /system/priv-app & /system/etc/permissions read-only overlay mounter for
# APatch (11300+) and KernelSU (v2.0+) installations without a separate metamodule.
# On Magisk or when a metamodule (meta-overlayfs / meta-mm) already mounted $MODDIR/system,
# the target APK already exists at /system/priv-app/CellBridgeAgent/CellBridgeAgent.apk and this exits immediately.

MODDIR="${0%/*}"

[ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] || [ -f "$MODDIR/skip_mount" ] && exit 0
[ -f "/system/priv-app/CellBridgeAgent/CellBridgeAgent.apk" ] && exit 0
[ ! -d "$MODDIR/system/priv-app/CellBridgeAgent" ] && exit 0

OVL_SRC="KSU"
[ -d "/data/adb/ap" ] && OVL_SRC="APatch"

STAGE_ROOT="/dev/.cellbridge_sys_ovl"
rm -rf "$STAGE_ROOT" 2>/dev/null || true
mkdir -p "$STAGE_ROOT/priv-app" "$STAGE_ROOT/permissions"

cp -af "$MODDIR/system/priv-app/CellBridgeAgent" "$STAGE_ROOT/priv-app/"
cp -af "$MODDIR/system/etc/permissions/privapp-permissions-com.cellbridge.agent.xml" \
       "$STAGE_ROOT/permissions/"

chown -R 0:0 "$STAGE_ROOT" 2>/dev/null || true
chmod 0755 "$STAGE_ROOT" "$STAGE_ROOT/priv-app" "$STAGE_ROOT/priv-app/CellBridgeAgent" "$STAGE_ROOT/permissions" 2>/dev/null || true
chmod 0644 "$STAGE_ROOT/priv-app/CellBridgeAgent/CellBridgeAgent.apk" \
           "$STAGE_ROOT/permissions/privapp-permissions-com.cellbridge.agent.xml" 2>/dev/null || true
chcon -R u:object_r:system_file:s0 "$STAGE_ROOT" 2>/dev/null || true

mount -t overlay "$OVL_SRC" -o "ro,lowerdir=$STAGE_ROOT/priv-app:/system/priv-app" /system/priv-app 2>/dev/null || true
mount -t overlay "$OVL_SRC" -o "ro,lowerdir=$STAGE_ROOT/permissions:/system/etc/permissions" /system/etc/permissions 2>/dev/null || true
