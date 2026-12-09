// SPDX-License-Identifier: Apache-2.0
// Independent ready/valid consumers on the real W2 shared vector pipe.
#include "Vmosaic_pod_shared_vpu.h"
#include "verilated.h"

#include <cstdio>
#include <stdexcept>

static void check(bool condition, const char *description) {
  if (!condition) throw std::runtime_error(description);
}

class Harness {
 public:
  Vmosaic_pod_shared_vpu v;
  static constexpr unsigned kTag = 17;
  static constexpr unsigned kDest = 3;
  static constexpr unsigned kSkew = 2;

  explicit Harness(unsigned mode = 2) {
    v.clk_i = 0;
    v.rst_ni = 0;
    v.pod_mode_i = mode;
    v.flush_i = v.dcls_inj_err_i = 0;
    v.s0_req_valid_i = v.s1_req_valid_i = 0;
    v.s0_rsp_ready_i = v.s1_rsp_ready_i = 0;
    tick();
    v.rst_ni = 1;
    v.s0_vrf_ext_rd_addr_i = v.s1_vrf_ext_rd_addr_i = kDest;
    v.s0_vcsr_wr_en_i = v.s1_vcsr_wr_en_i = 1;
    v.s0_vl_wdata_i = v.s1_vl_wdata_i = 16;   // e8: four output words
    v.s0_vrf_ext_wr_en_i = v.s1_vrf_ext_wr_en_i = 1;
    v.s0_vrf_ext_wr_addr_i = v.s1_vrf_ext_wr_addr_i = 1;
    for (unsigned i = 0; i < 4; ++i)
      v.s0_vrf_ext_wr_data_i[i] = v.s1_vrf_ext_wr_data_i[i] = 0x11111111;
    tick();
    v.s0_vcsr_wr_en_i = v.s1_vcsr_wr_en_i = 0;
    v.s0_vrf_ext_wr_en_i = v.s1_vrf_ext_wr_en_i = 0;
    v.s0_req_op_i = v.s1_req_op_i = 0;       // vadd.vv
    v.s0_req_form_i = v.s1_req_form_i = 0;
    v.s0_req_vd_i = v.s1_req_vd_i = kDest;
    v.s0_req_vs1_i = v.s1_req_vs1_i = 1;
    v.s0_req_vs2_i = v.s1_req_vs2_i = 1;
    v.s0_req_tag_i = v.s1_req_tag_i = kTag;
  }

  void tick() {
    v.eval();
    v.clk_i = 1; v.eval();
    v.clk_i = 0; v.eval();
  }

  void issue_pair(unsigned src2 = 1) {
    v.s0_req_vs2_i = v.s1_req_vs2_i = src2;
    v.s0_req_valid_i = 1; v.eval();
    check(v.s0_req_ready_o, "leader request refused");
    tick();
    v.s0_req_valid_i = 0;
    tick();
    v.s1_req_valid_i = 1; v.eval();
    check(v.s1_req_ready_o, "follower request refused");
    tick();
    v.s1_req_valid_i = 0; v.eval();
  }

  void await_lead() {
    for (int i = 0; i < 50 && !v.s0_rsp_valid_o; ++i) {
      check(!v.s1_rsp_valid_o, "follower response preceded leader");
      tick();
    }
    check(v.s0_rsp_valid_o && !v.dcls_fault_o, "missing checked leader result");
  }

  void verify_vrf(uint32_t s0, uint32_t s1) {
    v.eval();
    for (unsigned i = 0; i < 4; ++i)
      check(v.s0_vrf_ext_rd_data_o[i] == s0 && v.s1_vrf_ext_rd_data_o[i] == s1,
            "VRF contents differ from expected per-slice state");
  }

  void take_pair(uint32_t data, unsigned leader_stall, unsigned follower_stall) {
    v.s0_rsp_ready_i = 0;
    v.s1_rsp_ready_i = 1;
    await_lead();
    for (unsigned i = 0; i < leader_stall; ++i) {
      check(v.s0_rsp_valid_o && !v.s1_rsp_valid_o, "follower consumed during leader stall");
      tick();
    }
    check(v.s0_rsp_tag_o == kTag && v.s0_rsp_vd_o == kDest && !v.s0_rsp_illegal_o,
          "bad leader metadata");
    for (unsigned i = 0; i < 4; ++i) check(v.s0_rsp_data_o[i] == data, "bad leader data");
    v.s0_rsp_ready_i = 1;
    tick();  // rising edge of the one leader handshake
    for (unsigned i = 1; i < kSkew; ++i) {
      check(!v.s0_rsp_valid_o && !v.s1_rsp_valid_o, "duplicate leader or early follower");
      tick();
    }
    v.s1_rsp_ready_i = 0; v.eval();
    for (unsigned cycle = 0; cycle <= follower_stall; ++cycle) {
      check(!v.s0_rsp_valid_o && v.s1_rsp_valid_o && v.o_busy_o &&
            v.s1_rsp_tag_o == kTag && v.s1_rsp_vd_o == kDest && !v.s1_rsp_illegal_o,
            "follower validity/ownership while waiting");
      for (unsigned i = 0; i < 4; ++i) check(v.s1_rsp_data_o[i] == data, "unstable follower data");
      if (cycle == follower_stall) v.s1_rsp_ready_i = 1;
      tick();
    }
    verify_vrf(data, data);
    check(!v.s0_rsp_valid_o && !v.s1_rsp_valid_o, "response repeated after completion");
    v.s0_rsp_ready_i = v.s1_rsp_ready_i = 0;
  }

