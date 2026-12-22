// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mosaic_trimode_dcls_ctrl.sv -- Tri-Mode Pod Safety & Lockstep Controller
//                                (SPLIT <-> FUSED <-> DCLS LOCKSTEP)
//
// Extends MosaicRV's symmetric dual-slice Pod (`S0`, `S1`) into a hardware-
// enforced Tri-Mode architecture with zero checker-core duplication:
//   - Mode 0 (SPLIT / FS_INDEPENDENT):  2 independent cores (high concurrency)
//   - Mode 1 (FUSED / FS_FUSED_RUN):    1 unified 2x-wide core (high ST IPC)
//   - Mode 2 (LOCKSTEP / FS_LOCKSTEP_RUN): Dual-Core Lockstep (DCLS) with
//     configurable TIME_SKEW (default D=2 cycles) temporal diversity,
//     pre-publication external-store/bus clamping (I-089), and a
//     Carter-Schneider Totally Self-Checking (TSC) dual-rail checker (V-082).
//
// Safety Architecture:
//   1. 10-state Hamming(7,4) d_H >= 3 dual-rail FSM (`state_q` + `state_inv_q`).
//      Every pair among the 10 7-bit codewords has exact Hamming distance >= 3.
//      Any 1-bit or 2-bit SEU violating complement parity or valid codewords
//      clamps external bus publication on the same cycle (`bus_clamp_o = 1`)
//      and latches into `FS_SAFE_FAULT` until cold safety reset (`safety_rst_n_i`).
//   2. Upstream input stagger (`S0` live at T, `S1` delayed by TIME_SKEW cycles)
//      and outbound `S0` safety-signature hold buffer (delayed by TIME_SKEW cycles)
//      so `S0` (delayed) and `S1` (live) are compared bit-for-bit before any
//      external store/MMIO write escapes (`ext_store_valid_o`).
//   3. Zero-divergence entry (`FS_LOCKSTEP_SYNC`): masks external IRQs, pulses
//      staggered microarchitectural soft resets (`s0_uarch_rst_o` at T0,
//      `s1_uarch_rst_o` at T0 + TIME_SKEW), and isolates Tile-L0 banks
//      (`l0_snoop_en_o = 0`, `l0_lockstep_mode_o = 1`).
//   4. Sticky `lockstep_hard_lock_q` blocks `lockstep_exit_req_i` until cold reset
//      for safety-critical deployments requiring immutable lockstep.
//   5. Online BIST / fault-injection hooks (`selftest_en_i`, `inj_err_i`,
//      `inj_field_sel_i`, `inj_fsm_seu_i`) verify 100% fault containment.
// ============================================================================
`default_nettype none

module mosaic_trimode_dcls_ctrl #(
    parameter int unsigned TIME_SKEW = 2,   // Temporal diversity skew (cycles, 1..12)
    parameter int unsigned IRQ_W     = 16,
    parameter int unsigned XLEN      = 64,
    parameter int unsigned RET_W     = 1,   // Retire lanes compared per cycle (1 or 4 for W4)
    // A mode-dependent external checker uses the registered state's mode.
    // Its wrapper masks the public mode with safe_fault_o on a live fault.
    parameter bit STATE_MODE_OUTPUT = 1'b0
) (
    input  logic                 clk_i,
    input  logic                 safety_rst_n_i,     // Cold safety reset (only exit from FS_SAFE_FAULT)

    // --------------------------------------------------------- Mode Requests
    input  logic                 fuse_req_i,
    input  logic                 split_req_i,
    input  logic                 lockstep_req_i,
    input  logic                 lockstep_exit_req_i,
    input  logic                 lockstep_hard_lock_i, // Latched sticky once locked
    input  logic                 sw_coop_ack_i,
    input  logic [7:0]           pending_obligations_i,
    input  logic [15:0]          h0_asid_i,
    input  logic [15:0]          h1_asid_i,
    input  logic                 s0_inflight_busy_i,
    input  logic                 s1_inflight_busy_i,
    input  logic                 sync_state_done_i,    // Arch snapshot staggered stream complete

    // ------------------------------------------------ Upstream Pod Inputs (Raw)
    input  logic [IRQ_W-1:0]     pod_irq_vec_i,
    input  logic [63:0]          pod_mtime_i,
    input  logic                 pod_imem_rsp_v_i,
    input  logic [63:0]          pod_imem_rsp_data_i,
    input  logic                 pod_dmem_rsp_v_i,
    input  logic [63:0]          pod_dmem_rsp_data_i,

    // Staggered outputs to S0 (live) and S1 (delayed by TIME_SKEW in lockstep)
    output logic [IRQ_W-1:0]     s0_irq_vec_o,
    output logic [63:0]          s0_mtime_o,
    output logic                 s0_imem_rsp_v_o,
    output logic [63:0]          s0_imem_rsp_data_o,
    output logic                 s0_dmem_rsp_v_o,
    output logic [63:0]          s0_dmem_rsp_data_o,

    output logic [IRQ_W-1:0]     s1_irq_vec_o,
    output logic [63:0]          s1_mtime_o,
    output logic                 s1_imem_rsp_v_o,
    output logic [63:0]          s1_imem_rsp_data_o,
    output logic                 s1_dmem_rsp_v_o,
    output logic [63:0]          s1_dmem_rsp_data_o,

    // ---------------------------------------- S0 / S1 Safety Comparison Taps
    input  logic [RET_W-1:0]      s0_retire_valid_i,
    input  logic [RET_W*XLEN-1:0] s0_retire_pc_i,
    input  logic [RET_W*5-1:0]    s0_retire_rd_i,
    input  logic [RET_W*XLEN-1:0] s0_retire_val_i,
    input  logic                  s0_store_valid_i,
    input  logic [XLEN-1:0]       s0_store_addr_i,
    input  logic [XLEN-1:0]       s0_store_data_i,
    input  logic [7:0]            s0_store_strb_i,
    input  logic                  s0_store_dirty_wb_i = 1'b0,
    input  logic                  s0_csr_we_i,
    input  logic [11:0]           s0_csr_addr_i,
    input  logic [XLEN-1:0]       s0_csr_val_i,
    input  logic                  s0_trap_valid_i,
    input  logic [5:0]            s0_trap_cause_i,
    input  logic                  s0_chimera_oob_i,

    input  logic [RET_W-1:0]      s1_retire_valid_i,
    input  logic [RET_W*XLEN-1:0] s1_retire_pc_i,
    input  logic [RET_W*5-1:0]    s1_retire_rd_i,
    input  logic [RET_W*XLEN-1:0] s1_retire_val_i,
    input  logic                  s1_store_valid_i,
    input  logic [XLEN-1:0]       s1_store_addr_i,
    input  logic [XLEN-1:0]       s1_store_data_i,
    input  logic [7:0]            s1_store_strb_i,
    input  logic                  s1_store_dirty_wb_i = 1'b0,
    input  logic                  s1_csr_we_i,
    input  logic [11:0]           s1_csr_addr_i,
    input  logic [XLEN-1:0]       s1_csr_val_i,
    input  logic                  s1_trap_valid_i,
    input  logic [5:0]            s1_trap_cause_i,
    input  logic                  s1_chimera_oob_i,

    // External safety monitor alarm (ECC DBE, coherence sentinel or Pod VPU).
    input  logic                 ecc_dbe_i,

    // ----------------------------------------- Online BIST / Fault Injection
    input  logic                 selftest_en_i,
    input  logic                 inj_err_i,
    input  logic [2:0]           inj_field_sel_i,   // 0=PC,1=val,2=st_addr,3=st_data,4=st_strb,5=csr,6=trap,7=oob
    input  logic                 inj_fsm_seu_i,     // Inject 1-bit SEU into FSM dual-rail check

    // -------------------------------------- Pre-Publication Gated Bus Outputs
    output logic                 ext_store_valid_o,
    output logic [XLEN-1:0]      ext_store_addr_o,
    output logic [XLEN-1:0]      ext_store_data_o,
    output logic [7:0]           ext_store_strb_o,

    // ------------------------------------- Pod Control & Safety Status Outputs
    output logic [6:0]           fsm_state_code_o,
    output logic [2:0]           legacy_fusion_state_o, // Compatible with mosaic_tile_l0_pod_coh
    output logic [1:0]           active_mode_o,         // 0=SPLIT, 1=FUSED, 2=LOCKSTEP, 3=SAFE_FAULT
    output logic                 admit_hold_o,
    output logic                 s0_admit_hold_o,
    output logic                 s1_admit_hold_o,
    output logic                 s0_uarch_rst_o,
    output logic                 s1_uarch_rst_o,
    output logic                 irq_mask_o,
    output logic                 l0_flash_inv_o,
    output logic                 l0_snoop_en_o,
    output logic                 l0_lockstep_mode_o,
    output logic                 pred_lockstep_clear_o,
    output logic                 bus_clamp_o,
    output logic                 safe_fault_o,
    output logic                 lockstep_locked_o,
    output logic                 protocol_reject_o,
    output logic [1:0]           err_dr_o,              // TSC dual-rail: 01/10 healthy, 00/11 FAULT
    output logic [7:0]           fault_cause_mask_o,    // Latched bitmask of detected fault channel(s)
    output logic [31:0]          o_lockstep_cyc_o,
    output logic [31:0]          o_fault_cnt_o
`ifdef FORMAL
    ,
    // Formal-only zero-overhead state observability (absent in synthesis/STA!)
    output logic [6:0]           f_state_inv_o,
    output logic                 f_codeword_ok_o,
    output logic                 f_chk_armed_o,
    output logic                 f_d0_st_v_o,
    output logic [XLEN-1:0]      f_d0_st_addr_o,
    output logic [XLEN-1:0]      f_d0_st_data_o,
    output logic [7:0]           f_d0_st_strb_o,
    output logic                 f_d0_st_dirty_wb_o,
    output logic [XLEN-1:0]      f_c1_st_addr_o,
    output logic [XLEN-1:0]      f_c1_st_data_o,
    output logic [7:0]           f_c1_st_strb_o,
    output logic                 f_cmp_mismatch_o,
    output logic                 f_any_safety_fault_o
