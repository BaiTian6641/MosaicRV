# Wave 27 Phase 27.3 Track 27.3A Closure Report: W8 Pod vs 2× Standalone W4 Shared-L2 Dual-Task Shootout, Runtime Fusion Hysteresis, and Controlled Remote-ALU Steer A/B

**Branch:** `w27-track-273a` (base `8b1c7aef`, unified Phase 27.1 + 27.2)  
**Machine-Readable Evidence:** [phase27_3a_w8pod_l2_report.json](phase27_3a_w8pod_l2_report.json)  
**Harness & Driver:** [tb_w27_273a_w8pod_l2_shootout.cpp](../../../sim/tb/tb_w27_273a_w8pod_l2_shootout.cpp) · [run_w27_w8pod_l2_shootout.py](../../../scripts/run_w27_w8pod_l2_shootout.py)  
**Formal Proof:** [w27_273a_remote_steer_equiv.sv](../../../formal/w27_273a_remote_steer_equiv.sv) · [w27_273a_remote_steer_equiv.sby](../../../formal/w27_273a_remote_steer_equiv.sby)

---

## 1. Executive Summary & Architectural Decisions

| Deliverable / Question | Measured Result (Real RTL `mosaic_l2_coh_dir` 256 KiB + Shared 64b DRAM) | Decision / Takeaway |
| :--- | :--- | :--- |
| **Shared-L2 Iso-Freq Area Break-Even (`WCB=0`)**<br>*(vs Astra private-RAM `< 1.887× W4`)* | **All-6 dual-task:** **`< 1.8689× W4`** @`18c` (`6.55%` discount needed) · **`< 1.8621× W4`** @`40c` (`6.90%` discount)<br>**Astra-3 compute subset:** **`< 1.8899× W4`** @`18c` (`5.51%`) · **`< 1.8974× W4`** @`40c` (`5.13%`) | Real shared-L2 contention **tightens** the Pod area budget below Astra's `1.887×` once L1D-overflowing workloads (`2× general_stress`, mixed runs) are included: W8 Pod's halved 32 KiB L1D spills `+13.0%` more DRAM reads and `+81%` more L2 bank conflicts (`2× general_stress` `0.894×` @`18c`, `0.866×` @`40c`). |
| **Bonus WCB Sensitivity (`W27_CORE_WCB_EN=1`)** | Makespan geomean gain: `2× W4` **`+9.46%`** @`18c` / **`+8.93%`** @`40c`; `W8 Pod SPLIT` **`+8.23%`** / **`+8.02%`**.<br>Break-even shifts to **`< 1.8539× W4`** @`18c` (`-0.75 pp`) · **`< 1.8552× W4`** @`40c` (`-0.34 pp`). | Phase 27.2B's WCB delivers massive wins on both designs (`+11–18%` on `dhrystone` & single/mixed `general_stress`), and slightly **widens** Standalone W4's edge because relieving store-drain stalls exposes W4's 2× larger 64 KiB L1I/L1D advantage. |
| **Runtime Fusion Hysteresis Policy**<br>*(`N*(C_sp/f_sp - C_fu/f_fu) > T_sw + T_opp`)* | Dirty switch `3,373c` (`952+2,421c`): only `ilp4` (`N>=5`) & `dhrystone` (`N>=5` @L2, `N>=31` priv) break even at iso-freq with idle H1. `0/5` break even at `f_fused = 0.95*f_split`. Cooldown hysteresis turns `-1.68%` boundary thrashing (`40` switches) into **`+0.00%` (`0` switches)** while retaining **`91–93%`** of oracle gain on long phases. | **Keep `SPLIT` as default mode.** Never fuse when a 2nd hart is ready (`SPLIT` beats back-to-back serial `FUSED` by **`1.38×–2.06×`**) or if `f_fused < 0.96*f_split`. Use `k_enter = clamp(ceil(T_sw/save), 3, 8)` + `cooldown=4` segments for idle-H1 long-phase opportunistic fusion. |
| **Controlled Minimal Remote-ALU Steer A/B**<br>*(`W27_POD_REMOTE_ALU_EN`, `+128` unchanged)* | **Private 18c:** geomean **`-0.003%`** (`0.99997×`, 3 wins / 2 regressions)<br>**Shared-L2 18c:** geomean **`+0.031%`** (`1.00031×`, 3 wins / 2 regressions)<br>**Telemetry:** `loc_iq_stall_cyc == 0` on **5/5** benches; squashed remote work rises **`2.59×–2.86×`** on branchy kernels (`CoreMark 527->1,507`, `general_stress 808->2,091`). | **KEEP DEFAULT `W27_POD_REMOTE_ALU_EN = 1'b0`.** Local Slice-0's 4 ALUs (`2×16` IQ) never stall on any canonical benchmark; borrowing Donor port 0 during serial-branch throttle trades zero local IQ relief for `+3c` ring latency and `~2.7×` higher wrong-path squash waste. |
| **Bonus P0 Correctness Fix Uncovered** | Fixed pre-existing 3-bit `CORE_IGEN_W` wraparound aliasing bug in `mosaic_core.sv` Worker recent-WB CAM (`g_pod_w_rec_cam` / `w_rec_v_q`) exposed on CoreMark `0x800095ca` (`sext.h t6, a6`). | Added 15-cycle TTL (`w_rec_ttl_q`, 32 FFs on Worker only) + incoming-producer tag invalidation (`w_rec_in_tag_kill_c`), proven by Z3 k-induction (`w27_273a_remote_steer_equiv.sby`) with **100% bit-exact** `REM=0` preservation (`15/15` Astra exact). |

