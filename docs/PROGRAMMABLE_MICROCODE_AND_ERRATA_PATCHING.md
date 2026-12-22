# MosaicRV Programmable Microcode & Post-Silicon Errata Patching System

This guide documents the **Chimera v3.2 Programmable Microcode & Post-Silicon Behavior-Correction System** (`mosaic_slot0_hook_cam_v32.sv`, `mosaic_chimera_ucode_patch_ctrl_v32.sv`, and `sw/packs_v32/defs/rv64_errata_patch_v32.json`).

Rather than burning costly silicon metal re-spins to fix post-tapeout pipeline errata, deploy custom RISC-V instruction extensions, or sanitize privileged CSR edge cases, MosaicRV provides a **zero-overhead, M-mode-authenticated, CRC-32C-verified hardware patch engine** shared identically by **W1.5 `Chimera-Nano v3.2` (MCU)** and **W4 `Chimera-Omni v3.2` (MPU)**.

---

## 1. System Architecture & Zero-Overhead Native Fast Path

Every fetched native RV64 instruction passes through `mosaic_slot0_hook_cam_v32` (`16` entries on Nano v3.2, `32` entries on Omni v3.2) in parallel with native decode:

- **Non-matching native RV64 instructions incur `0` extra cycles of latency** (direct Slot-0 bypass to native decode / L1-UOC).
- **Matching instructions** trigger one of two deterministic, privilege-safe hardware behavior-correction paths:
  1. **`V32_HOOK_ACT_INLINE_UCODE` (`2'd1`) — Zero-Trap Inline Microcode Replacement:** Redirects instruction expansion into `TPL_SRAM`, sequencing `1..8` replacement native uops via the restartable `upc[3:0]` micro-sequencer with **`0` trap entry/exit overhead**, exact **`minstret += 1`**, and automatic **`D3` macro-fusion suppression** across the hooked boundary.
  2. **`V32_HOOK_ACT_MILLI_TRAP` (`2'd2`) — Signed Millicode / Patch-RAM Trampoline:** Vectors execution to an M-mode-authenticated handler in the signed `16 KiB` Millicode ROM (`sw/millicode/`) or locked M-mode Patch RAM for complex errata workarounds, post-tapeout ISA extensions, or CSR sanitization. Native RV64 (`pack_id == 0`) handlers return via standard native `JALR` to the saved `milli_ret_pc` (`hook_pc + 4`); guest-mode hooks (`pack_id != 0`) return via `CHIMERA.RESUME`.

```mermaid
flowchart LR
    FETCH["Instruction Fetch\n(PC, insn[31:0], priv_cur, mode)"] --> CAM["Slot-0 Hook CAM\n(mosaic_slot0_hook_cam_v32)\n16 Nano / 32 Omni Entries"]

    subgraph MATCH["Per-Entry Hardware Match Predicate (Fail-Closed on written==0)"]
        M1["(insn & mask32) == match32"]
        M2["priv_mask[priv_cur] == 1 (bit 2 forced 0)"]
        M3["mode_mask[in_guest_mode] == 1"]
        M4["!pc_guard_en || (pc_lo <= pc <= pc_hi)"]
    end

    CAM --- MATCH
    CAM -->|"Miss (0-cycle bypass)"| NATIVE["Native RV64 Decode\n(Normal D3 Fusion & L1-UOC)"]
    CAM -->|"Hit: ACT_INLINE_UCODE"| SEQ["Restartable upc[3:0] Sequencer\n(mosaic_chimera_ucode_patch_ctrl_v32)\n1..8 uops from TPL_SRAM"]
    CAM -->|"Hit: ACT_MILLI_TRAP"| MILLI["Signed Millicode ROM / Patch RAM\n(milli_target_pc, Caller Priv Preserved)"]

    SEQ -->|"suppress_d3_fusion=1\nfrom_bridge_mem=1\nminstret+=1"| EQ["Elastic Uop Queue -> Backend"]
    MILLI -->|"Native JALR (milli_ret_pc)\nor Guest CHIMERA.RESUME"| FETCH

    CTRL["M-Mode Patch Loader\n1-Cycle Castagnoli CRC-32C\n+ Sticky patch_lock_q"] -->|"patch_epoch++\nuoc_inv_pulse"| UOC["L1-UOC & bndry_predec\n(Immediate Stale-Line Flush)"]
    CTRL -->|"M-Mode Only\n(priv_cur == 2'b11)"| CAM
    CTRL -->|"M-Mode Only"| SEQ
```

