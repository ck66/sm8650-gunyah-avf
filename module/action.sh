#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Quick action entry point for KernelSU / ReSukiSU / Magisk Manager.

MODDIR=${MODDIR:-${0%/*}}

echo "=== Gunyah K80 修复模块 ==="
sh "$MODDIR/post-fs-data.sh"
sh "$MODDIR/service.sh" install
echo ""
echo "=== 当前状态 ==="
sh "$MODDIR/service.sh" status
echo ""
echo "=== 虚拟机列表（vm info，K80 可能没有该组件） ==="
timeout -s KILL 6 /apex/com.android.virt/bin/vm info 2>&1 || true
