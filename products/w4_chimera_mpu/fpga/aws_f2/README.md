# MosaicRV AWS EC2 F2 (`VU47P`) Official Custom Logic Shell (`cl_mosaicrv`)

Official cloud-ready Custom Logic (CL) shell integrating MosaicRV **`W4_STD_PROD`** (primary full-width target) and **`W4_F2_BRINGUP`** (explicit separate-identity `VU47P` FPGA bring-up fallback) onto the **AWS EC2 F2** (`xcvu47p-fsvh2892-2-e`, UltraScale+ `xcup`) HDK interface under Official AWS F2 **Clock Recipe `A1` (`clk_main_a0 = 250.0 MHz / 4.000 ns`)**.

> **Verification Status (Honest Separation of Local vs Cloud Window):**
> - **LOCAL HOST VERIFIED (`PASS`):**
>   - `Verilator 5.052 -Wall` (0 warnings) + `slang-tidy` AST/RTL hygiene (`0` warnings, `0` errors) on both `W4_STD_PROD` and `W4_F2_BRINGUP`
>   - Host Yosys `read_slang` (`OMP_NUM_THREADS=1`): **`0 $dlatch / 0 $div / 0 $mod`** across all R4 CL shell sub-blocks and `W4_F2_BRINGUP`
>   - Official AWS F2 HDK build script, 250 MHz Recipe `A1` XDC (`cl_mosaicrv_clocks.xdc`), and Vivado `2024.2` TCL unit tests (`hdk/test_hdk_entrypoint.py` PASS incl. 4 negative CLI controls)
>   - Local Verilator co-simulation (`make verify`, **5/5 CL checks + 4/4 negative identity controls KILLED + `SYNC_PRED_SRAM=0` A/B differential check PASS**):
>     1. **Strict Live OCL Identity:** live `CL_GIT_SHA`, full 64-bit `u_w4_core.product_cfg_hash_o` (`0x75B80555D788DD1F` on `W4_STD_PROD`, `0xD3F8CBD540E77A3C` on `W4_F2_BRINGUP`), live `SKU_ID`, live `FEATURE_FLAGS` (exact elaborated `SYNC_PRED_SRAM`, `cfg_hash_match=1`, `geom_sku_match=1`, `expected_cfg_hash_locked=1`), `REG_CL_PROFILE_ID` (`"PROD"` vs `"F2BU"`), and live `REG_GEOM_SUMMARY_{0,1}` — all strictly asserted against generated `w4_sku_expected.h`
>     2. **In-Flight PCIe FLR Drain & Wedged-Slave Bounded Abort:** idle FLR (`10` cyc), stalled concurrent 512-bit DDR Read & Write FLR drain (`35` cyc, **`0` AMBA AXI4 A3.2.1 VALID-drop/mutation violations**, **`0` premature `cl_sh_flr_done`**), and wedged-slave bounded abort escalation (`521` cyc, `flr_abort_cnt=1`, never hangs PCIe FLR)
>     3. **Programmable OCL `<8 µs` Watchdog Range & Hardware Clamp:** healthy 3-cycle target (`OKAY`, `wdg_cnt=0`), stalled RD/WR across `64 -> 65` cyc, `256 -> 257` cyc, `512 -> 513` cyc, out-of-range HIGH `4096 -> clamped 1984` (`1985` cyc = **`7.940 µs @ 250 MHz < 8.0 µs`**), and out-of-range LOW `2 -> clamped 8` (`9` cyc), returning `SLVERR` + `0xDEAD_FA17` with zero bus wedging
>     4. **Host DMA PCIS 512-bit ELF Loading & Signature Readback:** loads ELFs and reads back signatures strictly over official AWS F2 `sh_cl_dma_pcis_*` -> `cl_mosaicrv_ddr_arb` -> `cl_sh_ddr_*`, enforcing **`0` `AWLOCK`/`ARLOCK` violations** (live upstream AMO LOCK stripping verified)
>   - **4/4 Canonical Benchmark ELFs bit-exact vs Spike Golden Signatures** via PCIS DMA on **BOTH** `W4_STD_PROD` and `W4_F2_BRINGUP`: `coremark_perf_rv64gc.elf`, `dhrystone_rv64gc.elf`, `fp_vec_bench_rv64gcv.elf`, and `wasm_sw_interp_rv64gc.elf` (all `tohost=1`, `4/4` signature match, `0` RAS faults, `0` AXI4/LOCK violations)
>   - Real host Yosys `synth_xilinx -family xcup -uram` UltraScale+ resource sizing on updated R4 CL shell blocks (`4,773` LUT6 = `0.37%` VU47P) and full `W4_F2_BRINGUP` fallback (`831,621` LUT6 = `63.79%` raw VU47P, recorded in [`vu47p_capacity_plan.json`](vu47p_capacity_plan.json))
> - **NOT_RUN_LOCAL — SCHEDULED FOR DEC 12–17 CLOUD WINDOW:**
>   - Vivado `2024.2` AWS F2 HDK synthesis, place & route, timing/DRC signoff, and routed DCP generation on AWS EC2 (`hdk/aws_build_dcp_from_cl.sh` / `hdk/synth_cl_mosaicrv.tcl`)
>   - AFI generation (`aws ec2 create-fpga-image`) and live execution on an AWS EC2 `f2.6xlarge` instance

