# Wave 16A Verification Report: Two-Tier Project Chimera v2 OS Acceleration (`eBPF` / `QEMU-TCG DBT` / `KVM`), Real Compiled RV64GC SW Wasm Baseline, Core-Integrated `w4_chimera_v2_complex_top` & Live 2-Thread `W4-Chimera-MPU-SMT`

**Date:** 2026-12-02  
**Baseline Commit:** `0009cf49` (Wave 15C on `master`)  
**Specification Authority:** [`docs/validation-plan.md`](../../docs/validation-plan.md) §10.3, [`docs/configuration-plan.md`](../../docs/configuration-plan.md), [`docs/scalability-plan.md`](../../docs/scalability-plan.md) (`docs/` untouched — verified `git diff --stat docs/` empty)

---

## 0. Executive Summary & §10.3 Honesty Attribution

Wave 16A advances MosaicRV from MCU-only hardware WebAssembly into **full OS-capable virtualization, dynamic binary translation (DBT), cloud-native container, and dual-thread Adaptive SMT silicon verification** on the flagship `W4-Chimera-MPU` family — while catching and closing **two real P0 RISC-V architecture defects** uncovered directly by live OS/ELF/KVM execution:

1. **Two-Tier Project Chimera v2 Positioning & Open OS Packs (`Wave 16A-1`, Strictly `R01`-Pure):**
   - Explicitly positions **WebAssembly (`Wasm`)** as the compact, representative first workload for **Tier A MCU/IoT (`W2 Pod`)** and serverless OCI/WASI, while proving **Tier B OS-capable hardware acceleration** on `W4-Chimera-MPU` / `W4-SMT` / `W4 Pod` / `W8 Pod` for **Docker/OCI containers (`eBPF` XDP + seccomp-BPF)**, **QEMU-TCG DBT (`Ztso` + `aux6` flags + `DµC`)**, and **KVM hardware virtualization (`RV64 H`-extension + 1-cycle Flash-Invalidate `Tile-L0`)**.
   - Authored and digest-verified two new open OS packs via [`tools/chimera/os_packs_bench.py`](../../tools/chimera/os_packs_bench.py) + [`tools/chimera/pack_compiler.py`](../../tools/chimera/pack_compiler.py) (zero hardcoded external ISA opcodes in RTL):
     - [`tools/chimera/packs/ebpf_core_v1.json`](../../tools/chimera/packs/ebpf_core_v1.json): **61 RFC 9669 Linux eBPF opcodes** (`pack_hash=0x0feee733`, `crc32=0xb72772e8`, `pack_req_ztso=0`, `stack_rat=false`, `linmem_guard=true`, single-cycle Tier-1 SRAM-LUT decode via generic `R01` 2-op packed 4-bit nibble register unpacking in [`rtl/core/mosaic_chimera_emitter.sv`](../../rtl/core/mosaic_chimera_emitter.sv)).
     - [`tools/chimera/packs/dbt_tso_assist_v1.json`](../../tools/chimera/packs/dbt_tso_assist_v1.json): **32 QEMU-TCG DBT TSO + `aux6` condition-flag opcodes** (`pack_hash=0xf12bb9db`, `crc32=0xd73ee943`, `pack_req_ztso=1`, `stack_rat=false`, `linmem_guard=true`, hardware `wr_aux6`/`rd_aux6` carry-chain flags + guarded TSO loads/stores/CAS).
   - Live multi-personality Verilator verification ([`sim/tb/tb_chimera_v2_os_packs.cpp`](../../sim/tb/tb_chimera_v2_os_packs.cpp) on `Vmosaic_chimera_v2_fe`): **PASS (`214/214` checks, `0` errors, `609` cycles)** across `mode_key==0` Native RVA23 -> `ebpf_core_v1` (XDP HTTPS-443 `PASS` / Telnet-23 `DROP`, OOB packet trap `code=24`, seccomp-BPF `read` `ALLOW` / `ptrace` `KILL`, `ztso==0`) -> live no-reset hot-switch (`epoch 1->2`) to `dbt_tso_assist_v1` (`ztso_en_o==1`, `12` `wr_aux6` / `8` `rd_aux6`, `12` warm `DµC` hits, 32-bit wrap OOB trap `code=24`) -> `R16` tampered-hash rejection (`FAULT_CTRL_BAD_HASH=13`) -> clean return to Native RVA23 (`ztso_en_o==0`).
