// ============================================================================
// w4_chimera_mpu_tilelink_bridge.sv -- Production 64-bit TileLink TL-UH / TL-C
// Master Bridge for MosaicRV W4-Chimera-MPU (TileLink 1.8.1 A/B/C/D/E).
//
// Features:
//   - Channel A: Get (4), PutFullData (0), PutPartialData (1), optional native
//     TL-UH ArithmeticData (2) / LogicalData (3), and optional TL-C
//     AcquireBlock (6) / AcquirePerm (7).
//   - Channel D: AccessAck (0), AccessAckData (1), Grant (4), GrantData (5)
//     with denied/corrupt fault propagation and source ID checking.
//   - Channel E: GrantAck completion whenever D returns Grant / GrantData.
//   - Channel B -> C independent coherence engine: receives ProbeBlock (6) /
//     ProbePerm (7) on Channel B, emits a clean 1-cycle snoop invalidation
//     pulse (`snoop_inv_valid_o`/`snoop_inv_pa_o`) straight into
//     `mosaic_ztso_snoop`, and replies with compliant Channel C ProbeAck (4)
//     or dirty 8-beat 64B ProbeAckData (5), plus voluntary Release (6) /
//     dirty 8-beat 64B ReleaseData (7) -> D ReleaseAck (6), completely
//     independent of Channel A/D backpressure (zero TL-C deadlock!).
//   - Optional 8-beat 64B (`size=6`) burst support (`TL_C_BURST64_EN=1`) for
//     cache-line AcquireBlock/GrantData, ProbeAckData, and ReleaseData.
//   - Zero $mod/$div operators; synthesizable; Verilator -Wall & slang-tidy clean.
// ============================================================================

`ifndef W4_CHIMERA_MPU_TILELINK_BRIDGE_SV_
`define W4_CHIMERA_MPU_TILELINK_BRIDGE_SV_

