# MosaicRV W4 Chimera-Omni v3.1 Microarchitecture Specification

This document describes the certified **W4 Chimera-Omni v3.1** unified processor architecture (`SKU=W4_STD_PROD`, default `CHIMERA_V31_FE_EN=1`, `LEGACY_PVM_FE_EN=0`, `L2_UOC_EN=0`, `ENABLE_TILE_L0=1`, `W27_CORE_WCB_EN=1`) implemented under `rtl/` and `products/w4_chimera_mpu/`.

All hardware parameters, SRAM macro counts, and RTL module paths below match the live elaborated netlist (`release/w4-v3.1-unified`, rooted at certified `46a84965`).

---

## 1. Architectural Overview & Zero-Dark-Silicon Principles

W4 Chimera-Omni v3.1 is a 4-wide out-of-order **RVA23S64 + RVV 1.0 + Hypervisor (H-extension)** microprocessor engineered so that **every native and guest multi-ISA hardware structure serves active silicon workloads**:

1. **Zero Hardcoded Guest Opcodes (`R01 == 0`):** No x86, ARM/AArch64, Thumb-2, WebAssembly, JVM, Python, or JavaScript opcode constants exist anywhere in Chimera RTL (`rtl/core/chimera/`). Guest decoding is driven purely by CRC-32C signed software **Pack v3** binaries loaded via privileged CSRs (`0x5C8..0x5CA`).
2. **Shared-Track Frontend (`Slot 0` + `Slots 1..3` + `L1-UOC`):** Native RV64 instructions pass through the `Slot 0` Escapement Hook CAM at 0-cycle penalty (enabling custom extensions, millicode hooks, and trap-and-emulate interception), while guest ISA instructions flow through the 4-stage `D0-D3` table-driven translation pipeline and share a `1024x4` `L1-UOC`. In dual-track SMT `4+4` mode, `mosaic_dual_fe_arb` co-issues Track A (Native RV64) and Track B (Chimera/Second Thread) into the unified OoO backend.
3. **Zero-Kernel-Patch `UVRF` Partitioning:** Extended guest register state (`e0..e7`, x87 FP80/MMX aliases) is mapped into the 4-lane sliced unified vector register file (`mosaic_uvrf`) such that standard unmodified Linux kernels saving/restoring `f0..f23` and `v0..v31` preserve guest state automatically with zero kernel patches.
4. **Hardware-Enforced Memory & Ordering Safety:** Native 66-bit unsigned `I08` linear-memory bounds checking across all `3x` `mosaic_csa_agu` pipelines (including 16-byte `AMOCAS.Q`), per-micro-op `uop.ztso` dynamic load-load snoop replay (`mosaic_ztso_snoop`), write-combining buffer (`mosaic_wcb`) WCB-first coherence, and hierarchical Sv39/Sv48/Sv57 + 16 KiB `PG16K` split-granule MMU (`mosaic_mmu_v31`).

