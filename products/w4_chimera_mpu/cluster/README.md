# MosaicRV W4 Multi-Core Cluster Top (`w4_cluster_top`)

Unified parameterized industrial multi-core cluster product top integrating all four Wave 21 hardware tracks into a single synthesizable, `R01`-clean top module (`products/w4_chimera_mpu/cluster/w4_cluster_top.sv`) supporting **`1`, `2`, `4`, `6` (3-Pod non-power-of-2), and `8` cores**.

## 1. Architecture Overview

| Subsystem | Canonical RTL | Key Capabilities |
|---|---|---|
| Core Complex (`POD_MODE_EN = 0`) | `w4_chimera_mpu_top` (`1..8` instances) | Full RVA23U64 + RVA23S64 + mandatory RVV 1.0 + dynamic Ztso + native Zacas/Zabha/Zalasr + Smnpm/Ssnpm (`SKU = SKU_STD_PROD`) |
| Pod Complex (`POD_MODE_EN = 1`) | `w4_pod_top` (`1..4` pairs, even `NUM_CORES`) | True Dual-W2/W4 Tri-Mode Pods (`2xW2 Split <-> 1xW4 Fused <-> D=2 MR-S-DCLS Lockstep`) |
| TileLink TL-C Bridge | `w4_chimera_mpu_tilelink_bridge` (`TL_C_BURST64_EN = 1`) | Per-core 64-bit TileLink 1.8.1 A/B/C/D/E bridge + Cluster L1D WB Coherence & Atomic Coordinator |
| Shared Coherent L2 | `mosaic_l2_coh_dir` (`MoXOR-L2`) | Decoupled `NUM_CORES` x power-of-2 `NUM_BANKS` (`2/4/8`), bijective XOR bank hash, `PRCT + SLO` coherence, `OPT_LOCAL_TPL_LINK`, `MoXOR-RAS`, Ztso snoop export, 1-cycle page-epoch barrier broadcast, merged 64-bit 8-beat AXI4 Master (`m_axi_*`) |
| Cluster Safety & RAS | `mosaic_cluster_xver_ras` + `mosaic_coh_sentinel` | Runtime `ras_mode_i` (`PERF`, `POD_DCLS`, `CLUSTER_TMR` 2-of-3 temporal-skew majority voter, `PEER_CROSS_AUDIT` MISR-64 + dynamic core fencing), dual-rail coherence sentinel + same-cycle `cluster_bus_clamp_o` |
| Interrupt Fabric | `mosaic_aclint`, `mosaic_plic`, `mosaic_aplic`, `mosaic_imsic` | `NUM_HARTS = NUM_CORES` MSWI/MTIMER/SSWI, `2*NUM_CORES`-context PLIC, wired-to-MSI APLIC, M + S + `GEILEN = 4` Guest IMSIC files |
| Debug & I/O | `mosaic_jtag_dtm`, `mosaic_debug_dm`, `mosaic_uart16550`, `mosaic_virtio_mmio` | IEEE 1149.1 JTAG TAP -> async toggle CDC -> multi-hart Debug DM + 64-bit SBA, 16550A UART (16B TX/RX FIFOs), VirtIO v2 MMIO split-virtqueue DMA bridge |

## 2. Physical Memory Map

All MMIO devices sit below `0x8000_0000` (non-cacheable, strictly ordered single-beat device space). Main memory at `0x8000_0000` and above flows through per-core TileLink TL-C bridges into `MoXOR-L2` (`mosaic_l2_coh_dir`) and downstream 64-bit 8-beat `m_axi_*` (DDR4 / HBM2 / FPGA shell).

| Base Address | Size | Region / Peripheral | Access Width & Notes |
|---|---|---|---|
| `0x0000_0000` | `4 KiB` | BootROM Window | External reset / instruction fetch window (when `RESET_PC = 0x0000_0000`) |
| `0x0200_0000` | `64 KiB` | `mosaic_aclint` (ACLINT v1.0) | 64-bit byte-strobed: `+0x0000` `msip[h]`, `+0x4000` `mtimecmp[h]`, `+0xBFF8` `mtime`, `+0xC000` `setssip[h]` |
| `0x0C00_0000` | `64 MiB` | `mosaic_plic` (PLIC v1.0) | 32-bit: `64` sources, `2*NUM_CORES` contexts (`2*h` = M-mode, `2*h+1` = S-mode) |
| `0x1000_0000` | `4 KiB` | `mosaic_uart16550` (16550A UART) | 32-bit (`REG_SHIFT = 2`, 4B stride): `+0x00` RBR/THR/DLL, `+0x04` IER/DLM, `+0x08` IIR/FCR, `+0x0C` LCR, `+0x10` MCR, `+0x14` LSR, `+0x18` MSR, `+0x1C` SCR |
| `0x1000_1000` | `4 KiB` | `mosaic_virtio_mmio` (VirtIO v2) | 32-bit: `+0x000` Magic (`0x74726976`), `+0x004` Version (`2`), `+0x008` DeviceID, `+0x00C` VendorID (`0x4D535256`), `+0x070` Status, `+0x080..0x0A4` queue rings |
| `0x1001_0000` | `64 KiB` | `mosaic_aplic` (AIA APLIC) | 32-bit: wired IRQ-to-MSI forwarder (`DEFAULT_M_MSI_BASE = 0x2400_0000`, `DEFAULT_S_MSI_BASE = 0x2500_0000`) + direct-mode fallback |
| `0x1002_0000` | `4 KiB` | Cluster Debug / RAS / Telemetry CSRs | 64-bit byte-strobed (detailed table below) |
| `0x2400_0000` | `16 MiB` | `mosaic_imsic` M-Mode Files | 32-bit: hart `h` page at `0x2400_0000 + h*0x1000` (`+0x000` `seteipnum_le`, `+0x004` `seteipnum_be`) |
| `0x2500_0000` | `16 MiB` | `mosaic_imsic` S & Guest Files | 32-bit: `GEILEN = 4` guest files per hart (`stride = 8 * 4 KiB` per hart; sub-page `0` = S, `1..4` = Guest `1..4`) |
| `0x8000_0000` | External | Coherent Main Memory (`MoXOR-L2` -> `m_axi_*`) | 64-bit 8-beat AXI4 Master (`WRAP` CWF refills, `INCR` dirty writebacks); default `RESET_PC = 0x8000_0000` |

