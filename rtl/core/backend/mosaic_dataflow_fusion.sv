// SPDX-License-Identifier: Apache-2.0
// MosaicRV — EF-05 + EF-06: Two-Pass Dynamic Dataflow Fusion & Non-Atomic Compound Memory Forms.
//
// Pass A (pre-rename matcher):
//   Detects up to MAX_MEMBERS=3 consecutive/windowed ops into:
//     FUSE_SHIFT_ADD, FUSE_ALU_CHAIN, FUSE_AGU_LOAD, FUSE_LOAD_ALU,
//     FUSE_ALU_STORE, FUSE_LOAD_MODIFY_STORE.
//   Rejects is_mmio, is_amo, is_csr, is_fence, is_branch, is_illegal, or
//   architectural rd == 0 on any register-writing instruction.
//
// Pass B (post-rename verifier):
//   Verifies physical {prf_tag, prf_gen} RAW edges, distinct ROB indices,
//   absence of intervening WAW/WAR/branch/fence hazards, and tile capability.
//   Tracks ext_consumer_i / irq_boundary_i / debug_step_i so intermediate values
//   with observable consumers are preserved (`midval_preserved_o = 1`).
//
// Per-member ExecutionPacket table (PKT_SLOTS=8):
//   Preserves independent {rob_idx, rob_gen, pc, lq_id, sq_id, done, fault,
//   retired} per member m = 0..MAX_MEMBERS-1. Enforces oldest-fault priority,
//   independent `instret_inc_o[m]`, mid-packet split-kill (younger killed
//   without squashing surviving older member), and strictly non-atomic
//   LOAD_MODIFY_STORE (`sq_commit_auth_o` asserts ONLY when store reaches ROB
//   head and no older member faulted; `is_amo_o == 1'b0` always).

`default_nettype none
`resetall

