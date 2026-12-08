# Wave 25 Phase 2, Track A & Track D: Chimera-Omni Real-RTL 14-Target, Autonomous W3C `.wasm` Hardware `C-Stack`, AVX2 8-Lane, 5-Group DuC Ablation & R16 Poison Closure Report

- **Base RTL Commit:** `68b6007b` + Track D (`#719`: autonomous Stage-1 `32×137b` hardware `C-Stack` `omni_cfg[9]` executing unmodified `clang --target=wasm32 -O2` W3C `.wasm` loops at **`L3`** on frozen `wasm_core_v1` `0x000a7be1`, on top of Track A Unified R16 `20`-macro Cold-A/B shadow + `2×32` CAM hard SRAMs + Castagnoli `CRC-32C + cnt` + `cfg_lock` + `XCMD_SWITCH_BANK` + `AVX2 VEX.L=1/0` + `scfg_chimera[11]` `uoc_dis` + `u_icg_warm_root`)
- **Simulator & Drivers:** Verilator `5.052` (Apple clang `21.0.0`), [`sim/tb/tb_w25_chimera_omni_real_workloads.cpp`](../../sim/tb/tb_w25_chimera_omni_real_workloads.cpp) & [`sim/tb/tb_chimera_v25_hotload_switch.cpp`](../../sim/tb/tb_chimera_v25_hotload_switch.cpp) (**ZERO RTL workarounds**)
- **Verification Status (Track D):**
  - `W4_STD_PROD_VLEN128`: **107/107 PASS (`0` errors)** (incl. **`T06` `L3` unmodified 49B `clang --target=wasm32 -O2` W3C `.wasm` loop + 52B nested `block+loop` + 3 `C-Stack` negative controls**, `24` additive `ILP4`, `T07_AVX2` 8-lane `32B×16` + `VEX.L=0` neg-control, `7` 5-group `N=128` `DuC` ablation checks)
  - `W4_STD_PROD_VLEN256_2LANE`: **15/15 PASS (`0` errors)** (`T06` `L3` unmodified W3C `.wasm` loop + nested `block+loop` + 3 neg-controls + `T07_AVX2` 8-lane `vl=8` + `VEX.L=0` neg-control + `T01_VEC` + `T13` SPIR-V+ML)
  - `W4_CHIMERA_NANO`: **11/11 PASS (`0` errors)** (`T05` Thumb-2 + `T06` unmodified W3C `.wasm` loop + nested `block+loop` + 3 neg-controls)
  - **Unified R16 Poison Closure (`tb_chimera_v25_hotload_switch`):** Mainline (`COLD_SHADOW_BANK_EN=1`): **1,968/1,968 PASS (`0` errors)** (15/15 Astra conflicting-write cold-decode poison tests + Castagnoli `CRC-32C + cnt` `FAULT=17` + `cfg_lock` `01/11` `FAULT=18` + Cycle-0 `XCMD_SWITCH_BANK`); Nano (`COLD_SHADOW_BANK_EN=0`): **127/127 PASS (`0` errors)**
  - **Formal Proof Closure (`625abf23`):** **80/80 (100.0%) SymbiYosys tasks PASS** (`27/27` unrestricted `chimera_omni_primitives.sby`, `12/12` `aux6`, `4/4` `wasm_sandbox`, `4/4` `fe_wasm`, `33/33` `chimera_frontend`), **18/18 (100.0%) compile-time RTL mutants KILLED**, **`56/56` Lean 4.19 theorems** (`0 sorry`, axioms strictly `Classical.choice`, `Quot.sound`, `propext`) — see [`w25_omni_sby_formal_summary.json`](w25_omni_sby_formal_summary.json)
  - **6/6 Refreshed `625abf23` VCDs:** Atomically published to `/Users/flare/MosaicRV/build/w25_vcd/` (`#715`), with `native_idle.vcd` toggles cut **-38.8%** (`4,195 -> 2,566`) via `u_icg_warm_root`
- **Reporting Integrity, Track A `P0-4` & Track D Scope Disclosure (`2026-12-08`):** **100% live Verilator cycle/IPC/hit-rate/deopt measurements on production RTL** — zero synthetic or mocked cycle counts. Every target is explicitly tagged with its strict **`L1–L4` Evaluation Level** (`L1` = pack decode & host-oracle only; `L2` = live-RTL Omni primitive microkernel; `L3` = live-RTL real-ISA guest kernel on canonical signed pack; `L4` = full compiled application/OS). Specifically: (1) **`T06` WebAssembly 2.0 warm loop is now UPGRADED in Track D (`#719`) from `L2` (`l2-stack-rat-synth`) to true `L3` (`canonical_hw_pack` on frozen `wasm_core_v1` `0x000a7be1`, `0` bytes changed in `wasm_core_v1.json`)**, executing an unmodified 49-byte `clang --target=wasm32 -O2 -fno-unroll-loops` W3C `.wasm` `array_dot_128` loop (`03 40 ... 0d 00 0b 20 03 0b`, Node.js V8-verified: `N=1 -> 3`, `N=128 -> 129,856`) + 52-byte nested `block + loop + br_if 0 + end` kernel + 3 directed `C-Stack` negative controls (`underflow`, `>32 overflow`, `unresolved forward block br` -> precise `cause=2`) via the autonomous Stage-1 `32×137b` hardware `C-Stack` (`omni_cfg[9]=1`, `cold=387c`, `warm=1,471c` = `11.49 c/iter` total / `8.54 c/iter` steady-state, `99.43%` `Chimera-DuC` hit rate, `0.72` uops/Wasm op; unresolved forward `block`/`if` branches fail closed with `cause=2`); (2) **`T14_P4` 64-pkt warm burst (`6.33 c/pkt`)** is tagged **`L2` (`l2-p4-presummed`)** because host C++ pre-sums 16-bit header words — **real `L3` wire-format `p4_ebpf_v1` Eth/IPv4/UDP parsing measures `359 c/pkt` (`0.398 Mpps` @ 142.86 MHz / `0.308 Mpps` @ 110.44 MHz; `0.199`/`0.154 Mpps` @ `/2` MCP2)**; (3) **`T07_AVX2`** runs true **256-bit 8-lane (`VEX.L=1`, `32B` stride, `16` iters, `vl=8`, asserting ALL 8 lanes = `129,856`)** at **`L3`** on canonical `x86_64_modern_v1` (`0x523A07EC`) on BOTH `VLEN=128` AND `VLEN=256`, paired with a live **`VEX.L=0` (`16B` store + `0xDEADBEEF` sentinel + upper-128b zeroing)** negative control; (4) the confounded `warm_speedup_vs_cold` ratio is **retired/deleted**, replaced by the **5-Group Iso-Work (`N=128`) `Chimera-DµC` Ablation** in Section 4; and (5) all 55 nm `ICsprout55 v2` PnR/STA references are pre-signoff **`estimated_lef_rc`**.

