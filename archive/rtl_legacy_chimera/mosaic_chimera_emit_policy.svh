// SPDX-License-Identifier: Apache-2.0
`ifndef MOSAIC_CHIMERA_EMIT_POLICY_SVH
`define MOSAIC_CHIMERA_EMIT_POLICY_SVH
module mosaic_chimera_emit_policy #(parameter integer EMIT_W = 4) (
    input  wire native_i, raw_hit_i, oob_i,
    input  wire [31:0] mask_i,
    input  wire [EMIT_W-1:0] warm_valid_i, cold_valid_i,
    input  wire [EMIT_W*3-1:0] warm_class_i, cold_class_i,
    input  wire [EMIT_W*6-1:0] warm_op_i, cold_op_i,
    input  wire [EMIT_W-1:0] warm_auth_i, cold_auth_i, warm_last_i, cold_last_i,
    output wire hit_o, use_warm_o,
    output wire [EMIT_W-1:0] intercept_o, store_auth_o
);
    wire [EMIT_W-1:0] warm_hit, cold_hit;
    // A later warm intercept needs a precise cold-path PC. An intercept on
    // lane zero already has its exact warm PC and takes priority.
    assign hit_o = raw_hit_i && (warm_hit[0] || !(|warm_hit));
    assign use_warm_o = hit_o && !oob_i;
    for (genvar k = 0; k < EMIT_W; k++) begin : g_lane
        wire [5:0] warm_op = warm_op_i[k*6 +: 6];
        wire [5:0] cold_op = cold_op_i[k*6 +: 6];
        assign warm_hit[k] = !native_i && warm_valid_i[k] && warm_class_i[k*3 +: 3] == 3'd5
                           && !warm_op[5] && mask_i[warm_op[4:0]];
        assign cold_hit[k] = !native_i && cold_valid_i[k] && cold_class_i[k*3 +: 3] == 3'd5
                           && !cold_op[5] && mask_i[cold_op[4:0]];
        assign intercept_o[k] = use_warm_o ? warm_hit[k] : (!oob_i && cold_hit[k]);
        wire warm_store = warm_auth_i[k] && warm_last_i[k] && !(|warm_hit[k:0]);
        wire cold_store = cold_auth_i[k] && cold_last_i[k] && (oob_i || !(|cold_hit[k:0]));
        assign store_auth_o[k] = use_warm_o ? warm_store : cold_store;
    end
endmodule
`endif
