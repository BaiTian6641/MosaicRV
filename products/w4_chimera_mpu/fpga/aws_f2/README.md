# MosaicRV `W4_STD_PROD` AWS EC2 F2 (`VU47P`) Custom Logic Shell (`cl_mosaicrv`)

Cloud-ready Custom Logic (CL) shell integrating MosaicRV `W4_STD_PROD` (`w4_chimera_mpu_axi4_top`, with optional multi-core `w4_cluster_top` parameter) onto the **AWS EC2 F2** (`xcvu47p-fsvh2892-2-e`, UltraScale+ `xcup`) HDK interface.

> **Verification Status (Honest Separation of Local vs Cloud Window):**
> - **LOCAL HOST VERIFIED (`PASS`):**
>   - `Verilator 5.052 -Wall` (0 warnings) + `slang-tidy` AST/RTL hygiene (`0` warnings, `0` errors)
>   - Local Verilator co-simulation (`make verify`, 4/4 CL shell checks): live OCL identity CSR readback (`MAGIC`, `BUILD_GIT_SHA`, `CFG_HASH`, `SKU_ID`, `PRODUCT_ID`), PCIe FLR handshake (`9` cycles), **`<8 µs` OCL hardware response watchdog negative control** (`257` cycles = `2.056 µs @ 125 MHz` / `1.028 µs @ 250 MHz`, returns `SLVERR` cleanly without bus hang), live RV64IMAC+Zifencei ELF boot with UART TX/RX OCL polling & live upstream AMO `AWLOCK`/`ARLOCK` stripping (**`0` AXI LOCK violations**)
>   - **4/4 Canonical Benchmark ELFs bit-exact vs Spike Golden Signatures through `cl_mosaicrv` (`make bench`):** `coremark_perf_rv64gc.elf`, `dhrystone_rv64gc.elf`, `fp_vec_bench_rv64gcv.elf`, and `wasm_sw_interp_rv64gc.elf` (all `tohost=1`, `4/4` signature match, `0` RAS faults, `0` `AWLOCK`/`ARLOCK` violations)
>   - Host Yosys `synth_xilinx -family xcup -uram` UltraScale+ resource sizing on `cl_mosaicrv` sub-blocks, `MoXOR-L2` bank, and full `w4_chimera_mpu_top`
> - **SCHEDULED FOR DEC 12–17 CLOUD WINDOW (`NOT_YET_RUN`):**
>   - Vivado `2024.2` AWS F2 HDK out-of-context & routed DCP synthesis (`hdk/aws_build_dcp_from_cl.sh` / `hdk/synth_cl_mosaicrv.tcl`)
>   - AFI generation (`aws ec2 create-fpga-image`) and live execution on an AWS EC2 `f2.6xlarge` instance

---

## 1. Architecture & Files

