# Wave 25 Phase 2: Chimera-Omni Real-RTL 14-Target + ILP4 Benchmark Report (`master @ 61519a83`)

- **Base RTL Commit:** `61519a83` (`W25-Perf` `ee6df79f`: `II=1` 32-entry `Chimera-NBTB` + Guest BHT + canonical Stack-RAT `uoc_auto_rf_sp0_only_i=0` + 4-uop `Chimera-DuC` packing + `#677` 1D `lane_imm32_v` + `#681` `COLD_MCP2_EN=1` Leak 1/2 seals + `#686` `W25-RTL-BUG-09` post-beat `sp_depth_o` fix + all 9 Phase-2 fixes `#653..#669`)
- **Simulator & Driver:** Verilator `5.052` (Apple clang `21.0.0`), `sim/tb/tb_w25_chimera_omni_real_workloads.cpp` (**ZERO RTL workarounds**)
- **Verification Status:** `W4_STD_PROD_VLEN128`: **92/92 PASS (`0` errors)** (68 original + 24 additive `ILP4`) | `W4_STD_PROD_VLEN256_2LANE`: **3/3 PASS (`0` errors)** | `W4_CHIMERA_NANO`: **4/4 PASS (`0` errors)** | **16/16** canonical signed packs loaded & CRC32-verified | **6/6** refreshed high-IPC `W25-Perf` steady-state VCDs published to `/Users/flare/MosaicRV/build/w25_vcd/` (`#692`)
- **Reporting Integrity & Track A `P0-4` Scope Disclosure (`2026-12-07`):** **100% live Verilator cycle/IPC/hit-rate/deopt measurements on production RTL** — zero synthetic or mocked cycle counts. Every target is explicitly tagged with its strict **`L1–L4` Evaluation Level** (`L1` = pack decode & host-oracle only; `L2` = live-RTL Omni primitive microkernel; `L3` = live-RTL real-ISA guest kernel on canonical signed pack; `L4` = full compiled application/OS). Specifically: (1) **`T06` Wasm warm loop** is downgraded from `canonical` to **`L2` (`l2-stack-rat-synth`)** because it uses a synthetic `0x81` branch opcode (`cstack_cmd_valid_i=0` in core top; real 14B `wasm_core_v1` straight-line snippet passes separately at **`L3`**); (2) **`T14_P4` 64-pkt warm burst (`6.33 c/pkt`)** is downgraded from `canonical` to **`L2` (`l2-p4-presummed`)** because host C++ pre-sums 16-bit header words before guest RFC 1071 folding — **real `L3` wire-format `p4_ebpf_v1` Eth/IPv4/UDP parsing measures `359 c/pkt` (`0.398 Mpps` @ 142.86 MHz / `0.308 Mpps` @ 110.44 MHz; `0.199`/`0.154 Mpps` @ `/2` MCP2)**; (3) **`T07_AVX2`** executed **128-bit (`4×32b`) only** on `61519a83` (`b7cc07b8`), upgraded to 256-bit `8×32b` (`vl=8`) with `VEX.L` fix in Track A Stage 2; (4) the confounded `warm_speedup_vs_cold = T(1)/(T(N)/N)` ratio has been **retired/deleted** (replaced in Track A Stage 2 by a 5-group iso-work `N=128` `Chimera-DµC` ablation via `scfg_chimera[11]=1` DµC OFF); and (5) all 55 nm `ICsprout55 v2` PnR/STA references are pre-signoff **`estimated_lef_rc`** (`mosaic_chimera_v25_fe` post-route `65.18 MHz` R2R SS / `124.66 MHz` R2R TT; `uop_cache_512` `110.44 MHz` R2R SS).

## 1. T01 Native RVA23 ELF vs Spike Reference Parity

| Metric | Measured Live RTL (`w4_chimera_mpu_top`, `mode_key=0`) | Spike Golden | Match |
|---|---:|---:|:---:|
| `minstret` (retired instructions) | `27,538` | `27,538` | PASS (bit-exact) |
| Total Cycles | `11,478` | — | — |
| Sustained IPC | `2.3992` | — | — |
| Kernel Digests (`crc32` / `matvec` / `fsm` / `bitmix`) | `0xdcf36eda` / `0xcb68e0aa` / `0xee88ad7f` / `0x74b150f7` | Bit-exact | PASS |
| Aggregate `run_all` Digest | `0x327bc3a5bfd9b05d` | Bit-exact | PASS |

## 2. All 14 Target Domains Live on `W4_STD_PROD_VLEN128` (`61519a83` `W25-Perf`)

All `T01`..`T12` scalar/VM targets execute the 128-element `array_dot_128` reduction (`golden sum = 129,856`); `T01_VEC`/`T13` execute 16 tiles of 8x32b vector shader (`vec_tile_16`); `T14_P4` executes 6 real `L3` wire-format packets (`359–1,021 c/pkt`, Section 6.1) plus an `L2` 64-pkt pre-summed checksum burst; `T14_EBPF` executes a 64-pkt `L2` RFC 9669 XDP burst.