### Cluster Debug / RAS / Control CSR Block (`0x1002_0000`)

| Offset | Name | Mode | Fields |
|---|---|---|---|
| `+0x000` | `CLUSTER_INFO` | RO | `[63:32]=0x5734434C ("W4CL")`, `[31:28]=NUM_BANKS`, `[27:24]=NUM_CORES`, `[23:22]=ENABLE_XOR_COMP`, `[21]=POD_EN_EFF`, `[20]=ENABLE_XVER_RAS`, `[17:16]=SKU`, `[15:0]=0x0100` |
| `+0x008` | `RAS_CTRL` | RW | `[1:0]=ras_mode_sw`, `[2]=ras_mode_sw_en`, `[4:3]=skew_sel`, `[5]=audit_check (W1P)`, `[6]=audit_reset (W1P)`, `[7]=scrub_ack (W1P)`, `[15:8]=audit_group_b`, `[16]=sentinel_en`, `[31:20]=sentinel_wdg_limit` |
| `+0x010` | `RAS_STATUS` | RO | `[0]=bus_clamp`, `[1]=sentinel_fault`, `[3:2]=sentinel_err_dr`, `[4]=tmr_single_masked`, `[5]=tmr_scrub_req`, `[6]=tmr_uncorr_fault`, `[7]=dcls_mismatch`, `[8]=audit_mismatch`, `[11:9]=tmr_fault_slice`, `[23:16]=sentinel_cause_mask`, `[31:24]=core_fenced`, `[63:32]=ras_log_total_cnt` |
| `+0x018` | `RAS_LOG_WIN` | RW/RO | Write `[1:0]` = log index `0..3`; Read = `{ras_log_pc[31:0], 24'd0, core_id[3:0], cause[2:0], valid}` |
| `+0x020` | `L2_HITS_MISSES` | RO | `{l2_total_misses[31:0], l2_total_hits[31:0]}` |
| `+0x028` | `L2_PROBES_COMP` | RO | `{l2_total_comp_16b[31:0], l2_total_probes[31:0]}` |
| `+0x030` | `IMSIC_CSR_DATA` | RW | Write: 64-bit indirect CSR write payload; Read: last indirect CSR read result |
| `+0x038` | `IMSIC_CSR_CMD` | WO | Trigger IMSIC indirect CSR access: `[11:0]=iselect`, `[15:12]=file`, `[23:16]=hart`, `[25:24]=op (0=rd,1=wr,2=set,3=clr)` |
| `+0x040` | `IMSIC_CLAIM` | RW | Write: trigger atomic `xtopei` claim (`[3:0]=file`, `[11:4]=hart`); Read: claimed `{id, id}` value |
| `+0x048` | `RAS_LOG_PC` | RO | Full 64-bit PC of the selected RAS fault log entry (`RAS_LOG_WIN` index) |
| `+0x050` | `DBG_STATUS` | RO | `[0]=ndmreset`, `[15:8]=core_wfi_halt`, `[23:16]=dbg_hart_haltreq`, `[31:24]=dbg_hart_halted` |
| `+0x060..+0x078` | `MAILBOX[0..3]` | RW | 4 x 64-bit uncacheable software mailbox / bring-up completion registers |

### Wired Interrupt Source Map (PLIC & APLIC)

| Source ID | Index | Signal |
|---|---|---|
| `1` | `irq_src[0]` | `mosaic_uart16550.irq_o` |
| `2` | `irq_src[1]` | `mosaic_virtio_mmio.irq_o` |
| `3` | `irq_src[2]` | Cluster RAS / Sentinel fault (`sentinel_fault \| tmr_uncorr \| dcls_mismatch \| audit_mismatch`) |
| `4 .. 64` | `irq_src[3..63]` | External platform interrupts (`ext_irq_src_i[63:3]`) |