`default_nettype none

module w4_chimera_mpu_tilelink_bridge #(
    parameter int unsigned ADDR_W           = 64,
    parameter int unsigned DATA_W           = 64,
    parameter int unsigned SRC_W            = 4,
    parameter int unsigned SINK_W           = 4,
    parameter int unsigned SIZE_W           = 3,
    parameter int unsigned REQ_ID_W         = 2,
    parameter int unsigned EPOCH_W          = 7,
    parameter bit          TL_C_COHERENT    = 1'b1,
    parameter bit          TL_UH_NATIVE_AMO = 1'b0,
    parameter bit          TL_C_ACQUIRE_EN  = 1'b0,
    parameter bit          TL_C_BURST64_EN  = 1'b0,
    parameter logic [SRC_W-1:0] TL_SRC_IMEM = {{(SRC_W-1){1'b0}}, 1'b0},
    parameter logic [SRC_W-1:0] TL_SRC_DMEM = {{(SRC_W-1){1'b0}}, 1'b1},
    localparam int unsigned MASK_W          = DATA_W / 8
) (
    input  logic                  clk_i,
    input  logic                  rst_i,

    // ----------------------------------------- Native Instruction Port (Core)
    input  logic                  imem_req_valid_i,
    output logic                  imem_req_ready_o,
    input  logic [ADDR_W-1:0]     imem_req_addr_i,
    input  logic [2:0]            imem_req_size_i,
    input  logic [REQ_ID_W-1:0]   imem_req_id_i,
    input  logic [EPOCH_W-1:0]    imem_req_epoch_i,
    output logic                  imem_rsp_valid_o,
    input  logic                  imem_rsp_ready_i,
    output logic [DATA_W-1:0]     imem_rsp_rdata_o,
    output logic                  imem_rsp_fault_o,
    output logic [REQ_ID_W-1:0]   imem_rsp_id_o,
    output logic [EPOCH_W-1:0]    imem_rsp_epoch_o,
    output logic [2:0]            imem_rsp_len_o,

    // ------------------------------------------------ Native Data Port (Core)
    input  logic                  dmem_req_valid_i,
    output logic                  dmem_req_ready_o,
    input  logic                  dmem_req_we_i,
    input  logic                  dmem_req_dirty_wb_i = 1'b0,
    input  logic                  dmem_req_deny_dirty_wb_i = 1'b0,
    input  logic [ADDR_W-1:0]     dmem_req_addr_i,
    input  logic [2:0]            dmem_req_size_i,
    input  logic [MASK_W-1:0]     dmem_req_wstrb_i,
    input  logic [DATA_W-1:0]     dmem_req_wdata_i,
    input  logic                  dmem_req_amo_i,
    input  logic [3:0]            dmem_req_amo_op_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic                  dmem_req_aq_i,
    input  logic                  dmem_req_rl_i,
    /* verilator lint_on UNUSEDSIGNAL */
    output logic                  dmem_rsp_valid_o,
    input  logic                  dmem_rsp_ready_i,
    output logic [DATA_W-1:0]     dmem_rsp_rdata_o,
    output logic                  dmem_rsp_fault_o,

    // ------------------------------ Coherent Snoop Sideband -> mosaic_ztso_snoop
    output logic                  snoop_inv_valid_o,
    output logic                  snoop_inv_all_o,
    output logic [ADDR_W-1:0]     snoop_inv_pa_o,
    input  logic                  ztso_snoop_busy_i,

    // ---------------------------------------- TileLink TL-UH / TL-C Channels
    // Channel A (Master Request)
    output logic                  tl_a_valid_o,
    input  logic                  tl_a_ready_i,
    output logic [2:0]            tl_a_opcode_o,
    output logic [2:0]            tl_a_param_o,
    output logic [SIZE_W-1:0]     tl_a_size_o,
    output logic [SRC_W-1:0]      tl_a_source_o,
    output logic [ADDR_W-1:0]     tl_a_address_o,
    output logic [MASK_W-1:0]     tl_a_mask_o,
    output logic [DATA_W-1:0]     tl_a_data_o,
    output logic                  tl_a_corrupt_o,
    output logic                  tl_a_dirty_wb_o,
    output logic                  tl_a_deny_dirty_wb_o,

    // Channel B (Coherence Probe from Interconnect)
    input  logic                  tl_b_valid_i,
    output logic                  tl_b_ready_o,
    input  logic [2:0]            tl_b_opcode_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]            tl_b_param_i,
    input  logic [MASK_W-1:0]     tl_b_mask_i,
    input  logic                  tl_b_corrupt_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [SIZE_W-1:0]     tl_b_size_i,
    input  logic [SRC_W-1:0]      tl_b_source_i,
    input  logic [ADDR_W-1:0]     tl_b_address_i,

    // Channel C (Coherence ProbeAck to Interconnect)
    output logic                  tl_c_valid_o,
    input  logic                  tl_c_ready_i,
    output logic [2:0]            tl_c_opcode_o,
    output logic [2:0]            tl_c_param_o,
    output logic [SIZE_W-1:0]     tl_c_size_o,
    output logic [SRC_W-1:0]      tl_c_source_o,
    output logic [ADDR_W-1:0]     tl_c_address_o,
    output logic [DATA_W-1:0]     tl_c_data_o,
    output logic                  tl_c_corrupt_o,

    // Channel D (Slave Response)
    input  logic                  tl_d_valid_i,
    output logic                  tl_d_ready_o,
    input  logic [2:0]            tl_d_opcode_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [1:0]            tl_d_param_i,
    input  logic [SIZE_W-1:0]     tl_d_size_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [SRC_W-1:0]      tl_d_source_i,
    input  logic [SINK_W-1:0]     tl_d_sink_i,
    input  logic                  tl_d_denied_i,
    input  logic [DATA_W-1:0]     tl_d_data_i,
    input  logic                  tl_d_corrupt_i,

    // Channel E (Master GrantAck)
    output logic                  tl_e_valid_o,
    input  logic                  tl_e_ready_i,
    output logic [SINK_W-1:0]     tl_e_sink_o,

    // Optional TL-C Dirty ProbeAckData & Voluntary ReleaseData Inputs (default-off)
    input  logic                  probe_dirty_i    = 1'b0,
    input  logic [511:0]          probe_wb_line_i  = 512'd0,
    input  logic                  rel_req_valid_i  = 1'b0,
    input  logic                  rel_req_dirty_i  = 1'b0,
    input  logic [2:0]            rel_req_param_i  = 3'd0,
    input  logic [SIZE_W-1:0]     rel_req_size_i   = {SIZE_W{1'b0}},
    input  logic [SRC_W-1:0]      rel_req_source_i = {SRC_W{1'b0}},
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [ADDR_W-1:0]     rel_req_addr_i   = {ADDR_W{1'b0}},
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [511:0]          rel_req_line_i   = 512'd0
`ifdef FORMAL
    ,
    output logic [2:0]            f_tl_state_o,
    output logic                  f_req_is_imem_o,
    output logic                  f_req_split_o,
    output logic                  f_req_beat2_o,
    output logic [2:0]            f_req_addr_low_o,
    output logic [2:0]            f_req_raw_size_o,
    output logic [15:0]           f_rsp_lo16_o,
    output logic [1:0]            f_pb_state_o,
    output logic                  f_pb_snoop_pulse_o,
    output logic [ADDR_W-1:0]     f_pb_address_o,
    output logic [SRC_W-1:0]      f_pb_source_o,
    output logic [SIZE_W-1:0]     f_pb_size_o