---

## 1. Architecture & Files

| File | Role |
|---|---|
| `cl_mosaicrv.sv` | Top-level AWS EC2 F2 CL wrapper integrating official `w4_chimera_mpu_axi4_top` (default `W4_STD_PROD`, `SYNC_PRED_SRAM=1`) or parameterized `w4_chimera_mpu_top` + `w4_chimera_mpu_axi4_bridge` (`SYNC_PRED_SRAM` override or distinct `W4_F2_BRINGUP`), official `sh_cl_dma_pcis_*` 512-bit host-to-DRAM slave, 2-stage reset synchronizer, 5-state in-flight-safe PCIe FLR FSM (`IDLE -> QUIESCE -> RESET -> DONE -> WAIT`), and local 16550A UART MMIO intercept. |
| `cl_mosaicrv_ocl_regs.sv` | 32-bit AXI4-Lite OCL CSR bank (`ABI v2`) with programmable, hardware-clamped `<8 µs @ 250 MHz` watchdog (`[8 .. 1984]` cyc, default `256` cyc = `1.024 µs @ 250 MHz`), live `CL_GIT_SHA`, 64-bit `HW_CFG_HASH_{LO,HI}`, live `SKU_ID`, live `FEATURE_FLAGS` (incl. `SYNC_PRED_SRAM`, `cfg_hash_match`, `geom_sku_match`), `CL_PROFILE_ID` (`"PROD"` vs `"F2BU"`), live `GEOM_SUMMARY_{0,1}`, `FLR_COUNT`, `WDG_CLAMP_CNT`, and 64B UART TX/RX FIFOs. |
| `cl_mosaicrv_axi_bridge.sv` | FLR-quiesce-safe 64-bit -> 512-bit AXI4 cache-line width/burst adapter with **hardwired `0` `AWLOCK`/`ARLOCK` + live SVA** and `cl_lock_stripped_cnt_o` telemetry. |
| `cl_mosaicrv_ddr_arb.sv` | 2-to-1 512-bit AMBA AXI4 arbiter (`sh_cl_dma_pcis_*` Host DMA + Core Bridge -> `cl_sh_ddr_*`) with 100% registered outputs (AMBA AXI4 A3.2.1), hardwired `0` `AWLOCK`/`ARLOCK` + live SVA, and FLR-safe quiesce/drain signaling. |
| `tb_aws_f2_cl_cosim.cpp` | Verilator co-sim harness with strict `w4_sku_expected.h` identity assertions + 4 negative identity CLI controls, cycle-exact AMBA AXI4 A3.2.1 protocol checker, configurable DDR stall/delay & freeze injector, real Host PCIS 512-bit ELF loader & signature readback, in-flight FLR test, programmable watchdog range & clamp test, and `--bench` Spike-golden verification mode. |
| `hdk/aws_build_dcp_from_cl.sh` | Official AWS F2 HDK build wrapper invoking `aws_build_dcp_from_cl.py --cl cl_mosaicrv --mode small_shell --clock_recipe_a A1 ...` with `--cl-profile W4_STD_PROD|W4_F2_BRINGUP`, `--dry-run`, live `CL_GIT_SHA`/`EXPECTED_CFG_HASH` export, and fail-closed validation. |
| `hdk/cl_mosaicrv_clocks.xdc` & `hdk/cl_mosaicrv_f2_constraints.xdc` | Official AWS F2 Recipe `A1` (`clk_main_a0 = 250.0 MHz / 4.000 ns`) clock constraints per AWS FPGA F2 Clock Recipes User Guide + physical `ASYNC_REG`/`RAM_STYLE`/`DONT_TOUCH` constraints. |
| `hdk/synth_cl_mosaicrv.tcl` | Vivado `2024.2` OOC synthesis & implementation TCL for `xcvu47p-fsvh2892-2-e` with hierarchical per-submodule utilization, WNS/WHS timing, DRC, first-failure-stage JSON capture, and routed DCP emission. |
| `hdk/test_hdk_entrypoint.py` | Local unit test proving official HDK CLI flags (never passes clock recipe to `--cl`/`-c`), negative CLI rejection, 250 MHz Recipe `A1` XDC compliance, and Vivado TCL / manifest integrity. |
| `scripts/gen_f2_bringup_manifest.py` & `scripts/run_f2_bringup_xcup_sizing.py` | Distinct-identity `W4_F2_BRINGUP` manifest generator (`OCL_PROFILE_ID="F2BU"`, `hw_cfg_hash64=0xD3F8CBD540E77A3C`) and host-only Yosys `synth_xilinx -family xcup -uram` capacity sizing script (`vu47p_capacity_plan.json`). |