## 3. Configuration Guide (`1 / 2 / 4 / 6 / 8` Cores)

| Profile | `NUM_CORES` | `NUM_BANKS` | `L2_WAYS` | `L2_SETS` | `ENABLE_XOR_COMP` | `POD_MODE_EN` | Recommended `ras_mode_i` |
|---|---|---|---|---|---|---|---|
| 1-Core Edge / Bring-Up | `1` | `2` | `4` | `32` | `1` | `0` | `2'b00` (`PERF`) |
| 2-Core Dual-Core / Single Pod | `2` | `2` | `4` | `32` | `1` | `0` or `1` | `2'b00` (`PERF`) or `2'b01` (`POD_DCLS`) |
| 4-Core Quad-Core / 2-Pod | `4` | `4` | `4` | `64` | `1` | `0` or `1` | `2'b00` (`PERF`), `2'b01` (`POD_DCLS`), or `2'b11` (`PEER_CROSS_AUDIT`) |
| **6-Core 3-Pod (Non-Pow2)** | **`6`** | **`4`** | **`4`** | **`64`** | **`1` or `2`** | **`0` or `1`** | **`2'b10` (`CLUSTER_TMR`, 3-Pod 2-of-3 Voter) or `2'b11` (`PEER_CROSS_AUDIT`)** |
| 8-Core Octa-Core / 4-Pod | `8` | `8` | `4` | `128` | `1` or `2` | `0` or `1` | `2'b00` (`PERF`), `2'b01` (`POD_DCLS`), or `2'b11` (`PEER_CROSS_AUDIT`) |

### `ENABLE_XOR_COMP` Modes

- `0`: Raw link mode (`opt_local_tpl_en = 0`, standard 64B beats, `DATA_PACK_WAY_INTO_ADDR = 0`).
- `1` (Default): 16B-quantum MoXOR compression + `OPT_LOCAL_TPL_LINK` beat folding (`opt_local_tpl_en = 1`).
- `2`: High-density MoXOR compression + `OPT_LOCAL_TPL_LINK` + single-macro packed Data SRAM (`DATA_PACK_WAY_INTO_ADDR = 1`).

### Runtime `ras_mode_i` Modes (`ENABLE_XVER_RAS = 1`)

- `2'b00` (`PERF`): Full throughput across all `NUM_CORES` cores with `Coh-Sentinel` active.
- `2'b01` (`POD_DCLS`): Pairwise Pod lockstep with temporal skew `D in {0, 2, 4}`; mismatch asserts same-cycle `cluster_bus_clamp_o`.
- `2'b10` (`CLUSTER_TMR`): 3-Slice / 3-Pod 2-of-3 bitwise majority voter (`S0@2D`, `S1@D`, `S2@0`); masks any single-slice Byzantine fault in 0 stall cycles, asserts `xver_tmr_scrub_req_o`, and clamps on triple disagreement.
- `2'b11` (`PEER_CROSS_AUDIT`): Rolling 64-bit primitive-polynomial `MISR-64` signature cross-audit with dynamic faulty-core fencing (`xver_core_fenced_o`) and graceful degradation (`xver_active_core_mask_o`).

## 4. External Integration & DFT Pins

- **Clock / Reset / DFT:** `clk_i`, `rst_ni`, `safety_rst_n_i`, `scan_en_i`, `test_mode_i`, `dft_rst_bypass_i`.
- **Debug:** IEEE 1149.1 JTAG `jtag_tck_i`, `jtag_trst_n_i`, `jtag_tms_i`, `jtag_tdi_i`, `jtag_tdo_o`, `jtag_tdo_oe_o`.
- **Console:** 16550A byte stream `uart_tx_{valid,ready,data}`, `uart_rx_{valid,ready,data}`.
- **Host I/O DMA:** VirtIO-MMIO split-virtqueue `virtio_dma_*`, `virtio_desc_*`, `virtio_used_*`.
- **Main Memory:** Standard 64-bit 8-beat AXI4 Master (`m_axi_ar*`, `m_axi_r*`, `m_axi_aw*`, `m_axi_w*`, `m_axi_b*`) with `cluster_bus_clamp_o` write gating.

## 5. Verification

Compile with `-DMOSAIC_CLUSTER_SOC_MMIO` so the core PMA map (`mosaic_core.sv` and `mosaic_uop_pkg.sv`) enables the extended SoC MMIO regions (`ACLINT`, `PLIC`, `UART16550`, `VirtIO-MMIO`, `APLIC`, Cluster CSRs, and `IMSIC`) without altering standalone core profiles.

```bash
# Lint all 5 core counts (1, 2, 4, 6 [SMP + 3-Pod], 8) with Verilator -Wall & slang-tidy:
make -C products/w4_chimera_mpu SKU=W4_STD_PROD lint-cluster

# Run end-to-end 2-core & 6-core (3-Pod) cluster Verilator regression (low-RAM):
make -C products/w4_chimera_mpu SKU=W4_STD_PROD CLUSTER_JOBS=1 sim-cluster
```
