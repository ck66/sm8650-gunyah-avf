#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Under-1-minute AVF + Gunyah verification script for NX768J (SM8650)

echo "=== 1. MODULE & LOG STATUS ==="
lsmod | grep -E "^(gunyah_qcom|gunyah_qcom_fix) "
tail -n 15 /data/adb/avf_gunyah_k80/avf.log 2>/dev/null

echo "=== 2. HYPERVISOR PROPS & DEV ==="
getprop | grep -iE "ro\.boot\.hypervisor"
ls -laZ /dev/gunyah

echo "=== 3. VM INFO ==="
timeout -s KILL 8 /apex/com.android.virt/bin/vm info 2>&1
echo "rc_info=$?"

echo "=== 4. MICRODROID PROTECTED BOOT TEST (12s) ==="
rm -f /data/local/tmp/md_prot.log
timeout -s KILL 12 /apex/com.android.virt/bin/vm run-microdroid --protected --debug full --console /dev/stdout --log /dev/stdout > /data/local/tmp/md_prot.log 2>&1
echo "rc_md_prot=$?"
head -n 50 /data/local/tmp/md_prot.log
rm -f /data/local/tmp/md_prot.log

echo "=== 5. MICRODROID UNPROTECTED BOOT TEST (12s) ==="
rm -f /data/local/tmp/md_unprot.log
timeout -s KILL 12 /apex/com.android.virt/bin/vm run-microdroid --debug full --console /dev/stdout --log /dev/stdout > /data/local/tmp/md_unprot.log 2>&1
echo "rc_md_unprot=$?"
head -n 50 /data/local/tmp/md_unprot.log
rm -f /data/local/tmp/md_unprot.log

echo "=== 6. KERNEL DMESG (gunyah_qcom_fix / RM / AVC) ==="
dmesg | grep -iE "gunyah_qcom_fix|RM rejected|Failed to start VM|avc:.*(virt|crosvm|gunyah)" | tail -n 35
rm -rf /data/local/tmp/microdroid