---

## 2. OCL 32-Bit AXI4-Lite CSR Map (`cl_mosaicrv_ocl_regs.sv`, ABI v2)

| Offset | Name | Access | Description |
|---|---|---|---|
| `0x000` | `REG_MAGIC` | RO | `0x4D52_5646` (`"MRVF"`) |
| `0x004` | `REG_CL_GIT_SHA` | RO | Live build-time 32-bit Git SHA (`-GCL_GIT_SHA=32'h...`; default `0x0000_0000` unset sentinel) |
| `0x008` | `REG_HW_CFG_HASH_LO` | RO | Live `u_w4_core.product_cfg_hash_o[31:0]` (`0xD788_DD1F` on `W4_STD_PROD`, `0x40E7_7A3C` on `W4_F2_BRINGUP`) |
| `0x00C` | `REG_SKU_ID` | RO | `{NUM_CORES[7:0], product_node[2:0], 1'b0, CL_PROFILE_ID[3:0], product_sku[3:0], 8'd0, product_sku[3:0]}` |
| `0x010` | `REG_PRODUCT_ID` | RO | Live `u_w4_core.product_id_o` (`0x5734_4D50` `"W4MP"`) |
| `0x014` | `REG_CORE_CTRL` | RW | `[0]` core_run, `[1]` soft_rst, `[2]` cache_en, `[3]` bpu_en, `[4]` fast_fetch, `[5]` ztso_force_en, `[6]` pg16k_en |
| `0x018` | `REG_CORE_STATUS` | RO | `[0]` wfi_halt, `[1]` inflight_busy, `[3:2]` priv_mode, `[4]` trap_latched, `[5]` ztso_en, `[6]` geom_sku_match, `[7]` flr_active, `[8]` axi_lock_viol, `[9]` cfg_hash_match, `[10]` pcis_busy, `[31:16]` axi_inflight_cnt |
| `0x01C`/`0x020` | `REG_ARCH_PC_{LO,HI}` | RO | Live architectural PC |
| `0x024`/`0x028` | `REG_COMMIT_CTR` / `REG_CYCLE_CTR` | RO | Committed instructions / cycles |
| `0x02C`..`0x034` | `REG_TRAP_{CAUSE_LO,EPC_LO,EPC_HI}` | RO | Latched trap telemetry |
| `0x038`/`0x03C` | `REG_RAS_FAULT_CTR` / `REG_ZTSO_REPLAY_CTR` | RO | `{axi_err_cnt, ras_fault_cnt}` / Ztso replay counter |
| `0x040`/`0x044`/`0x048` | `REG_UART_{TX_DATA,RX_DATA,STATUS}` | RO/WO/RO | 64B core<->host UART polling FIFOs |
| `0x04C` | `REG_WDG_CFG` | RW | `[31:16]` RO `WDG_MAX_CYCLES` (`1984`), `[15:0]` RW clamped timeout cycles (`[8 .. 1984]`, default `256` = `1.024 µs @ 250 MHz`) |
| `0x050`/`0x054` | `REG_WDG_{TIMEOUT_CNT,LAST_ADDR}` | RO | Watchdog timeout count & offending OCL address |
| `0x058`/`0x05C` | `REG_SCRATCH` / `REG_VEC_RETIRE_CTR` | RW/RO | 32-bit scratchpad / vector retire counter |
| `0x060` | `REG_HW_CFG_HASH_HI` | RO | Live `u_w4_core.product_cfg_hash_o[63:32]` (`0x75B8_0555` on `W4_STD_PROD`, `0xD3F8_CBD5` on `W4_F2_BRINGUP`) |
| `0x064` | `REG_FEATURE_FLAGS` | RO | `[0]` elaborated `SYNC_PRED_SRAM`, `[1]` `ENABLE_PG16K`, `[2]` `PMM_PMLEN16_EN`, `[3]` `ENABLE_CHIMERA_VM_FETCH`, `[4..10]` other RTL flags, `[11]` `cfg_hash_match`, `[12]` `geom_sku_match`, `[13]` `expected_cfg_hash_locked`, `[19:16]` `CL_PROFILE_ID`, `[23:20]` `CLOCK_RECIPE_A_ID`, `[31:24]` `0x02` (ABI v2) |
| `0x068` | `REG_CL_PROFILE_ID` | RO | `0x5052_4F44` (`"PROD"`, `W4_STD_PROD`) or `0x4632_4255` (`"F2BU"`, `W4_F2_BRINGUP`) |
| `0x06C`/`0x070` | `REG_GEOM_SUMMARY_{0,1}` | RO | `{ROB_N, PRF_N}` and `{DECODE_W, RETIRE_W, LQ_N, SQ_N}` live from `u_w4_core` |
| `0x074` | `REG_FLR_COUNT` | RO | `{flr_abort_cnt[15:0], flr_done_cnt[15:0]}` |
| `0x078` | `REG_WDG_CLAMP_CNT` | RO | Count of out-of-range host writes clamped by hardware |
| `0x100..0xFFF` | Downstream OCL Window | RW | Watchdog-guarded downstream window (returns `SLVERR` + `0xDEAD_FA17` on stall) |

