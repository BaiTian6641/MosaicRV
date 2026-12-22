# Wave 25 Track B + Track C: True Dual-Backend `W4 Pod` & `W8 Pod` Architecture and AWS EC2 F2 (`XCVU47P`) `W4PD` Tri-Mode Live FPGA Integration

- **Base Git SHA:** `625abf23`
- **Generated (UTC):** `2026-12-08T05:01:39Z`
- **Machine-Readable Companion:** `results/reports/w25_pod_w4_w8_and_f2_trimode.json`
- **FPGA Capacity Artifact:** `products/w4_chimera_mpu/fpga/aws_f2/vu47p_pod_capacity_plan.json`

---

## 1. Executive Summary & Architectural Honesty Audit Resolution

1. **True Dual-Backend Donor Execution (`TRUE_DONOR_POD_EN = 1'b1`, Zero `split_pace_q` Throttling):**
   - Eliminated all legacy synthetic RV64IM engine paths (`TRUE_POD_EN=1` strictly active) and completely disabled `split_pace_q` artificial `SPLIT`-mode throttling (`SPLIT_W2_PACE_EN=0`), so `1xW2` (`W4 Pod`) and `1xW4` (`W8 Pod`) run genuinely unthrottled every clock cycle.
   - Partitioned physical execution clusters across the two slices (`POD_DONOR_CAPABLE = 1'b1` in `rtl/core/mosaic_core.sv`): each slice instantiates `POD_HALF_CLU` local execution clusters (`1` cluster/slice = `2` ALUs + BRU + `1` MulDiv on `W4 Pod`; `2` clusters/slice = `4` ALUs + `2` BRUs + `2` MulDiv on `W8 Pod`).
   - In `FS_FUSED_RUN`, Slice 0 (`u_c0`) dispatches ready integer/branch/MulDiv uops for clusters `POD_HALF_CLU .. CORE_CLUSTERS-1` across a **1-cycle registered forward Donor Ring** (`ring_ins0/1_pay_q`, `ring_md_pay_q`, `37`-channel `ring_wu_pay_q`, `ring_flush_q`/`ring_pflush_*_q`) directly into **Slice 1 (`u_c1`)'s physical `mosaic_iq`, physical `mosaic_cluster` ALU/BRU pipes, and physical `mosaic_md_unit`**, returning completions through **2-entry registered Return WB/Redirect/MulDiv FIFOs** into `u_c0`'s writeback arbiter, redirect arbiter, and ROB.
   - Implemented the mandatory `#704` exit-flush drain interlock (`DNR_WAIT_C0 -> DNR_EXIT_FLUSH -> DNR_IDLE` waiting for `c0_inflight_busy == 0`, `dnr_ring_inflight_c == 0`, and `pod_donor_worker_busy_o == 0`) so zero late completions can ever cross a `FUSED -> SPLIT` or `FUSED -> LOCKSTEP` mode boundary.
   - **Pre-Existing RTL Bug Found & Fixed:** Fixed an 8-entry read-tracking circular-FIFO (`l0a{0,1}_rdq_addr_q[0:7]`) wrap-around hazard in `rtl/core/mosaic_fused_dualcore.sv` when 2 non-blocking L1D MSHRs issued 16 burst beats concurrently under realistic DRAM latency (`dmem_latency >= 18`), by enforcing `l0a{0,1}_rdq_room_c = (l0a{0,1}_dn_out_q < 5'd8)` backpressure.
