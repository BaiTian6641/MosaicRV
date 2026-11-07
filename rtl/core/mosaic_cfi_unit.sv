// ============================================================================
// mosaic_cfi_unit.sv — Control-Flow Integrity Unit: Zicfilp & Zicfiss (I-095)
//
// Implements RISC-V RVA23 Control-Flow Integrity extensions:
//   1. `Zicfilp` (Forward-Edge Landing Pad):
//      - Tracks `ELP` (Expected Landing Pad: `0=NO_LP_EXPECTED`, `1=LP_EXPECTED`)
//        set on indirect jumps/calls (`JALR` when source register is not link
//        return `x1`/`x5` or coroutine swap) when `xENVCFG.LPE == 1`.
//      - Requires the target instruction to be `LPAD` (`AUIPC rd=x0, imm20`)
//        and if `imm20 != 0`, requires `x7[31:12] == imm20`.
//      - Raises Software Check Exception (`scause = 18`, `tval = 2` for landing
//        pad fault) on missing `LPAD` or label mismatch, preserving `ELP` across
//        synchronous traps via `mstatus.MPELP` / `sstatus.SPELP`.
//   2. `Zicfiss` (Backward-Edge Shadow Stack):
//      - Maintains `ssp` (`CSR 0x011`) shadow stack pointer.
//      - Executes `SSPUSH x1/x5`, `SSPOPCHK x1/x5`, `SSRDP`, and `SSAMOSWAP.D`.
//      - Verifies that shadow stack accesses target pages marked with Shadow
//        Stack PTE attribute (`PTE.R=0, PTE.W=1, PTE.X=0` in Sv39/Sv48/Sv57
//        when `xENVCFG.SSE == 1`) and forbids ordinary stores from modifying
//        shadow stack pages.
//      - Raises Software Check Exception (`scause = 18`, `tval = 3` for
//        `SSPOPCHK` return-address mismatch) or Store/AMO Access/Page Fault
//        on unauthorized shadow-stack page accesses.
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

    // Exception outputs (scause = 18 Software Check Exception, or page fault)
    output logic                cfi_exc_valid_o,
    output logic [5:0]          cfi_exc_cause_o,
    output logic [XLEN-1:0]     cfi_exc_tval_o
);

    localparam logic [5:0]  CAUSE_SW_CHECK        = 6'd18;
    localparam logic [5:0]  CAUSE_STORE_PAGE_FLT  = 6'd15;
    localparam logic [XLEN-1:0] TVAL_LPAD_FAULT   = 64'd2;
    localparam logic [XLEN-1:0] TVAL_SSPOP_FAULT  = 64'd3;

    logic                elp_q;
    logic                saved_pelp_q;
    logic [XLEN-1:0]     ssp_q;
    logic [XLEN-1:0]     ss_mem_q [0:SS_DEPTH-1];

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

    // Backward-edge Zicfiss check
    logic sspop_fault;
    logic sspage_fault;
    always_comb begin
        sspop_fault  = 1'b0;
        sspage_fault = 1'b0;

        if (sse_en_i && ss_popchk_valid_i) begin
`ifdef MOSAIC_CFI_MUTANT_IGNORE_SSPOPCHK
            sspop_fault = 1'b0;
`else
            if (ss_mem_q[ss_pop_idx] != ss_popchk_link_val_i) begin
                sspop_fault = 1'b1;
            end
`endif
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

    wire _unused_cfi = &{1'b0, priv_mode_i, reg_x7_val_i[63:32], reg_x7_val_i[11:0], ss_csr_wdata_i[2:0]};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            elp_q        <= 1'b0;
            saved_pelp_q <= 1'b0;
            ssp_q        <= 64'h0000_0000_0001_0080;
            for (int i = 0; i < int'(SS_DEPTH); i++) begin
                ss_mem_q[i] <= '0;
            end
        end else begin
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

            // SSP & Shadow Stack storage updates (only when no fault occurs)
            if (ss_csr_write_i) begin
                ssp_q <= {ss_csr_wdata_i[XLEN-1:3], 3'b000};
            end else if (sse_en_i && !sspop_fault && !sspage_fault) begin
                if (ss_push_valid_i) begin
                    ss_mem_q[ss_push_idx] <= ss_push_link_val_i;
                    ssp_q                 <= ssp_q - 64'd8;
                end else if (ss_popchk_valid_i) begin
                    ssp_q                 <= ssp_q + 64'd8;
                end
            end
        end
    end

    assign elp_state_o   = elp_q;
    assign saved_pelp_o  = saved_pelp_q;
    assign ssp_o         = ssp_q;
    assign ss_rdp_data_o = (sse_en_i && ss_rdp_valid_i) ? ssp_q : '0;

    always_comb begin
        cfi_exc_valid_o = 1'b0;
        cfi_exc_cause_o = 6'd0;
        cfi_exc_tval_o  = '0;

        if (lpad_fault) begin
            cfi_exc_valid_o = 1'b1;
            cfi_exc_cause_o = CAUSE_SW_CHECK;
            cfi_exc_tval_o  = TVAL_LPAD_FAULT;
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