2. **Real Compiled `-O3` RV64GC+B Software Wasm Interpreter ELF Baseline + Core-Integrated `w4_chimera_v2_complex_top` (`Wave 16A-2`):**
   - Compiled a standalone real C Wasm interpreter ([`tests/benchmarks/port/wasm_sw_interp.c`](../../tests/benchmarks/port/wasm_sw_interp.c)) with `riscv64-elf-gcc -O3 -march=rv64gc_zba_zbb_zbs_zicsr_zifencei -mabi=lp64d` to [`tests/benchmarks/elf/wasm_sw_interp_rv64gc.elf`](../../tests/benchmarks/elf/wasm_sw_interp_rv64gc.elf) (`31 KiB`) executing the exact 5 W3C `.wasm` benchmarks from `tools/chimera/wasm_benchmarks.py`.
   - Verified **`5/5` bit-exact** on Spike (`sig = [0x5741534d00050000, 0x1281add7e479930f, 0x000000050000001f, 0x5741534d53573031]`) AND on live 4-wide **`w4_chimera_mpu_axi4_top` (`SKU=W4_STD`, `mode=1/1/1`, `proto_err=0`)**: **`117,472` total kernel cycles / `231,982` instret (`1.975` kernel IPC, `20.39` cyc/Wasm-op; whole-ELF `239,254` cyc / `322,427` commits = `1.348` IPC)**. Against this **real RTL-executed `-O3` RV64GC+B SW interpreter**, live `Vmosaic_chimera_v2_fe` achieves a **`26.64×` geomean cycle speedup** (`17.20×`–`34.45×`), proving the prior Wave 14C analytical SW model (`14.01×`) was **conservative by `1.90×`**.
   - Built and verified core-integrated [`products/w4_chimera_mpu/rtl/w4_chimera_v2_complex_top.sv`](../../products/w4_chimera_mpu/rtl/w4_chimera_v2_complex_top.sv) wrapping canonical `w4_chimera_mpu_top` + `mosaic_chimera_v2_fe` (`CHIMERA_MMIO_BASE = 64'h0000_0000_0200_0800` inside canonical device PMA) with [`tb_w4_chimera_v2_complex.cpp`](../../products/w4_chimera_mpu/verify/tb_w4_chimera_v2_complex.cpp): **PASS (`cycles=412, commits=349, hash=0xf12bb9db, ztso_couple=0->3->0, duc_hits=1, smc_inv=5->7, emit_uops=2, oob_traps=1`)**, proving live RV64 host MMIO pack loading, dynamic per-pack `Ztso` coupling into `mosaic_ztso_snoop`, automatic host `sd` coherent SMC invalidation of `Chimera-DµC`, and 66-bit OOB trapping end-to-end.
