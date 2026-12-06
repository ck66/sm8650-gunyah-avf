// SPDX-License-Identifier: GPL-2.0-only
/*
 * qcom_fix_main.c - Out-of-tree SM8650 (Snapdragon 8 Gen 3) Gunyah SCM VMID fix
 *
 * Replaces stock gunyah_qcom.ko on android14-6.1 GKI without recompiling vmlinux.
 * Uses kprobe("kallsyms_lookup_name") to resolve qcom_scm_assign_mem and Gunyah RM
 * symbols at runtime so there is zero vendor MODVERSIONS CRC mismatch.
 *
 * Fix logic based on SM8650 Gunyah patch (Andy312432 / Yizhou147):
 *   - Query real self VMID via gh_rm_get_vmid(rm, &self_vmid) instead of hardcoding HLOS.
 *   - Map VMIDs > QCOM_SCM_MAX_MANAGED_VMID (0x3F) to QCOM_SCM_RM_MANAGED_VMID (0x3A).
 *   - Restore ownership to QCOM_SCM_VMID_HLOS on reclaim / rollback.
 */

#define pr_fmt(fmt) "gunyah_qcom_fix: " fmt

#include <linux/arm-smccc.h>
#include <linux/gunyah_rsc_mgr.h>
#include <linux/kprobes.h>
#include <linux/minmax.h>
#include <linux/module.h>
#include <linux/qcom_scm.h>
#include <linux/sizes.h>
#include <linux/slab.h>
#include <linux/types.h>
#include <linux/uuid.h>

#include "vm_mgr_internal.h"

#define QCOM_SCM_RM_MANAGED_VMID	0x3A
#define QCOM_SCM_MAX_MANAGED_VMID	0x3F

#define GH_QCOM_EXT_CALL_UUID_ID	ARM_SMCCC_CALL_VAL(ARM_SMCCC_FAST_CALL, \
							   ARM_SMCCC_SMC_32, \
							   ARM_SMCCC_OWNER_VENDOR_HYP, \
							   0x3f01)

/* {19bd54bd-0b37-571b-946f-609b54539de6} */
static const uuid_t QCOM_EXT_UUID =
	UUID_INIT(0x19bd54bd, 0x0b37, 0x571b, 0x94, 0x6f, 0x60, 0x9b, 0x54, 0x53, 0x9d, 0xe6);

typedef unsigned long (*kallsyms_lookup_name_fn)(const char *name);
typedef int (*qcom_scm_assign_mem_fn)(phys_addr_t mem_addr, size_t mem_sz,
				      u64 *src,
				      const struct qcom_scm_vmperm *newvm,
				      unsigned int dest_cnt);
typedef int (*gh_rm_get_vmid_fn)(struct gh_rm *rm, u16 *vmid);
typedef int (*gh_rm_register_platform_ops_fn)(const struct gh_rm_platform_ops *ops);
typedef void (*gh_rm_unregister_platform_ops_fn)(const struct gh_rm_platform_ops *ops);

static kallsyms_lookup_name_fn p_kallsyms_lookup_name;
static qcom_scm_assign_mem_fn p_qcom_scm_assign_mem;
static gh_rm_get_vmid_fn p_gh_rm_get_vmid;
static gh_rm_register_platform_ops_fn p_gh_rm_register_platform_ops;
static gh_rm_unregister_platform_ops_fn p_gh_rm_unregister_platform_ops;
static bool scm_ops_registered;

static bool debug_log = true;
module_param(debug_log, bool, 0644);
MODULE_PARM_DESC(debug_log, "Log SCM VMID share/reclaim diagnostics to dmesg");

static bool fix_large_mem = true;
module_param(fix_large_mem, bool, 0644);
MODULE_PARM_DESC(fix_large_mem, "Enable kvcalloc kprobe hijack in gh_vm_mem_alloc/reclaim for >2GB guests");

/*
 * scm_fix=1 (default, same as upstream): replace the stock gunyah_qcom platform ops
 * with the SM8650 SCM VMID fix. init() fails (-EEXIST) unless stock gunyah_qcom has
 * been rmmod'ed first -- that is what service.sh does before insmod.
 * scm_fix=0: leave the stock ops alone and only install the kvcalloc hijack, i.e. no
 * rmmod, nothing to restore if this build misbehaves on a given device.
 */
static bool scm_fix = true;
module_param(scm_fix, bool, 0644);
MODULE_PARM_DESC(scm_fix, "Replace gunyah_qcom platform ops with the SCM VMID fix (default 1; needs stock gunyah_qcom unloaded)");

