# Wave 21 Verification & Silicon Ledger: Core 1RW/Fmax Hardening, True Dual-W2 `W4 Pod` Fusion, Interlocked `MoXOR-L2` + Cluster `TMR`/`RAS`, and `1..8`-Core SoC Cluster

- **Status:** **COMPLETE & ACCEPTED** (all 5 Wave 21 tracks + post-merge lint/SMT/MMU/Pod/STA fixes integrated cleanly on local `master`, `0` cross-branch merge conflicts, `docs/` untouched, strict `R01` clean).
- **Commit Lineage (atop Wave 20B.2 `d6ded1cf`):**
  1. `16013f4f` — Track 21-D: Industrial SoC peripherals (`ACLINT`, `PLIC`, `AIA APLIC+IMSIC`, `JTAG-DTM` + `Debug Module`, `UART16550`, `VirtIO-MMIO`), multi-hart contract schema (`1..16H`), neutral `40nm`/`22nm` node packs (`+6,867/-5`).
  2. `879d94fc` — Track 21-B: `P0-POD-0` closure — True Dual-W2 `W4 Pod` hardware fusion (`w4_pod_top.sv`, `mosaic_fused_dualcore.sv`, `mosaic_tile_l0_pod_coh.sv` sync 1RW tags, `MR-S-DCLS` `RET_W=4, D=2`, `tb_w4_pod_elf.cpp`, `pod_true_fusion_safety.sby`) (`+4,830/-477`).
  3. `9f87b61b` — Track 21-A: Explicit single-write-port 1RW `mosaic_cache_bank`, 2-stage `D0->D1` `mosaic_dispatch` & `L0->L1` `mosaic_load_queue`, `mosaic_core.sv` glue slimming & `ENABLE_LLB=GENERATE_UNCONV` (`mosaic_llb` retirement on production SKUs), `SYNC_PRED_SRAM=1` `mosaic_predictor`, 8-beat 64B `INCR` burst `w4_chimera_mpu_axi4_bridge` (`+6,428/-2,626`).
  4. `b3f9096d` — Track 21-C: Parameterized `mosaic_sram_1rw`/`mosaic_sram_1r1w`, interlocked `L0 <-> L1 <-> L2` `MoXOR-L2` (`mosaic_l2_xor_comp`, `mosaic_l2_bank`, `mosaic_l2_coh_dir`), 8-beat TL-C `w4_chimera_mpu_tilelink_bridge`, live dual-rail `mosaic_coh_sentinel`, and 4-tier `mosaic_cluster_xver_ras` (`PERF` / `POD_DCLS` / `CLUSTER_TMR` / `PEER_CROSS_AUDIT`) (`+8,468/-39`).
  5. `98128180` — Track 21-E: Unified parameterized `products/w4_chimera_mpu/cluster/w4_cluster_top.sv` (`NUM_CORES in {1,2,4,6(3-Pod),8}`, `NUM_BANKS in {2,4,8}`), `tb_w4_cluster_top.cpp`, `lint-cluster`/`sim-cluster` targets (`+4,700/-2`).
  6. `ff03190e` & `48a9e467` — Post-merge coordinator closures: `` `ifndef `` include guards for `--single-unit` `slang-tidy` (`141/141` modules clean) and 1-bit `MOSAIC_ID_W_HART==1` unsigned `HART0/1` parameter fix in `mosaic_smt_core.sv` and `mosaic_fused_dualcore.sv`.

---

## 1. Architectural Highlights & Differentiated Innovations

### 1.1 Interlocked `L0 <-> L1 <-> L2` `MoXOR-L2` Subsystem (`rtl/core/mosaic_l2_*.sv`)
Standing on the academic shoulders of Z. Pan & J. San Miguel (*XOR-Cache*, ISCA 2025 / *IEEE Micro* 2026), Tsai et al. (*Safecracker*, ASPLOS 2020), Hajiabadi et al. (*ZipLock*, ASPLOS '27), Moshovos (*RegionScout*, ISCA 2005), Pekhimenko et al. (*BDI*, PACT 2012), and Kim et al. (*Frugal ECC*, SC 2015), MosaicRV differentiates across the full cache hierarchy rather than deploying standalone mutable `A xor B` L2 storage (which would conflict with `Tile-L0` 1-cycle Flash-Invalidate and silent clean L1 evictions):
1. **16B-Quantum Zero-Adder 1-Gate `Star-XOR` + Immutable Domain-Private Templates (`T64`/`T512`):** 5 lossless encodings (`ENC_ZERO_0B` `ce=0`, `ENC_STAR_XOR_16B` 4:1, `ENC_TPL_XOR_16B` 4:1 including Sv48/16KB PTE `[25:10]` window, `ENC_STAR_XOR_32B` 2:1, `ENC_TPL_XOR_32B` 2:1, `ENC_RAW_64B`) with `0` carry adders, `STRICT_DOM_ISO=1` domain partitioning, `CONST_LAT_EN=1` constant decode latency, and `OPT_LOCAL_TPL_LINK` 2-beat/4-beat bus folding.
2. **`MoXOR-RAS` Zero-Cycle 256-Bit MBU Self-Healing:** In reliability modes (`ras_mode_i != 2'b00`), compressed `<=32B` lines store bit-inverted word-rotated mirror `H1 = ~rot64(H0)` in the upper half of the same 64B slot (`0` extra SRAM, `0` extra latency), surviving arbitrary 256-bit multi-bit upsets via 0-cycle failover + scrub; clean `RAW_64B` SECDED DBE triggers transparent miss-refetch; dirty `RAW_64B` mirrors across buddy way `(2k, 2k+1)`.
3. **`PRCT + SLO` Page-Epoch Directory & Non-Pow2 `1/2/3/4/6/8`-Master Arbitration:** Eliminates per-line full-directory bloat via 4KB/16KB Page-Region Coherence Table (`PRCT`) + Shared-Line Overlay (`SLO`), sound `PRIV_CORE(i) -> RW_SHARED_UNCERTAIN(prev_owner=i)` single-line targeted probe promotion (zero full-page flush), Pod-Elastic 3-cycle local fast-lane, TL-C 1.8.1 8-beat `size=6` bursts, Far Atomics (`RV64A`/`Zabha`/`Zacas`), `Ztso` snoop export, and masked doubled-vector rotating round-robin with `0` `$mod`/`$div`.

