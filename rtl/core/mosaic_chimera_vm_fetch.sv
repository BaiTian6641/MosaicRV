// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV — Project Chimera v2.5 Virtual-Memory L1I + I-TLB 16B Sliding
// Byte-Window Fetch Bridge (`rtl/core/mosaic_chimera_vm_fetch.sv`)
// ============================================================================
// Strictly R01-compliant generic architectural RTL (zero hardcoded external
// ISA encodings):
//   * mode_key_i == 8'd0: 0-cycle transparent native RVA23 bypass (zero
//     latency and zero Chimera side effects on native code).
//   * mode_key_i != 8'd0: maintains a 32-byte dual-line virtual-memory fetch
//     queue feeding an unaligned 16-byte sliding byte window (`win_bytes_o`,
//     `win_valid_bytes_o`, `win_pc_o`) with variable `consume_len_i` (1..15B).
//   * Cross-4KiB and cross-16KiB (`pg16k_en_i`) page 1..15B instruction split
//     support: each aligned beat stays inside one page, and if the second page
//     of a straddling instruction faults (`page_fault_i` or `!pte_x_ok_i`),
//     the exact faulting second-page virtual address (`win_fault_vaddr_o`) and
//     exception cause (`12` / `20`) are preserved and reported precisely.
//   * Strict `PTE.X` enforcement: any response beat with `pte_x_ok_i == 0` is
//     never installed into the byte queue and records an instruction page fault.
//   * Clean single-cycle flush & in-flight epoch squash on `flush_i`,
//     `redirect_valid_i`, `bpu_pred_taken_i`, `fence_i_i`, `smc_inv_valid_i`,
//     or `mode_key_i` switch.
//
// Active negative-control mutants (disabled in shipping build):
//   - MOSAIC_VM_FETCH_MUTANT_SKIP_PTE_X
//   - MOSAIC_VM_FETCH_MUTANT_BAD_XPAGE_VADDR
// ============================================================================

`resetall
`default_nettype none