| File | Role |
|---|---|
| `cl_mosaicrv.sv` | Top-level AWS EC2 F2 Custom Logic wrapper integrating `w4_chimera_mpu_axi4_top` (`SKU=W4_STD_PROD`, `ENABLE_PG16K=1`, `PMM_PMLEN16_EN=1`, `ENABLE_CHIMERA_VM_FETCH=1`, `ICG_EN=0`), 2-stage separate-FF reset synchronizer (`rst_sync_s0_q` -> `rst_sync_s1_q`), PCIe FLR FSM (`sh_cl_flr_assert` -> `cl_sh_flr_done`), and local 16550A UART MMIO intercept at canonical PMA `MOSAIC_UART_BASE` (`0x0010_0000` + `0x1000_0000` alias). |
| `cl_mosaicrv_ocl_regs.sv` | 32-bit AXI4-Lite OCL register bank with cycle-exact **`<8 µs` hardware response watchdog** (default `WDG_CYCLES=256` = `2.048 µs @ 125 MHz` / `1.024 µs @ 250 MHz`), returning `SLVERR` (`2'b10`) + `0xDEAD_FA17` on stalled downstream accesses (`0x0100..0x0FFF`) so AWS F2 PCIe OCL can never hang. Exposes live `MAGIC`, `BUILD_GIT_SHA`, `CFG_HASH`, `SKU_ID`, `PRODUCT_ID`, core reset/halt/start, UART TX/RX 64B polling FIFOs, PC/commit/cycle/RAS/trap counters, and watchdog telemetry. |
| `cl_mosaicrv_axi_bridge.sv` | 64-bit -> 512-bit AXI4 width/burst adapter coalescing 8-beat 64B cache-line fills/writebacks into single 512-bit HBM/DDR beats while **hardwiring `m_axi_awlock_o = 1'b0` and `m_axi_arlock_o = 1'b0` + live SVA assertion** per AWS F2 Shell Errata (`cl_lock_stripped_cnt_o` telemetry counter tracks upstream AMO LOCKs stripped). |
| `tb_aws_f2_cl_cosim.cpp` | Local Verilator co-sim harness with ELF64 loader, 512-bit AXI4 HBM/DDR memory model (strict pre-edge NBA sampling + cycle-by-cycle `AWLOCK`/`ARLOCK` monitor), 4 CL shell/FLR/watchdog/boot tests, and `--bench` Spike-signature verification mode. |
| `fw/f2_boot_selftest.S` & `fw/f2_boot.ld` | Bare-metal RV64IMAC+Zifencei boot self-test exercising multiply/arith, `amoadd.d` (live LOCK-strip check), 64B golden HBM cache-line write + `fence.i`, UART TX banner + RX `'P'` polling echo (`PING_ACK`), and `wfi`. |
| `f2_hdk_manifest.json` | Locked AWS F2 HDK (`aws-fpga` `f2` branch >= `v2.0.0`), Vivado `2024.2`, part `xcvu47p-fsvh2892-2-e`, clock recipes (`A1` 125 MHz bring-up / `A0` 250 MHz target), and DCP/AFI metadata. |
| `hdk/aws_build_dcp_from_cl.sh`, `hdk/synth_cl_mosaicrv.tcl`, `hdk/cl_mosaicrv_f2_constraints.xdc`, `hdk/cl_mosaicrv_defines.vh` | Dec 12–17 Vivado `2024.2` DCP synthesis entrypoint enforcing Vivado version lock, `ASYNC_REG` reset-sync constraints, BRAM inference hints, and AWS F2 HDK build invocation. |

---

## 2. OCL 32-Bit AXI4-Lite CSR Map (`cl_mosaicrv_ocl_regs.sv`)

| Offset | Name | Access | Description |
|---|---|---|---|
| `0x000` | `REG_MAGIC` | RO | `0x4D52_5646` (`"MRVF"`) |
| `0x004` | `REG_BUILD_GIT_SHA` | RO | 32-bit build Git SHA |
| `0x008` | `REG_CFG_HASH` | RO | Live `W4_STD_PROD` hardware config hash (`[31:0]`) |
| `0x00C` | `REG_SKU_ID` | RO | `{width_cfg, sku_enum}` (zero-extended 4-bit SKU field, safe for 3-bit `w4_sku_e`) |
| `0x010` | `REG_PRODUCT_ID` | RO | `0x5734_4D50` (`"W4MP"`) |
| `0x014` | `REG_CORE_CTRL` | RW | `[0]` core_run, `[1]` soft_rst, `[2]` cache_en, `[3]` bpu_en, `[4]` fast_fetch, `[5]` pg16k_en |
| `0x018` | `REG_CORE_STATUS` | RO | `[0]` wfi_halted, `[1]` core_running, `[2]` flr_active, `[15:8]` uart_tx_lvl, `[23:16]` uart_rx_lvl |
| `0x01C`/`0x020` | `REG_ARCH_PC_{LO,HI}` | RO | Live architectural PC |
| `0x024`/`0x028` | `REG_COMMIT_CTR` / `REG_CYCLE_CTR` | RO | Committed instructions / cycles |
| `0x038`/`0x03C` | `REG_RAS_FAULT_CTR` / `REG_TRAP_CTR` | RO | RAS fault & trap telemetry counters |
| `0x040` | `REG_UART_TX_DATA` | RO (pop) | `[8]` valid, `[7:0]` byte popped from 64B core->host TX FIFO |
| `0x044` | `REG_UART_RX_DATA` | WO (push) | `[7:0]` byte pushed into 64B host->core RX FIFO |
| `0x04C` | `REG_WDG_CFG` | RO | `{16'h0, WDG_CYCLES[15:0]}` (default `256` cycles = `2.048 µs @ 125 MHz`) |
| `0x050`/`0x054` | `REG_WDG_TIMEOUT_CNT` / `REG_WDG_LAST_ADDR` | RO | Watchdog timeout count & offending OCL address |
| `0x058` | `REG_SCRATCH` | RW | 32-bit host read/write connectivity scratchpad |
| `0x100..0xFFF` | Downstream OCL Window | RW | Watchdog-guarded downstream window (returns `SLVERR` + `0xDEAD_FA17` after `WDG_CYCLES` if target stalls) |

