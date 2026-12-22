// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// MosaicRV W4 Chimera-Omni v3.1 -- Single-Cycle 4:2 Carry-Save Adder (CSA)
// Address Generation Unit (`rtl/core/backend/mosaic_csa_agu.sv`)
// ============================================================================
// Purely combinational single-cycle superset AGU (strictly R01 == 0, zero
// dark silicon -- accelerates native RV64 `sh{1,2,3}add + ld/st` macro-fusion
// and multi-operand scaled-index + segment-base + displacement addressing):
//
//   1. Constant-depth 4:2 Carry-Save Adder (CSA) compressor reducing 4 inputs
//        `seg_base_i + rs1_i + (rs2_i << scale_i) + disp_sext_i`
//      to 2 vectors in 2 full-adder levels, feeding ONE 64-bit carry-propagate
//      adder (`eff_va_sum`), with optional 32-bit address wrap (`addr32_mask_i`).
//   2. Integrated 66-bit unsigned wrap-safe Linear-Memory Bounds Guard (`I08`):
//      when `linmem_en_i == 1`, checks:
//        `(access_bytes_i == 0) || ({2'b00, guest_off} + {61'd0, access_bytes_i} > {2'b00, linmem_limit_i})`
//      using a parallel limit pre-subtraction (`max_valid_off = limit - bytes`)
//      plus a single 64-bit magnitude compare (algebraically identical to the
//      exact 66-bit unsigned check, eliminating 64-bit wrap attacks such as
//      `0xFFFF_FFFF_FFFF_FFF8 + 8` while staying well below 5.0 ns SS!).
//      When `linmem_en_i == 1`, `va_raw_o = linmem_base_i + guest_off` is
//      folded in parallel (3:2 CSA + CPA for 64-bit mode; carry-select low32 +
//      pre-incremented hi32 for 32-bit wrap mode).
//   3. Integrated optional Pointer Masking (`pmask_en_i`, `pmask_paged_i`,
//      `pmlen_i[4:0]`, bit-identical to `mosaic_pmask.sv`):
//        - `5'd0`  : PMLEN = 0  (pass-through)
//        - `5'd7`  : PMLEN = 7  (Supm/Ssnpm/Smnpm, bits [63:57] from bit 56 or 0)
//        - `5'd8`  : PMLEN = 8  (top-byte ignore, bits [63:56] from bit 55 or 0)
//        - `5'd16` : PMLEN = 16 (PMLEN16, bits [63:48] from bit 47 or 0)
//        - other   : fail-safe pass-through
//      Exports BOTH `va_raw_o` (for Zjpm `tval`) and `va_masked_o` (for TLB/L1D).
//
// Zero latches, zero `$div`/`$mod`, lint-clean under Verilator `-Wall`,
// `slang --std 1800-2017 -Werror`, Yosys, and SymbiYosys.
//
// Active negative-control mutants (NEVER defined in shipping builds):
//   - MOSAIC_AGU_MUTANT_I08_WRAP64 : checks wrapped 64b sum instead of 66b I08
//   - MOSAIC_AGU_MUTANT_SCALE_DROP : drops `scale_i` shift on `rs2_i`
// ============================================================================

`ifndef MOSAIC_CSA_AGU_SV_
`define MOSAIC_CSA_AGU_SV_

`resetall
`default_nettype none

module mosaic_csa_agu (
    // 4-operand effective-address inputs
    input  logic [63:0] seg_base_i     = 64'd0,
    input  logic [63:0] rs1_i,
    input  logic [63:0] rs2_i          = 64'd0,
    input  logic [1:0]  scale_i        = 2'd0,  // 0=x1, 1=x2, 2=x4, 3=x8
    input  logic [63:0] disp_sext_i    = 64'd0,
    input  logic        addr32_mask_i  = 1'b0,  // 1 => wrap effective offset to low 32 bits

    // Integrated 66-bit unsigned I08 Linear-Memory Bounds Guard
    input  logic        linmem_en_i    = 1'b0,
    input  logic [63:0] linmem_base_i  = 64'd0,
    input  logic [63:0] linmem_limit_i = 64'd0,
    input  logic [4:0]  access_bytes_i = 5'd1,  // 1..16 (0 => OOB fault when linmem_en_i=1)

    // Integrated Pointer Masking (bit-identical literal PMLEN to mosaic_pmask.sv)
    input  logic        pmask_en_i     = 1'b0,
    input  logic        pmask_paged_i  = 1'b1,  // 1=sign-extend (virtual), 0=zero-extend (bare)
    input  logic [4:0]  pmlen_i        = 5'd0,  // 0=off, 7=PMLEN7, 8=TBI8, 16=PMLEN16; other=pass-through

    // Outputs
    output logic [63:0] guest_off_o,            // Pre-linmem_base effective offset (after addr32 wrap)
    output logic [63:0] va_raw_o,               // Unmasked final VA (for Zjpm tval)
    output logic [63:0] va_masked_o,            // Pointer-masked final VA (for TLB / L1D)
    output logic        oob_fault_o             // 1 when linmem_en_i=1 and I08 bounds check fails
);

    // -------------------------------------------------------------------------
    // Stage 1: Scaled Index Selection (`rs2_i << scale_i`)
    // -------------------------------------------------------------------------
    logic [63:0] rs2_scaled_c;

    always_comb begin : comb_scale_rs2
