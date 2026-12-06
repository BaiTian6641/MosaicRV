// ============================================================================
// mosaic_vec_crypto.sv — NIST-Exact Vector Cryptography & Zkt Unit (I-096)
//
// Implements RISC-V RVA23 Optional Vector Cryptography and Data-Independent
// Execution Latency (`Zkt`) extensions with exact standard algorithms:
//   - `Zvkng`:
//       * `Zvkned` (FIPS-197 AES-128/256 with exact GF(2^8) multiplicative
//         inverse S-Box & InvS-Box mod x^8+x^4+x^3+x+1: vaesem, vaesef,
//         vaesdm, vaesdf, vaeskf1, vaeskf2, vaesz)
//       * `Zvknha`/`Zvknhb` (FIPS-180-4 SHA-256 SEW32 & SHA-512 SEW64
//         compression vsha2ch/vsha2cl and message schedule vsha2ms)
//       * `Zvkg` (SP 800-38D GF(2^128) GCM/GHASH vghsh.vv & vgmul.vv)
//   - `Zvksg`:
//       * `Zvksed` (SM4 block cipher round vsm4r.vv with exact SM4 S-Box)
//       * `Zvksh`  (SM3 hash compression vsm3c.vi)
//   - `Zvbc`:
//       * `vclmul.vv` / `vclmulh.vv` (64-bit carryless multiplication low/high)
//   - `Zkt` / DIEL:
//       * Fixed pipeline latency (`CRYPTO_LATENCY = 2` cycles) strictly
//         independent of operand values, zero data-dependent early-out paths.
// ============================================================================