```mermaid
flowchart LR
    subgraph FE["Shared-Track Frontend (rtl/core/frontend + rtl/core/chimera)"]
        L1I["L1 I-Cache 64 KiB 4-Way\n+ BPU + 2x bndry_bits SRAM"]
        S0["Slot-0 Escapement Hook CAM\n(mosaic_slot0_hook_cam)"]
        DEC["4-Wide Native RV64 Decoder\n(mosaic_decoder)"]
        V31["Chimera v3.1 D0-D3 Pipeline\n(bndry -> D0 -> D1/D2 -> D3)"]
        UOC["Shared 1024x4 L1-UOC\n(mosaic_chimera_uop_cache)"]
        ARB["Dual-FE Co-Exec Arbiter\n(mosaic_dual_fe_arb)"]
    end

    subgraph BE["4-Wide OoO Superset Backend (rtl/core/backend + rtl/core/fpu_vpu)"]
        REN["4-Wide Rename + Dual-Flags\n(mosaic_rename + mosaic_dual_flags_rename)"]
        ROB["128-Entry ROB & 160-Entry PRF\n(mosaic_rob + mosaic_prf)"]
        EXEC["4x ALU + 2x MDU-4S + 3x CSA-AGU\n(mosaic_alu, mosaic_md_unit, mosaic_csa_agu)"]
        FPU["IEEE-754 + Native FP80 FPU\n& 4-Lane UVRF + RVV 1.0 VPU"]
        CSR["M/S/U/VS/VU CSRs + H-Ext\n+ 16 KiB Millicode Call Path"]
    end

    subgraph MEM["Hierarchical MMU & Coherent Memory (rtl/core/mmu + rtl/core/lsu_cache)"]
        MMU["Hier MMU v3.1\n32I + 32D L1-TLB + 512 L2-STLB + PTW2"]
        LSU["LSU Pool + LQ(32) + SQ(24)\n+ Ztso Snoop + Post-Dec MPP"]
        L0["Tile-L0 16 KiB (4-Bank)\n+ L1 D-Cache 64 KiB + WCB"]
        L2["MoXOR-L2 Cluster Cache\n+ AXI4 / TileLink / Wishbone"]
    end

    L1I --> S0
    S0 -->|"Native RV64"| DEC
    S0 -->|"Hook Hit / Guest Mode"| V31
    L1I -->|"Warm Hit"| UOC
    DEC --> ARB
    V31 --> UOC
    UOC --> ARB
    ARB --> REN
    REN --> ROB
    ROB --> EXEC
    ROB --> FPU
    ROB --> CSR
    EXEC --> LSU
    LSU --> MMU
    LSU --> L0
    L0 --> L2
    MMU --> L2
```

---

## 2. Shared-Track Frontend (`rtl/core/chimera/` & `rtl/core/frontend/`)

### Pipeline Stages

| Stage | Module | Hardware Structure & Function |
| :--- | :--- | :--- |
| **Pre-Decode** | `rtl/core/chimera/mosaic_chimera_bndry_predec.sv` | Pre-computes variable-length instruction boundaries (`1B..15B` prefixes, 64B cache-line straddles) on L1I refill into `2x ics55_ecos_sram_512x64_m4` `bndry_bits` SRAMs. Supports Fixed-32b, Fixed-16/32b, and `VAR_LUT` (`256`-entry) modes. |
| **Slot-0 Hook** | `rtl/core/chimera/mosaic_slot0_hook_cam.sv` | `16`-entry masked CAM inspected in Slot 0 in exact program order. Supports M-mode lock (`M-lock`), privileged S/U/VS/VU trap protection, 1-cycle millicode redirection, and Pack v3 custom-extension translation. |
| **D0 Slicer** | `rtl/core/chimera/mosaic_chimera_d0_slicer.sv` | Extracts up to 4 parallel guest instructions per cycle from the fetch line using pre-decoded boundary vectors; handles cross-line straddle assembly cleanly. |
| **Micro-State** | `rtl/core/chimera/mosaic_chimera_microstate.sv` | Tracks speculative Stack-RAT (`8`-entry stack-to-GPR mapper for stack VMs such as Wasm/JVM/CPython/QuickJS), prefix latches, `addr32` overrides, and branch-delay-slot state with exact flush recovery. |
| **D1-D2 Lookup** | `rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv` | Two-stage table-driven translator: `256`-entry L1 opcode table + `16`-entry disambiguator CAM (`D1`) indexing `2048 x 64b` micro-op template SRAM (`4x ics55_ecos_sram_512x64_m4`) and `4` format descriptors (`D2`). |
| **D3 Fuser** | `rtl/core/chimera/mosaic_chimera_d3_fuser.sv` | Peephole micro-op fuser and register-operand binder; folds common guest sequences (e.g., SP-delta updates, atomic 2-uop `LDP/STP`, SIB addressing) while preserving exact fault PCs and anti-WAR guarantees. |
| **L1-UOC** | `rtl/core/chimera/mosaic_chimera_uop_cache.sv` | Shared `1024x4` micro-op cache (`16x ics55_ecos_sram_256x128_m4` in H1) tagged with `{guest_pc, code_gen}` (incorporating active pack slot ID and `scfg_chimera`), invalidated cleanly on `FENCE.I` SMC flushes. |
| **Bridge & Arb** | `mosaic_chimera_uop_bridge.sv`, `mosaic_dual_fe_arb.sv` | Adapts translated uOps into canonical `mosaic_uop_pkg` packets and arbitrates Native Track A + Chimera/SMT Track B into the 4-wide decode buffer (`mosaic_idec_queue`). |

