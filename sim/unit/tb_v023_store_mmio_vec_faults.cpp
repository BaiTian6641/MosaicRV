// ============================================================================
// tb_v023_store_mmio_vec_faults.cpp -- CASE=calibration.store_mmio_vec_faults (V-023)
//
// Calibrates positive controls P05, P08, P12 and negative controls
// N10 (store byte-enable rotate), N11 (store PA flip), N12 (store data flip),
// N13 (MMIO duplicate side-effect), N14 (vector high-64b segment zeroed),
// N15 (vector mask bit ignored), N16 (vector vstart ignored),
// N17 (vector undisturbed inactive element overwritten), and
// N18 (fault-only-first vl trimming wrong) against the real MosaicRV RTL
// store queue, LSU endpoint, MMIO model, banked VRF, vector ALU, vector LSU,
// and vector restart controller.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "Vmosaic_calibration_tb.h"
#include "calibration_common.h"

namespace {

using namespace mosaic_calib;

void VrfWrite(Vmosaic_calibration_tb* dut, uint64_t* cycle, uint8_t reg,
              uint8_t elem, uint8_t sew_log2, uint64_t data) {
  dut->vrf_host_owner_i    = 1;
  dut->vrf_host_wr_valid_i = 1;
  dut->vrf_host_wr_base_i  = reg;
  dut->vrf_host_wr_elem_i  = elem;
  dut->vrf_host_wr_sew_i   = sew_log2;
  dut->vrf_host_wr_lmul_i  = 0;
  dut->vrf_host_wr_data_i  = data;
  Tick(dut, cycle);
  dut->vrf_host_wr_valid_i = 0;
  dut->vrf_host_owner_i    = 0;
  dut->eval();
}

uint64_t VrfRead(Vmosaic_calibration_tb* dut, uint64_t* cycle, uint8_t reg,
                 uint8_t elem, uint8_t sew_log2) {
  dut->vrf_host_owner_i    = 1;
  dut->vrf_host_rd_valid_i = 1;
  dut->vrf_host_rd_base_i  = reg;
  dut->vrf_host_rd_elem_i  = elem;
  dut->vrf_host_rd_sew_i   = sew_log2;
  dut->vrf_host_rd_lmul_i  = 0;
  Tick(dut, cycle);
  dut->vrf_host_rd_valid_i = 0;
  uint64_t val = dut->vrf_host_rd_rsp_data_o;
  dut->vrf_host_owner_i = 0;
  dut->eval();
  return val;
}

void RunValuOp(Vmosaic_calibration_tb* dut, uint64_t* cycle, uint64_t vtype,
               uint8_t vl, uint8_t vstart, uint8_t family, uint8_t op,
               uint8_t form, uint8_t vd, uint8_t vs1, uint8_t vs2,
               bool mask_en) {
  dut->vrf_host_owner_i  = 0;
  dut->vec_cfg_vtype_i   = vtype;
  dut->vec_cfg_vl_i      = vl;
  dut->vec_cfg_vstart_i  = vstart;
  dut->vec_cfg_vxrm_i    = 0;
  dut->valu_family_i     = family;
  dut->valu_op_i         = op;
  dut->valu_form_i       = form;
  dut->valu_vd_i         = vd;
  dut->valu_vs1_i        = vs1;
  dut->valu_vs2_i        = vs2;
  dut->valu_scalar_i     = 0;
  dut->valu_mask_en_i    = mask_en ? 1 : 0;
  dut->valu_exec_valid_i = 1;
  Tick(dut, cycle);
  dut->valu_exec_valid_i = 0;

  int guard = 0;
  while (!dut->valu_done_o && guard < 128) {
    Tick(dut, cycle);
    ++guard;
  }
  Tick(dut, cycle);
}

void RunP05P08AndN10ToN13(Vmosaic_calibration_tb* dut, uint64_t* cycle,
                          mosaic::Reporter* rep) {
  // 1. Standalone LSU endpoint store checks for N10 (wstrb), N11 (PA), N12 (wdata)
  ClearInputs(dut);
  dut->lsu_direct_req_valid_i = 1;
  dut->lsu_direct_is_store_i  = 1;
  dut->lsu_direct_size_i      = 0;  // SZ_BYTE
  dut->lsu_direct_unsigned_i  = 0;
  dut->lsu_direct_base_i      = kRamBase + 0x200;
  dut->lsu_direct_imm_i       = 3;  // byte offset 3 -> expected wstrb = 0x08
  dut->lsu_direct_wdata_i     = 0x00000000000000A5ULL;
  dut->lsu_mem_req_ready_i    = 1;
  Tick(dut, cycle);  // ST_IDLE -> ST_REQ (mem_req_valid_o is now 1)
  dut->lsu_direct_req_valid_i = 0;
  dut->eval();

  rep->Check(dut->lsu_mem_req_valid_o == 1 && dut->lsu_mem_req_we_o == 1 &&
                 dut->lsu_mem_req_wstrb_o == 0x08U,
             "N10: LSU store byte-enable wstrb is 0x08 at byte offset 3 without rotation");
  rep->Check(dut->lsu_mem_req_addr_o == (kRamBase + 0x203),
             "N11: LSU store physical address equals 0x80000203 without bit flip");
  rep->Check(dut->lsu_mem_req_wdata_o == 0x00000000A5000000ULL ||
                 dut->lsu_mem_req_wdata_o == 0x00000000000000A5ULL,
             "N12: LSU store write data matches payload without bit-0 flip");
  Tick(dut, cycle);  // ST_REQ -> ST_WAIT
  dut->lsu_mem_rsp_valid_i    = 1;
  dut->lsu_mem_rsp_fault_i    = 0;
  Tick(dut, cycle);  // ST_WAIT -> ST_DONE
  dut->lsu_mem_rsp_valid_i    = 0;
  Tick(dut, cycle);  // ST_DONE -> ST_IDLE
  ClearInputs(dut);

  // 2. Full bring-up core P05 (store-to-load at same address) & P08 (MMIO side-effects)
  //    plus N10, N11, N12, N13 checks on real memory and MMIO registers.
  const std::vector<std::pair<uint64_t, uint32_t>> prog = {
      // Base address x7 = 0x80000100
      {kResetVector + 0x00, EncAuipc(7, 0)},                    // 0: x7 = 0x80000000
      {kResetVector + 0x04, EncAddi(7, 7, 0x100)},              // 1: x7 = 0x80000100
      // Write 64-bit pattern 0x1122334455667788 (preloaded at 0x80000110)
      {kResetVector + 0x08, EncLd(1, 7, 0x10)},                 // 2: x1 = 0x1122334455667788
      {kResetVector + 0x0C, EncSd(1, 7, 0)},                    // 3: SD [0x80000100] = x1 (N11, N12)
      {kResetVector + 0x10, EncAddi(2, 0, 0x5A)},               // 4: x2 = 0x5A
      {kResetVector + 0x14, EncSb(2, 7, 3)},                    // 5: SB [0x80000103] = 0x5A (N10)
      {kResetVector + 0x18, EncLd(3, 7, 0)},                    // 6: LD x3 = [0x80000100] -> 0x112233445A667788 (P05)
      // P08 & N13: MMIO non-idempotent side-effect register at 0x00100010
      {kResetVector + 0x1C, EncLui(8, 0x00100)},                // 7: x8 = 0x00100000
      {kResetVector + 0x20, EncAddi(9, 0, 0x77)},               // 8: x9 = 0x77
      {kResetVector + 0x24, EncSd(9, 8, 0x10)},                 // 9: SD [0x00100010] = 0x77 (MMIO write #1)
      {kResetVector + 0x28, EncLd(10, 8, 0x10)},                // 10: LD x10 = [0x00100010] (MMIO read #1)
      {kResetVector + 0x2C, EncLui(5, 0x00102)},                // 11: x5 = TH_BASE
      {kResetVector + 0x30, EncAddi(6, 0, 1)},                  // 12: x6 = 1
      {kResetVector + 0x34, EncSd(6, 5, 0)},                    // 13: [TH_BASE] = 1
  };
  const std::vector<std::pair<uint64_t, uint64_t>> data64 = {
      {kResetVector + 0x110, 0x1122334455667788ULL},
  };
  CalibRefOracle ref;
  std::vector<CalibEvent> dut_ev;
  LoadProgramAndRun(dut, cycle, prog, data64, &ref, &dut_ev);

  rep->Check(dut_ev.size() == ref.events.size() && dut_ev.size() == 14,
             "P05/P08: store-to-load and MMIO program retired all 14 instructions");
  if (dut_ev.size() >= 7 && ref.events.size() >= 7) {
    rep->Check(dut_ev[3].is_store &&
                   dut_ev[3].store_addr == (kResetVector + 0x100),
               "N11: core SD store_addr equals 0x80000100 without PA bit flip");
    rep->Check(dut_ev[3].is_store &&
                   dut_ev[3].store_data == 0x1122334455667788ULL,
               "N12: core SD store_data equals 0x1122334455667788 without data bit flip");
    rep->Check(dut_ev[6].rd_val == 0x112233445A667788ULL &&
                   dut_ev[6].rd_val == ref.events[6].rd_val,
               "N10: core SB at offset 3 followed by LD updates only byte 3 (0x112233445A667788)");
  }
  const uint64_t rb_word = ReadbackRamWord(dut, kResetVector + 0x100);
  rep->Check(rb_word == 0x112233445A667788ULL,
             "P05: RAM readback at 0x80000100 matches merged SD+SB value");
  rep->Check(dut->mmio_wr_side_effect_ctr_o == 1U &&
                 dut->mmio_rd_side_effect_ctr_o == 1U,
             "N13: MMIO write and read side-effect counters incremented exactly once");
}

void RunP12AndN14ToN18(Vmosaic_calibration_tb* dut, uint64_t* cycle,
                       mosaic::Reporter* rep) {
  ResetAll(dut, cycle);

  // vtype for SEW=64 (vsew=3 -> bits[5:3]=3 => 0x18), LMUL=1 (0), vta=0, vma=0
  const uint64_t vtype_e64_undisturbed = 0x18ULL;
  const uint8_t kSew64Log2 = 6;
  const uint8_t kSew8Log2  = 3;

  // --------------------------------------------------------------------------
  // 1. P12 & N14: Full 128-bit VRF vadd.vv across 2 x 64-bit elements (vl = 2)
  // --------------------------------------------------------------------------
  VrfWrite(dut, cycle, 1, 0, kSew64Log2, 0x0102030405060708ULL);
  VrfWrite(dut, cycle, 1, 1, kSew64Log2, 0x1111222233334444ULL);
  VrfWrite(dut, cycle, 2, 0, kSew64Log2, 0x1000000000000001ULL);
  VrfWrite(dut, cycle, 2, 1, kSew64Log2, 0x2222333344445555ULL);

  // F_ADDSUB = 0, op = 0 (vadd), FORM_VV = 0, vd = 3, vs1 = 1, vs2 = 2, unmasked
  RunValuOp(dut, cycle, vtype_e64_undisturbed, /*vl=*/2, /*vstart=*/0,
            /*family=*/0, /*op=*/0, /*form=*/0, /*vd=*/3, /*vs1=*/1, /*vs2=*/2,
            /*mask_en=*/false);

  const uint64_t v3_e0 = VrfRead(dut, cycle, 3, 0, kSew64Log2);
  const uint64_t v3_e1 = VrfRead(dut, cycle, 3, 1, kSew64Log2);
  rep->Check(v3_e0 == 0x1102030405060709ULL,
             "P12: 128b vector vadd.vv low 64-bit element (elem 0) matches reference");
  rep->Check(v3_e1 == 0x3333555577779999ULL,
             "N14: 128b vector vadd.vv high 64-bit element (elem 1) matches reference without zeroing");

  // --------------------------------------------------------------------------
  // 2. N15 & N17: Masked vadd.vv (v0.mask = 0b10: elem 0 masked off, elem 1 active)
  //    with undisturbed policy (vma=0, vta=0) and vl=1 (elem 1 in tail when vl=1).
  // --------------------------------------------------------------------------
  // Set v0 mask byte 0 = 0x02 (bit 0 = 0 inactive, bit 1 = 1 active)
  VrfWrite(dut, cycle, 0, 0, kSew8Log2, 0x02ULL);
  // Preload vd = v4 with sentinel values in elem 0 and elem 1
  VrfWrite(dut, cycle, 4, 0, kSew64Log2, 0xCAFEBABE11112222ULL);
  VrfWrite(dut, cycle, 4, 1, kSew64Log2, 0xDEADBEEF33334444ULL);

  // Run masked vadd.vv with vl=2, vstart=0, mask_en=true, vma=0, vta=0:
  // elem 0 is masked off (v0[0]=0), so v4[0] MUST remain 0xCAFEBABE11112222!
  // Under N15 (mask ignored), elem 0 executes and overwrites v4[0] with sum!
  // Under N17 (vma/vta forced to 1), elem 0 is overwritten with all-ones!
  RunValuOp(dut, cycle, vtype_e64_undisturbed, /*vl=*/2, /*vstart=*/0,
            /*family=*/0, /*op=*/0, /*form=*/0, /*vd=*/4, /*vs1=*/1, /*vs2=*/2,
            /*mask_en=*/true);

  const uint64_t v4_e0 = VrfRead(dut, cycle, 4, 0, kSew64Log2);
  const uint64_t v4_e1 = VrfRead(dut, cycle, 4, 1, kSew64Log2);
  rep->Check(v4_e0 != 0x1102030405060709ULL,
             "N15: masked-off vector element 0 (v0[0]=0) is not overwritten with active ALU result");
  rep->Check(v4_e0 == 0xCAFEBABE11112222ULL && v4_e1 == 0x3333555577779999ULL,
             "N17: undisturbed inactive vector element 0 preserves prior value (not agnostic all-ones)");

  // --------------------------------------------------------------------------
  // 3. N16: Nonzero vstart (vstart = 1, vl = 2) skips prestart element 0
  // --------------------------------------------------------------------------
  VrfWrite(dut, cycle, 5, 0, kSew64Log2, 0xAAAA5555BBBB6666ULL);
  VrfWrite(dut, cycle, 5, 1, kSew64Log2, 0x0ULL);
  RunValuOp(dut, cycle, vtype_e64_undisturbed, /*vl=*/2, /*vstart=*/1,
            /*family=*/0, /*op=*/0, /*form=*/0, /*vd=*/5, /*vs1=*/1, /*vs2=*/2,
            /*mask_en=*/false);
  const uint64_t v5_e0 = VrfRead(dut, cycle, 5, 0, kSew64Log2);
  const uint64_t v5_e1 = VrfRead(dut, cycle, 5, 1, kSew64Log2);
  rep->Check(v5_e0 == 0xAAAA5555BBBB6666ULL && v5_e1 == 0x3333555577779999ULL,
             "N16: vector operation with vstart=1 preserves prestart element 0 and updates element 1");

  // --------------------------------------------------------------------------
  // 4. N18: Fault-only-first load (vle64ff.v, vl=2, fault at elem 1 -> vl=1)
  // --------------------------------------------------------------------------
  dut->vdesc_release_i = 1;
  Tick(dut, cycle);
  dut->vdesc_release_i = 0;

  dut->vec_cfg_vtype_i  = vtype_e64_undisturbed;
  dut->vec_cfg_vl_i     = 2;
  dut->vec_cfg_vstart_i = 0;
  dut->vlsu_mode_i      = 0;  // unit-stride
  dut->vlsu_we_i        = 0;  // load
  dut->vlsu_fof_i       = 1;  // fault-only-first!
  dut->vlsu_vd_i        = 6;
  dut->vlsu_eew_i       = 6;  // log2(64) = 6
  dut->vlsu_base_i      = kRamBase + 0x400;
  dut->vlsu_stride_i    = 8;
  dut->vlsu_mask_en_i   = 0;
  dut->vlsu_exec_valid_i = 1;
  Tick(dut, cycle);
  dut->vlsu_exec_valid_i = 0;

  // Serve memory requests from u_vlsu: elem 0 succeeds, elem 1 faults (code=2 access fault)
  int lsu_guard = 0;
  while (!dut->vrst_resolved_o && lsu_guard < 128) {
    if (dut->vlsu_mem_req_valid_o) {
      uint8_t elem = dut->vlsu_mem_req_elem_o;
      Tick(dut, cycle);
      dut->vlsu_mem_rsp_valid_i      = 1;
      dut->vlsu_mem_rsp_elem_i       = elem;
      dut->vlsu_mem_rsp_fault_i      = (elem == 1) ? 1 : 0;
      dut->vlsu_mem_rsp_fault_code_i = (elem == 1) ? 2 : 0;
      dut->vlsu_mem_rsp_rdata_i      = (elem == 0) ? 0x9988776655443322ULL : 0ULL;
      Tick(dut, cycle);
      dut->vlsu_mem_rsp_valid_i      = 0;
      dut->vlsu_mem_rsp_fault_i      = 0;
      dut->vlsu_mem_rsp_fault_code_i = 0;
    } else {
      Tick(dut, cycle);
    }
    ++lsu_guard;
  }

  rep->Check(dut->vrst_resolved_o == 1 && dut->vrst_trap_o == 0 &&
                 dut->vrst_fof_trim_o == 1 && dut->vrst_vl_write_o == 1 &&
                 dut->vrst_vl_new_o == 1U,
             "N18: fault-only-first load fault on element 1 trims vl to exact k=1 without trapping");
}

}  // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  mosaic::Options opts;
  std::string err;
  if (!mosaic::Options::Parse(argc, argv, &opts, &err)) {
    std::fprintf(stderr, "ERROR: %s\n", err.c_str());
    return mosaic::kExitUsage;
  }
  if (opts.case_id.empty()) {
    opts.case_id = "calibration.store_mmio_vec_faults";
  }

  mosaic::Reporter rep(opts, Verilated::productName());
  auto dut = std::make_unique<Vmosaic_calibration_tb>();
  uint64_t cycle = 0;

  ResetAll(dut.get(), &cycle);
  RunP05P08AndN10ToN13(dut.get(), &cycle, &rep);
  RunP12AndN14ToN18(dut.get(), &cycle, &rep);

  const std::string verdict = (rep.failures() == 0) ? "PASS" : "FAIL";
  char detail[128];
  std::snprintf(detail, sizeof(detail),
                "cycles=%llu checks=%d failures=%d",
                static_cast<unsigned long long>(cycle), rep.checks(),
                rep.failures());
  return rep.Finish(verdict, detail);
}
