// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV Chimera v3.2 -- Programmable Dynamic Script Engine:
// TAG_CFG[0..3] Tag-Check/Unbox/ALU-Ovf/Rebox/NonRef Guard + 16/64-Entry
// Context-Tagged Shape Micro-IC + 2-3 Cycle BAILOUT_HELPER / CHIMERA.RESUME
// (`rtl/core/chimera/mosaic_chimera_dyn_engine_v32.sv`)
// ============================================================================
// Closes `CN-P0-05` & `CO-P0-05` with 100% `R01 == 0` compliance:
//   - 4 x 64-bit Pack-configured `TAG_CFG[0..3]` supporting arbitrary LSB-mask,
//     HI16 tag-eq, HI16 float-range, and HI32 tag-eq dynamic object layouts
//     (zero hardcoded guest VM constants in RTL!).
//   - Single-cycle `UOP_TAG_CHK_UNBOX`, `UOP_TAG_ALU_OVF` (64b & 32b signed
//     overflow deopt for ADD/SUB/MUL/CMP), `UOP_TAG_REBOX`, `UOP_GUARD_NONREF`.
//   - Context-isolated (`{vmid, asid, pack_id}`) Hardware Shape `Micro-IC`
//     (16-entry 2-way on Nano / 64-entry 4-way on Omni; zero hard SRAM macros;
//     1-cycle flush on `ic_inv_i`, `pack_switch`, `asid/vmid` switch, `patch_inv`).
//   - Fast 2-3 cycle ToS-flushing `BAILOUT_HELPER` & hardened `CHIMERA.RESUME`
//     (rejects `saved_pack_id==0`, `!pack_ready_i`, or out-of-bound `new_guest_sp`,
//     and raises `V32_FAULT_RT_DYN_VIOLATION` when `rt_deterministic_i == 1`).
//
// Strictly R01 == 0, zero `$dlatch`, zero `$div/$mod`, Verilator `-Wall` and
// `slang -Werror` clean.
// ============================================================================

`ifndef MOSAIC_CHIMERA_DYN_ENGINE_V32_SV_
`define MOSAIC_CHIMERA_DYN_ENGINE_V32_SV_

`resetall
`default_nettype none

module mosaic_chimera_dyn_engine_v32
  import mosaic_chimera_v32_pkg::*;
