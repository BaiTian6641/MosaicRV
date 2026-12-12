// ============================================================================
// w4_chimera_mpu_pkg.sv -- Canonical Product Package for MosaicRV W4-Chimera-MPU
// (MR-MPU-H: Full-RVA23U64 + RVA23S64 + Mandatory RVV 1.0 + Dynamic Ztso +
// Native Zacas/Zabha/Zalasr + Smnpm/Ssnpm Application & Embedded MPU Core).
//
// Strictly MosaicRV native product definitions: zero duplicated core RTL,
// zero vendor-proprietary ISA dependencies, zero $mod/$div operators.
// ============================================================================

`ifndef W4_CHIMERA_MPU_PKG_SV_
`define W4_CHIMERA_MPU_PKG_SV_

package w4_chimera_mpu_pkg;
  /* verilator lint_off UNUSEDPARAM */

  // ------------------------------------------------------- Product identity
  localparam logic [31:0] W4_PRODUCT_ID     = 32'h5734_4D50; // ASCII "W4MP"
  localparam logic [15:0] W4_VERSION_MAJOR  = 16'd1;
  localparam logic [15:0] W4_VERSION_MINOR  = 16'd0;

  // ------------------------------------------------ SKU & Node Enumerations
  // Distinct 3-bit wire SKU IDs: W4_STD_PROD (3'd4) is NEVER aliased to W4_STD (3'd0).
  typedef enum logic [2:0] {
    SKU_STANDARD = 3'd0, // 1x 128-bit RVV 1.0 VPU lane (default single-thread MPU)
    SKU_N1       = 3'd1, // 2x 128-bit RVV 1.0 VPU lanes (high-throughput vector MPU)
    SKU_SMT      = 3'd2, // Optional 2-thread adaptive SMT W4-Chimera-MPU-SMT (SMT_THREADS=2)
    SKU_130NM    = 3'd3, // Trimmed 130nm silicon profile (ROB=64, PRF=128, BR_CKPTS=4, PIPE128, no unconv)
    SKU_STD_PROD = 3'd4  // Industrial production full-geometry SKU (ROB=128, PRF=160, PIPE128, PG16K, PMLEN16, Chimera VM fetch)
  } w4_sku_e;

  // Extended 3-bit SKU profile ID (1:1 aligned with distinct 3-bit w4_sku_e wire IDs).
  typedef enum logic [2:0] {
    SKU_PROFILE_STANDARD = 3'd0,
    SKU_PROFILE_N1       = 3'd1,
    SKU_PROFILE_SMT      = 3'd2,
    SKU_PROFILE_130NM    = 3'd3,
    SKU_PROFILE_STD_PROD = 3'd4
  } w4_sku_profile_e;

`ifdef W4_DEFAULT_SKU_STD_PROD
  localparam w4_sku_e         W4_DEFAULT_SKU         = SKU_STD_PROD;
  localparam w4_sku_profile_e W4_DEFAULT_SKU_PROFILE = SKU_PROFILE_STD_PROD;
  localparam bit              W4_STD_PROD_EN         = 1'b1;
`elsif W4_DEFAULT_SKU_130NM
  localparam w4_sku_e         W4_DEFAULT_SKU         = SKU_130NM;
  localparam w4_sku_profile_e W4_DEFAULT_SKU_PROFILE = SKU_PROFILE_130NM;
  localparam bit              W4_STD_PROD_EN         = 1'b0;
`elsif W4_DEFAULT_SKU_SMT
  localparam w4_sku_e         W4_DEFAULT_SKU         = SKU_SMT;
  localparam w4_sku_profile_e W4_DEFAULT_SKU_PROFILE = SKU_PROFILE_SMT;
  localparam bit              W4_STD_PROD_EN         = 1'b0;
`elsif W4_DEFAULT_SKU_N1
  localparam w4_sku_e         W4_DEFAULT_SKU         = SKU_N1;
  localparam w4_sku_profile_e W4_DEFAULT_SKU_PROFILE = SKU_PROFILE_N1;
  localparam bit              W4_STD_PROD_EN         = 1'b0;
