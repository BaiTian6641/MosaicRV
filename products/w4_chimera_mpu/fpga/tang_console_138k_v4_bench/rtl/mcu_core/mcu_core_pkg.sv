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

  // MISA = RV64 (2<<62) | M(12) | I(8) | F(5) | C(2) | B(1) | A(0)
  // (Honest RV64IMACBF + Zfh + Zfbfmin + Zicond; V bit cleared since VEC_FP64_MODE=0)
  // When MMU_EN=1, also advertises S(18) and U(20) privilege modes.
  localparam logic [63:0] MISA_VAL             = 64'h8000_0000_0000_1127;
  localparam logic [63:0] MISA_VAL_MMU         = 64'h8000_0000_0014_1127;
  localparam logic [63:0] MSTATUS_RESET        = 64'h0000_0000_0000_3A00; // MPP=M(3), FS=Initial(1), VS=Initial(1)
  localparam logic [63:0] MSTATUS_RESET_MMU    = 64'h0000_000A_0000_3A00; // SXL=2, UXL=2, MPP=M(3), FS=Initial, VS=Initial
  localparam logic [1:0]  PRIV_U               = 2'b00;
  localparam logic [1:0]  PRIV_S               = 2'b01;
  localparam logic [1:0]  PRIV_M               = 2'b11;
  localparam logic [6:0]  OP_CUSTOM0           = 7'b000_1011;
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [6:0]  OP_SUPER             = 7'b010_1011;

  // ISA-Agnostic Fill-Time Super-Op Kinds (`ir[9:7]` when `ir[6:0] == OP_SUPER`)
  localparam logic [2:0]  SUP_PAIR_RR          = 3'd0; // 2-push symbolic cache {regA, regB}
  localparam logic [2:0]  SUP_PAIR_RI          = 3'd1; // 2-push symbolic cache {regA, imm32}
  localparam logic [2:0]  SUP_ALU_RR           = 3'd2; // 3-operand reg-reg ALU/MUL/CMP/ROT (+ optional set/tee)
  localparam logic [2:0]  SUP_ALU_RI           = 3'd3; // 3-operand reg-imm ALU/CMP/ROT/MOV (+ optional set/tee)
  localparam logic [2:0]  SUP_MEM_LD           = 3'd4; // Fused sandbox linear-memory load (+ optional index & set)
  localparam logic [2:0]  SUP_MEM_ST           = 3'd5; // Fused sandbox linear-memory store (reg or small imm)
  localparam logic [2:0]  SUP_CMP_BR           = 3'd6; // Fused compare-and-branch (reg-reg / reg-imm / eqz / nez)
  localparam logic [2:0]  SUP_MRK_RUN          = 3'd7; // Collapsed multi-marker block-enter / block-exit run (2..7)
  /* verilator lint_on UNUSEDPARAM */
  localparam logic [31:0] INSN_WFI             = 32'h1050_0073;
  localparam logic [31:0] INSN_SRET            = 32'h1020_0073;

  // Standard M-mode + S-mode + RVV + FP CSRs
  localparam logic [11:0] CSR_FFLAGS           = 12'h001;
  localparam logic [11:0] CSR_FRM              = 12'h002;
  localparam logic [11:0] CSR_FCSR             = 12'h003;
  localparam logic [11:0] CSR_VSTART           = 12'h008;
  localparam logic [11:0] CSR_VXSAT            = 12'h009;
  localparam logic [11:0] CSR_VXRM             = 12'h00A;
  localparam logic [11:0] CSR_VCSR             = 12'h00F;
  localparam logic [11:0] CSR_SSTATUS          = 12'h100;
  localparam logic [11:0] CSR_SIE              = 12'h104;
  localparam logic [11:0] CSR_STVEC            = 12'h105;
  localparam logic [11:0] CSR_SCOUNTEREN       = 12'h106;
  localparam logic [11:0] CSR_SENVCFG          = 12'h10A;
  localparam logic [11:0] CSR_SSCRATCH         = 12'h140;
  localparam logic [11:0] CSR_SEPC             = 12'h141;
  localparam logic [11:0] CSR_SCAUSE           = 12'h142;
  localparam logic [11:0] CSR_STVAL            = 12'h143;
  localparam logic [11:0] CSR_SIP              = 12'h144;
  localparam logic [11:0] CSR_SATP             = 12'h180;
  localparam logic [11:0] CSR_MSTATUS          = 12'h300;
  localparam logic [11:0] CSR_MISA             = 12'h301;
  localparam logic [11:0] CSR_MEDELEG          = 12'h302;
  localparam logic [11:0] CSR_MIDELEG          = 12'h303;
  localparam logic [11:0] CSR_MIE              = 12'h304;
  localparam logic [11:0] CSR_MTVEC            = 12'h305;
  localparam logic [11:0] CSR_MCOUNTEREN       = 12'h306;
  localparam logic [11:0] CSR_MENVCFG          = 12'h30A;
  localparam logic [11:0] CSR_MCOUNTINHIBIT    = 12'h320;
  localparam logic [11:0] CSR_MSCRATCH         = 12'h340;
  localparam logic [11:0] CSR_MEPC             = 12'h341;
  localparam logic [11:0] CSR_MCAUSE           = 12'h342;
  localparam logic [11:0] CSR_MTVAL            = 12'h343;
  localparam logic [11:0] CSR_MIP              = 12'h344;
  localparam logic [11:0] CSR_PMPCFG0          = 12'h3A0;
  localparam logic [11:0] CSR_PMPADDR0         = 12'h3B0;
  localparam logic [11:0] CSR_PMPADDR7         = 12'h3B7;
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
  localparam logic [11:0] CSR_MCONFIGPTR       = 12'hF15;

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
  // v4.5 Zero-Dark-Silicon Power Gating, Hybrid DTCM & Disaggregated FP PMU CSRs
  localparam logic [11:0] CSR_MCU_PWR_STAT     = 12'h7DF;
  localparam logic [11:0] CSR_FP_OPS64         = 12'h7E0;
  localparam logic [11:0] CSR_FP_DUAL64        = 12'h7E1;
  // v5.3 A0 Hardening: Explicit Guest Code/CF Region Limits & Posted STB Bus-Error Status
  localparam logic [11:0] CSR_CHIM_CODE_LIM    = 12'h7E2;
  localparam logic [11:0] CSR_CHIM_CF_LIM      = 12'h7E3;
  localparam logic [11:0] CSR_MCU_BUS_ERR      = 12'h7E4;
  // v3.2 Chimera-Nano 4-CSR RTOS Context Block (32 B: 0x7C0, 0x7C7..0x7C9) &
  // Extended Dynamic Script / Post-Silicon Errata Patch CSRs (0x7CA..0x7D6, 0xFC1)
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [11:0] CSR_CHIM_USTATE      = 12'h7C7;
  localparam logic [11:0] CSR_CHIM_SP_BOUND    = 12'h7C8;
  localparam logic [11:0] CSR_CHIM_VM_CTX      = 12'h7C9;
  localparam logic [11:0] CSR_CHIM_HELPER_BASE = 12'h7CA;
  localparam logic [11:0] CSR_CHIM_OBJ_CFG     = 12'h7CB;
  localparam logic [11:0] CSR_CHIM_TAG_CFG0    = 12'h7CC;
  localparam logic [11:0] CSR_CHIM_TAG_CFG1    = 12'h7CD;
  localparam logic [11:0] CSR_CHIM_TAG_CFG2    = 12'h7CE;
  localparam logic [11:0] CSR_CHIM_TAG_CFG3    = 12'h7CF;
  localparam logic [11:0] CSR_CHIM_IC_FILL     = 12'h7D0;
  localparam logic [11:0] CSR_CHIM_IC_INV      = 12'h7D1;
  localparam logic [11:0] CSR_CHIM_SAFEPOINT   = 12'h7D2;
  localparam logic [11:0] CSR_CHIM_SP_HI_BOUND = 12'h7D3;
  localparam logic [11:0] CSR_CHIM_PATCH_CTRL  = 12'h7D4;
  localparam logic [11:0] CSR_CHIM_PATCH_DATA  = 12'h7D5;
  localparam logic [11:0] CSR_CHIM_PATCH_IDX   = 12'h7D6;
  /* verilator lint_on UNUSEDPARAM */
  localparam logic [11:0] CSR_CHIM_PATCH_STAT  = 12'hFC1;

  // v3.2 U/S/M Runtime CSR Aliases (addr[9:8] == 2'b00 -> accessible in U/S/M under MMU_EN=1,
  // matching Omni `mosaic_chimera_v32_pkg` 0x805..0x808 while keeping 0x7C0..0x7D6 strictly M-only!)
  localparam logic [11:0] CSR_CHIM_U_VM_CTX      = 12'h805;
  localparam logic [11:0] CSR_CHIM_U_HELPER_BASE = 12'h806;
  localparam logic [11:0] CSR_CHIM_U_IC_FILL     = 12'h807;
  localparam logic [11:0] CSR_CHIM_U_IC_INV      = 12'h808;

  // v5.5 L1D Cache & Micro-MMU/TLB 64-Bit Hardware PMU CSRs (0x7E5..0x7EA)
  localparam logic [11:0] CSR_L1D_PMU_HITS64   = 12'h7E5;
  localparam logic [11:0] CSR_L1D_PMU_MISS64   = 12'h7E6;
  localparam logic [11:0] CSR_MMU_PMU_HITS64   = 12'h7E7;
  localparam logic [11:0] CSR_MMU_PMU_MISS64   = 12'h7E8;
  localparam logic [11:0] CSR_MMU_PMU_WALKS64  = 12'h7E9;
  localparam logic [11:0] CSR_MMU_PMU_FAULT64  = 12'h7EA;

  // Canonical IEEE-754 FP Formats & Disaggregated Lane Operations (matches mcu_fp_lane.sv)
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [1:0]  FP_FMT_D             = 2'd0;
  /* verilator lint_on UNUSEDPARAM */
  localparam logic [1:0]  FP_FMT_S             = 2'd1;
  localparam logic [1:0]  FP_FMT_H             = 2'd2;
  localparam logic [1:0]  FP_FMT_BF16          = 2'd3;

  localparam logic [4:0]  FOP_ADD              = 5'd0;
  localparam logic [4:0]  FOP_SUB              = 5'd1;
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [4:0]  FOP_RSUB             = 5'd2;
  /* verilator lint_on UNUSEDPARAM */
  localparam logic [4:0]  FOP_MUL              = 5'd3;
  localparam logic [4:0]  FOP_MADD             = 5'd4;
  localparam logic [4:0]  FOP_MSUB             = 5'd5;
  localparam logic [4:0]  FOP_NMADD            = 5'd6;
  localparam logic [4:0]  FOP_NMSUB            = 5'd7;
  localparam logic [4:0]  FOP_MIN              = 5'd8;
  localparam logic [4:0]  FOP_MAX              = 5'd9;
  localparam logic [4:0]  FOP_SGNJ             = 5'd10;
  localparam logic [4:0]  FOP_SGNJN            = 5'd11;
  localparam logic [4:0]  FOP_SGNJX            = 5'd12;
  localparam logic [4:0]  FOP_FEQ              = 5'd13;
  localparam logic [4:0]  FOP_FNE              = 5'd14;
  localparam logic [4:0]  FOP_FLT              = 5'd15;
  localparam logic [4:0]  FOP_FLE              = 5'd16;
  localparam logic [4:0]  FOP_FGT              = 5'd17;
  localparam logic [4:0]  FOP_FGE              = 5'd18;
  localparam logic [4:0]  FOP_CLASS            = 5'd19;
  localparam logic [4:0]  FOP_MV_X             = 5'd20;
  localparam logic [4:0]  FOP_MV_F             = 5'd21;
  localparam logic [4:0]  FOP_CVT_FI           = 5'd22;
  localparam logic [4:0]  FOP_CVT_IF           = 5'd23;
  localparam logic [4:0]  FOP_CVT_FF           = 5'd24;
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [4:0]  FOP_ABS              = 5'd25;
  localparam logic [4:0]  FOP_NEG              = 5'd26;
  /* verilator lint_on UNUSEDPARAM */

  // Chimera custom synchronous exception causes (M-mode causes 20..27)
  localparam logic [63:0] EXC_CHIM_OOB         = 64'd20;
  localparam logic [63:0] EXC_CHIM_UNKNOWN_OP  = 64'd21;
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [63:0] EXC_CHIM_CALL_TRAP   = 64'd23;
  localparam logic [63:0] EXC_CHIM_STACK_OVF   = 64'd24;
  localparam logic [63:0] EXC_CHIM_STACK_UDF   = 64'd25;
  localparam logic [63:0] EXC_CHIM_GUEST_RET   = 64'd27;
  /* verilator lint_on UNUSEDPARAM */
  localparam logic [63:0] EXC_CHIM_WDT         = 64'd26;

  // Machine & Supervisor Interrupt Causes (bit 63 = 1)
  localparam logic [63:0] IRQ_CAUSE_SSI        = 64'h8000_0000_0000_0001;
  localparam logic [63:0] IRQ_CAUSE_MSI        = 64'h8000_0000_0000_0003;
  localparam logic [63:0] IRQ_CAUSE_STI        = 64'h8000_0000_0000_0005;
  localparam logic [63:0] IRQ_CAUSE_MTI        = 64'h8000_0000_0000_0007;
  localparam logic [63:0] IRQ_CAUSE_SEI        = 64'h8000_0000_0000_0009;
  localparam logic [63:0] IRQ_CAUSE_MEI        = 64'h8000_0000_0000_000B;

  // Top-Level MCU Core Coordination States
  typedef enum logic [3:0] {
    CORE_FETCH     = 4'd0,
    CORE_IFETCH_WB = 4'd1,
    CORE_NPIPE     = 4'd2,
    CORE_GUEST_FE  = 4'd3,
    CORE_EXEC      = 4'd4,
    CORE_WAIT_MD   = 4'd5,
    CORE_WAIT_LSU  = 4'd6,
    CORE_WAIT_VPU  = 4'd7,
    CORE_EXEC_WB   = 4'd8,
    CORE_WAIT_FP   = 4'd9
  } core_top_st_e;

  // Minimal Architectural Sideband accompanying Native RV64IMACBV fe_uop_insn32
  typedef struct packed {
    logic [3:0]  r1_bank;         // 0=Host, 1=Guest Work/Stack-RAT/Globals, 2..15=Call Frames 0..13
    logic [3:0]  r2_bank;
    logic [3:0]  rd_bank;
    logic        imm_override;    // Override decoder imm with 64-bit imm_val
    logic [63:0] imm_val;
    logic        zext32;          // Zero-extend 32-bit writeback ({32'd0, res[31:0]})
    logic        cmp_to_rd;       // Write {63'd0, br_taken} from shared mosaic_branch_cmp to rd
    logic        cmp32;           // Compare low 32 bits (signed/unsigned per branch_funct)
    logic        cmp_imm_swap;    // Swap imm onto rs1 side of mosaic_branch_cmp (or st_imm_data on is_linmem store!)
    logic        is_linmem;       // Route eff_off + static_off + size through canonical I08 bounds guard
    logic        linmem_idx_en;   // 1 = add scaled index register to linear-memory eff_off in EX AGU
    logic        linmem_idx_p1;   // 0 = index reg in Pipe-0 rs2 (loads), 1 = index reg in Pipe-1 rs1 (stores)
    logic [1:0]  linmem_idx_sh;   // Left-shift scale (0..3) applied to index register in EX AGU
    logic        alu_ext_v;       // Canonical mosaic_alu ENABLE_FLAG_TAPS ext op valid
    logic [4:0]  alu_ext_op;      // EXT_ADD_CARRY / EXT_SUB_BORROW / EXT_ALU_FLAGS_*
    logic        alu_cin;         // Carry/borrow input to mosaic_alu
    logic [2:0]  wr_nzcv;         // 0=none, 1=ADD ext, 2=SUB ext, 3=NZ, 4=bit0->C, 5=1-uop shift C(+NZ), 6=bit31->C+NZ, 7=fast 1-cyc ADD/SUB 4-flag
    logic        guest_commit;    // Final uop of guest macro #0 (increment minstret / guest_cnt)
    logic        guest_commit2;   // Fused/folded 2nd guest macro retires on Pipe-0 simultaneously
    logic        guest_commit3;   // Fused/folded 3rd guest macro retires on Pipe-0 simultaneously
    logic [2:0]  guest_extra_ret; // Additional collapsed guest ops retired on Pipe-0 (0..5)
    logic [1:0]  cap_kind;        // 0=none, 1=CAP_PC, 2=CAP_SH, 3=CAP_SPILL (pure-FF MEM/WB pipe capture)
    // Speculative Guest Conditional Branch Verification Sideband (shared u_bpu + EX resolver!)
    logic        g_br_chk;        // 1 = EX-stage speculative guest conditional branch check
    logic [1:0]  g_br_kind;       // 0=GBR_CMP (u_br_cmp), 1=GBR_MEM_NZCV, 2=GBR_EX_NZCV (fused!)
    logic [3:0]  g_br_cc;         // 4-bit condition code for eval_cond4
    logic        g_br_inv;        // Invert u_br_cmp polarity (branch-on-false structured cond)
    logic        g_br_use_fe_tgt; // Use registered FE gcstk target in EX instead of g_br_tgt
    logic        g_br_pred_tkn;   // Predicted taken/not-taken from shared u_bpu / static BTFNT
    logic [31:0] g_br_tgt;        // Known taken target PC (when !g_br_use_fe_tgt)
    logic [31:0] g_br_next_pc;    // Exact fallthrough PC after this op/fused pair
    // Zero-stall EX-stage predication (R01 == 0: gates rd_we & wr_nzcv via live NZCV!)
    logic        pred_en;
    logic [3:0]  pred_cc;
    logic        p0_is_younger_swap; // 1 = Opt 3 T2-SWAP hoisted younger Pipe-0 LD/ST ahead of older Pipe-1
  } fe_sideband_t;

  // Compact Sideband for Guest Sidecar Pipe-1 (`u_p1_alu`, 0 memory/branch/mul/CSR!)
  typedef struct packed {
    logic [3:0]  r1_bank;
    logic [3:0]  r2_bank;
    logic [3:0]  rd_bank;
    logic        imm_override;
    logic        imm_sext64;      // 1=sign-extend imm_val[31:0] to 64b, 0=zero-extend
    logic [31:0] imm_val;
    logic        zext32;
    logic [2:0]  wr_nzcv;         // 0=none, 3=NZ only, 5=shift C+NZ, 7=fast 1-cyc ADD/SUB 4-flag
    logic        guest_commit;
    logic [1:0]  guest_extra_ret; // Additional collapsed guest ops retired on Pipe-1 (0..3)
    logic        spec_guard;      // Opt 5 inline branch-guard: squash Pipe-1 in EX if Pipe-0 branch mispredicts!
  } fe_p1_sb_t;

  // Guest EX Branch Check Kinds
  /* verilator lint_off UNUSEDPARAM */
  localparam logic [1:0] GBR_CMP      = 2'd0;
  localparam logic [1:0] GBR_MEM_NZCV = 2'd1;
  localparam logic [1:0] GBR_EX_NZCV  = 2'd2;
  localparam logic [1:0] GBR_RAS      = 2'd3;

  // Pipelined Chimera-FE Capture Tags (`cap_kind`)
  localparam logic [1:0] FE_CAP_NONE  = 2'd0;
  localparam logic [1:0] FE_CAP_PC    = 2'd1;
  localparam logic [1:0] FE_CAP_SH    = 2'd2;
  localparam logic [1:0] FE_CAP_SPILL = 2'd3;

  // Canonical mosaic_alu ENABLE_FLAG_TAPS extension encodings
  localparam logic [4:0] ALU_EXT_ADD_CARRY     = 5'd16;
  localparam logic [4:0] ALU_EXT_SUB_BORROW    = 5'd17;
  localparam logic [4:0] ALU_EXT_ALU_FLAGS_ADD = 5'd18;
  localparam logic [4:0] ALU_EXT_ALU_FLAGS_SUB = 5'd19;
  /* verilator lint_on UNUSEDPARAM */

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
  // Inter-Stage Typed Structs (Canonical MCU_PRED BPU + W1.5 Dual-Issue!)
  // =========================================================================
  typedef struct packed {
    logic        valid;
    logic        taken;
    logic [63:0] target;
    logic [15:0] ghr;
    logic        btb_hit;
    logic        btb_way;
    logic [1:0]  bht_cnt;
    logic [1:0]  prov;
    logic        alt_diff;
    logic [2:0]  t1_ctr;
    logic [2:0]  t2_ctr;
    logic        t1_u;
    logic        t2_u;
    logic        is_cond;
    logic        is_call;
    logic        is_ret;
  } bpu_pred_t;

  typedef struct packed {
    logic        valid;
    logic        is_guest;
    logic [63:0] pc;
    logic [63:0] target;
    logic [63:0] link_pc;
    logic        taken;
    logic        is_ctrl;
    logic        is_cond;
    logic        is_call;
    logic        is_ret;
    logic        is_indir;
    logic        mispred;
    logic [15:0] ghr;
    logic        btb_hit;
    logic        btb_way;
    logic [1:0]  old_bht;
    logic [1:0]  prov;
    logic        alt_diff;
    logic [2:0]  t1_ctr;
    logic [2:0]  t2_ctr;
    logic        t1_u;
    logic        t2_u;
  } bpu_upd_t;

  typedef struct packed {
    logic                  valid;
    logic [63:0]           pc;
    logic [63:0]           next_pc;
    logic                  pred_taken;
    logic [63:0]           pred_tgt;
    logic [15:0]           pred_ghr;
    logic                  pred_btb_hit;
    logic                  pred_btb_way;
    logic [1:0]            pred_cnt;
    logic [1:0]            pred_prov;
    logic                  pred_alt_diff;
    logic [2:0]            pred_t1_ctr;
    logic [2:0]            pred_t2_ctr;
    logic                  pred_t1_u;
    logic                  pred_t2_u;
    logic [3:0]            r1_bank;
    logic [3:0]            r2_bank;
    logic [3:0]            rd_bank;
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
    logic                  is_mul;
    logic                  is_muldiv;
    mosaic_pkg::md_op_e    md_op;
    logic                  md_w;
    mosaic_pkg::mem_kind_e mem_kind;
    logic [2:0]            mem_size;
    logic                  mem_signed;
    logic [63:0]           imm;
    logic [63:0]           br_tgt;
    // Canonical W1.5 Sidecar Pipe-1 Payload (Unified Host Bank-0 + Guest Banks 1..15!)
    logic                  p1_valid;
    logic                  p1_reg_write;
    logic                  p1_uses_rs1;
    logic                  p1_uses_imm;
    logic                  p1_is_auipc;
    logic [3:0]            p1_r1_bank;
    logic [3:0]            p1_r2_bank;
    logic [3:0]            p1_rd_bank;
    logic [4:0]            p1_rs1;
    logic [4:0]            p1_rs2;
    logic [4:0]            p1_rd;
    logic [63:0]           p1_imm;
    mosaic_pkg::alu_op_e   p1_alu_op;
    logic                  p1_zext32;
    logic [2:0]            p1_wr_nzcv;
    logic                  p1_guest_commit;
    logic [1:0]            p1_guest_extra_ret;
    logic                  p1_spec_guard;
    // Pipelined Chimera-Nano Shared-Backend Sideband (0 when Native!)
    logic                  from_guest;
    logic                  zext32;
    logic                  cmp_to_rd;
    logic                  cmp32;
    logic                  cmp_imm_swap;
    logic                  is_linmem;
    logic                  linmem_idx_en;
    logic                  linmem_idx_p1;
    logic [1:0]            linmem_idx_sh;
    logic [31:0]           linmem_off;
    logic                  alu_ext_v;
    logic [4:0]            alu_ext_op;
    logic                  alu_cin;
    logic [2:0]            wr_nzcv;
    logic                  guest_commit;
    logic                  guest_commit2;
    logic                  guest_commit3;
    logic [2:0]            guest_extra_ret;
    logic [1:0]            cap_kind;
    logic                  g_br_chk;
    logic [1:0]            g_br_kind;
    logic [3:0]            g_br_cc;
    logic                  g_br_inv;
    logic                  g_br_use_fe_tgt;
    logic                  pred_en;
    logic [3:0]            pred_cc;
    logic                  p0_is_younger_swap;
    // Disaggregated Scalar FPU (`RV64F + Zfh + Zfbfmin`, Pipe-0 + Pipe-1!)
    logic                  is_fp_ld;
    logic                  is_fp_st;
    logic                  fp_is_h;
    logic                  is_fp_alu;
    logic                  is_fp_ds;
    logic                  fp_ds_sqrt;
    logic [4:0]            fp_op;
    logic [1:0]            fp_src_fmt;
    logic [1:0]            fp_dst_fmt;
    logic [2:0]            fp_rm;
    logic [4:0]            fp_rd;
    logic [4:0]            fp_rs1;
    logic [4:0]            fp_rs2;
    logic [4:0]            fp_rs3;
    logic                  fp_src1_fp;
    logic                  fp_src2_fp;
    logic                  fp_src3_fp;
    logic                  fp_dst_fp;
    logic                  fp_cvt_is64;
    logic                  fp_cvt_signed;
    logic                  fp_mod_fs;
    // Pipe-1 Disaggregated Scalar FP Slot (executes on Lane 1 concurrently with Pipe-0!)
    logic                  p1_is_fp;
    logic [4:0]            p1_fp_op;
    logic [1:0]            p1_fp_fmt;
    logic [2:0]            p1_fp_rm;
    logic [4:0]            p1_fp_rd;
    logic [4:0]            p1_fp_rs1;
    logic [4:0]            p1_fp_rs2;
    logic [4:0]            p1_fp_rs3;
    logic                  p1_fp_src2_fp;
    logic                  p1_fp_src3_fp;
  } id_to_ex_t;

  typedef struct packed {
    logic        valid;
    logic        is_mul;
    logic        l0_probed;
    logic        l0_hit;
    logic [63:0] pc;
    logic [63:0] alu_res;
    logic [63:0] agu_addr;
    logic [63:0] st_data;
    logic [7:0]  st_sel;
    logic        is_load;
    logic        is_store;
    logic        is_fp_ld;
    logic        fp_is_h;
    logic [2:0]  mem_size;
    logic        mem_signed;
    logic        reg_write;
    logic [3:0]  rd_bank;
    logic [4:0]  rd;
    // Canonical W1.5 Sidecar Pipe-1 Retire Payload (Host Bank-0 + Guest Banks 1..15!)
    logic        p1_valid;
    logic        p1_reg_write;
    logic [3:0]  p1_rd_bank;
    logic [4:0]  p1_rd;
    logic [63:0] p1_alu_res;
    logic        p1_guest_commit;
    logic [1:0]  p1_guest_extra_ret;
    // Guest flags
    logic        from_guest;
    logic        zext32;
    logic        guest_commit;
    logic        guest_commit2;
    logic        guest_commit3;
    logic [2:0]  guest_extra_ret;
    logic [1:0]  cap_kind;
    logic        p0_is_younger_swap;
  } ex_to_mem_t;

  // Decoded Scalar FP Instruction (`RV64F + Zfh + Zfbfmin`)
  typedef struct packed {
    logic        valid;        // Legal scalar F/Zfh/Zfbfmin instruction
    logic        is_fp_insn;   // Any scalar FP opcode (incl. illegal D/bad-rm) for FS==Off check
    logic        is_load;      // FLW / FLH
    logic        is_store;     // FSW / FSH
    logic        is_alu;       // Executes on mcu_fp_lane (0 or 1)
    logic        is_divsqrt;   // Executes on shared non-blocking mcu_fp_divsqrt
    logic        is_sqrt;
    logic        is_npipe_ok;  // Eligible for zero-drain NPIPE execution (dst_fp || is_load || is_store)
    logic        is_p1_ok;     // Eligible for Pipe-1 disaggregated execution on Lane 1
    logic [4:0]  op;           // FOP_*
    logic [1:0]  src_fmt;      // FP_FMT_S / H / BF16
    logic [1:0]  dst_fmt;      // FP_FMT_S / H / BF16
    logic [2:0]  rm;           // Resolved rounding mode (0..4)
    logic [4:0]  rd;
    logic [4:0]  rs1;
    logic [4:0]  rs2;
    logic [4:0]  rs3;
    logic        src1_fp;
    logic        src2_fp;
    logic        src3_fp;
    logic        dst_fp;
    logic        cvt_is64;
    logic        cvt_signed;
    logic        mod_fs;       // Sets mstatus.FS = Dirty
    logic [2:0]  mem_size;     // SZ_WORD (FLW/FSW) or SZ_HALF (FLH/FSH)
    logic [63:0] imm;          // Sign-extended I/S offset for FLW/FLH/FSW/FSH
  } fp_dec_t;

  // Disaggregated Scalar FP Execution Request / Response (Core <-> u_vpu_128 Lanes 0/1 & DivSqrt)
  typedef struct packed {
    logic        valid;
    logic [4:0]  op;
    logic [1:0]  src_fmt;
    logic [1:0]  dst_fmt;
    logic [2:0]  rm;
    logic [31:0] a;
    logic [31:0] b;
    logic [31:0] c;
    logic [63:0] int_a;
    logic        cvt_is64;
    logic        cvt_signed;
    logic [4:0]  rd;
    logic        dst_fp;
    logic        mod_fs;
    logic        is_guest;
  } fp_lane_req_t;

  typedef struct packed {
    logic        valid;
    logic [63:0] data;
    logic [4:0]  fflags;
    logic [4:0]  rd;
    logic [1:0]  dst_fmt;
    logic        dst_fp;
    logic        mod_fs;
    logic        is_guest;
  } fp_lane_rsp_t;

  typedef struct packed {
    logic        valid;
    logic        is_sqrt;
    logic [1:0]  fmt;
    logic [2:0]  rm;
    logic [31:0] a;
    logic [31:0] b;
    logic [4:0]  rd;
    logic        is_guest;
  } fp_ds_req_t;

  typedef struct packed {
    logic        valid;
    logic [31:0] data;
    logic [4:0]  fflags;
    logic [4:0]  rd;
    logic [1:0]  fmt;
    logic        is_guest;
  } fp_ds_rsp_t;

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
    logic                is_casq;
    logic                we;
    logic                is_split;
    logic                zext32;
    logic                i08_oob;
    logic [63:0]         adr;
    logic [63:0]         i08_tval;
    logic [63:0]         wdat;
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

  // Canonical RV64B (Zba/Zbb/Zbs) + Zicond Decode Overlay (matches w1_chimera_mcu_top!)
  function automatic mosaic_pkg::decode_ctl_t apply_rvb_zicond_dec(
      input logic [31:0]             insn,
      input logic                    insn16,
      input mosaic_pkg::decode_ctl_t base_ctl
  );
    mosaic_pkg::decode_ctl_t c;
    logic [6:0] opc_v, f7_v;
    logic [5:0] f6_v;
    logic [2:0] f3_v;
    logic [4:0] rs1_v, rs2_v, rd_v;
    logic       ok_v, use_rs2_v, use_imm_v;
    mosaic_pkg::alu_op_e aop_v;
    logic [63:0] imm_v;

    c         = base_ctl;
    opc_v     = insn[6:0];
    f7_v      = insn[31:25];
    f6_v      = insn[31:26];
    f3_v      = insn[14:12];
    rs1_v     = insn[19:15];
    rs2_v     = insn[24:20];
    rd_v      = insn[11:7];
    ok_v      = 1'b0;
    use_rs2_v = 1'b0;
    use_imm_v = 1'b0;
    aop_v     = mosaic_pkg::ALU_ADD;
    imm_v     = 64'd0;

    if (!insn16 && !base_ctl.valid) begin
      if (opc_v == mosaic_pkg::OP_MUL_DIV) begin
        case (f7_v)
          7'b0010000: begin // Zba sh{1,2,3}add
            use_rs2_v = 1'b1;
            case (f3_v)
              3'b010: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_SH1ADD; end
              3'b100: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_SH2ADD; end
              3'b110: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_SH3ADD; end
              default: ;
            endcase
          end
          7'b0100000: begin // Zbb andn/orn/xnor
            use_rs2_v = 1'b1;
            case (f3_v)
              3'b111: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_ANDN; end
              3'b110: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_ORN;  end
              3'b100: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_XNOR; end
              default: ;
            endcase
          end
          7'b0000101: begin // Zbb min/minu/max/maxu + Zbc clmul/clmulr/clmulh
            use_rs2_v = 1'b1;
            case (f3_v)
              3'b001: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_ADD;  end // Zbc clmul (routed via ext_op_i=0)
              3'b010: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_ADD;  end // Zbc clmulr (routed via ext_op_i=2)
              3'b011: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_ADD;  end // Zbc clmulh (routed via ext_op_i=1)
              3'b100: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_MIN;  end
              3'b101: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_MINU; end
              3'b110: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_MAX;  end
              3'b111: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_MAXU; end
              default: ;
            endcase
          end
          7'b0110000: begin // Zbb rol/ror
            use_rs2_v = 1'b1;
            if (f3_v == 3'b001)      begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_ROL; end
            else if (f3_v == 3'b101) begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_ROR; end
          end
          7'b0010100: if (f3_v == 3'b001) begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_BSET; use_rs2_v = 1'b1; end
          7'b0100100: begin
            use_rs2_v = 1'b1;
            if (f3_v == 3'b001)      begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_BCLR; end
            else if (f3_v == 3'b101) begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_BEXT; end
          end
          7'b0110100: if (f3_v == 3'b001) begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_BINV; use_rs2_v = 1'b1; end
          7'b0000111: begin // Zicond czero.eqz / czero.nez
            use_rs2_v = 1'b1;
            if (f3_v == 3'b101)      begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_CZERO_EQZ; end
            else if (f3_v == 3'b111) begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_CZERO_NEZ; end
          end
          default: ;
        endcase
      end else if (opc_v == mosaic_pkg::OP_IMM) begin
        case (f6_v)
          6'b011000: begin
            if (f3_v == 3'b101) begin
              ok_v = 1'b1; aop_v = mosaic_pkg::ALU_RORI; use_imm_v = 1'b1; imm_v = {58'd0, insn[25:20]};
            end else if (f3_v == 3'b001) begin
              case (insn[25:20])
                6'd0: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_CLZ;    end
                6'd1: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_CTZ;    end
                6'd2: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_CPOP;   end
                6'd4: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_SEXT_B; end
                6'd5: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_SEXT_H; end
                default: ;
              endcase
            end
          end
          6'b001010: begin
            if (f3_v == 3'b001) begin
              ok_v = 1'b1; aop_v = mosaic_pkg::ALU_BSETI; use_imm_v = 1'b1; imm_v = {58'd0, insn[25:20]};
            end else if ((f3_v == 3'b101) && (insn[25:20] == 6'd7)) begin
              ok_v = 1'b1; aop_v = mosaic_pkg::ALU_ORC_B;
            end
          end
          6'b010010: begin
            if (f3_v == 3'b001) begin
              ok_v = 1'b1; aop_v = mosaic_pkg::ALU_BCLRI; use_imm_v = 1'b1; imm_v = {58'd0, insn[25:20]};
            end else if (f3_v == 3'b101) begin
              ok_v = 1'b1; aop_v = mosaic_pkg::ALU_BEXTI; use_imm_v = 1'b1; imm_v = {58'd0, insn[25:20]};
            end
          end
          6'b011010: begin
            if (f3_v == 3'b001) begin
              ok_v = 1'b1; aop_v = mosaic_pkg::ALU_BINVI; use_imm_v = 1'b1; imm_v = {58'd0, insn[25:20]};
            end else if ((f3_v == 3'b101) && (insn[31:20] == 12'h6B8)) begin
              ok_v = 1'b1; aop_v = mosaic_pkg::ALU_REV8;
            end
          end
          default: ;
        endcase
      end else if (opc_v == mosaic_pkg::OP_32) begin
        use_rs2_v = 1'b1;
        case (f7_v)
          7'b0000100: begin
            if (f3_v == 3'b000) begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_ADD_UW; end
            else if ((f3_v == 3'b100) && (rs2_v == 5'd0)) begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_ZEXT_H; use_rs2_v = 1'b0; end
          end
          7'b0010000: begin
            case (f3_v)
              3'b010: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_SH1ADD_UW; end
              3'b100: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_SH2ADD_UW; end
              3'b110: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_SH3ADD_UW; end
              default: ;
            endcase
          end
          7'b0110000: begin
            if (f3_v == 3'b001)      begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_ROLW; end
            else if (f3_v == 3'b101) begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_RORW; end
          end
          default: ;
        endcase
      end else if (opc_v == mosaic_pkg::OP_IMM_32) begin
        if ((f6_v == 6'b000010) && (f3_v == 3'b001)) begin
          ok_v = 1'b1; aop_v = mosaic_pkg::ALU_SLLI_UW; use_imm_v = 1'b1; imm_v = {58'd0, insn[25:20]};
        end else if (f7_v == 7'b0110000) begin
          if (f3_v == 3'b101) begin
            ok_v = 1'b1; aop_v = mosaic_pkg::ALU_RORIW; use_imm_v = 1'b1; imm_v = {59'd0, rs2_v};
          end else if (f3_v == 3'b001) begin
            case (rs2_v)
              5'd0: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_CLZW;  end
              5'd1: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_CTZW;  end
              5'd2: begin ok_v = 1'b1; aop_v = mosaic_pkg::ALU_CPOPW; end
              default: ;
            endcase
          end
        end
      end
    end

    if (ok_v) begin
      c.valid     = 1'b1;
      c.illegal   = 1'b0;
      c.rs1       = rs1_v;
      c.rs2       = use_rs2_v ? rs2_v : 5'd0;
      c.rd        = rd_v;
      c.uses_rs1  = 1'b1;
      c.uses_rs2  = use_rs2_v;
      c.uses_imm  = use_imm_v;
      c.uses_alu  = 1'b1;
      c.reg_write = (rd_v != 5'd0);
      c.imm       = imm_v;
      c.alu_op    = aop_v;
    end
    apply_rvb_zicond_dec = c;
  endfunction

  // Decode native RV64 Zbc carry-less multiply (`clmul`/`clmulr`/`clmulh`) for canonical
  // `mosaic_alu` (`ENABLE_ZBC=1`): returns {valid, ext_op[4:0]} matching EXT_CLMUL/CLMULH/CLMULR.
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [5:0] decode_zbc_ext(input logic [31:0] insn, input logic insn16);
    if (!insn16 && (insn[6:0] == mosaic_pkg::OP_MUL_DIV) && (insn[31:25] == 7'b0000101)) begin
      case (insn[14:12])
        3'b001:  return {1'b1, 5'd0}; // EXT_CLMUL
        3'b011:  return {1'b1, 5'd1}; // EXT_CLMULH
        3'b010:  return {1'b1, 5'd2}; // EXT_CLMULR
        default: return 6'd0;
      endcase
    end
    return 6'd0;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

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

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [4:0] pre_extract_rd(input logic [31:0] w);
  /* verilator lint_on UNUSEDSIGNAL */
    logic [4:0]  rd_v;
    logic [15:0] h;
    h    = w[15:0];
    rd_v = 5'd0;
    if (w[1:0] == 2'b11) begin
      if ((w[6:0] != mosaic_pkg::OP_BRANCH)   &&
          (w[6:0] != mosaic_pkg::OP_STORE)    &&
          (w[6:0] != mosaic_pkg::OP_STORE_FP) &&
          (w[6:0] != mosaic_pkg::OP_MISC_MEM)) begin
        rd_v = w[11:7];
      end
    end else begin
      unique case (h[1:0])
        2'b00: begin
          if ((h[15:13] == 3'b000) || (h[15:13] == 3'b010) || (h[15:13] == 3'b011))
            rd_v = {2'b01, h[4:2]};
        end
        2'b01: begin
          if (h[15] == 1'b0)      rd_v = h[11:7];
          else if (h[14:13] == 2'b00) rd_v = {2'b01, h[9:7]};
        end
        default: begin // 2'b10
          unique case (h[15:13])
            3'b000, 3'b010, 3'b011: rd_v = h[11:7];
            3'b100: begin
              if (h[6:2] == 5'd0) rd_v = h[12] ? 5'd1 : 5'd0; // C.JALR writes x1 (ra)!
              else                rd_v = h[11:7];             // C.MV / C.ADD
            end
            default: rd_v = 5'd0;
          endcase
        end
      endcase
    end
    return rd_v;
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
    // Allow `altfmt` (`vtype[8]=1`) ONLY when `SEW=16` (`vsew==3'd1`, BF16); all bits [63:9] must be 0.
    ok_v   = (vtype_raw[63:9] == 55'd0) && (!vtype_raw[8] || (vtype_raw[5:3] == 3'd1)) && (vtype_raw[5:3] <= 3'd3);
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

  // Canonical Scalar RV64F + Zfh + Zfbfmin Instruction Decoder
  // (Aligned strictly with `rtl/core/mosaic_core.sv` & `rtl/core/mosaic_fp_unit.sv`)
  function automatic fp_dec_t decode_scalar_fp(
      input logic [31:0] insn,
      input logic        is_rvc,
      input logic [2:0]  frm_csr
  );
    fp_dec_t    d;
    logic [6:0] opc;
    logic [4:0] f5, rs1, rs2, rs3, rd;
    logic [2:0] f3, rm_eff;
    logic [1:0] fmt2;
    logic       rm_bad;

    d   = '0;
    opc = insn[6:0];
    f5  = insn[31:27];
    fmt2= insn[26:25];
    rs3 = insn[31:27];
    rs2 = insn[24:20];
    rs1 = insn[19:15];
    f3  = insn[14:12];
    rd  = insn[11:7];

    rm_eff = (f3 == 3'b111) ? frm_csr : f3;
    rm_bad = (rm_eff >= 3'd5);

    d.rd       = rd;
    d.rs1      = rs1;
    d.rs2      = rs2;
    d.rs3      = rs3;
    d.rm       = rm_eff;
    d.src_fmt  = (fmt2 == 2'b10) ? FP_FMT_H : FP_FMT_S;
    d.dst_fmt  = (fmt2 == 2'b10) ? FP_FMT_H : FP_FMT_S;
    d.mem_size = mosaic_pkg::SZ_WORD;

    if (!is_rvc) begin
      unique case (opc)
        mosaic_pkg::OP_LOAD_FP: begin
          if ((f3 == 3'b010) || (f3 == 3'b001)) begin
            d.valid       = 1'b1;
            d.is_fp_insn  = 1'b1;
            d.is_load     = 1'b1;
            d.is_npipe_ok = 1'b1;
            d.dst_fp      = 1'b1;
            d.mod_fs      = 1'b1;
            d.dst_fmt     = (f3 == 3'b001) ? FP_FMT_H : FP_FMT_S;
            d.mem_size    = (f3 == 3'b001) ? mosaic_pkg::SZ_HALF : mosaic_pkg::SZ_WORD;
            d.imm         = {{52{insn[31]}}, insn[31:20]};
          end else if (f3 == 3'b011) begin
            d.is_fp_insn  = 1'b1; // FLD (unsupported D -> illegal trap)
          end
        end

        mosaic_pkg::OP_STORE_FP: begin
          if ((f3 == 3'b010) || (f3 == 3'b001)) begin
            d.valid       = 1'b1;
            d.is_fp_insn  = 1'b1;
            d.is_store    = 1'b1;
            d.is_npipe_ok = 1'b1;
            d.src2_fp     = 1'b1;
            d.mod_fs      = 1'b0;
            d.src_fmt     = (f3 == 3'b001) ? FP_FMT_H : FP_FMT_S;
            d.mem_size    = (f3 == 3'b001) ? mosaic_pkg::SZ_HALF : mosaic_pkg::SZ_WORD;
            d.imm         = {{52{insn[31]}}, insn[31:25], insn[11:7]};
          end else if (f3 == 3'b011) begin
            d.is_fp_insn  = 1'b1; // FSD (unsupported D -> illegal trap)
          end
        end

        mosaic_pkg::OP_FMADD,
        mosaic_pkg::OP_FMSUB,
        mosaic_pkg::OP_FNMSUB,
        mosaic_pkg::OP_FNMADD: begin
          d.is_fp_insn = 1'b1;
          if (((fmt2 == 2'b00) || (fmt2 == 2'b10)) && !rm_bad) begin
            d.valid       = 1'b1;
            d.is_alu      = 1'b1;
            d.is_npipe_ok = 1'b1;
            d.is_p1_ok    = 1'b1;
            d.src1_fp     = 1'b1;
            d.src2_fp     = 1'b1;
            d.src3_fp     = 1'b1;
            d.dst_fp      = 1'b1;
            d.mod_fs      = 1'b1;
            unique case (opc)
              mosaic_pkg::OP_FMADD:  d.op = FOP_MADD;
              mosaic_pkg::OP_FMSUB:  d.op = FOP_MSUB;
              mosaic_pkg::OP_FNMSUB: d.op = FOP_NMSUB;
              default:               d.op = FOP_NMADD;
            endcase
          end
        end

        mosaic_pkg::OP_FP: begin
          d.is_fp_insn = 1'b1;
          if ((fmt2 == 2'b00) || (fmt2 == 2'b10)) begin
            case (f5)
              5'b00000, // FADD.{S,H}
              5'b00001, // FSUB.{S,H}
              5'b00010: begin // FMUL.{S,H}
                if (!rm_bad) begin
                  d.valid       = 1'b1;
                  d.is_alu      = 1'b1;
                  d.is_npipe_ok = 1'b1;
                  d.is_p1_ok    = 1'b1;
                  d.src1_fp     = 1'b1;
                  d.src2_fp     = 1'b1;
                  d.dst_fp      = 1'b1;
                  d.mod_fs      = 1'b1;
                  d.op          = (f5 == 5'b00000) ? FOP_ADD
                                : (f5 == 5'b00001) ? FOP_SUB : FOP_MUL;
                end
              end

              5'b00011: begin // FDIV.{S,H}
                if (!rm_bad) begin
                  d.valid       = 1'b1;
                  d.is_divsqrt  = 1'b1;
                  d.is_sqrt     = 1'b0;
                  d.is_npipe_ok = 1'b1;
                  d.src1_fp     = 1'b1;
                  d.src2_fp     = 1'b1;
                  d.dst_fp      = 1'b1;
                  d.mod_fs      = 1'b1;
                end
              end

              5'b01011: begin // FSQRT.{S,H}
                if ((rs2 == 5'b00000) && !rm_bad) begin
                  d.valid       = 1'b1;
                  d.is_divsqrt  = 1'b1;
                  d.is_sqrt     = 1'b1;
                  d.is_npipe_ok = 1'b1;
                  d.src1_fp     = 1'b1;
                  d.dst_fp      = 1'b1;
                  d.mod_fs      = 1'b1;
                end
              end

              5'b00100: begin // FSGNJ / FSGNJN / FSGNJX .{S,H}
                if (f3 <= 3'b010) begin
                  d.valid       = 1'b1;
                  d.is_alu      = 1'b1;
                  d.is_npipe_ok = 1'b1;
                  d.is_p1_ok    = 1'b1;
                  d.src1_fp     = 1'b1;
                  d.src2_fp     = 1'b1;
                  d.dst_fp      = 1'b1;
                  d.mod_fs      = 1'b1;
                  d.op          = (f3 == 3'b000) ? FOP_SGNJ
                                : (f3 == 3'b001) ? FOP_SGNJN : FOP_SGNJX;
                end
              end

              5'b00101: begin // FMIN / FMAX .{S,H}
                if (f3 <= 3'b001) begin
                  d.valid       = 1'b1;
                  d.is_alu      = 1'b1;
                  d.is_npipe_ok = 1'b1;
                  d.is_p1_ok    = 1'b1;
                  d.src1_fp     = 1'b1;
                  d.src2_fp     = 1'b1;
                  d.dst_fp      = 1'b1;
                  d.mod_fs      = 1'b1;
                  d.op          = (f3 == 3'b000) ? FOP_MIN : FOP_MAX;
                end
              end

              5'b01000: begin // FCVT.S.H, FCVT.H.S (Zfh), FCVT.S.BF16, FCVT.BF16.S (Zfbfmin)
                if (!rm_bad) begin
                  if ((fmt2 == 2'b00) && (rs2 == 5'b00010)) begin // FCVT.S.H
                    d.valid = 1'b1; d.is_alu = 1'b1; d.is_npipe_ok = 1'b1;
                    d.src1_fp = 1'b1; d.dst_fp = 1'b1; d.mod_fs = 1'b1;
                    d.op = FOP_CVT_FF; d.src_fmt = FP_FMT_H; d.dst_fmt = FP_FMT_S;
                  end else if ((fmt2 == 2'b10) && (rs2 == 5'b00000)) begin // FCVT.H.S
                    d.valid = 1'b1; d.is_alu = 1'b1; d.is_npipe_ok = 1'b1;
                    d.src1_fp = 1'b1; d.dst_fp = 1'b1; d.mod_fs = 1'b1;
                    d.op = FOP_CVT_FF; d.src_fmt = FP_FMT_S; d.dst_fmt = FP_FMT_H;
                  end else if ((fmt2 == 2'b00) && (rs2 == 5'b00110)) begin // FCVT.S.BF16 (Zfbfmin)
                    d.valid = 1'b1; d.is_alu = 1'b1; d.is_npipe_ok = 1'b1;
                    d.src1_fp = 1'b1; d.dst_fp = 1'b1; d.mod_fs = 1'b1;
                    d.op = FOP_CVT_FF; d.src_fmt = FP_FMT_BF16; d.dst_fmt = FP_FMT_S;
                  end else if ((fmt2 == 2'b10) && (rs2 == 5'b01000)) begin // FCVT.BF16.S (Zfbfmin)
                    d.valid = 1'b1; d.is_alu = 1'b1; d.is_npipe_ok = 1'b1;
                    d.src1_fp = 1'b1; d.dst_fp = 1'b1; d.mod_fs = 1'b1;
                    d.op = FOP_CVT_FF; d.src_fmt = FP_FMT_S; d.dst_fmt = FP_FMT_BF16;
                  end
                end
              end

              5'b10100: begin // FEQ / FLT / FLE .{S,H} (FP -> Int x[rd], via CORE_EXEC!)
                if (f3 <= 3'b010) begin
                  d.valid   = 1'b1;
                  d.is_alu  = 1'b1;
                  d.src1_fp = 1'b1;
                  d.src2_fp = 1'b1;
                  d.dst_fp  = 1'b0;
                  d.mod_fs  = 1'b1;
                  d.op      = (f3 == 3'b010) ? FOP_FEQ
                            : (f3 == 3'b001) ? FOP_FLT : FOP_FLE;
                end
              end

              5'b11000: begin // FCVT.{W,WU,L,LU}.{S,H} (FP -> Int x[rd], via CORE_EXEC!)
                if ((rs2 <= 5'b00011) && !rm_bad) begin
                  d.valid      = 1'b1;
                  d.is_alu     = 1'b1;
                  d.src1_fp    = 1'b1;
                  d.dst_fp     = 1'b0;
                  d.mod_fs     = 1'b1;
                  d.op         = FOP_CVT_FI;
                  d.cvt_is64   = rs2[1];
                  d.cvt_signed = !rs2[0];
                end
              end

              5'b11010: begin // FCVT.{S,H}.{W,WU,L,LU} (Int x[rs1] -> FP f[rd], NPIPE!)
                if ((rs2 <= 5'b00011) && !rm_bad) begin
                  d.valid       = 1'b1;
                  d.is_alu      = 1'b1;
                  d.is_npipe_ok = 1'b1;
                  d.src1_fp     = 1'b0;
                  d.dst_fp      = 1'b1;
                  d.mod_fs      = 1'b1;
                  d.op          = FOP_CVT_IF;
                  d.cvt_is64    = rs2[1];
                  d.cvt_signed  = !rs2[0];
                end
              end

              5'b11100: begin // FMV.X.{W,H} & FCLASS.{S,H} (FP -> Int x[rd], via CORE_EXEC!)
                if ((rs2 == 5'b00000) && (f3 <= 3'b001)) begin
                  d.valid   = 1'b1;
                  d.is_alu  = 1'b1;
                  d.src1_fp = 1'b1;
                  d.dst_fp  = 1'b0;
                  d.mod_fs  = 1'b0;
                  d.op      = (f3 == 3'b000) ? FOP_MV_X : FOP_CLASS;
                end
              end

              5'b11110: begin // FMV.{W,H}.X (Int x[rs1] -> FP f[rd], NPIPE!)
                if ((rs2 == 5'b00000) && (f3 == 3'b000)) begin
                  d.valid       = 1'b1;
                  d.is_alu      = 1'b1;
                  d.is_npipe_ok = 1'b1;
                  d.src1_fp     = 1'b0;
                  d.dst_fp      = 1'b1;
                  d.mod_fs      = 1'b1;
                  d.op          = FOP_MV_F;
                end
              end

              default: ;
            endcase
          end
        end

        default: ;
      endcase
    end

    return d;
  endfunction

  // Compact Pipe-1 Scalar FP Fast Decoder (ONLY FP->FP ops eligible for Disaggregated Lane 1:
  // FMADD/FMSUB/FNMSUB/FNMADD + FADD/FSUB/FMUL/FSGNJ*/FMIN/FMAX for S & H). Avoids duplicating
  // full FLW/FSW/FDIV/FSQRT/FCVT/FMV/FCLASS decode in `mcu_id_rf_stage`!
  function automatic fp_dec_t decode_p1_fp_fast(
      input logic [31:0] insn,
      input logic        is_rvc,
      input logic [2:0]  frm_csr
  );
    fp_dec_t    d;
    logic [6:0] opc;
    logic [4:0] f5;
    logic [1:0] fmt2;
    logic [2:0] f3, rm_eff;
    logic       rm_bad;

    d      = '0;
    opc    = insn[6:0];
    f5     = insn[31:27];
    fmt2   = insn[26:25];
    f3     = insn[14:12];
    rm_eff = (f3 == 3'b111) ? frm_csr : f3;
    rm_bad = (rm_eff >= 3'd5);

    d.rd      = insn[11:7];
    d.rs1     = insn[19:15];
    d.rs2     = insn[24:20];
    d.rs3     = insn[31:27];
    d.rm      = rm_eff;
    d.src_fmt = (fmt2 == 2'b10) ? FP_FMT_H : FP_FMT_S;
    d.dst_fmt = (fmt2 == 2'b10) ? FP_FMT_H : FP_FMT_S;

    if (!is_rvc && ((fmt2 == 2'b00) || (fmt2 == 2'b10))) begin
      unique case (opc)
        mosaic_pkg::OP_FMADD,
        mosaic_pkg::OP_FMSUB,
        mosaic_pkg::OP_FNMSUB,
        mosaic_pkg::OP_FNMADD: begin
          if (!rm_bad) begin
            d.valid   = 1'b1;
            d.is_p1_ok= 1'b1;
            d.src1_fp = 1'b1;
            d.src2_fp = 1'b1;
            d.src3_fp = 1'b1;
            d.dst_fp  = 1'b1;
            unique case (opc)
              mosaic_pkg::OP_FMADD:  d.op = FOP_MADD;
              mosaic_pkg::OP_FMSUB:  d.op = FOP_MSUB;
              mosaic_pkg::OP_FNMSUB: d.op = FOP_NMSUB;
              default:               d.op = FOP_NMADD;
            endcase
          end
        end
        mosaic_pkg::OP_FP: begin
          case (f5)
            5'b00000, 5'b00001, 5'b00010: begin
              if (!rm_bad) begin
                d.valid   = 1'b1;
                d.is_p1_ok= 1'b1;
                d.src1_fp = 1'b1;
                d.src2_fp = 1'b1;
                d.dst_fp  = 1'b1;
                d.op      = (f5 == 5'b00000) ? FOP_ADD
                          : (f5 == 5'b00001) ? FOP_SUB : FOP_MUL;
              end
            end
            5'b00100: begin
              if (f3 <= 3'b010) begin
                d.valid   = 1'b1;
                d.is_p1_ok= 1'b1;
                d.src1_fp = 1'b1;
                d.src2_fp = 1'b1;
                d.dst_fp  = 1'b1;
                d.op      = (f3 == 3'b000) ? FOP_SGNJ
                          : (f3 == 3'b001) ? FOP_SGNJN : FOP_SGNJX;
              end
            end
            5'b00101: begin
              if (f3 <= 3'b001) begin
                d.valid   = 1'b1;
                d.is_p1_ok= 1'b1;
                d.src1_fp = 1'b1;
                d.src2_fp = 1'b1;
                d.dst_fp  = 1'b1;
                d.op      = (f3 == 3'b000) ? FOP_MIN : FOP_MAX;
              end
            end
            default: ;
          endcase
        end
        default: ;
      endcase
    end
    return d;
  endfunction

  // Compact Pipe-1 ALU Decode Result (strictly matches Pipe-1 ALU eligibility:
  // RV64I/C/Zba/Zbb/Zbs/Zicond ALU/IMM/LUI/AUIPC — avoids a 2nd full `mosaic_decoder`!)
  typedef struct packed {
    logic                valid;
    logic                reg_write;
    logic                uses_rs1;
    logic                uses_rs2;
    logic                uses_imm;
    logic                is_auipc;
    logic [4:0]          rs1;
    logic [4:0]          rs2;
    logic [4:0]          rd;
    logic [63:0]         imm;
    mosaic_pkg::alu_op_e alu_op;
  } p1_alu_dec_t;

  function automatic p1_alu_dec_t decode_p1_alu_fast(
      input logic [31:0] insn,
      input logic        is_rvc
  );
    p1_alu_dec_t d;
    logic [6:0]  opc, f7;
    logic [5:0]  f6;
    logic [2:0]  f3;
    logic [4:0]  rd_v, rs1_v, rs2_v, rc1_v, rc2_v;
    logic [15:0] ir16;

    d     = '0;
    d.alu_op = mosaic_pkg::ALU_ADD;
    opc   = insn[6:0];
    f7    = insn[31:25];
    f6    = insn[31:26];
    f3    = insn[14:12];
    rd_v  = insn[11:7];
    rs1_v = insn[19:15];
    rs2_v = insn[24:20];
    ir16  = insn[15:0];
    rc1_v = {2'b01, ir16[9:7]};
    rc2_v = {2'b01, ir16[4:2]};

    if (is_rvc) begin
      unique case (ir16[1:0])
        2'b00: begin
          if ((ir16[15:13] == 3'b000) && (ir16[12:5] != 8'd0)) begin // C.ADDI4SPN
            d.valid     = 1'b1;
            d.reg_write = 1'b1;
            d.uses_rs1  = 1'b1;
            d.uses_imm  = 1'b1;
            d.rs1       = 5'd2;
            d.rd        = rc2_v;
            d.imm       = {54'd0, ir16[10:7], ir16[12:11], ir16[5], ir16[6], 2'b00};
          end
        end
        2'b01: begin
          unique case (ir16[15:13])
            3'b000: begin // C.ADDI / C.NOP
              d.valid     = 1'b1;
              d.reg_write = (rd_v != 5'd0);
              d.uses_rs1  = 1'b1;
              d.uses_imm  = 1'b1;
              d.rs1       = rd_v;
              d.rd        = rd_v;
              d.imm       = {{58{ir16[12]}}, ir16[12], ir16[6:2]};
            end
            3'b001: begin // C.ADDIW (RV64)
              if (rd_v != 5'd0) begin
                d.valid     = 1'b1;
                d.reg_write = 1'b1;
                d.uses_rs1  = 1'b1;
                d.uses_imm  = 1'b1;
                d.rs1       = rd_v;
                d.rd        = rd_v;
                d.alu_op    = mosaic_pkg::ALU_ADDW;
                d.imm       = {{58{ir16[12]}}, ir16[12], ir16[6:2]};
              end
            end
            3'b010: begin // C.LI
              d.valid     = 1'b1;
              d.reg_write = (rd_v != 5'd0);
              d.uses_imm  = 1'b1;
              d.rd        = rd_v;
              d.imm       = {{58{ir16[12]}}, ir16[12], ir16[6:2]};
            end
            3'b011: begin // C.ADDI16SP / C.LUI
              if ({ir16[12], ir16[6:2]} != 6'd0) begin
                d.valid     = 1'b1;
                d.reg_write = (rd_v != 5'd0);
                d.uses_imm  = 1'b1;
                d.rd        = rd_v;
                if (rd_v == 5'd2) begin
                  d.uses_rs1 = 1'b1;
                  d.rs1      = 5'd2;
                  d.imm      = {{54{ir16[12]}}, ir16[12], ir16[4:3], ir16[5], ir16[2], ir16[6], 4'd0};
                end else begin
                  d.imm      = {{46{ir16[12]}}, ir16[12], ir16[6:2], 12'd0};
                end
              end
            end
            3'b100: begin // C.SRLI / C.SRAI / C.ANDI / C.SUB..ADDW
              d.reg_write = 1'b1;
              d.uses_rs1  = 1'b1;
              d.rs1       = rc1_v;
              d.rd        = rc1_v;
              unique case (ir16[11:10])
                2'b00: begin d.valid = 1'b1; d.uses_imm = 1'b1; d.alu_op = mosaic_pkg::ALU_SRL; d.imm = {58'd0, ir16[12], ir16[6:2]}; end
                2'b01: begin d.valid = 1'b1; d.uses_imm = 1'b1; d.alu_op = mosaic_pkg::ALU_SRA; d.imm = {58'd0, ir16[12], ir16[6:2]}; end
                2'b10: begin d.valid = 1'b1; d.uses_imm = 1'b1; d.alu_op = mosaic_pkg::ALU_AND; d.imm = {{58{ir16[12]}}, ir16[12], ir16[6:2]}; end
                default: begin
                  d.uses_rs2 = 1'b1;
                  d.rs2      = rc2_v;
                  case ({ir16[12], ir16[6:5]})
                    3'b000: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SUB;  end
                    3'b001: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_XOR;  end
                    3'b010: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_OR;   end
                    3'b011: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_AND;  end
                    3'b100: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SUBW; end
                    3'b101: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ADDW; end
                    default: ;
                  endcase
                end
              endcase
            end
            default: ;
          endcase
        end
        2'b10: begin
          if (ir16[15:13] == 3'b000) begin // C.SLLI
            d.valid     = 1'b1;
            d.reg_write = (rd_v != 5'd0);
            d.uses_rs1  = 1'b1;
            d.uses_imm  = 1'b1;
            d.rs1       = rd_v;
            d.rd        = rd_v;
            d.alu_op    = mosaic_pkg::ALU_SLL;
            d.imm       = {58'd0, ir16[12], ir16[6:2]};
          end else if ((ir16[15:13] == 3'b100) && (ir16[6:2] != 5'd0)) begin // C.MV / C.ADD
            d.valid     = 1'b1;
            d.reg_write = (rd_v != 5'd0);
            d.uses_rs1  = ir16[12];
            d.uses_rs2  = 1'b1;
            d.rs1       = ir16[12] ? rd_v : 5'd0;
            d.rs2       = ir16[6:2];
            d.rd        = rd_v;
          end
        end
        default: ;
      endcase
    end else begin
      d.rd  = rd_v;
      d.rs1 = rs1_v;
      d.rs2 = rs2_v;
      unique case (opc)
        7'b0110111: begin // LUI
          d.valid     = 1'b1;
          d.reg_write = (rd_v != 5'd0);
          d.uses_imm  = 1'b1;
          d.imm       = {{32{insn[31]}}, insn[31:12], 12'd0};
        end
        mosaic_pkg::OP_AUIPC: begin
          d.valid     = 1'b1;
          d.reg_write = (rd_v != 5'd0);
          d.is_auipc  = 1'b1;
          d.uses_imm  = 1'b1;
          d.imm       = {{32{insn[31]}}, insn[31:12], 12'd0};
        end
        mosaic_pkg::OP_IMM: begin
          d.reg_write = (rd_v != 5'd0);
          d.uses_rs1  = 1'b1;
          d.uses_imm  = 1'b1;
          d.imm       = {{52{insn[31]}}, insn[31:20]};
          unique case (f3)
            3'b000: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ADD;  end
            3'b010: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SLT;  end
            3'b011: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SLTU; end
            3'b100: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_XOR;  end
            3'b110: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_OR;   end
            3'b111: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_AND;  end
            3'b001: begin
              d.imm = {58'd0, insn[25:20]};
              case (f6)
                6'b000000: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SLL;   end
                6'b001010: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_BSETI; end
                6'b010010: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_BCLRI; end
                6'b011010: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_BINVI; end
                6'b011000: begin
                  d.uses_imm = 1'b0;
                  case (insn[25:20])
                    6'd0: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_CLZ;    end
                    6'd1: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_CTZ;    end
                    6'd2: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_CPOP;   end
                    6'd4: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SEXT_B; end
                    6'd5: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SEXT_H; end
                    default: ;
                  endcase
                end
                default: ;
              endcase
            end
            default: begin // 3'b101
              d.imm = {58'd0, insn[25:20]};
              case (f6)
                6'b000000: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SRL;   end
                6'b010000: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SRA;   end
                6'b011000: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_RORI;  end
                6'b010010: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_BEXTI; end
                6'b001010: if (insn[25:20] == 6'd7) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ORC_B; d.uses_imm = 1'b0; end
                6'b011010: if (insn[31:20] == 12'h6B8) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_REV8; d.uses_imm = 1'b0; end
                default: ;
              endcase
            end
          endcase
        end
        mosaic_pkg::OP_IMM_32: begin
          d.reg_write = (rd_v != 5'd0);
          d.uses_rs1  = 1'b1;
          d.uses_imm  = 1'b1;
          d.imm       = {{52{insn[31]}}, insn[31:20]};
          unique case (f3)
            3'b000: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ADDW; end
            3'b001: begin
              d.imm = {58'd0, insn[25:20]};
              if (f7 == 7'b0000000)      begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SLLW;    end
              else if (f6 == 6'b000010)  begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SLLI_UW; end
            end
            3'b101: begin
              d.imm = {59'd0, rs2_v};
              if (f7 == 7'b0000000)      begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SRLW;  end
              else if (f7 == 7'b0100000) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SRAW;  end
              else if (f7 == 7'b0110000) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_RORIW; end
            end
            default: ;
          endcase
        end
        mosaic_pkg::OP_MUL_DIV: begin // OP_OP (R-type ALU / Zba / Zbb / Zbs / Zicond)
          d.reg_write = (rd_v != 5'd0);
          d.uses_rs1  = 1'b1;
          d.uses_rs2  = 1'b1;
          case (f7)
            7'b0000000: begin
              d.valid = 1'b1;
              unique case (f3)
                3'b000: d.alu_op = mosaic_pkg::ALU_ADD;
                3'b001: d.alu_op = mosaic_pkg::ALU_SLL;
                3'b010: d.alu_op = mosaic_pkg::ALU_SLT;
                3'b011: d.alu_op = mosaic_pkg::ALU_SLTU;
                3'b100: d.alu_op = mosaic_pkg::ALU_XOR;
                3'b101: d.alu_op = mosaic_pkg::ALU_SRL;
                3'b110: d.alu_op = mosaic_pkg::ALU_OR;
                default: d.alu_op = mosaic_pkg::ALU_AND;
              endcase
            end
            7'b0100000: begin
              case (f3)
                3'b000: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SUB;  end
                3'b100: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_XNOR; end
                3'b101: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SRA;  end
                3'b110: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ORN;  end
                3'b111: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ANDN; end
                default: ;
              endcase
            end
            7'b0010000: begin
              case (f3)
                3'b010: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SH1ADD; end
                3'b100: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SH2ADD; end
                3'b110: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SH3ADD; end
                default: ;
              endcase
            end
            7'b0000101: begin
              case (f3)
                3'b100: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_MIN;  end
                3'b101: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_MINU; end
                3'b110: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_MAX;  end
                3'b111: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_MAXU; end
                default: ;
              endcase
            end
            7'b0110000: begin
              if (f3 == 3'b001)      begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ROL; end
              else if (f3 == 3'b101) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ROR; end
            end
            7'b0010100: if (f3 == 3'b001) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_BSET; end
            7'b0100100: begin
              if (f3 == 3'b001)      begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_BCLR; end
              else if (f3 == 3'b101) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_BEXT; end
            end
            7'b0110100: if (f3 == 3'b001) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_BINV; end
            7'b0000111: begin
              if (f3 == 3'b101)      begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_CZERO_EQZ; end
              else if (f3 == 3'b111) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_CZERO_NEZ; end
            end
            default: ;
          endcase
        end
        mosaic_pkg::OP_32: begin
          d.reg_write = (rd_v != 5'd0);
          d.uses_rs1  = 1'b1;
          d.uses_rs2  = 1'b1;
          case (f7)
            7'b0000000: begin
              if (f3 == 3'b000)      begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ADDW; end
              else if (f3 == 3'b001) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SLLW; end
              else if (f3 == 3'b101) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SRLW; end
            end
            7'b0100000: begin
              if (f3 == 3'b000)      begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SUBW; end
              else if (f3 == 3'b101) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SRAW; end
            end
            7'b0000100: begin
              if (f3 == 3'b000) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ADD_UW; end
              else if ((f3 == 3'b100) && (rs2_v == 5'd0)) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ZEXT_H; d.uses_rs2 = 1'b0; end
            end
            7'b0010000: begin
              case (f3)
                3'b010: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SH1ADD_UW; end
                3'b100: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SH2ADD_UW; end
                3'b110: begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_SH3ADD_UW; end
                default: ;
              endcase
            end
            7'b0110000: begin
              if (f3 == 3'b001)      begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_ROLW; end
              else if (f3 == 3'b101) begin d.valid = 1'b1; d.alu_op = mosaic_pkg::ALU_RORW; end
            end
            default: ;
          endcase
        end
        default: ;
      endcase
    end
    return d;
  endfunction

  // Canonical RISC-V FLEN=32 NaN-Unboxing Helper (exact `mosaic_fp_unit.sv` semantics!)
  // S (FP32) uses all 32b; H (FP16) & BF16 require upper 16b == 16'hFFFF else canonical qNaN!
  function automatic logic [31:0] fp32_unbox(
      input logic [31:0] raw,
      input logic [1:0]  fmt,
      input logic        check_box
  );
    if (!check_box || (fmt == FP_FMT_S)) begin
      fp32_unbox = raw;
    end else if (raw[31:16] == 16'hFFFF) begin
      fp32_unbox = raw;
    end else begin
      fp32_unbox = (fmt == FP_FMT_BF16) ? 32'hFFFF_7FC0 : 32'hFFFF_7E00;
    end
  endfunction

  // Shared RISC-V Trap Delegation Predicate (M-mode vs S-mode trap entry)
  function automatic logic trap_is_delegated(
      input logic        mmu_en,
      input logic [1:0]  priv,
      input logic [63:0] cause,
      input logic [63:0] medeleg,
      input logic [63:0] mideleg
  );
    if (!mmu_en || (priv == PRIV_M)) begin
      trap_is_delegated = 1'b0;
    end else if (cause[63]) begin
      trap_is_delegated = (cause[62:4] == 59'd0) && mideleg[{2'd0, cause[3:0]}];
    end else begin
      trap_is_delegated = (cause[63:6] == 58'd0) && medeleg[cause[5:0]];
    end
  endfunction

endpackage : mcu_core_pkg

`endif // MCU_CORE_PKG_SV_