```mermaid
flowchart LR
    FETCH["L1I 64B Line + bndry_bits"] --> HOOK["Slot-0 Hook CAM (16 entries)"]
    HOOK -->|"No Hook & Native Mode"| RVDEC["Native 4-Wide RV64 Decode"]
    HOOK -->|"Hook Hit / Guest Active"| D0["D0 Variable/Fixed Slicer (1B..15B)"]
    D0 --> MS["Micro-State & 8-Entry Stack-RAT"]
    MS --> D1["D1: 256-Entry L1 LUT + 16-Entry CAM"]
    D1 --> D2["D2: 2048x64b Template SRAM (4x 512x64)"]
    D2 --> D3["D3: Peephole Fuser & Fault-PC Binder"]
    D3 --> UOC["Shared 1024x4 L1-UOC (16x 256x128)"]
    FETCH -->|"Tag Hit"| UOC
    UOC --> BRG["Chimera uOp Bridge"]
    RVDEC --> DUAL["mosaic_dual_fe_arb (4+4 SMT / Single-Track)"]
    BRG --> DUAL
    DUAL --> IQ["4-Wide Decode Queue -> Rename"]
```

---

## 3. Hierarchical MMU v3.1 (`rtl/core/mmu/`)

`rtl/core/mmu/mosaic_mmu_v31.sv` combines fast L1 translation, a dense 512-entry hard-SRAM L2 Shared TLB, a descriptor-driven multi-radix Page Table Walker (`PTW2`), and pointer masking (`Supm` / `PMLEN=7/16`):

- **L1-I TLB (`32` entries) & L1-D TLB (`32` entries)** (`mosaic_l1_tlb.sv`): Single-cycle fully-associative lookup with ASID, VMID, global bit, and two-stage (`G-stage` + `VS-stage`) support.
- **512-Entry L2-STLB** (`mosaic_l2_stlb.sv`): 4-way set-associative shared TLB backed by `12x ics55_ecos_sram_128x64_m4_vt2` hard SRAM macros + superpage bypass CAM (`2 MiB` / `1 GiB` / `32 MiB` PG16K superpages).
- **Descriptor-Driven Multi-Radix `PTW2`** (`mosaic_ptw2.sv`): Supports standard `4 KiB` Sv39/Sv48/Sv57, hardware **`16 KiB` `PG16K` granule** (`14b` page offset, `11b` VPN levels), split-granule guest/host translation (`mcfg_mmu = 0x9`), `Svadu` hardware A/D updates, `Svpbmt` (`PBMT_NC`/`PBMT_IO`), and two-stage H-extension walks.
- **Pointer Masking (`mosaic_pmask.sv`) & PMP (`mosaic_pmp.sv`)**: Enforces `Zicond`/`Supm` pointer masking before address translation and physical memory protection checks on every fetch, load, store, and PTW read.

```mermaid
flowchart TD
    REQ["Fetch / Load / Store VA + ASID + VMID"] --> PMASK["mosaic_pmask (Supm PMLEN=7/16)"]
    PMASK --> L1I["L1-I TLB (32-Entry FA)"]
    PMASK --> L1D["L1-D TLB (32-Entry FA)"]
    L1I -->|"Miss"| L2S["512-Entry 4-Way L2-STLB\n(12x 128x64 SRAM + Superpage CAM)"]
    L1D -->|"Miss"| L2S
    L2S -->|"Miss"| PTW["Multi-Radix PTW2\n(4K/16K Split-Granule + 2-Stage H-Ext + Svadu)"]
    PTW -->|"Refill"| L2S
    L1I -->|"Hit"| PMP["mosaic_pmp (Physical Memory Protection)"]
    L1D -->|"Hit"| PMP
    L2S -->|"Hit"| PMP
    PMP --> PA["Translated PA + PBMT -> L1I / L1D / Tile-L0"]
```

