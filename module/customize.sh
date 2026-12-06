#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-only

SKIPUNZIP=0

ui_print "- AVF Gunyah Fix (SM8650 / K80 / android14-6.1)"
ui_print "- Kernel: $(uname -r)"

if [ ! -c /dev/gunyah ]; then
    ui_print "! Warning: /dev/gunyah not found"
fi

KREL=$(uname -r)
KVER=$(printf '%s' "$KREL" | sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')
KTAG=$(printf '%s' "$KREL" | sed -n 's/.*\(android[0-9][0-9]*\).*/\1/p')

ui_print "- Detected KMI: ${KTAG:-unknown}-${KVER:-unknown}"

if [ -f "$MODPATH/bin/${KTAG}-${KVER}/gunyah_qcom_fix.ko" ]; then
    ui_print "- Matched LKM: bin/${KTAG}-${KVER}/gunyah_qcom_fix.ko"
elif [ -f "$MODPATH/bin/android14-6.1/gunyah_qcom_fix.ko" ]; then
    ui_print "- Using default LKM: bin/android14-6.1/gunyah_qcom_fix.ko"
else
    ui_print "! Warning: gunyah_qcom_fix.ko not bundled (props + sepolicy only)"
fi

DATA=/data/adb/avf_gunyah_k80
mkdir -p "$DATA"
rm -f "$DATA/blocked" "$DATA/insmod"

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/test_avf.sh" 0 0 0755

ui_print "- Defaults: SCM VMID fix=ON, kvcalloc=ON, shmem THP=ON (up to 5GB pVM), debug_log=OFF."
ui_print "- Auto-load on boot is OFF by default. Test via WebUI, then enable Auto-load."
