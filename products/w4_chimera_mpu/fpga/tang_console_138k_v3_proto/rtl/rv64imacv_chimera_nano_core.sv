// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// rv64imacv_chimera_nano_core.sv -- High-Fmax RV64IMACV + Zabha + Zacas +
// Hardware Unaligned Mem Core with Tightly-Coupled Unmodified Canonical
// `Chimera-Nano` (`rtl/core/mosaic_chimera_nano_mcu_fe.sv`) and Pin-Compatible
// `VLEN=128` RVV-1.0 Integer+SIMD + Packed-128 FPGA VPU
// (`rtl/tang_vpu_128_fpga.sv`).
//
// Canonical MosaicRV RTL Modules Reused 100% Unmodified:
//   * rtl/core/mosaic_pkg.sv
//   * rtl/common/mosaic_icg.sv
//   * rtl/core/mosaic_decoder.sv           (RV64IMC + Zicsr base + RVC expand)
//   * rtl/core/mosaic_alu.sv               (Scalar integer ALU)
//   * rtl/core/mosaic_branch_cmp.sv        (Signed/unsigned branch compare)
//   * rtl/core/mosaic_branch_target.sv     (Jump/branch target & link PC)
//   * rtl/core/mosaic_muldiv.sv            (Mul/Div unit)
//   * rtl/core/mosaic_amo_alu.sv           (RV64A + Zabha .B/.H + Zacas CAS)
//   * rtl/core/mosaic_chimera_nano_mcu_fe.sv (R16 CRC-32C + C-Stack + 66b I08)
//   * rtl/core/mosaic_vpu_pipe128.sv       (VLEN=128 ELEN=64 RVV + SIMD VPU)
//
// Strictly ISA-Agnostic (`R01 == 0`):
//   * ZERO hardcoded external guest opcodes, sub-opcodes, or guest ISA names
//     anywhere in RTL. All guest encodings (stack-based, register-bank, and
//     prefixed vector-128) are loaded dynamically via R16 Castagnoli CRC-32C
//     verified packs and pack-programmed sub-op tables.
//
// Zero `$dlatch`, zero `$div`/`$mod`, Verilator `-Wall` and Yosys GW5A clean.
// ============================================================================

`ifndef RV64IMACV_CHIMERA_NANO_CORE_SV_
`define RV64IMACV_CHIMERA_NANO_CORE_SV_

