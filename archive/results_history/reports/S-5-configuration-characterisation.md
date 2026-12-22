# S-5 — Characterising a Kunminghu-like configuration of this generator

Plan item `docs/scalability-plan.md` §5 S-5: *"Characterise a Kunminghu-like configuration of this
generator and publish the table | the workloads, the toolchain pin, the measurement definition and
the numbers, with the honest-normalisation rule of §4 stated on the same page."*

**Verdict, stated first: a Kunminghu-like configuration cannot be instantiated today, so S-5's
literal deliverable — a matched table of this generator at Kunminghu widths against Kunminghu's
published numbers — cannot be produced on this machine.** This report records *why*, axis by axis
and cap by cap (§1–§2), then does the part that *is* measurable: it characterises the machine as
built on the workloads the repository already has, states the toolchain pin and the measurement
definition, and computes the normalised metrics §4 rule 2 permits, with their formulas (§3–§6).
§7 states what is **not** claimed and why; §8 lists the parts of S-5 that are not measurable here.

This is a measurement report. No RTL was changed and no shipping profile was changed. The only
variant builds used are the repository's own `-D` measurement switches
(`tools/run_memscale_measure.py`), named where they are used.

All measurement was taken on a clean RTL tree at `HEAD = 2f9394ae159c6b313967ab460f20b25dbf5ea186`
(`git status --porcelain rtl/` empty at run time, 2026-10-03).

---

## 1. What "Kunminghu-like" would require

The comparison target is the published *Typical Configurations* for XiangShan Kunminghu V2
(<https://docs.xiangshan.cc/projects/user-guide/en/kunminghu-v2/typical-configuration/>, read
2026-10-01 per the plan), summarised in-repo in `docs/scalability-plan.md` §4 and
`docs/core-block-diagram.md` §6.1/§6.3:

| Kunminghu V2 published | value |
|---|---|
| Pipeline stages | 13 |
| Decode / rename / commit | 6 / 6 / 8 |
| ROB | 160 |
| RAB (branch buffer) | 256 |
| Physical registers (Int / FP / Vector) | 224 / 192 / 128 |
| LQ / SQ | 72 / 56 |
| Issue queues (Int / FP / Mem) | 24×4 / 18×3 / 16 |
| L1I / L1D | 64 KB / 128 KB (configurable) |
| L2 / L3 | 512 KB–1 MB 8-way / 2–16 MB |
| INT execution | 4 ALU (2 with MUL/BKU) + 4 BJU |
| FP execution | 5 pipes (2 FDIV) |
| Memory execution | 3 LDU + 2 STA + 2 STD |
| Vector execution | 5 pipes |

A matched comparison under §4 rule 1 would have to instantiate **this generator** at
decode 6, rename 6, commit 8, ROB 160, ≥4 ALU, ≥1 FP pipe set and L1 64 KB / 128 KB, on the same
workload, the same toolchain and the same measurement definition. §2 shows which of those this
generator can and cannot build.

## 2. What the generator can actually instantiate today, axis by axis

Two gates must agree on every axis: the JSON schema (`config/schema/geometry.schema.json`) and the
semantic rules in `tools/mosaic/config_check.py::_check_geometry`, with the RTL refusing some widths
at elaboration. As §2.1 shows, the gates do **not** catch every axis: some counts pass both and then
build a smaller machine. The third column is the cap that actually binds.

