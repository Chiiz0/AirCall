#!/system/bin/sh
until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done

PKG="com.cellbridge.agent"

# 1. Exempt from AOSP Doze, App Standby Buckets, and OEM background freezers
#    (ColorOS OplusHansManager, Xiaomi HyperOS/MIUI Millet/PowerKeeper, Samsung Freecess, vivo ABE)
dumpsys deviceidle whitelist +$PKG 2>/dev/null || true
am set-standby-bucket "$PKG" active 2>/dev/null || true
cmd activity set-inactive "$PKG" false 2>/dev/null || true

# 2. Pre-grant all runtime permissions so headless boot works before opening UI
for PERM in \
  android.permission.READ_PHONE_STATE \
  android.permission.READ_PHONE_NUMBERS \
  android.permission.CALL_PHONE \
  android.permission.ANSWER_PHONE_CALLS \
  android.permission.READ_CALL_LOG \
  android.permission.READ_CONTACTS \
  android.permission.RECEIVE_SMS \
  android.permission.SEND_SMS \
  android.permission.READ_SMS \
  android.permission.RECEIVE_WAP_PUSH \
  android.permission.RECORD_AUDIO \
  android.permission.POST_NOTIFICATIONS \
  android.permission.WRITE_SECURE_SETTINGS; do
  pm grant "$PKG" "$PERM" 2>/dev/null || true
done

# 3. Ensure SMS, Audio, and Unrestricted Background AppOps remain granted across OEM ROM updates
for OP in \
  RECEIVE_SMS \
  READ_SMS \
  SEND_SMS \
  PLAY_AUDIO \
  RECORD_AUDIO \
  RUN_IN_BACKGROUND \
  RUN_ANY_IN_BACKGROUND \
  START_FOREGROUND \
  SYSTEM_ALERT_WINDOW \
  AUTO_START \
  BACKGROUND_START_ACTIVITY; do
  cmd appops set "$PKG" "$OP" allow 2>/dev/null || true
  cmd appops set --uid "$PKG" "$OP" allow 2>/dev/null || true
done

# 4. Relax multi-OEM battery charge bypass sysfs nodes (when present) for HardwareGuardian 45%-55% lock
for NODE in \
  /sys/class/oplus_chg/battery/mmi_charging_enable \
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
  if [ -e "$NODE" ]; then
    chmod 0666 "$NODE" 2>/dev/null || true
  fi
done

# 5. Claim universal AOSP CallScreeningService role (cross-ROM system spam shield independent of OEM blockers)
#    and pure-background headless dialer role (suppresses OEM foreground InCallUI & physical ringtone).
cmd role add-role-holder --user 0 android.app.role.CALL_SCREENING "$PKG" 0 2>/dev/null || true

PREF_XML="/data/user_de/0/$PKG/shared_prefs/cellbridge_gateway_cfg.xml"
if ! grep -q 'name="headless_call_mode" value="false"' "$PREF_XML" 2>/dev/null; then
  cmd role add-role-holder --user 0 android.app.role.DIALER "$PKG" 0 2>/dev/null || true
  cmd telecom set-default-dialer "$PKG" 2>/dev/null || true
fi

# 6. Launch persistent unattended gateway service & detached root resurrection watchdog
am start-foreground-service -n "$PKG/.service.BridgeForegroundService" 2>/dev/null || true

(
  while true; do
    sleep 45
    if ! pidof "$PKG" >/dev/null 2>&1; then
      if pm path "$PKG" >/dev/null 2>&1; then
        dumpsys deviceidle whitelist +$PKG 2>/dev/null || true
        am set-standby-bucket "$PKG" active 2>/dev/null || true
        cmd activity set-inactive "$PKG" false 2>/dev/null || true
        am start-foreground-service -n "$PKG/.service.BridgeForegroundService" 2>/dev/null || true
      fi
    fi
  done
) </dev/null >/dev/null 2>&1 &
