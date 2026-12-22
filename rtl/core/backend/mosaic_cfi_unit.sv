// ============================================================================
// mosaic_cfi_unit.sv — Control-Flow Integrity Unit: Zicfilp & Zicfiss (I-095)
//
// Implements RISC-V RVA23 Control-Flow Integrity extensions:
//   1. `Zicfilp` (Forward-Edge Landing Pad):
//      - Tracks `ELP` (`0=NO_LP_EXPECTED`, `1=LP_EXPECTED`) set on indirect
//        jumps/calls when `xENVCFG.LPE == 1`.
//      - Requires target instruction to be `LPAD` (`AUIPC rd=x0, imm20`) and
//        when `imm20 != 0`, requires `x7[31:12] == imm20`.
//      - Raises Software Check Exception (`scause = 18`, `tval = 2`) on
//        missing `LPAD` or label mismatch; saves/restores `ELP` across traps.
//   2. `Zicfiss` (Backward-Edge Shadow Stack):
//      - Maintains `ssp` (`CSR 0x011`) shadow stack pointer (8B-aligned).
//      - Supports BOTH legacy internal shadow-stack array (`ss_bus_en_i = 0`,
//        100% backward compatible with unit benches) AND full memory-backed
//        shadow-stack bus handshake (`ss_bus_en_i = 1`) for `SSPUSH`,
//        `SSPOPCHK`, `SSRDP`, and `SSAMOSWAP.D`!
//      - Enforces Shadow Stack PTE attribute (`R=0, W=1, X=0`) and forbids
//        ordinary stores from modifying shadow-stack pages (`scause = 15`).
//      - Raises Software Check Exception (`scause = 18`, `tval = 3`) on
//        `SSPOPCHK` return-address mismatch, Store/AMO Access Fault (`7`) on
//        bus/PMP denial, and Store/AMO Misaligned (`6`) on unaligned
//        `SSAMOSWAP.D`.
// ============================================================================