---

## 3. Local Verification Evidence (`make verify` & `make bench`)

Run locally with:
```bash
source scripts/fast_verify_env.sh multi
make -C products/w4_chimera_mpu/fpga/aws_f2 BUILD_JOBS=2 verify
```

### 3.1 CL Shell, Watchdog Neg-Control & Boot Self-Test (`4/4 PASS`)

| Check | Measured Result |
|---|---|
| `1/4` OCL Identity | `MAGIC=0x4D525646`, `CFG_HASH=0x230105D8`, `SKU_ID=0x01400004`, `PRODUCT_ID=0x57344D50`, `SCRATCH=0xA5A55A5A` |
| `2/4` PCIe FLR Handshake | `cl_sh_flr_done` pulsed cleanly in `9` cycles |
| `3/4` OCL `<8 µs` Watchdog Neg-Control | Healthy downstream RD: `OKAY` in 3 cyc (`wdg_cnt=0`); stalled RD & WR caught in **`257/257` cycles (`2.056 µs @ 125 MHz` / `1.028 µs @ 250 MHz < 8.0 µs`)**, returning `SLVERR` + `0xDEAD_FA17`, `wdg_cnt=2`, post-timeout `REG_MAGIC` healthy! |
| `4/4` Live RV64IMAC ELF Boot | `commits=497`, `cycles=1472`, `ras_faults=0`, `512b_rd=46`, `512b_wr=3` (`full_line=2`), `lock_stripped=2`, **`AWLOCK_VIOL=0`**, **`ARLOCK_VIOL=0`**, UART `"MOSAICRV_F2_CL_BOOT_OK SKU=W4_STD_PROD"` + `"PING_ACK"` |

### 3.2 Canonical Benchmark ELFs Through `cl_mosaicrv` vs Spike Golden Signatures (`4/4 PASS`)

| Benchmark ELF | `tohost` | Spike Golden Sig Match | Timed Cycles | Timed Instret | IPC | 512b RD / WR | RAS Faults | `AWLOCK`/`ARLOCK` Viol |
|---|---:|---|---:|---:|---:|---|---:|---:|
| `coremark_perf_rv64gc.elf` | `1` | **4/4** (`0xE9F5E7141FD78E3A`) | `134,371` | `330,730` | **2.461** | `325` / `58` | `0` | **`0` / `0`** |
| `dhrystone_rv64gc.elf` | `1` | **4/4** (`0x6B705F33111484FF`) | `50,322` | `110,220` | **2.190** | `301` / `177` | `0` | **`0` / `0`** |
| `fp_vec_bench_rv64gcv.elf` | `1` | **4/4** (`0x79706656CBB33240`) | `30,143` | `23,122` | **0.767** | `295` / `91` | `0` | **`0` / `0`** |
| `wasm_sw_interp_rv64gc.elf` | `1` | **4/4** (`0x1281ADD7E479930F`) | `121,506` | `231,982` | **1.909** | `1,567` / `1,108` | `0` | **`0` / `0`** |

---

## 4. Measured UltraScale+ (`xcup` / `VU47P`) Resource Sizing Summary

Full numbers & per-submodule root-cause attribution live in [`../../pnr/w4_std_prod_top/W4_STD_PROD_SYNTH_AND_FPGA_REPORT.md`](../../pnr/w4_std_prod_top/W4_STD_PROD_SYNTH_AND_FPGA_REPORT.md).

