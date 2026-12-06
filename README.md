# sm8650-gunyah-avf

Out-of-tree GKI kernel module (`gunyah_qcom_fix.ko`) and KernelSU / ReSukiSU / Magisk module to enable the Android Virtualization Framework (AVF) and fix Gunyah VM startup on Qualcomm Snapdragon 8 Gen 3 (`SM8650`) devices running `android14-6.1` GKI kernels without recompiling `boot.img`.


> **本 fork：面向 Redmi K80（`zorn`）**。功能与上游 `KhanhNguyen9872/sm8650-gunyah-avf` v1.3.0 **完全一致**——同样的 LKM（SCM VMID 修复 + kvcalloc 劫持）、同样的 `post-fs-data.sh` hypervisor 属性、同样的 shmem THP 设置、同样的 SELinux 规则、同样的 WebUI 与 bootloop guard。只改了与设备相关的部分：模块 id/名称、数据目录（`/data/adb/avf_gunyah_k80`）、构建产物命名、以及 README 里的机型说明。
>
> K80 实测环境：
> - 内核 `6.1.157-android14-11-g2de7246565ac-mi`（`android14-6.1` KMI，`pre-6.6 host kernel`）
> - `gunyah_qcom` 是可卸载 LKM（`/proc/modules` 里 refcount=0，无其它模块依赖它）→ 上游 `rmmod gunyah_qcom` + 接管 platform ops 的流程可用
> - 小米开源 `MiCode/Xiaomi_Kernel_OpenSource` 分支 `bsp-zorn-v-oss`（6.1.68）里，`vm_mgr_mm.c` 仍是 `kcalloc`，`gunyah_qcom.c` 也仍是上游那套旧写法（`src = BIT_ULL(QCOM_SCM_VMID_HLOS)`）；其 `struct gh_vm_mem` 与本仓库 `src/vm_mgr_internal.h` **逐字段一致**
> - 同一台机器上，`pseudo` 保护模式在 guest RAM 2048MB 时 SCM assign 通过、5120MB 时报 `Assign memory protection call failed -22`；`--protected-vm-without-firmware` 5120MB 可正常引导
>
> **新增开关（唯一与上游行为上的差异）**：`scm_fix` 模块参数，默认 `1`（= 完全等于上游：rmmod stock `gunyah_qcom` 并接管 platform ops）。建标记文件 `/data/adb/avf_gunyah_k80/no_scm_fix` 或 WebUI 里关掉「SCM VMID fix」，则 `service.sh` 不 rmmod、只传 `scm_fix=0`，模块退化为“只有 kvcalloc 修复”，stock ops 原样保留。其余开关（auto / no_kvcalloc / no_thp / unprot_prop / debug）与上游一致。
>
> 注意：stock `gunyah_qcom.ko` 在 `/vendor*` 里找不到（只可能是 vendor_boot ramdisk 里加载的），所以运行中 rmmod 之后装不回来——切换 `scm_fix` 需要**重启**。
>
> 构建：直接用下面的 DDK 容器（默认 `android14-6.1-20260313`）；如遇 `disagrees about version of symbol`，可在 Actions 里把 `ddk_image` 换成更新的 tag（如 `android14-6.1-20261202`）重跑。

## Problem Summary

On `SM8650` devices running `android14-6.1`, the Gunyah hypervisor (`hyp.mbn`) runs at EL2 and `/dev/gunyah` is present, but AVF and user-space VMMs (`crosvm`, `virtmgr`) typically fail for three reasons:

1. **SCM VMID mismatch in stock `gunyah_qcom.ko`**: Stock `drivers/virt/gunyah/gunyah_qcom.c` hardcodes `QCOM_SCM_VMID_HLOS` as the source VMID during memory share/reclaim instead of querying the caller's actual VMID via `gh_rm_get_vmid()` and mapping VMIDs above `QCOM_SCM_MAX_MANAGED_VMID (0x3F)` to `QCOM_SCM_RM_MANAGED_VMID (0x3A)`. On `SM8650`, this causes Gunyah Resource Manager to reject `GH_RM_RPC_VM_START (0x56000004)` with `Error: 2` (`misc gunyah: Failed to start VM: -19`).
2. **High-order `kmalloc` OOM for guests > 2 GB**: Stock `drivers/virt/gunyah/vm_mgr_mm.c` uses `kcalloc()` instead of `kvcalloc()` for `mapping->pages` and `parcel->mem_entries`. Allocating a 4 GB guest requests an 8 MB contiguous slab (`order > MAX_ORDER`), causing `gh_vm_mem_alloc()` to fail with `ENOMEM (os error 12)`.
3. **Disabled hypervisor boot properties**: OEM bootloaders often pass `androidboot.hypervisor.protected_vm.supported = "false"` and leave `ro.boot.hypervisor.vm.supported` and `ro.boot.hypervisor.version` unset, causing `virtmgr` to abort before invoking `crosvm`.
4. **SELinux policy denials in Enforcing mode**: `virtualizationservice` requires `mlstrustedsubject` and `setrlimit` permissions to raise `RLIMIT_MEMLOCK` across MLS categories, and `vendor_gunyah_dev` (`/dev/gunyah`) requires `mlstrustedobject` and `chr_file` access for `crosvm` and client domains.

