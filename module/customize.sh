#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-only

SKIPUNZIP=0

ui_print "- Gunyah K80 修复模块（SM8650 / android14-6.1）"
ui_print "- 当前内核：$(uname -r)"

if [ ! -c /dev/gunyah ]; then
    ui_print "! 警告：找不到 /dev/gunyah 设备节点"
fi

KREL=$(uname -r)
KVER=$(printf '%s' "$KREL" | sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')
KTAG=$(printf '%s' "$KREL" | sed -n 's/.*\(android[0-9][0-9]*\).*/\1/p')

ui_print "- 检测到 KMI：${KTAG:-未知}-${KVER:-未知}"

if [ -f "$MODPATH/bin/${KTAG}-${KVER}/gunyah_qcom_fix.ko" ]; then
    ui_print "- 匹配到模块：bin/${KTAG}-${KVER}/gunyah_qcom_fix.ko"
elif [ -f "$MODPATH/bin/android14-6.1/gunyah_qcom_fix.ko" ]; then
    ui_print "- 使用默认模块：bin/android14-6.1/gunyah_qcom_fix.ko"
else
    ui_print "! 警告：安装包里没有 gunyah_qcom_fix.ko（只剩属性与 SELinux 规则）"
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

ui_print "- 默认值：SCM VMID 修复=开、大内存修复=开、大块内存切片=开、shmem 大页=开、调试日志=关。"
ui_print "- 开机自动加载默认关闭：先用 WebUI 或 Action 手动加载确认没问题，再打开自动加载。"