| Axis | p1 value | Legal range today | What caps it (file:line) |
|---|---|---|---|
| `frontend.decode_width` | 2 | schema 0–16; gate requires `>= 1` and `>= rename_width` | Front end delivers **at most one instruction per cycle** — `mosaic_fetch.sv:281-286` has a single `out_valid/out_pc/out_bits/out_len` delivery port, so a wider decode group only fills over more cycles. Schema: `geometry.schema.json:32-37`; consumed: `tools/gen_manifest.py:149`, `rtl/core/mosaic_core.sv:115,2369-2384`. The width is legal but not feedable. |
| `frontend.idec_queue_entries` | 32 | 2–64, `>= decode_width` | Generated, real knob. Schema: `geometry.schema.json:38-42`; `gen_manifest.py:151`. |
| `rename.rename_width` | 2 | **enum `[1, 2]`** | Schema enum `geometry.schema.json:51-55`; semantic rule rejects `>2` `config_check.py:1083-1090`; RTL elaboration guard `mosaic_rename.sv:807-812`. Reason: the decoded queue pops two lanes, the ROB has two allocation ports, the retire path is two wide. |
| `rename.dispatch_width` | 2 | **enum `[1, 2]`** | Schema `geometry.schema.json:56-60`; rule `config_check.py:1092-1097`; guard `mosaic_dispatch.sv:2176-2181`. |
| `rob.commit_width` | absent → **2** | schema 0–256; gate requires `>= 2` and `<= 2·max_uops_per_macro` (=16) | **Gate accepts more than the RTL can feed.** `gen_manifest.py:161-162` emits `MOSAIC_RETIRE_WIDTH`, but the core wires exactly **two** retire lanes from the ROB into `mosaic_retire` — `mosaic_core.sv:7060-7070` passes the 2-bit `{rob_head1_valid, rob_head_valid}`; the ROB's in-order pop has lane 0 and lane 1 only (`mosaic_rob.sv:258-284`). A declared `commit_width=8` therefore passes schema and `config_check.py:1108-1119` but cannot be fed. |
| `rob.entries` | 64 | 8–4096, **power of two** | Power-of-two pointer/wrap rule `config_check.py:976-981`; also `>= max_uops_per_macro` (8), `>= 2·rename_width`, and `int_prf.entries − 32 >= rob.entries` (`config_check.py:1160-1167`, `1041-1050`). |
| `int_prf` entries/banks/ports | 96 / 4 / 1 | entries 32–4096, banks 1–16, ports enum `[1,2]`; `entries % banks == 0` | entries and banks are generated and consumed (`mosaic_core.sv:93,128`); the depth is bound by the journal rule above. `ports_per_bank` is schema-required but **not emitted by `gen_manifest.py` and not consumed** — the PRF has one port per bank. `geometry.schema.json:83-90`. |
| `fabric.clusters` | 2 | schema 1–8, must equal the profile's `clusters` | **Declared but not instantiated**: `MOSAIC_CLUSTERS` is emitted (`gen_manifest.py:120`) but never referenced by `mosaic_core.sv`; two clusters are instantiated explicitly (`u_c0`/`u_c1`, `mosaic_core.sv:3647,3733`). The count only sizes the lease-allocator and result-FIFO port tables. `config_check.py:1052-1058` checks it against the profile, not the RTL. |
| `fabric.iq_entries_per_cluster` | 8 | 2–64, `>= dispatch_width` | Generated and consumed as the issue-queue depth (`mosaic_cluster.sv:58`, `mosaic_iq.sv:245`). Real knob. |
| `fabric.alu_per_cluster` | 1 | schema 1–4 | **Declared but not instantiated**: `mosaic_cluster.sv:274` instantiates exactly one `mosaic_alu`; the count only sizes port tables (`mosaic_lease_alloc.sv:187-190`, `mosaic_result_fifo.sv:236`). Declaring 4 passes the gate and builds one ALU per cluster. |
| `fabric.mul_div_units` | 1 | schema 1–4 | **Declared but not instantiated**: one `mosaic_muldiv` (`mosaic_core.sv:3827`); the count sizes port tables only. |
| `fabric.fp_units` | 1 | **enum `[1]`** | Schema `geometry.schema.json:98-102`; gate rejects 0 and >1 `config_check.py:1270-1284`; RTL guard `mosaic_core.sv:3933-3940`. Reason: every OP-FP macro reaches the one shared unit through cluster 0's single issue-queue grant port, and the one FP completion shares writeback port 2 with MUL/DIV. |
| `fabric.vec_units` | 1 | **enum `[1]`** | Schema `geometry.schema.json:103-107`; gate `config_check.py:1284-1292`; RTL guard `mosaic_core.sv:3941-3945`. Reason: one engine owns one descriptor, one VRF read slot and write port, and resolves the one macro at the ROB head. |
| `lsu.units` | 1 | schema 1–4, `lq/sq >= units` | **Declared but not instantiated**: one `mosaic_lsu_endpoint` (`mosaic_core.sv:8165`), and the load queue issues one load at a time (`results/reports/memory-subsystem-scale.md` §3). The count sizes result-FIFO producer ports only. |
| `lsu.lq_entries` / `sq_entries` | 8 / 8 | 2–128 each | Generated. |
| `caches` line/sets/ways/mshrs | 64 B / 32 / 4 (8 KB per side) / 4 | line enum `[32,64]`; sets 1–8192; ways 1–16; ways ≤ sets; mshr 1–32 | Generated, real knob; the schema allows up to 8192×16×64 = 8 MiB per side, but nothing beyond 8 KB has been instantiated or re-validated. Schema `geometry.schema.json:129-136`; rules `config_check.py:1210-1250`. |
| `frontend.fetch_outstanding` | 4 | 1–16 | Generated. |
| `frontend.btb/bpu/ras` | 128 / 1024 / 16 | 1–4096 / 1–65536 / 1–256 | Generated. |
| `pmp.entries` | 16 | enum `[0, 16, 64]` | Priv v1.12 2.7.1; `geometry.schema.json:157-165`. |

