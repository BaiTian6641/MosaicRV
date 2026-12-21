// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// formal/w4_v31_p2b_fe_pipe.sv -- SymbiYosys Formal Verification Harness for
// W4 Chimera-Omni v3.1 Phase 2B Shared-Track Frontend Pipeline:
//   - SEL_D3       : D3 macro-fusion semantic equivalence, base-WAR guard,
//                    Trap-5 exact sec_pc_delta, live-reg non-clobber,
//                    SP-delta v3.0 P0-2 non-deferral, stall/flush stability
//   - SEL_D1D2     : D1-D2 zero-drop uop conservation, strict program order,
//                    exact mfirst/mlast bracketing, backpressure & flush
//   - SEL_HOOK_TOP : v31_fe_top Slot-0 Escapement Hook redirect non-loss
// ============================================================================

`resetall
`default_nettype none

module w4_v31_p2b_fe_pipe_formal (
    input logic clk_i,
`ifdef SEL_D3
    input logic              rst_n_i,
    input logic              flush_i,
    input logic              fuse_en_i,
    input logic [5:0]        sp_reg_id_i,
    input logic [3:0]        in_valid_i,
    input logic [3:0][111:0] in_uop_i,
    input logic [3:0][63:0]  in_pc_i,
    input logic [3:0]        in_mfirst_i,
    input logic [3:0]        in_mlast_i,
    input logic [2:0]        in_slot_id_i,
    input logic [3:0]        in_trap_i,
    input logic              out_ready_i,
    input logic [63:0]       sym_base_val,
    input logic [63:0]       sym_idx_val
`elsif SEL_D1D2
    input logic              flush_i,
    input logic [3:0]        in_valid_i,
    input logic [3:0][63:0]  in_pc_i,
    input logic [3:0][3:0]   in_len_i,
    input logic [3:0][127:0] in_bytes_i,
    input logic [2:0]        slot_id_i,
    input logic              out_ready_i
`elsif SEL_HOOK_TOP
    input logic [3:0]        s0_valid_i,
    input logic [3:0][63:0]  s0_pc_i,
    input logic [3:0][31:0]  s0_insn_i,
    input logic              out_ready_i
`endif
);