## 1. T01 Native RVA23 ELF vs Spike Reference Parity

| Metric | Measured Live RTL (`w4_chimera_mpu_top`, `mode_key=0`) | Spike Golden | Match |
|---|---:|---:|:---:|
| `minstret` (retired instructions) | `27,538` | `27,538` | PASS (bit-exact) |
| Total Cycles | `11,478` | — | — |
| Sustained IPC | `2.3992` | — | — |
| Kernel Digests (`crc32` / `matvec` / `fsm` / `bitmix`) | `0xdcf36eda` / `0xcb68e0aa` / `0xee88ad7f` / `0x74b150f7` | Bit-exact | PASS |
| Aggregate `run_all` Digest | `0x327bc3a5bfd9b05d` | Bit-exact | PASS |

## 2. All 14 Target Domains Live on `W4_STD_PROD_VLEN128` (`625abf23`)

All `T01`..`T12` scalar/VM targets execute the 128-element `array_dot_128` reduction (`golden sum = 129,856`); `T07_AVX2` executes 16 iterations of true 256-bit 8-lane `VEX.L=1` `VMOVDQU/VPMULLD/VPADDD` (`32B` stride, `vl=8`, all 8 lanes verified = `129,856`); `T01_VEC`/`T13` execute 16 tiles of 8x32b vector shader (`vec_tile_16`); `T14_P4` executes 6 real `L3` wire-format packets (`359–1,021 c/pkt`, Section 7.1) plus an `L2` 64-pkt pre-summed checksum burst; `T14_EBPF` executes a 64-pkt `L2` RFC 9669 XDP burst.

| Target | Domain | Eval Level | Pack / Execution Tier | Cold (c) | Warm Total (c) | Warm c/iter | uops/op | uop IPC | guest IPC | DuC Hits / Misses / Fills | DuC Hit% | Ratio vs T01 | Overhead vs T01 |
|---|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `T01` | Native RVA23 (Baseline) | `L3/L4` | native | 105 | 1,103 | 8.62 | 1.00 | 0.93 | 0.93 | bypass | **—** | 1.00x | +0.0% |
| `T02` | AArch64 | `L3` | canonical (`aarch64_v82a_v1`) | 571 | 1,588 | 12.41 | 1.25 | 0.81 | 0.64 | 396/2/3 | **99.5%** | 1.44x | +44.0% |
| `T03` | LoongArch64+LASX | `L1/L2` | l2-live-omni | 264 | 1,300 | 10.16 | 1.00 | 0.79 | 0.79 | 265/2/2 | **99.3%** | 1.18x | +17.9% |
| `T04` | MIPS64 R2+R6 (BE) | `L1/L2` | l2-live-omni | 123 | 1,143 | 8.93 | 1.00 | 0.90 | 0.90 | 266/2/2 | **99.3%** | 1.04x | +3.6% |
| `T05` | ARMv7/Thumb-2 | `L1/L2` | l2-live-omni | 139 | 1,153 | 9.01 | 1.00 | 0.89 | 0.89 | 265/2/3 | **99.3%** | 1.05x | +4.5% |
| `T06` | **WebAssembly 2.0 (`clang --target=wasm32` 49B W3C `.wasm` loop + `C-Stack`)** | **`L3`** | **canonical (`wasm_core_v1` `0x000A7BE1`)** | **387** | **1,471** | **11.49** *(8.54 ss)* | **0.72** | **1.31** | **1.83** | **519/3/6** | **99.4%** | 1.33x | +33.4% |
| `T07` | x86-64 (Scalar, Ztso) | `L3` | canonical (`x86_64_modern_v1`) | 1,461 | 3,605 | 28.16 | 1.13 | 0.32 | 0.28 | 393/2/3 | **99.5%** | 3.27x | +226.8% |
| `T07_AVX2` | **x86-64 + VEX.L=1 AVX2 (256b 8x32b, `32B×16`)** | **`L3`** | **canonical (`x86_64_modern_v1` `0x523A07EC`)** | **1,191** | **4,613** | **288.31** | 1.04 | 0.03 | 0.03 | **36/3/5** | **92.3%** | 4.18x | +318.2% |
| `T08` | JVM SE 21 | `L1/L2` | l2-live-omni | 193 | 1,200 | 9.38 | 0.67 | 1.28 | 1.92 | 392/2/3 | **99.5%** | 1.09x | +8.8% |
| `T09` | Dalvik DEX | `L1/L2` | l2-live-omni | 148 | 1,184 | 9.25 | 1.00 | 0.87 | 0.86 | 265/2/3 | **99.3%** | 1.07x | +7.3% |
| `T10` | CPython 3.14 PEP 659 (Quickened SMI) | `L1/L2` | l2-live-omni | 241 | 1,371 | 10.71 | 0.74 | 1.87 | 2.52 | 775/3/8 | **99.6%** | 1.24x | +24.3% |
| `T11` | Lua 5.4 | `L1/L2` | l2-live-omni | 131 | 1,712 | 13.38 | 1.11 | 0.75 | 0.67 | 394/3/5 | **99.2%** | 1.55x | +55.2% |
| `T12` | Node v26 JS (V8 Ignition) | `L1/L2` | l2-live-omni | 131 | 1,671 | 13.05 | 1.11 | 0.77 | 0.69 | 396/2/3 | **99.5%** | 1.51x | +51.5% |
| `T01_VEC` | Native RVV 8-Lane Shader Baseline | `L3` | native | — | 5,225 | 326.56 | 1.01 | 0.03 | 0.03 | bypass | **—** | 1.0000x* | +0.00%* |
| `T13` | SPIR-V v1.5 + 64b ML Tile IR | `L1/L2` | l2-live-omni | 738 | 5,223 | 326.44 | 1.05 | 0.04 | 0.03 | 54/2/3 | **96.4%** | 0.9996x* | -0.04%* |
| `T14_P4` | P4 RFC 1071 Warm Burst *(wire pkts = `359c` `L3` §7.1!)* | `L2` (`L3` wire) | **l2-p4-presummed** (host pre-sum) | 113 | 405 | 6.33 | 1.00 | 1.11 | 1.11 | 140/2/2 | **98.6%** | 0.37x† | -63.3%† |
| `T14_EBPF` | RFC 9669 eBPF XDP (MOVSX8 + SDIV64) | `L1/L2` | l2-live-omni | 173 | 2,298 | 35.91 | 1.00 | 0.31 | 0.31 | 267/4/5 | **98.5%** | 2.08x† | +108.3%† |

