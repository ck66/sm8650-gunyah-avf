#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Runs early in post-fs-data before system_server & virtualizationservice start.

DATA=${DATA:-/data/adb/avf_gunyah_k80}
LOG=$DATA/avf.log
mkdir -p "$DATA"

log() {
    printf '%s [post-fs-data] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG"
}

RESETPROP=""
for p in /data/adb/ksu/bin/resetprop /data/adb/ap/bin/resetprop /data/adb/magisk/resetprop /sbin/resetprop; do
    if [ -x "$p" ]; then
        RESETPROP="$p"
        break
    fi
done
[ -n "$RESETPROP" ] || RESETPROP="resetprop"

# SM8650 hyp.mbn only supports Protected VMs by default.
# Keep vm.supported=false unless explicitly opted in via $DATA/unprot_prop.
UNPROT_VAL=false
[ -f "$DATA/unprot_prop" ] && UNPROT_VAL=true

"$RESETPROP" ro.boot.hypervisor.version gunyah
"$RESETPROP" ro.boot.hypervisor.protected_vm.supported true
"$RESETPROP" ro.boot.hypervisor.vm.supported "$UNPROT_VAL"

log "resetprop applied via $RESETPROP (ver=$(getprop ro.boot.hypervisor.version) vm=$(getprop ro.boot.hypervisor.vm.supported) pvm=$(getprop ro.boot.hypervisor.protected_vm.supported))"