L1 size today: `l1i_sets × l1i_ways × line_bytes = 32 × 4 × 64 = 8192 B` per side, and the same for
L1D. p1 advertises neither F/D nor V (`config/profiles/p1.json`), so the FP-pipe and vector-pipe rows
have no counterpart in this build at all; p2/p3 add a vector *geometry* block but still cap
`vec_units` at 1.

### 2.1 Consequently, what a matched comparison would require that this machine does not have

| Kunminghu V2 needs | MosaicRV today | Matched? |
|---|---|---|
| decode 6 | 2; wider is schema-legal to 16 but the front end supplies ≤1 instruction/cycle | **not feedable** |
| rename 6 | enum `[1,2]` | **impossible** |
| dispatch 6 | enum `[1,2]` | **impossible** |
| commit 8 | gate accepts 8; the ROB→retire wiring has two lanes | **gate/RTL gap; not feedable** |
| ROB 160 | 64; 160 is not a power of two, so the gate refuses it (128 or 256 would be legal) | **impossible at 160** |
| Int PRF 224 | 96; 224 is schema-legal, but only matters with a matched window | legal, window unmatched |
| L1I 64 KB / L1D 128 KB | 8 KB / 8 KB; larger is schema-legal, not instantiated or re-validated | **not instantiated** |
| 4 INT ALU | 2 (one `mosaic_alu` per cluster, two clusters hard-wired); `alu_per_cluster>1` passes the gate but does not replicate ALUs | **declared only** |
| FP 5 pipes | enum `[1]`; p1 has no F/D | **impossible** |
| vector 5 pipes | enum `[1]`; p1 has no V | **impossible** |
| L2 / L3 | none — the platform map has RAM, boot ROM, CLINT/MSIP, UART and the test-harness word, and no cache hierarchy beyond the two L1s | **absent** |
| 3 LDU / 2 STA / 2 STD | `lsu.units` is declared but one `mosaic_lsu_endpoint` is instantiated, and the load queue issues one load at a time | **declared only** |
| 13 pipeline stages | not characterised; pipeline depth is not a generator axis | **not measurable here** |

Four axes that define the target are **enums capped at 1–2 by the RTL itself** (rename, dispatch,
`fp_units`, `vec_units`); the retire path is wired two lanes; the exact ROB depth 160 is refused by
the power-of-two rule; the decode width is limited by what the fetch path can deliver; and the
cluster / ALU / MUL-DIV / LSU **counts are declared in the schema and the generated package but do
not instantiate more units** — declaring them passes the gate and builds the same two-cluster,
one-ALU-per-cluster, one-MUL/DIV, one-LSU datapath. There is therefore **no configuration of this
generator that is matched to Kunminghu V2**, and no matched absolute-IPC comparison is possible on
this machine today.

## 3. The configuration actually instantiated (p1)

Read back from the generated package `build/p1/rtl/mosaic_cfg_pkg.svh` (single source:
`config/geometry/p1.json` via `tools/gen_manifest.py`):