---

## 3. Local Verification Evidence (`make verify`)

Run locally with:
```bash
source scripts/fast_verify_env.sh multi
OMP_NUM_THREADS=1 make -C products/w4_chimera_mpu/fpga/aws_f2 BUILD_JOBS=3 verify
```

### 3.1 Official Shell, In-Flight FLR, Programmable Watchdog Range & Negative Controls (`PASS`)

| Check | Measured Result (`W4_STD_PROD`) | Measured Result (`W4_F2_BRINGUP`) |
|---|---|---|
| `1/5` Strict OCL Identity | `PROFILE=W4_STD_PROD (0x50524F44)`, live `GIT_SHA`, `HW_CFG_HASH=0x75B80555D788DD1F`, `SKU_ID=0x01404004`, `SYNC_PRED_SRAM=1`, `cfg_hash_match=1`, `geom_sku_match=1`, `GEOM=W4/ROB128/PRF160/LQ32/SQ24` | `PROFILE=W4_F2_BRINGUP (0x46324255)`, live `GIT_SHA`, `HW_CFG_HASH=0xD3F8CBD540E77A3C`, `SKU_ID=0x01413003`, `SYNC_PRED_SRAM=1`, `cfg_hash_match=1`, `geom_sku_match=1`, `GEOM=W2/ROB32/PRF64/LQ4/SQ4` |
| `2/5` PCIe FLR (Idle + In-Flight Stalled 512b RD&WR + Wedged Abort) | Idle `10` cyc; in-flight stalled drain `35` cyc (**`0` AXI4 A3.2.1 viol, `0` early done**); wedged-slave bounded abort `521` cyc (`flr_abort_cnt=1`) | Idle `10` cyc; in-flight stalled drain `35` cyc (**`0` AXI4 A3.2.1 viol, `0` early done**); wedged-slave bounded abort `521` cyc (`flr_abort_cnt=1`) |
| `3/5` Programmable OCL `<8 µs` Watchdog Range & Clamp | Healthy `OKAY` 3 cyc; stalled RD/WR: `64->65`, `256->257`, `512->513`, **`4096->clamped 1984 (1985 cyc = 7.940 µs @ 250 MHz < 8 µs)`**, `2->clamped 8 (9 cyc)`; `timeouts=10`, `clamps=2`, bus healthy | Identical cycle-exact latencies (`65/257/513/1985/9` cyc), `timeouts=10`, `clamps=2`, bus healthy |
| `4/5` Host PCIS 512b ELF Load | `f2_boot_selftest.elf` (`8 x 64B` lines via `sh_cl_dma_pcis_*`) | `f2_boot_selftest.elf` (`8 x 64B` lines via `sh_cl_dma_pcis_*`) |
| `5/5` Post-FLR ELF Boot & PCIS Signature Readback | `commits=491`, `cycles=1472`, `ras_faults=0`, `lock_stripped=2`, **`AXI_VIOL=0`**, UART + PCIS golden sig match | `commits=494`, `cycles=1472`, `ras_faults=0`, `lock_stripped=2`, **`AXI_VIOL=0`**, UART + PCIS golden sig match |
| Negative Identity Controls (`sim-neg`) | **4/4 KILLED** (`--neg-bad-git-sha`, `--neg-bad-hw-hash`, `--neg-bad-sync-pred`, `--neg-bad-sku`) | **4/4 KILLED** + **`--expect-prod-hash` REJECTED** (never masquerades as `W4_STD_PROD`) |
| `SYNC_PRED_SRAM=0` A/B Check (`sim-syncpred0`) | Elaborated `SYNC_PRED_SRAM=0` flips `FEATURE_FLAGS[0]=0` & changes `HW_CFG_HASH64` deterministically; **`--expect-prod-hash` REJECTED** | Supported via `SYNC_PRED_SRAM=0` |

