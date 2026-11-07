// ============================================================================
// mosaic_lockstep_protect.sv — Storage ECC/Parity & Progress Watchdogs (I-090)
//
// Implements storage error-detection/correction and progress watchdogs per
// `config/safety/lockstep.json`:
//   - SEC-DED (Single Error Correction, Double Error Detection) Hamming(72,64)
//     codec for `int_regfile`, `fp_regfile`, `vec_regfile`, `l1_dcache_data`,
//     and `l1_icache_data`
//   - Even/Odd Parity check for `rob_payload`, `store_queue`, `l1_dcache_tag`,
//     and `l1_icache_tag`
//   - Four 12-bit saturating progress watchdogs (`retire_watchdog` max=1024,
//     `lsu_watchdog` max=512, `bus_watchdog` max=256, `wfi_watchdog` max=4096)
// ============================================================================

module mosaic_lockstep_protect #(
    parameter int unsigned DATA_W         = 64,
    parameter int unsigned ECC_W          = 8,
    parameter int unsigned RETIRE_WD_MAX  = 1024,
    parameter int unsigned LSU_WD_MAX     = 512,
    parameter int unsigned BUS_WD_MAX     = 256,
    parameter int unsigned WFI_WD_MAX     = 4096
) (
    input  logic                  clk,
    input  logic                  rst_n,

    // SEC-DED 64-bit encoder/decoder channel
    input  logic                  ecc_en_i,
    input  logic [DATA_W-1:0]     ecc_write_data_i,
    output logic [ECC_W-1:0]      ecc_write_checkbits_o,

    input  logic                  ecc_read_valid_i,
    input  logic [DATA_W-1:0]     ecc_read_data_i,
    input  logic [ECC_W-1:0]      ecc_read_checkbits_i,
    input  logic [DATA_W-1:0]     ecc_inject_data_mask_i,
    input  logic [ECC_W-1:0]      ecc_inject_chk_mask_i,
    output logic [DATA_W-1:0]     ecc_corrected_data_o,
    output logic                  ecc_single_err_o,
    output logic                  ecc_double_err_o,
    output logic [ECC_W-1:0]      ecc_syndrome_o,

    // Parity encoder/checker channel (for ROB, Store Queue, L1 tags)
    input  logic                  parity_en_i,
    input  logic [DATA_W-1:0]     parity_write_data_i,
    output logic                  parity_write_bit_o,
    input  logic                  parity_read_valid_i,
    input  logic [DATA_W-1:0]     parity_read_data_i,
    input  logic                  parity_read_bit_i,
    input  logic                  parity_inject_flip_i,
    output logic                  parity_err_o,

    // Watchdog progress activity inputs
    input  logic                  wd_en_i,
    input  logic                  retire_active_i,
    input  logic                  retire_progress_i,
    input  logic                  lsu_pending_i,
    input  logic                  lsu_progress_i,
    input  logic                  bus_pending_i,
    input  logic                  bus_progress_i,
    input  logic                  wfi_active_i,
    input  logic                  wfi_wakeup_i,

    // Watchdog status & fault outputs
    output logic [11:0]           retire_wd_count_o,
    output logic [11:0]           lsu_wd_count_o,
    output logic [11:0]           bus_wd_count_o,
    output logic [11:0]           wfi_wd_count_o,
    output logic [3:0]            wd_timeout_vec_o,
    output logic                  wd_fault_o,

    // Aggregated safety counters & fault outputs
    output logic [15:0]           ce_count_o,
    output logic [15:0]           ue_count_o,
    output logic                  uncorrectable_fault_o
);

    // ------------------------------------------------------------------------
    // Systematic SEC-DED (72,64) Hamming + Overall Parity Codec
    // Bit positions 1..71 where power-of-two positions (1,2,4,8,16,32,64) are
    // Hamming parity bits c[0..6] and c[7] is overall even parity across all
    // 64 data bits + 7 Hamming bits.
    // ------------------------------------------------------------------------
    function automatic logic [ECC_W-1:0] calc_secded(input logic [DATA_W-1:0] d);
        logic [ECC_W-1:0] c;
        int unsigned d_idx;
        c = '0;
        d_idx = 0;
        for (int unsigned pos = 1; pos <= 71; pos++) begin
            if ((pos != 1) && (pos != 2) && (pos != 4) && (pos != 8) &&
                (pos != 16) && (pos != 32) && (pos != 64)) begin
                if (d_idx < DATA_W) begin
                    for (int unsigned b = 0; b < 7; b++) begin
                        if (((pos >> b) & 1) != 0) begin
                            c[b] ^= d[d_idx];
                        end
                    end
                    d_idx++;
                end
            end
        end
        c[7] = (^d) ^ (^c[6:0]);
        return c;
    endfunction

    function automatic logic [DATA_W-1:0] correct_secded(
        input logic [DATA_W-1:0] d,
        input logic [6:0]        syn
    );
        logic [DATA_W-1:0] res;
        int unsigned d_idx;
        res   = d;
        d_idx = 0;
        for (int unsigned pos = 1; pos <= 71; pos++) begin
            if ((pos != 1) && (pos != 2) && (pos != 4) && (pos != 8) &&
                (pos != 16) && (pos != 32) && (pos != 64)) begin
                if (d_idx < DATA_W) begin
                    if (pos[6:0] == syn) begin
                        res[d_idx] = ~d[d_idx];
                    end
                    d_idx++;
                end
            end
        end
        return res;
    endfunction

    assign ecc_write_checkbits_o = calc_secded(ecc_write_data_i);

    wire [DATA_W-1:0] corrupted_data = ecc_read_data_i      ^ ecc_inject_data_mask_i;
    wire [ECC_W-1:0]  corrupted_chk  = ecc_read_checkbits_i ^ ecc_inject_chk_mask_i;

    wire [ECC_W-1:0]  recalc_chk     = calc_secded(corrupted_data);
    wire [6:0]        hamming_syn    = recalc_chk[6:0] ^ corrupted_chk[6:0];
    wire              overall_par    = (^corrupted_data) ^ (^corrupted_chk);
    wire              _unused_recalc = recalc_chk[7];

    assign ecc_syndrome_o = {overall_par, hamming_syn};

    always_comb begin
        ecc_corrected_data_o = corrupted_data;
        ecc_single_err_o     = 1'b0;
        ecc_double_err_o     = 1'b0;

        if (ecc_en_i && ecc_read_valid_i) begin
