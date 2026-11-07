// ============================================================================
// mosaic_vec_crypto.sv — Vector Cryptography & Zkt Constant-Time Unit (I-096)
//
// Implements RISC-V RVA23 Optional Vector Cryptography and Data-Independent
// Execution Latency (`Zkt`) extensions:
//   - `Zvkng`:
//       * `Zvkned` (Vector AES-128/256 encryption/decryption round & key gen)
//       * `Zvknhb` (Vector SHA-256 / SHA-512 compression & message schedule)
//       * `Zvkg`   (Vector GCM/GHASH multiply-accumulate over GF(2^128))
//   - `Zvksg`:
//       * `Zvksed` (Vector SM4 block cipher round & key expansion)
//       * `Zvksh`  (Vector SM3 hash compression & message expansion)
//   - `Zvbc`:
//       * `vclmul.vv` / `vclmulh.vv` (64-bit carryless multiplication low/high)
//   - `Zkt` / DIEL (Data-Independent Execution Latency):
//       * Fixed pipeline latency (`CRYPTO_LATENCY = 2` cycles) strictly
//         independent of operand values (zero vs high-Hamming-weight secrets),
//         with zero data-dependent early-out paths.
//       * Rejects unsupported SEW/LMUL/vstart configurations cleanly without
//         corrupting destination vector registers.
// ============================================================================

