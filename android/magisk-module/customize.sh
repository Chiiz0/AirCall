#!/system/bin/sh
SKIPUNZIP=0

ui_print "************************************************"
ui_print " CellBridge Privileged Gateway — OnePlus 11     "
ui_print " Target: PHB110 / SM8550 (Android 13+ ColorOS)  "
ui_print "************************************************"

API=$(getprop ro.build.version.sdk)
if [ "$API" -lt 33 ]; then
  abort "! Requires Android 13 (SDK 33) or newer for CALL_AUDIO_INTERCEPTION."
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/service.sh" 0 0 0755

ui_print "- Installed CellBridgeAgent.apk to /system/priv-app/CellBridgeAgent"
ui_print "- Installed privapp-permissions-com.cellbridge.agent.xml"
ui_print "- Reboot device to activate privileged Telecom & Call Redirection permissions."