### 1.2 Configurable 4-Tier High-Reliability Cluster Cross-Verification (`mosaic_cluster_xver_ras.sv` + `mosaic_coh_sentinel.sv`)
- **`XVER_PERF (2'b00)`:** Full `1/2/4/6/8`-core SMP or `1/2/3/4`-Pod performance (`0` check overhead).
- **`XVER_POD_DCLS (2'b01)`:** Pairwise Pod Dual-Core Lockstep `(2k, 2k+1)` with runtime skew `D in {0, 2, 4}` and same-cycle external store clamp.
- **`XVER_CLUSTER_TMR (2'b10)`:** 3-Slice / 3-Pod 2-of-3 bitwise majority voter (`maj(a,b,c)`) with skew `D in {0, 2, 4}`, masking any single-slice Byzantine fault in **`0` stall cycles** while flagging online scrub; triple-disagreement asserts same-cycle `tmr_uncorr_fault_o` + `bus_clamp_o`.
- **`XVER_PEER_CROSS_AUDIT (2'b11)`:** Per-core rolling 64-bit primitive-polynomial `MISR-64` commit-trace cross-checker (`x^64 + x^4 + x^3 + x + 1`, pure XOR) with dynamic faulty-core fencing (`core_fenced_o` / `core_bus_en_o`) for graceful cluster degradation.
- **`mosaic_coh_sentinel`:** Live silicon dual-rail monitor checking SWMR, domain isolation, MoXOR-RAS uncorrectable faults, MSHR bounded-progress watchdog, and tag/PRCT parity in **`1.38 kGE SG13G2` / `94 FF` @ `371.8 MHz SS` (`1,698.1 MHz N45`)**.

