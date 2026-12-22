// SPDX-License-Identifier: Apache-2.0
// MosaicRV -- MP-01 + MP-05: Non-blocking Memory Preview Pipeline (MPP) Gate
// & PC-indexed Memory Intent Cache (MIC).
//
// Properties enforced:
//   * Strictly non-blocking predecode tap: never stalls fetch (drops with reason
//     and increments drop_ctr_o when queue/budget/gate rejects).
//   * Supports RV64 (32-bit) and RVC (16-bit) load/store decoding; rejects
//     illegal, partial, and faulted fetches.
//   * 32-entry PC-indexed Memory Intent Cache tagged by
//     {hart_id, sec_domain, sec_gen, asid_gen, code_gen, pc, insn_bits, insn_len}.
//     Context invalidations (fence_i_i, sfence_vma_i, sec_domain_chg_i) advance
//     generations so stale entries never hit.
//   * Read-only TLB-hit-only permission/PMA/PMP gate: requires ALL of
//     !spec_off_i, va_canon, !cross_page, tlb_probe_hit_i, tlb_probe_perm_ok_i,
//     tlb_probe_a_ok_i, pma_cacheable_idempotent_i, pmp_read_ok_i, !is_mmio_i,
//     !is_amo_i. Never launches PTW or updates A/D bits.
//   * Emits MP-05 advisory pre-rename fusion hints (fusion_hint_valid_o,
//     fusion_sig_o, occ_id_o) for eligible non-MMIO, non-AMO load/store ops.
//
// Active negative-control mutants (none defined in normal builds):
//   - MOSAIC_MPP_MUTANT_ALLOW_MMIO
//   - MOSAIC_MPP_MUTANT_LAUNCH_PTW
//   - MOSAIC_MPP_MUTANT_IGNORE_PERM

`default_nettype none

module mosaic_mpp_gate (
    input  logic        clk_i,
    input  logic        rst_i,

    // Control & context
    input  logic        spec_off_i,
    input  logic [1:0]  hart_id_i,
    input  logic [3:0]  sec_domain_i,
    input  logic [1:0]  min_conf_i,
    input  logic        preview_queue_ready_i,
    input  logic [7:0]  preview_budget_i,
    input  logic        fence_i_i,
    input  logic        sfence_vma_i,
    input  logic        sec_domain_chg_i,
    input  logic        redirect_i,
    // Optional security-domain isolation (Wave 10D-4, default-off)
    input  logic        sec_ctx_flush_i = 1'b0,
    input  logic [31:0] sec_dom_tag_i   = 32'd0,

    // Non-blocking fetch/predecode tap
    input  logic        fetch_valid_i,
    input  logic        fetch_fault_i,
    input  logic        fetch_partial_i,
    input  logic        fetch_illegal_i,
    input  logic [63:0] fetch_pc_i,
    input  logic [31:0] fetch_insn_i,
    input  logic        fetch_is_rvc_i,
    input  logic        fetch_pred_va_valid_i,
    input  logic [63:0] fetch_pred_va_i,
    input  logic [2:0]  fetch_fusion_sig_i,
    input  logic [1:0]  fetch_target_tile_i,

    // Read-only TLB / PMA / PMP / attribute probe inputs
    input  logic        cross_page_i,
    input  logic        tlb_probe_hit_i,
    input  logic        tlb_probe_perm_ok_i,
    input  logic        tlb_probe_a_ok_i,
    input  logic [43:0] tlb_probe_ppn_i,
    input  logic        pma_cacheable_idempotent_i,
    input  logic        pmp_read_ok_i,
    input  logic        is_mmio_i,
    input  logic        is_amo_i,

    // Validated demand load/store training input (never preview-trained)
    input  logic        train_valid_i,
    input  logic [1:0]  train_hart_id_i,
    input  logic [3:0]  train_sec_domain_i,
    input  logic [63:0] train_pc_i,
    input  logic [31:0] train_insn_i,
    input  logic        train_is_rvc_i,
    input  logic [63:0] train_va_i,
    input  logic [1:0]  train_target_tile_i,
    input  logic [2:0]  train_fusion_sig_i,

    // Gated preview request output
    output logic        preview_req_valid_o,
    output logic [63:0] preview_req_va_o,
    output logic [63:0] preview_req_pa_o,
    output logic [1:0]  preview_req_size_o,
    output logic        preview_req_is_store_o,
    output logic [15:0] preview_req_occ_id_o,
    output logic [1:0]  preview_req_target_tile_o,

    // Security invariants: must stay strictly 0
    output logic        ptw_trigger_o,
    output logic        ad_update_o,

    // MP-05 pre-rename advisory fusion hint
    output logic        fusion_hint_valid_o,
    output logic [2:0]  fusion_sig_o,
    output logic [15:0] occ_id_o,

    // Drop reporting & telemetry
    output logic        drop_valid_o,
    output logic [3:0]  drop_reason_o,
    output logic        mic_hit_o,
    output logic [1:0]  mic_conf_o,
    output logic [15:0] asid_gen_o,
    output logic [15:0] code_gen_o,
    output logic [15:0] sec_gen_o,
    output logic [31:0] drop_ctr_o,
    output logic [31:0] accept_ctr_o,
    output logic [31:0] mic_hit_ctr_o,
    output logic [31:0] mic_miss_ctr_o
);

    localparam int unsigned ENTRIES = 32;
    localparam int unsigned IDX_W   = 5;

    // Explicit drop reason codes
    localparam logic [3:0] DROP_NONE      = 4'd0;
    localparam logic [3:0] DROP_BAD_FETCH = 4'd1;
    localparam logic [3:0] DROP_SPEC_OFF  = 4'd2;
    localparam logic [3:0] DROP_QUEUE_BGT = 4'd3;
    localparam logic [3:0] DROP_NO_PRED   = 4'd4;
    localparam logic [3:0] DROP_NONCANON  = 4'd5;
    localparam logic [3:0] DROP_CROSS_PG  = 4'd6;
    localparam logic [3:0] DROP_TLB_MISS  = 4'd7;
    localparam logic [3:0] DROP_TLB_PERM  = 4'd8;
    localparam logic [3:0] DROP_PMA       = 4'd9;
    localparam logic [3:0] DROP_PMP       = 4'd10;
    localparam logic [3:0] DROP_MMIO_AMO  = 4'd11;
    localparam logic [3:0] DROP_CTX_INV   = 4'd12;

    // MP-05 fusion signatures
    localparam logic [2:0] FSIG_NONE      = 3'd0;
    localparam logic [2:0] FSIG_ADDI_LOAD = 3'd1;
    localparam logic [2:0] FSIG_LOAD_ALU  = 3'd2;
    localparam logic [2:0] FSIG_ALU_STORE = 3'd3;
    localparam logic [2:0] FSIG_MEM_PAIR  = 3'd4;

`ifdef MOSAIC_MPP_MUTANT_ALLOW_MMIO
    localparam logic MUT_ALLOW_MMIO = 1'b1;