---

## 2. Shared-L2 Simulation Architecture & Bit-Exact Parity Validation

### 2.1 Real-RTL Shared-L2 & Outer-DRAM Subsystem
Rather than using a behavioral cache proxy, [tb_w27_273a_w8pod_l2_shootout.cpp](../../../sim/tb/tb_w27_273a_w8pod_l2_shootout.cpp) links **real synthesizable RTL `mosaic_l2_coh_dir`** (`Vmosaic_l2_coh_dir__ALL.a`) directly behind both dual-hart core complexes:

- **Shared L2 RTL (`mosaic_l2_coh_dir`):** `256 KiB` total (`NUM_MASTERS=2`, `NUM_BANKS=4`, `NUM_SETS=256`, `TAG_WAYS=4`, `DATA_WAYS=4`, `64 B` lines, `PA_W=48`, `AXI_DATA_W=64`, `ECC_EN=1`, bijective XOR bank hash, MoXOR + SECDED compression).
  - *Sizing rationale:* Single-hart `general_stress` (~150 KiB working set) overflows both W4 (64 KiB) and W8 Pod (32 KiB) L1Ds while largely fitting in 256 KiB L2, whereas **`2× general_stress` (~300 KiB > 256 KiB)** genuinely triggers real L2 capacity evictions (hit rate drops `14.45% -> 7.18%`), inter-hart bank conflicts (`265–683` cycles), and shared outer-DRAM queuing.