module mosaic_dataflow_fusion #(
    parameter int unsigned MAX_MEMBERS = 3,
    parameter int unsigned PKT_SLOTS   = 8,
    parameter int unsigned PRF_TAG_W   = 7,
    parameter int unsigned PRF_GEN_W   = 8,
    parameter int unsigned ROB_IDX_W   = 6,
    parameter int unsigned ROB_GEN_W   = 7,
    parameter int unsigned LQ_ID_W     = 3,
    parameter int unsigned SQ_ID_W     = 3,
    localparam int unsigned PKT_ID_W   = (PKT_SLOTS <= 1) ? 1 : $clog2(PKT_SLOTS),
    localparam int unsigned PKT_GEN_W  = PKT_ID_W + 2
) (
    input  logic                              clk,
    input  logic                              rst_n,
    input  logic                              flush_i,
    // Optional younger-only selective partial flush (Wave 10D-4, default-off)
    input  logic                              pflush_valid_i = 1'b0,
    input  logic [ROB_IDX_W-1:0]              pflush_head_i  = '0,
    input  logic [ROB_IDX_W:0]                pflush_keep_i  = '0,

    // --------------------------------------------------- Pass A (pre-rename)
    input  logic [MAX_MEMBERS-1:0]            pa_valid_i,
    input  logic [MAX_MEMBERS*3-1:0]          pa_op_kind_i,
    input  logic [MAX_MEMBERS*5-1:0]          pa_arch_rs1_i,
    input  logic [MAX_MEMBERS*5-1:0]          pa_arch_rs2_i,
    input  logic [MAX_MEMBERS*5-1:0]          pa_arch_rd_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [MAX_MEMBERS-1:0]            pa_uses_rs1_i,
    input  logic [MAX_MEMBERS-1:0]            pa_uses_rs2_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [MAX_MEMBERS-1:0]            pa_writes_rd_i,
    input  logic [MAX_MEMBERS-1:0]            pa_is_mmio_i,
    input  logic [MAX_MEMBERS-1:0]            pa_is_amo_i,
    input  logic [MAX_MEMBERS-1:0]            pa_is_csr_i,
    input  logic [MAX_MEMBERS-1:0]            pa_is_fence_i,
    input  logic [MAX_MEMBERS-1:0]            pa_is_branch_i,
    input  logic [MAX_MEMBERS-1:0]            pa_is_illegal_i,

    output logic                              pa_cand_valid_o,
    output logic [2:0]                        pa_cand_form_o,
    output logic [1:0]                        pa_cand_len_o,

    // --------------------------------------------------- Pass B (post-rename)
    input  logic                              pb_alloc_req_i,
    input  logic [MAX_MEMBERS*PRF_TAG_W-1:0]  pb_prd_tag_i,
    input  logic [MAX_MEMBERS*PRF_GEN_W-1:0]  pb_prd_gen_i,
    input  logic [MAX_MEMBERS*PRF_TAG_W-1:0]  pb_prs1_tag_i,
    input  logic [MAX_MEMBERS*PRF_GEN_W-1:0]  pb_prs1_gen_i,
    input  logic [MAX_MEMBERS*PRF_TAG_W-1:0]  pb_prs2_tag_i,
    input  logic [MAX_MEMBERS*PRF_GEN_W-1:0]  pb_prs2_gen_i,
    input  logic                              pb_intervening_waw_i,
    input  logic                              pb_intervening_war_i,
    input  logic                              pb_intervening_br_fence_i,
    input  logic                              pb_tile_cap_ok_i,
    input  logic                              ext_consumer_i,
    input  logic                              irq_boundary_i,
    input  logic                              debug_step_i,
    input  logic [MAX_MEMBERS*ROB_IDX_W-1:0]  pb_rob_idx_i,
    input  logic [MAX_MEMBERS*ROB_GEN_W-1:0]  pb_rob_gen_i,
    input  logic [MAX_MEMBERS*64-1:0]         pb_pc_i,
    input  logic [MAX_MEMBERS*LQ_ID_W-1:0]    pb_lq_id_i,
    input  logic [MAX_MEMBERS*SQ_ID_W-1:0]    pb_sq_id_i,

    output logic                              pb_verify_ok_o,
    output logic                              pb_alloc_ok_o,
    output logic [PKT_ID_W-1:0]               pb_alloc_pkt_id_o,
    output logic [PKT_GEN_W-1:0]              pb_alloc_pkt_gen_o,
    output logic                              midval_preserved_o,

    // --------------------------------------------------- member completion
    input  logic                              comp_valid_i,
    input  logic [PKT_ID_W-1:0]               comp_pkt_id_i,
    input  logic [PKT_GEN_W-1:0]              comp_pkt_gen_i,
    input  logic [1:0]                        comp_member_idx_i,
    input  logic                              comp_fault_i,
    input  logic [5:0]                        comp_cause_i,
    input  logic [63:0]                       comp_result_i,

    // --------------------------------------------------- mid-packet split-kill
    input  logic                              split_kill_valid_i,
    input  logic [PKT_ID_W-1:0]               split_kill_pkt_id_i,
    input  logic [PKT_GEN_W-1:0]              split_kill_pkt_gen_i,
    input  logic [1:0]                        split_kill_from_member_i,

    // --------------------------------------------------- retire / store auth
    input  logic                              ret_query_valid_i,
    input  logic [PKT_ID_W-1:0]               ret_pkt_id_i,
    input  logic [MAX_MEMBERS-1:0]            ret_rob_is_head_i,
    input  logic                              ret_commit_en_i,

    output logic                              ret_pkt_valid_o,
    output logic [1:0]                        ret_oldest_member_o,
    output logic [MAX_MEMBERS-1:0]            instret_inc_o,
    output logic                              ret_trap_valid_o,
    output logic [1:0]                        ret_trap_member_o,
    output logic [63:0]                       ret_trap_pc_o,
    output logic [5:0]                        ret_trap_cause_o,
    output logic [ROB_IDX_W-1:0]              ret_trap_rob_idx_o,
    output logic [ROB_GEN_W-1:0]              ret_trap_rob_gen_o,
    output logic                              pkt_fault_any_o,
    output logic [1:0]                        pkt_fault_oldest_member_o,
    output logic [5:0]                        pkt_fault_oldest_cause_o,
    output logic                              sq_commit_auth_o,
    output logic [SQ_ID_W-1:0]                sq_commit_id_o,
    output logic                              is_amo_o,
    output logic                              ret_midval_valid_o,
    output logic [63:0]                       ret_midval_data_o,
    output logic                              ret_store_found_o,
    output logic                              ret_store_is_rob_head_o,
    output logic                              ret_prior_faulted_o,
    output logic                              ret_prior_all_done_o,

    // --------------------------------------------------- debug / formal port
    input  logic [PKT_ID_W-1:0]               dbg_slot_i,
    output logic                              dbg_pkt_valid_o,
    output logic [2:0]                        dbg_pkt_form_o,
    output logic [1:0]                        dbg_pkt_len_o,
    output logic                              dbg_midval_keep_o,
    output logic [MAX_MEMBERS-1:0]            dbg_m_active_o,
    output logic [MAX_MEMBERS-1:0]            dbg_m_done_o,
    output logic [MAX_MEMBERS-1:0]            dbg_m_fault_o,
    output logic [MAX_MEMBERS-1:0]            dbg_m_retired_o,
    output logic [ROB_IDX_W-1:0]              dbg_m0_rob_idx_o,
    output logic [ROB_IDX_W-1:0]              dbg_m1_rob_idx_o,
    output logic [ROB_IDX_W-1:0]              dbg_m2_rob_idx_o,
    output logic [LQ_ID_W-1:0]                dbg_m0_lq_id_o,
    output logic [SQ_ID_W-1:0]                dbg_m2_sq_id_o,

    // --------------------------------------------------- telemetry counters
    output logic [PKT_ID_W:0]                 o_live_pkts_o,
    output logic [31:0]                       o_pa_cand_ctr_o,
    output logic [31:0]                       o_pb_alloc_ctr_o,
    output logic [31:0]                       o_pb_reject_ctr_o,
    output logic [31:0]                       o_retire_member_ctr_o,
    output logic [31:0]                       o_split_kill_ctr_o,
    output logic [31:0]                       o_trap_ctr_o
);

    // ------------------------------------------------------------- encodings
    localparam logic [2:0] FUSE_NONE              = 3'd0;
    localparam logic [2:0] FUSE_SHIFT_ADD         = 3'd1;
    localparam logic [2:0] FUSE_ALU_CHAIN         = 3'd2;
    localparam logic [2:0] FUSE_AGU_LOAD          = 3'd3;
    localparam logic [2:0] FUSE_LOAD_ALU          = 3'd4;
    localparam logic [2:0] FUSE_ALU_STORE         = 3'd5;
    localparam logic [2:0] FUSE_LOAD_MODIFY_STORE = 3'd6;

    localparam logic [2:0] OPK_OTHER = 3'd0;
    localparam logic [2:0] OPK_SHIFT = 3'd1;
    localparam logic [2:0] OPK_ADD   = 3'd2;
    localparam logic [2:0] OPK_ALU   = 3'd3;
    localparam logic [2:0] OPK_LOAD  = 3'd4;
    localparam logic [2:0] OPK_STORE = 3'd5;

    localparam logic [PKT_GEN_W-1:0] PKT_GEN_ONE = {{(PKT_GEN_W-1){1'b0}}, 1'b1};
    localparam int unsigned ROB_MOD_N = (1 << ROB_IDX_W);

    function automatic logic FusRobIsYounger(
        input logic [ROB_IDX_W-1:0] idx,
        input logic [ROB_IDX_W-1:0] head,
        input logic [ROB_IDX_W:0]   keep
    );
        logic [ROB_IDX_W:0] dist_v;
        if (idx >= head) dist_v = {1'b0, idx} - {1'b0, head};
        else             dist_v = (ROB_MOD_N[ROB_IDX_W:0] - {1'b0, head}) + {1'b0, idx};
        FusRobIsYounger = (dist_v >= keep);
    endfunction

    // --------------------------------------------------- ExecutionPacket table
    logic [PKT_SLOTS-1:0]  pkt_valid_q;
    logic [PKT_GEN_W-1:0]  pkt_gen_q         [0:PKT_SLOTS-1];
    logic [2:0]            pkt_form_q        [0:PKT_SLOTS-1];
    logic [1:0]            pkt_len_q         [0:PKT_SLOTS-1];
    logic [PKT_SLOTS-1:0]  pkt_midval_keep_q;
    logic [PKT_GEN_W-1:0]  next_pkt_gen_q;

    logic [MAX_MEMBERS-1:0] mem_active_q      [0:PKT_SLOTS-1];
    logic [MAX_MEMBERS-1:0] mem_done_q        [0:PKT_SLOTS-1];
    logic [MAX_MEMBERS-1:0] mem_fault_q       [0:PKT_SLOTS-1];
    logic [MAX_MEMBERS-1:0] mem_retired_q     [0:PKT_SLOTS-1];
    logic [MAX_MEMBERS-1:0] mem_is_store_q    [0:PKT_SLOTS-1];
    logic [ROB_IDX_W-1:0]   mem_rob_idx_q     [0:PKT_SLOTS-1][0:MAX_MEMBERS-1];
    logic [ROB_GEN_W-1:0]   mem_rob_gen_q     [0:PKT_SLOTS-1][0:MAX_MEMBERS-1];
    logic [63:0]            mem_pc_q          [0:PKT_SLOTS-1][0:MAX_MEMBERS-1];
    logic [LQ_ID_W-1:0]     mem_lq_id_q       [0:PKT_SLOTS-1][0:MAX_MEMBERS-1];
    logic [SQ_ID_W-1:0]     mem_sq_id_q       [0:PKT_SLOTS-1][0:MAX_MEMBERS-1];
    logic [5:0]             mem_fault_cause_q [0:PKT_SLOTS-1][0:MAX_MEMBERS-1];
    logic [63:0]            mem_result_q      [0:PKT_SLOTS-1][0:MAX_MEMBERS-1];

    logic [31:0]           pa_cand_ctr_q;
    logic [31:0]           pb_alloc_ctr_q;
    logic [31:0]           pb_reject_ctr_q;
    logic [31:0]           retire_member_ctr_q;
    logic [31:0]           split_kill_ctr_q;
    logic [31:0]           trap_ctr_q;

    // --------------------------------------------------- unpacked input slices
    logic [2:0]            pa_opk_c      [0:MAX_MEMBERS-1];
    logic [4:0]            pa_rs1_c      [0:MAX_MEMBERS-1];
    logic [4:0]            pa_rs2_c      [0:MAX_MEMBERS-1];
    logic [4:0]            pa_rd_c       [0:MAX_MEMBERS-1];
    logic [MAX_MEMBERS-1:0] pa_slot_ok_c;
    logic [MAX_MEMBERS-1:0] pa_is_alu_any_c;

    logic [PRF_TAG_W-1:0]  pb_prd_tag_c  [0:MAX_MEMBERS-1];
    logic [PRF_GEN_W-1:0]  pb_prd_gen_c  [0:MAX_MEMBERS-1];
    logic [PRF_TAG_W-1:0]  pb_prs1_tag_c [0:MAX_MEMBERS-1];
    logic [PRF_GEN_W-1:0]  pb_prs1_gen_c [0:MAX_MEMBERS-1];
    logic [PRF_TAG_W-1:0]  pb_prs2_tag_c [0:MAX_MEMBERS-1];
    logic [PRF_GEN_W-1:0]  pb_prs2_gen_c [0:MAX_MEMBERS-1];
    logic [ROB_IDX_W-1:0]  pb_rob_idx_c  [0:MAX_MEMBERS-1];
    logic [ROB_GEN_W-1:0]  pb_rob_gen_c  [0:MAX_MEMBERS-1];
    logic [63:0]           pb_pc_c       [0:MAX_MEMBERS-1];
    logic [LQ_ID_W-1:0]    pb_lq_id_c    [0:MAX_MEMBERS-1];
    logic [SQ_ID_W-1:0]    pb_sq_id_c    [0:MAX_MEMBERS-1];

    // --------------------------------------------------- Pass A & B signals
    logic                  pa_cand_valid_c;
    logic [2:0]            pa_cand_form_c;
    logic [1:0]            pa_cand_len_c;

    logic                  pb_verify_ok_c;
    logic                  pkt_free_found_c;
    logic [PKT_ID_W-1:0]   pkt_free_slot_c;
    logic                  pb_alloc_ok_c;
    logic                  midval_preserved_c;

    // --------------------------------------------------- Retire & Auth signals
    logic                  ret_pkt_valid_c;
    logic                  oldest_found_c;
    logic [1:0]            oldest_m_c;
    logic [MAX_MEMBERS-1:0] instret_inc_c;
    logic                  ret_trap_valid_c;
    logic [1:0]            ret_trap_member_c;
    logic [63:0]           ret_trap_pc_c;
    logic [5:0]            ret_trap_cause_c;
    logic [ROB_IDX_W-1:0]  ret_trap_rob_idx_c;
    logic [ROB_GEN_W-1:0]  ret_trap_rob_gen_c;

    logic                  pkt_fault_any_c;
    logic [1:0]            pkt_fault_oldest_m_c;
    logic [5:0]            pkt_fault_oldest_cause_c;

    logic                  store_found_c;
    logic [1:0]            store_m_c;
    logic                  prior_faulted_c;
    logic                  prior_all_done_c;
    logic                  store_is_rob_head_c;
    logic                  sq_commit_auth_c;
    logic [SQ_ID_W-1:0]    sq_commit_id_c;
    logic                  ret_midval_valid_c;
    logic [63:0]           ret_midval_data_c;
    logic [PKT_ID_W:0]     live_pkts_c;

    // --------------------------------------------------- Pass A (pre-rename)
    always_comb begin : pass_a_match
        logic edge01_rs1_arch;
        logic edge01_rs2_arch;
        logic edge01_arch;
        logic edge12_rs1_arch;
        logic edge12_rs2_arch;
        logic edge12_arch;

        pa_slot_ok_c    = {MAX_MEMBERS{1'b0}};
        pa_is_alu_any_c = {MAX_MEMBERS{1'b0}};
        pa_cand_valid_c = 1'b0;
        pa_cand_form_c  = FUSE_NONE;
        pa_cand_len_c   = 2'd0;

        for (int unsigned m = 0; m < MAX_MEMBERS; m = m + 1) begin
            logic forbidden;
            logic rd_zero_bad;
            pa_opk_c[m] = pa_op_kind_i[m * 3 +: 3];
            pa_rs1_c[m] = pa_arch_rs1_i[m * 5 +: 5];
            pa_rs2_c[m] = pa_arch_rs2_i[m * 5 +: 5];
            pa_rd_c[m]  = pa_arch_rd_i[m * 5 +: 5];

            forbidden = pa_is_mmio_i[m] || pa_is_amo_i[m] || pa_is_csr_i[m] ||
                        pa_is_fence_i[m] || pa_is_branch_i[m] || pa_is_illegal_i[m];

            rd_zero_bad = (pa_opk_c[m] != OPK_STORE) ? (pa_rd_c[m] == 5'd0)
                                                     : (pa_writes_rd_i[m] && (pa_rd_c[m] == 5'd0));

            pa_slot_ok_c[m] = pa_valid_i[m] && !forbidden && !rd_zero_bad &&
                              (pa_opk_c[m] != OPK_OTHER);

            pa_is_alu_any_c[m] = (pa_opk_c[m] == OPK_SHIFT) ||
                                 (pa_opk_c[m] == OPK_ADD) ||
                                 (pa_opk_c[m] == OPK_ALU);
        end

        edge01_rs1_arch = pa_uses_rs1_i[1] && (pa_rs1_c[1] == pa_rd_c[0]);
        edge01_rs2_arch = pa_uses_rs2_i[1] && (pa_rs2_c[1] == pa_rd_c[0]);
        edge01_arch     = pa_slot_ok_c[0] && pa_slot_ok_c[1] &&
                          pa_writes_rd_i[0] && (pa_rd_c[0] != 5'd0) &&
                          (edge01_rs1_arch || edge01_rs2_arch);

        edge12_rs1_arch = pa_uses_rs1_i[2] && (pa_rs1_c[2] == pa_rd_c[1]);
        edge12_rs2_arch = pa_uses_rs2_i[2] && (pa_rs2_c[2] == pa_rd_c[1]);
        edge12_arch     = edge01_arch && pa_slot_ok_c[2] &&
                          pa_writes_rd_i[1] && (pa_rd_c[1] != 5'd0) &&
                          (edge12_rs1_arch || edge12_rs2_arch);

        // 3-member patterns first, then 2-member patterns
        if (edge12_arch &&
            (pa_opk_c[0] == OPK_LOAD) &&
            pa_is_alu_any_c[1] &&
            (pa_opk_c[2] == OPK_STORE) &&
            edge12_rs2_arch) begin
            pa_cand_valid_c = 1'b1;
            pa_cand_form_c  = FUSE_LOAD_MODIFY_STORE;
            pa_cand_len_c   = 2'd3;
        end else if (edge12_arch &&
                     pa_is_alu_any_c[0] && pa_is_alu_any_c[1] && pa_is_alu_any_c[2] &&
                     pa_writes_rd_i[2]) begin
            pa_cand_valid_c = 1'b1;
            pa_cand_form_c  = FUSE_ALU_CHAIN;
            pa_cand_len_c   = 2'd3;
        end else if (edge01_arch &&
                     (pa_opk_c[0] == OPK_SHIFT) &&
                     (pa_opk_c[1] == OPK_ADD) &&
                     pa_writes_rd_i[1]) begin
            pa_cand_valid_c = 1'b1;
            pa_cand_form_c  = FUSE_SHIFT_ADD;
            pa_cand_len_c   = 2'd2;
        end else if (edge01_arch &&
                     (pa_opk_c[0] == OPK_ADD) &&
                     (pa_opk_c[1] == OPK_LOAD) &&
                     edge01_rs1_arch &&
                     pa_writes_rd_i[1]) begin
            pa_cand_valid_c = 1'b1;
            pa_cand_form_c  = FUSE_AGU_LOAD;
            pa_cand_len_c   = 2'd2;
        end else if (edge01_arch &&
                     (pa_opk_c[0] == OPK_LOAD) &&
                     pa_is_alu_any_c[1] &&
                     pa_writes_rd_i[1]) begin
            pa_cand_valid_c = 1'b1;
            pa_cand_form_c  = FUSE_LOAD_ALU;
            pa_cand_len_c   = 2'd2;
        end else if (edge01_arch &&
                     pa_is_alu_any_c[0] &&
                     (pa_opk_c[1] == OPK_STORE)) begin
            pa_cand_valid_c = 1'b1;
            pa_cand_form_c  = FUSE_ALU_STORE;
            pa_cand_len_c   = 2'd2;
        end else if (edge01_arch &&
                     pa_is_alu_any_c[0] &&
                     pa_is_alu_any_c[1] &&
                     pa_writes_rd_i[1]) begin
            pa_cand_valid_c = 1'b1;
            pa_cand_form_c  = FUSE_ALU_CHAIN;
            pa_cand_len_c   = 2'd2;
        end
    end

    // --------------------------------------------------- Pass B (post-rename)
    always_comb begin : pass_b_verify
        logic edge01_phys_ok;
        logic edge12_phys_ok;
        logic rob_distinct_ok;
        logic prd_distinct_ok;
        logic e01_r1_match;
        logic e01_r2_match;
        logic e12_r1_match;
        logic e12_r2_match;

        for (int unsigned m = 0; m < MAX_MEMBERS; m = m + 1) begin
            pb_prd_tag_c[m]  = pb_prd_tag_i[m * PRF_TAG_W +: PRF_TAG_W];
            pb_prd_gen_c[m]  = pb_prd_gen_i[m * PRF_GEN_W +: PRF_GEN_W];
            pb_prs1_tag_c[m] = pb_prs1_tag_i[m * PRF_TAG_W +: PRF_TAG_W];
            pb_prs1_gen_c[m] = pb_prs1_gen_i[m * PRF_GEN_W +: PRF_GEN_W];
            pb_prs2_tag_c[m] = pb_prs2_tag_i[m * PRF_TAG_W +: PRF_TAG_W];
            pb_prs2_gen_c[m] = pb_prs2_gen_i[m * PRF_GEN_W +: PRF_GEN_W];
            pb_rob_idx_c[m]  = pb_rob_idx_i[m * ROB_IDX_W +: ROB_IDX_W];
            pb_rob_gen_c[m]  = pb_rob_gen_i[m * ROB_GEN_W +: ROB_GEN_W];
            pb_pc_c[m]       = pb_pc_i[m * 64 +: 64];
            pb_lq_id_c[m]    = pb_lq_id_i[m * LQ_ID_W +: LQ_ID_W];
            pb_sq_id_c[m]    = pb_sq_id_i[m * SQ_ID_W +: SQ_ID_W];
        end

        e01_r1_match = !(pa_uses_rs1_i[1] && (pa_rs1_c[1] == pa_rd_c[0])) ||
                       ((pb_prs1_tag_c[1] == pb_prd_tag_c[0]) &&
                        (pb_prs1_gen_c[1] == pb_prd_gen_c[0]));
        e01_r2_match = !(pa_uses_rs2_i[1] && (pa_rs2_c[1] == pa_rd_c[0])) ||
                       ((pb_prs2_tag_c[1] == pb_prd_tag_c[0]) &&
                        (pb_prs2_gen_c[1] == pb_prd_gen_c[0]));
        edge01_phys_ok = e01_r1_match && e01_r2_match;

        e12_r1_match = !(pa_uses_rs1_i[2] && (pa_rs1_c[2] == pa_rd_c[1])) ||
                       ((pb_prs1_tag_c[2] == pb_prd_tag_c[1]) &&
                        (pb_prs1_gen_c[2] == pb_prd_gen_c[1]));
        e12_r2_match = !(pa_uses_rs2_i[2] && (pa_rs2_c[2] == pa_rd_c[1])) ||
                       ((pb_prs2_tag_c[2] == pb_prd_tag_c[1]) &&
                        (pb_prs2_gen_c[2] == pb_prd_gen_c[1]));
        edge12_phys_ok = (pa_cand_len_c < 2'd3) || (e12_r1_match && e12_r2_match);

        rob_distinct_ok = (pb_rob_idx_c[0] != pb_rob_idx_c[1]);
        if (pa_cand_len_c >= 2'd3) begin
            rob_distinct_ok = rob_distinct_ok &&
                              (pb_rob_idx_c[2] != pb_rob_idx_c[0]) &&
                              (pb_rob_idx_c[2] != pb_rob_idx_c[1]);
        end

        prd_distinct_ok = 1'b1;
        if (pa_writes_rd_i[0] && pa_writes_rd_i[1] &&
            (pb_prd_tag_c[0] == pb_prd_tag_c[1]) &&
            (pb_prd_gen_c[0] == pb_prd_gen_c[1])) begin
            prd_distinct_ok = 1'b0;
        end
        if ((pa_cand_len_c >= 2'd3) && pa_writes_rd_i[1] && pa_writes_rd_i[2] &&
            (pb_prd_tag_c[1] == pb_prd_tag_c[2]) &&
            (pb_prd_gen_c[1] == pb_prd_gen_c[2])) begin
            prd_distinct_ok = 1'b0;
        end

        pb_verify_ok_c = pa_cand_valid_c &&
                         edge01_phys_ok &&
                         edge12_phys_ok &&
                         rob_distinct_ok &&
                         prd_distinct_ok &&
                         !pb_intervening_waw_i &&
                         !pb_intervening_war_i &&
                         !pb_intervening_br_fence_i &&
                         pb_tile_cap_ok_i;

        pkt_free_found_c = 1'b0;
        pkt_free_slot_c  = {PKT_ID_W{1'b0}};
        live_pkts_c      = {(PKT_ID_W+1){1'b0}};
        for (int unsigned s = 0; s < PKT_SLOTS; s = s + 1) begin
            if (pkt_valid_q[s]) begin
                live_pkts_c = live_pkts_c + {{PKT_ID_W{1'b0}}, 1'b1};
            end else if (!pkt_free_found_c) begin
                pkt_free_found_c = 1'b1;
                pkt_free_slot_c  = PKT_ID_W'(s);
            end
        end

        pb_alloc_ok_c = pb_alloc_req_i && pb_verify_ok_c && pkt_free_found_c && !flush_i;
    end

    // --------------------------------------------------- retire, traps & store auth
    always_comb begin : retire_and_store_auth
        logic m_live;
        logic split_kills_ret_pkt;

        m_live              = 1'b0;
        split_kills_ret_pkt = split_kill_valid_i && pkt_valid_q[split_kill_pkt_id_i] &&
                              (pkt_gen_q[split_kill_pkt_id_i] == split_kill_pkt_gen_i) &&
                              (split_kill_pkt_id_i == ret_pkt_id_i);

        ret_pkt_valid_c          = ret_query_valid_i && pkt_valid_q[ret_pkt_id_i];
        oldest_found_c           = 1'b0;
        oldest_m_c               = 2'd0;
        instret_inc_c            = {MAX_MEMBERS{1'b0}};
        ret_trap_valid_c         = 1'b0;
        ret_trap_member_c        = 2'd0;
        ret_trap_pc_c            = 64'd0;
        ret_trap_cause_c         = 6'd0;
        ret_trap_rob_idx_c       = {ROB_IDX_W{1'b0}};
        ret_trap_rob_gen_c       = {ROB_GEN_W{1'b0}};

        pkt_fault_any_c          = 1'b0;
        pkt_fault_oldest_m_c     = 2'd0;
        pkt_fault_oldest_cause_c = 6'd0;

        store_found_c            = 1'b0;
        store_m_c                = 2'd0;
        prior_faulted_c          = 1'b0;
        prior_all_done_c         = 1'b1;
        store_is_rob_head_c      = 1'b0;
        sq_commit_auth_c         = 1'b0;
        sq_commit_id_c           = {SQ_ID_W{1'b0}};

        ret_midval_valid_c       = 1'b0;
        ret_midval_data_c        = 64'd0;
        midval_preserved_c       = 1'b0;

        if (ret_pkt_valid_c) begin
            for (int unsigned m = 0; m < MAX_MEMBERS; m = m + 1) begin
                m_live = mem_active_q[ret_pkt_id_i][m] && !mem_retired_q[ret_pkt_id_i][m] &&
                         !(split_kills_ret_pkt && (m[1:0] >= split_kill_from_member_i));
                if (m_live && !oldest_found_c) begin
                    oldest_found_c = 1'b1;
                    oldest_m_c     = m[1:0];
                end
                if (m_live && mem_done_q[ret_pkt_id_i][m] && mem_fault_q[ret_pkt_id_i][m] &&
                    !pkt_fault_any_c) begin
                    pkt_fault_any_c          = 1'b1;
                    pkt_fault_oldest_m_c     = m[1:0];
                    pkt_fault_oldest_cause_c = mem_fault_cause_q[ret_pkt_id_i][m];
                end
                if (m_live && mem_is_store_q[ret_pkt_id_i][m] && !store_found_c) begin
                    store_found_c = 1'b1;
                    store_m_c     = m[1:0];
                end
            end

            if (oldest_found_c && mem_done_q[ret_pkt_id_i][oldest_m_c] &&
                ret_rob_is_head_i[oldest_m_c]) begin
                if (mem_fault_q[ret_pkt_id_i][oldest_m_c]) begin
                    ret_trap_valid_c   = 1'b1;
                    ret_trap_member_c  = oldest_m_c;
                    ret_trap_pc_c      = mem_pc_q[ret_pkt_id_i][oldest_m_c];
                    ret_trap_cause_c   = mem_fault_cause_q[ret_pkt_id_i][oldest_m_c];
                    ret_trap_rob_idx_c = mem_rob_idx_q[ret_pkt_id_i][oldest_m_c];
                    ret_trap_rob_gen_c = mem_rob_gen_q[ret_pkt_id_i][oldest_m_c];
                end else begin
                    instret_inc_c[oldest_m_c] = 1'b1;
                end
            end

            if (store_found_c) begin
                store_is_rob_head_c = ret_rob_is_head_i[store_m_c];
                sq_commit_id_c      = mem_sq_id_q[ret_pkt_id_i][store_m_c];
                for (int unsigned k = 0; k < MAX_MEMBERS; k = k + 1) begin
                    if (k[1:0] < store_m_c) begin
                        if (mem_active_q[ret_pkt_id_i][k] && !mem_retired_q[ret_pkt_id_i][k]) begin
                            if (mem_fault_q[ret_pkt_id_i][k]) begin
                                prior_faulted_c = 1'b1;
                            end
                            if (!mem_done_q[ret_pkt_id_i][k]) begin
                                prior_all_done_c = 1'b0;
                            end
                        end
                    end
                end
            end

`ifdef MOSAIC_FUSION_MUTANT_EARLY_STORE
            // Mutant: authorizes store commit before store reaches ROB head
            sq_commit_auth_c = store_found_c &&
                               mem_done_q[ret_pkt_id_i][store_m_c] &&
                               !mem_fault_q[ret_pkt_id_i][store_m_c];
`else
            sq_commit_auth_c = store_found_c &&
                               mem_done_q[ret_pkt_id_i][store_m_c] &&
                               !mem_fault_q[ret_pkt_id_i][store_m_c] &&
                               store_is_rob_head_c &&
                               !prior_faulted_c &&
                               prior_all_done_c;
`endif

`ifndef MOSAIC_FUSION_MUTANT_DROP_MIDVAL
            if (pkt_midval_keep_q[ret_pkt_id_i] && mem_done_q[ret_pkt_id_i][0]) begin
                ret_midval_valid_c = 1'b1;
                ret_midval_data_c  = mem_result_q[ret_pkt_id_i][0];
            end
`endif
        end

`ifdef MOSAIC_FUSION_MUTANT_DROP_MIDVAL
        // Mutant: drops intermediate-value preservation requirement
        midval_preserved_c = 1'b0;
`else
        midval_preserved_c = (ext_consumer_i || irq_boundary_i || debug_step_i) ||
                             (ret_pkt_valid_c && pkt_midval_keep_q[ret_pkt_id_i]);
`endif
    end

    // -------------------------------------------------------- outputs
    assign pa_cand_valid_o           = pa_cand_valid_c;
    assign pa_cand_form_o            = pa_cand_form_c;
    assign pa_cand_len_o             = pa_cand_len_c;

    assign pb_verify_ok_o            = pb_verify_ok_c;
    assign pb_alloc_ok_o             = pb_alloc_ok_c;
    assign pb_alloc_pkt_id_o         = pkt_free_slot_c;
    assign pb_alloc_pkt_gen_o        = next_pkt_gen_q;
    assign midval_preserved_o        = midval_preserved_c;

    assign ret_pkt_valid_o           = ret_pkt_valid_c;
    assign ret_oldest_member_o       = oldest_m_c;
    assign instret_inc_o             = instret_inc_c;
    assign ret_trap_valid_o          = ret_trap_valid_c;
    assign ret_trap_member_o         = ret_trap_member_c;
    assign ret_trap_pc_o             = ret_trap_pc_c;
    assign ret_trap_cause_o          = ret_trap_cause_c;
    assign ret_trap_rob_idx_o        = ret_trap_rob_idx_c;
    assign ret_trap_rob_gen_o        = ret_trap_rob_gen_c;
    assign pkt_fault_any_o           = pkt_fault_any_c;
    assign pkt_fault_oldest_member_o = pkt_fault_oldest_m_c;
    assign pkt_fault_oldest_cause_o  = pkt_fault_oldest_cause_c;
    assign sq_commit_auth_o          = sq_commit_auth_c;
    assign sq_commit_id_o            = sq_commit_id_c;
    assign ret_midval_valid_o        = ret_midval_valid_c;
    assign ret_midval_data_o         = ret_midval_data_c;
    assign ret_store_found_o         = store_found_c;
    assign ret_store_is_rob_head_o   = store_is_rob_head_c;
    assign ret_prior_faulted_o       = prior_faulted_c;
    assign ret_prior_all_done_o      = prior_all_done_c;

`ifdef MOSAIC_FUSION_MUTANT_ATOMIC_UPGRADE
    // Mutant: illegally upgrades non-atomic LOAD_MODIFY_STORE to AMO
    assign is_amo_o = (pa_cand_valid_c && (pa_cand_form_c == FUSE_LOAD_MODIFY_STORE)) ||
                      (ret_pkt_valid_c && (pkt_form_q[ret_pkt_id_i] == FUSE_LOAD_MODIFY_STORE));
`else
    assign is_amo_o = 1'b0;
`endif

    assign dbg_pkt_valid_o           = pkt_valid_q[dbg_slot_i];
    assign dbg_pkt_form_o            = pkt_form_q[dbg_slot_i];
    assign dbg_pkt_len_o             = pkt_len_q[dbg_slot_i];
    assign dbg_midval_keep_o         = pkt_midval_keep_q[dbg_slot_i];
    assign dbg_m_active_o            = mem_active_q[dbg_slot_i];
    assign dbg_m_done_o              = mem_done_q[dbg_slot_i];
    assign dbg_m_fault_o             = mem_fault_q[dbg_slot_i];
    assign dbg_m_retired_o           = mem_retired_q[dbg_slot_i];
    assign dbg_m0_rob_idx_o          = mem_rob_idx_q[dbg_slot_i][0];
    assign dbg_m1_rob_idx_o          = mem_rob_idx_q[dbg_slot_i][1];
    assign dbg_m2_rob_idx_o          = mem_rob_idx_q[dbg_slot_i][2];
    assign dbg_m0_lq_id_o            = mem_lq_id_q[dbg_slot_i][0];
    assign dbg_m2_sq_id_o            = mem_sq_id_q[dbg_slot_i][2];

    assign o_live_pkts_o             = live_pkts_c;
    assign o_pa_cand_ctr_o           = pa_cand_ctr_q;
    assign o_pb_alloc_ctr_o          = pb_alloc_ctr_q;
    assign o_pb_reject_ctr_o         = pb_reject_ctr_q;
    assign o_retire_member_ctr_o     = retire_member_ctr_q;
    assign o_split_kill_ctr_o        = split_kill_ctr_q;
    assign o_trap_ctr_o              = trap_ctr_q;

    // --------------------------------------------------- sequential updates
    always_ff @(posedge clk) begin : state_update
        if (!rst_n) begin
            pkt_valid_q         <= {PKT_SLOTS{1'b0}};
            pkt_midval_keep_q   <= {PKT_SLOTS{1'b0}};
            next_pkt_gen_q      <= PKT_GEN_ONE;
            pa_cand_ctr_q       <= 32'd0;
            pb_alloc_ctr_q      <= 32'd0;
            pb_reject_ctr_q     <= 32'd0;
            retire_member_ctr_q <= 32'd0;
            split_kill_ctr_q    <= 32'd0;
            trap_ctr_q          <= 32'd0;

            for (int unsigned s = 0; s < PKT_SLOTS; s = s + 1) begin
                pkt_gen_q[s]      <= {PKT_GEN_W{1'b0}};
                pkt_form_q[s]     <= FUSE_NONE;
                pkt_len_q[s]      <= 2'd0;
                mem_active_q[s]   <= {MAX_MEMBERS{1'b0}};
                mem_done_q[s]     <= {MAX_MEMBERS{1'b0}};
                mem_fault_q[s]    <= {MAX_MEMBERS{1'b0}};
                mem_retired_q[s]  <= {MAX_MEMBERS{1'b0}};
                mem_is_store_q[s] <= {MAX_MEMBERS{1'b0}};
                for (int unsigned m = 0; m < MAX_MEMBERS; m = m + 1) begin
                    mem_rob_idx_q[s][m]     <= {ROB_IDX_W{1'b0}};
                    mem_rob_gen_q[s][m]     <= {ROB_GEN_W{1'b0}};
                    mem_pc_q[s][m]          <= 64'd0;
                    mem_lq_id_q[s][m]       <= {LQ_ID_W{1'b0}};
                    mem_sq_id_q[s][m]       <= {SQ_ID_W{1'b0}};
                    mem_fault_cause_q[s][m] <= 6'd0;
                    mem_result_q[s][m]      <= 64'd0;
                end
            end
        end else if (flush_i) begin
            pkt_valid_q       <= {PKT_SLOTS{1'b0}};
            pkt_midval_keep_q <= {PKT_SLOTS{1'b0}};
            for (int unsigned s = 0; s < PKT_SLOTS; s = s + 1) begin
                mem_active_q[s] <= {MAX_MEMBERS{1'b0}};
            end
        end else begin
            if (pa_cand_valid_c) begin
                pa_cand_ctr_q <= pa_cand_ctr_q + 32'd1;
            end
            if (pb_alloc_req_i && !pb_verify_ok_c) begin
                pb_reject_ctr_q <= pb_reject_ctr_q + 32'd1;
            end

            // Allocate new ExecutionPacket
            if (pb_alloc_ok_c) begin
                pkt_valid_q[pkt_free_slot_c] <= 1'b1;
                pkt_gen_q[pkt_free_slot_c]   <= next_pkt_gen_q;
                pkt_form_q[pkt_free_slot_c]  <= pa_cand_form_c;
                pkt_len_q[pkt_free_slot_c]   <= pa_cand_len_c;
`ifdef MOSAIC_FUSION_MUTANT_DROP_MIDVAL
                pkt_midval_keep_q[pkt_free_slot_c] <= 1'b0;
`else
                pkt_midval_keep_q[pkt_free_slot_c] <= (ext_consumer_i || irq_boundary_i || debug_step_i);
`endif
                next_pkt_gen_q <= next_pkt_gen_q + PKT_GEN_ONE;
                pb_alloc_ctr_q <= pb_alloc_ctr_q + 32'd1;

                for (int unsigned m = 0; m < MAX_MEMBERS; m = m + 1) begin
                    mem_active_q[pkt_free_slot_c][m]   <= (m[1:0] < pa_cand_len_c);
                    mem_done_q[pkt_free_slot_c][m]     <= 1'b0;
                    mem_fault_q[pkt_free_slot_c][m]    <= 1'b0;
                    mem_retired_q[pkt_free_slot_c][m]  <= 1'b0;
                    mem_is_store_q[pkt_free_slot_c][m] <= (pa_opk_c[m] == OPK_STORE);
`ifdef MOSAIC_FUSION_MUTANT_MERGE_ROB
                    // Mutant: gives member 1 the same ROB index as member 0
                    if (m == 1) begin
                        mem_rob_idx_q[pkt_free_slot_c][m] <= pb_rob_idx_c[0];
                    end else begin
                        mem_rob_idx_q[pkt_free_slot_c][m] <= pb_rob_idx_c[m];
                    end
`else
                    mem_rob_idx_q[pkt_free_slot_c][m] <= pb_rob_idx_c[m];
`endif
                    mem_rob_gen_q[pkt_free_slot_c][m]     <= pb_rob_gen_c[m];
                    mem_pc_q[pkt_free_slot_c][m]          <= pb_pc_c[m];
                    mem_lq_id_q[pkt_free_slot_c][m]       <= pb_lq_id_c[m];
                    mem_sq_id_q[pkt_free_slot_c][m]       <= pb_sq_id_c[m];
                    mem_fault_cause_q[pkt_free_slot_c][m] <= 6'd0;
                    mem_result_q[pkt_free_slot_c][m]      <= 64'd0;
                end
            end

            // Member completion update (generation-checked)
            if (comp_valid_i && pkt_valid_q[comp_pkt_id_i] &&
                (pkt_gen_q[comp_pkt_id_i] == comp_pkt_gen_i) &&
                (comp_member_idx_i < pkt_len_q[comp_pkt_id_i]) &&
                mem_active_q[comp_pkt_id_i][comp_member_idx_i]) begin
                mem_done_q[comp_pkt_id_i][comp_member_idx_i]        <= 1'b1;
                mem_fault_q[comp_pkt_id_i][comp_member_idx_i]       <= comp_fault_i;
                mem_fault_cause_q[comp_pkt_id_i][comp_member_idx_i] <= comp_cause_i;
                mem_result_q[comp_pkt_id_i][comp_member_idx_i]      <= comp_result_i;
`ifndef MOSAIC_FUSION_MUTANT_DROP_MIDVAL
                if (comp_fault_i && (comp_member_idx_i > 2'd0)) begin
                    pkt_midval_keep_q[comp_pkt_id_i] <= 1'b1;
                end
`endif
            end

            // Mid-packet split-kill: kill younger members >= split_kill_from_member_i
            // without squashing older surviving members.
            if (split_kill_valid_i && pkt_valid_q[split_kill_pkt_id_i] &&
                (pkt_gen_q[split_kill_pkt_id_i] == split_kill_pkt_gen_i)) begin
                logic [MAX_MEMBERS-1:0] rem_after_kill;
                rem_after_kill = mem_active_q[split_kill_pkt_id_i];
                split_kill_ctr_q <= split_kill_ctr_q + 32'd1;
                for (int unsigned m = 0; m < MAX_MEMBERS; m = m + 1) begin
                    if (m[1:0] >= split_kill_from_member_i) begin
                        mem_active_q[split_kill_pkt_id_i][m] <= 1'b0;
                        rem_after_kill[m] = 1'b0;
                    end
                end
                if (split_kill_from_member_i > 2'd0) begin
`ifndef MOSAIC_FUSION_MUTANT_DROP_MIDVAL
                    pkt_midval_keep_q[split_kill_pkt_id_i] <= 1'b1;
`endif
                end
                if ((rem_after_kill & ~mem_retired_q[split_kill_pkt_id_i]) == {MAX_MEMBERS{1'b0}}) begin
                    pkt_valid_q[split_kill_pkt_id_i] <= 1'b0;
                end
            end

            // Retirement & oldest-fault trap handling
            if (ret_pkt_valid_c && ret_commit_en_i) begin
                logic [MAX_MEMBERS-1:0] rem_after_ret;
                rem_after_ret = mem_active_q[ret_pkt_id_i];
                if (split_kill_valid_i && pkt_valid_q[split_kill_pkt_id_i] &&
                    (pkt_gen_q[split_kill_pkt_id_i] == split_kill_pkt_gen_i) &&
                    (split_kill_pkt_id_i == ret_pkt_id_i)) begin
                    for (int unsigned m = 0; m < MAX_MEMBERS; m = m + 1) begin
                        if (m[1:0] >= split_kill_from_member_i) begin
                            rem_after_ret[m] = 1'b0;
                        end
                    end
                end

                if (ret_trap_valid_c) begin
                    trap_ctr_q <= trap_ctr_q + 32'd1;
                    for (int unsigned m = 0; m < MAX_MEMBERS; m = m + 1) begin
                        if (m[1:0] >= ret_trap_member_c) begin
                            mem_active_q[ret_pkt_id_i][m] <= 1'b0;
                            rem_after_ret[m] = 1'b0;
                        end
                    end
                    if ((rem_after_ret & ~mem_retired_q[ret_pkt_id_i]) == {MAX_MEMBERS{1'b0}}) begin
                        pkt_valid_q[ret_pkt_id_i] <= 1'b0;
                    end
                end else if (|instret_inc_c) begin
                    retire_member_ctr_q <= retire_member_ctr_q + 32'd1;
                    for (int unsigned m = 0; m < MAX_MEMBERS; m = m + 1) begin
                        if (instret_inc_c[m]) begin
                            mem_retired_q[ret_pkt_id_i][m] <= 1'b1;
                            mem_active_q[ret_pkt_id_i][m]  <= 1'b0;
                            rem_after_ret[m] = 1'b0;
                        end
                    end
                    if ((rem_after_ret & ~mem_retired_q[ret_pkt_id_i]) == {MAX_MEMBERS{1'b0}}) begin
                        pkt_valid_q[ret_pkt_id_i] <= 1'b0;
                    end
                end
            end

            // Registered younger-only selective partial flush (Wave 10D-4)
            if (pflush_valid_i) begin
                for (int unsigned s = 0; s < PKT_SLOTS; s = s + 1) begin
                    if (pkt_valid_q[s]) begin
                        logic [MAX_MEMBERS-1:0] rem_after_pf;
                        rem_after_pf = mem_active_q[s];
                        for (int unsigned m = 0; m < MAX_MEMBERS; m = m + 1) begin
                            if (mem_active_q[s][m] &&
                                FusRobIsYounger(mem_rob_idx_q[s][m], pflush_head_i, pflush_keep_i)) begin
                                mem_active_q[s][m] <= 1'b0;
                                rem_after_pf[m] = 1'b0;
                            end
                        end
                        if ((rem_after_pf & ~mem_retired_q[s]) == {MAX_MEMBERS{1'b0}}) begin
                            pkt_valid_q[s] <= 1'b0;
                        end
                    end
                end
            end
        end
    end

endmodule : mosaic_dataflow_fusion

`resetall
`default_nettype wire
