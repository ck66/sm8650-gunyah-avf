#!/system/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Late-start service and control script for AVF Gunyah Fix (SM8650 / K80).
# Implements _patchHarmony-style auto-load gate, THP shmem tuning, and bootloop guard.

MODDIR=${MODDIR:-${0%/*}}
DATA=${DATA:-/data/adb/avf_gunyah_k80}
LOG=$DATA/avf.log
AUTO=$DATA/auto
DEBUG=$DATA/debug
NO_KVCALLOC=$DATA/no_kvcalloc
NO_SCM_FIX=$DATA/no_scm_fix
NO_PARCEL_SPLIT=$DATA/no_parcel_split
NO_THP=$DATA/no_thp
UNPROT_PROP=$DATA/unprot_prop
MARK=$DATA/insmod
BLOCK=$DATA/blocked
LOG_MAX=262144

THP_EN=/sys/kernel/mm/transparent_hugepage/enabled
THP_SHMEM=/sys/kernel/mm/transparent_hugepage/shmem_enabled

mkdir -p "$DATA"

log() {
    local size
    if [ -f "$LOG" ]; then
        size=$(wc -c < "$LOG" 2>/dev/null)
        [ "${size:-0}" -gt "$LOG_MAX" ] && rm -f "$LOG"
    fi
    printf '%s [%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "${LOG_TAG:-service}" "$*" >> "$LOG"
}

is_loaded() {
    grep -q "^$1 " /proc/modules 2>/dev/null
}

find_ko() {
    local release ver tag f
    release=$(uname -r)
    ver=$(printf '%s' "$release" | sed -n 's/^\([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')
    tag=$(printf '%s' "$release" | sed -n 's/.*\(android[0-9][0-9]*\).*/\1/p')

    if [ -n "$tag" ] && [ -n "$ver" ] && [ -f "$MODDIR/bin/$tag-$ver/gunyah_qcom_fix.ko" ]; then
        printf '%s\n' "$MODDIR/bin/$tag-$ver/gunyah_qcom_fix.ko"
        return 0
    fi
    for f in "$MODDIR"/bin/*/gunyah_qcom_fix.ko; do
        [ -f "$f" ] || continue
        printf '%s\n' "$f"
        return 0
    done
    return 1
}

apply_thp() {
    if [ -f "$NO_THP" ]; then
        [ -w "$THP_SHMEM" ] && echo never > "$THP_SHMEM" 2>/dev/null
        [ -w "$THP_EN" ] && echo never > "$THP_EN" 2>/dev/null
        log "THP shmem disabled (never)"
    else
        [ -w "$THP_SHMEM" ] && echo advise > "$THP_SHMEM" 2>/dev/null
        [ -w "$THP_EN" ] && echo madvise > "$THP_EN" 2>/dev/null
        log "THP shmem configured (shmem=advise enabled=madvise)"
    fi
}

mod_params() {
    local p=""
    if [ -f "$DEBUG" ]; then
        p="debug_log=1"
    else
        p="debug_log=0"
    fi
    if [ -f "$NO_KVCALLOC" ]; then
        p="$p fix_large_mem=0"
    else
        p="$p fix_large_mem=1"
    fi
    # scm_fix 默认 1（与上游一致：rmmod stock gunyah_qcom 并接管 platform ops）
    if [ -f "$NO_SCM_FIX" ]; then
        p="$p scm_fix=0"
    else
        p="$p scm_fix=1"
    fi
    # parcel_split 默认 1：把单条 >2GiB 的 mem_entry 切成多次 SCM assign
    # （SM8650 的 SCM 拒绝单次覆盖超过约 4GiB 的 assign，见 README）
    if [ -f "$NO_PARCEL_SPLIT" ]; then
        p="$p parcel_split=0"
    else
        p="$p parcel_split=1"
    fi
    printf '%s\n' "$p"
}

load_lkm() {
    local mode=$1
    local ko out rc dparam
    LOG_TAG="$mode"

    apply_thp

    if is_loaded gunyah_qcom_fix; then
        log "gunyah_qcom_fix already loaded"
        printf '已加载（无需重复加载）\n'
        return 0
    fi

    if [ "$mode" = "boot" ]; then
        [ -f "$AUTO" ] || {
            log "auto-load disabled; skipping boot insmod"
            return 0
        }
    fi

    if [ -f "$BLOCK" ]; then
        log "blocked due to previous insmod crash; clear guard first"
        printf '加载已被防砖保护暂停，请先执行 service.sh reset\n' >&2
        return 1
    fi

    # 两个修复都关掉时不要 insmod：模块 init 会按设计返回 -EINVAL，
    # 那是「无事可做」而不是失败，直接跳过，避免日志/状态里出现无意义的 rc=22。
    if [ -f "$NO_KVCALLOC" ] && [ -f "$NO_SCM_FIX" ]; then
        log "both fixes disabled; skipping insmod"
        printf '两个修复都已关闭，跳过加载\n'
        return 0
    fi

    ko=$(find_ko)
    if [ -z "$ko" ] || [ ! -f "$ko" ]; then
        log "gunyah_qcom_fix.ko not found under $MODDIR/bin"
        printf '找不到 gunyah_qcom_fix.ko\n' >&2
        return 1
    fi

    if [ "$mode" = "boot" ]; then
        if [ -f "$MARK" ]; then
            mv -f "$MARK" "$BLOCK"
            sync
            log "previous insmod never returned -> blocked"
            return 1
        fi
        printf '%s\n' "$ko" > "$MARK"
        sync
    fi

    if [ ! -f "$NO_SCM_FIX" ] && is_loaded gunyah_qcom; then
        out=$(rmmod gunyah_qcom 2>&1)
        rc=$?
        log "rmmod gunyah_qcom rc=$rc${out:+ out=$out}"
        if [ "$rc" -ne 0 ]; then
            [ "$mode" = "boot" ] && rm -f "$MARK" && sync
            [ -n "$out" ] && printf '%s\n' "$out" >&2
            return "$rc"
        fi
    fi

    dparam=$(mod_params)
    # shellcheck disable=SC2086
    out=$(insmod "$ko" $dparam 2>&1)
    rc=$?
    if [ "$mode" = "boot" ]; then
        rm -f "$MARK"
        sync
    fi
    log "insmod ${ko##*/bin/} $dparam rc=$rc${out:+ out=$out}"
    if [ "$rc" -ne 0 ]; then
        [ -n "$out" ] && printf '%s\n' "$out" >&2
        return "$rc"
    fi

    [ -c /dev/gunyah ] && chmod 0666 /dev/gunyah 2>/dev/null
    printf '已加载 %s（参数：%s）\n' "${ko##*/}" "$dparam"
    return 0
}