| | value |
|---|---|
| XLEN / harts / clusters | 64 / 1 / 2 |
| architecture | RV64 I, M, A, C, Zicsr, Zifencei, Zicntr, Zihpm, Zicond, Zmmul, Zaamo, Zalrsc, Zicbom, Zicbop, CMO (no F/D, no V) |
| fetch outstanding / BTB / BPU / RAS / target quantum | 4 / 128 / 1024 / 16 / 32 bits |
| decode width / decoded queue | 2 / 32 |
| rename / dispatch / retire | 2 / 2 / 2 |
| ROB / max uops per macro | 64 / 8 |
| integer PRF / banks / ports per bank | 96 / 4 / 1 |
| IQ entries per cluster / ALU per cluster / MUL-DIV / result FIFO | 8 / 1 / 1 / 2 |
| FP units / vector engines | 1 / 1 |
| LSU units / LQ / SQ | 1 / 8 / 8 |
| L1 line / L1I sets×ways / L1D sets×ways / MSHRs | 64 B / 32×4 (8 KB) / 32×4 (8 KB) / 4 |
| RAM | 2 MiB at `0x8000_0000` |

The perf harness itself reads these back from the DUT and asserts they are identical in every cell
of its run; its `RESULT` line reports the bundle:

```
resources=rob=64 iq=8 prf=96 banks=4 clusters=2 l1=64B/32sets/4way lanes=8 reset=8 vlenb=16
```

## 4. The workloads

Fixed in `sim/unit/tb_core_perf.cpp` (construction at lines 418, 464, 572, 666), each run from reset
to its own park instruction under one seed:

| workload | what it is | what it exercises |
|---|---|---|
| `alu_chain` | a dependent ALU chain with a non-commutative op, a 48-iteration branch loop and two loads | scheduler / steering; the ALU-only control |
| `stream` | I-060's streaming program, copied verbatim | the L1 and the locality structures; the cache-size normalisation pair (§6) |
| `vec_stream` | a vector contiguous load/add/store at `e16,m1` (vl = 8) | coalescing and the lane quota |
| `pair_burst` | a branch-free `mul`/`add` burst per iteration (`mul` on the shared MUL/DIV, `add` on the other cluster) | the two-wide allocation/insert path |

## 5. Toolchain pin and measurement definition

**Toolchain (the simulator, which is what the numbers are made of):** Verilator **v5.052**,
tag object `efa4927be48e75c3cd08fc848b198d1d9d237f00` → commit
`ea338be98e1e838d3518809ce8899f85a009963c`, tag date **2026-09-05** (`docs/validation-plan.md:26`,
`docs/references.md` VR-008). The running binary self-reports `Verilator 5.052 2026-09-05`
(`results/unit/perf.equal_resource_compare/p1/result.json`). C++ host: Apple clang 21.0.0.0;
macOS/arm64 (darwin 25.6.0). Python 3.14.7 is only the driver — it does not enter the numbers.

**Measurement definition (stated so the numbers can be recomputed):**

* **DUT:** `mosaic_core_tb` wrapping `mosaic_core`, built from `tests/unit/registry.json`, profile
  **p1**, single hart, Verilator `--cc --exe --build -O2` release build.
* **Cycles** are Verilator *simulation cycles* of this RTL from reset to the workload's park
  instruction, at `--seed 1 --max-cycles 4000000`. They are **not frequency-scaled time**, and no
  warmup is subtracted.
* **Retired instructions** are counted from the DUT's architectural retire event stream (the
  harness compares the stream field by field through the park instruction); `IPC = retired
  instructions ÷ cycles`.
* **Memory requests** are bus beats *accepted* on the instruction and data ports
  (`imem_beats = imem.accepted()`, `dmem_beats = dmem.accepted()`, `tb_core_perf.cpp:928-929`).
* The harness asserts, per cell, that the resource bundle is unchanged and that the architecture
  (retire stream + signatures + memory result) is identical across configurations. It reports
  architectural IPC; micro-op issue rate is a separate column (`issue/cyc`) and is not IPC here.

## 6. The numbers, and the normalised metrics of §4 rule 2

### 6.1 As-built characterisation — p1 baseline

Command (fresh run, 2026-10-03T06:33:22Z):

```
python3 tools/run_unit.py --profile p1 --case perf.equal_resource_compare
```

The `baseline` column (every policy switch off — this is the machine's configuration, not one of
the seven policy variants):

| workload | cycles | insns | IPC | dmem beats | imem beats |
|---|---|---|---|---|---|
| `alu_chain` | 3373 | 538 | 0.159 | 40 | 32 |
| `stream` | 3458 | 363 | 0.104 | 230 | 48 |
| `vec_stream` | 1436 | 68 | 0.047 | 56 | 32 |
| `pair_burst` | 2777 | 104 | 0.037 | 32 | 48 |