- **`cl_mosaicrv` Shell Overhead** (`cl_mosaicrv_ocl_regs` + `cl_mosaicrv_axi_bridge` + `w4_chimera_mpu_axi4_bridge`): **`3,659` LUT6 (`0.28%` of `VU47P`)**, **`2,368` FF (`0.09%`)**, `0` BRAM36, `0` URAM288, `0` DSP48E2.
- **`MoXOR-L2` Bank** (`256 sets x 2 data ways`, `DATA_PACK_WAY_INTO_ADDR=1`, `ECC=1`, `MoXOR=1`): **`45,231` LUT6 (`3.47%`)**, **`12,724` FF (`0.49%`)**, **`14` BRAM36 equiv** (`8x RAMB36E2 + 12x RAMB18E2`), `0` DSP48E2.
- **Full Unmodified `W4_STD_PROD` Core (`w4_chimera_mpu_top`, Yosys `abc -lut 6`):** **`2,003,585` LUT6** (`1,937,633` logic + `65,952` LUTRAM), **`533,010` FF (`20.4%`)**, **`38` DSP48E2 (`0.42%`)**, **`890` BRAM36 equiv** (`807x RAMB36E2 + 165x RAMB18E2`; Yosys maps 64b byte-WE cache arrays 1-BRAM-per-byte-lane vs `~120–140` BRAM36 in Vivado SDP).
- **Honest `VU47P` Routable Core Count (`<= 65%` LUT timing-closure cap):**
  - **Unmodified RTL under Yosys fast `abc -lut 6`:** **`0` cores** (`153.7%` of `VU47P`) due to unannotated `fe_lbuf` (`144,384` FFs + `~400k` LUTs in `mosaic_core`), `mosaic_predictor` `SYNC_PRED_SRAM=0` (`149,507` LUT6), `mosaic_chimera_vm_fetch` (`~200k` LUT6), and `1.17M` uncombined `<=5`-input LUTs.
  - **Dec 12–17 Vivado `2024.2` Deployment Target** (after annotating `fe_lbuf` `ram_style="block"`, enabling `SYNC_PRED_SRAM=1`, and Vivado `LUT6_2`/`MUXF7`/`MUXF8` combining): **`~550k–750k` LUT6 -> `1` routable `W4_STD_PROD` core (`1C`, NOT `2C`/`4C`!) per `VU47P` FPGA** (`cl_mosaicrv` defaults to `1C`).

---

## 5. Dec 12–17 AWS EC2 F2 HDK `build_afi` Checklist

1. Launch **AWS FPGA Developer AMI** (`Vivado 2024.2`, `aws-fpga` `f2` branch >= `v2.0.0`, `c5.4xlarge` or `r5.4xlarge` build host with `>= 64 GiB` RAM).
2. Clone repository and source HDK environment:
   ```bash
   source $AWS_FPGA_REPO_DIR/hdk_setup.sh
   ```
3. Build DCP (`A1` = 125 MHz bring-up first, then `A0` = 250 MHz):
   ```bash
   cd products/w4_chimera_mpu/fpga/aws_f2
   CLOCK_RECIPE_A=A1 ./hdk/aws_build_dcp_from_cl.sh
   ```
4. Verify Vivado utilization (`<= 65%` LUT6 on `xcvu47p-fsvh2892-2-e`), `0` DRC, and positive WNS/WHS on `clk_main_a0`.
5. Upload DCP tarball to S3 and create AFI:
   ```bash
   aws s3 cp build/checkpoints/to_aws/*.Developer_CL.tar s3://<bucket>/dcp/
   aws ec2 create-fpga-image \
     --region us-east-1 \
     --name cl_mosaicrv_w4_std_prod \
     --input-storage-location Bucket=<bucket>,Key=dcp/<timestamp>.Developer_CL.tar \
     --logs-storage-location Bucket=<bucket>,Key=logs/
   ```
6. Load AFI on an **`f2.6xlarge`** instance (`fpga-load-local-image -S 0 -I <agfi-id>`), verify OCL `REG_MAGIC == 0x4D525646`, run the `<8 µs` watchdog probe, load `f2_boot_selftest.elf` + CoreMark/Dhrystone/FP-Vec/Wasm ELFs into HBM2E, and verify live signatures & UART output.