\* `T01_VEC` and `T13` ratios/overheads are relative to `T01_VEC` native RVV (`5,225c`, 16 tiles). † `T14_P4` row above is the **L2** 64-pkt host-pre-summed checksum folding kernel (`6.33 c/pkt`); **headline `L3` real wire-format `p4_ebpf_v1` parsing measures `359.00 c/pkt` (`0.398 Mpps` @ 142.86 MHz / `0.308 Mpps` @ 110.44 MHz; `0.199`/`0.154 Mpps` @ `/2` MCP2)** in Section 7. Note on `T07` cold latency: Track A replaced the parallel 4-way CAM FFs (`4,704` FFs) with a `1× 256×64` 1RW hard SRAM per bank (`w4_chimera_cam_sram_ics55`), adding `~516c` to cold iter-0 scanning across `x86_64_modern_v1`'s 14 CAM rules (`945c -> 1,461c`) while leaving steady-state warm execution at **99.5%–99.7% `Chimera-DuC` hit rate**.

## 3. Additive High-IPC `ILP4` 12-Target Suite (`T01_ILP4`..`T12_ILP4`, 4-Accumulator Independent ALU)

All 12 scalar/VM ISAs execute the identical 4-accumulator independent ALU kernel `ilp4_alu_128` (`N = 128` iterations, verified bit-exact on all 4 32-bit accumulators `(a0, a1, a2, a3)`). Dynamic VMs (`T10_ILP4`..`T12_ILP4`) execute a live hardware guard (`UOP_TAG_GUARD_EQ` / `UOP_SHAPE_IC_GUARD`) on every iteration (`0` false deopts), and `T04_ILP4` executes big-endian (`endian_be=1`) with `a3 += 23` in a live `DEFER_BR_1` branch delay slot. Both **128-iter total** and **127-iter steady-state** `(warm - cold) / 127` metrics are reported explicitly:

| Target | Domain | Tier | Cold (c) | Warm Total (c) | Total c/iter | **Steady-State c/iter** | Total uop IPC | **Steady-State uop IPC** | **Steady-State guest IPC** | DuC Hit% | Steady-State vs `T01_ILP4` |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `T01_ILP4` | Native RVA23 (ILP4 Baseline) | native | 107 | 744 | 5.81 | **5.02** | 3.10 | **3.59** | **3.59** | — | 1.00x (+0.0%) |
| `T02_ILP4` | AArch64 (ILP4) | canonical | 1,209 | 1,881 | 14.70 | **5.29** | 1.23 | **3.40** | **3.40** | 99.7% | 1.05x (+5.5%) |
| `T03_ILP4` | LoongArch64 (ILP4) | live-omni | 165 | 846 | 6.61 | **5.36** | 2.72 | **3.36** | **3.36** | 99.7% | 1.07x (+6.9%) |
| `T04_ILP4` | MIPS64 BE (ILP4) | live-omni | 171 | 851 | 6.65 | **5.35** | 2.71 | **3.36** | **3.36** | 99.7% | 1.07x (+6.8%) |
| `T05_ILP4` | ARMv7/Thumb-2 (ILP4) | live-omni | 165 | 846 | 6.61 | **5.36** | 2.72 | **3.36** | **3.36** | 99.7% | 1.07x (+6.9%) |
| `T06_ILP4` | WebAssembly 2.0 (ILP4) | live-omni | 441 | 2,651 | 20.71 | **17.40** | 2.12 | **2.53** | **4.02** | 99.8% | 3.47x (+246.9%) |
| `T07_ILP4` | x86-64 (ILP4, Ztso) | canonical | 3,641 | 4,447 | 34.74 | **6.35** | 0.52 | **2.84** | **2.84** | 99.7% | 1.27x (+26.5%) |
| `T08_ILP4` | JVM SE 21 (ILP4) | live-omni | 441 | 2,651 | 20.71 | **17.40** | 2.12 | **2.53** | **4.02** | 99.8% | 3.47x (+246.9%) |
| `T09_ILP4` | Dalvik DEX (ILP4) | live-omni | 165 | 846 | 6.61 | **5.36** | 2.72 | **3.36** | **3.36** | 99.7% | 1.07x (+6.9%) |
| `T10_ILP4` | CPython 3.14 PEP 659 (ILP4 SMI) | live-omni | 441 | 1,890 | 14.77 | **11.41** | 2.44 | **3.16** | **6.22** | 99.8% | 2.27x (+127.5%) |
| `T11_ILP4` | Lua 5.4 (ILP4) | live-omni | 163 | 1,011 | 7.90 | **6.68** | 2.53 | **3.00** | **2.85** | 99.5% | 1.33x (+33.1%) |
| `T12_ILP4` | Node v26 JS (ILP4) | live-omni | 173 | 1,018 | 7.95 | **6.65** | 2.52 | **3.01** | **2.86** | 99.5% | 1.33x (+32.7%) |