2. **Real Compiled RVA23 ELF Verification (`Spike` Bit-Exact Across Both `W4 Pod` & `W8 Pod`):**
   - **`W4 Pod` (`BASE_WIDTH=2`, `2xW2 <-> 1xW4 <-> D=2 DCLS`):** `FUSED 1xW4` (Donor ON) achieves **`1.141x` (`+14.1%`)** on `CoreMark` (`51.03%` physical donor execution on `u_c1`, `90.01%` of Monolithic Native `W4`), **`1.343x` (`+34.3%`)** on `Dhrystone` (`49.77%` donor execution), and **`1.606x` (`+60.6%`)** on `ILP4/MatVec` (`42.94%` donor execution) over genuinely unthrottled `1xW2` and `FUSED` Donor-OFF (`1.000x`, `c1_donor_exec == 0`), while `SPLIT 2xW2` delivers **`2.000x`** aggregate dual-hart throughput.
   - **`W8 Pod` (`BASE_WIDTH=4`, `2xW4 <-> 1xW8 <-> D=2 DCLS`):** `SPLIT 2xW4` delivers **`2.000x`** aggregate throughput (`4.1612` agg IPC on `CoreMark`), while `FUSED 1xW8` (Donor ON) delivers **`1.019x`** on `Dhrystone` (`51.24%` donor execution, `100.27%` of Monolithic `W8`), **`1.088x`** on memory-conflict-bound `16 KiB` L1D `ILP4/MatVec` (`34.63%` donor execution + `2,136` unified 2-bank `pa[6]^pa[12]` Tile-L0 rescue hits, **`99.88%`** of Monolithic `W8`), and **`1.376x` (`+37.6%`, `2.5396` IPC)** on Iso-Area `32 KiB` L1D `ILP4/MatVec` (`39.97%` donor execution), while honestly exposing the `+2`-cycle inter-slice ring latency crossover (`0.907x`) on low-ILP pointer-chasing `CoreMark` where `1xW4` (`2.081` IPC) already saturates serial branch/load chains.