---

## 4. 4-Lane Sliced `UVRF` & Native FP80 FPU (`rtl/core/fpu_vpu/`)

### Zero-Kernel-Patch UVRF Register Partition (`mosaic_uvrf.sv`)

W4 v3.1 unifies scalar FP, RVV 1.0 vector registers (`VLEN=128` on `W4_STD_PROD`, parameterizable via `UVRF_W`), and Chimera guest extended registers into a 4-lane sliced SRAM register file (`2x ics55_ecos_sram_64x128_m4` in H1):

```mermaid
flowchart LR
    subgraph UVRF["4-Lane Sliced UVRF (mosaic_uvrf, Zero-Kernel-Patch Map)"]
        L0["Lane 0..3 Low 64b: Standard FP f0..f23\n(Unmodified Linux FSD/FLD Context Switch)"]
        L1["Extended Guest Bank: e0..e7 & Guest GPR/XMM Map\n(Aliased cleanly within Architectural Vector/FP State)"]
        L2["x87 FP80 (80-bit) + MMX 0xFFFF Tag Alias\n(Native IEEE-754 + Extended 80-bit Datapath)"]
        L3["RVV 1.0 Vector Registers v0..v31\n(Cross-Process v31 1->0->1 Zeroing Verified)"]
    end
    FPU["mosaic_fpu / mosaic_fp_unit\n(FP16/BF16/FP32/FP64/FP80)"] <--> UVRF
    VPU["mosaic_vpu_pipe128 / mosaic_vec_exec_pool\n(RVV 1.0 + Zvkng Vector Crypto)"] <--> UVRF
```

- **Native FP80 FPU (`mosaic_fpu.sv` + `mosaic_fp_unit.sv`):** Hardware IEEE-754 single/double/half/BF16 plus native 80-bit extended-precision (`FP80`) add/sub/mul/div/sqrt/convert/scale (`FSCALE`, `FISTP`, pseudo-denormal canonicalization), complemented by the certified `16 KiB` Millicode ROM for transcendentals (`FSIN`, `FCOS`, `FSINCOS`, `FPTAN`, `FPATAN`, `F2XM1`, `FYL2X`, `FYL2XP1`, `FPREM`, `FPREM1`) at `<= 0.500 ULP`.

---

## 5. Superset OoO Backend, Coherent Memory & Millicode (`rtl/core/backend/`, `rtl/core/lsu_cache/`, `sw/`)