---

## 2. M-Mode Trust Boundary & `P0-CHIM-01` Security Invariants

Post-silicon microcode patching alters instruction execution semantics; therefore, its control plane is strictly locked down in hardware (`mosaic_slot0_hook_cam_v32.sv` & `mosaic_chimera_ucode_patch_ctrl_v32.sv`):

| Security Property | Hardware Enforcement Mechanism | Attack Blocked |
| :--- | :--- | :--- |
| **Strict M-Mode Configuration** | Every `cfg_valid_i` and `xcmd_valid_i` (including `V32_XCMD_QUERY`) requires `priv_cur_i == V32_PRIV_M (2'b11)`; non-M readers poll `CSR_CHIM_PATCH_STAT_RO (0xFC1)`. Non-M commands set `cfg_reject_o / xcmd_reject_o` with `V32_FAULT_PRIV_DENIED (15)` and leave all tables, `patch_lock_q`, and `patch_epoch_o` untouched. | U-mode / S-mode / VS-mode unauthorized hook injection, command probing, or lock tampering. |
| **Atomic Write-Lock & TOCTOU Guard (`P0-CHIM-01`)** | `V32_XCMD_LOCK_PATCH` (or `ACTIVATE` with lock) latches sticky `patch_lock_q` until hardware reset. Any concurrent same-cycle `cfg_valid_i && xcmd_valid_i` (specifically `cfg_we && xcmd_activate`) fails closed with `V32_FAULT_INTEGRITY_TOCTOU (17)`. | TOCTOU race modifying `TPL_SRAM` or Hook CAM on the exact cycle a signed bundle activates. |
| **Mandatory Hardware Castagnoli `CRC-32C`** | `V32_XCMD_STAGE` clears `crc_q = 0xFFFF_FFFF` and all `written` bitmaps. Every staged header/config write updates `crc_q` in 1 cycle (`poly = 0x82F6_3B78`). `V32_XCMD_VALIDATE` requires `~crc_q == expected_crc32c`; otherwise `pack_ready_o` stays `0` with `V32_FAULT_BAD_CRC (13)`. | Partial load, flash bit-rot, or corrupted patch activation. |
| **Cryptographic Authenticity Trailer** | M-mode Secure Boot ROM verifies the 64-byte `Ed25519` / `HMAC-SHA256` trailer at EOF of the `"CP32"` patch bundle against burned OTP/eFuse root keys (`sec_key_id`) before issuing `V32_XCMD_ACTIVATE` and `V32_XCMD_LOCK_PATCH`. | Adversarial forgery of a valid linear CRC-32C patch in untrusted storage. |
| **Written-Bitmap Fail-Closed** | Every Hook CAM slot and `TPL_SRAM` entry tracks a hardware `written` bit cleared on `STAGE`. Executing or matching any entry with `written == 0` is inhibited / raises `V32_FAULT_UNWRITTEN_ENTRY (19)`. | Residual/uninitialized SRAM contents executing as ghost microcode. |
| **Zero Privilege Escalation** | `mosaic_slot0_hook_cam_v32` exports `exec_priv_o[l] = lookup_priv_i` (caller privilege), forces `priv_mask[2]` (reserved encoding `2'b10`) to `0`, and rejects `ACT_NONE`/`ACT_RESERVED` hits. | U-mode crafting a guest PC or instruction pattern to jump into privileged M/S routines. |

---

## 3. Pipeline Coherence: `patch_epoch`, `D3` Fusion Suppression, `minstret`, and `upc[3:0]`

### 3.1 `patch_epoch[7:0]` UOC & Pre-Decode Coherence
If a hot native RV64 or guest loop is already cached in `L1-UOC` or `bndry_predec_v32` when a post-silicon errata patch activates at runtime, executing stale cached uops would silently bypass the errata fix.
- Every `V32_XCMD_ACTIVATE` and `V32_XCMD_INVALIDATE` **monotonically increments `patch_epoch_o[7:0]`** and pulses **`uoc_inv_pulse_o`**.
- `mosaic_chimera_uop_cache` tags lines with `patch_epoch` and flushes stale entries immediately on `uoc_inv_pulse_o`, guaranteeing **zero stale unpatched execution** after activation.