### 3.2 Canonical Spike-Golden Benchmark ELFs via PCIS DMA (`4/4 PASS` on BOTH Profiles)

| Benchmark ELF | `tohost` | Spike Golden Sig Match | `W4_STD_PROD` Timed Cycles / IPC | `W4_F2_BRINGUP` Timed Cycles / IPC | `AXI_VIOL` / RAS Faults |
|---|---:|---|---:|---:|---:|
| `coremark_perf_rv64gc.elf` | `1` | **4/4** (`0xE9F5E7141FD78E3A`) | `137,918` / **2.398** | `231,021` / **1.432** | **`0` / `0`** |
| `dhrystone_rv64gc.elf` | `1` | **4/4** (`0x6B705F33111484FF`) | `48,393` / **2.278** | `66,335` / **1.662** | **`0` / `0`** |
| `fp_vec_bench_rv64gcv.elf` | `1` | **4/4** (`0x79706656CBB33240`) | `30,523` / **0.758** | `32,705` / **0.707** | **`0` / `0`** |
| `wasm_sw_interp_rv64gc.elf` | `1` | **4/4** (`0x1281ADD7E479930F`) | `124,583` / **1.862** | `183,422` / **1.265** | **`0` / `0`** |

---

## 4. Honest `VU47P` Capacity Plan (`W4_STD_PROD` vs `W4_F2_BRINGUP`)