3. **Optional Parameterized 2-Thread Adaptive SMT (`W4_SMT`, `SMT_THREADS=2`) & Live KVM `H`-Extension Product Virtualization (`Wave 16A-3`):**
   - Added [`products/w4_chimera_mpu/config/w4_chimera_mpu_smt.json`](../../products/w4_chimera_mpu/config/w4_chimera_mpu_smt.json) (`SKU_SMT`, `W=4/4/4, ROB=128, PRF=192, LQ=32, SQ=24, LSU=3, FPU=2, VPU=1, SMT_THREADS=2, cfg_hash=0x5d46597c0a46f059`) and [`w4_chimera_mpu_smt_top.sv`](../../products/w4_chimera_mpu/rtl/w4_chimera_mpu_smt_top.sv) wrapping canonical `rtl/core/mosaic_smt_core.sv` (zero duplicated core RTL).
   - Live dual-thread Verilator verification ([`tb_w4_smt.cpp`](../../products/w4_chimera_mpu/verify/tb_w4_smt.cpp), `make -C products/w4_chimera_mpu sim-smt`): **PASS (`SKU=W4_SMT, threads=2, cycles=420, h0_commits=542, h1_commits=672, agg_commits=1214, pers_switches=3, concurrent_h0_h1=1, traps=0`)** — proving unified SMP/SMT `mhartid` boot divergence (`0` vs `1`), same-cycle concurrent dual-hart retirement (`2.89` aggregate IPC), disjoint `Zacas amocas.d` + `mcfg_ztso` + `RV64M`/`Zba`, and **3 live dynamic personality switches (`SCALAR -> SMT -> BORROW -> SMT`)** with zero traps or cross-hart corruption.
   - Added live **KVM Hardware Virtualization (`RV64 H`-extension)** regression (`AXI4_kvm_hext_virt`) as **Subtest #6** of `tb_w4_axi4.cpp` across **both `W4_STD` and `W4_N1`**: **PASS (`cycles=1,024, commits=135, traps=2, proto_err=0`)** — proving `M -> HS (mret)` -> `hfence.gvma`/`hfence.vvma` + live `hsv.d`/`hlv.d` guest memory access -> `HS -> VS (sret, hstatus.SPV=1)` -> delegated virtual external interrupt `VSEIP` (`vscause` translated `0x8000000000000009`) -> `VS -> VS (sret)` -> VS guest execution + `ecall` VM-Exit delegated directly to HS (`scause == 10`, `hstatus.SPV == 1`, exact `sepc = 0x80000C40`) -> `sfence.vma` (Tile-L0 flash-invalidate hook) + `hfence.gvma`.
4. **Two Real P0 Architecture Bugs Caught & Fixed:**
   - **Bug #1 (`RV64DC / Zcd` Compressed FP64 Load/Store Decode in [`rtl/core/mosaic_core.sv`](../../rtl/core/mosaic_core.sv)):** Running real `-O3 -march=rv64gc_zba_zbb_zbs` ELF `wasm_sw_interp_rv64gc.elf` trapped at `epc=0x800062ae, tval=0x27c2` (`c.fldsp fa5, 16(sp)`). Root cause: `mosaic_core.sv` section 2a decoded 32-bit `OP_LOAD_FP`/`OP_STORE_FP` (`!fetch_insn16`) but omitted the four 16-bit compressed double-precision FP instructions (`c.fld`, `c.fsd`, `c.fldsp`, `c.fsdsp`). Fixed cleanly gated on `fetch_insn16 && mosaic_cfg_pkg::MOSAIC_MISA_RESET[3]`, leaving `mosaic_decoder.sv` and `p0` RV64IM 100% untouched (`compressed.cross_boundary` & `compressed.v044_acceptance` PASS).
   - **Bug #2 (`RV64H / KVM` `medeleg` Delegation Mask in [`tools/gen_manifest.py`](../../tools/gen_manifest.py)):** Live KVM `M -> HS -> VS -> ecall` trapped to M-mode (`mcause=10`) despite `medeleg = (1 << 10)`. Root cause: `HYPERVISOR_MEDELEG_BITS` in `tools/gen_manifest.py` only enabled guest-page-fault bits `(1<<20)|(1<<21)|(1<<23)` and omitted **`medeleg[10]` (`ECALL from VS-mode`, KVM guest SBI hypercalls)** and **`medeleg[22]` (`Virtual instruction`, KVM trapped guest privileged instructions)**. Fixed cleanly (`hedeleg` remains read-only zero on `10/20/21/22/23`); all H-extension unit suites (`hypervisor.csr_block`, `hypervisor.sret_target`, `hypervisor.core_interrupt_boundary`) PASS.