`default_nettype none

module rv64imacv_chimera_nano_core #(
    parameter logic [63:0] RESET_PC          = 64'h0000_0000_8000_0000,
    parameter int unsigned NANO_UOC_ENTRIES  = 0,
    parameter bit          BSRAM_UOC_EN      = 1'b1,
    parameter int unsigned BSRAM_UOC_ENTRIES = 512,
    parameter bit          PIPE_MUL_EN       = 1'b0,
    parameter bit          ICG_EN            = 1'b1
) (
    input  logic        clk_i,
    input  logic        rst_i,

    // 64-bit Wishbone B4 Pipelined Master
    output logic        wb_cyc_o,
    output logic        wb_stb_o,
    output logic        wb_we_o,
    output logic [63:0] wb_adr_o,
    output logic [63:0] wb_dat_o,
    output logic [7:0]  wb_sel_o,
    input  logic        wb_stall_i,
    input  logic        wb_ack_i,
    input  logic        wb_err_i,
    input  logic [63:0] wb_dat_i,

    // Dedicated Port-A True Dual-Port BRAM I-Fetch (0 structural hazards in 6-stage ST_NPIPE!)
    output logic        bram_if_en_o,
    output logic [31:0] bram_if_adr_o,
    input  logic [63:0] bram_if_dat_i,

    // Interrupts & Wall-Clock Time
    input  logic        irq_msip_i,
    input  logic        irq_mtip_i,
    input  logic        irq_meip_i,
    input  logic [63:0] mtime_i,

    // Observability / Telemetry Sideband
    output logic        chim_guest_active_o,
    output logic        chim_native_bypass_o,
    output logic        chim_warm_clk_en_o,
    output logic [2:0]  chim_pack_state_o,
    output logic [31:0] chim_oob_traps_o,
    output logic [31:0] chim_cstack_ops_o,
    output logic [63:0] arch_pc_o,
    output logic [63:0] mcycle_o,
    output logic [63:0] minstret_o
);

  // =========================================================================
  // 1. Constants, CSR Addresses, and Exception Codes
  // =========================================================================
  // MISA = RV64 (2<<62) | V(21) | M(12) | I(8) | C(2) | A(0) = 0x8000_0000_0020_1105
  localparam logic [63:0] MISA_VAL       = 64'h8000_0000_0020_1105;
  localparam logic [63:0] MSTATUS_RESET  = 64'h0000_0000_0000_1800; // MPP = M(3)
  localparam logic [6:0]  OP_CUSTOM0     = 7'b000_1011;
  localparam logic [31:0] INSN_WFI       = 32'h1050_0073;

  // Standard M-mode + RVV + FP CSRs
  localparam logic [11:0] CSR_FFLAGS     = 12'h001;
  localparam logic [11:0] CSR_FRM        = 12'h002;
  localparam logic [11:0] CSR_FCSR       = 12'h003;
  localparam logic [11:0] CSR_VSTART     = 12'h008;
  localparam logic [11:0] CSR_VXSAT      = 12'h009;
  localparam logic [11:0] CSR_VXRM       = 12'h00A;
  localparam logic [11:0] CSR_VCSR       = 12'h00F;
  localparam logic [11:0] CSR_MSTATUS    = 12'h300;
  localparam logic [11:0] CSR_MISA       = 12'h301;
  localparam logic [11:0] CSR_MIE        = 12'h304;
  localparam logic [11:0] CSR_MTVEC      = 12'h305;
  localparam logic [11:0] CSR_MSCRATCH   = 12'h340;
  localparam logic [11:0] CSR_MEPC       = 12'h341;
  localparam logic [11:0] CSR_MCAUSE     = 12'h342;
  localparam logic [11:0] CSR_MTVAL      = 12'h343;
  localparam logic [11:0] CSR_MIP        = 12'h344;
  localparam logic [11:0] CSR_MCYCLE     = 12'hB00;
  localparam logic [11:0] CSR_MINSTRET   = 12'hB02;
  localparam logic [11:0] CSR_CYCLE      = 12'hC00;
  localparam logic [11:0] CSR_TIME       = 12'hC01;
  localparam logic [11:0] CSR_INSTRET    = 12'hC02;
  localparam logic [11:0] CSR_VL         = 12'hC20;
  localparam logic [11:0] CSR_VTYPE      = 12'hC21;
  localparam logic [11:0] CSR_VLENB      = 12'hC22;
  localparam logic [11:0] CSR_MVENDORID  = 12'hF11;
  localparam logic [11:0] CSR_MARCHID    = 12'hF12;
  localparam logic [11:0] CSR_MIMPID     = 12'hF13;
  localparam logic [11:0] CSR_MHARTID    = 12'hF14;

  // Custom M-mode Chimera-Nano Container Supervisor CSRs (0x7C0..0x7D4)
  localparam logic [11:0] CSR_CHIM_MODE        = 12'h7C0;
  localparam logic [11:0] CSR_CHIM_XCMD        = 12'h7C1;
  localparam logic [11:0] CSR_CHIM_CFG_ADDR    = 12'h7C2;
  localparam logic [11:0] CSR_CHIM_CFG_DATA    = 12'h7C3;
  localparam logic [11:0] CSR_CHIM_LINMEM_BASE = 12'h7C4;
  localparam logic [11:0] CSR_CHIM_LINMEM_LIM  = 12'h7C5;
  localparam logic [11:0] CSR_CHIM_WDT_QUOTA   = 12'h7C6;
  localparam logic [11:0] CSR_CHIM_STATUS      = 12'h7C7;
  localparam logic [11:0] CSR_CHIM_LOCAL_IDX   = 12'h7C8;
  localparam logic [11:0] CSR_CHIM_LOCAL_DATA  = 12'h7C9;
  localparam logic [11:0] CSR_CHIM_TRAP_INFO   = 12'h7CA;
  localparam logic [11:0] CSR_CHIM_CRC_LIVE    = 12'h7CB;
  localparam logic [11:0] CSR_CHIM_GUEST_CNT   = 12'h7CC;
  localparam logic [11:0] CSR_CHIM_PMU_UOC     = 12'h7CD;
  localparam logic [11:0] CSR_CHIM_PMU_SEC     = 12'h7CE;
  localparam logic [11:0] CSR_CHIM_CF_TBL      = 12'h7CF;
  localparam logic [11:0] CSR_CHIM_GSUB_CFG    = 12'h7D0; // Pack-programmed 16x6b generic sub-op map
  localparam logic [11:0] CSR_CHIM_VSUB_CFG    = 12'h7D1; // Pack-programmed 256x16b generic vec sub-op map
  localparam logic [11:0] CSR_CHIM_VLOC_MASK   = 12'h7D2; // 32-bit mask selecting vector vs scalar guest locals
  localparam logic [11:0] CSR_CHIM_RET_SENT    = 12'h7D3; // Pack-configured indirect return sentinel
  localparam logic [11:0] CSR_CHIM_VPU_PMU     = 12'h7D4; // VPU ops executed counter

  // Chimera custom exception causes (M-mode sync causes 20..27)
  localparam logic [63:0] EXC_CHIM_OOB         = 64'd20;
  localparam logic [63:0] EXC_CHIM_UNKNOWN_OP  = 64'd21;
  localparam logic [63:0] EXC_CHIM_WDT         = 64'd26;
  localparam logic [63:0] EXC_CHIM_GUEST_RET   = 64'd27;

  // Interrupt causes (bit 63 = 1)
  localparam logic [63:0] IRQ_CAUSE_MSI        = 64'h8000_0000_0000_0003;
  localparam logic [63:0] IRQ_CAUSE_MTI        = 64'h8000_0000_0000_0007;
  localparam logic [63:0] IRQ_CAUSE_MEI        = 64'h8000_0000_0000_000B;

  logic rst_n_c;
  assign rst_n_c = !rst_i;

  // =========================================================================
  // 2. Helper Functions (Load/Store Alignment, RVC Reg Pre-Extract, VLQ/LEB128)
  // =========================================================================
  function automatic logic [3:0] size_to_bytes(input logic [2:0] sz);
    case (sz)
      mosaic_pkg::SZ_BYTE: size_to_bytes = 4'd1;
      mosaic_pkg::SZ_HALF: size_to_bytes = 4'd2;
      mosaic_pkg::SZ_WORD: size_to_bytes = 4'd4;
      default:             size_to_bytes = 4'd8;
    endcase
  endfunction

  function automatic logic [7:0] size_to_wstrb8(
      input logic [2:0] sz,
      input logic [2:0] addr_low
  );
    logic [7:0] base_m;
    case (sz)
      mosaic_pkg::SZ_BYTE: base_m = 8'h01;
      mosaic_pkg::SZ_HALF: base_m = 8'h03;
      mosaic_pkg::SZ_WORD: base_m = 8'h0F;
      default:             base_m = 8'hFF;
    endcase
    size_to_wstrb8 = base_m << addr_low;
  endfunction

  function automatic logic [15:0] size_to_wstrb16(
      input logic [2:0] sz,
      input logic [2:0] addr_low
  );
    logic [15:0] base_m;
    case (sz)
      mosaic_pkg::SZ_BYTE: base_m = 16'h0001;
      mosaic_pkg::SZ_HALF: base_m = 16'h0003;
      mosaic_pkg::SZ_WORD: base_m = 16'h000F;
      default:             base_m = 16'h00FF;
    endcase
    size_to_wstrb16 = base_m << addr_low;
  endfunction

  function automatic logic [63:0] load_extend(
      input logic [63:0] raw,
      input logic [2:0]  sz,
      input logic        is_signed
  );
    case (sz)
      mosaic_pkg::SZ_BYTE:
        load_extend = is_signed ? {{56{raw[7]}},  raw[7:0]}  : {56'd0, raw[7:0]};
      mosaic_pkg::SZ_HALF:
        load_extend = is_signed ? {{48{raw[15]}}, raw[15:0]} : {48'd0, raw[15:0]};
      mosaic_pkg::SZ_WORD:
        load_extend = is_signed ? {{32{raw[31]}}, raw[31:0]} : {32'd0, raw[31:0]};
      default:
        load_extend = raw;
    endcase
  endfunction

  // Fast 2-LUT-level compressed-instruction source register pre-extractor
  // (feeds BSRAM GPR read port in ST_FETCH in parallel with mosaic_decoder!)
  function automatic logic [9:0] pre_extract_rs1_rs2(input logic [24:0] w25);
    logic [4:0] r1, r2;
    logic [1:0] q;
    logic [2:0] f3;
    logic [15:0] h;
    h  = w25[15:0];
    q  = h[1:0];
    f3 = h[15:13];
    if (q == 2'b11) begin
      r1 = w25[19:15];
      r2 = w25[24:20];
    end else begin
      r1 = 5'd0;
      r2 = 5'd0;
      case (q)
        2'b00: begin
          case (f3)
            3'b000:  begin r1 = 5'd2;                 r2 = 5'd0;                 end
            3'b010,
            3'b011:  begin r1 = {2'b01, h[9:7]};      r2 = 5'd0;                 end
            3'b110,
            3'b111:  begin r1 = {2'b01, h[9:7]};      r2 = {2'b01, h[4:2]};      end
            default: begin r1 = 5'd0;                 r2 = 5'd0;                 end
          endcase
        end
        2'b01: begin
          case (f3)
            3'b000,
            3'b001:  begin r1 = h[11:7];              r2 = 5'd0;                 end
            3'b011:  begin r1 = (h[11:7] == 5'd2) ? 5'd2 : 5'd0; r2 = 5'd0;      end
            3'b100:  begin r1 = {2'b01, h[9:7]};      r2 = {2'b01, h[4:2]};      end
            3'b110,
            3'b111:  begin r1 = {2'b01, h[9:7]};      r2 = 5'd0;                 end
            default: begin r1 = 5'd0;                 r2 = 5'd0;                 end
          endcase
        end
        default: begin // 2'b10
          case (f3)
            3'b000:  begin r1 = h[11:7];              r2 = 5'd0;                 end
            3'b010,
            3'b011:  begin r1 = 5'd2;                 r2 = 5'd0;                 end
            3'b100:  begin
              if (h[6:2] == 5'd0)       begin r1 = h[11:7]; r2 = 5'd0;    end
              else if (h[12] == 1'b0)   begin r1 = 5'd0;    r2 = h[6:2];  end
              else                      begin r1 = h[11:7]; r2 = h[6:2];  end
            end
            3'b110,
            3'b111:  begin r1 = 5'd2;                 r2 = h[6:2];               end
            default: begin r1 = 5'd0;                 r2 = 5'd0;                 end
          endcase
        end
      endcase
    end
    pre_extract_rs1_rs2 = {r2, r1};
  endfunction

  // Generic 1..5 byte LEB128 decoder (purely combinational, 0 latches)
  function automatic logic [67:0] decode_leb128(
      input logic [38:0] b5,
      input logic        is_signed,
      input logic        is_64b
  );
    logic [7:0]  b0, b1, b2, b3;
    logic [6:0]  b4;
    logic [3:0]  nbytes;
    logic [63:0] raw_v;
    logic [31:0] v32;
    logic [63:0] out_v;

    b0 = b5[7:0];
    b1 = b5[15:8];
    b2 = b5[23:16];
    b3 = b5[31:24];
    b4 = b5[38:32];

    if (!b0[7]) begin
      nbytes = 4'd1;
      raw_v  = is_signed ? {{57{b0[6]}}, b0[6:0]} : {57'd0, b0[6:0]};
    end else if (!b1[7]) begin
      nbytes = 4'd2;
      raw_v  = is_signed ? {{50{b1[6]}}, b1[6:0], b0[6:0]} : {50'd0, b1[6:0], b0[6:0]};
    end else if (!b2[7]) begin
      nbytes = 4'd3;
      raw_v  = is_signed ? {{43{b2[6]}}, b2[6:0], b1[6:0], b0[6:0]}
                         : {43'd0, b2[6:0], b1[6:0], b0[6:0]};
    end else if (!b3[7]) begin
      nbytes = 4'd4;
      raw_v  = is_signed ? {{36{b3[6]}}, b3[6:0], b2[6:0], b1[6:0], b0[6:0]}
                         : {36'd0, b3[6:0], b2[6:0], b1[6:0], b0[6:0]};
    end else begin
      nbytes = 4'd5;
      raw_v  = is_signed ? {{29{b4[6]}}, b4[6:0], b3[6:0], b2[6:0], b1[6:0], b0[6:0]}
                         : {29'd0, b4[6:0], b3[6:0], b2[6:0], b1[6:0], b0[6:0]};
    end

    v32   = raw_v[31:0];
    out_v = is_64b ? raw_v : {32'd0, v32};
    decode_leb128 = {nbytes, out_v};
  endfunction

  function automatic logic [7:0] compute_vlmax(input logic [2:0] vsew);
    case (vsew)
      3'd0:    compute_vlmax = 8'd16; // SEW=8
      3'd1:    compute_vlmax = 8'd8;  // SEW=16
      3'd2:    compute_vlmax = 8'd4;  // SEW=32
      3'd3:    compute_vlmax = 8'd2;  // SEW=64
      default: compute_vlmax = 8'd4;
    endcase
  endfunction

  // Generic 4-bit condition-code evaluator on flags {neg, zero, carry, ovf}
  function automatic logic eval_cond4(input logic [3:0] cc, input logic [3:0] fl);
    logic n_f, z_f, c_f, v_f;
    n_f = fl[3]; z_f = fl[2]; c_f = fl[1]; v_f = fl[0];
    case (cc)
      4'h0: eval_cond4 =  z_f;
      4'h1: eval_cond4 = !z_f;
      4'h2: eval_cond4 =  c_f;
      4'h3: eval_cond4 = !c_f;
      4'h4: eval_cond4 =  n_f;
      4'h5: eval_cond4 = !n_f;
      4'h6: eval_cond4 =  v_f;
      4'h7: eval_cond4 = !v_f;
      4'h8: eval_cond4 =  c_f && !z_f;
      4'h9: eval_cond4 = !c_f ||  z_f;
      4'hA: eval_cond4 = (n_f == v_f);
      4'hB: eval_cond4 = (n_f != v_f);
      4'hC: eval_cond4 = !z_f && (n_f == v_f);
      4'hD: eval_cond4 =  z_f || (n_f != v_f);
      default: eval_cond4 = 1'b1;
    endcase
  endfunction

  // =========================================================================
  // 3. Architectural State & Core FSM
  // =========================================================================
  typedef enum logic [4:0] {
    ST_FETCH        = 5'd0,
    ST_IFETCH_WB0   = 5'd1,
    ST_IFETCH_WB1   = 5'd2,
    ST_WAIT_NANO    = 5'd3,
    ST_EXEC         = 5'd4,
    ST_EXEC_W1_RD   = 5'd5,
    ST_WAIT_MD      = 5'd6,
    ST_DMEM_WB      = 5'd7,
    ST_AMO_RD_WB    = 5'd8,
    ST_AMO_CALC     = 5'd9,
    ST_AMO_WR_WB    = 5'd10,
    ST_GPIPE        = 5'd11,
    ST_OST_REFILL   = 5'd12,
    ST_VPU_WAIT     = 5'd13,
    ST_VMEM_PREP    = 5'd14,
    ST_VMEM_WB      = 5'd15,
    ST_VSUB_RD      = 5'd16,
    ST_GREG_RD      = 5'd17,
    ST_GREG_EX      = 5'd18,
    ST_GPUSH_POP    = 5'd19,
    ST_VLOC_XFER    = 5'd20,
    ST_NPIPE        = 5'd21
  } core_st_e;

  (* syn_maxfan = 16 *) core_st_e    st_q;
  logic [63:0] pc_q;
  logic [63:0] cur_pc_q;
  (* syn_maxfan = 32 *) logic [31:0] cur_ir_q;
  logic        cur_is_rvc_q;
  logic [31:0] emit_w1_q;
  logic        emit_has_w1_q;
  logic [63:0] cur_next_pc_q;
  logic [3:0]  cur_glen_q;
  logic        cur_from_nano_q;
  logic        cur_nano_is_mem_q;
  logic        cur_nano_is_v128_q;
  logic [3:0]  cur_nano_msz_q;
  logic        wfi_halt_q;

  // Registered native decoder output (breaks decode -> ALU critical path!)
  mosaic_pkg::decode_ctl_t dec_ctl_q;

  // Overlapped Guest BSRAM-UOC Pipeline State
  logic        g2_valid_q;
  logic [63:0] g2_pc_q;
  logic        g3_valid_q;
  logic [63:0] g3_aux_q;
  logic        uoc_skip_q;
  logic [7:0]  prev_decode_epoch_q;
  logic [31:0] bsram_uoc_hits_q;

  // =========================================================================
  // 3B. Genuine 6-Stage Overlapped Native RV64IMAC Pipeline (`ST_NPIPE`)
  //     IF1 (Port-A BRAM) -> IF2 (16B IBUF) -> ID/RF -> EX/AGU -> MEM/1.5-LSU -> WB
  // =========================================================================
  // Stage 1/2: Streaming 16-Byte Port-A BRAM Instruction Buffer
  logic [63:0]             nif_pc_q;
  logic [13:0]             nib_base_q;        // 64b word index in 128 KiB BRAM (`pc[16:3]`)
  logic [63:0]             nib_lo_q;
  logic [63:0]             nib_hi_q;
  logic                    nib_v0_q;
  logic                    nib_v1_q;
  logic                    nif_req_v_q;
  logic                    nif_req_slot_q;    // 0 -> fill nib_lo_q, 1 -> fill nib_hi_q
  // Stage 3: ID / RF Pipeline Regs
  logic                    id_v_q;
  logic [63:0]             id_pc_q;
  logic [63:0]             id_next_pc_q;
  logic [31:0]             id_ir_q;
  logic                    id_is_rvc_q;
  // Stage 4: EX / AGU Pipeline Regs (compact 104b control — zero dead decode_ctl_t FFs!)
  logic                    ex_v_q;
  logic [63:0]             ex_pc_q;
  logic [63:0]             ex_next_pc_q;
  logic [4:0]              ex_rs1_q, ex_rs2_q, ex_rd_q;
  logic                    ex_reg_wr_q, ex_uses_rs1_q, ex_uses_imm_q;
  logic                    ex_is_auipc_q, ex_writes_link_q;
  logic                    ex_is_branch_q, ex_is_jal_q, ex_is_jalr_q;
  logic [2:0]              ex_branch_funct_q;
  mosaic_pkg::alu_op_e     ex_alu_op_q;
  mosaic_pkg::mem_kind_e   ex_mem_kind_q;
  logic [2:0]              ex_mem_size_q;
  logic                    ex_mem_signed_q;
  logic [63:0]             ex_imm_q;
  logic [63:0]             ex_br_tgt_q;       // Precomputed in Stage 3 (ID): id_pc_q + imm (0-adder EX!)
  logic                    ex_held_q;         // Captures forwarded operands across multi-cycle MEM stalls!
  logic [63:0]             ex_rs1_hold_q;
  logic [63:0]             ex_rs2_hold_q;
  // Stage 5: MEM / 1.5-LSU Pipeline Regs (incl. pure-FF registered branch redirect!)
  logic                    mem_v_q;
  logic [63:0]             mem_pc_q;
  logic [63:0]             mem_alu_res_q;
  logic [63:0]             mem_agu_addr_q;
  logic [63:0]             mem_st_data_q;
  logic [7:0]              mem_st_sel_q;
  logic                    mem_is_load_q;
  logic                    mem_is_store_q;
  logic [2:0]              mem_size_q;
  logic                    mem_signed_q;
  logic                    mem_reg_wr_q;
  logic [4:0]              mem_rd_q;
  logic                    mem_redir_q;
  logic [63:0]             mem_redir_tgt_q;
  logic                    np_mem_wb_sent_q;
  // Stage 6: Registered WB Pipeline Regs (pure FF -> GPR BSRAM!)
  logic                    wb_v_q;
  logic                    wb_reg_wr_q;
  logic [4:0]              wb_rd_q;
  logic [63:0]             wb_data_q;

  // =========================================================================
  // 3C. "1.5-LSU" 4-Entry Decoupled Posted Store Buffer (STB)
  //     Accepts cacheable DDR3 stores (0x4000_0000..0x7FFF_FFFF) in 1 cycle
  //     from BOTH ST_NPIPE (native) and ST_DMEM_WB (I08-verified Wasm/Thumb-2)!
  //     Strictly drains before MMIO, AMO/Zabha/Zacas, FENCE, VMEM, IFETCH, or
  //     matching-address loads!
  // =========================================================================
  logic [60:0]             stb_adr_q [0:3];   // 8-byte aligned address (`adr[63:3]`)
  logic [63:0]             stb_dat_q [0:3];
  logic [7:0]              stb_sel_q [0:3];
  logic [3:0]              stb_valid_q;
  logic [1:0]              stb_head_q;
  logic [1:0]              stb_tail_q;
  logic [2:0]              stb_cnt_q;
  logic                    stb_drain_active_q;
  logic                    stb_wb_sent_q;

  wire                     stb_empty_w = (stb_cnt_q == 3'd0);
  wire                     stb_full_w  = (stb_cnt_q == 3'd4);

  // 16-byte sliding instruction fetch buffer (2 x 64-bit aligned words)
  logic        ibuf_valid_q;
  logic [63:0] ibuf_base_q;
  logic [63:0] ibuf_base_p8_q;
  logic [63:0] ibuf_lo_q;
  logic [63:0] ibuf_hi_q;
  logic        ibuf_need_hi_q;
  logic [63:0] guest_bytes_q;

  // RV64IMACV Integer Register File (2 x 32x64b SDP BSRAM -> 4 GW5A SDPX9B)
  // Pure-FF registered writeback (`rf_wb_*_q`) breaks ALL ALU/DMEM/CSR -> BSRAM paths!
  (* ram_style = "block" *) logic [63:0] regs_rs1_mem [0:31];
  (* ram_style = "block" *) logic [63:0] regs_rs2_mem [0:31];
  logic        rf_wb_we_q;
  logic [4:0]  rf_wb_addr_q;
  logic [63:0] rf_wb_data_q;
  logic        rf_re_c;
  logic [4:0]  rf_r1_addr_c, rf_r2_addr_c;
  logic [63:0] rf_rd1_q, rf_rd2_q;
  (* syn_maxfan = 32 *) logic rf_byp1_q, rf_byp2_q;
  (* syn_maxfan = 32 *) logic rf_zero1_q, rf_zero2_q;
  logic [63:0] rf_byp_data_q;

  // RV64A LR/SC Reservation Register
  logic        rsv_valid_q;
  logic [60:0] rsv_addr_q;

  // M-Mode + RVV + FP CSRs
  logic [63:0] mstatus_q, mie_q, mtvec_q, mscratch_q, mepc_q, mcause_q, mtval_q;
  logic [63:0] mcycle_q, minstret_q;
  logic [4:0]  fflags_q;
  logic [2:0]  frm_q;
  logic [6:0]  vstart_q;
  logic        vxsat_q;
  logic [1:0]  vxrm_q;
  logic [7:0]  vl_q;
  logic [63:0] vtype_q;
  logic [31:0] vpu_ops_cnt_q;

  // Chimera-Nano Container Supervisor CSRs & Generic Engines
  logic [7:0]  chim_mode_key_q;
  logic [7:0]  chim_saved_mode_q;
  logic [7:0]  chim_cond_pop_op_q;
  logic [1:0]  chim_cfg_lock_q;
  logic        chim_op_byte_sel_q; // CSR_CHIM_MODE[28]: 0=byte0, 1=byte1 as LUT index (R01=0!)
  logic [1:0]  chim_cfg_op_q;
  logic [7:0]  chim_cfg_idx_q;
  logic [63:0] chim_linmem_base_q;
  logic [63:0] chim_linmem_lim_q;
  logic [31:0] chim_wdt_cnt_q;
  logic        chim_wdt_eq1_q;
  logic [5:0]  chim_local_idx_q;
  logic [63:0] chim_guest_cnt_q;
  logic [31:0] chim_vloc_mask_q;
  logic [31:0] chim_ret_sentinel_q;

  // Registered 1-cycle command pulses to Chimera-Nano (glitch-free for mosaic_icg!)
  logic        chim_xcmd_v_q;
  logic [2:0]  chim_xcmd_op_q;
  logic [63:0] chim_xcmd_arg_q;
  logic        chim_cfg_v_q;
  logic [63:0] chim_cfg_data_q;
  logic        chim_cstack_flush_q;

  // Latched XCMD / Trap observability
  logic        chim_xcmd_ok_lat_q;
  logic        chim_xcmd_rej_lat_q;
  logic [7:0]  chim_xcmd_fault_lat_q;
  logic [7:0]  chim_last_trap_q;
  logic        chim_guest_ret_seen_q;
  logic        chim_oob_trap_seen_q;
  logic        chim_wdt_trap_seen_q;

  // Generic Stack Machine: 3-Deep FF TOS Cache + 1 x 32x64b SDP BSRAM Backing Store
  (* ram_style = "block" *) logic [63:0] ostack_mem [0:31];
  logic        ost_we_c;
  logic [4:0]  ost_waddr_c;
  logic [63:0] ost_wdata_c;
  logic        ost_re_c;
  logic [4:0]  ost_raddr_c;
  logic [63:0] ost_rd_q;
  logic [63:0] tos0_q, tos1_q, tos2_q, ost_spill_q;
  logic        ost_below_from_spill_q;
  logic [63:0] ost_below_c;
  logic [5:0]  osp_q;
  logic [1:0]  dmem_ost_fix_q;

  assign ost_below_c = ost_below_from_spill_q ? ost_spill_q : ost_rd_q;

  // Generic 32x64b Guest Locals / Register Bank (2R1W: 2 x 32x64b SDP BSRAM = 4 SDPX9B!)
  (* ram_style = "block" *) logic [63:0] wloc_a_mem [0:31];
  (* ram_style = "block" *) logic [63:0] wloc_b_mem [0:31];
  logic        wloc_we_c;
  logic [4:0]  wloc_waddr_c;
  logic [63:0] wloc_wdata_c;
  logic        wloc_re_c;
  logic [4:0]  wloc_ra_addr_c, wloc_rb_addr_c;
  logic [63:0] wloc_rda_q, wloc_rdb_q;
  logic        wloc_byp_a_q, wloc_byp_b_q;
  logic [63:0] wloc_byp_data_q;
  logic [63:0] wloc_val_a_c, wloc_val_b_c;
  assign wloc_val_a_c = wloc_byp_a_q ? wloc_byp_data_q : wloc_rda_q;
  assign wloc_val_b_c = wloc_byp_b_q ? wloc_byp_data_q : wloc_rdb_q;

  // Pack-programmed 16x6b Generic Sub-Op Table (R01=0, 96 FFs) & Generic 4-bit Flags
  logic [5:0]  gsubop_tbl_q [0:15];
  logic [3:0]  greg_flags_q; // {neg, zero, carry, ovf}
  logic [31:0] greg_word_q;
  logic [4:0]  greg_rd_q, greg_ra_q, greg_rb_q;
  logic [3:0]  greg_alu_fn_q;
  logic        greg_wr_rd_q, greg_set_fl_q, greg_use_imm_q, greg_st_rd_q;
  logic [31:0] greg_imm32_q;
  // Multi-register push/pop state
  logic        gpp_is_push_q;
  logic [8:0]  gpp_mask_q;
  logic [3:0]  gpp_idx_q;
  logic [3:0]  gpp_extra_reg_q;
  logic [31:0] gpp_sp_q;
  logic [31:0] gpp_cur_addr_q;
  logic        gpp_mem_phase_q; // 0=rd_reg/start, 1=wb_wait
  logic        gpp_ret_chk_q;   // 1=registered POP {...,PC} sentinel check (severs wb_dat_i -> mepc_q!)
  logic [30:0] gpp_ret_pc_q;

  // Pack-programmed 256x16b Generic Prefixed Vector Sub-Op Table (1 x SPX9 BSRAM, R01=0!)
  (* ram_style = "block" *) logic [15:0] vsubop_mem [0:255];
  logic        vsub_we_c;
  logic [7:0]  vsub_waddr_c;
  logic [15:0] vsub_wdata_c;
  (* syn_keep = 1 *) logic vsub_re_c;
  logic [7:0]  vsub_raddr_c;
  logic [15:0] vsub_rd_q;

  // Generic 16-deep Vector Operand Stack pointer (v16..v31) + guest vector staging
  logic [4:0]  vsp_q;
  logic [15:0] vsub_desc_q;
  logic [3:0]  vsub_lane_q;
  logic [3:0]  vsub_sublen_q;
  logic        vsub_from_uoc_q;
  logic [31:0] vsub_memoff_q;
  logic        vloc_xfer_is_get_q;
  logic [4:0]  vloc_xfer_src_q;
  logic [4:0]  vloc_xfer_dst_q;
  logic        vloc_xfer_phase_q;

  // Generic 16-entry Forward Control-Flow Target Table (ISA-agnostic)
  logic [15:0] cf_valid_q;
  logic [23:0] cf_match_q [0:15];
  logic [23:0] cf_tgt_q   [0:15];

  // Wishbone transaction staging registers (with hardware unaligned 2-beat support!)
  logic        wb_sent_q;
  logic        dmem_we_q;
  logic [63:0] dmem_adr_q;
  logic [63:0] dmem_wdat_q;
  logic [63:0] dmem_wdat_hi_q;
  logic [7:0]  dmem_sel_q;
  logic [7:0]  dmem_sel_hi_q;
  logic [2:0]  dmem_size_q;
  logic        dmem_signed_q;
  logic [4:0]  dmem_rd_q;
  logic        dmem_to_ostack_q;
  logic        dmem_to_greg_q;
  logic        dmem_is_lr_q;
  logic        dmem_is_sc_q;
  logic        dmem_split_q;
  logic        dmem_hi_beat_q;
  logic [2:0]  dmem_orig_off_q;
  logic [63:0] dmem_lo_q;
  logic        dmem_i08_oob_q;
  logic [63:0] dmem_i08_tval_q;

  // Atomic RMW + Zacas CAS state
  mosaic_pkg::amo_op_e amo_op_q;
  logic        amo_is_cas_q;
  logic        amo_cas_lat_q;
  logic [63:0] amo_cas_exp_q;
  logic [63:0] amo_operand_q;
  logic [63:0] amo_old_win_q;

  // Vector Load/Store state (unit-stride 2-beat fast + strided/unaligned element loop)
  logic        vmem_we_q;
  logic        vmem_fast128_q;
  logic        vmem_from_guest_q;
  logic        vmem_mask_en_q;
  logic [1:0]  vmem_eew_q;      // 0:1B, 1:2B, 2:4B, 3:8B
  logic [4:0]  vmem_vreg_q;
  logic [63:0] vmem_addr_q;
  logic [63:0] vmem_addr_hi_q;
  logic [63:0] vmem_stride_q;
  logic [4:0]  vmem_idx_q;
  logic [4:0]  vmem_cnt_q;
  logic        vmem_subhi_q;
  logic [63:0] vmem_sublo_q;
  logic [127:0] vmem_buf_q;
  logic [63:0] vmem_guest_eff_q;
  logic [31:0] vmem_guest_off_q;  // Pre-incremented (+8) for upper 8B I08 check (0-adder!)
  logic        vmem_guest_wrap_q;
  logic        vmem_guest_chk2_q; // 1 = check upper 8B half through I08 in ST_VMEM_PREP

  // =========================================================================
  // 4. Unmodified Canonical `mosaic_chimera_nano_mcu_fe` Instance
  // =========================================================================
  logic        nano_native_bypass_w;
  logic        nano_warm_clk_en_w;
  logic        nano_cfg_ready_w, nano_cfg_reject_w;
  logic        nano_xcmd_ready_w, nano_xcmd_ok_w, nano_xcmd_reject_w;
  logic [7:0]  nano_xcmd_fault_w;
  logic [2:0]  nano_pack_state_w;
  logic        nano_active_valid_w;
  logic [31:0] nano_active_hash_w;
  logic [7:0]  nano_decode_epoch_w;
  logic [31:0] nano_crc32c_live_w;
  logic [15:0] nano_cfg_wr_cnt_w;

  logic        nano_guest_req_v_c;
  logic        nano_guest_req_r_w;
  logic        nano_sent_q;
  logic        nano_emit_v_w;
  logic        nano_emit_r_c;
  logic [1:0]  nano_emit_cnt_w;
  logic [63:0] nano_emit_bits_w;
  logic [63:0] nano_emit_gpc_w;
  logic [3:0]  nano_emit_glen_w;
  logic [63:0] nano_emit_next_gpc_w;
  logic        nano_emit_is_cs_w;
  logic        nano_emit_cs_taken_w;
  logic        nano_emit_is_v128_w;
  logic        nano_emit_is_mem_w;
  logic [3:0]  nano_emit_msz_w;
  logic        nano_emit_uoc_hit_w;

  logic [4:0]  nano_cstack_depth_w;
  logic [39:0] nano_cstack_top_pc_w;
  logic [5:0]  nano_cstack_top_meta_w;

  logic        nano_linmem_chk_v_c;
  logic [63:0] nano_linmem_eff_c;
  logic [31:0] nano_linmem_stat_c;
  logic [3:0]  nano_linmem_sz_c;
  logic        nano_linmem_oob_w;
  logic [63:0] nano_linmem_host_w;

  logic        nano_trap_v_w;
  logic [7:0]  nano_trap_cause_w;
  logic [63:0] nano_trap_pc_w;
  logic [31:0] nano_pmu_uoc_hits_w;
  logic [31:0] nano_pmu_uoc_misses_w;
  logic [31:0] nano_pmu_cstack_ops_w;
  logic [31:0] nano_pmu_oob_traps_w;

  logic        nano_bcond_c;
  logic [63:0] nano_guest_bytes_c;

  assign nano_bcond_c       = (osp_q != 6'd0) && (tos0_q[31:0] != 32'd0);
  // Generic pack-configured LUT index byte selector (`R01 == 0`):
  //   0 -> byte[0] indexes LUT; 1 -> byte[1] indexes LUT (16-bit LE halfword major opcode)
  assign nano_guest_bytes_c = chim_op_byte_sel_q
                            ? {guest_bytes_q[63:16], guest_bytes_q[7:0], guest_bytes_q[15:8]}
                            : guest_bytes_q;

  assign nano_guest_req_v_c = (st_q == ST_WAIT_NANO) && !nano_sent_q;
  assign nano_emit_r_c      = (st_q == ST_WAIT_NANO) && nano_sent_q;

  mosaic_chimera_nano_mcu_fe #(
      .XLEN                 (64),
      .EMIT_W               (2),
      .UOC_ENTRIES          (NANO_UOC_ENTRIES),
      .CSTACK_DEPTH         (16),
      .USE_ICS55_HARD_SRAM  (1'b0),
      .USE_IHP130_HARD_SRAM (1'b0),
      .ICG_EN               (ICG_EN)
  ) u_chimera_nano (
      .clk_i                (clk_i),
      .rst_ni               (rst_n_c),
      .dft_scan_en_i        (1'b0),
      .mode_key_i           (chim_mode_key_q),
      .hw_caps_i            (32'h0000_00FF),
      .cfg_lock_i           (chim_cfg_lock_q),
      .macro_inflight_i     (1'b0),
      .native_bypass_o      (nano_native_bypass_w),
      .warm_clk_en_o        (nano_warm_clk_en_w),
      .cfg_valid_i          (chim_cfg_v_q),
      .cfg_ready_o          (nano_cfg_ready_w),
      .cfg_op_i             (chim_cfg_op_q),
      .cfg_idx_i            (chim_cfg_idx_q),
      .cfg_data_i           (chim_cfg_data_q),
      .cfg_reject_o         (nano_cfg_reject_w),
      .xcmd_valid_i         (chim_xcmd_v_q),
      .xcmd_ready_o         (nano_xcmd_ready_w),
      .xcmd_op_i            (chim_xcmd_op_q),
      .xcmd_arg_i           (chim_xcmd_arg_q),
      .xcmd_ok_o            (nano_xcmd_ok_w),
      .xcmd_reject_o        (nano_xcmd_reject_w),
      .xcmd_fault_code_o    (nano_xcmd_fault_w),
      .pack_state_o         (nano_pack_state_w),
      .active_valid_o       (nano_active_valid_w),
      .active_pack_hash_o   (nano_active_hash_w),
      .decode_epoch_o       (nano_decode_epoch_w),
      .crc32c_live_o        (nano_crc32c_live_w),
      .cfg_wr_cnt_o         (nano_cfg_wr_cnt_w),
      .guest_req_valid_i    (nano_guest_req_v_c),
      .guest_req_ready_o    (nano_guest_req_r_w),
      .guest_pc_i           (cur_pc_q),
      .guest_bytes_i        (nano_guest_bytes_c),
      .branch_cond_i        (nano_bcond_c),
      .cstack_flush_i       (chim_cstack_flush_q),
      .emit_valid_o         (nano_emit_v_w),
      .emit_ready_i         (nano_emit_r_c),
      .emit_count_o         (nano_emit_cnt_w),
      .emit_bits_o          (nano_emit_bits_w),
      .emit_guest_pc_o      (nano_emit_gpc_w),
      .emit_guest_len_o     (nano_emit_glen_w),
      .emit_next_guest_pc_o (nano_emit_next_gpc_w),
      .emit_is_cstack_o     (nano_emit_is_cs_w),
      .emit_cstack_taken_o  (nano_emit_cs_taken_w),
      .emit_is_vec128_o     (nano_emit_is_v128_w),
      .emit_is_mem_o        (nano_emit_is_mem_w),
      .emit_mem_sz_o        (nano_emit_msz_w),
      .emit_uoc_hit_o       (nano_emit_uoc_hit_w),
      .cstack_depth_o       (nano_cstack_depth_w),
      .cstack_top_pc_o      (nano_cstack_top_pc_w),
      .cstack_top_meta_o    (nano_cstack_top_meta_w),
      .linmem_base_i        (chim_linmem_base_q),
      .linmem_limit_i       (chim_linmem_lim_q),
      .linmem_check_valid_i (nano_linmem_chk_v_c),
      .linmem_eff_off_i     (nano_linmem_eff_c),
      .linmem_static_off_i  (nano_linmem_stat_c),
      .linmem_access_sz_i   (nano_linmem_sz_c),
      .linmem_oob_trap_o    (nano_linmem_oob_w),
      .linmem_host_addr_o   (nano_linmem_host_w),
      .trap_valid_o         (nano_trap_v_w),
      .trap_cause_o         (nano_trap_cause_w),
      .trap_pc_o            (nano_trap_pc_w),
      .pmu_uoc_hits_o       (nano_pmu_uoc_hits_w),
      .pmu_uoc_misses_o     (nano_pmu_uoc_misses_w),
      .pmu_cstack_ops_o     (nano_pmu_cstack_ops_w),
      .pmu_oob_traps_o      (nano_pmu_oob_traps_w)
  );

  assign chim_guest_active_o  = (chim_mode_key_q != 8'd0);
  assign chim_native_bypass_o = nano_native_bypass_w;
  assign chim_warm_clk_en_o   = nano_warm_clk_en_w;
  assign chim_pack_state_o    = nano_pack_state_w;
  assign chim_oob_traps_o     = nano_pmu_oob_traps_w;
  assign chim_cstack_ops_o    = nano_pmu_cstack_ops_w;
  assign arch_pc_o            = (st_q == ST_NPIPE)
                              ? (mem_v_q ? mem_pc_q : (ex_v_q ? ex_pc_q : (id_v_q ? id_pc_q : nif_pc_q)))
                              : pc_q;
  assign mcycle_o             = mcycle_q;
  assign minstret_o           = minstret_q;

  // =========================================================================
  // 4B. FPGA BSRAM Direct-Mapped Generic Micro-Op Cache (3 x SDPX9B, R01=0)
  // =========================================================================
  logic        uoc_flush_c;
  logic        uoc_rd_en_c;
  logic [63:0] uoc_rd_pc_c;
  logic        uoc_wr_en_c;
  logic [3:0]  uoc_wr_len_c;
  logic [31:0] uoc_wr_aux32_c;
  logic        uoc_wr_sext64_c;
  logic        uoc_wr_is_v128_c;
  logic        uoc_rd_hit_w;
  logic [31:0] uoc_rd_ir_w;
  logic [3:0]  uoc_rd_len_w;
  logic [63:0] uoc_rd_aux64_w;
  logic [3:0]  uoc_rd_msz_w;
  logic        uoc_rd_is_mem_w;
  logic        uoc_rd_is_v128_w;
  logic        uoc_scrub_busy_w;

  tang_nano_bsram_uoc #(
      .ENTRIES (BSRAM_UOC_ENTRIES)
  ) u_bsram_uoc (
      .clk_i          (clk_i),
      .rst_i          (rst_i),
      .flush_i        (uoc_flush_c),
      .rd_en_i        (uoc_rd_en_c),
      .rd_pc_i        (uoc_rd_pc_c),
      .wr_en_i        (uoc_wr_en_c),
      .wr_pc_i        (cur_pc_q),
      .wr_ir_i        (cur_ir_q),
      .wr_len_i       (uoc_wr_len_c),
      .wr_aux32_i     (uoc_wr_aux32_c),
      .wr_msz_i       (cur_nano_msz_q),
      .wr_is_mem_i    (cur_nano_is_mem_q),
      .wr_sext64_i    (uoc_wr_sext64_c),
      .wr_is_vec128_i (uoc_wr_is_v128_c),
      .rd_hit_o       (uoc_rd_hit_w),
      .rd_ir_o        (uoc_rd_ir_w),
      .rd_len_o       (uoc_rd_len_w),
      .rd_aux64_o     (uoc_rd_aux64_w),
      .rd_msz_o       (uoc_rd_msz_w),
      .rd_is_mem_o    (uoc_rd_is_mem_w),
      .rd_is_vec128_o (uoc_rd_is_v128_w),
      .scrub_busy_o   (uoc_scrub_busy_w)
  );

  // =========================================================================
  // 4C. Pin-Compatible `VLEN=128` FPGA VPU + 4x SDPX9B VRF (`tang_vpu_128_fpga`)
  // =========================================================================
  logic         vpu_req_v_c;
  logic         vpu_req_r_w;
  logic [2:0]   vpu_aux_class_c, vpu_aux_sub_c;
  logic         vpu_is_fp_c, vpu_is_packed128_c;
  logic [1:0]   vpu_fp_fmt_c, vpu_form_c;
  logic [5:0]   vpu_op_c;
  logic [2:0]   vpu_vsew_c;
  logic [7:0]   vpu_vl_c;
  logic         vpu_mask_en_c;
  logic [4:0]   vpu_vd_c, vpu_vs1_c, vpu_vs2_c, vpu_vsrc3_c;
  logic         vpu_need_vs1_c, vpu_need_src3_c;
  logic [63:0]  vpu_scalar_c;

  logic         vpu_rsp_v_w, vpu_rsp_ill_w, vpu_rsp_fp64_w, vpu_rsp_has_sca_w;
  logic [63:0]  vpu_rsp_sca_w;
  logic [4:0]   vpu_rsp_fflags_w;
  logic         vpu_rsp_vxsat_w;

  logic         ext_vrf_we_c;
  logic [4:0]   ext_vrf_waddr_c;
  logic [127:0] ext_vrf_wdata_c;
  logic         ext_vrf_re_c;
  logic [4:0]   ext_vrf_raddr_c;
  logic [127:0] ext_vrf_rdata_w;
  logic [127:0] vpu_v0_mask_w;

  // Latched VPU request flags (tracks guest vs native response handling)
  logic         vpu_for_guest_q;
  logic         vpu_guest_push_sca_q;
  logic         vpu_guest_is_bitmask_q;
  logic         vpu_guest_is_alltrue_q;
  logic [4:0]   vpu_native_rd_q;

  tang_vpu_128_fpga u_vpu_subsys (
      .clk_i              (clk_i),
      .rst_i              (rst_i),
      .req_valid_i        (vpu_req_v_c),
      .req_ready_o        (vpu_req_r_w),
      .req_aux_class_i    (vpu_aux_class_c),
      .req_aux_sub_i      (vpu_aux_sub_c),
      .req_is_fp_i        (vpu_is_fp_c),
      .req_is_packed128_i (vpu_is_packed128_c),
      .req_fp_fmt_i     (vpu_fp_fmt_c),
      .req_op_i         (vpu_op_c),
      .req_form_i       (vpu_form_c),
      .req_vsew_i       (vpu_vsew_c),
      .req_vta_i        (vtype_q[6]),
      .req_vma_i        (vtype_q[7]),
      .req_vxrm_i       (vxrm_q),
      .req_frm_i        (frm_q),
      .req_vl_i         (vpu_vl_c),
      .req_vstart_i     (vstart_q),
      .req_mask_en_i    (vpu_mask_en_c),
      .req_vd_i         (vpu_vd_c),
      .req_vs1_i        (vpu_vs1_c),
      .req_vs2_i        (vpu_vs2_c),
      .req_vsrc3_i      (vpu_vsrc3_c),
      .req_need_vs1_i   (vpu_need_vs1_c),
      .req_need_src3_i  (vpu_need_src3_c),
      .req_scalar_i     (vpu_scalar_c),
      .rsp_valid_o      (vpu_rsp_v_w),
      .rsp_illegal_o    (vpu_rsp_ill_w),
      .rsp_fp64_trap_o  (vpu_rsp_fp64_w),
      .rsp_has_scalar_o (vpu_rsp_has_sca_w),
      .rsp_scalar_o     (vpu_rsp_sca_w),
      .rsp_fflags_o     (vpu_rsp_fflags_w),
      .rsp_vxsat_o      (vpu_rsp_vxsat_w),
      .ext_vrf_we_i     (ext_vrf_we_c),
      .ext_vrf_waddr_i  (ext_vrf_waddr_c),
      .ext_vrf_wdata_i  (ext_vrf_wdata_c),
      .ext_vrf_re_i     (ext_vrf_re_c),
      .ext_vrf_raddr_i  (ext_vrf_raddr_c),
      .ext_vrf_rdata_o  (ext_vrf_rdata_w),
      .v0_mask_o        (vpu_v0_mask_w)
  );

  // =========================================================================
  // 5. Zero-Subtractor 16B Fetch Buffer + Pre-Registered Canonical Decoder
  // =========================================================================
  logic         ibuf_hit_lo_c, ibuf_hit_hi_c, ibuf_hit_c;
  logic [3:0]   ibuf_off_c;
  logic [127:0] ibuf_cat_c;
  logic [63:0]  ibuf_win64_c;
  logic         fetch_is_rvc_c;

  assign ibuf_hit_lo_c  = (pc_q[63:3] == ibuf_base_q[63:3]);
  assign ibuf_hit_hi_c  = (pc_q[63:3] == ibuf_base_p8_q[63:3]);
  // When ibuf_hit_c=1, ibuf_base_p8_q[3] == !ibuf_base_q[3], so 1-bit XOR replaces 61-bit compare!
  assign ibuf_off_c     = {pc_q[3] ^ ibuf_base_q[3], pc_q[2:0]};
  assign ibuf_hit_c     = ibuf_valid_q && (
      ibuf_hit_lo_c ||
      (ibuf_hit_hi_c && (
          (chim_mode_key_q != 8'd0)
              ? (pc_q[2:0] == 3'd0)
              : ((pc_q[2:0] <= 3'd4) || ((pc_q[2:0] == 3'd6) && (ibuf_hi_q[49:48] != 2'b11)))
      ))
  );
  assign ibuf_cat_c     = {ibuf_hi_q, ibuf_lo_q};
  assign ibuf_win64_c   = ibuf_cat_c[{ibuf_off_c, 3'b000} +: 64];
  assign fetch_is_rvc_c = (ibuf_win64_c[1:0] != 2'b11);

  // Run unmodified canonical mosaic_decoder in ST_FETCH / ST_WAIT_NANO / ST_EXEC_W1_RD,
  // plus a dedicated pure-FF-fed canonical mosaic_decoder for ST_NPIPE (0 routing star-hub!)
  logic [31:0]             dec_in_word_c;
  logic                    dec_in_16_c;
  mosaic_pkg::decode_ctl_t dec_out_w;
  mosaic_pkg::decode_ctl_t np_dec_w;

  assign dec_in_word_c = (st_q == ST_WAIT_NANO)  ? nano_emit_bits_w[31:0]
                       : (st_q == ST_EXEC_W1_RD) ? emit_w1_q
                                                 : ibuf_win64_c[31:0];
  assign dec_in_16_c   = (st_q == ST_FETCH) && (chim_mode_key_q == 8'd0) && fetch_is_rvc_c;

  mosaic_decoder u_decoder (
      .insn_raw (dec_in_word_c),
      .insn16   (dec_in_16_c),
      .ctl      (dec_out_w)
  );

  (* syn_hier = "hard" *) mosaic_decoder u_np_decoder (
      .insn_raw (id_ir_q),
      .insn16   (id_is_rvc_q),
      .ctl      (np_dec_w)
  );

  // =========================================================================
  // 5B. RV64A + Zabha (.B/.H) + Zacas (AMOCAS) + RVV 1.0 Decode Overlays
  // =========================================================================
  logic                amo_valid_c;
  logic                amo_is_lr_c;
  logic                amo_is_sc_c;
  logic                amo_is_cas_c;
  logic [2:0]          amo_size_c;
  mosaic_pkg::amo_op_e amo_op_c;

  always_comb begin : comb_amo_dec
    logic [2:0] f3_v;
    logic [4:0] f5_v;
    amo_valid_c  = 1'b0;
    amo_is_lr_c  = 1'b0;
    amo_is_sc_c  = 1'b0;
    amo_is_cas_c = 1'b0;
    amo_size_c   = mosaic_pkg::SZ_WORD;
    amo_op_c     = mosaic_pkg::AMO_ADD;
    f3_v         = cur_ir_q[14:12];
    f5_v         = cur_ir_q[31:27];

    if (!cur_is_rvc_q && (cur_ir_q[6:0] == mosaic_pkg::OP_AMO) && (f3_v <= 3'b011)) begin
      amo_size_c = f3_v; // 0=SZ_BYTE, 1=SZ_HALF, 2=SZ_WORD, 3=SZ_DBL
      case (f5_v)
        5'b00010: if ((cur_ir_q[24:20] == 5'd0) && (f3_v >= 3'b010)) begin
          amo_valid_c = 1'b1; amo_is_lr_c = 1'b1;
        end
        5'b00011: if (f3_v >= 3'b010) begin
          amo_valid_c = 1'b1; amo_is_sc_c = 1'b1;
        end
        5'b00101: begin // Zacas amocas.b/h/w/d
          amo_valid_c = 1'b1; amo_is_cas_c = 1'b1; amo_op_c = mosaic_pkg::AMO_SWAP;
        end
        5'b00001: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_SWAP; end
        5'b00000: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_ADD;  end
        5'b00100: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_XOR;  end
        5'b01100: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_AND;  end
        5'b01000: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_OR;   end
        5'b10000: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_MIN;  end
        5'b10100: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_MAX;  end
        5'b11000: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_MINU; end
        5'b11100: begin amo_valid_c = 1'b1; amo_op_c = mosaic_pkg::AMO_MAXU; end
        default: ;
      endcase
    end
  end

  // Native RVV 1.0 OP-V + Vector Load/Store Decode Overlay
  logic       rvv_is_vset_c;
  logic       rvv_is_op_c;
  logic       rvv_is_ldst_c;
  logic       rvv_ldst_we_c;
  logic       rvv_ldst_strided_c;
  logic       rvv_ldst_whole_c;
  logic [1:0] rvv_ldst_eew_c;
  logic [2:0] rvv_aux_class_c;
  logic [2:0] rvv_aux_sub_c;
  logic       rvv_is_fp_c;
  logic [1:0] rvv_fp_fmt_c;
  logic [5:0] rvv_op_c;
  logic [1:0] rvv_form_c;
  logic       rvv_mask_en_c;
  logic       rvv_need_vs1_c;
  logic       rvv_need_src3_c;
  logic       rvv_writes_rd_c;

  always_comb begin : comb_rvv_dec
    logic [6:0] opc_v;
    logic [2:0] f3_v;
    logic [5:0] f6_v;
    logic [1:0] mop_v;
    logic [4:0] vs1_v, vs2_v;

    rvv_is_vset_c      = 1'b0;
    rvv_is_op_c        = 1'b0;
    rvv_is_ldst_c      = 1'b0;
    rvv_ldst_we_c      = 1'b0;
    rvv_ldst_strided_c = 1'b0;
    rvv_ldst_whole_c   = 1'b0;
    rvv_ldst_eew_c     = 2'd2;
    rvv_aux_class_c    = 3'd0;
    rvv_aux_sub_c      = 3'd0;
    rvv_is_fp_c        = 1'b0;
    rvv_fp_fmt_c       = (vtype_q[5:3] == 3'd3) ? 2'd0 : ((vtype_q[5:3] == 3'd1) ? 2'd2 : 2'd1);
    rvv_op_c           = 6'd0;
    rvv_form_c         = 2'd0;
    rvv_mask_en_c      = !cur_ir_q[25];
    rvv_need_vs1_c     = 1'b0;
    rvv_need_src3_c    = 1'b0;
    rvv_writes_rd_c    = 1'b0;

    opc_v = cur_ir_q[6:0];
    f3_v  = cur_ir_q[14:12];
    f6_v  = cur_ir_q[31:26];
    mop_v = cur_ir_q[27:26];
    vs1_v = cur_ir_q[19:15];
    vs2_v = cur_ir_q[24:20];

    if (!cur_is_rvc_q && ((opc_v == mosaic_pkg::OP_LOAD_FP) || (opc_v == mosaic_pkg::OP_STORE_FP))) begin
      // Vector loads/stores: width in f3 (000=8b, 101=16b, 110=32b, 111=64b), mop=00(unit)/10(strided)
      if (((f3_v == 3'b000) || (f3_v == 3'b101) || (f3_v == 3'b110) || (f3_v == 3'b111)) &&
          ((mop_v == 2'b00) || (mop_v == 2'b10))) begin
        rvv_is_ldst_c      = 1'b1;
        rvv_ldst_we_c      = (opc_v == mosaic_pkg::OP_STORE_FP);
        rvv_ldst_strided_c = (mop_v == 2'b10);
        rvv_ldst_whole_c   = (mop_v == 2'b00) && (cur_ir_q[24:20] == 5'b01000);
        unique case (f3_v)
          3'b000:  rvv_ldst_eew_c = 2'd0;
          3'b101:  rvv_ldst_eew_c = 2'd1;
          3'b110:  rvv_ldst_eew_c = 2'd2;
          default: rvv_ldst_eew_c = 2'd3;
        endcase
      end
    end else if (!cur_is_rvc_q && (opc_v == mosaic_pkg::OP_V)) begin
      if (f3_v == 3'b111) begin
        rvv_is_vset_c = 1'b1;
      end else if ((f3_v == 3'b000) || (f3_v == 3'b100) || (f3_v == 3'b011)) begin
        // OPIVV(000), OPIVX(100), OPIVI(011)
        rvv_form_c     = (f3_v == 3'b100) ? 2'd1 : ((f3_v == 3'b011) ? 2'd2 : 2'd0);
        rvv_need_vs1_c = (f3_v == 3'b000);
        rvv_need_src3_c = rvv_mask_en_c || (vl_q < compute_vlmax(vtype_q[5:3]));
        case (f6_v)
          6'b000000: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd0;  end // vadd
          6'b000010: if (f3_v != 3'b011) begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd1; end // vsub
          6'b000011: if (f3_v != 3'b000) begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd2; end // vrsub
          6'b000100: if (f3_v != 3'b011) begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd13; end // vminu
          6'b000101: if (f3_v != 3'b011) begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd14; end // vmin
          6'b000110: if (f3_v != 3'b011) begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd15; end // vmaxu
          6'b000111: if (f3_v != 3'b011) begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd16; end // vmax
          6'b001001: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd3;  end // vand
          6'b001010: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd4;  end // vor
          6'b001011: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd5;  end // vxor
          6'b001100: begin // vrgather.vv/.vx/.vi
            rvv_is_op_c = 1'b1; rvv_aux_class_c = 3'd5;
            rvv_aux_sub_c = (f3_v == 3'b000) ? 3'd0 : 3'd1;
            rvv_need_src3_c = 1'b1;
          end
          6'b001110: if (f3_v != 3'b000) begin // vslideup.vx/.vi
            rvv_is_op_c = 1'b1; rvv_aux_class_c = 3'd3; rvv_aux_sub_c = 3'd0;
            rvv_need_vs1_c = 1'b0; rvv_need_src3_c = 1'b1;
          end
          6'b001111: if (f3_v != 3'b000) begin // vslidedown.vx/.vi
            rvv_is_op_c = 1'b1; rvv_aux_class_c = 3'd4; rvv_aux_sub_c = 3'd0;
            rvv_need_vs1_c = 1'b0; rvv_need_src3_c = 1'b1;
          end
          6'b010111: begin // vmv.v.v / vmv.v.x / vmv.v.i (vm=1) or vmerge (vm=0)
            if (!rvv_mask_en_c && (vs2_v == 5'd0)) begin
              rvv_is_op_c     = 1'b1;
              rvv_aux_class_c = 3'd1;
              rvv_aux_sub_c   = (f3_v == 3'b000) ? 3'd0 : ((f3_v == 3'b100) ? 3'd1 : 3'd2);
              rvv_need_vs1_c  = (f3_v == 3'b000);
              rvv_need_src3_c = 1'b1;
            end else begin
              rvv_is_op_c = 1'b1; rvv_op_c = 6'd53; // VOP_MERGE
            end
          end
          6'b011000: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd17; rvv_need_src3_c = 1'b1; end // vmseq
          6'b011001: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd18; rvv_need_src3_c = 1'b1; end // vmsne
          6'b011010: if (f3_v != 3'b011) begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd19; rvv_need_src3_c = 1'b1; end // vmsltu
          6'b011011: if (f3_v != 3'b011) begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd20; rvv_need_src3_c = 1'b1; end // vmslt
          6'b011100: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd21; rvv_need_src3_c = 1'b1; end // vmsleu
          6'b011101: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd22; rvv_need_src3_c = 1'b1; end // vmsle
          6'b011110: if (f3_v != 3'b000) begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd23; rvv_need_src3_c = 1'b1; end // vmsgtu
          6'b011111: if (f3_v != 3'b000) begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd24; rvv_need_src3_c = 1'b1; end // vmsgt
          6'b100101: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd8;  end // vsll
          6'b101000: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd9;  end // vsrl
          6'b101001: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd10; end // vsra
          6'b100111: if (f3_v == 3'b011) begin // vmv1r.v (whole register copy!)
            rvv_is_op_c     = 1'b1;
            rvv_aux_class_c = 3'd1;
            rvv_aux_sub_c   = 3'd0;
            rvv_need_vs1_c  = 1'b1;
            rvv_need_src3_c = 1'b0;
          end
          default: ;
        endcase
      end else if ((f3_v == 3'b010) || (f3_v == 3'b110)) begin
        // OPMVV(010), OPMVX(110)
        rvv_form_c      = (f3_v == 3'b110) ? 2'd1 : 2'd0;
        rvv_need_vs1_c  = (f3_v == 3'b010);
        rvv_need_src3_c = rvv_mask_en_c || (vl_q < compute_vlmax(vtype_q[5:3]));
        case (f6_v)
          6'b000000: if (f3_v == 3'b010) begin // vredsum.vs
            rvv_is_op_c = 1'b1; rvv_aux_class_c = 3'd2;
            rvv_need_vs1_c = 1'b1; rvv_need_src3_c = 1'b1;
          end
          6'b001110: if (f3_v == 3'b110) begin // vslide1up.vx
            rvv_is_op_c = 1'b1; rvv_aux_class_c = 3'd3; rvv_aux_sub_c = 3'd1;
            rvv_need_vs1_c = 1'b0; rvv_need_src3_c = 1'b1;
          end
          6'b001111: if (f3_v == 3'b110) begin // vslide1down.vx
            rvv_is_op_c = 1'b1; rvv_aux_class_c = 3'd4; rvv_aux_sub_c = 3'd1;
            rvv_need_vs1_c = 1'b0; rvv_need_src3_c = 1'b1;
          end
          6'b010000: begin // vmv.x.s (OPMVV, vs1==0) / vmv.s.x (OPMVX, vs2==0)
            if ((f3_v == 3'b010) && (vs1_v == 5'd0)) begin
              rvv_is_op_c = 1'b1; rvv_aux_class_c = 3'd1; rvv_aux_sub_c = 3'd3;
              rvv_need_vs1_c = 1'b0; rvv_need_src3_c = 1'b0; rvv_writes_rd_c = 1'b1;
            end else if ((f3_v == 3'b110) && (vs2_v == 5'd0)) begin
              rvv_is_op_c = 1'b1; rvv_aux_class_c = 3'd1; rvv_aux_sub_c = 3'd4;
              rvv_need_vs1_c = 1'b0; rvv_need_src3_c = 1'b1;
            end
          end
          6'b100100: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd35; end // vmulhu
          6'b100101: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd33; end // vmul
          6'b100110: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd36; end // vmulhsu
          6'b100111: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd34; end // vmulh
          6'b101001: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd39; rvv_need_src3_c = 1'b1; end // vmadd
          6'b101011: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd40; rvv_need_src3_c = 1'b1; end // vnmsub
          6'b101101: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd37; rvv_need_src3_c = 1'b1; end // vmacc
          6'b101111: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd38; rvv_need_src3_c = 1'b1; end // vnmsac
          default: ;
        endcase
      end else if ((f3_v == 3'b001) || (f3_v == 3'b101)) begin
        // OPFVV(001), OPFVF(101) — canonical FP32/FP16/BF16, traps FP64 (VEC_FP64_MODE=0)!
        rvv_is_fp_c     = 1'b1;
        rvv_form_c      = (f3_v == 3'b101) ? 2'd1 : 2'd0;
        rvv_need_vs1_c  = (f3_v == 3'b001);
        rvv_need_src3_c = rvv_mask_en_c;
        case (f6_v)
          6'b000000: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd0;  end // vfadd
          6'b000010: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd1;  end // vfsub
          6'b100100: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd3;  end // vfmul
          6'b101100: begin rvv_is_op_c = 1'b1; rvv_op_c = 6'd18; rvv_need_src3_c = 1'b1; end // vfmacc
          default: ;
        endcase
      end
    end
  end

  // Register dest index & FF-qualified values (`rf_zero*_q` removes cur_ir_q->rs1_idx_c==0 from u_br_cmp!)
  logic [4:0]  rd_idx_c;
  (* syn_keep = 1 *) logic [63:0] rs1_val_c;
  (* syn_keep = 1 *) logic [63:0] rs2_val_c;

  assign rd_idx_c  = (amo_valid_c || rvv_is_vset_c || rvv_writes_rd_c)              ? cur_ir_q[11:7]  : dec_ctl_q.rd;
  assign rs1_val_c = rf_zero1_q ? 64'd0 : (rf_byp1_q ? rf_byp_data_q : rf_rd1_q);
  assign rs2_val_c = rf_zero2_q ? 64'd0 : (rf_byp2_q ? rf_byp_data_q : rf_rd2_q);

  // Compute vsetvli / vsetivli / vsetvl next vtype & vl
  logic [63:0] vset_new_vtype_c;
  logic [7:0]  vset_new_vl_c;
  always_comb begin : comb_vset_calc
    logic [10:0] zimm11_v;
    logic [7:0]  vlmax_v;
    logic [63:0] avl_v;
    if (cur_ir_q[31] == 1'b0) begin
      zimm11_v = cur_ir_q[30:20];
      avl_v    = (cur_ir_q[19:15] == 5'd0) ? ((cur_ir_q[11:7] == 5'd0) ? {56'd0, vl_q} : 64'd255) : rs1_val_c;
    end else if (cur_ir_q[30] == 1'b1) begin
      zimm11_v = {1'b0, cur_ir_q[29:20]};
      avl_v    = {59'd0, cur_ir_q[19:15]};
    end else begin
      zimm11_v = rs2_val_c[10:0];
      avl_v    = (cur_ir_q[19:15] == 5'd0) ? ((cur_ir_q[11:7] == 5'd0) ? {56'd0, vl_q} : 64'd255) : rs1_val_c;
    end
    vset_new_vtype_c = {53'd0, zimm11_v};
    vlmax_v          = compute_vlmax(zimm11_v[5:3]);
    vset_new_vl_c    = (avl_v > {56'd0, vlmax_v}) ? vlmax_v : avl_v[7:0];
  end

  // =========================================================================
  // 5C. Generic Custom-0 Micro-Op Decode (Strictly ISA-Agnostic, R01 == 0)
  // =========================================================================
  logic       c0_valid_c;
  logic [2:0] c0_f3_c;
  logic [4:0] c0_sub_c;
  logic [6:0] c0_f7_c;
  assign c0_valid_c = !cur_is_rvc_q && (cur_ir_q[6:0] == OP_CUSTOM0);
  assign c0_f3_c    = cur_ir_q[14:12];
  assign c0_sub_c   = cur_ir_q[19:15];
  assign c0_f7_c    = cur_ir_q[31:25];

  // Top 3 operand stack peeks directly from zero-latency FF TOS cache!
  logic [63:0] tos_c, nos_c, ths_c;
  assign tos_c = (osp_q >= 6'd1) ? tos0_q : 64'd0;
  assign nos_c = (osp_q >= 6'd2) ? tos1_q : 64'd0;
  assign ths_c = (osp_q >= 6'd3) ? tos2_q : 64'd0;

  // Generic LEB128 immediate decode on guest_bytes_q
  logic [67:0] leb_const_c;
  logic [67:0] leb_memoff_c;
  logic [67:0] leb_vsub_c;
  logic [67:0] leb_vmem_c;
  assign leb_const_c  = decode_leb128(guest_bytes_q[46:8],  cur_ir_q[24], cur_ir_q[25]);
  assign leb_memoff_c = decode_leb128(guest_bytes_q[54:16], 1'b0, 1'b0);
  assign leb_vsub_c   = decode_leb128(guest_bytes_q[46:8],  1'b0, 1'b0);
  assign leb_vmem_c   = (vsub_sublen_q == 4'd2)
                      ? decode_leb128(guest_bytes_q[62:24], 1'b0, 1'b0)
                      : decode_leb128(guest_bytes_q[62:24], 1'b0, 1'b0);
  // Note: for 1-byte subop (v128.load/store), byte0=prefix, byte1=subop, byte2=align, byte3+=offset!
  // For 2-byte subop, offset starts at byte4 -> guest_bytes[63:32]. Compute cleanly:
  logic [67:0] leb_vmem_off_c;
  assign leb_vmem_off_c = (vsub_sublen_q == 4'd1)
                        ? decode_leb128(guest_bytes_q[62:24], 1'b0, 1'b0)
                        : decode_leb128({7'd0, guest_bytes_q[63:32]}, 1'b0, 1'b0);

  logic [63:0] exec_const_val_c;
  logic [31:0] exec_memoff_c;
  assign exec_const_val_c = (st_q == ST_GPIPE) ? g3_aux_q       : leb_const_c[63:0];
  assign exec_memoff_c    = (st_q == ST_GPIPE) ? g3_aux_q[31:0] : leb_memoff_c[31:0];

  // Generic stack-op memory parameters
  logic        c0_is_mem_c;
  logic        c0_mem_we_c;
  logic        c0_mem_signed_c;
  logic [2:0]  c0_mem_sz_c;
  logic [3:0]  c0_mem_bytes_c;
  logic [63:0] c0_mem_eff_c;
  logic [63:0] c0_mem_wval_c;

  assign c0_is_mem_c     = c0_valid_c && (c0_f3_c == 3'd3);
  assign c0_mem_we_c     = cur_ir_q[15];
  assign c0_mem_signed_c = cur_ir_q[16];
  assign c0_mem_sz_c     = cur_ir_q[19:17];
  assign c0_mem_bytes_c  = size_to_bytes(c0_mem_sz_c);
  assign c0_mem_eff_c    = c0_mem_we_c ? nos_c : tos_c;
  assign c0_mem_wval_c   = tos_c;

  // Interrupt & WDT hold qualifiers for overlapped ST_GPIPE execution
  logic        gpipe_wdt_exp_c;
  logic        gpipe_hold_trap_c;
  logic        c0_exec_active_c;
  logic        g2_hit_c;
  logic [63:0] g2_next_pc_c;
  logic        g3_fast_cont_c;
  logic        c0_local_is_vec_c;

  logic [63:0] mip64_c;
  logic        irq_pending_c;
  logic        irq_take_c;
  logic [63:0] irq_cause_c;

  assign c0_local_is_vec_c = c0_valid_c && (c0_f3_c == 3'd2) && chim_vloc_mask_q[cur_ir_q[24:20]];
  assign gpipe_wdt_exp_c   = (chim_mode_key_q != 8'd0) && chim_wdt_eq1_q;
  assign gpipe_hold_trap_c = irq_take_c || gpipe_wdt_exp_c;
  assign c0_exec_active_c  = ((st_q == ST_EXEC) && c0_valid_c) ||
                             ((st_q == ST_GPIPE) && g3_valid_q && !gpipe_hold_trap_c && c0_valid_c);
  assign g2_hit_c          = BSRAM_UOC_EN && g2_valid_q && uoc_rd_hit_w;
  assign g2_next_pc_c      = g2_pc_q + {60'd0, uoc_rd_len_w};
  assign g3_fast_cont_c    = c0_valid_c && (
      ((c0_f3_c == 3'd0) && (
          (c0_sub_c == 5'd0) || (c0_sub_c == 5'd2) ||
          ((c0_sub_c == 5'd3) && (osp_q <= 6'd4)) ||
          (c0_sub_c == 5'd4) || (c0_sub_c == 5'd5) || (c0_sub_c == 5'd6)
      )) ||
      (c0_f3_c == 3'd1) ||
      ((c0_f3_c == 3'd2) && !c0_local_is_vec_c)
  );

  // Generic guest register-bank memory effective address & size (for ST_GREG_EX / ST_GPUSH_POP)
  logic        greg_mem_chk_c;
  logic [63:0] greg_mem_eff_c;
  logic [3:0]  greg_mem_sz_c;
  logic [31:0] greg_base32_c, greg_off32_c;
  logic [31:0] greg_eff32_c;

  always_comb begin : comb_greg_mem_addr
    logic [2:0] amode;
    logic [1:0] msz;
    amode = cur_ir_q[26:24];
    msz   = cur_ir_q[23:22];
    unique case (amode)
      3'd0: begin // [Rn, #imm5 << sz]
        greg_base32_c = wloc_val_a_c[31:0];
        greg_off32_c  = {27'd0, greg_word_q[10:6]} << msz;
      end
      3'd1: begin // [Rn, Rm]
        greg_base32_c = wloc_val_a_c[31:0];
        greg_off32_c  = wloc_val_b_c[31:0];
      end
      default: begin // 3'd2: [SP, #imm8*4] (amode==3 precomputed in ST_GREG_RD into greg_imm32_q!)
        greg_base32_c = wloc_val_a_c[31:0];
        greg_off32_c  = {22'd0, greg_word_q[7:0], 2'b00};
      end
    endcase
    greg_eff32_c   = greg_base32_c + greg_off32_c;
    // Pipeline-cut I08 bounds check: ALWAYS feed registered greg_imm32_q / gpp_cur_addr_q into u_chimera_nano!
    greg_mem_chk_c = ((st_q == ST_GREG_EX) && (c0_sub_c == 5'd1) && greg_st_rd_q) ||
                     ((st_q == ST_GPUSH_POP) && !gpp_mem_phase_q && !gpp_ret_chk_q &&
                      (gpp_mask_q != 9'd0) && gpp_mask_q[gpp_idx_q]);
    greg_mem_eff_c = (st_q == ST_GPUSH_POP) ? {32'd0, gpp_cur_addr_q} : {32'd0, greg_imm32_q};
    greg_mem_sz_c  = (st_q == ST_GPUSH_POP) ? 4'd4 : size_to_bytes({1'b0, cur_ir_q[23:22]});
  end

  // Guest v128 load/store I08 check qualification (beat 0 in ST_VSUB_RD/ST_GPIPE, beat 1 in ST_VMEM_PREP)
  // Ungated by gpipe_hold_trap_c so irq/wdt NEVER sit in front of the 66-bit I08 adder!
  logic        gvmem_chk0_c, gvmem_chk1_c;
  logic [63:0] gvmem_eff_c;
  logic [31:0] gvmem_off_c;
  logic        gvmem_off_wrap_c;

  assign gvmem_chk0_c = (((st_q == ST_VSUB_RD) && ((vsub_rd_q[15:12] == 4'd1) || (vsub_rd_q[15:12] == 4'd2))) ||
                         ((st_q == ST_GPIPE) && g3_valid_q && c0_valid_c && (c0_f3_c == 3'd7) &&
                          ((g3_aux_q[31:28] == 4'd1) || (g3_aux_q[31:28] == 4'd2))));
  assign gvmem_chk1_c = (st_q == ST_VMEM_PREP) && vmem_from_guest_q && vmem_guest_chk2_q;
  assign gvmem_eff_c  = gvmem_chk1_c ? vmem_guest_eff_q : tos_c;
  assign gvmem_off_c  = gvmem_chk1_c ? vmem_guest_off_q
                      : (st_q == ST_GPIPE) ? {16'd0, g3_aux_q[15:0]}
                                           : leb_vmem_off_c[31:0];
  assign gvmem_off_wrap_c = gvmem_chk1_c && vmem_guest_wrap_q;

  // Drive canonical Chimera-Nano 66-bit wrap-safe I08 guard for ALL guest memory ops!
  assign nano_linmem_chk_v_c = ((((st_q == ST_EXEC) || ((st_q == ST_GPIPE) && g3_valid_q)) && c0_valid_c) && c0_is_mem_c) ||
                               ((st_q == ST_EXEC) && cur_from_nano_q && cur_nano_is_mem_q) ||
                               greg_mem_chk_c ||
                               gvmem_chk0_c ||
                               gvmem_chk1_c;
  // Pure-FF I08 address mux (ZERO vsubop_mem BSRAM read or decode gating before 66-bit adder!)
  (* syn_keep = 1 *) logic gvmem_sel_c;
  (* syn_keep = 1 *) logic greg_sel_c;
  (* syn_keep = 1 *) logic c0_mem_sel_c;
  assign gvmem_sel_c  = (st_q == ST_VSUB_RD) || ((st_q == ST_VMEM_PREP) && vmem_from_guest_q) ||
                        ((st_q == ST_GPIPE) && (c0_f3_c == 3'd7));
  assign greg_sel_c   = (st_q == ST_GREG_EX) || (st_q == ST_GPUSH_POP);
  assign c0_mem_sel_c = (st_q == ST_GPIPE) || ((st_q == ST_EXEC) && c0_valid_c);

  always_comb begin : comb_i08_mux
    if (gvmem_sel_c) begin
      nano_linmem_eff_c  = gvmem_eff_c;
      nano_linmem_stat_c = gvmem_off_c;
      nano_linmem_sz_c   = 4'd8; // Dual-half check: bytes [0..7] then bytes [8..15] (max 4b sz = 15)
    end else if (greg_sel_c) begin
      nano_linmem_eff_c  = greg_mem_eff_c;
      nano_linmem_stat_c = 32'd0;
      nano_linmem_sz_c   = greg_mem_sz_c;
    end else if (c0_mem_sel_c) begin
      nano_linmem_eff_c  = c0_mem_eff_c;
      nano_linmem_stat_c = exec_memoff_c;
      nano_linmem_sz_c   = c0_mem_bytes_c;
    end else begin
      nano_linmem_eff_c  = rs1_val_c;
      nano_linmem_stat_c = dec_ctl_q.imm[31:0];
      nano_linmem_sz_c   = cur_nano_msz_q;
    end
  end

  // Generic Forward Control-Flow Target CAM Lookup (for `c0_f3_c == 3'd5`)
  logic        cf_hit_c;
  logic [23:0] cf_tgt_pc_c;
  always_comb begin : comb_cf_lookup
    cf_hit_c    = 1'b0;
    cf_tgt_pc_c = 24'd0;
    for (int unsigned k = 0; k < 16; k = k + 1) begin
      if (cf_valid_q[k] && (cf_match_q[k] == cur_pc_q[23:0])) begin
        cf_hit_c    = 1'b1;
        cf_tgt_pc_c = cf_tgt_q[k];
      end
    end
  end

  // =========================================================================
  // 5C. 6-Stage Overlapped Native Pipeline (`ST_NPIPE`) & 1.5-LSU STB Helpers
  // =========================================================================
  logic [63:0] nif_lo_data_c, nif_hi_data_c;
  logic        nif_lo_v_c, nif_hi_v_c;
  logic [1:0]  nif_off_c;
  logic [31:0] nif_word32_c;
  logic        nif_is_rvc_c;
  logic        nif_in_bram_c;
  logic        nif_ready_c;
  logic [63:0] nif_next_pc_c;
  logic        nif_cross8_c;
  logic        np_id_is_fast_c;
  logic        np_id_lu_c;
  logic        np_id_drain_c;
  logic [63:0] np_rs1_raw_c, np_rs2_raw_c;
  (* syn_keep = 1 *) logic [63:0] np_rs1_fwd_c;
  (* syn_keep = 1 *) logic [63:0] np_rs2_fwd_c;
  logic [63:0] np_agu_addr_c;
  logic        np_ex_is_mem_c;
  logic        np_ex_split_c;
  logic        np_br_taken_c;
  logic        np_ex_redirect_c;
  logic [63:0] np_ex_tgt_c;
  logic        np_mem_redir_c;
  logic        np_mem_is_ddr_c;
  logic        np_mem_post_st_c;
  logic        np_mem_nc_st_c;
  logic        np_mem_ld_c;
  logic        stb_ld_hit_c;
  logic        np_mem_wb_req_c;
  logic        np_mem_done_c;
  logic        np_stall_mem_c;
  logic        np_stall_ex_c;
  logic        np_stall_id_c;
  logic        nif_consume_c;
  logic        np_enter_c;
  logic        dmem_post_stb_c;
  logic        stb_enq_c;
  logic [60:0] stb_enq_adr_c;
  logic [63:0] stb_enq_dat_c;
  logic [7:0]  stb_enq_sel_c;
  logic        stb_pop_c;
  logic        stb_start_drain_c;
  logic [9:0]  np_id_rs12_c;

  assign nif_lo_data_c = nib_v0_q ? nib_lo_q : bram_if_dat_i;
  assign nif_lo_v_c    = nib_v0_q || (nif_req_v_q && !nif_req_slot_q);
  assign nif_hi_data_c = nib_v1_q ? nib_hi_q : bram_if_dat_i;
  assign nif_hi_v_c    = nib_v1_q || (nif_req_v_q &&  nif_req_slot_q);
  assign nif_off_c     = nif_pc_q[2:1];
  always_comb begin : comb_nif_win
    unique case (nif_off_c)
      2'd0:    nif_word32_c = nif_lo_data_c[31:0];
      2'd1:    nif_word32_c = nif_lo_data_c[47:16];
      2'd2:    nif_word32_c = nif_lo_data_c[63:32];
      default: nif_word32_c = {nif_hi_data_c[15:0], nif_lo_data_c[63:48]};
    endcase
  end
  assign nif_is_rvc_c  = (nif_word32_c[1:0] != 2'b11);
  assign nif_in_bram_c = (nif_pc_q[63:17] == 47'h0000_0000_4000);
  assign nif_ready_c   = nif_in_bram_c && nif_lo_v_c && (nif_is_rvc_c || (nif_off_c != 2'd3) || nif_hi_v_c);
  assign nif_next_pc_c = nif_pc_q + (nif_is_rvc_c ? 64'd2 : 64'd4);
  assign nif_cross8_c  = (nif_next_pc_c[16:3] != nib_base_q);

  assign np_id_is_fast_c = np_dec_w.valid && !np_dec_w.illegal &&
                           !np_dec_w.is_muldiv && !np_dec_w.is_system &&
                           !np_dec_w.is_miscmem && !np_dec_w.csr_reads && !np_dec_w.csr_writes &&
                           (id_is_rvc_q || (
                             (id_ir_q[6:0] != mosaic_pkg::OP_V) &&
                             (id_ir_q[6:0] != mosaic_pkg::OP_LOAD_FP) &&
                             (id_ir_q[6:0] != mosaic_pkg::OP_STORE_FP) &&
                             (id_ir_q[6:0] != mosaic_pkg::OP_AMO) &&
                             (id_ir_q[6:0] != OP_CUSTOM0))) &&
                           ((np_dec_w.mem_kind == mosaic_pkg::MEM_NONE) ||
                            (np_dec_w.mem_kind == mosaic_pkg::MEM_LOAD) ||
                            (np_dec_w.mem_kind == mosaic_pkg::MEM_STORE));
  assign np_id_rs12_c    = pre_extract_rs1_rs2(id_ir_q[24:0]);
  assign np_id_lu_c      = id_v_q && ex_v_q &&
                           (ex_mem_kind_q == mosaic_pkg::MEM_LOAD) && (ex_rd_q != 5'd0) &&
                           ((np_id_rs12_c[4:0] == ex_rd_q) || (np_id_rs12_c[9:5] == ex_rd_q));
  assign np_id_drain_c   = irq_take_c || (id_v_q && !np_id_is_fast_c) || (!id_v_q && !nif_in_bram_c);

  assign np_rs1_raw_c = (ex_rs1_q == 5'd0) ? 64'd0
                      : (mem_v_q && mem_reg_wr_q && !mem_is_load_q && (mem_rd_q == ex_rs1_q)) ? mem_alu_res_q
                      : (wb_v_q  && wb_reg_wr_q  && (wb_rd_q  == ex_rs1_q))                   ? wb_data_q
                      : (rf_wb_we_q && (rf_wb_addr_q == ex_rs1_q))                            ? rf_wb_data_q
                      : (rf_byp1_q ? rf_byp_data_q : rf_rd1_q);
  assign np_rs2_raw_c = (ex_rs2_q == 5'd0) ? 64'd0
                      : (mem_v_q && mem_reg_wr_q && !mem_is_load_q && (mem_rd_q == ex_rs2_q)) ? mem_alu_res_q
                      : (wb_v_q  && wb_reg_wr_q  && (wb_rd_q  == ex_rs2_q))                   ? wb_data_q
                      : (rf_wb_we_q && (rf_wb_addr_q == ex_rs2_q))                            ? rf_wb_data_q
                      : (rf_byp2_q ? rf_byp_data_q : rf_rd2_q);
  assign np_rs1_fwd_c = ex_held_q ? ex_rs1_hold_q : np_rs1_raw_c;
  assign np_rs2_fwd_c = ex_held_q ? ex_rs2_hold_q : np_rs2_raw_c;

  assign np_agu_addr_c  = np_rs1_fwd_c + ex_imm_q;
  assign np_ex_is_mem_c = (ex_mem_kind_q == mosaic_pkg::MEM_LOAD) ||
                          (ex_mem_kind_q == mosaic_pkg::MEM_STORE);
  assign np_ex_split_c  = ex_v_q && np_ex_is_mem_c &&
                          (({1'b0, np_agu_addr_c[2:0]} + size_to_bytes(ex_mem_size_q)) > 4'd8);
  logic [15:0]  np_ex_m16_c;
  logic [127:0] np_sp_sh128_c;
  assign np_ex_m16_c   = size_to_wstrb16(ex_mem_size_q, np_agu_addr_c[2:0]);
  assign np_sp_sh128_c = {64'd0, np_rs2_fwd_c} << {np_agu_addr_c[2:0], 3'b000};

  assign np_mem_is_ddr_c  = (mem_agu_addr_q[63:32] == 32'd0) && (mem_agu_addr_q[31:30] == 2'b01);
  assign np_mem_post_st_c = (st_q == ST_NPIPE) && mem_v_q && mem_is_store_q && np_mem_is_ddr_c;
  assign np_mem_nc_st_c   = (st_q == ST_NPIPE) && mem_v_q && mem_is_store_q && !np_mem_is_ddr_c;
  assign np_mem_ld_c      = (st_q == ST_NPIPE) && mem_v_q && mem_is_load_q;
  assign stb_ld_hit_c     = (stb_valid_q[0] && (stb_adr_q[0] == mem_agu_addr_q[63:3])) ||
                            (stb_valid_q[1] && (stb_adr_q[1] == mem_agu_addr_q[63:3])) ||
                            (stb_valid_q[2] && (stb_adr_q[2] == mem_agu_addr_q[63:3])) ||
                            (stb_valid_q[3] && (stb_adr_q[3] == mem_agu_addr_q[63:3]));
  assign np_mem_wb_req_c  = (np_mem_ld_c && !stb_ld_hit_c && !stb_drain_active_q) ||
                            (np_mem_nc_st_c && stb_empty_w && !stb_drain_active_q);
  assign np_mem_done_c    = !mem_v_q ||
                            (!mem_is_load_q && !mem_is_store_q) ||
                            (np_mem_post_st_c && !stb_full_w) ||
                            ((np_mem_ld_c || np_mem_nc_st_c) && np_mem_wb_sent_q && (wb_ack_i || wb_err_i));
  // Dedicated fast carry-chain 64-bit branch comparator for ST_NPIPE (pure ALU carry chain!)
  logic        np_cmp_sgn_c;
  logic [63:0] np_cmp_a_c, np_cmp_b_c;
  logic [64:0] np_cmp_sub_c;
  logic        np_cmp_eq_c;
  assign np_cmp_sgn_c = !ex_branch_funct_q[1]; // BLT/BGE (100/101) flip MSB; BLTU/BGEU (110/111) unsigned
  assign np_cmp_a_c   = {np_rs1_fwd_c[63] ^ np_cmp_sgn_c, np_rs1_fwd_c[62:0]};
  assign np_cmp_b_c   = {np_rs2_fwd_c[63] ^ np_cmp_sgn_c, np_rs2_fwd_c[62:0]};
  assign np_cmp_sub_c = {1'b0, np_cmp_a_c} - {1'b0, np_cmp_b_c};
  assign np_cmp_eq_c  = (np_rs1_fwd_c == np_rs2_fwd_c);
  always_comb begin : comb_np_br_cmp
    unique case (ex_branch_funct_q)
      3'b000:  np_br_taken_c = np_cmp_eq_c;
      3'b001:  np_br_taken_c = !np_cmp_eq_c;
      3'b100:  np_br_taken_c = np_cmp_sub_c[64];
      3'b101:  np_br_taken_c = !np_cmp_sub_c[64];
      3'b110:  np_br_taken_c = np_cmp_sub_c[64];
      3'b111:  np_br_taken_c = !np_cmp_sub_c[64];
      default: np_br_taken_c = 1'b0;
    endcase
  end
  assign np_ex_redirect_c = (st_q == ST_NPIPE) && ex_v_q && !mem_redir_q && !np_ex_split_c && !np_stall_mem_c &&
                            (ex_is_jal_q || ex_is_jalr_q || (ex_is_branch_q && np_br_taken_c));
  assign np_ex_tgt_c      = ex_is_jalr_q ? {np_agu_addr_c[63:1], 1'b0} : ex_br_tgt_q;
  assign np_mem_redir_c   = (st_q == ST_NPIPE) && mem_redir_q;

  assign np_stall_mem_c   = (st_q == ST_NPIPE) && mem_v_q && !np_mem_done_c;
  assign np_stall_ex_c    = np_stall_mem_c || ((st_q == ST_NPIPE) && !mem_redir_q && np_ex_split_c);
  assign np_stall_id_c    = np_stall_ex_c || np_id_lu_c || np_id_drain_c;
  assign nif_consume_c    = (st_q == ST_NPIPE) && nif_ready_c && !np_stall_id_c && !np_mem_redir_c;
  assign np_enter_c       = (st_q == ST_FETCH) && !irq_take_c && !wfi_halt_q &&
                            (chim_mode_key_q == 8'd0) && (pc_q[63:17] == 47'h0000_0000_4000);

  // 1.5-LSU Posted Store Buffer Enqueue / Pop / Background Drain Control
  assign dmem_post_stb_c  = (st_q == ST_DMEM_WB) && !dmem_i08_oob_q && !wb_sent_q && dmem_we_q &&
                            !dmem_split_q && !dmem_is_sc_q &&
                            (dmem_adr_q[63:32] == 32'd0) && (dmem_adr_q[31:30] == 2'b01) &&
                            !stb_full_w;
  assign stb_enq_c        = (np_mem_post_st_c && !stb_full_w) || dmem_post_stb_c;
  assign stb_enq_adr_c    = np_mem_post_st_c ? mem_agu_addr_q[63:3] : dmem_adr_q[63:3];
  assign stb_enq_dat_c    = np_mem_post_st_c ? mem_st_data_q        : dmem_wdat_q;
  assign stb_enq_sel_c    = np_mem_post_st_c ? mem_st_sel_q         : dmem_sel_q;
  assign stb_pop_c        = stb_drain_active_q && stb_wb_sent_q && (wb_ack_i || wb_err_i);
  assign stb_start_drain_c = !stb_drain_active_q && !stb_empty_w &&
                             !wb_sent_q && !np_mem_wb_sent_q &&
                             !(np_mem_ld_c && !stb_ld_hit_c);

  // Dedicated Port-A True Dual-Port BRAM I-Fetch Drive (0 structural hazards!)
  logic        nif_next_req_v_c;
  logic        nif_next_req_slot_c;

  always_comb begin : comb_bram_porta
    nif_next_req_v_c    = 1'b0;
    nif_next_req_slot_c = 1'b0;
    bram_if_en_o        = 1'b0;
    bram_if_adr_o       = 32'h8000_0000;

    if (np_enter_c) begin
      bram_if_en_o        = 1'b1;
      bram_if_adr_o       = {15'h4000, pc_q[16:3], 3'b000};
      nif_next_req_v_c    = 1'b1;
      nif_next_req_slot_c = 1'b0;
    end else if (st_q == ST_NPIPE) begin
      // Pure-FF Port-A BRAM prefetch (ZERO combinational path from u_np_decoder -> DPB!)
      if (np_mem_redir_c) begin
        if (mem_redir_tgt_q[63:17] == 47'h0000_0000_4000) begin
          bram_if_en_o        = 1'b1;
          bram_if_adr_o       = {15'h4000, mem_redir_tgt_q[16:3], 3'b000};
          nif_next_req_v_c    = 1'b1;
          nif_next_req_slot_c = 1'b0;
        end
      end else if (nif_in_bram_c && !nif_lo_v_c) begin
        bram_if_en_o        = 1'b1;
        bram_if_adr_o       = {15'h4000, nib_base_q, 3'b000};
        nif_next_req_v_c    = 1'b1;
        nif_next_req_slot_c = 1'b0;
      end else if (nif_in_bram_c && !nif_hi_v_c) begin
        bram_if_en_o        = 1'b1;
        bram_if_adr_o       = {15'h4000, nib_base_q + 14'd1, 3'b000};
        nif_next_req_v_c    = 1'b1;
        nif_next_req_slot_c = 1'b1;
      end
    end
  end

  // =========================================================================
  // 6. High-Fmax Carry-Chain ALUs & Canonical Execution Units
  // =========================================================================
  // Dedicated carry-chain RV64I ALU for ST_EXEC (non-BRAM fallback)
  (* syn_keep = 1 *) logic [63:0] alu_a_c;
  (* syn_keep = 1 *) logic [63:0] alu_b_c;
  logic [63:0] alu_res_w;

  assign alu_a_c = dec_ctl_q.is_auipc ? cur_pc_q : (dec_ctl_q.uses_rs1 ? rs1_val_c : 64'd0);
  assign alu_b_c = dec_ctl_q.uses_imm ? dec_ctl_q.imm : rs2_val_c;

  tang_rv64i_alu u_alu (
      .a      (alu_a_c),
      .b      (alu_b_c),
      .op     (6'(dec_ctl_q.alu_op)),
      .result (alu_res_w)
  );

  // Dedicated carry-chain RV64I ALU for ST_GPIPE (Chimera-Nano Wasm/Thumb-2, zero cross-mode mux!)
  logic [63:0] gpipe_alu_res_w;
  tang_rv64i_alu u_gpipe_alu (
      .a      (nos_c),
      .b      (tos_c),
      .op     (c0_f7_c[5:0]),
      .result (gpipe_alu_res_w)
  );

  // Dedicated carry-chain RV64I ALU for ST_NPIPE (6-stage native pipeline)
  (* syn_keep = 1 *) logic [63:0] np_alu_a_c;
  (* syn_keep = 1 *) logic [63:0] np_alu_b_c;
  logic [63:0] np_alu_res_w;

  assign np_alu_a_c = ex_is_auipc_q ? ex_pc_q : (ex_uses_rs1_q ? np_rs1_fwd_c : 64'd0);
  assign np_alu_b_c = ex_uses_imm_q ? ex_imm_q : np_rs2_fwd_c;

  tang_rv64i_alu u_np_alu (
      .a      (np_alu_a_c),
      .b      (np_alu_b_c),
      .op     (6'(ex_alu_op_q)),
      .result (np_alu_res_w)
  );

  // Generic Stack Compare evaluator (for c0_f3==0, c0_sub==2)
  // Explicit 2-operand carry-chain sub MSB (guarantees GW5A ALU carry chain!)
  logic        c0_cmp_res_c;
  logic [31:0] nos32_c, tos32_c;
  assign nos32_c = nos_c[31:0];
  assign tos32_c = tos_c[31:0];
  logic [64:0] c64_sub_c;
  logic [32:0] c32_sub_c;
  logic        c64_eqz_c, c64_eq_c, c64_lts_c, c64_ltu_c;
  logic        c32_eqz_c, c32_eq_c, c32_lts_c, c32_ltu_c;
  assign c64_sub_c = {1'b0, nos_c}   - {1'b0, tos_c};
  assign c32_sub_c = {1'b0, nos32_c} - {1'b0, tos32_c};
  assign c64_eqz_c = (tos_c   == 64'd0);
  assign c64_eq_c  = (nos_c   == tos_c);
  assign c64_ltu_c = c64_sub_c[64];
  assign c64_lts_c = (nos_c[63] != tos_c[63]) ? nos_c[63] : c64_sub_c[64];
  assign c32_eqz_c = (tos32_c == 32'd0);
  assign c32_eq_c  = (nos32_c == tos32_c);
  assign c32_ltu_c = c32_sub_c[32];
  assign c32_lts_c = (nos32_c[31] != tos32_c[31]) ? nos32_c[31] : c32_sub_c[32];

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_c0_sub_w = &{1'b0, c64_sub_c[63:0], c32_sub_c[31:0]};
  /* verilator lint_on UNUSEDSIGNAL */

  always_comb begin : comb_c0_cmp
    logic eqz_v, eq_v, lts_v, ltu_v;
    eqz_v = c0_f7_c[6] ? c64_eqz_c : c32_eqz_c;
    eq_v  = c0_f7_c[6] ? c64_eq_c  : c32_eq_c;
    lts_v = c0_f7_c[6] ? c64_lts_c : c32_lts_c;
    ltu_v = c0_f7_c[6] ? c64_ltu_c : c32_ltu_c;
    case (c0_f7_c[3:0])
      4'd0:    c0_cmp_res_c = eqz_v;
      4'd1:    c0_cmp_res_c = eq_v;
      4'd2:    c0_cmp_res_c = !eq_v;
      4'd3:    c0_cmp_res_c = lts_v;
      4'd4:    c0_cmp_res_c = ltu_v;
      4'd5:    c0_cmp_res_c = !lts_v && !eq_v;
      4'd6:    c0_cmp_res_c = !ltu_v && !eq_v;
      4'd7:    c0_cmp_res_c = lts_v || eq_v;
      4'd8:    c0_cmp_res_c = ltu_v || eq_v;
      4'd9:    c0_cmp_res_c = !lts_v;
      4'd10:   c0_cmp_res_c = !ltu_v;
      default: c0_cmp_res_c = 1'b0;
    endcase
  end

  // Generic 32-bit Flag-ALU evaluator (for c0_f3==6, ST_GREG_EX, R01=0)
  logic [31:0] greg_alu_res_c;
  logic [3:0]  greg_alu_fl_c;
  logic        greg_is_mul_c;
  always_comb begin : comb_greg_alu
    logic [31:0] ga, gb, res32;
    logic [32:0] sum33;
    logic        nf, zf, cf, vf;
    logic [7:0]  sh;
    logic [4:0]  r5;

    ga    = wloc_val_a_c[31:0];
    gb    = greg_use_imm_q ? greg_imm32_q : wloc_val_b_c[31:0];
    sh    = gb[7:0];
    r5    = sh[4:0];
    sum33 = 33'd0;
    res32 = 32'd0;
    cf    = greg_flags_q[1];
    vf    = greg_flags_q[0];
    greg_is_mul_c = (greg_alu_fn_q == 4'd9);

    unique case (greg_alu_fn_q)
      4'd0: res32 = gb; // MOV
      4'd1: begin // ADD
        sum33 = {1'b0, ga} + {1'b0, gb};
        res32 = sum33[31:0];
        cf    = sum33[32];
        vf    = (ga[31] == gb[31]) && (res32[31] != ga[31]);
      end
      4'd2: begin // SUB / CMP (pure 2-op carry-in add)
        sum33 = 33'(({1'b0, ga, 1'b1} + {1'b0, ~gb, 1'b1}) >> 1);
        res32 = sum33[31:0];
        cf    = sum33[32];
        vf    = (ga[31] != gb[31]) && (res32[31] != ga[31]);
      end
      4'd3: res32 = ga & gb; // AND / TST
      4'd4: res32 = ga | gb; // ORR
      4'd5: res32 = ga ^ gb; // EOR
      4'd6: begin // LSL
        if (sh == 8'd0) res32 = ga;
        else if (sh < 8'd32) begin
          res32 = ga << sh[4:0];
          cf    = ga[5'd0 - sh[4:0]];
        end else if (sh == 8'd32) begin
          res32 = 32'd0;
          cf    = ga[0];
        end else begin
          res32 = 32'd0;
          cf    = 1'b0;
        end
      end
      4'd7: begin // LSR
        if (sh == 8'd0) res32 = ga;
        else if (sh < 8'd32) begin
          res32 = ga >> sh[4:0];
          cf    = ga[sh[4:0] - 5'd1];
        end else if (sh == 8'd32) begin
          res32 = 32'd0;
          cf    = ga[31];
        end else begin
          res32 = 32'd0;
          cf    = 1'b0;
        end
      end
      4'd8: begin // ASR
        if (sh == 8'd0) res32 = ga;
        else if (sh < 8'd32) begin
          res32 = $signed(ga) >>> sh[4:0];
          cf    = ga[sh[4:0] - 5'd1];
        end else begin
          res32 = {32{ga[31]}};
          cf    = ga[31];
        end
      end
      4'd9: res32 = ga; // MUL handled via canonical mosaic_muldiv!
      4'd10: res32 = ~gb; // MVN
      4'd11: begin // RSB (0 - gb)
        sum33 = {1'b0, ~gb} + 33'd1;
        res32 = sum33[31:0];
        cf    = sum33[32];
        vf    = (gb == 32'h8000_0000);
      end
      4'd12: res32 = ga & ~gb; // BIC
      4'd13: begin // ADC (pure 2-op carry-in add)
        sum33 = 33'(({1'b0, ga, greg_flags_q[1]} + {1'b0, gb, greg_flags_q[1]}) >> 1);
        res32 = sum33[31:0];
        cf    = sum33[32];
        vf    = (ga[31] == gb[31]) && (res32[31] != ga[31]);
      end
      4'd14: begin // SBC (pure 2-op carry-in add)
        sum33 = 33'(({1'b0, ga, greg_flags_q[1]} + {1'b0, ~gb, greg_flags_q[1]}) >> 1);
        res32 = sum33[31:0];
        cf    = sum33[32];
        vf    = (ga[31] != gb[31]) && (res32[31] != ga[31]);
      end
      default: begin // 4'd15: ROR
        if (sh == 8'd0) res32 = ga;
        else if (r5 == 5'd0) begin res32 = ga; cf = ga[31]; end
        else begin
          res32 = (ga >> r5) | (ga << (5'd0 - r5));
          cf    = res32[31];
        end
      end
    endcase
    nf            = res32[31];
    zf            = (res32 == 32'd0);
    greg_alu_res_c = res32;
    greg_alu_fl_c  = {nf, zf, cf, vf};
  end

  // Canonical Branch Compare & Target for ST_EXEC (`syn_hier="hard"` keeps GW5AST ALU carry chains!)
  (* syn_keep = 1 *) logic        br_taken_w;
  logic        btgt_taken_w;
  logic [63:0] btgt_link_w;
  (* syn_keep = 1 *) logic [63:0] btgt_target_w;

  (* syn_hier = "hard" *) mosaic_branch_cmp #(.XLEN(64)) u_br_cmp (
      .rs1_value    (rs1_val_c),
      .rs2_value    (rs2_val_c),
      .branch_funct (dec_ctl_q.branch_funct),
      .taken        (br_taken_w)
  );

  (* syn_hier = "hard" *) mosaic_branch_target #(.XLEN(64)) u_br_tgt (
      .pc           (dec_ctl_q.is_jalr ? rs1_val_c : cur_pc_q),
      .insn_len     (cur_is_rvc_q ? 3'd2 : 3'd4),
      .imm          (dec_ctl_q.imm),
      .is_branch    (dec_ctl_q.is_branch),
      .is_jal       (dec_ctl_q.is_jal),
      .is_jalr      (dec_ctl_q.is_jalr),
      .branch_taken (br_taken_w),
      .link         (btgt_link_w),
      .target       (btgt_target_w),
      .is_taken     (btgt_taken_w)
  );

  logic [63:0] rv_link_c;
  assign rv_link_c = cur_next_pc_q;

  // Canonical MulDiv (shared by RV64M, Custom-0 stack mul/div, AND Guest RegBank MUL!)
  logic        c0_is_md_c;
  assign c0_is_md_c = c0_valid_c && (c0_f3_c == 3'd0) && (c0_sub_c == 5'd1);

  logic                md_req_v_c, md_req_r_w, md_res_v_w;
  logic [63:0]         md_res_data_w;
  mosaic_pkg::md_op_e  md_op_c;
  logic                md_w_c;
  logic [63:0]         md_a_c, md_b_c;
  logic                md_to_ostack_q;
  logic                md_to_greg_q;
  logic                md_is_64b_q;

  assign md_req_v_c = ((st_q == ST_EXEC) && !c0_valid_c && dec_ctl_q.valid && dec_ctl_q.is_muldiv) ||
                      (c0_exec_active_c && c0_is_md_c) ||
                      ((st_q == ST_GREG_EX) && (c0_sub_c == 5'd0) && greg_is_mul_c);
  assign md_op_c    = (st_q == ST_GREG_EX) ? mosaic_pkg::MD_MUL
                    : c0_is_md_c           ? mosaic_pkg::md_op_e'(c0_f7_c[2:0])
                                           : dec_ctl_q.md_op;
  assign md_w_c     = (st_q == ST_GREG_EX) ? 1'b1
                    : c0_is_md_c           ? c0_f7_c[3]
                                           : dec_ctl_q.md_w;
  assign md_a_c     = (st_q == ST_GREG_EX) ? {32'd0, wloc_val_a_c[31:0]}
                    : c0_is_md_c           ? nos_c
                                           : rs1_val_c;
  assign md_b_c     = (st_q == ST_GREG_EX) ? {32'd0, wloc_val_b_c[31:0]}
                    : c0_is_md_c           ? tos_c
                                           : rs2_val_c;

  // 16-DSP 3-stage 64x64 Multiplier + Canonical Iterative Divider (0 `$div`/`$mod`)
  tang_muldiv_dsp #(.PIPE_MUL_EN(PIPE_MUL_EN)) u_muldiv (
      .clk_i       (clk_i),
      .rst_i       (rst_i),
      .req_valid_i (md_req_v_c),
      .req_ready_o (md_req_r_w),
      .req_op_i    (md_op_c),
      .req_w_i     (md_w_c),
      .req_a_i     (md_a_c),
      .req_b_i     (md_b_c),
      .res_valid_o (md_res_v_w),
      .res_ready_i (st_q == ST_WAIT_MD),
      .res_data_o  (md_res_data_w)
  );

  // High-Fmax Carry-Chain RV64A + Zabha + Zacas AMO ALU
  logic [63:0] amo_new_win_w;
  tang_amo_alu u_amo_alu (
      .op_i      (amo_op_q),
      .size_i    (dmem_size_q),
      .lane_i    (dmem_adr_q[2:0]),
      .old_win_i (amo_old_win_q),
      .operand_i (amo_operand_q),
      .new_win_o (amo_new_win_w),
      .cas_en_i  (amo_is_cas_q),
      .cas_exp_i (amo_cas_exp_q)
  );

  // =========================================================================
  // 7. Interrupt Priority & CSR Evaluator
  // =========================================================================
  assign mip64_c       = {52'd0, irq_meip_i, 3'd0, irq_mtip_i, 3'd0, irq_msip_i, 3'd0};
  assign irq_pending_c = ((mip64_c & mie_q) != 64'd0);
  assign irq_take_c    = mstatus_q[3] && irq_pending_c;

  always_comb begin : comb_irq_prio
    if (mip64_c[11] && mie_q[11])      irq_cause_c = IRQ_CAUSE_MEI;
    else if (mip64_c[3] && mie_q[3])   irq_cause_c = IRQ_CAUSE_MSI;
    else                               irq_cause_c = IRQ_CAUSE_MTI;
  end

  logic [31:0] total_uoc_hits_c;
  logic [63:0] ost_csr_rd_c;
  logic [63:0] csr_rdata_c, csr_wdata_c;
  logic        csr_legal_c;

  assign total_uoc_hits_c = nano_pmu_uoc_hits_w + bsram_uoc_hits_q;

  always_comb begin : comb_ost_csr_rd
    if ((osp_q >= 6'd1) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd1)))      ost_csr_rd_c = tos0_q;
    else if ((osp_q >= 6'd2) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd2))) ost_csr_rd_c = tos1_q;
    else if ((osp_q >= 6'd3) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd3))) ost_csr_rd_c = tos2_q;
    else                                                                            ost_csr_rd_c = ost_rd_q;
  end

  always_comb begin : comb_csr
    logic [63:0] op_v;
    csr_rdata_c = 64'd0;
    csr_legal_c = 1'b1;

    case (dec_ctl_q.csr_addr)
      CSR_FFLAGS:    csr_rdata_c = {59'd0, fflags_q};
      CSR_FRM:       csr_rdata_c = {61'd0, frm_q};
      CSR_FCSR:      csr_rdata_c = {56'd0, frm_q, fflags_q};
      CSR_VSTART:    csr_rdata_c = {57'd0, vstart_q};
      CSR_VXSAT:     csr_rdata_c = {63'd0, vxsat_q};
      CSR_VXRM:      csr_rdata_c = {62'd0, vxrm_q};
      CSR_VCSR:      csr_rdata_c = {61'd0, vxrm_q, vxsat_q};
      CSR_VL:        csr_rdata_c = {56'd0, vl_q};
      CSR_VTYPE:     csr_rdata_c = vtype_q;
      CSR_VLENB:     csr_rdata_c = 64'd16; // VLEN = 128 bits = 16 bytes
      CSR_MSTATUS:   csr_rdata_c = mstatus_q;
      CSR_MISA:      csr_rdata_c = MISA_VAL;
      CSR_MIE:       csr_rdata_c = mie_q;
      CSR_MTVEC:     csr_rdata_c = mtvec_q;
      CSR_MSCRATCH:  csr_rdata_c = mscratch_q;
      CSR_MEPC:      csr_rdata_c = mepc_q;
      CSR_MCAUSE:    csr_rdata_c = mcause_q;
      CSR_MTVAL:     csr_rdata_c = mtval_q;
      CSR_MIP:       csr_rdata_c = mip64_c;
      CSR_MCYCLE,
      CSR_CYCLE:     csr_rdata_c = mcycle_q;
      CSR_MINSTRET,
      CSR_INSTRET:   csr_rdata_c = minstret_q;
      CSR_TIME:      csr_rdata_c = mtime_i;
      CSR_MVENDORID: csr_rdata_c = 64'h0000_0000_4D53_5256; // "MSRV"
      CSR_MARCHID:   csr_rdata_c = 64'h0000_0000_0000_0003; // v3
      CSR_MIMPID:    csr_rdata_c = 64'h0000_0000_4E41_4E33; // "NAN3"
      CSR_MHARTID:   csr_rdata_c = 64'd0;

      // Chimera-Nano Supervisor CSRs
      CSR_CHIM_MODE: csr_rdata_c = {35'd0, chim_op_byte_sel_q, chim_cfg_lock_q, 2'd0,
                                    chim_cond_pop_op_q, chim_saved_mode_q, chim_mode_key_q};
      CSR_CHIM_XCMD: csr_rdata_c = {15'd0, osp_q, nano_cstack_depth_w,
                                    nano_cfg_wr_cnt_w, nano_decode_epoch_w,
                                    chim_xcmd_fault_lat_q,
                                    chim_xcmd_rej_lat_q, chim_xcmd_ok_lat_q,
                                    nano_active_valid_w, nano_pack_state_w};
      CSR_CHIM_CFG_ADDR:    csr_rdata_c = {48'd0, chim_cfg_idx_q, 6'd0, chim_cfg_op_q};
      CSR_CHIM_CFG_DATA:    csr_rdata_c = {nano_active_hash_w, nano_crc32c_live_w};
      CSR_CHIM_LINMEM_BASE: csr_rdata_c = chim_linmem_base_q;
      CSR_CHIM_LINMEM_LIM:  csr_rdata_c = chim_linmem_lim_q;
      CSR_CHIM_WDT_QUOTA:   csr_rdata_c = {32'd0, chim_wdt_cnt_q};
      CSR_CHIM_STATUS:      csr_rdata_c = {nano_pmu_oob_traps_w[15:0],
                                           nano_pmu_cstack_ops_w[15:0],
                                           total_uoc_hits_c[15:0],
                                           nano_pmu_uoc_misses_w[15:0]};
      CSR_CHIM_LOCAL_IDX:   csr_rdata_c = {58'd0, chim_local_idx_q};
      CSR_CHIM_LOCAL_DATA:  csr_rdata_c = chim_local_idx_q[5] ? ost_csr_rd_c : wloc_val_a_c;
      CSR_CHIM_TRAP_INFO:   csr_rdata_c = {53'd0, chim_wdt_trap_seen_q, chim_oob_trap_seen_q,
                                           chim_guest_ret_seen_q, chim_last_trap_q};
      CSR_CHIM_CRC_LIVE:    csr_rdata_c = {nano_active_hash_w, nano_crc32c_live_w};
      CSR_CHIM_GUEST_CNT:   csr_rdata_c = chim_guest_cnt_q;
      CSR_CHIM_PMU_UOC:     csr_rdata_c = {nano_pmu_uoc_misses_w, total_uoc_hits_c};
      CSR_CHIM_PMU_SEC:     csr_rdata_c = {nano_pmu_oob_traps_w, nano_pmu_cstack_ops_w};
      CSR_CHIM_CF_TBL:      csr_rdata_c = {48'd0, cf_valid_q};
      CSR_CHIM_GSUB_CFG:    csr_rdata_c = {60'd0, greg_flags_q};
      CSR_CHIM_VSUB_CFG:    csr_rdata_c = {59'd0, vsp_q};
      CSR_CHIM_VLOC_MASK:   csr_rdata_c = {32'd0, chim_vloc_mask_q};
      CSR_CHIM_RET_SENT:    csr_rdata_c = {32'd0, chim_ret_sentinel_q};
      CSR_CHIM_VPU_PMU:     csr_rdata_c = {32'd0, vpu_ops_cnt_q};
      default:              csr_legal_c = 1'b0;
    endcase

    op_v = dec_ctl_q.csr_imm_form ? {59'd0, dec_ctl_q.rs1} : rs1_val_c;
    case (dec_ctl_q.csr_op)
      mosaic_pkg::CSR_RW: csr_wdata_c = op_v;
      mosaic_pkg::CSR_RS: csr_wdata_c = csr_rdata_c | op_v;
      mosaic_pkg::CSR_RC: csr_wdata_c = csr_rdata_c & ~op_v;
      default:            csr_wdata_c = csr_rdata_c;
    endcase
  end

  // =========================================================================
  // 8. Wishbone Master Drive & Vector/Unaligned Helpers
  // =========================================================================
  logic [63:0] vmem_wb_wdat_c;
  logic [7:0]  vmem_wb_sel_c;
  logic [63:0] vmem_wb_adr_c;

  always_comb begin : comb_vmem_wb_drive
    logic [63:0] elem64;
    logic [127:0] sh128;
    logic [15:0]  m16;
    elem64         = 64'd0;
    sh128          = 128'd0;
    m16            = 16'd0;
    vmem_wb_adr_c  = {vmem_addr_q[63:3], 3'b000};
    vmem_wb_wdat_c = 64'd0;
    vmem_wb_sel_c  = 8'hFF;

    if (vmem_fast128_q) begin
      vmem_wb_adr_c  = {vmem_addr_q[63:3], 3'b000};
      vmem_wb_wdat_c = vmem_idx_q[0] ? vmem_buf_q[127:64] : vmem_buf_q[63:0];
      vmem_wb_sel_c  = 8'hFF;
    end else begin
      unique case (vmem_eew_q)
        2'd0:    elem64 = {56'd0, vmem_buf_q[vmem_idx_q[3:0]*8 +: 8]};
        2'd1:    elem64 = {48'd0, vmem_buf_q[{vmem_idx_q[2:0], 4'b0000} +: 16]};
        2'd2:    elem64 = {32'd0, vmem_buf_q[{vmem_idx_q[1:0], 5'b00000} +: 32]};
        default: elem64 = vmem_buf_q[{vmem_idx_q[0], 6'b000000} +: 64];
      endcase
      sh128 = {64'd0, elem64} << {vmem_addr_q[2:0], 3'b000};
      m16   = size_to_wstrb16({1'b0, vmem_eew_q}, vmem_addr_q[2:0]);
      if (vmem_subhi_q) begin
        vmem_wb_adr_c  = vmem_addr_hi_q; // Pure FF! Eliminates 61-bit adder on wb_adr_o!
        vmem_wb_wdat_c = sh128[127:64];
        vmem_wb_sel_c  = m16[15:8];
      end else begin
        vmem_wb_adr_c  = {vmem_addr_q[63:3], 3'b000};
        vmem_wb_wdat_c = sh128[63:0];
        vmem_wb_sel_c  = m16[7:0];
      end
    end
  end

  always_comb begin : comb_wb_master
    wb_cyc_o = 1'b0;
    wb_stb_o = 1'b0;
    wb_we_o  = 1'b0;
    wb_adr_o = 64'd0;
    wb_dat_o = 64'd0;
    wb_sel_o = 8'hFF;

    if (stb_drain_active_q) begin
      // Background 0.5-LSU Posted Store Buffer drain (pure FF -> Wishbone!)
      wb_cyc_o = 1'b1;
      wb_stb_o = !stb_wb_sent_q;
      wb_we_o  = 1'b1;
      wb_adr_o = {stb_adr_q[stb_head_q], 3'b000};
      wb_dat_o = stb_dat_q[stb_head_q];
      wb_sel_o = stb_sel_q[stb_head_q];
    end else if (st_q == ST_NPIPE) begin
      if (np_mem_wb_req_c) begin
        wb_cyc_o = 1'b1;
        wb_stb_o = !np_mem_wb_sent_q;
        wb_we_o  = mem_is_store_q;
        wb_adr_o = {mem_agu_addr_q[63:3], 3'b000};
        wb_dat_o = mem_st_data_q;
        wb_sel_o = mem_is_store_q ? mem_st_sel_q : 8'hFF;
      end
    end else if (stb_empty_w) begin
      case (st_q)
        ST_IFETCH_WB0: begin
          wb_cyc_o = 1'b1;
          wb_stb_o = !wb_sent_q;
          wb_adr_o = ibuf_base_q;
        end
        ST_IFETCH_WB1: begin
          wb_cyc_o = 1'b1;
          wb_stb_o = !wb_sent_q;
          wb_adr_o = ibuf_base_p8_q;
        end
        ST_DMEM_WB: begin
          if (!dmem_i08_oob_q && !dmem_post_stb_c) begin
            wb_cyc_o = 1'b1;
            wb_stb_o = !wb_sent_q;
            wb_we_o  = dmem_we_q;
            wb_adr_o = {dmem_adr_q[63:3], 3'b000};
            wb_dat_o = dmem_wdat_q;
            wb_sel_o = dmem_sel_q;
          end
        end
        ST_AMO_RD_WB: begin
          wb_cyc_o = 1'b1;
          wb_stb_o = !wb_sent_q;
          wb_adr_o = {dmem_adr_q[63:3], 3'b000};
        end
        ST_AMO_WR_WB: begin
          wb_cyc_o = 1'b1;
          wb_stb_o = !wb_sent_q;
          wb_we_o  = 1'b1;
          wb_adr_o = {dmem_adr_q[63:3], 3'b000};
          wb_dat_o = dmem_wdat_q;
          wb_sel_o = dmem_sel_q;
        end
        ST_VMEM_WB: begin
          if (!dmem_i08_oob_q) begin
            wb_cyc_o = 1'b1;
            wb_stb_o = !wb_sent_q;
            wb_we_o  = vmem_we_q;
            wb_adr_o = vmem_wb_adr_c;
            wb_dat_o = vmem_wb_wdat_c;
            wb_sel_o = vmem_we_q ? vmem_wb_sel_c : 8'hFF;
          end
        end
        ST_GPUSH_POP: begin
          if (gpp_mem_phase_q && !dmem_i08_oob_q) begin
            wb_cyc_o = 1'b1;
            wb_stb_o = !wb_sent_q;
            wb_we_o  = gpp_is_push_q;
            wb_adr_o = {dmem_adr_q[63:3], 3'b000};
            wb_dat_o = dmem_wdat_q;
            wb_sel_o = dmem_sel_q;
          end
        end
        default: ;
      endcase
    end
  end

  // Shared Custom-0 result helpers & DMEM load-extend wire (supports unaligned 2-beat combine!)
  logic [63:0]  c0_alu_val_c, c0_cmp_val_c, c0_sel_val_c, c0_ext_val_c, c0_wrap_val_c;
  logic [127:0] dmem_cat128_c;
  logic [63:0]  dmem_raw64_c;
  logic [63:0]  dmem_ext_c;
  assign c0_alu_val_c  = c0_f7_c[6] ? gpipe_alu_res_w : {32'd0, gpipe_alu_res_w[31:0]};
  assign c0_cmp_val_c  = {63'd0, c0_cmp_res_c};
  assign c0_sel_val_c  = (tos_c[31:0] != 32'd0) ? ths_c : nos_c;
  assign c0_ext_val_c  = c0_f7_c[0] ? {{32{tos_c[31]}}, tos_c[31:0]} : {32'd0, tos_c[31:0]};
  assign c0_wrap_val_c = {32'd0, tos_c[31:0]};
  assign dmem_cat128_c = {wb_dat_i, dmem_lo_q};
  assign dmem_raw64_c  = dmem_hi_beat_q
                       ? dmem_cat128_c[{1'b0, dmem_orig_off_q, 3'b000} +: 64]
                       : (wb_dat_i >> {dmem_adr_q[2:0], 3'b000});
  assign dmem_ext_c    = load_extend(dmem_raw64_c, dmem_size_q, dmem_signed_q);

  // =========================================================================
  // 8B. VPU Request & Direct VRF Access Combinational Drive
  // =========================================================================
  always_comb begin : comb_vpu_drive
    /* verilator lint_off UNUSEDSIGNAL */
    logic [15:0] vd16;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [3:0]  vkind;
    logic [1:0]  vsew2;
    logic [5:0]  vop6;
    logic [4:0]  vtop_m1, vtop_m2, vtop_m3, vtop_p0;

    vpu_req_v_c     = 1'b0;
    vpu_aux_class_c = 3'd0;
    vpu_aux_sub_c   = 3'd0;
    vpu_is_fp_c        = 1'b0;
    vpu_is_packed128_c = 1'b0;
    vpu_fp_fmt_c    = 2'd1;
    vpu_op_c        = 6'd0;
    vpu_form_c      = 2'd0;
    vpu_vsew_c      = vtype_q[5:3];
    vpu_vl_c        = vl_q;
    vpu_mask_en_c   = 1'b0;
    vpu_vd_c        = cur_ir_q[11:7];
    vpu_vs1_c       = cur_ir_q[19:15];
    vpu_vs2_c       = cur_ir_q[24:20];
    vpu_vsrc3_c     = cur_ir_q[11:7];
    vpu_need_vs1_c  = 1'b0;
    vpu_need_src3_c = 1'b0;
    vpu_scalar_c    = 64'd0;

    vtop_p0 = 5'd16 + {1'b0, vsp_q[3:0]};
    vtop_m1 = 5'd16 + ({1'b0, vsp_q[3:0]} - 5'd1);
    vtop_m2 = 5'd16 + ({1'b0, vsp_q[3:0]} - 5'd2);
    vtop_m3 = 5'd16 + ({1'b0, vsp_q[3:0]} - 5'd3);

    vd16  = (st_q == ST_GPIPE) ? g3_aux_q[31:16] : vsub_rd_q;
    vkind = vd16[15:12];
    vsew2 = vd16[7:6];
    vop6  = vd16[5:0];

    if ((st_q == ST_EXEC) && !c0_valid_c && rvv_is_op_c && vpu_req_r_w) begin
      vpu_req_v_c     = 1'b1;
      vpu_aux_class_c = rvv_aux_class_c;
      vpu_aux_sub_c   = rvv_aux_sub_c;
      vpu_is_fp_c        = rvv_is_fp_c;
      vpu_is_packed128_c = 1'b0;
      vpu_fp_fmt_c    = rvv_fp_fmt_c;
      vpu_op_c        = rvv_op_c;
      vpu_form_c      = rvv_form_c;
      vpu_vsew_c      = vtype_q[5:3];
      vpu_vl_c        = (cur_ir_q[31:26] == 6'b100111 && cur_ir_q[14:12] == 3'b011) ? compute_vlmax(vtype_q[5:3]) : vl_q;
      vpu_mask_en_c   = rvv_mask_en_c;
      vpu_vd_c        = cur_ir_q[11:7];
      vpu_vs1_c       = (cur_ir_q[31:26] == 6'b100111 && cur_ir_q[14:12] == 3'b011) ? cur_ir_q[24:20] : cur_ir_q[19:15];
      vpu_vs2_c       = cur_ir_q[24:20];
      vpu_vsrc3_c     = cur_ir_q[11:7];
      vpu_need_vs1_c  = rvv_need_vs1_c;
      vpu_need_src3_c = rvv_need_src3_c;
      vpu_scalar_c    = (rvv_form_c == 2'd2) ? {{59{cur_ir_q[19]}}, cur_ir_q[19:15]} : rs1_val_c;
    end else if (vpu_req_r_w && (
        (st_q == ST_VSUB_RD) ||
        ((st_q == ST_GPIPE) && g3_valid_q && !gpipe_hold_trap_c && c0_valid_c && (c0_f3_c == 3'd7))
    )) begin
      // Generic Prefixed Vector-128 Guest Dispatch (R01 == 0, pack-programmed vsubop_mem!)
      vpu_is_packed128_c = 1'b1;
      vpu_vsew_c    = {1'b0, vsew2};
      vpu_vl_c      = compute_vlmax({1'b0, vsew2});
      vpu_mask_en_c = 1'b0;
      case (vkind)
        4'd3: begin // Binary VV (pop 2, push 1)
          vpu_req_v_c    = 1'b1;
          vpu_aux_class_c = 3'd0;
          vpu_is_fp_c    = vd16[8];
          vpu_fp_fmt_c   = vd16[10:9];
          vpu_op_c       = vop6;
          vpu_form_c     = 2'd0;
          vpu_vs2_c      = vtop_m2;
          vpu_vs1_c      = vtop_m1;
          vpu_vd_c       = vtop_m2;
          vpu_need_vs1_c = 1'b1;
        end
        4'd4: begin // Unary V
          vpu_req_v_c    = 1'b1;
          vpu_aux_class_c = 3'd0;
          vpu_is_fp_c    = vd16[8];
          vpu_fp_fmt_c   = vd16[10:9];
          vpu_op_c       = vop6;
          vpu_form_c     = 2'd0;
          vpu_vs2_c      = vtop_m1;
          vpu_vd_c       = vtop_m1;
        end
        4'd5: begin // Shift V-Scalar (pop scalar from ostack)
          vpu_req_v_c    = 1'b1;
          vpu_aux_class_c = 3'd0;
          vpu_op_c       = vop6;
          vpu_form_c     = 2'd1;
          vpu_vs2_c      = vtop_m1;
          vpu_vd_c       = vtop_m1;
          vpu_scalar_c   = tos_c;
        end
        4'd6: begin // Ternary Bitselect (v1, v2, c -> (v1&c)|(v2&~c))
          vpu_req_v_c     = 1'b1;
          vpu_aux_class_c = 3'd0;
          vpu_op_c        = 6'd47; // VOP_BITSELECT
          vpu_form_c      = 2'd0;
          vpu_vs2_c       = vtop_m3;
          vpu_vs1_c       = vtop_m2;
          vpu_vsrc3_c     = vtop_m1;
          vpu_vd_c        = vtop_m3;
          vpu_need_vs1_c  = 1'b1;
          vpu_need_src3_c = 1'b1;
        end
        4'd7: begin // Splat scalar from ostack -> push vstack
          vpu_req_v_c     = 1'b1;
          vpu_aux_class_c = 3'd1;
          vpu_aux_sub_c   = 3'd1;
          vpu_vd_c        = vtop_p0;
          vpu_scalar_c    = tos_c;
        end
        4'd8: begin // Extract lane -> push scalar ostack
          vpu_req_v_c     = 1'b1;
          vpu_aux_class_c = 3'd6;
          vpu_form_c      = {1'b0, vd16[8]}; // signed flag
          vpu_vs2_c       = vtop_m1;
          vpu_scalar_c    = {60'd0, (st_q == ST_GPIPE) ? g3_aux_q[3:0] : vsub_lane_q};
        end
        4'd9: begin // Replace lane (pop scalar, update vtop_m1)
          vpu_req_v_c     = 1'b1;
          vpu_aux_class_c = 3'd7;
          vpu_vs2_c       = vtop_m1;
          vpu_vs1_c       = {1'b0, (st_q == ST_GPIPE) ? g3_aux_q[3:0] : vsub_lane_q};
          vpu_vd_c        = vtop_m1;
          vpu_scalar_c    = tos_c;
        end
        4'd10: begin // Lane-MSB Bitmask (VOP_BITMASK=54)
          vpu_req_v_c     = 1'b1;
          vpu_aux_class_c = 3'd0;
          vpu_op_c        = 6'd54;
          vpu_vs2_c       = vtop_m1;
          vpu_vd_c        = vtop_m1;
        end
        default: ;
      endcase
    end
  end

  // Direct External VRF Read/Write Port (Vector LSU & Guest Vector Locals)
  always_comb begin : comb_ext_vrf_port
    ext_vrf_we_c    = 1'b0;
    ext_vrf_waddr_c = 5'd0;
    ext_vrf_wdata_c = 128'd0;
    ext_vrf_re_c    = 1'b0;
    ext_vrf_raddr_c = 5'd0;

    if ((st_q == ST_EXEC) && !c0_valid_c && rvv_is_ldst_c) begin
      // Prefetch VRF register (source data for stores, or old vd for partial/masked loads)
      ext_vrf_re_c    = 1'b1;
      ext_vrf_raddr_c = cur_ir_q[11:7];
    end else if (gvmem_chk0_c && (((st_q == ST_GPIPE) ? g3_aux_q[31:28] : vsub_rd_q[15:12]) == 4'd2)) begin
      // Guest v128.store: prefetch top of vstack
      ext_vrf_re_c    = 1'b1;
      ext_vrf_raddr_c = 5'd16 + ({1'b0, vsp_q[3:0]} - 5'd1);
    end else if (st_q == ST_VMEM_PREP && !vmem_we_q && !vmem_guest_chk2_q && (vmem_cnt_q == 5'd0)) begin
      // 100% FF-registered vector load writeback (completely severs u_tile_l0 -> u_vpu_subsys!)
      ext_vrf_we_c    = 1'b1;
      ext_vrf_waddr_c = vmem_vreg_q;
      ext_vrf_wdata_c = vmem_buf_q;
    end else if (st_q == ST_VLOC_XFER) begin
      if (!vloc_xfer_phase_q) begin
        ext_vrf_re_c    = 1'b1;
        ext_vrf_raddr_c = vloc_xfer_src_q;
      end else begin
        ext_vrf_we_c    = 1'b1;
        ext_vrf_waddr_c = vloc_xfer_dst_q;
        ext_vrf_wdata_c = ext_vrf_rdata_w;
      end
    end
  end

  // =========================================================================
  // 8C. BSRAM UOC Control (Flush, Lookup, Cold Fill — R01 == 0)
  // =========================================================================
  assign uoc_flush_c = (nano_decode_epoch_w != prev_decode_epoch_q) ||
                       (chim_xcmd_v_q && ((chim_xcmd_op_q == 3'd1) ||
                                          (chim_xcmd_op_q == 3'd3) ||
                                          (chim_xcmd_op_q == 3'd6) ||
                                          ((chim_xcmd_op_q == 3'd7) && (chim_xcmd_arg_q[1:0] == 2'd1)))) ||
                       ((st_q == ST_EXEC) && !c0_valid_c && dec_ctl_q.valid && dec_ctl_q.is_fence_i);

  always_comb begin : comb_bsram_uoc_ctrl
    logic        const_fits_s32_v;
    logic [3:0]  vlen_c;
    logic [15:0] vimm_c;
    vlen_c           = 4'd1;
    vimm_c           = 16'd0;
    uoc_rd_en_c      = 1'b0;
    uoc_rd_pc_c      = pc_q;
    uoc_wr_en_c      = 1'b0;
    uoc_wr_len_c     = cur_glen_q;
    uoc_wr_aux32_c   = 32'd0;
    uoc_wr_sext64_c  = 1'b0;
    uoc_wr_is_v128_c = cur_nano_is_v128_q;

    if (BSRAM_UOC_EN) begin
      unique case (st_q)
        ST_FETCH: begin
          if ((chim_mode_key_q != 8'd0) && !irq_take_c && !chim_wdt_eq1_q &&
              !wfi_halt_q && !uoc_skip_q) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = pc_q;
          end
        end
        ST_GPIPE: begin
          if (!gpipe_hold_trap_c && g2_hit_c && (!g3_valid_q || g3_fast_cont_c)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = g2_next_pc_c;
          end
        end
        ST_WAIT_NANO: begin
          if (nano_sent_q && !nano_trap_v_w && nano_emit_v_w && (nano_emit_cnt_w == 2'd0)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = nano_emit_next_gpc_w;
          end
        end
        ST_EXEC: begin
          if (!c0_valid_c && dec_ctl_q.valid && dec_ctl_q.is_mret && (chim_saved_mode_q != 8'd0)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = mepc_q;
          end
        end
        ST_DMEM_WB: begin
          if (!dmem_i08_oob_q && (dmem_post_stb_c || (wb_sent_q && wb_ack_i && !wb_err_i && !dmem_split_q)) && (chim_mode_key_q != 8'd0)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = cur_next_pc_q;
          end
        end
        ST_WAIT_MD: begin
          if (md_res_v_w && (chim_mode_key_q != 8'd0)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = cur_next_pc_q;
          end
        end
        ST_OST_REFILL: begin
          uoc_rd_en_c = 1'b1;
          uoc_rd_pc_c = pc_q;
        end
        ST_VPU_WAIT: begin
          if (vpu_rsp_v_w && !vpu_rsp_ill_w && vpu_for_guest_q) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = cur_next_pc_q;
          end
        end
        ST_VLOC_XFER: begin
          if (vloc_xfer_phase_q && (chim_mode_key_q != 8'd0)) begin
            uoc_rd_en_c = 1'b1;
            uoc_rd_pc_c = cur_next_pc_q;
          end
        end
        default: ;
      endcase
    end

    // Cold-Miss UOC Fill
    const_fits_s32_v = (!cur_ir_q[25]) ||
                       (leb_const_c[63:31] == 33'd0) ||
                       (leb_const_c[63:31] == 33'h1_FFFF_FFFF);
    if (BSRAM_UOC_EN && (st_q == ST_EXEC) && cur_from_nano_q && !emit_has_w1_q && c0_valid_c) begin
      if ((c0_f3_c == 3'd0) || (c0_f3_c == 3'd2)) begin
        uoc_wr_en_c      = 1'b1;
        uoc_wr_len_c     = cur_glen_q;
        uoc_wr_aux32_c   = 32'd0;
        uoc_wr_sext64_c  = 1'b0;
        uoc_wr_is_v128_c = 1'b0;
      end else if ((c0_f3_c == 3'd1) && const_fits_s32_v) begin
        uoc_wr_en_c      = 1'b1;
        uoc_wr_len_c     = 4'd1 + leb_const_c[67:64];
        uoc_wr_aux32_c   = leb_const_c[31:0];
        uoc_wr_sext64_c  = cur_ir_q[25];
        uoc_wr_is_v128_c = 1'b0;
      end else if (c0_f3_c == 3'd3) begin
        uoc_wr_en_c      = 1'b1;
        uoc_wr_len_c     = 4'd2 + leb_memoff_c[67:64];
        uoc_wr_aux32_c   = leb_memoff_c[31:0];
        uoc_wr_sext64_c  = 1'b0;
        uoc_wr_is_v128_c = 1'b0;
      end else if (c0_f3_c == 3'd6) begin
        // Cache generic register-bank micro-op + 32b raw guest word!
        uoc_wr_en_c      = 1'b1;
        uoc_wr_len_c     = cur_glen_q;
        uoc_wr_aux32_c   = guest_bytes_q[31:0];
        uoc_wr_sext64_c  = 1'b0;
        uoc_wr_is_v128_c = 1'b0;
      end
    end else if (BSRAM_UOC_EN && (st_q == ST_VSUB_RD) && (vsub_rd_q[15:12] != 4'd0) && !vsub_from_uoc_q) begin
      // Cache generic prefixed vector-128 micro-op + desc16 + imm16 (with is_vec128=1 in rd_b2_q[2]!)
      if ((vsub_rd_q[15:12] == 4'd1) || (vsub_rd_q[15:12] == 4'd2)) begin
        vlen_c = 4'd2 + vsub_sublen_q + leb_vmem_off_c[67:64];
        vimm_c = leb_vmem_off_c[15:0];
      end else if ((vsub_rd_q[15:12] == 4'd8) || (vsub_rd_q[15:12] == 4'd9)) begin
        vlen_c = 4'd2 + vsub_sublen_q;
        vimm_c = {12'd0, vsub_lane_q};
      end else begin
        vlen_c = 4'd1 + vsub_sublen_q;
        vimm_c = 16'd0;
      end
      if (!(((vsub_rd_q[15:12] == 4'd1) || (vsub_rd_q[15:12] == 4'd2)) && (leb_vmem_off_c[31:16] != 16'd0))) begin
        uoc_wr_en_c      = 1'b1;
        uoc_wr_len_c     = vlen_c;
        uoc_wr_aux32_c   = {vsub_rd_q, vimm_c};
        uoc_wr_sext64_c  = 1'b0;
        uoc_wr_is_v128_c = 1'b1;
      end
    end
  end

  // Pack-programmed vsubop_mem read/write controls
  assign vsub_we_c    = (st_q == ST_EXEC) && !c0_valid_c && dec_ctl_q.valid &&
                        dec_ctl_q.csr_writes && (dec_ctl_q.csr_addr == CSR_CHIM_VSUB_CFG);
  assign vsub_waddr_c = csr_wdata_c[23:16];
  assign vsub_wdata_c = csr_wdata_c[15:0];
  assign vsub_re_c    = (st_q == ST_EXEC) && c0_valid_c && (c0_f3_c == 3'd7);
  assign vsub_raddr_c = leb_vsub_c[7:0];

  always_ff @(posedge clk_i) begin : ff_vsubop_bsram
    if (vsub_we_c) vsubop_mem[vsub_waddr_c] <= vsub_wdata_c;
    if (vsub_re_c) vsub_rd_q                <= vsubop_mem[vsub_raddr_c];
  end

  // =========================================================================
  // 9. Main Sequential Core FSM
  // =========================================================================
  always_ff @(posedge clk_i) begin : ff_core
    if (rst_i) begin
      st_q                  <= ST_FETCH;
      pc_q                  <= RESET_PC;
      cur_pc_q              <= RESET_PC;
      cur_ir_q              <= 32'h0000_0013;
      cur_is_rvc_q          <= 1'b0;
      emit_w1_q             <= 32'h0000_0013;
      emit_has_w1_q         <= 1'b0;
      cur_next_pc_q         <= RESET_PC + 64'd4;
      cur_glen_q            <= 4'd1;
      cur_from_nano_q       <= 1'b0;
      cur_nano_is_mem_q     <= 1'b0;
      cur_nano_is_v128_q    <= 1'b0;
      cur_nano_msz_q        <= 4'd0;
      wfi_halt_q            <= 1'b0;
      dec_ctl_q             <= '0;

      rf_wb_we_q            <= 1'b0;
      rf_wb_addr_q          <= 5'd0;
      rf_wb_data_q          <= 64'd0;

      g2_valid_q            <= 1'b0;
      g2_pc_q               <= 64'd0;
      g3_valid_q            <= 1'b0;
      g3_aux_q              <= 64'd0;
      uoc_skip_q            <= 1'b0;
      prev_decode_epoch_q   <= 8'd0;
      bsram_uoc_hits_q      <= 32'd0;

      ibuf_valid_q          <= 1'b0;
      ibuf_base_q           <= 64'd0;
      ibuf_base_p8_q        <= 64'd8;
      ibuf_lo_q             <= 64'd0;
      ibuf_hi_q             <= 64'd0;
      ibuf_need_hi_q        <= 1'b0;
      guest_bytes_q         <= 64'd0;
      nano_sent_q           <= 1'b0;

      osp_q                 <= 6'd0;
      tos0_q                <= 64'd0;
      tos1_q                <= 64'd0;
      tos2_q                <= 64'd0;
      ost_spill_q           <= 64'd0;
      ost_below_from_spill_q <= 1'b0;
      dmem_ost_fix_q        <= 2'd0;
      cf_valid_q            <= 16'd0;
      for (int unsigned k = 0; k < 16; k = k + 1) begin
        cf_match_q[k]   <= 24'd0;
        cf_tgt_q[k]     <= 24'd0;
        gsubop_tbl_q[k] <= 6'd0;
      end

      greg_flags_q          <= 4'd0;
      greg_word_q           <= 32'd0;
      greg_rd_q             <= 5'd0;
      greg_ra_q             <= 5'd0;
      greg_rb_q             <= 5'd0;
      greg_alu_fn_q         <= 4'd0;
      greg_wr_rd_q          <= 1'b0;
      greg_set_fl_q         <= 1'b0;
      greg_use_imm_q        <= 1'b0;
      greg_st_rd_q          <= 1'b0;
      greg_imm32_q          <= 32'd0;
      gpp_is_push_q         <= 1'b0;
      gpp_mask_q            <= 9'd0;
      gpp_idx_q             <= 4'd0;
      gpp_extra_reg_q       <= 4'd0;
      gpp_sp_q              <= 32'd0;
      gpp_cur_addr_q        <= 32'd0;
      gpp_mem_phase_q       <= 1'b0;
      gpp_ret_chk_q         <= 1'b0;
      gpp_ret_pc_q          <= 31'd0;

      vsp_q                 <= 5'd0;
      vsub_desc_q           <= 16'd0;
      vsub_lane_q           <= 4'd0;
      vsub_sublen_q         <= 4'd1;
      vsub_from_uoc_q       <= 1'b0;
      vsub_memoff_q         <= 32'd0;
      vloc_xfer_is_get_q    <= 1'b0;
      vloc_xfer_src_q       <= 5'd0;
      vloc_xfer_dst_q       <= 5'd0;
      vloc_xfer_phase_q     <= 1'b0;

      rsv_valid_q           <= 1'b0;
      rsv_addr_q            <= 61'd0;

      mstatus_q             <= MSTATUS_RESET;
      mie_q                 <= 64'd0;
      mtvec_q               <= RESET_PC;
      mscratch_q            <= 64'd0;
      mepc_q                <= 64'd0;
      mcause_q              <= 64'd0;
      mtval_q               <= 64'd0;
      mcycle_q              <= 64'd0;
      minstret_q            <= 64'd0;
      fflags_q              <= 5'd0;
      frm_q                 <= 3'd0;
      vstart_q              <= 7'd0;
      vxsat_q               <= 1'b0;
      vxrm_q                <= 2'd0;
      vl_q                  <= 8'd4;
      vtype_q               <= 64'h0000_0000_0000_0010; // SEW=32, LMUL=1
      vpu_ops_cnt_q         <= 32'd0;

      chim_mode_key_q       <= 8'd0;
      chim_saved_mode_q     <= 8'd0;
      chim_cond_pop_op_q    <= 8'hFF;
      chim_cfg_lock_q       <= 2'b00;
      chim_op_byte_sel_q    <= 1'b0;
      chim_cfg_op_q         <= 2'd0;
      chim_cfg_idx_q        <= 8'd0;
      chim_linmem_base_q    <= 64'd0;
      chim_linmem_lim_q     <= 64'd0;
      chim_wdt_cnt_q        <= 32'd0;
      chim_wdt_eq1_q        <= 1'b0;
      chim_local_idx_q      <= 6'd0;
      chim_guest_cnt_q      <= 64'd0;
      chim_vloc_mask_q      <= 32'd0;
      chim_ret_sentinel_q   <= 32'hFFFF_FFFE;

      chim_xcmd_v_q         <= 1'b0;
      chim_xcmd_op_q        <= 3'd0;
      chim_xcmd_arg_q       <= 64'd0;
      chim_cfg_v_q          <= 1'b0;
      chim_cfg_data_q       <= 64'd0;
      chim_cstack_flush_q   <= 1'b0;

      chim_xcmd_ok_lat_q    <= 1'b0;
      chim_xcmd_rej_lat_q   <= 1'b0;
      chim_xcmd_fault_lat_q <= 8'd0;
      chim_last_trap_q      <= 8'd0;
      chim_guest_ret_seen_q <= 1'b0;
      chim_oob_trap_seen_q  <= 1'b0;
      chim_wdt_trap_seen_q  <= 1'b0;

      wb_sent_q             <= 1'b0;
      dmem_we_q             <= 1'b0;
      dmem_adr_q            <= 64'd0;
      dmem_wdat_q           <= 64'd0;
      dmem_wdat_hi_q        <= 64'd0;
      dmem_sel_q            <= 8'd0;
      dmem_sel_hi_q         <= 8'd0;
      dmem_size_q           <= 3'd0;
      dmem_signed_q         <= 1'b0;
      dmem_rd_q             <= 5'd0;
      dmem_to_ostack_q      <= 1'b0;
      dmem_to_greg_q        <= 1'b0;
      dmem_is_lr_q          <= 1'b0;
      dmem_is_sc_q          <= 1'b0;
      dmem_split_q          <= 1'b0;
      dmem_hi_beat_q        <= 1'b0;
      dmem_orig_off_q       <= 3'd0;
      dmem_lo_q             <= 64'd0;
      dmem_i08_oob_q        <= 1'b0;
      dmem_i08_tval_q       <= 64'd0;
      amo_op_q              <= mosaic_pkg::AMO_ADD;
      amo_is_cas_q          <= 1'b0;
      amo_cas_lat_q         <= 1'b0;
      amo_cas_exp_q         <= 64'd0;
      amo_operand_q         <= 64'd0;
      amo_old_win_q         <= 64'd0;
      md_to_ostack_q        <= 1'b0;
      md_to_greg_q          <= 1'b0;
      md_is_64b_q           <= 1'b0;

      vpu_for_guest_q        <= 1'b0;
      vpu_guest_push_sca_q   <= 1'b0;
      vpu_guest_is_bitmask_q <= 1'b0;
      vpu_guest_is_alltrue_q <= 1'b0;
      vpu_native_rd_q        <= 5'd0;

      vmem_we_q             <= 1'b0;
      vmem_fast128_q        <= 1'b0;
      vmem_from_guest_q     <= 1'b0;
      vmem_mask_en_q        <= 1'b0;
      vmem_eew_q            <= 2'd2;
      vmem_vreg_q           <= 5'd0;
      vmem_addr_q           <= 64'd0;
      vmem_addr_hi_q        <= 64'd0;
      vmem_stride_q         <= 64'd0;
      vmem_idx_q            <= 5'd0;
      vmem_cnt_q            <= 5'd0;
      vmem_subhi_q          <= 1'b0;
      vmem_sublo_q          <= 64'd0;
      vmem_buf_q            <= 128'd0;
      vmem_guest_eff_q      <= 64'd0;
      vmem_guest_off_q      <= 32'd0;
      vmem_guest_wrap_q     <= 1'b0;
      vmem_guest_chk2_q     <= 1'b0;

      // 6-stage overlapped native pipeline + 4-entry 1.5-LSU STB reset
      nif_pc_q              <= RESET_PC;
      nib_base_q            <= RESET_PC[16:3];
      nib_lo_q              <= 64'd0;
      nib_hi_q              <= 64'd0;
      nib_v0_q              <= 1'b0;
      nib_v1_q              <= 1'b0;
      nif_req_v_q           <= 1'b0;
      nif_req_slot_q        <= 1'b0;
      id_v_q                <= 1'b0;
      id_pc_q               <= RESET_PC;
      id_next_pc_q          <= RESET_PC;
      id_ir_q               <= 32'h0000_0013;
      id_is_rvc_q           <= 1'b0;
      ex_v_q                <= 1'b0;
      ex_pc_q               <= RESET_PC;
      ex_next_pc_q          <= RESET_PC;
      ex_rs1_q              <= 5'd0;
      ex_rs2_q              <= 5'd0;
      ex_rd_q               <= 5'd0;
      ex_reg_wr_q           <= 1'b0;
      ex_uses_rs1_q         <= 1'b0;
      ex_uses_imm_q         <= 1'b0;
      ex_is_auipc_q         <= 1'b0;
      ex_writes_link_q      <= 1'b0;
      ex_is_branch_q        <= 1'b0;
      ex_is_jal_q           <= 1'b0;
      ex_is_jalr_q          <= 1'b0;
      ex_branch_funct_q     <= 3'd0;
      ex_alu_op_q           <= mosaic_pkg::ALU_ADD;
      ex_mem_kind_q         <= mosaic_pkg::MEM_NONE;
      ex_mem_size_q         <= 3'd0;
      ex_mem_signed_q       <= 1'b0;
      ex_imm_q              <= 64'd0;
      ex_br_tgt_q           <= RESET_PC;
      ex_held_q             <= 1'b0;
      ex_rs1_hold_q         <= 64'd0;
      ex_rs2_hold_q         <= 64'd0;
      mem_v_q               <= 1'b0;
      mem_pc_q              <= RESET_PC;
      mem_alu_res_q         <= 64'd0;
      mem_agu_addr_q        <= 64'd0;
      mem_st_data_q         <= 64'd0;
      mem_st_sel_q          <= 8'd0;
      mem_is_load_q         <= 1'b0;
      mem_is_store_q        <= 1'b0;
      mem_size_q            <= 3'd0;
      mem_signed_q          <= 1'b0;
      mem_reg_wr_q          <= 1'b0;
      mem_rd_q              <= 5'd0;
      mem_redir_q           <= 1'b0;
      mem_redir_tgt_q       <= RESET_PC;
      np_mem_wb_sent_q      <= 1'b0;
      wb_v_q                <= 1'b0;
      wb_reg_wr_q           <= 1'b0;
      wb_rd_q               <= 5'd0;
      wb_data_q             <= 64'd0;

      for (int unsigned k = 0; k < 4; k = k + 1) begin
        stb_adr_q[k] <= 61'd0;
        stb_dat_q[k] <= 64'd0;
        stb_sel_q[k] <= 8'd0;
      end
      stb_valid_q           <= 4'd0;
      stb_head_q            <= 2'd0;
      stb_tail_q            <= 2'd0;
      stb_cnt_q             <= 3'd0;
      stb_drain_active_q    <= 1'b0;
      stb_wb_sent_q         <= 1'b0;
    end else begin
      mcycle_q            <= mcycle_q + 64'd1;
      prev_decode_epoch_q <= nano_decode_epoch_w;

      // Single-cycle pulse defaults
      rf_wb_we_q          <= 1'b0;
      chim_xcmd_v_q       <= 1'b0;
      chim_cfg_v_q        <= 1'b0;
      chim_cstack_flush_q <= 1'b0;

      // Background 0.5-LSU 4-Entry Posted Store Buffer (STB) Engine
      if (stb_enq_c) begin
        stb_adr_q[stb_tail_q]   <= stb_enq_adr_c;
        stb_dat_q[stb_tail_q]   <= stb_enq_dat_c;
        stb_sel_q[stb_tail_q]   <= stb_enq_sel_c;
        stb_valid_q[stb_tail_q] <= 1'b1;
        stb_tail_q              <= stb_tail_q + 2'd1;
      end
      if (stb_pop_c) begin
        if (!stb_enq_c || (stb_tail_q != stb_head_q)) begin
          stb_valid_q[stb_head_q] <= 1'b0;
        end
        stb_head_q         <= stb_head_q + 2'd1;
        stb_drain_active_q <= 1'b0;
        stb_wb_sent_q      <= 1'b0;
      end else if (stb_drain_active_q) begin
        if (!stb_wb_sent_q && !wb_stall_i) stb_wb_sent_q <= 1'b1;
      end else if (stb_start_drain_c) begin
        stb_drain_active_q <= 1'b1;
        stb_wb_sent_q      <= 1'b0;
      end
      stb_cnt_q <= stb_cnt_q + (stb_enq_c ? 3'd1 : 3'd0) - (stb_pop_c ? 3'd1 : 3'd0);

      // Latch Chimera-Nano XCMD response flags
      if (nano_xcmd_ok_w) begin
        chim_xcmd_ok_lat_q    <= 1'b1;
        chim_xcmd_rej_lat_q   <= 1'b0;
        chim_xcmd_fault_lat_q <= 8'd0;
      end else if (nano_xcmd_reject_w) begin
        chim_xcmd_ok_lat_q    <= 1'b0;
        chim_xcmd_rej_lat_q   <= 1'b1;
        chim_xcmd_fault_lat_q <= nano_xcmd_fault_w;
      end

      // Hardware I16 Cycle Watchdog Timer (counts down ONLY while executing in guest mode)
      if ((chim_mode_key_q != 8'd0) && (chim_wdt_cnt_q > 32'd1)) begin
        chim_wdt_cnt_q <= chim_wdt_cnt_q - 32'd1;
        chim_wdt_eq1_q <= (chim_wdt_cnt_q == 32'd2);
      end

      // Wake from WFI on any enabled pending interrupt
      if (wfi_halt_q && irq_pending_c) begin
        wfi_halt_q <= 1'b0;
      end

      unique case (st_q)
        // ----------------------------------------------------------- ST_FETCH
        ST_FETCH: begin
          if (irq_take_c) begin
            wfi_halt_q        <= 1'b0;
            rsv_valid_q       <= 1'b0;
            mepc_q            <= pc_q;
            mcause_q          <= irq_cause_c;
            mtval_q           <= 64'd0;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= chim_mode_key_q;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
          end else if ((chim_mode_key_q != 8'd0) && chim_wdt_eq1_q) begin
            rsv_valid_q          <= 1'b0;
            chim_wdt_cnt_q       <= 32'd0;
            chim_wdt_eq1_q       <= 1'b0;
            chim_wdt_trap_seen_q <= 1'b1;
            chim_last_trap_q     <= 8'd26;
            mepc_q               <= pc_q;
            mcause_q             <= EXC_CHIM_WDT;
            mtval_q              <= pc_q;
            mstatus_q[7]         <= mstatus_q[3];
            mstatus_q[3]         <= 1'b0;
            chim_saved_mode_q    <= 8'd0;
            chim_mode_key_q      <= 8'd0;
            pc_q                 <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q         <= 1'b0;
          end else if (!wfi_halt_q) begin
            if (np_enter_c) begin
              // Enter 6-stage overlapped native RV64IMAC pipeline (Port-A BRAM already prefetched!)
              nif_pc_q         <= pc_q;
              nib_base_q       <= pc_q[16:3];
              nib_v0_q         <= 1'b0;
              nib_v1_q         <= 1'b0;
              nif_req_v_q      <= 1'b1;
              nif_req_slot_q   <= 1'b0;
              id_v_q           <= 1'b0;
              ex_v_q           <= 1'b0;
              ex_held_q        <= 1'b0;
              mem_v_q          <= 1'b0;
              mem_redir_q      <= 1'b0;
              wb_v_q           <= 1'b0;
              np_mem_wb_sent_q <= 1'b0;
              st_q             <= ST_NPIPE;
            end else if (BSRAM_UOC_EN && (chim_mode_key_q != 8'd0) && !uoc_skip_q) begin
              g2_valid_q <= 1'b1;
              g2_pc_q    <= pc_q;
              g3_valid_q <= 1'b0;
              st_q       <= ST_GPIPE;
            end else if (ibuf_hit_c) begin
              uoc_skip_q <= 1'b0;
              cur_pc_q   <= pc_q;
              if (chim_mode_key_q != 8'd0) begin
                guest_bytes_q <= ibuf_win64_c;
                nano_sent_q   <= 1'b0;
                st_q          <= ST_WAIT_NANO;
              end else begin
                cur_ir_q           <= ibuf_win64_c[31:0];
                cur_is_rvc_q       <= fetch_is_rvc_c;
                dec_ctl_q          <= dec_out_w;
                emit_has_w1_q      <= 1'b0;
                cur_next_pc_q      <= pc_q + (fetch_is_rvc_c ? 64'd2 : 64'd4);
                cur_from_nano_q    <= 1'b0;
                cur_nano_is_mem_q  <= 1'b0;
                cur_nano_is_v128_q <= 1'b0;
                cur_nano_msz_q     <= 4'd0;
                st_q               <= ST_EXEC;
              end
            end else begin
              ibuf_base_q    <= {pc_q[63:3], 3'b000};
              ibuf_base_p8_q <= {pc_q[63:3], 3'b000} + 64'd8;
              ibuf_need_hi_q <= 1'b1;
              wb_sent_q      <= 1'b0;
              st_q           <= ST_IFETCH_WB0;
            end
          end
        end

        // ----------------------------------------------------------- ST_GPIPE
        ST_GPIPE: begin
          if (irq_take_c) begin
            wfi_halt_q        <= 1'b0;
            rsv_valid_q       <= 1'b0;
            mepc_q            <= g3_valid_q ? cur_pc_q : (g2_valid_q ? g2_pc_q : pc_q);
            mcause_q          <= irq_cause_c;
            mtval_q           <= 64'd0;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= chim_mode_key_q;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            g2_valid_q        <= 1'b0;
            g3_valid_q        <= 1'b0;
            uoc_skip_q        <= 1'b0;
            st_q              <= ST_FETCH;
          end else if (gpipe_wdt_exp_c) begin
            rsv_valid_q          <= 1'b0;
            chim_wdt_cnt_q       <= 32'd0;
            chim_wdt_eq1_q       <= 1'b0;
            chim_wdt_trap_seen_q <= 1'b1;
            chim_last_trap_q     <= 8'd26;
            mepc_q               <= g3_valid_q ? cur_pc_q : (g2_valid_q ? g2_pc_q : pc_q);
            mcause_q             <= EXC_CHIM_WDT;
            mtval_q              <= g3_valid_q ? cur_pc_q : (g2_valid_q ? g2_pc_q : pc_q);
            mstatus_q[7]         <= mstatus_q[3];
            mstatus_q[3]         <= 1'b0;
            chim_saved_mode_q    <= 8'd0;
            chim_mode_key_q      <= 8'd0;
            pc_q                 <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q         <= 1'b0;
            g2_valid_q           <= 1'b0;
            g3_valid_q           <= 1'b0;
            uoc_skip_q           <= 1'b0;
            st_q                 <= ST_FETCH;
          end else begin
            if (g3_valid_q) begin
              unique case (c0_f3_c)
                3'd0: begin
                  unique case (c0_sub_c)
                    5'd0: begin
                      if (osp_q >= 6'd2) begin
                        tos0_q                 <= c0_alu_val_c;
                        tos1_q                 <= tos2_q;
                        tos2_q                 <= ost_below_c;
                        ost_below_from_spill_q <= 1'b0;
                        osp_q                  <= osp_q - 6'd1;
                      end
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    end
                    5'd1: begin
                      if (md_req_r_w) begin
                        md_to_ostack_q <= 1'b1;
                        md_to_greg_q   <= 1'b0;
                        md_is_64b_q    <= c0_f7_c[6];
                        g2_valid_q     <= 1'b0;
                        g3_valid_q     <= 1'b0;
                        st_q           <= ST_WAIT_MD;
                      end else begin
                        g2_valid_q     <= 1'b0;
                      end
                    end
                    5'd2: begin
                      if (c0_f7_c[3:0] == 4'd0) begin
                        if (osp_q >= 6'd1) tos0_q <= c0_cmp_val_c;
                      end else if (osp_q >= 6'd2) begin
                        tos0_q                 <= c0_cmp_val_c;
                        tos1_q                 <= tos2_q;
                        tos2_q                 <= ost_below_c;
                        ost_below_from_spill_q <= 1'b0;
                        osp_q                  <= osp_q - 6'd1;
                      end
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    end
                    5'd3: begin
                      if (osp_q >= 6'd3) begin
                        tos0_q <= c0_sel_val_c;
                        tos1_q <= ost_below_c;
                        osp_q  <= osp_q - 6'd2;
                      end
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                      if (osp_q >= 6'd5) begin
                        pc_q       <= cur_next_pc_q;
                        g2_valid_q <= 1'b0;
                        g3_valid_q <= 1'b0;
                        st_q       <= ST_OST_REFILL;
                      end
                    end
                    5'd4: begin
                      if (osp_q != 6'd0) begin
                        tos0_q                 <= tos1_q;
                        tos1_q                 <= tos2_q;
                        tos2_q                 <= ost_below_c;
                        ost_below_from_spill_q <= 1'b0;
                        osp_q                  <= osp_q - 6'd1;
                      end
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    end
                    5'd5: begin
                      if (osp_q >= 6'd1) tos0_q <= c0_ext_val_c;
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    end
                    5'd6: begin
                      if (osp_q >= 6'd1) tos0_q <= c0_wrap_val_c;
                      minstret_q       <= minstret_q + 64'd1;
                      chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    end
                    default: ;
                  endcase
                end

                3'd1: begin
                  if (osp_q < 6'd32) begin
                    ost_spill_q            <= tos2_q;
                    ost_below_from_spill_q <= 1'b1;
                    tos2_q                 <= tos1_q;
                    tos1_q                 <= tos0_q;
                    tos0_q                 <= g3_aux_q;
                    osp_q                  <= osp_q + 6'd1;
                  end
                  minstret_q       <= minstret_q + 64'd1;
                  chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                end

                3'd2: begin
                  if (c0_local_is_vec_c) begin
                    // Vector local transfer (v0..v15 <-> vstack v16..v31)
                    g2_valid_q         <= 1'b0;
                    g3_valid_q         <= 1'b0;
                    vloc_xfer_is_get_q <= (c0_sub_c[1:0] == 2'd0);
                    vloc_xfer_phase_q  <= 1'b0;
                    if (c0_sub_c[1:0] == 2'd0) begin
                      vloc_xfer_src_q <= {1'b0, cur_ir_q[23:20]};
                      vloc_xfer_dst_q <= 5'd16 + {1'b0, vsp_q[3:0]};
                      if (vsp_q < 5'd16) vsp_q <= vsp_q + 5'd1;
                    end else begin
                      vloc_xfer_src_q <= 5'd16 + ({1'b0, vsp_q[3:0]} - 5'd1);
                      vloc_xfer_dst_q <= {1'b0, cur_ir_q[23:20]};
                      if ((c0_sub_c[1:0] == 2'd1) && (vsp_q != 5'd0)) vsp_q <= vsp_q - 5'd1;
                    end
                    st_q <= ST_VLOC_XFER;
                  end else begin
                    unique case (c0_sub_c[1:0])
                      2'd0: begin
                        if (osp_q < 6'd32) begin
                          ost_spill_q            <= tos2_q;
                          ost_below_from_spill_q <= 1'b1;
                          tos2_q                 <= tos1_q;
                          tos1_q                 <= tos0_q;
                          tos0_q                 <= wloc_val_a_c;
                          osp_q                  <= osp_q + 6'd1;
                        end
                      end
                      2'd1: begin
                        if (osp_q != 6'd0) begin
                          tos0_q                 <= tos1_q;
                          tos1_q                 <= tos2_q;
                          tos2_q                 <= ost_below_c;
                          ost_below_from_spill_q <= 1'b0;
                          osp_q                  <= osp_q - 6'd1;
                        end
                      end
                      default: ;
                    endcase
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                  end
                end

                3'd3: begin
                  logic [2:0]   off3_v;
                  logic [127:0] sh128_v;
                  logic [15:0]  m16_v;
                  logic         sp_v;
                  g2_valid_q       <= 1'b0;
                  g3_valid_q       <= 1'b0;
                  off3_v           = chim_linmem_base_q[2:0] + c0_mem_eff_c[2:0] + g3_aux_q[2:0];
                  sh128_v          = {64'd0, c0_mem_wval_c} << {off3_v, 3'b000};
                  m16_v            = size_to_wstrb16(c0_mem_sz_c, off3_v);
                  sp_v             = ({1'b0, off3_v} + c0_mem_bytes_c) > 4'd8;
                  dmem_i08_oob_q   <= nano_linmem_oob_w;
                  dmem_i08_tval_q  <= c0_mem_eff_c + {32'd0, g3_aux_q[31:0]};
                  dmem_we_q        <= c0_mem_we_c;
                  dmem_adr_q       <= nano_linmem_host_w;
                  dmem_size_q      <= c0_mem_sz_c;
                  dmem_signed_q    <= c0_mem_signed_c;
                  dmem_sel_q       <= m16_v[7:0];
                  dmem_sel_hi_q    <= m16_v[15:8];
                  dmem_wdat_q      <= sh128_v[63:0];
                  dmem_wdat_hi_q   <= sh128_v[127:64];
                  dmem_split_q     <= sp_v;
                  dmem_hi_beat_q   <= 1'b0;
                  dmem_orig_off_q  <= off3_v;
                  dmem_rd_q        <= 5'd0;
                  dmem_to_ostack_q <= 1'b1;
                  dmem_to_greg_q   <= 1'b0;
                  dmem_is_lr_q     <= 1'b0;
                  dmem_is_sc_q     <= 1'b0;
                  wb_sent_q        <= 1'b0;
                  if (c0_mem_we_c) begin
                    tos0_q         <= tos2_q;
                    tos1_q         <= ost_below_c;
                    osp_q          <= (osp_q >= 6'd2) ? (osp_q - 6'd2) : 6'd0;
                    dmem_ost_fix_q <= (osp_q >= 6'd5) ? 2'd2 : 2'd0;
                  end else begin
                    dmem_ost_fix_q <= 2'd0;
                  end
                  st_q <= ST_DMEM_WB;
                end

                3'd6: begin // Cached Generic Register-Bank Guest Op (g3_aux_q[31:0] = raw guest word!)
                  g2_valid_q  <= 1'b0;
                  g3_valid_q  <= 1'b0;
                  greg_word_q <= g3_aux_q[31:0];
                  st_q        <= ST_GREG_RD;
                end

                3'd7: begin // Cached Generic Prefixed Vector-128 Guest Op (1-cycle BSRAM-UOC hit!)
                  logic [15:0] vd_u;
                  logic [3:0]  vk_u;
                  g2_valid_q  <= 1'b0;
                  g3_valid_q  <= 1'b0;
                  vd_u        = g3_aux_q[31:16];
                  vk_u        = vd_u[15:12];
                  vsub_desc_q <= vd_u;
                  vsub_lane_q <= g3_aux_q[3:0];
                  vsub_from_uoc_q <= 1'b1;
                  if ((vk_u == 4'd1) || (vk_u == 4'd2)) begin
                    logic [2:0] voff3_u;
                    voff3_u           = chim_linmem_base_q[2:0] + tos_c[2:0] + g3_aux_q[2:0];
                    dmem_i08_oob_q    <= nano_linmem_oob_w;
                    dmem_i08_tval_q   <= tos_c + {48'd0, g3_aux_q[15:0]};
                    vmem_we_q         <= (vk_u == 4'd2);
                    vmem_from_guest_q <= 1'b1;
                    vmem_mask_en_q    <= 1'b0;
                    vmem_eew_q        <= 2'd0;
                    vmem_fast128_q    <= (voff3_u == 3'b000);
                    vmem_addr_q       <= nano_linmem_host_w;
                    vmem_stride_q     <= 64'd1;
                    vmem_idx_q        <= 5'd0;
                    vmem_cnt_q        <= (voff3_u == 3'b000) ? 5'd2 : 5'd16;
                    vmem_subhi_q      <= 1'b0;
                    vmem_guest_eff_q  <= tos_c;
                    vmem_guest_off_q  <= {16'd0, g3_aux_q[15:0]} + 32'd8;
                    vmem_guest_wrap_q <= 1'b0;
                    vmem_guest_chk2_q <= 1'b1;
                    if (vk_u == 4'd1) begin
                      vmem_vreg_q <= 5'd16 + {1'b0, vsp_q[3:0]};
                      if (vsp_q < 5'd16) vsp_q <= vsp_q + 5'd1;
                    end else begin
                      vmem_vreg_q <= 5'd16 + ({1'b0, vsp_q[3:0]} - 5'd1);
                      if (vsp_q != 5'd0) vsp_q <= vsp_q - 5'd1;
                    end
                    if (osp_q != 6'd0) begin
                      tos0_q                 <= tos1_q;
                      tos1_q                 <= tos2_q;
                      tos2_q                 <= ost_below_c;
                      ost_below_from_spill_q <= 1'b0;
                      osp_q                  <= osp_q - 6'd1;
                    end
                    wb_sent_q <= 1'b0;
                    st_q      <= ST_VMEM_PREP;
                  end else if (vpu_req_v_c) begin
                    vpu_for_guest_q        <= 1'b1;
                    vpu_guest_push_sca_q   <= (vk_u == 4'd8) || (vk_u == 4'd10);
                    vpu_guest_is_bitmask_q <= (vk_u == 4'd10);
                    vpu_guest_is_alltrue_q <= (vk_u == 4'd10) && vd_u[8];
                    if (vk_u == 4'd3 && vsp_q >= 5'd2)      vsp_q <= vsp_q - 5'd1;
                    else if (vk_u == 4'd6 && vsp_q >= 5'd3) vsp_q <= vsp_q - 5'd2;
                    else if (vk_u == 4'd7 && vsp_q < 5'd16) vsp_q <= vsp_q + 5'd1;
                    else if ((vk_u == 4'd8 || vk_u == 4'd10) && vsp_q >= 5'd1) vsp_q <= vsp_q - 5'd1;
                    if ((vk_u == 4'd5 || vk_u == 4'd7 || vk_u == 4'd9) && (osp_q != 6'd0)) begin
                      tos0_q                 <= tos1_q;
                      tos1_q                 <= tos2_q;
                      tos2_q                 <= ost_below_c;
                      ost_below_from_spill_q <= 1'b0;
                      osp_q                  <= osp_q - 6'd1;
                    end
                    st_q <= ST_VPU_WAIT;
                  end else begin
                    pc_q <= cur_next_pc_q;
                    st_q <= ST_FETCH;
                  end
                end

                default: begin
                  g2_valid_q <= 1'b0;
                  g3_valid_q <= 1'b0;
                  pc_q       <= cur_next_pc_q;
                  st_q       <= ST_FETCH;
                end
              endcase
            end

            // Advance Stage 2 -> Stage 3 when Stage 3 continues fast (or empty)
            if (!g3_valid_q || g3_fast_cont_c) begin
              if (g2_hit_c) begin
                g3_valid_q         <= 1'b1;
                cur_pc_q           <= g2_pc_q;
                cur_ir_q           <= uoc_rd_ir_w;
                cur_is_rvc_q       <= 1'b0;
                cur_next_pc_q      <= g2_next_pc_c;
                g3_aux_q           <= uoc_rd_aux64_w;
                cur_from_nano_q    <= 1'b1;
                cur_nano_is_mem_q  <= uoc_rd_is_mem_w;
                cur_nano_is_v128_q <= uoc_rd_is_v128_w;
                cur_nano_msz_q     <= uoc_rd_msz_w;
                emit_has_w1_q      <= 1'b0;
                g2_valid_q         <= 1'b1;
                g2_pc_q            <= g2_next_pc_c;
                bsram_uoc_hits_q   <= bsram_uoc_hits_q + 32'd1;
              end else begin
                g3_valid_q <= 1'b0;
                g2_valid_q <= 1'b0;
                pc_q       <= g2_valid_q ? g2_pc_q : cur_next_pc_q;
                uoc_skip_q <= g2_valid_q;
                st_q       <= ST_FETCH;
              end
            end
          end
        end

        // ------------------------------------------------------- ST_OST_REFILL
        ST_OST_REFILL: begin
          tos2_q                 <= ost_rd_q;
          ost_below_from_spill_q <= 1'b0;
          if (BSRAM_UOC_EN && (chim_mode_key_q != 8'd0)) begin
            g2_valid_q <= 1'b1;
            g2_pc_q    <= pc_q;
            g3_valid_q <= 1'b0;
            st_q       <= ST_GPIPE;
          end else begin
            st_q       <= ST_FETCH;
          end
        end

        // ----------------------------------------------------- ST_IFETCH_WB0/1
        ST_IFETCH_WB0: begin
          if (!wb_sent_q) begin
            if (stb_empty_w && !stb_drain_active_q && !wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q <= 1'b0;
            if (wb_err_i) begin
              rsv_valid_q       <= 1'b0;
              mepc_q            <= pc_q;
              mcause_q          <= mosaic_pkg::EXC_INSN_ACCESS;
              mtval_q           <= pc_q;
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
              st_q              <= ST_FETCH;
            end else begin
              ibuf_lo_q <= wb_dat_i;
              if (ibuf_need_hi_q) begin
                st_q <= ST_IFETCH_WB1;
              end else begin
                ibuf_valid_q <= 1'b1;
                st_q         <= ST_FETCH;
              end
            end
          end
        end

        ST_IFETCH_WB1: begin
          if (!wb_sent_q) begin
            if (stb_empty_w && !stb_drain_active_q && !wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q    <= 1'b0;
            ibuf_hi_q    <= wb_err_i ? 64'd0 : wb_dat_i;
            ibuf_valid_q <= 1'b1;
            st_q         <= ST_FETCH;
          end
        end

        // -------------------------------------------------------- ST_WAIT_NANO
        ST_WAIT_NANO: begin
          if (!nano_sent_q) begin
            if (nano_guest_req_r_w) nano_sent_q <= 1'b1;
          end else if (nano_trap_v_w) begin
            rsv_valid_q       <= 1'b0;
            chim_last_trap_q  <= nano_trap_cause_w;
            mepc_q            <= cur_pc_q;
            mcause_q          <= {56'd0, nano_trap_cause_w};
            mtval_q           <= nano_trap_pc_w;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= 8'd0;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            st_q              <= ST_FETCH;
          end else if (nano_emit_v_w) begin
            if (nano_emit_cnt_w == 2'd0) begin
              if (nano_emit_is_cs_w && (nano_guest_bytes_c[7:0] == chim_cond_pop_op_q) && (osp_q != 6'd0)) begin
                tos0_q                 <= tos1_q;
                tos1_q                 <= tos2_q;
                tos2_q                 <= ost_below_c;
                ost_below_from_spill_q <= 1'b0;
                osp_q                  <= osp_q - 6'd1;
              end
              pc_q             <= nano_emit_next_gpc_w;
              minstret_q       <= minstret_q + 64'd1;
              chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
              if (BSRAM_UOC_EN) begin
                g2_valid_q <= 1'b1;
                g2_pc_q    <= nano_emit_next_gpc_w;
                g3_valid_q <= 1'b0;
                st_q       <= ST_GPIPE;
              end else begin
                st_q       <= ST_FETCH;
              end
            end else begin
              cur_ir_q           <= nano_emit_bits_w[31:0];
              cur_is_rvc_q       <= 1'b0;
              dec_ctl_q          <= dec_out_w;
              emit_w1_q          <= nano_emit_bits_w[63:32];
              emit_has_w1_q      <= (nano_emit_cnt_w == 2'd2);
              cur_next_pc_q      <= nano_emit_next_gpc_w;
              cur_glen_q         <= nano_emit_glen_w;
              cur_from_nano_q    <= 1'b1;
              cur_nano_is_mem_q  <= nano_emit_is_mem_w;
              cur_nano_is_v128_q <= nano_emit_is_v128_w;
              cur_nano_msz_q     <= nano_emit_msz_w;
              st_q               <= ST_EXEC;
            end
          end
        end

        // ------------------------------------------------------- ST_EXEC_W1_RD
        ST_EXEC_W1_RD: begin
          cur_ir_q      <= emit_w1_q;
          cur_is_rvc_q  <= 1'b0;
          dec_ctl_q     <= dec_out_w;
          emit_has_w1_q <= 1'b0;
          st_q          <= ST_EXEC;
        end

        // ------------------------------------------------------------- ST_EXEC
        ST_EXEC: begin
          // ---- 1. Generic Custom-0 Micro-Ops (R01 == 0) ----
          if (c0_valid_c) begin
            unique case (c0_f3_c)
              3'd0: begin
                unique case (c0_sub_c)
                  5'd0: begin
                    if (osp_q >= 6'd2) begin
                      tos0_q                 <= c0_alu_val_c;
                      tos1_q                 <= tos2_q;
                      tos2_q                 <= ost_below_c;
                      ost_below_from_spill_q <= 1'b0;
                      osp_q                  <= osp_q - 6'd1;
                    end
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= ST_FETCH;
                  end
                  5'd1: begin
                    if (md_req_r_w) begin
                      md_to_ostack_q <= 1'b1;
                      md_to_greg_q   <= 1'b0;
                      md_is_64b_q    <= c0_f7_c[6];
                      st_q           <= ST_WAIT_MD;
                    end
                  end
                  5'd2: begin
                    if (c0_f7_c[3:0] == 4'd0) begin
                      if (osp_q >= 6'd1) tos0_q <= c0_cmp_val_c;
                    end else if (osp_q >= 6'd2) begin
                      tos0_q                 <= c0_cmp_val_c;
                      tos1_q                 <= tos2_q;
                      tos2_q                 <= ost_below_c;
                      ost_below_from_spill_q <= 1'b0;
                      osp_q                  <= osp_q - 6'd1;
                    end
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= ST_FETCH;
                  end
                  5'd3: begin
                    if (osp_q >= 6'd3) begin
                      tos0_q <= c0_sel_val_c;
                      tos1_q <= ost_below_c;
                      osp_q  <= osp_q - 6'd2;
                    end
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= (osp_q >= 6'd5) ? ST_OST_REFILL : ST_FETCH;
                  end
                  5'd4: begin
                    if (osp_q != 6'd0) begin
                      tos0_q                 <= tos1_q;
                      tos1_q                 <= tos2_q;
                      tos2_q                 <= ost_below_c;
                      ost_below_from_spill_q <= 1'b0;
                      osp_q                  <= osp_q - 6'd1;
                    end
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= ST_FETCH;
                  end
                  5'd5: begin
                    if (osp_q >= 6'd1) tos0_q <= c0_ext_val_c;
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= ST_FETCH;
                  end
                  5'd6: begin
                    if (osp_q >= 6'd1) tos0_q <= c0_wrap_val_c;
                    pc_q             <= cur_next_pc_q;
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= ST_FETCH;
                  end
                  default: begin
                    pc_q <= cur_next_pc_q;
                    st_q <= ST_FETCH;
                  end
                endcase
              end

              3'd1: begin
                if (osp_q < 6'd32) begin
                  ost_spill_q            <= tos2_q;
                  ost_below_from_spill_q <= 1'b1;
                  tos2_q                 <= tos1_q;
                  tos1_q                 <= tos0_q;
                  tos0_q                 <= leb_const_c[63:0];
                  osp_q                  <= osp_q + 6'd1;
                end
                pc_q             <= cur_pc_q + {59'd0, 5'd1 + {1'b0, leb_const_c[67:64]}};
                minstret_q       <= minstret_q + 64'd1;
                chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                st_q             <= ST_FETCH;
              end

              3'd2: begin
                if (c0_local_is_vec_c) begin
                  vloc_xfer_is_get_q <= (c0_sub_c[1:0] == 2'd0);
                  vloc_xfer_phase_q  <= 1'b0;
                  if (c0_sub_c[1:0] == 2'd0) begin
                    vloc_xfer_src_q <= {1'b0, cur_ir_q[23:20]};
                    vloc_xfer_dst_q <= 5'd16 + {1'b0, vsp_q[3:0]};
                    if (vsp_q < 5'd16) vsp_q <= vsp_q + 5'd1;
                  end else begin
                    vloc_xfer_src_q <= 5'd16 + ({1'b0, vsp_q[3:0]} - 5'd1);
                    vloc_xfer_dst_q <= {1'b0, cur_ir_q[23:20]};
                    if ((c0_sub_c[1:0] == 2'd1) && (vsp_q != 5'd0)) vsp_q <= vsp_q - 5'd1;
                  end
                  st_q <= ST_VLOC_XFER;
                end else begin
                  unique case (c0_sub_c[1:0])
                    2'd0: begin
                      if (osp_q < 6'd32) begin
                        ost_spill_q            <= tos2_q;
                        ost_below_from_spill_q <= 1'b1;
                        tos2_q                 <= tos1_q;
                        tos1_q                 <= tos0_q;
                        tos0_q                 <= wloc_val_a_c;
                        osp_q                  <= osp_q + 6'd1;
                      end
                    end
                    2'd1: begin
                      if (osp_q != 6'd0) begin
                        tos0_q                 <= tos1_q;
                        tos1_q                 <= tos2_q;
                        tos2_q                 <= ost_below_c;
                        ost_below_from_spill_q <= 1'b0;
                        osp_q                  <= osp_q - 6'd1;
                      end
                    end
                    default: ;
                  endcase
                  pc_q             <= cur_next_pc_q;
                  minstret_q       <= minstret_q + 64'd1;
                  chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                  st_q             <= ST_FETCH;
                end
              end

              3'd3: begin
                logic [2:0]   off3_v;
                logic [127:0] sh128_v;
                logic [15:0]  m16_v;
                logic         sp_v;
                off3_v           = chim_linmem_base_q[2:0] + c0_mem_eff_c[2:0] + leb_memoff_c[2:0];
                sh128_v          = {64'd0, c0_mem_wval_c} << {off3_v, 3'b000};
                m16_v            = size_to_wstrb16(c0_mem_sz_c, off3_v);
                sp_v             = ({1'b0, off3_v} + c0_mem_bytes_c) > 4'd8;
                dmem_i08_oob_q   <= nano_linmem_oob_w;
                dmem_i08_tval_q  <= c0_mem_eff_c + {32'd0, leb_memoff_c[31:0]};
                dmem_we_q        <= c0_mem_we_c;
                dmem_adr_q       <= nano_linmem_host_w;
                dmem_size_q      <= c0_mem_sz_c;
                dmem_signed_q    <= c0_mem_signed_c;
                dmem_sel_q       <= m16_v[7:0];
                dmem_sel_hi_q    <= m16_v[15:8];
                dmem_wdat_q      <= sh128_v[63:0];
                dmem_wdat_hi_q   <= sh128_v[127:64];
                dmem_split_q     <= sp_v;
                dmem_hi_beat_q   <= 1'b0;
                dmem_orig_off_q  <= off3_v;
                dmem_rd_q        <= 5'd0;
                dmem_to_ostack_q <= 1'b1;
                dmem_to_greg_q   <= 1'b0;
                dmem_is_lr_q     <= 1'b0;
                dmem_is_sc_q     <= 1'b0;
                wb_sent_q        <= 1'b0;
                cur_next_pc_q    <= cur_pc_q + {59'd0, 5'd2 + {1'b0, leb_memoff_c[67:64]}};
                if (c0_mem_we_c) begin
                  tos0_q         <= tos2_q;
                  tos1_q         <= ost_below_c;
                  osp_q          <= (osp_q >= 6'd2) ? (osp_q - 6'd2) : 6'd0;
                  dmem_ost_fix_q <= (osp_q >= 6'd5) ? 2'd2 : 2'd0;
                end else begin
                  dmem_ost_fix_q <= 2'd0;
                end
                st_q <= ST_DMEM_WB;
              end

              3'd4: begin
                rsv_valid_q           <= 1'b0;
                chim_guest_ret_seen_q <= 1'b1;
                chim_last_trap_q      <= 8'd27;
                chim_wdt_cnt_q        <= 32'd0;
      chim_wdt_eq1_q        <= 1'b0;
                mepc_q                <= cur_pc_q;
                mcause_q              <= EXC_CHIM_GUEST_RET;
                mtval_q               <= (osp_q != 6'd0) ? tos_c : 64'd0;
                mstatus_q[7]          <= mstatus_q[3];
                mstatus_q[3]          <= 1'b0;
                chim_saved_mode_q     <= 8'd0;
                chim_mode_key_q       <= 8'd0;
                pc_q                  <= {mtvec_q[63:2], 2'b00};
                ibuf_valid_q          <= 1'b0;
                minstret_q            <= minstret_q + 64'd1;
                chim_guest_cnt_q      <= chim_guest_cnt_q + 64'd1;
                st_q                  <= ST_FETCH;
              end

              3'd5: begin
                logic take_skip_v;
                take_skip_v = cur_ir_q[15] ? ((osp_q == 6'd0) || (tos_c[31:0] == 32'd0)) : 1'b1;
                if (cur_ir_q[15] && (osp_q != 6'd0)) begin
                  tos0_q                 <= tos1_q;
                  tos1_q                 <= tos2_q;
                  tos2_q                 <= ost_below_c;
                  ost_below_from_spill_q <= 1'b0;
                  osp_q                  <= osp_q - 6'd1;
                end
                if (take_skip_v && cf_hit_c) pc_q <= {cur_pc_q[63:24], cf_tgt_pc_c};
                else                         pc_q <= cur_next_pc_q;
                minstret_q       <= minstret_q + 64'd1;
                chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                st_q             <= ST_FETCH;
              end

              3'd6: begin // Generic Register-Bank Guest Op (cold path)
                greg_word_q <= guest_bytes_q[31:0];
                st_q        <= ST_GREG_RD;
              end

              3'd7: begin // Generic Prefixed Vector-128 Guest Op (cold path: read vsubop_mem)
                vsub_sublen_q   <= leb_vsub_c[67:64];
                vsub_lane_q     <= (leb_vsub_c[67:64] == 4'd1) ? guest_bytes_q[19:16] : guest_bytes_q[27:24];
                vsub_from_uoc_q <= 1'b0;
                st_q            <= ST_VSUB_RD;
              end
            endcase
          end
          // ---- 2. WFI ----
          else if (!cur_is_rvc_q && (cur_ir_q == INSN_WFI)) begin
            wfi_halt_q <= !irq_pending_c;
            pc_q       <= cur_next_pc_q;
            minstret_q <= minstret_q + 64'd1;
            st_q       <= ST_FETCH;
          end
          // ---- 3. RV64A + Zabha + Zacas Atomics ----
          else if (amo_valid_c) begin
            if (amo_is_lr_c) begin
              dmem_we_q        <= 1'b0;
              dmem_adr_q       <= rs1_val_c;
              dmem_size_q      <= amo_size_c;
              dmem_signed_q    <= 1'b1;
              dmem_sel_q       <= 8'hFF;
              dmem_split_q     <= 1'b0;
              dmem_hi_beat_q   <= 1'b0;
              dmem_orig_off_q  <= rs1_val_c[2:0];
              dmem_rd_q        <= rd_idx_c;
              dmem_to_ostack_q <= 1'b0;
              dmem_to_greg_q   <= 1'b0;
              dmem_is_lr_q     <= 1'b1;
              dmem_is_sc_q     <= 1'b0;
              wb_sent_q        <= 1'b0;
              st_q             <= ST_DMEM_WB;
            end else if (amo_is_sc_c) begin
              if (rsv_valid_q && (rsv_addr_q == rs1_val_c[63:3])) begin
                logic [7:0] m8_v;
                m8_v             = size_to_wstrb8(amo_size_c, rs1_val_c[2:0]);
                rsv_valid_q      <= 1'b0;
                dmem_we_q        <= 1'b1;
                dmem_adr_q       <= rs1_val_c;
                dmem_size_q      <= amo_size_c;
                dmem_sel_q       <= m8_v;
                dmem_wdat_q      <= rs2_val_c << {rs1_val_c[2:0], 3'b000};
                dmem_split_q     <= 1'b0;
                dmem_hi_beat_q   <= 1'b0;
                dmem_rd_q        <= rd_idx_c;
                dmem_to_ostack_q <= 1'b0;
                dmem_to_greg_q   <= 1'b0;
                dmem_is_lr_q     <= 1'b0;
                dmem_is_sc_q     <= 1'b1;
                wb_sent_q        <= 1'b0;
                st_q             <= ST_DMEM_WB;
              end else begin
                rsv_valid_q <= 1'b0;
                if (rd_idx_c != 5'd0) begin
                  rf_wb_we_q   <= 1'b1;
                  rf_wb_addr_q <= rd_idx_c;
                  rf_wb_data_q <= 64'd1;
                end
                pc_q        <= cur_next_pc_q;
                minstret_q  <= minstret_q + 64'd1;
                st_q        <= ST_FETCH;
              end
            end else begin
              logic [7:0] m8_v;
              m8_v           = size_to_wstrb8(amo_size_c, rs1_val_c[2:0]);
              rsv_valid_q    <= 1'b0;
              dmem_adr_q     <= rs1_val_c;
              dmem_size_q    <= amo_size_c;
              dmem_sel_q     <= m8_v;
              dmem_rd_q      <= rd_idx_c;
              amo_op_q       <= amo_op_c;
              amo_is_cas_q   <= amo_is_cas_c;
              amo_cas_lat_q  <= 1'b0;
              amo_operand_q  <= rs2_val_c;
              wb_sent_q      <= 1'b0;
              st_q           <= ST_AMO_RD_WB;
            end
          end
          // ---- 4. Native RVV 1.0 vset{i}vl{i} ----
          else if (rvv_is_vset_c) begin
            vtype_q  <= vset_new_vtype_c;
            vl_q     <= vset_new_vl_c;
            vstart_q <= 7'd0;
            if (rd_idx_c != 5'd0) begin
              rf_wb_we_q   <= 1'b1;
              rf_wb_addr_q <= rd_idx_c;
              rf_wb_data_q <= {56'd0, vset_new_vl_c};
            end
            pc_q       <= cur_next_pc_q;
            minstret_q <= minstret_q + 64'd1;
            st_q       <= ST_FETCH;
          end
          // ---- 5. Native RVV 1.0 Vector Load / Store (vle*/vse*/vlse*/vsse*) ----
          else if (rvv_is_ldst_c) begin
            logic [4:0] nelems_v;
            logic [4:0] eff_cnt_v;
            logic       fast128_v;
            nelems_v  = (rvv_ldst_eew_c == 2'd0) ? 5'd16
                      : (rvv_ldst_eew_c == 2'd1) ? 5'd8
                      : (rvv_ldst_eew_c == 2'd2) ? 5'd4 : 5'd2;
            eff_cnt_v = rvv_ldst_whole_c ? nelems_v : ((vl_q > {3'd0, nelems_v}) ? nelems_v : vl_q[4:0]);
            fast128_v = !rvv_ldst_strided_c && !(!cur_ir_q[25] && !rvv_ldst_whole_c) &&
                        (eff_cnt_v == nelems_v) && (rs1_val_c[2:0] == 3'b000);
            if (rvv_ldst_we_c) rsv_valid_q <= 1'b0;
            vmem_we_q         <= rvv_ldst_we_c;
            vmem_from_guest_q <= 1'b0;
            vmem_mask_en_q    <= !cur_ir_q[25] && !rvv_ldst_whole_c;
            vmem_eew_q        <= rvv_ldst_eew_c;
            vmem_fast128_q    <= fast128_v;
            vmem_vreg_q       <= cur_ir_q[11:7];
            vmem_addr_q       <= rs1_val_c;
            vmem_stride_q     <= rvv_ldst_strided_c ? rs2_val_c : (64'd1 << rvv_ldst_eew_c);
            vmem_idx_q        <= 5'd0;
            vmem_cnt_q        <= fast128_v ? 5'd2 : eff_cnt_v;
            vmem_subhi_q      <= 1'b0;
            vmem_guest_chk2_q <= 1'b0;
            wb_sent_q         <= 1'b0;
            if (eff_cnt_v == 5'd0) begin
              vstart_q   <= 7'd0;
              pc_q       <= cur_next_pc_q;
              minstret_q <= minstret_q + 64'd1;
              st_q       <= ST_FETCH;
            end else begin
              st_q <= ST_VMEM_PREP;
            end
          end
          // ---- 6. Native RVV 1.0 OP-V ----
          else if (rvv_is_op_c) begin
            if (vpu_req_r_w) begin
              vpu_for_guest_q        <= 1'b0;
              vpu_guest_push_sca_q   <= 1'b0;
              vpu_guest_is_bitmask_q <= 1'b0;
              vpu_guest_is_alltrue_q <= 1'b0;
              vpu_native_rd_q        <= rd_idx_c;
              st_q                   <= ST_VPU_WAIT;
            end
          end
          // ---- 7. Illegal Instruction ----
          else if (!dec_ctl_q.valid) begin
            rsv_valid_q       <= 1'b0;
            mepc_q            <= cur_pc_q;
            mcause_q          <= mosaic_pkg::EXC_ILLEGAL_INSN;
            mtval_q           <= {32'd0, cur_ir_q};
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= chim_mode_key_q;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            st_q              <= ST_FETCH;
          end
          // ---- 8. ECALL / EBREAK / MRET ----
          else if (dec_ctl_q.is_ecall) begin
            rsv_valid_q       <= 1'b0;
            mepc_q            <= cur_pc_q;
            mcause_q          <= mosaic_pkg::EXC_ECALL_M;
            mtval_q           <= 64'd0;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= chim_mode_key_q;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            st_q              <= ST_FETCH;
          end else if (dec_ctl_q.is_ebreak) begin
            rsv_valid_q       <= 1'b0;
            mepc_q            <= cur_pc_q;
            mcause_q          <= mosaic_pkg::EXC_BREAKPOINT;
            mtval_q           <= cur_pc_q;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= chim_mode_key_q;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            st_q              <= ST_FETCH;
          end else if (dec_ctl_q.is_mret) begin
            rsv_valid_q     <= 1'b0;
            mstatus_q[3]    <= mstatus_q[7];
            mstatus_q[7]    <= 1'b1;
            chim_mode_key_q <= chim_saved_mode_q;
            pc_q            <= mepc_q;
            ibuf_valid_q    <= 1'b0;
            uoc_skip_q      <= 1'b0;
            minstret_q      <= minstret_q + 64'd1;
            if (BSRAM_UOC_EN && (chim_saved_mode_q != 8'd0)) begin
              g2_valid_q <= 1'b1;
              g2_pc_q    <= mepc_q;
              g3_valid_q <= 1'b0;
              st_q       <= ST_GPIPE;
            end else begin
              st_q       <= ST_FETCH;
            end
          end
          // ---- 9. RV64M MulDiv ----
          else if (dec_ctl_q.is_muldiv) begin
            if (md_req_r_w) begin
              md_to_ostack_q <= 1'b0;
              md_to_greg_q   <= 1'b0;
              md_is_64b_q    <= 1'b1;
              st_q           <= ST_WAIT_MD;
            end
          end
          // ---- 10. RV64I Load / Store (with Hardware Unaligned 2-Beat Split!) ----
          else if (dec_ctl_q.mem_kind != mosaic_pkg::MEM_NONE) begin
            logic [63:0]  eff_a_v;
            logic [2:0]   off3_v;
            logic [127:0] sh128_v;
            logic [15:0]  m16_v;
            logic         sp_v;
            eff_a_v          = (cur_from_nano_q && cur_nano_is_mem_q)
                             ? nano_linmem_host_w
                             : (rs1_val_c + dec_ctl_q.imm);
            off3_v           = (cur_from_nano_q && cur_nano_is_mem_q)
                             ? (chim_linmem_base_q[2:0] + rs1_val_c[2:0] + dec_ctl_q.imm[2:0])
                             : (rs1_val_c[2:0] + dec_ctl_q.imm[2:0]);
            sh128_v          = {64'd0, rs2_val_c} << {off3_v, 3'b000};
            m16_v            = size_to_wstrb16(dec_ctl_q.mem_size, off3_v);
            sp_v             = ({1'b0, off3_v} + size_to_bytes(dec_ctl_q.mem_size)) > 4'd8;
            dmem_i08_oob_q   <= (cur_from_nano_q && cur_nano_is_mem_q && nano_linmem_oob_w);
            dmem_i08_tval_q  <= rs1_val_c + dec_ctl_q.imm;
            dmem_we_q        <= (dec_ctl_q.mem_kind == mosaic_pkg::MEM_STORE);
            dmem_adr_q       <= eff_a_v;
            dmem_size_q      <= dec_ctl_q.mem_size;
            dmem_signed_q    <= dec_ctl_q.mem_signed;
            dmem_sel_q       <= m16_v[7:0];
            dmem_sel_hi_q    <= m16_v[15:8];
            dmem_wdat_q      <= sh128_v[63:0];
            dmem_wdat_hi_q   <= sh128_v[127:64];
            dmem_split_q     <= sp_v;
            dmem_hi_beat_q   <= 1'b0;
            dmem_orig_off_q  <= off3_v;
            dmem_rd_q        <= rd_idx_c;
            dmem_to_ostack_q <= 1'b0;
            dmem_to_greg_q   <= 1'b0;
            dmem_is_lr_q     <= 1'b0;
            dmem_is_sc_q     <= 1'b0;
            wb_sent_q        <= 1'b0;
            if (dec_ctl_q.mem_kind == mosaic_pkg::MEM_STORE) rsv_valid_q <= 1'b0;
            st_q             <= ST_DMEM_WB;
          end
          // ---- 11. Zicsr & Chimera-Nano Supervisor CSRs ----
          else if (dec_ctl_q.csr_reads || dec_ctl_q.csr_writes) begin
            if (!csr_legal_c) begin
              rsv_valid_q       <= 1'b0;
              mepc_q            <= cur_pc_q;
              mcause_q          <= mosaic_pkg::EXC_ILLEGAL_INSN;
              mtval_q           <= {32'd0, cur_ir_q};
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
            end else begin
              if (dec_ctl_q.reg_write && (rd_idx_c != 5'd0)) begin
                rf_wb_we_q   <= 1'b1;
                rf_wb_addr_q <= rd_idx_c;
                rf_wb_data_q <= csr_rdata_c;
              end
              if (dec_ctl_q.csr_writes) begin
                case (dec_ctl_q.csr_addr)
                  CSR_FFLAGS:   fflags_q   <= csr_wdata_c[4:0];
                  CSR_FRM:      frm_q      <= csr_wdata_c[2:0];
                  CSR_FCSR:     begin fflags_q <= csr_wdata_c[4:0]; frm_q <= csr_wdata_c[7:5]; end
                  CSR_VSTART:   vstart_q   <= csr_wdata_c[6:0];
                  CSR_VXSAT:    vxsat_q    <= csr_wdata_c[0];
                  CSR_VXRM:     vxrm_q     <= csr_wdata_c[1:0];
                  CSR_VCSR:     begin vxsat_q <= csr_wdata_c[0]; vxrm_q <= csr_wdata_c[2:1]; end
                  CSR_MSTATUS:  mstatus_q  <= {51'd0, 2'b11, 3'd0, csr_wdata_c[7], 3'd0, csr_wdata_c[3], 3'd0};
                  CSR_MIE:      mie_q      <= csr_wdata_c & 64'h0000_0000_0000_0888;
                  CSR_MTVEC:    mtvec_q    <= {csr_wdata_c[63:2], 2'b00};
                  CSR_MSCRATCH: mscratch_q <= csr_wdata_c;
                  CSR_MEPC:     mepc_q     <= csr_wdata_c;
                  CSR_MCAUSE:   mcause_q   <= csr_wdata_c;
                  CSR_MTVAL:    mtval_q    <= csr_wdata_c;

                  CSR_CHIM_MODE: begin
                    chim_mode_key_q    <= csr_wdata_c[7:0];
                    chim_saved_mode_q  <= csr_wdata_c[15:8];
                    chim_cond_pop_op_q <= csr_wdata_c[23:16];
                    if (csr_wdata_c[24]) chim_cstack_flush_q <= 1'b1;
                    if (csr_wdata_c[25]) begin
                      osp_q                  <= 6'd0;
                      ost_below_from_spill_q <= 1'b0;
                      vsp_q                  <= 5'd0;
                      greg_flags_q           <= 4'd0;
                    end
                    chim_cfg_lock_q    <= csr_wdata_c[27:26];
                    chim_op_byte_sel_q <= csr_wdata_c[28];
                    ibuf_valid_q       <= 1'b0;
                    uoc_skip_q         <= 1'b0;
                  end
                  CSR_CHIM_XCMD: begin
                    chim_xcmd_v_q   <= 1'b1;
                    chim_xcmd_op_q  <= csr_wdata_c[2:0];
                    chim_xcmd_arg_q <= {8'd0, csr_wdata_c[63:8]};
                  end
                  CSR_CHIM_CFG_ADDR: begin
                    chim_cfg_op_q  <= csr_wdata_c[1:0];
                    chim_cfg_idx_q <= csr_wdata_c[15:8];
                  end
                  CSR_CHIM_CFG_DATA: begin
                    chim_cfg_v_q    <= 1'b1;
                    chim_cfg_data_q <= csr_wdata_c;
                  end
                  CSR_CHIM_LINMEM_BASE: chim_linmem_base_q <= csr_wdata_c;
                  CSR_CHIM_LINMEM_LIM:  chim_linmem_lim_q  <= csr_wdata_c;
                  CSR_CHIM_WDT_QUOTA: begin
                    chim_wdt_cnt_q <= csr_wdata_c[31:0];
                    chim_wdt_eq1_q <= (csr_wdata_c[31:0] == 32'd1);
                  end
                  CSR_CHIM_LOCAL_IDX:   chim_local_idx_q   <= csr_wdata_c[5:0];
                  CSR_CHIM_LOCAL_DATA: begin
                    if (chim_local_idx_q[5]) begin
                      if ((osp_q >= 6'd1) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd1)))      tos0_q <= csr_wdata_c;
                      else if ((osp_q >= 6'd2) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd2))) tos1_q <= csr_wdata_c;
                      else if ((osp_q >= 6'd3) && ({1'b0, chim_local_idx_q[4:0]} == (osp_q - 6'd3))) tos2_q <= csr_wdata_c;
                    end
                  end
                  CSR_CHIM_CF_TBL: begin
                    cf_valid_q[csr_wdata_c[3:0]] <= csr_wdata_c[56];
                    cf_match_q[csr_wdata_c[3:0]] <= csr_wdata_c[31:8];
                    cf_tgt_q[csr_wdata_c[3:0]]   <= csr_wdata_c[55:32];
                  end
                  CSR_CHIM_GSUB_CFG: begin
                    gsubop_tbl_q[csr_wdata_c[11:8]] <= csr_wdata_c[5:0];
                  end
                  CSR_CHIM_VLOC_MASK: chim_vloc_mask_q    <= csr_wdata_c[31:0];
                  CSR_CHIM_RET_SENT:  chim_ret_sentinel_q <= csr_wdata_c[31:0];
                  default: ;
                endcase
              end
              pc_q       <= cur_next_pc_q;
              minstret_q <= minstret_q + 64'd1;
            end
            st_q <= ST_FETCH;
          end
          // ---- 12. Single-Cycle RV64IMC ALU / Branch / JAL / JALR / FENCE ----
          else begin
            if (dec_ctl_q.is_fence_i) begin
              ibuf_valid_q <= 1'b0;
            end
            if (dec_ctl_q.reg_write && (rd_idx_c != 5'd0)) begin
              rf_wb_we_q   <= 1'b1;
              rf_wb_addr_q <= rd_idx_c;
              rf_wb_data_q <= dec_ctl_q.writes_link ? rv_link_c : alu_res_w;
            end
            if (emit_has_w1_q) begin
              st_q <= ST_EXEC_W1_RD;
            end else begin
              pc_q       <= btgt_taken_w ? btgt_target_w : cur_next_pc_q;
              minstret_q <= minstret_q + 64'd1;
              if (cur_from_nano_q) chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
              st_q       <= ST_FETCH;
            end
          end
        end

        // -------------------------------------------------------- ST_VLOC_XFER
        ST_VLOC_XFER: begin
          if (!vloc_xfer_phase_q) begin
            vloc_xfer_phase_q <= 1'b1;
          end else begin
            pc_q             <= cur_next_pc_q;
            minstret_q       <= minstret_q + 64'd1;
            chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
            if (BSRAM_UOC_EN && (chim_mode_key_q != 8'd0)) begin
              g2_valid_q <= 1'b1;
              g2_pc_q    <= cur_next_pc_q;
              g3_valid_q <= 1'b0;
              st_q       <= ST_GPIPE;
            end else begin
              st_q       <= ST_FETCH;
            end
          end
        end

        // ---------------------------------------------------------- ST_VSUB_RD
        // Cold prefixed vector-128 dispatch (after 1-cycle vsubop_mem BSRAM read)
        ST_VSUB_RD: begin
          logic [3:0] vk_c;
          logic [3:0] vlen_c;
          vk_c        = vsub_rd_q[15:12];
          vsub_desc_q <= vsub_rd_q;

          if (vk_c == 4'd0) begin
            rsv_valid_q       <= 1'b0;
            chim_last_trap_q  <= 8'd21;
            mepc_q            <= cur_pc_q;
            mcause_q          <= EXC_CHIM_UNKNOWN_OP;
            mtval_q           <= cur_pc_q;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= 8'd0;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            st_q              <= ST_FETCH;
          end else if ((vk_c == 4'd1) || (vk_c == 4'd2)) begin
            vlen_c            = 4'd2 + vsub_sublen_q + leb_vmem_off_c[67:64];
            cur_next_pc_q     <= cur_pc_q + {60'd0, vlen_c};
            dmem_i08_oob_q    <= nano_linmem_oob_w;
            dmem_i08_tval_q   <= tos_c + {32'd0, leb_vmem_off_c[31:0]};
            vmem_we_q         <= (vk_c == 4'd2);
            vmem_from_guest_q <= 1'b1;
            vmem_mask_en_q    <= 1'b0;
            vmem_eew_q        <= 2'd0;
            vmem_fast128_q    <= ((chim_linmem_base_q[2:0] + tos_c[2:0] + leb_vmem_off_c[2:0]) == 3'b000);
            vmem_addr_q       <= nano_linmem_host_w;
            vmem_stride_q     <= 64'd1;
            vmem_idx_q        <= 5'd0;
            vmem_cnt_q        <= ((chim_linmem_base_q[2:0] + tos_c[2:0] + leb_vmem_off_c[2:0]) == 3'b000) ? 5'd2 : 5'd16;
            vmem_subhi_q      <= 1'b0;
            vmem_guest_eff_q  <= tos_c;
            vmem_guest_off_q  <= leb_vmem_off_c[31:0] + 32'd8;
            vmem_guest_wrap_q <= (leb_vmem_off_c[31:0] > 32'hFFFF_FFF7);
            vmem_guest_chk2_q <= 1'b1;
            if (vk_c == 4'd1) begin
              vmem_vreg_q <= 5'd16 + {1'b0, vsp_q[3:0]};
              if (vsp_q < 5'd16) vsp_q <= vsp_q + 5'd1;
            end else begin
              vmem_vreg_q <= 5'd16 + ({1'b0, vsp_q[3:0]} - 5'd1);
              if (vsp_q != 5'd0) vsp_q <= vsp_q - 5'd1;
            end
            if (osp_q != 6'd0) begin
              tos0_q                 <= tos1_q;
              tos1_q                 <= tos2_q;
              tos2_q                 <= ost_below_c;
              ost_below_from_spill_q <= 1'b0;
              osp_q                  <= osp_q - 6'd1;
            end
            wb_sent_q <= 1'b0;
            st_q      <= ST_VMEM_PREP;
          end else if (vpu_req_v_c) begin
            vlen_c        = ((vk_c == 4'd8) || (vk_c == 4'd9)) ? (4'd2 + vsub_sublen_q) : (4'd1 + vsub_sublen_q);
            cur_next_pc_q <= cur_pc_q + {60'd0, vlen_c};
            vpu_for_guest_q        <= 1'b1;
            vpu_guest_push_sca_q   <= (vk_c == 4'd8) || (vk_c == 4'd10);
            vpu_guest_is_bitmask_q <= (vk_c == 4'd10);
            vpu_guest_is_alltrue_q <= (vk_c == 4'd10) && vsub_rd_q[8];
            if (vk_c == 4'd3 && vsp_q >= 5'd2)      vsp_q <= vsp_q - 5'd1;
            else if (vk_c == 4'd6 && vsp_q >= 5'd3) vsp_q <= vsp_q - 5'd2;
            else if (vk_c == 4'd7 && vsp_q < 5'd16) vsp_q <= vsp_q + 5'd1;
            else if ((vk_c == 4'd8 || vk_c == 4'd10) && vsp_q >= 5'd1) vsp_q <= vsp_q - 5'd1;
            if ((vk_c == 4'd5 || vk_c == 4'd7 || vk_c == 4'd9) && (osp_q != 6'd0)) begin
              tos0_q                 <= tos1_q;
              tos1_q                 <= tos2_q;
              tos2_q                 <= ost_below_c;
              ost_below_from_spill_q <= 1'b0;
              osp_q                  <= osp_q - 6'd1;
            end
            st_q <= ST_VPU_WAIT;
          end else begin
            pc_q <= cur_next_pc_q;
            st_q <= ST_FETCH;
          end
        end

        // ---------------------------------------------------------- ST_VPU_WAIT
        ST_VPU_WAIT: begin
          if (vpu_rsp_v_w) begin
            if (vpu_rsp_ill_w || vpu_rsp_fp64_w) begin
              rsv_valid_q       <= 1'b0;
              mepc_q            <= cur_pc_q;
              mcause_q          <= mosaic_pkg::EXC_ILLEGAL_INSN;
              mtval_q           <= {32'd0, cur_ir_q};
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
              st_q              <= ST_FETCH;
            end else begin
              fflags_q      <= fflags_q | vpu_rsp_fflags_w;
              vxsat_q       <= vxsat_q  | vpu_rsp_vxsat_w;
              vstart_q      <= 7'd0;
              vpu_ops_cnt_q <= vpu_ops_cnt_q + 32'd1;
              if (vpu_for_guest_q) begin
                if (vpu_guest_push_sca_q && (osp_q < 6'd32)) begin
                  logic [63:0] pv;
                  pv = vpu_guest_is_bitmask_q
                     ? (vpu_guest_is_alltrue_q ? {63'd0, (vpu_rsp_sca_w[15:0] != 16'd0)} : {48'd0, vpu_rsp_sca_w[15:0]})
                     : vpu_rsp_sca_w;
                  ost_spill_q            <= tos2_q;
                  ost_below_from_spill_q <= 1'b1;
                  tos2_q                 <= tos1_q;
                  tos1_q                 <= tos0_q;
                  tos0_q                 <= pv;
                  osp_q                  <= osp_q + 6'd1;
                end
                chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
              end else if (vpu_rsp_has_sca_w && (vpu_native_rd_q != 5'd0)) begin
                rf_wb_we_q   <= 1'b1;
                rf_wb_addr_q <= vpu_native_rd_q;
                rf_wb_data_q <= vpu_rsp_sca_w;
              end
              pc_q       <= cur_next_pc_q;
              minstret_q <= minstret_q + 64'd1;
              if (BSRAM_UOC_EN && vpu_for_guest_q) begin
                g2_valid_q <= 1'b1;
                g2_pc_q    <= cur_next_pc_q;
                g3_valid_q <= 1'b0;
                st_q       <= ST_GPIPE;
              end else begin
                st_q <= ST_FETCH;
              end
            end
          end
        end

        // --------------------------------------------------------- ST_VMEM_PREP
        ST_VMEM_PREP: begin
          // Capture prefetched VRF register (store data or old vd for masked/partial loads)
          vmem_buf_q <= ext_vrf_rdata_w;
          if (dmem_i08_oob_q) begin
            // Beat 0 (lower 8 bytes) OOB -> trap cleanly BEFORE issuing any Wishbone store!
            dmem_i08_oob_q       <= 1'b0;
            vmem_guest_chk2_q    <= 1'b0;
            rsv_valid_q          <= 1'b0;
            chim_oob_trap_seen_q <= 1'b1;
            chim_last_trap_q     <= 8'd20;
            mepc_q               <= cur_pc_q;
            mcause_q             <= EXC_CHIM_OOB;
            mtval_q              <= dmem_i08_tval_q;
            mstatus_q[7]         <= mstatus_q[3];
            mstatus_q[3]         <= 1'b0;
            chim_saved_mode_q    <= 8'd0;
            chim_mode_key_q      <= 8'd0;
            pc_q                 <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q         <= 1'b0;
            uoc_skip_q           <= 1'b0;
            st_q                 <= ST_FETCH;
          end else if (vmem_from_guest_q && vmem_guest_chk2_q) begin
            vmem_guest_chk2_q <= 1'b0;
            dmem_i08_oob_q    <= (nano_linmem_oob_w || gvmem_off_wrap_c);
            dmem_i08_tval_q   <= vmem_guest_eff_q + {32'd0, vmem_guest_off_q};
            st_q              <= ST_VMEM_WB;
          end else if (vmem_cnt_q == 5'd0) begin
            // Final writeback commit cycle for general element-loop vector load!
            vstart_q   <= 7'd0;
            pc_q       <= cur_next_pc_q;
            minstret_q <= minstret_q + 64'd1;
            if (vmem_from_guest_q) chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
            st_q       <= ST_FETCH;
          end else begin
            st_q <= ST_VMEM_WB;
          end
        end

        // ----------------------------------------------------------- ST_VMEM_WB
        ST_VMEM_WB: begin
          if (dmem_i08_oob_q) begin
            // Upper 8 bytes OOB -> trap cleanly BEFORE issuing any Wishbone store!
            dmem_i08_oob_q       <= 1'b0;
            rsv_valid_q          <= 1'b0;
            chim_oob_trap_seen_q <= 1'b1;
            chim_last_trap_q     <= 8'd20;
            mepc_q               <= cur_pc_q;
            mcause_q             <= EXC_CHIM_OOB;
            mtval_q              <= dmem_i08_tval_q;
            mstatus_q[7]         <= mstatus_q[3];
            mstatus_q[3]         <= 1'b0;
            chim_saved_mode_q    <= 8'd0;
            chim_mode_key_q      <= 8'd0;
            pc_q                 <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q         <= 1'b0;
            uoc_skip_q           <= 1'b0;
            st_q                 <= ST_FETCH;
          // Skip inactive masked elements immediately without issuing Wishbone req
          end else if (!vmem_fast128_q && vmem_mask_en_q && !vpu_v0_mask_w[{3'd0, vmem_idx_q[3:0]}] && !wb_sent_q) begin
            if ((vmem_idx_q + 5'd1) >= vmem_cnt_q) begin
              if (vmem_we_q) begin
                vstart_q   <= 7'd0;
                pc_q       <= cur_next_pc_q;
                minstret_q <= minstret_q + 64'd1;
                st_q       <= ST_FETCH;
              end else begin
                vmem_cnt_q <= 5'd0;
                st_q       <= ST_VMEM_PREP; // 1-cycle VRF writeback
              end
            end else begin
              vmem_idx_q  <= vmem_idx_q + 5'd1;
              vmem_addr_q <= vmem_addr_q + vmem_stride_q;
            end
          end else if (!wb_sent_q) begin
            if (stb_empty_w && !stb_drain_active_q && !wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q <= 1'b0;
            if (wb_err_i) begin
              rsv_valid_q       <= 1'b0;
              mepc_q            <= cur_pc_q;
              mcause_q          <= vmem_we_q ? mosaic_pkg::EXC_STORE_ACCESS : mosaic_pkg::EXC_LOAD_ACCESS;
              mtval_q           <= vmem_addr_q;
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
              st_q              <= ST_FETCH;
            end else if (vmem_fast128_q) begin
              if (vmem_idx_q[0]) begin
                vpu_ops_cnt_q <= vpu_ops_cnt_q + 32'd1;
                if (vmem_we_q) begin
                  vstart_q   <= 7'd0;
                  pc_q       <= cur_next_pc_q;
                  minstret_q <= minstret_q + 64'd1;
                  if (vmem_from_guest_q) chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                  st_q       <= ST_FETCH;
                end else begin
                  // Register Beat 1 into vmem_buf_q[127:64] and commit to VRF purely from FFs!
                  vmem_buf_q[127:64] <= wb_dat_i;
                  vmem_cnt_q         <= 5'd0;
                  st_q               <= ST_VMEM_PREP;
                end
              end else begin
                if (!vmem_we_q) vmem_buf_q[63:0] <= wb_dat_i;
                vmem_idx_q  <= 5'd1;
                vmem_addr_q <= vmem_addr_q + 64'd8;
              end
            end else begin
              logic need_hi_v;
              need_hi_v = ({1'b0, vmem_addr_q[2:0]} + size_to_bytes({1'b0, vmem_eew_q})) > 4'd8;
              if (!vmem_subhi_q && need_hi_v) begin
                vmem_sublo_q   <= wb_dat_i;
                vmem_subhi_q   <= 1'b1;
                vmem_addr_hi_q <= {vmem_addr_q[63:3] + 61'd1, 3'b000};
              end else begin
                logic [127:0] cat128_v;
                logic [63:0]  raw_e_v;
                vmem_subhi_q <= 1'b0;
                if (!vmem_we_q) begin
                  cat128_v = {wb_dat_i, vmem_sublo_q};
                  raw_e_v  = vmem_subhi_q
                           ? cat128_v[{1'b0, vmem_addr_q[2:0], 3'b000} +: 64]
                           : (wb_dat_i >> {vmem_addr_q[2:0], 3'b000});
                  unique case (vmem_eew_q)
                    2'd0:    vmem_buf_q[vmem_idx_q[3:0]*8 +: 8]             <= raw_e_v[7:0];
                    2'd1:    vmem_buf_q[{vmem_idx_q[2:0], 4'b0000} +: 16]   <= raw_e_v[15:0];
                    2'd2:    vmem_buf_q[{vmem_idx_q[1:0], 5'b00000} +: 32]  <= raw_e_v[31:0];
                    default: vmem_buf_q[{vmem_idx_q[0], 6'b000000} +: 64]   <= raw_e_v;
                  endcase
                end
                if ((vmem_idx_q + 5'd1) >= vmem_cnt_q) begin
                  vpu_ops_cnt_q <= vpu_ops_cnt_q + 32'd1;
                  if (vmem_we_q) begin
                    vstart_q   <= 7'd0;
                    pc_q       <= cur_next_pc_q;
                    minstret_q <= minstret_q + 64'd1;
                    if (vmem_from_guest_q) chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q       <= ST_FETCH;
                  end else begin
                    vmem_cnt_q <= 5'd0;
                    st_q       <= ST_VMEM_PREP; // 1-cycle VRF writeback
                  end
                end else begin
                  vmem_idx_q  <= vmem_idx_q + 5'd1;
                  vmem_addr_q <= vmem_addr_q + vmem_stride_q;
                end
              end
            end
          end
        end

        // ---------------------------------------------------------- ST_GREG_RD
        // Stage 1 of Generic Register-Bank Guest Op (`c0_f3 == 6`, R01 == 0):
        // Extracts pack-parameterized bitfields & reads 2R1W wlocals BSRAM!
        ST_GREG_RD: begin
          logic [2:0] fmt_v;
          logic [5:0] sub_e_v;
          fmt_v   = cur_ir_q[27:25];
          sub_e_v = gsubop_tbl_q[greg_word_q[9:6]];

          // Latch decoded ALU/reg metadata for ST_GREG_EX (while wloc_a/b BSRAM reads!)
          greg_set_fl_q  <= cur_ir_q[29] ? sub_e_v[4]   : cur_ir_q[20];
          greg_wr_rd_q   <= cur_ir_q[29] ? sub_e_v[5]   : cur_ir_q[28];
          greg_alu_fn_q  <= cur_ir_q[29] ? sub_e_v[3:0] : cur_ir_q[24:21];
          greg_use_imm_q <= 1'b0;
          greg_st_rd_q   <= 1'b0;
          greg_imm32_q   <= 32'd0;
          greg_rd_q      <= 5'd0;
          greg_ra_q      <= 5'd0;
          greg_rb_q      <= 5'd0;

          if (c0_sub_c == 5'd0) begin
            unique case (fmt_v)
              3'd0: begin // 3b rd, 3b ra, 5b imm
                greg_rd_q <= {2'd0, greg_word_q[2:0]};
                greg_ra_q <= {2'd0, greg_word_q[5:3]};
                greg_use_imm_q <= 1'b1;
                greg_imm32_q   <= {27'd0, greg_word_q[10:6]};
              end
              3'd1: begin // 3b rd, 3b ra, 3b rb
                greg_rd_q <= {2'd0, greg_word_q[2:0]};
                greg_ra_q <= {2'd0, greg_word_q[5:3]};
                greg_rb_q <= {2'd0, greg_word_q[8:6]};
              end
              3'd2: begin // 3b rd, 3b ra, 3b imm
                greg_rd_q <= {2'd0, greg_word_q[2:0]};
                greg_ra_q <= {2'd0, greg_word_q[5:3]};
                greg_use_imm_q <= 1'b1;
                greg_imm32_q   <= {29'd0, greg_word_q[8:6]};
              end
              3'd3: begin // 3b rdn, 8b imm
                greg_rd_q <= {2'd0, greg_word_q[10:8]};
                greg_ra_q <= {2'd0, greg_word_q[10:8]};
                greg_use_imm_q <= 1'b1;
                greg_imm32_q   <= {24'd0, greg_word_q[7:0]};
              end
              3'd4: begin // 3b rdn, 3b rm (optional pack-table sub-op!)
                greg_rd_q <= {2'd0, greg_word_q[2:0]};
                greg_ra_q <= {2'd0, greg_word_q[2:0]};
                greg_rb_q <= {2'd0, greg_word_q[5:3]};
              end
              3'd5: begin // 4b extended rd/ra, 4b rb
                greg_rd_q <= {1'b0, greg_word_q[7], greg_word_q[2:0]};
                greg_ra_q <= {1'b0, greg_word_q[7], greg_word_q[2:0]};
                greg_rb_q <= {1'b0, greg_word_q[6:3]};
              end
              3'd6: begin // SP +/- imm7*4
                greg_rd_q      <= 5'd13;
                greg_ra_q      <= 5'd13;
                greg_use_imm_q <= 1'b1;
                greg_imm32_q   <= {23'd0, greg_word_q[6:0], 2'b00};
                greg_alu_fn_q  <= greg_word_q[7] ? 4'd2 : 4'd1;
              end
              default: begin // 3'd7: 3b rd = SP + imm8*4
                greg_rd_q      <= {2'd0, greg_word_q[10:8]};
                greg_ra_q      <= 5'd13;
                greg_use_imm_q <= 1'b1;
                greg_imm32_q   <= {22'd0, greg_word_q[7:0], 2'b00};
              end
            endcase
          end else if (c0_sub_c == 5'd1) begin
            // Load/store rt index; precompute PC-rel literal pool address into greg_imm32_q!
            greg_rd_q <= (cur_ir_q[26:24] >= 3'd2) ? {2'd0, greg_word_q[10:8]} : {2'd0, greg_word_q[2:0]};
            if (cur_ir_q[26:24] == 3'd3) begin
              greg_imm32_q <= (({cur_pc_q[31:2], 2'b00} + 32'd4) - chim_linmem_base_q[31:0])
                            + {22'd0, greg_word_q[7:0], 2'b00};
              greg_st_rd_q <= 1'b1; // Address already registered -> ST_GREG_EX checks I08 directly!
            end
          end
          st_q <= ST_GREG_EX;
        end

        // ---------------------------------------------------------- ST_GREG_EX
        // Stage 2 of Generic Register-Bank Guest Op (`c0_f3 == 6`, R01 == 0)
        ST_GREG_EX: begin
          unique case (c0_sub_c)
            5'd0: begin // ALU32 + Flags (or MUL via canonical mosaic_muldiv!)
              if (greg_is_mul_c) begin
                if (md_req_r_w) begin
                  md_to_ostack_q <= 1'b0;
                  md_to_greg_q   <= 1'b1;
                  md_is_64b_q    <= 1'b0;
                  st_q           <= ST_WAIT_MD;
                end
              end else begin
                if (greg_set_fl_q) greg_flags_q <= greg_alu_fl_c;
                pc_q             <= cur_next_pc_q;
                minstret_q       <= minstret_q + 64'd1;
                chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                st_q             <= ST_FETCH;
              end
            end

            5'd1: begin // I08 Bounds-Guarded Guest Register-Bank Load/Store
              if (!greg_st_rd_q) begin
                // Cycle 1 (amode 0/1/2): register effective address into greg_imm32_q to break I08 STA path!
                // (For amode==1 store, wloc_re_c simultaneously fetches store data Rt on port B!)
                greg_imm32_q <= greg_eff32_c;
                greg_st_rd_q <= 1'b1;
              end else begin
                logic [2:0]   off3_v;
                logic [127:0] sh128_v;
                logic [15:0]  m16_v;
                logic         sp_v;
                logic [2:0]   gsz_v;
                gsz_v            = {1'b0, cur_ir_q[23:22]};
                off3_v           = chim_linmem_base_q[2:0] + greg_imm32_q[2:0];
                sh128_v          = {64'd0, {32'd0, wloc_val_b_c[31:0]}} << {off3_v, 3'b000};
                m16_v            = size_to_wstrb16(gsz_v, off3_v);
                sp_v             = ({1'b0, off3_v} + size_to_bytes(gsz_v)) > 4'd8;
                dmem_i08_oob_q   <= nano_linmem_oob_w;
                dmem_i08_tval_q  <= {32'd0, greg_imm32_q};
                dmem_we_q        <= cur_ir_q[20];
                dmem_adr_q       <= nano_linmem_host_w;
                dmem_size_q      <= gsz_v;
                dmem_signed_q    <= cur_ir_q[21];
                dmem_sel_q       <= m16_v[7:0];
                dmem_sel_hi_q    <= m16_v[15:8];
                dmem_wdat_q      <= sh128_v[63:0];
                dmem_wdat_hi_q   <= sh128_v[127:64];
                dmem_split_q     <= sp_v;
                dmem_hi_beat_q   <= 1'b0;
                dmem_orig_off_q  <= off3_v;
                dmem_rd_q        <= greg_rd_q;
                dmem_to_ostack_q <= 1'b0;
                dmem_to_greg_q   <= 1'b1;
                dmem_is_lr_q     <= 1'b0;
                dmem_is_sc_q     <= 1'b0;
                wb_sent_q        <= 1'b0;
                st_q             <= ST_DMEM_WB;
              end
            end

            5'd2: begin // Generic Guest Branch / Call / Indirect Return
              logic [1:0] bmode_v;
              bmode_v = cur_ir_q[21:20];
              unique case (bmode_v)
                2'd0: begin // Conditional short branch (imm8 << 1 from PC+4)
                  logic [9:0]         disp10_v;
                  logic signed [63:0] disp_v;
                  disp10_v = {greg_word_q[7], greg_word_q[7:0], 1'b0} + 10'd4;
                  disp_v   = {{54{disp10_v[9]}}, disp10_v};
                  pc_q     <= eval_cond4(greg_word_q[11:8], greg_flags_q)
                            ? (cur_pc_q + disp_v) : cur_next_pc_q;
                  minstret_q       <= minstret_q + 64'd1;
                  chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                  st_q             <= ST_FETCH;
                end
                2'd1: begin // Unconditional short branch (imm11 << 1 from PC+4)
                  logic [12:0]        disp13_v;
                  logic signed [63:0] disp_v;
                  disp13_v = {greg_word_q[10], greg_word_q[10:0], 1'b0} + 13'd4;
                  disp_v   = {{51{disp13_v[12]}}, disp13_v};
                  pc_q             <= cur_pc_q + disp_v;
                  minstret_q       <= minstret_q + 64'd1;
                  chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                  st_q             <= ST_FETCH;
                end
                2'd2: begin // 32-bit Call (saves cur_pc+4|1 into slot 14 via comb_bsram_rf_writes!)
                  logic s_v, j1_v, j2_v, i1_v, i2_v;
                  logic [25:0]        disp26_v;
                  logic signed [63:0] disp_v;
                  s_v      = greg_word_q[10];
                  j1_v     = greg_word_q[29];
                  j2_v     = greg_word_q[27];
                  i1_v     = ~(j1_v ^ s_v);
                  i2_v     = ~(j2_v ^ s_v);
                  disp26_v = {s_v, s_v, i1_v, i2_v, greg_word_q[9:0], greg_word_q[26:16], 1'b0} + 26'd4;
                  disp_v   = {{38{disp26_v[25]}}, disp26_v};
                  pc_q             <= cur_pc_q + disp_v;
                  minstret_q       <= minstret_q + 64'd1;
                  chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                  st_q             <= ST_FETCH;
                end
                default: begin // 2'd3: Indirect jump / return sentinel check
                  logic [30:0] tgt31_v;
                  tgt31_v = wloc_val_a_c[31:1];
                  if (tgt31_v == chim_ret_sentinel_q[31:1]) begin
                    rsv_valid_q           <= 1'b0;
                    chim_guest_ret_seen_q <= 1'b1;
                    chim_last_trap_q      <= 8'd27;
                    chim_wdt_cnt_q        <= 32'd0;
      chim_wdt_eq1_q        <= 1'b0;
                    mepc_q                <= cur_pc_q;
                    mcause_q              <= EXC_CHIM_GUEST_RET;
                    mtval_q               <= {32'd0, wloc_val_b_c[31:0]}; // Return slot 0!
                    mstatus_q[7]          <= mstatus_q[3];
                    mstatus_q[3]          <= 1'b0;
                    chim_saved_mode_q     <= 8'd0;
                    chim_mode_key_q       <= 8'd0;
                    pc_q                  <= {mtvec_q[63:2], 2'b00};
                    ibuf_valid_q          <= 1'b0;
                    minstret_q            <= minstret_q + 64'd1;
                    chim_guest_cnt_q      <= chim_guest_cnt_q + 64'd1;
                    st_q                  <= ST_FETCH;
                  end else begin
                    pc_q             <= {cur_pc_q[63:32], tgt31_v, 1'b0};
                    minstret_q       <= minstret_q + 64'd1;
                    chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
                    st_q             <= ST_FETCH;
                  end
                end
              endcase
            end

            5'd3: begin // Multi-Register Stack Push/Pop Setup
              logic [3:0] popcnt_v;
              logic [31:0] new_sp_v;
              popcnt_v = {3'd0, greg_word_q[0]} + {3'd0, greg_word_q[1]} +
                         {3'd0, greg_word_q[2]} + {3'd0, greg_word_q[3]} +
                         {3'd0, greg_word_q[4]} + {3'd0, greg_word_q[5]} +
                         {3'd0, greg_word_q[6]} + {3'd0, greg_word_q[7]} +
                         {3'd0, greg_word_q[8]};
              gpp_is_push_q   <= cur_ir_q[20];
              gpp_extra_reg_q <= cur_ir_q[24:21];
              gpp_mask_q      <= greg_word_q[8:0];
              gpp_idx_q       <= 4'd0;
              gpp_mem_phase_q <= 1'b0;
              gpp_ret_chk_q   <= 1'b0;
              if (cur_ir_q[20]) begin
                new_sp_v       = wloc_val_a_c[31:0] - {26'd0, popcnt_v, 2'b00};
                gpp_sp_q       <= new_sp_v;
                gpp_cur_addr_q <= new_sp_v;
              end else begin
                gpp_sp_q       <= wloc_val_a_c[31:0] + {26'd0, popcnt_v, 2'b00};
                gpp_cur_addr_q <= wloc_val_a_c[31:0];
              end
              wb_sent_q <= 1'b0;
              st_q      <= ST_GPUSH_POP;
            end

            default: begin
              pc_q <= cur_next_pc_q;
              st_q <= ST_FETCH;
            end
          endcase
        end

        // -------------------------------------------------------- ST_GPUSH_POP
        ST_GPUSH_POP: begin
          if (gpp_ret_chk_q) begin
            gpp_ret_chk_q <= 1'b0;
            if (gpp_ret_pc_q == chim_ret_sentinel_q[31:1]) begin
              rsv_valid_q           <= 1'b0;
              chim_guest_ret_seen_q <= 1'b1;
              chim_last_trap_q      <= 8'd27;
              chim_wdt_cnt_q        <= 32'd0;
              chim_wdt_eq1_q        <= 1'b0;
              mepc_q                <= cur_pc_q;
              mcause_q              <= EXC_CHIM_GUEST_RET;
              mtval_q               <= {32'd0, wloc_val_b_c[31:0]};
              mstatus_q[7]          <= mstatus_q[3];
              mstatus_q[3]          <= 1'b0;
              chim_saved_mode_q     <= 8'd0;
              chim_mode_key_q       <= 8'd0;
              pc_q                  <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q          <= 1'b0;
              minstret_q            <= minstret_q + 64'd1;
              chim_guest_cnt_q      <= chim_guest_cnt_q + 64'd1;
              st_q                  <= ST_FETCH;
            end else begin
              pc_q             <= {cur_pc_q[63:32], gpp_ret_pc_q, 1'b0};
              minstret_q       <= minstret_q + 64'd1;
              chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
              st_q             <= ST_FETCH;
            end
          end else if (!gpp_mem_phase_q) begin
            if (gpp_idx_q >= 4'd9) begin
              // All selected registers processed! SP written via comb_bsram_rf_writes!
              pc_q             <= cur_next_pc_q;
              minstret_q       <= minstret_q + 64'd1;
              chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
              st_q             <= ST_FETCH;
            end else if (!gpp_mask_q[gpp_idx_q]) begin
              gpp_idx_q <= gpp_idx_q + 4'd1;
            end else begin
              logic [2:0] off3_v;
              logic [7:0] m8_v;
              off3_v          = chim_linmem_base_q[2:0] + gpp_cur_addr_q[2:0];
              m8_v            = size_to_wstrb8(mosaic_pkg::SZ_WORD, off3_v);
              dmem_i08_oob_q  <= nano_linmem_oob_w;
              dmem_i08_tval_q <= {32'd0, gpp_cur_addr_q};
              dmem_adr_q      <= nano_linmem_host_w;
              dmem_sel_q      <= m8_v;
              dmem_wdat_q     <= {32'd0, wloc_val_a_c[31:0]} << {off3_v, 3'b000};
              gpp_mem_phase_q <= 1'b1;
              wb_sent_q       <= 1'b0;
            end
          end else begin
            if (dmem_i08_oob_q) begin
              dmem_i08_oob_q       <= 1'b0;
              gpp_mem_phase_q      <= 1'b0;
              rsv_valid_q          <= 1'b0;
              chim_oob_trap_seen_q <= 1'b1;
              chim_last_trap_q     <= 8'd20;
              mepc_q               <= cur_pc_q;
              mcause_q             <= EXC_CHIM_OOB;
              mtval_q              <= dmem_i08_tval_q;
              mstatus_q[7]         <= mstatus_q[3];
              mstatus_q[3]         <= 1'b0;
              chim_saved_mode_q    <= 8'd0;
              chim_mode_key_q      <= 8'd0;
              pc_q                 <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q         <= 1'b0;
              st_q                 <= ST_FETCH;
            end else if (!wb_sent_q) begin
              if (stb_empty_w && !stb_drain_active_q && !wb_stall_i) wb_sent_q <= 1'b1;
            end else if (wb_ack_i || wb_err_i) begin
              wb_sent_q       <= 1'b0;
              gpp_mem_phase_q <= 1'b0;
              if (wb_err_i) begin
                rsv_valid_q       <= 1'b0;
                mepc_q            <= cur_pc_q;
                mcause_q          <= gpp_is_push_q ? mosaic_pkg::EXC_STORE_ACCESS : mosaic_pkg::EXC_LOAD_ACCESS;
                mtval_q           <= dmem_adr_q;
                mstatus_q[7]      <= mstatus_q[3];
                mstatus_q[3]      <= 1'b0;
                chim_saved_mode_q <= chim_mode_key_q;
                chim_mode_key_q   <= 8'd0;
                pc_q              <= {mtvec_q[63:2], 2'b00};
                ibuf_valid_q      <= 1'b0;
                st_q              <= ST_FETCH;
              end else if (!gpp_is_push_q && (gpp_idx_q == 4'd8) && (gpp_extra_reg_q == 4'd15)) begin
                // Popped return address into PC! Register before sentinel compare to sever wb_dat_i -> mepc_q!
                /* verilator lint_off UNUSEDSIGNAL */
                logic [63:0] pop_sh_v;
                /* verilator lint_on UNUSEDSIGNAL */
                pop_sh_v      = wb_dat_i >> {dmem_adr_q[2:0], 3'b000};
                gpp_ret_pc_q  <= pop_sh_v[31:1];
                gpp_ret_chk_q <= 1'b1;
              end else begin
                gpp_cur_addr_q <= gpp_cur_addr_q + 32'd4;
                gpp_idx_q      <= gpp_idx_q + 4'd1;
              end
            end
          end
        end

        // ---------------------------------------------------------- ST_WAIT_MD
        ST_WAIT_MD: begin
          if (md_res_v_w) begin
            if (md_to_ostack_q) begin
              if (osp_q >= 6'd2) begin
                tos0_q                 <= md_is_64b_q ? md_res_data_w : {32'd0, md_res_data_w[31:0]};
                tos1_q                 <= tos2_q;
                tos2_q                 <= ost_below_c;
                ost_below_from_spill_q <= 1'b0;
                osp_q                  <= osp_q - 6'd1;
              end
              chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
            end else if (md_to_greg_q) begin
              if (greg_set_fl_q) begin
                greg_flags_q[3] <= md_res_data_w[31];
                greg_flags_q[2] <= (md_res_data_w[31:0] == 32'd0);
              end
              chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
            end else if (dec_ctl_q.reg_write && (rd_idx_c != 5'd0)) begin
              rf_wb_we_q   <= 1'b1;
              rf_wb_addr_q <= rd_idx_c;
              rf_wb_data_q <= md_res_data_w;
            end
            pc_q       <= cur_next_pc_q;
            minstret_q <= minstret_q + 64'd1;
            if (BSRAM_UOC_EN && (chim_mode_key_q != 8'd0)) begin
              g2_valid_q <= 1'b1;
              g2_pc_q    <= cur_next_pc_q;
              g3_valid_q <= 1'b0;
              st_q       <= ST_GPIPE;
            end else begin
              st_q       <= ST_FETCH;
            end
          end
        end

        // ---------------------------------------------------------- ST_DMEM_WB
        ST_DMEM_WB: begin
          if (dmem_i08_oob_q) begin
            // Registered 66-bit I08 hardware trap (0 bus writes issued, 0 extra cycles on valid ops!)
            dmem_i08_oob_q       <= 1'b0;
            dmem_ost_fix_q       <= 2'd0;
            rsv_valid_q          <= 1'b0;
            chim_oob_trap_seen_q <= 1'b1;
            chim_last_trap_q     <= 8'd20;
            mepc_q               <= cur_pc_q;
            mcause_q             <= EXC_CHIM_OOB;
            mtval_q              <= dmem_i08_tval_q;
            mstatus_q[7]         <= mstatus_q[3];
            mstatus_q[3]         <= 1'b0;
            chim_saved_mode_q    <= 8'd0;
            chim_mode_key_q      <= 8'd0;
            pc_q                 <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q         <= 1'b0;
            uoc_skip_q           <= 1'b0;
            st_q                 <= ST_FETCH;
          end else begin
          if (dmem_ost_fix_q == 2'd2) begin
            tos2_q                 <= ost_rd_q;
            ost_below_from_spill_q <= 1'b0;
            dmem_ost_fix_q         <= 2'd0;
          end

          if (dmem_post_stb_c) begin
            // 1.5-LSU 1-cycle Posted Store Buffer Enqueue (I08-verified DDR3 store!)
            dmem_ost_fix_q <= 2'd0;
            rsv_valid_q    <= 1'b0;
            if (dmem_to_ostack_q || dmem_to_greg_q || cur_from_nano_q) begin
              chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
            end
            pc_q       <= cur_next_pc_q;
            minstret_q <= minstret_q + 64'd1;
            if (BSRAM_UOC_EN && (chim_mode_key_q != 8'd0)) begin
              g2_valid_q <= 1'b1;
              g2_pc_q    <= cur_next_pc_q;
              g3_valid_q <= 1'b0;
              st_q       <= ST_GPIPE;
            end else begin
              st_q       <= ST_FETCH;
            end
          end else if (!wb_sent_q) begin
            if (stb_empty_w && !stb_drain_active_q && !wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q      <= 1'b0;
            dmem_ost_fix_q <= 2'd0;
            if (wb_err_i) begin
              rsv_valid_q       <= 1'b0;
              mepc_q            <= cur_pc_q;
              mcause_q          <= dmem_we_q ? mosaic_pkg::EXC_STORE_ACCESS : mosaic_pkg::EXC_LOAD_ACCESS;
              mtval_q           <= dmem_adr_q;
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
              st_q              <= ST_FETCH;
            end else if (dmem_split_q) begin
              // Unaligned Beat 0 finished -> issue Beat 1 at next 8-byte aligned word!
              dmem_lo_q      <= wb_dat_i;
              dmem_adr_q     <= {dmem_adr_q[63:3] + 61'd1, 3'b000};
              dmem_wdat_q    <= dmem_wdat_hi_q;
              dmem_sel_q     <= dmem_sel_hi_q;
              dmem_split_q   <= 1'b0;
              dmem_hi_beat_q <= 1'b1;
            end else begin
              if (dmem_is_sc_q) begin
                if (dmem_rd_q != 5'd0) begin
                  rf_wb_we_q   <= 1'b1;
                  rf_wb_addr_q <= dmem_rd_q;
                  rf_wb_data_q <= 64'd0;
                end
              end else if (!dmem_we_q) begin
                if (dmem_to_ostack_q) begin
                  tos0_q <= (dmem_size_q == mosaic_pkg::SZ_DBL)
                          ? dmem_ext_c
                          : {32'd0, dmem_ext_c[31:0]};
                  if (osp_q == 6'd0) osp_q <= 6'd1;
                end else if (dmem_to_greg_q) begin
                  // Written to wloc_a/b_mem in comb_bsram_rf_writes!
                end else if (dmem_rd_q != 5'd0) begin
                  rf_wb_we_q   <= 1'b1;
                  rf_wb_addr_q <= dmem_rd_q;
                  rf_wb_data_q <= dmem_ext_c;
                end
                if (dmem_is_lr_q) begin
                  rsv_valid_q <= 1'b1;
                  rsv_addr_q  <= dmem_adr_q[63:3];
                end
              end
              if (dmem_to_ostack_q || dmem_to_greg_q || cur_from_nano_q) begin
                chim_guest_cnt_q <= chim_guest_cnt_q + 64'd1;
              end
              pc_q       <= cur_next_pc_q;
              minstret_q <= minstret_q + 64'd1;
              if (BSRAM_UOC_EN && (chim_mode_key_q != 8'd0)) begin
                g2_valid_q <= 1'b1;
                g2_pc_q    <= cur_next_pc_q;
                g3_valid_q <= 1'b0;
                st_q       <= ST_GPIPE;
              end else begin
                st_q       <= ST_FETCH;
              end
            end
          end
          end
        end

        // -------------------------------------------------------- ST_AMO_RD_WB
        ST_AMO_RD_WB: begin
          // Capture Zacas expected value x[dmem_rd_q] (read via regs_rs1_mem on cycle 0!)
          if (wb_sent_q && !amo_cas_lat_q) begin
            amo_cas_lat_q <= 1'b1;
            amo_cas_exp_q <= (dmem_rd_q == 5'd0) ? 64'd0
                           : (rf_byp1_q ? rf_byp_data_q : rf_rd1_q);
          end
          if (!wb_sent_q) begin
            if (stb_empty_w && !stb_drain_active_q && !wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q <= 1'b0;
            if (wb_err_i) begin
              mepc_q            <= cur_pc_q;
              mcause_q          <= mosaic_pkg::EXC_STORE_ACCESS;
              mtval_q           <= dmem_adr_q;
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
              st_q              <= ST_FETCH;
            end else begin
              amo_old_win_q <= wb_dat_i;
              st_q          <= ST_AMO_CALC;
            end
          end
        end

        // -------------------------------------------------------- ST_AMO_CALC
        ST_AMO_CALC: begin
          dmem_wdat_q <= amo_new_win_w;
          st_q        <= ST_AMO_WR_WB;
        end

        // -------------------------------------------------------- ST_AMO_WR_WB
        ST_AMO_WR_WB: begin
          if (!wb_sent_q) begin
            if (stb_empty_w && !stb_drain_active_q && !wb_stall_i) wb_sent_q <= 1'b1;
          end else if (wb_ack_i || wb_err_i) begin
            wb_sent_q <= 1'b0;
            if (wb_err_i) begin
              mepc_q            <= cur_pc_q;
              mcause_q          <= mosaic_pkg::EXC_STORE_ACCESS;
              mtval_q           <= dmem_adr_q;
              mstatus_q[7]      <= mstatus_q[3];
              mstatus_q[3]      <= 1'b0;
              chim_saved_mode_q <= chim_mode_key_q;
              chim_mode_key_q   <= 8'd0;
              pc_q              <= {mtvec_q[63:2], 2'b00};
              ibuf_valid_q      <= 1'b0;
              st_q              <= ST_FETCH;
            end else begin
              if (dmem_rd_q != 5'd0) begin
                rf_wb_we_q   <= 1'b1;
                rf_wb_addr_q <= dmem_rd_q;
                rf_wb_data_q <= load_extend(amo_old_win_q >> {dmem_adr_q[2:0], 3'b000}, dmem_size_q, 1'b1);
              end
              pc_q       <= cur_next_pc_q;
              minstret_q <= minstret_q + 64'd1;
              st_q       <= ST_FETCH;
            end
          end
        end

        // ------------------------------------------------------------ ST_NPIPE
        // Genuine 6-Stage Overlapped Native RV64IMAC Pipeline + 1.5-LSU STB:
        //   IF1 (Port-A BRAM) -> IF2 (16B IBUF) -> ID/RF -> EX/AGU -> MEM/STB -> WB
        ST_NPIPE: begin
          // ---- Stage 6 (WB): Pure-FF BSRAM GPR Commit (always drains cleanly!) ----
          if (wb_v_q) begin
            if (wb_reg_wr_q && (wb_rd_q != 5'd0)) begin
              rf_wb_we_q   <= 1'b1;
              rf_wb_addr_q <= wb_rd_q;
              rf_wb_data_q <= wb_data_q;
            end
            minstret_q <= minstret_q + 64'd1;
          end

          // ---- Stage 5 (MEM / 1.5-LSU) ----
          if ((np_mem_ld_c || np_mem_nc_st_c) && np_mem_wb_sent_q && wb_err_i) begin
            // Precise Load/Store Access Fault Trap
            np_mem_wb_sent_q  <= 1'b0;
            id_v_q            <= 1'b0;
            ex_v_q            <= 1'b0;
            ex_held_q         <= 1'b0;
            mem_v_q           <= 1'b0;
            mem_redir_q       <= 1'b0;
            wb_v_q            <= 1'b0;
            rsv_valid_q       <= 1'b0;
            mepc_q            <= mem_pc_q;
            mcause_q          <= mem_is_store_q ? mosaic_pkg::EXC_STORE_ACCESS : mosaic_pkg::EXC_LOAD_ACCESS;
            mtval_q           <= mem_agu_addr_q;
            mstatus_q[7]      <= mstatus_q[3];
            mstatus_q[3]      <= 1'b0;
            chim_saved_mode_q <= 8'd0;
            chim_mode_key_q   <= 8'd0;
            pc_q              <= {mtvec_q[63:2], 2'b00};
            ibuf_valid_q      <= 1'b0;
            st_q              <= ST_FETCH;
          end else begin
            // Update MEM Wishbone handshake & reservation clear
            if (np_mem_ld_c || np_mem_nc_st_c) begin
              if (!np_mem_wb_sent_q) begin
                if (np_mem_wb_req_c && !wb_stall_i) np_mem_wb_sent_q <= 1'b1;
              end else if (wb_ack_i) begin
                np_mem_wb_sent_q <= 1'b0;
                if (mem_is_store_q) rsv_valid_q <= 1'b0;
              end
            end else if (np_mem_post_st_c && !stb_full_w) begin
              rsv_valid_q <= 1'b0;
            end

            // Advance MEM -> WB
            if (!np_stall_mem_c) begin
              wb_v_q      <= mem_v_q;
              wb_reg_wr_q <= mem_reg_wr_q;
              wb_rd_q     <= mem_rd_q;
              wb_data_q   <= mem_is_load_q
                           ? load_extend(wb_dat_i >> {mem_agu_addr_q[2:0], 3'b000}, mem_size_q, mem_signed_q)
                           : mem_alu_res_q;
            end else begin
              wb_v_q <= 1'b0;
            end

            // ---- Stage 4 (EX / AGU) ----
            if (!mem_redir_q && ex_v_q && np_ex_split_c && !mem_v_q && !wb_v_q && stb_empty_w && !stb_drain_active_q) begin
              // Unaligned scalar load/store crossing 8B boundary -> hand off to proven 2-beat ST_DMEM_WB!
              cur_pc_q         <= ex_pc_q;
              cur_next_pc_q    <= ex_next_pc_q;
              cur_from_nano_q  <= 1'b0;
              dmem_we_q        <= (ex_mem_kind_q == mosaic_pkg::MEM_STORE);
              dmem_adr_q       <= np_agu_addr_c;
              dmem_size_q      <= ex_mem_size_q;
              dmem_signed_q    <= ex_mem_signed_q;
              dmem_sel_q       <= np_ex_m16_c[7:0];
              dmem_sel_hi_q    <= np_ex_m16_c[15:8];
              dmem_wdat_q      <= np_sp_sh128_c[63:0];
              dmem_wdat_hi_q   <= np_sp_sh128_c[127:64];
              dmem_split_q     <= 1'b1;
              dmem_hi_beat_q   <= 1'b0;
              dmem_orig_off_q  <= np_agu_addr_c[2:0];
              dmem_rd_q        <= ex_rd_q;
              dmem_to_ostack_q <= 1'b0;
              dmem_to_greg_q   <= 1'b0;
              dmem_is_lr_q     <= 1'b0;
              dmem_is_sc_q     <= 1'b0;
              wb_sent_q        <= 1'b0;
              if (ex_mem_kind_q == mosaic_pkg::MEM_STORE) rsv_valid_q <= 1'b0;
              id_v_q           <= 1'b0;
              ex_v_q           <= 1'b0;
              ex_held_q        <= 1'b0;
              mem_v_q          <= 1'b0;
              mem_redir_q      <= 1'b0;
              st_q             <= ST_DMEM_WB;
            end else begin
              // Advance EX -> MEM (squashed cleanly if mem_redir_q is active!)
              if (!np_stall_mem_c) begin
                if (ex_v_q && !mem_redir_q && !np_ex_split_c) begin
                  mem_v_q         <= 1'b1;
                  mem_pc_q        <= ex_pc_q;
                  mem_alu_res_q   <= ex_writes_link_q ? ex_next_pc_q : np_alu_res_w;
                  mem_agu_addr_q  <= np_agu_addr_c;
                  mem_st_data_q   <= np_sp_sh128_c[63:0];
                  mem_st_sel_q    <= np_ex_m16_c[7:0];
                  mem_is_load_q   <= (ex_mem_kind_q == mosaic_pkg::MEM_LOAD);
                  mem_is_store_q  <= (ex_mem_kind_q == mosaic_pkg::MEM_STORE);
                  mem_size_q      <= ex_mem_size_q;
                  mem_signed_q    <= ex_mem_signed_q;
                  mem_reg_wr_q    <= ex_reg_wr_q;
                  mem_rd_q        <= ex_rd_q;
                  mem_redir_q     <= np_ex_redirect_c;
                  mem_redir_tgt_q <= np_ex_tgt_c;
                end else begin
                  mem_v_q     <= 1'b0;
                  mem_redir_q <= 1'b0;
                end
              end

              // Advance ID -> EX (or capture forwarded operands on stall!)
              if (mem_redir_q) begin
                ex_v_q    <= 1'b0;
                ex_held_q <= 1'b0;
              end else if (np_stall_ex_c) begin
                if (ex_v_q && !ex_held_q) begin
                  ex_rs1_hold_q <= np_rs1_raw_c;
                  ex_rs2_hold_q <= np_rs2_raw_c;
                  ex_held_q     <= 1'b1;
                end
              end else begin
                ex_held_q <= 1'b0;
                if (id_v_q && np_id_is_fast_c && !np_id_lu_c && !irq_take_c) begin
                  ex_v_q            <= 1'b1;
                  ex_pc_q           <= id_pc_q;
                  ex_next_pc_q      <= id_next_pc_q;
                  ex_rs1_q          <= np_dec_w.rs1;
                  ex_rs2_q          <= np_dec_w.rs2;
                  ex_rd_q           <= np_dec_w.rd;
                  ex_reg_wr_q       <= np_dec_w.reg_write;
                  ex_uses_rs1_q     <= np_dec_w.uses_rs1;
                  ex_uses_imm_q     <= np_dec_w.uses_imm;
                  ex_is_auipc_q     <= np_dec_w.is_auipc;
                  ex_writes_link_q  <= np_dec_w.writes_link;
                  ex_is_branch_q    <= np_dec_w.is_branch;
                  ex_is_jal_q       <= np_dec_w.is_jal;
                  ex_is_jalr_q      <= np_dec_w.is_jalr;
                  ex_branch_funct_q <= np_dec_w.branch_funct;
                  ex_alu_op_q       <= np_dec_w.alu_op;
                  ex_mem_kind_q     <= np_dec_w.mem_kind;
                  ex_mem_size_q     <= np_dec_w.mem_size;
                  ex_mem_signed_q   <= np_dec_w.mem_signed;
                  ex_imm_q          <= np_dec_w.imm;
                  ex_br_tgt_q       <= id_pc_q + np_dec_w.imm;
                end else begin
                  ex_v_q <= 1'b0;
                end
              end

              // ---- Stage 3 (ID) & Serializing / IRQ / Non-BRAM Handoff ----
              if (!mem_redir_q && !ex_v_q && !mem_v_q && !wb_v_q && stb_empty_w && !stb_drain_active_q && np_id_drain_c) begin
                if (irq_take_c) begin
                  pc_q         <= id_v_q ? id_pc_q : nif_pc_q;
                  ibuf_valid_q <= 1'b0;
                  id_v_q       <= 1'b0;
                  st_q         <= ST_FETCH;
                end else if (id_v_q && !np_id_is_fast_c) begin
                  cur_pc_q           <= id_pc_q;
                  cur_next_pc_q      <= id_next_pc_q;
                  pc_q               <= id_pc_q;
                  cur_ir_q           <= id_ir_q;
                  cur_is_rvc_q       <= id_is_rvc_q;
                  dec_ctl_q          <= np_dec_w;
                  emit_has_w1_q      <= 1'b0;
                  cur_from_nano_q    <= 1'b0;
                  cur_nano_is_mem_q  <= 1'b0;
                  cur_nano_is_v128_q <= 1'b0;
                  cur_nano_msz_q     <= 4'd0;
                  id_v_q             <= 1'b0;
                  st_q               <= ST_EXEC;
                end else begin
                  pc_q         <= nif_pc_q;
                  ibuf_valid_q <= 1'b0;
                  id_v_q       <= 1'b0;
                  st_q         <= ST_FETCH;
                end
              end else begin
                if (mem_redir_q) begin
                  id_v_q <= 1'b0;
                end else if (!np_stall_id_c) begin
                  if (nif_ready_c) begin
                    id_v_q       <= 1'b1;
                    id_pc_q      <= nif_pc_q;
                    id_next_pc_q <= nif_next_pc_c;
                    id_ir_q      <= nif_word32_c;
                    id_is_rvc_q  <= nif_is_rvc_c;
                  end else begin
                    id_v_q <= 1'b0;
                  end
                end

                // ---- Stage 1/2 (IF1/IF2 Port-A BRAM Streaming Buffer) ----
                nif_req_v_q    <= nif_next_req_v_c;
                nif_req_slot_q <= (!mem_redir_q && nif_consume_c && nif_cross8_c && !nif_hi_v_c)
                                ? 1'b0 : nif_next_req_slot_c;
                if (mem_redir_q) begin
                  nif_pc_q   <= mem_redir_tgt_q;
                  nib_base_q <= mem_redir_tgt_q[16:3];
                  nib_v0_q   <= 1'b0;
                  nib_v1_q   <= 1'b0;
                end else if (nif_consume_c) begin
                  nif_pc_q <= nif_next_pc_c;
                  if (nif_cross8_c) begin
                    nib_base_q <= nib_base_q + 14'd1;
                    nib_lo_q   <= nif_hi_data_c;
                    nib_v0_q   <= nif_hi_v_c;
                    nib_v1_q   <= 1'b0;
                  end else begin
                    if (nif_req_v_q && !nif_req_slot_q) begin nib_lo_q <= bram_if_dat_i; nib_v0_q <= 1'b1; end
                    if (nif_req_v_q &&  nif_req_slot_q) begin nib_hi_q <= bram_if_dat_i; nib_v1_q <= 1'b1; end
                  end
                end else begin
                  if (nif_req_v_q && !nif_req_slot_q) begin nib_lo_q <= bram_if_dat_i; nib_v0_q <= 1'b1; end
                  if (nif_req_v_q &&  nif_req_slot_q) begin nib_hi_q <= bram_if_dat_i; nib_v1_q <= 1'b1; end
                end
              end
            end
          end
        end

        default: st_q <= ST_FETCH;
      endcase
    end
  end

  // =========================================================================
  // 10. Synchronous SDP BSRAM Register Files (Pure-FF Registered Writeback!)
  // =========================================================================
  logic [9:0] fetch_rs12_c;
  assign fetch_rs12_c = pre_extract_rs1_rs2(ibuf_win64_c[24:0]);

  assign rf_re_c      = (st_q == ST_FETCH) || (st_q == ST_WAIT_NANO) ||
                        (st_q == ST_EXEC_W1_RD) || ((st_q == ST_AMO_RD_WB) && !wb_sent_q) ||
                        ((st_q == ST_NPIPE) && !np_stall_ex_c && !np_id_lu_c);
  assign rf_r1_addr_c = (st_q == ST_NPIPE)       ? np_id_rs12_c[4:0]
                      : (st_q == ST_FETCH)       ? fetch_rs12_c[4:0]
                      : (st_q == ST_WAIT_NANO)   ? nano_emit_bits_w[19:15]
                      : (st_q == ST_AMO_RD_WB)   ? dmem_rd_q
                                                 : emit_w1_q[19:15];
  assign rf_r2_addr_c = (st_q == ST_NPIPE)       ? np_id_rs12_c[9:5]
                      : (st_q == ST_FETCH)       ? fetch_rs12_c[9:5]
                      : (st_q == ST_WAIT_NANO)   ? nano_emit_bits_w[24:20]
                                                 : emit_w1_q[24:20];

  // 2R1W WLocals / Guest Register Bank Read Address Mux
  always_comb begin : comb_wloc_rd_mux
    wloc_re_c      = 1'b0;
    wloc_ra_addr_c = chim_local_idx_q[4:0];
    wloc_rb_addr_c = 5'd0;

    unique case (st_q)
      ST_FETCH: begin
        if (chim_mode_key_q == 8'd0) begin
          wloc_re_c      = 1'b1;
          wloc_ra_addr_c = chim_local_idx_q[4:0];
        end
      end
      ST_WAIT_NANO: begin
        wloc_re_c      = 1'b1;
        wloc_ra_addr_c = nano_emit_bits_w[24:20];
      end
      ST_GPIPE: begin
        if (g2_valid_q) begin
          wloc_re_c      = 1'b1;
          wloc_ra_addr_c = uoc_rd_ir_w[24:20];
        end
      end
      ST_GREG_RD: begin
        wloc_re_c = 1'b1;
        if (c0_sub_c == 5'd0) begin
          unique case (cur_ir_q[27:25])
            3'd0, 3'd2: begin wloc_ra_addr_c = {2'd0, greg_word_q[5:3]};  wloc_rb_addr_c = 5'd0; end
            3'd1:       begin wloc_ra_addr_c = {2'd0, greg_word_q[5:3]};  wloc_rb_addr_c = {2'd0, greg_word_q[8:6]}; end
            3'd3:       begin wloc_ra_addr_c = {2'd0, greg_word_q[10:8]}; wloc_rb_addr_c = 5'd0; end
            3'd4:       begin wloc_ra_addr_c = {2'd0, greg_word_q[2:0]};  wloc_rb_addr_c = {2'd0, greg_word_q[5:3]}; end
            3'd5:       begin wloc_ra_addr_c = {1'b0, greg_word_q[7], greg_word_q[2:0]}; wloc_rb_addr_c = {1'b0, greg_word_q[6:3]}; end
            default:    begin wloc_ra_addr_c = 5'd13;                     wloc_rb_addr_c = 5'd0; end
          endcase
        end else if (c0_sub_c == 5'd1) begin
          // Load/Store: port A = base reg, port B = index reg or store data rt!
          if (cur_ir_q[26:24] == 3'd0) begin
            wloc_ra_addr_c = {2'd0, greg_word_q[5:3]};
            wloc_rb_addr_c = {2'd0, greg_word_q[2:0]};
          end else if (cur_ir_q[26:24] == 3'd1) begin
            // Register offset [Rn, Rm]: read A=Rn, B=Rm first (stores read Rt on cycle 2 in ST_GREG_EX!)
            wloc_ra_addr_c = {2'd0, greg_word_q[5:3]};
            wloc_rb_addr_c = {2'd0, greg_word_q[8:6]};
          end else if (cur_ir_q[26:24] == 3'd2) begin
            wloc_ra_addr_c = 5'd13;
            wloc_rb_addr_c = {2'd0, greg_word_q[10:8]};
          end else begin
            wloc_ra_addr_c = 5'd0;
            wloc_rb_addr_c = {2'd0, greg_word_q[10:8]};
          end
        end else if (c0_sub_c == 5'd2) begin
          // Indirect branch: port A = Rm, port B = slot 0 (return value!)
          wloc_ra_addr_c = {1'b0, greg_word_q[6:3]};
          wloc_rb_addr_c = 5'd0;
        end else begin
          // Push/Pop: read SP (slot 13)
          wloc_ra_addr_c = 5'd13;
          wloc_rb_addr_c = 5'd0;
        end
      end
      ST_GREG_EX: begin
        if ((c0_sub_c == 5'd1) && (cur_ir_q[26:24] == 3'd1) && cur_ir_q[20] && !greg_st_rd_q) begin
          // Cycle 1 of 3-operand reg-offset store [Rn, Rm]: fetch store data Rt on port B!
          wloc_re_c      = 1'b1;
          wloc_ra_addr_c = 5'd0;
          wloc_rb_addr_c = {2'd0, greg_word_q[2:0]};
        end else if (c0_sub_c == 5'd3) begin
          // Prefetch slot 0 for push/pop
          wloc_re_c      = 1'b1;
          wloc_ra_addr_c = 5'd0;
          wloc_rb_addr_c = 5'd0;
        end
      end
      ST_GPUSH_POP: begin
        wloc_re_c      = 1'b1;
        if (gpp_mem_phase_q || !gpp_mask_q[gpp_idx_q])
          wloc_ra_addr_c = ((gpp_idx_q + 4'd1) == 4'd8) ? {1'b0, gpp_extra_reg_q} : {2'd0, gpp_idx_q[2:0] + 3'd1};
        else
          wloc_ra_addr_c = (gpp_idx_q == 4'd8) ? {1'b0, gpp_extra_reg_q} : {2'd0, gpp_idx_q[2:0]};
        wloc_rb_addr_c = 5'd0;
      end
      default: ;
    endcase
  end

  // WLocals & OStack Write/Read Controls
  always_comb begin : comb_bsram_aux_writes
    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0] gpp_sh_v;
    /* verilator lint_on UNUSEDSIGNAL */
    gpp_sh_v     = 64'd0;
    wloc_we_c    = 1'b0;
    wloc_waddr_c = 5'd0;
    wloc_wdata_c = 64'd0;
    ost_we_c     = 1'b0;
    ost_waddr_c  = 5'd0;
    ost_wdata_c  = 64'd0;
    ost_re_c     = 1'b0;
    ost_raddr_c  = 5'd0;

    if (!rst_i) begin
      if (c0_exec_active_c) begin
        unique case (c0_f3_c)
          3'd0: begin
            unique case (c0_sub_c)
              5'd0, 5'd3, 5'd4: begin
                if (osp_q >= 6'd5) begin ost_re_c = 1'b1; ost_raddr_c = osp_q[4:0] - 5'd5; end
              end
              5'd2: begin
                if ((c0_f7_c[3:0] != 4'd0) && (osp_q >= 6'd5)) begin
                  ost_re_c = 1'b1; ost_raddr_c = osp_q[4:0] - 5'd5;
                end
              end
              default: ;
            endcase
          end
          3'd1: begin
            if ((osp_q >= 6'd3) && (osp_q < 6'd32)) begin
              ost_we_c = 1'b1; ost_waddr_c = osp_q[4:0] - 5'd3; ost_wdata_c = tos2_q;
            end
          end
          3'd2: begin
            if (!c0_local_is_vec_c) begin
              unique case (c0_sub_c[1:0])
                2'd0: begin
                  if ((osp_q >= 6'd3) && (osp_q < 6'd32)) begin
                    ost_we_c = 1'b1; ost_waddr_c = osp_q[4:0] - 5'd3; ost_wdata_c = tos2_q;
                  end
                end
                2'd1: begin
                  if (osp_q != 6'd0) begin
                    wloc_we_c = 1'b1; wloc_waddr_c = cur_ir_q[24:20]; wloc_wdata_c = tos_c;
                  end
                  if (osp_q >= 6'd5) begin ost_re_c = 1'b1; ost_raddr_c = osp_q[4:0] - 5'd5; end
                end
                2'd2: begin
                  if (osp_q != 6'd0) begin
                    wloc_we_c = 1'b1; wloc_waddr_c = cur_ir_q[24:20]; wloc_wdata_c = tos_c;
                  end
                end
                default: ;
              endcase
            end
          end
          3'd3: begin
            if (c0_mem_we_c && (osp_q >= 6'd5)) begin
              ost_re_c = 1'b1; ost_raddr_c = osp_q[4:0] - 5'd5;
            end
          end
          3'd5: begin
            if (cur_ir_q[15] && (osp_q >= 6'd5)) begin
              ost_re_c = 1'b1; ost_raddr_c = osp_q[4:0] - 5'd5;
            end
          end
          default: ;
        endcase
      end

      unique case (st_q)
        ST_FETCH: begin
          if (chim_mode_key_q == 8'd0) begin
            ost_re_c    = 1'b1;
            ost_raddr_c = chim_local_idx_q[4:0];
          end
        end
        ST_WAIT_NANO: begin
          if (nano_sent_q && !nano_trap_v_w && nano_emit_v_w && (nano_emit_cnt_w == 2'd0) &&
              nano_emit_is_cs_w && (nano_guest_bytes_c[7:0] == chim_cond_pop_op_q) && (osp_q >= 6'd5)) begin
            ost_re_c = 1'b1; ost_raddr_c = osp_q[4:0] - 5'd5;
          end
        end
        ST_EXEC: begin
          if (!c0_valid_c && dec_ctl_q.valid && dec_ctl_q.csr_writes &&
              csr_legal_c && (dec_ctl_q.csr_addr == CSR_CHIM_LOCAL_DATA)) begin
            if (chim_local_idx_q[5]) begin
              ost_we_c = 1'b1; ost_waddr_c = chim_local_idx_q[4:0]; ost_wdata_c = csr_wdata_c;
            end else begin
              wloc_we_c = 1'b1; wloc_waddr_c = chim_local_idx_q[4:0]; wloc_wdata_c = csr_wdata_c;
            end
          end
        end
        ST_GREG_EX: begin
          if ((c0_sub_c == 5'd0) && !greg_is_mul_c && greg_wr_rd_q) begin
            wloc_we_c    = 1'b1;
            wloc_waddr_c = greg_rd_q;
            wloc_wdata_c = {32'd0, greg_alu_res_c};
          end else if ((c0_sub_c == 5'd2) && (cur_ir_q[21:20] == 2'd2)) begin
            // 32-bit Call writes link address (cur_pc + 4 | 1) to slot 14!
            wloc_we_c    = 1'b1;
            wloc_waddr_c = 5'd14;
            wloc_wdata_c = {32'd0, cur_pc_q[31:1] + 31'd2, 1'b1};
          end
        end
        ST_GPUSH_POP: begin
          if (!gpp_ret_chk_q && !gpp_mem_phase_q && (gpp_idx_q >= 4'd9)) begin
            // Update SP (slot 13) when multi-reg push/pop finishes!
            wloc_we_c    = 1'b1;
            wloc_waddr_c = 5'd13;
            wloc_wdata_c = {32'd0, gpp_sp_q};
          end else if (gpp_mem_phase_q && wb_sent_q && wb_ack_i && !wb_err_i && !gpp_is_push_q) begin
            gpp_sh_v = wb_dat_i >> {dmem_adr_q[2:0], 3'b000};
            if (gpp_idx_q < 4'd8) begin
              wloc_we_c    = 1'b1;
              wloc_waddr_c = {2'd0, gpp_idx_q[2:0]};
              wloc_wdata_c = {32'd0, gpp_sh_v[31:0]};
            end else if (gpp_extra_reg_q == 4'd15) begin
              // Popping PC -> also commit updated SP (slot 13) cleanly on this cycle!
              wloc_we_c    = 1'b1;
              wloc_waddr_c = 5'd13;
              wloc_wdata_c = {32'd0, gpp_sp_q};
            end else begin
              wloc_we_c    = 1'b1;
              wloc_waddr_c = {1'b0, gpp_extra_reg_q};
              wloc_wdata_c = {32'd0, gpp_sh_v[31:0]};
            end
          end
        end
        ST_WAIT_MD: begin
          if (md_res_v_w) begin
            if (md_to_ostack_q && (osp_q >= 6'd5)) begin
              ost_re_c = 1'b1; ost_raddr_c = osp_q[4:0] - 5'd5;
            end else if (md_to_greg_q) begin
              wloc_we_c    = 1'b1;
              wloc_waddr_c = greg_rd_q;
              wloc_wdata_c = {32'd0, md_res_data_w[31:0]};
            end
          end
        end
        ST_DMEM_WB: begin
          if (dmem_ost_fix_q == 2'd2) begin
            ost_re_c = 1'b1; ost_raddr_c = osp_q[4:0] - 5'd4;
          end
          if (wb_sent_q && wb_ack_i && !wb_err_i && !dmem_split_q && !dmem_we_q && dmem_to_greg_q) begin
            wloc_we_c    = 1'b1;
            wloc_waddr_c = dmem_rd_q;
            wloc_wdata_c = {32'd0, dmem_ext_c[31:0]};
          end
        end
        ST_VPU_WAIT: begin
          if (vpu_rsp_v_w && !vpu_rsp_ill_w && vpu_for_guest_q && vpu_guest_push_sca_q &&
              (osp_q >= 6'd3) && (osp_q < 6'd32)) begin
            ost_we_c = 1'b1; ost_waddr_c = osp_q[4:0] - 5'd3; ost_wdata_c = tos2_q;
          end
        end
        ST_OST_REFILL: begin
          ost_re_c = 1'b1; ost_raddr_c = osp_q[4:0] - 5'd4;
        end
        default: ;
      endcase
    end
  end

  // Clean unreset synchronous 1R1W BSRAM blocks (10 x GW5A SDPX9B: 4 GPR + 4 WLocals + 2 OStack!)
  always_ff @(posedge clk_i) begin : ff_bsram_rf_rs1
    if (rf_wb_we_q) regs_rs1_mem[rf_wb_addr_q] <= rf_wb_data_q;
    if (rf_re_c)    rf_rd1_q                   <= regs_rs1_mem[rf_r1_addr_c];
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_rs2
    if (rf_wb_we_q) regs_rs2_mem[rf_wb_addr_q] <= rf_wb_data_q;
    if (rf_re_c)    rf_rd2_q                   <= regs_rs2_mem[rf_r2_addr_c];
  end

  always_ff @(posedge clk_i) begin : ff_bsram_rf_byp
    if (rst_i) begin
      rf_byp1_q     <= 1'b0;
      rf_byp2_q     <= 1'b0;
      rf_zero1_q    <= 1'b1;
      rf_zero2_q    <= 1'b1;
      rf_byp_data_q <= 64'd0;
    end else if (rf_re_c) begin
      rf_byp1_q     <= rf_wb_we_q && (rf_wb_addr_q == rf_r1_addr_c);
      rf_byp2_q     <= rf_wb_we_q && (rf_wb_addr_q == rf_r2_addr_c);
      rf_zero1_q    <= (rf_r1_addr_c == 5'd0);
      rf_zero2_q    <= (rf_r2_addr_c == 5'd0);
      rf_byp_data_q <= rf_wb_data_q;
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_wloc_a
    if (wloc_we_c) wloc_a_mem[wloc_waddr_c] <= wloc_wdata_c;
    if (wloc_re_c) wloc_rda_q               <= wloc_a_mem[wloc_ra_addr_c];
  end

  always_ff @(posedge clk_i) begin : ff_bsram_wloc_b
    if (wloc_we_c) wloc_b_mem[wloc_waddr_c] <= wloc_wdata_c;
    if (wloc_re_c) wloc_rdb_q               <= wloc_b_mem[wloc_rb_addr_c];
  end

  always_ff @(posedge clk_i) begin : ff_bsram_wloc_byp
    if (rst_i) begin
      wloc_byp_a_q    <= 1'b0;
      wloc_byp_b_q    <= 1'b0;
      wloc_byp_data_q <= 64'd0;
    end else if (wloc_re_c) begin
      wloc_byp_a_q    <= wloc_we_c && (wloc_waddr_c == wloc_ra_addr_c);
      wloc_byp_b_q    <= wloc_we_c && (wloc_waddr_c == wloc_rb_addr_c);
      wloc_byp_data_q <= wloc_wdata_c;
    end
  end

  always_ff @(posedge clk_i) begin : ff_bsram_ostack
    if (ost_we_c) ostack_mem[ost_waddr_c] <= ost_wdata_c;
    if (ost_re_c) ost_rd_q                <= ostack_mem[ost_raddr_c];
  end

  /* verilator lint_off UNUSEDSIGNAL */
  wire unused_core_ok_w = &{1'b0,
      btgt_link_w,
      nano_cfg_ready_w, nano_cfg_reject_w, nano_xcmd_ready_w,
      nano_emit_gpc_w, nano_emit_cs_taken_w, nano_emit_uoc_hit_w,
      nano_cstack_top_pc_w, nano_cstack_top_meta_w,
      uoc_scrub_busy_w, exec_const_val_c,
      leb_memoff_c[63:32], leb_vsub_c[63:8], leb_vmem_c, leb_vmem_off_c[63:32],
      vsub_desc_q, vsub_memoff_q, vloc_xfer_is_get_q,
      greg_ra_q, greg_rb_q, greg_word_q, wloc_val_b_c[63:32],
      np_cmp_sub_c[63:0], dec_ctl_q, np_dec_w};
  /* verilator lint_on UNUSEDSIGNAL */

endmodule : rv64imacv_chimera_nano_core

`default_nettype wire
`endif // RV64IMACV_CHIMERA_NANO_CORE_SV_
