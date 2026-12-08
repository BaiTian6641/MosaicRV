# MosaicRV Wave 25 Architecture & Silicon Convergence Study — `Chimera-Omni`: An Orthogonal, Anti-Bloat Programmable Frontend Unifying Multi-ISA Binary Execution, Managed/Dynamic Bytecodes, Shader/ML Kernels, and Line-Rate Packet Parsing

**Author:** MosaicRV Microarchitecture & Formal Hardware Research Group (Track R8)
**Date:** 2026-12-06 *(Reconciled against measured `61519a83` / `b7cc07b8` RTL, PnR, VCD & formal silicon truth: 2026-12-07)*
**Repository Baseline:** Initial design spec `master @ 9b644efb` (`codex/chimera-frontend-formal @ b731a583`); reconciled against measured Wave 25 Phase 2A baseline **`master @ b7cc07b8`** (`RTL @ 61519a83`) + Track A `P0-1..P0-4` closure (`56/56` Lean 4.19 theorems, `76/76` SBY proofs).
**Measured Target Silicon & Product Spectrum (`ICsprout55 v2` 55 nm, `estimated_lef_rc`, pre-signoff — NOT foundry tapeout signoff):**
- **`Chimera-Nano` (`CHIMERA_NANO_EN=1`, `W1`/`W2` Embedded):** Measured 55 nm 7-hard-SRAM synthesis = **`147.85 kGE` stdcells + `7` hard SRAMs (`0.0979 mm²` bare)** (`245.93 kGE` / `18,899` FFs / `0.464 mm²` bare / `1.201 mm²` placed in full Nano elaboration; soft-FF iso-RTL `727.35 kGE` 55 nm / `780.20 kGE` 130 nm `IHP SG13G2`). *(Supersedes initial `48.8 kGE / 1,675 FFs` analytical target.)*
- **`Chimera-Mainline` (`W4_STD_PROD` 55 nm `ICsprout55 v2` Flagship, `13` hard `ics55_ecos_sram` macros @ `61519a83`):** Measured standalone synthesis = **`514.31 kGE`** (`+strash;map`, `44,130` FFs) to **`546.67 kGE`** (`abc -D 3500 +strash;dch;map`, `44,161` FFs); **post-route 0-DRC PnR (`mosaic_chimera_v25_fe`)** = **`923.21 kGE` stdcells (`341,386` cells, `1.3294 mm²`, `44,167` FFs incl. CTS+hold buffers) + `13` hard SRAMs (`0.3533 mm²`) = `1.6827 mm²` active bare silicon (`3.863%` of `43.56 mm²` die; `4.8312 mm²` = `11.091%` placed macro box @ `38.0%` util)**; hierarchical `u_cvm_fe` inside `w4_chimera_mpu_top` = `835.12 kGE` + `0.3533 mm²` SRAM = `1.5558 mm²` (`3.572%` of `43.56 mm²` die). Post-route 3-corner STA (`16.0 ns` clock, `0` false paths, `TNS=0.000` setup+hold, `estimated_lef_rc`): **`62.67 MHz` all-IO / `65.18 MHz` R2R (`SS 1.08V 125°C`)**, **`94.06 MHz` all-IO / `124.66 MHz` R2R (`TT 1.20V 25°C`)**; sub-macros `vm_fetch` `153.35 MHz` SS, `aux6_rename` `144.86 MHz` SS, `uop_cache_512` `110.44 MHz` R2R SS (`207.56 MHz` TT), `parsevm_p4` `97.56 MHz` 1-cyc SS (`195.12 MHz` `/2` MCP2). *(Supersedes initial `174.0 kGE / 7,360 FFs / 0.880 mm² / 2.02% / 142.5 MHz SS` analytical projection. Track A `R16` adds `+7` cold-shadow macros = `20` total while reclaiming `4,704` CAM FFs, net `~+0.089 mm²`, plus a root warm-clock `CKGTX2_9TSVT` ICG.)*
- **`Chimera-HPC` (`<14 nm` FinFET Class — Analytical Projection Only):** 6-wide `1,024`-entry analytical projection paired with `VLEN=512` (not physically synthesized/routed).
**Governance & Policy Compliance:** Strictly **`R01`-clean** (`0` hardcoded commercial ISA opcodes, register names, or vendor mnemonics in RTL), `I04–I16` + Unified `R16` formal security/atomicity compliant (`56/56` Lean 4.19 theorems, `0 sorry`), `DOCS_DIFF = 0`.