## Architecture

| Component | Path | Purpose |
| :--- | :--- | :--- |
| Kernel module (SCM VMID) | `src/qcom_fix_main.c` | Out-of-tree replacement for `gunyah_qcom.ko` implementing `gh_rm_get_vmid()` and `qcom_scm_map_vmid()`. Resolves `qcom_scm_assign_mem` and Gunyah RM symbols dynamically via `kprobe("kallsyms_lookup_name")` to avoid vendor `MODVERSIONS` CRC mismatches. |
| Large-RAM fix (`>2 GB`) | `src/kvcalloc_fix.c` | Optional (`fix_large_mem=1`) kprobe hijack on `gh_vm_mem_alloc` / `gh_vm_mem_reclaim` replacing `kcalloc`/`kfree` with `kvcalloc`/`kvfree`, with module refcounting to prevent unload while vmalloc-backed mappings are live. |
| Early boot script | `module/post-fs-data.sh` | Sets `ro.boot.hypervisor.version=gunyah`, `ro.boot.hypervisor.protected_vm.supported=true`, and `ro.boot.hypervisor.vm.supported` (`false` by default for Protected-only `SM8650`, toggleable in WebUI) before `virtualizationservice` starts. |
| SELinux policy | `module/sepolicy.rule` | Grants `mlstrustedsubject`, `mlstrustedobject`, `process:setrlimit`, and `vendor_gunyah_dev` permissions for AVF and `crosvm`. |
| Late-start loader | `module/service.sh` | Configures `transparent_hugepage/shmem_enabled=advise` for 2-5 GB `--hugepages` VMs, unloads stock `gunyah_qcom`, and loads `gunyah_qcom_fix.ko` when auto-load is enabled, with an `insmod` marker bootloop guard. |
| WebUI | `module/webroot/index.html` | Offline KernelSU / ReSukiSU WebUI with hold-to-load/unload, auto-load, `kvcalloc`, `shmem THP`, unprotected prop, and `debug_log` toggles, live 2MB/4MB contiguous RAM status, Drop Caches, `vm info`, and module/`dmesg` logs. |
| Quick action | `module/action.sh` | Module card Action entry point that applies hypervisor properties, loads `gunyah_qcom_fix.ko`, and prints status + `vm info`. |
| Verification script | `module/test_avf.sh` | Verifies module state, hypervisor properties, `vm info`, Microdroid boot, and kernel logs in under one minute. |

## Supported Targets

| Target KMI | DDK Container | Notes |
| :--- | :--- | :--- |
| `android14-6.1` | `ghcr.io/ylarod/ddk-min:android14-6.1-20260313` | Verified against `6.1.145-android14-9` (`SM8650`, `CONFIG_GUNYAH=y`, `CONFIG_GUNYAH_PLATFORM_HOOKS=y`, `gunyah_qcom` as LKM). |

> Verified on REDMAGIC 9 Pro+ (`NX768J`, `SM8650`, `6.1.145-android14-9`, SELinux `Enforcing`): protected VMs boot `pvmfw` and Linux guest kernels (`crosvm --hypervisor gunyah --protected-vm --pci mem=[start=0x2c000000,size=0x2000000],cam=[start=0x2e000000,size=0x1000000]`). Note that commercial `SM8650` `hyp.mbn` firmware rejects unprotected VMs (`GH_RM_VM_AUTH_NONE`) at EL2.

## Installation

1. Download `avf-gunyah-sm8650-<version>-android14-6.1.zip` from the [Releases](../../releases) page.
2. Flash the ZIP in KernelSU, ReSukiSU, or Magisk Manager.
3. Reboot the device.
4. Open the module **WebUI** in KernelSU / ReSukiSU Manager, press and hold **Hold to Load** to verify `gunyah_qcom_fix.ko` loads cleanly on your kernel, then enable **Auto-load on boot** (disabled by default on fresh installs as a safety precaution).

## Verification

Run the bundled verification script as root after rebooting:

