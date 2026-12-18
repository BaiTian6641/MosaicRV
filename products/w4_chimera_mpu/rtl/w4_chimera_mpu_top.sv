// ============================================================================
// w4_chimera_mpu_top.sv -- Canonical MosaicRV W4-Chimera-MPU Product Core Top.
//
// Instantiates canonical `rtl/core/mosaic_core.sv` with mandatory RVV 1.0
// (`VEC_ENABLE = 1'b1`) alongside a live `rtl/core/mosaic_ztso_snoop.sv`
// dynamic Ztso load-load snoop-violation replay engine, an active-low reset
// synchronizer, clean native instruction/data master ports, CLINT/PLIC/IMSIC
// interrupt inputs, and RVFI/debug/telemetry observation ports.
//
// Zero duplicated core RTL: references canonical `rtl/core/*.sv` directly.
// Zero $mod/$div operators. Verilator -Wall and slang-tidy clean.
// ============================================================================

`ifndef W4_CHIMERA_MPU_TOP_SV_
`define W4_CHIMERA_MPU_TOP_SV_

`ifdef VERILATOR
`verilator_config
lint_off -rule PINMISSING -file "*" -match "*dmem_req_pbmt_o*"
lint_off -rule PINMISSING -file "*" -match "*coh_cmo_*"
lint_off -rule PINMISSING -file "*" -match "*chimera_cfg_*"
lint_off -rule PINMISSING -file "*" -match "*chimera_xcmd_*"
lint_off -rule PINMISSING -file "*" -match "*chimera_pack_*"
lint_off -rule PINMISSING -file "*" -match "*tma_pmu_*"
lint_off -rule PINMISSING -file "*" -match "*tma_diag_pmu_*"
`verilog
`endif

`default_nettype none

/* verilator lint_off UNUSEDPARAM */
`include "mosaic_cfg_pkg.svh"
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_off UNUSEDSIGNAL */
`include "mosaic_id_pkg.svh"
/* verilator lint_on UNUSEDSIGNAL */
`include "mosaic_pkg.sv"
`include "mosaic_uop_pkg.sv"
`include "w4_chimera_mpu_pkg.sv"