/*
 * The SM8650 SCM firmware rejects a single QCOM_SCM_MP_ASSIGN that covers more
 * than ~4 GiB, and qcom_scm_assign_mem() has no idea how to split one. The
 * kernel merges physically contiguous pages into one gh_rm_mem_entry, so a 5 GB
 * guest whose backing pages happen to be contiguous becomes ONE entry and gets
 * -EINVAL. Splitting each entry into <= parcel_max_mb pieces keeps every SCM
 * call inside the limit, regardless of how the host memory is laid out.
 *
 * parcel_split=0 (or parcel_max_mb=0) keeps the stock behaviour: one call per
 * entry. Needs scm_fix=1, since the splitting lives in the platform ops.
 */
static bool parcel_split = true;
module_param(parcel_split, bool, 0644);
MODULE_PARM_DESC(parcel_split, "Split oversized mem_entries into <=parcel_max_mb SCM assign calls (default 1)");

static unsigned int parcel_max_mb = 2048;
module_param(parcel_max_mb, uint, 0644);
MODULE_PARM_DESC(parcel_max_mb, "Max bytes per qcom_scm_assign_mem() call, in MiB (default 2048, 0 = no split; needs scm_fix=1)");

/*
 * Bytes per SCM assign call, or 0 when splitting is disabled.
 * Rounded down to 2 MiB so every chunk keeps the entry's own 2 MiB alignment,
 * which is what the huge-folio backed regions are built from.
 */
static u64 assign_chunk_bytes(void)
{
	u64 limit;

	if (!parcel_split || !parcel_max_mb)
		return 0;

	limit = (u64)parcel_max_mb << 20;
	limit &= ~((u64)SZ_2M - 1);
	if (!limit) {
		pr_warn_once("parcel_max_mb=%u is below 2 MiB, clamped to 2 MiB\n",
			     parcel_max_mb);
		limit = SZ_2M;
	}

	return limit;
}

static int resolve_kallsyms(void)
{
	struct kprobe kp = {
		.symbol_name = "kallsyms_lookup_name",
	};
	int ret;

	ret = register_kprobe(&kp);
	if (ret < 0) {
		pr_err("register_kprobe(kallsyms_lookup_name) failed: %d\n", ret);
		return ret;
	}

	p_kallsyms_lookup_name = (kallsyms_lookup_name_fn)kp.addr;
	unregister_kprobe(&kp);

	if (!p_kallsyms_lookup_name) {
		pr_err("kallsyms_lookup_name address is NULL\n");
		return -ENOENT;
	}

	p_qcom_scm_assign_mem = (qcom_scm_assign_mem_fn)
		p_kallsyms_lookup_name("qcom_scm_assign_mem");
	p_gh_rm_get_vmid = (gh_rm_get_vmid_fn)
		p_kallsyms_lookup_name("gh_rm_get_vmid");
	p_gh_rm_register_platform_ops = (gh_rm_register_platform_ops_fn)
		p_kallsyms_lookup_name("gh_rm_register_platform_ops");
	p_gh_rm_unregister_platform_ops = (gh_rm_unregister_platform_ops_fn)
		p_kallsyms_lookup_name("gh_rm_unregister_platform_ops");

	if (!p_qcom_scm_assign_mem || !p_gh_rm_get_vmid ||
	    !p_gh_rm_register_platform_ops || !p_gh_rm_unregister_platform_ops) {
		pr_err("SCM symbol lookup failed: scm=%px get_vmid=%px reg=%px unreg=%px\n",
		       p_qcom_scm_assign_mem, p_gh_rm_get_vmid,
		       p_gh_rm_register_platform_ops, p_gh_rm_unregister_platform_ops);
		if (scm_fix)
			return -ENOENT;
		pr_warn("scm_fix=0: continuing with kvcalloc only\n");
	}

	return 0;
}

static inline u16 qcom_scm_map_vmid(u16 vmid)
{
	if (vmid <= QCOM_SCM_MAX_MANAGED_VMID)
		return vmid;

	return QCOM_SCM_RM_MANAGED_VMID;
}