| Target | Domain | Eval Level | Pack / Execution Tier | Cold (c) | Warm Total (c) | Warm c/iter | `W25-Perf` vs `55418555` | uops/op | uop IPC | guest IPC | DuC Hits / Misses / Fills | DuC Hit% | Ratio vs T01 | Overhead vs T01 |
|---|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `T01` | Native RVA23 (Baseline) | `L3/L4` | native | 105 | 1,103 | 8.62 | **1.00x** | 1.00 | 0.93 | 0.93 | bypass | **—** | 1.00x | +0.0% |
| `T02` | AArch64 | `L3` | canonical (`aarch64_v82a_v1`) | 557 | 1,588 | 12.41 | **3.18x** | 1.25 | 0.81 | 0.64 | 396/2/3 | **99.5%** | 1.44x | +44.0% |
| `T03` | LoongArch64+LASX | `L1/L2` | l2-live-omni | 264 | 1,300 | 10.16 | **3.15x** | 1.00 | 0.79 | 0.79 | 265/2/2 | **99.3%** | 1.18x | +17.9% |
| `T04` | MIPS64 R2+R6 (BE) | `L1/L2` | l2-live-omni | 123 | 1,143 | 8.93 | **3.45x** | 1.00 | 0.90 | 0.90 | 266/2/2 | **99.3%** | 1.04x | +3.6% |
| `T05` | ARMv7/Thumb-2 | `L1/L2` | l2-live-omni | 139 | 1,153 | 9.01 | **3.43x** | 1.00 | 0.89 | 0.89 | 265/2/3 | **99.3%** | 1.05x | +4.5% |
| `T06` | WebAssembly 2.0 (warm loop; 14B snippet `L3`) | `L2` (`L3` snip) | **l2-stack-rat-synth** (`0x81` br) | 181 | 1,188 | 9.28 | **11.70x** | 0.67 | 1.29 | 1.94 | 392/2/3 | **99.5%** | 1.08x | +7.7% |
| `T07` | x86-64 (Scalar, Ztso) | `L3` | canonical (`x86_64_modern_v1`) | 945 | 3,108 | 24.28 | **1.75x** | 1.13 | 0.37 | 0.33 | 393/2/3 | **99.5%** | 2.82x | +181.8% |
| `T07_AVX2` | x86-64 + VEX SIMD (**128b-only on `b7cc07b8`**) | `L2/L3-128b` | canonical (`VEX.L` pending Track A) | 819 | 4,917 | 153.66 | **0.90x** | 1.02 | 0.05 | 0.05 | 68/3/5 | **95.8%** | 4.46x | +345.8% |
| `T08` | JVM SE 21 | `L1/L2` | l2-live-omni | 193 | 1,200 | 9.38 | **12.86x** | 0.67 | 1.28 | 1.92 | 392/2/3 | **99.5%** | 1.09x | +8.8% |
| `T09` | Dalvik DEX | `L1/L2` | l2-live-omni | 148 | 1,184 | 9.25 | **3.36x** | 1.00 | 0.87 | 0.86 | 265/2/3 | **99.3%** | 1.07x | +7.3% |
| `T10` | CPython 3.14 PEP 659 (Quickened SMI) | `L1/L2` | l2-live-omni | 241 | 1,371 | 10.71 | **13.05x** | 0.74 | 1.87 | 2.52 | 775/3/8 | **99.6%** | 1.24x | +24.3% |
| `T11` | Lua 5.4 | `L1/L2` | l2-live-omni | 131 | 1,712 | 13.38 | **3.56x** | 1.11 | 0.75 | 0.67 | 394/3/5 | **99.2%** | 1.55x | +55.2% |
| `T12` | Node v26 JS (V8 Ignition) | `L1/L2` | l2-live-omni | 131 | 1,671 | 13.05 | **2.75x** | 1.11 | 0.77 | 0.69 | 396/2/3 | **99.5%** | 1.51x | +51.5% |
| `T01_VEC` | Native RVV 8-Lane Shader Baseline | `L3` | native | — | 5,225 | 326.56 | **1.00x** | 1.01 | 0.03 | 0.03 | bypass | **—** | 1.0000x* | +0.00%* |
| `T13` | SPIR-V v1.5 + 64b ML Tile IR | `L1/L2` | l2-live-omni | 738 | 5,223 | 326.44 | **0.99x** | 1.05 | 0.04 | 0.03 | 54/2/3 | **96.4%** | 0.9996x* | -0.04%* |
| `T14_P4` | P4 RFC 1071 Warm Burst *(wire pkts = `359c` `L3` §6.1!)* | `L2` (`L3` wire) | **l2-p4-presummed** (host pre-sum) | 113 | 405 | 6.33 | **6.93x** | 1.00 | 1.11 | 1.11 | 140/2/2 | **98.6%** | 0.37x† | -63.3%† |
| `T14_EBPF` | RFC 9669 eBPF XDP (MOVSX8 + SDIV64) | `L1/L2` | l2-live-omni | 173 | 2,298 | 35.91 | **2.24x** | 1.00 | 0.31 | 0.31 | 267/4/5 | **98.5%** | 2.08x† | +108.3%† |