module mosaic_chimera_vm_fetch #(
    parameter int unsigned BEAT_BYTES  = 8, // 8 (64b beat), 16, 32, or 64 (64B line)
    parameter int unsigned QUEUE_BYTES = 32,
    localparam int unsigned BEAT_W     = BEAT_BYTES * 8
) (
    input  logic              clk_i,
    input  logic              rst_n_i,

    // Operating mode & page-granule configuration
    input  logic [7:0]        mode_key_i,
    input  logic              fetch_en_i        = 1'b1,
    input  logic              pg16k_en_i        = 1'b0, // 0 = 4 KiB page, 1 = 16 KiB page

    // Flush, redirect, BPU prediction & coherence/SMC invalidation
    input  logic              flush_i           = 1'b0,
    input  logic              redirect_valid_i  = 1'b0,
    input  logic [63:0]       redirect_pc_i     = 64'd0,
    input  logic              bpu_pred_taken_i  = 1'b0,
    input  logic [63:0]       bpu_pred_target_i = 64'd0,
    input  logic              fence_i_i         = 1'b0,
    input  logic              smc_inv_valid_i   = 1'b0,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [63:0]       smc_inv_addr_i    = 64'd0,
    /* verilator lint_on UNUSEDSIGNAL */

    // Native RVA23 0-cycle transparent bypass channel (active when mode_key_i == 0)
    input  logic              nat_req_valid_i   = 1'b0,
    input  logic [63:0]       nat_req_va_i      = 64'd0,
    output logic              nat_req_ready_o,
    output logic              nat_rsp_valid_o,
    input  logic              nat_rsp_ready_i   = 1'b1,
    output logic [BEAT_W-1:0] nat_rsp_data_o,
    output logic              nat_rsp_fault_o,
    output logic [4:0]        nat_rsp_fault_cause_o,
    output logic [63:0]       nat_rsp_fault_vaddr_o,

    // Downstream L1I + I-TLB fetch request & response interface
    output logic              l1i_req_valid_o,
    input  logic              l1i_req_ready_i,
    output logic [63:0]       l1i_req_va_o,

    input  logic              rsp_valid_i,
    output logic              rsp_ready_o,
    input  logic [BEAT_W-1:0] rsp_data_i,
    input  logic [43:0]       rsp_phys_page_i   = 44'd0,
    input  logic              page_fault_i      = 1'b0,
    input  logic              pte_x_ok_i        = 1'b1,
    input  logic [4:0]        fault_cause_i     = 5'd12,
    input  logic [63:0]       fault_vaddr_i     = 64'd0,

    // Upstream Chimera 16B sliding byte-window output & variable consume handshake
    output logic              native_bypass_o,
    output logic              win_valid_o,
    output logic [127:0]      win_bytes_o,
    output logic [4:0]        win_valid_bytes_o,
    output logic [63:0]       win_pc_o,
    output logic              win_cross_page_o,
    output logic [43:0]       win_phys_page_o,
    output logic [43:0]       win_phys_page_hi_o,
    output logic              win_phys_page_hi_valid_o,
    output logic              win_exec_perm_ok_o,
    output logic              win_tail_fault_o,
    output logic              win_fault_o,
    output logic [4:0]        win_fault_cause_o,
    output logic [63:0]       win_fault_vaddr_o,

    input  logic              consume_valid_i   = 1'b0,
    input  logic [4:0]        consume_len_i     = 5'd0, // 1..16 bytes consumed per cycle
    input  logic              need_more_bytes_i = 1'b0, // 1 if decoder needs bytes past tail fault

    // Observability / telemetry
    output logic [5:0]        q_count_o,
    output logic [1:0]        inflight_cnt_o,
    output logic [31:0]       o_beat_accept_ctr_o,
    output logic [31:0]       o_flush_ctr_o,
    output logic [31:0]       o_fault_ctr_o
`ifdef FORMAL
    ,
    output logic [7:0]        f_mode_key_q_o,
    output logic [63:0]       f_win_pc_q_o,
    output logic [63:0]       f_fetch_va_q_o,
    output logic              f_q_fault_valid_q_o,
    output logic [4:0]        f_q_fault_cause_q_o,
    output logic [63:0]       f_q_fault_vaddr_q_o,
    output logic [1:0]        f_slot_valid_q_o,
    output logic [1:0]        f_slot_live_q_o,
    output logic [63:0]       f_slot_va0_q_o,
    output logic [63:0]       f_slot_va1_q_o,
    output logic [4:0]        f_slot_add0_q_o,
    output logic [4:0]        f_slot_add1_q_o,
    output logic              f_slot_head_q_o,
    output logic              f_slot_tail_q_o,
    output logic              f_rsp_is_live_c_o,
    output logic [63:0]       f_rsp_slot_va_c_o,
    output logic [5:0]        f_post_cons_cnt_c_o,
    output logic              f_flush_any_c_o,
    output logic              f_do_redirect_c_o
`endif
);

    localparam int unsigned CHUNK_BYTES = (BEAT_BYTES > 16) ? 16 : BEAT_BYTES;
    localparam int unsigned CHUNK_OFF_W = (CHUNK_BYTES <= 1) ? 1 : $clog2(CHUNK_BYTES);
    localparam int unsigned Q_BITS      = QUEUE_BYTES * 8;
    localparam logic [4:0]  CAUSE_INSN_PAGE_DEF = 5'd12;

`ifdef MOSAIC_VM_FETCH_MUTANT_SKIP_PTE_X
    localparam bit MUT_SKIP_PTE_X = 1'b1;
`else
    localparam bit MUT_SKIP_PTE_X = 1'b0;
`endif

`ifdef MOSAIC_VM_FETCH_MUTANT_BAD_XPAGE_VADDR
    localparam bit MUT_BAD_XPAGE_VADDR = 1'b1;