`endif
);

    localparam int unsigned EFF_SKEW    = (TIME_SKEW >= 1) ? TIME_SKEW : 1;
    localparam int unsigned EFF_RET_W   = (RET_W >= 1) ? RET_W : 1;
    localparam int unsigned SYNC_TARGET = EFF_SKEW + 2;
    localparam int unsigned STEP_W      = ($clog2(EFF_SKEW + 4) < 3) ? 3 : $clog2(EFF_SKEW + 4);
    localparam logic [STEP_W-1:0] STEP_ONE        = STEP_W'(1);
    localparam logic [STEP_W-1:0] STEP_S1_RST     = STEP_W'(1 + EFF_SKEW);
    localparam logic [STEP_W-1:0] STEP_SYNC_DONE  = STEP_W'(SYNC_TARGET);
    localparam logic [STEP_W-1:0] STEP_SKEW_M1    = STEP_W'(EFF_SKEW - 1);
    localparam logic [STEP_W-1:0] STEP_SKEW       = STEP_W'(EFF_SKEW);

    // -------------------------------------------------------------------------
    // 10-State Systematic Hamming(7,4) d_H >= 3 Safe Codewords (7-bit)
    // Note: Exact binary coding bound A(6,3) = 8 < 10, so 7 bits are required
    // for 10 states with true pairwise d_H >= 3 (all 45 pairs verified >= 3).
    // Generator: {d3, d2, d1, d0, d3^d2^d1, d3^d2^d0, d3^d1^d0}.
    // -------------------------------------------------------------------------
    localparam logic [6:0] FS_INDEPENDENT   = 7'b0000_000;
    localparam logic [6:0] FS_STOP_ADMIT    = 7'b0001_011;
    localparam logic [6:0] FS_DRAIN_EXPORT  = 7'b0010_101;
    localparam logic [6:0] FS_FUSED_RUN     = 7'b0011_110;
    localparam logic [6:0] FS_SPLIT_DRAIN   = 7'b0100_110;
    localparam logic [6:0] FS_RESTORE       = 7'b0101_101;
    localparam logic [6:0] FS_LOCKSTEP_SYNC = 7'b0110_011;
    localparam logic [6:0] FS_LOCKSTEP_RUN  = 7'b0111_000;
    localparam logic [6:0] FS_LOCKSTEP_EXIT = 7'b1000_111;
    localparam logic [6:0] FS_SAFE_FAULT    = 7'b1111_111;

    // Dual-rail FSM state registers (`state_inv_q` strictly holds `~state_q`).
    // `keep` + `fsm_encoding="none"` prevent synthesis from re-encoding or
    // merging the redundant complement rail.
    (* keep = "true", fsm_encoding = "none" *) logic [6:0] state_q;
    (* keep = "true", fsm_encoding = "none" *) logic [6:0] state_inv_q;
    logic [6:0]          state_n;
    logic                lockstep_hard_lock_q;
    logic                protocol_reject_q;
    logic [STEP_W-1:0]   sync_step_q;
    logic [STEP_W-1:0]   exit_step_q;
    logic [STEP_W-1:0]   exit_quiet_q;
    logic                tsc_phase_q;
    logic [7:0]          fault_cause_q;
    logic [31:0]         lockstep_cyc_q;
    logic [31:0]         fault_cnt_q;

    // -------------------------------------------------------------------------
    // FSM Dual-Rail & Codeword Integrity Check (SEU Detection)
    // -------------------------------------------------------------------------
    logic [6:0] eff_state_inv_c;
    logic       codeword_ok_c;
    logic       comp_ok_c;
    logic       fsm_seu_err_c;

    assign eff_state_inv_c = inj_fsm_seu_i ? (state_inv_q ^ 7'b000_0001) : state_inv_q;
    assign comp_ok_c       = ((state_q ^ eff_state_inv_c) == 7'b111_1111);

    always_comb begin : comb_codeword_chk
        case (state_q)
            FS_INDEPENDENT,
            FS_STOP_ADMIT,
            FS_DRAIN_EXPORT,
            FS_FUSED_RUN,
            FS_SPLIT_DRAIN,
            FS_RESTORE,
            FS_LOCKSTEP_SYNC,
            FS_LOCKSTEP_RUN,
            FS_LOCKSTEP_EXIT,
            FS_SAFE_FAULT: codeword_ok_c = 1'b1;
            default:       codeword_ok_c = 1'b0;
        endcase
    end
    assign fsm_seu_err_c = !comp_ok_c || !codeword_ok_c;

    // -------------------------------------------------------------------------
    // Upstream Input Temporal Stagger Pipeline (S0 live, S1 delayed by EFF_SKEW)
    // -------------------------------------------------------------------------
    localparam int unsigned IN_PKT_W = IRQ_W + 64 + 1 + 64 + 1 + 64;
    logic [IN_PKT_W-1:0] in_raw_c;
    logic [IN_PKT_W-1:0] in_pipe_q [0:EFF_SKEW-1];
    logic [IN_PKT_W-1:0] s1_in_sel_c;

    logic in_lockstep_pipe_c;
    logic lockstep_active_c;
    assign lockstep_active_c  = (state_q == FS_LOCKSTEP_RUN) ||
                                (state_q == FS_LOCKSTEP_EXIT);
    assign in_lockstep_pipe_c = lockstep_active_c ||
                                (state_q == FS_LOCKSTEP_SYNC);

    wire [IRQ_W-1:0] masked_irq_c     = irq_mask_o ? {IRQ_W{1'b0}} : pod_irq_vec_i;
    wire             sync_rsp_mask_c  = (state_q == FS_LOCKSTEP_SYNC);
    wire             eff_imem_rsp_v_c = sync_rsp_mask_c ? 1'b0 : pod_imem_rsp_v_i;
    wire             eff_dmem_rsp_v_c = sync_rsp_mask_c ? 1'b0 : pod_dmem_rsp_v_i;
    assign in_raw_c = {masked_irq_c, pod_mtime_i, eff_imem_rsp_v_c, pod_imem_rsp_data_i,
                       eff_dmem_rsp_v_c, pod_dmem_rsp_data_i};

    // Power OI-7: gate input stagger pipeline so SPLIT/FUSED modes have zero FF switching;
    // clear pipeline during FS_LOCKSTEP_SYNC so S1 receives zero stale SYNC responses.
    always_ff @(posedge clk_i or negedge safety_rst_n_i) begin : ff_in_stagger
        if (!safety_rst_n_i) begin
            for (int unsigned d = 0; d < EFF_SKEW; d = d + 1) begin
                in_pipe_q[d] <= {IN_PKT_W{1'b0}};
            end
        end else if (in_lockstep_pipe_c) begin
            if (state_q == FS_LOCKSTEP_SYNC) begin
                for (int unsigned d = 0; d < EFF_SKEW; d = d + 1) begin
                    in_pipe_q[d] <= {IN_PKT_W{1'b0}};
                end
            end else begin
                in_pipe_q[0] <= in_raw_c;
                for (int unsigned d = 1; d < EFF_SKEW; d = d + 1) begin
                    in_pipe_q[d] <= in_pipe_q[d - 1];
                end
            end
        end
    end

    assign s0_irq_vec_o       = masked_irq_c;
    assign s0_mtime_o         = pod_mtime_i;
    assign s0_imem_rsp_v_o    = eff_imem_rsp_v_c;
    assign s0_imem_rsp_data_o = pod_imem_rsp_data_i;
    assign s0_dmem_rsp_v_o    = eff_dmem_rsp_v_c;
    assign s0_dmem_rsp_data_o = pod_dmem_rsp_data_i;

    assign s1_in_sel_c        = (state_q == FS_LOCKSTEP_SYNC) ? {IN_PKT_W{1'b0}}
                              : (lockstep_active_c            ? in_pipe_q[EFF_SKEW - 1] : in_raw_c);
    assign {s1_irq_vec_o, s1_mtime_o, s1_imem_rsp_v_o, s1_imem_rsp_data_o,
            s1_dmem_rsp_v_o, s1_dmem_rsp_data_o} = s1_in_sel_c;

    // -------------------------------------------------------------------------
    // Outbound S0 Safety-Signature Hold Buffer (Delayed by EFF_SKEW to match S1)
    // -------------------------------------------------------------------------
    localparam int unsigned RET_SIG_W = EFF_RET_W * (1 + XLEN + 5 + XLEN);
    localparam int unsigned SIG_W     = RET_SIG_W + 1 + XLEN + XLEN + 8 + 1 + 1 + 12 + XLEN + 1 + 6 + 1;
    logic [SIG_W-1:0]    s0_sig_raw_c;
    logic [SIG_W-1:0]    s0_sig_pipe_q [0:EFF_SKEW-1];
    logic [EFF_SKEW-1:0] s0_sig_armed_q;
    logic                exit_drain_done_c;

    assign s0_sig_raw_c = {
        s0_retire_valid_i, s0_retire_pc_i, s0_retire_rd_i, s0_retire_val_i,
        s0_store_valid_i, s0_store_addr_i, s0_store_data_i, s0_store_strb_i, s0_store_dirty_wb_i,
        s0_csr_we_i, s0_csr_addr_i, s0_csr_val_i,
        s0_trap_valid_i, s0_trap_cause_i, s0_chimera_oob_i
    };

    // Keep s0_sig_pipe_q shifting through FS_LOCKSTEP_EXIT so S1 drains all
    // EFF_SKEW in-flight S0 signatures/stores before clearing and returning to SPLIT.
    always_ff @(posedge clk_i or negedge safety_rst_n_i) begin : ff_s0_sig_delay
        if (!safety_rst_n_i) begin
            s0_sig_armed_q <= {EFF_SKEW{1'b0}};
            for (int unsigned d = 0; d < EFF_SKEW; d = d + 1) begin
                s0_sig_pipe_q[d] <= {SIG_W{1'b0}};
            end
        end else if (!lockstep_active_c || ((state_q == FS_LOCKSTEP_EXIT) && exit_drain_done_c)) begin
            if (|s0_sig_armed_q) begin
                s0_sig_armed_q <= {EFF_SKEW{1'b0}};
                for (int unsigned d = 0; d < EFF_SKEW; d = d + 1) begin
                    s0_sig_pipe_q[d] <= {SIG_W{1'b0}};
                end
            end
        end else begin
            s0_sig_armed_q[0] <= 1'b1;
            s0_sig_pipe_q[0]  <= s0_sig_raw_c;
            for (int unsigned d = 1; d < EFF_SKEW; d = d + 1) begin
                s0_sig_armed_q[d] <= s0_sig_armed_q[d - 1];
                s0_sig_pipe_q[d]  <= s0_sig_pipe_q[d - 1];
            end
        end
    end

    // Unpack delayed S0 signature (aligned to live S1 cycle!)
    logic [EFF_RET_W-1:0]      d0_ret_v;
    logic [EFF_RET_W*XLEN-1:0] d0_ret_pc;
    logic [EFF_RET_W*5-1:0]    d0_ret_rd;
    logic [EFF_RET_W*XLEN-1:0] d0_ret_val;
    logic                      d0_st_v;
    logic [XLEN-1:0]           d0_st_addr;
    logic [XLEN-1:0]           d0_st_data;
    logic [7:0]                d0_st_strb;
    logic                      d0_st_dirty_wb;
    logic                      d0_csr_we;
    logic [11:0]               d0_csr_addr;
    logic [XLEN-1:0]           d0_csr_val;
    logic                      d0_trap_v;
    logic [5:0]                d0_trap_cause;
    logic                      d0_oob;

    assign {
        d0_ret_v, d0_ret_pc, d0_ret_rd, d0_ret_val,
        d0_st_v, d0_st_addr, d0_st_data, d0_st_strb, d0_st_dirty_wb,
        d0_csr_we, d0_csr_addr, d0_csr_val,
        d0_trap_v, d0_trap_cause, d0_oob
    } = s0_sig_pipe_q[EFF_SKEW - 1];

    // -------------------------------------------------------------------------
    // Bit-Exact Lockstep Comparison + Carter-Schneider TSC Dual-Rail Checker
    // -------------------------------------------------------------------------
    logic chk_armed_c;
    logic err_ret_c, err_st_c, err_csr_c, err_trap_c, err_oob_c;
    logic cmp_mismatch_c;
    logic s1_arming_spurious_c;
    logic any_safety_fault_c;
    logic [7:0] fault_vec_c;

    assign chk_armed_c = lockstep_active_c && s0_sig_armed_q[EFF_SKEW - 1];

    // Power OI-7: operand-isolate the 350b+ comparator inputs with chk_armed_c so
    // SPLIT and FUSED modes induce zero comparator switching.
    wire [EFF_RET_W-1:0]      gd0_ret_v     = chk_armed_c ? d0_ret_v          : {EFF_RET_W{1'b0}};
    wire [EFF_RET_W*XLEN-1:0] gd0_ret_pc    = chk_armed_c ? d0_ret_pc         : {(EFF_RET_W*XLEN){1'b0}};
    wire [EFF_RET_W*5-1:0]    gd0_ret_rd    = chk_armed_c ? d0_ret_rd         : {(EFF_RET_W*5){1'b0}};
    wire [EFF_RET_W*XLEN-1:0] gd0_ret_val   = chk_armed_c ? d0_ret_val        : {(EFF_RET_W*XLEN){1'b0}};
    wire                      gd0_st_v      = chk_armed_c ? d0_st_v           : 1'b0;
    wire [XLEN-1:0]           gd0_st_addr   = chk_armed_c ? d0_st_addr        : {XLEN{1'b0}};
    wire [XLEN-1:0]           gd0_st_data   = chk_armed_c ? d0_st_data        : {XLEN{1'b0}};
    wire [7:0]                gd0_st_strb   = chk_armed_c ? d0_st_strb        : 8'd0;
    wire                      gd0_csr_we    = chk_armed_c ? d0_csr_we         : 1'b0;
    wire [11:0]               gd0_csr_addr  = chk_armed_c ? d0_csr_addr       : 12'd0;
    wire [XLEN-1:0]           gd0_csr_val   = chk_armed_c ? d0_csr_val        : {XLEN{1'b0}};
    wire                      gd0_trap_v    = chk_armed_c ? d0_trap_v         : 1'b0;
    wire [5:0]                gd0_trap_c    = chk_armed_c ? d0_trap_cause     : 6'd0;
    wire                      gd0_oob       = chk_armed_c ? d0_oob            : 1'b0;

    wire [EFF_RET_W-1:0]      g1_ret_v      = chk_armed_c ? s1_retire_valid_i : {EFF_RET_W{1'b0}};
    wire [EFF_RET_W*XLEN-1:0] g1_ret_pc     = chk_armed_c ? s1_retire_pc_i    : {(EFF_RET_W*XLEN){1'b0}};
    wire [EFF_RET_W*5-1:0]    g1_ret_rd     = chk_armed_c ? s1_retire_rd_i    : {(EFF_RET_W*5){1'b0}};
    wire [EFF_RET_W*XLEN-1:0] g1_ret_val    = chk_armed_c ? s1_retire_val_i   : {(EFF_RET_W*XLEN){1'b0}};
    wire                      g1_st_v       = chk_armed_c ? s1_store_valid_i  : 1'b0;
    wire [XLEN-1:0]           g1_st_addr    = chk_armed_c ? s1_store_addr_i   : {XLEN{1'b0}};
    wire [XLEN-1:0]           g1_st_data    = chk_armed_c ? s1_store_data_i   : {XLEN{1'b0}};
    wire [7:0]                g1_st_strb    = chk_armed_c ? s1_store_strb_i   : 8'd0;
    wire                      g1_csr_we     = chk_armed_c ? s1_csr_we_i       : 1'b0;
    wire [11:0]               g1_csr_addr   = chk_armed_c ? s1_csr_addr_i     : 12'd0;
    wire [XLEN-1:0]           g1_csr_val    = chk_armed_c ? s1_csr_val_i      : {XLEN{1'b0}};
    wire                      g1_trap_v     = chk_armed_c ? s1_trap_valid_i   : 1'b0;
    wire [5:0]                g1_trap_c     = chk_armed_c ? s1_trap_cause_i   : 6'd0;
    wire                      g1_oob        = chk_armed_c ? s1_chimera_oob_i  : 1'b0;

    // Optional BIST / fault injection on S1 comparison path (V-082)
    wire inj_act_c = chk_armed_c && inj_err_i && (selftest_en_i || lockstep_active_c);
    wire [EFF_RET_W*XLEN-1:0] c1_ret_pc  = (inj_act_c && (inj_field_sel_i == 3'd0))
                                         ? (g1_ret_pc  ^ {{(EFF_RET_W*XLEN-1){1'b0}}, 1'b1}) : g1_ret_pc;
    wire [EFF_RET_W*XLEN-1:0] c1_ret_val = (inj_act_c && (inj_field_sel_i == 3'd1))
                                         ? (g1_ret_val ^ {{(EFF_RET_W*XLEN-1){1'b0}}, 1'b1}) : g1_ret_val;
    wire [XLEN-1:0]           c1_st_addr = (inj_act_c && (inj_field_sel_i == 3'd2))
                                         ? (g1_st_addr ^ {{(XLEN-1){1'b0}}, 1'b1})           : g1_st_addr;
    wire [XLEN-1:0]           c1_st_data = (inj_act_c && (inj_field_sel_i == 3'd3))
                                         ? (g1_st_data ^ {{(XLEN-1){1'b0}}, 1'b1})           : g1_st_data;
    wire [7:0]                c1_st_strb = (inj_act_c && (inj_field_sel_i == 3'd4))
                                         ? (g1_st_strb ^ 8'h01)                              : g1_st_strb;
    wire [XLEN-1:0]           c1_csr_val = (inj_act_c && (inj_field_sel_i == 3'd5))
                                         ? (g1_csr_val ^ {{(XLEN-1){1'b0}}, 1'b1})           : g1_csr_val;
    wire [5:0]                c1_trap_c  = (inj_act_c && (inj_field_sel_i == 3'd6))
                                         ? (g1_trap_c  ^ 6'h01)                              : g1_trap_c;
    wire                      c1_oob     = (inj_act_c && (inj_field_sel_i == 3'd7))
                                         ? !g1_oob                                           : g1_oob;

    // Parallel per-lane retire comparator covering all EFF_RET_W lanes (W1 or W4)
    logic [EFF_RET_W-1:0] err_ret_lane_c;
    generate
        for (genvar gl = 0; gl < EFF_RET_W; gl = gl + 1) begin : g_ret_cmp
            wire            l_d0_v   = gd0_ret_v[gl];
            wire            l_g1_v   = g1_ret_v[gl];
            wire [XLEN-1:0] l_d0_pc  = gd0_ret_pc[gl*XLEN +: XLEN];
            wire [XLEN-1:0] l_c1_pc  = c1_ret_pc[gl*XLEN +: XLEN];
            wire [4:0]      l_d0_rd  = gd0_ret_rd[gl*5 +: 5];
            wire [4:0]      l_g1_rd  = g1_ret_rd[gl*5 +: 5];
            wire [XLEN-1:0] l_d0_val = gd0_ret_val[gl*XLEN +: XLEN];
            wire [XLEN-1:0] l_c1_val = c1_ret_val[gl*XLEN +: XLEN];
            assign err_ret_lane_c[gl] = (l_d0_v != l_g1_v) ||
                                        (l_d0_v && ((l_d0_pc != l_c1_pc) ||
                                                    (l_d0_rd != l_g1_rd) ||
                                                    (l_d0_val != l_c1_val)));
        end
    endgenerate

    assign err_ret_c  = |err_ret_lane_c;
    assign err_st_c   = (gd0_st_v  != g1_st_v) ||
                        (gd0_st_v  && ((gd0_st_addr != c1_st_addr) || (gd0_st_data != c1_st_data) || (gd0_st_strb != c1_st_strb) ||
                                       (d0_st_dirty_wb != s1_store_dirty_wb_i)));
    assign err_csr_c  = (gd0_csr_we != g1_csr_we) ||
                        (gd0_csr_we && ((gd0_csr_addr != g1_csr_addr) || (gd0_csr_val != c1_csr_val)));
    assign err_trap_c = (gd0_trap_v != g1_trap_v) ||
                        (gd0_trap_v && (gd0_trap_c != c1_trap_c));
    assign err_oob_c  = (gd0_oob != c1_oob);

    // Note: during selftest_en_i, allow fault injection even if retire/store valid are 0
    logic selftest_inj_c;
    assign selftest_inj_c = selftest_en_i && inj_err_i && lockstep_active_c;

    // Flag any spurious S1 retire/store/CSR/trap/OOB activity during initial EFF_SKEW arming
    wire arming_c = lockstep_active_c && !chk_armed_c;
    assign s1_arming_spurious_c = arming_c &&
                                  ((|s1_retire_valid_i) || s1_store_valid_i ||
                                   s1_csr_we_i || s1_trap_valid_i || s1_chimera_oob_i);

    assign cmp_mismatch_c     = chk_armed_c && (err_ret_c || err_st_c || err_csr_c || err_trap_c || err_oob_c || selftest_inj_c);
    assign any_safety_fault_c = fsm_seu_err_c || cmp_mismatch_c || s1_arming_spurious_c || (ecc_dbe_i && in_lockstep_pipe_c);

    assign fault_vec_c = {
        fsm_seu_err_c,
        ecc_dbe_i && in_lockstep_pipe_c,
        (chk_armed_c && err_oob_c)  || (arming_c && s1_chimera_oob_i),
        (chk_armed_c && err_trap_c) || (arming_c && s1_trap_valid_i),
        (chk_armed_c && err_csr_c)  || (arming_c && s1_csr_we_i),
        (chk_armed_c && err_st_c)   || (arming_c && s1_store_valid_i),
        (chk_armed_c && err_ret_c)  || (arming_c && (|s1_retire_valid_i)),
        chk_armed_c && selftest_inj_c
    };

    // Dual-rail TSC checker output:
    //   Healthy -> alternates 2'b01 / 2'b10 (live heartbeat defeats stuck-at-faults)
    //   Fault   -> collapses to 2'b00 or 2'b11 (non-codeword alarm!)
    wire fault_live_or_latched_c = (state_q == FS_SAFE_FAULT) || any_safety_fault_c;
    assign err_dr_o = fault_live_or_latched_c
                    ? (fsm_seu_err_c ? 2'b11 : 2'b00)
                    : (tsc_phase_q   ? 2'b10 : 2'b01);

    // -------------------------------------------------------------------------
    // Pre-Publication External Bus Gate (I-089: Zero Corrupted Store Escape!)
    // Active across both FS_LOCKSTEP_RUN and FS_LOCKSTEP_EXIT drain window!
    // -------------------------------------------------------------------------
`ifdef MOSAIC_DCLS_MUTANT_BYPASS_GATE
    // NEGATIVE CONTROL MUTANT: bypass lockstep mismatch clamp on external store!
    assign bus_clamp_o       = (state_q == FS_SAFE_FAULT);
    assign ext_store_valid_o = lockstep_active_c
                             ? (chk_armed_c && d0_st_v)
                             : ((state_q == FS_INDEPENDENT || state_q == FS_FUSED_RUN) && s0_store_valid_i);