The run reports `PASS`, 188 checks, `arch_identical=yes`, and a byte-identical resource bundle in
all 28 cells (4 workloads × 7 configurations). The seven configurations are *policy* switches on one
elaborated core (steering, LLB, prefetch, both, coalescing, lane quota) — they are not geometry
changes and are not used in this characterisation.

### 6.2 The normalised metrics §4 rule 2 permits, and their formulas

With `I` = retired instructions, `C` = cycles, `ROB` = `rob.entries`, and `L1_bytes` =
`l1i_sets·l1i_ways·line_bytes + l1d_sets·l1d_ways·line_bytes`:

* **IPC** `= I / C`
* **IPC per ROB entry** `= (I / C) / ROB` — here `ROB = 64`
* **IPC per kilobyte of L1** `= (I / C) / (L1_bytes / 1024)` — here `L1_bytes = 16384`, i.e. 16 KB
  (8 KB I + 8 KB D)
* **Instructions retired per issued memory request** `= I / (imem_beats + dmem_beats)`

| workload | IPC | IPC/ROB | IPC/KB L1 (16 KB) | insns/(imem+dmem) | requests |
|---|---|---|---|---|---|
| `alu_chain` | 0.159 | 0.002484 | 0.009938 | 7.472 | 72 |
| `stream` | 0.104 | 0.001625 | 0.006500 | 1.306 | 278 |
| `vec_stream` | 0.047 | 0.000734 | 0.002938 | 0.773 | 88 |
| `pair_burst` | 0.037 | 0.000578 | 0.002312 | 1.300 | 80 |

A fifth normalised form is also computable and is the one that says what a wide-allocation core is
actually doing: **architectural instructions per issued micro-op** `= IPC / issue_rate`, where
`issue_rate` is the harness's `issue/cyc`. On `alu_chain` (IPC 0.159, `issue/cyc` 0.130) that is
1.22; on `stream` (0.104 / 0.076) 1.37.

### 6.3 The normalisation trap, measured rather than asserted

§4 rule 2 permits these metrics *at unmatched configurations*, but the measurement shows they are
not a ranking either. The memscale arms rebuild the same harness with the L1 geometry and read path
switched by the repository's own measurement switches, defined by
`tools/run_memscale_measure.py` and documented in `rtl/core/mosaic_core.sv:138-148` and
`rtl/core/mosaic_cache.sv:386-397` (the current `p1` build is the `both` arm):

```
python3 tools/run_memscale_measure.py --out /tmp/s5-memscale-fresh.txt
```

The output was copied verbatim to `results/reports/S-5-memscale-fresh.txt`. Fresh run
(2026-10-03), `stream`, baseline configuration:

| arm | L1 (I+D total) | cycles | insns | IPC | IPC/KB L1 |
|---|---|---|---|---|---|
| `before` (256 B, blocking, `-DMOSAIC_MEM_SMALL_CACHE -DMOSAIC_CACHE_BLOCKING`) | 0.5 KB | 4232 | 370 | 0.087 | **0.174** |
| `size` (8 KB, blocking) | 16 KB | 3458 | 363 | 0.104 | 0.0065 |
| `mshr` (256 B, non-blocking) | 0.5 KB | 4232 | 370 | 0.087 | **0.174** |
| `both` (8 KB, non-blocking — shipping) | 16 KB | 3458 | 363 | 0.104 | 0.0065 |

Measured by cycles, the 8 KB cache is the faster machine (4232 → 3458, −18.3%). Measured by
**IPC per kilobyte of L1**, the 256 B cache looks **26.8× better** (0.174 vs 0.0065), because the
metric divides by the thing being reduced. IPC/KB falls monotonically as the cache grows on a
working-set-limited workload, and IPC/ROB rises as the ROB shrinks. **Neither normalised metric can
rank two machines of different resources; both are descriptive ratios that a resource reduction can
inflate.** §4 rule 2 allows them precisely because nothing else is defensible at unmatched
configuration — not because they authorise a comparison. No comparison is drawn from them here.

## 7. What is not claimed, and why