`else
    localparam bit MUT_BAD_XPAGE_VADDR = 1'b0;
`endif

    // Elaboration parameter guards
    if ((BEAT_BYTES != 8) && (BEAT_BYTES != 16) && (BEAT_BYTES != 32) && (BEAT_BYTES != 64)) begin : g_bad_beat
        mosaic_chimera_vm_fetch_bad_beat_bytes u_bad_beat ();
    end
    if (QUEUE_BYTES != 32) begin : g_bad_q
        mosaic_chimera_vm_fetch_bad_queue_bytes u_bad_q ();
    end

    // -------------------------------------------------------------------------
    // Resettable Queue, PC, Fault, Page Metadata & 2-Slot Outstanding Tracker
    // -------------------------------------------------------------------------
    logic [7:0]        mode_key_q;
    logic [Q_BITS-1:0] q_data_q;
    logic [5:0]        q_count_q;
    logic [63:0]       win_pc_q;
    logic [63:0]       fetch_va_q;

    logic              q_fault_valid_q;
    logic [4:0]        q_fault_cause_q;
    logic [63:0]       q_fault_vaddr_q;

    logic              q_ppn0_v_q;
    logic [43:0]       q_ppn0_q;
    logic              q_ppn1_v_q;
    logic [43:0]       q_ppn1_q;

    // 2-entry in-order outstanding request tracker (zero comb loop resp -> req!)
    logic [1:0]        slot_valid_q;
    logic [1:0]        slot_live_q;
    logic [1:0][63:0]  slot_va_q;
    logic [1:0][4:0]   slot_add_bytes_q;
    logic              slot_head_q;
    logic              slot_tail_q;
    logic [1:0]        slot_cnt_q;

    logic [31:0]       beat_accept_ctr_q;
    logic [31:0]       flush_ctr_q;
    logic [31:0]       fault_ctr_q;

    // -------------------------------------------------------------------------
    // Combinational Mode, Flush, Request Issue & Beat-Slice Helpers
    // -------------------------------------------------------------------------
    logic        native_bypass_c;
    logic        mode_switch_c;
    logic        do_redirect_c;
    logic        do_bpu_redir_c;
    logic        do_refetch_flush_c;
    logic        flush_any_c;
    logic [63:0] flush_next_pc_c;

    assign native_bypass_c    = (mode_key_i == 8'd0);
    assign mode_switch_c      = (mode_key_i != mode_key_q);
    assign do_redirect_c      = !native_bypass_c && redirect_valid_i;
    assign do_bpu_redir_c     = !native_bypass_c && !redirect_valid_i && !flush_i && bpu_pred_taken_i;
    assign do_refetch_flush_c = !native_bypass_c && (flush_i || fence_i_i || smc_inv_valid_i || mode_switch_c);
    assign flush_any_c        = do_redirect_c || do_bpu_redir_c || do_refetch_flush_c;

    assign flush_next_pc_c = do_redirect_c  ? redirect_pc_i
                           : do_bpu_redir_c ? bpu_pred_target_i
                                            : win_pc_q;

    // Current beat size (1..CHUNK_BYTES) keeping aligned beats strictly within 1 page
    logic [CHUNK_OFF_W-1:0] cur_chunk_off_c;
    logic [4:0]             cur_add_bytes_c;
    logic [63:0]            next_fetch_va_c;
    logic [5:0]             live_inflight_bytes_c;
    logic [6:0]             proj_q_bytes_c;
    logic                   chimera_req_valid_c;
    logic                   chimera_req_fire_c;

    assign cur_chunk_off_c       = fetch_va_q[CHUNK_OFF_W-1:0];
    assign cur_add_bytes_c       = 5'(CHUNK_BYTES) - {{(5-CHUNK_OFF_W){1'b0}}, cur_chunk_off_c};
    assign next_fetch_va_c       = {(fetch_va_q[63:CHUNK_OFF_W] + {{(64-CHUNK_OFF_W-1){1'b0}}, 1'b1}),
                                    {CHUNK_OFF_W{1'b0}}};
    assign live_inflight_bytes_c = ((slot_valid_q[0] && slot_live_q[0]) ? {1'b0, slot_add_bytes_q[0]} : 6'd0) +
                                   ((slot_valid_q[1] && slot_live_q[1]) ? {1'b0, slot_add_bytes_q[1]} : 6'd0);
    assign proj_q_bytes_c        = {1'b0, q_count_q} + {1'b0, live_inflight_bytes_c} + {2'b00, cur_add_bytes_c};

    assign chimera_req_valid_c   = !native_bypass_c && fetch_en_i && !flush_any_c && !q_fault_valid_q &&
                                   (slot_cnt_q < 2'd2) && (proj_q_bytes_c <= 7'd32);
    assign chimera_req_fire_c    = chimera_req_valid_c && l1i_req_ready_i;

    // -------------------------------------------------------------------------
    // Native 0-Cycle Bypass & L1I+ITLB Port Muxing
    // -------------------------------------------------------------------------
    logic nat_eff_fault_c;
    logic [4:0] nat_eff_cause_c;
    logic [63:0] nat_eff_vaddr_c;

    assign nat_eff_fault_c       = page_fault_i || (!MUT_SKIP_PTE_X && !pte_x_ok_i);
    assign nat_eff_cause_c       = (fault_cause_i != 5'd0) ? fault_cause_i : CAUSE_INSN_PAGE_DEF;
    assign nat_eff_vaddr_c       = (fault_vaddr_i != 64'd0) ? fault_vaddr_i : nat_req_va_i;

    assign native_bypass_o       = native_bypass_c;
    assign l1i_req_valid_o       = native_bypass_c ? nat_req_valid_i : chimera_req_valid_c;
    assign l1i_req_va_o          = native_bypass_c ? nat_req_va_i    : fetch_va_q;
    assign nat_req_ready_o       = native_bypass_c ? l1i_req_ready_i : 1'b0;

    assign rsp_ready_o           = native_bypass_c ? nat_rsp_ready_i : 1'b1;
    assign nat_rsp_valid_o       = native_bypass_c ? rsp_valid_i     : 1'b0;
    assign nat_rsp_data_o        = native_bypass_c ? rsp_data_i      : {BEAT_W{1'b0}};
    assign nat_rsp_fault_o       = native_bypass_c ? nat_eff_fault_c : 1'b0;
    assign nat_rsp_fault_cause_o = (native_bypass_c && nat_eff_fault_c) ? nat_eff_cause_c : 5'd0;
    assign nat_rsp_fault_vaddr_o = (native_bypass_c && nat_eff_fault_c) ? nat_eff_vaddr_c : 64'd0;

    // -------------------------------------------------------------------------
    // Chimera Response Beat Extraction, Fault Check & Simultaneous Consume
    // -------------------------------------------------------------------------
    logic              rsp_fire_c;
    logic              rsp_is_live_c;
    logic [63:0]       rsp_slot_va_c;
    logic [4:0]        rsp_slot_bytes_c;
    logic              rsp_is_fault_c;
    logic [4:0]        rsp_eff_cause_c;
    logic [63:0]       rsp_eff_vaddr_c;
    logic              rsp_install_data_c;
    logic              rsp_record_fault_c;
    logic              do_consume_c;

    logic [127:0]      rsp_chunk_raw_c;
    logic [127:0]      rsp_chunk_shifted_c;
    logic [127:0]      rsp_chunk_masked_c;
    logic [Q_BITS-1:0] post_cons_data_c;
    logic [5:0]        post_cons_cnt_c;
    logic [63:0]       post_cons_pc_c;
    logic [Q_BITS-1:0] next_q_data_c;
    logic [5:0]        next_q_count_c;
    logic              cons_crossed_page_c;
    logic              rsp_same_page_as_pc_c;

    assign rsp_fire_c       = !native_bypass_c && rsp_valid_i && (slot_cnt_q != 2'd0);
    assign rsp_slot_va_c    = slot_head_q ? slot_va_q[1]        : slot_va_q[0];
    assign rsp_slot_bytes_c = slot_head_q ? slot_add_bytes_q[1] : slot_add_bytes_q[0];
    assign rsp_is_live_c    = rsp_fire_c && (slot_head_q ? (slot_valid_q[1] && slot_live_q[1])
                                                         : (slot_valid_q[0] && slot_live_q[0])) &&
                              !flush_any_c && !q_fault_valid_q;

    assign rsp_is_fault_c     = page_fault_i || (!MUT_SKIP_PTE_X && !pte_x_ok_i);
    assign rsp_eff_cause_c    = (fault_cause_i != 5'd0) ? fault_cause_i : CAUSE_INSN_PAGE_DEF;
    assign rsp_eff_vaddr_c    = (fault_vaddr_i != 64'd0) ? fault_vaddr_i : rsp_slot_va_c;
    assign rsp_install_data_c = rsp_is_live_c && !rsp_is_fault_c;
    assign rsp_record_fault_c = rsp_is_live_c && rsp_is_fault_c;

    assign do_consume_c = !native_bypass_c && !flush_any_c && consume_valid_i &&
                          (consume_len_i != 5'd0) && (consume_len_i <= 5'd16) &&
                          ({1'b0, consume_len_i} <= q_count_q);

    // Slice aligned CHUNK_BYTES (8B or 16B) from BEAT_W response beat without $mod/$div
    if (BEAT_BYTES == 8) begin : g_slice_8b
        assign rsp_chunk_raw_c = {64'd0, rsp_data_i};
    end else if (BEAT_BYTES == 16) begin : g_slice_16b
        assign rsp_chunk_raw_c = rsp_data_i;
    end else if (BEAT_BYTES == 32) begin : g_slice_32b
        assign rsp_chunk_raw_c = rsp_slot_va_c[4] ? rsp_data_i[255:128] : rsp_data_i[127:0];
    end else begin : g_slice_64b
        always_comb begin : comb_slice_64b
            case (rsp_slot_va_c[5:4])
                2'd0:    rsp_chunk_raw_c = rsp_data_i[127:0];
                2'd1:    rsp_chunk_raw_c = rsp_data_i[255:128];
                2'd2:    rsp_chunk_raw_c = rsp_data_i[383:256];
                default: rsp_chunk_raw_c = rsp_data_i[511:384];
            endcase
        end
    end

    always_comb begin : comb_q_update
        logic [127:0]      mask_v;
        logic [Q_BITS-1:0] add_wide_v;
        logic [7:0]        cons_sh_v;
        logic [7:0]        add_sh_v;
        logic [6:0]        beat_sh_v;

        beat_sh_v           = {{(7-CHUNK_OFF_W-3){1'b0}}, rsp_slot_va_c[CHUNK_OFF_W-1:0], 3'b000};
        rsp_chunk_shifted_c = rsp_chunk_raw_c >> beat_sh_v;

        mask_v = 128'd0;
        for (int unsigned bi = 0; bi < 16; bi = bi + 1) begin
            if (5'(bi) < rsp_slot_bytes_c) begin
                mask_v[bi*8 +: 8] = 8'hFF;
            end
        end
        rsp_chunk_masked_c = rsp_chunk_shifted_c & mask_v;

        cons_sh_v        = {consume_len_i, 3'b000};
        post_cons_data_c = do_consume_c ? (q_data_q >> cons_sh_v) : q_data_q;
        post_cons_cnt_c  = do_consume_c ? (q_count_q - {1'b0, consume_len_i}) : q_count_q;
        post_cons_pc_c   = do_consume_c ? (win_pc_q + {59'd0, consume_len_i}) : win_pc_q;

        add_sh_v         = {post_cons_cnt_c[4:0], 3'b000};
        add_wide_v       = {{(Q_BITS-128){1'b0}}, rsp_chunk_masked_c} << add_sh_v;

        if (rsp_install_data_c) begin
            next_q_data_c  = post_cons_data_c | add_wide_v;
            next_q_count_c = post_cons_cnt_c + {1'b0, rsp_slot_bytes_c};
        end else begin
            next_q_data_c  = post_cons_data_c;
            next_q_count_c = post_cons_cnt_c;
        end
    end

    assign cons_crossed_page_c = do_consume_c &&
                                 (pg16k_en_i ? (post_cons_pc_c[63:14] != win_pc_q[63:14])
                                             : (post_cons_pc_c[63:12] != win_pc_q[63:12]));
    assign rsp_same_page_as_pc_c = pg16k_en_i ? (rsp_slot_va_c[63:14] == post_cons_pc_c[63:14])
                                              : (rsp_slot_va_c[63:12] == post_cons_pc_c[63:12]);

    // -------------------------------------------------------------------------
    // Sequential State Update (100% Synchronous Reset, Zero Latches)
    // -------------------------------------------------------------------------
    always_ff @(posedge clk_i) begin : ff_vm_fetch
        if (!rst_n_i) begin
            mode_key_q        <= 8'd0;
            q_data_q          <= {Q_BITS{1'b0}};
            q_count_q         <= 6'd0;
            win_pc_q          <= 64'd0;
            fetch_va_q        <= 64'd0;
            q_fault_valid_q   <= 1'b0;
            q_fault_cause_q   <= 5'd0;
            q_fault_vaddr_q   <= 64'd0;
            q_ppn0_v_q        <= 1'b0;
            q_ppn0_q          <= 44'd0;
            q_ppn1_v_q        <= 1'b0;
            q_ppn1_q          <= 44'd0;
            slot_valid_q      <= 2'b00;
            slot_live_q       <= 2'b00;
            slot_va_q         <= '0;
            slot_add_bytes_q  <= '0;
            slot_head_q       <= 1'b0;
            slot_tail_q       <= 1'b0;
            slot_cnt_q        <= 2'd0;
            beat_accept_ctr_q <= 32'd0;
            flush_ctr_q       <= 32'd0;
            fault_ctr_q       <= 32'd0;
        end else begin
            mode_key_q <= mode_key_i;

            if (native_bypass_c) begin
                // Entering or staying in Native RVA23 bypass: keep Chimera queue clean
                q_data_q        <= {Q_BITS{1'b0}};
                q_count_q       <= 6'd0;
                q_fault_valid_q <= 1'b0;
                q_fault_cause_q <= 5'd0;
                q_fault_vaddr_q <= 64'd0;
                q_ppn0_v_q      <= 1'b0;
                q_ppn1_v_q      <= 1'b0;
                slot_valid_q    <= 2'b00;
                slot_live_q     <= 2'b00;
                slot_head_q     <= 1'b0;
                slot_tail_q     <= 1'b0;
                slot_cnt_q      <= 2'd0;
                if (redirect_valid_i) begin
                    win_pc_q   <= redirect_pc_i;
                    fetch_va_q <= redirect_pc_i;
                end
            end else begin
                // Outstanding slot FIFO bookkeeping (handles simultaneous pop + push cleanly)
                case ({chimera_req_fire_c, rsp_fire_c})
                    2'b10: begin
                        slot_valid_q[slot_tail_q]     <= 1'b1;
                        slot_live_q[slot_tail_q]      <= 1'b1;
                        slot_va_q[slot_tail_q]        <= fetch_va_q;
                        slot_add_bytes_q[slot_tail_q] <= cur_add_bytes_c;
                        slot_tail_q                   <= ~slot_tail_q;
                        slot_cnt_q                    <= slot_cnt_q + 2'd1;
                    end
                    2'b01: begin
                        slot_valid_q[slot_head_q] <= 1'b0;
                        slot_live_q[slot_head_q]  <= 1'b0;
                        slot_head_q               <= ~slot_head_q;
                        slot_cnt_q                <= slot_cnt_q - 2'd1;
                    end
                    2'b11: begin
                        slot_valid_q[slot_head_q]     <= 1'b0;
                        slot_live_q[slot_head_q]      <= 1'b0;
                        slot_valid_q[slot_tail_q]     <= 1'b1;
                        slot_live_q[slot_tail_q]      <= 1'b1;
                        slot_va_q[slot_tail_q]        <= fetch_va_q;
                        slot_add_bytes_q[slot_tail_q] <= cur_add_bytes_c;
                        slot_head_q                   <= ~slot_head_q;
                        slot_tail_q                   <= ~slot_tail_q;
                    end
                    default: ;
                endcase

                if (flush_any_c) begin
                    // Flush 32B byte queue, clear fault, squash ALL in-flight requests
                    q_data_q        <= {Q_BITS{1'b0}};
                    q_count_q       <= 6'd0;
                    win_pc_q        <= flush_next_pc_c;
                    fetch_va_q      <= flush_next_pc_c;
                    q_fault_valid_q <= 1'b0;
                    q_fault_cause_q <= 5'd0;
                    q_fault_vaddr_q <= 64'd0;
                    q_ppn0_v_q      <= 1'b0;
                    q_ppn1_v_q      <= 1'b0;
                    slot_live_q     <= 2'b00;
                    flush_ctr_q     <= flush_ctr_q + 32'd1;
                end else begin
                    if (chimera_req_fire_c) begin
                        fetch_va_q <= next_fetch_va_c;
                    end

                    q_data_q  <= next_q_data_c;
                    q_count_q <= next_q_count_c;
                    win_pc_q  <= post_cons_pc_c;

                    // Page-PPN promotion across page boundary on consume + beat install
                    if (cons_crossed_page_c) begin
                        q_ppn0_v_q <= q_ppn1_v_q;
                        q_ppn0_q   <= q_ppn1_q;
                        q_ppn1_v_q <= 1'b0;
                    end

                    if (rsp_install_data_c) begin
                        beat_accept_ctr_q <= beat_accept_ctr_q + 32'd1;
                        if (rsp_same_page_as_pc_c) begin
                            q_ppn0_v_q <= 1'b1;
                            q_ppn0_q   <= rsp_phys_page_i;
                        end else begin
                            q_ppn1_v_q <= 1'b1;
                            q_ppn1_q   <= rsp_phys_page_i;
                        end
                    end

                    if (rsp_record_fault_c) begin
                        q_fault_valid_q <= 1'b1;
                        q_fault_cause_q <= rsp_eff_cause_c;
                        q_fault_vaddr_q <= MUT_BAD_XPAGE_VADDR ? post_cons_pc_c : rsp_eff_vaddr_c;
                        // Squash any younger speculative beat past the faulting page
                        slot_live_q     <= 2'b00;
                        fault_ctr_q     <= fault_ctr_q + 32'd1;
                    end
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Unaligned 16B Sliding Byte-Window Outputs & Exact Cross-Page Detection
    // -------------------------------------------------------------------------
    logic [4:0]  win_vbytes_c;
    logic [14:0] page_rem_bytes_c;
    logic        win_xpage_c;

    assign win_vbytes_c     = (q_count_q > 6'd16) ? 5'd16 : q_count_q[4:0];
    assign page_rem_bytes_c = pg16k_en_i
                            ? (15'd16384 - {1'b0, win_pc_q[13:0]})
                            : ({2'b00, (13'd4096 - {1'b0, win_pc_q[11:0]})});
    assign win_xpage_c      = !native_bypass_c && (win_vbytes_c != 5'd0) &&
                              ({10'd0, win_vbytes_c} > page_rem_bytes_c);

    assign win_valid_o              = !native_bypass_c && (q_count_q != 6'd0);
    assign win_bytes_o              = native_bypass_c ? 128'd0 : q_data_q[127:0];
    assign win_valid_bytes_o        = native_bypass_c ? 5'd0   : win_vbytes_c;
    assign win_pc_o                 = native_bypass_c ? 64'd0  : win_pc_q;
    assign win_cross_page_o         = win_xpage_c;
    assign win_phys_page_o          = (!native_bypass_c && q_ppn0_v_q) ? q_ppn0_q : 44'd0;
    assign win_phys_page_hi_o       = (!native_bypass_c && q_ppn1_v_q) ? q_ppn1_q : 44'd0;
    assign win_phys_page_hi_valid_o = !native_bypass_c && q_ppn1_v_q;
    assign win_tail_fault_o         = !native_bypass_c && q_fault_valid_q;
    assign win_fault_o              = !native_bypass_c && q_fault_valid_q &&
                                      ((q_count_q == 6'd0) || need_more_bytes_i);
    assign win_exec_perm_ok_o       = !native_bypass_c && (q_count_q != 6'd0) && !win_fault_o;
    assign win_fault_cause_o        = (!native_bypass_c && q_fault_valid_q) ? q_fault_cause_q : 5'd0;
    assign win_fault_vaddr_o        = (!native_bypass_c && q_fault_valid_q) ? q_fault_vaddr_q : 64'd0;

    assign q_count_o                = q_count_q;
    assign inflight_cnt_o           = slot_cnt_q;
    assign o_beat_accept_ctr_o      = beat_accept_ctr_q;
    assign o_flush_ctr_o            = flush_ctr_q;
    assign o_fault_ctr_o            = fault_ctr_q;

`ifdef FORMAL
    assign f_mode_key_q_o      = mode_key_q;
    assign f_win_pc_q_o        = win_pc_q;
    assign f_fetch_va_q_o      = fetch_va_q;
    assign f_q_fault_valid_q_o = q_fault_valid_q;
    assign f_q_fault_cause_q_o = q_fault_cause_q;
    assign f_q_fault_vaddr_q_o = q_fault_vaddr_q;
    assign f_slot_valid_q_o    = slot_valid_q;
    assign f_slot_live_q_o     = slot_live_q;
    assign f_slot_va0_q_o      = slot_va_q[0];
    assign f_slot_va1_q_o      = slot_va_q[1];
    assign f_slot_add0_q_o     = slot_add_bytes_q[0];
    assign f_slot_add1_q_o     = slot_add_bytes_q[1];
    assign f_slot_head_q_o     = slot_head_q;
    assign f_slot_tail_q_o     = slot_tail_q;
    assign f_rsp_is_live_c_o   = rsp_is_live_c;
    assign f_rsp_slot_va_c_o   = rsp_slot_va_c;
    assign f_post_cons_cnt_c_o = post_cons_cnt_c;
    assign f_flush_any_c_o     = flush_any_c;
    assign f_do_redirect_c_o   = do_redirect_c;
`endif

endmodule : mosaic_chimera_vm_fetch

`default_nettype wire