### 3.2 Automatic `D3` Macro-Fusion Suppression
Native RV64 frontends fuse adjacent idioms (such as `LUI+ADDI`, `AUIPC+LD`, or compare+branch) in Stage `D3`. If a Hook CAM entry matches either half of a fusible pair, fusing across the boundary would either drop the hook or corrupt operand provenance.
- Whenever `hook_hit_o[l] == 1'b1`, `mosaic_slot0_hook_cam_v32` asserts **`suppress_d3_fusion_o[l] = 1'b1`**, forcing `D3` to treat the hooked instruction as a strict solo fusion barrier.

### 3.3 Exact `minstret += 1` & Livelock Prevention (`R2-AUDIT-P0-1`)
When an `ACT_INLINE_UCODE` hook replaces 1 architectural RV64 instruction with `N` (`1..8`) replacement micro-ops:
- The micro-sequencer marks micro-op `0` with `seq_mfirst_o = 1` and micro-op `N-1` with `seq_mlast_o = 1`, setting the per-IQ bridge provenance bit (`from_bridge_mem`) across all `N` micro-ops (`k == 0` through `k == N-1`).
- **Result:** `minstret` increments **exactly once** (upon retirement of `seq_mlast_o`, never `+N`), and any synchronous memory fault on uop `k` rolls back cleanly to the hooked PC without triggering native RV64 `fus_defuse_redir_c` livelock.

### 3.4 Restartable `CSR_CHIM_USTATE.upc[3:0]` Mid-Sequence Preemption (`<= 8` Cycles)
On hard-real-time embedded MCUs (`Chimera-Nano v3.2`), a multi-uop errata workaround or multi-register load/store macro must never block an urgent motor-control or safety ISR.

```mermaid
stateDiagram-v2
    [*] --> IDLE
    IDLE --> SEQ_RUN: hook_hit / multi-uop macro (upc=0, mfirst=1)
    SEQ_RUN --> SEQ_RUN: seq_step_fire & upc < last (upc <= upc + 1)
    SEQ_RUN --> IDLE: seq_step_fire & upc == last (mlast=1, base_wb_en=1, minstret+=1)
    SEQ_RUN --> PREEMPTED: irq_pend / fault_pend at upc == k
    note right of PREEMPTED
        Core latches mepc = guest_pc,
        CSR_CHIM_USTATE.upc = k (0..15).
        Preemption ack <= 8 cycles!
        Base reg untouched (idempotent rule).
    end note
    PREEMPTED --> SEQ_RUN: mret/sret (trap_ret_i, resume directly at upc == k)
```

- **Idempotent Base-Register Writeback Rule:** All base-register mutations (e.g., `SP <= SP +/- delta` or destructive destination overwrite) occur exclusively when `seq_base_wb_en_o == 1` (`upc == last`). Intermediate uops read the original base register plus `upc`-derived offsets or transient scratch slots.
- **Exact Resume:** If an external IRQ or page fault hits at `upc == 2` of a 5-uop errata sequence, uops `0..1` have retired, uops `2..4` are squashed, `mepc/sepc` saves the hooked PC, and `CSR_CHIM_USTATE.upc[3:0]` latches `2`. On `mret/sret`, execution resumes at `upc == 2` — **zero double execution of uops `0..1` and zero skipped uops `2..4`**.

---

## 4. Patch Lifecycle & CSR Programming Sequence