\* `T01_VEC` and `T13` ratios/overheads are relative to `T01_VEC` native RVV (`5,225c`, 16 tiles). † `T14_P4` row above is the **L2** 64-pkt host-pre-summed checksum folding kernel (`6.33 c/pkt`); **headline `L3` real wire-format `p4_ebpf_v1` parsing measures `359.00 c/pkt` (`0.398 Mpps` @ 142.86 MHz / `0.308 Mpps` @ 110.44 MHz; `0.199`/`0.154 Mpps` @ `/2` MCP2)** in Section 6! Under `W25-Perf`, `T06` Wasm (`L2`, **11.70x**), `T08` JVM (`L2`, **12.86x**), `T10` CPython SMI (`L2`, **13.05x**), and `T14_P4` (`L2`, **6.93x**) accelerate over `55418555`, bringing `T04/T05/T06/T08/T09` within **+3.6% to +8.8%** of native RVA23 at **99.2%-99.6% `Chimera-DuC` hit rates**.

## 3. Additive High-IPC `ILP4` 12-Target Suite (`T01_ILP4`..`T12_ILP4`, 4-Accumulator Independent ALU)

To expose sustained 4-wide OoO superscalar IPC without `array_dot_128`'s serial `lw -> mul -> add` dependency chain, all 12 scalar/VM ISAs execute the identical 4-accumulator independent ALU kernel `ilp4_alu_128` (`N = 128` iterations, 4 interleaved waves `a_k += a_k`, `a_k += c1_k`, `a_k += a_k`, `a_k += c2_k` for `k in 0..3`, verified bit-exact on all 4 32-bit accumulators `(a0, a1, a2, a3)`). Dynamic VMs (`T10_ILP4`, `T11_ILP4`, `T12_ILP4`) additionally execute a live hardware type/shape guard (`UOP_TAG_GUARD_EQ` / `UOP_SHAPE_IC_GUARD`) on every iteration (`0` false deopts), and `T04_ILP4` executes big-endian (`endian_be=1`) with `a3 += 23` in a live `DEFER_BR_1` branch delay slot. Both **128-iter total** (inclusive of cold iter-0 ParseVM fill) and **127-iter steady-state** `(warm - cold) / 127` metrics are reported explicitly:

| Target | Domain | Tier | Cold (c) | Warm Total (c) | Total c/iter | **Steady-State c/iter** | Total uop IPC | **Steady-State uop IPC** | **Steady-State guest IPC** | DuC Hit% | Steady-State vs `T01_ILP4` |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `T01_ILP4` | Native RVA23 (ILP4 Baseline) | native | 107 | 744 | 5.81 | **5.02** | 3.10 | **3.59** | **3.59** | — | 1.00x (+0.0%) |
| `T02_ILP4` | AArch64 (ILP4) | canonical | 1195 | 1,867 | 14.59 | **5.29** | 1.23 | **3.40** | **3.40** | 99.7% | 1.05x (+5.5%) |
| `T03_ILP4` | LoongArch64 (ILP4) | live-omni | 165 | 846 | 6.61 | **5.36** | 2.72 | **3.36** | **3.36** | 99.7% | 1.07x (+6.9%) |
| `T04_ILP4` | MIPS64 BE (ILP4) | live-omni | 171 | 851 | 6.65 | **5.35** | 2.71 | **3.36** | **3.36** | 99.7% | 1.07x (+6.8%) |
| `T05_ILP4` | ARMv7/Thumb-2 (ILP4) | live-omni | 165 | 846 | 6.61 | **5.36** | 2.72 | **3.36** | **3.36** | 99.7% | 1.07x (+6.9%) |
| `T06_ILP4` | WebAssembly 2.0 (ILP4) | live-omni | 441 | 2,651 | 20.71 | **17.40** | 2.12 | **2.53** | **4.02** | 99.8% | 3.47x (+246.9%) |
| `T07_ILP4` | x86-64 (ILP4, Ztso) | canonical | 2213 | 2,943 | 22.99 | **5.75** | 0.78 | **3.14** | **3.13** | 99.7% | 1.15x (+14.6%) |
| `T08_ILP4` | JVM SE 21 (ILP4) | live-omni | 441 | 2,651 | 20.71 | **17.40** | 2.12 | **2.53** | **4.02** | 99.8% | 3.47x (+246.9%) |
| `T09_ILP4` | Dalvik DEX (ILP4) | live-omni | 165 | 846 | 6.61 | **5.36** | 2.72 | **3.36** | **3.36** | 99.7% | 1.07x (+6.9%) |
| `T10_ILP4` | CPython 3.14 PEP 659 (ILP4 SMI) | live-omni | 441 | 1,890 | 14.77 | **11.41** | 2.44 | **3.16** | **6.22** | 99.8% | 2.27x (+127.5%) |
| `T11_ILP4` | Lua 5.4 (ILP4) | live-omni | 163 | 1,011 | 7.90 | **6.68** | 2.53 | **3.00** | **2.85** | 99.5% | 1.33x (+33.1%) |
| `T12_ILP4` | Node v26 JS (ILP4) | live-omni | 173 | 1,018 | 7.95 | **6.65** | 2.52 | **3.01** | **2.86** | 99.5% | 1.33x (+32.6%) |