> **§10.3 Methodology Boundary Disclosure:**
> - **Directly Measured RTL Evidence:** All pack integrity digests (`SHA-256` + `CRC32` — not FIPS 186-5 asymmetric public-key signing), `tb_chimera_v2_os_packs` (`214/214`), `wasm_sw_interp_rv64gc.elf` Spike + live `w4_chimera_mpu_axi4_top` execution (`5/5`), `w4_chimera_v2_complex_top` (`412` cyc), `w4_chimera_mpu_smt_top` (`W4_SMT`, `420` cyc), `AXI4_kvm_hext_virt` (`W4_STD` & `W4_N1`), `18/18` SBY formal tasks (`10/10` bus + `8/8` Chimera v2), `Tang Mega 138K`, and `p0/p1/p3` unit/lint suites are directly measured on this repository.
> - **Remaining Analytical Boundary:** In the §2 comparison table below, the **SW Wasm Interpreter column (`117,472` cyc)** is now **100% real compiled RV64GC+B ELF execution on canonical 4-wide `w4_chimera_mpu_axi4_top`**, whereas the **Chimera v2 HW cycle column (`4,534` total cyc)** remains directly measured on live `Vmosaic_chimera_v2_fe` paired with the matched `W4OoOBackend` in `tb_chimera_v2_wasm_bench.cpp` (full native µop injection from `mosaic_chimera_v2_fe` directly into `mosaic_core`'s rename/ROB issue stage — bypassing MMIO — is tracked for Wave 16B). `w4_chimera_v2_complex_top` proves live MMIO control/dispatch, `Ztso` coupling, coherent SMC invalidation, and 66-bit OOB trapping with canonical `w4_chimera_mpu_top`.

---

## 1. Wave 16A-1: Open OS Packs (`ebpf_core_v1` & `dbt_tso_assist_v1`) & Multi-Personality Verification

### 1.1 Integrity-Verified OS Pack Inventory (`R01` Zero Hardcoded External Opcodes)

| Pack Artifact | Target Ecosystem & Tier | Opcodes | Tier-1 LUT / ParseVM | `stack_rat` | `linmem_guard` | `pack_req_ztso` | `pack_hash` / `crc32` | `pack_compiler.py --verify` |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| [`wasm_core_v1.json`](../../tools/chimera/packs/wasm_core_v1.json) | W3C WebAssembly (`W2 Pod` MCU + OCI/WASI) | `210` | `202` + `20` CAM + `LEB128` PVM | `true` | `true` (66b) | `1` (Threads) | `0xd955a8e8` / `0xf2c19007` | **PASS** |
| [`ebpf_core_v1.json`](../../tools/chimera/packs/ebpf_core_v1.json) | RFC 9669 Linux eBPF (`W4+` Docker XDP / seccomp-BPF) | **`61`** | **`61/256` LUT** / `0` PVM (1c) | `false` | `true` (66b) | **`0`** (`0%` RVWMO tax) | `0x0feee733` / `0xb72772e8` | **PASS** |
| [`dbt_tso_assist_v1.json`](../../tools/chimera/packs/dbt_tso_assist_v1.json) | QEMU-TCG DBT TSO + `aux6` Flags (`W4+` Foreign ISAs) | **`32`** | **`32/256` LUT** / `0` PVM (1c) | `false` | `true` (66b) | **`1`** (Auto `Ztso`) | `0xf12bb9db` / `0xd73ee943` | **PASS** |

### 1.2 Live Multi-Personality Verilator Proof (`sim/tb/tb_chimera_v2_os_packs.cpp`)

Executed live on `Vmosaic_chimera_v2_fe`:
- **Command result:** `PASS [tb_chimera_v2_os_packs]: checks=214 errors=0 cycles=609 ebpf_uops=30 dbt_uops=31 dbt_ztso=6 dbt_aux6_wr=12 dbt_aux6_rd=8 dbt_duc_hits=12 oob_traps=2 epoch=1->2`
- **Verified Phases:**
  - **Phase 0 (`mode_key==0`):** Native RVA23 bypass active (`native_bypass_o==1, ztso_en_o==0, native_out_valid_o==0xF`).
  - **Phase 1 (`ebpf_core_v1`, `mode_key=0x03`, `epoch=1`):** XDP IPv4/TCP firewall returns `XDP_PASS (2)` on HTTPS port `443` and `XDP_DROP (1)` on Telnet port `23`; OOB packet read (`60 + 8 > 64B`) hardware-trapped (`code=24`, `0` bytes leaked); Docker seccomp-BPF policy returns `SECCOMP_RET_ALLOW (0x7FFF0000)` on `read(63)` and `SECCOMP_RET_KILL_PROCESS (0xFFFFFFFF80000000)` on `ptrace(117)`; `ztso_en_o == 0` across all `30` emitted eBPF µops.
  - **Phase 2 (`dbt_tso_assist_v1`, live hot-switch without reset, `mode_key=0x04`, `epoch=1->2`):** Auto-activates `ztso_en_o == 1`; executes 128-bit carry-chain accumulation (`12` `wr_aux6` + `8` `rd_aux6`) + guarded TSO guest loads/stores (`6` `ztso` µops) + `Zacas` CAS32 spinlock bit-exact against golden (`x8=0x85, x9=0x15, ram16=0x70, lock=1`) with **`12` warm `Chimera-DµC` superblock hits**; 32-bit wrap-around OOB store (`0xFFFFFFF8 + 16`) hardware-trapped (`code=24`).
  - **Phase 3 (`R16` Negative Control):** Tampered pack hash rejected (`FAULT_CTRL_BAD_HASH = 13`) without disturbing active `dbt_tso_assist_v1`.
  - **Phase 4:** Clean return to `mode_key==0` Native RVA23 (`native_bypass_o==1, ztso_en_o==0`).

---

## 2. Wave 16A-2: Real Compiled `-O3` RV64GC+B SW Wasm Interpreter ELF Baseline & `w4_chimera_v2_complex_top`

### 2.1 Live 4-Wide `W4-Chimera-MPU` AXI4 SW Wasm Interpreter Measurements vs. Chimera v2 HW

Compiled [`tests/benchmarks/port/wasm_sw_interp.c`](../../tests/benchmarks/port/wasm_sw_interp.c) (`riscv64-elf-gcc -O3 -march=rv64gc_zba_zbb_zbs_zicsr_zifencei -mabi=lp64d`) into [`tests/benchmarks/elf/wasm_sw_interp_rv64gc.elf`](../../tests/benchmarks/elf/wasm_sw_interp_rv64gc.elf), verified `5/5` bit-exact against **Spike** (`sig = [0x5741534d00050000, 0x1281add7e479930f, 0x000000050000001f, 0x5741534d53573031]`) and **Node.js `v26.13.1` V8**, and executed live on canonical 4-wide **`w4_chimera_mpu_axi4_top` (`SKU=W4_STD`, `mode=1/1/1`, `proto_err=0`)**:

| W3C `.wasm` Benchmark | Dynamic Wasm Ops | **Real Compiled `-O3` RV64GC+B ELF on `W4_STD` AXI4** (`Cyc` / `Instret` / `IPC` / `Cyc/Op`) | Wave 14C Analytical SW Model (`Cyc`) | Live `Vmosaic_chimera_v2_fe` (`Cyc`, `W4OoOBackend`) | **Real Speedup vs Compiled ELF** | Prior Analytical Speedup (`W14C`) |
| :--- | ---: | :---: | ---: | ---: | :---: | :---: |
| `wasm_coremark_kernel` | `1,678` | **`32,864`** / `59,532` (`1.81` IPC, `19.59` c/op) | `17,191` | **`954`** | **`34.45×`** | `18.02×` |
| `wasm_dhrystone_kernel` | `1,258` | **`25,650`** / `50,411` (`1.97` IPC, `20.39` c/op) | `13,215` | **`1,491`** | **`17.20×`** | `8.86×` |
| `wasm_fp_polybench` | `996` | **`18,739`** / `38,111` (`2.03` IPC, `18.81` c/op) | `10,843` | **`759`** | **`24.69×`** | `14.29×` |
| `wasm_simd128_matmul` | `1,000` | **`20,718`** / `52,493` (`2.53` IPC, `20.72` c/op) | `11,563` | **`718`** | **`28.86×`** | `16.10×` |
| `wasm_threads_sandbox` | `830` | **`19,501`** / `31,435` (`1.61` IPC, `23.50` c/op) | `9,001` | **`612`** | **`31.86×`** | `14.71×` |
| **Total / Geomean (`5/5` bit-exact)** | **`5,762`** | **`117,472`** kernel cyc / `231,982` instret (**`1.975` IPC**, `20.39` c/op; whole-ELF `239,254` cyc / `322,427` commits = `1.348` IPC) | `61,813` | **`4,534`** | **`26.64×`** *(geomean)* | `14.01×` *(conservative by `1.90×`)* |

### 2.2 Core-Integrated `w4_chimera_v2_complex_top` Live E2E Proof

Executed via `make -C products/w4_chimera_mpu SKU=W4_STD sim-chimera-complex`:
- **Result:** `PASS [w4_chimera_v2_complex_top]: cycles=412 commits=349 hash=0xf12bb9db ztso_couple=0->3->0 duc_hits=1 smc_inv=5->7 emit_uops=2 oob_traps=1`
- **Verified Hardware Couplings:**
  1. Zero-overhead native RVA23 boot (`mode_key==0`: `native_bypass_o==1, fe_ztso_en_o==0, core ztso_en_o==0`).
  2. Host RV64 firmware dynamically stages, validates, activates, and enters `dbt_tso_assist_v1` over MMIO (`0x0200_0800`, canonical device PMA), confirming `active_pack_hash == 0xf12bb9db`.
  3. Live per-pack `Ztso` coupling drives `u_w4_core.ztso_force_en_i = ztso_force_en_i || fe_ztso_en_o` (`{core_ztso, fe_ztso}` transitions `0 -> 3 -> 0` on enter/leave).
  4. Cold + warm dispatch of `dbt_add_f` (`wr_aux6=1, rd=8, rs1=9, rs2=10`) registers a warm `Chimera-DµC` hit (`duc_hits=1`), followed by a real RV64 host `sd` store to guest code page `0x8002_0000` triggering automatic coherent SMC invalidation (`core_coh_wr_valid -> fe.coh_inv_valid_i`, `smc_inv=5->7`).
  5. Intentional 32-bit wrap-around OOB guest store (`0xFFFFFFF8 + 16`) raises hardware 66-bit Bounds Guard trap (`code=24, oob_traps=1`), and leaving Chimera cleanly restores native RVA23 RVWMO (`ztso=0`).

---

## 3. Wave 16A-3: Optional `W4_SMT` (`SMT_THREADS=2`) & Live KVM `H`-Extension Product Verification

### 3.1 `W4-Chimera-MPU-SMT` (`SKU=W4_SMT`, `SMT_THREADS=2`)

- **Manifest & Geometry Lock:** [`products/w4_chimera_mpu/config/w4_chimera_mpu_smt.json`](../../products/w4_chimera_mpu/config/w4_chimera_mpu_smt.json) (`W=4/4/4, ROB=128, PRF=192, LQ=32, SQ=24, LSU=3, FPU=2, VPU_LANES=1, SMT_THREADS=2, cfg_hash=0x5d46597c0a46f059`, `product_sku_o = SKU_SMT (2)`, `geom_sku_match_o == 1`).
- **Live Dual-Thread Simulation (`make -C products/w4_chimera_mpu sim-smt`):**
  - Verilator `-Wall` lint on `w4_chimera_mpu_smt_top` + `mosaic_smt_core`: **0 warnings, 0 errors**.
  - Result: **`PASS [w4_chimera_mpu_smt_top]: SKU=W4_SMT threads=2 cycles=420 h0_commits=542 h1_commits=672 agg_commits=1214 pers_switches=3 concurrent_h0_h1=1 traps=0`** (`2.89` aggregate IPC).
  - Verified: unified reset-vector `mhartid` (`0` vs `1`) boot divergence, Hart 0 arithmetic + dynamic `mcfg_ztso` (`0->1->0`) + `Zacas amocas.d`, Hart 1 concurrent arithmetic + `RV64M`/`Zba sh2add` + disjoint `Zacas amocas.d`, same-cycle concurrent H0+H1 retirement (`concurrent_h0_h1=1`), shared-memory rendezvous, and **3 live dynamic personality switches (`SCALAR -> SMT -> BORROW -> SMT`)** with `0` traps and `0` cross-hart corruption.

### 3.2 Live KVM Hardware Virtualization (`RV64 H`-Extension) on 4-Wide AXI4 (`W4_STD` & `W4_N1`)

Wired as **Subtest #6** (`AXI4_kvm_hext_virt`) in [`tb_w4_axi4.cpp`](../../products/w4_chimera_mpu/verify/tb_w4_axi4.cpp) / [`tb_w4_common.h`](../../products/w4_chimera_mpu/verify/tb_w4_common.h):
- **`SKU=W4_STD` (`cfg_hash=0x5199984f4dbc41e4`):** `PASS [AXI4_kvm_hext_virt]: cycles=1024 commits=135 traps=2 proto_err=0` (`ALL 6 product regression subtests PASSED`).
- **`SKU=W4_N1` (`cfg_hash=0x46699b692cce3e9e`):** `PASS [AXI4_kvm_hext_virt]: cycles=1024 commits=135 traps=2 proto_err=0` (`ALL 6 product regression subtests PASSED`).
- **Verified Architectural Sequence:** M-mode PMP + `medeleg = (1<<10)` + `mcfg_ztso` (`0->1->0`) -> `mret` to HS-mode -> `hstatus (SPV=1, SPVP=1)` + `hfence.gvma` + `hfence.vvma` + live `hsv.d`/`hlv.d` guest memory round-trip (`0x4B564D4845585431`) -> `hideleg`/`hie`/`hvip` `VSEIP` injection -> `HS -> VS` `sret` (`V=1`) -> VS-mode translated virtual external interrupt (`vscause == 0x8000000000000009`, `vsepc == 0x80000C00`) -> `VS -> VS` `sret` -> VS guest magic (`0x5653475545535431`) + `ecall` VM-Exit delegated directly to HS-mode (`scause == 10`, `hstatus.SPV == 1`, `sepc == 0x80000C40`) -> `sfence.vma` (Tile-L0 flash-invalidate hook) + `hfence.gvma` -> `tohost = 1`.

---

## 4. Complete Wave 16A Verification Gate Matrix

| Gate Category | Exact Command / Suite | Result | Key Measured Telemetry |
| :--- | :--- | :---: | :--- |
| **OS Packs & Multi-Personality** | `tools/chimera/os_packs_bench.py --self-test`, `pack_compiler.py --verify` (`3/3` packs), `tb_chimera_v2_os_packs` | **PASS** | `214/214` checks, `0` errs, `ebpf` (`61` ops) + `dbt` (`32` ops), `ztso=0->1->0`, `12` `DµC` hits, `2` OOB traps, `R16` tamper rejected |
| **Chimera v2 Regressions** | `tb_chimera_v2_wasm_bench`, `tb_chimera_v2_emitter` | **PASS** | `5/5` + `8/8` Wasm bit-exact (`0` errs), `stack_folds=1013`, `oob_traps=5`, `rollbacks=3` |
| **Chimera v2 Formal (Solo SBY)** | `formal/chimera_v2_fe_wasm.sby` (`4/4`) + `formal/chimera_v2_wasm_sandbox.sby` (`4/4`) | **PASS** | **`8/8` DONE (`rc=0`)**: `bmc` PASS, `prove` k-induction PASS, `cover` (`8/8` & `7/7`) PASS, **both bounds mutants KILLED** (step 15 & step 4) |
| **W4_STD Master Product Gate** | `make -C products/w4_chimera_mpu SKU=W4_STD verify` | **PASS** | Verilator `-Wall` + `slang-tidy` (`0` err), **`10/10` bus SBY** (mutant KILLED), **`6/6` AXI4** (incl. KVM H-ext `1,024c`), **`4/4` real ELFs** (CoreMark `2.370`, Dhrystone `1.833`, FP/Vec `0.735`, **Wasm SW Interp `1.348` whole / `1.975` kernel IPC**, all Spike-exact `proto_err=0`), **`5/5` WB**, `W1 MCU` (`119/119`), Yosys `N45`/`Sky130HD`/`IHP SG13CMOS5L` (`0` latches/`$mod`) |
| **Core-Integrated Chimera Complex** | `make -C products/w4_chimera_mpu SKU=W4_STD sim-chimera-complex` | **PASS** | `cycles=412, commits=349, hash=0xf12bb9db, ztso_couple=0->3->0, duc_hits=1, smc_inv=5->7, emit_uops=2, oob_traps=1` |
| **W4_N1 Product Gate** | `make -C products/w4_chimera_mpu SKU=W4_N1 lint sim-axi4 sim-wb` | **PASS** | Verilator `-Wall` + `slang-tidy` clean, **`6/6` AXI4** (incl. KVM H-ext `1,024c`) + **`5/5` WB** PASS (`proto_err=0`) |
| **W4_SMT Dual-Thread Product Gate** | `make -C products/w4_chimera_mpu sim-smt` | **PASS** | Verilator `-Wall` clean (`0` warn), **`threads=2, cycles=420, h0=542, h1=672, agg=1,214, pers_switches=3, concurrent_h0_h1=1, traps=0`** |
| **Core Zcd & H-Ext Unit Regressions** | `compressed.cross_boundary` (`p0`), `compressed.v044_acceptance` (`p1`), `hypervisor.{csr_block,sret_target,core_interrupt_boundary}` (`p3`) | **PASS** | **`5/5` PASS** — zero regression from `RV64DC/Zcd` and `medeleg[10]/[22]` fixes |
| **Core RTL Lint & FPGA** | `make PROFILE=p0 lint && make PROFILE=p3 lint`, `make -C products/w4_chimera_mpu/fpga/tang_mega_138k lint sim` | **PASS** | `120/120` source files clean + latch self-test PASS; Tang Mega 138K `ZACAS+ZTSO PASS` |
| **Repo & Naming Hygiene** | `make check && make check-docs && make check-records`, `git diff --stat docs/`, brand scan | **PASS** | `186` delivered packages / `271` registered cases agree; `docs/` empty; `0` commercial brand names |

---

## 5. Signoff

Wave 16A is **COMPLETE and SIGNED OFF**. All new RTL, OS packs, compiled RV64GC SW Wasm ELF baseline, core-integrated Chimera v2 complex, optional `W4_SMT` 2-thread SKU, live KVM `H`-extension regression, and P0 `Zcd` / `medeleg` fixes pass 100% of static, formal, unit, and product verification gates under `docs/validation-plan.md` §10.3.