## 4. Track A `P0-3`: 5-Group Iso-Work (`N=128`) `Chimera-DuC` Ablation (Canonical AArch64 `aarch64_v82a_v1`)

Replacing the retired `warm_speedup_vs_cold` metric, all groups below execute the **exact same `N = 128` architectural work** (`golden sum = 129,856`) live on `w4_chimera_mpu_top` (`625abf23`), using hardware `CSR_SCFG_CHIMERA[11]` (`uoc_dis`) for true iso-work DµC OFF comparison, 5 blocks at 1 MiB stride (`0x040000..0x440000`, sharing identical `pc[19:0]` across all 4 skewed-XOR ways) for forced 4-way set-conflict thrashing, and a live multi-pass M-mode dispatcher for pre-warmed, dual-slot `XCMD_SWITCH_BANK`, flash-invalidate `XCMD_INVALIDATE`, and `satp.ASID 1 -> 2 -> 1` switches:

| Group | Condition (`N = 128` Iso-Work) | Guest Cycles | c/iter | True Speedup vs Group A | uop IPC | DuC Hits / Misses / Fills | DuC Hit% | Golden | Key Finding |
|---|---|---:|---:|---:|---:|---:|---:|:---:|---|
| **`A`** | **DuC OFF (`scfg_chimera[11]=1`, pure cold)** | **`64,833`** | **`506.51`** | **`1.00×`** | `0.02` | `0 / 128 / 0` | `0.0%` | PASS | Pure cold ParseVM+Emitter baseline (0 hits, 0 fills) |
| **`B`** | **DuC ON cold start (`N=128`)** | **`1,588`** | **`12.41`** | **`40.83×`** | `0.81` | `396 / 2 / 3` | **`99.5%`** | PASS | True iso-work `Chimera-DuC` speedup from empty cache |
| **`C`** | **DuC ON pre-warmed (`N=4` warm -> `N=128`)** | **`1,051`** | **`8.21`** | **`61.69×`** | `1.22` | `399 / 1 / 0` | **`99.8%`** | PASS | Zero compulsory fills (`1` miss is final `svc #0` exit) |
| **`D`** | **Forced 4-way set conflict (`5` blocks @ `1 MiB` stride)** | **`98,425`** | **`768.95`** | **`0.66×`** | `0.02` | `0 / 641 / 895` | **`0.0%`** | PASS | Honest 5>4 way skewed-XOR eviction thrashing (`895` fills) |
| **`E1`** | **Pack `A->B->A` via Dual-Slot `XCMD_SWITCH_BANK`** | **`1,051`** | **`8.21`** | **`61.69×`** | `1.22` | `399 / 1 / 0` | **`99.8%`** | PASS | **Bit-exact to Group C (`0` refills)** — Bank 0 preserved across Pack B! |
| **`E2`** | **Pack `A->B->A` via `XCMD_INVALIDATE` + reload** | **`1,549`** | **`12.10`** | **`41.85×`** | `0.83` | `396 / 2 / 3` | **`99.5%`** | PASS | Flash-invalidation pays `+498c` (`3` compulsory cold fills vs `E1`) |
| **`E3`** | **`satp.ASID` `1 -> 2 -> 1` (no `sfence.vma`)** | **`1,576`** | **`12.31`** | **`41.14×`** | `0.81` | `396 / 2 / 3` | **`99.5%`** | PASS | Single-bank `ctx_asid_q[bank]` enforces 0 cross-ASID leak via bank clear (`+525c` vs `E1`) |

## 5. `VLEN=256` (`2-Lane`) vs `VLEN=128`, `T07_AVX2` 8-Lane + `VEX.L=0` Neg-Control & `Chimera-Nano`

### 5.1 `T07_AVX2` (True 256b 8-Lane `VEX.L=1` + `VEX.L=0` Neg-Control) & `T13` SPIR-V+ML (`VLEN=256` vs `VLEN=128`)

| Workload | `VLEN=128` (`W4_STD_PROD`, `LMUL=2` for 256b) | `VLEN=256, 2-Lane` (`LMUL=1` single-beat) | `VLEN=256` Speedup | DuC Hit% | Golden |
|---|---:|---:|---:|---:|:---:|
| **`T07_AVX2` (`VEX.L=1`, `32B×16`, ALL 8 lanes = `129,856`)** | **`4,613c`** (`288.31 c/iter`, cold `1,191c`) | **`4,445c`** (`277.81 c/iter`, cold `1,191c`) | **`1.038×`** | **`92.3%`** | PASS |
| **`T07_AVX2` `VEX.L=0` Neg-Control (`16B` store + `0xDEADBEEF` sentinel + `v0[4..7]==0`)** | **`440c`** (`lo4=1, sentinel=1, v0_hi_zero=1`) | **`440c`** (`lo4=1, sentinel=1, v0_hi_zero=1`) | `1.000×` | — | **PASS** |
| `T01_VEC` Native RVV (`16` tiles) | `5,225c` (`326.56 c/tile`) | `4,937c` (`308.56 c/tile`) | **`1.058×`** | bypass | PASS |
| `T13` SPIR-V+ML (`16` tiles, warm) | `5,223c` (`326.44 c/tile`, cold `738c`) | `4,911c` (`306.94 c/tile`, cold `696c`) | **`1.064×`** | **`96.4%`** | PASS |