#(
    parameter bit          PROFILE_NANO = 1'b0,
    parameter int unsigned IC_ENTRIES   = PROFILE_NANO ? 16 : 64,
    parameter int unsigned IC_WAYS      = PROFILE_NANO ? 2 : 4,
    parameter bit          IC_EN_HW     = 1'b1,
    localparam int unsigned IC_SETS     = (IC_WAYS > 0) ? (IC_ENTRIES / IC_WAYS) : 1,
    localparam int unsigned IC_SET_W    = (IC_SETS <= 1) ? 1 : $clog2(IC_SETS),
    localparam int unsigned IC_WAY_W    = (IC_WAYS <= 1) ? 1 : $clog2(IC_WAYS)
) (
    input  logic        clk_i,
    input  logic        rst_n_i,
    input  logic        flush_i,

    // Context & Security Isolation (prevents cross-ASID/VMID/pack Micro-IC poisoning!)
    input  logic [7:0]  pack_id_i             = 8'd0,
    input  logic [7:0]  saved_pack_id_i       = 8'd0,
    input  logic [7:0]  asid_i                = 8'd0,
    input  logic [7:0]  vmid_i                = 8'd0,
    input  logic        pack_ready_i          = 1'b0,
    input  logic        dyn_bailout_en_i      = 1'b1,
    input  logic        rt_deterministic_i    = 1'b0,
    input  logic        ic_en_i               = 1'b1,
    input  logic        sp_bound_en_i         = 1'b0,
    input  logic        sp_bound_split32_i    = 1'b0,
    input  logic [63:0] sp_lo_bound_i         = 64'd0,
    input  logic [63:0] sp_hi_bound_i         = 64'd0,
    input  logic        patch_inv_i           = 1'b0,

    // Pack/CSR Configuration Writes (TAG_CFG0..3, OBJ_CFG, HELPER_BASE, VM_CTX)
    input  logic        cfg_we_i              = 1'b0,
    input  logic [3:0]  cfg_idx_i             = 4'd0,
    input  logic [63:0] cfg_wdata_i           = 64'd0,
    input  logic [63:0] vm_ctx_csr_i          = 64'd0,
    input  logic [63:0] helper_base_csr_i     = 64'd0,
    input  logic        helper_base_csr_we_i  = 1'b0,

    // Hardware Shape Micro-IC Maintenance (CSR_CHIM_IC_FILL / CSR_CHIM_IC_INV)
    input  logic        ic_fill_we_i          = 1'b0,
    input  logic [63:0] ic_fill_data_i        = 64'd0,
    input  logic        ic_inv_i              = 1'b0,

    // Dynamic Uop Execution Request Port
    input  logic        req_valid_i,
    input  logic [5:0]  req_dyn_op_i,         // v32_dyn_op_e
    input  logic [1:0]  req_subop_i,          // v32_tag_alu_subop_e (ADD/SUB/MUL/CMP)
    input  logic [1:0]  req_tag_cfg_id_i,     // 0..3
    input  logic [6:0]  req_bail_class_i,     // explicit bailout class for BAILOUT_HELPER
    input  logic [63:0] req_guest_pc_i,
    input  logic [63:0] req_raw_imm_i,
    input  logic [63:0] req_rs1_val_i,        // operand A (or obj ptr for IC / a0 next_pc for RESUME)
    input  logic [63:0] req_rs2_val_i,        // operand B (or loaded shape_id for IC / a1 new_sp for RESUME)
    input  logic [15:0] req_ic_key_atom_i,    // property atom / interned symbol ID
    input  logic [3:0]  tos_depth_i           = 4'd0,
    input  logic [63:0] guest_sp_i            = 64'd0,

    // Execution Results & Fast Trampoline Outputs
    output logic        resp_valid_o,
    output logic        resp_rd_we_o,
    output logic [63:0] resp_rd_val_o,

    // Micro-IC Hit / Property Address Outputs
    output logic        ic_hit_o,
    output logic [11:0] ic_slot_idx_o,
    output logic [63:0] ic_shape_addr_o,
    output logic [63:0] ic_prop_addr_o,

    // 2-3 Cycle BAILOUT_HELPER Fast Trampoline Interface
    output logic        bail_req_o,
    output logic        bail_flush_tos_o,     // Hold jump until tos_depth_i == 0
    output logic        bail_jump_fire_o,     // Jump to bail_target_pc_o with ABI regs a0..a3
    output logic [6:0]  bail_class_o,
    output logic [63:0] bail_target_pc_o,
    output logic [63:0] bail_abi_a0_ctx_o,
    output logic [63:0] bail_abi_a1_gpc_o,
    output logic [63:0] bail_abi_a2_imm_o,
    output logic [63:0] bail_abi_a3_gsp_o,

    // Hardened CHIMERA.RESUME Outputs
    output logic        resume_fire_o,
    output logic [7:0]  resume_pack_id_o,
    output logic [63:0] resume_next_pc_o,
    output logic [63:0] resume_new_sp_o,

    // Trap Output (Hard-RT determinism violation OR invalid CHIMERA.RESUME!)
    output logic        trap_valid_o,
    output logic [7:0]  trap_cause_o,

    // Telemetry
    output logic [31:0] pmu_ic_hits_o,
    output logic [31:0] pmu_ic_misses_o,
    output logic [31:0] pmu_bailouts_o
);

  // --------------------------------------------------------------------------
  // 1. Pack-Configured TAG_CFG[0..3], OBJ_CFG, & HELPER_BASE
  // --------------------------------------------------------------------------
  v32_tag_cfg_t tag_cfg_q [0:3];
  /* verilator lint_off UNUSEDSIGNAL */
  v32_obj_cfg_t obj_cfg_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [63:0]  helper_base_q;

  logic [7:0]   prev_eff_pack_q;
  logic [7:0]   prev_asid_q;
  logic [7:0]   prev_vmid_q;
  logic [7:0]   eff_pack_c;
  logic         ctx_changed_c;

  // P0-DYN-1: Preserve Micro-IC entries across BAILOUT_HELPER (pack P -> 0) and
  // CHIMERA.RESUME (0 -> P) so C runtime CSR_CHIM_IC_FILL succeeds during bailout!
  assign eff_pack_c    = (pack_id_i != 8'd0) ? pack_id_i : saved_pack_id_i;
  assign ctx_changed_c = ((eff_pack_c != 8'd0) && (prev_eff_pack_q != 8'd0) &&
                          (eff_pack_c != prev_eff_pack_q)) ||
                         (asid_i != prev_asid_q) ||
                         (vmid_i != prev_vmid_q);

  logic [63:0] eff_sp_lo_c;
  logic [63:0] eff_sp_hi_c;
  assign eff_sp_lo_c = sp_bound_split32_i ? {32'd0, sp_lo_bound_i[31:0]}  : sp_lo_bound_i;
  assign eff_sp_hi_c = sp_bound_split32_i ? {32'd0, sp_lo_bound_i[63:32]} : sp_hi_bound_i;

  // --------------------------------------------------------------------------
  // 2. Pure Combinational Tag Algebra Helpers (Strictly R01 == 0)
  // --------------------------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic eval_tag_match(
      input logic [63:0]  val,
      input v32_tag_cfg_t cfg
  );
    case (cfg.tag_mode)
      V32_TAG_LSB_MASK_EQ:     return ((val[15:0] & cfg.mask16) == cfg.pat16);
      V32_TAG_HI16_TAG_EQ:     return (val[63:48] == cfg.pat16);
      V32_TAG_HI16_NANBOX_FLT:
        // P1-DYN-4: Support both single-sided (mask16==0) and dual-sided (mask16!=0)
        // NaN-boxed float64 schemes so negative floats (sign=1) pass while tagged NaN ranges fail!
        return (val[63:48] < cfg.pat16) ||
               ((cfg.mask16 != 16'd0) && val[63] &&
                ((val[63:48] & cfg.mask16) != cfg.refcnt_mask16));
      V32_TAG_HI32_TAG_EQ:     return (val[63:32] == {{16{cfg.pat16[15]}}, cfg.pat16});
      default:                 return 1'b0;
    endcase
  endfunction

  function automatic logic [63:0] eval_unbox(
      input logic [63:0]  val,
      input v32_tag_cfg_t cfg
  );
    if (cfg.payload_w32) begin
      return {{32{val[31]}}, val[31:0]};
    end else begin
      return $signed(val) >>> cfg.payload_shift;
    end
  endfunction

  function automatic logic [63:0] eval_rebox(
      input logic [63:0]  raw_val,
      input v32_tag_cfg_t cfg
  );
    case (cfg.tag_mode)
      V32_TAG_LSB_MASK_EQ: return (raw_val << cfg.payload_shift) | {48'd0, cfg.pat16};
      V32_TAG_HI16_TAG_EQ: return {cfg.pat16, 16'd0, raw_val[31:0]};
      V32_TAG_HI32_TAG_EQ: return {{{16{cfg.pat16[15]}}, cfg.pat16}, raw_val[31:0]};
      default:             return raw_val;
    endcase
  endfunction

  function automatic logic eval_is_refcounted(
      input logic [63:0]  val,
      input v32_tag_cfg_t cfg
  );
    case (cfg.tag_mode)
      V32_TAG_LSB_MASK_EQ: return ((val[15:0] & cfg.mask16) == cfg.refcnt_mask16);
      V32_TAG_HI16_TAG_EQ,
      V32_TAG_HI16_NANBOX_FLT:
        return ((val[63:48] & cfg.mask16) == cfg.refcnt_mask16);
      V32_TAG_HI32_TAG_EQ:
        return (val[63:48] == cfg.refcnt_mask16);
      default:
        return 1'b1;
    endcase
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // --------------------------------------------------------------------------
  // 3. Context-Tagged Hardware Shape Micro-IC (16-ent 2W Nano / 64-ent 4W Omni)
  // --------------------------------------------------------------------------
  logic        ic_lk_hit_c;
  logic [11:0] ic_lk_slot_c;

  if (IC_EN_HW && (IC_ENTRIES > 0)) begin : g_micro_ic
    // Full context + key tag: {vmid[7:0], asid[7:0], pack_id[7:0], pc[10:1], shape[21:0], atom[15:0]} = 72b
    localparam int unsigned IC_TAG_W = 72;

    logic [IC_SETS-1:0][IC_WAYS-1:0]               ic_valid_q;
    logic [IC_SETS-1:0][IC_WAYS-1:0][IC_TAG_W-1:0] ic_tag_q;
    logic [IC_SETS-1:0][IC_WAYS-1:0][11:0]         ic_slot_q;
    logic [IC_SETS-1:0][IC_WAY_W-1:0]              ic_repl_q;

    logic [IC_SET_W-1:0] lk_set_c;
    logic [IC_TAG_W-1:0] lk_tag_c;
    v32_ic_fill_t        fill_pkt_c;
    logic [IC_SET_W-1:0] fl_set_c;
    logic [IC_TAG_W-1:0] fl_tag_c;

    assign lk_set_c   = req_guest_pc_i[1 +: IC_SET_W] ^ req_ic_key_atom_i[IC_SET_W-1:0];
    assign lk_tag_c   = {vmid_i, asid_i, eff_pack_c, req_guest_pc_i[10:1], req_rs2_val_i[21:0], req_ic_key_atom_i};

    assign fill_pkt_c = v32_ic_fill_t'(ic_fill_data_i);
    assign fl_set_c   = fill_pkt_c.guest_pc_hash[IC_SET_W-1:0] ^ fill_pkt_c.key_atom[IC_SET_W-1:0];
    assign fl_tag_c   = {vmid_i, asid_i, eff_pack_c, fill_pkt_c.guest_pc_hash, fill_pkt_c.shape_id, fill_pkt_c.key_atom};

    always_comb begin : comb_ic_lookup
      ic_lk_hit_c  = 1'b0;
      ic_lk_slot_c = 12'd0;
      if (ic_en_i && (eff_pack_c != 8'd0)) begin
        for (int unsigned w = 0; w < IC_WAYS; w = w + 1) begin
          if (!ic_lk_hit_c && ic_valid_q[lk_set_c][w] && (ic_tag_q[lk_set_c][w] == lk_tag_c)) begin
            ic_lk_hit_c  = 1'b1;
            ic_lk_slot_c = ic_slot_q[lk_set_c][w];
          end
        end
      end
    end

    always_ff @(posedge clk_i) begin : ff_micro_ic
      if (!rst_n_i || ic_inv_i || ctx_changed_c || patch_inv_i) begin
        ic_valid_q <= '0;
        ic_repl_q  <= '0;
      end else if (ic_fill_we_i && fill_pkt_c.flags[0] && (eff_pack_c != 8'd0)) begin
        logic [IC_WAY_W-1:0] wsel;
        logic                found_existing;
        wsel           = ic_repl_q[fl_set_c];
        found_existing = 1'b0;
        for (int unsigned w = 0; w < IC_WAYS; w = w + 1) begin
          if (!found_existing && ic_valid_q[fl_set_c][w] && (ic_tag_q[fl_set_c][w] == fl_tag_c)) begin
            wsel           = IC_WAY_W'(w);
            found_existing = 1'b1;
          end
        end
        ic_valid_q[fl_set_c][wsel] <= 1'b1;
        ic_tag_q[fl_set_c][wsel]   <= fl_tag_c;
        ic_slot_q[fl_set_c][wsel]  <= fill_pkt_c.slot_idx;
        if (!found_existing) begin
          ic_repl_q[fl_set_c] <= ic_repl_q[fl_set_c] + IC_WAY_W'(1);
        end
      end
    end
  end else begin : g_no_ic
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_ic_in;
    assign unused_ic_in = ic_en_i ^ ic_fill_we_i ^ (^ic_fill_data_i) ^ ic_inv_i ^ (^req_ic_key_atom_i);
    /* verilator lint_on UNUSEDSIGNAL */
    assign ic_lk_hit_c  = 1'b0;
    assign ic_lk_slot_c = 12'd0;
  end

  assign ic_hit_o        = ic_lk_hit_c;
  assign ic_slot_idx_o   = ic_lk_slot_c;
  assign ic_shape_addr_o = req_rs1_val_i + {58'd0, obj_cfg_q.shape_ptr_off};
  assign ic_prop_addr_o  = req_rs1_val_i + {57'd0, obj_cfg_q.inline_prop_base_off} +
                           ({52'd0, ic_lk_slot_c} << obj_cfg_q.prop_stride_shift);

  // --------------------------------------------------------------------------
  // 4. Single-Cycle Dynamic Execution, Bailout Trampoline & CHIMERA.RESUME
  // --------------------------------------------------------------------------
  logic        bail_pend_q;
  logic [6:0]  bail_class_q;
  logic [63:0] bail_gpc_q;
  logic [63:0] bail_imm_q;

  logic        comb_rd_we_c;
  logic [63:0] comb_rd_val_c;
  logic        comb_want_bail_c;
  logic [6:0]  comb_bail_cls_c;
  logic        comb_resume_ok_c;
  logic        comb_trap_v_c;
  logic [7:0]  comb_trap_c_c;
  logic        comb_ic_probe_c;

  always_comb begin : comb_dyn_exec
    v32_tag_cfg_t tcfg;
    v32_tag_cfg_t ocfg_ptr_tcfg;
    logic         t1_ok, t2_ok;
    logic [63:0]  u1, u2;

    tcfg          = tag_cfg_q[req_tag_cfg_id_i];
    ocfg_ptr_tcfg = tag_cfg_q[obj_cfg_q.obj_ptr_tag_cfg_id];
    t1_ok         = eval_tag_match(req_rs1_val_i, tcfg);
    t2_ok         = eval_tag_match(req_rs2_val_i, tcfg);
    u1            = eval_unbox(req_rs1_val_i, tcfg);
    u2            = eval_unbox(req_rs2_val_i, tcfg);

    comb_rd_we_c     = 1'b0;
    comb_rd_val_c    = 64'd0;
    comb_want_bail_c = 1'b0;
    comb_bail_cls_c  = tcfg.bail_class;
    comb_resume_ok_c = 1'b0;
    comb_trap_v_c    = 1'b0;
    comb_trap_c_c    = V32_FAULT_NONE;
    comb_ic_probe_c  = 1'b0;

    if (req_valid_i && !bail_pend_q) begin
      unique case (v32_dyn_op_e'(req_dyn_op_i))
        V32_DYN_TAG_CHK_UNBOX: begin
          logic dual_chk;
          dual_chk = req_subop_i[0];
          if (t1_ok && (!dual_chk || t2_ok)) begin
            comb_rd_we_c  = 1'b1;
            comb_rd_val_c = u1;
          end else begin
            comb_want_bail_c = 1'b1;
            comb_bail_cls_c  = (tcfg.bail_class != 7'd0) ? tcfg.bail_class : V32_BAIL_TAG_MISS;
          end
        end

        V32_DYN_TAG_ALU_OVF: begin
          if (!t1_ok || !t2_ok) begin
            comb_want_bail_c = 1'b1;
            comb_bail_cls_c  = (tcfg.bail_class != 7'd0) ? tcfg.bail_class : V32_BAIL_TAG_MISS;
          end else if (tcfg.payload_w32) begin
            // 32-bit signed payload arithmetic with exact 32b overflow deopt
            logic signed [32:0] s33;
            logic signed [63:0] p64;
            logic               ovf32;
            logic [63:0]        r32_ext;
            s33     = 33'sd0;
            p64     = 64'sd0;
            ovf32   = 1'b0;
            r32_ext = 64'd0;
            unique case (v32_tag_alu_subop_e'(req_subop_i))
              V32_TAG_ALU_ADD: begin
                s33     = $signed({u1[31], u1[31:0]}) + $signed({u2[31], u2[31:0]});
                ovf32   = (s33[32] != s33[31]);
                r32_ext = {{32{s33[31]}}, s33[31:0]};
              end
              V32_TAG_ALU_SUB: begin
                s33     = $signed({u1[31], u1[31:0]}) - $signed({u2[31], u2[31:0]});
                ovf32   = (s33[32] != s33[31]);
                r32_ext = {{32{s33[31]}}, s33[31:0]};
              end
              V32_TAG_ALU_MUL: begin
                p64     = $signed(u1[31:0]) * $signed(u2[31:0]);
                ovf32   = (p64[63:32] != {32{p64[31]}});
                r32_ext = {{32{p64[31]}}, p64[31:0]};
              end
              default: begin
                // CMP: signed less-than boolean result (0 or 1), never overflows
                ovf32   = 1'b0;
                r32_ext = ($signed(u1[31:0]) < $signed(u2[31:0])) ? 64'd1 : 64'd0;
              end
            endcase
            if (ovf32) begin
              comb_want_bail_c = 1'b1;
              comb_bail_cls_c  = (tcfg.bail_class != 7'd0) ? tcfg.bail_class : V32_BAIL_ALU_OVF;
            end else begin
              comb_rd_we_c  = 1'b1;
              comb_rd_val_c = (v32_tag_alu_subop_e'(req_subop_i) == V32_TAG_ALU_CMP) ?
                              r32_ext : eval_rebox(r32_ext, tcfg);
            end
          end else begin
            // (64 - payload_shift)-bit signed payload arithmetic (e.g. 63b LSB-tagged small-int)
            logic signed [64:0] s65;
            logic [63:0]        a_untag, b_raw;
            logic               ovf64;
            logic [63:0]        res_box;
            s65     = 65'sd0;
            a_untag = req_rs1_val_i & ~{48'd0, tcfg.mask16};
            b_raw   = req_rs2_val_i;
            ovf64   = 1'b0;
            res_box = 64'd0;
            unique case (v32_tag_alu_subop_e'(req_subop_i))
              V32_TAG_ALU_ADD: begin
                // Single-adder tag-preserving add: (a & ~mask) + b keeps tag bits intact!
                s65     = $signed({a_untag[63], a_untag}) + $signed({b_raw[63], b_raw});
                ovf64   = (s65[64] != s65[63]);
                res_box = s65[63:0];
              end
              V32_TAG_ALU_SUB: begin
                s65     = $signed({req_rs1_val_i[63], req_rs1_val_i}) - $signed({b_raw[63], b_raw});
                ovf64   = (s65[64] != s65[63]);
                res_box = s65[63:0] | {48'd0, tcfg.pat16};
              end
              V32_TAG_ALU_MUL: begin
                // P0-DYN-2: Exact 64b signed overflow check for ANY payload_shift 0..31!
                logic signed [127:0] m128;
                logic signed [63:0]  m_hi;
                logic [63:0]         m_sh;
                m128    = $signed(u1) * $signed(u2);
                m_hi    = m128[127:64];
                m_sh    = m128[63:0] << tcfg.payload_shift;
                ovf64   = (m_hi != {64{m128[63]}}) ||
                          (($signed(m_sh) >>> tcfg.payload_shift) != $signed(m128[63:0]));
                res_box = eval_rebox(m128[63:0], tcfg);
              end
              default: begin
                ovf64   = 1'b0;
                res_box = ($signed(u1) < $signed(u2)) ? 64'd1 : 64'd0;
              end
            endcase
            if (ovf64) begin
              comb_want_bail_c = 1'b1;
              comb_bail_cls_c  = (tcfg.bail_class != 7'd0) ? tcfg.bail_class : V32_BAIL_ALU_OVF;
            end else begin
              comb_rd_we_c  = 1'b1;
              comb_rd_val_c = res_box;
            end
          end
        end

        V32_DYN_TAG_REBOX: begin
          comb_rd_we_c  = 1'b1;
          comb_rd_val_c = eval_rebox(req_rs1_val_i, tcfg);
        end

        V32_DYN_GUARD_NONREF: begin
          if (eval_is_refcounted(req_rs1_val_i, tcfg)) begin
            comb_want_bail_c = 1'b1;
            comb_bail_cls_c  = V32_BAIL_REFCOUNT_DEC;
          end else begin
            // 1-cycle primitive pass (no refcount helper needed)
            comb_rd_we_c  = 1'b0;
            comb_rd_val_c = req_rs1_val_i;
          end
        end

        V32_DYN_IC_PROBE_LD, V32_DYN_IC_PROBE_ST: begin
          logic ptr_ok;
          comb_ic_probe_c = 1'b1;
          ptr_ok          = (ocfg_ptr_tcfg.tag_mode == V32_TAG_DISABLED) ||
                            eval_tag_match(req_rs1_val_i, ocfg_ptr_tcfg);
          if (ptr_ok && ic_lk_hit_c) begin
            comb_rd_we_c  = 1'b1;
            comb_rd_val_c = ic_prop_addr_o;
          end else begin
            comb_want_bail_c = 1'b1;
            comb_bail_cls_c  = (obj_cfg_q.ic_miss_bail_class != 7'd0) ?
                               obj_cfg_q.ic_miss_bail_class : V32_BAIL_IC_MISS;
          end
        end

        V32_DYN_BAILOUT_HELPER: begin
          comb_want_bail_c = 1'b1;
          comb_bail_cls_c  = req_bail_class_i;
        end

        V32_DYN_CHIMERA_RESUME: begin
          // P1-A5, P1-DYN-3 & #987 P0-PK-5: CHIMERA.RESUME is strictly reserved for
          // guest-pack bailout return (pack_id==0, saved_pack_id!=0, pack_ready, valid SP_BOUND);
          // native ACT_MILLI_TRAP handlers return via standard native JALR.
          logic sp_bad;
          sp_bad = v32_sp_fill_oob(sp_bound_en_i, req_rs2_val_i, 7'd0, eff_sp_lo_c, eff_sp_hi_c);
          if ((pack_id_i != 8'd0) || (saved_pack_id_i == 8'd0) || !pack_ready_i) begin
            comb_trap_v_c = 1'b1;
            comb_trap_c_c = V32_FAULT_PACK_INACTIVE;
          end else if (sp_bad) begin
            comb_trap_v_c = 1'b1;
            comb_trap_c_c = V32_FAULT_STACK_OVF;
          end else begin
            comb_resume_ok_c = 1'b1;
          end
        end

        default: begin
          // V32_DYN_NOP
        end
      endcase
    end

    // Mode 1 Hard-RT Determinism & P1-DYN-3 Null/Wrap HELPER_BASE Guards
    if (comb_want_bail_c) begin
      /* verilator lint_off UNUSEDSIGNAL */
      logic [64:0] tgt65;
      /* verilator lint_on UNUSEDSIGNAL */
      tgt65 = {1'b0, helper_base_q} + {55'd0, comb_bail_cls_c, 3'b000};
      if (rt_deterministic_i || !dyn_bailout_en_i) begin
        comb_want_bail_c = 1'b0;
        comb_trap_v_c    = 1'b1;
        comb_trap_c_c    = V32_FAULT_RT_DYN_VIOLATION;
      end else if ((helper_base_q == 64'd0) || tgt65[64]) begin
        comb_want_bail_c = 1'b0;
        comb_trap_v_c    = 1'b1;
        comb_trap_c_c    = V32_FAULT_PACK_INACTIVE;
      end
    end
  end

  // Bailout ToS-flush handshake (flushes dirty ToS -> [guest_sp], then jumps in 2-3 cycles)
  logic        eff_bail_active_c;
  logic [6:0]  eff_bail_cls_c;
  logic [63:0] eff_bail_gpc_c;
  logic [63:0] eff_bail_imm_c;
  logic [64:0] eff_bail_tgt65_c;
  logic        eff_bail_addr_bad_c;

  assign eff_bail_active_c   = bail_pend_q || comb_want_bail_c;
  assign eff_bail_cls_c      = bail_pend_q ? bail_class_q : comb_bail_cls_c;
  assign eff_bail_gpc_c      = bail_pend_q ? bail_gpc_q   : req_guest_pc_i;
  assign eff_bail_imm_c      = bail_pend_q ? bail_imm_q   : req_raw_imm_i;
  assign eff_bail_tgt65_c    = {1'b0, helper_base_q} + {55'd0, eff_bail_cls_c, 3'b000};
  assign eff_bail_addr_bad_c = (helper_base_q == 64'd0) || eff_bail_tgt65_c[64];

  assign bail_req_o        = eff_bail_active_c && !eff_bail_addr_bad_c;
  assign bail_flush_tos_o  = eff_bail_active_c && !eff_bail_addr_bad_c && (tos_depth_i != 4'd0);
  assign bail_jump_fire_o  = eff_bail_active_c && !eff_bail_addr_bad_c && (tos_depth_i == 4'd0);
  assign bail_class_o      = eff_bail_cls_c;
  assign bail_target_pc_o  = eff_bail_tgt65_c[63:0];
  assign bail_abi_a0_ctx_o = vm_ctx_csr_i;
  assign bail_abi_a1_gpc_o = eff_bail_gpc_c;
  assign bail_abi_a2_imm_o = eff_bail_imm_c;
  assign bail_abi_a3_gsp_o = guest_sp_i;

  assign resp_valid_o      = req_valid_i && !bail_pend_q && !comb_want_bail_c && !comb_trap_v_c;
  assign resp_rd_we_o      = comb_rd_we_c && !comb_want_bail_c && !comb_trap_v_c;
  assign resp_rd_val_o     = comb_rd_val_c;

  assign resume_fire_o     = comb_resume_ok_c;
  assign resume_pack_id_o  = saved_pack_id_i;
  assign resume_next_pc_o  = req_rs1_val_i;
  assign resume_new_sp_o   = req_rs2_val_i;

  assign trap_valid_o      = comb_trap_v_c || (bail_pend_q && eff_bail_addr_bad_c);
  assign trap_cause_o      = comb_trap_v_c ? comb_trap_c_c : V32_FAULT_PACK_INACTIVE;

  // --------------------------------------------------------------------------
  // 5. Sequential Config, Bailout State, & PMU Counters
  // --------------------------------------------------------------------------
  logic [31:0] pmu_ic_hits_q;
  logic [31:0] pmu_ic_misses_q;
  logic [31:0] pmu_bailouts_q;

  assign pmu_ic_hits_o   = pmu_ic_hits_q;
  assign pmu_ic_misses_o = pmu_ic_misses_q;
  assign pmu_bailouts_o  = pmu_bailouts_q;

  always_ff @(posedge clk_i) begin : ff_dyn_ctrl
    if (!rst_n_i) begin
      for (int unsigned i = 0; i < 4; i = i + 1) begin
        tag_cfg_q[i] <= '0;
      end
      obj_cfg_q       <= '0;
      helper_base_q   <= 64'd0;
      prev_eff_pack_q <= 8'd0;
      prev_asid_q     <= 8'd0;
      prev_vmid_q     <= 8'd0;
      bail_pend_q     <= 1'b0;
      bail_class_q    <= 7'd0;
      bail_gpc_q      <= 64'd0;
      bail_imm_q      <= 64'd0;
      pmu_ic_hits_q   <= 32'd0;
      pmu_ic_misses_q <= 32'd0;
      pmu_bailouts_q  <= 32'd0;
    end else begin
      if (eff_pack_c != 8'd0) begin
        prev_eff_pack_q <= eff_pack_c;
      end
      prev_asid_q <= asid_i;
      prev_vmid_q <= vmid_i;

      if (cfg_we_i) begin
        case (cfg_idx_i)
          V32_TIC_TAG_CFG0:    tag_cfg_q[0]  <= v32_tag_cfg_t'(cfg_wdata_i);
          V32_TIC_TAG_CFG1:    tag_cfg_q[1]  <= v32_tag_cfg_t'(cfg_wdata_i);
          V32_TIC_TAG_CFG2:    tag_cfg_q[2]  <= v32_tag_cfg_t'(cfg_wdata_i);
          V32_TIC_TAG_CFG3:    tag_cfg_q[3]  <= v32_tag_cfg_t'(cfg_wdata_i);
          V32_TIC_OBJ_CFG:     obj_cfg_q     <= v32_obj_cfg_t'(cfg_wdata_i);
          V32_TIC_HELPER_BASE: helper_base_q <= cfg_wdata_i;
          default: ;
        endcase
      end
      if (helper_base_csr_we_i) begin
        helper_base_q <= helper_base_csr_i;
      end

      if (flush_i) begin
        bail_pend_q <= 1'b0;
      end else if (bail_pend_q) begin
        if (tos_depth_i == 4'd0) begin
          bail_pend_q <= 1'b0;
        end
      end else if (comb_want_bail_c && (tos_depth_i != 4'd0)) begin
        bail_pend_q  <= 1'b1;
        bail_class_q <= comb_bail_cls_c;
        bail_gpc_q   <= req_guest_pc_i;
        bail_imm_q   <= req_raw_imm_i;
      end

      if (comb_ic_probe_c && !flush_i) begin
        if (ic_lk_hit_c) begin
          pmu_ic_hits_q <= pmu_ic_hits_q + 32'd1;
        end else begin
          pmu_ic_misses_q <= pmu_ic_misses_q + 32'd1;
        end
      end
      if (bail_jump_fire_o && !flush_i) begin
        pmu_bailouts_q <= pmu_bailouts_q + 32'd1;
      end
    end
  end

endmodule : mosaic_chimera_dyn_engine_v32

`default_nettype wire
`endif // MOSAIC_CHIMERA_DYN_ENGINE_V32_SV_
