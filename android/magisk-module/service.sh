#!/system/bin/sh
until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done

PKG="com.cellbridge.agent"

# Exempt from Doze & ColorOS background task suspension
dumpsys deviceidle whitelist +$PKG

# Ensure SMS & Audio AppOps remain granted across ROM updates
cmd appops set $PKG RECEIVE_SMS allow
cmd appops set $PKG READ_SMS allow
cmd appops set $PKG SEND_SMS allow
cmd appops set $PKG PLAY_AUDIO allow
cmd appops set $PKG RECORD_AUDIO allow

# Launch persistent unattended gateway service
am start-foreground-service -n $PKG/.service.BridgeForegroundService