### 4.1 Hardware Lifecycle State Machine (`v32_pack_state_e`)
1. `V32_PACK_EMPTY (0)` -> M-mode executes `V32_XCMD_STAGE (1)` -> enters `V32_PACK_STAGED (1)` (resets `crc_q = 0xFFFF_FFFF`, clears all `written` bitmaps and tables).
2. M-mode streams the 8 header words (`V32_CFG_HDR_WORD`, `idx=0..7`) and all table/hook/template writes (`V32_CFG_TPL_SRAM`, `V32_CFG_HOOK_LO/PC_LO/PC_HI/CTRL/MILLI`, etc.). Each write advances the hardware CRC-32C accumulator in 1 cycle.
3. M-mode executes `V32_XCMD_VALIDATE (2)`. Hardware verifies `magic == "CP32"`, `schema_ver == 0x0302`, capability mask compatibility, and `~crc_q == header.crc32c_castagnoli`. On pass -> `V32_PACK_VALIDATED (2)`.
4. M-mode executes `V32_XCMD_ACTIVATE (3)` (and optionally `V32_XCMD_LOCK_PATCH (7)` with `arg[0]=1` for sticky boot-time lock). Hardware publishes `pack_ready_o = 1`, bumps `patch_epoch_o`, pulses `uoc_inv_pulse_o`, and enters `V32_PACK_ACTIVE (3)`.

### 4.2 CSR Address Reference (`mosaic_chimera_v32_pkg.sv`)

| Function | Profile A (`Nano v3.2` MCU) | Profile B (`Omni v3.2` MPU) | Privilege |
| :--- | :---: | :---: | :--- |
| `CSR_CHIM_MODE` | `0x7C0` | `0x5C0` (v3.1) / mode ctrl | M/S (context-saved) |
| `CSR_CHIM_USTATE` (`upc[3:0]`, ToS, hook state) | `0x7C7` | `0x5D0` | **M/S RW** (blocks U-mode `upc`/hook forgery!) |
| `CSR_CHIM_SP_BOUND` (Lo / Hi / Split32) | `0x7C8` Lo / `0x7D3` Hi | `0x5D1` Lo / `0x5D2` Hi | **M/S RW** (blocks U-mode guard bypass!) |
| `CSR_CHIM_SAFEPOINT` | `0x7D2` | `0x5D3` | **M/S RW** (blocks U-mode quota clear!) |
| `CSR_CHIM_VM_CTX` | `0x7C9` (M-only MCU) | `0x805` (U/S/M RW) | Nano: M-mode bare-metal/FreeRTOS; Omni: U/S/M runtime ABI `a0` |
| `CSR_CHIM_HELPER_BASE` | `0x7CA` (M-only MCU) | `0x806` (U/S/M RW) | Nano: M-mode; Omni: U/S/M user bailout only (NEVER used by `ACT_MILLI_TRAP`!) |
| `CSR_CHIM_IC_FILL` / `CSR_CHIM_IC_INV` | `0x7D0` / `0x7D1` (M-only MCU) | `0x807` / `0x808` (U/S/M RW) | Nano: M-mode; Omni: U/S/M Micro-IC (72b `{VMID,ASID,pack_id,pc,shape,atom}` tagged) |
| `CSR_CHIM_PATCH_CTRL` (XCMD / Lock) | `0x7D4` | `0x7CB` | **M-mode ONLY** |
| `CSR_CHIM_PATCH_DATA` (64b write payload) | `0x7D5` | `0x7CC` | **M-mode ONLY** |
| `CSR_CHIM_PATCH_IDX` (`{op[4:0], idx[10:0]}`) | `0x7D6` | `0x7CD` | **M-mode ONLY** |
| `CSR_CHIM_PATCH_STAT_RO` (`epoch, locked, ready, crc_ok`) | `0xFC1` | `0xFC1` | Read-only status |

---

## 5. Step-by-Step Post-Silicon Recipes (`sw/packs_v32/defs/rv64_errata_patch_v32.json`)

The canonical patch bundle `sw/packs_v32/defs/rv64_errata_patch_v32.json` ships three production recipes compiled and CRC-32C signed by `sw/packs_v32/pack_v32_compiler.py`:

### Recipe A — Inline Multi-Uop Silicon Errata Workaround (`Hook 0`, `ACT_INLINE_UCODE`)
- **Scenario:** A post-tapeout silicon erratum affects a specific ALU/LSU encoding (e.g., RV64 `DIVW` / `Zbb` / speculative load edge case modeled on custom/target encoding `mask=0xFE00707F, match=0x0200403B` or `custom-3` `f3=0`).
- **Patch Action:** `V32_HOOK_ACT_INLINE_UCODE` (`uop_cnt = 4`, `priv_mask = 4'b1011` [M/S/U], `mode_mask = 2'b01` [Native Slot-0]).
- **Behavior:** Intercepts the buggy opcode at Slot 0 with `0` trap cycles, suppresses `D3` macro-fusion, executes a 4-uop safe workaround sequence from `TPL_SRAM` using private non-architectural transient micro-scratch slots `e8(40)`/`e9(41)` (zero live caller GPR clobber, idempotent final-uop destination writeback at `upc == 3`, fully restartable if interrupted at `upc == 1..2`), and commits with **`minstret += 1`**.