```sh
su -c "sh /data/adb/modules/avf_gunyah_sm8650/test_avf.sh"
```

To test the kernel module manually without rebooting:

```sh
su -c "rmmod gunyah_qcom; insmod /data/local/tmp/gunyah_qcom_fix.ko debug_log=1 && dmesg | grep gunyah_qcom_fix"
```

Runtime logs and bootloop guard state are stored in `/data/adb/avf_gunyah_k80/`. If the loader is blocked after a crash, reset the guard with:

```sh
su -c "sh /data/adb/modules/avf_gunyah_sm8650/service.sh reset"
```

## Building from Source

### GitHub Actions

Push a tag matching `v*` (for example `v1.0.0`) or trigger the **Build and Release** workflow manually from the Actions tab. The workflow builds `gunyah_qcom_fix.ko` inside `ghcr.io/ylarod/ddk-min:android14-6.1-20260313`, enforces a zero-warning gate, packages the flashable ZIP, generates `SHA256SUMS.txt`, and publishes a GitHub Release on tag pushes.

### Local Docker Build

```sh
docker run --rm -v "$PWD:/work" -w /work \
  ghcr.io/ylarod/ddk-min:android14-6.1-20260313 \
  make VER=android14-6.1

mkdir -p module/bin/android14-6.1
cp out/android14-6.1/gunyah_qcom_fix.ko module/bin/android14-6.1/
(cd module && zip -r9 ../avf-gunyah-sm8650-android14-6.1.zip .)
```

## Hardware Limits Measured on SM8650 (REDMAGIC 9 Pro+ / NX768J)

Verified on `6.1.145-android14-9`, 24 GB host RAM, SELinux `Enforcing`, with `gunyah_qcom_fix.ko` (`v1.3.0`, `fix_large_mem=1`), `shmem_enabled=advise`, and `--hugepages`:

| VMM / Mode | Guest RAM | vCPUs | Result | Notes |
| :--- | :--- | :--- | :--- | :--- |
| Stock AOSP `crosvm` (`--protected-vm` + `pvmfw`) | `4096 MB` | `6` | Boot OK (`0.245s` to `/init`) | Balanced stock AVF configuration |
| Stock AOSP `crosvm` (`--protected-vm` + `pvmfw`) | `5120 MB` | `4` | Boot OK (`0.237s` to `/init`) | Ceiling with stock AOSP `crosvm` single-parcel `pvmfw` lend |
| DroidVM `crosvm` (`--protected-vm-without-firmware`) | `8192 MB` | `8` | UEFI `BdsDxe` Boot OK | Recommended high-RAM Windows/Linux ARM64 config |
| DroidVM `crosvm` (`--protected-vm-without-firmware`) | `12288 MB` | `4` | UEFI `BdsDxe` Boot OK | Verified 12 GB guest RAM on 24 GB host |
| DroidVM `crosvm` (`--protected-vm-without-firmware`) | `16384 MB` | `6` | Timed out / host RAM bound | Exceeded live free host RAM (`~15.3 GB` available) |

## Notes for Snapdragon 8 Gen 3 (SM8650)

- For **stock AOSP `crosvm`** (`--protected-vm`), pass `--hugepages` and `--pci mem=[start=0x2c000000,size=0x2000000],cam=[start=0x2e000000,size=0x1000000]`. Stock `pvmfw` embeds AOSP `testkey_rsa4096.pem` for `avbtool` signing.
- For **DroidVM (`crosvm` + `edk2-gunyah.fd`)**, use **Protected without firmware** (`--protected-vm-without-firmware`) with **Hugepages** enabled (`shmem_enabled=advise` is set automatically by `service.sh`). This boots TianoCore UEFI cleanly up to **12 GB guest RAM** and **8 vCPUs** without AVB signing.
- Commercial `SM8650` `hyp.mbn` rejects unprotected VMs (`GH_RM_VM_AUTH_NONE`) at EL2.
- When using DroidVM on `SM8650`, disable **Prepare Lend mTHP** (manual 2 MB THP collapse split-lend triggers an EL2 fault on `SM8650`).

## Credits

- SM8650 Gunyah SCM VMID patch logic: [Andy312432](https://github.com/Andy312432/android_kernel_samsung_sm8650_gunyah), [Yizhou147](https://github.com/Yizhou147/Xiaomi14-8Gen3-Gunyah-Fix)
- GKI DDK container and out-of-tree LKM packaging patterns: [ylarod/ddk](https://github.com/ylarod/ddk), [Dere3046/_patchHarmony](https://github.com/Dere3046/_patchHarmony)

## License

GPL-2.0-only. See [LICENSE](LICENSE).
