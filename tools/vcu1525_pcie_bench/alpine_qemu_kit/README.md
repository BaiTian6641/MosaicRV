# MosaicRV W4 Alpine Linux `riscv64` + QEMU User-Mode TCG Staging Kit

Reproducible builder and pre-verified 4-ISA Linux benchmark staging kit for **MosaicRV W4-Chimera-MPU (certified v2.7, commit `4bf5fec2`)** targeting:
1. Immediate local verification on `qemu-system-riscv64 -machine virt`
2. Drop-in DDR4 OS + QEMU TCG baseline benchmarking on Xilinx **VCU1525** (`xcvu9p-fsgd2104-2L-e`) once the DDR4 DIMMs are physically installed.

## Contents

- `build_alpine_qemu_kit.py` - Self-contained reproducible kit builder:
  - Fetches Alpine Linux `riscv64` (`v3.23`, `3.23.8`) `alpine-minirootfs`, `linux-lts` (Linux `6.18.68-0-lts`), and `qemu-arm` / `qemu-aarch64` / `qemu-x86_64` (`10.1.5-r0`) with full `APKINDEX.tar.gz` transitive dependency resolution.
  - Note: Alpine `v3.23` (`qemu-*-10.1.5-r0`) is selected as default because Alpine `v3.21`'s `qemu-*-9.1.2-r1` static-PIE `riscv64` builds segfault at `epc=0` during thread init under Linux 6.12; `v3.23` boots and executes all 3 QEMU user-mode translators cleanly with 0 errors.
  - Compiles 12 static musl Linux ELFs across all 4 ISAs (`riscv64`, `arm` ARMv7-A, `aarch64`, `x86_64`):
    - **CoreMark 1.0** (`0xE9F5E7141FD78E3A`)
    - **Dhrystone 2.2** (`0x6B705F33111484FF`)
    - **Nested-JIT** (`mmap(RWX)` + dynamic codegen + 64 live SMC inline-cache patch rounds + cross-ISA golden digest `0x80F860859C140D86`)
  - Extracts `out/vmlinuz-lts` and uncompressed RISC-V `out/Image` (required by QEMU `-kernel` and OpenSBI `fw_jump`/`fw_payload`).
  - Packs `out/initramfs_alpine_qemu_rv64.cpio.gz` with `/init` and `/root/run_qemu_4isa_bench.sh`.
- `w4_vcu1525_ddr4.dts` (and compiled `w4_vcu1525_ddr4.dtb`) - Linux 6.x / OpenSBI Device Tree matching `products/w4_chimera_mpu/cluster/w4_cluster_top.sv` (`ACLINT` + `PLIC` + `NS16550A` + `Sstc` + `0x8000_0000` DDR4 window).
- `../config/mosaic_cfg_pkg_vcu1525_ddr4.svh` - Generated `mosaic_cfg_pkg` matching `config/memory/vcu1525_ddr4.json` (`4 GiB` cacheable DDR4 RAM `0x8000_0000..0x1_7FFF_FFFF` + non-cacheable ACLINT/PLIC/UART/VirtIO/APLIC/IMSIC/Cluster-CSR/Debug MMIO).
- `src/` - Portable Linux C benchmark wrappers and Nested-JIT RWX/SMC source.
- `benchmarks/` - Pre-compiled static musl Linux ELFs for all 4 ISAs.

## VCU1525 DDR4 Memory Manifest (`OS-P0-1`)

To build `w4_cluster_top` / `w4_chimera_mpu_top` with the full 4 GiB cacheable DDR4 PMA map (`0x8000_0000..0x1_7FFF_FFFF`) without altering canonical `config/memory/p0..p3.json`:

```bash
# Regenerate mosaic_cfg_pkg.svh with W4_STD_PROD + VCU1525 DDR4 4 GiB memory map
python3 products/w4_chimera_mpu/scripts/gen_product_manifest.py \
  --sku W4_STD_PROD \
  --memory-map config/memory/vcu1525_ddr4.json \
  --out products/w4_chimera_mpu/build/sku_W4_STD_PROD_vcu1525_ddr4

# Or directly via tools/gen_manifest.py:
python3 tools/gen_manifest.py \
  --profile p3 \
  --memory-map config/memory/vcu1525_ddr4.json \
  --out build/p3_vcu1525_ddr4
```

Pass `-I<out>/rtl` (or include `tools/vcu1525_pcie_bench/config/mosaic_cfg_pkg_vcu1525_ddr4.svh` ahead of default `build/sku_W4_STD_PROD/rtl`) to Vivado / Verilator / slang when building the VCU1525 DDR4 FPGA image.

## Reproducible Build

```bash
python3 build_alpine_qemu_kit.py --repo-root /Users/flare/MosaicRV
```

## Live Verification on Local `qemu-system-riscv64`

```bash
qemu-system-riscv64 \
  -machine virt -cpu rv64 -m 1G -smp 2 -nographic -no-reboot \
  -bios default \
  -kernel out/Image \
  -initrd out/initramfs_alpine_qemu_rv64.cpio.gz \
  -append "console=ttyS0 earlycon=sbi rdinit=/init autorun_bench=1 autopoweroff=1"
```

Drop `autorun_bench=1 autopoweroff=1` to enter an interactive Alpine Linux `riscv64` shell and run `/root/run_qemu_4isa_bench.sh` manually (optionally with `COREMARK_ITERS=100 DHRY_REPS=50`).