> **Microarchitectural Note on Stack-RAT Copy-Folding Alignment:** Every direct-register & canonical ISA (`T02_ILP4` AArch64, `T03_ILP4` LoongArch64, `T04_ILP4` MIPS64 BE, `T05_ILP4` Thumb-2, `T07_ILP4` x86-64 Ztso, `T09_ILP4` Dalvik, `T11_ILP4` Lua, `T12_ILP4` JS V8) achieves **`3.00-3.40` sustained steady-state uop IPC** (within **5.5%-14.6%** of `T01_ILP4` Native RVA23's `3.59` IPC for non-guarded ISAs). On the Stack-RAT VMs, `T10_ILP4` (`11.41 c/iter`, `3.16` uop IPC, `6.22` guest-bytecodes/cycle) outperforms `T06_ILP4`/`T08_ILP4` (`17.40 c/iter`, `2.53` uop IPC, `4.02` guest-bytecodes/cycle) because prepending the 2-byte `0x80, 5` SMI guard shifts the 2-wide `COLD_EMIT_W=2` cold-decode pairing so `(0x6A i32.add, 0x21 local.set)` pairs land in the same beat and copy-fold into 1 uop (`36` uops/iter vs `44` uops/iter).

## 4. `VLEN=256` (`2-Lane`) vs `VLEN=128` (`Compact`) & `Chimera-Nano` Embedded Config

### 4.1 `T13` SPIR-V+ML & `T01_VEC` Native RVV (`VLEN=256` vs `VLEN=128`)

| Workload | `VLEN=128` (`VEC_COMPACT_PIPE128=1`) | `VLEN=256, 2-Lane` (`VEC_COMPACT_PIPE128=0`) | `VLEN=256` Speedup | Ratio vs Same-Config Native RVV | Golden |
|---|---:|---:|---:|---:|:---:|
| `T01_VEC` Native RVV (`16` tiles) | `5,225c` (`326.56 c/tile`) | `5,801c` (`362.56 c/tile`) | `0.901x` | `1.000x` | PASS |
| `T13` SPIR-V+ML (`16` tiles, warm) | `5,223c` (`326.44 c/tile`, cold `738c`) | `6,263c` (`391.44 c/tile`, cold `878c`) | `0.834x` | `0.9996x` (`V128`) / `1.0796x` (`V256`) | PASS |

> **Honest Architectural Finding:** On memory-heavy vec_tile_16 over a single 64-bit dmem port, W4_STD_PROD_VLEN128 (VEC_COMPACT_PIPE128=1 compact single-pipe: T01_VEC=5225c, T13=5223c) outperforms W4_STD_PROD_VLEN256_2LANE (VEC_COMPACT_PIPE128=0 full mosaic_vec_exec_pool: T01_VEC=5801c, T13=6263c) because 256-bit vector loads/stores still serialize into 4 beats on the 64-bit dmem bus while full-pool dispatch adds fixed issue/commit overhead. VLEN=256 single-beat LMUL=1 execution is verified bit-exact on both native RVV and T13 SPIR-V+ML, and T13 achieves 0.9996x parity with native RVV on VLEN=128 (1.0796x on VLEN=256).

### 4.2 `Chimera-Nano` (`CHIMERA_NANO_EN=1`, `T05` Thumb-2 & `T06` Wasm 2.0)

| Target | Config | Cold (c) | Warm Total (c) | Warm c/iter | uops/op | uop IPC | guest IPC | DuC Hit% | Ratio vs Mainline T01 | Golden |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|:---:|
| `T05` (ARMv7/Thumb-2) | `W4_CHIMERA_NANO` | 139 | 1,153 | 9.01 | 1.00 | 0.89 | 0.89 | **99.3%** | 1.05x (+4.5%) | PASS |
| `T06` (WebAssembly 2.0) | `W4_CHIMERA_NANO` | 181 | 1,188 | 9.28 | 0.67 | 1.29 | 1.94 | **99.5%** | 1.08x (+7.7%) | PASS |

## 5. Live Polymorphic Hardware Deoptimization (`T10`, `T11`, `T12`)

Measured live on `w4_chimera_mpu_top` with full S-mode trap handler at `stvec`, verifying exact ROB-head precision and `0` leaked younger stores:

| Target | VM / Guard Kind | `scause` | `stval` (`deopt_id`) | Guest `sepc` | Older Op Committed | Younger Store Leak | `C_deopt` (Trap->`stvec`) | Guest->`stvec` | Status |
|---|---|---:|---|---|---:|---:|---:|---:|:---:|
| `T10` | CPython 3.14 PEP 659 — `UOP_TAG_GUARD_EQ (int->float)` | `22` | `0x101` (`257`) | `0x40008` | YES | `0` | `53c` | `143c` | PASS |
| `T11` | Lua 5.4 — `UOP_SHAPE_IC_GUARD (metatable)` | `22` | `0x202` (`514`) | `0x40004` | YES | `0` | `53c` | `163c` | PASS |
| `T12` | Node v26 JS (V8 Ignition) — `UOP_SHAPE_IC_GUARD (Map* hidden class)` | `22` | `0x303` (`771`) | `0x40004` | YES | `0` | `53c` | `163c` | PASS |

## 6. `T14` P4 Wire-Format Packets, Negative Controls & Honest Multi-Fmax Throughput (Mpps)

### 6.1 Live Wire-Format Packet & Negative Control Matrix (`p4_ebpf_v1`)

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

### 6.2 Honest Throughput Derivation (Mpps): Real `L3` Wire-Format Parse vs `L2` Synthetic Checksum Burst

Evaluated across BOTH 55 nm SS signoff reference frequencies (`142.86 MHz` = `7.0 ns` target SS; `110.44 MHz` = measured `uop_cache_512` R2R SS; note full 13-macro post-route `mosaic_chimera_v25_fe` closes `65.18 MHz` R2R SS / `124.66 MHz` R2R TT under `estimated_lef_rc`) and BOTH `1`-cycle warm fast-path vs `/2` `COLD_MCP2=1` cold clocks. **Headline P4 wire-format performance is `359.00 c/pkt` (`0.398 Mpps` @ 142.86 MHz, `0.199 Mpps` @ `/2` MCP2);** the `6.33 c/pkt` burst is separated explicitly below as an `L2` synthetic pre-summed checksum microkernel:

| Scenario | Eval Level | Measured c/pkt | 1-cyc @ 142.86 MHz SS | `/2` MCP2 @ 71.43 MHz SS | 1-cyc @ 110.44 MHz SS (R2R) | `/2` MCP2 @ 55.22 MHz SS |
|---|:---:|---:|---:|---:|---:|---:|
| **T14_P4 Wire-Format `Eth/IPv4/UDP` (64B pkt, 42B hdr — Headline P4)** | **`L3`** | **`359.00`** | **`0.398 Mpps`** | **`0.199 Mpps`** | **`0.308 Mpps`** | **`0.154 Mpps`** |
| T14_P4 Wire-Format `Eth/eBPF-colliding B7:../IPv4/UDP` (56B pkt, 42B hdr) | `L3` | `353.00` | `0.405 Mpps` | `0.202 Mpps` | `0.313 Mpps` | `0.156 Mpps` |
| T14_P4 Wire-Format `Eth/VLAN/IPv6/UDP/QUIC` (90B pkt, 79B hdr) | `L3` | `613.00` | `0.233 Mpps` | `0.117 Mpps` | `0.180 Mpps` | `0.090 Mpps` |
| T14_P4 Wire-Format `Eth/2xMPLS/IPv6/SRv6/TCP` (130B pkt, 122B hdr) | `L3` | `1021.00` | `0.140 Mpps` | `0.070 Mpps` | `0.108 Mpps` | `0.054 Mpps` |
| T14_EBPF warm 64-pkt XDP RFC 9669 (`Chimera-DuC` warm) | `L2` | `35.91` | `3.979 Mpps` | `1.989 Mpps` | `3.076 Mpps` | `1.538 Mpps` |
| T14_EBPF cold single-pkt XDP RFC 9669 | `L2` | `173.00` | `0.826 Mpps` | `0.413 Mpps` | `0.638 Mpps` | `0.319 Mpps` |
| *T14_P4 Synthetic 64-pkt Pre-Summed Checksum Burst (host C++ pre-summed words — NOT wire P4 parse!)* | *`L2` (synth)* | *`6.33`* | *`22.58 Mpps`* | *`11.29 Mpps`* | *`17.45 Mpps`* | *`8.73 Mpps`* |

## 7. Refreshed High-IPC `W25-Perf` Steady-State VCD Exports & Measured 55 nm Switching Power (`#692`, `#701`)

All 6 VCDs were regenerated on `61519a83` (`1 ps` timescale, `200` full cycles, `7.000 ns` clock period, `1,400 ns` window), scoped cleanly to `TOP/w4_chimera_mpu_top/u_core/g_chimera_vm_fetch/u_cvm_fe`, and evaluated by `@w25-pnr-carbon` (`#701`) via `OpenSTA read_vcd` on post-route 13-macro `mosaic_chimera_v25_fe` (`TT 1.20V 25°C`, `142.86 MHz`, `estimated_lef_rc`, `16,735` pins annotated):

| VCD File | Size (Bytes) | Cycles | Total / Non-Clk Toggles | Measured 55 nm `OpenSTA read_vcd` Power (`TT 142.86 MHz`) | Activity & Honesty Note |
|---|---:|---:|---:|---|---|
| `/Users/flare/MosaicRV/build/w25_vcd/native_idle.vcd` | `283,758` | `200` | `4,195 / 3,795` | **`103.7 mW` dyn / `103.92 mW` tot** (`comb=3.46 mW` `-67.7%`, clock `59.4 mW`) | Pre-Track-A `61519a83`: ungated `i_uop_cache/clk_i` + `/2` `cold_clk_w` drew `59.4 mW` clock power — directly motivates Track A root warm-clock `CKGTX2_9TSVT` ICG (NOT `0.00 mW`!) |
| `/Users/flare/MosaicRV/build/w25_vcd/wasm_hot.vcd` | `522,919` | `200` | `10,556 / 10,156` | **`97.2 mW` dyn / `97.42 mW` tot** (`274.8 pJ/guest_op`) | Warm `L2` Stack-RAT + 66b LinMem + `Chimera-DuC` (`99.5%` hit, `9.28 c/iter`) |
| `/Users/flare/MosaicRV/build/w25_vcd/x86_avx2_hot.vcd` | `442,366` | `200` | `8,397 / 7,997` | **`110.7 mW` dyn / `110.92 mW` tot** (`cold_clk_w` `50.1%`) | Warm `x86_64_modern_v1` VEX SIMD (128b-only on `b7cc07b8`) under live `Ztso=1` |
| `/Users/flare/MosaicRV/build/w25_vcd/jvm_hot.vcd` | `513,093` | `200` | `10,230 / 9,830` | **`96.4 mW` dyn / `96.62 mW` tot** (`283.4 pJ/guest_op`) | Warm `L2` `jvm_se21_v1` Stack-RAT + `be_extract=1` + `Chimera-DuC` (`99.5%` hit, `9.38 c/iter`) |
| `/Users/flare/MosaicRV/build/w25_vcd/python_hot.vcd` | `758,899` | `200` | `16,730 / 16,330` | **`108.5 mW` dyn / `108.72 mW` tot** (`181.9 pJ/guest_op`) | Warm `L2` `python_pep659_v1` quickened SMI + live 2x/iter `UOP_TAG_GUARD_EQ` (`99.6%` DuC hit) |
| `/Users/flare/MosaicRV/build/w25_vcd/p4_pkt.vcd` | `547,430` | `200` | `11,008 / 10,608` | **`95.9 mW` dyn / `96.12 mW` tot** (`388.2 pJ/guest_op`) | Warm `L2` `p4_ebpf_v1` 64-pkt pre-summed burst (`6.33 c/pkt`, `98.6%` DuC hit) |

## 8. Phase-2 RTL Bugs & Closure Ledger (`61519a83`) + Brutally Honest Disclosures

### 8.1 RTL Bug & Timing Closure Ledger (11/11 Closed & Verified on `61519a83`)

| Bug / Closure ID | Board | Status | Caught By | RTL Location | Summary |
|---|---|---|---|---|---|
| `W25-RTL-BUG-01` | `#653` | `CLOSED_AND_VERIFIED` | Live Verilator RTL execution (T03-T14 omni_cfg CSR programming) | `rtl/core/mosaic_chimera_v2_fe.sv:465 & rtl/core/mosaic_core.sv` | CFG_OMNI_CTRL MMIO write lacked subword==0 guard and mosaic_core.sv did not propagate omni_cfg_i to mosaic_chimera_v25_fe. Fixed in a4adda04; natural subword=0->1 order verified live across all 14 targets. |
| `W25-RTL-BUG-02` | `#657` | `CLOSED_AND_VERIFIED` | Live Verilator RTL execution (T07 x86-64 3-byte 0F AF C2 IMUL) | `rtl/core/mosaic_chimera_v25_fe.sv:1018,1399,1666` | cold_glen_s1_q vs post-expansion emit_guest_len_o corrupted Chimera-DuC end_pc on 2-uop non-4B macros. Fixed in 6c07124b; real 3B 2-uop zext32 0F AF C2 imul eax, edx verified 128/128 bit-exact in live T07 (DuC_hit=99.5%). |
| `W25-RTL-BUG-03` | `#659` | `CLOSED_AND_VERIFIED` | Live Verilator RTL execution (T06 Wasm 2.0 & T08 JVM SE 21 warm loops) | `rtl/core/mosaic_chimera_v25_fe.sv:1665-1725` | ff_uoc_auto_fill dropped bytes of Stack-RAT copy-folded TPL_POP_LOCAL/TPL_TEE_LOCAL from af_gbytes_q. Fixed in 6c07124b via emit_step_valid_o & emit_end_pc_o; compact Stack-RAT loops run 128/128 bit-exact at 99.5%-99.8% DuC hit rate. |
| `W25-RTL-BUG-04` | `#664` | `CLOSED_AND_VERIFIED` | Formal SBY Z3 BMC (formal/chimera_omni_primitives.sv: bmc_vreg_loop) | `rtl/core/mosaic_chimera_emitter.sv:2202-2207` | xor_zero_elim lacked !p_vreg_src_hi_c && !p_vreg_dst_hi_c guard. Fixed in 6c07124b; proved unrestricted with xor_zero_elim_en_i=1 in bmc_vreg_loop & prove_vreg_loop. |
| `W25-RTL-BUG-05` | `#665` | `CLOSED_AND_VERIFIED` | Formal SBY Z3 BMC (formal/chimera_omni_primitives.sv: bmc_vreg_loop) | `rtl/core/mosaic_chimera_emitter.sv:2701-2742` | comb_slot_mux checked aux_imm_c[63] before vfill_c/vspill_c, hijacking upper-half vreg_base_pa[63]==1 addresses. Fixed in 6c07124b; proved across unrestricted full 64-bit vreg_base_pa (including bit 63 == 1). |
| `W25-RTL-BUG-06` | `#666` | `CLOSED_AND_VERIFIED` | Formal SBY Z3 k-induction (formal/chimera_omni_primitives.sv: prove_guard_nonbypass) | `rtl/core/mosaic_chimera_emitter.sv:1062-1066,2153-2176,2801-2815` | Under vreg_win_en_i=1, UOP_TAG_GUARD_EQ on spilled high VRegs (v16..254) fell through to Stack-RAT CoW2 and silently cleared emit_is_guard_o. Fixed in 6c07124b; proved unrestricted across ALL v0..255. |
| `W25-RTL-BUG-07` | `#667` | `CLOSED_AND_VERIFIED` | Legacy SBY regressions (chimera_v2_wasm_sandbox & chimera_v2_fe_wasm) | `rtl/core/mosaic_chimera_emitter.sv:598-599,2108-2118,2590-2610` | eff_omni_tpl_en_c leaked on !stack_rat_en_i and multi-beat STMIA loop_is_store violated I04-I06. Fixed in 6c07124b; both chimera_v2_wasm_sandbox (4/4) and chimera_v2_fe_wasm (4/4) PASS 100%. |
| `W25-YOSYS-COMPAT-08` | `#676` | `CLOSED_AND_VERIFIED` | Legacy SBY regression (formal/chimera_v25_aux6_guest_pc.sby on 55418555) | `rtl/core/mosaic_chimera_uop_cache.sv:758,802,817,882` | 1D-flattened lane_imm32_v in #677 (merged in 0f768204). Unblocked all 4/4 uoc_bridge tasks under Yosys builtin read -formal -sv -> 12/12 aux6 PASS and 76/76 (100.0%) aggregate SBY PASS. |
| `W25-STA-MCP2-SEALS` | `#681` | `CLOSED_AND_VERIFIED` | 55 nm OpenSTA full-core timing analysis (@w25-pnr-carbon) | `rtl/core/mosaic_chimera_v25_fe.sv (COLD_MCP2_EN=1 Leak 1 & Leak 2 seals)` | Sealed Leak 1 (cold_pipe_hold_c -> lk_hold_i) and Leak 2 (cold-path -> u_cvm_fe comb outputs) in 0f768204 while preserving 100% W25-Perf IPC and 76/76 formal proofs. |
| `W25-RTL-BUG-09` | `#686` | `CLOSED_AND_VERIFIED` | Live Verilator RTL execution (T10_ILP4 CPython Stack-RAT cross-beat br_if) | `rtl/core/mosaic_chimera_v25_fe.sv:1426-1428 & mosaic_chimera_emitter.sv` | Under COLD_MCP2_EN=1, sp_depth_o returned pre-beat ciso_sp_depth_q instead of post-beat base_sp_depth_w (FF sp_depth_q), causing cold taken Stack-RAT branches crossing a cold beat to roll back to sp_entry instead of sp_exit (+1 SP leak/iter -> FAULT_STACK_OVERFLOW at iter 16). Closed in 61519a83 with 0 TB workaround; T10_ILP4 passes 128/128 bit-exact at 99.8% DuC hit (11.41 c/iter steady-state, 3.16 uop IPC, 6.22 guest-op IPC). |
| `W25-STA-688-CUTS` | `#688` | `CLOSED_AND_VERIFIED` | 55 nm Post-CTS OpenSTA on 13-macro mosaic_chimera_v25_fe (@w25-pnr-carbon) | `rtl/core/mosaic_chimera_{uop_cache,v25_fe}.sv (Cones 1-3)` | Closed 3 warm-domain 0-cycle post-u_sram_256x128/Q timing cones in 61519a83 (-76.8% comb cone, -90.0% warm FFs, 854.77 -> 514.31 kGE) with 0.000-cycle delta across all 68 original benchmarks and 76/76 SBY proofs. |

### 8.2 Mandatory Honest Caveats & Test Disclosures

1. **CPython 3.14 PEP 659 Unboxed/SMI vs Heap Refcounting:** T10 (CPython 3.14 PEP 659) executes a live quickened PEP 659 unboxed/SMI hot loop (128 iterations, 2x live UOP_TAG_GUARD_EQ per iter + Stack-RAT copy-folding) on production w4_chimera_mpu_top RTL (10.71 c/iter, 0.40 c/bytecode, +24.3% vs native RVA23 array_dot_128 and 14.77 c/iter inclusive / 11.41 c/iter steady-state (3.16 uop IPC, 6.22 guest-op IPC) on the ILP4 4-accumulator kernel). It explicitly does NOT include CPython heap PyLongObject* allocation, Py_INCREF/Py_DECREF refcount traffic, frame dispatch, or GC safepoints; full boxed-heap CPython workloads will incur additional memory/refcount overhead outside the quickened SMI fast path.
2. **`array_dot_128` Serial Dependency vs `ILP4` High-IPC Throughput:** The primary array_dot_128 kernel has a tight single-accumulator serial reduction chain (lw -> mul -> add -> loop), capping even native RVA23 T01 at 8.62 c/iter (IPC=0.93) and x86-64 T07 at 24.28 c/iter (2 L1D loads/iter under strict live Ztso=1 load-ordering). The additive ILP4 (4-accumulator independent ALU) suite in Section 3 removes that serial load/multiply bottleneck to expose the true sustained 4-wide OoO issue/retire IPC of W25-Perf (II=1 Chimera-NBTB + Guest BHT + 4-uop DuC packing + Stack-RAT copy-folding) across T01_ILP4..T12_ILP4. Both 128-iter total (inclusive of cold iter-0 ParseVM fill) and 127-iter steady-state ((warm - cold) / 127) c/iter and IPC are reported explicitly.
3. **`VLEN=256` vs `VLEN=128` 64-Bit `dmem` Serialization:** On memory-heavy vec_tile_16 over a single 64-bit dmem port, W4_STD_PROD_VLEN128 (VEC_COMPACT_PIPE128=1 compact single-pipe: T01_VEC=5225c, T13=5223c) outperforms W4_STD_PROD_VLEN256_2LANE (VEC_COMPACT_PIPE128=0 full mosaic_vec_exec_pool: T01_VEC=5801c, T13=6263c) because 256-bit vector loads/stores still serialize into 4 beats on the 64-bit dmem bus while full-pool dispatch adds fixed issue/commit overhead. VLEN=256 single-beat LMUL=1 execution is verified bit-exact on both native RVV and T13 SPIR-V+ML, and T13 achieves 0.9996x parity with native RVV on VLEN=128 (1.0796x on VLEN=256).
4. **P4 1-Cycle vs `/2` `COLD_MCP2=1` Clock Regimes:** All P4 and eBPF throughput (Mpps) figures are explicitly reported under BOTH (a) 1-cycle warm fast-path clock (142.86 MHz 55 nm SS 7.0 ns target & 110.44 MHz measured uop_cache_512 R2R SS from #679) and (b) /2 COLD_MCP2=1 effective cold clock (71.43 MHz & 55.22 MHz) so cold ParseVM paths and warm Chimera-DuC paths are never conflated.
5. **Strict `L1–L4` Tier Classification (No `canonical` Mislabeling):** All 16/16 canonical signed hardware packs from `tools/chimera/packs/` were loaded, CRC32-verified, and activated on live `w4_chimera_mpu_top` (`cfg_err=0`, `pack_state=3`). By strict `L1–L4` taxonomy: `T01` runs native RVA23 at **`L3/L4`** (`0`-cycle bypass, Spike bit-exact `minstret=27,538`); `T02`, `T02_ILP4`, `T07` (real 3B 2-uop `0F AF C2 IMUL`, `Ztso=1`), `T07_ILP4`, the 14B straight-line `T06` `wasm_core_v1` snippet, and all 6 `T14_P4` wire-format packets (`359–1,021 c/pkt`) + 4 negative traps run at **`L3`** directly on canonical signed packs; `T07_AVX2` executed **128-bit (`4×32b`) only** on `b7cc07b8` (`L2/L3-128b`, pending Track A `VEX.L` 256-bit `vl=8` fix); the `T06` 128-iter warm loop (`l2-stack-rat-synth`, synthetic `0x81` branch) and `T14_P4` 64-pkt warm burst (`l2-p4-presummed`, host-pre-summed header words) are explicitly downgraded to **`L2`**; and `T03–T05`, `T08–T13`, and `T14_EBPF` run at **`L1`** (canonical pack activation + corpus decode validation) / **`L2`** (live-RTL Omni primitive microkernels).
6. **Retired Confounded Ratio & Pre-Signoff Disclosure:** The earlier `warm_speedup_vs_cold = T(1)/(T(N)/N)` ratio has been deleted from `tb_w25_chimera_omni_real_workloads.cpp` and this report because it conflated one-time cold overhead with `Chimera-DµC` benefit (replaced in Track A Stage 2 by a 5-group iso-work `N=128` `DuC` ablation with `scfg_chimera[11]=1` DµC OFF). All 55 nm PnR/STA metrics (`65.18 MHz` R2R SS full FE, `110.44 MHz` R2R SS `uop_cache_512`) are pre-signoff **`estimated_lef_rc`** closures (non-foundry RCX; Multi-VT `NVT1/PVT1` DRC deferred).