### Execution & Memory Highlights
- **4-Wide OoO Core (`mosaic_core.sv`):** `4`-wide fetch/rename/dispatch/retire, `128`-entry ROB, `160`-entry integer PRF, `4` ALUs, `2` 4-stage Mul/Div units (`mosaic_md_unit` with idle Int64 borrow), and **`3x` 4:2 Carry-Save Adders (`mosaic_csa_agu`)** handling `[base + index<<scale + disp32]` SIB addressing and exact 66-bit unsigned `I08` linear-memory bounds (`mcause=5` loads/`LR`, `mcause=7` stores/`AMO`/`SC`/`AMOCAS.Q`).
- **Dual-Flags Rename (`mosaic_dual_flags_rename.sv` & `mosaic_aux6_rename.sv`):** Independently renames carry (`CF`) and arithmetic status (`SPAZO` / `{C,V,Z,S,PF,HC}`) flags to eliminate false partial-flag stalls on guest `INC`/`DEC`/`ADC`/`Jcc` sequences.
- **Default-ON Write-Combining Buffer (`mosaic_wcb.sv`) & Dynamic Ztso Snoop (`mosaic_ztso_snoop.sv`):** WCB-first external snoop coherence with automatic drain on fences/atomics/Ztso; per-uop `uop.ztso=1` enables TSO load-load ordering replay only when required by a guest pack, avoiding overhead on weakly-ordered native RV64 or AArch64 code.
- **Tile-L0 (`16 KiB`, 4-bank) + L1I/L1D (`64 KiB` each, 4-way) + Post-Decode `MPP` (`mosaic_postdec_mpp.sv`):** Hardware-guarded speculative prefetch respecting `I08` bounds and `PBMT`.
- **Cluster & SoC Fabrics (`products/w4_chimera_mpu/cluster/w4_cluster_top.sv`):** Multi-core `1/2/4/6/8`-core cluster with XOR-compressed `MoXOR-L2` (`mosaic_l2_bank`, `mosaic_l2_xor_comp`), `Coh-Sentinel`, `ACLINT`, `PLIC`, `AIA APLIC/IMSIC`, `UART16550A`, `VirtIO-MMIO v2`, and `JTAG DTM/DM`.
- **Certified `<= 16 KiB` Millicode ROM (`sw/millicode/`):** `16,328 / 16,384 B` (`99.66%`, `56 B` headroom, CRC-32C `0xDFC73E92`), invoked via 1-cycle `UOP_CALL_NATIVE` (atomic `x2 <-> e6` stack swap) + `CHIMERA.RET`. Covers `16` entry points: x87 FP80 transcendentals (`<= 0.500 ULP`), RVV 1.0 `REP MOVSB`/`STOSB`/`CMPSB`/`SCASB`, and secure HS-mode IDT injection (`hs_idt_inject.S`, zeroing all 14 caller-saved GPRs before `sret`).
- **Three-Domain Software Stack (`sw/chimera_stack/`):**
  - `chimera_vm/`: KVM-style VM launcher, `w4_v31_u200_ddr4_8g.dts`, and `chimera_vm_ctl.c`.
  - `chimera_container/`: OCI container runtime (`chimera_oci_runtime.py`), `binfmt_misc` registration, and strict `seccomp_chimera_v31.json` (blocking VU CSRs `0x800..0x804`).
  - `thunklibs/`: Real RV64 native library thunk bridge (`1,104 B`, `0` undef, `0` writable sections) + `ChimeraFrame` PMU profiler.

---

## 6. Exact 152-Macro ICsprout55 55 nm Hard SRAM Census (`H1` Yosys Verified)

Verified directly by Yosys `read_slang` (`USE_ICS55_HARD_SRAM=1`, `ENABLE_TILE_L0=1`, `SYNC_PRED_SRAM=1`, `0` latches, `0` `$div/$mod`):

| Official ICsprout55 Macro | Count | Functional Allocation Inside `w4_chimera_mpu_top` |
| :--- | :---: | :--- |
| `ics55_ecos_sram_128x64_m4_vt2` | **76** | `64` L1 D-Cache Data (`64 KiB`, 2 banks x 4 ways x 8 words) + `12` L2-STLB (`512` entries, 4 ways x 3) |
| `ics55_ecos_sram_256x128_m4` | **32** | `16` L1 I-Cache Data (`64 KiB`, 4 ways x 4 slices) + `16` Shared `1024x4` L1-UOC |
| `ics55_ecos_sram_64x128_m4` | **18** | `16` Tile-L0 Data (`16 KiB`, 4 banks x 4 slices) + `2` 4-Lane Sliced `UVRF` (`UVRF_W=128`) |
| `ics55_ecos_sram_128x32_m4_ww` | **16** | `16` L1 D-Cache Tag (2 banks x 4 ways x 2x32b) |
| `ics55_ecos_sram_512x64_m4` | **6** | `2` Chimera Boundary Predecode (`bndry_bits`) + `4` Chimera D1-D2 Template SRAM (`2048 x 64b`) |
| `ics55_ecos_sram_256x64_m4_ww` | **4** | `4` L1 I-Cache Tag (4 ways) |
| **Total Hard SRAM Macros** | **152** | **100% bound with `H0 == H1 --timing` bit-exact simulation parity** |
