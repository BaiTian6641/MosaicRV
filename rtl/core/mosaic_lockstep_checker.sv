// ============================================================================
// mosaic_lockstep_checker.sv — Dual-Rail Voter & Interface Comparator (I-089)
//
// Compares time-aligned master and shadow outputs across all 8 comparison
// domains defined in `config/safety/lockstep.json`:
//   [0] retire_bundle
//   [1] register_writeback
//   [2] csr_writeback
//   [3] l1_dcache_req
//   [4] axi_master_out
//   [5] trap_vector
//   [6] vector_vrf_writeback
//   [7] fp_writeback
// Provides a dual-rail complementary fault output (`fault_rail_p_o`,
// `fault_rail_n_o`), synchronous containment within `fault_containment_cycles`
// (`stop_retire_o`, `mask_axi_write_o`, `suppress_ext_commit_o`, `fault_irq_o`),
// and a Built-In Self-Test (BIST) checker self-test engine that injects
// synthetic mismatches on all 8 domains without tripping the external system
// halt unless the checker itself fails to detect the injected mismatch.
// ============================================================================

module mosaic_lockstep_checker #(
    parameter int unsigned NUM_DOMAINS = 8,
    parameter int unsigned DATA_W      = 64,
    parameter int unsigned ADDR_W      = 64
) (
    input  logic                              clk,
    input  logic                              rst_n,

    input  logic                              aligned_valid_i,
    input  logic                              clear_fault_i,

    // Built-in self-test (BIST) controls
    input  logic                              selftest_start_i,
    output logic                              selftest_busy_o,
    output logic                              selftest_done_o,
    output logic                              selftest_pass_o,
    output logic [NUM_DOMAINS-1:0]            selftest_domain_cov_o,

    // Master aligned bundle across 8 domains
    input  logic                              m_retire_valid_i,
    input  logic [ADDR_W-1:0]                 m_retire_pc_i,
    input  logic [31:0]                       m_retire_insn_i,
    input  logic                              m_wb_valid_i,
    input  logic [4:0]                        m_wb_rd_i,
    input  logic [DATA_W-1:0]                 m_wb_data_i,
    input  logic                              m_csr_valid_i,
    input  logic [11:0]                       m_csr_addr_i,
    input  logic [DATA_W-1:0]                 m_csr_data_i,
    input  logic                              m_l1d_valid_i,
    input  logic [ADDR_W-1:0]                 m_l1d_addr_i,
    input  logic [DATA_W-1:0]                 m_l1d_wdata_i,
    input  logic                              m_axi_valid_i,
    input  logic [ADDR_W-1:0]                 m_axi_addr_i,
    input  logic [DATA_W-1:0]                 m_axi_data_i,
    input  logic                              m_trap_valid_i,
    input  logic [5:0]                        m_trap_cause_i,
    input  logic [ADDR_W-1:0]                 m_trap_tval_i,
    input  logic                              m_vec_valid_i,
    input  logic [4:0]                        m_vec_vd_i,
    input  logic [DATA_W-1:0]                 m_vec_data_i,
    input  logic                              m_fp_valid_i,
    input  logic [4:0]                        m_fp_fd_i,
    input  logic [DATA_W-1:0]                 m_fp_data_i,
    input  logic [4:0]                        m_fp_fflags_i,

    // Shadow aligned bundle across 8 domains
    input  logic                              s_retire_valid_i,
    input  logic [ADDR_W-1:0]                 s_retire_pc_i,
    input  logic [31:0]                       s_retire_insn_i,
    input  logic                              s_wb_valid_i,
    input  logic [4:0]                        s_wb_rd_i,
    input  logic [DATA_W-1:0]                 s_wb_data_i,
    input  logic                              s_csr_valid_i,
    input  logic [11:0]                       s_csr_addr_i,
    input  logic [DATA_W-1:0]                 s_csr_data_i,
    input  logic                              s_l1d_valid_i,
    input  logic [ADDR_W-1:0]                 s_l1d_addr_i,
    input  logic [DATA_W-1:0]                 s_l1d_wdata_i,
    input  logic                              s_axi_valid_i,
    input  logic [ADDR_W-1:0]                 s_axi_addr_i,
    input  logic [DATA_W-1:0]                 s_axi_data_i,
    input  logic                              s_trap_valid_i,
    input  logic [5:0]                        s_trap_cause_i,
    input  logic [ADDR_W-1:0]                 s_trap_tval_i,
    input  logic                              s_vec_valid_i,
    input  logic [4:0]                        s_vec_vd_i,
    input  logic [DATA_W-1:0]                 s_vec_data_i,
    input  logic                              s_fp_valid_i,
    input  logic [4:0]                        s_fp_fd_i,
    input  logic [DATA_W-1:0]                 s_fp_data_i,
    input  logic [4:0]                        s_fp_fflags_i,

    // Auxiliary fault inputs from ECC/Parity & Watchdog protection unit
    input  logic                              aux_uncorrectable_fault_i,
    input  logic                              aux_watchdog_fault_i,

    // Dual-rail complementary fault outputs (healthy: p=0, n=1; fault: p=1, n=0)
    output logic                              fault_rail_p_o,
    output logic                              fault_rail_n_o,
    output logic [NUM_DOMAINS-1:0]            domain_mismatch_o,
    output logic [NUM_DOMAINS-1:0]            latched_domain_fault_o,

    // Containment action outputs
    output logic                              stop_retire_o,
    output logic                              mask_axi_write_o,
    output logic                              suppress_ext_commit_o,
    output logic                              fault_irq_o
);

    // Self-test FSM iterates over domains 0..NUM_DOMAINS-1
    logic        bist_active_q;
    logic [2:0]  bist_idx_q;
    logic        bist_done_q;
    logic        bist_pass_q;
    logic [NUM_DOMAINS-1:0] bist_cov_q;

    // Synthetic fault injection mask during self-test
    logic [NUM_DOMAINS-1:0] bist_inject_mask;
    always_comb begin
        bist_inject_mask = '0;
        if (bist_active_q) begin
            bist_inject_mask[bist_idx_q] = 1'b1;
        end
    end

    // Raw domain comparators
    logic [NUM_DOMAINS-1:0] raw_mismatch;
    always_comb begin
        raw_mismatch = '0;

        // Domain 0: retire_bundle
        if ((m_retire_valid_i ^ s_retire_valid_i ^ bist_inject_mask[0]) ||
            (m_retire_valid_i && ((m_retire_pc_i != s_retire_pc_i) ||
                                  (m_retire_insn_i != s_retire_insn_i)))) begin
            raw_mismatch[0] = 1'b1;
        end

        // Domain 1: register_writeback
        if ((m_wb_valid_i ^ s_wb_valid_i ^ bist_inject_mask[1]) ||
            (m_wb_valid_i && ((m_wb_rd_i != s_wb_rd_i) ||
                              (m_wb_data_i != s_wb_data_i)))) begin
            raw_mismatch[1] = 1'b1;
        end

        // Domain 2: csr_writeback
        if ((m_csr_valid_i ^ s_csr_valid_i ^ bist_inject_mask[2]) ||
            (m_csr_valid_i && ((m_csr_addr_i != s_csr_addr_i) ||
                               (m_csr_data_i != s_csr_data_i)))) begin
            raw_mismatch[2] = 1'b1;
        end

        // Domain 3: l1_dcache_req
        if ((m_l1d_valid_i ^ s_l1d_valid_i ^ bist_inject_mask[3]) ||
            (m_l1d_valid_i && ((m_l1d_addr_i != s_l1d_addr_i) ||
                               (m_l1d_wdata_i != s_l1d_wdata_i)))) begin
            raw_mismatch[3] = 1'b1;
        end

        // Domain 4: axi_master_out
        if ((m_axi_valid_i ^ s_axi_valid_i ^ bist_inject_mask[4]) ||
            (m_axi_valid_i && ((m_axi_addr_i != s_axi_addr_i) ||
                               (m_axi_data_i != s_axi_data_i)))) begin
            raw_mismatch[4] = 1'b1;
        end

        // Domain 5: trap_vector
        if ((m_trap_valid_i ^ s_trap_valid_i ^ bist_inject_mask[5]) ||
            (m_trap_valid_i && ((m_trap_cause_i != s_trap_cause_i) ||
                                (m_trap_tval_i != s_trap_tval_i)))) begin
            raw_mismatch[5] = 1'b1;
        end

        // Domain 6: vector_vrf_writeback
        if ((m_vec_valid_i ^ s_vec_valid_i ^ bist_inject_mask[6]) ||
            (m_vec_valid_i && ((m_vec_vd_i != s_vec_vd_i) ||
                               (m_vec_data_i != s_vec_data_i)))) begin
            raw_mismatch[6] = 1'b1;
        end

        // Domain 7: fp_writeback
        if ((m_fp_valid_i ^ s_fp_valid_i ^ bist_inject_mask[7]) ||
            (m_fp_valid_i && ((m_fp_fd_i != s_fp_fd_i) ||
                              (m_fp_data_i != s_fp_data_i) ||
                              (m_fp_fflags_i != s_fp_fflags_i)))) begin
            raw_mismatch[7] = 1'b1;
        end