unload_lkm() {
    local out rc
    LOG_TAG="manual"
    if ! is_loaded gunyah_qcom_fix; then
        printf '未加载\n'
        return 0
    fi
    out=$(rmmod gunyah_qcom_fix 2>&1)
    rc=$?
    log "rmmod gunyah_qcom_fix rc=$rc${out:+ out=$out}"
    [ -n "$out" ] && printf '%s\n' "$out"
    return "$rc"
}

read_bracketed() {
    sed -n 's/.*\[\([^]]*\)\].*/\1/p' "$1" 2>/dev/null | head -n 1
}

calc_contig_mb() {
    # Sum free order-9 (2MB) and order-10 (4MB) blocks from /proc/buddyinfo
    awk '
        /zone/ {
            o9 += $(NF-1);
            o10 += $NF;
        }
        END {
            printf "%d", (o9 * 2) + (o10 * 4);
        }
    ' /proc/buddyinfo 2>/dev/null
}

calc_mem_avail_mb() {
    awk '/^MemAvailable:/ { printf "%d", $2 / 1024; exit }' /proc/meminfo 2>/dev/null
}

print_status() {
    local ko loaded_fix loaded_stock dev_ok auto_on debug_on kv_on thp_on unprot_on blocked_on scm_on split_on
    ko=$(find_ko 2>/dev/null || true)
    is_loaded gunyah_qcom_fix && loaded_fix=1 || loaded_fix=0
    is_loaded gunyah_qcom && loaded_stock=1 || loaded_stock=0
    [ -c /dev/gunyah ] && dev_ok=1 || dev_ok=0
    [ -f "$AUTO" ] && auto_on=1 || auto_on=0
    [ -f "$DEBUG" ] && debug_on=1 || debug_on=0
    [ -f "$NO_KVCALLOC" ] && kv_on=0 || kv_on=1
    [ -f "$NO_SCM_FIX" ] && scm_on=0 || scm_on=1
    [ -f "$NO_PARCEL_SPLIT" ] && split_on=0 || split_on=1
    [ -f "$NO_THP" ] && thp_on=0 || thp_on=1
    [ -f "$UNPROT_PROP" ] && unprot_on=1 || unprot_on=0
    [ -f "$BLOCK" ] && blocked_on=1 || blocked_on=0

    printf 'kernel=%s\n' "$(uname -r)"
    printf 'loaded_fix=%s\n' "$loaded_fix"
    printf 'loaded_stock=%s\n' "$loaded_stock"
    printf 'dev_gunyah=%s\n' "$dev_ok"
    printf 'auto=%s\n' "$auto_on"
    printf 'debug=%s\n' "$debug_on"
    printf 'kvcalloc=%s\n' "$kv_on"
    printf 'scm_fix=%s\n' "$scm_on"
    printf 'parcel_split=%s\n' "$split_on"
    printf 'thp_cfg=%s\n' "$thp_on"
    printf 'thp_shmem=%s\n' "$(read_bracketed "$THP_SHMEM")"
    printf 'thp_enabled=%s\n' "$(read_bracketed "$THP_EN")"
    printf 'unprot_prop=%s\n' "$unprot_on"
    printf 'blocked=%s\n' "$blocked_on"
    printf 'contig_mb=%s\n' "$(calc_contig_mb)"
    printf 'mem_avail_mb=%s\n' "$(calc_mem_avail_mb)"
    printf 'ko_path=%s\n' "$ko"
    printf 'prop_version=%s\n' "$(getprop ro.boot.hypervisor.version)"
    printf 'prop_vm=%s\n' "$(getprop ro.boot.hypervisor.vm.supported)"
    printf 'prop_pvm=%s\n' "$(getprop ro.boot.hypervisor.protected_vm.supported)"
    printf 'selinux=%s\n' "$(getenforce 2>/dev/null || echo unknown)"
}

case "${1:-boot}" in
    boot)
        load_lkm boot
        ;;
    install)
        load_lkm manual
        ;;
    unload)
        unload_lkm
        ;;
    thp)
        LOG_TAG="thp"
        apply_thp
        printf 'thp_shmem=%s\n' "$(read_bracketed "$THP_SHMEM")"
        ;;
    drop_caches)
        LOG_TAG="mem"
        sync
        echo 3 > /proc/sys/vm/drop_caches 2>/dev/null
        log "dropped page caches (contig_mb=$(calc_contig_mb) mem_avail_mb=$(calc_mem_avail_mb))"
        printf 'contig_mb=%s mem_avail_mb=%s\n' "$(calc_contig_mb)" "$(calc_mem_avail_mb)"
        ;;
    reset)
        LOG_TAG="reset"
        rm -f "$BLOCK" "$MARK"
        log "cleared bootloop guard"
        printf 'guard cleared\n'
        ;;
    status)
        print_status
        ;;
    *)
        printf '用法：service.sh [boot|install|unload|thp|drop_caches|reset|status]\n' >&2
        exit 2
        ;;
esac