  void flush() {
    v.flush_i = 1; v.eval();
    check(!v.s0_rsp_valid_o && !v.s1_rsp_valid_o, "architectural response during flush");
    tick();
    v.flush_i = 0;
    v.s0_rsp_ready_i = v.s1_rsp_ready_i = 1;
    for (int i = 0; i < 5; ++i) {
      v.eval();
      check(!v.s0_rsp_valid_o && !v.s1_rsp_valid_o && !v.o_busy_o, "stale post-flush response");
      tick();
    }
    v.s0_rsp_ready_i = v.s1_rsp_ready_i = 0;
  }
};

static void independent_stalls() {
  Harness h;
  h.issue_pair();
  h.take_pair(0x22222222, 0, 4);
  h.issue_pair(Harness::kDest);
  h.take_pair(0x33333333, 5, 0);
  check(h.v.o_pipe_issues_o == 2 && h.v.o_pipe_retires_o == 2 &&
        h.v.o_s0_grants_o == 2 && h.v.o_s1_grants_o == 2, "pair conservation");
}

static void cancel_on_flush(bool after_leader) {
  Harness h;
  h.issue_pair();
  h.await_lead();
  if (after_leader) {
    h.v.s0_rsp_ready_i = 1;
    h.tick();
    h.tick();
    check(h.v.s1_rsp_valid_o, "flush test missed pending follower");
    h.verify_vrf(0x22222222, 0);
  }
  h.flush();
  uint32_t committed = after_leader ? 0x22222222 : 0;
  h.verify_vrf(committed, committed);
  h.issue_pair(after_leader ? Harness::kDest : 1);
  h.take_pair(after_leader ? 0x33333333 : 0x22222222, 1, 1);
}

static void fused_single_owner() {
  Harness h(1);
  h.v.s0_req_valid_i = h.v.s1_req_valid_i = 1; h.v.eval();
  check(h.v.s0_req_ready_o && !h.v.s1_req_ready_o, "FUSED admission");
  h.tick();
  h.v.s0_req_valid_i = h.v.s1_req_valid_i = 0;
  h.await_lead();
  h.v.s1_rsp_ready_i = 1;
  for (unsigned i = 0; i < 4; ++i) {
    check(h.v.s0_rsp_valid_o && !h.v.s1_rsp_valid_o && h.v.s0_rsp_data_o[0] == 0x22222222,
          "FUSED stalled payload changed owner or value");
    h.tick();
  }
  h.v.s0_rsp_ready_i = 1;
  h.tick();
  h.verify_vrf(0x22222222, 0);
  check(h.v.o_pipe_retires_o == 1 && !h.v.o_busy_o, "FUSED single completion");
}

static void split_owner_stalls() {
  Harness h(0);
  h.v.s1_vrf_ext_wr_en_i = 1;
  h.v.s1_vrf_ext_wr_addr_i = 1;
  for (unsigned i = 0; i < 4; ++i) h.v.s1_vrf_ext_wr_data_i[i] = 0x01010101;
  h.tick();
  h.v.s1_vrf_ext_wr_en_i = 0;
  for (unsigned owner = 0; owner < 2; ++owner) {
    h.v.s0_req_valid_i = owner == 0;
    h.v.s1_req_valid_i = owner == 1;
    h.v.s0_rsp_ready_i = owner == 1;
    h.v.s1_rsp_ready_i = owner == 0;
    h.v.eval();
    check(owner == 0 ? h.v.s0_req_ready_o : h.v.s1_req_ready_o, "SPLIT owner issue");
    h.tick();
    h.v.s0_req_valid_i = h.v.s1_req_valid_i = 0;
    for (int i = 0; i < 50 && !h.v.s0_rsp_valid_o && !h.v.s1_rsp_valid_o; ++i) h.tick();
    for (int i = 0; i < 4; ++i) {
      check(h.v.s0_rsp_valid_o == (owner == 0) && h.v.s1_rsp_valid_o == (owner == 1),
            "SPLIT blocked response reached the ready non-owner");
      for (unsigned lane = 0; lane < 4; ++lane)
        check(owner == 0 ? h.v.s0_rsp_data_o[lane] == 0x22222222 : h.v.s1_rsp_data_o[lane] == 0x02020202,
              "SPLIT stalled payload changed");
      h.tick();
    }
    h.v.s0_rsp_ready_i = h.v.s1_rsp_ready_i = 1;
    h.tick();
    h.verify_vrf(0x22222222, owner == 0 ? 0 : 0x02020202);
  }
  check(h.v.o_s0_grants_o == 1 && h.v.o_s1_grants_o == 1 && h.v.o_pipe_retires_o == 2,
        "SPLIT same-tag ownership conservation");
}

int main(int argc, char **argv) {
  Verilated::commandArgs(argc, argv);
  try {
    independent_stalls();
    cancel_on_flush(false);
    cancel_on_flush(true);
    fused_single_owner();
    split_owner_stalls();
    std::puts("PASS real shared VPU D=2, same-tag dependencies, both flush phases, independent stalls in LOCKSTEP/SPLIT/FUSED");
  } catch (const std::exception &failure) {
    std::fprintf(stderr, "FAIL %s\n", failure.what());
    return 1;
  }
  return 0;
}