### 1.3 True Dual-W2 `W4 Pod` Fusion (`P0-POD-0` Closed — `products/w4_chimera_mpu/rtl/w4_pod_top.sv`)
- Wraps two live canonical `RVA23` `mosaic_core` slices with `mosaic_tile_l0_pod_coh` (`4K+4K` SWMR <-> unified `8K` `pa[6]^pa[12]` 2-bank sync-tag 1RW SRAM), WB-L1D transition drain-flush barrier, and `RET_W=4, TIME_SKEW=2` `MR-S-DCLS` safety controller (`dcls_escaped_stores_o == 0`).

### 1.4 Industrial SoC Subsystem & Neutral Node Packs (`rtl/soc/` + `products/w4_chimera_mpu/nodes/`)
- Full `1..16`-hart `ACLINT` (Gray-code `ASYNC_RTC`), 64-source `PLIC`, `AIA` (`Smaia`/`Ssaia`, `GEILEN=4`) `APLIC` + `IMSIC`, IEEE 1149.1 `JTAG-DTM` (4-phase toggle CDC) + `Debug Module` (0.13.2/1.0, abstract regs + ProgBuf + SBA), `NS16550A` `UART16550`, `VirtIO-MMIO v2` split-virtqueue DMA, and neutral `foundry_40nm` / `foundry_22nm` node packs.

---

## 2. End-to-End Verification Ledger (`master` Post-Merge, `ZERO QEMU`)

### 2.1 Static Lint, Structural & Policy Gates (`100% PASS`)
| Gate | Command / Scope | Result |
| :--- | :--- | :--- |
| Root Verilator `-Wall` | `make lint` (`141` RTL modules) | **PASS (`141/141`, 0 warnings/errors)** |
| Slang Static Tidy | `make lint-slang PROFILE=p3` | **PASS (0 errors)** |
| Cluster Multi-Config Lint | `make -C products/w4_chimera_mpu SKU=W4_STD_PROD lint-cluster` (`1C/2B`, `2C/2B`, `4C/4B`, `6C/4B SMP`, `6C/4B 3-Pod`, `8C/8B`) | **PASS (`6/6` Verilator `-Wall` + `slang-tidy`)** |
| Hygiene & Governance | `make check-docs && make check-records && make check-isolation` + `R01=0` + `DOCS_DIFF=0` + `BUILD_MD_COUNT=0` | **PASS** |

### 2.2 SymbiYosys v0.69 + Z3 Formal Proof Matrix (`54/54 PASS`, `24/24` Mutants KILLED)
| Formal Suite | Properties Proved | Negative-Control Mutants | Result |
| :--- | :--- | :--- | :--- |
| `products/w4_chimera_mpu/verify/axi4_bridge.sby` | 8-beat 64B `INCR` burst + 2-beat unaligned stitch + AXI4 protocol (`bmc` + `prove` + `cover`) | `1/1` KILLED | **PASS (`4/4`)** |
| `formal/pod_true_fusion_safety.sby` + `pod_tile_l0_coherency.sby` + `trimode_dcls_safety.sby` | Cooperative fuse/split handshake, WB-L1D drain barrier, Tile-L0 SWMR/flash-inv, `D=2` DCLS zero escaped store | `5/5` KILLED | **PASS (`14/14`)** |
| `formal/l2_tlc_coherence.sby` | Non-pow2 `1..8` masters, PRCT/SLO SWMR, `PRIV_CORE->RW_SHARED_UNCERTAIN` probe promotion, `E>C>A` deadlock freedom | `5/5` KILLED | **PASS (`8/8`)** |
| `formal/l2_xor_compression.sby` | Lossless 5-mode Star-XOR/Template round-trip, `MoXOR-RAS` 256b MBU failover, **unbounded PDR 2-copy ZipLock Non-Interference** | `5/5` KILLED | **PASS (`8/8`)** |
| `formal/cluster_xver_tmr_ras.sby` | `D in {0,2,4}` 2-of-3 TMR 0-stall fault masking, triple-fault clamp, MISR-64 fencing, dual-rail sentinel SEU | `3/3` KILLED | **PASS (`6/6`)** |
| `w4_tilelink_bridge.sby` + `formal/tilelink_bridge.sby` | TL-C 1.8.1 `size=6` 8-beat `ProbeAckData`/`ReleaseData` + Channel A/B/C/D/E invariants | — | **PASS (`6/6`)** |
| `formal/jtag_dtm_cdc_and_aia.sby` | JTAG 4-phase CDC safety/liveness, AIA IMSIC priority/interrupt delivery | `5/5` KILLED | **PASS (`8/8`)** |
| **Total Wave 21 Formal Gate** | **All formal suites across core, pod, L2, cluster RAS, bridges & SoC** | **`24/24` KILLED** | **`54/54 PASS`** |