`ifdef MOSAIC_CHECKER_MUTANT_MASK_MISMATCH
        raw_mismatch = '0;
`endif
    end

    assign domain_mismatch_o = (aligned_valid_i || bist_active_q) ? raw_mismatch : '0;

    // Latched fault state & dual-rail complementary outputs
    logic [NUM_DOMAINS-1:0] latched_domain_q;
    logic                   fault_latched_p_q;
    logic                   fault_latched_n_q;

    wire live_fault = (aligned_valid_i && !bist_active_q && (|raw_mismatch)) ||
                      aux_uncorrectable_fault_i || aux_watchdog_fault_i ||
                      (bist_done_q && !bist_pass_q);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            latched_domain_q  <= '0;
            fault_latched_p_q <= 1'b0;
            fault_latched_n_q <= 1'b1;
            bist_active_q     <= 1'b0;
            bist_idx_q        <= 3'd0;
            bist_done_q       <= 1'b0;
            bist_pass_q       <= 1'b0;
            bist_cov_q        <= '0;
        end else begin
            if (clear_fault_i) begin
                latched_domain_q  <= '0;
                fault_latched_p_q <= 1'b0;
                fault_latched_n_q <= 1'b1;
            end else if (live_fault) begin
                if (aligned_valid_i && !bist_active_q) begin
                    latched_domain_q <= latched_domain_q | raw_mismatch;
                end
                fault_latched_p_q <= 1'b1;
                fault_latched_n_q <= 1'b0;
            end

            // Self-test sequence
            if (selftest_start_i && !bist_active_q) begin
                bist_active_q <= 1'b1;
                bist_idx_q    <= 3'd0;
                bist_done_q   <= 1'b0;
                bist_pass_q   <= 1'b1;
                bist_cov_q    <= '0;
            end else if (bist_active_q) begin
                if (raw_mismatch[bist_idx_q]) begin
                    bist_cov_q[bist_idx_q] <= 1'b1;
                end else begin
                    bist_pass_q <= 1'b0;
                end

                if (bist_idx_q == 3'd7) begin
                    bist_active_q <= 1'b0;
                    bist_done_q   <= 1'b1;
                end else begin
                    bist_idx_q <= bist_idx_q + 3'd1;
                end
            end
        end
    end

    assign selftest_busy_o       = bist_active_q;
    assign selftest_done_o       = bist_done_q;
    assign selftest_pass_o       = bist_done_q & bist_pass_q & (&bist_cov_q);
    assign selftest_domain_cov_o = bist_cov_q;

    // Immediate + latched fault indication (single-cycle containment latency)
    wire any_fault = live_fault | fault_latched_p_q | ~fault_latched_n_q;

    assign fault_rail_p_o        = any_fault;
`ifdef MOSAIC_CHECKER_MUTANT_STUCK_DUAL_RAIL
    assign fault_rail_n_o        = 1'b1;
`else
    assign fault_rail_n_o        = ~any_fault;
`endif
    assign latched_domain_fault_o = latched_domain_q;

`ifdef MOSAIC_CHECKER_MUTANT_NO_CONTAINMENT
    assign stop_retire_o         = 1'b0;
    assign mask_axi_write_o      = 1'b0;
    assign suppress_ext_commit_o = 1'b0;
    assign fault_irq_o           = 1'b0;
`else
    assign stop_retire_o         = any_fault;
    assign mask_axi_write_o      = any_fault;
    assign suppress_ext_commit_o = any_fault;
    assign fault_irq_o           = any_fault;
`endif

endmodule