`ifdef MOSAIC_AGU_MUTANT_SCALE_DROP
        // NEGATIVE CONTROL: drop scale factor (always x1)
        rs2_scaled_c = rs2_i;
`else
        case (scale_i)
            2'd1:    rs2_scaled_c = {rs2_i[62:0], 1'b0};
            2'd2:    rs2_scaled_c = {rs2_i[61:0], 2'b00};
            2'd3:    rs2_scaled_c = {rs2_i[60:0], 3'b000};
            default: rs2_scaled_c = rs2_i;
        endcase
`endif
    end
`ifdef MOSAIC_AGU_MUTANT_SCALE_DROP
    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_scale_mut_c;
    assign unused_scale_mut_c = ^scale_i;
    /* verilator lint_on UNUSEDSIGNAL */
`endif

    // -------------------------------------------------------------------------
    // Stage 2: Constant-Depth 4:2 Carry-Save Adder (CSA) Compressor
    // Reduces (seg_base_i, rs1_i, rs2_scaled_c, disp_sext_i) -> (csa_sum, csa_carry<<1)
    // in 2 full-adder levels with zero carry ripple across bit positions.
    // -------------------------------------------------------------------------
    logic [63:0] csa_s1_c;
    logic [64:0] csa_t_carry_c;
    logic [63:0] csa_sum_c;
    logic [63:0] csa_carry_c;

    always_comb begin : comb_csa42
        csa_t_carry_c[0] = 1'b0;
        for (int i = 0; i < 64; i = i + 1) begin
            csa_s1_c[i]          = seg_base_i[i] ^ rs1_i[i] ^ rs2_scaled_c[i];
            csa_t_carry_c[i + 1] = (seg_base_i[i] & rs1_i[i]) |
                                   (seg_base_i[i] & rs2_scaled_c[i]) |
                                   (rs1_i[i]      & rs2_scaled_c[i]);
            csa_sum_c[i]         = csa_s1_c[i] ^ disp_sext_i[i] ^ csa_t_carry_c[i];
            csa_carry_c[i]       = (csa_s1_c[i]     & disp_sext_i[i]) |
                                   (csa_s1_c[i]     & csa_t_carry_c[i]) |
                                   (disp_sext_i[i]  & csa_t_carry_c[i]);
        end
    end

    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_csa_hi_c;
    assign unused_csa_hi_c = csa_t_carry_c[64] ^ csa_carry_c[63];
    /* verilator lint_on UNUSEDSIGNAL */

    // Single fast 64-bit carry-propagate adder on the 4:2 CSA pair
    logic [63:0] csa_carry_sh1_c;
    logic [63:0] eff_va_sum_c;
    logic [63:0] guest_off_c;

    assign csa_carry_sh1_c = {csa_carry_c[62:0], 1'b0};
    assign eff_va_sum_c    = csa_sum_c + csa_carry_sh1_c;
    assign guest_off_c     = addr32_mask_i ? {32'd0, eff_va_sum_c[31:0]} : eff_va_sum_c;

    // -------------------------------------------------------------------------
    // Stage 3: Parallel Linear-Memory Base Folding (`linmem_base_i + guest_off`)
    //   - 64-bit mode (`addr32_mask_i == 0`): 3:2 CSA folds `linmem_base_i`
    //     with `(csa_sum_c, csa_carry_sh1_c)` in 1 FA level, feeding a parallel
    //     64-bit CPA (zero serial double-64b-adder penalty!).
    //   - 32-bit wrap mode (`addr32_mask_i == 1`): 32-bit CPA on low half
    //     selects pre-incremented upper 32 bits (`linmem_base_i[63:32] + 1`).
    // -------------------------------------------------------------------------
    logic [63:0] lm_csa_sum_c;
    logic [63:0] lm_csa_carry_c;
    logic [63:0] linmem_va64_c;

    always_comb begin : comb_linmem_csa32
        for (int i = 0; i < 64; i = i + 1) begin
            lm_csa_sum_c[i]   = csa_sum_c[i] ^ csa_carry_sh1_c[i] ^ linmem_base_i[i];
            lm_csa_carry_c[i] = (csa_sum_c[i]       & csa_carry_sh1_c[i]) |
                                (csa_sum_c[i]       & linmem_base_i[i]) |
                                (csa_carry_sh1_c[i] & linmem_base_i[i]);
        end
    end

    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_lm_carry63_c;
    assign unused_lm_carry63_c = lm_csa_carry_c[63];
    /* verilator lint_on UNUSEDSIGNAL */

    assign linmem_va64_c = lm_csa_sum_c + {lm_csa_carry_c[62:0], 1'b0};

    // Exact 2-XOR-gate low-32 carry extraction (eliminates serial 2nd 32-bit CPA!):
    //   c_eff32   = eff_va_sum_c[32] ^ csa_sum_c[32] ^ csa_carry_c[31]
    //   c_lm32    = linmem_va64_c[32] ^ lm_csa_sum_c[32] ^ lm_csa_carry_c[31]
    //   c_out32   = c_lm32 ^ lm_csa_carry_c[31] ^ c_eff32
    //             = (linmem_va64_c[32] ^ lm_csa_sum_c[32]) ^
    //               (eff_va_sum_c[32]  ^ csa_sum_c[32] ^ csa_carry_c[31])
    logic [31:0] lm_hi_inc_c;
    logic        lm_lo32_cout_c;
    logic [63:0] linmem_va32_c;

    assign lm_hi_inc_c    = linmem_base_i[63:32] + 32'd1;
    assign lm_lo32_cout_c = (linmem_va64_c[32] ^ lm_csa_sum_c[32]) ^
                            (eff_va_sum_c[32]  ^ csa_sum_c[32] ^ csa_carry_c[31]);
    assign linmem_va32_c  = {lm_lo32_cout_c ? lm_hi_inc_c : linmem_base_i[63:32],
                             linmem_va64_c[31:0]};

    logic [63:0] va_raw_c;
    assign va_raw_c = linmem_en_i
                      ? (addr32_mask_i ? linmem_va32_c : linmem_va64_c)
                      : guest_off_c;

    // -------------------------------------------------------------------------
    // Stage 4: Wrap-Safe 66-Bit Unsigned `I08` Bounds Check
    // Algebraic identity (proved unbounded in SymbiYosys):
    //   ({2'b00, guest_off} + {61'd0, access_bytes}) > {2'b00, linmem_limit}
    //   <==> (linmem_limit < access_bytes) || (guest_off > (linmem_limit - access_bytes))
    // Precomputing `(linmem_limit - access_bytes)` in parallel with the CSA+CPA
    // keeps `oob_fault_o` single-cycle and off the critical path.
    // -------------------------------------------------------------------------
    logic        oob_raw_c;

`ifdef MOSAIC_AGU_MUTANT_I08_WRAP64
    // NEGATIVE CONTROL: 64-bit wrapping sum allows `0xFFFF_FFFF_FFFF_FFF8 + 8 == 0`
    // to silently bypass linear-memory bounds protection!
    logic [63:0] wrap64_end_c;
    assign wrap64_end_c = guest_off_c + {59'd0, access_bytes_i};
    assign oob_raw_c    = (access_bytes_i == 5'd0) || (wrap64_end_c > linmem_limit_i);
`else
    logic        lim_underflow_c;
    logic [63:0] max_valid_off_c;
    assign {lim_underflow_c, max_valid_off_c} = {1'b0, linmem_limit_i} - {60'd0, access_bytes_i};
    assign oob_raw_c = (access_bytes_i == 5'd0) || lim_underflow_c || (guest_off_c > max_valid_off_c);
`endif

    // -------------------------------------------------------------------------
    // Stage 5: Integrated Optional Pointer Masking (PMLEN = 0 / 7 / 8 / 16)
    // -------------------------------------------------------------------------
    localparam logic [4:0] PMLEN_OFF = 5'd0;
    localparam logic [4:0] PMLEN_7   = 5'd7;
    localparam logic [4:0] PMLEN_8   = 5'd8;
    localparam logic [4:0] PMLEN_16  = 5'd16;

    logic [63:0] va_masked_c;

    always_comb begin : comb_pmask
        va_masked_c = va_raw_c;
        if (pmask_en_i) begin
            case (pmlen_i)
                PMLEN_7: begin
                    // PMLEN = 7 (Supm / Ssnpm / Smnpm)
                    va_masked_c = pmask_paged_i ? {{7{va_raw_c[56]}},  va_raw_c[56:0]}
                                                : {7'd0,               va_raw_c[56:0]};
                end
                PMLEN_8: begin
                    // PMLEN = 8 (top-byte ignore)
                    va_masked_c = pmask_paged_i ? {{8{va_raw_c[55]}},  va_raw_c[55:0]}
                                                : {8'd0,               va_raw_c[55:0]};
                end
                PMLEN_16: begin
                    // PMLEN = 16
                    va_masked_c = pmask_paged_i ? {{16{va_raw_c[47]}}, va_raw_c[47:0]}
                                                : {16'd0,              va_raw_c[47:0]};
                end
                PMLEN_OFF: begin
                    // PMLEN = 0 (pass-through)
                    va_masked_c = va_raw_c;
                end
                default: begin
                    // Unsupported PMLEN fails safely to pass-through
                    va_masked_c = va_raw_c;
                end
            endcase
        end
    end

    // -------------------------------------------------------------------------
    // Outputs
    // -------------------------------------------------------------------------
    assign guest_off_o = guest_off_c;
    assign va_raw_o    = va_raw_c;
    assign va_masked_o = va_masked_c;
    assign oob_fault_o = linmem_en_i && oob_raw_c;

endmodule : mosaic_csa_agu

`default_nettype wire
`endif  // MOSAIC_CSA_AGU_SV_