### 2.3 Real-ELF, MMU, SMT, Pod, Cluster & SoC Hardware Simulations (`100% PASS`)
| Suite | Target / Config | Measured Result |
| :--- | :--- | :--- |
| `W4_STD_PROD` & `W4_130NM` AXI4 + 4 Spike-Golden ELFs | `sim-axi4` (`6/6` incl. 8-beat `ARLEN=7`/`AWLEN=7`) + `sim-elf-axi4` (`CoreMark`, `Dhrystone`, `fp_vec_bench_rv64gcv`, `wasm_sw_interp_rv64gc`) + `sim-chimera-complex` | **PASS** (100% Spike-exact signatures, `proto_err=0`; `W4_STD_PROD` CM `165,457` total cyc `2.300` IPC `b8=407/58`; `W4_130NM` CM `167,730` total cyc `2.269` IPC) |
| `W4_SMT` 2-Thread Live SMT | `make -C products/w4_chimera_mpu sim-smt` | **PASS** (`h0_commits=452`, `h1_commits=622`, `agg_commits=1074`, `pers_switches=3`, `concurrent_h0_h1=1`, `traps=0`) |
| `tb_mmu_sv48_pg16k_pmp` | `w4_chimera_mpu_top` (`W4_STD`, `PMM_PMLEN16_EN=1`, `ENABLE_PG16K=1`) | **PASS (`9/9`, `124` checks)**: Sv48 4-level walk, 16 KiB granule (`14b/25b/36b/47b`), D/I-PTW PMP deny (`0` beats), PMP-in-TLB + NA4, RVV-LSU VA+PMP, `PMLEN=16`, 64B LR/SC snoop, closed-loop `Ztso` replay |
| `tb_w4_pod_elf` — **Mode 1: SPLIT (`2xW2`)** | Concurrent dual-hart real RVA23 CoreMark & Dhrystone ELFs | **PASS**: CoreMark `5.8065 x 2 =` **`11.6130 CM/MHz`** agg (`172,221c`, `1.785` IPC/slice); Dhrystone **`3.3503 DM/MHz`** agg |
| `tb_w4_pod_elf` — **Mode 2: FUSED (`1xW4`)** | Single-thread 4-wide real RVA23 CoreMark & Dhrystone ELFs | **PASS**: CoreMark **`7.8545 CM/MHz`** (`127,316c`, `2.415` IPC, `1.35x` single slice; `8.3601` pre-2-stage `D0->D1` cut); Dhrystone **`2.2838 DM/MHz`** (`49,843c`, `2.203` IPC) |
| `tb_w4_pod_elf` — **Mode 3: LOCKSTEP (`MR-S-DCLS`, `D=2`)** | Healthy `dhrystone_rva23.elf` + sticky hard-lock + 5 live Slice-1 fault injections | **PASS**: Spike-exact (`66,990` lockstep cyc, `0` faults, TSC `01/10`) + **`5/5 (100%)` fault coverage**, **`total_escaped_stores=0`**, target RAM untouched |
| `tb_w4_pod_elf` — **Mode 4: Live Transition** | `SPLIT -> QUIESCE -> FUSED -> QUIESCE -> SPLIT` + live FUSED cross-pod snoop | **PASS**: `24/24` dirty WB-L1D cache lines preserved (`0` lost stores) + FUSED DMA snoop verified (`69->74`) |
| `w4_cluster_top` (`sim-cluster`) | Live `2C/2B` SMP & `6C/4B (3-Pod)` full SoC clusters | **PASS**: `2C/2B` **`38/38`**, `6C/4B` **`52/52`** (`UART="MOSAIC"`, `L2 hits=827`, `comp16=197`, 8-beat AXI4 `0` err, `JTAG-DM`, `PEER_CROSS_AUDIT` Core-1 fencing `0x02/0x3D`, `CLUSTER_TMR` `0`-stall masking) |
| `tb_l2_moxor_cluster` & `tb_soc_aclint_plic_aia_jtag_virtio` | Standalone L2 (`1M..8M` + MBU + TMR + 6C fencing) & SoC peripheral suites | **PASS**: L2 **`131/131`**, SoC **`1,766/1,766`** |