3. **AWS EC2 F2 (`1x XCVU47P`, `f2.6xlarge`) `W4PD` Live Tri-Mode FPGA Integration & Capacity Fit:**
   - Added `CL_PROFILE_ID = 2` (`"W4PD"`, `0x5734_5044`, `HW_CFG_HASH = 0xe48c6407de12303e`) and `CL_PROFILE_ID = 3` (`"W8PD"`, `0x5738_5044`, `HW_CFG_HASH = 0x38402369507f933c`) with live OCL AXI4-Lite Tri-Mode control, fault-injection, and per-backend PMU registers (`0x00A0..0x00BC`).
   - Exact whole-chip `cl_mosaicrv` host-only `Yosys synth_xilinx -family xcup -uram` (`OMP_NUM_THREADS=1`, `0 $dlatch/$div/$mod`) confirms **`W4_POD_F2` fits Day-1 within the `<= 65%` single-`XCVU47P` LUT6 budget**: **`840,721` LUT6 (`64.49% <= 65.0%`)**, **`213,486` FFs (`8.19%`)**, **`1,452` BRAM36 (`72.02%`, lower than `W4_F2_BRINGUP`'s `1,468` = `72.82%`)**, **`744` URAM288 (`77.5%`)**, and **`24` DSP48E2 (`0.27%`)**!

---

## 2. Tri-Mode Runtime Transitions (`6/6` Directed Edges) & `D=2` MR-S-DCLS Lockstep Fault Containment

| Directed Runtime Transition | `W4 Pod` (`BASE_WIDTH=2`) Cycles | `W4` Dirty WB-L1D Lines Verified | `W8 Pod` (`BASE_WIDTH=4`) Cycles | `W8` Dirty WB-L1D Lines Verified | Lost Stores (`W4` / `W8`) | Verdict |
| :--- | ---: | ---: | ---: | ---: | ---: | :--- |
| `SPLIT->FUSED` | `939` | `16` | `970` | `16` | `0 / 0` | **PASS** |
| `FUSED->SPLIT` | `2,427` | `9` | `2,469` | `9` | `0 / 0` | **PASS** |
| `SPLIT->LOCKSTEP` | `2,344` | `16` | `4,295` | `16` | `0 / 0` | **PASS** |
| `LOCKSTEP->SPLIT` | `1,030` | `8` | `1,194` | `8` | `0 / 0` | **PASS** |
| `FUSED->LOCKSTEP` | `939` | `8` | `1,212` | `8` | `0 / 0` | **PASS** |
| `LOCKSTEP->FUSED` | `1,130` | `8` | `1,320` | `8` | `0 / 0` | **PASS** |

### `D=2` MR-S-DCLS Lockstep Verification (`tb_w4_pod_elf` & `tb_w8_pod_elf`)
- **Spike-Exact Dual-Slice Lockstep (`TIME_SKEW = 2` cycles):** Full `dhrystone_rva23` (`109,820` retired instructions) retired bit-exact vs Spike in `LOCKSTEP` mode with `0` comparator mismatches (`dcls_fault_cnt == 0`, `dcls_escaped_stores == 0`).
- **Safety Protocol Guards:** Sticky `lockstep_hard_lock_i` deterministically rejected `lockstep_exit_req_i`, `split_req_i`, and `fuse_req_i` (`protocol_reject == 1`), and unlocked non-cooperative `LOCKSTEP -> FUSED` (`sw_coop_ack_i == 0`) was cleanly rejected.
- **`5/5` Live Slice-1 Fault-Injection Scenarios:** Injected live bit-flips across Slice-1 retire register value, store write data, architectural PC, data-memory address, and trap cause/target; all `5/5` triggered synchronous bus clamp & architectural recovery with **`dcls_escaped_stores == 0`** on both `W4 Pod` and `W8 Pod`.

---

## 3. Five-Way Core Fusion & Tile-L0 vs Iso-Area `32 KiB` L1D Ablation (Real RVA23 ELFs)

#### W4 Pod (`BASE_WIDTH=2`: `2xW2 <-> 1xW4 <-> D=2 DCLS`) — 5-Way Core Fusion & Tile-L0 Ablation (`dmem_latency=18`)

| Benchmark (`instret`) | Config | Cycles (`H0`) | `H0` IPC (`Agg` IPC) | Score/MHz (`Agg`) | `C0` Iss / Exec / WB | `C1` Donor Iss / Exec / WB | Donor Share | Speedup vs `1xW2` | `%` of Mono `W4` | Tile-L0 (`B0/B1`) | Ext DRAM Rds |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `coremark_perf_rva23` (`307,435`) | `1` Unthrottled `1xW2` | `166,598` | `1.8454` | `6.0025` | `234,910 / 231,363 / 251,801` | `0 / 0 / 0` | `0.00%` | 1.000x | — | `0/0` | `903` |
| `coremark_perf_rva23` (`307,435`) | `2` Unthrottled `SPLIT 2xW2` | `166,598` | `1.8454 (3.6907)` | `6.0025 (12.0049)` | `234,910 / 231,363 / 251,801` | `0 / 0 / 0` | `0.00%` | 2.000x (agg) | — | `0/0` | `1,806` |
| `coremark_perf_rva23` (`307,435`) | `3` `FUSED 1xW4` Donor OFF (ctrl) | `166,598` | `1.8454` | `6.0025` | `234,910 / 231,363 / 251,801` | `0 / 0 / 0` | `0.00%` | 1.000x | — | `0/0` | `903` |
| `coremark_perf_rva23` (`307,435`) | **`4` `FUSED 1xW4` Donor ON** | `146,029` | `2.1053` | `6.8480` | `122,617 / 120,942 / 124,963` | `130,203 / 126,052 / 134,276` | `51.03%` | **1.141x** | **90.01%** | `0/0` | `940` |
| `coremark_perf_rva23` (`307,435`) | `5` Monolithic Native `W4` | `131,444` | `2.3389` | `7.6078` | `0 / 0 / 0` | `0 / 0 / 0` | `0.00%` | 1.267x | 100.00% | `0/0` | `911` |
| `coremark_perf_rva23` (`307,435`) | `L0-A` `FUSED` `pod_l0_en=0` (16K L1D) | `145,890` | `2.1073` | `6.8545` | `122,296 / 120,588 / 122,465` | `130,327 / 126,210 / 136,628` | `51.14%` | 1.142x | — | `0/0` | `954` |
| `coremark_perf_rva23` (`307,435`) | `L0-B` Iso-Area `32K L1D` `SPLIT 2xW2` | `166,570` | `1.8457 (3.6914)` | `6.0035 (12.0070)` | `234,888 / 231,355 / 251,791` | `0 / 0 / 0` | `0.00%` | 2.000x (agg) | — | `0/0` | `1,804` |
| `coremark_perf_rva23` (`307,435`) | `L0-C` Iso-Area `32K L1D` `FUSED 1xW4` | `145,890` | `2.1073` | `6.8545` | `122,296 / 120,588 / 122,465` | `130,327 / 126,210 / 136,628` | `51.14%` | **1.142x** (vs 32K 1H) | — | `0/0` | `954` |
| `dhrystone_rva23` (`109,820`) | `1` Unthrottled `1xW2` | `61,493` | `1.7859` | `1.8511` | `68,142 / 67,368 / 68,069` | `0 / 0 / 0` | `0.00%` | 1.000x | — | `0/0` | `1,520` |
| `dhrystone_rva23` (`109,820`) | `2` Unthrottled `SPLIT 2xW2` | `61,493` | `1.7859 (3.5718)` | `1.8511 (3.7022)` | `68,142 / 67,368 / 68,069` | `0 / 0 / 0` | `0.00%` | 2.000x (agg) | — | `0/0` | `3,040` |
| `dhrystone_rva23` (`109,820`) | `3` `FUSED 1xW4` Donor OFF (ctrl) | `61,493` | `1.7859` | `1.8511` | `68,142 / 67,368 / 68,069` | `0 / 0 / 0` | `0.00%` | 1.000x | — | `0/0` | `1,520` |
| `dhrystone_rva23` (`109,820`) | **`4` `FUSED 1xW4` Donor ON** | `45,807` | `2.3975` | `2.4850` | `33,985 / 34,511 / 34,153` | `34,345 / 34,189 / 34,714` | `49.77%` | **1.342x** | **101.17%** | `0/0` | `1,520` |
| `dhrystone_rva23` (`109,820`) | `5` Monolithic Native `W4` | `46,344` | `2.3697` | `2.4562` | `0 / 0 / 0` | `0 / 0 / 0` | `0.00%` | 1.327x | 100.00% | `0/0` | `1,520` |
| `dhrystone_rva23` (`109,820`) | `L0-A` `FUSED` `pod_l0_en=0` (16K L1D) | `45,805` | `2.3976` | `2.4851` | `34,109 / 34,636 / 34,276` | `34,220 / 34,063 / 34,591` | `49.58%` | 1.342x | — | `0/0` | `1,520` |
| `dhrystone_rva23` (`109,820`) | `L0-B` Iso-Area `32K L1D` `SPLIT 2xW2` | `61,491` | `1.7860 (3.5719)` | `1.8512 (3.7023)` | `68,142 / 67,368 / 68,070` | `0 / 0 / 0` | `0.00%` | 2.000x (agg) | — | `0/0` | `3,040` |
| `dhrystone_rva23` (`109,820`) | `L0-C` Iso-Area `32K L1D` `FUSED 1xW4` | `45,805` | `2.3976` | `2.4851` | `34,109 / 34,636 / 34,276` | `34,220 / 34,063 / 34,591` | `49.58%` | **1.342x** (vs 32K 1H) | — | `0/0` | `1,520` |
| `ilp4_matvec_rva23` (`46,706`) | `1` Unthrottled `1xW2` | `28,273` | `1.6520` | `212.2166` | `58,441 / 55,722 / 56,733` | `0 / 0 / 0` | `0.00%` | 1.000x | — | `0/0` | `4,688` |
| `ilp4_matvec_rva23` (`46,706`) | `2` Unthrottled `SPLIT 2xW2` | `28,273` | `1.6520 (3.3039)` | `212.2166 (424.4332)` | `58,441 / 55,722 / 56,733` | `0 / 0 / 0` | `0.00%` | 2.000x (agg) | — | `0/0` | `9,376` |
| `ilp4_matvec_rva23` (`46,706`) | `3` `FUSED 1xW4` Donor OFF (ctrl) | `28,273` | `1.6520` | `212.2166` | `58,441 / 55,722 / 56,733` | `0 / 0 / 0` | `0.00%` | 1.000x | — | `0/0` | `4,688` |
| `ilp4_matvec_rva23` (`46,706`) | **`4` `FUSED 1xW4` Donor ON** | `17,610` | `2.6522` | `340.7155` | `27,776 / 40,343 / 24,238` | `30,682 / 30,356 / 31,045` | `42.94%` | **1.605x** | **132.39%** | `0/0` | `4,672` |
| `ilp4_matvec_rva23` (`46,706`) | `5` Monolithic Native `W4` | `23,314` | `2.0033` | `257.3561` | `0 / 0 / 0` | `0 / 0 / 0` | `0.00%` | 1.213x | 100.00% | `0/0` | `4,688` |
| `ilp4_matvec_rva23` (`46,706`) | `L0-A` `FUSED` `pod_l0_en=0` (16K L1D) | `17,453` | `2.6761` | `343.7804` | `27,618 / 38,468 / 24,205` | `30,581 / 30,329 / 30,988` | `44.08%` | 1.620x | — | `0/0` | `4,688` |
| `ilp4_matvec_rva23` (`46,706`) | `L0-B` Iso-Area `32K L1D` `SPLIT 2xW2` | `28,273` | `1.6520 (3.3039)` | `212.2166 (424.4332)` | `58,441 / 55,722 / 56,733` | `0 / 0 / 0` | `0.00%` | 2.000x (agg) | — | `0/0` | `9,376` |
| `ilp4_matvec_rva23` (`46,706`) | `L0-C` Iso-Area `32K L1D` `FUSED 1xW4` | `17,453` | `2.6761` | `343.7804` | `27,618 / 38,468 / 24,205` | `30,581 / 30,329 / 30,988` | `44.08%` | **1.620x** (vs 32K 1H) | — | `0/0` | `4,688` |

#### W8 Pod (`BASE_WIDTH=4`: `2xW4 <-> 1xW8 <-> D=2 DCLS`) — 5-Way Core Fusion & Tile-L0 Ablation (`dmem_latency=18`)

| Benchmark (`instret`) | Config | Cycles (`H0`) | `H0` IPC (`Agg` IPC) | Score/MHz (`Agg`) | `C0` Iss / Exec / WB | `C1` Donor Iss / Exec / WB | Donor Share | Speedup vs `1xW4` | `%` of Mono `W8` | Tile-L0 (`B0/B1`) | Ext DRAM Rds |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `coremark_perf_rva23` (`307,435`) | `1` Unthrottled `1xW4` | `147,764` | `2.0806` | `6.7675` | `276,061 / 268,286 / 264,383` | `0 / 0 / 0` | `0.00%` | 1.000x | — | `0/0` | `926` |
| `coremark_perf_rva23` (`307,435`) | `2` Unthrottled `SPLIT 2xW4` | `147,764` | `2.0806 (4.1612)` | `6.7675 (13.5351)` | `276,061 / 268,286 / 264,383` | `0 / 0 / 0` | `0.00%` | 2.000x (agg) | — | `0/0` | `1,852` |
| `coremark_perf_rva23` (`307,435`) | `3` `FUSED 1xW8` Donor OFF (ctrl) | `147,764` | `2.0806` | `6.7675` | `276,061 / 268,286 / 264,383` | `0 / 0 / 0` | `0.00%` | 1.000x | — | `0/0` | `926` |
| `coremark_perf_rva23` (`307,435`) | **`4` `FUSED 1xW8` Donor ON** | `162,957` | `1.8866` | `6.1366` | `148,733 / 157,018 / 134,560` | `155,330 / 147,677 / 142,229` | `48.47%` | **0.907x** | **83.23%** | `0/0` | `978` |
| `coremark_perf_rva23` (`307,435`) | `5` Monolithic Native `W8` | `135,631` | `2.2667` | `7.3729` | `0 / 0 / 0` | `0 / 0 / 0` | `0.00%` | 1.089x | 100.00% | `0/0` | `916` |
| `coremark_perf_rva23` (`307,435`) | `L0-A` `FUSED` `pod_l0_en=0` (16K L1D) | `162,475` | `1.8922` | `6.1548` | `148,635 / 158,494 / 134,931` | `154,038 / 146,711 / 141,371` | `48.07%` | 0.909x | — | `0/0` | `997` |
| `coremark_perf_rva23` (`307,435`) | `L0-B` Iso-Area `32K L1D` `SPLIT 2xW4` | `147,461` | `2.0849 (4.1697)` | `6.7815 (13.5629)` | `276,021 / 268,262 / 264,363` | `0 / 0 / 0` | `0.00%` | 2.004x (agg) | — | `0/0` | `1,852` |
| `coremark_perf_rva23` (`307,435`) | `L0-C` Iso-Area `32K L1D` `FUSED 1xW8` | `162,475` | `1.8922` | `6.1548` | `148,635 / 158,494 / 134,931` | `154,038 / 146,711 / 141,371` | `48.07%` | **0.908x** (vs 32K 1H) | — | `0/0` | `997` |
| `dhrystone_rva23` (`109,820`) | `1` Unthrottled `1xW4` | `54,213` | `2.0257` | `2.0997` | `74,260 / 71,966 / 71,300` | `0 / 0 / 0` | `0.00%` | 1.000x | — | `0/0` | `1,520` |
| `dhrystone_rva23` (`109,820`) | `2` Unthrottled `SPLIT 2xW4` | `54,213` | `2.0257 (4.0514)` | `2.0997 (4.1994)` | `74,260 / 71,966 / 71,300` | `0 / 0 / 0` | `0.00%` | 2.000x (agg) | — | `0/0` | `3,040` |
| `dhrystone_rva23` (`109,820`) | `3` `FUSED 1xW8` Donor OFF (ctrl) | `54,213` | `2.0257` | `2.0997` | `74,260 / 71,966 / 71,300` | `0 / 0 / 0` | `0.00%` | 1.000x | — | `0/0` | `1,520` |
| `dhrystone_rva23` (`109,820`) | **`4` `FUSED 1xW8` Donor ON** | `53,220` | `2.0635` | `2.1389` | `36,463 / 36,659 / 34,884` | `39,611 / 38,525 / 37,397` | `51.24%` | **1.019x** | **100.27%** | `0/0` | `1,520` |
| `dhrystone_rva23` (`109,820`) | `5` Monolithic Native `W8` | `53,363` | `2.0580` | `2.1331` | `0 / 0 / 0` | `0 / 0 / 0` | `0.00%` | 1.016x | 100.00% | `0/0` | `1,520` |
| `dhrystone_rva23` (`109,820`) | `L0-A` `FUSED` `pod_l0_en=0` (16K L1D) | `53,268` | `2.0617` | `2.1369` | `36,274 / 36,367 / 34,776` | `39,745 / 38,671 / 37,546` | `51.54%` | 1.018x | — | `0/0` | `1,520` |
| `dhrystone_rva23` (`109,820`) | `L0-B` Iso-Area `32K L1D` `SPLIT 2xW4` | `54,211` | `2.0258 (4.0516)` | `2.0998 (4.1995)` | `74,258 / 71,963 / 71,298` | `0 / 0 / 0` | `0.00%` | 2.000x (agg) | — | `0/0` | `3,040` |
| `dhrystone_rva23` (`109,820`) | `L0-C` Iso-Area `32K L1D` `FUSED 1xW8` | `53,268` | `2.0617` | `2.1369` | `36,274 / 36,367 / 34,776` | `39,745 / 38,671 / 37,546` | `51.54%` | **1.018x** (vs 32K 1H) | — | `0/0` | `1,520` |
| `ilp4_matvec_rva23` (`46,706`) | `1` Unthrottled `1xW4` | `87,282` | `0.5351` | `68.7427` | `54,774 / 54,256 / 54,113` | `0 / 0 / 0` | `0.00%` | 1.000x | — | `0/0` | `26,688` |
| `ilp4_matvec_rva23` (`46,706`) | `2` Unthrottled `SPLIT 2xW4` | `87,282` | `0.5351 (1.0702)` | `68.7427 (137.4854)` | `54,774 / 54,256 / 54,113` | `0 / 0 / 0` | `0.00%` | 2.000x (agg) | — | `0/0` | `53,376` |
| `ilp4_matvec_rva23` (`46,706`) | `3` `FUSED 1xW8` Donor OFF (ctrl) | `86,808` | `0.5380` | `69.1181` | `54,774 / 54,256 / 54,113` | `0 / 0 / 0` | `0.00%` | 1.006x | — | `440/1528` | `24,720` |
| `ilp4_matvec_rva23` (`46,706`) | **`4` `FUSED 1xW8` Donor ON** | `80,227` | `0.5822` | `74.7878` | `25,784 / 61,292 / 22,044` | `32,632 / 32,476 / 32,321` | `34.63%` | **1.088x** | **99.87%** | `472/1664` | `24,392` |
| `ilp4_matvec_rva23` (`46,706`) | `5` Monolithic Native `W8` | `80,126` | `0.5829` | `74.8821` | `0 / 0 / 0` | `0 / 0 / 0` | `0.00%` | 1.089x | 100.00% | `464/1480` | `24,784` |
| `ilp4_matvec_rva23` (`46,706`) | `L0-A` `FUSED` `pod_l0_en=0` (16K L1D) | `79,430` | `0.5880` | `75.5382` | `25,792 / 61,422 / 22,062` | `32,593 / 32,437 / 32,295` | `34.56%` | 1.099x | — | `0/0` | `26,528` |
| `ilp4_matvec_rva23` (`46,706`) | `L0-B` Iso-Area `32K L1D` `SPLIT 2xW4` | `25,314` | `1.8451 (3.6901)` | `237.0230 (474.0460)` | `55,010 / 54,475 / 54,327` | `0 / 0 / 0` | `0.00%` | 6.896x (agg) | — | `0/0` | `9,648` |
| `ilp4_matvec_rva23` (`46,706`) | `L0-C` Iso-Area `32K L1D` `FUSED 1xW8` | `18,391` | `2.5396` | `326.2465` | `26,296 / 48,276 / 22,634` | `32,423 / 32,138 / 31,911` | `39.97%` | **1.376x** (vs 32K 1H) | — | `0/0` | `4,792` |

---

## 4. AWS EC2 F2 (`XCVU47P`, `f2.6xlarge`) Multi-Profile Co-Sim & Capacity Plan

### 4.1 Live Verilator AWS F2 Custom Logic (`cl_mosaicrv`) Co-Simulation Summary

| `CL_PROFILE` | `ID` | OCL Tag | Elaborated `HW_CFG_HASH` | Suites Verified | Key Measured Co-Sim Telemetry |
| :--- | :---: | :---: | :---: | :--- | :--- |
| `W4_STD_PROD` | `0` | `"PROD"` (`0x50524f44`) | `0x75b80555d788dd1f` | `6/6` + `4/4` neg | Full `W4` production identity, PCIS 512b DMA ELF boot, FLR, `<8 us` WDG, `AXI_VIOL=0` |
| `W4_F2_BRINGUP` | `1` | `"F2BU"` (`0x46324255`) | `0xd3f8cbd540e77a3c` | `6/6` | Distinct-identity single-core bring-up profile, PCIS DMA ELF boot, FLR, `AXI_VIOL=0` |
| **`W4_POD_F2`** | **`2`** | **`"W4PD"` (`0x57345044`)** | **`0xe48c6407de12303e`** | **`7/7` + `4/4` neg** | **`SPLIT(c0=437, c1=413) -> FUSED(W=4, c0_exec_d=1,215, c1_donor_exec_d=1,139 [48.39%], L0_b0=72, L0_b1=80) -> LOCKSTEP+FAULT_INJ(faults=1, escaped_stores=0) -> PCIe_FLR_RECOVERY=OK, AXI_VIOL=0`** |
| `W8_POD_F2` | `3` | `"W8PD"` (`0x57385044`) | `0x38402369507f933c` | Lint + `slang-tidy` + `xcup` | Parameterized `BASE_WIDTH=4` (`w8_pod_top`) Co-Sim/sizing hook (`0` warnings) |

### 4.2 Honest Host-Only `Yosys xcup` (`XCVU47P`) & `55 nm` Silicon Area Table

Device budget (`xcvu47p-fsvh2892-2-e`): `1,303,680` LUT6 (`65%` Day-1 CL target = `847,392` LUT6), `2,607,360` FF, `2,016` BRAM36, `960` URAM288, `9,024` DSP48E2.

| Target Configuration | CL LUT6 (`%` VU47P Raw / Incl. Shell) | CL Flip-Flops (`%` VU47P) | BRAM36 (`%` VU47P) | URAM288 (`%` VU47P) | DSP48E2 (`%` VU47P) | `$dlatch/$div/$mod` | `55 nm` Est. Complex Area (`SRAM KiB`) | Deployment Target |
| :--- | ---: | ---: | ---: | ---: | ---: | :---: | ---: | :--- |
| **`W4_POD_F2` (`W4PD` Whole-`cl_mosaicrv`)** | **`840,721` (`64.49%` / `79.49%`)** | **`213,486` (`8.19%`)** | **`1,452` (`72.02%`)** | **`744` (`77.5%`)** | **`24` (`0.27%`)** | **`0 / 0 / 0`** | **`3.034 mm^2` (`48.0 KiB`)** | **Day-1 Live FPGA Bitstream on `1x XCVU47P` (`f2.6xlarge`, `<= 65%` LUT6 PASS!)** |
| `W4_POD_CLUSTER_2C_MOXOR_L2_F2` (`1-Pod + 2B MoXOR-L2 + SoC`) | `1,024,742` (`78.6%` / `93.6%`) | `260,185` (`9.98%`) | `1,452` (`72.02%`) | `1000` (`104.17%`) | `24` (`0.27%`) | `0 / 0 / 0` | `3.708 mm^2` (`64.0 KiB`) | Optional Single-VU47P Tight-Fit / Dual-FPGA Cluster (`+186k` LUT6 for 2-Bank MoXOR-L2 + SoC) |
| `W8_POD_F2` (`W8PD`: `2xW4 <-> 1xW8 <-> DCLS`) | `2,318,552` (`177.85%` / `192.85%`) | `437,210` (`16.77%`) | `1,440` (`71.43%`) | `744` (`77.5%`) | `0` (`0.00%`) | `0 / 0 / 0` | `7.334 mm^2` (`88.0 KiB`) | Verified Bit-Exact in Verilator + `55 nm` / Multi-FPGA (`f2.48xlarge`) Target |

---

## 5. Single-Core, Multi-Pod Cluster (`MoXOR-L2`), & Repo Governance Signoff

- **`SKU=W4_STD_PROD` Single-Core Lint & AXI4 Simulation:** `make -C products/w4_chimera_mpu SKU=W4_STD_PROD lint sim-axi4` -> **PASS (`0` warnings, `0` regression when `POD_DONOR_CAPABLE == 0`)**.
- **Multi-Core & `3-Pod (6C) + 4-Bank MoXOR-L2` Cluster Verification:** `make -C products/w4_chimera_mpu SKU=W4_STD_PROD lint-cluster sim-cluster` -> **PASS (`52/52` checks across `1C`, `2C`, `4C`, `6C [POD_MODE_EN=1, TRUE_DONOR_POD_EN=1, ENABLE_XOR_COMP=1]`, and `8C`)**.
- **Full-Repo `PROFILE=p3` Verilator & `slang-tidy` AST Lint:** `make PROFILE=p3 lint lint-slang` -> **PASS (`0` errors; `[RegisterHasNoReset]`, `[OnlyAssignedOnReset]`, `[XilinxDoNotCareValues]`, `[NoLatchesOnDesign]`, `[AlwaysCombNonBlocking]`, `[EnforcePortPrefix]` all PASS)**.
- **ISA Oracle & Governance Checks:** `python3 tools/chimera/isa_oracles.py --check-r01` (`R01=0`), `make check-docs check-records check-isolation` (**PASS**), `git diff docs/` empty (`DOCS_DIFF=0`), commercial ASIC EDA tool name scan (`EDA_HITS=0`).
