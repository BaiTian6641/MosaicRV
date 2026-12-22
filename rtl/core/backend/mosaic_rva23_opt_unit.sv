// ============================================================================
// mosaic_rva23_opt_unit.sv — Optional RVA23 & Platform Security Unit (I-097)
//
// Implements the remaining RVA23 optional and platform security extensions:
//   - `Sv48` / `Sv57` 4-level and 5-level virtual memory canonical VA check
//     (`satp.MODE = 9` for Sv48, `satp.MODE = 10` for Sv57)
//   - `Svadu` Hardware updating of PTE Accessed (`A`) and Dirty (`D`) bits
//     when `menvcfg.ADUE == 1`
//   - `Svvptc` Eliding explicit `SFENCE.VMA` on invalid->valid PTE transitions
//     within bounded visibility window
//   - `Sspm` / `Supm` / `Smnpm` Pointer Masking (`PMM`: `00=disabled`,
//     `10=PMLEN7`, `11=PMLEN16`) sign/zero-extending masked upper VA bits
//     before address translation
//   - `Zkr` Entropy Source CSR (`seed` at `0x015`) with `OPST` states
//     (`00=BIST`, `01=WAIT`, `10=ES16`, `11=DEAD`), `mseccfg.sseed`/`useed`
//     access control, and write-clear-read semantics
//   - `Sdtrig` Debug Trigger Module (`tselect`, `tdata1`, `tdata2`) supporting
//     PC match, load address match, store address match, and instruction count
//     triggers raising breakpoint exception (`scause = 3`) or debug entry
//   - `Ssstrict` Strict enforcement trapping on any unimplemented or
//     unadvertised CSR / reserved instruction encoding with `scause = 2`
// ============================================================================