static int qcom_scm_gh_rm_pre_mem_share(void *rm, struct gh_rm_mem_parcel *mem_parcel)
{
	struct qcom_scm_vmperm *new_perms;
	u64 src, src_cpy, limit = 0, done_off = 0;
	int ret = 0;
	size_t i, n, j, done_i = 0;
	u16 self_vmid = 0, vmid;

	if (!mem_parcel || !mem_parcel->n_acl_entries)
		return -EINVAL;

	ret = p_gh_rm_get_vmid((struct gh_rm *)rm, &self_vmid);
	if (ret) {
		pr_warn("gh_rm_get_vmid failed: %d\n", ret);
		return ret;
	}

	new_perms = kcalloc(mem_parcel->n_acl_entries, sizeof(*new_perms), GFP_KERNEL);
	if (!new_perms)
		return -ENOMEM;

	for (n = 0; n < mem_parcel->n_acl_entries; n++) {
		vmid = le16_to_cpu(mem_parcel->acl_entries[n].vmid);
		new_perms[n].vmid = qcom_scm_map_vmid(vmid);
		if (mem_parcel->acl_entries[n].perms & GH_RM_ACL_X)
			new_perms[n].perm |= QCOM_SCM_PERM_EXEC;
		if (mem_parcel->acl_entries[n].perms & GH_RM_ACL_W)
			new_perms[n].perm |= QCOM_SCM_PERM_WRITE;
		if (mem_parcel->acl_entries[n].perms & GH_RM_ACL_R)
			new_perms[n].perm |= QCOM_SCM_PERM_READ;
	}

	src = BIT_ULL(qcom_scm_map_vmid(self_vmid));

	if (debug_log) {
		pr_info("pre_mem_share: self_vmid=0x%x (mapped=0x%x) n_acl=%zu dst0=0x%x(mapped=0x%x) n_entries=%zu label=%u\n",
			self_vmid, qcom_scm_map_vmid(self_vmid),
			mem_parcel->n_acl_entries,
			le16_to_cpu(mem_parcel->acl_entries[0].vmid),
			new_perms[0].vmid,
			mem_parcel->n_mem_entries,
			mem_parcel->label);
	}

	limit = assign_chunk_bytes();

	for (i = 0; i < mem_parcel->n_mem_entries; i++) {
		phys_addr_t phys = (phys_addr_t)le64_to_cpu(mem_parcel->mem_entries[i].phys_addr);
		u64 entry_size = le64_to_cpu(mem_parcel->mem_entries[i].size);
		u64 off = 0;

		while (off < entry_size) {
			u64 len = limit ? min_t(u64, limit, entry_size - off)
					: entry_size - off;

			src_cpy = src;
			ret = p_qcom_scm_assign_mem(phys + (phys_addr_t)off, (size_t)len,
						    &src_cpy, new_perms,
						    (unsigned int)mem_parcel->n_acl_entries);
			if (ret) {
				pr_warn("pre_mem_share: assign_mem failed at entry %zu/%zu off=%llu/%llu: %d\n",
					i, mem_parcel->n_mem_entries, off, entry_size, ret);
				done_i = i;
				done_off = off;
				goto rollback;
			}
			off += len;
		}
	}

	goto out;

rollback:
	src = 0;
	for (n = 0; n < mem_parcel->n_acl_entries; n++) {
		vmid = le16_to_cpu(mem_parcel->acl_entries[n].vmid);
		src |= BIT_ULL(qcom_scm_map_vmid(vmid));
	}

	/* Memory originates from host; rollback restores ownership to HLOS */
	new_perms[0].vmid = QCOM_SCM_VMID_HLOS;
	new_perms[0].perm = QCOM_SCM_PERM_EXEC | QCOM_SCM_PERM_WRITE | QCOM_SCM_PERM_READ;

	/*
	 * Undo exactly what went through: entries [0, done_i) in full, plus the
	 * first done_off bytes of entry done_i. The undo is chunked the same way,
	 * otherwise the rollback itself would hit the same -EINVAL on a 5 GB entry.
	 */
	for (j = done_i + 1; j-- > 0; ) {
		phys_addr_t phys = (phys_addr_t)le64_to_cpu(mem_parcel->mem_entries[j].phys_addr);
		u64 total = le64_to_cpu(mem_parcel->mem_entries[j].size);
		u64 done = (j == done_i) ? done_off : total;
		u64 off = 0;

		while (off < done) {
			u64 len = limit ? min_t(u64, limit, done - off) : done - off;

			src_cpy = src;
			WARN_ON_ONCE(p_qcom_scm_assign_mem(phys + (phys_addr_t)off,
							  (size_t)len, &src_cpy,
							  new_perms, 1));
			off += len;
		}
	}

out:
	kfree(new_perms);
	return ret;
}