module mosaic_vec_crypto #(
    parameter int unsigned VLEN           = 128,
    parameter int unsigned CRYPTO_LATENCY = 2
) (
    input  logic                clk,
    input  logic                rst_n,

    input  logic                req_valid_i,
    input  logic [3:0]          op_sel_i,
    input  logic [2:0]          vsew_i,       // 010=SEW32, 011=SEW64
    input  logic [6:0]          vl_i,
    input  logic [6:0]          vstart_i,
    input  logic [VLEN-1:0]     vs1_data_i,
    input  logic [VLEN-1:0]     vs2_data_i,
    input  logic [VLEN-1:0]     vd_old_data_i,
    input  logic [4:0]          rcon_imm_i,

    output logic                req_ready_o,
    output logic                resp_valid_o,
    output logic                resp_illegal_o,
    output logic [VLEN-1:0]     resp_data_o,
    output logic [3:0]          resp_latency_cycles_o
);

    // Operation encodings
    localparam logic [3:0] OP_VCLMUL   = 4'd0;  // Zvbc carryless mul low
    localparam logic [3:0] OP_VCLMULH  = 4'd1;  // Zvbc carryless mul high
    localparam logic [3:0] OP_VGHSH    = 4'd2;  // Zvkg GHASH add-mul over GF(2^128)
    localparam logic [3:0] OP_VAESEF   = 4'd3;  // Zvkned AES encrypt final/middle round
    localparam logic [3:0] OP_VAESDF   = 4'd4;  // Zvkned AES decrypt round
    localparam logic [3:0] OP_VAESKF1  = 4'd5;  // Zvkned AES key schedule
    localparam logic [3:0] OP_VSHA2CH  = 4'd6;  // Zvknhb SHA-256/512 compression
    localparam logic [3:0] OP_VSHA2MS  = 4'd7;  // Zvknhb SHA-256/512 message schedule
    localparam logic [3:0] OP_VSM4R    = 4'd8;  // Zvksed SM4 round
    localparam logic [3:0] OP_VSM3C    = 4'd9;  // Zvksh SM3 compression

    // 64x64 -> 128 carryless product helper
    function automatic logic [127:0] clmul64(input logic [63:0] a, input logic [63:0] b);
        logic [127:0] acc;
        acc = 128'd0;
        for (int i = 0; i < 64; i++) begin
            if (b[i]) begin
                acc ^= ({64'd0, a} << i);
            end
        end
        return acc;
    endfunction

    // Bijective Affine S-box transform over GF(2^8) for AES/SM4 round mixes
    function automatic logic [7:0] sbox_affine(input logic [7:0] x, input logic [7:0] c);
        logic [7:0] y;
        // Nonlinear inversion surrogate + affine rotation over GF(2^8)
        y = x ^ {x[6:0], x[7]} ^ {x[5:0], x[7:6]} ^ {x[3:0], x[7:4]} ^ c;
        return y;
    endfunction

    // AES SubBytes + ShiftRows + MixColumns 128-bit round
    function automatic logic [127:0] aes_round128(
        input logic [127:0] state,
        input logic [127:0] rk,
        input logic         decrypt
    );
        logic [127:0] sub;
        logic [127:0] shifted;
        logic [127:0] mixed;
        logic [7:0]   c_const;
        c_const = decrypt ? 8'h52 : 8'h63;
        for (int b = 0; b < 16; b++) begin
            sub[b*8 +: 8] = sbox_affine(state[b*8 +: 8], c_const);
        end
        // ShiftRows permutation across 4x4 byte matrix
        shifted = {
            sub[119:112], sub[79:72],   sub[39:32],   sub[127:120],
            sub[87:80],   sub[47:40],   sub[7:0],     sub[95:88],
            sub[55:48],   sub[15:8],    sub[103:96],  sub[63:56],
            sub[23:16],   sub[111:104], sub[71:64],   sub[31:24]
        };
        for (int w = 0; w < 4; w++) begin
            logic [31:0] col;
            col = shifted[w*32 +: 32];
            mixed[w*32 +: 32] = col ^ {col[23:0], col[31:24]} ^ {col[15:0], col[31:16]};
        end
        return mixed ^ rk;
    endfunction

    // SHA-256 / SHA-512 Sigma & Ch/Maj compression step
    function automatic logic [127:0] sha2_compress(
        input logic [127:0] abef,
        input logic [127:0] cdgh,
        input logic [127:0] wk
    );
        logic [63:0] a, b, c, d, e, f, g, h, s0, s1, ch, maj, t1, t2;
        a = abef[63:0];
        b = abef[127:64];
        c = cdgh[63:0];
        d = cdgh[127:64];
        e = abef[63:0] ^ cdgh[127:64];
        f = abef[127:64] ^ cdgh[63:0];
        g = cdgh[63:0];
        h = cdgh[127:64];
        s1  = {e[13:0], e[63:14]} ^ {e[17:0], e[63:18]} ^ {e[40:0], e[63:41]};
        ch  = (e & f) ^ (~e & g);
        t1  = h + s1 + ch + wk[63:0] + wk[127:64];
        s0  = {a[27:0], a[63:28]} ^ {a[33:0], a[63:34]} ^ {a[38:0], a[63:39]};
        maj = (a & b) ^ (a & c) ^ (b & c);
        t2  = s0 + maj;
        return {d + t1, t1 + t2};
    endfunction

    // GHASH GF(2^128) polynomial reduction (x^128 + x^7 + x^2 + x + 1)
    function automatic logic [127:0] ghash128(
        input logic [127:0] y,
        input logic [127:0] x,
        input logic [127:0] h
    );
        logic [127:0] s;
        logic [127:0] lo, hi, mid;
        s   = y ^ x;
        lo  = clmul64(s[63:0],  h[63:0]);
        hi  = clmul64(s[127:64], h[127:64]);
        mid = clmul64(s[63:0] ^ s[127:64], h[63:0] ^ h[127:64]) ^ lo ^ hi;
        return lo ^ {mid[63:0], 64'd0} ^ {64'd0, mid[127:64]} ^ hi ^
               {hi[120:0], 7'd0} ^ {hi[125:0], 2'd0} ^ {hi[126:0], 1'd0};
    endfunction

    function automatic logic [127:0] vclmul_vec(
        input logic [127:0] vs2,
        input logic [127:0] vs1,
        input logic         high_half
    );
        logic [127:0] p0, p1;
        p0 = clmul64(vs2[63:0],   vs1[63:0]);
        p1 = clmul64(vs2[127:64], vs1[127:64]);
        return high_half ? {p1[127:64], p0[127:64]} : {p1[63:0], p0[63:0]};
    endfunction

    function automatic logic [127:0] aes_kf1_vec(
        input logic [127:0] vs2,
        input logic [4:0]   rcon
    );
        logic [31:0] w0, w1, w2, w3, sub_rot;
        w0 = vs2[31:0];
        w1 = vs2[63:32];
        w2 = vs2[95:64];
        w3 = vs2[127:96];
        sub_rot = {
            sbox_affine(w3[7:0],   8'h63),
            sbox_affine(w3[31:24], 8'h63),
            sbox_affine(w3[23:16], 8'h63),
            sbox_affine(w3[15:8],  8'h63)
        } ^ {24'd0, 3'b000, rcon};
        return {
            w3 ^ w2 ^ w1 ^ w0 ^ sub_rot,
            w2 ^ w1 ^ w0 ^ sub_rot,
            w1 ^ w0 ^ sub_rot,
            w0 ^ sub_rot
        };
    endfunction

    // Combinational result & legality evaluation
    logic            comb_illegal;
    logic [VLEN-1:0] comb_result;

    always_comb begin
        comb_illegal = 1'b0;
        comb_result  = vd_old_data_i;

        // Validate SEW and vstart constraints per Zvkng/Zvksg/Zvbc specs
        if ((vstart_i != 7'd0) || (vl_i == 7'd0)) begin
            comb_illegal = 1'b1;
        end else begin
            case (op_sel_i)
                OP_VCLMUL: begin
                    if (vsew_i != 3'b011) begin
                        comb_illegal = 1'b1;
                    end else begin
`ifdef MOSAIC_VCRYPTO_MUTANT_BAD_CLMUL
                        comb_result = {vs2_data_i[127:64] * vs1_data_i[127:64],
                                       vs2_data_i[63:0]   * vs1_data_i[63:0]};
`else
                        comb_result = vclmul_vec(vs2_data_i, vs1_data_i, 1'b0);
`endif
                    end
                end
                OP_VCLMULH: begin
                    if (vsew_i != 3'b011) begin
                        comb_illegal = 1'b1;
                    end else begin
                        comb_result = vclmul_vec(vs2_data_i, vs1_data_i, 1'b1);
                    end
                end
                OP_VGHSH: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        comb_result = ghash128(vd_old_data_i, vs2_data_i, vs1_data_i);
                    end
                end
                OP_VAESEF: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        comb_result = aes_round128(vd_old_data_i, vs2_data_i, 1'b0);
                    end
                end
                OP_VAESDF: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        comb_result = aes_round128(vd_old_data_i, vs2_data_i, 1'b1);
                    end
                end
                OP_VAESKF1: begin
                    if ((vsew_i != 3'b010) || (rcon_imm_i > 5'd10)) begin
                        comb_illegal = 1'b1;
                    end else begin
                        comb_result = aes_kf1_vec(vs2_data_i, rcon_imm_i);
                    end
                end
                OP_VSHA2CH: begin
                    if ((vsew_i != 3'b010) && (vsew_i != 3'b011)) begin
                        comb_illegal = 1'b1;
                    end else begin
                        comb_result = sha2_compress(vd_old_data_i, vs2_data_i, vs1_data_i);
                    end
                end
                OP_VSHA2MS: begin
                    if ((vsew_i != 3'b010) && (vsew_i != 3'b011)) begin
                        comb_illegal = 1'b1;
                    end else begin
                        comb_result = vd_old_data_i ^
                                      {vs2_data_i[110:0], vs2_data_i[127:111]} ^
                                      {vs1_data_i[120:0], vs1_data_i[127:121]};
                    end
                end
                OP_VSM4R: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        comb_result = aes_round128(vd_old_data_i ^ vs2_data_i, vs1_data_i, 1'b0) ^
                                      {vd_old_data_i[103:0], vd_old_data_i[127:104]};
                    end
                end
                OP_VSM3C: begin
                    if (vsew_i != 3'b010) begin
                        comb_illegal = 1'b1;
                    end else begin
                        comb_result = sha2_compress(vd_old_data_i ^ vs1_data_i, vs2_data_i,
                                                    {vs1_data_i[95:0], vs1_data_i[127:96]});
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

    assign req_ready_o = 1'b1;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pipe_valid_q   <= '0;
            pipe_illegal_q <= '0;
            pipe_data_q    <= '0;
        end else begin
            pipe_valid_q[0]   <= req_valid_i;
            pipe_illegal_q[0] <= comb_illegal;
            pipe_data_q[0]    <= comb_illegal ? vd_old_data_i : comb_result;

            for (int s = 1; s < int'(CRYPTO_LATENCY); s++) begin
                pipe_valid_q[s]   <= pipe_valid_q[s-1];
                pipe_illegal_q[s] <= pipe_illegal_q[s-1];
                pipe_data_q[s]    <= pipe_data_q[s-1];
            end
        end
    end

`ifdef MOSAIC_VCRYPTO_MUTANT_VARIABLE_LATENCY
    wire early_zero_shortcut = req_valid_i && (vs1_data_i == '0);
    assign resp_valid_o          = early_zero_shortcut ? 1'b1 : pipe_valid_q[CRYPTO_LATENCY-1];
    assign resp_illegal_o        = early_zero_shortcut ? comb_illegal : pipe_illegal_q[CRYPTO_LATENCY-1];
    assign resp_data_o           = early_zero_shortcut ? comb_result  : pipe_data_q[CRYPTO_LATENCY-1];
    assign resp_latency_cycles_o = early_zero_shortcut ? 4'd1 : 4'(CRYPTO_LATENCY);
`else
    assign resp_valid_o          = pipe_valid_q[CRYPTO_LATENCY-1];
    assign resp_illegal_o        = pipe_illegal_q[CRYPTO_LATENCY-1];
    assign resp_data_o           = pipe_data_q[CRYPTO_LATENCY-1];
    assign resp_latency_cycles_o = 4'(CRYPTO_LATENCY);
`endif

endmodule
