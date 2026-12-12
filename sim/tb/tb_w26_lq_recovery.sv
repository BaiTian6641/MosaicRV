// SPDX-License-Identifier: Apache-2.0
// W8 P2. Drive only the public ports of the production LQ. Hierarchical reads
// are checks, never deposits. The ROB age/branch cut is a stimulus here.
module tb_w26_lq_recovery;
  import mosaic_uop_pkg::*;
  logic clk, rst, alloc, alloc2, ready, ready2, req_ready, req_v, rsp_v;
  logic req2_ready, req2_v, partial, flush, dual, res_v, res2_v;
  logic [6:0] rh;
  logic [7:0] keep;
  logic [31:0] occ;
  logic [5:0] count;
  uop_id_t id, id2, result, result2;
  lsu_req_t req, req2;
  lsu_rsp_t rsp;
  logic [63:0] data, data2;
  logic [255:0] received;
  integer results;

  mosaic_load_queue dut(
    .clk, .rst, .alloc_valid_i(alloc), .alloc_ready_o(ready), .alloc_id_i(id),
    .alloc_base_i(64'h80010000+64'(id.rob_gen)*8), .alloc_imm_i('0),
    .alloc_size_i(mosaic_pkg::SZ_DBL), .alloc_signed_i(1'b0),
    .alloc_dst_tag_i('0), .alloc_dst_gen_i('0), .alloc_dst_x0_i(1'b0),
    .atomic_valid_i(1'b0), .atomic_id_i('0), .flush_valid_i(flush), .spec_en_i(1'b0),
    .sq_entry_pay_i('0), .sq_count_i('0), .sq_inflight_i(1'b0),
    .sq_query_valid_i(1'b0), .sq_query_data_i('0), .sq_query_blocked_i(1'b0),
    .req_valid_o(req_v), .req_ready_i(req_ready), .req_o(req),
    .req2_valid_o(req2_v), .req2_ready_i(req2_ready), .req2_o(req2),
    .rsp_valid_i(rsp_v), .rsp_i(rsp),
    .result_ready_i(1'b1), .result_valid_o(res_v), .result_id_o(result), .result_data_o(data),
    .result2_ready_i(1'b1), .result2_valid_o(res2_v), .result2_id_o(result2), .result2_data_o(data2),
    .dual_lq_en_i(dual), .alloc2_valid_i(alloc2), .alloc2_ready_o(ready2), .alloc2_id_i(id2),
    .alloc2_base_i(64'h80010000+64'(id2.rob_gen)*8), .alloc2_size_i(mosaic_pkg::SZ_DBL),
    .pflush_valid_i(partial), .pflush_head_i(rh), .pflush_keep_i(keep),
    .use_rob_age_i(1'b1), .ooo_wb_en_i(1'b1), .rsp_bypass_en_i(1'b1),
    .fast_lq_en_i(1'b1), .o_count(count), .o_occ(occ)
  );

  function automatic uop_id_t tag(input integer index, generation);
    uop_id_t v;
    v='0; v.rob_index=7'(index); v.rob_gen=8'(generation);
    return v;
  endfunction
  task automatic check_result(input uop_id_t token, input logic [63:0] value);
    assert(!received[token.rob_gen] && value==64'hcafe0000+64'(token.rob_gen))
      else $fatal(1, "bad or duplicate result gen=%d data=%x", token.rob_gen, value);
    received[token.rob_gen]=1;
    results++;
  endtask
  task automatic tick;
    #1;
    if (!rst) begin
      if (res_v) check_result(result,data);
      if (res2_v) check_result(result2,data2);
    end
    clk=1; #1; clk=0; #1;
  endtask
  task automatic push(input integer idx, gen, input bit pair);
    alloc=1; id=tag(idx,gen); alloc2=pair; id2=tag(idx+1,gen+1);
    #1; assert(ready && (!pair || ready2)) else $fatal(1,"unexpected backpressure");
    tick(); alloc=0; alloc2=0;
  endtask
  task automatic issue(input integer idx, gen);
    req_ready=1;
    #1;
    for (int k=0; k<6 && !req_v; k++) tick();
    assert(req_v && req.id==tag(idx,gen)) else
      $fatal(1,"expected issue idx=%d gen=%d, got valid=%b id=%x",idx,gen,req_v,req.id);
    tick(); req_ready=0;
  endtask
  task automatic respond(input integer idx, gen);
    rsp='0; rsp.id=tag(idx,gen); rsp.data=64'hcafe0000+64'(gen);
    rsp_v=1; tick(); rsp_v=0;
  endtask

  initial begin
    clk=0; rst=1; alloc=0; alloc2=0; req_ready=0; req2_ready=0; rsp_v=0; partial=0; flush=0;
    id='0; id2='0; rsp='0; rh='0; keep='0; dual=0; received='0; results=0;
    tick(); tick(); rst=0;
    assert(mosaic_cfg_pkg::MOSAIC_LQ_ENTRIES==32 && mosaic_cfg_pkg::MOSAIC_ROB_ENTRIES==128);
    // Delay load 0. Let loads 1..30 complete out of order. Load 31 is pending.
    for (int k=0;k<32;k++) push(k,k,0);
    issue(0,0);
    for (int k=1;k<=30;k++) begin issue(k,k); respond(k,k); end
    tick();
    assert(count==32 && results==30 && !ready);
    dual=1;
    respond(0,0);
    for (int k=0;k<8;k++) tick();
    assert(dut.head_q==16 && count==16 && results==31)
      else $fatal(1,"precondition head=%d count=%d results=%d",dut.head_q,count,results);
    // Reused branch index 20 in the following ROB lap. Distances of the
    // stale entries are 113..127. Index 31 is still current (distance 0).
    // Retain 16..20 and 31. An implementation rebasing by popcount picks 22.
    rh=31; keep=118; partial=1; tick(); partial=0;
    $display("INTERIOR live=%08x head=%0d tail=%0d count=%0d occ=%08x",
             dut.slot_valid_q,dut.head_q,dut.tail_q,count,occ);
    assert(dut.slot_valid_q==32'h801f0000 && dut.head_q==16 && dut.tail_q==0 &&
           count==6 && occ==32'h801f) else $fatal(1,"interior recovery");
    push(21,149,1);
    tick(); tick();
    assert(dut.head_q==31 && dut.tail_q==2 && count==3 && occ==7);
    req_ready=1; req2_ready=1; #1;
    assert(req_v && req2_v && req.id==tag(31,31) && req2.id==tag(21,149))
      else $fatal(1,"ports after wrap: v=%b %x v2=%b %x",req_v,req.id,req2_v,req2.id);
    tick(); req_ready=0; req2_ready=0;
    respond(31,31); tick();
    respond(21,21); // old generation, same ROB index
    assert(!received[149] && count==2);
    respond(21,149); issue(22,150); respond(22,150);
    tick(); tick();
    assert(count==0 && occ==0 && results==34 && received[31] && received[149] && received[150]);
    $display("DRAIN results=%0d stale generation ignored, wrap and dual append passed",results);

    // A response carrying a fault for a killed tag must not own the shared
    // fault register. Retain the second load while dropping the leading one.
    push(109,170,0); push(112,173,0); issue(109,170);
    rh=111; keep=53; partial=1; rsp='0; rsp.id=tag(109,170); rsp.fault=1;
    rsp.cause=5; rsp_v=1; tick(); rsp_v=0; partial=0;
    assert(count==1 && occ==1 && !dut.lq_fault_v_q);
    issue(112,173); respond(112,173); tick(); tick();
    assert(count==0 && received[173] && !received[170] && results==35);
    $display("PASS prefix and concurrent killed fault, results=%0d",results);
    $finish;
  end
endmodule