`else
    localparam logic MUT_ALLOW_MMIO = 1'b0;
`endif

`ifdef MOSAIC_MPP_MUTANT_LAUNCH_PTW
    localparam logic MUT_LAUNCH_PTW = 1'b1;
`else
    localparam logic MUT_LAUNCH_PTW = 1'b0;
`endif

`ifdef MOSAIC_MPP_MUTANT_IGNORE_PERM
    localparam logic MUT_IGNORE_PERM = 1'b1;
`else
    localparam logic MUT_IGNORE_PERM = 1'b0;
`endif

`ifdef MOSAIC_QMAP_MUTANT_CROSS_DOM
    localparam logic MUT_CROSS_DOM = 1'b1;
`else
    localparam logic MUT_CROSS_DOM = 1'b0;
`endif

    // RV64 / RVC load-store predecoder (zero latches, pure combinational)
    // Packed encoding [17:0]:
    //   [17]    legal
    //   [16]    is_mem
    //   [15]    is_store
    //   [14]    is_amo
    //   [13]    is_addi
    //   [12]    is_alu
    //   [11:10] size
    //   [9:5]   rd
    //   [4:0]   rs1
    function automatic logic [17:0] decode_insn(
        input logic [19:0] insn,
        input logic        is_rvc
    );
        logic        legal;
        logic        is_mem;
        logic        is_store;
        logic        is_amo;
        logic        is_addi;
        logic        is_alu;
        logic [1:0]  size;
        logic [4:0]  rd;
        logic [4:0]  rs1;
        logic [15:0] c;
        logic [2:0]  cf3;
        logic [6:0]  op;
        logic [2:0]  f3;
        legal    = 1'b0;
        is_mem   = 1'b0;
        is_store = 1'b0;
        is_amo   = 1'b0;
        is_addi  = 1'b0;
        is_alu   = 1'b0;
        size     = 2'd0;
        rd       = 5'd0;
        rs1      = 5'd0;
        c        = insn[15:0];
        cf3      = c[15:13];
        op       = insn[6:0];
        f3       = insn[14:12];

        if (is_rvc) begin
            if ((c[1:0] == 2'b11) || (c == 16'h0000)) begin
                legal = 1'b0;
            end else begin
                legal = 1'b1;
                case (c[1:0])
                    2'b00: begin
                        case (cf3)
                            3'b000: begin  // c.addi4spn
                                legal   = (c[12:5] != 8'd0);
                                is_addi = legal;
                                is_alu  = legal;
                                rd      = {2'b01, c[4:2]};
                                rs1     = 5'd2;
                            end
                            3'b001: begin  // c.fld
                                is_mem = 1'b1;
                                size   = 2'd3;
                                rd     = {2'b01, c[4:2]};
                                rs1    = {2'b01, c[9:7]};
                            end
                            3'b010: begin  // c.lw
                                is_mem = 1'b1;
                                size   = 2'd2;
                                rd     = {2'b01, c[4:2]};
                                rs1    = {2'b01, c[9:7]};
                            end
                            3'b011: begin  // c.ld
                                is_mem = 1'b1;
                                size   = 2'd3;
                                rd     = {2'b01, c[4:2]};
                                rs1    = {2'b01, c[9:7]};
                            end
                            3'b100: begin  // reserved
                                legal = 1'b0;
                            end
                            3'b101: begin  // c.fsd
                                is_mem   = 1'b1;
                                is_store = 1'b1;
                                size     = 2'd3;
                                rs1      = {2'b01, c[9:7]};
                            end
                            3'b110: begin  // c.sw
                                is_mem   = 1'b1;
                                is_store = 1'b1;
                                size     = 2'd2;
                                rs1      = {2'b01, c[9:7]};
                            end
                            default: begin  // 3'b111: c.sd
                                is_mem   = 1'b1;
                                is_store = 1'b1;
                                size     = 2'd3;
                                rs1      = {2'b01, c[9:7]};
                            end
                        endcase
                    end
                    2'b01: begin
                        rd  = c[11:7];
                        rs1 = c[11:7];
                        case (cf3)
                            3'b000: begin  // c.nop / c.addi
                                is_addi = 1'b1;
                                is_alu  = 1'b1;
                            end
                            3'b001: begin  // c.addiw
                                legal  = (c[11:7] != 5'd0);
                                is_alu = legal;
                            end
                            3'b010: begin  // c.li
                                is_alu = 1'b1;
                            end
                            3'b011: begin  // c.addi16sp / c.lui
                                legal   = (c[12] || (c[6:2] != 5'd0));
                                is_addi = legal && (c[11:7] == 5'd2);
                                is_alu  = legal;
                            end
                            3'b100: begin
                                rd  = {2'b01, c[9:7]};
                                rs1 = {2'b01, c[9:7]};
                                if ((c[11:10] == 2'b11) && c[12] && c[6]) begin
                                    legal = 1'b0;
                                end else begin
                                    is_alu = 1'b1;
                                end
                            end
                            default: begin
                                is_alu = 1'b0;
                            end
                        endcase
                    end
                    2'b10: begin
                        case (cf3)
                            3'b000: begin  // c.slli
                                is_alu = 1'b1;
                                rd     = c[11:7];
                                rs1    = c[11:7];
                            end
                            3'b001: begin  // c.fldsp
                                is_mem = 1'b1;
                                size   = 2'd3;
                                rd     = c[11:7];
                                rs1    = 5'd2;
                            end
                            3'b010: begin  // c.lwsp (rd==0 reserved)
                                legal  = (c[11:7] != 5'd0);
                                is_mem = legal;
                                size   = 2'd2;
                                rd     = c[11:7];
                                rs1    = 5'd2;
                            end
                            3'b011: begin  // c.ldsp (rd==0 reserved)
                                legal  = (c[11:7] != 5'd0);
                                is_mem = legal;
                                size   = 2'd3;
                                rd     = c[11:7];
                                rs1    = 5'd2;
                            end
                            3'b100: begin
                                if (!c[12] && (c[6:2] == 5'd0) && (c[11:7] == 5'd0)) begin
                                    legal = 1'b0;  // reserved c.jr x0
                                end else if (c[6:2] != 5'd0) begin
                                    is_alu = 1'b1;
                                    rd     = c[11:7];
                                    rs1    = c[11:7];
                                end
                            end
                            3'b101: begin  // c.fsdsp
                                is_mem   = 1'b1;
                                is_store = 1'b1;
                                size     = 2'd3;
                                rs1      = 5'd2;
                            end
                            3'b110: begin  // c.swsp
                                is_mem   = 1'b1;
                                is_store = 1'b1;
                                size     = 2'd2;
                                rs1      = 5'd2;
                            end
                            default: begin  // 3'b111: c.sdsp
                                is_mem   = 1'b1;
                                is_store = 1'b1;
                                size     = 2'd3;
                                rs1      = 5'd2;
                            end
                        endcase
                    end
                    default: legal = 1'b0;
                endcase
            end
        end else begin
            if ((op[1:0] != 2'b11) || (op[4:2] == 3'b111)) begin
                legal = 1'b0;
            end else begin
                legal = 1'b1;
                rd    = insn[11:7];
                rs1   = insn[19:15];
                case (op)
                    7'b0000011: begin  // OP_LOAD
                        case (f3)
                            3'b000, 3'b100: begin is_mem = 1'b1; size = 2'd0; end
                            3'b001, 3'b101: begin is_mem = 1'b1; size = 2'd1; end
                            3'b010, 3'b110: begin is_mem = 1'b1; size = 2'd2; end
                            3'b011:         begin is_mem = 1'b1; size = 2'd3; end
                            default:        legal = 1'b0;
                        endcase
                    end
                    7'b0100011: begin  // OP_STORE
                        is_store = 1'b1;
                        case (f3)
                            3'b000: begin is_mem = 1'b1; size = 2'd0; end
                            3'b001: begin is_mem = 1'b1; size = 2'd1; end
                            3'b010: begin is_mem = 1'b1; size = 2'd2; end
                            3'b011: begin is_mem = 1'b1; size = 2'd3; end
                            default: legal = 1'b0;
                        endcase
                    end
                    7'b0000111: begin  // OP_LOAD_FP
                        case (f3)
                            3'b001: begin is_mem = 1'b1; size = 2'd1; end
                            3'b010: begin is_mem = 1'b1; size = 2'd2; end
                            3'b011: begin is_mem = 1'b1; size = 2'd3; end
                            default: legal = 1'b0;
                        endcase
                    end
                    7'b0100111: begin  // OP_STORE_FP
                        is_store = 1'b1;
                        case (f3)
                            3'b001: begin is_mem = 1'b1; size = 2'd1; end
                            3'b010: begin is_mem = 1'b1; size = 2'd2; end
                            3'b011: begin is_mem = 1'b1; size = 2'd3; end
                            default: legal = 1'b0;
                        endcase
                    end
                    7'b0101111: begin  // OP_AMO
                        is_mem = 1'b1;
                        is_amo = 1'b1;
                        size   = (f3 == 3'b011) ? 2'd3 : 2'd2;
                    end
                    7'b0010011: begin  // OP_IMM
                        is_alu  = 1'b1;
                        is_addi = (f3 == 3'b000);
                    end
                    7'b0110011, 7'b0011011, 7'b0111011: begin
                        is_alu = 1'b1;
                    end
                    default: begin
                        is_alu = 1'b0;
                    end
                endcase
            end
        end
        decode_insn = {legal, is_mem, is_store, is_amo, is_addi, is_alu, size, rd, rs1};
    endfunction

    // Generation state
    logic [15:0] asid_gen_q;
    logic [15:0] code_gen_q;
    logic [15:0] sec_gen_q;

    // 32-entry PC-indexed Memory Intent Cache
    logic [ENTRIES-1:0] mic_valid_q;
    logic [1:0]         mic_hart_q       [0:ENTRIES-1];
    logic [3:0]         mic_sec_dom_q    [0:ENTRIES-1];
    logic [31:0]        mic_sec_tag_q    [0:ENTRIES-1];
    logic [15:0]        mic_sec_gen_q    [0:ENTRIES-1];
    logic [15:0]        mic_asid_gen_q   [0:ENTRIES-1];
    logic [15:0]        mic_code_gen_q   [0:ENTRIES-1];
    logic [63:0]        mic_pc_q         [0:ENTRIES-1];
    logic [31:0]        mic_insn_bits_q  [0:ENTRIES-1];
    logic               mic_insn_len_q   [0:ENTRIES-1];
    logic               mic_is_store_q   [0:ENTRIES-1];
    logic [1:0]         mic_size_q       [0:ENTRIES-1];
    logic [63:0]        mic_last_va_q    [0:ENTRIES-1];
    logic [31:0]        mic_stride_q     [0:ENTRIES-1];
    logic [1:0]         mic_conf_q       [0:ENTRIES-1];
    logic [2:0]         mic_fusion_sig_q [0:ENTRIES-1];
    logic [1:0]         mic_tile_q       [0:ENTRIES-1];

    // Pre-rename previous-op window for MP-05 advisory fusion detection
    logic        prev_valid_q;
    logic        prev_is_addi_q;
    logic        prev_is_load_q;
    logic        prev_is_alu_q;
    logic [4:0]  prev_rd_q;
    logic [15:0] occ_ctr_q;

    // Telemetry counters
    logic [31:0] drop_ctr_q;
    logic [31:0] accept_ctr_q;
    logic [31:0] mic_hit_ctr_q;
    logic [31:0] mic_miss_ctr_q;

    // Decode current fetch and training instructions
    logic [17:0] fetch_vec_c;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [17:0] train_vec_c;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        f_legal_c, f_is_mem_c, f_is_store_c, f_is_amo_c, f_is_addi_c, f_is_alu_c;
    logic [1:0]  f_size_c;
    logic [4:0]  f_rd_c, f_rs1_c;
    logic        t_legal_c, t_is_mem_c, t_is_store_c, t_is_amo_c;
    logic [1:0]  t_size_c;

    logic [31:0] fetch_norm_insn_c;
    logic [31:0] train_norm_insn_c;

    assign fetch_norm_insn_c = fetch_is_rvc_i ? {16'd0, fetch_insn_i[15:0]} : fetch_insn_i;
    assign train_norm_insn_c = train_is_rvc_i ? {16'd0, train_insn_i[15:0]} : train_insn_i;

    always_comb begin : decode_comb
        fetch_vec_c = decode_insn(fetch_norm_insn_c[19:0], fetch_is_rvc_i);
        train_vec_c = decode_insn(train_norm_insn_c[19:0], train_is_rvc_i);
        f_legal_c    = fetch_vec_c[17];
        f_is_mem_c   = fetch_vec_c[16];
        f_is_store_c = fetch_vec_c[15];
        f_is_amo_c   = fetch_vec_c[14];
        f_is_addi_c  = fetch_vec_c[13];
        f_is_alu_c   = fetch_vec_c[12];
        f_size_c     = fetch_vec_c[11:10];
        f_rd_c       = fetch_vec_c[9:5];
        f_rs1_c      = fetch_vec_c[4:0];
        t_legal_c    = train_vec_c[17];
        t_is_mem_c   = train_vec_c[16];
        t_is_store_c = train_vec_c[15];
        t_is_amo_c   = train_vec_c[14];
        t_size_c     = train_vec_c[11:10];
    end

    // MIC lookup
    logic [IDX_W-1:0] mic_idx_c;
    logic             ctx_inv_any_c;
    logic             mic_tag_match_c;
    logic             mic_hit_c;
    logic [63:0]      mic_pred_va_c;

    assign mic_idx_c     = fetch_pc_i[IDX_W:1];
    assign ctx_inv_any_c = fence_i_i || sfence_vma_i || sec_domain_chg_i ||
                           (!MUT_CROSS_DOM && sec_ctx_flush_i);

    always_comb begin : mic_lookup_comb
        mic_tag_match_c = 1'b0;
        mic_hit_c       = 1'b0;
        mic_pred_va_c   = 64'd0;

        if (mic_valid_q[mic_idx_c] && !ctx_inv_any_c) begin
            mic_tag_match_c = (mic_hart_q[mic_idx_c]      == hart_id_i) &&
                              (mic_sec_dom_q[mic_idx_c]   == sec_domain_i) &&
                              (MUT_CROSS_DOM || (mic_sec_tag_q[mic_idx_c] == sec_dom_tag_i)) &&
                              (mic_sec_gen_q[mic_idx_c]   == sec_gen_q) &&
                              (mic_asid_gen_q[mic_idx_c]  == asid_gen_q) &&
                              (mic_code_gen_q[mic_idx_c]  == code_gen_q) &&
                              (mic_pc_q[mic_idx_c]        == fetch_pc_i) &&
                              (mic_insn_bits_q[mic_idx_c] == fetch_norm_insn_c) &&
                              (mic_insn_len_q[mic_idx_c]  == fetch_is_rvc_i) &&
                              (mic_is_store_q[mic_idx_c]  == f_is_store_c) &&
                              (mic_size_q[mic_idx_c]      == f_size_c);
        end
        mic_hit_c     = fetch_valid_i && !fetch_fault_i && !fetch_partial_i && !fetch_illegal_i &&
                        f_legal_c && f_is_mem_c && !f_is_amo_c &&
                        mic_tag_match_c;
        mic_pred_va_c = mic_last_va_q[mic_idx_c] +
                        {{32{mic_stride_q[mic_idx_c][31]}}, mic_stride_q[mic_idx_c]};
    end

    // Gate evaluation
    logic        fetch_bad_c;
    logic        eff_is_amo_c;
    logic        have_pred_va_c;
    logic [63:0] cand_va_c;
    logic        va_canon_c;
    logic [12:0] byte_len_c;
    logic        eff_cross_page_c;
    logic        gate_perm_ok_c;
    logic        gate_mmio_ok_c;
    logic        gate_all_ok_c;
    logic        consider_preview_c;
    logic [3:0]  drop_reason_c;
    logic        drop_valid_c;
    logic [2:0]  auto_fsig_c;
    logic [2:0]  eff_fsig_c;

    always_comb begin : gate_eval_comb
        fetch_bad_c        = fetch_fault_i || fetch_partial_i || fetch_illegal_i || !f_legal_c;
        eff_is_amo_c       = is_amo_i || f_is_amo_c;
        have_pred_va_c     = 1'b0;
        cand_va_c          = 64'd0;
        va_canon_c         = 1'b0;
        byte_len_c         = 13'd1;
        eff_cross_page_c   = 1'b0;
        gate_perm_ok_c     = 1'b0;
        gate_mmio_ok_c     = 1'b0;
        gate_all_ok_c      = 1'b0;
        consider_preview_c = 1'b0;
        drop_reason_c      = DROP_NONE;
        drop_valid_c       = 1'b0;
        auto_fsig_c        = FSIG_NONE;
        eff_fsig_c         = FSIG_NONE;

        if (mic_hit_c && (mic_conf_q[mic_idx_c] >= min_conf_i)) begin
            have_pred_va_c = 1'b1;
            cand_va_c      = mic_pred_va_c;
        end else if (fetch_pred_va_valid_i) begin
            have_pred_va_c = 1'b1;
            cand_va_c      = fetch_pred_va_i;
        end

        va_canon_c = (cand_va_c[63:39] == {25{cand_va_c[38]}});
        case (f_size_c)
            2'd0: byte_len_c = 13'd1;
            2'd1: byte_len_c = 13'd2;
            2'd2: byte_len_c = 13'd4;
            default: byte_len_c = 13'd8;
        endcase
        eff_cross_page_c = cross_page_i || (({1'b0, cand_va_c[11:0]} + byte_len_c) > 13'd4096);

        gate_perm_ok_c = MUT_IGNORE_PERM ? 1'b1
                                         : (tlb_probe_perm_ok_i && tlb_probe_a_ok_i && pmp_read_ok_i);
        gate_mmio_ok_c = MUT_ALLOW_MMIO  ? 1'b1
                                         : (!is_mmio_i);

        consider_preview_c = fetch_valid_i && (fetch_bad_c || f_is_mem_c || is_mmio_i || is_amo_i);

        if (consider_preview_c) begin
            if (fetch_bad_c) begin
                drop_reason_c = DROP_BAD_FETCH;
            end else if (spec_off_i) begin
                drop_reason_c = DROP_SPEC_OFF;
            end else if (ctx_inv_any_c) begin
                drop_reason_c = DROP_CTX_INV;
            end else if (eff_is_amo_c || !gate_mmio_ok_c) begin
                drop_reason_c = DROP_MMIO_AMO;
            end else if (!preview_queue_ready_i || (preview_budget_i == 8'd0)) begin
                drop_reason_c = DROP_QUEUE_BGT;
            end else if (!have_pred_va_c) begin
                drop_reason_c = DROP_NO_PRED;
            end else if (!va_canon_c) begin
                drop_reason_c = DROP_NONCANON;
            end else if (eff_cross_page_c) begin
                drop_reason_c = DROP_CROSS_PG;
            end else if (!tlb_probe_hit_i) begin
                drop_reason_c = DROP_TLB_MISS;
            end else if (!gate_perm_ok_c) begin
                if (!pmp_read_ok_i && !MUT_IGNORE_PERM) begin
                    drop_reason_c = DROP_PMP;
                end else begin
                    drop_reason_c = DROP_TLB_PERM;
                end
            end else if (!pma_cacheable_idempotent_i) begin
                drop_reason_c = DROP_PMA;
            end else begin
                gate_all_ok_c = 1'b1;
            end
            drop_valid_c = !gate_all_ok_c;
        end

        // MP-05 pre-rename advisory fusion signature detection
        if (prev_valid_q && !redirect_i && !ctx_inv_any_c) begin
            if (f_is_mem_c && !f_is_store_c && prev_is_addi_q &&
                (prev_rd_q != 5'd0) && (prev_rd_q == f_rs1_c)) begin
                auto_fsig_c = FSIG_ADDI_LOAD;
            end else if (f_is_alu_c && prev_is_load_q &&
                         (prev_rd_q != 5'd0) && (prev_rd_q == f_rs1_c)) begin
                auto_fsig_c = FSIG_LOAD_ALU;
            end else if (f_is_mem_c && f_is_store_c && prev_is_alu_q) begin
                auto_fsig_c = FSIG_ALU_STORE;
            end else if (f_is_mem_c && !f_is_store_c && prev_is_load_q) begin
                auto_fsig_c = FSIG_MEM_PAIR;
            end
        end

        if (mic_hit_c && (mic_fusion_sig_q[mic_idx_c] != FSIG_NONE)) begin
            eff_fsig_c = mic_fusion_sig_q[mic_idx_c];
        end else if (fetch_fusion_sig_i != FSIG_NONE) begin
            eff_fsig_c = fetch_fusion_sig_i;
        end else begin
            eff_fsig_c = auto_fsig_c;
        end
    end

    assign preview_req_valid_o       = gate_all_ok_c;
    assign preview_req_va_o          = gate_all_ok_c ? cand_va_c : 64'd0;
    assign preview_req_pa_o          = gate_all_ok_c ? {8'd0, tlb_probe_ppn_i, cand_va_c[11:0]} : 64'd0;
    assign preview_req_size_o        = gate_all_ok_c ? f_size_c : 2'd0;
    assign preview_req_is_store_o    = gate_all_ok_c ? f_is_store_c : 1'b0;
    assign preview_req_occ_id_o      = occ_ctr_q;
    assign preview_req_target_tile_o = mic_hit_c ? mic_tile_q[mic_idx_c] : fetch_target_tile_i;

    assign drop_valid_o  = drop_valid_c;
    assign drop_reason_o = drop_reason_c;
    assign mic_hit_o     = mic_hit_c;
    assign mic_conf_o    = mic_hit_c ? mic_conf_q[mic_idx_c] : 2'd0;
    assign asid_gen_o    = asid_gen_q;
    assign code_gen_o    = code_gen_q;
    assign sec_gen_o     = sec_gen_q;
    assign drop_ctr_o    = drop_ctr_q;
    assign accept_ctr_o  = accept_ctr_q;
    assign mic_hit_ctr_o = mic_hit_ctr_q;
    assign mic_miss_ctr_o= mic_miss_ctr_q;

    // MP-05 fusion hint: never emitted for bad fetch, spec_off, MMIO, AMO, or ctx_inv
    assign fusion_hint_valid_o = fetch_valid_i && !fetch_bad_c && !spec_off_i && !ctx_inv_any_c &&
                                 !eff_is_amo_c && !is_mmio_i &&
                                 (eff_fsig_c != FSIG_NONE) &&
                                 (f_is_mem_c || (eff_fsig_c == FSIG_LOAD_ALU));
    assign fusion_sig_o        = fusion_hint_valid_o ? eff_fsig_c : FSIG_NONE;
    assign occ_id_o            = occ_ctr_q;

    // Security guarantee: NEVER trigger PTW or update A/D bits
    assign ptw_trigger_o = MUT_LAUNCH_PTW && fetch_valid_i && !fetch_bad_c && f_is_mem_c &&
                           !spec_off_i && !eff_is_amo_c && gate_mmio_ok_c &&
                           have_pred_va_c && va_canon_c && !eff_cross_page_c && !tlb_probe_hit_i;
    assign ad_update_o   = MUT_LAUNCH_PTW && fetch_valid_i && !fetch_bad_c && f_is_mem_c &&
                           !spec_off_i && !eff_is_amo_c && gate_mmio_ok_c &&
                           have_pred_va_c && va_canon_c && !eff_cross_page_c &&
                           tlb_probe_hit_i && !tlb_probe_a_ok_i;

    // Training index and tag check
    logic [IDX_W-1:0] tr_idx_c;
    logic             tr_eligible_c;
    logic             tr_tag_match_c;
    logic signed [63:0] tr_diff64_c;
    logic [31:0]        tr_stride32_c;
    logic               tr_stride_fits_c;

    assign tr_idx_c = train_pc_i[IDX_W:1];

    always_comb begin : train_eval_comb
        tr_eligible_c = train_valid_i && t_legal_c && t_is_mem_c &&
                        !t_is_amo_c && !ctx_inv_any_c;
        tr_tag_match_c = mic_valid_q[tr_idx_c] &&
                         (mic_hart_q[tr_idx_c]      == train_hart_id_i) &&
                         (mic_sec_dom_q[tr_idx_c]   == train_sec_domain_i) &&
                         (MUT_CROSS_DOM || (mic_sec_tag_q[tr_idx_c] == sec_dom_tag_i)) &&
                         (mic_sec_gen_q[tr_idx_c]   == sec_gen_q) &&
                         (mic_asid_gen_q[tr_idx_c]  == asid_gen_q) &&
                         (mic_code_gen_q[tr_idx_c]  == code_gen_q) &&
                         (mic_pc_q[tr_idx_c]        == train_pc_i) &&
                         (mic_insn_bits_q[tr_idx_c] == train_norm_insn_c) &&
                         (mic_insn_len_q[tr_idx_c]  == train_is_rvc_i);
        tr_diff64_c      = $signed(train_va_i) - $signed(mic_last_va_q[tr_idx_c]);
        tr_stride32_c    = tr_diff64_c[31:0];
        tr_stride_fits_c = (tr_diff64_c[63:31] == {33{tr_diff64_c[31]}});
    end

    always_ff @(posedge clk_i) begin : seq_state
        if (rst_i) begin
            asid_gen_q      <= 16'd1;
            code_gen_q      <= 16'd1;
            sec_gen_q       <= 16'd1;
            mic_valid_q     <= {ENTRIES{1'b0}};
            prev_valid_q    <= 1'b0;
            prev_is_addi_q  <= 1'b0;
            prev_is_load_q  <= 1'b0;
            prev_is_alu_q   <= 1'b0;
            prev_rd_q       <= 5'd0;
            occ_ctr_q       <= 16'd1;
            drop_ctr_q      <= 32'd0;
            accept_ctr_q    <= 32'd0;
            mic_hit_ctr_q   <= 32'd0;
            mic_miss_ctr_q  <= 32'd0;
            for (int unsigned i = 0; i < ENTRIES; i++) begin
                mic_hart_q[i]       <= 2'd0;
                mic_sec_dom_q[i]    <= 4'd0;
                mic_sec_tag_q[i]    <= 32'd0;
                mic_sec_gen_q[i]    <= 16'd0;
                mic_asid_gen_q[i]   <= 16'd0;
                mic_code_gen_q[i]   <= 16'd0;
                mic_pc_q[i]         <= 64'd0;
                mic_insn_bits_q[i]  <= 32'd0;
                mic_insn_len_q[i]   <= 1'b0;
                mic_is_store_q[i]   <= 1'b0;
                mic_size_q[i]       <= 2'd0;
                mic_last_va_q[i]    <= 64'd0;
                mic_stride_q[i]     <= 32'd0;
                mic_conf_q[i]       <= 2'd0;
                mic_fusion_sig_q[i] <= 3'd0;
                mic_tile_q[i]       <= 2'd0;
            end
        end else begin
            // Context invalidations advance generations; clear valids on wraparound
            if (sfence_vma_i) begin
                asid_gen_q <= asid_gen_q + 16'd1;
                if (asid_gen_q == 16'hFFFF) mic_valid_q <= {ENTRIES{1'b0}};
            end
            if (fence_i_i) begin
                code_gen_q <= code_gen_q + 16'd1;
                if (code_gen_q == 16'hFFFF) mic_valid_q <= {ENTRIES{1'b0}};
            end
            if (sec_domain_chg_i || (!MUT_CROSS_DOM && sec_ctx_flush_i)) begin
                sec_gen_q <= sec_gen_q + 16'd1;
                if ((sec_gen_q == 16'hFFFF) || (!MUT_CROSS_DOM && sec_ctx_flush_i)) begin
                    mic_valid_q <= {ENTRIES{1'b0}};
                end
            end

            // Occurrence counter & pre-rename fusion tracker
            if (redirect_i || ctx_inv_any_c) begin
                prev_valid_q   <= 1'b0;
                prev_is_addi_q <= 1'b0;
                prev_is_load_q <= 1'b0;
                prev_is_alu_q  <= 1'b0;
                prev_rd_q      <= 5'd0;
            end else if (fetch_valid_i && !fetch_bad_c) begin
                prev_valid_q   <= 1'b1;
                prev_is_addi_q <= f_is_addi_c;
                prev_is_load_q <= f_is_mem_c && !f_is_store_c && !eff_is_amo_c;
                prev_is_alu_q  <= f_is_alu_c;
                prev_rd_q      <= f_rd_c;
            end

            if (fetch_valid_i && !fetch_bad_c) begin
                occ_ctr_q <= occ_ctr_q + 16'd1;
            end

            // Counters
            if (drop_valid_c) begin
                drop_ctr_q <= drop_ctr_q + 32'd1;
            end
            if (gate_all_ok_c) begin
                accept_ctr_q <= accept_ctr_q + 32'd1;
            end
            if (fetch_valid_i && !fetch_bad_c && f_is_mem_c && !f_is_amo_c) begin
                if (mic_hit_c) begin
                    mic_hit_ctr_q <= mic_hit_ctr_q + 32'd1;
                end else begin
                    mic_miss_ctr_q <= mic_miss_ctr_q + 32'd1;
                end
            end

            // MIC training strictly from validated demand loads/stores
            if (tr_eligible_c) begin
                if (tr_tag_match_c) begin
                    mic_last_va_q[tr_idx_c]    <= train_va_i;
                    mic_tile_q[tr_idx_c]       <= train_target_tile_i;
                    if (train_fusion_sig_i != FSIG_NONE) begin
                        mic_fusion_sig_q[tr_idx_c] <= train_fusion_sig_i;
                    end
                    if (tr_stride_fits_c) begin
                        if ((mic_conf_q[tr_idx_c] != 2'd0) && (tr_stride32_c == mic_stride_q[tr_idx_c])) begin
                            if (mic_conf_q[tr_idx_c] != 2'd3) begin
                                mic_conf_q[tr_idx_c] <= mic_conf_q[tr_idx_c] + 2'd1;
                            end
                        end else if (mic_conf_q[tr_idx_c] == 2'd0) begin
                            mic_stride_q[tr_idx_c] <= tr_stride32_c;
                            mic_conf_q[tr_idx_c]   <= 2'd1;
                        end else if (mic_conf_q[tr_idx_c] == 2'd1) begin
                            mic_stride_q[tr_idx_c] <= tr_stride32_c;
                            mic_conf_q[tr_idx_c]   <= 2'd1;
                        end else begin
                            mic_conf_q[tr_idx_c]   <= mic_conf_q[tr_idx_c] - 2'd1;
                        end
                    end else begin
                        mic_stride_q[tr_idx_c] <= 32'd0;
                        mic_conf_q[tr_idx_c]   <= 2'd0;
                    end
                end else begin
                    mic_valid_q[tr_idx_c]      <= 1'b1;
                    mic_hart_q[tr_idx_c]       <= train_hart_id_i;
                    mic_sec_dom_q[tr_idx_c]    <= train_sec_domain_i;
                    mic_sec_tag_q[tr_idx_c]    <= sec_dom_tag_i;
                    mic_sec_gen_q[tr_idx_c]    <= sec_gen_q;
                    mic_asid_gen_q[tr_idx_c]   <= asid_gen_q;
                    mic_code_gen_q[tr_idx_c]   <= code_gen_q;
                    mic_pc_q[tr_idx_c]         <= train_pc_i;
                    mic_insn_bits_q[tr_idx_c]  <= train_norm_insn_c;
                    mic_insn_len_q[tr_idx_c]   <= train_is_rvc_i;
                    mic_is_store_q[tr_idx_c]   <= t_is_store_c;
                    mic_size_q[tr_idx_c]       <= t_size_c;
                    mic_last_va_q[tr_idx_c]    <= train_va_i;
                    mic_stride_q[tr_idx_c]     <= 32'd0;
                    mic_conf_q[tr_idx_c]       <= 2'd0;
                    mic_fusion_sig_q[tr_idx_c] <= train_fusion_sig_i;
                    mic_tile_q[tr_idx_c]       <= train_target_tile_i;
                end
            end
        end
    end

endmodule

`default_nettype wire
