# From RTL Synthesis to Out-of-Order Silicon: MosaicRV Engineering Design Notes (UW–Madison ECE 551 & ECE 552 Bridge)

> **Purpose, Provenance & Honesty Boundary ([`docs/validation-plan.md`](../../docs/validation-plan.md) §10.3):**
> - This document bridges foundational **UW–Madison ECE 551** (*Digital System Design and Synthesis*) and **UW–Madison ECE 552** (*Introduction to Computer Architecture*) principles directly to real SystemVerilog RTL, Yosys/ABC synthesis, OpenROAD + OpenRCX P&R, SymbiYosys formal proofs, and Spike-golden (`ZERO QEMU`) measurements inside **MosaicRV**.
> - **Data Provenance & Attribution:**
>   1. **Wave 13A–14C Merged `master` (`3e4a9125`):** Directly measured and signed off on `master` ([`wave14c-fmax-closure-perbus-pnr-docs-verification.md`](wave14c-fmax-closure-perbus-pnr-docs-verification.md), [`wave14a-chimera-v2-wasm-tile-l0-verification.md`](wave14a-chimera-v2-wasm-tile-l0-verification.md), [`wave13c-fpu-alu-iq-mpu-product-verification.md`](wave13c-fpu-alu-iq-mpu-product-verification.md)).
>   2. **Wave 15A Merged `master` (`81a2858f`):** All Wave 15A-1 (`240/300 MHz` `16/16` 130nm P&R), Wave 15A-2 (`mosaic_vpu_pipe128` + 11-stage split `mosaic_fpu`), and Wave 15A-3 (2-stage `mosaic_rename`, Flash-Invalidate `mosaic_tile_l0`, Asymmetric `3 LSU`) numbers below are directly measured and independently verified on integrated `master` ([`wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md`](wave15a-sky130-240mhz-vpu-nofp64-rename2-lsu3-verification.md)); Wave 15A-3's controlled 3-way ablation (`c263457a`) is shown alongside the integrated `81a2858f` signoff row in §2.1.
>   3. **Cross-Node Clocks (`90nm` through `14nm`/`7nm`):** Analytical `14–16 FO4` physical scaling projections — NOT measured commercial foundry silicon.
> - **Pure MosaicRV Native Naming:** Zero third-party commercial processor brand names; strictly MosaicRV native naming (`W1`, `W2`, `W4-HP` / `W4-Chimera-MPU`, `2×W2↔W4`, `2×W4↔W8`, `6×W4`, `RVA23U64/S64`, `W3C WebAssembly`, `eBPF`, `Sky130HD`, `IHP SG13G2`, `Nangate45`).

---

## Part I — Why Synthesis & Place-and-Route Are NOT Magic (UW–Madison ECE 551)

A recurring misconception among RTL newcomers is that modern synthesis (`Yosys`/`ABC`) and physical Place-and-Route (`OpenROAD`/`TritonRoute`) act as magic compilers capable of turning arbitrary behavioral SystemVerilog into high-frequency, compact silicon. **They cannot.**

Synthesis and P&R are powerful **local algebraic and physical optimizers**: they perform Boolean factoring, technology mapping, gate sizing, buffer insertion, placement, and routing *strictly within* the structural topology, arithmetic operators, reset semantics, state boundaries, and register stages written by the RTL designer. They cannot:
- Rewrite an `O(N)` sequential priority-encoded loop into a global `O(log N)` balanced tree when semantics imply priority.
- Invent parallel carry-free arithmetic identities (such as Cortadella zero-detection) behind a carry chain.
- Infer dense `1RW` SRAM macros from an array whose `always_ff` block specifies a synchronous bulk reset.
- Factor slowly changing context state out of an every-cycle combinational tag comparator.
- Eliminate a high-fanout architectural bottleneck without register replication and library hygiene.

Every major frequency and area breakthrough in MosaicRV Waves 13–15A came from **writing physically conscious RTL first**, then letting Yosys/ABC and OpenROAD close timing cleanly on top of a sound topology.

---

### 1.1 Structural Topology: Linear `O(N)` `if/else` Priority Chains vs. Balanced `O(log N)` Trees

In SystemVerilog, a `for` loop containing a sequential `if (idx == i) res = arr[i];` assignment specifies **last-match priority semantics**. Even when the designer mentally knows `idx` matches at most one index, synthesis often materializes a deep `O(N)` priority-mux cascade—turning a 128-entry read into dozens of serial gate levels! Rewriting the exact same function as an explicit binary-tree mux cuts combinational depth from **`O(N)` to `O(log₂ N)`** with **zero extra pipeline stages**.

**Real MosaicRV Case Study A — `rtl/core/mosaic_chimera_cbc.sv` (Wave 14B → 14C-1, Merged `master` `3e4a9125`):**

```systemverilog
// BEFORE (Wave 14B): Linear O(N) priority-encoded lookup across 128/256 entries
always_comb begin
    res_v = '0;
    for (int unsigned s = 0; s < EFF_SETS; s = s + 1)
        if (s_idx == SET_W'(s)) res_v = arr[s];  // Synthesizes O(N) priority chain!
end

// AFTER (Wave 14C-1): Explicit balanced O(log2 N) binary-tree mux (0 extra stages!)
for (int unsigned j = 0; j < 128; j = j + 1) l1_v[j] = i8_v[0] ? p0_v[2*j+1] : p0_v[2*j];
for (int unsigned j = 0; j <  64; j = j + 1) l2_v[j] = i8_v[1] ? l1_v[2*j+1] : l1_v[2*j];
// ... (7 balanced 2:1 mux levels total instead of a deep linear cascade) ...
read_ent_pg = i8_v[7] ? l7_v[1] : l7_v[0];
```