`else
    assign bus_clamp_o       = fault_live_or_latched_c;
    assign ext_store_valid_o = bus_clamp_o ? 1'b0
                             : (lockstep_active_c
                                ? (chk_armed_c && d0_st_v && s1_store_valid_i && !cmp_mismatch_c)
                                : (((state_q == FS_INDEPENDENT) || (state_q == FS_FUSED_RUN)) && s0_store_valid_i));
`endif
    assign ext_store_addr_o  = lockstep_active_c ? d0_st_addr : s0_store_addr_i;
    assign ext_store_data_o  = lockstep_active_c ? d0_st_data : s0_store_data_i;
    assign ext_store_strb_o  = lockstep_active_c ? d0_st_strb : s0_store_strb_i;

    // -------------------------------------------------------------------------
    // Next-State Logic (10-State Safe FSM)
    // -------------------------------------------------------------------------
    wire both_idle_c      = !s0_inflight_busy_i && !s1_inflight_busy_i;
    wire asid_match_c     = (h0_asid_i == h1_asid_i);
    wire fuse_allowed_c   = fuse_req_i && sw_coop_ack_i && asid_match_c && (pending_obligations_i == 8'd0);
    wire lockstep_exit_c  = lockstep_exit_req_i && !lockstep_hard_lock_q && !lockstep_hard_lock_i;

    wire s0_sig_active_c  = (|s0_retire_valid_i) || s0_store_valid_i ||
                            s0_csr_we_i || s0_trap_valid_i || s0_chimera_oob_i;
    wire s0_exit_quiet_c  = !s0_inflight_busy_i && !s0_sig_active_c;
    assign exit_drain_done_c = chk_armed_c && both_idle_c && s0_exit_quiet_c &&
                               (exit_step_q  >= STEP_SKEW_M1) &&
                               (exit_quiet_q >= STEP_SKEW_M1);

    logic reject_c;

    always_comb begin : comb_fsm_next
        state_n  = state_q;
        reject_c = 1'b0;

        if (any_safety_fault_c || (state_q == FS_SAFE_FAULT)) begin
            state_n = FS_SAFE_FAULT;
        end else begin
            case (state_q)
                FS_INDEPENDENT: begin
                    // Safety-first tie-break: lockstep_req_i strictly beats fuse_req_i!
                    if (lockstep_req_i) begin
                        if (pending_obligations_i == 8'd0) begin
                            state_n = FS_LOCKSTEP_SYNC;
                        end else begin
                            reject_c = 1'b1;
                        end
                    end else if (fuse_req_i) begin
                        if (fuse_allowed_c) begin
                            state_n = FS_STOP_ADMIT;
                        end else begin
                            reject_c = 1'b1;
                        end
                    end
                end

                FS_STOP_ADMIT: begin
                    if (both_idle_c) state_n = FS_DRAIN_EXPORT;
                end

                FS_DRAIN_EXPORT: begin
                    state_n = FS_FUSED_RUN;
                end

                FS_FUSED_RUN: begin
                    if (split_req_i || lockstep_req_i) begin
                        state_n = FS_SPLIT_DRAIN;
                    end
                end

                FS_SPLIT_DRAIN: begin
                    if (both_idle_c) state_n = FS_RESTORE;
                end

                FS_RESTORE: begin
                    state_n = FS_INDEPENDENT;
                end

                FS_LOCKSTEP_SYNC: begin
                    // Require staggered uarch soft-reset window (>= EFF_SKEW + 2) after drain + sync_state_done_i
                    if ((sync_step_q >= STEP_SYNC_DONE) && sync_state_done_i && both_idle_c) begin
                        state_n = FS_LOCKSTEP_RUN;
                    end
                end

                FS_LOCKSTEP_RUN: begin
                    if (lockstep_exit_req_i) begin
                        if (lockstep_exit_c) begin
                            state_n = FS_LOCKSTEP_EXIT;
                        end else begin
                            reject_c = 1'b1;
                        end
                    end
                end

                FS_LOCKSTEP_EXIT: begin
                    if (exit_drain_done_c) state_n = FS_INDEPENDENT;
                end

                default: begin
                    state_n = FS_SAFE_FAULT;
                end
            endcase
        end
    end

    always_ff @(posedge clk_i or negedge safety_rst_n_i) begin : ff_fsm_state
        if (!safety_rst_n_i) begin
            state_q              <= FS_INDEPENDENT;
            state_inv_q          <= ~FS_INDEPENDENT;
            lockstep_hard_lock_q <= 1'b0;
            protocol_reject_q    <= 1'b0;
            sync_step_q          <= {STEP_W{1'b0}};
            exit_step_q          <= {STEP_W{1'b0}};
            exit_quiet_q         <= {STEP_W{1'b0}};
            tsc_phase_q          <= 1'b0;
            fault_cause_q        <= 8'd0;
            lockstep_cyc_q       <= 32'd0;
            fault_cnt_q          <= 32'd0;
        end else begin
            state_q           <= state_n;
            state_inv_q       <= ~state_n;
            protocol_reject_q <= reject_c;
            tsc_phase_q       <= ~tsc_phase_q;

            if (lockstep_hard_lock_i && ((state_q == FS_LOCKSTEP_SYNC) || (state_q == FS_LOCKSTEP_RUN) || (state_n == FS_LOCKSTEP_SYNC))) begin
                lockstep_hard_lock_q <= 1'b1;
            end

            // Gate sync_step_q progression behind both_idle_c so uarch soft resets
            // never fire while in-flight transactions are still draining.
            if (state_q == FS_LOCKSTEP_SYNC) begin
                if (both_idle_c && (sync_step_q < STEP_SYNC_DONE)) begin
                    sync_step_q <= sync_step_q + STEP_ONE;
                end
            end else begin
                sync_step_q <= {STEP_W{1'b0}};
            end

            // Track FS_LOCKSTEP_EXIT drain window (EFF_SKEW cycles for S1 catch-up)
            if (state_q == FS_LOCKSTEP_EXIT) begin
                if (exit_step_q < STEP_SKEW) begin
                    exit_step_q <= exit_step_q + STEP_ONE;
                end
                if (!s0_exit_quiet_c) begin
                    exit_quiet_q <= {STEP_W{1'b0}};
                end else if (exit_quiet_q < STEP_SKEW) begin
                    exit_quiet_q <= exit_quiet_q + STEP_ONE;
                end
            end else begin
                exit_step_q  <= {STEP_W{1'b0}};
                exit_quiet_q <= {STEP_W{1'b0}};
            end

            if ((state_q == FS_LOCKSTEP_RUN) && !any_safety_fault_c) begin
                lockstep_cyc_q <= lockstep_cyc_q + 32'd1;
            end

            if (any_safety_fault_c) begin
                fault_cause_q <= fault_cause_q | fault_vec_c;
                if (state_q != FS_SAFE_FAULT) begin
                    fault_cnt_q <= fault_cnt_q + 32'd1;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Control & Telemetry Outputs
    // -------------------------------------------------------------------------
    assign fsm_state_code_o  = state_q;
    assign safe_fault_o      = (state_q == FS_SAFE_FAULT) || any_safety_fault_c;
    assign lockstep_locked_o = lockstep_hard_lock_q;
    assign protocol_reject_o = protocol_reject_q;
    assign fault_cause_mask_o = fault_cause_q;
    assign o_lockstep_cyc_o  = lockstep_cyc_q;
    assign o_fault_cnt_o     = fault_cnt_q;

    // Staggered microarchitectural soft-reset pulses during FS_LOCKSTEP_SYNC (only after drain!):
    //   S0 resets at sync_step_q == 1; S1 resets at sync_step_q == 1 + EFF_SKEW!
    assign s0_uarch_rst_o        = (state_q == FS_LOCKSTEP_SYNC) && both_idle_c && (sync_step_q == STEP_ONE);
    assign s1_uarch_rst_o        = (state_q == FS_LOCKSTEP_SYNC) && both_idle_c && (sync_step_q == STEP_S1_RST);
    assign pred_lockstep_clear_o = (state_q == FS_LOCKSTEP_SYNC);
    assign irq_mask_o            = (state_q == FS_LOCKSTEP_SYNC) || (state_q == FS_LOCKSTEP_EXIT) ||
                                   (state_q == FS_SAFE_FAULT)    || any_safety_fault_c;

    // Staggered per-slice admit holds:
    //   - Entering FS_LOCKSTEP_RUN: S0 releases at T0, S1 releases EFF_SKEW cycles later (when chk_armed_c=1)
    //   - Exiting FS_LOCKSTEP_EXIT: S0 holds immediately, S1 keeps admitting for EFF_SKEW cycles to catch up
    wire base_admit_hold_c = (state_q == FS_STOP_ADMIT)    || (state_q == FS_DRAIN_EXPORT) ||
                             (state_q == FS_SPLIT_DRAIN)   || (state_q == FS_RESTORE)      ||
                             (state_q == FS_LOCKSTEP_SYNC) || (state_q == FS_SAFE_FAULT)   ||
                             any_safety_fault_c;
    assign s0_admit_hold_o = base_admit_hold_c || (state_q == FS_LOCKSTEP_EXIT);
    assign s1_admit_hold_o = base_admit_hold_c ||
                             ((state_q == FS_LOCKSTEP_RUN)  && !chk_armed_c) ||
                             ((state_q == FS_LOCKSTEP_EXIT) && (!chk_armed_c || (exit_step_q >= STEP_SKEW)));
    assign admit_hold_o    = s0_admit_hold_o || s1_admit_hold_o;

    // Tile-L0 mode & coherence controls
    assign l0_flash_inv_o     = (state_q == FS_DRAIN_EXPORT) || (state_q == FS_RESTORE) ||
                                (state_q == FS_LOCKSTEP_SYNC) ||
                                ((state_q == FS_LOCKSTEP_EXIT) && exit_drain_done_c);
    assign l0_lockstep_mode_o = (state_q == FS_LOCKSTEP_RUN) || (state_q == FS_LOCKSTEP_SYNC) ||
                                (state_q == FS_LOCKSTEP_EXIT);
    assign l0_snoop_en_o      = (state_q == FS_INDEPENDENT) || (state_q == FS_STOP_ADMIT) ||
                                (state_q == FS_DRAIN_EXPORT);

    logic [1:0] state_mode_c;
    logic [2:0] state_legacy_c;
    always_comb begin : comb_mode_decode
        case (state_q)
            FS_INDEPENDENT:   begin state_mode_c = 2'd0; state_legacy_c = 3'd0; end
            FS_STOP_ADMIT:    begin state_mode_c = 2'd0; state_legacy_c = 3'd1; end
            FS_DRAIN_EXPORT:  begin state_mode_c = 2'd1; state_legacy_c = 3'd2; end
            FS_FUSED_RUN:     begin state_mode_c = 2'd1; state_legacy_c = 3'd3; end
            FS_SPLIT_DRAIN:   begin state_mode_c = 2'd1; state_legacy_c = 3'd4; end
            FS_RESTORE:       begin state_mode_c = 2'd0; state_legacy_c = 3'd5; end
            FS_LOCKSTEP_SYNC,
            FS_LOCKSTEP_RUN,
            FS_LOCKSTEP_EXIT: begin state_mode_c = 2'd2; state_legacy_c = 3'd0; end
            default:          begin state_mode_c = 2'd3; state_legacy_c = 3'd0; end
        endcase
    end
    assign active_mode_o = (!STATE_MODE_OUTPUT && any_safety_fault_c) ? 2'd3 : state_mode_c;
    assign legacy_fusion_state_o = any_safety_fault_c ? 3'd0 : state_legacy_c;

`ifdef FORMAL
    assign f_state_inv_o        = state_inv_q;
    assign f_codeword_ok_o      = codeword_ok_c;
    assign f_chk_armed_o        = chk_armed_c;
    assign f_d0_st_v_o          = d0_st_v;
    assign f_d0_st_addr_o       = d0_st_addr;
    assign f_d0_st_data_o       = d0_st_data;
    assign f_d0_st_strb_o       = d0_st_strb;
    assign f_d0_st_dirty_wb_o   = d0_st_dirty_wb;
    assign f_c1_st_addr_o       = c1_st_addr;
    assign f_c1_st_data_o       = c1_st_data;
    assign f_c1_st_strb_o       = c1_st_strb;
    assign f_cmp_mismatch_o     = cmp_mismatch_c;
    assign f_any_safety_fault_o = any_safety_fault_c;
`endif

endmodule

`default_nettype wire