module mosaic_cfi_unit #(
    parameter int unsigned XLEN      = 64,
    parameter int unsigned SS_DEPTH  = 16
) (
    input  logic                clk,
    input  logic                rst_n,

    // Privilege & environment enables (`menvcfg`/`senvcfg`/`mseccfg`)
    input  logic [1:0]          priv_mode_i,      // 0=U, 1=S, 3=M
    input  logic                lpe_en_i,         // Landing Pad Enable for active priv
    input  logic                sse_en_i,         // Shadow Stack Enable for active priv

    // Forward-edge Zicfilp instruction retirement / check interface
    input  logic                insn_valid_i,
    input  logic                insn_is_indirect_call_i, // JALR requiring LPAD
    input  logic                insn_is_lpad_i,          // AUIPC x0, imm20
    input  logic [19:0]         lpad_imm20_i,
    input  logic [XLEN-1:0]     reg_x7_val_i,

    // Trap entry/return ELP state save/restore
    input  logic                trap_enter_i,
    input  logic                trap_return_i,
    input  logic                trap_return_pelp_i,

    // Backward-edge Zicfiss shadow stack operations
    input  logic                ss_push_valid_i,
    input  logic [XLEN-1:0]     ss_push_link_val_i,
    input  logic                ss_popchk_valid_i,
    input  logic [XLEN-1:0]     ss_popchk_link_val_i,
    input  logic                ss_rdp_valid_i,
    input  logic                ss_csr_write_i,
    input  logic [XLEN-1:0]     ss_csr_wdata_i,

    // Shadow stack memory page protection check
    input  logic                mem_access_valid_i,
    input  logic                mem_access_is_ss_op_i,
    input  logic                mem_access_is_store_i,
    input  logic                pte_is_shadow_stack_i, // R=0, W=1, X=0

    // Outputs
    output logic                elp_state_o,
    output logic                saved_pelp_o,
    output logic [XLEN-1:0]     ssp_o,
    output logic [XLEN-1:0]     ss_rdp_data_o,

    // Exception outputs (scause = 18 Software Check Exception, or 6/7/15)
    output logic                cfi_exc_valid_o,
    output logic [5:0]          cfi_exc_cause_o,
    output logic [XLEN-1:0]     cfi_exc_tval_o,

    // Wave 22: Memory-backed Zicfiss shadow-stack bus handshake (`ss_bus_en_i=1`)
    input  logic                ss_bus_en_i          = 1'b0,
    input  logic                ss_amoswap_valid_i   = 1'b0,
    input  logic [XLEN-1:0]     ss_amoswap_addr_i    = {XLEN{1'b0}},
    input  logic [XLEN-1:0]     ss_amoswap_wdata_i   = {XLEN{1'b0}},
    input  logic                ss_mem_req_ready_i   = 1'b0,
    input  logic                ss_mem_rsp_valid_i   = 1'b0,
    input  logic [XLEN-1:0]     ss_mem_rsp_rdata_i   = {XLEN{1'b0}},
    input  logic                ss_mem_rsp_fault_i   = 1'b0,
    input  logic                ss_mem_rsp_pte_ss_i  = 1'b1,
    output logic                ss_busy_o,
    output logic                ss_op_done_o,
    output logic [XLEN-1:0]     ss_amoswap_rdata_o,
    output logic                ss_mem_req_valid_o,
    output logic [1:0]          ss_mem_req_op_o,     // 0=READ(popchk), 1=WRITE(push), 2=AMOSWAP
    output logic [XLEN-1:0]     ss_mem_req_addr_o,
    output logic [XLEN-1:0]     ss_mem_req_wdata_o
);

    localparam logic [5:0]      CAUSE_STORE_MISALIGN  = 6'd6;
    localparam logic [5:0]      CAUSE_STORE_ACC_FLT   = 6'd7;
    localparam logic [5:0]      CAUSE_STORE_PAGE_FLT  = 6'd15;
    localparam logic [5:0]      CAUSE_SW_CHECK        = 6'd18;
    localparam logic [XLEN-1:0] TVAL_LPAD_FAULT       = 64'd2;
    localparam logic [XLEN-1:0] TVAL_SSPOP_FAULT      = 64'd3;

    localparam logic [1:0]      SS_OP_READ    = 2'd0;
    localparam logic [1:0]      SS_OP_WRITE   = 2'd1;
    localparam logic [1:0]      SS_OP_AMOSWAP = 2'd2;

    typedef enum logic [1:0] {
        SS_ST_IDLE = 2'd0,
        SS_ST_REQ  = 2'd1,
        SS_ST_WAIT = 2'd2
    } ss_bus_state_e;

    logic                elp_q;
    logic                saved_pelp_q;
    logic [XLEN-1:0]     ssp_q;
    logic [XLEN-1:0]     ss_mem_q [0:SS_DEPTH-1];

    // Memory-backed Zicfiss bus FSM registers
    ss_bus_state_e       ss_st_q;
    logic [1:0]          ss_op_q;
    logic [XLEN-1:0]     ss_addr_q;
    logic [XLEN-1:0]     ss_wdata_q;
    logic [XLEN-1:0]     ss_exp_link_q;
    logic                ss_done_q;
    logic [XLEN-1:0]     ss_amo_rdata_q;
    logic                ss_bus_exc_v_q;
    logic [5:0]          ss_bus_exc_cause_q;
    logic [XLEN-1:0]     ss_bus_exc_tval_q;

    wire [$clog2(SS_DEPTH)-1:0] ss_push_idx = ssp_q[3 +: $clog2(SS_DEPTH)] - 1'b1;
    wire [$clog2(SS_DEPTH)-1:0] ss_pop_idx  = ssp_q[3 +: $clog2(SS_DEPTH)];

    // Forward-edge Zicfilp check
    logic lpad_fault;
    always_comb begin
        lpad_fault = 1'b0;
        if (lpe_en_i && insn_valid_i && elp_q) begin
`ifdef MOSAIC_CFI_MUTANT_IGNORE_LPAD
            lpad_fault = 1'b0;
`else
            if (!insn_is_lpad_i) begin
                lpad_fault = 1'b1;
            end else if ((lpad_imm20_i != 20'd0) && (reg_x7_val_i[31:12] != lpad_imm20_i)) begin
                lpad_fault = 1'b1;
            end
`endif
        end
    end

    // Backward-edge Zicfiss combinational checks (legacy internal mode + page check)
    logic sspop_fault;
    logic sspage_fault;
    logic ss_amo_misalign_fault;
    always_comb begin
        sspop_fault           = 1'b0;
        sspage_fault          = 1'b0;
        ss_amo_misalign_fault = 1'b0;

        if (!ss_bus_en_i && sse_en_i && ss_popchk_valid_i) begin
`ifdef MOSAIC_CFI_MUTANT_IGNORE_SSPOPCHK
            sspop_fault = 1'b0;
`else
            if (ss_mem_q[ss_pop_idx] != ss_popchk_link_val_i) begin
                sspop_fault = 1'b1;
            end
`endif
        end

        if (ss_bus_en_i && sse_en_i && (ss_st_q == SS_ST_IDLE) &&
            ss_amoswap_valid_i && (ss_amoswap_addr_i[2:0] != 3'b000)) begin
            ss_amo_misalign_fault = 1'b1;
        end

        if (mem_access_valid_i) begin
`ifdef MOSAIC_CFI_MUTANT_ALLOW_RAW_SS_WRITE
            sspage_fault = 1'b0;
`else
            // Shadow stack instructions must only access shadow stack pages,
            // and ordinary stores must never write to shadow stack pages.
            if (sse_en_i && mem_access_is_ss_op_i && !pte_is_shadow_stack_i) begin
                sspage_fault = 1'b1;
            end else if (!mem_access_is_ss_op_i && mem_access_is_store_i && pte_is_shadow_stack_i) begin
                sspage_fault = 1'b1;
            end
`endif
        end
    end

    /* verilator lint_off UNUSEDSIGNAL */
    wire _unused_cfi = &{1'b0, priv_mode_i, reg_x7_val_i[63:32], reg_x7_val_i[11:0], ss_csr_wdata_i[2:0]};
    /* verilator lint_on UNUSEDSIGNAL */

    // Memory-backed bus response fault classification
    logic bus_rsp_page_flt_c;
    logic bus_rsp_acc_flt_c;
    logic bus_rsp_pop_flt_c;
    assign bus_rsp_page_flt_c = !ss_mem_rsp_pte_ss_i;
    assign bus_rsp_acc_flt_c  = ss_mem_rsp_pte_ss_i && ss_mem_rsp_fault_i;
`ifdef MOSAIC_CFI_MUTANT_IGNORE_SSPOPCHK
    assign bus_rsp_pop_flt_c  = 1'b0;
`else
    assign bus_rsp_pop_flt_c  = ss_mem_rsp_pte_ss_i && !ss_mem_rsp_fault_i &&
                                (ss_op_q == SS_OP_READ) &&
                                (ss_mem_rsp_rdata_i != ss_exp_link_q);
`endif

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            elp_q              <= 1'b0;
            saved_pelp_q       <= 1'b0;
            ssp_q              <= 64'h0000_0000_0001_0080;
            ss_st_q            <= SS_ST_IDLE;
            ss_op_q            <= SS_OP_READ;
            ss_addr_q          <= {XLEN{1'b0}};
            ss_wdata_q         <= {XLEN{1'b0}};
            ss_exp_link_q      <= {XLEN{1'b0}};
            ss_done_q          <= 1'b0;
            ss_amo_rdata_q     <= {XLEN{1'b0}};
            ss_bus_exc_v_q     <= 1'b0;
            ss_bus_exc_cause_q <= 6'd0;
            ss_bus_exc_tval_q  <= {XLEN{1'b0}};
            for (int i = 0; i < int'(SS_DEPTH); i++) begin
                ss_mem_q[i] <= '0;
            end
        end else begin
            ss_done_q      <= 1'b0;
            ss_bus_exc_v_q <= 1'b0;

            // ELP state transitions
            if (trap_enter_i) begin
                saved_pelp_q <= elp_q;
                elp_q        <= 1'b0;
            end else if (trap_return_i) begin
                elp_q <= trap_return_pelp_i;
            end else if (lpe_en_i && insn_valid_i && !lpad_fault) begin
                if (elp_q && insn_is_lpad_i) begin
                    elp_q <= 1'b0;
                end else if (insn_is_indirect_call_i) begin
                    elp_q <= 1'b1;
                end
            end

            // SSP & Shadow Stack storage / memory-backed bus FSM
            if (ss_csr_write_i) begin
                ssp_q   <= {ss_csr_wdata_i[XLEN-1:3], 3'b000};
                ss_st_q <= SS_ST_IDLE;
            end else if (!ss_bus_en_i) begin
                ss_st_q <= SS_ST_IDLE;
                if (sse_en_i && !sspop_fault && !sspage_fault) begin
                    if (ss_push_valid_i) begin
                        ss_mem_q[ss_push_idx] <= ss_push_link_val_i;
                        ssp_q                 <= ssp_q - 64'd8;
                    end else if (ss_popchk_valid_i) begin
                        ssp_q                 <= ssp_q + 64'd8;
                    end
                end
            end else begin
                case (ss_st_q)
                    SS_ST_IDLE: begin
                        if (sse_en_i && !sspage_fault && !ss_amo_misalign_fault) begin
                            if (ss_push_valid_i) begin
                                ss_op_q    <= SS_OP_WRITE;
                                ss_addr_q  <= ssp_q - 64'd8;
                                ss_wdata_q <= ss_push_link_val_i;
                                ss_st_q    <= SS_ST_REQ;
                            end else if (ss_popchk_valid_i) begin
                                ss_op_q       <= SS_OP_READ;
                                ss_addr_q     <= ssp_q;
                                ss_exp_link_q <= ss_popchk_link_val_i;
                                ss_st_q       <= SS_ST_REQ;
                            end else if (ss_amoswap_valid_i) begin
                                ss_op_q    <= SS_OP_AMOSWAP;
                                ss_addr_q  <= ss_amoswap_addr_i;
                                ss_wdata_q <= ss_amoswap_wdata_i;
                                ss_st_q    <= SS_ST_REQ;
                            end
                        end
                    end

                    SS_ST_REQ: begin
                        if (trap_enter_i) begin
                            ss_st_q <= SS_ST_IDLE;
                        end else if (ss_mem_req_ready_i) begin
                            ss_st_q <= SS_ST_WAIT;
                        end
                    end

                    SS_ST_WAIT: begin
                        if (trap_enter_i) begin
                            ss_st_q <= SS_ST_IDLE;
                        end else if (ss_mem_rsp_valid_i) begin
                            ss_st_q <= SS_ST_IDLE;
                            if (bus_rsp_page_flt_c) begin
                                ss_bus_exc_v_q     <= 1'b1;
                                ss_bus_exc_cause_q <= CAUSE_STORE_PAGE_FLT;
                                ss_bus_exc_tval_q  <= ss_addr_q;
                            end else if (bus_rsp_acc_flt_c) begin
                                ss_bus_exc_v_q     <= 1'b1;
                                ss_bus_exc_cause_q <= CAUSE_STORE_ACC_FLT;
                                ss_bus_exc_tval_q  <= ss_addr_q;
                            end else if (bus_rsp_pop_flt_c) begin
                                ss_bus_exc_v_q     <= 1'b1;
                                ss_bus_exc_cause_q <= CAUSE_SW_CHECK;
                                ss_bus_exc_tval_q  <= TVAL_SSPOP_FAULT;
                            end else begin
                                ss_done_q <= 1'b1;
                                if (ss_op_q == SS_OP_WRITE) begin
                                    ssp_q <= ssp_q - 64'd8;
                                end else if (ss_op_q == SS_OP_READ) begin
                                    ssp_q <= ssp_q + 64'd8;
                                end else if (ss_op_q == SS_OP_AMOSWAP) begin
                                    ss_amo_rdata_q <= ss_mem_rsp_rdata_i;
                                end
                            end
                        end
                    end

                    default: ss_st_q <= SS_ST_IDLE;
                endcase
            end
        end
    end

    assign elp_state_o        = elp_q;
    assign saved_pelp_o       = saved_pelp_q;
    assign ssp_o              = ssp_q;
    assign ss_rdp_data_o      = (sse_en_i && ss_rdp_valid_i) ? ssp_q : '0;
    assign ss_busy_o          = (ss_st_q != SS_ST_IDLE);
    assign ss_op_done_o       = ss_done_q;
    assign ss_amoswap_rdata_o = ss_amo_rdata_q;
    assign ss_mem_req_valid_o = (ss_st_q == SS_ST_REQ);
    assign ss_mem_req_op_o    = ss_op_q;
    assign ss_mem_req_addr_o  = ss_addr_q;
    assign ss_mem_req_wdata_o = ss_wdata_q;

    always_comb begin
        cfi_exc_valid_o = 1'b0;
        cfi_exc_cause_o = 6'd0;
        cfi_exc_tval_o  = '0;

        if (lpad_fault) begin
            cfi_exc_valid_o = 1'b1;
            cfi_exc_cause_o = CAUSE_SW_CHECK;
            cfi_exc_tval_o  = TVAL_LPAD_FAULT;
        end else if (ss_bus_exc_v_q) begin
            cfi_exc_valid_o = 1'b1;
            cfi_exc_cause_o = ss_bus_exc_cause_q;
            cfi_exc_tval_o  = ss_bus_exc_tval_q;
        end else if (ss_amo_misalign_fault) begin
            cfi_exc_valid_o = 1'b1;
            cfi_exc_cause_o = CAUSE_STORE_MISALIGN;
            cfi_exc_tval_o  = ss_amoswap_addr_i;
        end else if (sspop_fault) begin
            cfi_exc_valid_o = 1'b1;
            cfi_exc_cause_o = CAUSE_SW_CHECK;
            cfi_exc_tval_o  = TVAL_SSPOP_FAULT;
        end else if (sspage_fault) begin
            cfi_exc_valid_o = 1'b1;
            cfi_exc_cause_o = CAUSE_STORE_PAGE_FLT;
            cfi_exc_tval_o  = ssp_q;
        end
    end

endmodule
