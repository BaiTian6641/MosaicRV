// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// mcu_core_pkg.sv -- Shared Types, CSR Addresses, Exception IDs & Pure Helpers
// for the Modular RV64IMACV + Chimera-Nano MCU Core (`rtl/mcu_core/`).
//
// Strictly ISA-Agnostic (`R01 == 0`): zero hardcoded external guest opcodes.
// ============================================================================

`ifndef MCU_CORE_PKG_SV_
`define MCU_CORE_PKG_SV_

package mcu_core_pkg;

  // MISA = RV64 (2<<62) | M(12) | I(8) | C(2) | A(0) (Honest RV64IMAC; experimental RVV integer/SIMD subset)
  localparam logic [63:0] MISA_VAL             = 64'h8000_0000_0000_1105;
  localparam logic [63:0] MSTATUS_RESET        = 64'h0000_0000_0000_1800; // MPP = M(3)
  localparam logic [6:0]  OP_CUSTOM0           = 7'b000_1011;
  localparam logic [31:0] INSN_WFI             = 32'h1050_0073;

  // Standard M-mode + RVV + FP CSRs
  localparam logic [11:0] CSR_FFLAGS           = 12'h001;
  localparam logic [11:0] CSR_FRM              = 12'h002;
  localparam logic [11:0] CSR_FCSR             = 12'h003;
  localparam logic [11:0] CSR_VSTART           = 12'h008;
  localparam logic [11:0] CSR_VXSAT            = 12'h009;
  localparam logic [11:0] CSR_VXRM             = 12'h00A;
  localparam logic [11:0] CSR_VCSR             = 12'h00F;
  localparam logic [11:0] CSR_MSTATUS          = 12'h300;
  localparam logic [11:0] CSR_MISA             = 12'h301;
  localparam logic [11:0] CSR_MIE              = 12'h304;
  localparam logic [11:0] CSR_MTVEC            = 12'h305;
  localparam logic [11:0] CSR_MSCRATCH         = 12'h340;
  localparam logic [11:0] CSR_MEPC             = 12'h341;
  localparam logic [11:0] CSR_MCAUSE           = 12'h342;
  localparam logic [11:0] CSR_MTVAL            = 12'h343;
  localparam logic [11:0] CSR_MIP              = 12'h344;
  localparam logic [11:0] CSR_MCYCLE           = 12'hB00;
  localparam logic [11:0] CSR_MINSTRET         = 12'hB02;
  localparam logic [11:0] CSR_CYCLE            = 12'hC00;
  localparam logic [11:0] CSR_TIME             = 12'hC01;
  localparam logic [11:0] CSR_INSTRET          = 12'hC02;
  localparam logic [11:0] CSR_VL               = 12'hC20;
  localparam logic [11:0] CSR_VTYPE            = 12'hC21;
  localparam logic [11:0] CSR_VLENB            = 12'hC22;
  localparam logic [11:0] CSR_MVENDORID        = 12'hF11;
  localparam logic [11:0] CSR_MARCHID          = 12'hF12;
  localparam logic [11:0] CSR_MIMPID           = 12'hF13;
  localparam logic [11:0] CSR_MHARTID          = 12'hF14;

  // Custom M-mode Chimera-Nano Container Supervisor CSRs (0x7C0..0x7DE)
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
  localparam logic [11:0] CSR_CHIM_GSUB_CFG    = 12'h7D0;
  localparam logic [11:0] CSR_CHIM_VSUB_CFG    = 12'h7D1;
  localparam logic [11:0] CSR_CHIM_VLOC_MASK   = 12'h7D2;
  localparam logic [11:0] CSR_CHIM_RET_SENT    = 12'h7D3;
  localparam logic [11:0] CSR_CHIM_VPU_PMU     = 12'h7D4;
  localparam logic [11:0] CSR_CHIM_UOC_HITS64  = 12'h7D5;
  localparam logic [11:0] CSR_CHIM_UOC_MISS64  = 12'h7D6;
  localparam logic [11:0] CSR_CHIM_CSTACK_OPS64= 12'h7D7;
  localparam logic [11:0] CSR_CHIM_OOB_TRAPS64 = 12'h7D8;
  localparam logic [11:0] CSR_BPU_PREDS64      = 12'h7D9;
  localparam logic [11:0] CSR_BPU_MISPREDS64   = 12'h7DA;
  localparam logic [11:0] CSR_CHIM_CODE_BASE   = 12'h7DB;
  localparam logic [11:0] CSR_CHIM_CF_BASE     = 12'h7DC;
  localparam logic [11:0] CSR_CHIM_FTBL_WR     = 12'h7DD;
  localparam logic [11:0] CSR_CHIM_ITBL_WR     = 12'h7DE;

  // Chimera custom synchronous exception causes (M-mode causes 20..27)
  localparam logic [63:0] EXC_CHIM_OOB         = 64'd20;
  localparam logic [63:0] EXC_CHIM_UNKNOWN_OP  = 64'd21;
  localparam logic [63:0] EXC_CHIM_CALL_TRAP   = 64'd23;
  localparam logic [63:0] EXC_CHIM_WDT         = 64'd26;
  localparam logic [63:0] EXC_CHIM_GUEST_RET   = 64'd27;

  // Machine Interrupt Causes (bit 63 = 1)
  localparam logic [63:0] IRQ_CAUSE_MSI        = 64'h8000_0000_0000_0003;
  localparam logic [63:0] IRQ_CAUSE_MTI        = 64'h8000_0000_0000_0007;
  localparam logic [63:0] IRQ_CAUSE_MEI        = 64'h8000_0000_0000_000B;

  // Top-Level MCU Core Coordination States
  typedef enum logic [2:0] {
    CORE_FETCH     = 3'd0,
    CORE_IFETCH_WB = 3'd1,
    CORE_NPIPE     = 3'd2,
    CORE_GUEST_FE  = 3'd3,
    CORE_EXEC      = 3'd4,
    CORE_WAIT_MD   = 3'd5,
    CORE_WAIT_LSU  = 3'd6,
    CORE_WAIT_VPU  = 3'd7
  } core_top_st_e;

  // Minimal Architectural Sideband accompanying Native RV64IMACBV fe_uop_insn32
  typedef struct packed {
    logic [3:0]  r1_bank;      // 0=Host, 1=Guest Work/Stack-RAT/Globals, 2..15=Call Frames 0..13
    logic [3:0]  r2_bank;
    logic [3:0]  rd_bank;
    logic        imm_override; // Override decoder imm with 64-bit imm_val
    logic [63:0] imm_val;
    logic        zext32;       // Zero-extend 32-bit writeback ({32'd0, res[31:0]})
    logic        cmp_to_rd;    // Write {63'd0, br_taken} from shared mosaic_branch_cmp to rd
    logic        cmp32;        // Compare low 32 bits (signed/unsigned per branch_funct)
    logic        is_linmem;    // Route eff_off + static_off + size through canonical I08 bounds guard
    logic        alu_ext_v;    // Canonical mosaic_alu ENABLE_FLAG_TAPS ext op valid
    logic [4:0]  alu_ext_op;   // EXT_ADD_CARRY / EXT_SUB_BORROW / EXT_ALU_FLAGS_*
    logic        alu_cin;      // Carry/borrow input to mosaic_alu
    logic [2:0]  wr_nzcv;      // 0=none, 1=ADD flags, 2=SUB flags, 3=NZ only, 4=bit0->C, 5=bit0->C+NZ
    logic        guest_commit; // Final uop of guest macro (increment minstret / guest_cnt)
  } fe_sideband_t;

  // Canonical mosaic_alu ENABLE_FLAG_TAPS extension encodings
  localparam logic [4:0] ALU_EXT_ADD_CARRY     = 5'd16;
  localparam logic [4:0] ALU_EXT_SUB_BORROW    = 5'd17;
  localparam logic [4:0] ALU_EXT_ALU_FLAGS_ADD = 5'd18;
  localparam logic [4:0] ALU_EXT_ALU_FLAGS_SUB = 5'd19;

  // Standard 32-bit RV64IMACBV Instruction Encoders (for pure microcode FE emission, R01 == 0)
  function automatic logic [31:0] rv_enc_r(
      input logic [6:0] f7, input logic [4:0] rs2, input logic [4:0] rs1,
      input logic [2:0] f3, input logic [4:0] rd,  input logic [6:0] opc
  );
    rv_enc_r = {f7, rs2, rs1, f3, rd, opc};
  endfunction

  function automatic logic [31:0] rv_enc_i(
      input logic [11:0] imm12, input logic [4:0] rs1,
      input logic [2:0]  f3,    input logic [4:0] rd, input logic [6:0] opc
  );
    rv_enc_i = {imm12, rs1, f3, rd, opc};
  endfunction

  function automatic logic [31:0] rv_enc_s(
      input logic [11:0] imm12, input logic [4:0] rs2, input logic [4:0] rs1,
      input logic [2:0]  f3,    input logic [6:0] opc
  );
    rv_enc_s = {imm12[11:5], rs2, rs1, f3, imm12[4:0], opc};
  endfunction

  function automatic logic [31:0] rv_enc_b(
      input logic [4:0] rs2, input logic [4:0] rs1, input logic [2:0] f3
  );
    rv_enc_b = {7'd0, rs2, rs1, f3, 5'd0, mosaic_pkg::OP_BRANCH};
  endfunction

  // =========================================================================
  // Inter-Stage Typed Structs
  // =========================================================================
  typedef struct packed {
    logic        valid;
    logic        taken;
    logic [63:0] target;
    logic [7:0]  ghr;
    logic [1:0]  bht_cnt;
    logic        is_call;
    logic        is_ret;
  } bpu_pred_t;

  typedef struct packed {
    logic        valid;
    logic [63:0] pc;
    logic [63:0] target;
    logic [63:0] link_pc;
    logic        taken;
    logic        is_cond;
    logic        is_call;
    logic        is_ret;
    logic        mispred;
    logic [7:0]  ghr;
    logic [1:0]  old_bht;
  } bpu_upd_t;

  typedef struct packed {
    logic                  valid;
    logic [63:0]           pc;
    logic [63:0]           next_pc;
    logic                  pred_taken;
    logic [63:0]           pred_tgt;
    logic [7:0]            pred_ghr;
    logic [1:0]            pred_cnt;
    logic [4:0]            rs1;
    logic [4:0]            rs2;
    logic [4:0]            rd;
    logic                  reg_write;
    logic                  uses_rs1;
    logic                  uses_imm;
    logic                  is_auipc;
    logic                  writes_link;
    logic                  is_branch;
    logic                  is_jal;
    logic                  is_jalr;
    logic [2:0]            branch_funct;
    mosaic_pkg::alu_op_e   alu_op;
    mosaic_pkg::mem_kind_e mem_kind;
    logic [2:0]            mem_size;
    logic                  mem_signed;
    logic [63:0]           imm;
    logic [63:0]           br_tgt;
  } id_to_ex_t;

  typedef struct packed {
    logic        valid;
    logic [63:0] pc;
    logic [63:0] alu_res;
    logic [63:0] agu_addr;
    logic [63:0] st_data;
    logic [7:0]  st_sel;
    logic        is_load;
    logic        is_store;
    logic [2:0]  mem_size;
    logic        mem_signed;
    logic        reg_write;
    logic [4:0]  rd;
    logic        redir;
    logic [63:0] redir_tgt;
  } ex_to_mem_t;

  typedef struct packed {
    logic                valid;
    logic                is_lr;
    logic                is_sc;
    logic                is_cas;
    logic [2:0]          size;
    mosaic_pkg::amo_op_e op;
  } amo_dec_t;

  typedef struct packed {
    logic        is_vset;
    logic        is_op;
    logic        is_ldst;
    logic        ldst_we;
    logic        ldst_strided;
    logic        ldst_whole;
    logic [1:0]  ldst_eew;
    logic [2:0]  aux_class;
    logic [2:0]  aux_sub;
    logic        is_fp;
    logic [1:0]  fp_fmt;
    logic [5:0]  op;
    logic [1:0]  form;
    logic        mask_en;
    logic        need_vs1;
    logic        need_src3;
    logic        writes_rd;
  } rvv_dec_t;

  typedef struct packed {
    logic                valid;
    logic                is_amo;
    logic                is_lr;
    logic                is_sc;
    logic                is_cas;
    logic                we;
    logic                is_split;
    logic                zext32;
    logic                i08_oob;
    logic [63:0]         adr;
    logic [63:0]         i08_tval;
    logic [63:0]         wdat;
    logic [63:0]         wdat_hi;
    logic [7:0]          sel;
    logic [7:0]          sel_hi;
    logic [2:0]          size;
    logic                is_signed;
    logic [2:0]          orig_off;
    logic [3:0]          rd_bank;
    logic [4:0]          rd;
    mosaic_pkg::amo_op_e amo_op;
    logic [63:0]         amo_operand;
  } lsu_scalar_req_t;

  typedef struct packed {
    logic        valid;
    logic        we;
    logic        fast128;
    logic        from_guest;
    logic        mask_en;
    logic [1:0]  eew;
    logic [4:0]  vreg;
    logic [63:0] addr;
    logic [63:0] stride;
    logic [4:0]  cnt;
    logic [4:0]  vstart;
    logic        i08_oob;
    logic [63:0] i08_tval;
    logic [63:0] guest_eff;
    logic [31:0] guest_off;
    logic        guest_wrap;
    logic        guest_chk2;
  } lsu_vmem_req_t;

  typedef struct packed {
    logic        valid;
    logic [2:0]  aux_class;
    logic [2:0]  aux_sub;
    logic        is_fp;
    logic        is_packed128;
    logic [1:0]  fp_fmt;
    logic [5:0]  op;
    logic [1:0]  form;
    logic [2:0]  vsew;
    logic [7:0]  vl;
    logic [6:0]  vstart;
    logic        mask_en;
    logic [4:0]  vd;
    logic [4:0]  vs1;
    logic [4:0]  vs2;
    logic [4:0]  vsrc3;
    logic        need_vs1;
    logic        need_src3;
    logic [63:0] scalar;
  } vpu_req_t;

  typedef struct packed {
    logic        valid;
    logic        save_guest_mode;
    logic        clear_wdt;
    logic        set_oob_seen;
    logic        set_wdt_seen;
    logic        set_ret_seen;
    logic        set_last_trap;
    logic [7:0]  last_trap;
    logic [63:0] epc;
    logic [63:0] cause;
    logic [63:0] tval;
  } trap_req_t;

  // =========================================================================
  // Pure Combinational Helper Functions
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

  function automatic logic [9:0] pre_extract_rs1_rs2(input logic [24:0] w25);
    logic [4:0]  r1, r2;
    logic [1:0]  q;
    logic [2:0]  f3;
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

  // Exact RVV 1.0 LMUL <= 1 VLMAX & legality check (VLEN=128)
  // Returns {legal[8], vlmax[7:0]}; rejects reserved bits, SEW>64, LMUL>1, or VLMAX==0.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [8:0] compute_vtype_vlmax(input logic [63:0] vtype_raw);
  /* verilator lint_on UNUSEDSIGNAL */
    logic [7:0] base_v;
    logic [7:0] eff_v;
    logic       ok_v;
    base_v = 8'd0;
    eff_v  = 8'd0;
    ok_v   = (vtype_raw[63:8] == 56'd0) && (vtype_raw[5:3] <= 3'd3);
    case (vtype_raw[5:3])
      3'd0:    base_v = 8'd16;
      3'd1:    base_v = 8'd8;
      3'd2:    base_v = 8'd4;
      3'd3:    base_v = 8'd2;
      default: base_v = 8'd0;
    endcase
    case (vtype_raw[2:0])
      3'b000:  eff_v = base_v;            // LMUL = 1
      3'b111:  eff_v = base_v >> 1;       // LMUL = 1/2
      3'b110:  eff_v = base_v >> 2;       // LMUL = 1/4
      3'b101:  eff_v = base_v >> 3;       // LMUL = 1/8
      default: begin eff_v = 8'd0; ok_v = 1'b0; end // LMUL > 1 or reserved -> vill=1
    endcase
    if (eff_v == 8'd0) ok_v = 1'b0;
    compute_vtype_vlmax = {ok_v, ok_v ? eff_v : 8'd0};
  endfunction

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

endpackage : mcu_core_pkg

`endif // MCU_CORE_PKG_SV_