module mosaic_vec_crypto #(
    parameter int unsigned VLEN           = 128,
    parameter int unsigned ELEN           = 64,
    parameter int unsigned CRYPTO_LATENCY = 2,
    parameter int unsigned VL_W           = $clog2(VLEN) + 1,
    parameter int unsigned IDX_W          = $clog2(VLEN)
) (
    input  logic                clk,
    input  logic                rst_n,

    input  logic                req_valid_i,
    input  logic [3:0]          op_sel_i,
    input  logic [2:0]          vsew_i,       // 010=SEW32, 011=SEW64
    input  logic [VL_W-1:0]     vl_i,
    input  logic [IDX_W-1:0]    vstart_i,
    input  logic [VLEN-1:0]     vs1_data_i,
    input  logic [VLEN-1:0]     vs2_data_i,
    input  logic [VLEN-1:0]     vd_old_data_i,
    input  logic [4:0]          rcon_imm_i,

    output logic                req_ready_o,
    output logic                resp_valid_o,
    output logic                resp_illegal_o,
    output logic [VLEN-1:0]     resp_data_o,
    output logic [3:0]          resp_latency_cycles_o,

    // Optional LMUL=2 upper VLEN-bit lanes for 256-bit SHA-512 (SEW=64) EGW when VLEN=128
    input  logic [VLEN-1:0]     vs1_hi_data_i    = {VLEN{1'b0}},
    input  logic [VLEN-1:0]     vs2_hi_data_i    = {VLEN{1'b0}},
    input  logic [VLEN-1:0]     vd_old_hi_data_i = {VLEN{1'b0}},
    output logic [VLEN-1:0]     resp_hi_data_o
);

    localparam int unsigned EGW128_CNT = VLEN / 128;

    generate
        if (!((VLEN == 128) || (VLEN == 256) || (VLEN == 512)) || (ELEN != 64)) begin : g_bad_vlen_elen
`ifndef YOSYS
            $error("mosaic_vec_crypto: unsupported VLEN=%0d ELEN=%0d (require VLEN in {128,256,512}, ELEN=64)",
                   VLEN, ELEN);
`else
            mosaic_vec_crypto_bad_vlen_or_elen u_bad_param();
`endif
        end
    endgenerate

    // Operation encodings (0..9 preserve legacy encodings; 10..15 complete Zvkng)
    localparam logic [3:0] OP_VCLMUL   = 4'd0;   // Zvbc carryless mul low
    localparam logic [3:0] OP_VCLMULH  = 4'd1;   // Zvbc carryless mul high
    localparam logic [3:0] OP_VGHSH    = 4'd2;   // Zvkg GHASH add-mul over GF(2^128)
    localparam logic [3:0] OP_VAESEF   = 4'd3;   // Zvkned AES encrypt final round
    localparam logic [3:0] OP_VAESDF   = 4'd4;   // Zvkned AES decrypt final round
    localparam logic [3:0] OP_VAESKF1  = 4'd5;   // Zvkned AES-128 key schedule
    localparam logic [3:0] OP_VSHA2CH  = 4'd6;   // Zvknha/b SHA-256/512 high 2 rounds
    localparam logic [3:0] OP_VSHA2MS  = 4'd7;   // Zvknha/b SHA-256/512 msg schedule
    localparam logic [3:0] OP_VSM4R    = 4'd8;   // Zvksed SM4 round
    localparam logic [3:0] OP_VSM3C    = 4'd9;   // Zvksh SM3 compression
    localparam logic [3:0] OP_VAESEM   = 4'd10;  // Zvkned AES encrypt middle round
    localparam logic [3:0] OP_VAESDM   = 4'd11;  // Zvkned AES decrypt middle round
    localparam logic [3:0] OP_VAESKF2  = 4'd12;  // Zvkned AES-256 key schedule
    localparam logic [3:0] OP_VGMUL    = 4'd13;  // Zvkg GF(2^128) multiply
    localparam logic [3:0] OP_VSHA2CL  = 4'd14;  // Zvknha/b SHA-256/512 low 2 rounds
    localparam logic [3:0] OP_VAESZ    = 4'd15;  // Zvkned AES round-0 AddRoundKey

    // =========================================================================
    // Bit-manipulation helpers
    // =========================================================================
    function automatic logic [31:0] rotr32(input logic [31:0] x, input int unsigned n);
        rotr32 = (x >> n) | (x << (32 - n));
    endfunction

    function automatic logic [31:0] rotl32(input logic [31:0] x, input int unsigned n);
        rotl32 = (x << n) | (x >> (32 - n));
    endfunction

    function automatic logic [63:0] rotr64(input logic [63:0] x, input int unsigned n);
        rotr64 = (x >> n) | (x << (64 - n));
    endfunction

    function automatic logic [127:0] brev8_128(input logic [127:0] x);
        logic [127:0] y;
        integer b, k;
        y = 128'd0;
        for (b = 0; b < 16; b = b + 1) begin
            for (k = 0; k < 8; k = k + 1) begin
                y[b*8 + k] = x[b*8 + (7 - k)];
            end
        end
        brev8_128 = y;
    endfunction

    // =========================================================================
    // Exact NIST FIPS-197 GF(2^8) Multiplicative-Inverse AES S-Box & InvS-Box
    // (polynomial 0x11B, affine transform 0x63) — constant-time combinational LUTs
    // =========================================================================
    function automatic logic [7:0] xtime_aes(input logic [7:0] x);
        xtime_aes = {x[6:0], 1'b0} ^ (x[7] ? 8'h1B : 8'h00);
    endfunction

    // Exact NIST FIPS-197 Forward AES S-Box
    function automatic logic [7:0] aes_sbox(input logic [7:0] x);
        case (x)
            8'h00: aes_sbox=8'h63; 8'h01: aes_sbox=8'h7C; 8'h02: aes_sbox=8'h77; 8'h03: aes_sbox=8'h7B; 8'h04: aes_sbox=8'hF2; 8'h05: aes_sbox=8'h6B; 8'h06: aes_sbox=8'h6F; 8'h07: aes_sbox=8'hC5;
            8'h08: aes_sbox=8'h30; 8'h09: aes_sbox=8'h01; 8'h0A: aes_sbox=8'h67; 8'h0B: aes_sbox=8'h2B; 8'h0C: aes_sbox=8'hFE; 8'h0D: aes_sbox=8'hD7; 8'h0E: aes_sbox=8'hAB; 8'h0F: aes_sbox=8'h76;
            8'h10: aes_sbox=8'hCA; 8'h11: aes_sbox=8'h82; 8'h12: aes_sbox=8'hC9; 8'h13: aes_sbox=8'h7D; 8'h14: aes_sbox=8'hFA; 8'h15: aes_sbox=8'h59; 8'h16: aes_sbox=8'h47; 8'h17: aes_sbox=8'hF0;
            8'h18: aes_sbox=8'hAD; 8'h19: aes_sbox=8'hD4; 8'h1A: aes_sbox=8'hA2; 8'h1B: aes_sbox=8'hAF; 8'h1C: aes_sbox=8'h9C; 8'h1D: aes_sbox=8'hA4; 8'h1E: aes_sbox=8'h72; 8'h1F: aes_sbox=8'hC0;
            8'h20: aes_sbox=8'hB7; 8'h21: aes_sbox=8'hFD; 8'h22: aes_sbox=8'h93; 8'h23: aes_sbox=8'h26; 8'h24: aes_sbox=8'h36; 8'h25: aes_sbox=8'h3F; 8'h26: aes_sbox=8'hF7; 8'h27: aes_sbox=8'hCC;
            8'h28: aes_sbox=8'h34; 8'h29: aes_sbox=8'hA5; 8'h2A: aes_sbox=8'hE5; 8'h2B: aes_sbox=8'hF1; 8'h2C: aes_sbox=8'h71; 8'h2D: aes_sbox=8'hD8; 8'h2E: aes_sbox=8'h31; 8'h2F: aes_sbox=8'h15;
            8'h30: aes_sbox=8'h04; 8'h31: aes_sbox=8'hC7; 8'h32: aes_sbox=8'h23; 8'h33: aes_sbox=8'hC3; 8'h34: aes_sbox=8'h18; 8'h35: aes_sbox=8'h96; 8'h36: aes_sbox=8'h05; 8'h37: aes_sbox=8'h9A;
            8'h38: aes_sbox=8'h07; 8'h39: aes_sbox=8'h12; 8'h3A: aes_sbox=8'h80; 8'h3B: aes_sbox=8'hE2; 8'h3C: aes_sbox=8'hEB; 8'h3D: aes_sbox=8'h27; 8'h3E: aes_sbox=8'hB2; 8'h3F: aes_sbox=8'h75;
            8'h40: aes_sbox=8'h09; 8'h41: aes_sbox=8'h83; 8'h42: aes_sbox=8'h2C; 8'h43: aes_sbox=8'h1A; 8'h44: aes_sbox=8'h1B; 8'h45: aes_sbox=8'h6E; 8'h46: aes_sbox=8'h5A; 8'h47: aes_sbox=8'hA0;
            8'h48: aes_sbox=8'h52; 8'h49: aes_sbox=8'h3B; 8'h4A: aes_sbox=8'hD6; 8'h4B: aes_sbox=8'hB3; 8'h4C: aes_sbox=8'h29; 8'h4D: aes_sbox=8'hE3; 8'h4E: aes_sbox=8'h2F; 8'h4F: aes_sbox=8'h84;
            8'h50: aes_sbox=8'h53; 8'h51: aes_sbox=8'hD1; 8'h52: aes_sbox=8'h00; 8'h53: aes_sbox=8'hED; 8'h54: aes_sbox=8'h20; 8'h55: aes_sbox=8'hFC; 8'h56: aes_sbox=8'hB1; 8'h57: aes_sbox=8'h5B;
            8'h58: aes_sbox=8'h6A; 8'h59: aes_sbox=8'hCB; 8'h5A: aes_sbox=8'hBE; 8'h5B: aes_sbox=8'h39; 8'h5C: aes_sbox=8'h4A; 8'h5D: aes_sbox=8'h4C; 8'h5E: aes_sbox=8'h58; 8'h5F: aes_sbox=8'hCF;
            8'h60: aes_sbox=8'hD0; 8'h61: aes_sbox=8'hEF; 8'h62: aes_sbox=8'hAA; 8'h63: aes_sbox=8'hFB; 8'h64: aes_sbox=8'h43; 8'h65: aes_sbox=8'h4D; 8'h66: aes_sbox=8'h33; 8'h67: aes_sbox=8'h85;
            8'h68: aes_sbox=8'h45; 8'h69: aes_sbox=8'hF9; 8'h6A: aes_sbox=8'h02; 8'h6B: aes_sbox=8'h7F; 8'h6C: aes_sbox=8'h50; 8'h6D: aes_sbox=8'h3C; 8'h6E: aes_sbox=8'h9F; 8'h6F: aes_sbox=8'hA8;
            8'h70: aes_sbox=8'h51; 8'h71: aes_sbox=8'hA3; 8'h72: aes_sbox=8'h40; 8'h73: aes_sbox=8'h8F; 8'h74: aes_sbox=8'h92; 8'h75: aes_sbox=8'h9D; 8'h76: aes_sbox=8'h38; 8'h77: aes_sbox=8'hF5;
            8'h78: aes_sbox=8'hBC; 8'h79: aes_sbox=8'hB6; 8'h7A: aes_sbox=8'hDA; 8'h7B: aes_sbox=8'h21; 8'h7C: aes_sbox=8'h10; 8'h7D: aes_sbox=8'hFF; 8'h7E: aes_sbox=8'hF3; 8'h7F: aes_sbox=8'hD2;
            8'h80: aes_sbox=8'hCD; 8'h81: aes_sbox=8'h0C; 8'h82: aes_sbox=8'h13; 8'h83: aes_sbox=8'hEC; 8'h84: aes_sbox=8'h5F; 8'h85: aes_sbox=8'h97; 8'h86: aes_sbox=8'h44; 8'h87: aes_sbox=8'h17;
            8'h88: aes_sbox=8'hC4; 8'h89: aes_sbox=8'hA7; 8'h8A: aes_sbox=8'h7E; 8'h8B: aes_sbox=8'h3D; 8'h8C: aes_sbox=8'h64; 8'h8D: aes_sbox=8'h5D; 8'h8E: aes_sbox=8'h19; 8'h8F: aes_sbox=8'h73;
            8'h90: aes_sbox=8'h60; 8'h91: aes_sbox=8'h81; 8'h92: aes_sbox=8'h4F; 8'h93: aes_sbox=8'hDC; 8'h94: aes_sbox=8'h22; 8'h95: aes_sbox=8'h2A; 8'h96: aes_sbox=8'h90; 8'h97: aes_sbox=8'h88;
            8'h98: aes_sbox=8'h46; 8'h99: aes_sbox=8'hEE; 8'h9A: aes_sbox=8'hB8; 8'h9B: aes_sbox=8'h14; 8'h9C: aes_sbox=8'hDE; 8'h9D: aes_sbox=8'h5E; 8'h9E: aes_sbox=8'h0B; 8'h9F: aes_sbox=8'hDB;
            8'hA0: aes_sbox=8'hE0; 8'hA1: aes_sbox=8'h32; 8'hA2: aes_sbox=8'h3A; 8'hA3: aes_sbox=8'h0A; 8'hA4: aes_sbox=8'h49; 8'hA5: aes_sbox=8'h06; 8'hA6: aes_sbox=8'h24; 8'hA7: aes_sbox=8'h5C;
            8'hA8: aes_sbox=8'hC2; 8'hA9: aes_sbox=8'hD3; 8'hAA: aes_sbox=8'hAC; 8'hAB: aes_sbox=8'h62; 8'hAC: aes_sbox=8'h91; 8'hAD: aes_sbox=8'h95; 8'hAE: aes_sbox=8'hE4; 8'hAF: aes_sbox=8'h79;
            8'hB0: aes_sbox=8'hE7; 8'hB1: aes_sbox=8'hC8; 8'hB2: aes_sbox=8'h37; 8'hB3: aes_sbox=8'h6D; 8'hB4: aes_sbox=8'h8D; 8'hB5: aes_sbox=8'hD5; 8'hB6: aes_sbox=8'h4E; 8'hB7: aes_sbox=8'hA9;
            8'hB8: aes_sbox=8'h6C; 8'hB9: aes_sbox=8'h56; 8'hBA: aes_sbox=8'hF4; 8'hBB: aes_sbox=8'hEA; 8'hBC: aes_sbox=8'h65; 8'hBD: aes_sbox=8'h7A; 8'hBE: aes_sbox=8'hAE; 8'hBF: aes_sbox=8'h08;
            8'hC0: aes_sbox=8'hBA; 8'hC1: aes_sbox=8'h78; 8'hC2: aes_sbox=8'h25; 8'hC3: aes_sbox=8'h2E; 8'hC4: aes_sbox=8'h1C; 8'hC5: aes_sbox=8'hA6; 8'hC6: aes_sbox=8'hB4; 8'hC7: aes_sbox=8'hC6;
            8'hC8: aes_sbox=8'hE8; 8'hC9: aes_sbox=8'hDD; 8'hCA: aes_sbox=8'h74; 8'hCB: aes_sbox=8'h1F; 8'hCC: aes_sbox=8'h4B; 8'hCD: aes_sbox=8'hBD; 8'hCE: aes_sbox=8'h8B; 8'hCF: aes_sbox=8'h8A;
            8'hD0: aes_sbox=8'h70; 8'hD1: aes_sbox=8'h3E; 8'hD2: aes_sbox=8'hB5; 8'hD3: aes_sbox=8'h66; 8'hD4: aes_sbox=8'h48; 8'hD5: aes_sbox=8'h03; 8'hD6: aes_sbox=8'hF6; 8'hD7: aes_sbox=8'h0E;
            8'hD8: aes_sbox=8'h61; 8'hD9: aes_sbox=8'h35; 8'hDA: aes_sbox=8'h57; 8'hDB: aes_sbox=8'hB9; 8'hDC: aes_sbox=8'h86; 8'hDD: aes_sbox=8'hC1; 8'hDE: aes_sbox=8'h1D; 8'hDF: aes_sbox=8'h9E;
            8'hE0: aes_sbox=8'hE1; 8'hE1: aes_sbox=8'hF8; 8'hE2: aes_sbox=8'h98; 8'hE3: aes_sbox=8'h11; 8'hE4: aes_sbox=8'h69; 8'hE5: aes_sbox=8'hD9; 8'hE6: aes_sbox=8'h8E; 8'hE7: aes_sbox=8'h94;
            8'hE8: aes_sbox=8'h9B; 8'hE9: aes_sbox=8'h1E; 8'hEA: aes_sbox=8'h87; 8'hEB: aes_sbox=8'hE9; 8'hEC: aes_sbox=8'hCE; 8'hED: aes_sbox=8'h55; 8'hEE: aes_sbox=8'h28; 8'hEF: aes_sbox=8'hDF;
            8'hF0: aes_sbox=8'h8C; 8'hF1: aes_sbox=8'hA1; 8'hF2: aes_sbox=8'h89; 8'hF3: aes_sbox=8'h0D; 8'hF4: aes_sbox=8'hBF; 8'hF5: aes_sbox=8'hE6; 8'hF6: aes_sbox=8'h42; 8'hF7: aes_sbox=8'h68;
            8'hF8: aes_sbox=8'h41; 8'hF9: aes_sbox=8'h99; 8'hFA: aes_sbox=8'h2D; 8'hFB: aes_sbox=8'h0F; 8'hFC: aes_sbox=8'hB0; 8'hFD: aes_sbox=8'h54; 8'hFE: aes_sbox=8'hBB; 8'hFF: aes_sbox=8'h16;
        endcase
    endfunction

    // Exact NIST FIPS-197 Inverse AES S-Box
    function automatic logic [7:0] aes_inv_sbox(input logic [7:0] x);
        case (x)
            8'h00: aes_inv_sbox=8'h52; 8'h01: aes_inv_sbox=8'h09; 8'h02: aes_inv_sbox=8'h6A; 8'h03: aes_inv_sbox=8'hD5; 8'h04: aes_inv_sbox=8'h30; 8'h05: aes_inv_sbox=8'h36; 8'h06: aes_inv_sbox=8'hA5; 8'h07: aes_inv_sbox=8'h38;
            8'h08: aes_inv_sbox=8'hBF; 8'h09: aes_inv_sbox=8'h40; 8'h0A: aes_inv_sbox=8'hA3; 8'h0B: aes_inv_sbox=8'h9E; 8'h0C: aes_inv_sbox=8'h81; 8'h0D: aes_inv_sbox=8'hF3; 8'h0E: aes_inv_sbox=8'hD7; 8'h0F: aes_inv_sbox=8'hFB;
            8'h10: aes_inv_sbox=8'h7C; 8'h11: aes_inv_sbox=8'hE3; 8'h12: aes_inv_sbox=8'h39; 8'h13: aes_inv_sbox=8'h82; 8'h14: aes_inv_sbox=8'h9B; 8'h15: aes_inv_sbox=8'h2F; 8'h16: aes_inv_sbox=8'hFF; 8'h17: aes_inv_sbox=8'h87;
            8'h18: aes_inv_sbox=8'h34; 8'h19: aes_inv_sbox=8'h8E; 8'h1A: aes_inv_sbox=8'h43; 8'h1B: aes_inv_sbox=8'h44; 8'h1C: aes_inv_sbox=8'hC4; 8'h1D: aes_inv_sbox=8'hDE; 8'h1E: aes_inv_sbox=8'hE9; 8'h1F: aes_inv_sbox=8'hCB;
            8'h20: aes_inv_sbox=8'h54; 8'h21: aes_inv_sbox=8'h7B; 8'h22: aes_inv_sbox=8'h94; 8'h23: aes_inv_sbox=8'h32; 8'h24: aes_inv_sbox=8'hA6; 8'h25: aes_inv_sbox=8'hC2; 8'h26: aes_inv_sbox=8'h23; 8'h27: aes_inv_sbox=8'h3D;
            8'h28: aes_inv_sbox=8'hEE; 8'h29: aes_inv_sbox=8'h4C; 8'h2A: aes_inv_sbox=8'h95; 8'h2B: aes_inv_sbox=8'h0B; 8'h2C: aes_inv_sbox=8'h42; 8'h2D: aes_inv_sbox=8'hFA; 8'h2E: aes_inv_sbox=8'hC3; 8'h2F: aes_inv_sbox=8'h4E;
            8'h30: aes_inv_sbox=8'h08; 8'h31: aes_inv_sbox=8'h2E; 8'h32: aes_inv_sbox=8'hA1; 8'h33: aes_inv_sbox=8'h66; 8'h34: aes_inv_sbox=8'h28; 8'h35: aes_inv_sbox=8'hD9; 8'h36: aes_inv_sbox=8'h24; 8'h37: aes_inv_sbox=8'hB2;
            8'h38: aes_inv_sbox=8'h76; 8'h39: aes_inv_sbox=8'h5B; 8'h3A: aes_inv_sbox=8'hA2; 8'h3B: aes_inv_sbox=8'h49; 8'h3C: aes_inv_sbox=8'h6D; 8'h3D: aes_inv_sbox=8'h8B; 8'h3E: aes_inv_sbox=8'hD1; 8'h3F: aes_inv_sbox=8'h25;
            8'h40: aes_inv_sbox=8'h72; 8'h41: aes_inv_sbox=8'hF8; 8'h42: aes_inv_sbox=8'hF6; 8'h43: aes_inv_sbox=8'h64; 8'h44: aes_inv_sbox=8'h86; 8'h45: aes_inv_sbox=8'h68; 8'h46: aes_inv_sbox=8'h98; 8'h47: aes_inv_sbox=8'h16;
            8'h48: aes_inv_sbox=8'hD4; 8'h49: aes_inv_sbox=8'hA4; 8'h4A: aes_inv_sbox=8'h5C; 8'h4B: aes_inv_sbox=8'hCC; 8'h4C: aes_inv_sbox=8'h5D; 8'h4D: aes_inv_sbox=8'h65; 8'h4E: aes_inv_sbox=8'hB6; 8'h4F: aes_inv_sbox=8'h92;
            8'h50: aes_inv_sbox=8'h6C; 8'h51: aes_inv_sbox=8'h70; 8'h52: aes_inv_sbox=8'h48; 8'h53: aes_inv_sbox=8'h50; 8'h54: aes_inv_sbox=8'hFD; 8'h55: aes_inv_sbox=8'hED; 8'h56: aes_inv_sbox=8'hB9; 8'h57: aes_inv_sbox=8'hDA;
            8'h58: aes_inv_sbox=8'h5E; 8'h59: aes_inv_sbox=8'h15; 8'h5A: aes_inv_sbox=8'h46; 8'h5B: aes_inv_sbox=8'h57; 8'h5C: aes_inv_sbox=8'hA7; 8'h5D: aes_inv_sbox=8'h8D; 8'h5E: aes_inv_sbox=8'h9D; 8'h5F: aes_inv_sbox=8'h84;
            8'h60: aes_inv_sbox=8'h90; 8'h61: aes_inv_sbox=8'hD8; 8'h62: aes_inv_sbox=8'hAB; 8'h63: aes_inv_sbox=8'h00; 8'h64: aes_inv_sbox=8'h8C; 8'h65: aes_inv_sbox=8'hBC; 8'h66: aes_inv_sbox=8'hD3; 8'h67: aes_inv_sbox=8'h0A;
            8'h68: aes_inv_sbox=8'hF7; 8'h69: aes_inv_sbox=8'hE4; 8'h6A: aes_inv_sbox=8'h58; 8'h6B: aes_inv_sbox=8'h05; 8'h6C: aes_inv_sbox=8'hB8; 8'h6D: aes_inv_sbox=8'hB3; 8'h6E: aes_inv_sbox=8'h45; 8'h6F: aes_inv_sbox=8'h06;
            8'h70: aes_inv_sbox=8'hD0; 8'h71: aes_inv_sbox=8'h2C; 8'h72: aes_inv_sbox=8'h1E; 8'h73: aes_inv_sbox=8'h8F; 8'h74: aes_inv_sbox=8'hCA; 8'h75: aes_inv_sbox=8'h3F; 8'h76: aes_inv_sbox=8'h0F; 8'h77: aes_inv_sbox=8'h02;
            8'h78: aes_inv_sbox=8'hC1; 8'h79: aes_inv_sbox=8'hAF; 8'h7A: aes_inv_sbox=8'hBD; 8'h7B: aes_inv_sbox=8'h03; 8'h7C: aes_inv_sbox=8'h01; 8'h7D: aes_inv_sbox=8'h13; 8'h7E: aes_inv_sbox=8'h8A; 8'h7F: aes_inv_sbox=8'h6B;
            8'h80: aes_inv_sbox=8'h3A; 8'h81: aes_inv_sbox=8'h91; 8'h82: aes_inv_sbox=8'h11; 8'h83: aes_inv_sbox=8'h41; 8'h84: aes_inv_sbox=8'h4F; 8'h85: aes_inv_sbox=8'h67; 8'h86: aes_inv_sbox=8'hDC; 8'h87: aes_inv_sbox=8'hEA;
            8'h88: aes_inv_sbox=8'h97; 8'h89: aes_inv_sbox=8'hF2; 8'h8A: aes_inv_sbox=8'hCF; 8'h8B: aes_inv_sbox=8'hCE; 8'h8C: aes_inv_sbox=8'hF0; 8'h8D: aes_inv_sbox=8'hB4; 8'h8E: aes_inv_sbox=8'hE6; 8'h8F: aes_inv_sbox=8'h73;
            8'h90: aes_inv_sbox=8'h96; 8'h91: aes_inv_sbox=8'hAC; 8'h92: aes_inv_sbox=8'h74; 8'h93: aes_inv_sbox=8'h22; 8'h94: aes_inv_sbox=8'hE7; 8'h95: aes_inv_sbox=8'hAD; 8'h96: aes_inv_sbox=8'h35; 8'h97: aes_inv_sbox=8'h85;
            8'h98: aes_inv_sbox=8'hE2; 8'h99: aes_inv_sbox=8'hF9; 8'h9A: aes_inv_sbox=8'h37; 8'h9B: aes_inv_sbox=8'hE8; 8'h9C: aes_inv_sbox=8'h1C; 8'h9D: aes_inv_sbox=8'h75; 8'h9E: aes_inv_sbox=8'hDF; 8'h9F: aes_inv_sbox=8'h6E;
            8'hA0: aes_inv_sbox=8'h47; 8'hA1: aes_inv_sbox=8'hF1; 8'hA2: aes_inv_sbox=8'h1A; 8'hA3: aes_inv_sbox=8'h71; 8'hA4: aes_inv_sbox=8'h1D; 8'hA5: aes_inv_sbox=8'h29; 8'hA6: aes_inv_sbox=8'hC5; 8'hA7: aes_inv_sbox=8'h89;
            8'hA8: aes_inv_sbox=8'h6F; 8'hA9: aes_inv_sbox=8'hB7; 8'hAA: aes_inv_sbox=8'h62; 8'hAB: aes_inv_sbox=8'h0E; 8'hAC: aes_inv_sbox=8'hAA; 8'hAD: aes_inv_sbox=8'h18; 8'hAE: aes_inv_sbox=8'hBE; 8'hAF: aes_inv_sbox=8'h1B;
            8'hB0: aes_inv_sbox=8'hFC; 8'hB1: aes_inv_sbox=8'h56; 8'hB2: aes_inv_sbox=8'h3E; 8'hB3: aes_inv_sbox=8'h4B; 8'hB4: aes_inv_sbox=8'hC6; 8'hB5: aes_inv_sbox=8'hD2; 8'hB6: aes_inv_sbox=8'h79; 8'hB7: aes_inv_sbox=8'h20;
            8'hB8: aes_inv_sbox=8'h9A; 8'hB9: aes_inv_sbox=8'hDB; 8'hBA: aes_inv_sbox=8'hC0; 8'hBB: aes_inv_sbox=8'hFE; 8'hBC: aes_inv_sbox=8'h78; 8'hBD: aes_inv_sbox=8'hCD; 8'hBE: aes_inv_sbox=8'h5A; 8'hBF: aes_inv_sbox=8'hF4;
            8'hC0: aes_inv_sbox=8'h1F; 8'hC1: aes_inv_sbox=8'hDD; 8'hC2: aes_inv_sbox=8'hA8; 8'hC3: aes_inv_sbox=8'h33; 8'hC4: aes_inv_sbox=8'h88; 8'hC5: aes_inv_sbox=8'h07; 8'hC6: aes_inv_sbox=8'hC7; 8'hC7: aes_inv_sbox=8'h31;
            8'hC8: aes_inv_sbox=8'hB1; 8'hC9: aes_inv_sbox=8'h12; 8'hCA: aes_inv_sbox=8'h10; 8'hCB: aes_inv_sbox=8'h59; 8'hCC: aes_inv_sbox=8'h27; 8'hCD: aes_inv_sbox=8'h80; 8'hCE: aes_inv_sbox=8'hEC; 8'hCF: aes_inv_sbox=8'h5F;
            8'hD0: aes_inv_sbox=8'h60; 8'hD1: aes_inv_sbox=8'h51; 8'hD2: aes_inv_sbox=8'h7F; 8'hD3: aes_inv_sbox=8'hA9; 8'hD4: aes_inv_sbox=8'h19; 8'hD5: aes_inv_sbox=8'hB5; 8'hD6: aes_inv_sbox=8'h4A; 8'hD7: aes_inv_sbox=8'h0D;
            8'hD8: aes_inv_sbox=8'h2D; 8'hD9: aes_inv_sbox=8'hE5; 8'hDA: aes_inv_sbox=8'h7A; 8'hDB: aes_inv_sbox=8'h9F; 8'hDC: aes_inv_sbox=8'h93; 8'hDD: aes_inv_sbox=8'hC9; 8'hDE: aes_inv_sbox=8'h9C; 8'hDF: aes_inv_sbox=8'hEF;
            8'hE0: aes_inv_sbox=8'hA0; 8'hE1: aes_inv_sbox=8'hE0; 8'hE2: aes_inv_sbox=8'h3B; 8'hE3: aes_inv_sbox=8'h4D; 8'hE4: aes_inv_sbox=8'hAE; 8'hE5: aes_inv_sbox=8'h2A; 8'hE6: aes_inv_sbox=8'hF5; 8'hE7: aes_inv_sbox=8'hB0;
            8'hE8: aes_inv_sbox=8'hC8; 8'hE9: aes_inv_sbox=8'hEB; 8'hEA: aes_inv_sbox=8'hBB; 8'hEB: aes_inv_sbox=8'h3C; 8'hEC: aes_inv_sbox=8'h83; 8'hED: aes_inv_sbox=8'h53; 8'hEE: aes_inv_sbox=8'h99; 8'hEF: aes_inv_sbox=8'h61;
            8'hF0: aes_inv_sbox=8'h17; 8'hF1: aes_inv_sbox=8'h2B; 8'hF2: aes_inv_sbox=8'h04; 8'hF3: aes_inv_sbox=8'h7E; 8'hF4: aes_inv_sbox=8'hBA; 8'hF5: aes_inv_sbox=8'h77; 8'hF6: aes_inv_sbox=8'hD6; 8'hF7: aes_inv_sbox=8'h26;
            8'hF8: aes_inv_sbox=8'hE1; 8'hF9: aes_inv_sbox=8'h69; 8'hFA: aes_inv_sbox=8'h14; 8'hFB: aes_inv_sbox=8'h63; 8'hFC: aes_inv_sbox=8'h55; 8'hFD: aes_inv_sbox=8'h21; 8'hFE: aes_inv_sbox=8'h0C; 8'hFF: aes_inv_sbox=8'h7D;
        endcase
    endfunction

    // Exact FIPS-197 AES Round Constant Rcon[1..10]
    function automatic logic [7:0] aes_rcon(input logic [4:0] r);
        case (r)
            5'd1:    aes_rcon = 8'h01;
            5'd2:    aes_rcon = 8'h02;
            5'd3:    aes_rcon = 8'h04;
            5'd4:    aes_rcon = 8'h08;
            5'd5:    aes_rcon = 8'h10;
            5'd6:    aes_rcon = 8'h20;
            5'd7:    aes_rcon = 8'h40;
            5'd8:    aes_rcon = 8'h80;
            5'd9:    aes_rcon = 8'h1B;
            5'd10:   aes_rcon = 8'h36;
            default: aes_rcon = 8'h00;
        endcase
    endfunction

    // Exact FIPS-197 MixColumns on one 32-bit column {s3, s2, s1, s0}
    function automatic logic [31:0] aes_mix_col(input logic [31:0] col);
        logic [7:0] s0, s1, s2, s3;
        logic [7:0] m2_0, m2_1, m2_2, m2_3;
        logic [7:0] d0, d1, d2, d3;
        s0   = col[7:0];
        s1   = col[15:8];
        s2   = col[23:16];
        s3   = col[31:24];
        m2_0 = xtime_aes(s0);
        m2_1 = xtime_aes(s1);
        m2_2 = xtime_aes(s2);
        m2_3 = xtime_aes(s3);
        d0   = m2_0 ^ (m2_1 ^ s1) ^ s2 ^ s3;
        d1   = s0 ^ m2_1 ^ (m2_2 ^ s2) ^ s3;
        d2   = s0 ^ s1 ^ m2_2 ^ (m2_3 ^ s3);
        d3   = (m2_0 ^ s0) ^ s1 ^ s2 ^ m2_3;
        aes_mix_col = {d3, d2, d1, d0};
    endfunction

    // Exact FIPS-197 InvMixColumns on one 32-bit column {s3, s2, s1, s0}
    function automatic logic [31:0] aes_inv_mix_col(input logic [31:0] col);
        logic [7:0] s0, s1, s2, s3;
        logic [7:0] m2_0, m2_1, m2_2, m2_3;
        logic [7:0] m4_0, m4_1, m4_2, m4_3;
        logic [7:0] m8_0, m8_1, m8_2, m8_3;
        logic [7:0] m9_0, m9_1, m9_2, m9_3;
        logic [7:0] m11_0, m11_1, m11_2, m11_3;
        logic [7:0] m13_0, m13_1, m13_2, m13_3;
        logic [7:0] m14_0, m14_1, m14_2, m14_3;
        logic [7:0] d0, d1, d2, d3;
        s0 = col[7:0];   s1 = col[15:8];  s2 = col[23:16]; s3 = col[31:24];
        m2_0 = xtime_aes(s0);    m4_0 = xtime_aes(m2_0); m8_0 = xtime_aes(m4_0);
        m2_1 = xtime_aes(s1);    m4_1 = xtime_aes(m2_1); m8_1 = xtime_aes(m4_1);
        m2_2 = xtime_aes(s2);    m4_2 = xtime_aes(m2_2); m8_2 = xtime_aes(m4_2);
        m2_3 = xtime_aes(s3);    m4_3 = xtime_aes(m2_3); m8_3 = xtime_aes(m4_3);
        m9_0  = m8_0 ^ s0;              m9_1  = m8_1 ^ s1;
        m9_2  = m8_2 ^ s2;              m9_3  = m8_3 ^ s3;
        m11_0 = m8_0 ^ m2_0 ^ s0;       m11_1 = m8_1 ^ m2_1 ^ s1;
        m11_2 = m8_2 ^ m2_2 ^ s2;       m11_3 = m8_3 ^ m2_3 ^ s3;
        m13_0 = m8_0 ^ m4_0 ^ s0;       m13_1 = m8_1 ^ m4_1 ^ s1;
        m13_2 = m8_2 ^ m4_2 ^ s2;       m13_3 = m8_3 ^ m4_3 ^ s3;
        m14_0 = m8_0 ^ m4_0 ^ m2_0;     m14_1 = m8_1 ^ m4_1 ^ m2_1;
        m14_2 = m8_2 ^ m4_2 ^ m2_2;     m14_3 = m8_3 ^ m4_3 ^ m2_3;
        d0 = m14_0 ^ m11_1 ^ m13_2 ^ m9_3;
        d1 = m9_0  ^ m14_1 ^ m11_2 ^ m13_3;
        d2 = m13_0 ^ m9_1  ^ m14_2 ^ m11_3;
        d3 = m11_0 ^ m13_1 ^ m9_2  ^ m14_3;
        aes_inv_mix_col = {d3, d2, d1, d0};
    endfunction

    // Exact Zvkned AES Encrypt round (`do_mix=1` -> vaesem, `do_mix=0` -> vaesef)
    function automatic logic [127:0] aes_enc_round128(
        input logic [127:0] state,
        input logic [127:0] rk,
        input logic         do_mix
    );
        logic [127:0] sub;
        logic [127:0] shifted;
        logic [127:0] mixed;
        integer b, c, r;
        sub     = 128'd0;
        shifted = 128'd0;
        mixed   = 128'd0;
        for (b = 0; b < 16; b = b + 1) begin
            sub[b*8 +: 8] = aes_sbox(state[b*8 +: 8]);
        end
        for (c = 0; c < 4; c = c + 1) begin
            for (r = 0; r < 4; r = r + 1) begin
                shifted[(c*4 + r)*8 +: 8] = sub[(((c + r) & 3)*4 + r)*8 +: 8];
            end
        end
        if (do_mix) begin
            for (c = 0; c < 4; c = c + 1) begin
                mixed[c*32 +: 32] = aes_mix_col(shifted[c*32 +: 32]);
            end
        end else begin
            mixed = shifted;
        end
        aes_enc_round128 = mixed ^ rk;
    endfunction

    // Exact Zvkned AES Decrypt round (`do_invmix=1` -> vaesdm, `do_invmix=0` -> vaesdf)
    // Per RISC-V Zvkned: InvShiftRows -> InvSubBytes -> AddRoundKey [-> InvMixColumns]
    function automatic logic [127:0] aes_dec_round128(
        input logic [127:0] state,
        input logic [127:0] rk,
        input logic         do_invmix
    );
        logic [127:0] shifted;
        logic [127:0] sub;
        logic [127:0] ark;
        logic [127:0] out;
        integer b, c, r;
        shifted = 128'd0;
        sub     = 128'd0;
        out     = 128'd0;
        for (c = 0; c < 4; c = c + 1) begin
            for (r = 0; r < 4; r = r + 1) begin
                shifted[(c*4 + r)*8 +: 8] = state[(((c + 4 - r) & 3)*4 + r)*8 +: 8];
            end
        end
        for (b = 0; b < 16; b = b + 1) begin
            sub[b*8 +: 8] = aes_inv_sbox(shifted[b*8 +: 8]);
        end
        ark = sub ^ rk;
        if (do_invmix) begin
            for (c = 0; c < 4; c = c + 1) begin
                out[c*32 +: 32] = aes_inv_mix_col(ark[c*32 +: 32]);
            end
        end else begin
            out = ark;
        end
        aes_dec_round128 = out;
    endfunction

    // Exact Zvkned AES-128 Key Schedule (`vaeskf1.vi`, rcon in 1..10)
    function automatic logic [127:0] aes_kf1_vec(
        input logic [127:0] vs2,
        input logic [4:0]   rcon
    );
        logic [31:0] w0, w1, w2, w3, sub_rot;
        logic [31:0] n0, n1, n2, n3;
        w0 = vs2[31:0];
        w1 = vs2[63:32];
        w2 = vs2[95:64];
        w3 = vs2[127:96];
        // RotWord([b0,b1,b2,b3]) = [b1,b2,b3,b0] -> little-endian {b0, b3, b2, b1}
        sub_rot = {
            aes_sbox(w3[7:0]),
            aes_sbox(w3[31:24]),
            aes_sbox(w3[23:16]),
            aes_sbox(w3[15:8])
        } ^ {24'd0, aes_rcon(rcon)};
        n0 = w0 ^ sub_rot;
        n1 = w1 ^ n0;
        n2 = w2 ^ n1;
        n3 = w3 ^ n2;
        aes_kf1_vec = {n3, n2, n1, n0};
    endfunction

    // Exact Zvkned AES-256 Key Schedule (`vaeskf2.vi`, rcon in 2..14)
    function automatic logic [127:0] aes_kf2_vec(
        input logic [127:0] vd_prev,
        input logic [31:0]  w3,
        input logic [4:0]   rcon
    );
        logic [31:0] temp;
        logic [31:0] n0, n1, n2, n3;
        if (!rcon[0]) begin
            temp = {
                aes_sbox(w3[7:0]),
                aes_sbox(w3[31:24]),
                aes_sbox(w3[23:16]),
                aes_sbox(w3[15:8])
            } ^ {24'd0, aes_rcon(rcon >> 1)};
        end else begin
            temp = {
                aes_sbox(w3[31:24]),
                aes_sbox(w3[23:16]),
                aes_sbox(w3[15:8]),
                aes_sbox(w3[7:0])
            };
        end
        n0 = vd_prev[31:0]   ^ temp;
        n1 = vd_prev[63:32]  ^ n0;
        n2 = vd_prev[95:64]  ^ n1;
        n3 = vd_prev[127:96] ^ n2;
        aes_kf2_vec = {n3, n2, n1, n0};
    endfunction

    // =========================================================================
    // Exact Carryless Multiply (Zvbc) & SP 800-38D GF(2^128) GHASH/GMUL (Zvkg)
    // =========================================================================
    function automatic logic [127:0] clmul64(input logic [63:0] a, input logic [63:0] b);
        logic [127:0] acc;
        integer i;
        acc = 128'd0;
        for (i = 0; i < 64; i = i + 1) begin
            if (b[i]) begin
                acc = acc ^ ({64'd0, a} << i);
            end
        end
        clmul64 = acc;
    endfunction

    function automatic logic [127:0] vclmul_vec(
        input logic [127:0] vs2,
        input logic [127:0] vs1,
        input logic         high_half
    );
        logic [127:0] p0, p1;
        p0 = clmul64(vs2[63:0],   vs1[63:0]);
        p1 = clmul64(vs2[127:64], vs1[127:64]);
        vclmul_vec = high_half ? {p1[127:64], p0[127:64]} : {p1[63:0], p0[63:0]};
    endfunction

    // Exact GF(2^128) multiply-reduce mod (x^128 + x^7 + x^2 + x + 1) in SP 800-38D
    // / RISC-V Zvkg bit order (brev8 per byte).
    function automatic logic [127:0] ghash128(
        input logic [127:0] y_in,
        input logic [127:0] h_in,
        input logic [127:0] x_in
    );
        logic [127:0] s, h;
        logic [127:0] lo, hi, mid;
        logic [255:0] prod;
        logic [127:0] p_lo, p_hi;
        logic [134:0] h_fold;
        logic [6:0]   ov;
        logic [127:0] red;

        s      = brev8_128(y_in ^ x_in);
        h      = brev8_128(h_in);
        lo     = clmul64(s[63:0],   h[63:0]);
        hi     = clmul64(s[127:64], h[127:64]);
        mid    = clmul64(s[63:0] ^ s[127:64], h[63:0] ^ h[127:64]) ^ lo ^ hi;
        prod   = {hi, lo} ^ {64'd0, mid, 64'd0};
        p_lo   = prod[127:0];
        p_hi   = prod[255:128];
        h_fold = {7'd0, p_hi} ^ {6'd0, p_hi, 1'b0} ^ {5'd0, p_hi, 2'd0} ^ {p_hi, 7'd0};
        ov     = h_fold[134:128];
        red    = p_lo ^ h_fold[127:0] ^
                 {121'd0, ov} ^ {120'd0, ov, 1'b0} ^ {119'd0, ov, 2'd0} ^ {114'd0, ov, 7'd0};
        ghash128 = brev8_128(red);
    endfunction

    // =========================================================================
    // Exact NIST FIPS-180-4 SHA-256 (SEW=32) & SHA-512 (SEW=64) (Zvknha/Zvknhb)
    // =========================================================================
    function automatic logic [31:0] sha256_bsig0(input logic [31:0] x);
        sha256_bsig0 = rotr32(x, 2) ^ rotr32(x, 13) ^ rotr32(x, 22);
    endfunction
    function automatic logic [31:0] sha256_bsig1(input logic [31:0] x);
        sha256_bsig1 = rotr32(x, 6) ^ rotr32(x, 11) ^ rotr32(x, 25);
    endfunction
    function automatic logic [31:0] sha256_ssig0(input logic [31:0] x);
        sha256_ssig0 = rotr32(x, 7) ^ rotr32(x, 18) ^ (x >> 3);
    endfunction
    function automatic logic [31:0] sha256_ssig1(input logic [31:0] x);
        sha256_ssig1 = rotr32(x, 17) ^ rotr32(x, 19) ^ (x >> 10);
    endfunction

    // vsha2ch.vv / vsha2cl.vv for SHA-256 (SEW=32):
    //   vd_old = {c, d, g, h}, vs2 = {a, b, e, f}, vs1 = {wk3, wk2, wk1, wk0}
    //   returns {a2, b2, e2, f2} after 2 exact FIPS-180-4 rounds
    function automatic logic [127:0] sha256_compress2(
        input logic [127:0] cdgh,
        input logic [127:0] abef,
        input logic [127:0] wk,
        input logic         use_hi
    );
        logic [31:0] a, b, c, d, e, f, g, h;
        logic [31:0] w0, w1, t1_0, t2_0, a1, e1, t1_1, t2_1, a2, e2;
        c  = cdgh[127:96]; d = cdgh[95:64]; g = cdgh[63:32]; h = cdgh[31:0];
        a  = abef[127:96]; b = abef[95:64]; e = abef[63:32]; f = abef[31:0];
        w0 = use_hi ? wk[95:64]  : wk[31:0];
        w1 = use_hi ? wk[127:96] : wk[63:32];

        t1_0 = h + sha256_bsig1(e) + ((e & f) ^ (~e & g)) + w0;
        t2_0 = sha256_bsig0(a) + ((a & b) ^ (a & c) ^ (b & c));
        a1   = t1_0 + t2_0;
        e1   = d + t1_0;

        t1_1 = g + sha256_bsig1(e1) + ((e1 & e) ^ (~e1 & f)) + w1;
        t2_1 = sha256_bsig0(a1) + ((a1 & a) ^ (a1 & b) ^ (a & b));
        a2   = t1_1 + t2_1;
        e2   = c + t1_1;
        sha256_compress2 = {a2, a1, e2, e1};
    endfunction

    // vsha2ms.vv for SHA-256 (SEW=32):
    //   vd={W3,W2,W1,W0}, vs2={W11,W10,W9,W4}, vs1_pack={W15,W14,W12} -> {W19,W18,W17,W16}
    function automatic logic [127:0] sha256_msg_sched(
        input logic [127:0] vd_w,
        input logic [127:0] vs2_w,
        input logic [95:0]  vs1_pack
    );
        logic [31:0] w0, w1, w2, w3, w4, w9, w10, w11, w12, w14, w15;
        logic [31:0] w16, w17, w18, w19;
        w0  = vd_w[31:0];     w1  = vd_w[63:32];    w2  = vd_w[95:64];    w3  = vd_w[127:96];
        w4  = vs2_w[31:0];    w9  = vs2_w[63:32];   w10 = vs2_w[95:64];   w11 = vs2_w[127:96];
        w12 = vs1_pack[31:0]; w14 = vs1_pack[63:32]; w15 = vs1_pack[95:64];

        w16 = sha256_ssig1(w14) + w9  + sha256_ssig0(w1) + w0;
        w17 = sha256_ssig1(w15) + w10 + sha256_ssig0(w2) + w1;
        w18 = sha256_ssig1(w16) + w11 + sha256_ssig0(w3) + w2;
        w19 = sha256_ssig1(w17) + w12 + sha256_ssig0(w4) + w3;
        sha256_msg_sched = {w19, w18, w17, w16};
    endfunction

    function automatic logic [63:0] sha512_bsig0(input logic [63:0] x);
        sha512_bsig0 = rotr64(x, 28) ^ rotr64(x, 34) ^ rotr64(x, 39);
    endfunction
    function automatic logic [63:0] sha512_bsig1(input logic [63:0] x);
        sha512_bsig1 = rotr64(x, 14) ^ rotr64(x, 18) ^ rotr64(x, 41);
    endfunction
    function automatic logic [63:0] sha512_ssig0(input logic [63:0] x);
        sha512_ssig0 = rotr64(x, 1) ^ rotr64(x, 8) ^ (x >> 7);
    endfunction
    function automatic logic [63:0] sha512_ssig1(input logic [63:0] x);
        sha512_ssig1 = rotr64(x, 19) ^ rotr64(x, 61) ^ (x >> 6);
    endfunction

    // vsha2ch.vv / vsha2cl.vv for SHA-512 (SEW=64, 256-bit LMUL=2 element group)
    function automatic logic [255:0] sha512_compress2(
        input logic [255:0] cdgh,
        input logic [255:0] abef,
        input logic [255:0] wk,
        input logic         use_hi
    );
        logic [63:0] a, b, c, d, e, f, g, h;
        logic [63:0] w0, w1, t1_0, t2_0, a1, e1, t1_1, t2_1, a2, e2;
        c  = cdgh[255:192]; d = cdgh[191:128]; g = cdgh[127:64]; h = cdgh[63:0];
        a  = abef[255:192]; b = abef[191:128]; e = abef[127:64]; f = abef[63:0];
        w0 = use_hi ? wk[191:128] : wk[63:0];
        w1 = use_hi ? wk[255:192] : wk[127:64];

        t1_0 = h + sha512_bsig1(e) + ((e & f) ^ (~e & g)) + w0;
        t2_0 = sha512_bsig0(a) + ((a & b) ^ (a & c) ^ (b & c));
        a1   = t1_0 + t2_0;
        e1   = d + t1_0;

        t1_1 = g + sha512_bsig1(e1) + ((e1 & e) ^ (~e1 & f)) + w1;
        t2_1 = sha512_bsig0(a1) + ((a1 & a) ^ (a1 & b) ^ (a & b));
        a2   = t1_1 + t2_1;
        e2   = c + t1_1;
        sha512_compress2 = {a2, a1, e2, e1};
    endfunction

    // vsha2ms.vv for SHA-512 (SEW=64, 256-bit LMUL=2 element group)
    function automatic logic [255:0] sha512_msg_sched(
        input logic [255:0] vd_w,
        input logic [255:0] vs2_w,
        input logic [191:0] vs1_pack
    );
        logic [63:0] w0, w1, w2, w3, w4, w9, w10, w11, w12, w14, w15;
        logic [63:0] w16, w17, w18, w19;
        w0  = vd_w[63:0];     w1  = vd_w[127:64];   w2  = vd_w[191:128];  w3  = vd_w[255:192];
        w4  = vs2_w[63:0];    w9  = vs2_w[127:64];  w10 = vs2_w[191:128]; w11 = vs2_w[255:192];
        w12 = vs1_pack[63:0]; w14 = vs1_pack[127:64]; w15 = vs1_pack[191:128];

        w16 = sha512_ssig1(w14) + w9  + sha512_ssig0(w1) + w0;
        w17 = sha512_ssig1(w15) + w10 + sha512_ssig0(w2) + w1;
        w18 = sha512_ssig1(w16) + w11 + sha512_ssig0(w3) + w2;
        w19 = sha512_ssig1(w17) + w12 + sha512_ssig0(w4) + w3;
        sha512_msg_sched = {w19, w18, w17, w16};
    endfunction

    // =========================================================================
    // Zvksg: Exact SM4 Round (Zvksed) & SM3 Compression (Zvksh)
    // (GB/T 32907-2016 GF(2^8) multiplicative inverse poly 0x1F5 S-Box LUT)
    // =========================================================================
    function automatic logic [7:0] sm4_sbox(input logic [7:0] x);
        case (x)
            8'h00: sm4_sbox=8'hD6; 8'h01: sm4_sbox=8'h90; 8'h02: sm4_sbox=8'hE9; 8'h03: sm4_sbox=8'hFE; 8'h04: sm4_sbox=8'hCC; 8'h05: sm4_sbox=8'hE1; 8'h06: sm4_sbox=8'h3D; 8'h07: sm4_sbox=8'hB7;
            8'h08: sm4_sbox=8'h16; 8'h09: sm4_sbox=8'hB6; 8'h0A: sm4_sbox=8'h14; 8'h0B: sm4_sbox=8'hC2; 8'h0C: sm4_sbox=8'h28; 8'h0D: sm4_sbox=8'hFB; 8'h0E: sm4_sbox=8'h2C; 8'h0F: sm4_sbox=8'h05;
            8'h10: sm4_sbox=8'h2B; 8'h11: sm4_sbox=8'h67; 8'h12: sm4_sbox=8'h9A; 8'h13: sm4_sbox=8'h76; 8'h14: sm4_sbox=8'h2A; 8'h15: sm4_sbox=8'hBE; 8'h16: sm4_sbox=8'h04; 8'h17: sm4_sbox=8'hC3;
            8'h18: sm4_sbox=8'hAA; 8'h19: sm4_sbox=8'h44; 8'h1A: sm4_sbox=8'h13; 8'h1B: sm4_sbox=8'h26; 8'h1C: sm4_sbox=8'h49; 8'h1D: sm4_sbox=8'h86; 8'h1E: sm4_sbox=8'h06; 8'h1F: sm4_sbox=8'h99;
            8'h20: sm4_sbox=8'h9C; 8'h21: sm4_sbox=8'h42; 8'h22: sm4_sbox=8'h50; 8'h23: sm4_sbox=8'hF4; 8'h24: sm4_sbox=8'h91; 8'h25: sm4_sbox=8'hEF; 8'h26: sm4_sbox=8'h98; 8'h27: sm4_sbox=8'h7A;
            8'h28: sm4_sbox=8'h33; 8'h29: sm4_sbox=8'h54; 8'h2A: sm4_sbox=8'h0B; 8'h2B: sm4_sbox=8'h43; 8'h2C: sm4_sbox=8'hED; 8'h2D: sm4_sbox=8'hCF; 8'h2E: sm4_sbox=8'hAC; 8'h2F: sm4_sbox=8'h62;
            8'h30: sm4_sbox=8'hE4; 8'h31: sm4_sbox=8'hB3; 8'h32: sm4_sbox=8'h1C; 8'h33: sm4_sbox=8'hA9; 8'h34: sm4_sbox=8'hC9; 8'h35: sm4_sbox=8'h08; 8'h36: sm4_sbox=8'hE8; 8'h37: sm4_sbox=8'h95;
            8'h38: sm4_sbox=8'h80; 8'h39: sm4_sbox=8'hDF; 8'h3A: sm4_sbox=8'h94; 8'h3B: sm4_sbox=8'hFA; 8'h3C: sm4_sbox=8'h75; 8'h3D: sm4_sbox=8'h8F; 8'h3E: sm4_sbox=8'h3F; 8'h3F: sm4_sbox=8'hA6;
            8'h40: sm4_sbox=8'h47; 8'h41: sm4_sbox=8'h07; 8'h42: sm4_sbox=8'hA7; 8'h43: sm4_sbox=8'hFC; 8'h44: sm4_sbox=8'hF3; 8'h45: sm4_sbox=8'h73; 8'h46: sm4_sbox=8'h17; 8'h47: sm4_sbox=8'hBA;
            8'h48: sm4_sbox=8'h83; 8'h49: sm4_sbox=8'h59; 8'h4A: sm4_sbox=8'h3C; 8'h4B: sm4_sbox=8'h19; 8'h4C: sm4_sbox=8'hE6; 8'h4D: sm4_sbox=8'h85; 8'h4E: sm4_sbox=8'h4F; 8'h4F: sm4_sbox=8'hA8;
            8'h50: sm4_sbox=8'h68; 8'h51: sm4_sbox=8'h6B; 8'h52: sm4_sbox=8'h81; 8'h53: sm4_sbox=8'hB2; 8'h54: sm4_sbox=8'h71; 8'h55: sm4_sbox=8'h64; 8'h56: sm4_sbox=8'hDA; 8'h57: sm4_sbox=8'h8B;
            8'h58: sm4_sbox=8'hF8; 8'h59: sm4_sbox=8'hEB; 8'h5A: sm4_sbox=8'h0F; 8'h5B: sm4_sbox=8'h4B; 8'h5C: sm4_sbox=8'h70; 8'h5D: sm4_sbox=8'h56; 8'h5E: sm4_sbox=8'h9D; 8'h5F: sm4_sbox=8'h35;
            8'h60: sm4_sbox=8'h1E; 8'h61: sm4_sbox=8'h24; 8'h62: sm4_sbox=8'h0E; 8'h63: sm4_sbox=8'h5E; 8'h64: sm4_sbox=8'h63; 8'h65: sm4_sbox=8'h58; 8'h66: sm4_sbox=8'hD1; 8'h67: sm4_sbox=8'hA2;
            8'h68: sm4_sbox=8'h25; 8'h69: sm4_sbox=8'h22; 8'h6A: sm4_sbox=8'h7C; 8'h6B: sm4_sbox=8'h3B; 8'h6C: sm4_sbox=8'h01; 8'h6D: sm4_sbox=8'h21; 8'h6E: sm4_sbox=8'h78; 8'h6F: sm4_sbox=8'h87;
            8'h70: sm4_sbox=8'hD4; 8'h71: sm4_sbox=8'h00; 8'h72: sm4_sbox=8'h46; 8'h73: sm4_sbox=8'h57; 8'h74: sm4_sbox=8'h9F; 8'h75: sm4_sbox=8'hD3; 8'h76: sm4_sbox=8'h27; 8'h77: sm4_sbox=8'h52;
            8'h78: sm4_sbox=8'h4C; 8'h79: sm4_sbox=8'h36; 8'h7A: sm4_sbox=8'h02; 8'h7B: sm4_sbox=8'hE7; 8'h7C: sm4_sbox=8'hA0; 8'h7D: sm4_sbox=8'hC4; 8'h7E: sm4_sbox=8'hC8; 8'h7F: sm4_sbox=8'h9E;
            8'h80: sm4_sbox=8'hEA; 8'h81: sm4_sbox=8'hBF; 8'h82: sm4_sbox=8'h8A; 8'h83: sm4_sbox=8'hD2; 8'h84: sm4_sbox=8'h40; 8'h85: sm4_sbox=8'hC7; 8'h86: sm4_sbox=8'h38; 8'h87: sm4_sbox=8'hB5;
            8'h88: sm4_sbox=8'hA3; 8'h89: sm4_sbox=8'hF7; 8'h8A: sm4_sbox=8'hF2; 8'h8B: sm4_sbox=8'hCE; 8'h8C: sm4_sbox=8'hF9; 8'h8D: sm4_sbox=8'h61; 8'h8E: sm4_sbox=8'h15; 8'h8F: sm4_sbox=8'hA1;
            8'h90: sm4_sbox=8'hE0; 8'h91: sm4_sbox=8'hAE; 8'h92: sm4_sbox=8'h5D; 8'h93: sm4_sbox=8'hA4; 8'h94: sm4_sbox=8'h9B; 8'h95: sm4_sbox=8'h34; 8'h96: sm4_sbox=8'h1A; 8'h97: sm4_sbox=8'h55;
            8'h98: sm4_sbox=8'hAD; 8'h99: sm4_sbox=8'h93; 8'h9A: sm4_sbox=8'h32; 8'h9B: sm4_sbox=8'h30; 8'h9C: sm4_sbox=8'hF5; 8'h9D: sm4_sbox=8'h8C; 8'h9E: sm4_sbox=8'hB1; 8'h9F: sm4_sbox=8'hE3;
            8'hA0: sm4_sbox=8'h1D; 8'hA1: sm4_sbox=8'hF6; 8'hA2: sm4_sbox=8'hE2; 8'hA3: sm4_sbox=8'h2E; 8'hA4: sm4_sbox=8'h82; 8'hA5: sm4_sbox=8'h66; 8'hA6: sm4_sbox=8'hCA; 8'hA7: sm4_sbox=8'h60;
            8'hA8: sm4_sbox=8'hC0; 8'hA9: sm4_sbox=8'h29; 8'hAA: sm4_sbox=8'h23; 8'hAB: sm4_sbox=8'hAB; 8'hAC: sm4_sbox=8'h0D; 8'hAD: sm4_sbox=8'h53; 8'hAE: sm4_sbox=8'h4E; 8'hAF: sm4_sbox=8'h6F;
            8'hB0: sm4_sbox=8'hD5; 8'hB1: sm4_sbox=8'hDB; 8'hB2: sm4_sbox=8'h37; 8'hB3: sm4_sbox=8'h45; 8'hB4: sm4_sbox=8'hDE; 8'hB5: sm4_sbox=8'hFD; 8'hB6: sm4_sbox=8'h8E; 8'hB7: sm4_sbox=8'h2F;
            8'hB8: sm4_sbox=8'h03; 8'hB9: sm4_sbox=8'hFF; 8'hBA: sm4_sbox=8'h6A; 8'hBB: sm4_sbox=8'h72; 8'hBC: sm4_sbox=8'h6D; 8'hBD: sm4_sbox=8'h6C; 8'hBE: sm4_sbox=8'h5B; 8'hBF: sm4_sbox=8'h51;
            8'hC0: sm4_sbox=8'h8D; 8'hC1: sm4_sbox=8'h1B; 8'hC2: sm4_sbox=8'hAF; 8'hC3: sm4_sbox=8'h92; 8'hC4: sm4_sbox=8'hBB; 8'hC5: sm4_sbox=8'hDD; 8'hC6: sm4_sbox=8'hBC; 8'hC7: sm4_sbox=8'h7F;
            8'hC8: sm4_sbox=8'h11; 8'hC9: sm4_sbox=8'hD9; 8'hCA: sm4_sbox=8'h5C; 8'hCB: sm4_sbox=8'h41; 8'hCC: sm4_sbox=8'h1F; 8'hCD: sm4_sbox=8'h10; 8'hCE: sm4_sbox=8'h5A; 8'hCF: sm4_sbox=8'hD8;
            8'hD0: sm4_sbox=8'h0A; 8'hD1: sm4_sbox=8'hC1; 8'hD2: sm4_sbox=8'h31; 8'hD3: sm4_sbox=8'h88; 8'hD4: sm4_sbox=8'hA5; 8'hD5: sm4_sbox=8'hCD; 8'hD6: sm4_sbox=8'h7B; 8'hD7: sm4_sbox=8'hBD;
            8'hD8: sm4_sbox=8'h2D; 8'hD9: sm4_sbox=8'h74; 8'hDA: sm4_sbox=8'hD0; 8'hDB: sm4_sbox=8'h12; 8'hDC: sm4_sbox=8'hB8; 8'hDD: sm4_sbox=8'hE5; 8'hDE: sm4_sbox=8'hB4; 8'hDF: sm4_sbox=8'hB0;
            8'hE0: sm4_sbox=8'h89; 8'hE1: sm4_sbox=8'h69; 8'hE2: sm4_sbox=8'h97; 8'hE3: sm4_sbox=8'h4A; 8'hE4: sm4_sbox=8'h0C; 8'hE5: sm4_sbox=8'h96; 8'hE6: sm4_sbox=8'h77; 8'hE7: sm4_sbox=8'h7E;
            8'hE8: sm4_sbox=8'h65; 8'hE9: sm4_sbox=8'hB9; 8'hEA: sm4_sbox=8'hF1; 8'hEB: sm4_sbox=8'h09; 8'hEC: sm4_sbox=8'hC5; 8'hED: sm4_sbox=8'h6E; 8'hEE: sm4_sbox=8'hC6; 8'hEF: sm4_sbox=8'h84;
            8'hF0: sm4_sbox=8'h18; 8'hF1: sm4_sbox=8'hF0; 8'hF2: sm4_sbox=8'h7D; 8'hF3: sm4_sbox=8'hEC; 8'hF4: sm4_sbox=8'h3A; 8'hF5: sm4_sbox=8'hDC; 8'hF6: sm4_sbox=8'h4D; 8'hF7: sm4_sbox=8'h20;
            8'hF8: sm4_sbox=8'h79; 8'hF9: sm4_sbox=8'hEE; 8'hFA: sm4_sbox=8'h5F; 8'hFB: sm4_sbox=8'h3E; 8'hFC: sm4_sbox=8'hD7; 8'hFD: sm4_sbox=8'hCB; 8'hFE: sm4_sbox=8'h39; 8'hFF: sm4_sbox=8'h48;
        endcase
    endfunction

    function automatic logic [31:0] sm4_t_func(input logic [31:0] x);
        logic [31:0] b;
        b = {sm4_sbox(x[31:24]), sm4_sbox(x[23:16]), sm4_sbox(x[15:8]), sm4_sbox(x[7:0])};
        sm4_t_func = b ^ rotl32(b, 2) ^ rotl32(b, 10) ^ rotl32(b, 18) ^ rotl32(b, 24);
    endfunction

    // Zvksed vsm4r.vv: 4 sequential SM4 Feistel rounds using rk0..rk3 in vs2
    function automatic logic [127:0] sm4_round4(
        input logic [127:0] state_in,
        input logic [127:0] rk_in
    );
        logic [31:0] x0, x1, x2, x3, x4, x5, x6, x7;
        x0 = state_in[31:0];
        x1 = state_in[63:32];
        x2 = state_in[95:64];
        x3 = state_in[127:96];
        x4 = x0 ^ sm4_t_func(x1 ^ x2 ^ x3 ^ rk_in[31:0]);
        x5 = x1 ^ sm4_t_func(x2 ^ x3 ^ x4 ^ rk_in[63:32]);
        x6 = x2 ^ sm4_t_func(x3 ^ x4 ^ x5 ^ rk_in[95:64]);
        x7 = x3 ^ sm4_t_func(x4 ^ x5 ^ x6 ^ rk_in[127:96]);
        sm4_round4 = {x7, x6, x5, x4};
    endfunction

    function automatic logic [31:0] sm3_p0(input logic [31:0] x);
        sm3_p0 = x ^ rotl32(x, 9) ^ rotl32(x, 17);
    endfunction

    function automatic logic [127:0] sm3_compress_step(
        input logic [127:0] vd_s,
        input logic [127:0] vs2_s,
        input logic [63:0]  vs1_w,
        input logic [4:0]   rnd
    );
        logic [31:0] a, b, c, d, e, f, g, h;
        logic [31:0] tj, ss1, ss2, tt1, tt2, ff_v, gg_v;
        a  = vd_s[31:0];   b = vd_s[63:32];   c = vd_s[95:64];   d = vd_s[127:96];
        e  = vs2_s[31:0];  f = vs2_s[63:32];  g = vs2_s[95:64];  h = vs2_s[127:96];
        tj = (rnd < 5'd16) ? rotl32(32'h79CC4519, {27'd0, rnd})
                           : rotl32(32'h7A879D8A, {27'd0, rnd});
        ss1 = rotl32(rotl32(a, 12) + e + tj, 7);
        ss2 = ss1 ^ rotl32(a, 12);
        ff_v = (rnd < 5'd16) ? (a ^ b ^ c) : ((a & b) | (a & c) | (b & c));
        gg_v = (rnd < 5'd16) ? (e ^ f ^ g) : ((e & f) | (~e & g));
        tt1 = ff_v + d + ss2 + (vs1_w[31:0] ^ vs1_w[63:32]);
        tt2 = gg_v + h + ss1 + vs1_w[31:0];
        sm3_compress_step = {sm3_p0(tt2), rotl32(e, 19), rotl32(b, 9), tt1};
    endfunction

    // =========================================================================
    // Combinational result & legality evaluation
    // =========================================================================
    logic            comb_illegal;
    logic [VLEN-1:0] comb_result;
    logic [VLEN-1:0] comb_result_hi;

    // Generate-specialized 256-bit SHA-512 EGW paths so bit-slice ranges are
    // strictly in-bounds at VLEN=128, 256, and 512.
    logic [VLEN-1:0] sha512_ch_lo_c, sha512_ch_hi_c;
    logic [VLEN-1:0] sha512_cl_lo_c, sha512_cl_hi_c;
    logic [VLEN-1:0] sha512_ms_lo_c, sha512_ms_hi_c;

    generate
        if (VLEN == 128) begin : g_sha512_vlen128
            always_comb begin
                logic [255:0] t_ch, t_cl, t_ms;
                t_ch = sha512_compress2(
                    {vd_old_hi_data_i, vd_old_data_i},
                    {vs2_hi_data_i,    vs2_data_i},
                    {vs1_hi_data_i,    vs1_data_i},
                    1'b1);
                t_cl = sha512_compress2(
                    {vd_old_hi_data_i, vd_old_data_i},
                    {vs2_hi_data_i,    vs2_data_i},
                    {vs1_hi_data_i,    vs1_data_i},
                    1'b0);
                t_ms = sha512_msg_sched(
                    {vd_old_hi_data_i, vd_old_data_i},
                    {vs2_hi_data_i,    vs2_data_i},
                    {vs1_hi_data_i,    vs1_data_i[63:0]});
                sha512_ch_lo_c = t_ch[127:0];
                sha512_ch_hi_c = t_ch[255:128];
                sha512_cl_lo_c = t_cl[127:0];
                sha512_cl_hi_c = t_cl[255:128];
                sha512_ms_lo_c = t_ms[127:0];
                sha512_ms_hi_c = t_ms[255:128];
            end
        end else begin : g_sha512_wide
            localparam int unsigned EGW256_CNT = VLEN / 256;
            always_comb begin
                sha512_ch_lo_c = '0;
                sha512_ch_hi_c = '0;
                sha512_cl_lo_c = '0;
                sha512_cl_hi_c = '0;
                sha512_ms_lo_c = '0;
                sha512_ms_hi_c = '0;
                for (int unsigned g2 = 0; g2 < EGW256_CNT; g2 = g2 + 1) begin
                    sha512_ch_lo_c[g2*256 +: 256] = sha512_compress2(
                        vd_old_data_i[g2*256 +: 256],
                        vs2_data_i[g2*256 +: 256],
                        vs1_data_i[g2*256 +: 256],
                        1'b1);
                    sha512_ch_hi_c[g2*256 +: 256] = sha512_compress2(
                        vd_old_hi_data_i[g2*256 +: 256],
                        vs2_hi_data_i[g2*256 +: 256],
                        vs1_hi_data_i[g2*256 +: 256],
                        1'b1);
                    sha512_cl_lo_c[g2*256 +: 256] = sha512_compress2(
                        vd_old_data_i[g2*256 +: 256],
                        vs2_data_i[g2*256 +: 256],
                        vs1_data_i[g2*256 +: 256],
                        1'b0);
                    sha512_cl_hi_c[g2*256 +: 256] = sha512_compress2(
                        vd_old_hi_data_i[g2*256 +: 256],
                        vs2_hi_data_i[g2*256 +: 256],
                        vs1_hi_data_i[g2*256 +: 256],
                        1'b0);
                    sha512_ms_lo_c[g2*256 +: 256] = sha512_msg_sched(
                        vd_old_data_i[g2*256 +: 256],
                        vs2_data_i[g2*256 +: 256],
                        {vs1_data_i[g2*256+128 +: 128], vs1_data_i[g2*256 +: 64]});
                    sha512_ms_hi_c[g2*256 +: 256] = sha512_msg_sched(
                        vd_old_hi_data_i[g2*256 +: 256],
                        vs2_hi_data_i[g2*256 +: 256],
                        {vs1_hi_data_i[g2*256+128 +: 128], vs1_hi_data_i[g2*256 +: 64]});
                end
            end
        end
    endgenerate

    always_comb begin
        comb_illegal   = 1'b0;
        comb_result    = vd_old_data_i;
        comb_result_hi = vd_old_hi_data_i;

        // Validate SEW and vstart constraints per Zvkng/Zvksg/Zvbc specs
        if ((vstart_i != '0) || (vl_i == '0)) begin
            comb_illegal = 1'b1;
        end else begin
            case (op_sel_i)
                OP_VCLMUL: begin
                    if (vsew_i != 3'b011) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
`ifdef MOSAIC_VCRYPTO_MUTANT_BAD_CLMUL
                            comb_result[g*128 +: 128] = {
                                vs2_data_i[g*128+64 +: 64] * vs1_data_i[g*128+64 +: 64],
                                vs2_data_i[g*128    +: 64] * vs1_data_i[g*128    +: 64]
                            };
`else
                            comb_result[g*128 +: 128] = vclmul_vec(
                                vs2_data_i[g*128 +: 128], vs1_data_i[g*128 +: 128], 1'b0);
`endif
                        end
                    end
                end
                OP_VCLMULH: begin
                    if (vsew_i != 3'b011) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = vclmul_vec(
                                vs2_data_i[g*128 +: 128], vs1_data_i[g*128 +: 128], 1'b1);
                        end
                    end
                end
                OP_VGHSH: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = ghash128(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128 +: 128],
                                vs1_data_i[g*128 +: 128]);
                        end
                    end
                end
                OP_VGMUL: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = ghash128(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128 +: 128], 128'd0);
                        end
                    end
                end
                OP_VAESEF: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = aes_enc_round128(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128 +: 128], 1'b0);
                        end
                    end
                end
                OP_VAESEM: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = aes_enc_round128(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128 +: 128], 1'b1);
                        end
                    end
                end
                OP_VAESDF: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = aes_dec_round128(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128 +: 128], 1'b0);
                        end
                    end
                end
                OP_VAESDM: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = aes_dec_round128(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128 +: 128], 1'b1);
                        end
                    end
                end
                OP_VAESZ: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        comb_result = vd_old_data_i ^ vs2_data_i;
                    end
                end
                OP_VAESKF1: begin
                    if ((vsew_i != 3'b010) || (rcon_imm_i == 5'd0) || (rcon_imm_i > 5'd10)) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = aes_kf1_vec(
                                vs2_data_i[g*128 +: 128], rcon_imm_i);
                        end
                    end
                end
                OP_VAESKF2: begin
                    if ((vsew_i != 3'b010) || (rcon_imm_i < 5'd2) || (rcon_imm_i > 5'd14)) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = aes_kf2_vec(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128+96 +: 32],
                                rcon_imm_i);
                        end
                    end
                end
                OP_VSHA2CH: begin
                    if (vsew_i == 3'b010) begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = sha256_compress2(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128 +: 128],
                                vs1_data_i[g*128 +: 128], 1'b1);
                        end
                    end else if (vsew_i == 3'b011) begin
                        comb_result    = sha512_ch_lo_c;
                        comb_result_hi = sha512_ch_hi_c;
                    end else begin
                        comb_illegal = 1'b1;
                    end
                end
                OP_VSHA2CL: begin
                    if (vsew_i == 3'b010) begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = sha256_compress2(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128 +: 128],
                                vs1_data_i[g*128 +: 128], 1'b0);
                        end
                    end else if (vsew_i == 3'b011) begin
                        comb_result    = sha512_cl_lo_c;
                        comb_result_hi = sha512_cl_hi_c;
                    end else begin
                        comb_illegal = 1'b1;
                    end
                end
                OP_VSHA2MS: begin
                    if (vsew_i == 3'b010) begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = sha256_msg_sched(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128 +: 128],
                                {vs1_data_i[g*128+64 +: 64], vs1_data_i[g*128 +: 32]});
                        end
                    end else if (vsew_i == 3'b011) begin
                        comb_result    = sha512_ms_lo_c;
                        comb_result_hi = sha512_ms_hi_c;
                    end else begin
                        comb_illegal = 1'b1;
                    end
                end
                OP_VSM4R: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = sm4_round4(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128 +: 128]);
                        end
                    end
                end
                OP_VSM3C: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        for (int unsigned g = 0; g < EGW128_CNT; g = g + 1) begin
                            comb_result[g*128 +: 128] = sm3_compress_step(
                                vd_old_data_i[g*128 +: 128], vs2_data_i[g*128 +: 128],
                                vs1_data_i[g*128 +: 64], rcon_imm_i);
                        end
                    end
                end
                default: begin
                    comb_illegal = 1'b1;
                end
            endcase
        end
    end

    // Fixed-latency Zkt pipeline (data-independent execution latency)
    logic [CRYPTO_LATENCY-1:0]           pipe_valid_q;
    logic [CRYPTO_LATENCY-1:0]           pipe_illegal_q;
    logic [CRYPTO_LATENCY-1:0][VLEN-1:0] pipe_data_q;
    logic [CRYPTO_LATENCY-1:0][VLEN-1:0] pipe_data_hi_q;

    assign req_ready_o = 1'b1;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pipe_valid_q   <= '0;
            pipe_illegal_q <= '0;
            pipe_data_q    <= '0;
            pipe_data_hi_q <= '0;
        end else begin
            pipe_valid_q[0]   <= req_valid_i;
            pipe_illegal_q[0] <= comb_illegal;
            pipe_data_q[0]    <= comb_illegal ? vd_old_data_i    : comb_result;
            pipe_data_hi_q[0] <= comb_illegal ? vd_old_hi_data_i : comb_result_hi;

            for (int s = 1; s < int'(CRYPTO_LATENCY); s++) begin
                pipe_valid_q[s]   <= pipe_valid_q[s-1];
                pipe_illegal_q[s] <= pipe_illegal_q[s-1];
                pipe_data_q[s]    <= pipe_data_q[s-1];
                pipe_data_hi_q[s] <= pipe_data_hi_q[s-1];
            end
        end
    end

`ifdef MOSAIC_VCRYPTO_MUTANT_VARIABLE_LATENCY
    wire early_zero_shortcut = req_valid_i && (vs1_data_i == '0);
    assign resp_valid_o          = early_zero_shortcut ? 1'b1 : pipe_valid_q[CRYPTO_LATENCY-1];
    assign resp_illegal_o        = early_zero_shortcut ? comb_illegal : pipe_illegal_q[CRYPTO_LATENCY-1];
    assign resp_data_o           = early_zero_shortcut ? comb_result  : pipe_data_q[CRYPTO_LATENCY-1];
    assign resp_hi_data_o        = early_zero_shortcut ? comb_result_hi : pipe_data_hi_q[CRYPTO_LATENCY-1];
    assign resp_latency_cycles_o = early_zero_shortcut ? 4'd1 : 4'(CRYPTO_LATENCY);
`else
    assign resp_valid_o          = pipe_valid_q[CRYPTO_LATENCY-1];
    assign resp_illegal_o        = pipe_illegal_q[CRYPTO_LATENCY-1];
    assign resp_data_o           = pipe_data_q[CRYPTO_LATENCY-1];
    assign resp_hi_data_o        = pipe_data_hi_q[CRYPTO_LATENCY-1];
    assign resp_latency_cycles_o = 4'(CRYPTO_LATENCY);
`endif

endmodule