> **Honest Architectural Finding:** On `625abf23`, `VLEN=256` (`MOSAIC_VEC_VLEN=256, MOSAIC_VEC_LANES=2`, `LMUL=1` single-beat execution) speeds up ALL THREE 256-bit vector workloads (`T07_AVX2` `1.038×`, `T01_VEC` `1.058×`, `T13` `1.064×`), bounded modestly below `2×` because 256-bit vector loads/stores still serialize into 4 beats across the single 64-bit `dmem` port. All 8 individual `uint32_t` AVX2 lanes (`0..7`) match bit-exact on both `VLEN=128` (`LMUL=2` even register pairs) and `VLEN=256` (`LMUL=1`), while the `VEX.L=0` negative control proves `16B` `XMM` stores leave `out_buf[4..7] == 0xDEADBEEF` untouched and zero `v0[4..7]`.

### 5.2 `Chimera-Nano` (`CHIMERA_NANO_EN=1`, `T05` Thumb-2 & `T06` Wasm 2.0)

| Target | Config | Cold (c) | Warm Total (c) | Warm c/iter | uops/op | uop IPC | guest IPC | DuC Hit% | Ratio vs Mainline T01 | Golden |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|:---:|
| `T05` (ARMv7/Thumb-2) | `W4_CHIMERA_NANO` | 139 | 1,153 | 9.01 | 1.00 | 0.89 | 0.89 | **99.3%** | 1.05x (+4.5%) | PASS |
| `T06` (WebAssembly 2.0, unmodified 49B W3C `.wasm` loop + `C-Stack`) | `W4_CHIMERA_NANO` | 387 | 1,471 | 11.49 *(8.54 ss)* | 0.72 | 1.31 | 1.83 | **99.4%** | 1.33x (+33.4%) | PASS |

## 6. Track A Unified R16 Poison Closure & Live Polymorphic Deoptimization

### 6.1 Unified R16 Hot-Load & Conflicting-Write Cold-Decode Poison Suite (`tb_chimera_v25_hotload_switch.cpp`)

| Config | Checks | Errors | Coverage Summary (`625abf23`) |
|---|---:|---:|---|
| **Mainline (`COLD_SHADOW_BANK_EN=1`)** | **`1,968`** | **`0`** | Legacy S1–S4 (`1,299+`) + **15/15 Astra conflicting-write cold-decode poison tests** across `LUT`/`PVM`/`TPL`/`CAM`/`LUT_CTRL=0` + all-domain + 5 bad manifests + unvalidated `ACTIVATE` + `XCMD_PREVALIDATE` reject (verifying live cold-decode `RunDbt` + warm UOC 100% bit-exact after every poison) + Castagnoli `CRC-32C + cnt` tamper (`crc^1`, `cnt+1`, 1-bit payload flip -> `FAULT_CTRL_INTEGRITY=17`) + `cfg_lock` `01`/`11` (`FAULT_CTRL_LOCKED=18`) + Cycle-0 instant 0-refill `XCMD_SWITCH_BANK` warm UOC ping-pong |
| **Nano (`COLD_SHADOW_BANK_EN=0`)** | **`127`** | **`0`** | Phase-1 `XCMD_PREVALIDATE` preserves active Pack A; Phase-2 `XCMD_BEGIN_LOAD` + in-place poison + bad CRC fails closed (`PACK_EMPTY`, active decode cleanly rejected); clean CRC-32C recovery activates Pack B; `XCMD_SWITCH_BANK` rejected with `FAULT_CTRL_BAD_STATE=16` |

### 6.2 Live Polymorphic Hardware Deoptimization (`T10`, `T11`, `T12`)

| Target | VM / Guard Kind | `scause` | `stval` (`deopt_id`) | Guest `sepc` | Older Op Committed | Younger Store Leak | `C_deopt` (Trap->`stvec`) | Guest->`stvec` | Status |
|---|---|---:|---|---|---:|---:|---:|---:|:---:|
| `T10` | CPython 3.14 PEP 659 — `UOP_TAG_GUARD_EQ (int->float)` | `22` | `0x101` (`257`) | `0x40008` | YES | `0` | `53c` | `143c` | PASS |
| `T11` | Lua 5.4 — `UOP_SHAPE_IC_GUARD (metatable)` | `22` | `0x202` (`514`) | `0x40004` | YES | `0` | `53c` | `163c` | PASS |
| `T12` | Node v26 JS (V8 Ignition) — `UOP_SHAPE_IC_GUARD (Map* hidden class)` | `22` | `0x303` (`771`) | `0x40004` | YES | `0` | `53c` | `163c` | PASS |

## 7. `T14` P4 Wire-Format Packets, Negative Controls & Honest Multi-Fmax Throughput (Mpps)

### 7.1 Live Wire-Format Packet & Negative Control Matrix (`p4_ebpf_v1`)

| Packet / Test Case | Pkt Len (B) | Hdr Len (B) | Type | Expected Cause | Observed Cause | Measured Cycles | Status |
|---|---:|---:|---|---:|---:|---:|:---:|
| `pkt_eth_ipv4_udp` | 64 | 42 | wire-parse | `2` | `2` | `359c` | PASS |
| `pkt_eth_bcast_ipv4_tcp` | 64 | 54 | wire-parse | `2` | `2` | `447c` | PASS |
| `pkt_eth_ipv6_mcast_udp` | 70 | 62 | wire-parse | `2` | `2` | `481c` | PASS |
| `pkt_eth_ebpf_colliding_mac` | 56 | 42 | wire-parse | `2` | `2` | `353c` | PASS |
| `pkt_eth_vlan_ipv6_udp_quic` | 90 | 79 | wire-parse | `2` | `2` | `613c` | PASS |
| `pkt_eth_mpls2_ipv6_srv6_tcp` | 130 | 122 | wire-parse | `2` | `2` | `1021c` | PASS |
| `neg_bad_ethertype` | 30 | 30 | negative-trap | `2` | `2` | `109c` | PASS |
| `neg_bad_ipv4_ihl` | 42 | 42 | negative-trap | `2` | `2` | `142c` | PASS |
| `neg_truncated_eth` | 10 | 10 | negative-trap | `12` | `12` | `83c` | PASS |
| `neg_bad_ipv4_csum` | 42 | 42 | negative-trap | `22` | `22` | `110c` | PASS |