static int qcom_scm_gh_rm_post_mem_reclaim(void *rm, struct gh_rm_mem_parcel *mem_parcel)
{
	struct qcom_scm_vmperm new_perms;
	u64 src = 0, src_cpy, limit = 0;
	int ret = 0, first_err = 0;
	size_t i, n;
	u16 self_vmid = 0, vmid;

	if (!mem_parcel || !mem_parcel->n_acl_entries)
		return -EINVAL;

	ret = p_gh_rm_get_vmid((struct gh_rm *)rm, &self_vmid);
	if (ret) {
		pr_warn("post_mem_reclaim: gh_rm_get_vmid failed: %d\n", ret);
		return ret;
	}

	new_perms.vmid = QCOM_SCM_VMID_HLOS;
	new_perms.perm = QCOM_SCM_PERM_EXEC | QCOM_SCM_PERM_WRITE | QCOM_SCM_PERM_READ;

	for (n = 0; n < mem_parcel->n_acl_entries; n++) {
		vmid = le16_to_cpu(mem_parcel->acl_entries[n].vmid);
		src |= BIT_ULL(qcom_scm_map_vmid(vmid));
	}

	if (debug_log) {
		pr_info("post_mem_reclaim: self_vmid=0x%x src=0x%llx n_entries=%zu label=%u\n",
			self_vmid, src, mem_parcel->n_mem_entries, mem_parcel->label);
	}

	limit = assign_chunk_bytes();

	for (i = 0; i < mem_parcel->n_mem_entries; i++) {
		phys_addr_t phys = (phys_addr_t)le64_to_cpu(mem_parcel->mem_entries[i].phys_addr);
		u64 entry_size = le64_to_cpu(mem_parcel->mem_entries[i].size);
		u64 off = 0;

		while (off < entry_size) {
			u64 len = limit ? min_t(u64, limit, entry_size - off)
					: entry_size - off;

			src_cpy = src;
			ret = p_qcom_scm_assign_mem(phys + (phys_addr_t)off, (size_t)len,
						    &src_cpy, &new_perms, 1);
			if (ret) {
				pr_warn("post_mem_reclaim: assign_mem failed at entry %zu/%zu off=%llu/%llu: %d\n",
					i, mem_parcel->n_mem_entries, off, entry_size, ret);
				if (!first_err)
					first_err = ret;
				/* keep reclaiming the remaining entries: the host
				 * still owns them and they must go back to HLOS */
				break;
			}
			off += len;
		}
	}

	return first_err;
}

static const struct gh_rm_platform_ops qcom_scm_gh_rm_fix_ops = {
	.pre_mem_share = qcom_scm_gh_rm_pre_mem_share,
	.post_mem_reclaim = qcom_scm_gh_rm_post_mem_reclaim,
};

static bool gh_has_qcom_extensions(void)
{
	struct arm_smccc_res res;
	uuid_t uuid;
	u32 *up;

	arm_smccc_1_1_invoke(GH_QCOM_EXT_CALL_UUID_ID, &res);

	up = (u32 *)&uuid.b[0];
	up[0] = lower_32_bits(res.a0);
	up[1] = lower_32_bits(res.a1);
	up[2] = lower_32_bits(res.a2);
	up[3] = lower_32_bits(res.a3);

	return uuid_equal(&uuid, &QCOM_EXT_UUID);
}

static int __init gunyah_qcom_fix_init(void)
{
	int ret;

	if (!scm_fix && !fix_large_mem) {
		pr_err("scm_fix and fix_large_mem are both 0 -- nothing to do\n");
		return -EINVAL;
	}

	/* Same order as upstream: probe the hypervisor extension before touching kallsyms. */
	if (scm_fix && !gh_has_qcom_extensions()) {
		pr_err("Qualcomm Gunyah hypervisor extensions not detected\n");
		return -ENODEV;
	}

	ret = resolve_kallsyms();
	if (ret)
		return ret;

	if (scm_fix) {
		ret = p_gh_rm_register_platform_ops(&qcom_scm_gh_rm_fix_ops);
		if (ret == -EEXIST) {
			pr_err("platform ops already registered; run 'rmmod gunyah_qcom' first\n");
			return ret;
		}
		if (ret) {
			pr_err("gh_rm_register_platform_ops failed: %d\n", ret);
			return ret;
		}
		scm_ops_registered = true;
	} else {
		pr_info("scm_fix=0: stock gunyah_qcom platform ops kept\n");
	}

	if (fix_large_mem) {
		ret = gh_kvcalloc_init(p_kallsyms_lookup_name);
		if (ret) {
			pr_warn("kvcalloc hijack skipped (%d)%s\n", ret,
				scm_ops_registered ? "; SCM VMID fix remains active" : "");
			if (!scm_ops_registered)
				return ret;   /* nothing left active -- fail loudly */
		}
	}

	pr_info("loaded successfully (scm_fix=%d%s%s)\n",
		scm_fix ? 1 : 0,
		scm_ops_registered ? " + SCM VMID fix" : "",
		fix_large_mem ? " + kvcalloc" : "");
	return 0;
}

static void __exit gunyah_qcom_fix_exit(void)
{
	gh_kvcalloc_exit();
	if (scm_ops_registered && p_gh_rm_unregister_platform_ops) {
		p_gh_rm_unregister_platform_ops(&qcom_scm_gh_rm_fix_ops);
		scm_ops_registered = false;
	}
	pr_info("unloaded\n");
}

module_init(gunyah_qcom_fix_init);
module_exit(gunyah_qcom_fix_exit);

MODULE_DESCRIPTION("SM8650 (Snapdragon 8 Gen 3) Gunyah SCM VMID Fix (Out-of-Tree GKI LKM)");
MODULE_AUTHOR("KhanhNguyen9872");
MODULE_LICENSE("GPL");
