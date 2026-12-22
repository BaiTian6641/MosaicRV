# Shared Testbench Common Headers & Oracles

This directory contains shared C++ headers and Python golden oracles used by the W4 v3.1 and regression testbenches (`sim/tb/w4_v31/` and `archive/sim_prototypes/`):
- `mosaic_timed_window.hpp`: Cycle-accurate timed-window PMU & benchmark probe utilities.
- `moxor_l2_writeback_cases.h`: MoXOR-L2 writeback coherence test vector definitions.
- `w26_lq_watch.hpp`, `w26_nc_io.hpp`: Load-queue recovery and non-cacheable I/O probe helpers.
- `chimera_v25_test_packs.h`: Legacy Pack v2 compatibility test vectors.
- `rvv_div_oracle.py`, `rvv_viota_vid_oracle.py`: Independent Python reference oracles for RVV 1.0 divider and mask/iota operations.

Core ELF loader, memory model, reset gate, and architectural event codec sources live under `sim/common/`.