---

## 3. Real 3-Corner OpenROAD STA Silicon Measurements (`build/wave21_synth/wave21_sta_summary.json`)

Synthesized cleanly via `yosys read_slang` (`workers=1`, `0` latches, `0` `$mod`/`$div`) and timed post-`repair_design` + `repair_timing` in OpenROAD (`Nangate45` TT `1.10V 25C`, `IHP SG13G2` TT `1.20V 25C` & SS `1.08V 125C`):

| Block (`RTL Top`) | N45 kGE | SG13 kGE (`W20B.2 -> W21`) | FFs | SRAM KiB (`1RW`) | N45 TT MHz | SG13 TT MHz | SG13 SS MHz (`W20B.2 -> W21`) | Key Silicon Finding |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | :--- |
| `coh_sentinel` (`mosaic_coh_sentinel`, 4B) | `1.50` | `new -> 1.38` | `94` | `0.00` | **`1,698.1`** | **`588.7`** | **`371.8`** | Ultra-lean live dual-rail invariant sentinel (`<0.05%` core area) |
| `moxor_comp` (`mosaic_l2_xor_comp`, 4D) | `107.25` | `new -> 171.32` | `5,722` | `0.00` | **`1,354.7`** | **`499.1`** | **`313.6`** | 1-gate Star-XOR + domain templates + MoXOR-RAS: zero critical-path tax |
| `cluster_xver_ras` (`mosaic_cluster_xver_ras`, 6C `D=4`) | `52.52` | `new -> 58.02` | `6,001` | `0.00` | **`1,063.5`** | **`326.2`** | **`205.0`** | Full 6-core 3-Pod TMR + MISR-64 + fencing for `<9.7 kGE/core` |
| `predictor_w4_sync` (`mosaic_predictor`, `LP=16`, `SYNC=1`) | `62.53` | `24.5 -> 60.82` | `2,506` | **`23.16`** | **`674.4`** | **`250.2`** | **`157.6`** | True F0->F1 sync 1RW SRAM macro inference, `>157 MHz` 130nm SS |
| `l1d_32k_regdout` (`mosaic_l1_cache_path`, `1RW`) | `101.50` | `125.0 -> 143.54` | **`5,029`** | **`36.82`** | **`595.3`** | **`150.5`** | **`95.1`** | Explicit single-write-port 1RW eliminated Wave 20B `273,408` FF explosion (`-98.2%` FFs!) |
| `lq_130nm_16x16` (`mosaic_load_queue`, `L0->L1`) | `352.27` | `469.5 -> 509.36` | `7,084` | `0.00` | `247.1` | `67.4` | `41.7 -> 42.7` | **Root cause localized:** `alloc_desc_q[0]` -> telemetry counter **`o_mem_byte_ctr[15]`** (`23.21 ns` SS) |
| `moxor_l2_bank` (`mosaic_l2_bank`, 6M 8TW/4DW) | `165.49` | `new -> 240.72` | `2,409` | **`22.29`** | `209.4` | `68.4` | **`42.6`** | **Root cause localized:** `i_data_sram.rd_way_q` -> ECC -> MoXOR -> **`comp_dec_buddy_line_c`** (`23.29 ns` SS; needs 1-cycle `S3->S4` register) |
| `disp_130nm` (`mosaic_dispatch`, `D0->D1`) | `584.10` | `556.7 -> 770.38` | `12,359` | `0.00` | `185.0` | `59.4` | `30.1 -> 37.3` | **Root cause localized:** `+24%` SS Fmax gained, but remaining bottleneck ends at telemetry counter **`o_fab_reconfig_ctr[12]`** (`26.61 ns` SS) |

