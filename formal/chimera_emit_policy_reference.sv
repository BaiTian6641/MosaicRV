// SPDX-License-Identifier: Apache-2.0
// W26 reference: the pre-polish two-step selection and oldest-lane scan.
module chimera_emit_policy_reference #(parameter integer EMIT_W = 4) (
    input wire native_i, raw_hit_i, oob_i,
    input wire [31:0] mask_i,
    input wire [EMIT_W-1:0] warm_valid_i, cold_valid_i,
    input wire [EMIT_W*3-1:0] warm_class_i, cold_class_i,
    input wire [EMIT_W*6-1:0] warm_op_i, cold_op_i,
    input wire [EMIT_W-1:0] warm_auth_i, cold_auth_i, warm_last_i, cold_last_i,
    output logic hit_o, use_warm_o,
    output logic [EMIT_W-1:0] intercept_o, store_auth_o
);
    always_comb begin
        logic hit0, later, seen;
        logic [EMIT_W-1:0] v;
        logic [EMIT_W*3-1:0] cls;
        logic [EMIT_W*6-1:0] op;
        hit0 = 0;
        later = 0;
        for (int k = 0; k < EMIT_W; k++) begin
            logic h;
            h = !native_i && warm_valid_i[k] && warm_class_i[k*3+:3] == 5
                && !warm_op_i[k*6+5] && mask_i[warm_op_i[k*6+:5]];
            if (k == 0) hit0 = h;
            else if (!hit0 && h) later = 1;
        end
        hit_o = raw_hit_i && !later;
        use_warm_o = hit_o && !oob_i;
        v = use_warm_o ? warm_valid_i : (oob_i ? '0 : cold_valid_i);
        cls = use_warm_o ? warm_class_i : cold_class_i;
        op = use_warm_o ? warm_op_i : cold_op_i;
        store_auth_o = (use_warm_o ? warm_auth_i : cold_auth_i)
                     & (use_warm_o ? warm_last_i : cold_last_i);
        seen = 0;
        for (int k = 0; k < EMIT_W; k++) begin
            intercept_o[k] = !native_i && v[k] && cls[k*3+:3] == 5
                           && !op[k*6+5] && mask_i[op[k*6+:5]];
            seen = seen || intercept_o[k];
            if (seen) store_auth_o[k] = 0;
        end
    end
endmodule