- **Outer Memory Channel:** Single shared `64-bit` 8-beat AXI4 DRAM channel (`64 bits/cyc` peak read & write bandwidth) arbitrated round-robin across all 4 L2 banks at configurable demand-read latency **`dram_latency ∈ {18, 40}` cycles** (matching Astra's `18c` baseline plus a realistic `40c` DDR/LPDDR sensitivity point).
- **Hart Address Partitioning:** Hart 0 occupies `[0x8000_0000, 0x8020_0000)` and Hart 1 occupies `[0x8040_1000, 0x8060_1000)` (`+4 MiB + 4 KiB` page-aligned offset), so unmodified static ELFs verify against identical 4-word Spike golden signatures on both harts while genuinely contending across the same 4 L2 banks, 256 sets, 4 ways, and single outer DRAM channel without false cross-process coherence aliasing.
- **DUT Topologies Compared Apples-to-Apples:**
  - **`2× Standalone W4`:** `w4_pod_top` (`W4_STD_PROD`, `BASE_WIDTH=4`, `TRUE_DONOR_POD_EN=0`, `pod_l0_en=0`, `coh_xbar_en=0`, `peer_l1_snoop_en=0`, `I64/D64`, `ROB=128`, `PRF=160`, `IQ=2×16`, `LQ=32`, `SQ=24`, `MSHR=4`, `ENABLE_CHIMERA_VM_FETCH=1`, `PMM_PMLEN16_EN=1`).
  - **`W8 Pod` (`SPLIT` / `FUSED`):** `w8_pod_top` (`W8_POD_F2`, `BASE_WIDTH=4`, `TRUE_DONOR_POD_EN=1`, `pod_l0_en=1`, `I32/D32 + 16 KiB Split/Merge Pod L0`, `ROB=128`, `PRF=192`, `IQ=4×16`, `LQ=32`, `SQ=24`, `MSHR=8`).

### 2.2 Private-RAM Parity Verification vs Astra (`w26_width_review.md`)
All **15/15** private-RAM (`18c`, `WCB=0`, `REM=0`) baselines reproduce Astra's frozen measurements **100.000% bit-exact** (0-cycle delta) with 4-word Spike golden signature match and unique `mcycle`-edge TMA conservation:

| Benchmark | Standalone W4 (Got / Astra) | W8 Pod SPLIT 1H (Got / Astra) | W8 Pod FUSED (Got / Astra) | Exact Match |
| :--- | :---: | :---: | :---: | :---: |
| `coremark_perf_rva23` | `132,756` / `132,756` | `138,867` / `138,867` | `144,337` / `144,337` | **BIT-EXACT** |
| `dhrystone_rva23` | `46,411` / `46,411` | `49,298` / `49,298` | `49,187` / `49,187` | **BIT-EXACT** |
| `ilp4_matvec_rva23` | `15,068` / `15,068` | `16,144` / `16,144` | `15,467` / `15,467` | **BIT-EXACT** |
| `fp_vec_bench_rv64gcv` | `23,320` / `23,320` | `24,689` / `24,689` | `26,301` / `26,301` | **BIT-EXACT** |
| `general_stress_rv64gcv` | `268,129` / `268,129` | `286,507` / `286,507` | `291,949` / `291,949` | **BIT-EXACT** |

---

## 3. Shared-L2 Dual-Task Shootout & WCB Sensitivity (118/118 Spike-Golden PASS)

### 3.1 Single-Hart Shared-L2 Baselines (`18c` & `40c`, `WCB=0` vs `WCB=1`)

| Lat | Benchmark | W4 1H `WCB=0` -> `WCB=1` | W8 SPLIT 1H `WCB=0` -> `WCB=1` | W8 FUSED `WCB=0` -> `WCB=1` | `W8 SP / W4` (`WCB=0`) | `W8 FU / W8 SP` (`WCB=0`) |
| :---: | :--- | :---: | :---: | :---: | :---: | :---: |
| **18c** | `coremark` | `135,596` -> `133,841` (`+1.29%`) | `141,324` -> `139,729` (`+1.13%`) | `146,603` -> `145,212` (`+0.95%`) | `0.9595×` | `0.9640×` |
| **18c** | `dhrystone` | `46,921` -> `38,424` (`+18.11%`) | `50,478` -> `42,803` (`+15.21%`) | `49,793` -> `44,497` (`+10.64%`) | `0.9295×` | `1.0138×` |
| **18c** | `ilp4` | `15,395` -> `15,400` (`-0.03%`) | `16,464` -> `16,464` (`+0.00%`) | `15,748` -> `15,843` (`-0.60%`) | `0.9351×` | `1.0455×` |
| **18c** | `fp_vec` | `23,498` -> `23,490` (`+0.03%`) | `24,879` -> `24,990` (`-0.45%`) | `26,845` -> `26,917` (`-0.27%`) | `0.9445×` | `0.9268×` |
| **18c** | `general_stress` | `305,241` -> `267,443` (`+12.38%`) | `325,417` -> `287,483` (`+11.66%`) | `332,380` -> `293,775` (`+11.62%`) | `0.9380×` | `0.9790×` |
| **40c** | `coremark` | `140,530` -> `136,380` (`+2.95%`) | `145,541` -> `141,374` (`+2.86%`) | `150,885` -> `147,651` (`+2.14%`) | `0.9656×` | `0.9646×` |
| **40c** | `dhrystone` | `46,901` -> `38,598` (`+17.70%`) | `50,754` -> `42,601` (`+16.06%`) | `49,973` -> `45,106` (`+9.74%`) | `0.9241×` | `1.0156×` |
| **40c** | `ilp4` | `15,762` -> `15,736` (`+0.17%`) | `16,826` -> `16,460` (`+2.17%`) | `16,250` -> `15,902` (`+2.14%`) | `0.9368×` | `1.0354×` |
| **40c** | `fp_vec` | `23,794` -> `23,792` (`+0.01%`) | `25,175` -> `25,287` (`-0.45%`) | `26,983` -> `26,772` (`+0.78%`) | `0.9451×` | `0.9330×` |
| **40c** | `general_stress` | `373,879` -> `336,040` (`+10.12%`) | `407,087` -> `369,894` (`+9.14%`) | `411,878` -> `373,610` (`+9.29%`) | `0.9184×` | `0.9884×` |

> [!NOTE]
> With `WCB=1`, `dhrystone` `W8 Pod SPLIT` (`42,803c` @18c, `42,601c` @40c) actually **overtakes** `W8 Pod FUSED` (`44,497c` @18c, `45,106c` @40c) because WCB removes the store-drain bottleneck that FUSED's deeper ROB previously hid slightly better than SPLIT!

### 3.2 Dual-Task Shared-L2 Shootout — Baseline (`WCB=0`, `dram_latency ∈ {18, 40}`)

Aggregate dual-task throughput is computed via weighted speedup relative to solo W4:  
`WS(P) = C_solo_W4(b0)/C_P(H0) + C_solo_W4(b1)/C_P(H1)`, and `TP_ratio = WS(W8 Pod SPLIT) / WS(2× W4)`.  
`SP / 2×FU` compares concurrent dual-task SPLIT timed makespan against running both tasks serially on W8 Pod FUSED (`(C_FU(b0) + C_FU(b1)) / makespan_SPLIT`).

#### Outer DRAM Latency = `18` Cycles (`WCB=0`)

| Dual-Task Workload | `2× W4` H0 / H1 (tc) | `2× W4` Makespan (tc / tot) | `2× W4` L2 HR / BConf / DRAM Rd+Wr | `W8 SPLIT` H0 / H1 (tc) | `W8 SPLIT` Makespan (tc / tot) | `W8 SPLIT` L2 HR / BConf / DRAM Rd+Wr | `W8 / 2×W4` Agg TP | `SPLIT / 2×FU` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `2× CoreMark` | `135,539 / 135,803` | `135,803 / 179,215` | `3.08%` / `6` / `786+116` | `141,956 / 142,285` | `142,285 / 185,789` | `2.90%` / `10` / `805+116` | **`0.9546×`** | `2.061×` |
| `2× Dhrystone` | `47,413 / 46,313` | `47,413 / 68,676` | `3.22%` / `3` / `632+356` | `49,794 / 49,789` | `49,794 / 72,112` | `2.49%` / `8` / `627+356` | **`0.9411×`** | `2.000×` |
| `2× ILP4` | `15,499 / 15,573` | `15,573 / 69,796` | `0.73%` / `2` / `1,225+1,164` | `16,424 / 16,661` | `16,661 / 69,884` | `3.48%` / `2` / `1,220+1,187` | **`0.9392×`** | `1.890×` |
| `2× general_stress` | `343,718 / 343,079` | `343,718 / 506,282` | `6.94%` / `265` / `12,093+11,238` | `384,301 / 384,142` | `384,301 / 550,395` | `7.18%` / `481` / `13,654+11,830` | **`0.8938×`** | `1.730×` |
| `CoreMark + gstress` | `136,033 / 304,982` | `304,982 / 467,962` | `11.62%` / `0` / `6,102+5,677` | `141,837 / 325,814` | `325,814 / 492,021` | `13.64%` / `1` / `6,716+5,973` | **`0.9476×`** | `1.470×` |
| `FP/Vec + Dhrystone` | `23,466 / 46,643` | `46,643 / 66,336` | `18.01%` / `0` / `478+269` | `24,973 / 50,478` | `50,478 / 70,186` | `18.14%` / `0` / `483+269` | **`0.9318×`** | `1.518×` |
| **Geomean (All 6)** | — | — | `p99 L2 lat = 125c` | — | — | `p99 L2 lat = 156c` | **`0.9345×`** | — |

#### Outer DRAM Latency = `40` Cycles (`WCB=0`)

| Dual-Task Workload | `2× W4` H0 / H1 (tc) | `2× W4` Makespan (tc / tot) | `2× W4` L2 HR / BConf / DRAM Rd+Wr | `W8 SPLIT` H0 / H1 (tc) | `W8 SPLIT` Makespan (tc / tot) | `W8 SPLIT` L2 HR / BConf / DRAM Rd+Wr | `W8 / 2×W4` Agg TP | `SPLIT / 2×FU` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `2× CoreMark` | `142,852 / 142,462` | `142,852 / 194,376` | `2.85%` / `5` / `783+116` | `148,072 / 148,628` | `148,628 / 200,341` | `3.14%` / `7` / `803+116` | **`0.9616×`** | `2.030×` |
| `2× Dhrystone` | `47,344 / 47,248` | `47,344 / 80,956` | `3.27%` / `7` / `622+356` | `51,078 / 51,184` | `51,184 / 84,584` | `2.17%` / `7` / `631+356` | **`0.9250×`** | `1.953×` |
| `2× ILP4` | `16,133 / 16,210` | `16,210 / 94,115` | `0.48%` / `2` / `1,231+1,164` | `16,847 / 16,848` | `16,848 / 93,315` | `3.33%` / `1` / `1,218+1,186` | **`0.9599×`** | `1.929×` |
| `2× general_stress` | `492,228 / 491,351` | `492,228 / 752,626` | `6.97%` / `459` / `12,083+11,239` | `567,848 / 567,782` | `567,848 / 828,766` | `7.20%` / `594` / `13,643+11,830` | **`0.8661×`** | `1.451×` |
| `CoreMark + gstress` | `142,961 / 374,021` | `374,021 / 599,798` | `11.57%` / `7` / `6,100+5,677` | `148,281 / 407,260` | `407,260 / 636,059` | `13.63%` / `7` / `6,711+5,973` | **`0.9411×`** | `1.382×` |
| `FP/Vec + Dhrystone` | `24,041 / 46,901` | `46,901 / 74,417` | `18.04%` / `0` / `477+269` | `25,360 / 50,754` | `50,754 / 78,077` | `17.75%` / `0` / `482+269` | **`0.9360×`** | `1.516×` |
| **Geomean (All 6)** | — | — | `p99 L2 lat = 250c` | — | — | `p99 L2 lat = 319c` | **`0.9310×`** | — |

### 3.3 Dual-Task WCB Sensitivity (`W27_CORE_WCB_EN=1`, `dram_latency ∈ {18, 40}`)

| Dual-Task Workload | `@18c` `2×W4` (`WCB=1` tc) | `@18c` `W8 SP` (`WCB=1` tc) | `@18c` `W8/2×W4` TP | `@40c` `2×W4` (`WCB=1` tc) | `@40c` `W8 SP` (`WCB=1` tc) | `@40c` `W8/2×W4` TP |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| `2× CoreMark` | `134,435 / 133,850` | `139,364 / 139,741` | `0.9612×` | `138,828 / 137,864` | `143,145 / 143,458` | `0.9654×` |
| `2× Dhrystone` | `38,587 / 38,436` | `42,761 / 42,865` | `0.8995×` | `39,049 / 38,986` | `42,945 / 43,184` | `0.9060×` |
| `2× ILP4` | `15,358 / 15,523` | `16,342 / 16,384` | `0.9436×` | `16,316 / 16,220` | `17,031 / 16,821` | `0.9611×` |
| `2× general_stress` | `341,719 / 341,085` | `381,279 / 379,489` | `0.8975×` | `491,526 / 490,627` | `565,564 / 563,755` | `0.8697×` |
| `CoreMark + gstress` | `134,837 / 270,255` | `140,840 / 291,342` | `0.9425×` | `143,263 / 338,200` | `146,522 / 371,282` | `0.9436×` |
| `FP/Vec + Dhrystone` | `23,523 / 38,332` | `25,075 / 42,571` | `0.9192×` | `24,112 / 38,547` | `25,501 / 42,752` | `0.9234×` |
| **Geomean (All 6)** | **`+9.46%`** mk gain vs `WCB=0` | **`+8.23%`** mk gain vs `WCB=0` | **`0.9270×`** | **`+8.93%`** mk gain vs `WCB=0` | **`+8.02%`** mk gain vs `WCB=0` | **`0.9276×`** |

### 3.4 Recomputed Shared-L2 Iso-Freq Area Break-Even & Per-Task Latency (`p50` / `p99`)

For `W8 Pod SPLIT` to exceed `2× Standalone W4` in throughput-per-area at iso-frequency, its total Pod area (two slices + donor ring + Pod L0) must satisfy `Area(W8 Pod) / Area(1× W4) < 2.0 × TP_ratio(W8 Pod SPLIT / 2× W4)`:

| Scenario | All-6 Break-Even (`× W4`) | Homogeneous-4 (`× W4`) | Astra-3 Subset (`× W4`) | Mixed-2 (`× W4`) | Req. Discount vs `2× W4` (All-6) | Task Completion Latency `p50 / p99` (norm vs W4 solo): `2× W4` vs `W8 Pod` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **Astra Private RAM (`18c`, 3-bench)** | — | — | **`1.8871×`** | — | `5.65%` (3-bench) | — |
| **Shared L2 `18c`, `WCB=0`** | **`1.8689×`** | `1.8637×` | `1.8899×` | `1.8793×` | **`6.55%`** | `1.002× / 1.126×` vs **`1.065× / 1.259×`** (`L2 p99: 125c vs 156c`) |
| **Shared L2 `18c`, `WCB=1`** | **`1.8539×`** | `1.8501×` | `1.8688×` | `1.8616×` | **`7.30%`** | `1.002× / 1.277×` vs **`1.073× / 1.425×`** |
| **Shared L2 `40c`, `WCB=0`** | **`1.8621×`** | `1.8547×` | `1.8974×` | `1.8770×` | **`6.90%`** | `1.015× / 1.316×` vs **`1.076× / 1.519×`** (`L2 p99: 250c vs 319c`) |
| **Shared L2 `40c`, `WCB=1`** | **`1.8552×`** | `1.8494×` | `1.8876×` | `1.8669×` | **`7.24%`** | `1.016× / 1.462×` vs **`1.094× / 1.682×`** (`L2 p99: 277c vs 327c`) |

**Key Architectural Takeaways:**
1. **Compute-only subset matches Astra; L1D-overflowing workloads tighten the break-even.** On `2× CoreMark`, `2× Dhrystone`, and `2× ILP4` alone, real shared-L2 break-even is `1.890×` (`18c`) / `1.897×` (`40c`), within `+0.1–0.5%` of Astra's private-RAM `1.887×`. Once `2× general_stress` (~300 KiB > 256 KiB L2) is included, W8 Pod's smaller `32 KiB` L1D generates **`+1,560` extra DRAM read bursts** (`13,654` vs `12,093`) and **`+592` extra dirty writebacks** (`11,830` vs `11,238`), pulling all-6 break-even down to **`1.869×` (`18c`) / `1.862×` (`40c`)** and expanding `p99` completion latency vs solo W4 from `1.316×` (`2× W4`) to `1.519×` (`W8 Pod`).
2. **WCB benefits both architectures heavily, but slightly favors Standalone W4.** On `2× Dhrystone` (`+18.1%` W4 vs `+15.2%` W8) and `CoreMark + general_stress` (`+11.4%` W4 vs `+10.6%` W8), WCB eliminates store-queue/ST_FIFO stalls; on `2× general_stress`, outer 64-bit DRAM bandwidth saturates and caps WCB's gain to `+0.6–0.8%` on both architectures. Net effect: the Pod-vs-`2× W4` gap widens by `-0.75 pp` (`18c`) / `-0.34 pp` (`40c`).

---

## 4. Runtime Fusion Hysteresis Policy & Cooldown Validation

Evaluating Astra's exact fusion profitability criterion:
$$N \cdot \left(\frac{C_{\text{split}}}{f_{\text{split}}} - \frac{C_{\text{fused}}}{f_{\text{fused}}}\right) > T_{\text{enter}} + T_{\text{exit}} + T_{\text{drain}} + T_{\text{opp}}$$
using measured Wave 26/27 dirty-cache switch cost **`3,373c`** (`952c` enter + `2,421c` exit) vs clean-cache **`47c`** (`21c` + `26c`):

### 4.1 Per-Workload Break-Even Segment Count (`N_min`, Idle H1 `T_opp = 0`)

| Memory Model | Workload | `C_split` | `C_fused` | Iso-Freq Saving/Seg | `5%` Freq Derate Saving/Seg | `N_min` Clean (`47c`) | `N_min` Dirty (`3,373c`) | `N_min` Dirty + `5%` Derate | Contending H1 (`T_opp=C_fu`) |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **Private 18c** | `ilp4` | `16,144` | `15,467` | **`+677c`** | `-137.1c` | `1` | **`5`** | Never | Never (`-14,790c/seg`) |
| **Private 18c** | `dhrystone` | `49,298` | `49,187` | **`+111c`** | `-2,477.8c` | `1` | **`31`** | Never | Never (`-49,076c/seg`) |
| **Shared L2 18c** | `ilp4` | `16,464` | `15,748` | **`+716c`** | `-112.8c` | `1` | **`5`** | Never | Never (`-15,032c/seg`) |
| **Shared L2 18c** | `dhrystone` | `50,478` | `49,793` | **`+685c`** | `-1,935.7c` | `1` | **`5`** | Never | Never (`-49,108c/seg`) |
| **Shared L2 40c** | `ilp4` | `16,826` | `16,250` | **`+576c`** | `-279.3c` | `1` | **`6`** | Never | Never (`-15,674c/seg`) |
| **Shared L2 40c** | `dhrystone` | `50,754` | `49,973` | **`+781c`** | `-1,849.2c` | `1` | **`5`** | Never | Never (`-49,192c/seg`) |
| **All Models** | `coremark` / `fp_vec` / `gstress` | — | — | **`-1,612c .. -6,963c`** | Negative | **Never** | **Never** | **Never** | **Never** |

### 4.2 Discrete Phase-Sequence Anti-Thrashing Simulation (`Shared-L2 18c`)

Comparing `always_split`, `naive_no_hyst` (fuses immediately whenever `save > 0 && !h1_ready`), and `hyst_cooldown` (requires `k_enter = clamp(ceil(T_sw / save), 3, 8)` consecutive eligible segments, immediate exit on `h1_ready` or negative-gain phase, and `cooldown = 4` segments after exit):

| Phase Sequence | Always SPLIT (cyc) | Naive Dirty `3,373c` (`Δ%` / switches) | Hysteresis+Cooldown Dirty `3,373c` (`Δ%` / switches) | Hysteresis+Cooldown Clean `47c` (`Δ%` / switches) |
| :--- | :---: | :---: | :---: | :---: |
| `boundary_thrash_1x` (`[ilp4×1, cm×1]×20`) | `3,155,760` | **`-1.68%`** (`40` sw — severe thrash) | **`+0.00%`** (`0` sw — 100% protected) | `+0.00%` (`0` sw) |
| `short_bursts_ilp4_2x` (`[ilp4×2, cm×2]×10`) | `3,155,760` | **`-0.61%`** (`20` sw — net loss) | **`+0.00%`** (`0` sw — 100% protected) | `+0.00%` (`0` sw) |
| `medium_phase_ilp4_10x` (`[ilp4×10, cm×4]×4`) | `2,919,744` | `+0.52%` (`8` sw) | **`+0.13%`** (`8` sw — net positive) | `+0.78%` (`8` sw) |
| `long_phase_ilp4_50x` (`[ilp4×50, cm×10]×2`) | `4,472,880` | `+1.45%` (`4` sw) | **`+1.32%`** (`4` sw — 91% of oracle) | `+1.53%` (`4` sw) |
| `long_phase_dhry_60x` (`[dhry×60, cm×10]×2`) | `8,883,840` | `+0.85%` (`4` sw) | **`+0.79%`** (`4` sw — 93% of oracle) | `+0.89%` (`4` sw) |
| `mixed_h1_ready_bursts` (`[ilp4×12(H1), ilp4×12(idle), cm×6(H1)]×3`) | `3,729,240` | `+0.42%` (`6` sw) | **`+0.19%`** (`6` sw — respects H1) | `+0.57%` (`6` sw) |

---

## 5. Controlled Minimal Remote-ALU Steer A/B (`W27_POD_REMOTE_ALU_EN`) & P0 `w_rec_v_q` Fix

### 5.1 Mechanism & Telemetry (`rtl/core/mosaic_core.sv`)
- **Parameter & Default:** `parameter bit W27_POD_REMOTE_ALU_EN = 1'b0` (overridable via `-DW27_POD_REMOTE_ALU_EN_OVERRIDE=1`). When `0`, `g_pod_rem_tag_track` and `g_rem_alu_steer` elaborate to `0` gates and remain **100% bit-exact** with Phase 27.1/27.2B.
- **Minimal Rule (Astra Section 3.2):** `pod_br_thrash_q` (`+128` step) is **unchanged**. A lightweight rename-time tracker (`pod_rem_crit_tag_q`, `pod_rem_imm_cons_q`) + same-cycle consumer check keeps all compare (`SLT/SLTU/CZERO/MIN/MAX`), branch, JAL/JALR, fused, memory, system, FP/Vec, MulDiv producer chains and immediate local consumers pinned locally. During `pod_serial_br_phase_c`, when Donor port 0 is idle/available (`pod_donor_m_room0_i && iq_cnt <= 2`) and local cluster `gx` has pressure (`c_count[gx] >= 2` or dual-issue with `>= 1`), an independent 2-source-ready ALU uop borrows Donor port 0 with Z3-proven 1-to-1 uop conservation. Outside `pod_serial_br_phase_c`, non-eligible `c1` swaps with eligible `h0` when both sinks are ready to keep critical chains local.
- **Hardware Telemetry (`g_pod_rem_telem`, gated by `ENABLE_TMA_PMU`):** Tracks total remote inserts (`rem_ins_cnt`), remote borrows (`rem_borrow_cnt`), retired remote work (`rem_retired_cnt`), squashed remote work on recovery/flush (`rem_squashed_cnt`), first-dependent-consumer wait events & cycles (`rem_cons_wait_cnt`, `rem_cons_wait_cyc`), local IQ insert stalls (`loc_iq_stall_cyc`), and serial-branch-phase cycles (`serial_phase_cyc`). All 20 runs satisfy exact uop conservation `rem_ins_cnt == rem_retired_cnt + rem_squashed_cnt`.

### 5.2 A/B Results (`W8 Pod FUSED`, `W27_POD_REMOTE_ALU_EN=0` vs `=1`)

#### Private RAM (`18c`, direct comparison vs Astra Section 3.2)

| Benchmark | `REM=0` cyc | `REM=1` cyc | Δ cyc (`%`) | `rem_ins` (`0 -> 1`) | `bor1` | `rem_retired` (`0 -> 1`) | `rem_squashed` (`0 -> 1`) | `cons_wait_cyc` (`0 -> 1`) | `loc_iq_stall` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `coremark` | `144,337` | `143,930` | `-407` (`+0.28%`) | `20,588 -> 25,499` | `5,470` | `20,061 -> 23,992` | `527 -> 1,507` (**2.86×**) | `38,459 -> 38,791` | `0 -> 0` |
| `dhrystone` | `49,187` | `49,218` | `+31` (`-0.06%`) | `5,533 -> 6,186` | `688` | `4,957 -> 5,578` | `576 -> 608` | `5,305 -> 5,265` | `0 -> 0` |
| `ilp4` | `15,467` | `15,396` | `-71` (`+0.46%`) | `3,572 -> 3,721` | `205` | `3,562 -> 3,710` | `10 -> 11` | `9,644 -> 9,568` | `0 -> 0` |
| `fp_vec` | `26,301` | `26,514` | `+213` (`-0.81%`) | `3,063 -> 2,940` | `73` | `3,015 -> 2,881` | `48 -> 59` | `5,596 -> 5,453` | `0 -> 0` |
| `general_stress` | `291,949` | `291,627` | `-322` (`+0.11%`) | `52,567 -> 55,717` | `3,786` | `51,759 -> 53,626` | `808 -> 2,091` (**2.59×**) | `82,491 -> 78,362` | `0 -> 0` |
| **Geomean** | — | — | **`-0.003%` (`0.99997×`)** | — | — | — | — | — | **`0` on 5/5** |

#### Shared L2 (`18c`, real RTL `mosaic_l2_coh_dir`)

| Benchmark | `REM=0` cyc | `REM=1` cyc | Δ cyc (`%`) | `rem_ins` (`0 -> 1`) | `bor1` | `rem_retired` (`0 -> 1`) | `rem_squashed` (`0 -> 1`) | `cons_wait_cyc` (`0 -> 1`) | `loc_iq_stall` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `coremark` | `146,603` | `146,626` | `+23` (`-0.02%`) | `20,587 -> 25,738` | `5,412` | `19,868 -> 24,077` | `719 -> 1,661` (**2.31×**) | `37,611 -> 38,952` | `0 -> 0` |
| `dhrystone` | `49,793` | `49,644` | `-149` (`+0.30%`) | `5,585 -> 6,006` | `717` | `5,027 -> 5,428` | `558 -> 578` | `5,277 -> 4,999` | `0 -> 0` |
| `ilp4` | `15,748` | `15,898` | `+150` (`-0.95%`) | `3,526 -> 3,767` | `186` | `3,520 -> 3,757` | `6 -> 10` | `9,844 -> 9,930` | `0 -> 0` |
| `fp_vec` | `26,845` | `26,650` | `-195` (`+0.73%`) | `2,989 -> 2,856` | `58` | `2,949 -> 2,808` | `40 -> 48` | `5,334 -> 5,656` | `0 -> 0` |
| `general_stress` | `332,380` | `332,081` | `-299` (`+0.09%`) | `53,183 -> 56,253` | `3,742` | `52,342 -> 54,114` | `841 -> 2,139` (**2.54×**) | `91,520 -> 87,092` | `0 -> 0` |
| **Geomean** | — | — | **`+0.031%` (`1.00031×`)** | — | — | — | — | — | **`0` on 5/5** |

**Promotion Gate Verdict: KEEP DEFAULT `W27_POD_REMOTE_ALU_EN = 1'b0`.**  
The telemetry cleanly explains why: `loc_iq_stall_cyc` is **`0` across all 5 benchmarks** because Slice-0's 4 local ALUs + 32 local IQ entries already absorb integer ALU issue without stalling. Borrowing Donor port 0 during serial-branch throttle relieves zero local IQ stalls while adding `+3c` ring round-trip latency and `2.3×–2.9×` more squashed remote work on branch mispredicts, yielding flat geomean (`-0.003%` private / `+0.031%` Shared-L2) with 2/5 regressions in both memory models.

### 5.3 Bonus P0 Correctness Fix: Worker `g_pod_w_rec_cam` 3-Bit Generation-Wraparound Aliasing
During the initial `REM=1` CoreMark run, `matrix_test` (`0x800095ca: sext.h t6, a6`, cycle `99,601`) exposed a **pre-existing silent-data-corruption bug** in Wave 25's `g_pod_w_rec_cam` (`w_rec_v_q` on Worker `u_c1`):
- `w_rec_v_q` is an 8-entry circular recent-WB snoop CAM bridging the `<= 6`-cycle Worker->Master->Worker wakeup blind spot. Previously it only cleared on flush/pflush or circular overwrite.
- During a long flush-free loop with low Donor activity, PRF tag `t34` (`CORE_IGEN_W = 3` bits) wrapped 8 generations on Master while slot `w_rec_v_q[1]` still held ancient `[t34/g2 = 0x1e]`. When a brand-new producer `t34/g2` (`addiw a6, t6, 10 -> 0x28a`) and consumer `t44` (`sext.h t6, a6`) arrived on Worker on cycles `99,601–99,602` via baseline unfold, `comb_w_ins_rec_snoop` aliased the stale `0x1e` entry.
- **Fix (`rtl/core/mosaic_core.sv` `g_pod_w_rec_cam`):** Added 4-bit per-slot TTL counters `w_rec_ttl_q` (`15` cycles, >2× max blind-spot window and >10× below 8-generation wraparound) plus combinational + registered incoming-producer tag invalidation (`w_rec_in_tag_kill_c` across `ins0`, `ins1`, and donated `md`), formally proven by Z3 k-induction in [w27_273a_remote_steer_equiv.sby](../../../formal/w27_273a_remote_steer_equiv.sby) with zero impact on `REM=0` baselines (`15/15` Astra exact).

---

## 6. Verification, Formal, Lint, Synthesis & Hygiene Gates

| Gate | Target / Scope | Result |
| :--- | :--- | :---: |
| **Shared-L2 Shootout + Remote-ALU A/B** | `tb_w27_273a_w8pod_l2_shootout` (`138` total runs: `20` REM A/B + `10` priv parity + `60` L2 1H + `48` L2 dual-task) | **138 / 138 PASS** (`100%` 4-word Spike signatures, `15/15` Astra bit-exact) |
| **Pod Recovery Gate** | `tb_w26_pod_recovery` (`w8_pod_top` `W8_POD_F2`, `LQ=32`) `hole fused` + `hole dual` on BOTH `REM=0` & `REM=1` | **PASS (`631c` fused, `624c` dual, `interior=1`, `00780001`, `count=0/0`)** |
| **Pod Dirty-Origin Gate** | `scripts/run_w26_pod_dirty_origin.py` (`w4`, `w8`, `w8-cl`) | **PASS (`48/48` cases, `384/384` writes, `18/18` transitions, `195/195` dirty checks, `0` drops)** |
| **Pod External Pack-Load Gate** | `tb_w27_271b_pod_pack` (`W4_POD_F2` & `W8_POD_F2`, `VM_FETCH=1, PMU=1`) | **PASS (`31/31` W4_POD + `31/31` W8_POD, `0` violations)** |
| **Core Fullstack Gate** | `tb_w22_core_fullstack` (`w4_chimera_mpu_top` `W4_STD_PROD`, `VM_FETCH=1`) | **PASS (`95/95 PASS, 0 FAIL`)** |
| **Canonical W4 Timed-Window PMU Gate** | `tb_w27_271b_pmu_window` (`W4_STD_PROD`, 5 canonical workloads @18c) | **PASS (`22/22 PASS`, bit-exact `132,756/46,411/15,068/23,320/268,129`, `phys_sq=89,176`, `phys_stf=75,736`)** |
| **Formal Z3 k-Induction Gate** | `formal/w27_273a_remote_steer_equiv.sby` (1-to-1 conservation, locality, `w_rec` TTL/kill) | **PASS (`prove` depth 20, `0` counterexamples)** |
| **Verilator `-Wall` Lint Gate** | `w8_pod_top` (`REM=0` & `REM=1`), `w4_pod_top`, `w4_chimera_mpu_top`, `w2_chimera_mcu_top` | **5 / 5 PASS (`0` warnings)** |
| **Yosys `read_slang` Gate (`-DSYNTHESIS`)** | `w4_chimera_mpu_top`, `w4_pod_top`, `w8_pod_top` (`REM=0` & `REM=1`) | **4 / 4 PASS (`0 $dlatch / $div / $mod`)** |
| **Chimera R01 Oracle Check** | `python3 -B tools/chimera/isa_oracles.py --check-r01` | **PASS (`R01 == 0`, 14 RTL files)** |
| **Docs & Whitespace Check** | `python3 -B tools/check_docs.py` | **PASS (`git_whitespace: PASS`, 330 links)** |
| **File Isolation Gate** | `git diff --stat 8b1c7aef` | **PASS (strictly inside Track 27.3A allow-list)** |

---

## 7. Reproducible Commands

```bash
# 1. Full 138-run Shared-L2 Shootout + WCB Sensitivity + Remote-ALU A/B + JSON Report
python3 -B scripts/run_w27_w8pod_l2_shootout.py --phase all --jobs 16

# 2. Formal Z3 k-Induction Proof
sby -f -d build/w27_273a_gates/sby_remote_steer formal/w27_273a_remote_steer_equiv.sby

# 3. Pod Dirty-Origin Mode-Switch Regression
python3 -B scripts/run_w26_pod_dirty_origin.py --out build/w27_273a_gates/dirty_origin --jobs 3

# 4. Hygiene & Docs Gates
python3 -B tools/chimera/isa_oracles.py --check-r01
python3 -B tools/check_docs.py
```
