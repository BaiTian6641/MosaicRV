// ============================================================================
//mosaic_lockstep_pair.sv — Dual-Core Lockstep (DCLS) Master/Shadow Wrapper (I-088)
//
// Coordinates a master core slice and a time-diversity delayed shadow core
// slice (`SHADOW_DELAY_CYCLES = 2` default) with inverted-polarity shadow
// control signaling, synchronized reset/interrupt/bus-response delay pipes,
// and strict master-only external forwarding gated by the lockstep fault halt
// signal.
// ============================================================================

module mosaic_lockstep_pair #(
    parameter int unsigned SHADOW_DELAY_CYCLES = 2,
    parameter int unsigned DATA_W              = 64,
    parameter int unsigned ADDR_W              = 64
) (
    input  logic                              clk,
    input  logic                              rst_n,

    // Lockstep enable & containment control from checker
    input  logic                              lockstep_en_i,
    input  logic                              fault_halt_i,
    input  logic                              suppress_ext_commit_i,
    input  logic                              mask_axi_write_i,

    // Shared external inputs (delivered immediately to master, delayed to shadow)
    input  logic                              ext_irq_i,
    input  logic                              timer_irq_i,
    input  logic                              soft_irq_i,
    input  logic                              bus_resp_valid_i,
    input  logic [DATA_W-1:0]                 bus_resp_data_i,
    input  logic                              bus_resp_err_i,

    // Master core stimulus outputs (fed to master slice)
    output logic                              master_rst_n_o,
    output logic                              master_halt_o,
    output logic                              master_ext_irq_o,
    output logic                              master_timer_irq_o,
    output logic                              master_soft_irq_o,
    output logic                              master_bus_resp_valid_o,
    output logic [DATA_W-1:0]                 master_bus_resp_data_o,
    output logic                              master_bus_resp_err_o,

    // Shadow core stimulus outputs (delayed by SHADOW_DELAY_CYCLES, inverted polarity control)
    output logic                              shadow_rst_n_o,
    output logic                              shadow_halt_n_o,       // Inverted polarity control
    output logic                              shadow_ext_irq_n_o,    // Inverted polarity
    output logic                              shadow_timer_irq_n_o,  // Inverted polarity
    output logic                              shadow_soft_irq_n_o,   // Inverted polarity
    output logic                              shadow_bus_resp_valid_n_o,
    output logic [DATA_W-1:0]                 shadow_bus_resp_data_inv_o,
    output logic                              shadow_bus_resp_err_n_o,

    // Master core outputs (from master slice)
    input  logic                              master_retire_valid_i,
    input  logic [ADDR_W-1:0]                 master_retire_pc_i,
    input  logic [31:0]                       master_retire_insn_i,
    input  logic [4:0]                        master_wb_rd_i,
    input  logic [DATA_W-1:0]                 master_wb_data_i,
    input  logic                              master_axi_awvalid_i,
    input  logic [ADDR_W-1:0]                 master_axi_awaddr_i,
    input  logic                              master_axi_wvalid_i,
    input  logic [DATA_W-1:0]                 master_axi_wdata_i,
    input  logic                              master_axi_arvalid_i,
    input  logic [ADDR_W-1:0]                 master_axi_araddr_i,

    // Shadow core outputs (from shadow slice, inverted polarity / raw)
    input  logic                              shadow_retire_valid_i,
    input  logic [ADDR_W-1:0]                 shadow_retire_pc_i,
    input  logic [31:0]                       shadow_retire_insn_i,
    input  logic [4:0]                        shadow_wb_rd_i,
    input  logic [DATA_W-1:0]                 shadow_wb_data_i,
    input  logic                              shadow_axi_awvalid_i,
    input  logic [ADDR_W-1:0]                 shadow_axi_awaddr_i,
    input  logic                              shadow_axi_wvalid_i,
    input  logic [DATA_W-1:0]                 shadow_axi_wdata_i,
    input  logic                              shadow_axi_arvalid_i,
    input  logic [ADDR_W-1:0]                 shadow_axi_araddr_i,

    // Time-aligned streams exported to mosaic_lockstep_checker
    output logic                              aligned_valid_o,
    output logic                              aligned_master_retire_valid_o,
    output logic [ADDR_W-1:0]                 aligned_master_retire_pc_o,
    output logic [31:0]                       aligned_master_retire_insn_o,
    output logic [4:0]                        aligned_master_wb_rd_o,
    output logic [DATA_W-1:0]                 aligned_master_wb_data_o,
    output logic                              aligned_master_axi_awvalid_o,
    output logic [ADDR_W-1:0]                 aligned_master_axi_awaddr_o,

    output logic                              aligned_shadow_retire_valid_o,
    output logic [ADDR_W-1:0]                 aligned_shadow_retire_pc_o,
    output logic [31:0]                       aligned_shadow_retire_insn_o,
    output logic [4:0]                        aligned_shadow_wb_rd_o,
    output logic [DATA_W-1:0]                 aligned_shadow_wb_data_o,
    output logic                              aligned_shadow_axi_awvalid_o,
    output logic [ADDR_W-1:0]                 aligned_shadow_axi_awaddr_o,

    // External system bus / commit interface (master-only, gated by containment)
    output logic                              ext_commit_valid_o,
    output logic [ADDR_W-1:0]                 ext_commit_pc_o,
    output logic [31:0]                       ext_commit_insn_o,
    output logic [4:0]                        ext_commit_rd_o,
    output logic [DATA_W-1:0]                 ext_commit_data_o,
    output logic                              ext_axi_awvalid_o,
    output logic [ADDR_W-1:0]                 ext_axi_awaddr_o,
    output logic                              ext_axi_wvalid_o,
    output logic [DATA_W-1:0]                 ext_axi_wdata_o,
    output logic                              ext_axi_arvalid_o,
    output logic [ADDR_W-1:0]                 ext_axi_araddr_o
);

    // Master stimulus is immediate unless halted by fault containment
    assign master_rst_n_o          = rst_n;
    assign master_halt_o           = fault_halt_i;
    assign master_ext_irq_o        = ext_irq_i;
    assign master_timer_irq_o      = timer_irq_i;
    assign master_soft_irq_o       = soft_irq_i;
    assign master_bus_resp_valid_o = bus_resp_valid_i;
    assign master_bus_resp_data_o  = bus_resp_data_i;
    assign master_bus_resp_err_o   = bus_resp_err_i;

    // Input delay pipeline for shadow core (SHADOW_DELAY_CYCLES stages)
    logic [SHADOW_DELAY_CYCLES-1:0]              in_dly_valid_q;
    logic [SHADOW_DELAY_CYCLES-1:0]              in_dly_halt_q;
    logic [SHADOW_DELAY_CYCLES-1:0]              in_dly_ext_irq_q;
    logic [SHADOW_DELAY_CYCLES-1:0]              in_dly_timer_irq_q;
    logic [SHADOW_DELAY_CYCLES-1:0]              in_dly_soft_irq_q;
    logic [SHADOW_DELAY_CYCLES-1:0]              in_dly_bus_valid_q;
    logic [SHADOW_DELAY_CYCLES-1:0][DATA_W-1:0]  in_dly_bus_data_q;
    logic [SHADOW_DELAY_CYCLES-1:0]              in_dly_bus_err_q;

    // Master output delay pipeline so master outputs align with delayed shadow outputs
    logic [SHADOW_DELAY_CYCLES-1:0]              m_dly_ret_valid_q;
    logic [SHADOW_DELAY_CYCLES-1:0][ADDR_W-1:0]  m_dly_ret_pc_q;
    logic [SHADOW_DELAY_CYCLES-1:0][31:0]        m_dly_ret_insn_q;
    logic [SHADOW_DELAY_CYCLES-1:0][4:0]         m_dly_wb_rd_q;
    logic [SHADOW_DELAY_CYCLES-1:0][DATA_W-1:0]  m_dly_wb_data_q;
    logic [SHADOW_DELAY_CYCLES-1:0]              m_dly_awvalid_q;
    logic [SHADOW_DELAY_CYCLES-1:0][ADDR_W-1:0]  m_dly_awaddr_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            in_dly_valid_q     <= '0;
            in_dly_halt_q      <= '0;
            in_dly_ext_irq_q   <= '0;
            in_dly_timer_irq_q <= '0;
            in_dly_soft_irq_q  <= '0;
            in_dly_bus_valid_q <= '0;
            in_dly_bus_data_q  <= '0;
            in_dly_bus_err_q   <= '0;

            m_dly_ret_valid_q  <= '0;
            m_dly_ret_pc_q     <= '0;
            m_dly_ret_insn_q    <= '0;
            m_dly_wb_rd_q      <= '0;
            m_dly_wb_data_q    <= '0;
            m_dly_awvalid_q    <= '0;
            m_dly_awaddr_q     <= '0;
        end else begin
            in_dly_valid_q[0]     <= lockstep_en_i;
            in_dly_halt_q[0]      <= fault_halt_i;
            in_dly_ext_irq_q[0]   <= ext_irq_i;
            in_dly_timer_irq_q[0] <= timer_irq_i;
            in_dly_soft_irq_q[0]  <= soft_irq_i;
            in_dly_bus_valid_q[0] <= bus_resp_valid_i;
            in_dly_bus_data_q[0]  <= bus_resp_data_i;
            in_dly_bus_err_q[0]   <= bus_resp_err_i;

            m_dly_ret_valid_q[0]  <= master_retire_valid_i;
            m_dly_ret_pc_q[0]     <= master_retire_pc_i;
            m_dly_ret_insn_q[0]    <= master_retire_insn_i;
            m_dly_wb_rd_q[0]      <= master_wb_rd_i;
            m_dly_wb_data_q[0]    <= master_wb_data_i;
            m_dly_awvalid_q[0]    <= master_axi_awvalid_i;
            m_dly_awaddr_q[0]     <= master_axi_awaddr_i;

            for (int s = 1; s < int'(SHADOW_DELAY_CYCLES); s++) begin
                in_dly_valid_q[s]     <= in_dly_valid_q[s-1];
                in_dly_halt_q[s]      <= in_dly_halt_q[s-1];
                in_dly_ext_irq_q[s]   <= in_dly_ext_irq_q[s-1];
                in_dly_timer_irq_q[s] <= in_dly_timer_irq_q[s-1];
                in_dly_soft_irq_q[s]  <= in_dly_soft_irq_q[s-1];
                in_dly_bus_valid_q[s] <= in_dly_bus_valid_q[s-1];
                in_dly_bus_data_q[s]  <= in_dly_bus_data_q[s-1];
                in_dly_bus_err_q[s]   <= in_dly_bus_err_q[s-1];

                m_dly_ret_valid_q[s]  <= m_dly_ret_valid_q[s-1];
                m_dly_ret_pc_q[s]     <= m_dly_ret_pc_q[s-1];
                m_dly_ret_insn_q[s]    <= m_dly_ret_insn_q[s-1];
                m_dly_wb_rd_q[s]      <= m_dly_wb_rd_q[s-1];
                m_dly_wb_data_q[s]    <= m_dly_wb_data_q[s-1];
                m_dly_awvalid_q[s]    <= m_dly_awvalid_q[s-1];
                m_dly_awaddr_q[s]     <= m_dly_awaddr_q[s-1];
            end
        end
    end

    localparam int unsigned TOP = SHADOW_DELAY_CYCLES - 1;

    // Shadow stimulus uses delayed pipe (unless mutant disables delay diversity)
`ifdef MOSAIC_LOCKSTEP_MUTANT_ZERO_DELAY
    assign shadow_rst_n_o            = rst_n & lockstep_en_i;
    assign shadow_halt_n_o           = ~fault_halt_i;
    assign shadow_ext_irq_n_o        = ~ext_irq_i;
    assign shadow_timer_irq_n_o      = ~timer_irq_i;
    assign shadow_soft_irq_n_o       = ~soft_irq_i;
    assign shadow_bus_resp_valid_n_o = ~bus_resp_valid_i;
    assign shadow_bus_resp_data_inv_o= ~bus_resp_data_i;
    assign shadow_bus_resp_err_n_o   = ~bus_resp_err_i;
`else
    assign shadow_rst_n_o            = rst_n & in_dly_valid_q[TOP];
    assign shadow_halt_n_o           = ~(in_dly_halt_q[TOP] | fault_halt_i);
    assign shadow_ext_irq_n_o        = ~in_dly_ext_irq_q[TOP];
    assign shadow_timer_irq_n_o      = ~in_dly_timer_irq_q[TOP];
    assign shadow_soft_irq_n_o       = ~in_dly_soft_irq_q[TOP];
    assign shadow_bus_resp_valid_n_o = ~in_dly_bus_valid_q[TOP];
    assign shadow_bus_resp_data_inv_o= ~in_dly_bus_data_q[TOP];
    assign shadow_bus_resp_err_n_o   = ~in_dly_bus_err_q[TOP];
`endif

    // Aligned master vs shadow stream to checker
    assign aligned_valid_o               = lockstep_en_i & in_dly_valid_q[TOP];
`ifdef MOSAIC_LOCKSTEP_MUTANT_ZERO_DELAY
    assign aligned_master_retire_valid_o = master_retire_valid_i;
    assign aligned_master_retire_pc_o    = master_retire_pc_i;
    assign aligned_master_retire_insn_o  = master_retire_insn_i;
    assign aligned_master_wb_rd_o        = master_wb_rd_i;
    assign aligned_master_wb_data_o      = master_wb_data_i;
    assign aligned_master_axi_awvalid_o  = master_axi_awvalid_i;
    assign aligned_master_axi_awaddr_o   = master_axi_awaddr_i;
`else
    assign aligned_master_retire_valid_o = m_dly_ret_valid_q[TOP];
    assign aligned_master_retire_pc_o    = m_dly_ret_pc_q[TOP];
    assign aligned_master_retire_insn_o  = m_dly_ret_insn_q[TOP];
    assign aligned_master_wb_rd_o        = m_dly_wb_rd_q[TOP];
    assign aligned_master_wb_data_o      = m_dly_wb_data_q[TOP];
    assign aligned_master_axi_awvalid_o  = m_dly_awvalid_q[TOP];
    assign aligned_master_axi_awaddr_o   = m_dly_awaddr_q[TOP];
`endif

    assign aligned_shadow_retire_valid_o = shadow_retire_valid_i;
    assign aligned_shadow_retire_pc_o    = shadow_retire_pc_i;
    assign aligned_shadow_retire_insn_o  = shadow_retire_insn_i;
    assign aligned_shadow_wb_rd_o        = shadow_wb_rd_i;
    assign aligned_shadow_wb_data_o      = shadow_wb_data_i;
    assign aligned_shadow_axi_awvalid_o  = shadow_axi_awvalid_i;
    assign aligned_shadow_axi_awaddr_o   = shadow_axi_awaddr_i;

    // External forwarding: ONLY master drives external system, and containment gates commits/writes
    wire _unused_shadow_outputs = &{1'b0, shadow_axi_wvalid_i, shadow_axi_wdata_i,
                                    shadow_axi_arvalid_i, shadow_axi_araddr_i};

`ifdef MOSAIC_LOCKSTEP_MUTANT_LEAK_SHADOW_BUS
    assign ext_commit_valid_o = master_retire_valid_i | shadow_retire_valid_i;
    assign ext_axi_awvalid_o  = master_axi_awvalid_i  | shadow_axi_awvalid_i;
    assign ext_axi_wvalid_o   = master_axi_wvalid_i   | shadow_axi_wvalid_i;
`else
    assign ext_commit_valid_o = master_retire_valid_i & ~fault_halt_i & ~suppress_ext_commit_i;
    assign ext_axi_awvalid_o  = master_axi_awvalid_i  & ~fault_halt_i & ~mask_axi_write_i;
    assign ext_axi_wvalid_o   = master_axi_wvalid_i   & ~fault_halt_i & ~mask_axi_write_i;
`endif
    assign ext_commit_pc_o    = master_retire_pc_i;
    assign ext_commit_insn_o  = master_retire_insn_i;
    assign ext_commit_rd_o    = master_wb_rd_i;
    assign ext_commit_data_o  = master_wb_data_i;
    assign ext_axi_awaddr_o   = master_axi_awaddr_i;
    assign ext_axi_wdata_o    = master_axi_wdata_i;
    assign ext_axi_arvalid_o  = master_axi_arvalid_i & ~fault_halt_i;
    assign ext_axi_araddr_o   = master_axi_araddr_i;

endmodule