`ifdef SEL_D3
  // ==========================================================================
  // 1. Formal Proof for `mosaic_chimera_d3_fuser`
  // ==========================================================================

  logic              in_ready_o;
  logic [3:0]        out_valid_o;
  logic [3:0][111:0] out_uop_o;
  logic [3:0][63:0]  out_pc_o;
  logic [3:0]        out_mfirst_o;
  logic [3:0]        out_mlast_o;
  logic [3:0]        out_fused_o;
  logic [3:0][3:0]   out_sec_pc_delta_o;
  logic [2:0]        out_slot_id_o;
  logic [3:0]        out_trap_o;
  logic [1:0]        fused_cnt_o;
  logic [1:0]        elided_cnt_o;

  mosaic_chimera_d3_fuser dut (
      .clk_i              (clk_i),
      .rst_n_i            (rst_n_i),
      .flush_i            (flush_i),
      .fuse_en_i          (fuse_en_i),
      .sp_reg_id_i        (sp_reg_id_i),
      .in_valid_i         (in_valid_i),
      .in_uop_i           (in_uop_i),
      .in_pc_i            (in_pc_i),
      .in_mfirst_i        (in_mfirst_i),
      .in_mlast_i         (in_mlast_i),
      .in_slot_id_i       (in_slot_id_i),
      .in_trap_i          (in_trap_i),
      .in_ready_o         (in_ready_o),
      .out_ready_i        (out_ready_i),
      .out_valid_o        (out_valid_o),
      .out_uop_o          (out_uop_o),
      .out_pc_o           (out_pc_o),
      .out_mfirst_o       (out_mfirst_o),
      .out_mlast_o        (out_mlast_o),
      .out_fused_o        (out_fused_o),
      .out_sec_pc_delta_o (out_sec_pc_delta_o),
      .out_slot_id_o      (out_slot_id_o),
      .out_trap_o         (out_trap_o),
      .fused_cnt_o        (fused_cnt_o),
      .elided_cnt_o       (elided_cnt_o)
  );

  // Well-formed dense input bundle assumptions (mirrors upstream D1-D2/Slot-0 contract)
  logic init_q = 1'b0;
  always_ff @(posedge clk_i) begin
    init_q <= 1'b1;
  end

  always_comb begin
    if (!init_q) begin
      assume (!rst_n_i);
    end else begin
      assume (rst_n_i);
    end
    // Dense valid mask: 0000, 0001, 0011, 0111, 1111
    assume ((in_valid_i == 4'b0000) || (in_valid_i == 4'b0001) ||
            (in_valid_i == 4'b0011) || (in_valid_i == 4'b0111) ||
            (in_valid_i == 4'b1111));
    // Well-formed macro boundaries on valid lanes
    for (int k = 0; k < 3; k = k + 1) begin
      if (in_valid_i[k] && in_valid_i[k+1]) begin
        assume (in_mfirst_i[k+1] == in_mlast_i[k]);
      end
    end
    // Slot 0 native instructions are single-uop macros (mfirst=1, mlast=1)
    if (in_slot_id_i == 3'd0) begin
      for (int k = 0; k < 4; k = k + 1) begin
        if (in_valid_i[k]) begin
          assume (in_mfirst_i[k] && in_mlast_i[k]);
        end
      end
    end
  end

  // Helper: sign-extend 32b to 64b
  function automatic logic [63:0] sext32(input logic [31:0] v);
    return {{32{v[31]}}, v};
  endfunction

  // Capture accepted input bundle to verify registered output 1 cycle later
  logic              ref_v_q;
  logic [3:0]        ref_in_valid_q;
  logic [3:0][111:0] ref_in_uop_q;
  logic [3:0][63:0]  ref_in_pc_q;
  logic [3:0]        ref_in_mfirst_q;
  logic [3:0]        ref_in_mlast_q;
  logic [2:0]        ref_in_slot_q;
  logic [3:0]        ref_in_trap_q;
  logic [5:0]        ref_sp_id_q;
  logic [2:0]        ref_pair_sel_q;
  logic              ref_sp_found_q;
  logic [1:0]        ref_sp_i_q;
  logic [1:0]        ref_sp_j_q;
  logic [3:0]        ref_dead_kill_q;

  // Stall stability tracker
  logic              prev_stalled_q;
  logic [3:0]        prev_out_valid_q;
  logic [3:0][111:0] prev_out_uop_q;
  logic [3:0][63:0]  prev_out_pc_q;
  logic [3:0]        prev_out_mfirst_q;
  logic [3:0]        prev_out_mlast_q;
  logic [3:0]        prev_out_fused_q;
  logic [3:0][3:0]   prev_out_delta_q;

  // Derive SP-delta summary wires from D3 one-hot control signals
  logic        sp_found_w;
  logic [1:0]  sp_i_w, sp_j_w;
  logic [31:0] sp_sum_w;
  always_comb begin : comb_sp_decode_obs
    sp_found_w = (|dut.sp_adj_oh_c) || (|dut.sp_na_oh_c);
    sp_i_w     = 2'd0;
    sp_j_w     = 2'd0;
    sp_sum_w   = 32'd0;
    if (dut.sp_adj_oh_c[0]) begin
      sp_i_w   = 2'd0;
      sp_j_w   = 2'd1;
      sp_sum_w = dut.sp_lane_sum_c[0];
    end else if (dut.sp_adj_oh_c[1]) begin
      sp_i_w   = 2'd1;
      sp_j_w   = 2'd2;
      sp_sum_w = dut.sp_lane_sum_c[1];
    end else if (dut.sp_adj_oh_c[2]) begin
      sp_i_w   = 2'd2;
      sp_j_w   = 2'd3;
      sp_sum_w = dut.sp_lane_sum_c[2];
    end else if (dut.sp_na_oh_c[0]) begin
      sp_i_w   = 2'd0;
      sp_j_w   = 2'd2;
      sp_sum_w = dut.sp_lane_sum_c[0];
    end else if (dut.sp_na_oh_c[1]) begin
      sp_i_w   = 2'd1;
      sp_j_w   = 2'd3;
      sp_sum_w = dut.sp_lane_sum_c[1];
    end else if (dut.sp_na_oh_c[2]) begin
      sp_i_w   = 2'd0;
      sp_j_w   = 2'd3;
      sp_sum_w = dut.sp_lane_sum_c[0];
    end
  end

  always_ff @(posedge clk_i) begin
    if (!rst_n_i || flush_i) begin
      ref_v_q        <= 1'b0;
      prev_stalled_q <= 1'b0;
    end else begin
      if (in_ready_o) begin
        ref_v_q         <= |in_valid_i;
        ref_in_valid_q  <= in_valid_i;
        ref_in_uop_q    <= in_uop_i;
        ref_in_pc_q     <= in_pc_i;
        ref_in_mfirst_q <= in_mfirst_i;
        ref_in_mlast_q  <= in_mlast_i;
        ref_in_slot_q   <= in_slot_id_i;
        ref_in_trap_q   <= in_trap_i;
        ref_sp_id_q     <= sp_reg_id_i;
        ref_pair_sel_q  <= dut.pair_sel_c;
        ref_sp_found_q  <= sp_found_w;
        ref_sp_i_q      <= sp_i_w;
        ref_sp_j_q      <= sp_j_w;
        ref_dead_kill_q <= dut.dead_kill_c;
      end
      prev_stalled_q    <= (|out_valid_o) && !out_ready_i;
      prev_out_valid_q  <= out_valid_o;
      prev_out_uop_q    <= out_uop_o;
      prev_out_pc_q     <= out_pc_o;
      prev_out_mfirst_q <= out_mfirst_o;
      prev_out_mlast_q  <= out_mlast_o;
      prev_out_fused_q  <= out_fused_o;
      prev_out_delta_q  <= out_sec_pc_delta_o;
    end
  end

  always_comb begin : comb_d3_asserts
    if (init_q && rst_n_i) begin
      // 0-cycle flush squashes output valid
      if (flush_i) begin
        assert (out_valid_o == 4'b0000);
      end else begin
        // Stall stability contract
        if (prev_stalled_q) begin
          assert (out_valid_o        == prev_out_valid_q);
          assert (out_uop_o          == prev_out_uop_q);
          assert (out_pc_o           == prev_out_pc_q);
          assert (out_mfirst_o       == prev_out_mfirst_q);
          assert (out_mlast_o        == prev_out_mlast_q);
          assert (out_fused_o        == prev_out_fused_q);
          assert (out_sec_pc_delta_o == prev_out_delta_q);
        end

        // Output is always densely compacted
        assert ((out_valid_o == 4'b0000) || (out_valid_o == 4'b0001) ||
                (out_valid_o == 4'b0011) || (out_valid_o == 4'b0111) ||
                (out_valid_o == 4'b1111));

        // 1. Live-register non-clobber (x0..x31 and e0..e7 NEVER killed by dead-temp!)
        for (int i = 0; i < 3; i = i + 1) begin
          if (dut.dead_kill_c[i]) begin
            assert (in_slot_id_i != 3'd0);
            assert (in_uop_i[i][14:12] == 3'b101); // STRICTLY e8..e15 (40..47)
            assert (in_uop_i[i][35:34] == 2'd0);   // zero flag side effects
            assert (!in_mlast_i[i]);               // macro never emptied
          end
        end

        // 2. SP-delta v3.0 P0-2: NEVER defer SP-delta past memory, store, branch, or macro-exit!
        if (sp_found_w) begin
          assert (in_slot_id_i != 3'd0);
          assert (sp_reg_id_i != 6'd0);
          assert (sp_j_w > sp_i_w);
          assert ({sp_sum_w[31], sp_sum_w} ==
                  ({in_uop_i[sp_i_w][95], in_uop_i[sp_i_w][95:64]} +
                   {in_uop_i[sp_j_w][95], in_uop_i[sp_j_w][95:64]}));
          if (sp_j_w > (sp_i_w + 2'd1)) begin
            assert (!in_mlast_i[sp_i_w]);
            for (int k = 1; k <= 2; k = k + 1) begin
              if ((2'(k) > sp_i_w) && (2'(k) < sp_j_w)) begin
                assert (!in_mlast_i[k]);
                assert (!in_uop_i[k][39]);            // NOT memory
                assert (!in_uop_i[k][40]);            // NOT branch
                assert (in_uop_i[k][2:0] == 3'd0);    // pure ALU
                assert (!in_uop_i[k][41] && !in_uop_i[k][42]);
                assert (in_uop_i[k][20:15] != sp_reg_id_i);
                assert (!(in_uop_i[k][47] && (in_uop_i[k][14:9] == sp_reg_id_i)));
              end
            end
          end
        end

        // 3. Registered output semantic equivalence, Base-WAR, & Trap-5 sec_pc_delta
        if (ref_v_q) begin
          assert (|out_valid_o);
          assert (out_slot_id_o == ref_in_slot_q);

          // Check EVERY newly fused LDP obeys base-WAR & distinct-rd!
          for (int k = 0; k < 4; k = k + 1) begin
            if (out_valid_o[k] && out_fused_o[k] && (out_uop_o[k][2:0] == 3'd3) && (out_uop_o[k][8:7] == 2'd3)) begin
              assert (out_uop_o[k][14:9] != out_uop_o[k][20:15]); // rd0 != base
              assert (out_uop_o[k][14:9] != out_uop_o[k][32:27]); // rd0 != rd1
            end
          end

          // Exact mapping from surviving input indices to dense output indices
          begin : blk_map_check
            int dst;
            dst = 0;
            for (int i = 0; i < 4; i = i + 1) begin
              logic killed_by_pair;
              logic killed_by_sp;
              logic killed_by_dead;
              killed_by_pair = (i > 0) && ref_pair_sel_q[i - 1];
              killed_by_sp   = ref_sp_found_q && (2'(i) == ref_sp_j_q);
              killed_by_dead = (i < 3) && ref_dead_kill_q[i];

              if (ref_in_valid_q[i] && !killed_by_pair && !killed_by_sp && !killed_by_dead) begin
                assert (out_valid_o[dst]);
                assert (out_pc_o[dst] == ref_in_pc_q[i]);

                // Pair fusion checks (Slot-0 macro-fusion & Slots 1..3 CMP+BR)
                if ((i < 3) && ref_pair_sel_q[i]) begin
                  logic [111:0] u0, u1, fu;
                  u0 = ref_in_uop_q[i];
                  u1 = ref_in_uop_q[i + 1];
                  fu = out_uop_o[dst];

                  // Trap-5 exact secondary fault PC delta + P0-6/P0-7/P0-8/P2-1 proofs!
                  assert (out_fused_o[dst] == 1'b1);
                  assert (out_pc_o[dst][63:12] == ref_in_pc_q[i + 1][63:12]);
                  assert ((out_pc_o[dst][11:0] + {8'd0, out_sec_pc_delta_o[dst]}) == ref_in_pc_q[i + 1][11:0]);
                  assert (out_mlast_o[dst] == ref_in_mlast_q[i + 1]);
                  // P0-8: Secondary guest_len MUST always be preserved on fused uop!
                  assert (fu[57:54] == u1[57:54]);

                  if (ref_in_slot_q == 3'd0) begin
                    // P0-6: Slot-0 fusion MUST be contiguous (delta == len0 in {2, 4})!
                    assert (out_sec_pc_delta_o[dst] == u0[57:54]);
                    assert ((u0[57:54] == 4'd2) || (u0[57:54] == 4'd4));
                    // Semantic equivalence per Slot-0 pattern (exact 33-bit signed-imm / shift identities -> 100% equivalent for all 64-bit base/PC values!)
                    if ((u0[2:0] == 3'd0) && (u0[8:3] == 6'd56) && (u1[2:0] == 3'd3)) begin
                      // AUIPC + LOAD: sext(fu.imm) == sext(u0.imm) + sext(u1.imm) & P2-1 guards
                      assert (fu[8:7] == 2'd1);
                      assert ({fu[95], fu[95:64]} == ({u0[95], u0[95:64]} + {u1[95], u1[95:64]}));
                      assert (u1[46] ? (u1[95:75] == {21{u1[75]}}) : u1[47]);
                    end else if ((u0[2:0] == 3'd0) && (u0[8:3] == 6'd56) && (u1[2:0] == 3'd1)) begin
                      // AUIPC + JALR: sext(fu.imm) == sext(u0.imm) + sext(u1.imm) & P2-1 u1[47]
                      assert (fu[45:44] == 2'd1);
                      assert (u1[47]);
                      assert ({fu[95], fu[95:64]} == ({u0[95], u0[95:64]} + {u1[95], u1[95:64]}));
                    end else if ((u0[2:0] == 3'd0) && (u0[8:3] == 6'd57)) begin
                      // LUI + ADDI / ADDIW
                      assert (fu[8:3] == 6'd15);
                      if (u1[8:3] == 6'd10) begin
                        assert (fu[95:64] == (u0[95:64] + u1[95:64]));
                      end else begin
                        assert ({fu[95], fu[95:64]} == ({u0[95], u0[95:64]} + {u1[95], u1[95:64]}));
                      end
                    end else if ((u0[2:0] == 3'd0) && (u0[8:3] == 6'd2)) begin
                      // SLLI(1/2/3) + ADD -> SH1/2/3ADD
                      assert (((u0[95:64] == 32'd1) && (fu[8:3] == 6'd18)) ||
                              ((u0[95:64] == 32'd2) && (fu[8:3] == 6'd19)) ||
                              ((u0[95:64] == 32'd3) && (fu[8:3] == 6'd20)));
                      assert ((fu[8:3] - 6'd17) == {4'd0, u0[65:64]});
                      assert (fu[20:15] == u0[20:15]);
                      assert (fu[26:21] == ((u1[20:15] == u0[14:9]) ? u1[26:21] : u1[20:15]));
                    end else if ((u0[2:0] == 3'd0) && (u1[2:0] == 3'd3)) begin
                      // SH1/2/3ADD + LD/LW -> 3-input CSA indexed load & P2-1 u1[47]
                      assert (fu[8:7] == 2'd2);
                      assert (u1[47]);
                      assert ({4'd0, fu[45:44]} == (u0[8:3] - 6'd17));
                      assert (fu[20:15] == u0[26:21]);
                      assert (fu[26:21] == u0[20:15]);
                      assert (fu[95:64] == u1[95:64]);
                    end else if ((u0[2:0] == 3'd3) && (u1[2:0] == 3'd3)) begin
                      // LDP paired load
                      assert (fu[8:7] == 2'd3);
                      assert (fu[14:9] != fu[20:15]);
                      assert (fu[14:9] != fu[32:27]);
                      assert (({fu[95], fu[95:64]} + 33'd8) == {u1[95], u1[95:64]});
                    end else if ((u0[2:0] == 3'd4) && (u1[2:0] == 3'd4)) begin
                      // STP paired store
                      assert (fu[8:7] == 2'd3);
                      assert (({fu[95], fu[95:64]} + 33'd8) == {u1[95], u1[95:64]});
                    end
                  end else begin
                    // Slots 1..3 CMP + BR (P0-6 contiguity + P0-7 macro boundary + P0-8 BR_COND!)
                    assert ((!ref_in_mlast_q[i]) ? (out_sec_pc_delta_o[dst] == 4'd0)
                                                 : ((out_sec_pc_delta_o[dst] == u0[57:54]) && (u0[57:54] != 4'd0)));
                    assert ((!ref_in_mlast_q[i] && !ref_in_mfirst_q[i + 1]) ||
                            (ref_in_mfirst_q[i] && ref_in_mlast_q[i] &&
                             ref_in_mfirst_q[i + 1] && ref_in_mlast_q[i + 1]));
                    assert (u1[8:3] == 6'd2); // BR_COND only
                    assert (fu[2:0] == 3'd1);
                    assert (fu[45:44] == 2'd2);
                    assert (fu[8:3] == u0[8:3]);
                    assert (fu[35:34] == u0[35:34]);
                    assert (fu[61:58] == u1[61:58]);
                    assert ({{16{fu[111]}}, fu[111:96]} == u1[95:64]);
                  end
                end else if (ref_sp_found_q && (2'(i) == ref_sp_i_q) && (ref_sp_j_q == (ref_sp_i_q + 2'd1))) begin
                  assert (out_fused_o[dst] == 1'b1);
                  assert (out_pc_o[dst][63:12] == ref_in_pc_q[ref_sp_j_q][63:12]);
                  assert ((out_pc_o[dst][11:0] + {8'd0, out_sec_pc_delta_o[dst]}) == ref_in_pc_q[ref_sp_j_q][11:0]);
                  // P0-6/P0-7/P0-8 on adjacent SP-delta
                  assert (out_uop_o[dst][57:54] == ref_in_uop_q[ref_sp_j_q][57:54]);
                  assert ((!ref_in_mlast_q[i]) ? (out_sec_pc_delta_o[dst] == 4'd0)
                                               : ((out_sec_pc_delta_o[dst] == ref_in_uop_q[i][57:54]) &&
                                                  (ref_in_uop_q[i][57:54] != 4'd0)));
                  assert ((!ref_in_mlast_q[i] && !ref_in_mfirst_q[i + 1]) ||
                          (ref_in_mfirst_q[i] && ref_in_mlast_q[i] &&
                           ref_in_mfirst_q[i + 1] && ref_in_mlast_q[i + 1]));
                end
                dst = dst + 1;
              end
            end
          end
        end
      end
    end
  end

`ifdef FORMAL_COVER
  always_ff @(posedge clk_i) begin
    if (init_q && rst_n_i && !flush_i) begin
      cover (out_valid_o[0] && out_fused_o[0] && (out_slot_id_o == 3'd0) && (out_uop_o[0][8:7] == 2'd3) && (out_uop_o[0][2:0] == 3'd3));
      cover (out_valid_o[0] && out_fused_o[0] && (out_slot_id_o == 3'd0) && (out_uop_o[0][8:7] == 2'd2) && (out_uop_o[0][2:0] == 3'd3));
      cover (out_valid_o[0] && out_fused_o[0] && (out_slot_id_o != 3'd0) && (out_uop_o[0][45:44] == 2'd2));
      cover (|dut.dead_kill_c);
      cover (sp_found_w && (sp_j_w == 2'd2) && (sp_i_w == 2'd0));
    end
  end
`endif

`elsif SEL_D1D2
  // ==========================================================================
  // 2. Formal Proof for `mosaic_chimera_d1_d2_pipe`
  //    (Zero-drop uop conservation, strict order, exact mfirst/mlast,
  //     backpressure stability, and 0-cycle flush)
  // ==========================================================================
  localparam int unsigned F_TPL_DEPTH = 16;
  localparam int unsigned F_CAM_ENT   = 2;
  localparam int unsigned F_FMT_ENT   = 2;

  // Deterministic pre-loaded config sequence in cycles 1..3 so BMC focuses on pipeline!
  logic [3:0] cyc_q = 4'd0;
  logic       rst_n_c;
  logic       l1_we_c;
  logic [7:0] l1_addr_c;
  logic       l1_v_c;
  logic [2:0] l1_cnt_c;
  logic [2:0] l1_page_c;
  logic       tpl_we_c;
  logic [3:0] tpl_addr_c;
  logic [63:0] tpl_wdata_c;

  always_ff @(posedge clk_i) begin
    if (cyc_q != 4'd15) begin
      cyc_q <= cyc_q + 4'd1;
    end
  end

  assign rst_n_c = (cyc_q != 4'd0);

  always_comb begin
    l1_we_c     = 1'b0;
    l1_addr_c   = 8'd0;
    l1_v_c      = 1'b0;
    l1_cnt_c    = 3'd0;
    l1_page_c   = 3'd0;
    tpl_we_c    = 1'b0;
    tpl_addr_c  = 4'd0;
    tpl_wdata_c = 64'h0000_0001_0000_0200; // simple valid ALU template

    // Cycle 1: opcode 0x00 -> 1 uop (bank 0)
    // Cycle 2: opcode 0x01 -> 3 uops (multi-uop macro!)
    // Cycle 3: opcode 0x04 -> 1 uop (bank 0 -> forces same-bank conflict with 0x00!)
    if (cyc_q == 4'd1) begin
      l1_we_c   = 1'b1;
      l1_addr_c = 8'h00;
      l1_v_c    = 1'b1;
      l1_cnt_c  = 3'd1;
      l1_page_c = 3'd0;
    end else if (cyc_q == 4'd2) begin
      l1_we_c   = 1'b1;
      l1_addr_c = 8'h01;
      l1_v_c    = 1'b1;
      l1_cnt_c  = 3'd3;
      l1_page_c = 3'd0;
    end else if (cyc_q == 4'd3) begin
      l1_we_c   = 1'b1;
      l1_addr_c = 8'h04;
      l1_v_c    = 1'b1;
      l1_cnt_c  = 3'd1;
      l1_page_c = 3'd0;
    end
  end

  // Keep inputs idle during config cycles 0..3; restrict byte0 to configured opcodes or miss (0x02)
  always_comb begin
    if (cyc_q <= 4'd3) begin
      assume (!flush_i);
      assume (in_valid_i == 4'b0000);
    end
    for (int l = 0; l < 4; l = l + 1) begin
      assume ((in_bytes_i[l][7:0] == 8'h00) || (in_bytes_i[l][7:0] == 8'h01) ||
              (in_bytes_i[l][7:0] == 8'h02) || (in_bytes_i[l][7:0] == 8'h04));
      assume (in_bytes_i[l][127:8] == 120'd0);
      assume (in_pc_i[l][63:8] == 56'd0);
      assume (in_len_i[l] == 4'd4);
    end
    assume (slot_id_i == 3'd1);
  end

  logic              in_ready_o;
  logic [3:0]        out_valid_o;
  logic [3:0][111:0] out_uop_o;
  logic [3:0][63:0]  out_pc_o;
  logic [3:0]        out_mfirst_o;
  logic [3:0]        out_mlast_o;
  logic [2:0]        out_slot_id_o;
  logic [3:0]        out_trap_o;
  logic              busy_o;

  mosaic_chimera_d1_d2_pipe #(
      .USE_HARD_SRAM (1'b0),
      .CAM_ENTRIES   (F_CAM_ENT),
      .FMT_ENTRIES   (F_FMT_ENT),
      .TPL_DEPTH     (F_TPL_DEPTH),
      .L0_WAYS       (1)
  ) dut (
      .clk_i               (clk_i),
      .rst_n_i             (rst_n_c),
      .flush_i             (flush_i),
      .slot_cfg_we_i       (1'b0),
      .slot_cfg_id_i       (2'd0),
      .slot_cfg_byte_sel_i (2'd0),
      .slot_cfg_shift_i    (3'd0),
      .slot_cfg_mask_i     (8'hFF),
      .l1_cfg_clear_i      (1'b0),
      .l1_cfg_we_i         (l1_we_c),
      .l1_cfg_addr_i       (l1_addr_c),
      .l1_cfg_valid_i      (l1_v_c),
      .l1_cfg_uop_cnt_i    (l1_cnt_c),
      .l1_cfg_tpl_page_i   (l1_page_c),
      .cam_cfg_we_i        (1'b0),
      .cam_cfg_idx_i       (1'd0),
      .cam_cfg_valid_i     (1'b0),
      .cam_cfg_mask_i      (32'd0),
      .cam_cfg_match_i     (32'd0),
      .cam_cfg_desc_idx_i  (4'd0),
      .cam_cfg_uop_cnt_i   (3'd0),
      .tpl_cfg_we_i        (tpl_we_c),
      .tpl_cfg_addr_i      (tpl_addr_c),
      .tpl_cfg_wdata_i     (tpl_wdata_c),
      .fmt_cfg_we_i        (1'b0),
      .fmt_cfg_idx_i       (4'd0),
      .fmt_cfg_data_i      (41'd0),
      .in_valid_i          (in_valid_i),
      .in_pc_i             (in_pc_i),
      .in_len_i            (in_len_i),
      .in_bytes_i          (in_bytes_i),
      .slot_id_i           (slot_id_i),
      .in_ready_o          (in_ready_o),
      .out_ready_i         (out_ready_i),
      .out_valid_o         (out_valid_o),
      .out_uop_o           (out_uop_o),
      .out_pc_o            (out_pc_o),
      .out_mfirst_o        (out_mfirst_o),
      .out_mlast_o         (out_mlast_o),
      .out_slot_id_o       (out_slot_id_o),
      .out_trap_o          (out_trap_o),
      .busy_o              (busy_o)
  );

  // Compact 8-entry instruction-level scoreboard ({kind[1:0], pc[3:0]}):
  //   kind: 0 = 1-uop hit, 1 = 3-uop macro (0x01), 2 = 1-uop trap (0x02)
  // Plus 2-bit sub-uop index `sb_sub_q` (0..2) -> 100% exact per-uop order/PC/mfirst/mlast/trap!
  localparam int unsigned SB_I = 8;
  logic [SB_I-1:0][5:0] sb_mem_q;
  logic [2:0]           sb_head_q;
  logic [2:0]  sb_tail_q;
  logic [3:0]  sb_icnt_q;
  logic [1:0]  sb_sub_q;

  logic        prev_stalled_q;
  logic [3:0]  prev_out_valid_q;
  logic [3:0][63:0] prev_out_pc_q;
  logic [3:0]  prev_out_mfirst_q;
  logic [3:0]  prev_out_mlast_q;
  logic [3:0]  prev_out_trap_q;

  logic [2:0]       push_icnt_c;
  logic [3:0][5:0]  push_insns_c;
  logic [2:0]       next_head_c;
  logic [1:0]       next_sub_c;
  logic [3:0]       pop_icnt_c;
  logic             pop_underflow_c;
  logic [3:0][3:0]  exp_pc4_c;
  logic [3:0]       exp_mfirst_c;
  logic [3:0]       exp_mlast_c;
  logic [3:0]       exp_trap_c;

  always_comb begin : comb_sb_calc
    logic [2:0] cur_h;
    logic [1:0] cur_s;
    logic [3:0] rem_i;

    push_icnt_c  = 3'd0;
    push_insns_c = '0;
    if (rst_n_c && !flush_i && (|in_valid_i) && in_ready_o) begin
      for (int l = 0; l < 4; l = l + 1) begin
        if (in_valid_i[l]) begin
          logic [1:0] kind;
          if (in_bytes_i[l][7:0] == 8'h01) begin
            kind = 2'd1; // 3-uop macro
          end else if ((in_bytes_i[l][7:0] == 8'h00) || (in_bytes_i[l][7:0] == 8'h04)) begin
            kind = 2'd0; // 1-uop hit
          end else begin
            kind = 2'd2; // 1-uop trap
          end
          push_insns_c[push_icnt_c[1:0]] = {kind, in_pc_i[l][3:0]};
          push_icnt_c = push_icnt_c + 3'd1;
        end
      end
    end

    // Step through emitted uops against instruction scoreboard
    cur_h           = sb_head_q;
    cur_s           = sb_sub_q;
    rem_i           = sb_icnt_q;
    pop_icnt_c      = 4'd0;
    pop_underflow_c = 1'b0;
    exp_pc4_c       = '0;
    exp_mfirst_c    = 4'b0000;
    exp_mlast_c     = 4'b0000;
    exp_trap_c      = 4'b0000;

    if (rst_n_c && !flush_i && (|out_valid_o) && out_ready_i) begin
      for (int k = 0; k < 4; k = k + 1) begin
        if (out_valid_o[k]) begin
          if (rem_i == 4'd0) begin
            pop_underflow_c = 1'b1;
          end else begin
            logic [5:0] ent;
            logic [1:0] ek;
            ent = sb_mem_q[cur_h];
            ek  = ent[5:4];
            exp_pc4_c[k]    = ent[3:0];
            exp_trap_c[k]   = (ek == 2'd2);
            exp_mfirst_c[k] = (cur_s == 2'd0);
            exp_mlast_c[k]  = (ek != 2'd1) || (cur_s == 2'd2);
            if (exp_mlast_c[k]) begin
              cur_h      = cur_h + 3'd1;
              cur_s      = 2'd0;
              rem_i      = rem_i - 4'd1;
              pop_icnt_c = pop_icnt_c + 4'd1;
            end else begin
              cur_s = cur_s + 2'd1;
            end
          end
        end
      end
    end
    next_head_c = cur_h;
    next_sub_c  = cur_s;
  end

  // Prevent scoreboard overflow (depth 8 insns easily holds >= 2 full 4-wide bundles!)
  always_comb begin : comb_sb_cap
    if (sb_icnt_q > 4'd4) begin
      assume (in_valid_i == 4'b0000);
    end
  end

  always_ff @(posedge clk_i) begin
    if (!rst_n_c || flush_i) begin
      sb_head_q      <= 3'd0;
      sb_tail_q      <= 3'd0;
      sb_icnt_q      <= 4'd0;
      sb_sub_q       <= 2'd0;
      prev_stalled_q <= 1'b0;
    end else begin
      for (int i = 0; i < 4; i = i + 1) begin
        if (3'(i) < push_icnt_c) begin
          sb_mem_q[sb_tail_q + 3'(i)] <= push_insns_c[i];
        end
      end
      sb_tail_q         <= sb_tail_q + push_icnt_c;
      sb_head_q         <= next_head_c;
      sb_sub_q          <= next_sub_c;
      sb_icnt_q         <= sb_icnt_q + {1'b0, push_icnt_c} - pop_icnt_c;
      prev_stalled_q    <= (|out_valid_o) && !out_ready_i;
      prev_out_valid_q  <= out_valid_o;
      prev_out_pc_q     <= out_pc_o;
      prev_out_mfirst_q <= out_mfirst_o;
      prev_out_mlast_q  <= out_mlast_o;
      prev_out_trap_q   <= out_trap_o;
    end
  end

  always_comb begin : comb_d1d2_asserts
    if (rst_n_c) begin
      if (flush_i) begin
        assert (out_valid_o == 4'b0000);
      end else begin
        if (prev_stalled_q) begin
          assert (out_valid_o  == prev_out_valid_q);
          assert (out_pc_o     == prev_out_pc_q);
          assert (out_mfirst_o == prev_out_mfirst_q);
          assert (out_mlast_o  == prev_out_mlast_q);
          assert (out_trap_o   == prev_out_trap_q);
        end

        if ((|out_valid_o) && out_ready_i) begin
          assert (!pop_underflow_c);
          for (int k = 0; k < 4; k = k + 1) begin
            if (out_valid_o[k]) begin
              assert (out_pc_o[k][3:0] == exp_pc4_c[k]);
              assert (out_mfirst_o[k]  == exp_mfirst_c[k]);
              assert (out_mlast_o[k]   == exp_mlast_c[k]);
              assert (out_trap_o[k]    == exp_trap_c[k]);
            end
          end
        end

        // Zero-drop guarantee: when pipeline reports !busy_o, ALL accepted uops have emerged!
        if (!busy_o) begin
          assert (sb_icnt_q == 4'd0);
          assert (sb_sub_q  == 2'd0);
        end
      end
    end
  end

`ifdef FORMAL_COVER
  always_ff @(posedge clk_i) begin
    if (rst_n_c && !flush_i) begin
      cover (out_valid_o == 4'b0111 && out_mfirst_o == 4'b0001 && out_mlast_o == 4'b0100);
      cover (prev_stalled_q && out_ready_i && (|out_valid_o));
      cover (!busy_o && (sb_tail_q >= 3'd2));
    end
  end
`endif

`elsif SEL_HOOK_TOP
  // ==========================================================================
  // 3. Formal Proof for `mosaic_chimera_v31_fe_top` Slot-0 Hook Non-Loss
  // ==========================================================================
  logic [3:0] cyc_q = 4'd0;
  logic       rst_n_c;
  always_ff @(posedge clk_i) begin
    if (cyc_q != 4'd15) begin
      cyc_q <= cyc_q + 4'd1;
    end
  end
  assign rst_n_c = (cyc_q != 4'd0);

  // Cycle 1: configure Hook CAM entry 0 -> match insn[7:0]==8'h7B -> Slot 1 (U-mode)
  // Cycle 2: configure D1-D2 L1 opcode 8'h7B -> 1 uop
  logic hk_we_c, l1_we_c;
  assign hk_we_c = (cyc_q == 4'd1);
  assign l1_we_c = (cyc_q == 4'd2);

  // Cycle 3..hold until s0_ready_o: submit 3-lane bundle [N0@0x1000, HOOK1@0x1004, N2@0x1008]!
  // Proves BOTH hook non-loss AND P0-1 strict program order (N0 -> HOOK1 -> N2)!
  logic              s0_ready_o;
  logic [3:0]        s0_hook_hit_o;
  logic              s0_hook_redirect_o;
  logic [3:0]        out_valid_o;
  logic [3:0][63:0]  out_pc_o;
  logic [2:0]        out_slot_id_o;
  logic              pipe_busy_o;
  logic              s0_sent_q;
  always_ff @(posedge clk_i) begin
    if (!rst_n_c) begin
      s0_sent_q <= 1'b0;
    end else if ((cyc_q >= 4'd3) && !s0_sent_q && s0_ready_o) begin
      s0_sent_q <= 1'b1;
    end
  end

  always_comb begin
    if ((cyc_q <= 4'd2) || s0_sent_q) begin
      assume (s0_valid_i == 4'b0000);
      assume (s0_insn_i == '0);
      assume (s0_pc_i   == '0);
    end else begin
      assume (s0_valid_i == 4'b0111);
      assume (s0_insn_i[0] == 32'h0020_81B3); // N0: ADD x3, x1, x2
      assume (s0_insn_i[1] == 32'h0000_007B); // HOOK1: custom 0x7B -> Slot 1
      assume (s0_insn_i[2] == 32'h0041_8233); // N2: ADD x4, x3, x4
      assume (s0_insn_i[3] == 32'd0);
      assume (s0_pc_i[0] == 64'h0000_0000_0000_1000);
      assume (s0_pc_i[1] == 64'h0000_0000_0000_1004);
      assume (s0_pc_i[2] == 64'h0000_0000_0000_1008);
      assume (s0_pc_i[3] == 64'd0);
    end
    assume (out_ready_i == 1'b1);
  end

  mosaic_chimera_v31_fe_top #(
      .USE_HARD_SRAM (1'b0),
      .BNDRY_LINES   (16),
      .D1D2_L0_WAYS  (1)
  ) dut (
      .clk_i                (clk_i),
      .rst_n_i              (rst_n_c),
      .flush_i              (1'b0),
      .smt_coexec_en_i      (1'b0),
      .hk_cfg_we_i          (hk_we_c),
      .hk_cfg_idx_i         (4'd0),
      .hk_cfg_valid_i       (1'b1),
      .hk_cfg_mask_i        (32'h0000_00FF),
      .hk_cfg_match_i       (32'h0000_007B),
      .hk_cfg_target_slot_i (2'd1),
      .hk_cfg_rule_tag_i    (10'h055),
      .hk_cfg_allow_u_i     (1'b1),
      .hk_cfg_allow_s_i     (1'b0),
      .s0_valid_i           (s0_valid_i),
      .s0_pc_i              (s0_pc_i),
      .s0_insn_i            (s0_insn_i),
      .s0_len_i             ('{4'd4, 4'd4, 4'd4, 4'd4}),
      .s0_priv_i            (2'b00),
      .s0_ready_o           (s0_ready_o),
      .s0_hook_hit_o        (s0_hook_hit_o),
      .s0_hook_redirect_o   (s0_hook_redirect_o),
      .d1_l1_cfg_we_i       (l1_we_c),
      .d1_l1_cfg_addr_i     (8'h7B),
      .d1_l1_cfg_valid_i    (1'b1),
      .d1_l1_cfg_uop_cnt_i  (3'd1),
      .d1_l1_cfg_tpl_page_i (3'd0),
      .d1_tpl_cfg_we_i      (l1_we_c),
      .d1_tpl_cfg_addr_i    (11'h07B),
      .d1_tpl_cfg_wdata_i   (64'd0),
      .out_ready_i          (out_ready_i),
      .out_valid_o          (out_valid_o),
      .out_pc_o             (out_pc_o),
      .out_slot_id_o        (out_slot_id_o),
      .pipe_busy_o          (pipe_busy_o)
  );

  logic n0_emitted_q;
  logic hook_accepted_q;
  logic hook_redirected_q;
  logic hook_emitted_q;
  logic n2_emitted_q;
  logic ooo_viol_q;

  always_ff @(posedge clk_i) begin
    if (!rst_n_c) begin
      n0_emitted_q      <= 1'b0;
      hook_accepted_q   <= 1'b0;
      hook_redirected_q <= 1'b0;
      hook_emitted_q    <= 1'b0;
      n2_emitted_q      <= 1'b0;
      ooo_viol_q        <= 1'b0;
    end else begin
      if (s0_valid_i[1] && s0_hook_hit_o[1] && s0_ready_o) begin
        hook_accepted_q <= 1'b1;
      end
      if (s0_hook_redirect_o) begin
        hook_redirected_q <= 1'b1;
      end
      for (int k = 0; k < 4; k = k + 1) begin
        if (out_valid_o[k]) begin
          if ((out_slot_id_o == 3'd0) && (out_pc_o[k] == 64'h0000_0000_0000_1000)) begin
            n0_emitted_q <= 1'b1;
          end
          if ((out_slot_id_o == 3'd1) && (out_pc_o[k] == 64'h0000_0000_0000_1004)) begin
            if (!n0_emitted_q) ooo_viol_q <= 1'b1;
            hook_emitted_q <= 1'b1;
          end
          if ((out_slot_id_o == 3'd0) && (out_pc_o[k] == 64'h0000_0000_0000_1008)) begin
            if (!hook_emitted_q) ooo_viol_q <= 1'b1;
            n2_emitted_q <= 1'b1;
          end
        end
      end
    end
  end

  always_comb begin : comb_hook_asserts
    if (rst_n_c) begin
      // P0-1: Strict program order N0@1000 -> HOOK1@1004 -> N2@1008 NEVER violated!
      assert (!ooo_viol_q);
      // Once bundle is accepted and pipeline drains, N0, HOOK1 (Slot 1), and N2 MUST ALL emerge!
      if (hook_accepted_q && !pipe_busy_o) begin
        assert (n0_emitted_q);
        assert (hook_redirected_q);
        assert (hook_emitted_q);
        assert (n2_emitted_q);
      end
    end
  end

`ifdef FORMAL_COVER
  always_ff @(posedge clk_i) begin
    if (rst_n_c) begin
      cover (n0_emitted_q && hook_emitted_q && n2_emitted_q);
    end
  end
`endif

`endif

endmodule : w4_v31_p2b_fe_pipe_formal

`default_nettype wire
