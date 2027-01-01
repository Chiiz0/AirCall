#!/system/bin/sh
SKIPUNZIP=0

API=$(getprop ro.build.version.sdk)
BRAND=$(getprop ro.product.brand)
MODEL=$(getprop ro.product.model)
SOC=$(getprop ro.soc.model)
[ -z "$SOC" ] && SOC=$(getprop ro.board.platform)

ui_print "************************************************"
ui_print " CellBridge Privileged Cellular Gateway         "
ui_print " Universal Android 13+ Multi-Brand Edition      "
ui_print "************************************************"
ui_print "- Detected Device : ${BRAND} ${MODEL} (${SOC:-SoC})"
ui_print "- Android SDK     : API ${API}"

if [ "$API" -lt 33 ]; then
  abort "! Requires Android 13 (SDK 33) or newer for CALL_AUDIO_INTERCEPTION."
fi

# Migrate cleanly from legacy OnePlus-11-only module ID if present
if [ -d "/data/adb/modules/cellbridge_phb110_priv" ]; then
  touch "/data/adb/modules/cellbridge_phb110_priv/disable"
  touch "/data/adb/modules/cellbridge_phb110_priv/remove"
  ui_print "- Scheduled removal of legacy cellbridge_phb110_priv module"
fi

# Dynamically append vendor SELinux types only when detected on the running device
# so magiskpolicy / KernelSU / APatch never encounters unknown types on other OEMs,
# while supporting both ColorOS 13-15 (sysfs_oplus_chg) and ColorOS 16+ (vendor_sysfs_usb_supply / vendor_sysfs_battery_supply).
ADDED_TYPES=" sysfs sysfs_batteryinfo unlabeled "

append_sepolicy_type() {
  T="$1"
  [ -z "$T" ] && return
  case "$T" in
    *[!a-zA-Z0-9_]*) return ;;
  esac
  case "$ADDED_TYPES" in
    *" $T "*) return ;;
  esac
  ADDED_TYPES="${ADDED_TYPES}${T} "
  cat << EOF >> "$MODPATH/sepolicy.rule"
allow priv_app $T dir { search read open getattr }
allow priv_app $T file { read open write getattr }
allow priv_app $T lnk_file { read getattr }
typeattribute $T mlstrustedobject
EOF
  ui_print "- Appended detected SELinux sysfs type: $T"
}

for SYS_NODE in \
  /sys/class/power_supply/battery \
  /sys/class/power_supply/battery/capacity \
  /sys/class/power_supply/battery/temp \
  /sys/class/oplus_chg/battery \
  /sys/class/oplus_chg/battery/mmi_charging_enable \
  /sys/devices/virtual/oplus_chg/battery \
  /sys/devices/virtual/oplus_chg/battery/mmi_charging_enable \
  /sys/class/power_supply/battery/mmi_charging_enable \
  /sys/devices/platform/soc/soc:google,charger/charge_disable \
  /sys/class/power_supply/battery/charge_disable \
  /sys/class/qcom-battery/input_suspend \
  /sys/devices/platform/charger/tran_aichg_disable_charger \
  /sys/class/power_supply/battery/night_charging \
  /sys/class/power_supply/battery/batt_slate_mode \
  /sys/class/power_supply/battery/store_mode \
  /sys/class/power_supply/cms/charging_enabled \
  /sys/class/hw_power/charger/charge_data/enable_charger \
  /sys/class/power_supply/battery/input_suspend \
  /sys/class/power_supply/battery/charging_enabled \
  /sys/class/power_supply/battery/battery_charging_enabled \
  /sys/devices/platform/charger/charging_enabled; do
  if [ -e "$SYS_NODE" ]; then
    SE_CTX=$(ls -dZ "$SYS_NODE" 2>/dev/null | awk '{print $1}')
    SE_TYPE=$(echo "$SE_CTX" | awk -F: '{print $3}')
    append_sepolicy_type "$SE_TYPE"
  fi
done

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/post-mount.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755

ui_print "- Installed CellBridgeAgent.apk to /system/priv-app/CellBridgeAgent"
ui_print "- Installed privapp-permissions-com.cellbridge.agent.xml"
ui_print "- Reboot device to activate privileged Telecom & Call Redirection permissions."