### 7.2 Honest Throughput Derivation (Mpps): Real `L3` Wire-Format Parse vs `L2` Synthetic Checksum Burst

| Scenario | Eval Level | Measured c/pkt | 1-cyc @ 142.86 MHz SS | `/2` MCP2 @ 71.43 MHz SS | 1-cyc @ 110.44 MHz SS (R2R) | `/2` MCP2 @ 55.22 MHz SS |
|---|:---:|---:|---:|---:|---:|---:|
| **T14_P4 Wire-Format `Eth/IPv4/UDP` (64B pkt, 42B hdr — Headline P4)** | **`L3`** | **`359.00`** | **`0.398 Mpps`** | **`0.199 Mpps`** | **`0.308 Mpps`** | **`0.154 Mpps`** |
| T14_P4 Wire-Format `Eth/eBPF-colliding B7:../IPv4/UDP` (56B pkt, 42B hdr) | `L3` | `353.00` | `0.405 Mpps` | `0.202 Mpps` | `0.313 Mpps` | `0.156 Mpps` |
| T14_P4 Wire-Format `Eth/VLAN/IPv6/UDP/QUIC` (90B pkt, 79B hdr) | `L3` | `613.00` | `0.233 Mpps` | `0.117 Mpps` | `0.180 Mpps` | `0.090 Mpps` |
| T14_P4 Wire-Format `Eth/2xMPLS/IPv6/SRv6/TCP` (130B pkt, 122B hdr) | `L3` | `1021.00` | `0.140 Mpps` | `0.070 Mpps` | `0.108 Mpps` | `0.054 Mpps` |
| T14_EBPF warm 64-pkt XDP RFC 9669 (`Chimera-DuC` warm) | `L2` | `35.91` | `3.979 Mpps` | `1.989 Mpps` | `3.076 Mpps` | `1.538 Mpps` |
| T14_EBPF cold single-pkt XDP RFC 9669 | `L2` | `173.00` | `0.826 Mpps` | `0.413 Mpps` | `0.638 Mpps` | `0.319 Mpps` |
| *T14_P4 Synthetic 64-pkt Pre-Summed Checksum Burst (host C++ pre-summed words — NOT wire P4 parse!)* | *`L2` (synth)* | *`6.33`* | *`22.58 Mpps`* | *`11.29 Mpps`* | *`17.45 Mpps`* | *`8.73 Mpps`* |

## 8. Refreshed `625abf23` Steady-State VCD Exports (`u_icg_warm_root` Active, `#715`)

All 6 VCDs were regenerated on `625abf23` (`1 ps` timescale, `200` full cycles, `7.000 ns` clock period = `142.86 MHz`, `1,396.5 ns` span), scoped cleanly to `TOP/w4_chimera_mpu_top/u_core/g_chimera_vm_fetch/u_cvm_fe`, and atomically published to `/Users/flare/MosaicRV/build/w25_vcd/` for Track E2 `20`-macro OpenSTA `read_vcd` power closure:

| VCD File (`625abf23`) | Size (Bytes) | Cycles | Total Toggles (`625abf23` vs `61519a83`) | Activity & Honesty Note |
|---|---:|---:|---:|---|
| `/Users/flare/MosaicRV/build/w25_vcd/native_idle.vcd` | `256,919` | `200` | **`2,566` vs `4,195` (`-38.8%`)** | Track A `u_icg_warm_root` (`CKGTX2_9TSVT`) active during native RVA23 (`mode_key=0`); eliminates warm-root switching on idle native workloads (awaiting Track E2 `20`-macro post-route `read_vcd` mW closure) |
| `/Users/flare/MosaicRV/build/w25_vcd/wasm_hot.vcd` | `510,440` | `200` | `10,867` vs `10,556` | Warm `L2` Stack-RAT + 66b LinMem + `Chimera-DuC` (`99.8%` hit, `9.28 c/iter`) |
| `/Users/flare/MosaicRV/build/w25_vcd/x86_avx2_hot.vcd` | `433,812` | `200` | `9,220` vs `8,397` | **Upgraded:** Warm `L3` true 256-bit 8-lane `VEX.L=1` AVX2 (`x86_64_modern_v1`, `DuC=92.3%`) under live `Ztso=1` |
| `/Users/flare/MosaicRV/build/w25_vcd/jvm_hot.vcd` | `500,614` | `200` | `10,541` vs `10,230` | Warm `L2` `jvm_se21_v1` Stack-RAT + `be_extract=1` + `Chimera-DuC` (`99.8%` hit, `9.38 c/iter`) |
| `/Users/flare/MosaicRV/build/w25_vcd/python_hot.vcd` | `746,578` | `200` | `17,091` vs `16,730` | Warm `L2` `python_pep659_v1` quickened SMI + live 2x/iter `UOP_TAG_GUARD_EQ` (`99.8%` DuC hit) |
| `/Users/flare/MosaicRV/build/w25_vcd/p4_pkt.vcd` | `534,951` | `200` | `11,319` vs `11,008` | Warm `L2` `p4_ebpf_v1` 64-pkt pre-summed burst (`6.33 c/pkt`, `98.6%` DuC hit) |

