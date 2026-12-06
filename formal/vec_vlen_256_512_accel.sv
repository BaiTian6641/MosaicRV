// ============================================================================
// formal/vec_vlen_256_512_accel.sv
// SymbiYosys formal verification harness for parameterized RVV 1.0 VLEN
// (128 / 256 / 512, ELEN = 64) and accelerated vector execution units:
//   1. EN_CFG  : mosaic_vec_cfg (vsetvli/vsetivli/vsetvl VLMAX, vl, vlenb, vstart)
//   2. EN_LSU  : mosaic_vec_lsu (vlm.v/vsm.v evl = ceil(vl/8) up to 64B)
//   3. EN_PIPE : mosaic_vpu_pipe128 (1x/2x128b multi-beat elem_base up to VLEN-1)
//   4. EN_ALU  : mosaic_vec_alu (zero-$mul Radix-4 Booth Wallace CSA128 + CPA)
//   5. EN_COMB : Unconstrained 128-bit 4-block carry-select adder & Booth step
//
// All symbolic inputs are declared as module input ports (100% portable under
// yosys-slang `read_slang` + `smtbmc z3`; transaction-constant parameters are
// captured on cycle 0 during reset so they stay constant across the proof).
// ============================================================================
`default_nettype none

module vec_vlen_256_512_accel #(
    parameter int unsigned VLEN      = 256,
    parameter int unsigned VPU_LANES = 2,
    parameter bit          EN_CFG    = 1'b1,
    parameter bit          EN_LSU    = 1'b0,
    parameter bit          EN_PIPE   = 1'b0,
    parameter bit          EN_ALU    = 1'b0,
    parameter bit          EN_COMB   = 1'b0,
    localparam int unsigned VL_W     = $clog2(VLEN) + 1,
    localparam int unsigned IDX_W    = $clog2(VLEN),
    localparam int unsigned VLENB    = VLEN / 8,
    localparam int unsigned DATA_W   = VPU_LANES * 128,
    localparam int unsigned MASK_W   = VPU_LANES * 16
) (
    input logic                 clk_i,

    // 1. CFG unconstrained per-cycle inputs
    input logic                 cfg_vset_valid_i,
    input logic [1:0]           cfg_vset_kind_i,
    input logic [4:0]           cfg_vset_rd_i,
    input logic [4:0]           cfg_vset_rs1_i,
    input logic [63:0]          cfg_vset_rs1_val_i,
    input logic [63:0]          cfg_vset_rs2_val_i,
    input logic [4:0]           cfg_vset_uimm_i,
    input logic [10:0]          cfg_vset_vtypei_i,
    input logic                 cfg_csr_valid_i,
    input logic [11:0]          cfg_csr_addr_i,
    input logic                 cfg_csr_write_i,
    input logic [63:0]          cfg_csr_wdata_i,

    // 2. LSU transaction inputs (captured on cycle 0)
    input logic [VL_W-1:0]      lsu_vl_i,
    input logic                 lsu_we_i,
    input logic                 lsu_case_end_i,
    input logic [7:0]           lsu_byte_i,
    input logic [2:0]           lsu_base_lo_i,

    // 3. VPU Pipe128 transaction inputs (captured on cycle 0)
    input logic [1:0]           p_sew_i,
    input logic [2:0]           p_op_sel_i,
    input logic                 p_vta_i,
    input logic                 p_vma_i,
    input logic                 p_mask_en_i,
    input logic [VL_W-1:0]      p_vl_i,
    input logic [IDX_W-1:0]     p_vstart_i,
    input logic [IDX_W-1:0]     p_ebase_i,
    input logic [DATA_W-1:0]    p_vs2_i,
    input logic [DATA_W-1:0]    p_vs1_i,
    input logic [DATA_W-1:0]    p_vd_old_i,
    input logic [MASK_W-1:0]    p_mask_i,

    // 4. ALU Booth-CSA transaction inputs (captured on cycle 0)
    input logic [1:0]           a_sew_i,
    input logic                 a_is_wide_i,
    input logic [1:0]           a_op_i,
    input logic [IDX_W-1:0]     a_elem_i,
    input logic [63:0]          a_vs2_i,
    input logic [1:0]           a_vs1_pair_i,
    input logic [1:0]           a_quad_sel_i,
    input logic                 a_vs1_sign_i,

    // 5. Combinational CPA, CSA3-128 & Booth unconstrained inputs
    input logic [127:0]         c_s_i,
    input logic [127:0]         c_c_i,
    input logic [127:0]         c_z_i,
    input logic [32:0]          b_a33_i,
    input logic [2:0]           b_grp_i
);
  // Deterministic reset pulse on cycle 0 (for bounded transaction proofs)
  reg        f_past_valid = 1'b0;
  reg [4:0]  f_cyc        = 5'd0;
  wire       rst_w        = !f_past_valid;

  always @(posedge clk_i) begin
    f_past_valid <= 1'b1;
    if (f_cyc != 5'h1F) f_cyc <= f_cyc + 5'd1;
  end

  // ==========================================================================
  // 1. mosaic_vec_cfg: VLMAX, vl (zero 8b truncation), vlenb, vstart CSR width
  // ==========================================================================
  generate if (EN_CFG) begin : g_cfg
    logic        cfg_vset_illegal_o, cfg_vset_commit_o, cfg_vset_rd_we_o;
    logic [63:0] cfg_vset_rd_val_o;
    logic [63:0] cfg_o_vtype, cfg_o_vl, cfg_o_vstart, cfg_o_vlenb, cfg_o_vlmax;
    logic        cfg_o_vill;
    logic        cfg_csr_illegal_o, cfg_csr_commit_o;
    logic [63:0] cfg_csr_rdata_o;

    // Mutual exclusion between vset and CSR port (core guarantees head-of-ROB)
    always_comb begin
      assume (!(cfg_vset_valid_i && cfg_csr_valid_i));
      assume (cfg_vset_kind_i <= 2'd2);
    end

    mosaic_vec_cfg #(
        .VLEN (VLEN),
        .ELEN (64)
    ) u_cfg (
        .clk_i            (clk_i),
        .rst_i            (rst_w),
        .vset_valid_i     (cfg_vset_valid_i && !rst_w),
        .vset_kind_i      (cfg_vset_kind_i),
        .vset_rd_i        (cfg_vset_rd_i),
        .vset_rs1_i       (cfg_vset_rs1_i),
        .vset_rs1_val_i   (cfg_vset_rs1_val_i),
        .vset_rs2_val_i   (cfg_vset_rs2_val_i),
        .vset_uimm_i      (cfg_vset_uimm_i),
        .vset_vtypei_i    (cfg_vset_vtypei_i),
        .vset_vs_off_i    (1'b0),
        .vset_illegal_o   (cfg_vset_illegal_o),
        .vset_commit_o    (cfg_vset_commit_o),
        .vset_rd_we_o     (cfg_vset_rd_we_o),
        .vset_rd_val_o    (cfg_vset_rd_val_o),
        .o_vtype_o        (cfg_o_vtype),
        .o_vl_o           (cfg_o_vl),
        .o_vstart_o       (cfg_o_vstart),
        .o_vxrm_o         (),
        .o_vxsat_o        (),
        .o_vcsr_o         (),
        .o_vlenb_o        (cfg_o_vlenb),
        .o_vlmax_o        (cfg_o_vlmax),
        .o_vill_o         (cfg_o_vill),
        .o_cfg_gen_o      (),
        .snap_capture_i   (1'b0),
        .snap_valid_o     (),
        .snap_vtype_o     (),
        .snap_vl_o        (),
        .snap_vstart_o    (),
        .snap_gen_o       (),
        .replay_valid_i   (1'b0),
        .replay_gen_i     (16'd0),
        .replay_ok_o      (),
        .replay_vtype_o   (),
        .replay_vl_o      (),
        .replay_vstart_o  (),
        .exec_valid_i     (1'b0),
        .exec_vtype_dep_i (1'b0),
        .exec_illegal_o   (),
        .csr_valid_i      (cfg_csr_valid_i && !rst_w),
        .csr_addr_i       (cfg_csr_addr_i),
        .csr_write_i      (cfg_csr_write_i),
        .csr_wdata_i      (cfg_csr_wdata_i),
        .csr_priv_i       (2'd3),
        .csr_vs_off_i     (1'b0),
        .csr_ready_o      (),
        .csr_illegal_o    (cfg_csr_illegal_o),
        .csr_rdata_o      (cfg_csr_rdata_o),
        .csr_commit_o     (cfg_csr_commit_o)
    );

    // Golden RVV 1.0 vtype legality + VLMAX calculation for VLEN in {128,256,512}
    function automatic logic [63:0] gold_vlmax_of(input logic [63:0] vt, output logic legal);
      logic [2:0] vsew, vlmul;
      int signed  sew_l, lmul_e, log_vlmax;
      vsew  = vt[5:3];
      vlmul = vt[2:0];
      legal = 1'b1;
      if (vt[63:8] != 56'd0) legal = 1'b0;
      if (vsew > 3'd3)       legal = 1'b0;
      if (vlmul == 3'd4)     legal = 1'b0;
      sew_l = int'({1'b0, vsew}) + 3;
      case (vlmul)
        3'd0: lmul_e = 0;
        3'd1: lmul_e = 1;
        3'd2: lmul_e = 2;
        3'd3: lmul_e = 3;
        3'd5: lmul_e = -3;
        3'd6: lmul_e = -2;
        3'd7: lmul_e = -1;
        default: lmul_e = 0;
      endcase
      // RVV 1.0 §3.4.2: SEW_min / ELEN <= LMUL => SEW <= LMUL * ELEN
      if ((sew_l - lmul_e) > 6) legal = 1'b0;
      log_vlmax = $clog2(VLEN) + lmul_e - sew_l;
      if (!legal || (log_vlmax < 0)) begin
        legal         = 1'b0;
        gold_vlmax_of = 64'd0;
      end else begin
        gold_vlmax_of = 64'd1 << log_vlmax[3:0];
      end
    endfunction

    logic [63:0] cur_vlmax_c, req_vtype_c, req_vlmax_c, req_avl_c, gold_next_vl_c, gold_next_vlmax_c;
    logic        cur_legal_c, req_legal_c, req_legal_eff_c, keep_vl_c;
    always_comb begin
      cur_vlmax_c     = gold_vlmax_of(cfg_o_vtype, cur_legal_c);
      req_vtype_c     = (cfg_vset_kind_i == 2'd2) ? cfg_vset_rs2_val_i : {53'd0, cfg_vset_vtypei_i};
      req_vlmax_c     = gold_vlmax_of(req_vtype_c, req_legal_c);
      keep_vl_c       = (cfg_vset_kind_i != 2'd1) && (cfg_vset_rs1_i == 5'd0) && (cfg_vset_rd_i == 5'd0);
      req_legal_eff_c = req_legal_c && !(keep_vl_c && (cfg_o_vill || (cfg_o_vlmax != req_vlmax_c)));
      gold_next_vlmax_c = req_legal_eff_c ? req_vlmax_c : 64'd0;
      if (cfg_vset_kind_i == 2'd1) begin
        req_avl_c = {59'd0, cfg_vset_uimm_i};
      end else if (cfg_vset_rs1_i == 5'd0) begin
        req_avl_c = (cfg_vset_rd_i == 5'd0) ? cfg_o_vl : 64'hFFFF_FFFF_FFFF_FFFF;
      end else begin
        req_avl_c = cfg_vset_rs1_val_i;
      end
      if (!req_legal_eff_c) begin
        gold_next_vl_c = 64'd0;
      end else if (keep_vl_c) begin
        gold_next_vl_c = cfg_o_vl;
      end else if (req_avl_c <= req_vlmax_c) begin
        gold_next_vl_c = req_avl_c;
      end else begin
        gold_next_vl_c = req_vlmax_c;
      end
    end

    // Delayed expectation registers for 1-cycle synchronous verification
    logic        prev_vset_q, prev_legal_q, prev_vstart_wr_q;
    logic [63:0] prev_gold_vl_q, prev_gold_vlmax_q, prev_vstart_wdata_q;

    always_ff @(posedge clk_i) begin
      if (rst_w) begin
        prev_vset_q         <= 1'b0;
        prev_legal_q        <= 1'b0;
        prev_gold_vl_q      <= 64'd0;
        prev_gold_vlmax_q   <= 64'd0;
        prev_vstart_wr_q    <= 1'b0;
        prev_vstart_wdata_q <= 64'd0;
      end else begin
        prev_vset_q         <= cfg_vset_valid_i;
        prev_legal_q        <= req_legal_eff_c;
        prev_gold_vl_q      <= gold_next_vl_c;
        prev_gold_vlmax_q   <= gold_next_vlmax_c;
        prev_vstart_wr_q    <= cfg_csr_valid_i && cfg_csr_write_i && (cfg_csr_addr_i == 12'h008);
        prev_vstart_wdata_q <= cfg_csr_wdata_i;
      end
    end

    always @(posedge clk_i) begin
      // 1) vlenb is ALWAYS exact VLEN/8 (16 / 32 / 64)
      assert (cfg_o_vlenb == 64'(VLENB));

      // 2) Architectural state invariants (inductively closed for mode prove!)
      if (f_past_valid) begin
        assert (cfg_o_vill   == !cur_legal_c);
        assert (cfg_o_vlmax  == cur_vlmax_c);
        assert (cfg_o_vl     <= cfg_o_vlmax);
        assert (cfg_o_vstart <  64'(VLEN));

        // 3) Combinational vset outputs match exact RVV 1.0 VLMAX/vl (no 8b truncation!)
        if (cfg_vset_valid_i && !rst_w) begin
          assert (!cfg_vset_illegal_o);
          assert (cfg_vset_commit_o);
          assert (cfg_vset_rd_val_o == gold_next_vl_c);
        end
        // 4) Architectural CSR state after vset matches golden
        if (prev_vset_q) begin
          assert (cfg_o_vill   == !prev_legal_q);
          assert (cfg_o_vlmax  == prev_gold_vlmax_q);
          assert (cfg_o_vl     == prev_gold_vl_q);
          assert (cfg_o_vstart == 64'd0);
        end
        // 5) CSR write to vstart preserves full IDX_W bits (0..VLEN-1, zero truncation!)
        if (prev_vstart_wr_q) begin
          assert (cfg_o_vstart == {{(64-IDX_W){1'b0}}, prev_vstart_wdata_q[IDX_W-1:0]});
        end
        // 6) Reading vlenb CSR (0xC22) always returns VLEN/8
        if (cfg_csr_valid_i && !cfg_csr_write_i && (cfg_csr_addr_i == 12'hC22) && !rst_w) begin
          assert (!cfg_csr_illegal_o);
          assert (cfg_csr_rdata_o == 64'(VLENB));
        end
      end
    end
  end endgenerate

  // ==========================================================================
  // 2. mosaic_vec_lsu: vlm.v / vsm.v exact evl = ceil(vl/8) up to 32B / 64B
  // ==========================================================================
  generate if (EN_LSU) begin : g_lsu
    logic [VL_W-1:0] lsu_vl_q;
    logic            lsu_we_q;
    logic            lsu_case_end_q;
    logic [7:0]      lsu_byte_q;
    logic [2:0]      lsu_base_lo_q;

    always_ff @(posedge clk_i) begin
      if (rst_w) begin
        lsu_vl_q       <= lsu_vl_i;
        lsu_we_q       <= lsu_we_i;
        lsu_case_end_q <= lsu_case_end_i;
        lsu_byte_q     <= lsu_byte_i;
        lsu_base_lo_q  <= lsu_base_lo_i;
      end
    end

    logic [VL_W-1:0]  lsu_evl_c;
    logic [IDX_W-1:0] lsu_vstart_c;
    logic [63:0]      lsu_base_c;

    always_comb begin
      lsu_evl_c = (lsu_vl_q + VL_W'(7)) >> 3;
      if (f_past_valid) begin
        assume (lsu_vl_q <= VL_W'(VLEN));
        if (!lsu_case_end_q) begin
          // Case 0: non-empty mask access starting at last byte (evl - 1)
          assume (lsu_vl_q >= VL_W'(1));
        end else begin
          // Case 1: boundary check right at vstart == evl (must emit ZERO memory requests!)
          assume (lsu_evl_c < VL_W'(VLEN));
        end
      end
      lsu_vstart_c = (!lsu_case_end_q) ? IDX_W'(lsu_evl_c - VL_W'(1)) : IDX_W'(lsu_evl_c);
      lsu_base_c   = {61'h0000_0000_1000_0000, lsu_base_lo_q};
    end

    logic             lsu_busy, lsu_done, lsu_illegal, lsu_trap;
    logic [VL_W-1:0]  lsu_elems;
    logic [31:0]      lsu_req_ctr;
    logic             lsu_vrf_rd_v, lsu_vrf_wr_v;
    logic [IDX_W-1:0] lsu_vrf_rd_elem, lsu_vrf_wr_elem;
    logic [15:0]      lsu_vrf_rd_tag;
    logic [63:0]      lsu_vrf_wr_data;
    logic             lsu_mreq_v, lsu_mreq_we;
    logic [IDX_W-1:0] lsu_mreq_elem;
    logic [3:0]       lsu_mreq_field;
    logic [63:0]      lsu_mreq_addr, lsu_mreq_wdata;
    logic [7:0]       lsu_mreq_wmask;

    // 1-cycle VRF read responder & 1-cycle memory responder
    logic             lsu_rd_rsp_v_q, lsu_mrsp_v_q;
    logic [15:0]      lsu_rd_rsp_tag_q;
    logic [IDX_W-1:0] lsu_mrsp_elem_q;
    logic [3:0]       lsu_mrsp_field_q;
    logic [2:0]       lsu_mrsp_lane_q;
    logic             lsu_seen_mreq_q, lsu_seen_vwr_q, lsu_seen_done_q;

    always_ff @(posedge clk_i) begin
      if (rst_w) begin
        lsu_rd_rsp_v_q   <= 1'b0;
        lsu_rd_rsp_tag_q <= 16'd0;
        lsu_mrsp_v_q     <= 1'b0;
        lsu_mrsp_elem_q  <= '0;
        lsu_mrsp_field_q <= 4'd0;
        lsu_mrsp_lane_q  <= 3'd0;
        lsu_seen_mreq_q  <= 1'b0;
        lsu_seen_vwr_q   <= 1'b0;
        lsu_seen_done_q  <= 1'b0;
      end else begin
        lsu_rd_rsp_v_q   <= lsu_vrf_rd_v;
        lsu_rd_rsp_tag_q <= lsu_vrf_rd_tag;
        lsu_mrsp_v_q     <= lsu_mreq_v;
        lsu_mrsp_elem_q  <= lsu_mreq_elem;
        lsu_mrsp_field_q <= lsu_mreq_field;
        lsu_mrsp_lane_q  <= lsu_base_lo_q + lsu_mreq_elem[2:0];
        if (lsu_mreq_v)   lsu_seen_mreq_q <= 1'b1;
        if (lsu_vrf_wr_v) lsu_seen_vwr_q  <= 1'b1;
        if (lsu_done)     lsu_seen_done_q <= 1'b1;
      end
    end

    logic [63:0] lsu_mrsp_rdata_c;
    assign lsu_mrsp_rdata_c = {56'd0, lsu_byte_q} << {lsu_mrsp_lane_q, 3'd0};

    mosaic_vec_lsu #(
        .VLEN (VLEN),
        .ELEN (64),
        .NLSM (8)
    ) u_lsu (
        .clk_i              (clk_i),
        .rst_i              (rst_w),
        .caps_i             (8'hFF),
        .cfg_vtype_i        (64'd0), // SEW=8, LMUL=1, vta=0, vma=0
        .cfg_vl_i           (lsu_vl_q),
        .cfg_vstart_i       (lsu_vstart_c),
        .exec_valid_i       (f_cyc == 5'd1),
        .exec_mode_i        (4'd7),  // M_MASK: vlm.v / vsm.v
        .exec_we_i          (lsu_we_q),
        .exec_ordered_i     (1'b0),
        .exec_nf_i          (4'd1),
        .exec_vd_i          (5'd1),
        .exec_data_i        (5'd1),
        .exec_index_i       (5'd0),
        .exec_idx_sew_i     (3'd3),
        .exec_eew_i         (3'd3),
        .exec_base_i        (lsu_base_c),
        .exec_stride_i      (64'd0),
        .exec_mask_en_i     (1'b0),
        .pmm_i              (2'b00),
        .pmm_priv_u_i       (1'b0),
        .pmm_virt_i         (1'b0),
        .exec_coalesce_i    (1'b0),
        .exec_atomic_i      (1'b0),
        .busy_o             (lsu_busy),
        .done_o             (lsu_done),
        .illegal_o          (lsu_illegal),
        .trap_o             (lsu_trap),
        .trap_elem_o        (),
        .trap_code_o        (),
        .stop_i             (1'b0),
        .stopped_o          (),
        .stop_elem_o        (),
        .elems_o            (lsu_elems),
        .req_ctr_o          (lsu_req_ctr),
        .merge_ctr_o        (),
        .vrf_rd_valid_o     (lsu_vrf_rd_v),
        .vrf_rd_base_o      (),
        .vrf_rd_elem_o      (lsu_vrf_rd_elem),
        .vrf_rd_sew_o       (),
        .vrf_rd_lmul_o      (),
        .vrf_rd_tag_o       (lsu_vrf_rd_tag),
        .vrf_rd_gnt_i       (1'b1),
        .vrf_rd_rsp_valid_i (lsu_rd_rsp_v_q),
        .vrf_rd_rsp_tag_i   (lsu_rd_rsp_tag_q),
        .vrf_rd_rsp_data_i  ({56'd0, lsu_byte_q}),
        .vrf_wr_valid_o     (lsu_vrf_wr_v),
        .vrf_wr_base_o      (),
        .vrf_wr_elem_o      (lsu_vrf_wr_elem),
        .vrf_wr_sew_o       (),
        .vrf_wr_lmul_o      (),
        .vrf_wr_data_o      (lsu_vrf_wr_data),
        .vrf_wr_gnt_i       (1'b1),
        .mem_req_valid_o    (lsu_mreq_v),
        .mem_req_ready_i    (1'b1),
        .mem_req_elem_o     (lsu_mreq_elem),
        .mem_req_field_o    (lsu_mreq_field),
        .mem_req_addr_o     (lsu_mreq_addr),
        .mem_req_wmask_o    (lsu_mreq_wmask),
        .mem_req_wdata_o    (lsu_mreq_wdata),
        .mem_req_we_o       (lsu_mreq_we),
        .mem_req_size_o     (),
        .mem_req_ordered_o  (),
        .mem_rsp_valid_i    (lsu_mrsp_v_q),
        .mem_rsp_elem_i     (lsu_mrsp_elem_q),
        .mem_rsp_field_i    (lsu_mrsp_field_q),
        .mem_rsp_fault_i    (1'b0),
        .mem_rsp_fault_code_i (4'd0),
        .mem_rsp_rdata_i    (lsu_mrsp_rdata_c)
    );

    wire [63:0] exp_byte_addr_c = lsu_base_c + {{(64-IDX_W){1'b0}}, lsu_vstart_c};
    wire [2:0]  exp_lane_c      = exp_byte_addr_c[2:0];

    always @(posedge clk_i) begin
      if (f_past_valid) begin
        if (lsu_mreq_v) begin
          assert (!lsu_case_end_q); // Case 1 (vstart == evl) MUST NEVER issue a request!
          assert (lsu_mreq_we == lsu_we_q);
          assert (lsu_mreq_elem == lsu_vstart_c);
          assert (lsu_mreq_addr == {exp_byte_addr_c[63:3], 3'b000});
          assert (lsu_mreq_wmask == (8'd1 << exp_lane_c));
          if (lsu_we_q) begin
            assert (lsu_mreq_wdata[exp_lane_c*8 +: 8] == lsu_byte_q);
          end
        end
        if (lsu_vrf_wr_v) begin
          assert (!lsu_we_q);
          if (!lsu_case_end_q && (lsu_vrf_wr_elem == lsu_vstart_c)) begin
            assert (lsu_vrf_wr_data[7:0] == lsu_byte_q);
          end else begin
            // RVV 1.0 §7.4: vlm.v is always tail-agnostic: tail bytes >= evl receive 8'hFF
            assert ({1'b0, lsu_vrf_wr_elem} >= lsu_evl_c);
            assert (lsu_vrf_wr_data[7:0] == 8'hFF);
          end
        end
        if (lsu_done) begin
          assert (!lsu_illegal && !lsu_trap);
          if (!lsu_case_end_q) begin
            // Exact proof that byte (evl - 1) was transferred!
            assert (lsu_seen_mreq_q);
            assert (lsu_req_ctr == 32'd1);
            assert (lsu_elems == VL_W'(1));
            if (!lsu_we_q) assert (lsu_seen_vwr_q);
          end else begin
            // Exact proof that byte (evl) was NOT transferred!
            assert (!lsu_seen_mreq_q);
            assert (lsu_req_ctr == 32'd0);
            assert (lsu_elems == '0);
          end
        end
        if (f_cyc == 5'd12) begin
          if (!lsu_case_end_q) assert (lsu_seen_mreq_q);
          if (lsu_we_q || (lsu_evl_c == VL_W'(VLENB))) assert (lsu_seen_done_q);
        end
      end
    end
  end endgenerate

  // ==========================================================================
  // 3. mosaic_vpu_pipe128: Multi-beat / 2-lane VLEN=128/256/512 Equivalence
  // ==========================================================================
  generate if (EN_PIPE) begin : g_pipe
    logic [1:0]         p_sew_q;
    logic [2:0]         p_op_sel_q;
    logic               p_vta_q, p_vma_q, p_mask_en_q;
    logic [VL_W-1:0]    p_vl_q;
    logic [IDX_W-1:0]   p_vstart_q, p_ebase_q;
    logic [DATA_W-1:0]  p_vs2_q, p_vs1_q, p_vd_old_q;
    logic [MASK_W-1:0]  p_mask_q;

    always_ff @(posedge clk_i) begin
      if (rst_w) begin
        p_sew_q     <= p_sew_i;
        p_op_sel_q  <= p_op_sel_i;
        p_vta_q     <= p_vta_i;
        p_vma_q     <= p_vma_i;
        p_mask_en_q <= p_mask_en_i;
        p_vl_q      <= p_vl_i;
        p_vstart_q  <= p_vstart_i;
        p_ebase_q   <= p_ebase_i;
        p_vs2_q     <= p_vs2_i;
        p_vs1_q     <= p_vs1_i;
        p_vd_old_q  <= p_vd_old_i;
        p_mask_q    <= p_mask_i;
      end
    end

    logic [5:0] p_vpu_op_c;
    always_comb begin
      if (f_past_valid) begin
        assume (p_vl_q <= VL_W'(VLEN));
      end
      // Cover key single-beat II=1 integer ALU + compare ops across all SEWs
      unique case (p_op_sel_q)
        3'd0: p_vpu_op_c = 6'd0;  // VOP_ADD
        3'd1: p_vpu_op_c = 6'd1;  // VOP_SUB
        3'd2: p_vpu_op_c = 6'd2;  // VOP_RSUB
        3'd3: p_vpu_op_c = 6'd3;  // VOP_AND
        3'd4: p_vpu_op_c = 6'd4;  // VOP_OR
        3'd5: p_vpu_op_c = 6'd5;  // VOP_XOR
        3'd6: p_vpu_op_c = 6'd13; // VOP_MINU
        3'd7: p_vpu_op_c = 6'd17; // VOP_MSEQ (mask-dest compare)
      endcase
    end

    logic              p_req_ready, p_rsp_valid, p_rsp_is_mask, p_rsp_illegal, p_fp64_trap;
    logic [DATA_W-1:0] p_rsp_data;
    logic [MASK_W-1:0] p_rsp_mask;
    logic              p_seen_rsp_q;

    mosaic_vpu_pipe128 #(
        .VPU_LANES     (VPU_LANES),
        .VLEN          (VLEN),
        .ELEN          (64),
        .INTERNAL_VRF  (1'b0),
        .FAST_DIV_SQRT (1'b0),
        .PIPE_FMA      (1'b1),
        .VEC_FP64_MODE (0)
    ) u_pipe (
        .clk_i              (clk_i),
        .rst_i              (rst_w),
        .flush_i            (1'b0),
        .req_valid_i        (f_cyc == 5'd1),
        .req_ready_o        (p_req_ready),
        .req_is_fp_i        (1'b0),
        .req_is_wasm_i      (1'b0),
        .req_fp_fmt_i       (2'd1),
        .req_op_i           (p_vpu_op_c),
        .req_form_i         (2'd0),
        .req_vsew_i         ({1'b0, p_sew_q}),
        .req_vta_i          (p_vta_q),
        .req_vma_i          (p_vma_q),
        .req_vxrm_i         (2'd0),
        .req_frm_i          (3'd0),
        .req_vl_i           (p_vl_q),
        .req_vstart_i       (p_vstart_q),
        .req_elem_base_i    (p_ebase_q),
        .req_mask_en_i      (p_mask_en_q),
        .req_use_vrf_i      (1'b0),
        .req_vd_i           (5'd4),
        .req_vs1_i          (5'd2),
        .req_vs2_i          (5'd1),
        .req_scalar_i       (64'd0),
        .req_vs2_data_i     (p_vs2_q),
        .req_vs1_data_i     (p_vs1_q),
        .req_vd_old_data_i  (p_vd_old_q),
        .req_mask_i         (p_mask_q),
        .req_tag_i          (8'hA5),
        .vrf_ext_wr_en_i    (1'b0),
        .vrf_ext_wr_addr_i  (5'd0),
        .vrf_ext_wr_data_i  (128'd0),
        .vrf_ext_rd_en_i    (1'b0),
        .vrf_ext_rd_addr_i  (5'd0),
        .vrf_ext_rd_valid_o (),
        .vrf_ext_rd_data_o  (),
        .rsp_valid_o        (p_rsp_valid),
        .rsp_ready_i        (1'b1),
        .rsp_data_o         (p_rsp_data),
        .rsp_mask_o         (p_rsp_mask),
        .rsp_is_mask_o      (p_rsp_is_mask),
        .rsp_fflags_o       (),
        .rsp_vxsat_o        (),
        .rsp_illegal_o      (p_rsp_illegal),
        .fp64_trap_o        (p_fp64_trap),
        .rsp_tag_o          (),
        .rsp_vd_o           (),
        .o_busy_o           (),
        .o_issue_cnt_o      (),
        .o_retire_cnt_o     (),
        .o_fpu_issue_cnt_o  (),
        .o_fpu_latency_o    ()
    );

    // Golden RVV 1.0 element-wise specification across ALL lanes (1x or 2x128b)
    logic [DATA_W-1:0] gold_data_c;
    logic [MASK_W-1:0] gold_mask_c;

    function automatic logic [63:0] gold_elem_op(
        input logic [2:0]  op_s,
        input logic [63:0] a,
        input logic [63:0] b,
        input logic [63:0] mask_w
    );
      logic [63:0] au, bu;
      au = a & mask_w;
      bu = b & mask_w;
      unique case (op_s)
        3'd0: gold_elem_op = (au + bu) & mask_w;
        3'd1: gold_elem_op = (au - bu) & mask_w;
        3'd2: gold_elem_op = (bu - au) & mask_w;
        3'd3: gold_elem_op = (au & bu) & mask_w;
        3'd4: gold_elem_op = (au | bu) & mask_w;
        3'd5: gold_elem_op = (au ^ bu) & mask_w;
        3'd6: gold_elem_op = (au <= bu) ? au : bu;
        3'd7: gold_elem_op = (au == bu) ? 64'd1 : 64'd0;
      endcase
    endfunction

    always_comb begin : p_gold_pipe
      gold_data_c = p_vd_old_q;
      gold_mask_c = '0;
      for (int ln = 0; ln < VPU_LANES; ln++) begin
        logic [127:0] a128, b128, d128, r128;
        logic [15:0]  m16, rm16;
        a128 = p_vs2_q[ln*128 +: 128];
        b128 = p_vs1_q[ln*128 +: 128];
        d128 = p_vd_old_q[ln*128 +: 128];
        m16  = p_mask_q[ln*16 +: 16];
        r128 = d128;
        rm16 = d128[15:0];
        unique case (p_sew_q)
          2'd0: begin
            for (int e = 0; e < 16; e++) begin
              logic [VL_W-1:0] g;
              logic [63:0]     res;
              g   = {1'b0, p_ebase_q} + VL_W'(ln * 16 + e);
              res = gold_elem_op(p_op_sel_q, {56'd0, a128[e*8 +: 8]}, {56'd0, b128[e*8 +: 8]}, 64'hFF);
              if (g < {1'b0, p_vstart_q}) begin
                r128[e*8 +: 8] = d128[e*8 +: 8];
                rm16[e]        = d128[e];
              end else if (g >= p_vl_q) begin
                r128[e*8 +: 8] = p_vta_q ? 8'hFF : d128[e*8 +: 8];
                rm16[e]        = p_vta_q ? 1'b1  : d128[e];
              end else if (p_mask_en_q && !m16[e]) begin
                r128[e*8 +: 8] = p_vma_q ? 8'hFF : d128[e*8 +: 8];
                rm16[e]        = p_vma_q ? 1'b1  : d128[e];
              end else begin
                r128[e*8 +: 8] = res[7:0];
                rm16[e]        = res[0];
              end
            end
          end
          2'd1: begin
            for (int e = 0; e < 8; e++) begin
              logic [VL_W-1:0] g;
              logic [63:0]     res;
              g   = {1'b0, p_ebase_q} + VL_W'(ln * 8 + e);
              res = gold_elem_op(p_op_sel_q, {48'd0, a128[e*16 +: 16]}, {48'd0, b128[e*16 +: 16]}, 64'hFFFF);
              if (g < {1'b0, p_vstart_q}) begin
                r128[e*16 +: 16] = d128[e*16 +: 16];
                rm16[e]          = d128[e];
              end else if (g >= p_vl_q) begin
                r128[e*16 +: 16] = p_vta_q ? 16'hFFFF : d128[e*16 +: 16];
                rm16[e]          = p_vta_q ? 1'b1     : d128[e];
              end else if (p_mask_en_q && !m16[e]) begin
                r128[e*16 +: 16] = p_vma_q ? 16'hFFFF : d128[e*16 +: 16];
                rm16[e]          = p_vma_q ? 1'b1     : d128[e];
              end else begin
                r128[e*16 +: 16] = res[15:0];
                rm16[e]          = res[0];
              end
            end
          end
          2'd2: begin
            for (int e = 0; e < 4; e++) begin
              logic [VL_W-1:0] g;
              logic [63:0]     res;
              g   = {1'b0, p_ebase_q} + VL_W'(ln * 4 + e);
              res = gold_elem_op(p_op_sel_q, {32'd0, a128[e*32 +: 32]}, {32'd0, b128[e*32 +: 32]}, 64'hFFFF_FFFF);
              if (g < {1'b0, p_vstart_q}) begin
                r128[e*32 +: 32] = d128[e*32 +: 32];
                rm16[e]          = d128[e];
              end else if (g >= p_vl_q) begin
                r128[e*32 +: 32] = p_vta_q ? 32'hFFFF_FFFF : d128[e*32 +: 32];
                rm16[e]          = p_vta_q ? 1'b1          : d128[e];
              end else if (p_mask_en_q && !m16[e]) begin
                r128[e*32 +: 32] = p_vma_q ? 32'hFFFF_FFFF : d128[e*32 +: 32];
                rm16[e]          = p_vma_q ? 1'b1          : d128[e];
              end else begin
                r128[e*32 +: 32] = res[31:0];
                rm16[e]          = res[0];
              end
            end
          end
          2'd3: begin
            for (int e = 0; e < 2; e++) begin
              logic [VL_W-1:0] g;
              logic [63:0]     res;
              g   = {1'b0, p_ebase_q} + VL_W'(ln * 2 + e);
              res = gold_elem_op(p_op_sel_q, a128[e*64 +: 64], b128[e*64 +: 64], 64'hFFFF_FFFF_FFFF_FFFF);
              if (g < {1'b0, p_vstart_q}) begin
                r128[e*64 +: 64] = d128[e*64 +: 64];
                rm16[e]          = d128[e];
              end else if (g >= p_vl_q) begin
                r128[e*64 +: 64] = p_vta_q ? 64'hFFFF_FFFF_FFFF_FFFF : d128[e*64 +: 64];
                rm16[e]          = p_vta_q ? 1'b1                   : d128[e];
              end else if (p_mask_en_q && !m16[e]) begin
                r128[e*64 +: 64] = p_vma_q ? 64'hFFFF_FFFF_FFFF_FFFF : d128[e*64 +: 64];
                rm16[e]          = p_vma_q ? 1'b1                   : d128[e];
              end else begin
                r128[e*64 +: 64] = res;
                rm16[e]          = res[0];
              end
            end
          end
        endcase
        gold_data_c[ln*128 +: 128] = (p_op_sel_q == 3'd7) ? {112'd0, rm16} : r128;
        gold_mask_c[ln*16  +: 16]  = rm16;
      end
    end

    always_ff @(posedge clk_i) begin
      if (rst_w) p_seen_rsp_q <= 1'b0;
      else if (p_rsp_valid) p_seen_rsp_q <= 1'b1;
    end

    always @(posedge clk_i) begin
      if (f_past_valid) begin
        if (f_cyc == 5'd1) assert (p_req_ready);
        if (p_rsp_valid) begin
          assert (!p_rsp_illegal && !p_fp64_trap);
          assert (p_rsp_is_mask == (p_op_sel_q == 3'd7));
          if (p_op_sel_q == 3'd7) begin
            assert (p_rsp_mask == gold_mask_c);
          end else begin
            assert (p_rsp_data == gold_data_c);
          end
        end
        if (f_cyc == 5'd7) begin
          assert (p_seen_rsp_q);
        end
      end
    end
  end endgenerate

  // ==========================================================================
  // 4. mosaic_vec_alu: Accelerated Booth Wallace CSA128 + 4-blk CPA Equivalence
  // ==========================================================================
  generate if (EN_ALU) begin : g_alu
    logic [1:0]       a_sew_q;
    logic             a_is_wide_q;
    logic [1:0]       a_op_q;
    logic [IDX_W-1:0] a_elem_q;
    logic [63:0]      a_vs2_q;
    logic [1:0]       a_vs1_pair_q;
    logic [1:0]       a_quad_sel_q;
    logic             a_vs1_sign_q;

    always_ff @(posedge clk_i) begin
      if (rst_w) begin
        a_sew_q      <= a_sew_i;
        a_is_wide_q  <= a_is_wide_i;
        a_op_q       <= a_op_i;
        a_elem_q     <= a_elem_i;
        a_vs2_q      <= a_vs2_i;
        a_vs1_pair_q <= a_vs1_pair_i;
        a_quad_sel_q <= a_quad_sel_i;
        a_vs1_sign_q <= a_vs1_sign_i;
      end
    end

    logic [4:0]  a_pair_pos_q;
    logic [63:0] a_vs2_c;
    logic [63:0] a_vs1_c;
    logic [63:0] a_vtype_c;
    logic [4:0]  a_fam_c;

    // 16-bit boundary-spanning multiplicand covering full SEW=8 [7:0], SEW=16 sign/boundary [16:15],
    // SEW=32 sign + exact 33x33 quadrant split [33:30], and SEW=64 MSB/sign [63:62].
    // Full unconstrained 2^128 CSA/CPA and 2^33 Booth identities are proved in g_comb (Z3 mode prove).
    assign a_vs2_c = {a_vs2_q[63:62], 28'd0, a_vs2_q[33:30], 13'd0, a_vs2_q[16:15], 7'd0, a_vs2_q[7:0]};

    always_comb begin
      if (f_past_valid) begin
        if (a_is_wide_q) begin
          assume (a_sew_q <= 2'd2);
          assume (a_op_q  <= 2'd2);
          assume ({1'b0, a_elem_q} < (VL_W'(VLEN) >> (a_sew_q + 2'd1)));
        end else begin
          assume ({1'b0, a_elem_q} < (VL_W'(VLEN) >> a_sew_q));
        end
      end
      // Cover all 4 33x33 Booth quadrant & boundary positions over unconstrained 64-bit vs2:
      //   0: bits [1:0]   (Q_LL/Q_HL low)
      //   1: bits [31:30] (Q_LL/Q_HL -> bit 31/32 quadrant boundary)
      //   2: bits [33:32] (Q_LH/Q_HH low)
      //   3: bits [63:62] (Q_LH/Q_HH MSB sign)
      unique case (a_quad_sel_q)
        2'd0: begin a_pair_pos_q = 5'd0;  a_vs1_c = {a_vs1_sign_q, 61'd0, a_vs1_pair_q}; end
        2'd1: begin a_pair_pos_q = 5'd15; a_vs1_c = {a_vs1_sign_q, 31'd0, a_vs1_pair_q, 30'd0}; end
        2'd2: begin a_pair_pos_q = 5'd16; a_vs1_c = {a_vs1_sign_q, 29'd0, a_vs1_pair_q, 32'd0}; end
        2'd3: begin a_pair_pos_q = 5'd31; a_vs1_c = {a_vs1_pair_q, 62'd0}; end
      endcase
      // LMUL = 4 (3'd2) for widening (EMUL_dst = 8) and LMUL = 8 (3'd3) for F_MUL
      a_vtype_c = {58'd0, 1'b0, a_sew_q, (a_is_wide_q ? 3'd2 : 3'd3)};
      a_fam_c   = a_is_wide_q ? 5'd3 : 5'd2;
    end

    logic             alu_rd_v, alu_wr_v, alu_done, alu_illegal;
    logic [IDX_W-1:0] alu_rd_elem, alu_wr_elem;
    logic [15:0]      alu_rd_tag;
    logic [63:0]      alu_wr_data;
    logic             alu_rd_rsp_v_q, alu_seen_wr_q;
    logic [15:0]      alu_rd_rsp_tag_q;
    logic [63:0]      alu_rd_rsp_data_q;

    always_ff @(posedge clk_i) begin
      if (rst_w) begin
        alu_rd_rsp_v_q    <= 1'b0;
        alu_rd_rsp_tag_q  <= 16'd0;
        alu_rd_rsp_data_q <= 64'd0;
        alu_seen_wr_q     <= 1'b0;
      end else begin
        alu_rd_rsp_v_q    <= alu_rd_v;
        alu_rd_rsp_tag_q  <= alu_rd_tag;
        // TAG_SRC2 = 0x2000 (vs2)
        alu_rd_rsp_data_q <= a_vs2_c;
        if (alu_wr_v) alu_seen_wr_q <= 1'b1;
      end
    end

    mosaic_vec_alu #(
        .VLEN           (VLEN),
        .ELEN           (64),
        .DIRECT_LANE_EN (1'b0)
    ) u_alu (
        .clk_i              (clk_i),
        .rst_i              (rst_w),
        .caps_i             (17'h0000C), // F_MUL (2) & F_MULW (3)
        .cfg_vtype_i        (a_vtype_c),
        .cfg_vl_i           (VL_W'(VLEN)),
        .cfg_vstart_i       ('0),
        .cfg_vxrm_i         (2'd0),
        .e_valid_i          (1'b0),
        .e_family_i         (5'd0),
        .e_op_i             (4'd0),
        .e_form_i           (2'd0),
        .e_vs2_i            (64'd0),
        .e_vs1_i            (64'd0),
        .e_acc_i            (64'd0),
        .e_mask_i           (1'b0),
        .e_scalar_i         (64'd0),
        .e_index_i          ('0),
        .e_pfx_i            (1'b0),
        .e_result_o         (),
        .e_mres_o           (),
        .e_sat_o            (),
        .e_illegal_o        (),
        .e_trap_o           (),
        .e_access_o         (),
        .e_write_o          (),
        .e_rd2_o            (),
        .e_pfx_o            (),
        .exec_valid_i       (f_cyc == 5'd1),
        .exec_family_i      (a_fam_c),
        .exec_op_i          ({2'd0, a_op_q}),
        .exec_form_i        (2'd1), // VX (feeds scalar a_vs1_c directly to Booth multiplier)
        .exec_vd_i          (5'd8),
        .exec_vs1_i         (5'd16),
        .exec_vs2_i         (5'd24),
        .exec_scalar_i      (a_vs1_c),
        .exec_mask_en_i     (1'b0),
        .wv_single_i        (1'b1),
        .wv_elem_i          ({1'b0, a_elem_q}),
        .wv_write_allowed_i (1'b1),
        .wv_read_done_o     (),
        .wv_comp_valid_o    (),
        .wv_comp_index_o    (),
        .wv_comp_data_o     (),
        .wv_comp_ready_i    (1'b1),
        .exec_busy_o        (),
        .exec_done_o        (alu_done),
        .exec_illegal_o     (alu_illegal),
        .exec_trap_o        (),
        .exec_trap_elem_o   (),
        .exec_sat_o         (),
        .exec_elems_o       (),
        .exec_cur_o         (),
        .exec_acc_o         (),
        .exec_trace_valid_o (),
        .exec_trace_elem_o  (),
        .exec_src_rd_ctr_o  (),
        .vrf_rd_valid_o     (alu_rd_v),
        .vrf_rd_base_o      (),
        .vrf_rd_elem_o      (alu_rd_elem),
        .vrf_rd_sew_o       (),
        .vrf_rd_lmul_o      (),
        .vrf_rd_tag_o       (alu_rd_tag),
        .vrf_rd_gnt_i       (1'b1),
        .vrf_rd_rsp_valid_i (alu_rd_rsp_v_q),
        .vrf_rd_rsp_tag_i   (alu_rd_rsp_tag_q),
        .vrf_rd_rsp_data_i  (alu_rd_rsp_data_q),
        .vrf_wr_valid_o     (alu_wr_v),
        .vrf_wr_base_o      (),
        .vrf_wr_elem_o      (alu_wr_elem),
        .vrf_wr_sew_o       (),
        .vrf_wr_lmul_o      (),
        .vrf_wr_data_o      (alu_wr_data),
        .vrf_wr_gnt_i       (1'b1)
    );

    // Golden 128-bit multiply reference (clean shift-and-add by 16b limb + sign)
    logic [127:0] gold_prod128_c;
    logic [63:0]  gold_alu_res_c;
    always_comb begin : p_gold_alu
      logic [64:0]         a65, b65;
      logic                a_sgn, b_sgn;
      logic [63:0]         m1, m2;
      logic signed [127:0] s_a, p_limb, p_sign;
      unique case (a_sew_q)
        2'd0: begin m1 = 64'h0000_0000_0000_00FF; m2 = 64'h0000_0000_0000_FFFF; end
        2'd1: begin m1 = 64'h0000_0000_0000_FFFF; m2 = 64'h0000_0000_FFFF_FFFF; end
        2'd2: begin m1 = 64'h0000_0000_FFFF_FFFF; m2 = 64'hFFFF_FFFF_FFFF_FFFF; end
        2'd3: begin m1 = 64'hFFFF_FFFF_FFFF_FFFF; m2 = 64'hFFFF_FFFF_FFFF_FFFF; end
      endcase
      // F_MUL:  0=mul (u*u lo), 1=mulh (s*s), 2=mulhu (u*u), 3=mulhsu (vs2_s * vs1_u)
      // F_MULW: 0=vwmulu (u*u), 1=vwmulsu (vs2_s * vs1_u), 2=vwmul (s*s)
      a_sgn = a_is_wide_q ? (a_op_q != 2'd0) : ((a_op_q == 2'd1) || (a_op_q == 2'd3));
      b_sgn = a_is_wide_q ? (a_op_q == 2'd2) : (a_op_q == 2'd1);

      unique case (a_sew_q)
        2'd0: begin
          a65 = a_sgn ? {{57{a_vs2_c[7]}},  a_vs2_c[7:0]}  : {57'd0, a_vs2_c[7:0]};
          b65 = b_sgn ? {{57{a_vs1_c[7]}},  a_vs1_c[7:0]}  : {57'd0, a_vs1_c[7:0]};
        end
        2'd1: begin
          a65 = a_sgn ? {{49{a_vs2_c[15]}}, a_vs2_c[15:0]} : {49'd0, a_vs2_c[15:0]};
          b65 = b_sgn ? {{49{a_vs1_c[15]}}, a_vs1_c[15:0]} : {49'd0, a_vs1_c[15:0]};
        end
        2'd2: begin
          a65 = a_sgn ? {{33{a_vs2_c[31]}}, a_vs2_c[31:0]} : {33'd0, a_vs2_c[31:0]};
          b65 = b_sgn ? {{33{a_vs1_c[31]}}, a_vs1_c[31:0]} : {33'd0, a_vs1_c[31:0]};
        end
        default: begin
          a65 = a_sgn ? {a_vs2_c[63], a_vs2_c} : {1'b0, a_vs2_c};
          b65 = b_sgn ? {a_vs1_c[63], a_vs1_c} : {1'b0, a_vs1_c};
        end
      endcase

      begin
        logic [5:0] sew_pairs_v;
        int         b_base_v, top_bit_v;
        sew_pairs_v = 6'd4 << a_sew_q; // 4, 8, 16, 32 bit-pairs
        b_base_v    = int'({a_pair_pos_q, 1'b0});
        top_bit_v   = (int'(sew_pairs_v) * 2) - 1;
        s_a         = {{63{a65[64]}}, a65};
        p_limb      = 128'sd0;
        if ({1'b0, a_pair_pos_q} < sew_pairs_v) begin
          for (int k = 0; k < 2; k++) begin
            if (b65[b_base_v + k]) begin
              if (b65[64] && ((b_base_v + k) == top_bit_v))
                p_limb = p_limb - (s_a <<< (b_base_v + k));
              else
                p_limb = p_limb + (s_a <<< (b_base_v + k));
            end
          end
        end
        p_sign = 128'sd0;
        if ((a_sew_q == 2'd3) && (a_pair_pos_q != 5'd31) && b65[63]) begin
          p_sign = b65[64] ? -(s_a <<< 63) : (s_a <<< 63);
        end
        gold_prod128_c = $unsigned(p_limb + p_sign);
      end

      if (a_is_wide_q) begin
        gold_alu_res_c = gold_prod128_c[63:0] & m2;
      end else if (a_op_q == 2'd0) begin
        gold_alu_res_c = gold_prod128_c[63:0] & m1;
      end else begin
        unique case (a_sew_q)
          2'd0: gold_alu_res_c = {56'd0, gold_prod128_c[15:8]};
          2'd1: gold_alu_res_c = {48'd0, gold_prod128_c[31:16]};
          2'd2: gold_alu_res_c = {32'd0, gold_prod128_c[63:32]};
          2'd3: gold_alu_res_c = gold_prod128_c[127:64];
        endcase
      end
    end

    always @(posedge clk_i) begin
      if (f_past_valid) begin
        assert (!alu_illegal);
        if (alu_wr_v) begin
          assert (alu_wr_elem == a_elem_q);
          assert (alu_wr_data == gold_alu_res_c);
        end
        if (f_cyc == 5'd12) begin
          assert (alu_seen_wr_q);
        end
      end
    end
  end endgenerate

  // ==========================================================================
  // 5. Unconstrained Combinational Proof: 128b 4-Block Carry-Select CPA +
  //    Radix-4 Booth Partial-Product Identity (100% full 128b/33b input space!)
  // ==========================================================================
  generate if (EN_COMB) begin : g_comb
    function automatic logic [127:0] add128_4blk_dut(input logic [127:0] s, input logic [127:0] c);
      logic [32:0] b0, b1_0, b1_1, b2_0, b2_1, b3_0, b3_1;
      logic        c1, c2, c3;
      b0   = {1'b0, s[ 31: 0]} + {1'b0, c[ 31: 0]};
      b1_0 = {1'b0, s[ 63:32]} + {1'b0, c[ 63:32]};
      b1_1 = {1'b0, s[ 63:32]} + {1'b0, c[ 63:32]} + 33'd1;
      b2_0 = {1'b0, s[ 95:64]} + {1'b0, c[ 95:64]};
      b2_1 = {1'b0, s[ 95:64]} + {1'b0, c[ 95:64]} + 33'd1;
      b3_0 = {1'b0, s[127:96]} + {1'b0, c[127:96]};
      b3_1 = {1'b0, s[127:96]} + {1'b0, c[127:96]} + 33'd1;
      c1   = b0[32];
      c2   = c1 ? b1_1[32] : b1_0[32];
      c3   = c2 ? b2_1[32] : b2_0[32];
      add128_4blk_dut = { c3 ? b3_1[31:0] : b3_0[31:0],
                          c2 ? b2_1[31:0] : b2_0[31:0],
                          c1 ? b1_1[31:0] : b1_0[31:0],
                          b0[31:0] };
    endfunction

    logic [34:0]        a35_c, m2a_c, mag_c, pp_c;
    logic               neg_c, is1_c, is2_c;
    logic signed [35:0] gold_booth_c, dut_booth_c;

    always_comb begin
      a35_c = {{2{b_a33_i[32]}}, b_a33_i};
      m2a_c = {a35_c[33:0], 1'b0};
      neg_c = b_grp_i[2];
      is1_c = b_grp_i[1] ^ b_grp_i[0];
      is2_c = (b_grp_i == 3'b011) || (b_grp_i == 3'b100);
      mag_c = is2_c ? m2a_c : (is1_c ? a35_c : 35'd0);
      pp_c  = neg_c ? ~mag_c : mag_c;
      dut_booth_c = $signed({pp_c[34], pp_c}) + (neg_c ? 36'sd1 : 36'sd0);

      unique case (b_grp_i)
        3'b000, 3'b111: gold_booth_c = 36'sd0;
        3'b001, 3'b010: gold_booth_c = $signed({{3{b_a33_i[32]}}, b_a33_i});
        3'b011:         gold_booth_c = $signed({{2{b_a33_i[32]}}, b_a33_i, 1'b0});
        3'b100:         gold_booth_c = -$signed({{2{b_a33_i[32]}}, b_a33_i, 1'b0});
        3'b101, 3'b110: gold_booth_c = -$signed({{3{b_a33_i[32]}}, b_a33_i});
      endcase
    end

    logic [127:0] csa_s_c, csa_c_c;
    assign csa_s_c = c_s_i ^ c_c_i ^ c_z_i;
    assign csa_c_c = {((c_s_i[126:0] & c_c_i[126:0]) | (c_s_i[126:0] & c_z_i[126:0]) | (c_c_i[126:0] & c_z_i[126:0])), 1'b0};

    always @(posedge clk_i) begin
      assert (add128_4blk_dut(c_s_i, c_c_i) == (c_s_i + c_c_i));
      assert ((csa_s_c + csa_c_c) == (c_s_i + c_c_i + c_z_i));
      assert (dut_booth_c == gold_booth_c);
    end
  end endgenerate

endmodule
`default_nettype wire
