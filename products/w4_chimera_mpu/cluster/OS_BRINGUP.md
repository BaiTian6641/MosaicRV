# MosaicRV Full-Stack Multi-Core OS & 16 KiB-Page-Table SMP Bring-Up Suite

Self-contained, zero-external-toolchain-dependency firmware, Flattened Device Tree (`.dtb`), and 16 KiB-granule Sv48 SMP POSIX-style kernel bring-up suite running live on the merged MosaicRV **`w4_cluster_top`** (`ACLINT` + `PLIC` + `AIA APLIC/IMSIC` + `UART16550A` + `VirtIO-MMIO v2` + `MoXOR-L2` + `Coh-Sentinel` + `Cluster XVer/RAS`).

## 1. Suite Contents

| File | Role |
|---|---|
| `fdt_gen.py` | Pure-Python Flattened Device Tree (FDT v17, magic `0xd00dfeed`) generator & binary validator for `NUM_CORES in {1, 2, 4, 6, 8}` matching the exact `w4_cluster_top.sv` address map (`memory`, `cpus` + `riscv,sv48` + `mosaic,pg16k-capable`, `l2-cache`, `clint@2000000`, `plic@c000000`, `serial@10000000`, `virtio_mmio@10001000`, `aplic@10010000`, `cluster-csr@10020000`, `imsics@24000000`, `imsics@25000000`). |
| `bootrom.S` | Multi-hart BootROM (`0x0000_0000` reset window; relocatable). Hart 0 passes DTB PA (`0x8018_0000`) in `a1` and jumps to M-mode firmware; secondary harts park in `WFI` polling `ACLINT msip[mhartid]`. |
| `sbi_stub.S` | OpenSBI-compatible M-mode firmware (`0x8000_0000`). Configures `mtvec`, per-hart `mscratch`, `PMP`, `medeleg`/`mideleg`, `menvcfg` (`PBMTE` + `Zicbom`/`Zicboz`), enables hardware **16 KiB `PG16K` page granule via CSR `mcfg_mmu` (`0x7C2 = 1`)**, implements SBI v2.0 `BASE`/`TIME`/`IPI`/`HSM`/`DBCN` ecalls, and forwards M-mode `MTIP`/`MSIP` to S-mode `STIP`/`SSIP`. |
| `kernel_16k_smp_stub.S` | S-mode 16 KiB-granule Sv48 SMP kernel (`0x8002_0000`) + U-mode user program (`PA 0x8003_0000 -> VA 0x4177_0000`, `L0[1500]`). Parses live DTB, constructs 4-level Sv48-PG16K page tables (`14b` offset, `11b` VPNs), enables `satp (MODE=9)` + `sfence.vma`, brings up Hart 1 via `SBI_EXT_HSM` + `SBI_EXT_IPI` + `MoXOR-L2` AMO barrier, catches S-mode timer IRQ (`scause=0x8000000000000005`), prints console output via `UART16550A`, performs live `VirtIO-MMIO v2` split-virtqueue block read + IEEE 802.3 CRC32 verification, enters U-mode via `sret`, exercises all 4 x 4 KiB sub-pages inside a single 16 KiB user page, and handles U-mode `ecall` (`scause=8`). |
| `build_os_image.py` | Pure-Python two-pass RV64IA + Zicsr + Zifencei assembler & image packager (plus optional `--verify-gcc` cross-check against `riscv64-elf-gcc` / `riscv64-unknown-elf-gcc`). Emits raw binaries or C++17 header consumed by `sim/tb/w4_v31/tb_w22_os_cluster_boot.cpp`. |
| `sim/tb/w4_v31/tb_w22_os_cluster_boot.cpp` | Live Verilator E2E testbench instantiating `w4_cluster_top` (`2C/2B`, `L2_WAYS=4`, `L2_SETS=32`, `ENABLE_XOR_COMP=1`, `ENABLE_XVER_RAS=1`, `RESET_PC=0`) with AXI4 BootROM+RAM, live VirtIO-MMIO v2 split-virtqueue disk backend, and live UART16550A console capture. |

## 2. Physical & Virtual Memory Map (Sv48 16 KiB Granule)

| Physical Address | Virtual Address (S/U) | Size | Mapping / Purpose |
|---|---|---|---|
| `0x0000_0000` | M-mode Bare | `4 KiB` | BootROM (`bootrom.S`, `RESET_PC = 0`) |
| `0x0200_0000` | M-mode Bare | `64 KiB` | `mosaic_aclint` (accessed by M-mode SBI for `TIME`/`IPI`/`HSM`) |
| `0x1000_0000` | `0x1000_0000` (`L1[8]` superpage) | `32 MiB` | **32 MiB Sv48-PG16K L1 leaf superpage** covering `mosaic_uart16550` (`+0x0000`), `mosaic_virtio_mmio` (`+0x1000`), `mosaic_aia_aplic` (`+0x10000`), and Cluster Debug/RAS/Mailbox CSRs (`+0x20000`) |
| `0x8000_0000` | M-mode Bare | `16 KiB` | OpenSBI-compatible M-mode firmware (`sbi_stub.S`) |
| `0x8000_4000` | M-mode Bare | `16 KiB` | M-mode trap frames (`+0x0400`) & HSM mailboxes (`+0x0600`) |
| `0x8002_0000` | `0x8002_0000` (`L0_RAM[8]`) | `16 KiB` | S-mode SMP kernel `.text` / `.rodata` (`R|X`) |
| `0x8002_4000` | `0x8002_4000` (`L0_RAM[9]`) | `16 KiB` | S-mode kernel telemetry, stacks & `tohost` (`R|W`) |
| `0x8003_0000` | **`0x4177_0000` (`L0_USER[1500]`)** | `16 KiB` | **Non-identity U-mode user page (`R|W|X|U`, index `1500 >= 512` proves 11b `PG16K` VPN!)** |
| `0x8004_0000..0x8008_3FFF` | M/S page tables | `5 x 16 KiB` | Live Sv48-PG16K page tables (`L3`, `L2`, `L1`, `L0_USER`, `L0_RAM`) |
| `0x800A_0000` | `0x800A_0000` (`L0_RAM[40]`) | `16 KiB` | VirtIO-MMIO v2 split-virtqueue rings & 512B sector buffer (`Svpbmt PBMT_NC`) |
| `0x8018_0000` | `0x8018_0000` (`L0_RAM[96]`) | `16 KiB` | Live Flattened Device Tree `.dtb` (`R`, read-only) |