*(Prior `61519a83` 13-macro pre-warm-ICG measured OpenSTA `read_vcd` power reference from `#701`: `native_idle` `103.7 mW` dyn, `wasm_hot` `97.2 mW`, `x86_avx2_hot` `110.7 mW`, `jvm_hot` `96.4 mW`, `python_hot` `108.5 mW`, `p4_pkt` `95.9 mW` at TT `142.86 MHz`, `estimated_lef_rc`.)*

## 9. Phase-2 & Track A RTL Bugs Closure Ledger (13/13 Closed on `625abf23`) + Mandatory Disclosures

### 9.1 RTL Bug & Timing Closure Ledger (13/13 Closed & Verified on `625abf23`)

| Bug / Closure ID | Board | Status | Caught By | RTL Location | Summary |
|---|---|---|---|---|---|
| `W25-RTL-BUG-01` | `#653` | `CLOSED_AND_VERIFIED` | Live Verilator RTL execution (T03-T14 omni_cfg CSR programming) | `rtl/core/mosaic_chimera_v2_fe.sv:465 & rtl/core/mosaic_core.sv` | CFG_OMNI_CTRL MMIO write lacked subword==0 guard and mosaic_core.sv did not propagate omni_cfg_i to mosaic_chimera_v25_fe. Fixed in a4adda04; natural subword=0->1 order verified live across all 14 targets. |
| `W25-RTL-BUG-02` | `#657` | `CLOSED_AND_VERIFIED` | Live Verilator RTL execution (T07 x86-64 3-byte 0F AF C2 IMUL) | `rtl/core/mosaic_chimera_v25_fe.sv:1018,1399,1666` | cold_glen_s1_q vs post-expansion emit_guest_len_o corrupted Chimera-DuC end_pc on 2-uop non-4B macros. Fixed in 6c07124b; real 3B 2-uop zext32 0F AF C2 imul eax, edx verified 128/128 bit-exact in live T07 (DuC_hit=99.5%). |
| `W25-RTL-BUG-03` | `#659` | `CLOSED_AND_VERIFIED` | Live Verilator RTL execution (T06 Wasm 2.0 & T08 JVM SE 21 warm loops) | `rtl/core/mosaic_chimera_v25_fe.sv:1665-1725` | ff_uoc_auto_fill dropped bytes of Stack-RAT copy-folded TPL_POP_LOCAL/TPL_TEE_LOCAL from af_gbytes_q. Fixed in 6c07124b via emit_step_valid_o & emit_end_pc_o; compact Stack-RAT loops run 128/128 bit-exact at 99.5%-99.8% DuC hit rate. |
| `W25-RTL-BUG-04` | `#664` | `CLOSED_AND_VERIFIED` | Formal SBY Z3 BMC (formal/chimera_omni_primitives.sv: bmc_vreg_loop) | `rtl/core/mosaic_chimera_emitter.sv:2202-2207` | xor_zero_elim lacked !p_vreg_src_hi_c && !p_vreg_dst_hi_c guard. Fixed in 6c07124b; proved unrestricted with xor_zero_elim_en_i=1 in bmc_vreg_loop & prove_vreg_loop. |
| `W25-RTL-BUG-05` | `#665` | `CLOSED_AND_VERIFIED` | Formal SBY Z3 BMC (formal/chimera_omni_primitives.sv: bmc_vreg_loop) | `rtl/core/mosaic_chimera_emitter.sv:2701-2742` | comb_slot_mux checked aux_imm_c[63] before vfill_c/vspill_c, hijacking upper-half vreg_base_pa[63]==1 addresses. Fixed in 6c07124b; proved across unrestricted full 64-bit vreg_base_pa (including bit 63 == 1). |
| `W25-RTL-BUG-06` | `#666` | `CLOSED_AND_VERIFIED` | Formal SBY Z3 k-induction (formal/chimera_omni_primitives.sv: prove_guard_nonbypass) | `rtl/core/mosaic_chimera_emitter.sv:1062-1066,2153-2176,2801-2815` | Under vreg_win_en_i=1, UOP_TAG_GUARD_EQ on spilled high VRegs (v16..254) fell through to Stack-RAT CoW2 and silently cleared emit_is_guard_o. Fixed in 6c07124b; proved unrestricted across ALL v0..255. |
| `W25-RTL-BUG-07` | `#667` | `CLOSED_AND_VERIFIED` | Legacy SBY regressions (chimera_v2_wasm_sandbox & chimera_v2_fe_wasm) | `rtl/core/mosaic_chimera_emitter.sv:598-599,2108-2118,2590-2610` | eff_omni_tpl_en_c leaked on !stack_rat_en_i and multi-beat STMIA loop_is_store violated I04-I06. Fixed in 6c07124b; both chimera_v2_wasm_sandbox (4/4) and chimera_v2_fe_wasm (4/4) PASS 100%. |
| `W25-YOSYS-COMPAT-08` | `#676` | `CLOSED_AND_VERIFIED` | Legacy SBY regression (formal/chimera_v25_aux6_guest_pc.sby on 55418555) | `rtl/core/mosaic_chimera_uop_cache.sv:758,802,817,882` | 1D-flattened lane_imm32_v in #677 (merged in 0f768204). Unblocked all 4/4 uoc_bridge tasks under Yosys builtin read -formal -sv -> 12/12 aux6 PASS. |
| `W25-STA-MCP2-SEALS` | `#681` | `CLOSED_AND_VERIFIED` | 55 nm OpenSTA full-core timing analysis (@w25-pnr-carbon) | `rtl/core/mosaic_chimera_v25_fe.sv (COLD_MCP2_EN=1 Leak 1 & Leak 2 seals)` | Sealed Leak 1 (cold_pipe_hold_c -> lk_hold_i) and Leak 2 (cold-path -> u_cvm_fe comb outputs) in 0f768204 while preserving 100% W25-Perf IPC. |
| `W25-RTL-BUG-09` | `#686` | `CLOSED_AND_VERIFIED` | Live Verilator RTL execution (T10_ILP4 CPython Stack-RAT cross-beat br_if) | `rtl/core/mosaic_chimera_v25_fe.sv:1426-1428 & mosaic_chimera_emitter.sv` | Under COLD_MCP2_EN=1, sp_depth_o returned pre-beat ciso_sp_depth_q instead of post-beat base_sp_depth_w. Closed in 61519a83; T10_ILP4 passes 128/128 bit-exact at 99.8% DuC hit (11.41 c/iter steady-state, 3.16 uop IPC, 6.22 guest-op IPC). |
| `W25-STA-688-CUTS` | `#688` | `CLOSED_AND_VERIFIED` | 55 nm Post-CTS OpenSTA on 13-macro mosaic_chimera_v25_fe (@w25-pnr-carbon) | `rtl/core/mosaic_chimera_{uop_cache,v25_fe}.sv (Cones 1-3)` | Closed 3 warm-domain 0-cycle post-u_sram_256x128/Q timing cones in 61519a83 (-76.8% comb cone, -90.0% warm FFs). |
| `W25-RTL-BUG-10` | `#711/#713` | `CLOSED_AND_VERIFIED` | Live Verilator Stage 2 14-target run on `6d74a1f6` (`T02` `49.8%`, `T07`/`T07_ILP4` `0.0%` timeout, `T07_AVX2` `0.0%`) | `rtl/core/mosaic_chimera_v2_fe.sv:1373` | `dec_no_duc_c` OR'd `(parse_vec_hint_w != 8'd0)`, aborting `ff_uoc_auto_fill` whenever canonical `aarch64_v82a_v1` / `x86_64_modern_v1` executed `VEC_HINT` (used for both scalar reg/imm loading and AVX2 `VEX.L`). Removed from `dec_no_duc_c` in `625abf23` (gated only pre-emitter `cbc_refill_valid_c` when `CBC_EN=1`; post-emitter `i_uop_cache` already stores materialized `msz`/`aux[2]`/`flag0`). Restored `T02` `99.5%`, `T07` `99.5%`, `T07_AVX2` `92.3%`! |
| `W25-RTL-BUG-11` | `#711/#713` | `CLOSED_AND_VERIFIED` | Live Verilator `tb_chimera_v25_hotload_switch` S5.4/S5.5a on `6d74a1f6` | `rtl/core/mosaic_chimera_uop_cache.sv:361-377` | On Cycle 0 after `XCMD_SWITCH_BANK`, `decode_epoch_o` updated 1 cycle before `ctx_decode_epoch_q[sw_b_c]`, causing a 1-cycle spurious miss. Forwarded `eff_ctx_epoch_c` on `switch_bank_v_i` in `625abf23` -> `1,968/1,968` Mainline PASS! |