Full machine-readable sizing data lives in [`vu47p_capacity_plan.json`](vu47p_capacity_plan.json) and [`vu47p_post_opt_sizing.json`](vu47p_post_opt_sizing.json).
All local measurements use **identical host-only Yosys `synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl` + `abc -lut 6`** (`OMP_NUM_THREADS=1`, `0 $dlatch/$div/$mod`). Note that Yosys `abc -lut 6` omits Vivado `LUT6_2` dual-output combining and `MUXF7`/`MUXF8` packing, so Yosys LUT6 is an upper-bound proxy (`~1.28x–1.54x` above Vivado `synth_design`/`opt_design`); real Vivado `2024.2` utilization & WNS/WHS are **`NOT_RUN_LOCAL`** until the Dec 12–17 AWS EC2 cloud window.

- **Hardened R4 `cl_mosaicrv` Shell Overhead** (`cl_mosaicrv_ocl_regs` `875` + `cl_mosaicrv_axi_bridge` `1,029` + `cl_mosaicrv_ddr_arb` `831` + `w4_chimera_mpu_axi4_bridge` `2,038`): **`4,773` LUT6 (`0.37%` of `VU47P`)**, **`3,744` FF (`0.14%`)**, `0` BRAM36, `0` URAM288, `0` DSP48E2.

| Metric (`VU47P`: `1,303,680` LUT6, `2,607,360` FF, `2,016` BRAM36) | **`W4_STD_PROD`** (Primary Target) | **`W4_F2_BRINGUP`** (Distinct Fallback) |
|---|---|---|
| **OCL Profile Tag / `CL_PROFILE_ID`** | `0x50524F44 ("PROD")` / `0` | `0x46324255 ("F2BU")` / `1` |
| **Live 64-bit `HW_CFG_HASH`** | `0x75B80555D788DD1F` | `0xD3F8CBD540E77A3C` (distinct; never aliases `PROD`) |
| **Elaborated Geometry** | 4-wide, `ROB=128`, `PRF=160`, `2x IQ=16`, `LQ=32`, `SQ=24`, `LSU=3`, `64K/64K` L1, `BR_CKPTS=8`, `SYNC_PRED_SRAM=1` | 2-wide, `ROB=32`, `PRF=64`, `1x IQ=4`, `ALU=1`, `LQ=4`, `SQ=4`, `LSU=1`, `16K/16K` L1, `BR_CKPTS=4`, `SYNC_PRED_SRAM=1` |
| **ISA / OS Compatibility** | Full RV64GCV + RVA23U64/S64 + Sv39/Sv48 + 16KB + PMLEN16 + H + OpenSBI/Linux + Wasm + Chimera VM | **Identical full ISA/OS compatibility** (RV64GCV + Sv39/Sv48 + 16KB + PMLEN16 + H + OpenSBI/Linux + Wasm + Chimera VM) |
| **Measured Yosys `xcup` Total CL LUT6 (Core + R4 Shell)** | `1,693,557` (`129.91%` raw / `144.91%` w/ 15% F2 Shell) | **`831,621` (`63.79%` raw `<= 65%` / `78.79%` w/ 15% F2 Shell; `-50.90%` vs `PROD`)** |
| **Measured Yosys `xcup` Total CL FFs** | `334,299` (`12.82%`) | **`208,571` (`8.00%`)** |
| **Measured Yosys `xcup` DSP48E2** | `38` (`0.42%`) | `50` (`0.55%`) |
| **Measured Yosys `xcup` BRAM36 equiv** *(Yosys shallow 4b slice overcount)* | `1,468` (`72.82%`) | `1,468` (`72.82%`; native Vivado SDP ~350–450 BRAM36) |
| **Projected Vivado `2024.2` LUT6 (`NOT_RUN_LOCAL`, 1.28x–1.54x `LUT6_2` pack)** | `~1.10M–1.32M` (`84%–101%` raw -> likely exceeds `65%` cap!) | **`~540k–650k` (`41.4%–49.8%` raw / `56.4%–64.8%` w/ 15% F2 Shell -> routable `<= 65%`!)** |
| **Vivado `2024.2` / EC2 `f2.6xlarge` Status** | `NOT_RUN_LOCAL` (Dec 12–17 cloud window) | `NOT_RUN_LOCAL` (Dec 12–17 cloud window) |