### Honest Timing Closure Handoff (Carried into Wave 22 / Wave 25 Pre-PnR)
Real 3-corner OpenROAD STA proved that all 5 new/refactored SRAM and cluster/RAS blocks (`coh_sentinel`, `moxor_comp`, `cluster_xver_ras`, `predictor_w4_sync`, `l1d_32k_regdout`) already close cleanly at **`95–372 MHz` on 130nm SS (`595–1,698 MHz` on 45nm TT)**, while exposing three surgical, non-architectural register-cut closures for Wave 22/25:
1. Pipeline telemetry increment cones feeding `o_fab_reconfig_ctr` (`mosaic_dispatch.sv`) and `o_mem_byte_ctr` (`mosaic_load_queue.sv`) by 1 registered cycle (zero architectural/IPC impact).
2. Insert a registered `S3 -> S4` pipeline cut between `i_data_sram` ECC output and `u_moxor_comp` decode inside `mosaic_l2_bank.sv` to lift `moxor_l2_bank` from `42.6 MHz` toward `120–150+ MHz` 130nm SS (`450+ MHz` N45).

---

## 4. Next Phase: Wave 22 -> Wave 26 Pre-FPGA Signoff Pipeline
1. **Wave 22:** Full 64-entry `{V, VMID, ASID, PG16K, SV48}` two-stage TLB + independent `hs`/`vs`/`g` 4KB/16KB mixed-granule `PG16K` + `Svadu`/`Svvptc` + `Smepmp`/`Zicfilp`/`Zicfiss`/NIST-exact `Zvkng`/`Zkr` + in-core L1I/I-TLB virtual-memory Chimera v2.5 fetch + renamed `aux6` flags & S-mode context-switch CSRs + true shared-core `NUM_THREADS=2` 2-Way SMT (`+18–25%` area) + full-stack OS bring-up harness (`BootROM` + `OpenSBI` + `FDT` + 16KB kernel stub) + the 3 surgical STA register cuts above.
2. **Wave 23:** IEEE 1800.2 UVM constrained-random verification (`Verilator 5.052` + RVFI golden scoreboard, `>=95%` functional coverage).
3. **Wave 24:** Exhaustive `SymbiYosys v0.69 + Z3` formal signoff (`100%` PASS + `100%` negative-control mutants KILLED).
4. **Wave 25:** Full `OpenROAD + OpenRCX SPEF` hierarchical macro PnR signoff (`0`-DRC / `0`-Hold / positive Setup / LEC / SDF).
5. **Wave 26:** Pre-verified high-capacity HBM FPGA custom-logic shell (`clk_main_a0 250 MHz`, `OCL AXI-Lite 32b` watchdog-safe, `PCIS/PCIM AXI4 512b`, HBM2/DDR4 bridge) + local Verilator shell cosimulation prior to live cloud FPGA deployment.