- **Measured OpenROAD Result (`mosaic_chimera_cbc`, `256×2w`, `0` added pipeline stages):**
  - `Nangate45`: **`125.2 → 549.1 MHz` (`4.39×` Fmax!)** while **shrinking** area **`-5.6%`** (`96.94 → 91.49 kGE`)!
  - `Sky130HD`: **`48.4 → 123.0 MHz` (`2.54×` Fmax!)** while **shrinking** area **`-14.1%`** (`101.77 → 87.45 kGE`)!
  - Why did area *shrink* as Fmax jumped `4.39×`? Because ABC no longer had to desperately upsize hundreds of gates along a broken `O(N)` critical path!

**Real MosaicRV Case Study B — `w4_ztso_snoop_banked.sv` & Standalone Per-Bus Variants (Wave 15A-1, Merged `master` `81a2858f`):**
- Monolithic `mosaic_ztso_snoop (LQ=16)` ran a single-cycle 52-bit PA compare + 16-entry age tournament loop (`115.2 MHz` Sky130HD / `166.2 MHz` IHP SG13G2).
- Refactoring into a **4-bank `14-FO4` pipeline** (bank-replicated S0 input registers, `29b + 29b` split PA compare, parallel per-bank 4-entry oldest-age select, and a 2-level 4-way binary-tree global oldest-ROB merge) lifted post-route OpenRCX Fmax to **`271.1 MHz` (`+135.3%`) on `Sky130HD`** and **`335.6 MHz` (`+101.9%`) on `IHP SG13G2`** (`0` DRC, `hold_WNS >= +0.218 ns`, proved `0` mismatches across `5,000` snoops / `2,423` replays against canonical `mosaic_ztso_snoop.sv`).
- Combined with §1.5 `dont_use`/fanout closure, this exact banked `Ztso` pipeline also lifted all three standalone per-bus product variants (`w4_chimera_mpu_variant_{axi4,tilelink,wishbone}`, which integrate bus bridge + `w4_ztso_snoop_banked` + `chimera_ctrl` + `interrupt` without an ALU) from **`150.0–152.3 → 260.2–267.1 MHz` (`+70.8%..+76.0%`) on `Sky130HD`** and **`207.9–212.0 → 325.8–329.7 MHz` (`+55.2%..+56.9%`) on `IHP SG13G2`** (`0` DRC, `hold_WNS >= +0.169 ns`).

---

### 1.2 Arithmetic & Parallelism: Cortadella Parallel Zero-Detect & Kogge-Stone Carry-Select

A classic ECE 551 arithmetic trap is computing `zero = ((a + b) == 64'd0);`. Structurally, that forces a 64-input NOR reduction tree to **wait** until the 64-bit adder's MSB carry finishes propagating (`T_total = T_add64 + T_nor64`).

```text
  NAIVE (Serialized Critical Path):
    a[63:0], b[63:0] ──► [ 64-bit Ripple/Prefix Adder ] ──► sum[63:0] ──► [ 64-in NOR ] ──► zero
                         (~14-18 FO4)                                     (~4-5 FO4)   Total: ~19-23 FO4!

  CORTADELLA PARALLEL ZERO-DETECT (Zero Carry Propagation!):
    p[i] = a[i] ^ b[i],  g[i] = a[i] & b[i],  g[-1] = c_in
    z_bit[i] = p[i] ^ g[i-1]   ==>   (a + b + c_in == 0)  IFF  (&(~z_bit[63:0]))!

    a[63:0], b[63:0] ─┬─► [ 4×16b Kogge-Stone Dual Carry-Select ] ──► sum[63:0]
                      └─► [ 1-lvl XOR/AND (p^g_prev) ──► 64-in NOR ] ──► zero  (IN PARALLEL!)
```

- **Why Cortadella Works:** For every bit `i`, `a + b + c_in == 0` requires that the sum bit be `0` *and* the carry propagating out of bit `i-1` equals the carry generated locally (`g[i-1]`) rather than a long propagated chain—so checking `p[i] == g[i-1]` across all 64 bits detects exact zero **without ever waiting for a single carry to ripple!**
- **Real MosaicRV Case Study — `w4_alu_pipe240.sv` inside `w4_chimera_mpu_bus_macro` (Wave 15A-1, Merged `master` `81a2858f`):**
  - Replaced single-cycle 64-bit `mosaic_alu` (`~4.8 ns`, `~22` logic levels on Sky130HD) inside the unified **`w4_chimera_mpu_bus_macro`** (the hardened macro instantiating the 64-bit ALU alongside `w4_ztso_snoop_banked` and `w4_amo_unit_pipe240`) with a `15-FO4` 2-stage `II=1` pipeline combining: **`4×16b` Kogge-Stone dual carry-select** (`c_in=0` and `c_in=1` precomputed in parallel), a **`3+3` split funnel shifter**, split LZC/CPOP trees, **Cortadella parallel adder zero-detect**, and Stage-2 logic zero-detect.
  - **Measured Post-Route OpenRCX Result (`Sky130HD` / `IHP SG13G2`, `0` DRC, `0` SDC cheating):**
    - `w4_chimera_mpu_bus_macro`: **`149.8 → 242.2 MHz` (`+61.7%`) Sky130HD** (`70.23 → 75.25 kGE`, `+7.1%`, `0` DRC) | **`205.8 → 311.0 MHz` (`+51.1%`) IHP SG13G2** (`70.87 → 81.80 kGE`, `0` DRC).
    - Proved **100% bit-exact** against canonical `rtl/core/mosaic_alu.sv` across `538,188` operations (`0` mismatches).
  - Complementing this in the scalar core, `mosaic_muldiv.sv` (Wave 13C, `3e4a9125`) replaced a behavioral `$mul` multiplier with an explicit **`64×16` Radix-4 Booth-CSA** datapath (`$mul 1 → 0`, `-46.2%` area, **`614.6 MHz` N45**).

