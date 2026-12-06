#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Quick action entry point for KernelSU / ReSukiSU / Magisk Manager.

MODDIR=${MODDIR:-${0%/*}}

echo "=== AVF Gunyah Fix (SM8650 / K80) ==="
sh "$MODDIR/post-fs-data.sh"
sh "$MODDIR/service.sh" install
echo ""
echo "=== Status ==="
sh "$MODDIR/service.sh" status
echo ""
echo "=== vm info ==="
timeout -s KILL 6 /apex/com.android.virt/bin/vm info 2>&1 || true