## 3. Reproducible Commands

```bash
# 1. Self-test FDT v17 generator across all 5 cluster topologies (1/2/4/6/8 cores)
python3 sim/os_bringup/fdt_gen.py --self-test

# 2. Build OS images & cross-verify `.S` sources with riscv64 gcc (when installed)
python3 sim/os_bringup/build_os_image.py --num-cores 2 --verify-gcc \
  --emit-cpp-header build/w22_os_boot/w22_os_image_data.h

# 3. Compile & run live full-stack OS cluster boot on w4_cluster_top (low-RAM -j 1)
python3 products/w4_chimera_mpu/scripts/gen_product_manifest.py \
  --sku W4_STD_PROD --out products/w4_chimera_mpu/build/sku_W4_STD_PROD
verilator --cc --exe --build -j 1 --x-assign 0 --x-initial unique \
  -Wall -Wno-DECLFILENAME -Wno-UNOPTFLAT \
  -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD -DMOSAIC_CLUSTER_SOC_MMIO \
  -Iproducts/w4_chimera_mpu/build/sku_W4_STD_PROD/rtl \
  -Iproducts/w4_chimera_mpu/rtl -Iproducts/w4_chimera_mpu/bus \
  -f rtl/w4_v31_vlib.f -f rtl/w4_v31_legacy_vlib.f \
  products/w4_chimera_mpu/verify/mosaic_core_lint.vlt \
  -GNUM_CORES=2 -GNUM_BANKS=2 -GL2_WAYS=4 -GL2_SETS=32 \
  -GENABLE_XOR_COMP=1 -GENABLE_XVER_RAS=1 -GPOD_MODE_EN=0 -GRESET_PC=0 \
  --top-module w4_cluster_top --Mdir build/w22_os_boot/obj -o sim_w22_os_cluster_boot \
  -CFLAGS "-O1 -std=c++17 -I$(pwd)/build/w22_os_boot" \
  rtl/common/mosaic_pkg.sv rtl/common/mosaic_uop_pkg.sv \
  rtl/common/mosaic_htlb_pkg.sv rtl/core/backend/mosaic_core_internal_pkg.sv \
  products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv \
  rtl/core/lsu_cache/mosaic_ztso_snoop.sv rtl/core/backend/mosaic_core.sv \
  products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv \
  products/w4_chimera_mpu/bus/w4_chimera_mpu_tilelink_bridge.sv \
  products/w4_chimera_mpu/cluster/w4_cluster_top.sv \
  sim/tb/w4_v31/tb_w22_os_cluster_boot.cpp
./build/w22_os_boot/obj/sim_w22_os_cluster_boot
```

## 4. Measured Live `w4_cluster_top` Bring-Up Results

Executed live on `w4_cluster_top` (`NUM_CORES=2`, `NUM_BANKS=2`, `L2_WAYS=4`, `L2_SETS=32`, `ENABLE_XOR_COMP=1`, `ENABLE_XVER_RAS=1`, `RESET_PC=0`, Verilator 5.052):

| Metric | Measured Result |
|---|---|
| E2E Verification Checks | **`31 PASS, 0 FAIL`** (`done=1`, `err=0`) |
| Total Boot Cycles | **`170,729`** cycles |
| Retired Instructions | Core 0: **`27,256`** (`wfi=1`), Core 1: **`228`** (`wfi=1`) |
| Completion Mailboxes | `MAILBOX0 = 0x5732324f0000007f` (`W22O` + stage mask `0x7F`), `MAILBOX1 = 0xffdd111136bfa4f8` |
| Live `UART16550A` Capture | **`337`** bytes (all 8 SBI + OS + VirtIO + U-mode banner lines verified) |
| Live `VirtIO-MMIO v2` DMA | `dma_rd=4`, `dma_wr=3`, `desc=1`, `used_done=1`, sector 0 IEEE 802.3 CRC32 = **`0x36bfa4f8`** |
| Live `Sv48-PG16K` U-Mode | Non-identity VA `0x4177_0000` (`L0[1500]`), 4 x 4 KiB sub-page XOR digest `0xFF553355FFDD1111`, `scause=8` |
| Live `MoXOR-L2` & `Sentinel` | `hits=3506`, `misses=189`, `probes=23`, `comp16=17`, `comp32=3`, `sentinel_dr=0x1`, `clamp=0` |
| Live `AXI4` Bus | `AR=189` (`8-beat=189`, `bootrom=3`, `virtio_used=1`, `virtio_sect=8`, **`0`** protocol errors) |
| Toolchain Cross-Check | Pure-Python RV64 assembler + `riscv64-elf-gcc` (3/3 `.S` files clean) + `dtc -I dtb -O dts` (0 warnings) |