**Cloud Decision Rule (Dec 12–17 AWS EC2 `f2.6xlarge` Window):**
1. First build primary `CL_PROFILE=W4_STD_PROD` in Vivado `2024.2` (`hdk/aws_build_dcp_from_cl.sh --cl-profile W4_STD_PROD --clock_recipe_a A1`). Capture hierarchical utilization, WNS/WHS, DRC, and `*_stage_status.json`.
2. If full-width `W4_STD_PROD` exceeds the `65%` `VU47P` LUT6 routability ceiling or fails placement/routing congestion, immediately build the explicitly separate-identity fallback **`CL_PROFILE=W4_F2_BRINGUP`** (`hdk/aws_build_dcp_from_cl.sh --cl-profile W4_F2_BRINGUP --clock_recipe_a A1`), which is already empirically proven `<= 65%` raw VU47P even under conservative Yosys `abc -lut 6` and bit-exact on all 4/4 canonical Spike benchmarks. Host software distinguishes AFIs unambiguously via `REG_CL_PROFILE_ID` (`"PROD"` vs `"F2BU"`), `REG_HW_CFG_HASH_{HI,LO}`, and `REG_GEOM_SUMMARY_{0,1}`.

---

## 5. Dec 12–17 AWS EC2 F2 HDK `build_afi` Checklist (`NOT_RUN_LOCAL`)

1. Launch **AWS FPGA Developer AMI** (`Vivado 2024.2`, `aws-fpga` `f2` branch >= `v2.0.0`, `c5.4xlarge`/`r5.4xlarge` build host with `>= 64 GiB` RAM).
2. Clone repository and source HDK environment:
   ```bash
   source $AWS_FPGA_REPO_DIR/hdk_setup.sh
   ```
3. Build primary `W4_STD_PROD` DCP under Official AWS F2 Recipe **`A1` (`clk_main_a0 = 250.0 MHz`)**:
   ```bash
   cd products/w4_chimera_mpu/fpga/aws_f2
   ./hdk/aws_build_dcp_from_cl.sh --cl cl_mosaicrv --cl-profile W4_STD_PROD --clock_recipe_a A1 --mode small_shell
   ```
   *(If `W4_STD_PROD` exceeds 65% LUT6 on VU47P, run the distinct-identity fallback:)*
   ```bash
   ./hdk/aws_build_dcp_from_cl.sh --cl cl_mosaicrv --cl-profile W4_F2_BRINGUP --clock_recipe_a A1 --mode small_shell
   ```
   *(Dry-run locally without Vivado: `./hdk/aws_build_dcp_from_cl.sh --dry-run`.)*
4. Inspect `build/vivado_dcp/<CL_PROFILE>/cl_mosaicrv_<CL_PROFILE>_stage_status.json`, hierarchical utilization (`<= 65%` LUT6 on `xcvu47p-fsvh2892-2-e`), `0` DRC errors, and positive WNS/WHS on `clk_main_a0` (`4.000 ns`).
5. Upload DCP tarball to S3 and create AFI:
   ```bash
   aws s3 cp build/checkpoints/to_aws/*.Developer_CL.tar s3://<bucket>/dcp/
   aws ec2 create-fpga-image \
     --region us-east-1 \
     --name cl_mosaicrv_w4_std_prod \
     --input-storage-location Bucket=<bucket>,Key=dcp/<timestamp>.Developer_CL.tar \
     --logs-storage-location Bucket=<bucket>,Key=logs/
   ```
6. Load AFI on an **`f2.6xlarge`** instance (`fpga-load-local-image -S 0 -I <agfi-id>`), verify OCL `REG_MAGIC == 0x4D525646`, live `REG_CL_GIT_SHA`, 64-bit `REG_HW_CFG_HASH_{HI,LO}`, `REG_CL_PROFILE_ID`, `SYNC_PRED_SRAM == 1`, run the programmable `<8 µs` watchdog probe, load `f2_boot_selftest.elf` + CoreMark/Dhrystone/FP-Vec/Wasm ELFs via DMA PCIS (`sh_cl_dma_pcis_*`) into HBM2E, and verify live signatures & UART output.