`else
  localparam w4_sku_e         W4_DEFAULT_SKU         = SKU_STANDARD;
  localparam w4_sku_profile_e W4_DEFAULT_SKU_PROFILE = SKU_PROFILE_STANDARD;
  localparam bit              W4_STD_PROD_EN         = 1'b0;
`endif

  typedef enum logic [2:0] {
    NODE_SKY130HD      = 3'd0, // SkyWater 130nm HD open foundry PDK (validation/backup)
    NODE_IHP_SG13G2    = 3'd1, // IHP 130nm SG13G2 7-metal primary open foundry PDK
    NODE_NANGATE45     = 3'd2, // Nangate45 45nm academic high-speed reference PDK
    NODE_FOUNDRY_28_12 = 3'd3, // Generic 28nm/12nm foundry pack
    NODE_FOUNDRY_5_3   = 3'd4, // Generic 5nm/3nm advanced foundry pack
    NODE_IHP_SG13CMOS5L = 3'd5 // IHP 130nm SG13CMOS5L 5-metal pure CMOS PDK
  } w4_node_e;

  // ---------------------------------------- Canonical W4-Chimera-MPU Geometry
  localparam int unsigned W4_XLEN            = 64;
  localparam int unsigned W4_VLEN            = 128;
  localparam int unsigned W4_ELEN            = 64;

  localparam int unsigned W4_FETCH_WIDTH     = 4;
  localparam int unsigned W4_DECODE_WIDTH    = 4;
  localparam int unsigned W4_RENAME_WIDTH    = 4;
  localparam int unsigned W4_DISPATCH_WIDTH  = 4;
  localparam int unsigned W4_RETIRE_WIDTH    = 4;

  localparam int unsigned W4_ROB_ENTRIES     = 128;
  localparam int unsigned W4_STD_PRF_ENTRIES = 160;
  localparam int unsigned W4_N1_PRF_ENTRIES  = 192;
  localparam int unsigned W4_LQ_ENTRIES      = 32;
  localparam int unsigned W4_SQ_ENTRIES      = 24;
  localparam int unsigned W4_SQ_ENTRIES_ALT  = 32;
  localparam int unsigned W4_LSU_UNITS       = 3;
  localparam int unsigned W4_STD_FPU_UNITS   = 1;
  localparam int unsigned W4_N1_FPU_UNITS    = 2;
  localparam int unsigned W4_L1I_BYTES       = 65536; // 64 KiB (256 sets x 4 ways x 64B)
  localparam int unsigned W4_L1D_BYTES       = 65536; // 64 KiB (256 sets x 4 ways x 64B)
  localparam int unsigned W4_CACHE_LINE_B    = 64;

  localparam int unsigned W4_STD_VPU_LANES   = 1;
  localparam int unsigned W4_N1_VPU_LANES    = 2;

  // Wave 19B W4_130NM trimmed geometry & pruning defaults (W4_STD/N1/SMT unchanged)
  localparam int unsigned W4_130NM_ROB_ENTRIES         = 64;
  localparam int unsigned W4_130NM_PRF_ENTRIES         = 128;
  localparam int unsigned W4_130NM_LQ_ENTRIES          = 16;
  localparam int unsigned W4_130NM_SQ_ENTRIES          = 16;
  localparam int unsigned W4_130NM_IDEC_QUEUE_ENTRIES  = 16;
  localparam int unsigned W4_130NM_IQ_ENTRIES          = 8;
  localparam int unsigned W4_STD_BR_CKPTS              = 16;
  localparam int unsigned W4_130NM_BR_CKPTS            = 4;
  localparam bit          W4_STD_VEC_COMPACT_PIPE128   = 1'b0;
  localparam bit          W4_130NM_VEC_COMPACT_PIPE128 = 1'b1;
  localparam bit          W4_STD_GENERATE_UNCONV       = 1'b1;
  localparam bit          W4_130NM_GENERATE_UNCONV     = 1'b0;

  // Wave 20B Track 3: Inline core buffer geometry profiles (W4_STD untouched)
  localparam int unsigned W4_STD_FE_LBUF_LINES         = 128;
  localparam int unsigned W4_130NM_FE_LBUF_LINES       = 4;
  localparam int unsigned W4_STD_LB_DEPTH              = 16;
  localparam int unsigned W4_130NM_LB_DEPTH            = 16;
  localparam int unsigned W4_STD_BPU_UPD_N             = 32;
  localparam int unsigned W4_130NM_BPU_UPD_N           = 16;
  localparam int unsigned W4_STD_FE_PF_N               = 32;
  localparam int unsigned W4_130NM_FE_PF_N             = 16;

  // Wave 20B.2: Industrial W4_STD_PROD silicon profile (full W4_STD geometry:
  // ROB=128, PRF=160, LQ=32, SQ=24, 64K/64K L1 with commercial pruning)
  localparam int unsigned W4_STD_PROD_BR_CKPTS            = 8;
  localparam bit          W4_STD_PROD_VEC_COMPACT_PIPE128 = 1'b1;
  localparam bit          W4_STD_PROD_GENERATE_UNCONV     = 1'b0;
  localparam int unsigned W4_STD_PROD_FE_LBUF_LINES       = 4;
  localparam int unsigned W4_STD_PROD_LB_DEPTH            = 16;
  localparam int unsigned W4_STD_PROD_BPU_UPD_N           = 16;
  localparam int unsigned W4_STD_PROD_FE_PF_N             = 16;

  // Mandatory product feature invariants for W4-Chimera-MPU
  localparam bit          W4_VEC_ENABLE      = 1'b1; // Mandatory RVV 1.0
  localparam bit          W4_ENABLE_PRED     = 1'b0; // Single shared BPU (no dup in u_fetch)
  localparam bit          W4_ZTSO_SNOOP_EN   = 1'b1; // Live mosaic_ztso_snoop engine

  // --------------------------------------------- Industry Bus Types & Widths
  localparam int unsigned W4_ADDR_W          = 64;
  localparam int unsigned W4_DATA_W          = 64;
  localparam int unsigned W4_STRB_W          = W4_DATA_W / 8;

  // AMBA AXI4 defaults
  localparam int unsigned W4_AXI_ID_W        = 4;
  localparam logic [W4_AXI_ID_W-1:0] W4_AXI_ID_IMEM = 4'd0;
  localparam logic [W4_AXI_ID_W-1:0] W4_AXI_ID_DMEM = 4'd1;

  localparam logic [1:0] AXI_BURST_FIXED     = 2'b00;
  localparam logic [1:0] AXI_BURST_INCR      = 2'b01;
  localparam logic [1:0] AXI_BURST_WRAP      = 2'b10;

  localparam logic [1:0] AXI_RESP_OKAY       = 2'b00;
  localparam logic [1:0] AXI_RESP_EXOKAY     = 2'b01;
  localparam logic [1:0] AXI_RESP_SLVERR     = 2'b10;
  localparam logic [1:0] AXI_RESP_DECERR     = 2'b11;

  // TileLink TL-UH / TL-C defaults & opcodes (TileLink 1.8.1)
  localparam int unsigned W4_TL_SRC_W        = 4;
  localparam int unsigned W4_TL_SINK_W       = 4;
  localparam int unsigned W4_TL_SIZE_W       = 3;

  localparam logic [2:0] TL_A_PUT_FULL_DATA    = 3'd0;
  localparam logic [2:0] TL_A_PUT_PARTIAL_DATA = 3'd1;
  localparam logic [2:0] TL_A_ARITHMETIC_DATA  = 3'd2;
  localparam logic [2:0] TL_A_LOGICAL_DATA     = 3'd3;
  localparam logic [2:0] TL_A_GET              = 3'd4;
  localparam logic [2:0] TL_A_INTENT           = 3'd5;
  localparam logic [2:0] TL_A_ACQUIRE_BLOCK    = 3'd6;
  localparam logic [2:0] TL_A_ACQUIRE_PERM     = 3'd7;

  localparam logic [2:0] TL_B_PROBE_BLOCK      = 3'd6;
  localparam logic [2:0] TL_B_PROBE_PERM       = 3'd7;

  localparam logic [2:0] TL_C_PROBE_ACK        = 3'd4;
  localparam logic [2:0] TL_C_PROBE_ACK_DATA   = 3'd5;
  localparam logic [2:0] TL_C_RELEASE          = 3'd6;
  localparam logic [2:0] TL_C_RELEASE_DATA     = 3'd7;

  localparam logic [2:0] TL_D_ACCESS_ACK       = 3'd0;
  localparam logic [2:0] TL_D_ACCESS_ACK_DATA  = 3'd1;
  localparam logic [2:0] TL_D_HINT_ACK         = 3'd2;
  localparam logic [2:0] TL_D_GRANT            = 3'd4;
  localparam logic [2:0] TL_D_GRANT_DATA       = 3'd5;
  localparam logic [2:0] TL_D_RELEASE_ACK      = 3'd6;

  // Common typed buses
  typedef logic [W4_ADDR_W-1:0]   w4_addr_t;
  typedef logic [W4_DATA_W-1:0]   w4_data_t;
  typedef logic [W4_STRB_W-1:0]   w4_strb_t;
  typedef logic [W4_AXI_ID_W-1:0] w4_axi_id_t;
  typedef logic [W4_TL_SRC_W-1:0] w4_tl_src_t;

  // Helper: VPU lane count for the selected SKU
  function automatic int unsigned w4_sku_vpu_lanes(input w4_sku_e sku);
    begin
      case (sku)
        SKU_N1:  w4_sku_vpu_lanes = W4_N1_VPU_LANES;
        default: w4_sku_vpu_lanes = W4_STD_VPU_LANES;
      endcase
    end
  endfunction

  // Helper: Branch checkpoint count for the selected SKU
  function automatic int unsigned w4_sku_br_ckpts(input w4_sku_e sku);
    begin
      case (sku)
        SKU_130NM:    w4_sku_br_ckpts = W4_130NM_BR_CKPTS;
        SKU_STD_PROD: w4_sku_br_ckpts = W4_STD_PROD_BR_CKPTS;
        default:      w4_sku_br_ckpts = W4_STD_BR_CKPTS;
      endcase
    end
  endfunction

  // Helper: Compact 128-bit VPU pipe enable for the selected SKU
  function automatic bit w4_sku_vec_compact_pipe128(input w4_sku_e sku);
    begin
      case (sku)
        SKU_130NM:    w4_sku_vec_compact_pipe128 = W4_130NM_VEC_COMPACT_PIPE128;
        SKU_STD_PROD: w4_sku_vec_compact_pipe128 = W4_STD_PROD_VEC_COMPACT_PIPE128;
        default:      w4_sku_vec_compact_pipe128 = W4_STD_VEC_COMPACT_PIPE128;
      endcase
    end
  endfunction

  // Helper: Unconventional subsystem instantiation enable for the selected SKU
  function automatic bit w4_sku_generate_unconv(input w4_sku_e sku);
    begin
      case (sku)
        SKU_130NM:    w4_sku_generate_unconv = W4_130NM_GENERATE_UNCONV;
        SKU_STD_PROD: w4_sku_generate_unconv = W4_STD_PROD_GENERATE_UNCONV;
        default:      w4_sku_generate_unconv = W4_STD_GENERATE_UNCONV;
      endcase
    end
  endfunction

  // Helper: Inline fetch line-buffer total lines for the selected SKU
  function automatic int unsigned w4_sku_fe_lbuf_lines(input w4_sku_e sku);
    begin
      case (sku)
        SKU_130NM:    w4_sku_fe_lbuf_lines = W4_130NM_FE_LBUF_LINES;
        SKU_STD_PROD: w4_sku_fe_lbuf_lines = W4_STD_PROD_FE_LBUF_LINES;
        default:      w4_sku_fe_lbuf_lines = W4_STD_FE_LBUF_LINES;
      endcase
    end
  endfunction

  // Helper: Inline loop-buffer row depth for the selected SKU
  function automatic int unsigned w4_sku_lb_depth(input w4_sku_e sku);
    begin
      case (sku)
        SKU_130NM:    w4_sku_lb_depth = W4_130NM_LB_DEPTH;
        SKU_STD_PROD: w4_sku_lb_depth = W4_STD_PROD_LB_DEPTH;
        default:      w4_sku_lb_depth = W4_STD_LB_DEPTH;
      endcase
    end
  endfunction

  // Helper: Inline BPU training FIFO depth for the selected SKU
  function automatic int unsigned w4_sku_bpu_upd_n(input w4_sku_e sku);
    begin
      case (sku)
        SKU_130NM:    w4_sku_bpu_upd_n = W4_130NM_BPU_UPD_N;
        SKU_STD_PROD: w4_sku_bpu_upd_n = W4_STD_PROD_BPU_UPD_N;
        default:      w4_sku_bpu_upd_n = W4_STD_BPU_UPD_N;
      endcase
    end
  endfunction

  // Helper: Inline frontend prediction FIFO depth for the selected SKU
  function automatic int unsigned w4_sku_fe_pf_n(input w4_sku_e sku);
    begin
      case (sku)
        SKU_130NM:    w4_sku_fe_pf_n = W4_130NM_FE_PF_N;
        SKU_STD_PROD: w4_sku_fe_pf_n = W4_STD_PROD_FE_PF_N;
        default:      w4_sku_fe_pf_n = W4_STD_FE_PF_N;
      endcase
    end
  endfunction

  // Helper: Default PROD feature-flag profile per SKU
  function automatic bit w4_sku_enable_pg16k(input w4_sku_e sku);
    begin
      case (sku)
        default: w4_sku_enable_pg16k = 1'b1;
      endcase
    end
  endfunction

  function automatic bit w4_sku_pmm_pmlen16(input w4_sku_e sku);
    begin
      case (sku)
        SKU_STD_PROD: w4_sku_pmm_pmlen16 = 1'b1;
        default:      w4_sku_pmm_pmlen16 = 1'b0;
      endcase
    end
  endfunction

  function automatic bit w4_sku_chimera_vm_fetch(input w4_sku_e sku);
    begin
      case (sku)
        SKU_STD_PROD: w4_sku_chimera_vm_fetch = 1'b1;
        default:      w4_sku_chimera_vm_fetch = 1'b0;
      endcase
    end
  endfunction

  // Pure ARX 64-bit mixing helper (zero $mul/$div/$mod; evaluated at elaboration
  // to a constant 64-bit hardware identity hash matching gen_product_manifest.py).
  function automatic logic [63:0] w4_mix64(
      input logic [63:0] h,
      input logic [63:0] x
  );
    logic [63:0] v;
    begin
      v = h ^ (x + 64'h9E37_79B9_7F4A_7C15);
      v = v ^ {v[36:0], v[63:37]}; // rotl 27
      v = v + {v[50:0], v[63:51]}; // + rotl 13
      v = v ^ {v[28:0], v[63:29]}; // rotl 35
      w4_mix64 = v;
    end
  endfunction

  // Canonical 64-bit hardware configuration hash covering SKU wire ID,
  // elaborated core geometry, buffer depths, ALL PROD feature flags, and
  // predictor/Tile-L0/BTB/RAS implementation parameters (P1-VER-01).
  function automatic logic [63:0] w4_compute_cfg_hash64(
      input w4_sku_e     sku,
      input logic [7:0]  decode_w,
      input logic [7:0]  retire_w,
      input logic [15:0] rob_n,
      input logic [15:0] prf_n,
      input logic [7:0]  lq_n,
      input logic [7:0]  sq_n,
      input logic [7:0]  lsu_n,
      input logic [7:0]  fpu_n,
      input logic [7:0]  vpu_lanes,
      input logic [7:0]  idec_n,
      input logic [7:0]  iq_n,
      input logic [15:0] l1i_sets,
      input logic [15:0] l1d_sets,
      input logic [7:0]  br_ckpts,
      input logic [15:0] fe_lbuf_lines,
      input logic [7:0]  lb_depth,
      input logic [7:0]  bpu_upd_n,
      input logic [7:0]  fe_pf_n,
      input logic [7:0]  core_threads,
      input bit          enable_chimera_vm_fetch,
      input bit          pmm_pmlen16_en,
      input bit          enable_pg16k,
      input bit          ztso_snoop_en,
      input bit          enable_w22_csrs,
      input bit          enable_aux6_rename,
      input bit          vec_compact_pipe128,
      input bit          generate_unconv,
      input logic [1:0]  sync_pred_sram_cfg = 2'd2, // 0=off, 1=on, 2=SKU default
      input logic [1:0]  enable_tile_l0_cfg = 2'd2, // 0=off, 1=on, 2=SKU default
      input logic [15:0] btb_entries        = 16'd128,
      input logic [7:0]  ras_entries        = 8'd16
  );
    logic [63:0] w0, w1, w2, w3, w4, h;
    logic        eff_sync_pred, eff_tile_l0;
    begin
      eff_sync_pred = (sync_pred_sram_cfg == 2'd2) ? (sku == SKU_STD_PROD) : sync_pred_sram_cfg[0];
      eff_tile_l0   = (enable_tile_l0_cfg == 2'd2) ? ((sku == SKU_STD_PROD) || generate_unconv) : enable_tile_l0_cfg[0];
      w0 = {W4_PRODUCT_ID, 13'd0, 3'(sku), decode_w, retire_w};
      w1 = {rob_n, prf_n, lq_n, sq_n, lsu_n, fpu_n};
      w2 = {vpu_lanes, idec_n, iq_n, l1i_sets, l1d_sets, br_ckpts};
      w3 = {fe_lbuf_lines, lb_depth, bpu_upd_n, fe_pf_n, core_threads,
            8'd0,
            enable_chimera_vm_fetch, pmm_pmlen16_en, enable_pg16k, ztso_snoop_en,
            enable_w22_csrs, enable_aux6_rename, vec_compact_pipe128, generate_unconv};
      w4 = {btb_entries, ras_entries, 38'd0, eff_tile_l0, eff_sync_pred};
      h = 64'h5734_4D50_4346_4731; // "W4MPCFG1"
      h = w4_mix64(h, w0);
      h = w4_mix64(h, w1);
      h = w4_mix64(h, w2);
      h = w4_mix64(h, w3);
      h = w4_mix64(h, w4);
      w4_compute_cfg_hash64 = h;
    end
  endfunction

  /* verilator lint_on UNUSEDPARAM */
endpackage : w4_chimera_mpu_pkg

`endif // W4_CHIMERA_MPU_PKG_SV_