### 9.2 Mandatory Honest Caveats & Test Disclosures

1. **CPython 3.14 PEP 659 Unboxed/SMI vs Heap Refcounting:** `T10` executes a live quickened PEP 659 unboxed/SMI hot loop (`10.71 c/iter`, `+24.3%` vs native RVA23 `array_dot_128`; `11.41 c/iter` steady-state on `ILP4`, `3.16` uop IPC, `6.22` guest-op IPC). It does NOT include CPython heap `PyLongObject*` allocation, `Py_INCREF`/`Py_DECREF` refcount traffic, frame dispatch, or GC safepoints.
2. **`array_dot_128` Serial Dependency vs `ILP4` High-IPC Throughput:** `array_dot_128` has a tight serial `lw -> mul -> add` loop-carried chain; `ILP4` exposes sustained 4-wide OoO IPC (`3.00–3.40` uop IPC on direct-reg ISAs vs `3.59` native RVA23; `2.84` on `T07_ILP4` `Ztso=1`).
3. **Track A 1RW Sequential CAM SRAM Cold Trade-off:** Reclaiming `4,704` CAM FFs into `1× 256×64` 1RW hard SRAM per bank (`w4_chimera_cam_sram_ics55`) adds cold iter-0 scan cycles on `x86_64_modern_v1` (14 CAM rules: `T07` cold `945c -> 1,461c`, `T07_ILP4` cold `2,213c -> 3,641c`) while keeping steady-state `Chimera-DuC` warm hit rate at `99.5%–99.7%` and `T07_AVX2` at `92.3%`.
4. **P4 1-Cycle vs `/2` `COLD_MCP2=1` Clock Regimes:** All P4 and eBPF throughput figures are explicitly reported under BOTH `1`-cycle warm and `/2` `COLD_MCP2=1` cold clocks across `142.86 MHz` and `110.44 MHz` SS references.
5. **Strict `L1–L4` Tier Classification:** `T01` (`L3/L4`), `T02`, `T02_ILP4`, **`T06` (upgraded in Track D to execute unmodified 49B `clang --target=wasm32 -O2` W3C `.wasm` loop + 52B nested `block+loop` + 3 `C-Stack` negative controls at `L3` on frozen `wasm_core_v1` `0x000A7BE1`!)**, `T07`, `T07_ILP4`, **`T07_AVX2` (true 256b 8-lane `VEX.L=1` + `VEX.L=0` neg-control at `L3`!)**, and all 6 `T14_P4` wire-format packets (`359–1,021 c/pkt`) + 4 negative traps run at **`L3`** directly on canonical signed packs; `T06_ILP4` (`l2-live-omni`) and `T14_P4` 64-pkt warm burst (`l2-p4-presummed`) remain explicitly tagged **`L2`**; `T03–T05`, `T08–T13`, and `T14_EBPF` remain tagged **`L1/L2`**.
6. **Pre-Signoff Physical Scope:** All 55 nm `ICsprout55 v2` PnR/STA references are pre-signoff **`estimated_lef_rc`** closures (calibrated foundry RCX SPEF, foundry DRC/LVS, and Multi-VT `NVT1/PVT1` signoff remain open).