---

### 1.3 Reset Semantics & Memory Macro Inference

In ECE 551 synthesis, a single `if (rst)` loop over a memory array destroys silicon density:

```systemverilog
// ANTI-PATTERN: Destroys SRAM inference — explodes into 64k+ FFs & giant reset/mux trees!
always_ff @(posedge clk) begin
    if (rst) for (int i = 0; i < 256; i++) data_mem[i] <= '0;
    else if (we) data_mem[addr] <= wdata;
end

// SILICON-NATIVE PATTERN: Reset-free payload ($mem_v2 / 1RW SRAM) + small resettable valid vector!
always_ff @(posedge clk) if (!rst && we) data_mem[addr] <= wdata;   // Infers dense 1RW SRAM!
always_ff @(posedge clk) begin
    if (rst) valid_q <= '0;                                         // Tiny 256-FF resettable vector!
    else if (we) valid_q[addr] <= 1'b1;
end
```

- **Concrete MosaicRV Measured Proofs (`3e4a9125`):**
  - **`mosaic_tile_l0` (`W4` `4-Bank 16 KiB` & `W4-MCU` `32×4`, Wave 14A):** Converting reset-entangled flip-flop/CAM arrays to reset-free `$mem_v2` `1RW` SRAM sub-banks cut `4-bank` logic **`1,042.2 → 133.0 kGE` (`-87.2%`, FFs `44,438 → 4,246`, `CAM 4 → 0`)** and `W4-MCU` single-bank logic **`~1,948.6 → 49.42 kGE` (`-97.5%`, FFs `86,976 → 1,228`)** on `Nangate45`!
  - **`mosaic_prf` (`128×8b`, Wave 13A):** Bank-local read slots and reset-free register storage removed bulk reset fanout across the physical register file.
  - **`mdp_ssit_mem` (`256×6b` in `rtl/core/mosaic_core.sv`, Wave 14C-2):** Reset-free 256-entry SSIT payload paired with a 256-bit resettable `mdp_ssit_valid_q` vector (and 64-entry `mdp_lfst_valid_q`) implemented the entire Store-Set Memory Dependence Predictor with minimal flip-flop overhead while passing `slang-tidy` `[RegisterHasNoReset]` cleanly.

---

### 1.4 State Factorization: Flash-Invalidate vs. Wide Per-Cycle Tag Comparators

When an associative lookup checks both **high-frequency address bits** (`pa_tag`) and **low-frequency security/context metadata** (`asid`, `vmid`, `priv`, `virt`, `perm_gen`, `owner_gen`, `hart_id`), comparing all fields on every cycle widens every tag SRAM, bloats comparator fan-in, and burns dynamic power on bits that change only once every thousands of cycles (on context switch or privilege transition).

**State Factorization Rule:** Store active context in **one** top-level register pair; strip context metadata out of per-entry tags; and fire a **1-cycle Flash-Invalidate** clearing the compact `valid_q` vector whenever active context changes!