`ifdef FORMAL_W4_BURST
    ,
    output logic [2:0]            f_d_beat_cnt_o,
    output logic [2:0]            f_c_beat_cnt_o,
    output logic                  f_pb_is_rel_o,
    output logic                  f_pb_rel_wait_ack_o
`endif
`endif
);

  // TileLink 1.8.1 Opcodes
  localparam logic [2:0] OP_A_PUT_FULL    = 3'd0;
  localparam logic [2:0] OP_A_PUT_PARTIAL = 3'd1;
  localparam logic [2:0] OP_A_ARITH       = 3'd2;
  localparam logic [2:0] OP_A_LOGIC       = 3'd3;
  localparam logic [2:0] OP_A_GET         = 3'd4;
  localparam logic [2:0] OP_A_ACQ_BLOCK   = 3'd6;

  localparam logic [2:0] OP_B_PROBE_BLOCK = 3'd6;
  localparam logic [2:0] OP_B_PROBE_PERM  = 3'd7;

  localparam logic [2:0] OP_C_PROBE_ACK      = 3'd4;
  localparam logic [2:0] OP_C_PROBE_ACK_DATA = 3'd5;
  localparam logic [2:0] OP_C_RELEASE        = 3'd6;
  localparam logic [2:0] OP_C_RELEASE_DATA   = 3'd7;
  localparam logic [2:0] PARAM_C_TTON        = 3'd0;
  localparam logic [2:0] PARAM_C_TTOB        = 3'd1;
  localparam logic [2:0] PARAM_C_NTON        = 3'd5;

  localparam logic [2:0] OP_D_ACCESS_ACK_DATA = 3'd1;
  localparam logic [2:0] OP_D_GRANT           = 3'd4;
  localparam logic [2:0] OP_D_GRANT_DATA      = 3'd5;
  localparam logic [2:0] OP_D_RELEASE_ACK     = 3'd6;

  // A/D/E Master FSM States
  localparam logic [2:0] TL_IDLE   = 3'd0;
  localparam logic [2:0] TL_A_REQ  = 3'd1;
  localparam logic [2:0] TL_D_WAIT = 3'd2;
  localparam logic [2:0] TL_E_ACK  = 3'd3;
  localparam logic [2:0] TL_RSP    = 3'd4;

  // Independent B/C Probe & Release FSM States
  localparam logic [1:0] PB_IDLE         = 2'd0;
  localparam logic [1:0] PB_SNOOP_WAIT   = 2'd1;
  localparam logic [1:0] PB_C_ACK        = 2'd2;
  localparam logic [1:0] PB_REL_WAIT_ACK = 2'd3;

  // Natural byte-lane mask generator for TileLink 64-bit bus
  function automatic logic [MASK_W-1:0] tl_full_mask(
      input logic [2:0] sz,
      input logic [2:0] addr_low
  );
    logic [7:0] base_m;
    begin
      case (sz)
        3'd0:    base_m = 8'h01;
        3'd1:    base_m = 8'h03;
        3'd2:    base_m = 8'h0F;
        default: base_m = 8'hFF;
      endcase
      tl_full_mask = base_m << addr_low;
    end
  endfunction

  function automatic logic [ADDR_W-1:0] tl_align_addr(
      input logic [ADDR_W-1:0] addr,
      input logic [2:0]        sz
  );
    begin
      case (sz)
        3'd0:    tl_align_addr = addr;
        3'd1:    tl_align_addr = {addr[ADDR_W-1:1], 1'b0};
        3'd2:    tl_align_addr = {addr[ADDR_W-1:2], 2'b00};
        default: tl_align_addr = {addr[ADDR_W-1:3], 3'b000};
      endcase
    end
  endfunction

  // ------------------------------------------------ Master A/D/E State
  logic [2:0]          tl_state_q;
  logic                rr_dmem_q;
  logic                req_is_imem_q;
  logic [2:0]          req_raw_size_q;
  logic [2:0]          req_addr_low_q;
  logic [2:0]          req_word_sel_q;
  logic                req_burst64_q;
  logic [2:0]          d_beat_cnt_q;
  logic                req_split_q;
  logic                req_beat2_q;
  logic [REQ_ID_W-1:0] req_id_q;
  logic [EPOCH_W-1:0]  req_epoch_q;

  // Registered Channel A payload (100% stable while tl_a_valid_o && !tl_a_ready_i)
  logic [2:0]          a_opcode_q;
  logic [2:0]          a_param_q;
  logic [SIZE_W-1:0]   a_size_q;
  logic [SRC_W-1:0]    a_source_q;
  logic [ADDR_W-1:0]   a_address_q;
  logic [MASK_W-1:0]   a_mask_q;
  logic [DATA_W-1:0]   a_data_q;
  logic                a_dirty_wb_q, a_deny_dirty_wb_q;

  // Registered Channel E & core response state
  logic [SINK_W-1:0]   e_sink_q;
  logic [DATA_W-1:0]   rsp_rdata_q;
  logic                rsp_fault_q;

  // ------------------------------------------------ Arbitration & A Encoding
  logic pick_dmem_c;
  logic pick_imem_c;
  logic pb_wb_cap_c;
  logic pb_wb_rsp_q;

  always_comb begin : comb_tl_arb
    pick_dmem_c = 1'b0;
    pick_imem_c = 1'b0;
    if (tl_state_q == TL_IDLE) begin
      if (dmem_req_valid_i && !pb_wb_cap_c && !pb_wb_rsp_q &&
          (!imem_req_valid_i || rr_dmem_q)) begin
        pick_dmem_c = 1'b1;
      end else if (imem_req_valid_i) begin
        pick_imem_c = 1'b1;
      end
    end
  end

  assign dmem_req_ready_o = pick_dmem_c || pb_wb_cap_c;
  assign imem_req_ready_o = pick_imem_c;

  // Decode next Channel A packet cleanly from dmem/imem inputs
  logic [2:0]          nxt_a_opcode_c;
  logic [2:0]          nxt_a_param_c;
  logic [SIZE_W-1:0]   nxt_a_size_c;
  logic [ADDR_W-1:0]   nxt_a_addr_c;
  logic [MASK_W-1:0]   nxt_a_mask_c;
  logic [DATA_W-1:0]   nxt_a_data_c;
  logic [2:0]          clamped_d_sz_c;
  logic [2:0]          clamped_i_sz_c;
  logic                d_aligned_c;
  logic [MASK_W-1:0]   d_full_mask_c;

  assign clamped_d_sz_c = (dmem_req_size_i <= 3'd3) ? dmem_req_size_i : 3'd3;
  assign clamped_i_sz_c = (imem_req_size_i <= 3'd3) ? imem_req_size_i : 3'd3;
  assign d_full_mask_c  = tl_full_mask(clamped_d_sz_c, dmem_req_addr_i[2:0]);
  assign d_aligned_c    = (tl_align_addr(dmem_req_addr_i, clamped_d_sz_c) == dmem_req_addr_i);

  always_comb begin : comb_encode_a
    nxt_a_opcode_c = OP_A_GET;
    nxt_a_param_c  = 3'd0;
    nxt_a_size_c   = clamped_d_sz_c[SIZE_W-1:0];
    nxt_a_addr_c   = tl_align_addr(dmem_req_addr_i, clamped_d_sz_c);
    nxt_a_mask_c   = d_full_mask_c;
    nxt_a_data_c   = dmem_req_wdata_i;

    if (pick_dmem_c) begin
      if (TL_UH_NATIVE_AMO && dmem_req_amo_i && (dmem_req_amo_op_i <= 4'd8)) begin
        // Native TL-UH Atomic (ArithmeticData / LogicalData)
        nxt_a_size_c = clamped_d_sz_c[SIZE_W-1:0];
        nxt_a_addr_c = tl_align_addr(dmem_req_addr_i, clamped_d_sz_c);
        nxt_a_mask_c = d_full_mask_c;
        nxt_a_data_c = dmem_req_wdata_i;
        case (dmem_req_amo_op_i)
          4'd0: begin nxt_a_opcode_c = OP_A_ARITH; nxt_a_param_c = 3'd4; end // ADD
          4'd1: begin nxt_a_opcode_c = OP_A_LOGIC; nxt_a_param_c = 3'd3; end // SWAP
          4'd2: begin nxt_a_opcode_c = OP_A_LOGIC; nxt_a_param_c = 3'd0; end // XOR
          4'd3: begin nxt_a_opcode_c = OP_A_LOGIC; nxt_a_param_c = 3'd2; end // AND
          4'd4: begin nxt_a_opcode_c = OP_A_LOGIC; nxt_a_param_c = 3'd1; end // OR
          4'd5: begin nxt_a_opcode_c = OP_A_ARITH; nxt_a_param_c = 3'd0; end // MIN
          4'd6: begin nxt_a_opcode_c = OP_A_ARITH; nxt_a_param_c = 3'd1; end // MAX
          4'd7: begin nxt_a_opcode_c = OP_A_ARITH; nxt_a_param_c = 3'd2; end // MINU
          default: begin nxt_a_opcode_c = OP_A_ARITH; nxt_a_param_c = 3'd3; end // MAXU
        endcase
      end else if (dmem_req_we_i) begin
        if (d_aligned_c && (dmem_req_wstrb_i == d_full_mask_c)) begin
          nxt_a_opcode_c = OP_A_PUT_FULL;
          nxt_a_param_c  = 3'd0;
          nxt_a_size_c   = clamped_d_sz_c[SIZE_W-1:0];
          nxt_a_addr_c   = dmem_req_addr_i;
          nxt_a_mask_c   = dmem_req_wstrb_i;
        end else begin
          nxt_a_opcode_c = OP_A_PUT_PARTIAL;
          nxt_a_param_c  = 3'd0;
          nxt_a_size_c   = 3'd3;
          nxt_a_addr_c   = {dmem_req_addr_i[ADDR_W-1:3], 3'b000};
          nxt_a_mask_c   = dmem_req_wstrb_i;
        end
        nxt_a_data_c = dmem_req_wdata_i;
      end else begin
        if (TL_C_BURST64_EN && !dmem_req_amo_i && (dmem_req_size_i == 3'd6)) begin
          nxt_a_opcode_c = (TL_C_COHERENT && TL_C_ACQUIRE_EN) ? OP_A_ACQ_BLOCK : OP_A_GET;
          nxt_a_param_c  = 3'd0; // NtoB for AcquireBlock / 0 for Get
          nxt_a_size_c   = 3'd6; // 64B (8-beat burst)
          nxt_a_addr_c   = {dmem_req_addr_i[ADDR_W-1:6], 6'b000000};
          nxt_a_mask_c   = 8'hFF;
        end else if (TL_C_COHERENT && TL_C_ACQUIRE_EN && !dmem_req_amo_i && (clamped_d_sz_c == 3'd3)) begin
          nxt_a_opcode_c = OP_A_ACQ_BLOCK;
          nxt_a_param_c  = 3'd0; // NtoB
          nxt_a_size_c   = 3'd3;
          nxt_a_addr_c   = {dmem_req_addr_i[ADDR_W-1:3], 3'b000};
          nxt_a_mask_c   = 8'hFF;
        end else begin
          nxt_a_opcode_c = OP_A_GET;
          nxt_a_param_c  = 3'd0;
          nxt_a_size_c   = clamped_d_sz_c[SIZE_W-1:0];
          nxt_a_addr_c   = tl_align_addr(dmem_req_addr_i, clamped_d_sz_c);
          nxt_a_mask_c   = d_full_mask_c;
        end
        nxt_a_data_c = {DATA_W{1'b0}};
      end
    end else begin
      // IMEM Read
      nxt_a_opcode_c = OP_A_GET;
      nxt_a_param_c  = 3'd0;
      nxt_a_size_c   = (clamped_i_sz_c < 3'd3) ? 3'd3 : clamped_i_sz_c[SIZE_W-1:0];
      nxt_a_addr_c   = {imem_req_addr_i[ADDR_W-1:3], 3'b000};
      nxt_a_mask_c   = 8'hFF;
      nxt_a_data_c   = {DATA_W{1'b0}};
    end
  end

  // Channel A Outputs
  assign tl_a_valid_o   = (tl_state_q == TL_A_REQ);
  assign tl_a_opcode_o  = a_opcode_q;
  assign tl_a_param_o   = a_param_q;
  assign tl_a_size_o    = a_size_q;
  assign tl_a_source_o  = a_source_q;
  assign tl_a_address_o = a_address_q;
  assign tl_a_mask_o    = a_mask_q;
  assign tl_a_data_o    = a_data_q;
  assign tl_a_corrupt_o = 1'b0;
  assign tl_a_dirty_wb_o = a_dirty_wb_q;
  assign tl_a_deny_dirty_wb_o = a_deny_dirty_wb_q;

  // Channel D & E Outputs
  logic pb_wait_rel_ack_c;
  assign tl_d_ready_o = (tl_state_q == TL_D_WAIT) || pb_wait_rel_ack_c;
  assign tl_e_valid_o = (tl_state_q == TL_E_ACK);
  assign tl_e_sink_o  = e_sink_q;

  // Core Response Outputs
  assign imem_rsp_valid_o = (tl_state_q == TL_RSP) && req_is_imem_q;
  assign imem_rsp_rdata_o = rsp_rdata_q;
  assign imem_rsp_fault_o = rsp_fault_q;
  assign imem_rsp_id_o    = req_id_q;
  assign imem_rsp_epoch_o = req_epoch_q;
  assign imem_rsp_len_o   = (req_raw_size_q >= 3'd3)
                          ? 3'd4
                          : ((rsp_rdata_q[1:0] == 2'b11) ? 3'd4 : 3'd2);

  assign dmem_rsp_valid_o = ((tl_state_q == TL_RSP) && !req_is_imem_q) || pb_wb_rsp_q;
  assign dmem_rsp_rdata_o = pb_wb_rsp_q ? {DATA_W{1'b0}} : rsp_rdata_q;
  assign dmem_rsp_fault_o = pb_wb_rsp_q ? 1'b0 : rsp_fault_q;

  logic              imem_crosses_8b_c;
  logic [DATA_W-1:0] imem_shifted_d_c;
  logic [DATA_W-1:0] imem_stitched_d_c;
  logic              d_beat_fault_c;
  logic              d_is_grant_c;
  logic              d_is_rel_ack_c;
  logic              d_has_burst64_c;

  assign imem_crosses_8b_c =
      ((imem_req_size_i == 3'd2) && imem_req_addr_i[2] &&
       (imem_req_addr_i[1] || imem_req_addr_i[0])) ||
      ((imem_req_size_i == 3'd1) && (&imem_req_addr_i[2:0]));
  assign imem_shifted_d_c = tl_d_data_i >> {req_addr_low_q, 3'b000};
  assign d_beat_fault_c   = tl_d_denied_i || tl_d_corrupt_i || (tl_d_source_i != a_source_q);
  assign d_is_grant_c     = (tl_d_opcode_i == OP_D_GRANT) || (tl_d_opcode_i == OP_D_GRANT_DATA);
  assign d_is_rel_ack_c   = TL_C_BURST64_EN && (tl_d_opcode_i == OP_D_RELEASE_ACK);
  assign d_has_burst64_c  = TL_C_BURST64_EN && req_burst64_q &&
                            ((tl_d_opcode_i == OP_D_GRANT_DATA) ||
                             (tl_d_opcode_i == OP_D_ACCESS_ACK_DATA));

  always_comb begin : comb_tl_imem_stitch
    case (req_addr_low_q)
      3'd5:    imem_stitched_d_c = {32'd0, tl_d_data_i[7:0],  rsp_rdata_q[23:0]};
      3'd6:    imem_stitched_d_c = {32'd0, tl_d_data_i[15:0], rsp_rdata_q[15:0]};
      default: imem_stitched_d_c = {32'd0, tl_d_data_i[23:0], rsp_rdata_q[7:0]};
    endcase
  end

  always_ff @(posedge clk_i) begin : ff_tl_ade_fsm
    if (rst_i) begin
      tl_state_q     <= TL_IDLE;
      rr_dmem_q      <= 1'b1;
      req_is_imem_q  <= 1'b0;
      a_dirty_wb_q   <= 1'b0;
      a_deny_dirty_wb_q <= 1'b0;
      req_raw_size_q <= 3'd0;
      req_addr_low_q <= 3'd0;
      req_word_sel_q <= 3'd0;
      req_burst64_q  <= 1'b0;
      d_beat_cnt_q   <= 3'd0;
      req_split_q    <= 1'b0;
      req_beat2_q    <= 1'b0;
      req_id_q       <= {REQ_ID_W{1'b0}};
      req_epoch_q    <= {EPOCH_W{1'b0}};
      a_opcode_q     <= OP_A_GET;
      a_param_q      <= 3'd0;
      a_size_q       <= {SIZE_W{1'b0}};
      a_source_q     <= {SRC_W{1'b0}};
      a_address_q    <= {ADDR_W{1'b0}};
      a_mask_q       <= {MASK_W{1'b0}};
      a_data_q       <= {DATA_W{1'b0}};
      e_sink_q       <= {SINK_W{1'b0}};
      rsp_rdata_q    <= {DATA_W{1'b0}};
      rsp_fault_q    <= 1'b0;
    end else begin
      case (tl_state_q)
        TL_IDLE: begin
          if (pick_dmem_c) begin
            req_is_imem_q  <= 1'b0;
            req_raw_size_q <= dmem_req_size_i;
            a_dirty_wb_q   <= dmem_req_dirty_wb_i && dmem_req_we_i && !dmem_req_amo_i;
            a_deny_dirty_wb_q <= dmem_req_deny_dirty_wb_i && dmem_req_dirty_wb_i &&
                                 dmem_req_we_i && !dmem_req_amo_i;
            req_addr_low_q <= dmem_req_addr_i[2:0];
            req_word_sel_q <= dmem_req_addr_i[5:3];
            req_burst64_q  <= TL_C_BURST64_EN && !dmem_req_we_i && !dmem_req_amo_i &&
                              (dmem_req_size_i == 3'd6);
            d_beat_cnt_q   <= 3'd0;
            req_split_q    <= 1'b0;
            req_beat2_q    <= 1'b0;
            rsp_fault_q    <= 1'b0;
            a_opcode_q     <= nxt_a_opcode_c;
            a_param_q      <= nxt_a_param_c;
            a_size_q       <= nxt_a_size_c;
            a_source_q     <= TL_SRC_DMEM;
            a_address_q    <= nxt_a_addr_c;
            a_mask_q       <= nxt_a_mask_c;
            a_data_q       <= nxt_a_data_c;
            rr_dmem_q      <= 1'b0;
            tl_state_q     <= TL_A_REQ;
          end else if (pick_imem_c) begin
            req_is_imem_q  <= 1'b1;
            a_dirty_wb_q   <= 1'b0;
            a_deny_dirty_wb_q <= 1'b0;
            req_raw_size_q <= imem_req_size_i;
            req_addr_low_q <= imem_req_addr_i[2:0];
            req_word_sel_q <= 3'd0;
            req_burst64_q  <= 1'b0;
            d_beat_cnt_q   <= 3'd0;
            req_split_q    <= imem_crosses_8b_c;
            req_beat2_q    <= 1'b0;
            rsp_fault_q    <= 1'b0;
            req_id_q       <= imem_req_id_i;
            req_epoch_q    <= imem_req_epoch_i;
            a_opcode_q     <= nxt_a_opcode_c;
            a_param_q      <= nxt_a_param_c;
            a_size_q       <= nxt_a_size_c;
            a_source_q     <= TL_SRC_IMEM;
            a_address_q    <= nxt_a_addr_c;
            a_mask_q       <= nxt_a_mask_c;
            a_data_q       <= nxt_a_data_c;
            rr_dmem_q      <= 1'b1;
            tl_state_q     <= TL_A_REQ;
          end
        end

        TL_A_REQ: begin
          if (tl_a_valid_o && tl_a_ready_i) begin
            d_beat_cnt_q <= 3'd0;
            tl_state_q   <= TL_D_WAIT;
          end
        end

        TL_D_WAIT: begin
          if (tl_d_valid_i && tl_d_ready_o && !d_is_rel_ack_c) begin
            if (d_has_burst64_c && (d_beat_cnt_q != 3'd7)) begin
              // Receive beats 0..6 of 8-beat 64B burst (size=6)
              if (d_beat_cnt_q == req_word_sel_q) begin
                rsp_rdata_q <= tl_d_data_i;
              end
              rsp_fault_q  <= rsp_fault_q || d_beat_fault_c;
              d_beat_cnt_q <= d_beat_cnt_q + 3'd1;
            end else if (req_is_imem_q && req_split_q && !req_beat2_q && !d_beat_fault_c && !d_is_grant_c) begin
              rsp_rdata_q <= imem_shifted_d_c;
              a_size_q    <= 3'd3;
              a_address_q <= {a_address_q[ADDR_W-1:3] + {{(ADDR_W-4){1'b0}}, 1'b1}, 3'b000};
              req_beat2_q <= 1'b1;
              tl_state_q  <= TL_A_REQ;
            end else begin
              if (d_has_burst64_c) begin
                if (d_beat_cnt_q == req_word_sel_q) begin
                  rsp_rdata_q <= tl_d_data_i;
                end
                rsp_fault_q <= rsp_fault_q || d_beat_fault_c;
              end else if (req_is_imem_q && req_split_q && req_beat2_q) begin
                rsp_rdata_q <= imem_stitched_d_c;
                rsp_fault_q <= d_beat_fault_c;
              end else if (req_is_imem_q && (req_raw_size_q < 3'd3)) begin
                rsp_rdata_q <= imem_shifted_d_c;
                rsp_fault_q <= d_beat_fault_c;
              end else begin
                rsp_rdata_q <= tl_d_data_i;
                rsp_fault_q <= d_beat_fault_c;
              end
              req_burst64_q <= 1'b0;
              d_beat_cnt_q  <= 3'd0;
              req_split_q   <= 1'b0;
              req_beat2_q   <= 1'b0;
              if (d_is_grant_c) begin
                e_sink_q   <= tl_d_sink_i;
                tl_state_q <= TL_E_ACK;
              end else begin
                tl_state_q <= TL_RSP;
              end
            end
          end
        end

        TL_E_ACK: begin
          if (tl_e_valid_o && tl_e_ready_i) begin
            tl_state_q <= TL_RSP;
          end
        end

        TL_RSP: begin
          if ((req_is_imem_q && imem_rsp_ready_i) ||
              (!req_is_imem_q && dmem_rsp_ready_i)) begin
            tl_state_q <= TL_IDLE;
          end
        end

        default: begin
          tl_state_q <= TL_IDLE;
        end
      endcase
    end
  end

  // --------------------------------- Independent TL-C B -> C Probe & Release FSM
  // Strictly decoupled from Channel A/D/E so incoming Probes & voluntary
  // Releases never deadlock behind stalled A requests. Supports:
  //   - Clean ProbeAck (opcode=4)
  //   - Dirty 1-beat or 8-beat 64B ProbeAckData (opcode=5)
  //   - Voluntary Release (opcode=6) / Dirty 8-beat 64B ReleaseData (opcode=7)
  logic [1:0]        pb_state_q;
  logic              pb_snoop_pulse_q;
  logic [SIZE_W-1:0] pb_size_q;
  logic [SRC_W-1:0]  pb_source_q;
  logic [ADDR_W-1:0] pb_address_q;
  logic [1:0]        pb_b_param_q;
  logic [2:0]        pb_param_q;
  logic              pb_dirty_q;
  logic              pb_is_rel_q;
  logic [2:0]        pb_beat_cnt_q;
  logic [511:0]      pb_line_q;

  logic b_is_probe_c;
  logic pb_has_burst64_c;
  logic [DATA_W-1:0] pb_beat_data_c;

  assign b_is_probe_c      = (tl_b_opcode_i == OP_B_PROBE_BLOCK) ||
                             (tl_b_opcode_i == OP_B_PROBE_PERM);
  assign pb_wait_rel_ack_c = TL_C_COHERENT && TL_C_BURST64_EN && (pb_state_q == PB_REL_WAIT_ACK);
  assign pb_has_burst64_c  = TL_C_BURST64_EN && pb_dirty_q && (pb_size_q == 3'd6);

  // Wave 24 P0-8: During PB_SNOOP_WAIT, intercept WB-L1D dirty writeback beats
  // targeting the probed 64B line directly into `pb_line_q` -> Channel C
  // `ProbeAckData` (eliminating B->A channel priority-inversion deadlock while
  // delivering exact dirty WB-L1D data to L2!).
  assign pb_wb_cap_c = TL_C_COHERENT && TL_C_BURST64_EN &&
                       (pb_state_q == PB_SNOOP_WAIT) &&
                       !pb_wb_rsp_q &&
                       ((tl_state_q == TL_IDLE) || req_is_imem_q) &&
                       dmem_req_valid_i && dmem_req_we_i && !dmem_req_amo_i &&
                       !(dmem_req_dirty_wb_i && dmem_req_deny_dirty_wb_i) &&
                       (&dmem_req_wstrb_i) &&
                       (dmem_req_addr_i[ADDR_W-1:6] == pb_address_q[ADDR_W-1:6]);

  always_comb begin : comb_pb_beat_mux
    pb_beat_data_c = {DATA_W{1'b0}};
    if (TL_C_BURST64_EN && pb_dirty_q) begin
      pb_beat_data_c = pb_line_q[pb_beat_cnt_q*64 +: DATA_W];
    end
  end

  assign tl_b_ready_o      = TL_C_COHERENT && (pb_state_q == PB_IDLE) && !ztso_snoop_busy_i;
  assign snoop_inv_valid_o = TL_C_COHERENT && pb_snoop_pulse_q;
  assign snoop_inv_all_o   = 1'b0;
  assign snoop_inv_pa_o    = pb_address_q;

  assign tl_c_valid_o      = TL_C_COHERENT && (pb_state_q == PB_C_ACK);
  assign tl_c_opcode_o     = (TL_C_BURST64_EN && pb_is_rel_q)
                             ? (pb_dirty_q ? OP_C_RELEASE_DATA : OP_C_RELEASE)
                             : ((TL_C_BURST64_EN && pb_dirty_q) ? OP_C_PROBE_ACK_DATA : OP_C_PROBE_ACK);
  assign tl_c_param_o      = TL_C_BURST64_EN ? pb_param_q : PARAM_C_NTON;
  assign tl_c_size_o       = pb_size_q;
  assign tl_c_source_o     = pb_source_q;
  assign tl_c_address_o    = pb_address_q;
  assign tl_c_data_o       = pb_beat_data_c;
  assign tl_c_corrupt_o    = 1'b0;

`ifdef FORMAL
  assign f_tl_state_o       = tl_state_q;
  assign f_req_is_imem_o    = req_is_imem_q;
  assign f_req_split_o      = req_split_q;
  assign f_req_beat2_o      = req_beat2_q;
  assign f_req_addr_low_o   = req_addr_low_q;
  assign f_req_raw_size_o   = req_raw_size_q;
  assign f_rsp_lo16_o       = rsp_rdata_q[15:0];
  assign f_pb_state_o       = pb_state_q;
  assign f_pb_snoop_pulse_o = pb_snoop_pulse_q;
  assign f_pb_address_o     = pb_address_q;
  assign f_pb_source_o      = pb_source_q;
  assign f_pb_size_o        = pb_size_q;