module w4_chimera_mpu_top #(
    parameter int unsigned                HART_ID         = 0,
    parameter logic [63:0]                RESET_PC        = mosaic_cfg_pkg::MOSAIC_RESET_VECTOR,
    parameter w4_chimera_mpu_pkg::w4_sku_e  SKU           = w4_chimera_mpu_pkg::W4_DEFAULT_SKU,
    parameter w4_chimera_mpu_pkg::w4_node_e NODE          = w4_chimera_mpu_pkg::NODE_NANGATE45,
    parameter bit                         ZTSO_SNOOP_EN       = w4_chimera_mpu_pkg::W4_ZTSO_SNOOP_EN,
    parameter int unsigned                RST_SYNC_STAGES     = 2,
    // Wave 19B pruning controls (defaults derived from SKU; W4_STD/N1/SMT 100% unchanged)
    parameter int unsigned                BR_CKPTS            = w4_chimera_mpu_pkg::w4_sku_br_ckpts(SKU),
    parameter bit                         VEC_COMPACT_PIPE128 = w4_chimera_mpu_pkg::w4_sku_vec_compact_pipe128(SKU),
    parameter bit                         GENERATE_UNCONV     = w4_chimera_mpu_pkg::w4_sku_generate_unconv(SKU),
    // Wave 20A MMU / Pointer-Masking controls (SKU-derived defaults)
    parameter bit                         PMM_PMLEN16_EN          = w4_chimera_mpu_pkg::w4_sku_pmm_pmlen16(SKU),
    parameter bit                         ENABLE_PG16K            = w4_chimera_mpu_pkg::w4_sku_enable_pg16k(SKU),
    parameter bit                         L1_REG_DOUT_EN          = 1'b0,
    parameter bit                         ICG_EN                  = 1'b1,
    // Wave 22 Phase 2: Full-stack virtualization, security, Zvkng/Zicfi/Zkr,
    // Chimera v2.5 virtual-memory fetch, aux6 rename, & 2T SMT pass-through
    parameter bit                         ENABLE_W22_CSRS         = 1'b1,
    parameter bit                         ENABLE_AUX6_RENAME      = 1'b1,
    parameter bit                         ENABLE_CHIMERA_VM_FETCH = w4_chimera_mpu_pkg::w4_sku_chimera_vm_fetch(SKU),
    parameter int unsigned                CORE_NUM_THREADS        = 1,
    // Phase 2 FPGA/55nm SRAM Cut: enable synchronous 1RW predictor SRAMs by default
    // on W4_STD_PROD (preserving 0-cycle default on legacy/other SKUs unless overridden).
    parameter bit                         SYNC_PRED_SRAM          = (SKU == w4_chimera_mpu_pkg::SKU_STD_PROD),
    // Track R3: standalone 16 KiB 4-bank Tile-L0 enabled on W4_STD_PROD (matching
    // w4_chimera_mpu_std_prod.json:97-102 while keeping GENERATE_UNCONV=0 and
    // hw_cfg_hash64=0x75b80555d788dd1f unchanged) + optional ICsprout55 hard SRAMs.
    parameter bit                         ENABLE_TILE_L0          = (SKU == w4_chimera_mpu_pkg::SKU_STD_PROD) || GENERATE_UNCONV,
    parameter bit                         USE_ICS55_HARD_SRAM     = 1'b0,
    parameter bit                         OMNI_EN                 = (SKU == w4_chimera_mpu_pkg::SKU_STD_PROD) || ENABLE_CHIMERA_VM_FETCH,
    parameter bit                         CHIMERA_NANO_EN         = 1'b0,
    parameter bit                         COLD_SHADOW_BANK_EN     = !CHIMERA_NANO_EN,
    parameter bit                         WARM_ONLY_EN            = 1'b0,
    parameter bit                         ENABLE_TMA_PMU          = 1'b0,
    // Optional 64-bit hardware config-hash lock (0 = unlocked; non-zero = strict match)
    parameter logic [63:0]                EXPECTED_CFG_HASH       = 64'd0,
    // Derived widths from canonical mosaic_cfg_pkg / mosaic_id_pkg
    localparam int unsigned XLEN          = mosaic_cfg_pkg::MOSAIC_XLEN,
    localparam int unsigned FETCH_N       = mosaic_cfg_pkg::MOSAIC_FETCH_OUTSTANDING,
    localparam int unsigned REQ_ID_W      = (FETCH_N <= 1) ? 1 : $clog2(FETCH_N),
    localparam int unsigned ROB_N         = mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES,
    localparam int unsigned ROB_W         = (ROB_N <= 1) ? 1 : $clog2(ROB_N),
    localparam int unsigned EPOCH_W       = (ROB_N <= 1) ? 2 : ($clog2(ROB_N) + 1),
    localparam int unsigned RET_N         = mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH,
    localparam int unsigned LQ_N          = mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES,
    localparam int unsigned LQ_IDX_W      = (LQ_N <= 1) ? 1 : $clog2(LQ_N),
    localparam int unsigned MEM_ID_W      = $bits(mosaic_uop_pkg::uop_id_t),
    localparam int unsigned DEC_W         = mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH,
    localparam int unsigned GRP_CNT_W     = (DEC_W <= 1) ? 1 : $clog2(DEC_W + 1),
    localparam int unsigned CTL_W         = $bits(mosaic_pkg::decode_ctl_t)
) (
    // --------------------------------------------------- Clock & Reset
    input  logic                          clk_i,
    input  logic                          rst_ni,      // Active-low async assert, sync deassert
    output logic                          rst_sync_o,  // Active-high synchronized core reset

    // ------------------------------------------------- Runtime Controls
    input  logic                          cache_en_i,
    input  logic                          fab_dyn_i,
    input  logic [1:0]                    fab_sched_mode_i,
    input  logic                          fe_bpu_en_i,
    input  logic                          fe_fast_fetch_en_i,
    input  logic                          ztso_force_en_i,

    // -------------------------------------- Native Instruction Master Bus
    output logic                          imem_req_valid_o,
    input  logic                          imem_req_ready_i,
    output logic [XLEN-1:0]               imem_req_addr_o,
    output logic [2:0]                    imem_req_size_o,
    output logic [REQ_ID_W-1:0]           imem_req_id_o,
    output logic [EPOCH_W-1:0]            imem_req_epoch_o,
    input  logic                          imem_rsp_valid_i,
    output logic                          imem_rsp_ready_o,
    input  logic [XLEN-1:0]               imem_rsp_rdata_i,
    input  logic                          imem_rsp_fault_i,
    input  logic [REQ_ID_W-1:0]           imem_rsp_id_i,
    input  logic [EPOCH_W-1:0]            imem_rsp_epoch_i,
    input  logic [2:0]                    imem_rsp_len_i,

    // --------------------------------------------- Native Data Master Bus
    output logic                          dmem_req_valid_o,
    input  logic                          dmem_req_ready_i,
    output logic                          dmem_req_we_o,
    output logic                          dmem_req_dirty_wb_o,
    output logic [XLEN-1:0]               dmem_req_addr_o,
    output logic [2:0]                    dmem_req_size_o,
    output logic [7:0]                    dmem_req_wstrb_o,
    output logic [XLEN-1:0]               dmem_req_wdata_o,
    output logic                          dmem_req_amo_o,
    output logic [3:0]                    dmem_req_amo_op_o,
    output logic                          dmem_req_aq_o,
    output logic                          dmem_req_rl_o,
    input  logic                          dmem_rsp_valid_i,
    output logic                          dmem_rsp_ready_o,
    input  logic [XLEN-1:0]               dmem_rsp_rdata_i,
    input  logic                          dmem_rsp_fault_i,

    // --------------------------------- External Snoop & Live Ztso Engine
    input  logic                          snoop_inv_valid_i,
    input  logic                          snoop_inv_all_i,
    input  logic [XLEN-1:0]               snoop_inv_pa_i,
    output logic                          ztso_en_o,
    output logic                          ztso_replay_valid_o,
    output logic [ROB_W-1:0]              ztso_replay_rob_o,
    output logic [LQ_IDX_W-1:0]           ztso_replay_lq_idx_o,
    output logic                          ztso_snoop_busy_o,
    output logic [31:0]                   ztso_replay_ctr_o,

    // Coherent store/AMO/CBO broadcast from core
    output logic                          coh_wr_valid_o,
    output logic [XLEN-1:0]               coh_wr_addr_o,
    output logic [3:0]                    coh_wr_bytes_o,
    output logic                          coh_wr_all_o,

    // -------------------------------------- CLINT / PLIC / IMSIC Interrupts
    input  logic                          irq_msip_i,
    input  logic                          irq_mtip_i,
    input  logic                          irq_meip_i,
    input  logic                          irq_seip_i,
    input  logic [XLEN-1:0]               mtime_i,

    // ------------------------------ Status, Vector Telemetry & RVFI Stream
    output logic                          wfi_halt_o,
    output logic                          inflight_busy_o,
    output logic [1:0]                    priv_mode_o,
    output logic [XLEN-1:0]               arch_pc_o,
    output logic [31:0]                   commit_ctr_o,
    output logic [31:0]                   cycle_ctr_o,
    output logic                          trap_valid_o,
    output logic [XLEN-1:0]               trap_cause_o,
    output logic [XLEN-1:0]               trap_tval_o,
    output logic [XLEN-1:0]               trap_epc_o,
    output logic [31:0]                   vec_macro_ctr_o,
    output logic [31:0]                   vec_elem_ctr_o,
    output logic [31:0]                   vec_retire_ctr_o,
    output logic [63:0]                   vec_vlenb_o,
    output logic [63:0]                   vec_vl_o,
    output logic [31:0]                   product_id_o,
    output logic [2:0]                    product_sku_o,
    output logic [2:0]                    product_node_o,
    output logic [7:0]                    geom_decode_w_o,
    output logic [7:0]                    geom_rename_w_o,
    output logic [7:0]                    geom_retire_w_o,
    output logic [15:0]                   geom_rob_n_o,
    output logic [15:0]                   geom_prf_n_o,
    output logic [7:0]                    geom_lq_n_o,
    output logic [7:0]                    geom_sq_n_o,
    output logic [7:0]                    geom_lsu_n_o,
    output logic [7:0]                    geom_fpu_n_o,
    output logic [7:0]                    geom_vpu_lanes_o,
    output logic                          geom_sku_match_o,

    output logic [RET_N-1:0]              rvfi_valid_o,
    output logic [RET_N-1:0]              rvfi_trap_o,
    output logic [RET_N*XLEN-1:0]         rvfi_pc_o,
    output logic [RET_N*32-1:0]           rvfi_insn_o,
    output logic [RET_N-1:0]              rvfi_rd_we_o,
    output logic [RET_N*5-1:0]            rvfi_rd_addr_o,
    output logic [RET_N*XLEN-1:0]         rvfi_rd_wdata_o,
    output logic [RET_N-1:0]              rvfi_mem_we_o,
    output logic [RET_N*XLEN-1:0]         rvfi_mem_addr_o,
    output logic [RET_N*XLEN-1:0]         rvfi_mem_wdata_o,
    output logic [RET_N*3-1:0]            rvfi_mem_size_o,
    output logic [RET_N-1:0]              rvfi_csr_we_o,
    output logic [RET_N*12-1:0]           rvfi_csr_addr_o,
    output logic [RET_N*XLEN-1:0]         rvfi_csr_wdata_o,
    input  logic                          pg16k_en_i          = 1'b0,
    // Wave 20A ARCH-P0-14: Optional direct inline Chimera u-op bridge injection
    input  logic                          chimera_inj_en_i    = 1'b0,
    input  logic                          chimera_inj_valid_i = 1'b0,
    input  logic [GRP_CNT_W-1:0]          chimera_inj_count_i = '0,
    input  logic [DEC_W*XLEN-1:0]         chimera_inj_pc_i    = '0,
    input  logic [DEC_W*CTL_W-1:0]        chimera_inj_ctl_i   = '0,
    input  logic [DEC_W*3-1:0]            chimera_inj_len_i   = '0,
    input  logic [DEC_W*32-1:0]           chimera_inj_bits_i     = '0,
    output logic                          chimera_inj_ready_o,
    // Wave 22 Phase 2: Optional hardware entropy seed (Zkr) & Chimera v2.5 pack config
    input  logic [15:0]                   entropy_seed_i         = 16'd0,
    input  logic                          chimera_cfg_valid_i    = 1'b0,
    input  logic [2:0]                    chimera_cfg_op_i       = 3'd0,
    input  logic [9:0]                    chimera_cfg_idx_i      = 10'd0,
    input  logic [2:0]                    chimera_cfg_subword_i  = 3'd0,
    input  logic [63:0]                   chimera_cfg_data_i     = 64'd0,
    input  logic                          chimera_xcmd_valid_i   = 1'b0,
    input  logic [2:0]                    chimera_xcmd_op_i      = 3'd0,
    input  logic [63:0]                   chimera_xcmd_arg_i     = 64'd0,
    // Wave 24 P0-17 & P0-18: Backward-compatible Svpbmt & Zicbom coherent sideband
    // (`dmem_req_pbmt_o`: 0=PMA/WB, 1=NC, 2=IO; `coh_cmo_op_o`: 0=none, 1=inval, 2=clean, 3=flush)
    output logic [1:0]                    dmem_req_pbmt_o,
    output logic                          coh_cmo_valid_o,
    output logic [1:0]                    coh_cmo_op_o,
    output logic [XLEN-1:0]               coh_cmo_pa_o,
    input  logic                          coh_cmo_ready_i        = 1'b1,
    // Wave 27 (P1-W4-CTRL-01): Full Chimera cfg/xcmd handshake, fault & status exports
    output logic                          chimera_cfg_ready_o,
    output logic                          chimera_cfg_reject_o,
    output logic                          chimera_xcmd_ready_o,
    output logic                          chimera_xcmd_ok_o,
    output logic                          chimera_xcmd_reject_o,
    output logic [7:0]                    chimera_xcmd_fault_code_o,
    output logic [2:0]                    chimera_pack_state_o,
    output logic [31:0]                   chimera_pack_hash_o,
    // Wave 27 (P1-PMU-01): TMA & orthogonal diagnostic PMU exports
    output logic [28*32-1:0]              tma_pmu_flat_o,
    output logic [24*32-1:0]              tma_diag_pmu_flat_o
);

  // ----------------------------------------- Product Identity & Geometry Lock
  // Expose the exact elaborated mosaic_cfg_pkg geometry and check it against
  // the selected SKU so a build can never silently elaborate a 2-wide p3 core
  // under a W4-STD or W4-N1 SKU label.
  localparam bit SKU_IS_N1    = (SKU == w4_chimera_mpu_pkg::SKU_N1);
  localparam bit SKU_IS_SMT   = (SKU == w4_chimera_mpu_pkg::SKU_SMT);
  localparam bit SKU_IS_130NM = (SKU == w4_chimera_mpu_pkg::SKU_130NM);
  localparam int unsigned EXP_ROB_N = SKU_IS_130NM
      ? w4_chimera_mpu_pkg::W4_130NM_ROB_ENTRIES
      : w4_chimera_mpu_pkg::W4_ROB_ENTRIES;
  localparam int unsigned EXP_PRF_N = (SKU_IS_N1 || SKU_IS_SMT)
      ? w4_chimera_mpu_pkg::W4_N1_PRF_ENTRIES
      : (SKU_IS_130NM
         ? w4_chimera_mpu_pkg::W4_130NM_PRF_ENTRIES
         : w4_chimera_mpu_pkg::W4_STD_PRF_ENTRIES);
  localparam int unsigned EXP_LQ_N = SKU_IS_130NM
      ? w4_chimera_mpu_pkg::W4_130NM_LQ_ENTRIES
      : w4_chimera_mpu_pkg::W4_LQ_ENTRIES;
  localparam bit EXP_SQ_OK = SKU_IS_130NM
      ? (mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES == w4_chimera_mpu_pkg::W4_130NM_SQ_ENTRIES)
      : ((mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES == w4_chimera_mpu_pkg::W4_SQ_ENTRIES) ||
         (mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES == w4_chimera_mpu_pkg::W4_SQ_ENTRIES_ALT));
  localparam int unsigned EXP_IDEC_N = SKU_IS_130NM
      ? w4_chimera_mpu_pkg::W4_130NM_IDEC_QUEUE_ENTRIES
      : 32;
  localparam int unsigned EXP_IQ_N = SKU_IS_130NM
      ? w4_chimera_mpu_pkg::W4_130NM_IQ_ENTRIES
      : 16;
  localparam int unsigned EXP_L1_SETS = SKU_IS_130NM ? 128 : 256;
  localparam int unsigned EXP_FPU_N = (SKU_IS_N1 || SKU_IS_SMT)
      ? w4_chimera_mpu_pkg::W4_N1_FPU_UNITS
      : w4_chimera_mpu_pkg::W4_STD_FPU_UNITS;
  localparam int unsigned EXP_VPU_LANES = SKU_IS_N1
      ? w4_chimera_mpu_pkg::W4_N1_VPU_LANES
      : w4_chimera_mpu_pkg::W4_STD_VPU_LANES;
  localparam bit SKU_GEOM_MATCH =
      (mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH       == w4_chimera_mpu_pkg::W4_DECODE_WIDTH) &&
      (mosaic_cfg_pkg::MOSAIC_IDEC_QUEUE_ENTRIES == EXP_IDEC_N) &&
      (mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH       == w4_chimera_mpu_pkg::W4_RENAME_WIDTH) &&
      (mosaic_cfg_pkg::MOSAIC_DISPATCH_WIDTH     == w4_chimera_mpu_pkg::W4_DISPATCH_WIDTH) &&
      (mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH       == w4_chimera_mpu_pkg::W4_RETIRE_WIDTH) &&
      (mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES        == EXP_ROB_N) &&
      (mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES    == EXP_PRF_N) &&
      (mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES         == EXP_IQ_N) &&
      (mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES         == EXP_LQ_N) &&
      EXP_SQ_OK &&
      (mosaic_cfg_pkg::MOSAIC_LSU_UNITS          == w4_chimera_mpu_pkg::W4_LSU_UNITS) &&
      (mosaic_cfg_pkg::MOSAIC_L1I_SETS           == EXP_L1_SETS) &&
      (mosaic_cfg_pkg::MOSAIC_L1D_SETS           == EXP_L1_SETS) &&
      (mosaic_cfg_pkg::MOSAIC_FP_UNITS           == EXP_FPU_N) &&
      (mosaic_cfg_pkg::MOSAIC_VEC_LANES          == EXP_VPU_LANES) &&
      (BR_CKPTS                                  == w4_chimera_mpu_pkg::w4_sku_br_ckpts(SKU)) &&
      (VEC_COMPACT_PIPE128                       == w4_chimera_mpu_pkg::w4_sku_vec_compact_pipe128(SKU)) &&
      (GENERATE_UNCONV                           == w4_chimera_mpu_pkg::w4_sku_generate_unconv(SKU));

  localparam logic [63:0] ELAB_CFG_HASH = w4_chimera_mpu_pkg::w4_compute_cfg_hash64(
      SKU,
      8'(mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH),
      8'(mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH),
      16'(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES),
      16'(mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES),
      8'(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES),
      8'(mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES),
      8'(mosaic_cfg_pkg::MOSAIC_LSU_UNITS),
      8'(mosaic_cfg_pkg::MOSAIC_FP_UNITS),
      8'(mosaic_cfg_pkg::MOSAIC_VEC_LANES),
      8'(mosaic_cfg_pkg::MOSAIC_IDEC_QUEUE_ENTRIES),
      8'(mosaic_cfg_pkg::MOSAIC_IQ_ENTRIES),
      16'(mosaic_cfg_pkg::MOSAIC_L1I_SETS),
      16'(mosaic_cfg_pkg::MOSAIC_L1D_SETS),
      8'(BR_CKPTS),
      16'(w4_chimera_mpu_pkg::w4_sku_fe_lbuf_lines(SKU)),
      8'(w4_chimera_mpu_pkg::w4_sku_lb_depth(SKU)),
      8'(w4_chimera_mpu_pkg::w4_sku_bpu_upd_n(SKU)),
      8'(w4_chimera_mpu_pkg::w4_sku_fe_pf_n(SKU)),
      8'(CORE_NUM_THREADS),
      ENABLE_CHIMERA_VM_FETCH,
      PMM_PMLEN16_EN,
      ENABLE_PG16K,
      ZTSO_SNOOP_EN,
      ENABLE_W22_CSRS,
      ENABLE_AUX6_RENAME,
      VEC_COMPACT_PIPE128,
      GENERATE_UNCONV,
      {1'b0, SYNC_PRED_SRAM},
      {1'b0, ENABLE_TILE_L0},
      16'(mosaic_cfg_pkg::MOSAIC_BTB_ENTRIES),
      8'(mosaic_cfg_pkg::MOSAIC_RAS_ENTRIES)
  );
  localparam bit CFG_HASH_MATCH = (EXPECTED_CFG_HASH == 64'd0) || (ELAB_CFG_HASH == EXPECTED_CFG_HASH);

`ifdef W4_ENFORCE_SKU_GEOM
  generate
    if (!SKU_GEOM_MATCH) begin : gen_sku_geom_mismatch
      $error("w4_chimera_mpu_top: elaborated mosaic_cfg_pkg geometry does not match selected SKU");
    end
  endgenerate
`endif

`ifdef W4_ENFORCE_CFG_HASH
  generate
    if (!CFG_HASH_MATCH) begin : gen_cfg_hash_mismatch
      $error("w4_chimera_mpu_top: elaborated cfg_hash does not match EXPECTED_CFG_HASH");
    end
  endgenerate
`endif

  assign product_id_o     = w4_chimera_mpu_pkg::W4_PRODUCT_ID;
  assign product_sku_o    = SKU;
  assign product_node_o   = NODE;
  assign geom_decode_w_o  = 8'(mosaic_cfg_pkg::MOSAIC_DECODE_WIDTH);
  assign geom_rename_w_o  = 8'(mosaic_cfg_pkg::MOSAIC_RENAME_WIDTH);
  assign geom_retire_w_o  = 8'(mosaic_cfg_pkg::MOSAIC_RETIRE_WIDTH);
  assign geom_rob_n_o     = 16'(mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES);
  assign geom_prf_n_o     = 16'(mosaic_cfg_pkg::MOSAIC_INT_PRF_ENTRIES);
  assign geom_lq_n_o      = 8'(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES);
  assign geom_sq_n_o      = 8'(mosaic_cfg_pkg::MOSAIC_SQ_ENTRIES);
  assign geom_lsu_n_o     = 8'(mosaic_cfg_pkg::MOSAIC_LSU_UNITS);
  assign geom_fpu_n_o     = 8'(mosaic_cfg_pkg::MOSAIC_FP_UNITS);
  assign geom_vpu_lanes_o = 8'(mosaic_cfg_pkg::MOSAIC_VEC_LANES);
  assign geom_sku_match_o = SKU_GEOM_MATCH && CFG_HASH_MATCH;

  // ------------------------------------------------ Reset Synchronizer (2-FF)
  // Asynchronous assert on rst_ni == 0, synchronous deassert after RST_SYNC_STAGES
  // rising clock edges so mosaic_core and mosaic_ztso_snoop exit reset cleanly.
  logic rst_sync_c;
  generate
    if (RST_SYNC_STAGES == 0) begin : gen_rst_bypass
      assign rst_sync_c = !rst_ni;
    end else if (RST_SYNC_STAGES == 1) begin : gen_rst_sync_1
      logic rst_pipe_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rst_sync_1
        if (!rst_ni) begin
          rst_pipe_q <= 1'b1;
        end else begin
          rst_pipe_q <= 1'b0;
        end
      end
      assign rst_sync_c = rst_pipe_q;
    end else begin : gen_rst_sync
      logic [RST_SYNC_STAGES-1:0] rst_pipe_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin : ff_rst_sync
        if (!rst_ni) begin
          rst_pipe_q <= {RST_SYNC_STAGES{1'b1}};
        end else begin
          rst_pipe_q <= {rst_pipe_q[RST_SYNC_STAGES-2:0], 1'b0};
        end
      end
      assign rst_sync_c = rst_pipe_q[RST_SYNC_STAGES-1];
    end
  endgenerate
  assign rst_sync_o = rst_sync_c;

  // ------------------------------------------------ Core Interface Adapters
  mosaic_uop_pkg::mem_req_t core_imem_req;
  mosaic_uop_pkg::mem_rsp_t core_imem_rsp;
  mosaic_uop_pkg::mem_req_t core_dmem_req;
  mosaic_uop_pkg::mem_rsp_t core_dmem_rsp;

  assign imem_req_addr_o  = core_imem_req.addr;
  assign imem_req_size_o  = core_imem_req.size;

  assign core_imem_rsp.rdata = imem_rsp_rdata_i;
  assign core_imem_rsp.fault = imem_rsp_fault_i;

  assign dmem_req_we_o     = core_dmem_req.we;
  assign dmem_req_addr_o   = core_dmem_req.addr;
  assign dmem_req_size_o   = core_dmem_req.size;
  assign dmem_req_wstrb_o  = core_dmem_req.wstrb;
  assign dmem_req_wdata_o  = core_dmem_req.wdata;
  assign dmem_req_amo_o    = core_dmem_req.amo;
  assign dmem_req_amo_op_o = core_dmem_req.amo_op;
  assign dmem_req_aq_o     = core_dmem_req.aq;
  assign dmem_req_rl_o     = core_dmem_req.rl;

  assign core_dmem_rsp.rdata = dmem_rsp_rdata_i;
  assign core_dmem_rsp.fault = dmem_rsp_fault_i;

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_imem_fields;
  assign unused_imem_fields = core_imem_req.we ^ (^core_imem_req.wstrb) ^
                              (^core_imem_req.wdata) ^ core_imem_req.amo ^
                              (^core_imem_req.amo_op) ^ core_imem_req.aq ^
                              core_imem_req.rl;
  /* verilator lint_on UNUSEDSIGNAL */

  // Core internal telemetry wired to live mosaic_ztso_snoop
  logic [ROB_W-1:0]    core_head_index;
  logic                core_redirect_valid;
  logic [2:0]          core_mem_req_owner;
  logic [MEM_ID_W-1:0] core_mem_dmem_id;
  logic                core_coh_snoop_busy;
  logic [127:0]        core_ztso_obs;
  logic                ztso_track_full_c;

  // ----------------------------------------- Canonical mosaic_core Instance
  // Mandatory RVV 1.0 (VEC_ENABLE = 1'b1). u_fetch already instantiates with
  // ENABLE_PRED = 1'b0 inside canonical rtl/core/mosaic_core.sv.
  /* verilator lint_off PINCONNECTEMPTY */
  mosaic_core #(
      .HART_ID             (HART_ID),
      .RESET_PC            (RESET_PC),
      .VEC_ENABLE          (w4_chimera_mpu_pkg::W4_VEC_ENABLE),
      .BR_CKPTS            (BR_CKPTS),
      .VEC_COMPACT_PIPE128 (VEC_COMPACT_PIPE128),
      .GENERATE_UNCONV     (GENERATE_UNCONV),
      .PMM_PMLEN16_EN      (PMM_PMLEN16_EN),
      .ENABLE_PG16K        (ENABLE_PG16K),
      .L1_REG_DOUT_EN          (L1_REG_DOUT_EN),
      .ICG_EN                  (ICG_EN),
      .ZTSO_OBS_EXPORT         (1'b1),
      .ENABLE_W22_CSRS         (ENABLE_W22_CSRS),
      .ENABLE_AUX6_RENAME      (ENABLE_AUX6_RENAME),
      .ENABLE_CHIMERA_VM_FETCH (ENABLE_CHIMERA_VM_FETCH),
      .CORE_NUM_THREADS        (CORE_NUM_THREADS),
      .SYNC_PRED_SRAM          (SYNC_PRED_SRAM),
      .ENABLE_TILE_L0          (ENABLE_TILE_L0),
      .USE_ICS55_HARD_SRAM     (USE_ICS55_HARD_SRAM),
      .OMNI_EN                 (OMNI_EN),
      .COLD_SHADOW_BANK_EN     (COLD_SHADOW_BANK_EN),
      .CHIMERA_NANO_EN         (CHIMERA_NANO_EN),
      .WARM_ONLY_EN            (WARM_ONLY_EN),
      .ENABLE_TMA_PMU          (ENABLE_TMA_PMU)
  ) u_core (
      .clk                  (clk_i),
      .rst                  (rst_sync_c),
      .fab_dyn_i            (fab_dyn_i),
      .fab_sched_mode_i     (fab_sched_mode_i),
      .cache_en_i           (cache_en_i),
      .loc_llb_en_i         (1'b0),
      .loc_pf_en_i          (1'b0),
      .loc_pf_conf_thresh_i (2'd0),
      .loc_snoop_all_i      (snoop_inv_valid_i && snoop_inv_all_i),
      .lane_quota_req_i     (1'b0),
      .lane_quota_val_i     (5'd0),
      .vec_coalesce_dis_i   (1'b0),

      // Instruction memory port
      .imem_req_valid       (imem_req_valid_o),
      .imem_req             (core_imem_req),
      .imem_req_ready       (imem_req_ready_i),
      .imem_req_id          (imem_req_id_o),
      .imem_req_epoch       (imem_req_epoch_o),
      .imem_rsp_valid       (imem_rsp_valid_i),
      .imem_rsp_ready       (imem_rsp_ready_o),
      .imem_rsp             (core_imem_rsp),
      .imem_rsp_id          (imem_rsp_id_i),
      .imem_rsp_epoch       (imem_rsp_epoch_i),
      .imem_rsp_len         (imem_rsp_len_i),

      // Data memory port
      .dmem_req_valid       (dmem_req_valid_o),
      .dmem_req_dirty_wb    (dmem_req_dirty_wb_o),
      .dmem_req             (core_dmem_req),
      .dmem_req_ready       (dmem_req_ready_i),
      .dmem_rsp_valid       (dmem_rsp_valid_i),
      .dmem_rsp_ready       (dmem_rsp_ready_o),
      .dmem_rsp             (core_dmem_rsp),

      // External coherence invalidation (64B cache-line LR/SC reservation & snoop)
      .ext_write_valid      (snoop_inv_valid_i && !snoop_inv_all_i),
      .ext_write_addr       (snoop_inv_pa_i),
      .ext_write_bytes      (4'd8),
      .ext_write_line_i     (1'b1),

      // LR/SC & memory port classification
      .o_mem_res_valid      (),
      .o_mem_res_granule    (),
      .o_mem_lr_ctr         (),
      .o_mem_sc_ok_ctr      (),
      .o_mem_sc_fail_ctr    (),
      .o_mem_res_ext_inval_ctr (),
      .o_mem_dmem_kind      (),
      .o_mem_req_owner      (core_mem_req_owner),

      // Locality telemetry
      .o_loc_llb_hit        (),
      .o_loc_llb_miss       (),
      .o_loc_llb_bypass     (),
      .o_loc_llb_fill       (),
      .o_loc_llb_fill_refused (),
      .o_loc_llb_inv        (),
      .o_loc_mem_line       (),
      .o_loc_pf_issued      (),
      .o_loc_pf_useful      (),
      .o_loc_pf_useless     (),
      .o_loc_pf_late        (),
      .o_loc_pf_cancelled   (),
      .o_loc_pf_admitted    (),
      .o_loc_pf_fill        (),
      .o_loc_pf_fill_refused (),
      .o_loc_pf_mem         (),

      // Retire / RVFI stream
      .ev_valid             (rvfi_valid_o),
      .ev_trap              (rvfi_trap_o),
      .ev_seq               (),
      .ev_pc                (rvfi_pc_o),
      .ev_len               (),
      .ev_insn              (rvfi_insn_o),
      .ev_id                (),
      .ev_reg_we            (rvfi_rd_we_o),
      .ev_rd                (rvfi_rd_addr_o),
      .ev_value             (rvfi_rd_wdata_o),
      .ev_store             (rvfi_mem_we_o),
      .ev_store_addr        (rvfi_mem_addr_o),
      .ev_store_data        (rvfi_mem_wdata_o),
      .ev_store_size        (rvfi_mem_size_o),
      .ev_csr_we            (rvfi_csr_we_o),
      .ev_csr_addr          (rvfi_csr_addr_o),
      .ev_csr_value         (rvfi_csr_wdata_o),
      .ev_trap_cause        (),
      .ev_trap_tval         (),

      // LSU / device observability
      .o_mem_lq_alloc       (),
      .o_mem_lq_issue       (),
      .o_mem_lq_done        (),
      .o_mem_lq_blocked     (),
      .o_mem_lq_fwd_bytes   (),
      .o_mem_lq_mem_bytes   (),
      .o_mem_lq_fault       (),
      .o_mem_lq_query_mismatch (),
      .o_mem_lq_occupied    (),
      .o_mem_sq_alloc       (),
      .o_mem_sq_commit      (),
      .o_mem_sq_commit_stale (),
      .o_mem_sq_drain       (),
      .o_mem_sq_squash      (),
      .o_mem_sq_spared      (),
      .o_mem_sq_occupied    (),
      .o_mem_sq_auth        (),
      .o_mem_sq_fault       (),
      .o_mem_lsu_txn        (),
      .o_mem_lsu_misaligned (),
      .o_mem_lsu_access_fault (),
      .o_mem_lsu_busy       (),
      .o_mem_ins_stall      (),
      .o_mem_squash_valid   (),
      .o_mem_dev_txn        (),
      .o_mem_ram_txn        (),
      .o_mem_dev_wait       (),
      .o_mem_dev_hold       (),
      .o_mem_dmem_dev       (),
      .o_mem_dmem_id        (core_mem_dmem_id),
      .o_dbg_mmio           (),

      // Core counters & cluster observability
      .o_commit_ctr         (commit_ctr_o),
      .o_illegal_ctr        (),
      .o_redirect_ctr       (),
      .o_recovering_ctr     (),
      .o_cycle_ctr          (cycle_ctr_o),
      .o_c_count            (),
      .o_c_grant_valid      (),
      .o_c_grant_uop        (),
      .o_c_alu_ctr          (),
      .o_c_branch_ctr       (),
      .o_muldiv_ctr         (),
      .o_wb_pub_valid       (),
      .o_wb_pub_index       (),
      .o_wb_pub_gen         (),
      .o_wb_pub_value       (),
      .o_wb_wr_ctr          (),
      .o_wb_wake_ctr        (),
      .o_wb_stale_ctr       (),
      .o_wb_dup_ctr         (),
      .o_wb_collision_ctr   (),
      .o_wb_drop_ctr        (),
      .o_free_count         (),
      .o_squash_not_committed_ctr (),
      .o_squash_underflow_ctr (),
      .o_journal_overflow_ctr (),
      .o_rob_occupied       (),
      .o_rob_free           (),
      .o_desc_live          (),
      .o_rename_boundary    (),
      .o_redir_act_ctr      (),
      .o_redir_wait_ctr     (),
      .o_redir_dead_ctr     (),
      .o_redirect_valid     (core_redirect_valid),
      .o_redirect_pc        (),
      .o_fetch_pc           (),
      .o_squash_acc_ctr     (),
      .o_ckpt_ctr           (),
      .o_dbg_redir_bundle   (),
      .o_dbg_fetch_state    (core_ztso_obs),

      // Interrupts & timer (MEIP and SEIP routed independently per Priv Spec)
      .irq_soft_i           (irq_msip_i),
      .irq_timer_i          (irq_mtip_i),
      .irq_ext_i            (irq_meip_i),
      .irq_seip_i           (irq_seip_i),
      .mtime_i              (mtime_i),

      // CSR / FP / Vector telemetry
      .o_csr_mstatus        (),
      .o_csr_mtvec          (),
      .o_csr_mepc           (),
      .o_csr_mcause         (),
      .o_csr_mtval          (),
      .o_csr_mscratch       (),
      .o_csr_mie            (),
      .o_csr_mip            (),
      .o_csr_fcsr           (),
      .o_csr_fflags         (),
      .o_csr_frm            (),
      .o_fp_issue_ctr       (),
      .o_fp_commit_ctr      (),
      .o_fp_flags_ctr       (),
      .o_fp_merge_ctr       (),
      .o_vec_vtype          (),
      .o_vec_vl             (vec_vl_o),
      .o_vec_vstart         (),
      .o_vec_vcsr           (),
      .o_vec_vlenb          (vec_vlenb_o),
      .o_vec_vlmax          (),
      .o_vec_vill           (),
      .o_vec_macro_ctr      (vec_macro_ctr_o),
      .o_vec_elem_ctr       (vec_elem_ctr_o),
      .o_vec_trap_ctr       (),
      .o_vec_retire_ctr     (vec_retire_ctr_o),
      .o_vec_fault_ctr      (),
      .o_vec_lsu_req_ctr    (),
      .o_vec_chain_accept_ctr (),
      .o_vec_chain_refuse_ctr (),
      .o_vec_desc_alloc_ctr (),
      .o_vec_desc_release_ctr (),
      .o_vec_alu_elems      (),
      .o_vec_alu_src_rd_ctr (),
      .o_vec_alu_acc        (),
      .o_vec_vrf_rd_ctr     (),
      .o_vec_vrf_wr_ctr     (),
      .o_vec_vrf_bad_ctr    (),
      .o_vec_vrf_rows       (),
      .o_vec_vrf_banks      (),
      .o_vec_dbg0           (),
      .o_vec_dbg1           (),
      .o_vec_dbg2           (),
      .o_lane_quota         (),
      .o_lane_req_quota     (),
      .o_lane_gen           (),
      .o_lane_busy          (),
      .o_lane_stop_admit    (),
      .o_lane_macro_live    (),
      .o_lane_publish_ctr   (),
      .o_lane_ack_req_ctr   (),
      .o_lane_ack_ctr       (),
      .o_lane_req_mid_macro_ctr (),
      .o_lane_pub_mid_macro_ctr (),
      .o_lane_abort_ctr     (),
      .o_lane_elem_ctr      (),
      .o_vec_lsu_merge_ctr  (),
      .o_lane_quota_max     (),
      .o_lane_quota_reset   (),
      .o_geom_prf_banks     (),
      .o_geom_cache_line_bytes (),
      .o_geom_cache_sets    (),
      .o_geom_cache_ways    (),
      .o_csr_wr_ctr         (),
      .o_csr_illegal_wr_ctr (),
      .o_csr_trap_ctr       (),
      .o_csr_mret_ctr       (),
      .o_trap_valid         (trap_valid_o),
      .o_trap_is_irq        (),
      .o_trap_cause         (trap_cause_o),
      .o_trap_tval          (trap_tval_o),
      .o_trap_epc           (trap_epc_o),
      .o_trap_target        (),
      .o_mret_valid         (),
      .o_mret_target        (),
      .o_priv               (priv_mode_o),
      .o_medeleg            (),
      .o_mideleg            (),
      .o_sret_valid         (),
      .o_sret_target        (),
      .o_sstatus            (),
      .o_stvec              (),
      .o_sepc               (),
      .o_scause             (),
      .o_stval              (),
      .o_sscratch           (),
      .o_satp               (),
      .o_csr_sret_ctr       (),
      .o_csr_trap_s_ctr     (),
      .o_csr_priv_illegal_ctr (),
      .o_csr_priv_change_ctr (),
      .o_v                  (),
      .o_vsatp              (),
      .o_hgatp              (),
      .o_hstatus            (),
      .o_vsstatus           (),
      .o_vstvec             (),
      .o_vsepc              (),
      .o_hedeleg            (),
      .o_hideleg            (),
      .o_htval              (),
      .o_pmp_query_ctr      (),
      .o_pmp_deny_ctr       (),
      .o_pmp_fetch_deny_ctr (),
      .o_pmp_locked_ctr     (),
      .o_pmp_store_deny_ctr (),
      .o_pmp_data_matched   (),
      .o_pmp_data_locked    (),
      .o_pmp_fetch_matched  (),
      .o_pmp_fetch_locked   (),
      .o_csr_pmp_sel        (),
      .o_pmp_cfg            (),
      .o_pmp_addr           (),
      .o_irq_valid          (),
      .o_irq_cause          (),
      .o_irq_ctr            (),
      .o_wfi_halt           (wfi_halt_o),
      .o_spurious_wake_ctr  (),
      .o_halt_cycles        (),
      .o_sys_exec_ctr       (),
      .o_exc_capture_ctr    (),
      .o_exc_gen_mismatch_ctr (),
      .o_trap_irq_ctr       (),
      .o_sys_redirect_ctr   (),
      .o_tlb_hit_ctr        (),
      .o_tlb_miss_ctr       (),
      .o_tlb_install_ctr    (),
      .o_tlb_walk_ctr       (),
      .o_tlb_stale_ctr      (),
      .o_tlb_sfence_ctr     (),
      .o_tlb_satp_flush_ctr (),
      .o_tlb_gen            (),
      .o_itlb_sfence_ctr    (),
      .o_itlb_hit_ctr       (),
      .o_itlb_install_ctr   (),

      // Debug & ROB head observation
      .o_dbg_deliver_valid  (),
      .o_dbg_deliver_pc     (),
      .o_dbg_deliver_bits   (),
      .o_dbg_head_valid     (),
      .o_dbg_head_complete  (),
      .o_dbg_head_index     (core_head_index),
      .o_dbg_head_pc        (),
      .o_dbg_desc_rd        (),
      .o_dbg_alloc_ctr      (),
      .o_dbg_alloc_lane_ctr (),
      .o_dbg_group_ctr      (),
      .o_dbg_insert_group_ctr (),
      .o_dbg_disp_occ_sum   (),
      .o_dbg_iq_occ_sum     (),
      .o_dbg_iqueue_occ_sum (),
      .o_dbg_barrier_ctr    (),
      .o_dbg_group_offer_ctr (),
      .o_dbg_prefix_eligible_ctr (),
      .o_dbg_fetch_rsp_ctr  (),
      .o_dbg_fetch_req_ctr  (),
      .o_dbg_recover_ctr    (),
      .o_dbg_ins_ctr        (),
      .o_dbg_spec_map       (),
      .o_dbg_gen_valid      (),
      .o_dbg_wb_done        (),

      // Fabric & PMU
      .o_fab_unit_issues    (),
      .o_fab_reason_ctr     (),
      .o_fab_grant_ctr      (),
      .o_fab_stall_ctr      (),
      .o_fab_reject_ctr     (),
      .o_fab_units          (),
      .o_fab_classes        (),
      .o_fab_age_w          (),
      .o_fab_occ_w          (),
      .o_fab_unit_w         (),
      .o_fab_alloc_bank     (),
      .o_fab_bp_captured_ctr (),
      .o_fab_bp_hit_ctr     (),
      .o_fab_bp_unauth_ctr  (),
      .o_fab_bp_flush_ctr   (),
      .o_fab_reconfig_ctr   (),
      .o_pmu_uop_insert_ctr (),
      .o_pmu_uop_issue_ctr  (),
      .o_pmu_uop_kill_ctr   (),
      .o_pmu_dcache_txn_ctr (),
      .o_pmu_dcache_hit_ctr (),
      .o_pmu_dcache_miss_ctr (),
      .o_pmu_dcache_refill_ctr (),
      .o_pmu_dcache_wb_ctr  (),
      .o_pmu_icache_miss_ctr (),

      // Unconventional / frontend / fusion hooks
      .unconv_lt_en_i       (1'b0),
      .unconv_mpp_en_i      (1'b0),
      .unconv_shadow_en_i   (1'b0),
      .unconv_vrep_en_i     (1'b0),
      .unconv_bctrl_en_i    (1'b0),
      .unconv_spec_off_i    (1'b1),
      .o_unconv_lt_l_cnt    (),
      .o_unconv_lt_t_cnt    (),
      .o_unconv_rc_hit_cnt  (),
      .o_unconv_rc_miss_cnt (),
      .o_unconv_fusion_pkt_cnt (),
      .o_unconv_mpp_issued_cnt (),
      .o_unconv_mpp_drop_cnt (),
      .o_unconv_tok_val_hit_cnt (),
      .o_unconv_tok_fallback_cnt (),
      .o_unconv_l0_hit_cnt  (),
      .o_unconv_l0_inv_cnt  (),
      .o_unconv_shadow_pf_cnt (),
      .o_unconv_vrep_comp_cnt (),
      .o_unconv_bctrl_mode  (),
      .fe_bpu_en_i          (fe_bpu_en_i),
      .fe_fast_fetch_en_i   (fe_fast_fetch_en_i),
      .o_fe_br_total_ctr    (),
      .o_fe_br_mispred_ctr  (),
      .o_fe_fbuf_hit_ctr    (),
      .o_fe_fbuf_miss_ctr   (),
      .o_fe_dual_push_ctr   (),
      .o_fe_empty_cyc_ctr   (),
      .ext_admit_hold_i     (1'b0),
      .ext_borrow_wb_valid_i(1'b0),
      .ext_borrow_wb_ev_i   ('0),
      .ext_borrow_wb_ready_o(),
      .o_inflight_busy      (inflight_busy_o),
      .o_arch_pc            (arch_pc_o),
      .o_arch_asid          (),
      .o_coh_wr_valid       (coh_wr_valid_o),
      .o_coh_wr_addr        (coh_wr_addr_o),
      .o_coh_wr_bytes       (coh_wr_bytes_o),
      .o_coh_wr_all         (coh_wr_all_o),
      .o_coh_snoop_busy     (core_coh_snoop_busy),
      .fe_policy_ovr_en_i   (1'b0),
      .fe_policy_i          (32'h0001_FFFF),
      .o_fe_policy_eff_o    (),
      .o_fe_fus_ext_ctr     (),
      .o_fe_lb_multibr_hit_ctr (),
      .chimera_inj_en_i        (chimera_inj_en_i),
      .chimera_inj_valid_i     (chimera_inj_valid_i),
      .chimera_inj_count_i     (chimera_inj_count_i),
      .chimera_inj_pc_i        (chimera_inj_pc_i),
      .chimera_inj_ctl_i       (chimera_inj_ctl_i),
      .chimera_inj_len_i       (chimera_inj_len_i),
      .chimera_inj_bits_i      (chimera_inj_bits_i),
      .chimera_inj_ready_o     (chimera_inj_ready_o),
      .chimera_ztso_en_i       (ztso_force_en_i),
      .pg16k_en_i              (pg16k_en_i),
      .ztso_replay_valid_i     (ztso_replay_valid_o),
      .ztso_replay_rob_idx_i   (ztso_replay_rob_o),
      .ztso_track_full_i       (ztso_track_full_c),
      .entropy_seed_i          (entropy_seed_i),
      .chimera_cfg_valid_i     (chimera_cfg_valid_i),
      .chimera_cfg_op_i        (chimera_cfg_op_i),
      .chimera_cfg_idx_i       (chimera_cfg_idx_i),
      .chimera_cfg_subword_i   (chimera_cfg_subword_i),
      .chimera_cfg_data_i      (chimera_cfg_data_i),
      .chimera_cfg_ready_o     (chimera_cfg_ready_o),
      .chimera_cfg_reject_o    (chimera_cfg_reject_o),
      .chimera_xcmd_valid_i    (chimera_xcmd_valid_i),
      .chimera_xcmd_op_i       (chimera_xcmd_op_i),
      .chimera_xcmd_arg_i      (chimera_xcmd_arg_i),
      .chimera_xcmd_ready_o    (chimera_xcmd_ready_o),
      .chimera_xcmd_ok_o       (chimera_xcmd_ok_o),
      .chimera_xcmd_reject_o   (chimera_xcmd_reject_o),
      .chimera_xcmd_fault_code_o (chimera_xcmd_fault_code_o),
      .chimera_pack_state_o    (chimera_pack_state_o),
      .chimera_pack_hash_o     (chimera_pack_hash_o),
      .tma_pmu_flat_o          (tma_pmu_flat_o),
      .tma_diag_pmu_flat_o     (tma_diag_pmu_flat_o),
      .dmem_req_pbmt_o         (dmem_req_pbmt_o),
      .o_coh_cmo_valid         (coh_cmo_valid_o),
      .o_coh_cmo_op            (coh_cmo_op_o),
      .o_coh_cmo_pa            (coh_cmo_pa_o),
      .coh_cmo_ready_i         (coh_cmo_ready_i),
      // Explicit unconnected ties for unused Pod Donor Ring outputs (0 slang warnings)
      .pod_donor_worker_busy_o     (),
      .pod_donor_m_ins0_valid_o    (),
      .pod_donor_m_ins0_pay_o      (),
      .pod_donor_m_ins1_valid_o    (),
      .pod_donor_m_ins1_pay_o      (),
      .pod_donor_m_md_valid_o      (),
      .pod_donor_m_md_pay_o        (),
      .pod_donor_m_wu_valid_o      (),
      .pod_donor_m_wu_pay_o        (),
      .pod_donor_m_flush_o         (),
      .pod_donor_m_pflush_v_o      (),
      .pod_donor_m_pflush_head_o   (),
      .pod_donor_m_pflush_keep_o   (),
      .pod_donor_m_wb_ready_o      (),
      .pod_donor_m_redir_ack_o     (),
      .pod_donor_w_iq_cnt_o        (),
      .pod_donor_w_flush_busy_o    (),
      .pod_donor_w_md_ready_o      (),
      .pod_donor_w_wb_valid_o      (),
      .pod_donor_w_wb_ev_o         (),
      .pod_donor_w_redir_valid_o   (),
      .pod_donor_w_redir_pay_o     (),
      .pod_donor_w_md_wb_valid_o   (),
      .pod_donor_w_md_wb_ev_o      (),
      .pod_donor_local_issue_inc_o (),
      .pod_donor_local_exec_inc_o  (),
      .pod_donor_local_wb_inc_o    (),
      .pod_donor_worker_exec_inc_o ()
  );
  /* verilator lint_on PINCONNECTEMPTY */

  // ---------------------------------------- Live Dynamic Ztso Snoop Engine
  // Mirrors software writes to CSR 0x7C1 (mcfg_ztso) from the core's retire
  // event stream, tracks live unretired data loads by ROB index and physical
  // address, and detects cross-hart snoop violations in real time with 0%
  // overhead when Ztso is disabled (default RVWMO mode).
  localparam int unsigned ROB_W_P1 = ROB_W + 1;
  localparam logic [ROB_W_P1-1:0] ROB_N_EXT = ROB_W_P1'(ROB_N);

  function automatic logic [ROB_W-1:0] ztso_rob_add(
      input logic [ROB_W-1:0] base_idx,
      input logic [ROB_W-1:0] offset
  );
    logic [ROB_W_P1-1:0] sum_ext;
    sum_ext = {1'b0, base_idx} + {1'b0, offset};
    if (sum_ext >= ROB_N_EXT) begin
      ztso_rob_add = ROB_W'(sum_ext - ROB_N_EXT);
    end else begin
      ztso_rob_add = sum_ext[ROB_W-1:0];
    end
  endfunction

  logic                 ztso_csr_en_q;
  logic                 ztso_en_eff_c;
  logic [LQ_IDX_W-1:0]  ztso_alloc_idx_c;
  logic [ROB_W-1:0]     ztso_slot_rob_q [0:LQ_N-1];
  logic [XLEN-7:0]      ztso_slot_cl_q  [0:LQ_N-1];
  logic [LQ_N-1:0]      ztso_ret_pend_q;
  logic [LQ_N-1:0]      ztso_tracked_valid;
  logic                 ztso_snoop_engine_busy;

  // Unpack Ztso internal observation bundle from u_core (tracks L1D hits + misses)
  logic [XLEN-1:0]      obs_ld_pa_c;
  logic [ROB_W-1:0]     obs_ld_rob_c;
  logic [ROB_W-1:0]     obs_pflush_rob_c;
  logic                 obs_ld_exec_v_c;
  logic                 obs_pflush_v_c;
  logic                 obs_fflush_v_c;
  logic                 obs_core_ztso_en_c;

  assign obs_ld_pa_c        = core_ztso_obs[63:0];
  assign obs_ld_rob_c       = core_ztso_obs[64 +: ROB_W];
  assign obs_pflush_rob_c   = core_ztso_obs[80 +: ROB_W];
  assign obs_ld_exec_v_c    = core_ztso_obs[96];
  assign obs_pflush_v_c     = core_ztso_obs[97];
  assign obs_fflush_v_c     = core_ztso_obs[98];
  assign obs_core_ztso_en_c = core_ztso_obs[99];

  /* verilator lint_off UNUSEDSIGNAL */
  logic unused_dmem_id_fields;
  assign unused_dmem_id_fields = (^core_mem_dmem_id) ^ (^core_mem_req_owner) ^
                                 core_redirect_valid ^
                                 (^core_ztso_obs[79:64]) ^ (^core_ztso_obs[95:80]) ^
                                 obs_core_ztso_en_c ^ (^core_ztso_obs[127:100]);
  /* verilator lint_on UNUSEDSIGNAL */

  // Full ROB flush (`obs_fflush_v_c` = `rob_flush_pulse`) flushes all tracked loads;
  // branch mispredict (`obs_pflush_v_c`) ONLY flushes younger loads (`is_younger`)
  // and MUST NOT trigger `ztso_fflush_c` (`core_redirect_valid` pulses on branch
  // recovery too, so it is intentionally excluded from `ztso_fflush_c`!).
  logic ztso_fflush_c, ztso_pflush_c, ztso_ld_flush_valid_c;
  assign ztso_fflush_c         = obs_fflush_v_c || trap_valid_o;
  assign ztso_pflush_c         = !ztso_fflush_c && obs_pflush_v_c;
  assign ztso_ld_flush_valid_c = ztso_fflush_c || ztso_pflush_c;

  // Match ALL retiring lanes (0..RET_N-1) against tracked load ROB indices and
  // drain multi-load same-cycle retirements via reset-clean ztso_ret_pend_q.
  logic [LQ_N-1:0]     ztso_ret_hit_c;
  logic [LQ_N-1:0]     ztso_ret_cand_c;
  logic [LQ_N-1:0]     ztso_ret_pend_next_c;
  logic                ztso_ld_retire_valid_c;
  logic [LQ_IDX_W-1:0] ztso_ld_retire_idx_c;
  logic [LQ_N-1:0]     ztso_slot_live_c;
  logic                ztso_has_slot_c;
  logic                ztso_ld_exec_valid_c;

  always_comb begin : comb_ztso_slot_and_retire
    logic                same_cl_hit_v;
    logic [LQ_IDX_W-1:0] same_cl_idx_v;
    logic                free_found_v;
    logic [LQ_IDX_W-1:0] free_idx_v;
    logic [ROB_W-1:0]    pflush_dist_v, slot_dist_v;

    ztso_ret_hit_c         = {LQ_N{1'b0}};
    ztso_ret_cand_c        = {LQ_N{1'b0}};
    ztso_ld_retire_valid_c = 1'b0;
    ztso_ld_retire_idx_c   = {LQ_IDX_W{1'b0}};
    pflush_dist_v          = obs_pflush_rob_c - core_head_index;

    if (ztso_en_eff_c) begin
      for (int unsigned k = 0; k < LQ_N; k = k + 1) begin
        slot_dist_v = ztso_slot_rob_q[k] - core_head_index;
        if (ztso_tracked_valid[k] && !(ztso_pflush_c && (slot_dist_v >= pflush_dist_v))) begin
          for (int unsigned lane = 0; lane < RET_N; lane = lane + 1) begin
            if (rvfi_valid_o[lane] && !rvfi_trap_o[lane] &&
                (ztso_slot_rob_q[k] == ztso_rob_add(core_head_index, ROB_W'(lane)))) begin
              ztso_ret_hit_c[k] = 1'b1;
            end
          end
        end
        ztso_ret_cand_c[k] = ((ztso_ret_pend_q[k] && ztso_tracked_valid[k] &&
                               !(ztso_pflush_c && (slot_dist_v >= pflush_dist_v))) ||
                              ztso_ret_hit_c[k]);
      end

      for (int unsigned k = 0; k < LQ_N; k = k + 1) begin
        if (!ztso_ld_retire_valid_c && ztso_ret_cand_c[k]) begin
          ztso_ld_retire_valid_c = 1'b1;
          ztso_ld_retire_idx_c   = LQ_IDX_W'(k);
        end
      end
    end

    // Free-slot / same-(ROB, cacheline) deduplication scan (never overwrites live entries!)
    same_cl_hit_v = 1'b0;
    same_cl_idx_v = {LQ_IDX_W{1'b0}};
    free_found_v  = 1'b0;
    free_idx_v    = {LQ_IDX_W{1'b0}};
    for (int unsigned k = 0; k < LQ_N; k = k + 1) begin
      slot_dist_v = ztso_slot_rob_q[k] - core_head_index;
      ztso_slot_live_c[k] = ztso_tracked_valid[k] &&
                            !ztso_fflush_c &&
                            !(ztso_pflush_c && (slot_dist_v >= pflush_dist_v)) &&
                            !(ztso_ld_retire_valid_c && (ztso_ld_retire_idx_c == LQ_IDX_W'(k)));
      if (ztso_slot_live_c[k] && (ztso_slot_rob_q[k] == obs_ld_rob_c) &&
          (ztso_slot_cl_q[k] == obs_ld_pa_c[XLEN-1:6]) && !ztso_ret_cand_c[k]) begin
        same_cl_hit_v = 1'b1;
        same_cl_idx_v = LQ_IDX_W'(k);
      end
      if (!free_found_v && !ztso_slot_live_c[k]) begin
        free_found_v = 1'b1;
        free_idx_v   = LQ_IDX_W'(k);
      end
    end

    ztso_has_slot_c      = same_cl_hit_v || free_found_v;
    ztso_alloc_idx_c     = same_cl_hit_v ? same_cl_idx_v : free_idx_v;
    ztso_ld_exec_valid_c = ztso_en_eff_c && obs_ld_exec_v_c && !ztso_fflush_c && ztso_has_slot_c;

    ztso_ret_pend_next_c = ztso_ret_cand_c;
    if (ztso_ld_retire_valid_c) begin
      ztso_ret_pend_next_c[ztso_ld_retire_idx_c] = 1'b0;
    end
    if (ztso_ld_exec_valid_c) begin
      ztso_ret_pend_next_c[ztso_alloc_idx_c] = 1'b0;
    end
  end

  assign ztso_track_full_c = ZTSO_SNOOP_EN && ztso_en_eff_c && (&ztso_tracked_valid);

  always_ff @(posedge clk_i) begin : ff_ztso_track_ctrl
    if (rst_sync_c) begin
      ztso_csr_en_q   <= 1'b0;
      ztso_ret_pend_q <= {LQ_N{1'b0}};
      for (int unsigned k = 0; k < LQ_N; k = k + 1) begin
        ztso_slot_rob_q[k] <= {ROB_W{1'b0}};
        ztso_slot_cl_q[k]  <= {(XLEN-6){1'b0}};
      end
    end else begin
      // Snoop CSR 0x7C1 (mcfg_ztso) architectural retirement writes
      for (int unsigned lane = 0; lane < RET_N; lane = lane + 1) begin
        if (rvfi_valid_o[lane] && rvfi_csr_we_o[lane] &&
            (rvfi_csr_addr_o[lane*12 +: 12] == 12'h7C1)) begin
          ztso_csr_en_q <= rvfi_csr_wdata_o[lane*XLEN];
        end
      end

      if (!ztso_en_eff_c || ztso_fflush_c) begin
        ztso_ret_pend_q <= {LQ_N{1'b0}};
      end else begin
        ztso_ret_pend_q <= ztso_ret_pend_next_c;
        if (ztso_ld_exec_valid_c) begin
          ztso_slot_rob_q[ztso_alloc_idx_c] <= obs_ld_rob_c;
          ztso_slot_cl_q[ztso_alloc_idx_c]  <= obs_ld_pa_c[XLEN-1:6];
        end
      end
    end
  end

  assign ztso_en_eff_c = ZTSO_SNOOP_EN && (ztso_csr_en_q || ztso_force_en_i);
  assign ztso_en_o     = ztso_en_eff_c;

  generate
    if (ZTSO_SNOOP_EN) begin : gen_ztso_snoop
      mosaic_ztso_snoop #(
          .LQ_DEPTH    (LQ_N),
          .ROB_W       (ROB_W),
          .PA_W        (XLEN),
          .CL_OFF_W    (6),
          .ROB_ENTRIES (ROB_N)
      ) u_ztso_snoop (
          .clk_i               (clk_i),
          .rst_i               (rst_sync_c),
          .ztso_en_i           (ztso_en_eff_c),
          .rob_head_i          (core_head_index),
          .ld_exec_valid_i     (ztso_ld_exec_valid_c),
          .ld_exec_lq_idx_i    (ztso_alloc_idx_c),
          .ld_exec_rob_i       (obs_ld_rob_c),
          .ld_exec_pa_i        (obs_ld_pa_c),
          .ld_retire_valid_i   (ztso_ld_retire_valid_c),
          .ld_retire_lq_idx_i  (ztso_ld_retire_idx_c),
          .ld_flush_valid_i    (ztso_ld_flush_valid_c),
          .ld_flush_all_i      (ztso_fflush_c),
          .ld_flush_rob_i      (obs_pflush_rob_c),
          .snoop_inv_valid_i   (snoop_inv_valid_i),
          .snoop_inv_all_i     (snoop_inv_all_i),
          .snoop_inv_pa_i      (snoop_inv_pa_i),
          .ztso_replay_valid_o (ztso_replay_valid_o),
          .ztso_replay_rob_o   (ztso_replay_rob_o),
          .ztso_replay_lq_idx_o(ztso_replay_lq_idx_o),
          .ztso_snoop_busy_o   (ztso_snoop_engine_busy),
          .tracked_valid_o     (ztso_tracked_valid),
          .replay_ctr_o        (ztso_replay_ctr_o)
      );
    end else begin : gen_no_ztso_snoop
      assign ztso_replay_valid_o   = 1'b0;
      assign ztso_replay_rob_o     = {ROB_W{1'b0}};
      assign ztso_replay_lq_idx_o  = {LQ_IDX_W{1'b0}};
      assign ztso_snoop_engine_busy = 1'b0;
      assign ztso_tracked_valid    = {LQ_N{1'b0}};
      assign ztso_replay_ctr_o     = 32'd0;
    end
  endgenerate

  assign ztso_snoop_busy_o = ztso_snoop_engine_busy || core_coh_snoop_busy;

endmodule : w4_chimera_mpu_top

`default_nettype wire
`endif // W4_CHIMERA_MPU_TOP_SV_