### Recipe B — Post-Tapeout Custom RV64 ISA Extension via Millicode (`Hook 1`, `ACT_MILLI_TRAP`)
- **Scenario:** Deploy a new domain-specific RV64 crypto/DSP instruction (`custom-3` opcode `0x7B`, `funct3 = 3'b111`, `mask = 0x0000707F, match = 0x0000707B`) onto already-fabricated silicon.
- **Patch Action:** `V32_HOOK_ACT_MILLI_TRAP` targeting the signed `16 KiB` Millicode ROM entry (`milli_target_pc = 0x0000_0000_0001_0400`).
- **Behavior:** Vectors cleanly at caller privilege (`exec_priv_o == priv_cur_i`, zero privilege escalation), executes full native RV64 software emulation in Millicode ROM, and returns via standard native `JALR` to the saved `milli_ret_pc` (`hook_pc + 4`) without invoking guest-pack `CHIMERA.RESUME`.

### Recipe C — Privileged CSR Sanitization Errata Patch (`Hook 2`, `ACT_INLINE_UCODE` + `pc_guard_en`)
- **Scenario:** A silicon erratum on a supervisor CSR write (`CSRRW`/`CSRRS` targeting a specific CSR address, e.g., `satp` / `0x180`, `mask = 0xFFF0707F, match = 0x18001073`) requires inserting a serializing barrier (`FENCE` + `SFENCE.VMA` / safe write sequence) in S/M mode only (`priv_mask = 4'b1010` — explicitly excluding U-mode!).
- **Patch Action:** `V32_HOOK_ACT_INLINE_UCODE` (`uop_cnt = 3`), M-mode locked (`patch_lock_q = 1`), optionally scoped with `pc_guard_en` when targeting a specific firmware range.
- **Verification Commands & Live Receipts:**
  ```bash
  # Compile, disassemble, and verify CRC-32C + 1-bit tamper resistance of the patch bundle
  python3 sw/packs_v32/pack_v32_compiler.py --verify --disasm rv64_errata_patch_v32

  # Run standalone Verilator H0/H1 --timing errata-patch suite (58/58 PASS, H0 == H1 = 0xb43696de4c0f4188)
  make -C sim/tb/w4_v32 run_errata_h0 run_errata_h1
  ```
  - **Standalone `tb_v32_ucode_errata_patch` (`H0 == H1 --timing`):** **`58/58 PASS`** (`308` cycles, `0xb43696de4c0f4188`) + SymbiYosys `formal/chimera_v32/ucode_errata_patch_v32.sby` (`10/10` tasks PASS / mutants KILLED).
  - **Full `mcu_core_top` W1.5 `Lake Wingra` v5.7 Live Verification (`Test 1B`, `w15_v57_full_signoff.json`):** **`11/11 PASS`** across `UOC_KB = {0, 8, 16}` (`rv64_errata_patch_v32` Hook 0 `DIVW` `ACT_INLINE_UCODE` `-100/7 == -14` with exact `minstret += 1` and zero caller GPR clobber; Hook 1 `ACT_MILLI_TRAP` in U-mode; mid-`CORE_WAIT_MD` Hook IRQ HW preemption in **`1` cycle** [`10` cycles to first SW ISR insn] latching `CSR_CHIM_USTATE.upc[3:0] = 2` with exact post-`mret` `1000000/13 == 76923` & `76923/13 == 5917`; U-mode CSR write rejection `mcause = 2`; sticky `V32_XCMD_LOCK_PATCH` rejecting post-lock `STAGE` and `INVALIDATE`). See [docs/ARCHITECTURE_W15_V57.md](ARCHITECTURE_W15_V57.md) for complete full-core receipts.