`ifdef FORMAL_W4_BURST
  assign f_d_beat_cnt_o      = d_beat_cnt_q;
  assign f_c_beat_cnt_o      = pb_beat_cnt_q;
  assign f_pb_is_rel_o       = pb_is_rel_q;
  assign f_pb_rel_wait_ack_o = (pb_state_q == PB_REL_WAIT_ACK);
`endif
`endif

  always_ff @(posedge clk_i) begin : ff_tl_bc_probe
    if (rst_i) begin
      pb_state_q       <= PB_IDLE;
      pb_snoop_pulse_q <= 1'b0;
      pb_wb_rsp_q      <= 1'b0;
      pb_size_q        <= {SIZE_W{1'b0}};
      pb_source_q      <= {SRC_W{1'b0}};
      pb_address_q     <= {ADDR_W{1'b0}};
      pb_b_param_q     <= 2'd0;
      pb_param_q       <= PARAM_C_NTON;
      pb_dirty_q       <= 1'b0;
      pb_is_rel_q      <= 1'b0;
      pb_beat_cnt_q    <= 3'd0;
      pb_line_q        <= 512'd0;
    end else begin
      pb_snoop_pulse_q <= 1'b0;
      if (pb_wb_rsp_q && dmem_rsp_ready_i) begin
        pb_wb_rsp_q <= 1'b0;
      end
      if (!TL_C_COHERENT) begin
        pb_state_q  <= PB_IDLE;
        pb_wb_rsp_q <= 1'b0;
      end else begin
        if (pb_wb_cap_c) begin
          pb_line_q[dmem_req_addr_i[5:3]*64 +: DATA_W] <= dmem_req_wdata_i;
          pb_dirty_q  <= 1'b1;
          pb_param_q  <= (pb_b_param_q == 2'd1) ? PARAM_C_TTOB : PARAM_C_TTON;
          pb_wb_rsp_q <= 1'b1;
        end
        case (pb_state_q)
          PB_IDLE: begin
            if (tl_b_valid_i && tl_b_ready_o && b_is_probe_c) begin
              pb_size_q        <= tl_b_size_i;
              pb_source_q      <= tl_b_source_i;
              pb_address_q     <= tl_b_address_i;
              pb_b_param_q     <= tl_b_param_i;
              pb_dirty_q       <= TL_C_BURST64_EN && probe_dirty_i;
              pb_is_rel_q      <= 1'b0;
              pb_param_q       <= (TL_C_BURST64_EN && probe_dirty_i)
                                  ? ((tl_b_param_i == 2'd1) ? PARAM_C_TTOB : PARAM_C_TTON)
                                  : PARAM_C_NTON;
              pb_line_q        <= TL_C_BURST64_EN ? probe_wb_line_i : 512'd0;
              pb_beat_cnt_q    <= 3'd0;
              pb_snoop_pulse_q <= 1'b1;
              pb_state_q       <= PB_SNOOP_WAIT;
            end else if (TL_C_BURST64_EN && rel_req_valid_i) begin
              pb_size_q        <= rel_req_size_i;
              pb_source_q      <= rel_req_source_i;
              pb_address_q     <= (rel_req_size_i == 3'd6)
                                  ? {rel_req_addr_i[ADDR_W-1:6], 6'b000000}
                                  : {rel_req_addr_i[ADDR_W-1:3], 3'b000};
              pb_dirty_q       <= rel_req_dirty_i;
              pb_is_rel_q      <= 1'b1;
              pb_param_q       <= rel_req_param_i;
              pb_line_q        <= rel_req_line_i;
              pb_beat_cnt_q    <= 3'd0;
              pb_state_q       <= PB_C_ACK;
            end
          end

          PB_SNOOP_WAIT: begin
            // Wave 24 P0-8: Hold ProbeAck while snoop_inv_valid_o is pulsed AND
            // until the probed core's Ztso & WB-L1D finish draining dirty lines!
            if (!pb_snoop_pulse_q && !ztso_snoop_busy_i && !pb_wb_rsp_q && !pb_wb_cap_c) begin
              pb_state_q <= PB_C_ACK;
            end
          end

          PB_C_ACK: begin
            if (tl_c_valid_o && tl_c_ready_i) begin
              if (pb_has_burst64_c && (pb_beat_cnt_q != 3'd7)) begin
                pb_beat_cnt_q <= pb_beat_cnt_q + 3'd1;
              end else begin
                pb_beat_cnt_q <= 3'd0;
                if (TL_C_BURST64_EN && pb_is_rel_q) begin
                  pb_state_q <= PB_REL_WAIT_ACK;
                end else begin
                  pb_state_q <= PB_IDLE;
                end
              end
            end
          end

          PB_REL_WAIT_ACK: begin
            if (!TL_C_BURST64_EN) begin
              pb_state_q <= PB_IDLE;
            end else if (tl_d_valid_i && tl_d_ready_o && d_is_rel_ack_c) begin
              pb_is_rel_q <= 1'b0;
              pb_dirty_q  <= 1'b0;
              pb_state_q  <= PB_IDLE;
            end
          end

          default: begin
            pb_state_q <= PB_IDLE;
          end
        endcase
      end
    end
  end

  if (!TL_C_BURST64_EN) begin : g_unused_burst64_pins
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_burst_ext;
    assign unused_burst_ext = probe_dirty_i ^ (|probe_wb_line_i) ^ rel_req_valid_i ^
                              rel_req_dirty_i ^ (|rel_req_param_i) ^ (|rel_req_size_i) ^
                              (|rel_req_source_i) ^ (|rel_req_addr_i) ^ (|rel_req_line_i);
    /* verilator lint_on UNUSEDSIGNAL */
  end

endmodule : w4_chimera_mpu_tilelink_bridge

`default_nettype wire
`endif // W4_CHIMERA_MPU_TILELINK_BRIDGE_SV_