`ifdef MOSAIC_PROTECT_MUTANT_IGNORE_ECC
            ecc_single_err_o = 1'b0;
            ecc_double_err_o = 1'b0;
`else
            if ((hamming_syn != 7'd0) && overall_par) begin
                // Single-bit correctable error
                ecc_single_err_o     = 1'b1;
                ecc_corrected_data_o = correct_secded(corrupted_data, hamming_syn);
            end else if ((hamming_syn == 7'd0) && overall_par) begin
                // Single-bit flip in the overall parity bit c[7]
                ecc_single_err_o = 1'b1;
            end else if ((hamming_syn != 7'd0) && !overall_par) begin
                // Double-bit uncorrectable error
                ecc_double_err_o = 1'b1;
            end
`endif
        end
    end

    // ------------------------------------------------------------------------
    // Odd Parity Codec (detects single-bit flips and all-zero stuck faults)
    // ------------------------------------------------------------------------
    assign parity_write_bit_o = ~(^parity_write_data_i);
    wire parity_expected      = ~(^parity_read_data_i);
`ifdef MOSAIC_PROTECT_MUTANT_IGNORE_PARITY
    assign parity_err_o       = 1'b0;
`else
    assign parity_err_o       = parity_en_i && parity_read_valid_i &&
                                ((parity_read_bit_i ^ parity_inject_flip_i) != parity_expected);
`endif

    // ------------------------------------------------------------------------
    // Four Saturating Progress Watchdogs (12-bit exported count, 13-bit internal)
    // ------------------------------------------------------------------------
    logic [12:0] retire_wd_q, lsu_wd_q, bus_wd_q, wfi_wd_q;
    logic [15:0] ce_count_q, ue_count_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            retire_wd_q <= 13'd0;
            lsu_wd_q    <= 13'd0;
            bus_wd_q    <= 13'd0;
            wfi_wd_q    <= 13'd0;
            ce_count_q  <= 16'd0;
            ue_count_q  <= 16'd0;
        end else begin
            if (ecc_single_err_o && (ce_count_q != 16'hFFFF)) begin
                ce_count_q <= ce_count_q + 16'd1;
            end
            if ((ecc_double_err_o || parity_err_o) && (ue_count_q != 16'hFFFF)) begin
                ue_count_q <= ue_count_q + 16'd1;
            end

            if (!wd_en_i) begin
                retire_wd_q <= 13'd0;
                lsu_wd_q    <= 13'd0;
                bus_wd_q    <= 13'd0;
                wfi_wd_q    <= 13'd0;
            end else begin
                // Retire watchdog
                if (!retire_active_i || retire_progress_i) begin
                    retire_wd_q <= 13'd0;
                end else if (retire_wd_q < 13'(RETIRE_WD_MAX)) begin
                    retire_wd_q <= retire_wd_q + 13'd1;
                end

                // LSU watchdog
                if (!lsu_pending_i || lsu_progress_i) begin
                    lsu_wd_q <= 13'd0;
                end else if (lsu_wd_q < 13'(LSU_WD_MAX)) begin
                    lsu_wd_q <= lsu_wd_q + 13'd1;
                end

                // Bus watchdog
                if (!bus_pending_i || bus_progress_i) begin
                    bus_wd_q <= 13'd0;
                end else if (bus_wd_q < 13'(BUS_WD_MAX)) begin
                    bus_wd_q <= bus_wd_q + 13'd1;
                end

                // WFI watchdog
                if (!wfi_active_i || wfi_wakeup_i) begin
                    wfi_wd_q <= 13'd0;
                end else if (wfi_wd_q < 13'(WFI_WD_MAX)) begin
                    wfi_wd_q <= wfi_wd_q + 13'd1;
                end
            end
        end
    end

    assign retire_wd_count_o = (retire_wd_q > 13'hFFF) ? 12'hFFF : retire_wd_q[11:0];
    assign lsu_wd_count_o    = (lsu_wd_q    > 13'hFFF) ? 12'hFFF : lsu_wd_q[11:0];
    assign bus_wd_count_o    = (bus_wd_q    > 13'hFFF) ? 12'hFFF : bus_wd_q[11:0];
    assign wfi_wd_count_o    = (wfi_wd_q    > 13'hFFF) ? 12'hFFF : wfi_wd_q[11:0];

`ifdef MOSAIC_PROTECT_MUTANT_DISABLE_WATCHDOG
    assign wd_timeout_vec_o  = 4'b0000;
`else
    assign wd_timeout_vec_o  = {
        (wfi_wd_q    >= 13'(WFI_WD_MAX)),
        (bus_wd_q    >= 13'(BUS_WD_MAX)),
        (lsu_wd_q    >= 13'(LSU_WD_MAX)),
        (retire_wd_q >= 13'(RETIRE_WD_MAX))
    };
`endif
    assign wd_fault_o            = |wd_timeout_vec_o;
    assign ce_count_o            = ce_count_q;
    assign ue_count_o            = ue_count_q;
    assign uncorrectable_fault_o = ecc_double_err_o | parity_err_o;

endmodule