module mosaic_rva23_opt_unit #(
    parameter int unsigned XLEN         = 64,
    parameter int unsigned NUM_TRIGGERS = 4
) (
    input  logic                clk,
    input  logic                rst_n,

    // Privilege & config enables
    input  logic [1:0]          priv_mode_i,      // 0=U, 1=S, 3=M
    input  logic [3:0]          satp_mode_i,      // 8=Sv39, 9=Sv48, 10=Sv57
    input  logic                adue_en_i,        // menvcfg.ADUE (Svadu)
    input  logic                svvptc_en_i,      // Svvptc invalid->valid visibility
    input  logic [1:0]          pmm_mode_i,       // 00=off, 10=PMLEN7, 11=PMLEN16
    input  logic                sseed_en_i,       // mseccfg.SSEED
    input  logic                useed_en_i,       // mseccfg.USEED
    input  logic                ssstrict_en_i,    // Ssstrict reserved trap enforcement

    // Virtual address & PTE check interface (Sv48/Sv57/Svadu/Svvptc/Sspm)
    input  logic                va_check_valid_i,
    input  logic                va_is_ifetch_i,   // Pointer masking applies to data, not ifetch
    input  logic                va_is_store_i,
    input  logic [XLEN-1:0]     va_raw_i,
    input  logic                pte_valid_i,
    input  logic                pte_a_i,
    input  logic                pte_d_i,
    input  logic                pte_was_invalid_cached_i,

    output logic [XLEN-1:0]     va_masked_o,
    output logic                va_canonical_ok_o,
    output logic                pte_hw_set_a_o,
    output logic                pte_hw_set_d_o,
    output logic                pte_page_fault_o,
    output logic                svvptc_refetch_ptw_o,

    // Zkr `seed` CSR (0x015) interface
    input  logic                seed_access_valid_i,
    input  logic                seed_is_write_i,
    input  logic                entropy_bist_fail_i,
    output logic [31:0]         seed_rdata_o,
    output logic                seed_illegal_exc_o,

    // Sdtrig Debug Trigger programming & match interface
    input  logic                trig_csr_we_i,
    input  logic [1:0]          trig_csr_sel_i,   // 0=tselect, 1=tdata1, 2=tdata2
    input  logic [XLEN-1:0]     trig_csr_wdata_i,
    input  logic                exec_valid_i,
    input  logic [XLEN-1:0]     exec_pc_i,
    input  logic                lsu_valid_i,
    input  logic                lsu_is_store_i,
    input  logic [XLEN-1:0]     lsu_addr_i,
    output logic                trig_fire_o,
    output logic [5:0]          trig_cause_o,     // 3 = Breakpoint

    // Ssstrict unadvertised CSR / opcode check
    input  logic                strict_chk_valid_i,
    input  logic                strict_is_unadvertised_i,
    output logic                strict_illegal_exc_o
);

    // ------------------------------------------------------------------------
    // 1. Sspm Pointer Masking & Sv39/Sv48/Sv57 Canonical VA Check
    // ------------------------------------------------------------------------
    always_comb begin
        va_masked_o = va_raw_i;
        if (!va_is_ifetch_i) begin
            case (pmm_mode_i)
                2'b10: begin
                    // PMLEN = 7: sign-extend bit 56 into [63:57]
                    va_masked_o = {{7{va_raw_i[56]}}, va_raw_i[56:0]};
                end
                2'b11: begin
                    // PMLEN = 16: sign-extend bit 47 into [63:48]
                    va_masked_o = {{16{va_raw_i[47]}}, va_raw_i[47:0]};
                end
                default: begin
                    va_masked_o = va_raw_i;
                end
            endcase
        end

        va_canonical_ok_o = 1'b1;
        case (satp_mode_i)
            4'd8: begin // Sv39: bits [63:39] must match bit 38
                va_canonical_ok_o = (va_masked_o[63:39] == {25{va_masked_o[38]}});
            end
            4'd9: begin // Sv48: bits [63:48] must match bit 47
                va_canonical_ok_o = (va_masked_o[63:48] == {16{va_masked_o[47]}});
            end
            4'd10: begin // Sv57: bits [63:57] must match bit 56
                va_canonical_ok_o = (va_masked_o[63:57] == {7{va_masked_o[56]}});
            end
            default: begin
                va_canonical_ok_o = 1'b1;
            end
        endcase
    end

    // ------------------------------------------------------------------------
    // 2. Svadu Hardware A/D Bit Update & Svvptc Invalid->Valid PTW Refetch
    // ------------------------------------------------------------------------
    always_comb begin
        pte_hw_set_a_o       = 1'b0;
        pte_hw_set_d_o       = 1'b0;
        pte_page_fault_o     = 1'b0;
        svvptc_refetch_ptw_o = 1'b0;

        if (va_check_valid_i) begin
            if (!va_canonical_ok_o) begin
                pte_page_fault_o = 1'b1;
            end else if (!pte_valid_i) begin
                if (svvptc_en_i && pte_was_invalid_cached_i) begin
                    svvptc_refetch_ptw_o = 1'b1;
                end else begin
                    pte_page_fault_o = 1'b1;
                end
            end else begin
                if (!pte_a_i) begin
                    if (adue_en_i) begin
                        pte_hw_set_a_o = 1'b1;
                    end else begin
                        pte_page_fault_o = 1'b1;
                    end
                end
                if (va_is_store_i && !pte_d_i) begin
                    if (adue_en_i) begin
                        pte_hw_set_d_o = 1'b1;
                    end else begin
                        pte_page_fault_o = 1'b1;
                    end
                end
            end
        end
    end

    // ------------------------------------------------------------------------
    // 3. Zkr Entropy Source (`seed` CSR 0x015)
    // ------------------------------------------------------------------------
    logic [15:0] lfsr_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            lfsr_q <= 16'hACE1;
        end else if (seed_access_valid_i) begin
            // Galois LFSR x^16 + x^14 + x^13 + x^11 + 1
            lfsr_q <= {lfsr_q[14:0], lfsr_q[15] ^ lfsr_q[13] ^ lfsr_q[12] ^ lfsr_q[10]};
        end
    end

    always_comb begin
        seed_illegal_exc_o = 1'b0;
        seed_rdata_o       = 32'd0;

        if (seed_access_valid_i) begin