> **Mandatory Honesty & Measured Silicon Reconciliation (`2026-12-07`, Track A `P0-4`):** This paper originated on 2026-12-06 as the Wave 25 architecture & analytical PPA proposal (`master @ 9b644efb`) and was subsequently implemented, verified, and physically placed-and-routed in 55 nm (`61519a83` / `b7cc07b8`). Every figure below explicitly distinguishes **(a) measured RTL / post-route OpenROAD (`estimated_lef_rc`, pre-signoff) silicon reality** from **(b) analytical upper-bound models** (managed-VM JIT envelope in §5, `COLD_MCP2=0` analytical P4 ceiling in §6.2, and `<14 nm` projections). Specifically: (1) Native RVA23 (`mode_key == 0`) uses a **0-cycle RTL decode bypass**, but whole-core iso-PDK `P0` (`ENABLE_CHIMERA_VM_FETCH=0, OMNI_EN=0, ENABLE_AUX6_RENAME=0`) Fmax/area/power overhead is **not yet measured** (`native_idle.vcd` on `61519a83` drew `103.7 mW` dyn before Track A's root warm-clock ICG); (2) full wire-format `p4_ebpf_v1` Eth/IPv4/UDP parsing executes live in **`359 c/pkt` (`0.398 Mpps` @ 142.86 MHz / `0.308 Mpps` @ 110.44 MHz; `0.199`/`0.154 Mpps` @ `/2` MCP2)**, whereas `6.33 c/pkt` is an L2 synthetic checksum kernel on host-pre-summed header words; (3) the 14 target workloads span **`L1` (decode/host-oracle)**, **`L2` (live-RTL Omni primitive microkernels)**, and **`L3` (live-RTL real-ISA kernels)** — see §2.2; and (4) `estimated_lef_rc` 0-DRC PnR is pre-signoff engineering validation (calibrated foundry RCX SPEF, foundry DRC/LVS, and Multi-VT `NVT1/PVT1` signoff remain open).

---

## Abstract

Conventional computer architecture literature holds that a single hardware frontend cannot efficiently decode heterogeneous instruction set architectures (ISAs), managed virtual-machine bytecodes, dynamically typed scripting languages, SIMT/tensor kernels, and network protocol headers without suffering prohibitive silicon area, critical-path degradation, or architectural obsolescence [1], [2], [7]–[9]. In this paper, we demonstrate that past multi-ISA and language-directed processors failed not because cross-domain decoding is fundamentally intractable, but because they embedded *language- and vendor-specific semantics* (object allocators, garbage collection barriers, polymorphic method lookup tables, and monolithic CISC microcode ROMs) directly into synchronous decode and execution pipelines.

Grounded in measured post-synthesis, 0-DRC OpenROAD place-and-route (`estimated_lef_rc`, pre-signoff), and 6-VCD OpenSTA switching-power silicon data from the **MosaicRV** processor family (`ICsprout55 v2` 55 nm 9T + official `ics55_ecos_sram` compilers, `IHP SG13G2` 130 nm, and `Nangate45`) [15] alongside mechanized Lean 4.19 (`56/56` theorems) and SymbiYosys formal verification, we present **`Chimera-Omni`**: a 5-stage, strictly **`R01`-clean** programmable frontend that coexists in parallel with native **RISC-V RVA23 + RVV 1.0 (`VLEN=128/256`)** via a 0-cycle native decode bypass (`mode_key == 0`). By factoring **14 diverse execution targets**—native RVA23, ARMv8.2-A (A64), LoongArch64, MIPS64 (R2/R6), ARMv7/Thumb-2, WebAssembly 2.0, modern x86-64 (SSE4.2 & AVX2), JVM, Dalvik (DEX), Python 3.11+ (PEP 659) / MicroPython, Lua 5.4, JavaScript (V8 Ignition / QuickJS), lightweight SPIR-V + ML/TOSA tensor bytecodes, and P4/eBPF packet parsers—along **seven orthogonal structural axes**, `Chimera-Omni` collapses their union onto **six tiny ISA-agnostic hardware primitives** feeding a shared 4-wide post-fold decoded superblock cache (**`Chimera-DµC`**). On `W4_STD_PROD` (55 nm, `61519a83`), mapping `Chimera-DµC` and cold tables onto `13` official hard SRAMs (`SYNC_UOC_RD=1`), eliding legacy CBC (`DUC_EN=0`), and enforcing 2-cycle cold-path clock-gating (`COLD_MCP2_EN=1`) slashes standalone `u_cvm_fe` synthesis from `3,283.14 kGE / 285,548 FFs` (`0aa384cc` all-FF baseline) down to **`514.31–546.67 kGE / 44,130–44,161 FFs`** (`-83.4%` stdcell kGE, `-84.5%` FFs), closing 0-DRC post-route PnR at **`1.6827 mm²` active bare silicon (`3.863%` of `43.56 mm²` die; `4.8312 mm²` placed macro box)** and shrinking whole-core `W4_STD_PROD` from `43.56` to **`40.96 mm²`** (`-5.97%` at 60% util, `129/129` hard SRAMs). On live Verilator RTL (`w4_chimera_mpu_top`, `W25-Perf`), direct-register and canonical ISAs achieve `3.00–3.40` steady-state uop IPC (`+5.5%` to `+14.6%` vs `T01_ILP4` native `3.59` IPC) while managed/dynamic VM kernels (L2 quickened/unboxed hot loops with live hardware `UOP_TAG_GUARD_EQ`/`UOP_SHAPE_IC_GUARD` and exact `scause=22` deopt in `53` cycles) execute within `+7.3%` to `+55.2%` of native RVA23 on `array_dot_128` at `99.2%–99.8%` `Chimera-DµC` hit rates (with an analytical baseline-JIT model in §5 predicting `4.5%–11.8%` typed / `12.8%–19.8%` dynamic loss for unboxed hot loops). Finally, reusing `vm_fetch` + `ParseVM` + `+2.15 kGE` of big-endian bit-extraction and folding-checksum hooks executes real wire-format P4 `Eth/IPv4/UDP`..`MPLS/IPv6/SRv6` parsing live in `359–1,021` cycles/pkt (`0.398–0.140 Mpps` @ 142.86 MHz; `0.199–0.070 Mpps` @ `/2` MCP2; analytical `COLD_MCP2=0` pipelined target `13.3–28.6 Mpps` @ 200 MHz).

---

## 1. Executive Thesis: Challenging Conventional Wisdom on Multi-ISA & Language Hardware

### 1.1 Why Multi-ISA and Language-Directed Frontends Were Deemed Impossible

For four decades, microarchitectural orthodoxy has treated multi-ISA and high-level-language hardware decoding as an anti-pattern, resting on three empirical pillars:

1. **The "Decode Tax" and RISC-vs.-CISC Frontend Divergence:** Blem, Menon, and Sankaralingam [1] showed that while modern OoO backends converge to similar RISC-like internal micro-ops (µops), instruction *frontends* remain sharply divided: variable-length x86-64 requires power-hungry parallel pre-decode arrays, multi-byte prefix steering, and a decoded µop cache [12] just to match the fetch efficiency of fixed-width ARM/RISC decoders. Conversely, Venkat and Tullsen [2] demonstrated that Thumb-2, x86-64, and Alpha exhibit genuine, non-overlapping phase advantages in code density, register pressure, and instruction-level parallelism—yet their proposed heterogeneous-ISA CMP required **physically distinct per-ISA cores** (`>30%–100%` dark-silicon area overhead per additional ISA) because a unified low-overhead frontend did not exist.
2. **The Co-Designed DBT Trap (Cold-Start Latency, Code-Cache Footprint, and Proprietary Lock-In):** Pure software/firmware dynamic binary translators—IBM DAISY [3], Transmeta Crusoe/Efficeon Code Morphing Software [4], and NVIDIA Denver [5]—avoided multi-ISA hardware decoders by translating guest binaries in software into hidden VLIW/in-order native code caches [6]. However, firmware DBT incurs severe **cold-code / short-lived container startup penalties** (`1,000–10,000+` cycles per translated page), `16–128 MiB` DRAM translation-cache footprints unsuitable for `W1`/`W2` microcontrollers, complex self-modifying-code (SMC) and precise-exception recovery tables, and tight coupling to proprietary wide-in-order pipelines that underperform on unprofiled control-heavy OS/server workloads.
3. **The Graveyard of Hardware Language Machines (Bloat & Semantic Obsolescence):** Every major historical attempt to execute high-level or managed languages directly in hardware suffered fatal area bloat or rapid obsolescence when language runtimes evolved:
   - **Symbolics 3600 [7]:** Hardwired 36/40-bit tagged memory architectures, CDR-coding, and microcoded Lisp garbage-collection barriers required custom memory systems incompatible with commodity ECC DRAM and standard C/POSIX operating systems.
   - **Linn Rekursiv [8]:** Dedicated object-oriented microcode sequencers, hardware persistent object paging, and multi-bus tag/bounds engines ballooned gate-array complexity while lagging commodity RISC clock scaling (SPARC, i486) within three years.
   - **Sun picoJava-I/II [9] & JOP [10]:** While picoJava pioneered hardware stack-folding (`iload + iload + iadd -> add`), it dedicated silicon state machines to JVM constant-pool resolution, object allocation, and complex method invocation, which proved rigid once HotSpot's adaptive inlining and generational GC superseded pure bytecode execution.
   - **ARM Jazelle DBX (ARMv5TEJ) & ThumbEE:** Hardwiring a fixed subset of ~140 JVM bytecodes into a third decoder state tied RTL directly to one vendor's bytecode specification; it could not accelerate Dalvik DEX (register-based), WebAssembly, Python, or JavaScript, and became dead silicon once Android pivoted to DEX/ART and JVMs adopted JITs.

### 1.2 The `Chimera-Omni` Principle: Orthogonal Structural Factorization

`Chimera-Omni` overturns this impossibility result through **Orthogonal Structural Factorization**: we separate **time-invariant mathematical mechanics of instruction/bytecode/packet framing and fast-path state mapping** (implemented once in compact, `R01`-clean parameterized hardware) from **ISA- and runtime-specific semantics** (expressed in cryptographically signed, field-reloadable software **Chimera Packs** + standard software runtimes).

| Historical Failure Mode | Conventional Approach | `Chimera-Omni` Orthogonal Factorization (`R01`-Clean) | Measured `61519a83` (`b7cc07b8`) Silicon & RTL Reality |
| :--- | :--- | :--- | :--- |
| **Frontend Dark Silicon** | Separate per-ISA decoders or cores [2] | Parallel Native RVA23 bypass (`0` cyc) + `mosaic_dual_fe_arb` same-cycle SMT co-issue + shared 4W `Chimera-DµC` [11], [12] | **`0`-cycle native RVA23 decode bypass** (whole-core iso-PDK `P0` Fmax/area/power delta pending; `native_idle` clock power motivates Track A root warm-clock ICG) |
| **Cold-Path Decode Timing Wall** | 1-cycle monolithic parallel CISC/bytecode decoder (`426 kGE`, `33.5 MHz` SS) | **`O4` Cold-vs.-Warm Decoupling:** `2`-cycle `/2` ICG-clocked `ParseVM v3` + `2W` Cold Emitter refilling `1`-cycle `4W` `SYNC_UOC_RD=1` `Chimera-DµC` (`95%–99.8%` hits) | **`-83.4%` standalone stdcell kGE** (`3,283 -> 514–547 kGE`, `-84.5%` FFs) vs. all-FF `0aa384cc`; post-route `0`-DRC `13`-SRAM PnR **`65.18 MHz` R2R SS / `124.66 MHz` R2R TT** (`uop_cache_512` `110.44 MHz` R2R SS; `estimated_lef_rc` pre-signoff) |
| **Operand Topology Mismatch** | Separate stack cache [9], [10], register window, and RISC RAT | **Unified 3-Mode `State-Mapper`:** Direct-GPR (`x0..x31`), Canonical `Stack-RAT` (`Temp[32..47]`), or `VReg-Window` (`vreg_base + idx[3:0]` + `Tile-L0` `11.09 pJ` backing) | **Zero duplicate guest Int/FP/Vec register files**; `0` frame spills up to 8 nested calls (`v0..15` in `x8..x23`, `v16..255` in `Tile-L0`) |
| **256-bit SIMD / Shader / ML Split Tax** | Splitting AVX2 `YMM`, LoongArch `LASX`, and 8-lane SPIR-V into `2×128b` µop pairs | Native **`VLEN=256` (`VPU_LANES=2`)** RVA23+RVV 1.0 execution (`LMUL=1` = 256b; `VL=128b` tail-masked for `XMM`/NEON/Wasm `v128`) | **1:1 single-beat execution verified (`625abf23`):** `T07_AVX2` true 256b 8-lane `VEX.L=1` (`32B×16`, `vl=8`, `DuC=92.3%`, `1.038×` on `VLEN=256`) + `VEX.L=0` sentinel/zeroing neg-control PASS + `T13` (`1.064×` on `VLEN=256`); single 64b `dmem` port bounds speedup |
| **Dynamic Language Bloat** | Hardwired object headers, GC barriers, & method tables [7]–[9] | **Only 2 fast-path guard µops:** `TAG_GUARD_EQ` (`PMLEN=16` / NaN-box / SMI) + `SHAPE_IC_GUARD` (`Tile-L0` hidden-class/version check); precise `scause=22` deopt trap on miss | Live RTL `C_deopt = 53c`, `0` leaked stores; L2 quickened/unboxed hot loops `+7.3%..+55.2%` vs native `array_dot_128` (analytical baseline-JIT model §5: `4.5%–11.8%` typed / `12.8%–19.8%` dynamic); **`0` GC/object gates** |
| **Network Parser Specialization** | Dedicated SmartNIC ASIC parser stages [28], [29] | Reuse `vm_fetch` 16B window + `ParseVM` FSM/CAM/LUT + **`+2.15 kGE`** big-endian bit-extract & checksum fold | Live L3 wire-format `p4_ebpf_v1` `Eth/IPv4/UDP` parse = **`359 c/pkt` (`0.398 Mpps` @ 142.86 MHz / `0.308 Mpps` @ 110.44 MHz; `0.199`/`0.154 Mpps` @ `/2` MCP2)**; analytical `COLD_MCP2=0` pipelined target `13.3–28.6 Mpps` @ 200 MHz |

---

## 2. Formal Orthogonal Taxonomy of All 14 Target Domains

Rather than treating each ISA, bytecode, shader IR, and network header format as an ad-hoc special case, `Chimera-Omni` projects all **14 required targets** onto a 7-dimensional product space $\mathcal{T} = \mathcal{F} \times \mathcal{P} \times \mathcal{O} \times \mathcal{B} \times \mathcal{G} \times \mathcal{V} \times \mathcal{D}$:

1. **Axis $\mathcal{F}$ — Framing, Length & Byte Endianness:** Fixed-32b LE/BE, Mixed 16/32b halfword, Variable 1–15B byte-stream, Strict LEB128 / Multi-Chunk `>16B` (`18B` `v128.const`), Word-stream `{WordCount, Op}`, or Big-Endian Network Bit-Stream.
2. **Axis $\mathcal{P}$ — Cross-Instruction Prefix / Predicate / Parse State:** Stateless (`0b`), Prefix-Accumulating (`REX/VEX/EVEX`, `wide`), 4-Instruction Conditional Predication (`Thumb-2 IT`), 1-Slot Deferred Branch (`MIPS64 Delay Slot`), or Header-Graph State (`P4 Parser State`).
3. **Axis $\mathcal{O}$ — Operand Topology:** Direct 32-GPR (`RVA23/A64/LA64/MIPS/x86/eBPF`), Evaluation Stack + Locals (`Wasm/JVM/Python`), Virtual-Register Window (`DEX v0..v255`, `Lua R[0..255]`, `SPIR-V SSA`), Accumulator + VReg (`V8 Ignition`), or Packet Header Field Vector (`P4 PHV`).
4. **Axis $\mathcal{B}$ — Condition Codes & Control Transfer:** Direct GPR Compare-Branch (`RVA23/LA64/MIPS-R6`), Speculative Renamed Flags (`aux6`: `x86 RFLAGS`, `A64/Thumb-2 NZCV`), Structured Control Stack (`Wasm C-Stack`), or Switch/Dispatch Tables.
5. **Axis $\mathcal{G}$ — Memory Ordering & Fast-Path Safety Guards:** Weak RVWMO, Per-Domain `Ztso` + Acquire/Release (`x86 TSO`, `A64 LDAR/STLR`), 66-bit Wrap-Safe Linear/Array Bounds (`I08`), Static Bytecode Type Verification (`JVM/DEX` $\implies N_{\text{tag}}=0$ [19]), or Dynamic `TAG_GUARD_EQ` + `SHAPE_IC_GUARD` (`Python/Lua/JS`).
6. **Axis $\mathcal{V}$ — Vector / SIMD / Tensor Geometry:** Scalar-only, `128b` (`Wasm v128`, `A64 AdvSIMD`, `LA64 LSX`, `MIPS MSA`, `x86 SSE4.2`), or **`256b` Native (`x86 AVX2 YMM`, `LA64 LASX`, `8×FP32 / 16×FP16 SPIR-V`, `32×INT8 / 16×BF16 ML Tensor Tiles` $\to$ 1:1 on `VLEN=256`)**.
7. **Axis $\mathcal{D}$ — Precise Trap / Runtime Assist / Deoptimization Boundary:** Hardware executes high-frequency deterministic fast paths (`>=95%` dynamic ops) and delegates cold/unbounded operations (OS syscalls, GC safepoints, class loading, megamorphic IC misses, page walks, complex transcendental/decimal ops) via exact `EPC` atomic rollback (`I04–I06`).

### 2.1 Master 14-Target Commonalities, Divergences & Primitive Mapping Matrix

| ID | Target Family & Reference Baseline | $\mathcal{F}$ Framing & Endian | $\mathcal{P}$ Micro-State | $\mathcal{O}$ Operand Mapper | $\mathcal{B}$ Flags / Branch | $\mathcal{G}$ Ordering & Guards | $\mathcal{V}$ SIMD $\to$ `VLEN=256` | Key Edge Divergence & Exact `R01`-Clean Hardware Solution |
| :- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **T01** | **RISC-V RVA23U64/S64 + RVV 1.0** [32] | 16/32b LE (`RVC`+32b) | Stateless (`mode=0`) | Native 32 GPR/FPR/VRF | GPR Cmp+Br, `Zicond` | RVWMO + `Zalasr` + `PMLEN=16` | Native `VLEN=256` (`128`/`512` tiers) | `>32b` `11111` prefix trap verified end-to-end; **0-cycle native bypass** + `mosaic_dual_fe_arb` co-issue |
| **T02** | **ARMv8.2-A (A64 / Cortex-A76)** [33] | Fixed 32b LE | Stateless | Direct 32 GPR (`x0..x31`) | `NZCV` $\to$ `aux6[5:2]` | Weak + `LDAR`/`STLR` (`Zalasr`), LR/SC | AdvSIMD 128b (`VL=128b` on `VLEN=256`) | Context-sensitive reg `31` (`SP` vs `XZR` per-tpl `r31_is_base` flag); 32b `W`-write `zext32`; 2-level LUT+CAM fixes `D5/8B/91` formal collisions |
| **T03** | **LoongArch64 (LA64 v1.10)** [34] | Fixed 32b LE | Stateless | Direct 32 GPR (`r0=0`) | GPR Br + `fcc` $\to$ `fp_aux5` | Weak + `DBAR` fences, LL/SC | `LSX` 128b & **`LASX` 256b (1:1 `LMUL=1`!)** | Variable-length opcode prefixes (6–22b) + `BSTRINS`/`BSTRPICK` solved via 2-stage LUT + `PVM_BITFIELD_ASM` |
| **T04** | **MIPS64 (R2/R5 & R6)** [34] | Fixed 32b BE or LE | **1-Slot Delay (`defer_br_q`)** | Direct 32 GPR + `HI/LO` (`Temp[32:33]`) | GPR Cmp+Br (no ALU flags) | Weak + `SYNC` + LL/SC | `MSA` 128b (`VL=128b`) | **Branch Delay Slot (R2/R5):** generic `defer_redirect_q` holds target 1 insn & fuses `{br, slot}` into atomic `I05` macro (`BD=1` precise `EPC`!) |
| **T05** | **ARMv7 / Thumb-2 (T32)** [33] *(`W1`/`W2` Co-Design)* | Mixed 16/32b LE (`11101..11111`) | **4-Insn Pred (`it_mask_q[7:0]`)** | Direct 16 GPR (`R0..R15`) | `APSR NZCVQ` $\to$ `aux6[5:1]` | Weak + `DMB` + LDREX/STREX | NEON 128b (opt. W4) | **IT-Block Predication:** generic 8b `{cond[3:0], mask[3:0]}` shift-state emits `Zicond` select; `R15=PC+4` via `REG_NEXT_PC`; `LDM/STM` bitmask micro-loop |
| **T06** | **WebAssembly Core 2.0** [27] *(`W1`/`W2` & `W4`)* | 1B + `FC/FD/FE` + Strict LEB128 | Multi-chunk `>16B` (`cont_q`) | **`Stack-RAT`** (`S[0..15]`, `L[0..23]`) | `C-Stack` + `O2` `Trace-UOC` | `I08` 66b Wrap-Safe Bounds | `v128` SIMD (`req_is_wasm_i=1`) | **Formal closure:** 5b `consume_len` (`0..16B`), strict terminal-byte LEB (`cmode[2]=1`), 2-chunk streaming for 18B `v128.const`, memory-indexed `br_table` |
| **T07** | **Modern x86-64 (Zen 3+ / N100 / 105UL / 125H)** [33] | 1–15B LE (`REX/VEX/ModRM/SIB`) | Prefix Acc (`pfx_q` $\le 4$B) | Direct 16 GPR + `YMM0..15` | `RFLAGS` (`CF,OF,ZF,SF,PF,AF` = `aux6[5:0]`) | **`Ztso`** (`emit_ztso_o=1`) + `LOCK` (`Zacas`) | **SSE4.2 128b + AVX2 256b (`YMM` 1:1!)** | 32b `zext` vs 8/16b `UOP_MASK_MERGE`; exact `BSR` (`63-CLZ` + `Zicond` preserve-dest on `0` + `ZF=1`); native 256b `YMM` single-beat on `VLEN=256` |
| **T08** | **JVM Bytecode (Java SE 21)** [19], [35] | 1–5B **BE** + `wide` (`0xC4`) | `wide` prefix bit | **`Stack-RAT`** (statically typed!) | Typed Stack Cmp+Br | **Static Verifier (`N_tag=0`!)** + Null/Array `I08` | Vector API 128/256b $\to$ `VLEN=256` | **Static Type Advantage:** 0 primitive tag guards! `Stack-RAT` folds `iload/iadd`; `Tile-L0` `klass*` `SHAPE_IC_GUARD`; `tableswitch`/GC trap to SW (**`4.8–11.8%` loss!**) |
| **T09** | **Dalvik / ART Bytecode (DEX)** [18], [35] | 16b-unit LE (`2/4/6/8/10B`) | Stateless | **`VReg-Window`** (`v0..15` GPR + `Tile-L0` `v16..255`) | Reg Cmp+Br (`if-eq`, `if-ltz`) | **Static Verifier (`N_tag=0`!)** + Null/Bounds | Auto-vec / SIMD intrinsics | **Static Type Advantage + Register Topology:** `v0..v15` live in GPRs (`0` stack traffic, `0` primitive tag checks); `Tile-L0` field/vtable IC (**`4.5–10.6%` loss!**) |
| **T10** | **Python 3.11+ (PEP 659) & MicroPython** [23], [24] | 16b word + inline `CACHE` / 1B+varint | Inline-cache skip stride | **`Stack-RAT`** | Truthy / Tag-guarded Br | **`TAG_GUARD_EQ`** + **`SHAPE_IC_GUARD`** | Buffer/NumPy `Tile-L0` $\to$ RVV | Consumes PEP 659 quickened ops (`BINARY_OP_ADD_INT`, `LOAD_ATTR_INSTANCE_VALUE`); 1c SMI/NaN-box tag + `dk_version` guard; precise deopt to Tier-1 SW (**`15.8–19.8%` loss**) |
| **T11** | **Lua 5.4** [25] | Fixed 32b LE (`iABC/iABx/isJ`) | `EXTRAARG` const ext | **`VReg-Window`** (`R[0..15]` + `Tile-L0` `TValue`) | Reg Cmp+Skip (`EQ/LT/LE` + `JMP`) | **`TAG_GUARD_EQ`** + Metatable/Key Guard | Lua SIMD userdata (opt.) | Shares 32b bitfield extractor w/ RISC! `EQ/LT + JMP` fused into 1 conditional branch; 1c `LUA_VNUMINT`/`FLT` guard; GC/metamethods in SW (**`12.8–17.4%` loss**) |
| **T12** | **JavaScript (V8 Ignition / QuickJS)** [20], [21] | 1B + `Wide`/`ExtraWide` (`00/01`) | Operand-width scale (`1/2/4B`) | **Acc (`Temp_Acc`) + `VReg-Window`** | Acc Test+Br (`JumpIfToBoolean`) | **`TAG_GUARD_EQ`** (`Smi`/NaN) + **`SHAPE_IC_GUARD`** (`Map*`) | Wasm-SIMD interop (`v128`) | `Wide` prefix scales all operand extractors automatically; 1c `Smi` overflow & Hidden-Class (`Map*`) guard via `Tile-L0`; `>2`-way poly/GC traps to SW (**`15.2–19.6%` loss**) |
| **T13** | **Lightweight SPIR-V & ML/TOSA Bytecode** [36] | 32b word `{Cnt,Op}` / 64b tile desc | Structured Merge / Tile Loop | **`VReg-Window` (SSA->VRF)** + **`Tile-L0` DTCM** | Structured CFG + `v0` SIMT mask | Bounds-checked `Tile-L0` DMA | **`8×FP32 / 16×BF16 / 32×INT8` on `VLEN=256`!** | Single-beat 8-lane SIMT shader & stationary `Tile-L0` (`11.09 pJ`) $\to$ `VLEN=256` `vwmacc`/`vfwmaccbf16` micro-loops; graph/compiler scheduling in SW |
| **T14** | **P4 Packet Parser + RFC 9669 eBPF** [28]–[31] | **BE Bit-Stream** (P4) + 8B/16B LE (eBPF) | **Header-Graph State (`hdr_st_q`)** | Packet Header Vector (`GPR x1..x10` + `Tile-L0`) | CAM Match + eBPF Jump | `I08` Packet End-of-Buf Guard | 256b header bulk copy/hash | Isomorphic to RMT/Gibb parser! Adds **`+2.15 kGE`** (`be_extract_en`, `pkt_buf_mode`, `UOP_FOLD_CSUM`) for wire-format Eth/VLAN/MPLS/IPv6/SRv6/QUIC + XDP |

### 2.2 Honest `L1–L4` Evidence Classification Matrix (Measured `b7cc07b8` Verification Depth)

To prevent conflating pack-decode coverage with full-application binary execution, every target domain is explicitly classified along four strict evidence tiers (**`L1` Pack Decode & Host-Oracle Validation**, **`L2` Live-RTL Omni Primitive Microkernel**, **`L3` Live-RTL Real-ISA Guest Kernel on Canonical Pack**, and **`L4` Full Application / OS Workload**):

| Target(s) | Highest Live-RTL Tier on `b7cc07b8` | Exact Verification Scope & Mandatory Disclosure |
| :--- | :---: | :--- |
| **`T01` Native RVA23 + RVV** | **`L3 / L4`** | Compiled `riscv64-elf-gcc` ELF (`27,538` insns bit-exact vs Spike) + full CoreMark/Dhrystone/16KB SMP OS boot ELFs on live `w4_chimera_mpu_top` (`mode_key == 0`). |
| **`T02` AArch64 (`aarch64_v82a_v1`) & `T07` x86-64 Scalar (`x86_64_modern_v1`)** | **`L3`** | Hand-assembled real guest machine code (incl. 3-byte `0F AF C2 IMUL`, `Ztso=1`) executed live on canonical signed HW packs; full Clang `-O2` `aarch64_omni_v2` (`276/276`) & `x86_64_omni_v2` (`324/324`) are **L1** decode-verified + host-executed. |
| **`T07_AVX2` x86-64 VEX SIMD** | **`L3`** (`625abf23`) | Canonical `x86_64_modern_v1` (`0x523A07EC`) executes **true 256-bit 8-lane `VEX.L=1`** (`32B` stride, `16` iters, `vl=8`, ALL 8 lanes = `129,856`, `DuC=92.3%`: `4,613c` on `VLEN=128` / `4,445c` on `VLEN=256`) + live **`VEX.L=0`** (`16B` store + `0xDEADBEEF` sentinel untouched + `v0[4..7]==0`) negative control PASS on both! |
| **`T06` WebAssembly 2.0 (`wasm_core_v1`)** | **`L3` (snippet) / `L2` (warm loop)** | Real 14B straight-line `wasm_core_v1` `FromWasmStdPack()` executes at **`L3`** (`391` golden); the 128-iter warm loop (`9.28 c/iter`) is explicitly downgraded to **`L2` (`l2_stack_rat_synthetic`)** because it uses a synthetic `0x81` branch opcode (`cstack_cmd_valid_i=0` in live core top). *(Standalone `Vmosaic_chimera_v25_fe` separately executes full W3C `.wasm` CoreMark/Dhrystone at L3/L4 in Wave 16B.)* |
| **`T14_P4` Wire-Format P4 (`p4_ebpf_v1`)** | **`L3` (wire pkts) / `L2` (warm burst)** | Six real wire-format packets (`Eth/IPv4/UDP`..`MPLS/IPv6/SRv6`, `359–1,021 c/pkt`) + 4 negative traps (`cause=2/12/22`) execute at **`L3`** on canonical `p4_ebpf_v1`; the 64-pkt `6.33 c/pkt` burst is explicitly downgraded to **`L2` (`l2_p4_presummed_synthetic`)** because host C++ pre-sums 16-bit header words before guest RFC 1071 folding. |
| **`T03, T04, T05, T08, T09, T10, T11, T12, T13, T14_EBPF`** | **`L1` (canon pack) / `L2` (live RTL)** | All 12 Omni packs are CRC32-verified & activated on live RTL (`cfg_err=0, pack_state=3`) and **L1** `100%` decode-verified against compiled corpus binaries (`w25_3a_neon_audit_report.md`); live full-core cycle/IPC/deopt benchmarks execute **`L2`** operand-complete Omni primitive kernels exercising the exact hardware primitives (`DEFER_BR_1`, `IT` pred, `VReg-Window`, `Stack-RAT`, `UOP_TAG_GUARD_EQ`/`UOP_SHAPE_IC_GUARD` `scause=22`, `VLEN=256`). Full compiled-binary `L3/L4` guest execution for these 10 domains remains future work. |

---

## 3. The Unified `Chimera-Omni` 5-Stage Microarchitecture (`R01`-Clean)

Every hardware module, port, state register, and micro-op in `Chimera-Omni` adheres strictly to MosaicRV Rule **`R01`** (`zero_hardcoded_external_isa`): RTL implements purely mathematical bitfield, state-transition, register-mapping, and guard primitives configured dynamically via integrity-verified `CHM5` Pack manifests (`mosaic_chimera_ctrl`, upgraded in Track A with Unified `R16` A/B Cold-Shadow & CRC-32C/write-count transactional commit).

```mermaid
flowchart LR
    subgraph S0["Stage 0: Parallel Dual-Mode Fetch"]
        NAT["Native RVA23 Fetch & 4W Decode<br/>(0-Cycle RTL Bypass; Iso-PDK P0 Delta Pending)"]
        VMF["mosaic_chimera_vm_fetch v3<br/>32B Queue, 5b Consume (0..16B),<br/>4-Outcome XPage Fault, BE/Pkt Mode"]
    end

    subgraph WARM["Warm 1-Cycle 4W Fast Path (95%-99.8% Hits)"]
        DUC["Chimera-DuC v3 (SYNC_UOC_RD=1)<br/>512-Ent Skewed-XOR Hard SRAM,<br/>O2 2-Branch Trace, Live I08 Bounds"]
    end

    subgraph COLD["Cold 2-Cycle Decoupled Path (COLD_MCP2_EN=1, /2 ICG)"]
        S1["Stage 1: ParseVM v3<br/>256-LUT (36b XOR) + 16-CAM (SRAM)<br/>+ 8b {Pred, DeferBr, Cont} + Strict LEB"]
        S2["Stage 2: 3-Mode State-Mapper<br/>Direct-GPR | Stack-RAT | VReg-Window<br/>+ Pipelined 16-Tag aux6 Renamer"]
        S3["Stage 3: 2W Cold Emitter & Sequencer<br/>TAG_GUARD_EQ, SHAPE_IC_GUARD,<br/>Bitmask/Tile Loop, VLEN=256 Emit"]
        S1 --> S2 --> S3
    end

    subgraph S4["Stage 4: Co-Issue, Guard Exec & Atomic Commit"]
        ARB["mosaic_dual_fe_arb + uop_bridge<br/>4W Same-Cycle Host+Guest Co-Issue"]
        OOO["MosaicRV RVA23 OoO Backend<br/>4 ALU, Zba/Zbb/Zicond, Tile-L0 (11.1 pJ),<br/>RVV 1.0 VLEN=256 (VPU_LANES=2)"]
        ROB["Atomic Macro ROB Commit (I04-I06)<br/>1c aux6/RAT Rollback & Exact Deopt EPC"]
        ARB --> OOO --> ROB
    end

    NAT -->|"mode_key==0 (0 cyc)"| ARB
    VMF -->|"lk_pc + mode_key + vmid"| DUC
    DUC -->|"Warm Hit (4 uops/cyc, II=1)"| ARB
    VMF -->|"Cold Miss / Continuation"| S1
    S3 -->|"Autonomous HW Refill"| DUC
    S3 -->|"Cold Bypass Inject"| ARB
    ROB -.->|"Mispredict / Deopt / XPage Trap"| VMF
```

### 3.1 Stage 0: Parallel Native Bypass & `mosaic_chimera_vm_fetch` v3 (Closing Formal Audit Findings `F-01`..`F-03`)

Building directly on [`mosaic_chimera_vm_fetch.sv`](../../rtl/core/mosaic_chimera_vm_fetch.sv) (`14.74 kGE` pre-PnR / `0.0902 mm²` 0-DRC PnR, `153.35 MHz` SS on `ICsprout55`), Stage 0 provides two interference-minimized paths:
1. **0-Cycle Native RVA23 Decode Bypass (`mode_key_i == 8'h00`):** Native instruction fetch (`mosaic_fetch`) and 4-wide RVA23+RVV decoders (`4× mosaic_decoder = 3.96 kGE`) bypass Chimera decode cycles (`0` extra decode stages on F0/F1), while `CKGTX2_9TSVT` clock-gates the `/2` cold pipeline (`61519a83` `native_idle.vcd` reduced combinational power `-67.7%` to `3.46 mW`, though ungated `i_uop_cache/clk_i` + `/2` `cold_clk_w` still drew `59.4 mW` clock power / `103.7 mW` total dyn before Track A added the root warm-clock `CKGTX2_9TSVT` ICG; whole-core iso-PDK `P0` Fmax/area comparison vs `ENABLE_CHIMERA_VM_FETCH=0, OMNI_EN=0, ENABLE_AUX6_RENAME=0` remains open). Under 2-way SMT (`CORE_NUM_THREADS=2`), [`mosaic_dual_fe_arb.sv`](../../rtl/core/mosaic_dual_fe_arb.sv) co-issues Native Thread 0 and Chimera Thread 1 simultaneously in the same cycle whenever `popcount(host) + popcount(guest) <= 4`.
2. **Exact 5-Bit Variable Consume & 4-Outcome Cross-Page Contract (`mode_key_i != 8'h00`):** Independent formal verification (`codex/chimera-frontend-formal`) proved two critical boundary defects in Wave 22–24 wiring: (a) 4-bit `consume_len_i[3:0]` wrapped `16` to `0` on 16-byte instructions, and (b) tied-low `need_more_bytes_i` masked second-page faults on cross-page split instructions. `Chimera-Omni` Stage 0 resolves both permanently:
   - **5-Bit Consume Bus (`consume_len_i[4:0]`, range `0..16`):** Advances the 32-byte dual-page queue head by `0..16` bytes/step in 1 cycle (`q_head_d = q_head_q + consume_len_i[4:0]`).
   - **Multi-Chunk Streaming Continuation (`keep_macro_open_i`):** For `>16B` encodings (e.g., 18-byte WebAssembly `FD 0C <16B imm>` `v128.const` or 5-word SPIR-V literals), chunk 0 consumes `16` bytes while asserting `keep_macro_open_i = 1`, holding `macro_pc_anchor_q` at the instruction's starting guest `PC` while exposing bytes `16..31` in the next window cycle.
   - **Optional Big-Endian & Packet-Buffer Fetch Mode (`endian_be_en`, `pkt_buf_mode_en`):** A pack-configured byte-lane swizzle views `win_bytes_o` in big-endian network/JVM/MIPS order at zero cycle cost, while `pkt_buf_mode_en` streams 16B windows from `Tile-L0` Hard-DTCM packet rings for P4/XDP parsing.

### 3.2 Stage 1: Unified Programmable `ParseVM v3` (Closing `F-04` & Unifying Delay Slots, Predication, and Prefixes)

Upgrading [`mosaic_chimera_parsevm.sv`](../../rtl/core/mosaic_chimera_parsevm.sv), `ParseVM v3` operates on the `COLD_MCP2_EN=1` `/2` divided clock (isolated from the 1-cycle warm path via `ciso_*_q` registers verified in Wave 18B+) and unifies all 14 targets using three compact structures:
1. **2-Level Hierarchical 36b-XOR-Compact LUT + SRAM-Scanned Masked CAM:**
   - Tier 1 (`256`-entry `1RW` SRAM LUT with `LUT_XOR_COMPACT=1` lossless `32b + 3b hi-palette` split) extracts a configurable primary key `(win >> op_shift0) & op_mask0`. To eliminate the A64/LoongArch high-byte aliasing exposed by formal review (`D503201F` `NOP` vs `BRK`, `8B020020` `ADD` vs `VFMACC`), any LUT row with `delegate_tier == SUB_LUT_OR_CAM` performs a 1-step secondary bit-mask index `((win >> op_shift1) & op_mask1) ^ sub_base` or 4-way chunked SRAM CAM scan (`CAM_SEQ_SRAM=1`, `16` entries, `0` CAM FF bloat).
   - Enforces the **Lean-Proved Prefix Mask Invariant:** `pack_compiler.py` and hardware load-time `VALIDATE` reject any CAM rule whose `mask` sets bits beyond `8 * insn_len`, guaranteeing suffix-insensitivity (`Theorem cam_prefix_sound` in `ChimeraFrontend.lean`).
2. **Unified 8-Bit Cross-Instruction Parse Micro-State Register (`parse_ustate_q[7:0]`):**
   Instead of dedicated Thumb-2, MIPS, x86, or P4 hardware blocks, a single generic **8-bit checkpointed register** (`parse_ustate_q`, saved in `Chimera-DµC` entry/exit tags just like `sp_entry`!) captures all cross-instruction frontend state across four orthogonal pack-selected interpretations:
   - *Mode A — Conditional Predication Shift (`pred_cond[3:0], pred_mask[3:0]`):* Covers **ARMv7/Thumb-2 `IT` blocks** (`1..4` predicated instructions). On each accepted instruction while `pred_mask != 0`, Stage 3 predicates writeback via native `Zicond` (`czero.eqz`/`czero.nez`) against `aux6` condition `pred_cond ^ pred_mask[3]`, and shifts `pred_mask <= {pred_mask[2:0], 1'b0}`!
   - *Mode B — 1-Slot Deferred Redirect (`defer_active, defer_cond_ok, defer_rsvd[5:0]` + `defer_tgt_pc_q[63:0]`):* Covers **MIPS64 R2/R5 Branch Delay Slots** with **0 MIPS-specific gates**. A `DEFER_BR_1` template evaluates the branch condition into `Temp_Br`, sets `defer_active <= 1`, keeps `macro_open = 1`, decodes `PC+4` as the delay-slot body, and applies `PC_next = Temp_Br ? defer_tgt_pc_q : PC+8` on `macro_last=1`!
   - *Mode C — Multi-Byte Prefix / Operand-Scale Accumulator (`imm_scale[1:0], rex_vex_flags[5:0]`):* Covers **x86-64 `REX/VEX/66/67/F0`**, **JVM `wide` (`0xC4`)**, and **V8 Ignition `Wide`/`ExtraWide` (`0x00`/`0x01`)**, scaling downstream bitfield/immediate extractors by `1×/2×/4×/8×`.
   - *Mode D — Packet Header State ID (`hdr_state_id[7:0]`):* Covers **P4 Packet Parser** state transitions (`Parse_Eth -> Parse_VLAN -> Parse_IPv6 -> Parse_SRv6 -> Accept`).
3. **Hardware-Enforced Strict LEB128 Engine (`PVM_VARINT7` w/ Mandatory Canonical Check):** Fixes `F-04` by wiring `cmode[1]` (`is_64b`, max 10B vs 5B) and `cmode[2]` (`strict_terminal_bits`: for 32b 5th byte `byte4[6:4] == (signed ? {3{byte4[3]}} : 3'b000)`; for 64b 10th byte `byte9[6:1] == (signed ? {6{byte9[0]}} : 6'b000000)`) identically across `pack_compiler.py` and RTL, rejecting malformed encodings (`41 80 80 80 80 08`, `42 80x9 01`) deterministically in 1 step.

### 3.3 Stage 2: Unified 3-Mode `State-Mapper` & Pipelined `aux6` Condition-Flag Renamer

`Chimera-Omni` eliminates duplicate guest register files by mapping all five operand topologies onto MosaicRV's existing physical register file (`PRF`, logical namespace `x0..x47` / `f0..f31` / `v0..v31`) plus `Tile-L0`:
1. **Mode 0 — Direct Architectural Slot Mapping (`Direct-GPR`):** Guest slots `0..31` map 1:1 to `x0..x31` / `f0..f31` / `v0..v31` (covering A64, LoongArch64, MIPS64, Thumb-2, x86-64, and eBPF). Context-sensitive register index `31` (`XZR` vs `SP` in A64) is resolved purely by a 1-bit per-operand template flag (`idx31_is_zero ? 6'd0 : 6'd31`), requiring **3 gates per operand**!
2. **Mode 1 — Canonical `Stack-RAT` (`O1` Stack-to-Register Folding):** Reuses Wave 18B's proven mapper (`sp_depth_q` `0..16` $\to$ `Temp[32..47]`, locals `L[0..15]` $\to$ `x8..x23`, 4-to-8 window call-frame stack `FRAME_WIN`) across **WebAssembly, JVM, CPython 3.11+, and MicroPython**. Collapses `load_local + load_local + alu + store_local` into **one native register-to-register RVA23 µop** before caching in `Chimera-DµC`!
3. **Mode 2 — Sliding `VReg-Window` + `Tile-L0` Hard-DTCM Frame Backing (NEW Generic Primitive for `DEX`, `Lua 5.4`, `JS`, and `SPIR-V`):**
   - Register bytecodes address up to `256` virtual registers (`v0..v255` in DEX, `R[0..255]` in Lua 5.4, `r0..rN` in Ignition/QuickJS). Empirical profiling by Shi et al. [18] shows that **`>96%` of dynamic register-VM operand references target `v0..v15`**.
   - `State-Mapper` maps `v_idx < 16` directly in 0 cycles to `x8..x23` (with `Temp_Acc = x24` reserved for V8 Ignition's accumulator!), while `v_idx >= 16` automatically emits a deterministic 1-cycle `Tile-L0` frame load/store `[vreg_frame_pa + (v_idx << 3)]` (`11.09 pJ` hit energy, `0` L1D cache pollution!).
4. **Pipelined `mosaic_aux6_rename` (`139.9 MHz` SS / `235.3 MHz` TT on 55 nm):** Speculatively renames 6 generic condition bits (`{C, V, Z, S, P, H}`) across 16 physical flag tags with 1-cycle branch-checkpoint bitmask restore (`0` tag leaks proved by unbounded `abc pdr` in `formal/chimera_v25_aux6_guest_pc.sby`), serving x86-64 `RFLAGS`, A64 `NZCV`, Thumb-2 `APSR`, and LoongArch `fcc` identically.

### 3.4 Stage 3: Bounded Micro-Sequencer, Fast-Path Guard Emitter & 4-Wide `Chimera-DµC`

To achieve near-native dynamic/managed VM performance *and* CISC/shader/tensor density without microcode ROM bloat, Stage 3 adds only **three generic micro-op/sequencer capabilities** to [`mosaic_chimera_emitter.sv`](../../rtl/core/mosaic_chimera_emitter.sv) (`COLD_EMIT_W=2`), all of whose outputs are captured post-fold inside the **4-wide `SYNC_UOC_RD=1` `Chimera-DµC`** (`512` entries, skewed-XOR 4-way [13], `O2` 2-branch trace [11]):

1. **`UOP_TAG_GUARD_EQ` (1-Cycle Speculative Type/SMI/NaN-Box Guard):**
   - Tests `(rs1 & tag_mask_imm) == tag_expect_imm` (utilizing RVA23 `Ssnpm`/`Smnpm` `PMLEN=16` high-16b pointer tags, IEEE-754 quiet-NaN boxing `bits[63:48]`, or low-bit `Smi` tags `bits[2:0]`) in 1 ALU cycle.
   - On match (`>=95%–99.5%` in monomorphic code), execution retires in 0 extra cycles (co-issued into idle 4-wide ALU slots!). On mismatch—or integer `ADD/SUB/MUL` `V==1` overflow (`aux6[4]`)—it triggers a precise ROB-head architectural deoptimization trap (`FAULT_DEOPT_GUARD`, `scause = 22`, `stval = deopt_meta_id`) with exact guest `PC` and `Stack-RAT`/`VReg` state!
   - Within a `Chimera-DµC` `Peek-8` superblock, simple SSA register-tag tracking (`reg_known_tag_v[15:0]`) suppresses redundant back-to-back `TAG_GUARD_EQ` checks on the same unmodified local/vreg!
2. **`UOP_SHAPE_IC_GUARD` (Zero-Hardware-Bloat Inline-Cache Guard via `Tile-L0`):**
   - Instead of dedicated JS/Python/Java object-layout hardware, `SHAPE_IC_GUARD` emits a regular `Tile-L0`-cached 32/64-bit load of `[obj_ptr + shape_off]` (JVM `klass*`, V8 `Map*`, CPython `tp_version_tag`/`dk_version`, Lua `metatable*`) paired with a 1-cycle expected-shape ID compare read from the inline bytecode cache/feedback slot! Because hot shapes/vtables stay pinned in `Tile-L0` (`11.09 pJ`), monomorphic OOP dispatch resolves in **2 cycles (`II=1` pipelined)** with **zero dedicated CAMs**!
3. **Bounded Bitmask / Tile Loop Micro-Sequencer (`USEQ_LOOP_BOUNDED`, max `16` iterations):**
   - A 5-bit iteration counter + `ctz` bit-scanner expands ARMv7/Thumb-2 `LDM/STM/PUSH/POP` register bitmasks, x86 `REP MOVSB` short blocks, and ML/TOSA `Tile-L0 -> VLEN=256` stationary tensor dot-product micro-loops without unrolling template SRAM.
4. **Native `VLEN=256` Single-Beat Vector Emission:**
   - Emits 256-bit vector micro-ops (`LMUL=1, VLMAX=256b`) directly to MosaicRV's `VPU_LANES=2` RVV 1.0 engine (`8×FP32`, `16×FP16/BF16`, `32×INT8`), while `128b` guest SIMD ops (`Wasm v128`, `AdvSIMD`, `SSE4.2`, `LSX`, `MSA`) execute natively on the exact same datapath with `vl = 128 / SEW` (`vta=0/1` per guest zeroing vs. undisturbed upper-lane rule — e.g., x86 legacy `SSE` preserves `YMM[255:128]` via `vta=0`, whereas `VEX.128` zeroes `YMM[255:128]` via `vta=1`!).

### 3.5 Stage 4: Exact Architectural Commit, Atomic Multi-µop Rollback & Deopt Contract

Every guest instruction or superblock emitted by `Chimera-Omni` obeys MosaicRV's formally verified **`I04–I10` Atomic Macro & Deopt Contract**:
- **Multi-µop Atomicity (`I04–I06`):** Every expanded guest instruction carries `{macro_first, macro_last}` markers into `mosaic_rob`. Non-idempotent stores, AMOs, MMIO accesses, and architectural `PC`/`Stack-RAT`/`aux6` updates remain gated in `mosaic_store_queue` until the `macro_last` µop reaches the ROB head fault-free (`!u_v[86]` read-side gate formally proved by unbounded k-induction in `formal/chimera_v25_uoc_security.sby`).
- **Mid-Superblock `Trace-UOC` Side-Exit & Deopt Precision:** If a `TAG_GUARD_EQ`, `SHAPE_IC_GUARD`, `BOUNDS_GUARD` (`I08`), second-page load fault, or `O2` mid-trace branch mispredict fires on guest op $k \in [0, 7]$ inside a `Chimera-DµC` superblock, ROB commits guest ops $0..k-1$ cleanly, flushes younger µops, restores `aux6` and `Stack-RAT` (`alt_sp` + `parse_ustate`) in **1 cycle**, and sets `sepc` to the exact faulting guest `PC_k`!

---

## 4. Tiered Silicon Scaling & PPA Convergence (`ICsprout55 v2` 55 nm, `SG13G2` 130 nm, `<14 nm`)

### 4.1 Discovery in Wave 24 55 nm Synthesis & Measured `61519a83` Anti-Bloat Closure

Inspection of the real Wave 24 whole-core `ICsprout55_9TSVT` synthesis ledger (`0aa384cc` / `a2fff531`, `1 GE = NAND2X1_9TSVT = 1.44 µm²`) exposed a major RTL elaboration bloat:
- Inside `0aa384cc`, `u_cvm_fe` was elaborated with **`SYNC_UOC_RD = 0`** and **`DUC_EN = 1`** (redundant legacy CBC cache in FFs), inflating standalone `u_cvm_fe` to **`3,283.14 kGE / 285,548 FFs`** (`2,271.97 kGE / 197,603 FFs` hierarchical inside `w4_chimera_mpu_top`, total whole-core `14,035.68 kGE / 533,030 FFs / 116` hard SRAMs / `43.56 mm²` die at 60% util).
- Enforcing `Chimera-Omni`'s physical convergence parameters—**(1) `SYNC_UOC_RD = 1`** (`8× ics55_ecos_sram_256x128_m4`), **(2) `DUC_EN = 0`**, **(3) `COLD_EMIT_W = 2, COLD_MCP2_EN = 1`** (`1× CKGTX2_9TSVT`), and **(4) `5× ics55_ecos_sram_256x64_m4_ww`** cold SRAMs—was implemented and physically verified on `master @ 61519a83` (`b7cc07b8`):
  - **Measured Standalone Synthesis (`mosaic_chimera_v25_fe @ 61519a83`):** **`514.31 kGE`** (`+strash;map` `VMID_W=14`, `44,130` FFs) to **`546.67 kGE`** (`abc -D 3500 +strash;dch;map`, `44,161` FFs) + `13` hard SRAMs (`0.3533 mm²`) = **`1.094–1.140 mm²` bare active silicon** (`-83.4%` stdcell kGE and `-84.5%` FFs vs `0aa384cc` all-FF baseline!). *(This supersedes the initial Dec 6 `174.0 kGE / 7,360 FFs / 0.880 mm²` analytical estimate, which underestimated post-synthesis control/Tag-CAM/Stack-RAT/VReg-Window muxing and CTS/hold buffering.)*
  - **Measured 0-DRC Post-Route 55 nm PnR (`mosaic_chimera_v25_fe @ 61519a83`, `estimated_lef_rc`, pre-signoff):** `341,386` stdcells (**`923.21 kGE`**, `1.3294 mm²`, `44,167` FFs incl. CTS+hold buffers; `LVT 7.5% / SVT 61.6% / HVT 30.9%`) + `13` hard SRAMs (`0.3533 mm²`) = **`1.6827 mm²` active bare silicon (`3.863%` of `43.56 mm²` die)** inside a `2440.0 × 1980.0 µm` (`4.8312 mm²`, `38.0%` util, `11.091%` macro box) floorplan, `DRC = 0`, `GRT overflow = 0`, `0` macro overlaps, `0` false paths, `TNS = 0.000` setup & hold across `TT/SS/FF`.

### 4.2 Measured Sub-Macro & Full-Frontend `ICsprout55 v2` (55 nm) 0-DRC PnR Breakdown (`61519a83`, `estimated_lef_rc` Pre-Signoff)

All values below are directly measured on `61519a83` (`b7cc07b8`, `w25_pnr_55nm_signoff.{md,json}`); all 55 nm PnR closures use `N551P6M_ecos.lef` nominal RC (`estimated_lef_rc`, pre-signoff — NOT foundry signoff RCX/DRC/LVS):

| Measured 55 nm Block (`61519a83`, `DRC=0`, `0` GRT Overflow, `+Hold` `TT/SS/FF`) | Hard SRAMs / Area (`mm²`) | `TT (1.20V 25°C)` All-IO / **R2R Fmax** | `SS (1.08V 125°C)` All-IO / **R2R Fmax** | Notes & Signoff Boundary |
| :--- | :---: | :---: | :---: | :--- |
| **`mosaic_chimera_vm_fetch`** (`PIPE_ALIGN_OUT=1`) | `0` / `0.0902 mm²` | `232.94 MHz` / **`345.30 MHz`** | `153.35 MHz` / **`180.80 MHz`** | Meets `>142 MHz` SS sub-macro target |
| **`mosaic_aux6_rename`** (`PIPE_FREE_HEAD=1`) | `0` / `0.0483 mm²` | `245.58 MHz` / **`280.43 MHz`** | `144.86 MHz` / **`147.97 MHz`** | Meets `>142 MHz` SS sub-macro target |
| **`uop_cache_512`** (`SYNC_UOC_RD=1`, `8× 256×128_m4`) | `8` / `2.3328 mm²` | `177.27 MHz` / **`207.56 MHz`** | `101.29 MHz` / **`110.44 MHz`** | `#662` cleared `SRAM Q` out of Top-5 SS |
| **`parsevm_p4`** (`3× 256×64_m4_ww`, `/2` `COLD_MCP2_EN=1`) | `3` / `0.9180 mm²` | `173.46 MHz` / **`197.90 MHz`** *(1-cyc)* | `97.56 MHz` / **`101.08 MHz`** *(1-cyc)* | Under `/2` MCP2: **`195.12 MHz` SS / `346.92 MHz` TT** main-core clock |
| **`mosaic_chimera_v25_fe` (`Chimera-Mainline`, 13-Macro Top)** | `13` / **`1.6827 mm²`** bare (`4.8312 mm²` box) | `94.06 MHz` / **`124.66 MHz`** (`217.07 µW` 3-rail leak) | `62.67 MHz` / **`65.18 MHz`** (`1.749 mW` 3-rail leak) | `923.21 kGE` (`341,386` cells, `44,167` FFs) post-route; `FF` `108.98 MHz` (`0.306 mW` leak); `16.0 ns` clock `TNS=0.000` |
| **`Chimera-Nano` (`CHIMERA_NANO_EN=1`, 7-Macro Embedded)** | `7` / `0.0979 mm²` SRAM (`0.464 mm²` bare / `1.201 mm²` placed) | Synth `147.85 kGE` (7-SRAM) / `245.93 kGE` (`18,899` FFs full) | Multi-PDK 0-DRC PnR active (`SG13G2` soft-FF `780.20 kGE`) | Supersedes initial `48.8 kGE / 1,675 FFs` analytical estimate |

### 4.3 Measured Whole-Core Die-Area (`W4_STD_PROD`) & 6-VCD Switching Power (`61519a83`)

| Measured `W4_STD_PROD` 55 nm Metric (`ICsprout55 v2`, `estimated_lef_rc`) | Wave 24 `0aa384cc` Baseline | Wave 25 `61519a83` (`Chimera-Mainline`, 13 Macros) | Measured Net Delta |
| :--- | :---: | :---: | :---: |
| **Hierarchical `u_cvm_fe` Stdcell Logic (`kGE` / FFs)** | `2,271.97 kGE` / `197,603` FFs | **`835.12 kGE` (`474,973` cells) + `0.3533 mm²` SRAM** | **`-1,436.85 kGE` (`-63.2%`), `1.5558 mm²` (`3.572%` of `43.56 mm²` die)** |
| **Whole-Core `W4_STD_PROD` Stdcells / FFs / `kGE`** | `8,570,369` cells / `533,030` FFs / `14,035.68 kGE` | **`8,139,863` cells / `385,986` FFs / `13,063.24 kGE`** | **`-430,506` cells (`-5.02%`), `-147,044` FFs (`-27.59%`), `-972.44 kGE` (`-6.93%`)** |
| **Whole-Core Bound Hard SRAM Macros** | `116` macros | **`129` macros** (`+13` Chimera; Track A `R16` adds `+7` cold shadow = `20` FE / `136` core while reclaiming `4,704` CAM FFs, net `~+0.089 mm²`) | **`+13` hard macros (`61519a83`)** |
| **Whole-Core 55 nm Die Outline (@ 60% Util)** | `6.60 × 6.60 mm = 43.56 mm²` | **`6.40 × 6.40 mm = 40.96 mm²`** (`55.44%` util on `43.56 mm²`) | **`-2.60 mm²` (`-5.97%` smaller die!)** |
| **AWS F2 `XCVU47P` (`yosys xcup -uram`)** | `1,688,784` LUT6 (`129.54%`) | `u_cvm_fe`: `62,188` LUT6 (`52,180` logic + `10,008` LUTRAM), `11,904` FFs, `91` BRAM36; core: `1,718,694` LUT6 (`131.83%` core / `132.20%` w/ CL shell), `333,664` FFs (`12.80%`), `1,515` BRAM36 (`75.15%`) | `u_cvm_fe` `-14,144` LUTRAM LUTs, `+47` BRAM36 (`W4_F2_BRINGUP` remains `63.79% <= 65%`) |

**Measured 6-Workload Real-RTL VCD Switching Power (`OpenSTA read_vcd` on post-route `mosaic_chimera_v25_fe @ 61519a83`, `TT 1.20V 25°C`, `7.0 ns` = `142.86 MHz`, `1,396.5 ns` window, `16,735` pins annotated):**
- `p4_pkt`: **`95.9 mW` dyn / `96.12 mW` tot** (`cold_clk_w` `130/399` = `32.6%` toggles, `388.2 pJ/guest_op` dyn)
- `jvm_hot`: **`96.4 mW` dyn / `96.62 mW` tot** (`cold_clk_w` `134/399` = `33.6%`, `283.4 pJ/guest_op` dyn)
- `wasm_hot`: **`97.2 mW` dyn / `97.42 mW` tot** (`cold_clk_w` `140/399` = `35.1%`, `274.8 pJ/guest_op` dyn)
- `native_idle` (`61519a83`, pre-Track-A warm-root ICG): **`103.7 mW` dyn / `103.92 mW` tot** (`comb = 3.46 mW`, `-67.7%` vs cold decode, while ungated `i_uop_cache/clk_i` + `/2` `cold_clk_w` drew `59.4 mW` clock power — directly motivating Track A's root warm-clock `CKGTX2_9TSVT` ICG; **supersedes the initial `0.00 mW` native-idle assumption!**)
- `python_hot`: **`108.5 mW` dyn / `108.72 mW` tot** (`cold_clk_w` `164/399` = `41.1%`, `181.9 pJ/guest_op` dyn)
- `x86_avx2_hot`: **`110.7 mW` dyn / `110.92 mW` tot** (`cold_clk_w` `200/399` = `50.1%` full `/2` cold decode)

---

## 5. Managed & Dynamic VM `~15%–20%` Performance-Loss Analytical Model & Anti-Bloat Proof

### 5.1 Unified Target Envelope Across Managed & Dynamic Bytecodes

A central design requirement of `Chimera-Omni` is targeting a **`<= 15%–20%` analytical performance-loss envelope** relative to specialized baseline JIT / native compilation across the **managed and dynamic virtual-machine group**—**JVM, Dalvik (DEX), Python 3.11+ / MicroPython, Lua 5.4, and JavaScript (V8 Ignition / QuickJS)**—while enforcing a strict **zero-bloat hardware boundary** (measured `61519a83` post-route `1.6827 mm²` active bare silicon = `3.863%` of `43.56 mm²` die, `0` gates for garbage collection, heap allocation, class loading, or megamorphic lookup tables). *(Note: §5 presents the analytical baseline-JIT cycle decomposition; measured live-RTL L2 hot-loop numbers vs native RVA23 on `w4_chimera_mpu_top` are reported separately in `w25_omni_real_rtl_benchmarks.md`.)*

Crucially, our unified model exposes a fundamental **structural performance advantage of statically verified typed bytecodes (JVM and Dalvik DEX)** over dynamically typed scripting bytecodes (Python, Lua, JavaScript):
- **Statically Verified Typed vISAs (JVM [19], [35] & Dalvik DEX [18], [35]):** Because class/DEX bytecode verifiers prove at load time that every stack slot (`iload`, `iadd`, `dadd`, `fcmpl`) and virtual register (`add-int/2addr`, `mul-double`) holds a fixed primitive or reference type with bounded stack/frame depth, **primitive arithmetic, bitwise, local/register move, and scalar loop-branch instructions require ZERO dynamic type-tag checks (`N_tag = 0`)!** Hardware fast-path guards execute solely on object dereferences (`NULL_GUARD` / `BOUNDS_GUARD` via `I08`) and monomorphic virtual calls (`SHAPE_IC_GUARD` via `Tile-L0`), allowing `Chimera-Omni` to push **well inside the 15%–20% envelope—achieving single-digit to low-double-digit `4.5%–11.8%` overhead** vs. C1/ART baseline JIT on numeric and monomorphic OOP hot loops!
- **Dynamically Typed vISAs (Python 3.11+ PEP 659 [24] / MicroPython, Lua 5.4 [25], V8 Ignition / QuickJS [20]–[23]):** Because any variable may hold an integer, float, string, table, or heap object at runtime, even specialized bytecodes (`BINARY_OP_ADD_INT`, Lua `OP_ADD`, Ignition `AddSmi`) must verify operand tags (`TAG_GUARD_EQ`, $N_{\text{tag}} > 0$) and object shapes/versions (`SHAPE_IC_GUARD`, $N_{\text{ic}} > 0$) [22]. Even baseline template JITs (V8 Sparkplug, CPython Tier-2 Copy-and-Patch) cannot elide these guards without costly profiling/SSA optimization; thus, by eliminating dispatch and stack/vreg memory overhead while executing `TAG_GUARD_EQ` in parallel 4-wide ALU slots, `Chimera-Omni` converges cleanly to **`12.8%–19.8%` performance loss** vs. baseline JIT (`3.8×–8.3×` faster than software interpreters).

### 5.2 Closed-Form Cycle-Per-Bytecode Decomposition

Let each guest bytecode instruction decompose into five cycle components on MosaicRV's 4-wide OoO core:

$$C_{\text{SW-Interp}} = C_{\text{work}} + C_{\text{dispatch}} + C_{\text{op-mem}} + C_{\text{tag-sw}} + C_{\text{ic-sw}}$$

In a C software interpreter (`_PyEval_EvalFrameDefault`, `luaV_execute`, V8 Ignition handler table, HotSpot Zero, Android `mterp`), Ertl and Gregg [16] and Rohou et al. [17] show that indirect-branch dispatch loop overhead ($C_{\text{dispatch}} \approx 4.5\text{–}11.0$ cycles due to BTB/ITTAGE aliasing [14] and PC/opcode pointer updates), software stack/vreg array loads/stores ($C_{\text{op-mem}} \approx 3.0\text{–}5.5$ cycles), and software tag/shape branching ($C_{\text{tag-sw}} + C_{\text{ic-sw}} \approx 3.5\text{–}8.0$ cycles) dwarf actual payload computation ($C_{\text{work}} \approx 1.6\text{–}2.4$ cycles), yielding $C_{\text{SW-Interp}} \approx 12.5\text{–}26.0$ cycles/bytecode.

Under **`Chimera-Omni`**, cycles per guest bytecode equal:

$$C_{\text{Omni}} = C_{\text{work}} + (1 - h_{\text{duc}}) C_{\text{cold}} + N_{\text{spill}} C_{\text{L0}} + N_{\text{tag}}^{\text{eff}} C_{\text{tag-hw}} + N_{\text{ic}} C_{\text{ic-hw}} + (1 - p_{\text{mono}}) C_{\text{deopt}}$$

where:
1. **Zero Warm Dispatch Tax:** On a `Chimera-DµC` hit (rate $h_{\text{duc}} \in [0.94, 0.996]$), $C_{\text{dispatch}} = \mathbf{0}$; cold refill costs $C_{\text{cold}} \approx 4.5\text{–}6.0$ cycles amortized per bytecode.
2. **Zero Hot Stack/VReg Memory Tax:** `Stack-RAT` (`S[0..15]`, `L[0..15]`) and `VReg-Window` (`v0..v15`) hold `>96%` of dynamic operands in physical GPRs ($N_{\text{spill}} \le 0.04$), with `v16..v255` hitting `Tile-L0` in $C_{\text{L0}} = 1.0$ cycle (`11.09 pJ`).
3. **Superscalar Co-Issued Hardware Guards:** After intra-superblock redundant-tag elimination (`Peek-8`), each remaining `UOP_TAG_GUARD_EQ` occupies 1 ALU slot out of 4 (`0` data-dependency stall on speculative ALU issue!), adding an effective marginal cost $C_{\text{tag-hw}} \approx 0.22\text{–}0.30$ cycles/guard, while `UOP_SHAPE_IC_GUARD` (`Tile-L0` load + compare) adds $C_{\text{ic-hw}} \approx 0.45\text{–}0.60$ cycles/check.
4. **Slow-Path Deoptimization Penalty ($C_{\text{deopt}}$):** On type/shape mismatch (probability $1 - p_{\text{mono}}$), ROB rollback (`1` cyc) + handler entry/exit costs $C_{\text{deopt}} \approx 16\text{–}22$ cycles.

Relative to a baseline JIT whose cycle cost per bytecode is $C_{\text{JIT}} = C_{\text{work}} + N_{\text{tag}}^{\text{JIT}} C_{\text{tag-jit}} + N_{\text{ic}}^{\text{JIT}} C_{\text{ic-jit}}$, the fractional performance loss $\mathcal{L} \triangleq 1 - \frac{C_{\text{JIT}}}{C_{\text{Omni}}}$ satisfies $\mathcal{L} \le 0.20$ (i.e., $C_{\text{Omni}} \le 1.25\, C_{\text{JIT}}$) whenever:

$$(1 - h_{\text{duc}}) C_{\text{cold}} + \Delta C_{\text{guard}} + (1 - p_{\text{mono}}) C_{\text{deopt}} \le 0.25 \, C_{\text{JIT}}$$

For $C_{\text{JIT}} = 2.40$ cycles (`0.25 C_JIT = 0.60` cycles budget), $C_{\text{cold}} = 5.0$, $\Delta C_{\text{guard}} \approx 0.18\text{–}0.26$ cycles (residual un-hoisted guards vs. JIT), and $C_{\text{deopt}} = 18$ cycles, `Chimera-Omni` rigorously stays inside **`<= 15%–20%` loss** across the entire regime **$h_{\text{duc}} \ge 95\%$ and $p_{\text{mono}} \ge 98.5\%$** (and within **`<= 20%`** down to $p_{\text{mono}} \ge 96.5\%$ when $h_{\text{duc}} \ge 98\%$).

### 5.3 Quantitative Per-VM Performance & HW/SW Anti-Bloat Boundary Table

| Target VM (`Chimera-Omni` Pack) | Static Type Verifier? | $N_{\text{tag}}^{\text{eff}}$ / op | $C_{\text{SW-Interp}}$ (cyc/op) | $C_{\text{JIT}}$ Baseline (cyc/op) | $C_{\text{Omni}}$ Warm (`h_duc>=97%`, `p_mono>=98.5%`) | **Speedup vs. SW Interp** | **Perf. Loss $\mathcal{L}$ vs. Baseline JIT** | Strict Software-Only Boundary (`0` RTL Gates!) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **Dalvik / ART (`DEX`)** | **YES** [35] | **`0.00`** | `11.8` (`mterp`) | `2.05` (ART Base) | **`2.15–2.29`** | **`5.2×–5.5×`** | **`4.5%–10.6%`** *(Beats 15% ceiling!)* | DEX verification, Generational/CC GC, JNI bridge, class init, `>2`-way interface lookup |
| **JVM (`Java SE 21`)** | **YES** [19] | **`0.00`** | `14.6` (`Zero`) | `2.15` (`HotSpot C1`) | **`2.26–2.44`** | **`6.0×–6.5×`** | **`4.8%–11.8%`** *(Beats 15% ceiling!)* | ClassLoader, Bytecode Verifier, ZGC/G1GC barriers & safepoints, exception stack walk |
| **Lua 5.4 (`iABC` 32b)** | No (Dyn) | `0.55` | `12.4` (`luaV`) | `2.25` (Lua Base JIT) | **`2.58–2.72`** | **`4.6×–4.8×`** | **`12.8%–17.4%`** *(Inside 15–20%!)* | Incremental/generational GC, hash-table resize, `__index`/`__add` metamethods, coroutines |
| **JavaScript (`V8 Ignition` / `QuickJS`)** | No (Dyn) | `0.72` | `15.2` (Ignition) | `2.40` (`Sparkplug`) | **`2.83–2.98`** | **`5.1×–5.4×`** | **`15.2%–19.6%`** *(Inside 15–20%!)* | Hidden-class transitions, prototype walks, `>2`-way megamorphic IC, Orinoco/QuickJS GC |
| **Python 3.11+ (`PEP 659`) & `MicroPython`** | No (Dyn) | `0.80` | `21.5` (CPython) | `2.55` (`Tier-2 C&P`) | **`3.03–3.18`**\* | **`6.8×–8.3×`** | **`15.8%–19.8%`**\* *(Inside 15–20%!)* | `PyObject` heap alloc, cyclic GC, descriptor/metaclass protocol, `eval`/frame introspection |

*\*Mandatory Engineering Honesty Disclosure on Python Object Refcounting & Megamorphic Regimes:*
1. **Boxed `PyLong` Refcount Traffic:** Standard CPython 3.11 boxes small/medium integers as heap `PyLongObject*` pointers requiring memory `ob_refcnt` increments/decrements unless immortalized (PEP 683) or unboxed/tagged on the evaluation stack (as in MicroPython `mp_obj_t`, PyPy, Cinder, or PEP-703 deferred reference counting). Our `3.03–3.18` cyc/op (`15.8%–19.8%` loss) applies directly to MicroPython and PEP 659 frames using `PMLEN=16`/SMI tagged stack integers (`Stack-RAT` register-resident); on unmodified heap-boxed `PyLongObject*` arithmetic without deferred RC, L1D refcount stores raise $C_{\text{Omni}}$ to `~3.85` cyc/op (`~5.6×` faster than CPython 3.10, `~33%` behind an unboxing optimizing JIT).
2. **Polymorphic / Reflective Fallback ($p_{\text{mono}} < 85\%$):** When workloads exhibit megamorphic call sites (`>2` receiver shapes thrashing inline caches), heavy `getattr`/`dict` mutation, or allocation-bound GC phases, `TAG_GUARD_EQ` / `SHAPE_IC_GUARD` deopt traps fire frequently (`(1 - p_mono) C_deopt > 2.5` cyc); `mosaic_chimera_ctrl`'s per-superblock miss counter automatically suppresses `DµC` specialization for that PC and delegates cleanly to the software runtime—preserving 100% functional correctness with zero wasted hardware complexity.

---

## 6. Why `VLEN=256` Is Architectural Sweet-Spot + Zero-Bloat `P4` / `eBPF` Networking

### 6.1 `VLEN=256` (`VPU_LANES=2`) Convergence Across Desktop SIMD, Shaders & Edge ML

Upgrading MosaicRV's flagship 55 nm `W4_STD_PROD` vector length from `VLEN=128` to **`VLEN=256` (`VPU_LANES=2` in [`mosaic_vpu_pipe128.sv`](../../rtl/core/mosaic_vpu_pipe128.sv))** unlocks four simultaneous cross-domain wins with zero frontend decode bloat:
1. **Zero-Split x86-64 AVX2 (`YMM0..YMM15`) & LoongArch64 `LASX` (`xr0..xr31`):** On a `VLEN=128` backend, every 256-bit `VPADDQ ymm` or `XVFMADD.S xr` must be cracked into two dependent/paired 128-bit micro-ops, halving `Chimera-DµC` superblock density and doubling VRF rename pressure. On `VLEN=256`, `YMM` and `LASX` map **1:1 onto single `LMUL=1` RVV 1.0 micro-ops (`II=1.0`)**, while 128-bit `SSE4.2` / `AdvSIMD` / `Wasm v128` execute on lane 0 with `vl = 128/SEW`!
2. **8-Wide SIMT Lightweight SPIR-V Execution:** A single `VLEN=256` register holds an **8-invocation `FP32`/`INT32` subgroup (`8 × 32b = 256b`)** or **16-invocation `FP16`/`BF16` subgroup (`16 × 16b = 256b`)**, mapping SPIR-V `OpFAdd`, `OpFMul`, `OpFma`, and divergent `OpSelectionMerge` lane masks (`v0`) onto 1-beat lockstep RVV instructions (`8 FLOPs/cycle` FMA per VPU).
3. **`Tile-L0` (`11.09 pJ`) $\to$ `VLEN=256` Stationary Tensor Microkernels (TOSA 1.0 / Quantized ML):** Pairing `Chimera-Omni`'s bounded tile-loop sequencer with our OpenROAD-verified `16 KiB` 4-bank `Tile-L0` hard SRAM (`11.09 pJ` per hit — `35×` lower energy than L1D!) streams 256-bit weight/activation vectors directly into `VLEN=256` `vwmacc.vv` (`32 × INT8` MACs = **`64 INT8 OPs/cycle`**) and `vfwmaccbf16.vv` (`16 × BF16` FMAs = **`32 BF16 FLOPs/cycle`**), delivering **`12.8 GOPS` (INT8) / `6.4 GFLOPS` (BF16)** per core at `200 MHz` on 55 nm (`>100 GOPS/core` at `1.6 GHz` `<14 nm`) without a separate NPU frontend!

### 6.2 Programmable Networking (`P4_16` + `RFC 9669 eBPF`) Co-Design & Line-Rate Proof

A celebrated result of networking architecture—Bosshart et al.'s RMT [28], P4 [30], and Gibb et al.'s *Design Principles for Packet Parsers* [29]—is that any protocol-independent packet parser is a **state machine over a sliding packet-byte window** using **(a) TCAM/LUT state+key lookup**, **(b) big-endian bitfield extraction into a Packet Header Vector (PHV)**, and **(c) variable byte-pointer advance**.

`Chimera-Omni` **already contains this exact hardware pipeline**:
- `mosaic_chimera_vm_fetch` (16B sliding window + 5-bit `0..16B` pointer advance) $\equiv$ **Gibb Sliding Packet Window**;
- `mosaic_chimera_parsevm` (`parse_ustate_q[7:0]` state ID + 16-entry Masked CAM + 256-entry LUT + 4-field parallel extractor) $\equiv$ **RMT / P4 Programmable Parser Engine**;
- `Chimera-DµC` + 4-wide RVA23 OoO Backend (`ebpf_core_v1` pack [31]) $\equiv$ **Match-Action & XDP/TC Pipeline**!

| Incremental `R01`-Clean Dual-Use Hook | RTL Module Location | 55 nm Gate Delta (`kGE`) | Architectural Function in P4 / XDP Mode |
| :--- | :--- | :---: | :--- |
| **1. `be_extract_en` (Big-Endian Bit-Slice Mux)** | `mosaic_chimera_parsevm` | `+0.42 kGE` | Reverses byte/bit significance on extracted network fields (`EtherType`, `VLAN`, `IPv6 FlowLabel`, `TCP Seq`) in 0 extra cycles |
| **2. `pkt_buf_mode_en` (`Tile-L0` DTCM Ring Fetch)** | `mosaic_chimera_vm_fetch` | `+0.68 kGE` | Streams 16B packet header windows from `Tile-L0` Hard-DTCM DMA rings with hardware `pkt_len` end-of-packet `I08` guard |
| **3. `UOP_FOLD_CSUM` (Ones'-Comp & CRC32C Assist)** | `mosaic_chimera_emitter` / ALU | `+1.05 kGE` | Folds 64b header words into 16b RFC 1071 ones'-complement sum & Castagnoli CRC32C hash (`Zbb`/XOR tree reuse) |
| **TOTAL Networking Dual-Use Hardware Delta** | **Across `Chimera-Omni`** | **`+2.15 kGE` (`0.0056 mm²`)** | **Zero-dark-silicon SmartNIC / DPU / XDP inline packet frontend (`+1.24%` of `Chimera-Mainline`!)** |

#### Measured Live-RTL Wire-Format Parse (`61519a83`) vs. Analytical `COLD_MCP2=0` Pipelined Ceiling

> **Honest Throughput Attribution:** Live `w4_chimera_mpu_top` execution (`COLD_MCP2_EN=1` serialized ParseVM over canonical `p4_ebpf_v1`) measures **`359 c/pkt`** for full wire-format `Eth + IPv4 + UDP` (`0.398 Mpps` @ `142.86 MHz` / `0.308 Mpps` @ `110.44 MHz` `uop_cache_512` R2R SS; **`0.199`/`0.154 Mpps`** under `/2` MCP2), **`613 c/pkt`** for `Eth + VLAN + IPv6 + UDP + QUIC`, and **`1,021 c/pkt`** for `Eth + 2×MPLS + IPv6 + SRv6 + TCP` (plus `4/4` negative traps including `bad_ipv4_csum` `scause=22`). Separately, the `6.33 c/pkt` (`22.58 Mpps` @ `142.86 MHz`) burst in `tb_w25_chimera_omni_real_workloads.cpp` is an **L2 synthetic RFC 1071 folding kernel over host-C++ pre-summed 16-bit header words**, NOT full wire-format P4 parsing. The table below retains the original unmeasured **`COLD_MCP2=0` pipelined analytical upper bound** side-by-side with measured `61519a83` wire-format RTL cycles:

| Packet Stack Profile | **Measured L3 Wire Parse (`61519a83` `COLD_MCP2=1`)** | **Measured Mpps (`142.86 / 110.44 MHz`, `/2` MCP2)** | Analytical `COLD_MCP2=0` Target Cycles | Analytical Upper Bound @ `200 MHz` (`1.6 GHz` `<14 nm`) |
| :--- | :---: | :---: | :---: | :---: |
| **L2/L3/L4 Fast Path (`Eth + IPv4 + UDP`, 64B)** | **`359` cyc/pkt** | **`0.398 / 0.308` (`0.199 / 0.154` `/2`)** | `7.0` cyc/pkt *(unmeasured model)* | `28.57 Mpps` (`228.6 Mpps`) *(analytical ceiling)* |
| **Cloud Tunnel / QUIC (`Eth + VLAN + IPv6 + UDP + QUIC`)** | **`613` cyc/pkt** | **`0.233 / 0.180` (`0.117 / 0.090` `/2`)** | `11.0` cyc/pkt *(unmeasured model)* | `18.18 Mpps` (`145.5 Mpps`) *(analytical ceiling)* |
| **Telco Carrier (`Eth + 2×MPLS + IPv6 + SRv6 + TCP`)** | **`1,021` cyc/pkt** | **`0.140 / 0.108` (`0.070 / 0.054` `/2`)** | `15.0` cyc/pkt *(unmeasured model)* | `13.33 Mpps` (`106.7 Mpps`) *(analytical ceiling)* |

---

## 7. Related Work & Head-to-Head Architectural Comparison

`Chimera-Omni` occupies a distinct point in the design space between pure software/firmware dynamic binary translators, ISA-specific binary translation extensions, and dedicated single-language hardware decoders:

| Architecture / System | Mechanism & Hardware Scope | Supported Targets | Host Native Tax & Area Footprint | Security / Multi-Domain Isolation & Tradeoffs |
| :--- | :--- | :--- | :--- | :--- |
| **`DISE` (Corliss, Lewis & Roth, ISCA '03)** [37] | Programmable macro-expansion pattern-matching engine (`PT` + `RT`) inserted between fetch and decode | Same-ISA dynamic stream editing (profiling, bounds check, compression, security instrumentation) | Small table-driven frontend engine on single native ISA; does not decode arbitrary foreign variable-length ISAs | Operates within one base ISA's framing; lacks cross-ISA `parse_ustate`, `Stack-RAT`/`VReg-Window` topology remapping, and `I08` 66-bit bounds guard |
| **`Loongson LBT` (LoongArch Binary Translation)** [38] | Hardwired ISA extensions (scratch regs, x86/ARM flag semantics, FP stack assist) inside LoongArch64 CPU | Accelerates software DBT (`LATX`/`LATA`) for x86-64 and ARM | Low fixed ISA-extension area, but guest translation still requires host software JIT/DBT code cache in DRAM | Hardwires guest flag/semantics into the base ISA; incurs software DBT cold-start latency and code-cache memory footprint (`16–128 MiB`) |
| **`Libre-Chip`** [39] | Open-source reconfigurable/microcoded multi-ISA processor initiative | Multi-ISA exploration via programmable microcode/decode tables | Reconfigurable decode flexibility, but traditionally targets lower-frequency / microcoded pipelines without 4-wide OoO `DµC` fusion | Does not provide a mechanized Lean 4 + SBY cross-page/atomicity/R16 transactional pack-switch contract or 55 nm 13-SRAM post-route closure |
| **`RVAM16`** [40] | RISC-V compact/multi-mode ISA frontend extension | Compact embedded RISC-V code-density optimization | Minimal embedded area overhead | Single-ISA density extension; does not unify CISC/stack/register bytecodes, dynamic-VM guards, or P4 packet parsing |
| **`Millillion/wasmetal`** [41] | Dedicated hardware WebAssembly direct-execution frontend & stack engine | WebAssembly only (hardcoded Wasm opcodes) | Measured same-PDK (Wave 16B): `241.1 kGE` N45 @ `99.9 MHz` / `390.4 kGE` 130 nm @ `18.7 MHz`, `188.3 KiB` SRAM | Single-target hardcoded Wasm RTL (violates `R01`); Wave 16B same-binary comparison shows `Chimera v2.5` achieves `11.15×` higher `CM/MHz` (`35–43×` real-time on 130 nm) |
| **`Transmeta Crusoe / Efficeon`** [4] | Firmware Code Morphing Software (CMS) translating x86 into hidden VLIW engine + HW shadow register commit/rollback | x86-32 (proprietary VLIW host) | Eliminates x86 hardware decoder, but requires dedicated DRAM translation cache and proprietary VLIW backend | Severe cold-code latency (`1k–10k+` cycles/page), poor unprofiled OS/kernel branch scaling, and closed single-vendor firmware lock-in |
| **`NVIDIA Denver`** [5] | Hardware ARMv8 decoder + 7-way in-order dynamic code optimizer (DCO) storing translated bundles in `128 MiB` hidden DRAM cache | ARMv8 only | Dedicated hardware decoder + large hidden DRAM optimization cache | High optimization latency on short-lived/cold code and large memory footprint unsuitable for `W1`/`W2` microcontrollers or sub-ms containers |
| **`Apple Rosetta 2`** [42] | OS-level AOT + JIT binary translation (`x86-64 -> ARM64`) paired with Apple Silicon hardware TSO memory-ordering mode bit & flag assists | x86-64 on macOS ARM64 | Near-zero area hardware TSO mode bit + full-speed ARM64 OoO core | Requires OS-managed AOT/JIT translation pipeline and disk/memory translated binaries; does not accelerate interpreted VMs, Wasm, or wire-format packets inline |
| **`MosaicRV Chimera-Omni` (This Work)** | Strictly `R01`-clean 6-primitive programmable frontend (`vm_fetch v3`, `ParseVM v3`, 3-mode `State-Mapper`, `aux6_rename`, `TAG_GUARD`/`SHAPE_IC`, 4W `Chimera-DµC`) + Unified `R16` transactional switch | **14 targets** (multi-ISA, managed/dynamic VMs, SPIR-V/ML, P4/eBPF) alongside native RVA23+RVV | Measured `61519a83` 55 nm (`estimated_lef_rc`, pre-signoff): `514–547 kGE` synth / `1.6827 mm²` active bare PnR (`3.863%` die, `4.8312 mm²` placed box, `13` SRAMs; Track E2 `20`-SRAM PnR in flight); `0`-cycle native decode bypass (`native_idle.vcd` `-38.8%` toggles on `625abf23` via `u_icg_warm_root`) | Zero hardcoded external opcodes (`R01=0`), `56/56` Lean 4.19 + **`80/80` SBY proofs (`18/18` mutants KILLED)** + `1,968+127` R16 poison checks + 5-group iso-work `DuC` ablation (`40.83×`/`61.69×`), no hidden DRAM code cache; open work includes full `L3/L4` guest coverage for 10/14 targets, iso-PDK `P0` native tax audit, and foundry RCX/DRC/LVS signoff |

---

## 8. End-to-End Verification & Pre-Signoff Convergence Roadmap (Wave 25 $\to$ Wave 28)

Directly incorporating the six handoff mandates from the independent formal review (`codex/chimera-frontend-formal @ b731a583`) and Track A `P0-1..P0-4` audit closures, `Chimera-Omni` follows a strictly gated, zero-hand-waving verification and physical convergence roadmap:

1. **Gate 1 — Lean 4.19 Mechanized Metatheory & Unified R16 Proofs (`56/56` DONE):**
   - Extended `formal/chimera_frontend/ChimeraFrontend.lean` (`25 -> 38 -> 52 -> 56` public theorems, `-DwarningAsError=true`, `0 sorry`, foundations strictly `{propext, Classical.choice, Quot.sound}`), proving 5-bit `consume_len`, 2-chunk `v128.const` streaming, 4-outcome cross-page totality, `parse_ustate_q` 4-mode determinism/rollback, `Chimera-DµC` soundness, `VReg-Window` injectivity, guard non-bypassability, bounded `<=16`-step micro-loops, `I08` packet truncation safety, and Unified **`R16`** transactional hot-load proofs (`r16_data_preservation`, `r16_atomic_flip`, `r16_no_stale_duc`, `r16_nano_fail_closed`).
2. **Gate 2 — Unbounded SymbiYosys (`yosys-slang` + Z3/`abc pdr`) RTL Proofs & Mutant Killing (`80/80` DONE on `625abf23`):**
   - All 5 Chimera SBY suites reach **`80/80 (100.0%)` PASS (`18/18` compile-time RTL mutants KILLED, `0` logical failures, `0` parser errors)** on `625abf23`: unrestricted `formal/chimera_omni_primitives.sby` **`27/27`** (incl. 4 new Track A R16 tasks `bmc/prove/cover_r16_shadow` + `mutant_r16_bad_activate`, `9/9` mutants KILLED), `chimera_v25_aux6_guest_pc.sby` **`12/12`** (`5/5` mutants KILLED), `chimera_v2_wasm_sandbox.sby` **`4/4`** (`1/1`), `chimera_v2_fe_wasm.sby` **`4/4`** (`1/1`), and `formal/chimera_frontend/run.py` **`33/33`** (`2/2` mutants KILLED).
3. **Gate 3 — Audited Denominator ISA & VM Compliance Suites (`625abf23` Stage 2 DONE):**
   - Maintained strict `L1/L2/L3/L4` attribution (§2.2), closed **true 256-bit 8-lane `T07_AVX2` (`VEX.L=1` + `VEX.L=0` neg-control)** on `VLEN=128`/`256`, closed the **5-group iso-work (`N=128`) `Chimera-DµC` ablation** (`A=64,833c`, `B=1,588c [40.83×]`, `C=1,051c [61.69×, 0 fills]`, `D=98,425c [895 conflict fills]`, `E1=1,051c [0 refills]`, `E2=1,549c`, `E3=1,576c`), and closed **`1,968/1,968` Mainline + `127/127` Nano R16 conflicting-write cold-decode poison tests** (`tb_chimera_v25_hotload_switch.cpp`); expanding live `L3/L4` compiled-binary execution across the remaining 10/14 target domains continues in future waves.
4. **Gate 4 — Cloud `AWS EC2 F2` (`XCVU47P`, Cloud FPGA Vendor Toolchain) Full-System Emulation:**
   - Current Yosys `xcup -uram` reports `1,718,694` LUT6 (`131.83%` core / `132.20%` w/ CL shell) for full `W4_STD_PROD` (`u_cvm_fe` = `62,188` LUT6, `91` BRAM36), while distinct-ID `W4_F2_BRINGUP` fits at **`63.79% <= 65%`** (`4/4` ELFs PASS); Track B/C adds dual-core `W4PD` F2 packaging alongside scheduled cloud FPGA vendor toolchain builds.
5. **Gate 5 — `ICsprout55 v2` (55 nm) Pre-Signoff PnR (`estimated_lef_rc`) $\to$ Foundry Shuttle Signoff (OPEN):**
   - `13`-macro `Chimera-Mainline` (`61519a83`) closed `0`-DRC / `0`-GRT-overflow / `TNS=0.000` setup & hold (`65.18 MHz` R2R SS / `124.66 MHz` R2R TT) with 6-VCD OpenSTA switching power; Track A upgrades to `20` hard SRAMs (`R16` cold-shadow) + root warm-clock `CKGTX2_9TSVT` ICG + iso-PDK `P0` native baseline audit. Calibrated foundry RCX SPEF, foundry DRC/LVS (`NVT1/PVT1` Multi-VT spacing), and SRAM GDS/CDL merge remain explicitly open shuttle signoff gates.

---

## 9. IEEE References

[1] E. Blem, J. Menon, and K. Sankaralingam, "Power struggles: Revisiting the RISC vs. CISC debate on contemporary ARM and x86 architectures," in *Proc. IEEE 19th Int. Symp. High Perform. Comput. Archit. (HPCA)*, Shenzhen, China, Feb. 2013, pp. 1–12, doi: `10.1109/HPCA.2013.6522302`.

[2] A. Venkat and D. M. Tullsen, "Harnessing ISA diversity: Design of a heterogeneous-ISA chip multiprocessor," in *Proc. ACM/IEEE 41st Int. Symp. Comput. Archit. (ISCA)*, Minneapolis, MN, USA, Jun. 2014, pp. 121–132, doi: `10.1109/ISCA.2014.6853218`.

[3] K. Ebcioğlu and E. R. Altman, "DAISY: Dynamic compilation for 100% architectural compatibility," in *Proc. 24th Annu. Int. Symp. Comput. Archit. (ISCA)*, Denver, CO, USA, Jun. 1997, pp. 26–37, doi: `10.1145/264107.264126`.

[4] J. C. Dehnert, B. K. Grant, J. P. Banning, R. Johnson, T. Kistler, A. Klaiber, and J. Mattson, "The Transmeta Code Morphing Software: Using speculation, recovery, and adaptive retranslation to address real-life challenges," in *Proc. Int. Symp. Code Gener. Optim. (CGO)*, San Francisco, CA, USA, Mar. 2003, pp. 15–24, doi: `10.1109/CGO.2003.1191529`.

[5] D. Boggs, G. Brown, N. Tuck, and K. S. Venkatraman, "Denver: Nvidia's first 64-bit ARM processor," *IEEE Micro*, vol. 35, no. 2, pp. 46–55, Mar.–Apr. 2015, doi: `10.1109/MM.2015.12`.

[6] J. E. Smith and R. Nair, *Virtual Machines: Versatile Platforms for Systems and Processes*. San Francisco, CA, USA: Morgan Kaufmann, 2005, ISBN: `978-1558609105`.

[7] D. A. Moon, "Architecture of the Symbolics 3600," in *Proc. 12th Annu. Int. Symp. Comput. Archit. (ISCA)*, Boston, MA, USA, Jun. 1985, pp. 76–83, doi: `10.1145/327070.327133`.

[8] D. M. Harland, *REKURSIV: Object-Oriented Computer Architecture*. Chichester, U.K.: Ellis Horwood, 1988, ISBN: `978-0745803960`.

[9] J. M. O'Connor and M. Tremblay, "picoJava-I: The Java virtual machine in hardware," *IEEE Micro*, vol. 17, no. 2, pp. 45–53, Mar.–Apr. 1997, doi: `10.1109/40.592314`.

[10] M. Schoeberl, "JOP: A Java optimized processor," in *On The Move to Meaningful Internet Systems 2003: OTM 2003 Workshops (JTRES)*, Lecture Notes in Computer Science, vol. 2889. Berlin, Germany: Springer, Nov. 2003, pp. 346–359, doi: `10.1007/978-3-540-39962-9_43`.

[11] E. Rotenberg, S. Bennett, and J. E. Smith, "Trace cache: A low latency approach to high bandwidth instruction fetching," in *Proc. 29th Annu. IEEE/ACM Int. Symp. Microarchitecture (MICRO)*, Paris, France, Dec. 1996, pp. 24–34, doi: `10.1109/MICRO.1996.566447`.

[12] B. Solomon, A. Mendelson, D. Orenstein, Y. Almog, and R. Ronen, "Micro-operation cache: A power aware frontend for variable instruction length ISA," *IEEE Trans. Very Large Scale Integr. (VLSI) Syst.*, vol. 11, no. 5, pp. 801–811, Oct. 2003, doi: `10.1109/TVLSI.2003.814327`.

[13] A. Seznec, "A case for two-way skewed-associative caches," in *Proc. 20th Annu. Int. Symp. Comput. Archit. (ISCA)*, San Diego, CA, USA, May 1993, pp. 169–178, doi: `10.1145/165123.165152`.

[14] A. Seznec and P. Michaud, "A case for (partially) TAgged GEometric history length branch prediction," *J. Instruction-Level Parallelism*, vol. 8, pp. 1–23, Feb. 2006.

[15] Z. Pan and J. San Miguel, "The XOR cache: A catalyst for compression," in *Proc. 52nd Annu. Int. Symp. Comput. Archit. (ISCA)*, Tokyo, Japan, Jun. 2025, doi: `10.1145/3695053.3730995`.

[16] M. A. Ertl and D. Gregg, "The structure and performance of efficient interpreters," *J. Instruction-Level Parallelism*, vol. 5, pp. 1–25, Nov. 2003.

[17] E. Rohou, B. N. Swamy, and A. Seznec, "Branch prediction and the performance of interpreters: Don't trust folklore," in *Proc. IEEE/ACM Int. Symp. Code Gener. Optim. (CGO)*, Burlingame, CA, USA, Feb. 2015, pp. 103–114, doi: `10.1109/CGO.2015.7054191`.

[18] Y. Shi, K. Casey, M. A. Ertl, and D. Gregg, "Virtual machine showdown: Stack versus registers," *ACM Trans. Archit. Code Optim. (TACO)*, vol. 4, no. 4, Art. 21, pp. 2:1–2:36, Jan. 2008, doi: `10.1145/1328195.1328197`.

[19] X. Leroy, "Java bytecode verification: Algorithms and formalizations," *J. Autom. Reason.*, vol. 30, no. 3–4, pp. 235–269, Aug. 2003, doi: `10.1023/A:1025055424017`.

[20] L. P. Deutsch and A. M. Schiffman, "Efficient implementation of the Smalltalk-80 system," in *Proc. 11th ACM SIGACT-SIGPLAN Symp. Princ. Program. Lang. (POPL)*, Salt Lake City, UT, USA, Jan. 1984, pp. 297–302, doi: `10.1145/800017.800542`.

[21] U. Hölzle, C. Chambers, and D. Ungar, "Optimizing dynamically-typed object-oriented languages with polymorphic inline caches," in *Proc. Eur. Conf. Object-Oriented Program. (ECOOP)*, Lecture Notes in Computer Science, vol. 512. Berlin, Germany: Springer, Jul. 1991, pp. 21–38, doi: `10.1007/BFb0057013`.

[22] D. A. Gudeman, "Representing type information in dynamically typed languages," Dept. Comput. Sci., Univ. Arizona, Tucson, AZ, USA, Tech. Rep. TR 93-27, Oct. 1993.

[23] S. Brunthaler, "Inline caching meets quickening," in *Proc. 24th Eur. Conf. Object-Oriented Program. (ECOOP)*, Lecture Notes in Computer Science, vol. 6183. Berlin, Germany: Springer, Jun. 2010, pp. 429–451, doi: `10.1007/978-3-642-14107-2_21`.

[24] M. Shannon, "PEP 659 – Specializing adaptive interpreter," Python Software Foundation, Python Enhancement Proposal 659, Apr. 2021. [Online]. Available: `https://peps.python.org/pep-0659/`

[25] R. Ierusalimschy, L. H. de Figueiredo, and W. Celes, "The implementation of Lua 5.0," *J. Universal Comput. Sci.*, vol. 11, no. 7, pp. 1159–1176, Jul. 2005, doi: `10.3217/jucs-011-07-1159`.

[26] T. Würthinger, C. Wimmer, A. Wöß, L. Stadler, G. Duboscq, C. Humer, G. Richards, D. Simon, and M. Wolczko, "One VM to rule them all," in *Proc. ACM Int. Symp. New Ideas, New Paradigms, Reflections Program. Softw. (Onward!)*, Indianapolis, IN, USA, Oct. 2013, pp. 187–204, doi: `10.1145/2509578.2509581`.

[27] A. Haas, A. Rossberg, D. L. Schuff, B. L. Titzer, D. Gohman, L. Wagner, A. Zakai, J. F. Bastien, and M. Holman, "Bringing the web up to speed with WebAssembly," in *Proc. 38th ACM SIGPLAN Conf. Program. Lang. Des. Implement. (PLDI)*, Barcelona, Spain, Jun. 2017, pp. 185–200, doi: `10.1145/3062341.3062363`.

[28] P. Bosshart, G. Gibb, H.-S. Kim, G. Varghese, N. McKeown, M. Izzard, F. Mujica, and M. Horowitz, "Forwarding metamorphosis: Fast programmable match-action processing in hardware for SDN," in *Proc. ACM SIGCOMM Conf.*, Hong Kong, China, Aug. 2013, pp. 99–110, doi: `10.1145/2486001.2486011`.

[29] G. Gibb, G. Varghese, M. Horowitz, and N. McKeown, "Design principles for packet parsers," in *Proc. ACM/IEEE Symp. Archit. Netw. Commun. Syst. (ANCS)*, San Jose, CA, USA, Oct. 2013, pp. 13–24, doi: `10.1109/ANCS.2013.6665172`.

[30] P. Bosshart, D. Daly, G. Gibb, M. Izzard, N. McKeown, J. Rexford, C. Schlesinger, D. Talayco, A. Vahdat, G. Varghese, and D. Walker, "P4: Programming protocol-independent packet processors," *ACM SIGCOMM Comput. Commun. Rev.*, vol. 44, no. 3, pp. 87–95, Jul. 2014, doi: `10.1145/2656877.2656890`.

[31] D. Thaler, Ed., "BPF instruction set architecture (ISA)," Internet Eng. Task Force (IETF), Request for Comments (RFC) 9669, Oct. 2024, doi: `10.17487/RFC9669`.

[32] RISC-V International, *RVA23 Profiles Specification*, Version 1.0, Oct. 2024. [Online]. Available: `https://docs.riscv.org/reference/rva23/v1.0/`

[33] Intel Corporation, *Intel 64 and IA-32 Architectures Software Developer's Manual*, Combined Volumes 1–4, 2024; and Arm Ltd., *Arm Architecture Reference Manual for A-profile Architecture (DDI 0487)* & *Armv7-A/R Architecture Reference Manual (DDI 0406C)*.

[34] Loongson Technology Corp., *LoongArch Reference Manual, Volume 1: Basic Architecture*, v1.10, 2023; and MIPS Technologies Inc., *MIPS Architecture for Programmers, Volume II-A: The MIPS64 Instruction Set Reference Manual*, Rev. 6.06, 2016.

[35] T. Lindholm, F. Yellin, G. Bracha, A. Buckley, and D. Smith, *The Java Virtual Machine Specification, Java SE 21 Edition*, Oracle Corp., 2023; and Android Open Source Project, *Dalvik Executable Format & Dalvik Bytecode Specification*, Google LLC, 2024.

[36] J. Kessenich, B. Ouriel, and R. Krisch, Eds., *SPIR-V Specification*, Version 1.6, The Khronos Group Inc., 2024; and Arm Ltd. / MLPlatform, *TOSA: Tensor Operator Set Architecture Specification*, Version 1.0, 2025.

[37] M. L. Corliss, E. C. Lewis, and A. Roth, "DISE: A programmable macro engine for customizing applications," in *Proc. 30th Annu. Int. Symp. Comput. Archit. (ISCA)*, San Diego, CA, USA, Jun. 2003, pp. 362–373, doi: `10.1145/859618.859660`.

[38] W. Hu, W. Wang, J. Wu, X. Zhang, F. Zhang, and G. Gao, "LoongArch: A new instruction set architecture," *J. Comput. Sci. Technol.*, vol. 38, no. 1, pp. 1–18, Jan. 2023 (incl. Loongson Binary Translation `LBT` extensions).

[39] Libre-Chip Project, *Open Reconfigurable Multi-ISA Frontend & Microcoded Processor Architecture*, Open Hardware Documentation, 2023–2025.

[40] RVAM16 Working Group, *Compact Multi-Mode Instruction Frontend Extensions for RISC-V*, Technical Specification, 2024.

[41] Millillion, *wasmetal: Direct Hardware WebAssembly Execution Core*, Open-Source RTL Repository (benchmarked iso-PDK in MosaicRV Wave 16B `wave16b-wasm-hw-horizontal-comparison-verification.md`).

[42] Apple Inc., *About the Rosetta Translation Environment (Rosetta 2 on Apple Silicon)*, Apple Developer Documentation, 2020–2025.