* **No absolute-IPC comparison against Kunminghu.** No matched configuration exists to instantiate
  (§2.1); p1 does not implement F/D or V that Kunminghu V2 does; the workload and toolchain are this
  project's, not a shared pinned pair. §4 rule 1 therefore does not apply and cannot be satisfied.
* **No speedup, and no "we are faster".** Every number above is cycles of *this* RTL on *these* four
  programs; nothing here is frequency-scaled, and no baseline other than this machine was run.
* **No matched-configuration claim.** None was instantiated. The axis table in §2.1 is the honest
  substitute for the table S-5 asks for.
* **No area, Fmax, energy or power number.** There is no synthesis or PnR flow on this machine:
  `tools/synth_check.py` is blocked by Yosys 0.9x parsing and physical characterisation is an
  H-package item — this is S-6's own recorded "not claimed", restated here so the same page carries
  it. `docs/platform-plan.md` requires post-route clock/WNS/TNS and a legal PDK for those, none of
  which exists here.
* **No pipeline-stage count.** Pipeline depth is not a generator axis and is not characterised; the
  "13 stages" row of the Kunminghu table has no measured counterpart.
* **No micro-op IPC.** The table reports architectural IPC; the harness's `issue/cyc` is micro-ops
  per cycle and is reported separately, never substituted.
* **No claim from a normalised metric alone** (§6.3): IPC/KB and IPC/ROB are reported as §4 rule 2
  defines them and are not read as a superiority statement.

## 8. What part of S-5 is not measurable here, explicitly

* **S-5's literal deliverable — "characterise a Kunminghu-like configuration" — is not executable.**
  Four defining axes are RTL enums capped at 1–2 (rename, dispatch, `fp_units`, `vec_units`); the
  retire path is wired two lanes; ROB 160 is refused by the power-of-two rule; decode width is
  feed-limited to the fetch path's ≤1 instruction/cycle; and the cluster / ALU / MUL-DIV / LSU
  counts are declared in the schema and generated package but do not instantiate more units (§2).
  There is also no L2/L3 and no multi-outstanding *allocation* path (the L1 MSHR holds several lines
  but the load queue issues one demand at a time; `results/reports/memory-subsystem-scale.md` §3).
  A configuration that is *not matched* is not a Kunminghu-like configuration, and comparing one
  would measure the parameters, not the design — §4's own point.
* **A wider L1 (64 KB / 128 KB) is schema-legal but was not instantiated.** Doing so would be a
  generator run plus a corpus re-validation, not a measurement of the shipping machine; this card
  is measurement-only and did not do it.
* **Frequency/area/energy**: not measurable (S-6; no synthesis/PnR flow).

### Recorded results used, and two discrepancies found

* **Fresh in this card:** the p1 `perf.equal_resource_compare` run (§6.1) and the four-arm memscale
  run (§6.3). Both commands are given above; the fresh perf evidence is in
  `results/unit/perf.equal_resource_compare/p1/run.log` + `result.json`, and the fresh memscale
  output is in `results/reports/S-5-memscale-fresh.txt`.
* **Read from recorded results:** the seven-configuration table and the resource read-back in
  `results/unit/perf.equal_resource_compare/p1/run.log` (the fresh run reproduced the previously
  recorded table and the same `RESULT` line: `baseline_cycles=3373/3458/1436/2777`). The fresh run
  rewrote that `run.log`/`result.json`, so what is on disk now is the fresh evidence.
* **Discrepancy 1 — the I-084 report text is stale.** `results/reports/I-084-equal-resource.md`
  describes 3 workloads, 132 checks and `l1=32 B / 8 sets / 1 way` (256 B). The current recorded
  `result.json`/`run.log` and the fresh run have **4 workloads, 188 checks and 64 B / 32 sets / 4
  ways** (8 KB) — the report text predates the memory-subsystem enlargement and the `pair_burst`
  workload. The geometry on this page is the current one; the I-084 text should be read as its
  pre-enlargement snapshot.
* **Discrepancy 2 — the recorded memscale `imem` column is stale.** In
  `results/reports/memory-scale-measure.txt` the `imem` beats are 36 (`before`/`mshr`) and 40
  (`size`/`both`); the fresh run gives 44 and 48 (+8), while `cycles`, `insns`, `IPC` and `dmem` are
  identical. The harness's exit drain was changed after that file was written. This page uses the
  fresh `imem` (44/48), which is also the value in the current perf `run.log`.