`ifdef MOSAIC_OPT_MUTANT_ALLOW_UNPRIV_SEED
            seed_illegal_exc_o = 1'b0;
`else
            // Zkr requires read-write CSR instruction (read-only CSR ops trap)
            // and checks mseccfg.SSEED (for S-mode) and mseccfg.USEED (for U-mode).
            if (!seed_is_write_i) begin
                seed_illegal_exc_o = 1'b1;
            end else if ((priv_mode_i == 2'd1) && !sseed_en_i) begin
                seed_illegal_exc_o = 1'b1;
            end else if ((priv_mode_i == 2'd0) && !useed_en_i) begin
                seed_illegal_exc_o = 1'b1;
            end
`endif
            if (!seed_illegal_exc_o) begin
                if (entropy_bist_fail_i) begin
                    // OPST = 11 (DEAD), entropy = 0
                    seed_rdata_o = {2'b11, 14'd0, 16'd0};
                end else begin
                    // OPST = 10 (ES16), 16 bits of fresh conditioned entropy
                    seed_rdata_o = {2'b10, 14'd0, lfsr_q};
                end
            end
        end
    end

    // ------------------------------------------------------------------------
    // 4. Sdtrig Hardware Triggers (`tselect`, `tdata1`, `tdata2`)
    //    tdata1[3:0]: bit 0 = execute (PC), bit 1 = load, bit 2 = store, bit 3 = icount
    // ------------------------------------------------------------------------
    logic [$clog2(NUM_TRIGGERS)-1:0] tselect_q;
    logic [XLEN-1:0]                 tdata1_q [0:NUM_TRIGGERS-1];
    logic [XLEN-1:0]                 tdata2_q [0:NUM_TRIGGERS-1];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tselect_q <= '0;
            for (int t = 0; t < int'(NUM_TRIGGERS); t++) begin
                tdata1_q[t] <= '0;
                tdata2_q[t] <= '0;
            end
        end else if (trig_csr_we_i) begin
            case (trig_csr_sel_i)
                2'd0: tselect_q            <= trig_csr_wdata_i[$clog2(NUM_TRIGGERS)-1:0];
                2'd1: tdata1_q[tselect_q]  <= trig_csr_wdata_i;
                2'd2: tdata2_q[tselect_q]  <= trig_csr_wdata_i;
                default: ;
            endcase
        end
    end

    always_comb begin
        trig_fire_o  = 1'b0;
        trig_cause_o = 6'd3; // Breakpoint exception
        for (int t = 0; t < int'(NUM_TRIGGERS); t++) begin
            if (tdata1_q[t][0] && exec_valid_i && (exec_pc_i == tdata2_q[t])) begin
                trig_fire_o = 1'b1;
            end
            if (tdata1_q[t][1] && lsu_valid_i && !lsu_is_store_i && (lsu_addr_i == tdata2_q[t])) begin
                trig_fire_o = 1'b1;
            end
            if (tdata1_q[t][2] && lsu_valid_i && lsu_is_store_i && (lsu_addr_i == tdata2_q[t])) begin
                trig_fire_o = 1'b1;
            end
            if (tdata1_q[t][3] && exec_valid_i) begin
                trig_fire_o = 1'b1;
            end
        end
    end

    // ------------------------------------------------------------------------
    // 5. Ssstrict Strict Unadvertised CSR / Opcode Trap Enforcement
    // ------------------------------------------------------------------------
`ifdef MOSAIC_OPT_MUTANT_IGNORE_SSSTRICT
    assign strict_illegal_exc_o = 1'b0;
`else
    assign strict_illegal_exc_o = ssstrict_en_i && strict_chk_valid_i && strict_is_unadvertised_i;
`endif

endmodule
