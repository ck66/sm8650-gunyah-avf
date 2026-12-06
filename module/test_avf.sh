#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# 一分钟内自检 AVF / Gunyah 状态（K80 / SM8650）

echo "=== 1. 模块与大页/日志状态 ==="
lsmod | grep -E "^(gunyah_qcom|gunyah_qcom_fix) "
tail -n 15 /data/adb/avf_gunyah_k80/avf.log 2>/dev/null

echo "=== 2. hypervisor 属性与设备节点 ==="
getprop | grep -iE "ro\.boot\.hypervisor"
ls -laZ /dev/gunyah

echo "=== 3. 虚拟机列表（K80 若无 AVF 组件会报 not found） ==="
timeout -s KILL 8 /apex/com.android.virt/bin/vm info 2>&1
echo "rc_info=$?"

echo "=== 4. Microdroid 保护型启动测试（12 秒） ==="
rm -f /data/local/tmp/md_prot.log
timeout -s KILL 12 /apex/com.android.virt/bin/vm run-microdroid --protected --debug full --console /dev/stdout --log /dev/stdout > /data/local/tmp/md_prot.log 2>&1
echo "rc_md_prot=$?"
head -n 50 /data/local/tmp/md_prot.log
rm -f /data/local/tmp/md_prot.log

echo "=== 5. Microdroid 非保护型启动测试（12 秒，SM8650 预期失败/卡死风险） ==="
rm -f /data/local/tmp/md_unprot.log
timeout -s KILL 12 /apex/com.android.virt/bin/vm run-microdroid --debug full --console /dev/stdout --log /dev/stdout > /data/local/tmp/md_unprot.log 2>&1
echo "rc_md_unprot=$?"
head -n 50 /data/local/tmp/md_unprot.log
rm -f /data/local/tmp/md_unprot.log

echo "=== 6. KERNEL DMESG (gunyah_qcom_fix / RM / AVC) ==="
dmesg | grep -iE "gunyah_qcom_fix|RM rejected|Failed to start VM|avc:.*(virt|crosvm|gunyah)" | tail -n 35
rm -rf /data/local/tmp/microdroid