- **Real MosaicRV Case Study A — `mosaic_tile_l0` (`4-Bank 64×4`, Wave 15A-3, Merged `master` `81a2858f`):**
  - Stripping `asid`/`vmid`/`priv`/`virt`/`perm_gen`/`owner_gen`/`hart_id` from per-cycle parallel bank tag comparators and driving a deterministic 1-cycle Flash-Invalidate on context change delivered a decisive Fmax jump across both nodes:
    - `Nangate45` integrated `master` (`yosys read_slang` + `memory_share`): **`298.5 → 494.6 MHz` R2R (`+65.7%` Fmax!)**, **`8` SRAMs (`18.81 KiB`, down from `20`)** *(note: `141.37 kGE` / `4,566` FFs when `sram_rline_q`'s `4 × 512b = 2,048` FFs remain outside `$mem_v2` due to the parallel `dbg_data_w0_o` port, versus `104.53 kGE (-21.4%)` / `2,546` FFs (`-40.0%`) / `508.2 MHz` with an integrated registered-output `1R1W` SRAM macro as measured in branch `c263457a`)*.
    - `Sky130HD` integrated `master`: **`67.3 → 111.8 MHz` R2R post-`repair_timing` (`+66.1%` Fmax!)** (`84.1 MHz` `repair_design`-only; `118.2 MHz` with registered-output SRAM macro).
    - **Security Uncompromised:** `formal/tile_l0_security.sby` **`4/4` k-induction PASS** (`port1`, `port2`, `banked`, `banked4`) and all `9/9` banked + `6/6` legacy security mutants KILLED!
- **Real MosaicRV Case Study B — `mosaic_chimera_cbc` Tag Compression (`188b → 45b`, Wave 14A, `3e4a9125`):**
  - Folding `pack_hash(32) + decode_epoch(8) + asid(16) + code_gen(16)` into a 4-bit `ctx_epoch_q` (with flash-invalidate on pack switch) plus a 16-entry shadow physical-page table (`cbc_pg_tbl`) shrank per-cycle tag comparison `~4×` and funded an **`8×` capacity increase (`32 → 256` entries) at `-27.4%` less logic area** (`125.9 → 91.5 kGE` N45)!

---

### 1.5 Operator, Standard-Cell Library & Fanout Hygiene

1. **Zero `$mod` / `$div` / `$dlatch` in Synthesizable RTL:** A seemingly innocent circular pointer expression `(tail + 1) % 24` forces synthesis to instantiate a massive combinational divider (`$mod`). MosaicRV enforces `0` `$mod`/`$div`/`$dlatch` across every synthesized netlist by using explicit conditional wraparound (`st_fifo_ptr_add` for `SQ=24`) and power-of-2 sizing (`FP_SLOTS = 16` in `mosaic_fp_unit.sv`).
2. **Matching `dont_use` Across BOTH Synthesis (`Yosys`/`ABC`) AND P&R (`OpenROAD`):** In Wave 14C, slow `sky130_fd_sc_hd__lpflow_*` isolation buffers and weak `*_0` cells (`o21ai_0`) slipped into Yosys `abc` mapping even when discouraged in P&R. Wave 15A-1 (`8c4253f0` on `master`) filters a clean `dont_use` Liberty consistently across **both** Yosys and OpenROAD (`192` Sky130HD / `25` IHP cells excluded), achieving **`0` `lpflow_*` / `0` `*_0` / `0` `dl*`** cells across all 8 Sky130HD post-route netlists.
3. **Crushing High-Fanout Control Trees via RTL Register Replication:** In Wave 14C `timing_setup.rpt`, a single high-fanout control signal on `Sky130HD` cascaded through `dfxtp → buf_12 → buf_12 → bufbuf_16 → lpflow_isobufsrc_1 → buf_4`, consuming **`0.84 ns` (20% of a `4.167 ns` cycle!)** before touching datapath logic. Replicating control flops per bank/slice in RTL (`w4_ztso_snoop_banked.sv`, `w4_alu_pipe240.sv`) combined with `-max_fanout 8` collapsed control broadcast delay to `<0.25 ns`.
4. **Honest STA/P&R Closure (Zero SDC Cheating):** Wave 15A-1 achieved **`242.2–267.1 MHz` on `Sky130HD`** and **`311.0–335.6 MHz` on `IHP SG13G2`** while keeping the **exact same conservative clock uncertainties** (`0.25/0.08 ns` Sky130HD, `0.20/0.06 ns` IHP), `1.0 ns` I/O delays, real **OpenRCX SPEF** extraction, `0` DRC, and `hold_WNS >= +0.169 ns` on BOTH full-design and R2R paths.

### Summary Table — Five ECE 551 Structural Transformations & Measured MosaicRV Impact

| ECE 551 Principle | MosaicRV Module | Structural Transformation | Measured Fmax Jump | Measured Area / FF Impact | Provenance |
| :--- | :--- | :--- | :---: | :---: | :--- |
| **O(log N) Tree Topology** | `mosaic_chimera_cbc` (`256×2w`) | `for..if` priority loop → explicit balanced binary-tree mux (`0` extra stages) | `125.2 → 549.1 MHz` N45 (**`4.39×`**) | **`-5.6%` N45 / `-14.1%` Sky130** | Merged `master` (`3e4a9125`) |
| **Tree + Banked Split** | `w4_ztso_snoop_banked` (`LQ=16`) | Monolithic tournament → 4-bank `29b+29b` split compare + tree merge | `115.2 → 271.1 MHz` Sky130 (**`+135%`**) | `27.1 → 24.4 kGE` (**`-9.8%`**, `0` DRC) | Merged `master` (`81a2858f`) |
| **Parallel Arithmetic** | `w4_alu_pipe240` (`bus_macro`) | Single-cyc ALU → `4×16b` Kogge-Stone carry-select + Cortadella zero-det | `149.8 → 242.2 MHz` Sky130 (**`+61.7%`**) | `70.23 → 75.25 kGE` (`+7.1%`, `0` DRC) | Merged `master` (`81a2858f`) |
| **Reset-Free SRAM Inference** | `mosaic_tile_l0` (`4-bank 16K`) | Reset FF/CAM array → reset-free `$mem_v2` `1RW` SRAM + valid vector | `92.9 → 298.5 MHz` N45 (**`3.21×`**) | **`-87.2%` kGE, `-90.4%` FFs, `0` CAM** | Merged `master` (`3e4a9125`) |
| **State Factorization** | `mosaic_tile_l0` (`4-bank 16K`) | Per-cycle context compare → active context reg + 1-cyc Flash-Invalidate | `298.5 → 494.6 MHz` R2R N45 (**`+65.7%`**) | `8` SRAMs (`18.8 KiB`), `4/4` SBY k-ind* | Merged `master` (`81a2858f`) |
| **Split `53×53` + `24×24` FMA** | `mosaic_fpu` / `mosaic_vpu_pipe128` | Split `27×53` CSA scalar FPU; remove independent FP64 arrays from VPU | `fpu`: **`742.9 MHz`** (`+65%`) / `vpu L1`: **`569.8 MHz`** | `vpu L1/L2`: **`-47.5%..-55.7%` kGE**, `-26%..-37%` FFs | Merged `master` (`81a2858f`) |

---

## Part II — Computer Architecture Trade-Offs & Quantitative Design (UW–Madison ECE 552)

### 2.1 The Iron Law (`Time = IC × CPI × CycleTime` / `BIPS = IPC × Fmax`) & Why We Do NOT Over-Pipeline

ECE 552 begins with the **Iron Law of Processor Performance**:

$$\text{Execution Time} = \text{Instruction Count (IC)} \times \text{CPI} \times \text{Cycle Time} \qquad \Longleftrightarrow \qquad \text{Throughput (BIPS)} = \text{IPC} \times F_{\max}$$

Every microarchitectural change sits on a trade-off between `IPC` and `Fmax`. A naive reaction to timing closure is **excessive hyper-pipelining** (chopping a core into `25–30+` tiny `<10 FO4` stages). That fails the Iron Law for four quantitative reasons:
1. **Latch & Clock Overhead Floor:** Fixed `T_clk_to_q + T_setup + T_skew + uncertainty` (`~0.75 ns` on Sky130HD) becomes an ever-larger fraction of the clock period, causing diminishing Fmax returns.
2. **Branch-Mispredict Penalty Explosion:** Every stage added between Fetch and Execute adds cycles of wasted work whenever TAGE/BTB mispredicts.
3. **Load-to-Use & Bypass Inflation:** Deepening the integer/memory loop degrades pointer-chasing IPC (`mcf`, linked lists) and squares bypass-mux wire capacitance.
4. **Energy Efficiency Collapse:** Register count and clock-tree power scale super-linearly with pipeline depth, hurting `BIPS/Watt`.

MosaicRV instead targets the **sweet spot of `11–14` balanced stages (`14–16 FO4` per stage)**—splitting *only* true critical-path bottlenecks while pairing stage splits with **targeted structural IPC boosters** so both `Fmax` and `IPC` improve together!

#### Real Quantitative Proof: Wave 15A-3 3-Way Ablation & Integrated Wave 15A `master` (`81a2858f`, Spike-Golden `ZERO QEMU`)

In Wave 14C (`3e4a9125`), 8-lane `mosaic_rename` (`168.3 MHz` N45 / `41.0 MHz` Sky130HD) was the #1 frequency limiter of the entire `W4` core. Wave 15A-3 (`c263457a`) ran a controlled 3-way ablation isolating (1) splitting `mosaic_rename` into 2 stages (`PIPE_RENAME=1`) + deep 6-stage scalar FPU + Tile-L0 Flash-Invalidate, and (2) adding **Asymmetric `3 LSU (2 Load + 1 Store)` (`CORE_LSU_2L1S`)** matched to real code's `~2:1` Load:Store instruction mix — followed by the integrated **`master` (`81a2858f`)** signoff combining Wave 15A-3 with Wave 15A-2's **11-stage split `53×53` scalar `mosaic_fpu`**:

| Configuration (Spike-Golden `ZERO QEMU`, Exact `timed_instret`) | `W4-MCU` `cm_rva23` (`Δ%`) | `W4-MCU` Geomean IPC (`Δ%`) | `W4-MPU-STD (SQ=24)` `cm_rva23` (`Δ%`) | `W4-MPU-N1 (SQ=32)` `cm_rva23` (`Δ%`) | `mosaic_rename W4` `N45` / `Sky130` `Fmax` | `mosaic_fp_unit` `N45` / `Sky130` `Fmax` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **1. Wave 14C Baseline (`3e4a9125`)** | `8.8555` *(ref)* | `2.0054` *(ref)* | `8.9811` *(ref)* | `8.9916` *(ref)* | `168.3` / `41.0 MHz` | `259.3` / `61.4 MHz` |
| **2. W15A-3 Pre-3LSU** *(2-stg Rename + 6-stg FPU + L0 FlashInv)* | `8.7887` (`-0.75%`) | `1.9894` (`-0.80%`) | — *(ablated on W4-MCU)* | — *(ablated on W4-MCU)* | `368.9` / `82.7 MHz` (`2.19×`) | `396.2` / `~90 MHz` (`1.53×`) |
| **3. W15A-3 Full (`c263457a`, `+ 3 LSU: 2L+1S`, 6-stg FPU)** | **`9.0262`** (**`+1.93%`**) | `2.0004` (`-0.25%`) | **`9.1613`** (**`+2.01%`**, GM `+0.34%`) | **`9.1705`** (**`+1.99%`**, GM `+0.01%`) | `368.9` / `82.7 MHz` (`2.19×`) | `396.2` / `~90 MHz` (`1.53×`) |
| **4. Integrated Wave 15A `master` (`81a2858f`, `+ 11-stg Split FPU`)** | **`9.0262`** (**`+1.93%`**) | `1.9807` (`-1.23%`, `fp_vec -6.4%`) | **`9.1613`** (**`+2.01%`**, GM `-0.48%`) | **`9.1705`** (**`+1.99%`**, GM `-0.50%`) | **`386.4` / `94.2 MHz` RT** (**`2.30×`**; `CKPT=4`: `395.1 MHz`) | **`645.2` / `145.5 MHz` RT** (**`2.49×` / `2.37×`**) |

- **ECE 552 Iron Law Lesson:**
  1. Splitting 8-lane `mosaic_rename` into 2 stages cost only **`-0.75%`** raw `CoreMark` IPC (`+1` cycle redirect penalty) while buying **`2.30×` higher Rename Fmax** (`0.9925 × 2.30 = 2.28×` rename-limited throughput!).
  2. Adding **Asymmetric `3 LSU (2 Load + 1 Store)`** (`{L+L+S, L+S+L, S+L+L}` dispatch) avoided the 3-read-port SRAM bloat of a symmetric 3-LSU design (keeping 4-bank `1RW` Tile-L0 at `<= 2R + 1W`!) while **more than recovering the pipeline-depth tax** — pushing flagship **`W4-Chimera-MPU-N1` to `9.1705 CM/MHz` (`+1.99%`)** and **`W4-Chimera-MPU-STD` to `9.1613–9.1660 CM/MHz` (`+2.01%..+2.09%`)** ON TOP of `2.30×` Rename Fmax and `+65.7%` Tile-L0 Fmax!
  3. Integrating Wave 15A-2's **11-stage 2-phase split scalar FPU** into `W4+` trades only `-2.2%..-3.1%` raw `fp_vec` IPC on `W4-Chimera-MPU` (`-0.48%..-0.50%` 6-benchmark geomean; `0.00%` integer CoreMark impact!) to lift `mosaic_fp_unit` from `259.3 → 645.2 MHz` (`N45`, **`2.49×`**) / `61.4 → 145.5 MHz` (`Sky130HD` RT, **`2.37×`**) — yielding **`~2.41×` net real-time FP/Vec throughput** under the Iron Law!

---

### 2.2 Amdahl's Law & Functional Specialization (VPU FP64 Removal & `VEC_FP64_MODE`)

ECE 552's **Amdahl's Law** teaches two complementary rules: *make the common case fast*, and *do not spend half your silicon die area accelerating a rare case that drags down the common case's clock frequency*.

- **The Measured Problem (Wave 14C `3e4a9125`):** `mosaic_vpu_pipe128` consumed **`334.1 kGE` (`L1`, 128b) / `635.1 kGE` (`L2`, 256b)** on `Nangate45` (`357.2 / 681.2 kGE` on `Sky130HD`) and stalled at `408.3 / 398.6 MHz` N45 (`86.2 / 87.4 MHz` Sky130HD) solely because each 128-bit lane instantiated **`2×` full `53×53` FP64 FPU arrays** (`~160 kGE`/lane — nearly **50% of total VPU silicon**!).
- **The Verified Specialized Architecture (Wave 15A-2 Merged `master` `81a2858f`):**
  - Dense throughput FP64 vector/matrix compute belongs in a future dedicated **integrated GPU / SIMT compute accelerator** (`MR-X` class), not replicated inside every general-purpose CPU tile.
  - Inside CPU vector tiles (`W4-HP`, `W2`, `W1-DSP`), the common case (`INT8/16/32/64` + **`FP16` (`Zvfh`) / `BF16` (`Zvfbfwma`) / `FP32`** via `4×`/`8×` compact `24×24` FMA lanes + **`W3C WebAssembly` `v128` SIMD**) stays native **`II=1.00`** (`1,430/1,430` `tb_vpu_pipe128` PASS across `L1/L2 × M0/M1`).
  - **Directly Measured OpenROAD STA Results (`master` `81a2858f`, `0` `$mod`/`$div`/`$dlatch`):**
    - **`VEC_FP64_MODE = 1` (`SPLIT_2PHASE`, default, bit-exact `RVA23`/`Zve64d`):** `L1` drops **`334.1 → 175.27 kGE (-47.5%, -30.8% FFs, -24.8% power)`** while jumping to **`569.8 MHz` N45 (`+39.6%`) / `159.5 MHz` Sky130HD RT (`+85.0%`)**; `L2` drops **`635.1 → 307.46 kGE (-51.6%, -26.1% FFs, -27.2% power)`** at **`509.7 MHz` N45 (`+27.9%`) / `138.4 MHz` Sky130HD RT (`+58.4%`)**!
    - **`VEC_FP64_MODE = 0` (`TRAP`, ultra-lean MCU):** `L1` drops to **`148.79 kGE (-55.5%, -37.0% FFs, -31.3% power)` @ `547.0 MHz` N45 / `138.3 MHz` Sky130HD RT**; `L2` drops to **`281.13 kGE (-55.7%) @ 549.1 MHz` N45 / `131.9 MHz` Sky130HD RT**!
    - Meanwhile, native scalar FP64 (`D` + `Zfa` + `Zfh` + `Zfbfmin`) stays full-rate `II=1` in the 11-stage split scalar `mosaic_fpu` (**`742.9 MHz` N45 / `170.0 MHz` Sky130HD RT**, `432/432` `mosaic_fpu_zfh_bf16_tb` PASS across all 4 modes).

---

### 2.3 Classic Out-of-Order Microarchitecture Realized in Verified Silicon

Every classic ECE 552 OoO mechanism below is implemented, Spike-golden verified (`ZERO QEMU`), and backed by SymbiYosys formal proofs + negative-control mutants in MosaicRV:

| ECE 552 Mechanism | MosaicRV Implementation (`rtl/core/`) | Hardware Design & Subtle Invariant | Verified Silicon & Formal Evidence |
| :--- | :--- | :--- | :--- |
| **Store-Set Memory Dependence Prediction (`SSIT + LFST`)** | `g_mdp_ssit_lfst` in `mosaic_core.sv` (`256×6b` reset-free `mdp_ssit_mem` + `256b` valid + `64`-ent `mdp_lfst_rob_q`) | Predicts only true load-store address aliases, serializing dependent pairs without stalling independent loads or incurring repeated memory-order replay flushes. | Combined w/ Move/Zero-Elim in Wave 14C: **`+5.3%..+6.4%` CoreMark** across `W4`–`W8`, pushing `W8` past **`10.11 CM/MHz`** (`3e4a9125`). |
| **Zero-Cycle RAT Move & Zero-Idiom Elimination** | `mosaic_rename.sv` (`RAT[rd] ← RAT[rs1]`, zero-idioms mapped to `p0`) | Eliminates `~8–14%` of dynamic integer ops with **0 IQ slots, 0 ALU cycles, 0 PRF writes, and `0` extra FFs**. Must preserve exact PRF refcount / free-list bookkeeping across speculative branch checkpoints! | **`13/13` rename negative-control mutants KILLED** (incl. `MOSAIC_RENAME_MUTANT_BR_CKPT_NO_FREED_SINCE` on both `PIPE=0` & `PIPE=1`!). |
| **Speculative Load Reordering Under Dynamic `Ztso`** | `mosaic_ztso_snoop.sv` / `w4_ztso_snoop_banked.sv` + M-mode CSR `0x7C1` (`mcfg_ztso`) | Never serializes load issue under TSO! Issues loads OoO and snoops coherence invalidations against completed-unretired younger loads in `u_lq`, replaying only the oldest violator on conflict. Masked (`0.0%` overhead) under default `RVWMO` (`mcfg_ztso == 0`). | `formal/ztso_lq_snoop.sby` **`4/4` PASS** (`MOSAIC_ZTSO_MUTANT_SKIP_SNOOP_REPLAY` KILLED); `w4_ztso_snoop_banked` closes **`271.1 MHz` Sky130 / `335.6 MHz` IHP** (`81a2858f`). |
| **Native 128-Bit `Zacas` `amocas.q` Lock Atomicity** | `mosaic_amo_unit.sv` / `w4_amo_unit_pipe240.sv` | Replaces livelock-prone `LR/SC` retry loops with single-transaction atomic CAS (`b/h/w/d/q`). Pipelining the CAS compare (`w4_amo_unit_pipe240`) must hold `cas_lock_o == 1` unbroken across the extra `CAS_CMP` stage! | `10.43 kGE @ 744.0 MHz` N45 (`3e4a9125`); `7/7` `amocas.q` scenarios PASS on `p3` & `W4-MCU` `3 LSU`; `formal/zacas_atomicity.sby` **`4/4` PASS** (`mutant_nonatomic` KILLED); `4,000` txns / `800` quad-128b `0` lock drops (`81a2858f`). |

---

### 2.4 Cross-Node Physical Leverage (`130nm → 90/45/40/28/20/14nm`)

Because CMOS clock period scales as `T_clk ≈ T_seq_clk + N_FO4 × τ_FO4(node)`, **logic depth in FO4 (`N_FO4`) is a process-independent architectural invariant**:
- Closing **`14–16 FO4`** under real post-route wire parasitics on open **`130nm`** (`242–267 MHz` on `Sky130HD` and `311–336 MHz` on `IHP SG13G2` across all `16/16` hardened product macros on merged `master` `81a2858f`) exposes every deep mux, carry chain, high-fanout net, and wide comparator *before* ever paying commercial foundry NRE.
- Porting that exact same `14–16 FO4` RTL across finer nodes directly yields analytical frequency scaling of **`450–550 MHz` (`90nm`) → `850–1,050+ MHz` (`45/40nm`) → `1.5–2.2+ GHz` (`28/24/20nm`) → `2.8–3.5+ GHz` (`14/12/7nm`)** with **zero RTL microarchitectural rewrites** (analytical `FO4` projections per §10.3; detailed budget in [`wave15-w4-scalable-pod-sky130-240mhz-roadmap.md`](wave15-w4-scalable-pod-sky130-240mhz-roadmap.md) §2).

---

### 2.5 Wave 15B Measured Silicon Case Studies (`master` `949e6fd9` — Combinational `/` Elimination, 5-Metal Routing & Cross-Slice Co-Steering)

Wave 15B ([`wave15b-w2-w4-pod-fusion-ihp-sg13cmos5l-fullcore-pnr-verification.md`](wave15b-w2-w4-pod-fusion-ihp-sg13cmos5l-fullcore-pnr-verification.md)) delivered three additional real-silicon ECE 551 / ECE 552 textbook demonstrations:

1. **ECE 551 — Hidden Combinational `/` & `%` vs. Textbook 5-Stage Canonical Assembly (`w1_mosaic_mcu_wb_macro`, `ab600401`):**
   - Synthesizing the legacy bring-up stub `mosaic_bringup_core.sv` (whose inline `muldiv_eval()` uses raw 64-bit `/` and `%`) exploded to **`144,816` raw cells, `2 $div` + `2 $mod` + `4 $mul`, and `1,337` logic levels (`~5–6 MHz` on 130nm)**—proving synthesis cannot "auto-FSM" a combinational 64-bit divider.
   - Re-assembling a textbook 5-stage (`IF→ID→EX→MEM→WB`, **single-cycle `mosaic_alu`**, zero over-pipelining) RV64IM+Zicsr core from canonical `rtl/core/` blocks (`mosaic_decoder`, `mosaic_alu`, iterative `64×16` Booth-CSA `mosaic_muldiv` with `0` `$div`/`$mod`/`$mul`, `mosaic_branch_*`, `mosaic_interrupt`, `mosaic_chimera_ctrl`, `w4_chimera_mpu_wishbone_bridge`) achieved **`119/119` bit-exact differential equivalence** and closed real `0`-DRC / `0`-Hold post-route OpenRCX P&R at **`217.4 MHz` (`IHP SG13G2`) / `216.3 MHz` (`IHP SG13CMOS5L`) / `723.1 MHz` (`Nangate45`) / `104.7 MHz` (`Sky130HD`, `2.07×` slower stdcells)**.
2. **ECE 551 — 5-Metal (`M2–M4`) vs. 7-Metal (`M2–M5`) Physical Co-Design (`IHP SG13CMOS5L` vs. `IHP SG13G2`):**
   - Disciplining RTL locality, `max_fanout 8` buffering, and clean 4-edge pin ordering allowed both the `5/5` per-bus macros (`316.9–343.6 MHz`, `0` DRC) and the complete `111 kGE` `w1_mosaic_mcu_wb_macro` full core (`216.3 MHz`, `0` DRC, `+0.194 ns` hold) to route strictly on **3 signal layers (`M2–M4`, `TopMetal1 = 0 µm`)** with only **`-0.5%` Fmax delta** vs. 7-metal `IHP SG13G2` (`217.4 MHz`), unlocking lower-cost Window-1 5-metal prototyping.
3. **ECE 552 — Cross-Slice Producer-Consumer Co-Steering (`pod_steer_c`, `f8f2668f`) & Bidirectional Split Role-Swap (`f4e6386a`):**
   - On `W4 Pod` (`2×W2↔W4`), naive Round-Robin fused dispatch suffered **`405`** 1-cycle cross-slice ring forwarding stalls and delivered only **`1.036×`** speedup over single-slice `W2` (`1,185 → 1,144` cycles). Adding a compact 32-entry last-writer tracker (`rd_slice_q[0:31]` + 1-cycle freshness `rd_fresh_q`) crushed cross-slice stalls **`405 → 1` (`-99.8%`)**, lifting fused speedup to **`1.595×` (`743` cycles, `+54.0%` over naive RR)** (`W2 Pod`: `1.626× → 1.877×`, stalls `165 → 1`).
   - Meanwhile, `mosaic_chimera_pod_fe` proved via unbounded k-induction (`formal/chimera_pod_isolation.sby` `4/4` PASS, `mutant_cross_bleed` KILLED) and live simulation that two symmetric slices can run `Native RVA23 || Isolated Wasm` concurrently with **`0` real-time stalls** and **dynamically swap RV ↔ Wasm roles live without reset**.

---

## Part III — MosaicRV RTL & Microarchitecture Review Checklist (Wave 15B+ Engineering Standard)

Before committing any new datapath, pipeline split, or timing-closure PR in MosaicRV, verify all six gates and document the optimization with pedagogical inline RTL comments:

1. **Bottleneck Diagnosis Comment:** State the exact pre-change critical path (e.g., `53×53` single-cycle carry chain, `8`-lane chained RAW scan, multi-field context tag compare, `O(N)` priority mux, or high-fanout buffer tree).
2. **Structural Fix Rationale:** Explain *why* the topology flattening, tree reduction, arithmetic identity, or stage split removes logic levels without blindly over-pipelining.
3. **Explicit Stage-Boundary Contract:** Document added cycle latency, backpressure (`valid`/`ready` or stall freeze), exact flush/squash behavior (proving `0` leaked tags or dropped bus locks), and area/Fmax/IPC trade-off.
4. **ECE 551 Synthesis Hygiene:** `0` `$mod`/`$div`/`$dlatch`; reset-free payload arrays + compact resettable valid vectors (`slang-tidy` `[RegisterHasNoReset]` PASS); balanced `O(log N)` trees; consistent `dont_use` Liberty filtering; replicated high-fanout control flops.
5. **ECE 552 Iron Law & Amdahl Gate:** Quantify net `IPC × Fmax` via controlled ablation on Spike-golden (`ZERO QEMU`) benchmarks (`0` invariant violations, exact `timed_instret`) rather than guessing from Fmax or IPC alone.
6. **Formal + Negative-Control Proof:** Every security, ordering, atomic, or rename invariant must have both a passing SymbiYosys/unit proof AND a verified negative-control mutant that gets KILLED when the guard is disabled.
