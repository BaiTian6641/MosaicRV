MosaicRV Wave 23 Track 23-B: Cluster, Coherence Litmus, Bus/IRQ/Debug &
DCLS/TMR/Sentinel IEEE 1800.2 SystemVerilog UVM Verification Suite
===========================================================================

Overview
--------
100% open-source, self-contained IEEE 1800.2-aligned SystemVerilog UVM
verification suite executing natively on Verilator 5.052 (`--timing --assert
-Wall -j 1`) against 14 live MosaicRV RTL DUT modules with zero overlap with
`sim/uvm/core/` and zero changes to `rtl/` or `docs/`.

Files
-----
- mosaic_cluster_uvm_pkg.sv
    IEEE 1800.2 UVM base hierarchy (`uvm_object`, `uvm_sequence_item`,
    `uvm_sequence`, `uvm_component`, `uvm_sequencer`, `uvm_driver`,
    `uvm_monitor`, `uvm_scoreboard`, `uvm_agent`, `uvm_env`, `uvm_test`,
    `uvm_root`, `uvm_tlm_analysis_port`, `uvm_report_server`), deterministic
    SplitMix64/XorShift64* PRNG, typed sequence items, and 239-bin functional
    cross-coverage collector emitting `cluster_uvm_coverage.json`.
- seq_multicore_coherence_litmus.sv
    Suite 1: Live `mosaic_l2_coh_dir` (4M/2B and 6M/4B non-power-of-2 3-Pod)
    and `mosaic_l2_bank` (2M with live MBIST 256-bit MBU injection). Exercises
    RVWMO & Ztso litmus patterns (MP, SB, LB, IRIW, WRC, CoRR, LR/SC, all 10
    Far Atomic ops incl. Zacas CAS, 1-cycle FENCE.I/SFENCE.VMA/HFENCE/PG16K
    barriers), MoXOR-L2 5-mode lossless round-trip + write-once domain-private
    template isolation, and MoXOR-RAS H0/H1 256-bit MBU self-healing + clean
    RAW_64B SECDED DBE self-healing refetch.
- seq_bus_irq_debug_rand.sv
    Suite 2: Live `w4_chimera_mpu_axi4_bridge` (8-beat ARLEN=7/AWLEN=7 bursts,
    random backpressure, SLVERR/DECERR propagation), `w4_chimera_mpu_tilelink_bridge`
    (concurrent AcquireBlock/ProbeBlock/ReleaseData 8-beat size=6 bursts),
    `mosaic_aclint` + `mosaic_plic` + `mosaic_aplic` + `mosaic_imsic` (6-hart
    IPI/timer/level+edge PLIC/wired-to-MSI/Guest hgeip/LE+BE/concurrent race),
    and `mosaic_jtag_dtm` + `mosaic_debug_dm` (IEEE 1149.1 TAP, async CDC,
    multi-hart halt/resume groups, Abstract Reg/Progbuf/Mem, 64-bit SBA, and
    CDC busy overrun + dmireset payload-preservation recovery).
- seq_dcls_tmr_fault_inject.sv
    Suite 3: Live `mosaic_trimode_dcls_ctrl` (SPLIT/FUSED/LOCKSTEP D=2, all 10
    fault channels, Hamming(7,4) FSM SEU, hard-lock, 0 escaped stores),
    `mosaic_cluster_xver_ras` (6-core 4-tier PERF/POD_DCLS/CLUSTER_TMR D in
    {0,2,4} 0-stall single-fault masking & triple clamp / PEER_CROSS_AUDIT
    rolling MISR-64 dynamic core fencing), and `mosaic_coh_sentinel` (4-bank
    SWMR/Dom-Iso/RAS/MSHR-WDG/Tag+PRCT parity/dual-rail SEU/BIST -> same-cycle
    cluster bus clamp).
- tb_uvm_cluster_top.sv
    Top-level UVM testbench instantiating all 14 live DUTs, live SVA protocol
    and safety assertions, `cluster_uvm_env`, `cluster_uvm_test`, and the
    6-probe non-vacuous negative-control proof harness.
- tb_uvm_cluster_main.cpp
    Verilator C++ driver (`--seed`, `--seeds`, `--suite`, `--negative-control`,
    `--cov-out`).
- Makefile
    Self-contained Verilator `-j 1` build & run entrypoint.
- cluster_uvm_coverage.json
    Verified multi-seed functional cross-coverage report.

Usage
-----
  cd sim/uvm/cluster
  make build          # Compile cleanly with Verilator 5.052 -Wall -j 1
  make run            # Run 108 random seeds across all 3 UVM suites
  make neg-control    # Run 6-probe non-vacuous negative-control proof
  make all            # Build + 108-seed regression + negative-control proof
