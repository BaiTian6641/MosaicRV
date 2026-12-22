// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w24_top0_l1d_pbmt_cbo.cpp -- Directed Multi-DUT Verification Suite for
// Wave 24 Track R11 (TOP-0 Core/L1D/Zicbom/Svpbmt Coherence Closure).
//
// Proves every audited Track R11 defect on live Verilated hardware RTL:
//   [1] P0-4  (`Vmosaic_cache_bank`, LINE_BYTES=64, BANK_SETS=8, WAYS=2):
//             (a) ST_RUN 1-cycle store-miss install cancelled on same-cycle
//                 matching snoop -> re-fetches fresh peer line & merges store
//                 bytes without clobbering peer's newer bytes.
//             (b) ST_INST_WB_CAP dirty-victim store-miss install cancelled on
//                 same-cycle matching snoop -> dirty victim preserved intact,
//                 re-fetches fresh peer line & merges store bytes.
//   [2] P0-5  (`Vmosaic_cache_dual`, DUAL_BANK_EN=1, NB_MSHR_EN=1):
//             (a) Simultaneous Bank 0 store-hit + Bank 1 store-miss install ->
//                 Cycle T emits Bank 0 PA, Cycle T+1 drains Bank 1 PA from
//                 1-entry skid buffer (ZERO dropped dirty-write notifications).
//             (b) Back-to-back 3-way collision ({skid, b0, b1} == 3'b111) ->
//                 asserts `o_st_wr_all == 1` overflow cleanly.
//   [3] P0-6  (`Vmosaic_cache_leg`, DUAL_BANK_EN=0):
//             (a) `snoop_all_i` triggers `ST_FLUSH_SCAN`, writes back dirty
//                 resident line, invalidates clean & dirty resident lines, and
//                 NEVER spuriously pulses `flush_done`.
//             (b) Simultaneous `inv_valid` + colliding `snoop_valid_i` promotes
//                 to `snoop_all_pend_q` -> flushes & invalidates both lines.
//             (c) `snoop_valid_i` colliding while `inv_pending_q == 1` (during
//                 in-flight refill) promotes to `snoop_all_pend_q` -> scans &
//                 invalidates all resident lines once refill completes.
//   [4] P2-2 + P0-18 cache-path (`Vmosaic_l1_cache_path`, DUAL_BANK_EN=1,
//             NB_L1D_EN=1, IS_FETCH=0):
//             Port-1 load to cacheable PA refuses `cpu_req2_pbmt_i=1 (NC)` and
//             `2 (IO)` (`cpu_req2_ready_o == 0`), accepts `0 (PMA)` and refills
//             with `mem_req_pbmt_o == 0`; Port-0 NC/IO bypasses drive
//             `mem_req_pbmt_o == 1 / 2`.
//   [5] P0-17 (`Vw4_chimera_mpu_axi4_top`, SKU=W4_STD_PROD, cache_en_i=1):
//             Live RV64 execution of `cbo.inval`, `cbo.clean`, `cbo.flush`, and
//             `cbo.zero` with 12-cycle `coh_cmo_ready_i = 0` backpressure:
//             verifies exact `(op, pa)` sequence `(1,inval), (2,clean), (3,flush)`,
//             100% payload stability while stalled, dirty WB reaches AXI4 RAM
//             BEFORE `coh_cmo_valid_o` asserts on clean/flush, and `cbo.zero`
//             zeroes line without asserting `coh_cmo_valid_o`.
//   [6] P0-18 (`Vw4_chimera_mpu_axi4_top`, SKU=W4_STD_PROD, cache_en_i=1):
//             Live Sv48 S-mode (`menvcfg.PBMTE=1`) mapping 3 cacheable-PMA RAM
//             pages with `PBMT=0 (PMA)`, `PBMT=1 (NC)`, `PBMT=2 (IO)`:
//             verifies AXI4 `AR`/`AW` wires drive `AxCACHE=4'b0010, AxLEN=0`
//             for NC, `AxCACHE=4'b0000, AxLEN=0` for IO, and `AxCACHE=4'b1111,
//             AxLEN=7` for PMA refill/flush WB, with exact data round-trip.
//   [7] P2-4  (`Vw4_chimera_mpu_axi4_top`, SKU=W4_STD_PROD, cache_en_i=1):
//             Live Sv48 S-mode (`menvcfg.ADUE=1 | SSE=1`):
//             (a) store to `A=0,D=0` page triggers hardware Svadu PTE A/D write
//                 observed on `coh_wr_valid_o == 1 && coh_wr_addr_o == PA_PTE`;
//             (b) `sspush x1` on shadow-stack page (`R=0,W=1,X=0`) triggers
//                 hardware Zicfiss write observed on `coh_wr_valid_o == 1 &&
//                 coh_wr_addr_o == PA_SS + 0xF8`.
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <map>
#include <memory>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "Vmosaic_cache_bank.h"
#include "Vmosaic_cache_dual.h"
#include "Vmosaic_cache_leg.h"
#include "Vmosaic_l1_cache_path.h"
#include "Vw4_chimera_mpu_axi4_top.h"

namespace {

// ============================================================================
// Common 64B Line Helpers
// ============================================================================
struct Line64 {
  uint64_t w[8] = {0, 0, 0, 0, 0, 0, 0, 0};
};

void WriteWideLine(VlWide<16>& dst, const Line64& src) {
  for (int i = 0; i < 8; ++i) {
    dst[2 * i + 0] = static_cast<uint32_t>(src.w[i] & 0xFFFFFFFFULL);
    dst[2 * i + 1] = static_cast<uint32_t>((src.w[i] >> 32) & 0xFFFFFFFFULL);
  }
}

Line64 ReadWideLine(const VlWide<16>& src) {
  Line64 out;
  for (int i = 0; i < 8; ++i) {
    out.w[i] = static_cast<uint64_t>(src[2 * i + 0]) |
               (static_cast<uint64_t>(src[2 * i + 1]) << 32);
  }
  return out;
}

// Pack `mosaic_uop_pkg::mem_req_t` (147 bits -> VlWide<5>):
//   [146]     we
//   [145:82]  addr
//   [81:79]   size
//   [78:71]   wstrb
//   [70:7]    wdata
//   [6]       amo
//   [5:2]     amo_op
//   [1]       aq
//   [0]       rl
void PackMemReq(VlWide<5>& dst, bool we, uint64_t addr, uint8_t size,
                uint8_t wstrb, uint64_t wdata, bool amo = false,
                uint8_t amo_op = 0, bool aq = false, bool rl = false) {
  for (int i = 0; i < 5; ++i) dst[i] = 0u;
  auto set_bits = [&](int lo, int width, uint64_t val) {
    for (int b = 0; b < width; ++b) {
      if ((val >> b) & 1ULL) {
        int pos = lo + b;
        dst[pos / 32] |= (1u << (pos % 32));
      }
    }
  };
  set_bits(0,   1,  rl ? 1ULL : 0ULL);
  set_bits(1,   1,  aq ? 1ULL : 0ULL);
  set_bits(2,   4,  amo_op & 0xFu);
  set_bits(6,   1,  amo ? 1ULL : 0ULL);
  set_bits(7,   64, wdata);
  set_bits(71,  8,  wstrb);
  set_bits(79,  3,  size & 0x7u);
  set_bits(82,  64, addr);
  set_bits(146, 1,  we ? 1ULL : 0ULL);
}

uint64_t UnpackBits64(const uint32_t* words, int lo, int width) {
  uint64_t out = 0;
  for (int b = 0; b < width; ++b) {
    int pos = lo + b;
    if ((words[pos / 32] >> (pos % 32)) & 1u) out |= (1ULL << b);
  }
  return out;
}

void PackMemRsp(VlWide<3>& dst, uint64_t rdata, bool fault) {
  dst[0] = (fault ? 1u : 0u) | static_cast<uint32_t>((rdata & 0x7FFFFFFFULL) << 1);
  dst[1] = static_cast<uint32_t>((rdata >> 31) & 0xFFFFFFFFULL);
  dst[2] = static_cast<uint32_t>((rdata >> 63) & 1ULL);
}

uint64_t UnpackMemRspRdata(const VlWide<3>& src) {
  return UnpackBits64(src.data(), 1, 64);
}

// ============================================================================
// TEST 1: P0-4 (`Vmosaic_cache_bank`) -- Store-Miss Install vs Same-Cycle Snoop
// ============================================================================
bool Test1_P04_BankStoreMissInstallSnoopRace() {
  std::printf("--- [1/7] P0-4 (`mosaic_cache_bank`): ST_RUN & ST_INST_WB_CAP store-miss install vs snoop ---\n");
  Vmosaic_cache_bank dut;
  std::map<uint64_t, Line64> ram;

  auto zero_inputs = [&]() {
    dut.clk              = 0;
    dut.rst              = 1;
    dut.nb_pipe_en_i     = 1;
    dut.req_valid_i      = 0;
    dut.req_we_i         = 0;
    dut.req_addr_i       = 0;
    dut.req_wdata_i      = 0;
    dut.req_wmask_i      = 0;
    dut.req_id_i         = 0;
    dut.req_epoch_i      = 0;
    dut.inst_grant_i     = 1;
    dut.mem_req_ready_i  = 1;
    dut.mem_resp_valid_i = 0;
    dut.mem_resp_fault_i = 0;
    Line64 z{};
    WriteWideLine(dut.mem_resp_rdata_i, z);
    dut.snoop_valid_i    = 0;
    dut.snoop_addr_i     = 0;
    dut.snoop_all_i      = 0;
    dut.inv_valid_i      = 0;
    dut.inv_addr_i       = 0;
    dut.cbo_valid_i      = 0;
    dut.cbo_op_i         = 0;
    dut.cbo_addr_i       = 0;
    dut.flush_valid_i    = 0;
    dut.dbg_index_i      = 0;
    dut.dbg_way_i        = 0;
  };

  auto tick = [&]() {
    dut.clk = 0;
    dut.eval();
    dut.clk = 1;
    dut.eval();
    dut.clk = 0;
    dut.eval();
  };

  auto reset_dut = [&]() {
    ram.clear();
    zero_inputs();
    for (int i = 0; i < 4; ++i) tick();
    dut.rst = 0;
    dut.eval();
  };

  struct RdPending {
    uint64_t addr;
    int delay;
  };

  // Helper: execute one blocking CPU load or store (serving RAM cleanly)
  auto do_cpu_op = [&](bool we, uint64_t addr, uint64_t wdata, uint8_t wmask,
                       uint64_t* rdata_out = nullptr) -> bool {
    std::deque<RdPending> rq;
    bool req_sent = false;
    bool resp_seen = false;
    for (int cyc = 0; cyc < 100; ++cyc) {
      dut.req_valid_i = req_sent ? 0 : 1;
      dut.req_we_i    = we ? 1 : 0;
      dut.req_addr_i  = addr;
      dut.req_wdata_i = wdata;
      dut.req_wmask_i = wmask;
      dut.req_id_i    = 1;
      dut.inst_grant_i = 1;
      dut.mem_req_ready_i = 1;
      dut.snoop_valid_i = 0;

      bool send_rsp = (!rq.empty() && rq.front().delay == 0);
      dut.mem_resp_valid_i = send_rsp ? 1 : 0;
      if (send_rsp) {
        WriteWideLine(dut.mem_resp_rdata_i, ram[rq.front().addr & ~63ULL]);
      }
      dut.eval();

      bool req_acc = (!req_sent && dut.req_valid_i && dut.req_ready_o);
      bool mem_acc = (dut.mem_req_valid_o && dut.mem_req_ready_i);
      bool mem_we  = dut.mem_req_we_o != 0;
      uint64_t mem_addr = dut.mem_req_addr_o & ~63ULL;
      Line64 mem_wdata = ReadWideLine(dut.mem_req_wdata_o);
      bool got_rsp = dut.resp_valid_o != 0;
      uint64_t got_rdata = dut.resp_rdata_o;

      tick();

      if (send_rsp) rq.pop_front();
      if (!rq.empty() && rq.front().delay > 0) --rq.front().delay;
      if (req_acc) req_sent = true;
      if (mem_acc) {
        if (mem_we) ram[mem_addr] = mem_wdata;
        else rq.push_back({mem_addr, 1});
      }
      if (got_rsp) {
        if (rdata_out) *rdata_out = got_rdata;
        resp_seen = true;
        break;
      }
    }
    dut.req_valid_i = 0;
    dut.mem_resp_valid_i = 0;
    dut.eval();
    return resp_seen;
  };

  // --- Subtest 1A: ST_RUN 1-cycle store-miss install cancelled on same-cycle snoop ---
  reset_dut();
  constexpr uint64_t kPa0 = 0x80000000ULL; // bank 0 (bit 6 == 0)
  Line64 stale0{}, fresh0{};
  stale0.w[0] = 0x1111222233334444ULL;
  stale0.w[1] = 0xAAAABBBBCCCCDDDDULL;
  fresh0.w[0] = 0x5555666677778800ULL;
  fresh0.w[1] = 0x9999888877776666ULL;
  ram[kPa0] = stale0;

  std::deque<RdPending> rq;
  bool req_sent = false;
  bool snoop_injected = false;
  int  rd_count = 0;
  bool st_resp_seen = false;
  for (int cyc = 0; cyc < 120; ++cyc) {
    dut.req_valid_i  = req_sent ? 0 : 1;
    dut.req_we_i     = 1;
    dut.req_addr_i   = kPa0;
    dut.req_wdata_i  = 0x00000000000000EEULL;
    dut.req_wmask_i  = 0x01u; // 1-byte store to byte 0!
    dut.req_id_i     = 2;
    dut.inst_grant_i = 1;
    dut.mem_req_ready_i = 1;
    dut.snoop_valid_i = 0;
    dut.snoop_addr_i  = 0;

    bool send_rsp = (!rq.empty() && rq.front().delay == 0);
    dut.mem_resp_valid_i = send_rsp ? 1 : 0;
    if (send_rsp) WriteWideLine(dut.mem_resp_rdata_i, ram[rq.front().addr & ~63ULL]);
    dut.eval();

    // Exact cycle ST_RUN offers 1-cycle store-miss install: inject matching snoop!
    if (!snoop_injected && dut.inst_req_o) {
      snoop_injected    = true;
      dut.snoop_valid_i = 1;
      dut.snoop_addr_i  = kPa0;
      ram[kPa0]         = fresh0; // Peer updated RAM concurrently!
      dut.eval();
      if (dut.ev_refill_o || dut.o_st_wr_valid || dut.resp_valid_o) {
        std::fprintf(stderr, "FAIL [P0-4a]: ST_RUN store-miss install NOT cancelled on same-cycle snoop! "
                     "ev_refill=%u st_wr=%u resp=%u\n",
                     dut.ev_refill_o, dut.o_st_wr_valid, dut.resp_valid_o);
        return false;
      }
    }

    bool req_acc = (!req_sent && dut.req_valid_i && dut.req_ready_o);
    bool mem_acc = (dut.mem_req_valid_o && dut.mem_req_ready_i);
    bool mem_we  = dut.mem_req_we_o != 0;
    uint64_t mem_addr = dut.mem_req_addr_o & ~63ULL;
    Line64 mem_wdata = ReadWideLine(dut.mem_req_wdata_o);
    bool got_rsp = dut.resp_valid_o != 0;

    tick();

    if (send_rsp) rq.pop_front();
    if (!rq.empty() && rq.front().delay > 0) --rq.front().delay;
    if (req_acc) req_sent = true;
    if (mem_acc) {
      if (mem_we) ram[mem_addr] = mem_wdata;
      else {
        ++rd_count;
        rq.push_back({mem_addr, 1});
      }
    }
    if (got_rsp) {
      st_resp_seen = true;
      break;
    }
  }
  dut.snoop_valid_i = 0;
  dut.req_valid_i   = 0;
  dut.mem_resp_valid_i = 0;
  dut.eval();

  if (!snoop_injected || !st_resp_seen || rd_count < 2) {
    std::fprintf(stderr, "FAIL [P0-4a]: snoop_inj=%d resp=%d rd_count=%d (exp >=2)\n",
                 snoop_injected, st_resp_seen, rd_count);
    return false;
  }
  uint64_t rd_w0 = 0, rd_w1 = 0;
  if (!do_cpu_op(false, kPa0 + 0, 0, 0, &rd_w0) ||
      !do_cpu_op(false, kPa0 + 8, 0, 0, &rd_w1)) {
    std::fprintf(stderr, "FAIL [P0-4a]: reload timed out\n");
    return false;
  }
  if (rd_w0 != 0x55556666777788EEULL || rd_w1 != 0x9999888877776666ULL) {
    std::fprintf(stderr, "FAIL [P0-4a]: stale pre-snoop data leaked! w0=0x%016llx w1=0x%016llx\n",
                 static_cast<unsigned long long>(rd_w0), static_cast<unsigned long long>(rd_w1));
    return false;
  }

  // --- Subtest 1B: ST_INST_WB_CAP dirty-victim store-miss install cancelled on same-cycle snoop ---
  // BANK_SETS=8, WAYS=2, LINE_BYTES=64 -> bank-0 set-0 stride = 2 * 8 * 64 = 0x400.
  reset_dut();
  constexpr uint64_t kVic0 = 0x80000000ULL;
  constexpr uint64_t kVic1 = 0x80000400ULL;
  constexpr uint64_t kPa2  = 0x80000800ULL;
  ram[kVic0] = Line64{{0x1000000000000001ULL, 0, 0, 0, 0, 0, 0, 0}};
  ram[kVic1] = Line64{{0x2000000000000002ULL, 0, 0, 0, 0, 0, 0, 0}};
  Line64 stale2{}, fresh2{};
  stale2.w[0] = 0x1010202030304000ULL;
  stale2.w[1] = 0x2222333344445555ULL;
  fresh2.w[0] = 0xF0F0E0E0D0D0C000ULL;
  fresh2.w[1] = 0x7777666655554444ULL;
  ram[kPa2] = stale2;

  // Populate BOTH ways of set 0 with dirty lines
  if (!do_cpu_op(true, kVic0, 0xDEADBEEFCAFE0001ULL, 0xFFu) ||
      !do_cpu_op(true, kVic1, 0xDEADBEEFCAFE0002ULL, 0xFFu)) {
    std::fprintf(stderr, "FAIL [P0-4b]: failed to populate dirty ways\n");
    return false;
  }

  rq.clear();
  req_sent = false;
  bool wb_cap_entered = false;
  bool wb_cap_snoop_injected = false;
  int  pa2_reads = 0;
  int  wb_writes = 0;
  st_resp_seen = false;
  for (int cyc = 0; cyc < 160; ++cyc) {
    dut.req_valid_i     = req_sent ? 0 : 1;
    dut.req_we_i        = 1;
    dut.req_addr_i      = kPa2;
    dut.req_wdata_i     = 0x0000000000000077ULL;
    dut.req_wmask_i     = 0x01u;
    dut.req_id_i        = 3;
    dut.inst_grant_i    = 1;
    dut.mem_req_ready_i = 1;
    dut.snoop_valid_i   = 0;
    dut.snoop_addr_i    = 0;

    bool send_rsp = (!rq.empty() && rq.front().delay == 0);
    dut.mem_resp_valid_i = send_rsp ? 1 : 0;
    if (send_rsp) WriteWideLine(dut.mem_resp_rdata_i, ram[rq.front().addr & ~63ULL]);
    dut.eval();

    if (wb_cap_entered && !wb_cap_snoop_injected) {
      // Exact cycle inside ST_INST_WB_CAP! Inject matching snoop for kPa2!
      wb_cap_snoop_injected = true;
      dut.snoop_valid_i     = 1;
      dut.snoop_addr_i      = kPa2;
      ram[kPa2]             = fresh2;
      dut.eval();
      if (dut.ev_refill_o || dut.ev_evict_o || dut.o_st_wr_valid || dut.resp_valid_o) {
        std::fprintf(stderr, "FAIL [P0-4b]: ST_INST_WB_CAP did NOT abort on same-cycle snoop! "
                     "refill=%u evict=%u st_wr=%u resp=%u\n",
                     dut.ev_refill_o, dut.ev_evict_o, dut.o_st_wr_valid, dut.resp_valid_o);
        return false;
      }
    } else if (!wb_cap_entered && dut.inst_req_o) {
      // Allow ST_RUN -> ST_INST_WB_CAP transition on this edge (snoop=0)
      wb_cap_entered = true;
    }

    bool req_acc = (!req_sent && dut.req_valid_i && dut.req_ready_o);
    bool mem_acc = (dut.mem_req_valid_o && dut.mem_req_ready_i);
    bool mem_we  = dut.mem_req_we_o != 0;
    uint64_t mem_addr = dut.mem_req_addr_o & ~63ULL;
    Line64 mem_wdata = ReadWideLine(dut.mem_req_wdata_o);
    bool got_rsp = dut.resp_valid_o != 0;

    tick();

    if (send_rsp) rq.pop_front();
    if (!rq.empty() && rq.front().delay > 0) --rq.front().delay;
    if (req_acc) req_sent = true;
    if (mem_acc) {
      if (mem_we) {
        ram[mem_addr] = mem_wdata;
        ++wb_writes;
      } else {
        if (mem_addr == kPa2) ++pa2_reads;
        rq.push_back({mem_addr, 1});
      }
    }
    if (got_rsp) {
      st_resp_seen = true;
      break;
    }
  }
  // Drain WBB writeback to RAM if still pending
  dut.snoop_valid_i = 0;
  dut.req_valid_i   = 0;
  dut.mem_resp_valid_i = 0;
  for (int i = 0; i < 8; ++i) {
    dut.mem_req_ready_i = 1;
    dut.eval();
    if (dut.mem_req_valid_o && dut.mem_req_we_o) {
      ram[dut.mem_req_addr_o & ~63ULL] = ReadWideLine(dut.mem_req_wdata_o);
      ++wb_writes;
    }
    tick();
  }

  if (!wb_cap_snoop_injected || !st_resp_seen || pa2_reads < 2 || wb_writes < 1) {
    std::fprintf(stderr, "FAIL [P0-4b]: inj=%d resp=%d pa2_reads=%d wb_writes=%d\n",
                 wb_cap_snoop_injected, st_resp_seen, pa2_reads, wb_writes);
    return false;
  }
  uint64_t p2_w0 = 0, p2_w1 = 0, v0_chk = 0, v1_chk = 0;
  if (!do_cpu_op(false, kPa2 + 0, 0, 0, &p2_w0) ||
      !do_cpu_op(false, kPa2 + 8, 0, 0, &p2_w1) ||
      !do_cpu_op(false, kVic0, 0, 0, &v0_chk) ||
      !do_cpu_op(false, kVic1, 0, 0, &v1_chk)) {
    std::fprintf(stderr, "FAIL [P0-4b]: post-abort reload timed out\n");
    return false;
  }
  if (p2_w0 != 0xF0F0E0E0D0D0C077ULL || p2_w1 != 0x7777666655554444ULL ||
      v0_chk != 0xDEADBEEFCAFE0001ULL || v1_chk != 0xDEADBEEFCAFE0002ULL) {
    std::fprintf(stderr, "FAIL [P0-4b]: data mismatch! p2=(0x%016llx,0x%016llx) v0=0x%016llx v1=0x%016llx\n",
                 static_cast<unsigned long long>(p2_w0), static_cast<unsigned long long>(p2_w1),
                 static_cast<unsigned long long>(v0_chk), static_cast<unsigned long long>(v1_chk));
    return false;
  }

  std::printf("[PASS 1/7] P0-4 (`mosaic_cache_bank`): ST_RUN & ST_INST_WB_CAP store-miss installs cancelled "
              "on same-cycle snoop (re-fetches=%d/%d, fresh peer bytes + merged store intact, dirty victims intact)\n",
              rd_count, pa2_reads);
  return true;
}

// ============================================================================
// TEST 2: P0-5 (`Vmosaic_cache_dual`, DUAL_BANK_EN=1) -- Dirty-Write Skid & Overflow
// ============================================================================
bool Test2_P05_DualBankDirtyWriteSkid() {
  std::printf("--- [2/7] P0-5 (`mosaic_cache` DUAL_BANK_EN=1): simultaneous dirty-write skid & 3-way overflow ---\n");
  Vmosaic_cache_dual dut;
  std::map<uint64_t, Line64> ram;

  auto zero_inputs = [&]() {
    dut.clk              = 0;
    dut.rst              = 1;
    dut.cpu_req_valid    = 0;
    dut.cpu_req_we       = 0;
    dut.cpu_req_addr     = 0;
    dut.cpu_req_wdata    = 0;
    dut.cpu_req_wmask    = 0;
    dut.cpu_req_id_i     = 0;
    dut.cpu_req_epoch_i  = 0;
    dut.mem_req_ready    = 1;
    dut.mem_resp_valid   = 0;
    dut.mem_resp_fault   = 0;
    Line64 z{};
    WriteWideLine(dut.mem_resp_rdata, z);
    dut.inv_valid        = 0;
    dut.inv_addr         = 0;
    dut.cbo_valid        = 0;
    dut.cbo_op           = 0;
    dut.cbo_addr         = 0;
    dut.flush_valid      = 0;
    dut.dbg_index        = 0;
    dut.dbg_way          = 0;
    dut.nb_pipe_en_i     = 1;
    dut.cpu_req2_valid   = 0;
    dut.cpu_req2_addr    = 0;
    dut.cpu_req2_id_i    = 0;
    dut.cpu_req2_epoch_i = 0;
    dut.snoop_valid_i    = 0;
    dut.snoop_addr_i     = 0;
    dut.snoop_all_i      = 0;
  };

  auto tick = [&]() {
    dut.clk = 0; dut.eval();
    dut.clk = 1; dut.eval();
    dut.clk = 0; dut.eval();
  };

  auto reset_dut = [&]() {
    ram.clear();
    zero_inputs();
    for (int i = 0; i < 4; ++i) tick();
    dut.rst = 0;
    dut.eval();
  };

  auto preload_line = [&](uint64_t pa) -> bool {
    bool sent = false;
    bool mem_pending = false;
    uint64_t mem_pa = 0;
    for (int cyc = 0; cyc < 50; ++cyc) {
      dut.cpu_req_valid  = sent ? 0 : 1;
      dut.cpu_req_we     = 0;
      dut.cpu_req_addr   = pa;
      dut.cpu_req_wdata  = 0;
      dut.cpu_req_wmask  = 0;
      dut.cpu_req_id_i   = 1;
      dut.mem_req_ready  = 1;
      dut.mem_resp_valid = mem_pending ? 1 : 0;
      if (mem_pending) WriteWideLine(dut.mem_resp_rdata, ram[mem_pa]);
      dut.eval();

      bool req_acc = (!sent && dut.cpu_req_valid && dut.cpu_req_ready);
      bool m_acc   = (dut.mem_req_valid && dut.mem_req_ready && !dut.mem_req_we);
      uint64_t m_a = dut.mem_req_addr & ~63ULL;
      bool got_rsp = (dut.cpu_resp_valid || dut.cpu_resp2_valid);
      tick();
      if (req_acc) sent = true;
      mem_pending = m_acc;
      mem_pa      = m_a;
      if (got_rsp) {
        dut.cpu_req_valid  = 0;
        dut.mem_resp_valid = 0;
        dut.eval();
        return true;
      }
    }
    return false;
  };

  // --- Subtest 2A: Simultaneous Bank 0 store-hit (PA_B0) + Bank 1 store-miss install (PA_B1) ---
  reset_dut();
  constexpr uint64_t kPaB0A = 0x80000000ULL; // bit 6 == 0 -> Bank 0
  constexpr uint64_t kPaB1A = 0x80000040ULL; // bit 6 == 1 -> Bank 1
  constexpr uint64_t kPaB0B = 0x80000080ULL; // bit 6 == 0 -> Bank 0
  constexpr uint64_t kPaB1B = 0x800000C0ULL; // bit 6 == 1 -> Bank 1
  ram[kPaB0A] = Line64{{0xAA00ULL}};
  ram[kPaB0B] = Line64{{0xBB00ULL}};
  ram[kPaB1A] = Line64{{0xCC00ULL}};
  ram[kPaB1B] = Line64{{0xDD00ULL}};

  if (!preload_line(kPaB0A) || !preload_line(kPaB0B)) {
    std::fprintf(stderr, "FAIL [P0-5a]: preload Bank 0 lines failed\n");
    return false;
  }

  // Issue Bank 1 store-miss (kPaB1A), capture its mem_req read, then on the cycle we return
  // mem_resp_valid for kPaB1A, simultaneously issue a Bank 0 store-hit to kPaB0A!
  // On the VERY NEXT cycle T: Bank 0 S1 store-hit AND Bank 1 MSHR install fire simultaneously!
  bool b1_req_sent = false;
  bool b1_mem_seen = false;
  bool b0_st_issued = false;
  std::vector<std::pair<uint64_t, uint8_t>> emitted_2a;

  for (int cyc = 0; cyc < 40; ++cyc) {
    dut.cpu_req_valid  = 0;
    dut.cpu_req_we     = 0;
    dut.mem_req_ready  = 1;
    dut.mem_resp_valid = 0;

    if (!b1_req_sent) {
      dut.cpu_req_valid = 1;
      dut.cpu_req_we    = 1;
      dut.cpu_req_addr  = kPaB1A;
      dut.cpu_req_wdata = 0x1111222233334444ULL;
      dut.cpu_req_wmask = 0xFFu;
      dut.cpu_req_id_i  = 2;
    } else if (b1_mem_seen && !b0_st_issued) {
      // Return Bank 1 refill response AND issue Bank 0 store-hit in the SAME cycle!
      dut.mem_resp_valid = 1;
      WriteWideLine(dut.mem_resp_rdata, ram[kPaB1A]);
      dut.cpu_req_valid = 1;
      dut.cpu_req_we    = 1;
      dut.cpu_req_addr  = kPaB0A;
      dut.cpu_req_wdata = 0x5555666677778888ULL;
      dut.cpu_req_wmask = 0xFFu;
      dut.cpu_req_id_i  = 3;
    }
    dut.eval();

    if (dut.o_st_wr_valid) {
      emitted_2a.push_back({dut.o_st_wr_pa & ~63ULL, dut.o_st_wr_all});
    }

    bool b1_acc = (!b1_req_sent && dut.cpu_req_valid && dut.cpu_req_ready);
    bool b0_acc = (b1_mem_seen && !b0_st_issued && dut.cpu_req_valid && dut.cpu_req_ready);
    bool m_acc  = (dut.mem_req_valid && dut.mem_req_ready && !dut.mem_req_we &&
                   ((dut.mem_req_addr & ~63ULL) == kPaB1A));
    tick();
    if (b1_acc) b1_req_sent = true;
    if (m_acc)  b1_mem_seen = true;
    if (b0_acc) b0_st_issued = true;
    if (b0_st_issued && emitted_2a.size() >= 2) break;
  }

  if (emitted_2a.size() != 2 || emitted_2a[0].first != kPaB0A || emitted_2a[0].second != 0 ||
      emitted_2a[1].first != kPaB1A || emitted_2a[1].second != 0) {
    std::fprintf(stderr, "FAIL [P0-5a]: expected [B0(0x%llx), B1(0x%llx)] with all=0, got count=%zu",
                 static_cast<unsigned long long>(kPaB0A), static_cast<unsigned long long>(kPaB1A),
                 emitted_2a.size());
    for (auto& e : emitted_2a) {
      std::fprintf(stderr, " (0x%llx,all=%u)", static_cast<unsigned long long>(e.first), e.second);
    }
    std::fprintf(stderr, "\n");
    return false;
  }

  // --- Subtest 2B: Back-to-back 3-way collision ({skid, b0, b1} == 3'b111) -> o_st_wr_all == 1 ---
  // Exact 3-cycle pipeline proof:
  //   Preload kPaB0A (Bank 0) & kPaB1A (Bank 1).
  //   Issue 3 store misses in strict read-FIFO order: [Bank 1: kPaB1M0, Bank 0: kPaB0M0, Bank 0: kPaB0M1].
  //   Cycle K-1: return mem_resp(kPaB1M0) + issue Bank 0 store-hit(kPaB0A)
  //   Cycle K  : {skid=0, b0=1, b1=1} -> skid <= kPaB1M0; return mem_resp(kPaB0M0)
  //   Cycle K+1: {skid=1, b0=1, b1=0} -> skid <= kPaB0M0; return mem_resp(kPaB0M1) + issue Bank 1 store-hit(kPaB1A)
  //   Cycle K+2: {skid=1, b0=1, b1=1} -> o_st_wr_all == 1!
  reset_dut();
  constexpr uint64_t kPaB1M0 = 0x800000C0ULL; // Bank 1 (bit 6 == 1)
  constexpr uint64_t kPaB0M0 = 0x80000080ULL; // Bank 0 (bit 6 == 0)
  constexpr uint64_t kPaB0M1 = 0x80000100ULL; // Bank 0 (bit 6 == 0)
  ram[kPaB0A]  = Line64{{0xAA00ULL}};
  ram[kPaB1A]  = Line64{{0xBB00ULL}};
  ram[kPaB1M0] = Line64{{0xCC00ULL}};
  ram[kPaB0M0] = Line64{{0xDD00ULL}};
  ram[kPaB0M1] = Line64{{0xEE00ULL}};
  if (!preload_line(kPaB0A) || !preload_line(kPaB1A)) {
    std::fprintf(stderr, "FAIL [P0-5b]: preload Bank 0/1 lines failed\n");
    return false;
  }

  int phase = 0; // 0:send B1M0, 1:wait B1M0 rd, 2:send B0M0, 3:send B0M1, 4:wait 3 rds, 5:K-1, 6:K, 7:K+1, 8+:K+2
  int rd_rcvd = 0;
  bool saw_skid_rotate = false;
  bool saw_st_wr_all = false;
  for (int cyc = 0; cyc < 60; ++cyc) {
    dut.cpu_req_valid  = 0;
    dut.cpu_req_we     = 0;
    dut.mem_req_ready  = 1;
    dut.mem_resp_valid = 0;

    if (phase == 0) {
      dut.cpu_req_valid = 1; dut.cpu_req_we = 1; dut.cpu_req_addr = kPaB1M0;
      dut.cpu_req_wdata = 0x1111ULL; dut.cpu_req_wmask = 0xFFu; dut.cpu_req_id_i = 4;
    } else if (phase == 2) {
      dut.cpu_req_valid = 1; dut.cpu_req_we = 1; dut.cpu_req_addr = kPaB0M0;
      dut.cpu_req_wdata = 0x2222ULL; dut.cpu_req_wmask = 0xFFu; dut.cpu_req_id_i = 5;
    } else if (phase == 3) {
      dut.cpu_req_valid = 1; dut.cpu_req_we = 1; dut.cpu_req_addr = kPaB0M1;
      dut.cpu_req_wdata = 0x3333ULL; dut.cpu_req_wmask = 0xFFu; dut.cpu_req_id_i = 6;
    } else if (phase == 5) {
      // Cycle K-1: return B1M0 + issue B0A store-hit
      dut.mem_resp_valid = 1; WriteWideLine(dut.mem_resp_rdata, ram[kPaB1M0]);
      dut.cpu_req_valid  = 1; dut.cpu_req_we = 1; dut.cpu_req_addr = kPaB0A;
      dut.cpu_req_wdata  = 0x4444ULL; dut.cpu_req_wmask = 0xFFu; dut.cpu_req_id_i = 7;
    } else if (phase == 6) {
      // Cycle K: return B0M0 (CPU idle)
      dut.mem_resp_valid = 1; WriteWideLine(dut.mem_resp_rdata, ram[kPaB0M0]);
    } else if (phase == 7) {
      // Cycle K+1: return B0M1 + issue B1A store-hit
      dut.mem_resp_valid = 1; WriteWideLine(dut.mem_resp_rdata, ram[kPaB0M1]);
      dut.cpu_req_valid  = 1; dut.cpu_req_we = 1; dut.cpu_req_addr = kPaB1A;
      dut.cpu_req_wdata  = 0x5555ULL; dut.cpu_req_wmask = 0xFFu; dut.cpu_req_id_i = 8;
    }
    dut.eval();

    if (phase >= 7 && dut.o_st_wr_valid && ((dut.o_st_wr_pa & ~63ULL) == kPaB1M0) && !dut.o_st_wr_all) {
      saw_skid_rotate = true;
    }
    if (dut.o_st_wr_valid && dut.o_st_wr_all) {
      saw_st_wr_all = true;
    }

    bool req_acc = (dut.cpu_req_valid && dut.cpu_req_ready);
    bool m_acc   = (dut.mem_req_valid && dut.mem_req_ready && !dut.mem_req_we);
    tick();

    if (m_acc) ++rd_rcvd;
    if (phase == 0 && req_acc) phase = 1;
    else if (phase == 1 && rd_rcvd == 1) phase = 2;
    else if (phase == 2 && req_acc) phase = 3;
    else if (phase == 3 && req_acc) phase = 4;
    else if (phase == 4 && rd_rcvd == 3) phase = 5;
    else if (phase == 5 && req_acc) phase = 6;
    else if (phase == 6) phase = 7;
    else if (phase == 7 && req_acc) phase = 8;
    else if (phase >= 8) {
      ++phase;
      if (phase > 12) break;
    }
  }

  if (!saw_skid_rotate || !saw_st_wr_all) {
    std::fprintf(stderr, "FAIL [P0-5b]: rotate=%d st_wr_all=%d (phase=%d rd_rcvd=%d)!\n",
                 saw_skid_rotate, saw_st_wr_all, phase, rd_rcvd);
    return false;
  }

  std::printf("[PASS 2/7] P0-5 (`mosaic_cache` DUAL_BANK_EN=1): simultaneous Bank 0 + Bank 1 dirty-write "
              "preserved BOTH PAs (0x%llx -> 0x%llx), back-to-back 3-way collision asserted o_st_wr_all=1\n",
              static_cast<unsigned long long>(emitted_2a[0].first),
              static_cast<unsigned long long>(emitted_2a[1].first));
  return true;
}

// ============================================================================
// TEST 3: P0-6 (`Vmosaic_cache_leg`, DUAL_BANK_EN=0) -- Legacy Snoop Promotion
// ============================================================================
bool Test3_P06_LegacySnoopDropAndScan() {
  std::printf("--- [3/7] P0-6 (`mosaic_cache` DUAL_BANK_EN=0): snoop_all_i & colliding snoop -> ST_FLUSH_SCAN ---\n");
  Vmosaic_cache_leg dut;
  std::map<uint64_t, Line64> ram;

  auto zero_inputs = [&]() {
    dut.clk              = 0;
    dut.rst              = 1;
    dut.cpu_req_valid    = 0;
    dut.cpu_req_we       = 0;
    dut.cpu_req_addr     = 0;
    dut.cpu_req_wdata    = 0;
    dut.cpu_req_wmask    = 0;
    dut.cpu_req_id_i     = 0;
    dut.cpu_req_epoch_i  = 0;
    dut.mem_req_ready    = 1;
    dut.mem_resp_valid   = 0;
    dut.mem_resp_fault   = 0;
    Line64 z{};
    WriteWideLine(dut.mem_resp_rdata, z);
    dut.inv_valid        = 0;
    dut.inv_addr         = 0;
    dut.cbo_valid        = 0;
    dut.cbo_op           = 0;
    dut.cbo_addr         = 0;
    dut.flush_valid      = 0;
    dut.dbg_index        = 0;
    dut.dbg_way          = 0;
    dut.nb_pipe_en_i     = 0;
    dut.cpu_req2_valid   = 0;
    dut.cpu_req2_addr    = 0;
    dut.cpu_req2_id_i    = 0;
    dut.cpu_req2_epoch_i = 0;
    dut.snoop_valid_i    = 0;
    dut.snoop_addr_i     = 0;
    dut.snoop_all_i      = 0;
  };

  auto tick = [&]() {
    dut.clk = 0; dut.eval();
    dut.clk = 1; dut.eval();
    dut.clk = 0; dut.eval();
  };

  auto reset_dut = [&]() {
    ram.clear();
    zero_inputs();
    for (int i = 0; i < 4; ++i) tick();
    dut.rst = 0;
    dut.eval();
  };

  auto any_valid = [&]() -> bool {
    for (int s = 0; s < 8; ++s) {
      for (int w = 0; w < 2; ++w) {
        dut.dbg_index = static_cast<uint8_t>(s);
        dut.dbg_way   = static_cast<uint8_t>(w);
        dut.eval();
        if (dut.dbg_valid) return true;
      }
    }
    return false;
  };

  auto do_cpu = [&](bool we, uint64_t addr, uint64_t wdata, uint8_t wmask,
                    uint64_t* rdata_out = nullptr) -> bool {
    bool sent = false;
    bool rd_pend = false;
    uint64_t rd_pa = 0;
    for (int cyc = 0; cyc < 80; ++cyc) {
      dut.cpu_req_valid  = sent ? 0 : 1;
      dut.cpu_req_we     = we ? 1 : 0;
      dut.cpu_req_addr   = addr;
      dut.cpu_req_wdata  = wdata;
      dut.cpu_req_wmask  = wmask;
      dut.cpu_req_id_i   = 1;
      dut.mem_req_ready  = 1;
      dut.mem_resp_valid = rd_pend ? 1 : 0;
      if (rd_pend) WriteWideLine(dut.mem_resp_rdata, ram[rd_pa]);
      dut.eval();

      bool req_acc = (!sent && dut.cpu_req_valid && dut.cpu_req_ready);
      bool m_acc   = (dut.mem_req_valid && dut.mem_req_ready);
      bool m_we    = dut.mem_req_we != 0;
      uint64_t m_a = dut.mem_req_addr & ~63ULL;
      Line64 m_wd  = ReadWideLine(dut.mem_req_wdata);
      bool got_rsp = dut.cpu_resp_valid != 0;
      uint64_t got_r = dut.cpu_resp_rdata;
      tick();
      if (req_acc) sent = true;
      rd_pend = false;
      if (m_acc) {
        if (m_we) ram[m_a] = m_wd;
        else { rd_pend = true; rd_pa = m_a; }
      }
      if (got_rsp) {
        if (rdata_out) *rdata_out = got_r;
        dut.cpu_req_valid  = 0;
        dut.mem_resp_valid = 0;
        dut.eval();
        return true;
      }
    }
    return false;
  };

  // --- Subtest 3A: snoop_all_i flushes dirty line A & invalidates clean line B, 0 spurious flush_done ---
  reset_dut();
  constexpr uint64_t kLineA = 0x80000000ULL;
  constexpr uint64_t kLineB = 0x80000040ULL;
  ram[kLineA] = Line64{{0x0001ULL}};
  ram[kLineB] = Line64{{0xBEEF444455556666ULL}};
  if (!do_cpu(true, kLineA, 0xCAFE111122223333ULL, 0xFFu) ||
      !do_cpu(false, kLineB, 0, 0)) {
    std::fprintf(stderr, "FAIL [P0-6a]: failed to populate lines A/B\n");
    return false;
  }

  int spurious_flush_done = 0;
  int wb_seen = 0;
  dut.snoop_all_i = 1;
  dut.eval();
  if (dut.flush_done) ++spurious_flush_done;
  tick();
  dut.snoop_all_i = 0;

  for (int cyc = 0; cyc < 80; ++cyc) {
    dut.mem_req_ready = 1;
    dut.eval();
    if (dut.flush_done) ++spurious_flush_done;
    if (dut.mem_req_valid && dut.mem_req_we) {
      ram[dut.mem_req_addr & ~63ULL] = ReadWideLine(dut.mem_req_wdata);
      ++wb_seen;
    }
    tick();
  }

  if (spurious_flush_done != 0 || wb_seen < 1 || any_valid() ||
      ram[kLineA].w[0] != 0xCAFE111122223333ULL) {
    std::fprintf(stderr, "FAIL [P0-6a]: spurious_flush_done=%d wb=%d any_valid=%d ramA=0x%016llx\n",
                 spurious_flush_done, wb_seen, any_valid(),
                 static_cast<unsigned long long>(ram[kLineA].w[0]));
    return false;
  }
  ram[kLineB].w[0] = 0x9999AAAABBBBCCCCULL;
  uint64_t fresh_b = 0;
  if (!do_cpu(false, kLineB, 0, 0, &fresh_b) || fresh_b != 0x9999AAAABBBBCCCCULL) {
    std::fprintf(stderr, "FAIL [P0-6a]: reload B returned stale 0x%016llx\n",
                 static_cast<unsigned long long>(fresh_b));
    return false;
  }

  // --- Subtest 3B: Simultaneous inv_valid (Line C dirty) + snoop_valid_i (Line D clean) ---
  reset_dut();
  constexpr uint64_t kLineC = 0x80000080ULL;
  constexpr uint64_t kLineD = 0x800000C0ULL;
  ram[kLineC] = Line64{{0x0002ULL}};
  ram[kLineD] = Line64{{0x0FEDCBA987654321ULL}};
  if (!do_cpu(true, kLineC, 0x123456789ABCDEF0ULL, 0xFFu) ||
      !do_cpu(false, kLineD, 0, 0)) {
    std::fprintf(stderr, "FAIL [P0-6b]: failed to populate lines C/D\n");
    return false;
  }

  spurious_flush_done = 0;
  wb_seen = 0;
  dut.inv_valid     = 1;
  dut.inv_addr      = kLineC;
  dut.snoop_valid_i = 1;
  dut.snoop_addr_i  = kLineD;
  dut.eval();
  if (dut.flush_done) ++spurious_flush_done;
  tick();
  dut.inv_valid     = 0;
  dut.snoop_valid_i = 0;

  for (int cyc = 0; cyc < 80; ++cyc) {
    dut.mem_req_ready = 1;
    dut.eval();
    if (dut.flush_done) ++spurious_flush_done;
    if (dut.mem_req_valid && dut.mem_req_we) {
      ram[dut.mem_req_addr & ~63ULL] = ReadWideLine(dut.mem_req_wdata);
      ++wb_seen;
    }
    tick();
  }
  if (spurious_flush_done != 0 || wb_seen < 1 || any_valid() ||
      ram[kLineC].w[0] != 0x123456789ABCDEF0ULL) {
    std::fprintf(stderr, "FAIL [P0-6b]: spurious=%d wb=%d any_valid=%d ramC=0x%016llx\n",
                 spurious_flush_done, wb_seen, any_valid(),
                 static_cast<unsigned long long>(ram[kLineC].w[0]));
    return false;
  }
  ram[kLineD].w[0] = 0x55AA55AA11223344ULL;
  uint64_t fresh_d = 0;
  if (!do_cpu(false, kLineD, 0, 0, &fresh_d) || fresh_d != 0x55AA55AA11223344ULL) {
    std::fprintf(stderr, "FAIL [P0-6b]: reload D returned stale 0x%016llx\n",
                 static_cast<unsigned long long>(fresh_d));
    return false;
  }

  // --- Subtest 3C: snoop_valid_i arriving while inv_pending_q == 1 during in-flight refill ---
  reset_dut();
  constexpr uint64_t kLineE = 0x80000100ULL;
  constexpr uint64_t kLineF = 0x80000140ULL;
  ram[kLineE] = Line64{{0x777788889999AAAAULL}};
  ram[kLineF] = Line64{{0x1111222233334444ULL}};
  if (!do_cpu(false, kLineE, 0, 0)) {
    std::fprintf(stderr, "FAIL [P0-6c]: populate line E failed\n");
    return false;
  }

  // Start load miss on kLineF, hold refill response for 3 cycles; inject inv_valid(kLineA) on
  // cycle 1 (sets inv_pending_q=1), then inject snoop_valid_i(kLineE) on cycle 2 (collides with
  // inv_pending_q=1 -> sets snoop_all_pend_q=1!).
  bool f_sent = false;
  int  stall_cnt = 0;
  bool f_rd_seen = false;
  bool f_rsp_sent = false;
  spurious_flush_done = 0;
  for (int cyc = 0; cyc < 100; ++cyc) {
    dut.cpu_req_valid  = f_sent ? 0 : 1;
    dut.cpu_req_we     = 0;
    dut.cpu_req_addr   = kLineF;
    dut.mem_req_ready  = 1;
    dut.mem_resp_valid = 0;
    dut.inv_valid      = 0;
    dut.snoop_valid_i  = 0;

    if (f_rd_seen && !f_rsp_sent) {
      ++stall_cnt;
      if (stall_cnt == 1) {
        dut.inv_valid = 1;
        dut.inv_addr  = kLineA;
      } else if (stall_cnt == 2) {
        dut.snoop_valid_i = 1;
        dut.snoop_addr_i  = kLineE;
      } else if (stall_cnt == 3) {
        dut.mem_resp_valid = 1;
        WriteWideLine(dut.mem_resp_rdata, ram[kLineF]);
        f_rsp_sent = true;
      }
    }
    dut.eval();
    if (dut.flush_done) ++spurious_flush_done;
    bool req_acc = (!f_sent && dut.cpu_req_valid && dut.cpu_req_ready);
    bool m_rd    = (dut.mem_req_valid && dut.mem_req_ready && !dut.mem_req_we);
    tick();
    if (req_acc) f_sent = true;
    if (m_rd)    f_rd_seen = true;
  }
  // kLineE MUST be invalidated (snoop_valid_i colliding with inv_pending_q promoted to
  // ST_FLUSH_SCAN!), while unrelated in-flight load miss kLineF completes without deadlock.
  bool line_e_valid = false;
  for (int w = 0; w < 2; ++w) {
    dut.dbg_index = static_cast<uint8_t>((kLineE >> 6) & 7ULL);
    dut.dbg_way   = static_cast<uint8_t>(w);
    dut.eval();
    if (dut.dbg_valid) line_e_valid = true;
  }
  ram[kLineE].w[0] = 0xCAFE999988887777ULL;
  uint64_t fresh_e = 0;
  if (spurious_flush_done != 0 || line_e_valid ||
      !do_cpu(false, kLineE, 0, 0, &fresh_e) || fresh_e != 0xCAFE999988887777ULL) {
    std::fprintf(stderr, "FAIL [P0-6c]: inv_pending_q+snoop collision failed! "
                 "spurious=%d line_e_valid=%d fresh_e=0x%016llx\n",
                 spurious_flush_done, line_e_valid, static_cast<unsigned long long>(fresh_e));
    return false;
  }

  std::printf("[PASS 3/7] P0-6 (`mosaic_cache` DUAL_BANK_EN=0): snoop_all_i, simultaneous inv+snoop, "
              "and inv_pending_q+snoop collision ALL promoted to ST_FLUSH_SCAN (0 spurious flush_done, "
              "dirty WBs intact, 0 stale valid lines)\n");
  return true;
}

// ============================================================================
// TEST 4: P2-2 + P0-18 cache-path (`Vmosaic_l1_cache_path`)
// ============================================================================
bool Test4_P22_CachePathPort1PbmtGuard() {
  std::printf("--- [4/7] P2-2 & P0-18 (`mosaic_l1_cache_path`): Port-1 PBMT gate & Port-0 mem_req_pbmt_o ---\n");
  Vmosaic_l1_cache_path dut;

  auto zero_inputs = [&]() {
    dut.clk                   = 0;
    dut.rst                   = 1;
    dut.en_i                  = 1;
    dut.cpu_req_pbmt_i        = 0;
    dut.flush_i               = 0;
    dut.inv_valid_i           = 0;
    dut.inv_pa_i              = 0;
    dut.cpu_req_valid_i       = 0;
    PackMemReq(dut.cpu_req_i, false, 0, 3, 0, 0);
    dut.cpu_req_id_i          = 0;
    dut.cpu_req_epoch_i       = 0;
    dut.cpu_rsp_ready_i       = 1;
    dut.mem_req_ready_i       = 1;
    dut.mem_rsp_valid_i       = 0;
    PackMemRsp(dut.mem_rsp_i, 0, false);
    dut.mem_rsp_id_i          = 0;
    dut.mem_rsp_epoch_i       = 0;
    dut.mem_rsp_len_i         = 0;
    dut.loc_llb_en_i          = 0;
    dut.loc_pf_en_i           = 0;
    dut.loc_pf_conf_thresh_i  = 0;
    dut.loc_vpn_i             = 0;
    dut.loc_asid_i            = 0;
    dut.loc_pc_i              = 0;
    dut.loc_inv_store_valid_i = 0;
    dut.loc_inv_store_pa_i    = 0;
    dut.loc_inv_snoop_valid_i = 0;
    dut.loc_inv_snoop_pa_i    = 0;
    dut.loc_inv_snoop_all_i   = 0;
    dut.loc_fence_valid_i     = 0;
    dut.loc_fence_kind_i      = 0;
    dut.loc_fence_vpn_i       = 0;
    dut.loc_fence_has_vpn_i   = 0;
    dut.loc_fence_asid_i      = 0;
    dut.loc_fence_has_asid_i  = 0;
    dut.loc_ctx_flush_valid_i = 0;
    dut.dbg_index_i           = 0;
    dut.cpu_req2_valid_i      = 0;
    PackMemReq(dut.cpu_req2_i, false, 0, 3, 0, 0);
    dut.cpu_req2_id_i         = 0;
    dut.cpu_req2_epoch_i      = 0;
    dut.cpu_req2_pbmt_i       = 0;
    dut.cpu_rsp2_ready_i      = 1;
    dut.coh_cmo_ready_i       = 1;
  };

  auto tick = [&]() {
    dut.clk = 0; dut.eval();
    dut.clk = 1; dut.eval();
    dut.clk = 0; dut.eval();
  };

  zero_inputs();
  for (int i = 0; i < 4; ++i) tick();
  dut.rst = 0;
  dut.eval();

  constexpr uint64_t kRamPa0 = 0x80000000ULL; // Cacheable PMA RAM
  constexpr uint64_t kRamPa1 = 0x80000040ULL;

  // 4A: Port-1 load with PBMT=1 (NC) MUST be refused (cpu_req2_ready_o == 0)!
  dut.cpu_req2_valid_i = 1;
  PackMemReq(dut.cpu_req2_i, false, kRamPa0, 3, 0, 0);
  dut.cpu_req2_id_i    = 1;
  dut.cpu_req2_pbmt_i  = 1; // NC
  dut.eval();
  if (dut.cpu_req2_ready_o != 0) {
    std::fprintf(stderr, "FAIL [P2-2]: Port-1 accepted PBMT=1 (NC) load on cacheable PA!\n");
    return false;
  }

  // 4B: Port-1 load with PBMT=2 (IO) MUST be refused (cpu_req2_ready_o == 0)!
  dut.cpu_req2_pbmt_i = 2; // IO
  dut.eval();
  if (dut.cpu_req2_ready_o != 0) {
    std::fprintf(stderr, "FAIL [P2-2]: Port-1 accepted PBMT=2 (IO) load on cacheable PA!\n");
    return false;
  }

  // 4C: Port-1 load with PBMT=0 (PMA) MUST be accepted, refill with mem_req_pbmt_o==0, return data!
  dut.cpu_req2_pbmt_i = 0;
  dut.eval();
  if (dut.cpu_req2_ready_o != 1) {
    std::fprintf(stderr, "FAIL [P2-2]: Port-1 did NOT accept PBMT=0 (PMA) load!\n");
    return false;
  }
  bool p1_sent = false;
  bool p1_rsp  = false;
  uint64_t p1_rdata = 0;
  struct BeatPend { uint64_t addr; uint8_t id; };
  std::deque<BeatPend> mq;
  for (int cyc = 0; cyc < 60; ++cyc) {
    dut.cpu_req2_valid_i = p1_sent ? 0 : 1;
    dut.mem_req_ready_i  = 1;
    bool offer_rsp = !mq.empty();
    dut.mem_rsp_valid_i  = offer_rsp ? 1 : 0;
    PackMemRsp(dut.mem_rsp_i,
               (offer_rsp && mq.front().addr == kRamPa0) ? 0x1122334455667788ULL : 0ULL,
               false);
    dut.mem_rsp_id_i = offer_rsp ? mq.front().id : 0;
    dut.eval();
    if (dut.mem_req_valid_o && dut.mem_req_pbmt_o != 0) {
      std::fprintf(stderr, "FAIL [P2-2]: PMA refill drove non-zero mem_req_pbmt_o=%u!\n",
                   dut.mem_req_pbmt_o);
      return false;
    }
    bool acc   = (!p1_sent && dut.cpu_req2_valid_i && dut.cpu_req2_ready_o);
    bool m_a   = (dut.mem_req_valid_o && dut.mem_req_ready_i);
    uint64_t m_addr = UnpackBits64(dut.mem_req_o.data(), 82, 64);
    uint8_t  m_id   = dut.mem_req_id_o;
    bool rsp_pop = (offer_rsp && dut.mem_rsp_ready_o);
    bool got1  = (dut.cpu_rsp_valid_o != 0 && dut.cpu_rsp_id_o == 1);
    bool got2  = (dut.cpu_rsp2_valid_o != 0 && dut.cpu_rsp2_id_o == 1);
    uint64_t got_d = got1 ? UnpackMemRspRdata(dut.cpu_rsp_o) : UnpackMemRspRdata(dut.cpu_rsp2_o);
    tick();
    if (acc) p1_sent = true;
    if (rsp_pop) mq.pop_front();
    if (m_a) mq.push_back({m_addr, m_id});
    if (got1 || got2) { p1_rsp = true; p1_rdata = got_d; break; }
  }
  dut.cpu_req2_valid_i = 0;
  dut.mem_rsp_valid_i  = 0;
  dut.eval();
  if (!p1_rsp || p1_rdata != 0x1122334455667788ULL) {
    std::fprintf(stderr, "FAIL [P2-2]: Port-1 PMA load failed! rsp=%d rdata=0x%016llx\n",
                 p1_rsp, static_cast<unsigned long long>(p1_rdata));
    return false;
  }

  // 4D: Port-0 bypass with PBMT=1 (NC) and PBMT=2 (IO) MUST export exact mem_req_pbmt_o!
  auto check_p0_bypass_pbmt = [&](uint8_t pbmt, uint64_t pa, uint64_t val) -> bool {
    bool sent = false;
    bool saw_mem_pbmt = false;
    bool got_rsp = false;
    uint64_t got_d = 0;
    bool m_pend = false;
    uint8_t m_id = 0;
    for (int cyc = 0; cyc < 30; ++cyc) {
      dut.cpu_req_valid_i = sent ? 0 : 1;
      PackMemReq(dut.cpu_req_i, false, pa, 3, 0, 0);
      dut.cpu_req_pbmt_i  = pbmt;
      dut.cpu_req_id_i    = 2;
      dut.mem_req_ready_i = 1;
      dut.mem_rsp_valid_i = m_pend ? 1 : 0;
      PackMemRsp(dut.mem_rsp_i, val, false);
      dut.mem_rsp_id_i    = m_id;
      dut.eval();
      if (dut.mem_req_valid_o && dut.mem_req_ready_i) {
        if (dut.mem_req_pbmt_o != pbmt) {
          std::fprintf(stderr, "FAIL [P0-18 path]: expected mem_req_pbmt_o=%u, got %u\n",
                       pbmt, dut.mem_req_pbmt_o);
          return false;
        }
        saw_mem_pbmt = true;
      }
      bool acc = (!sent && dut.cpu_req_valid_i && dut.cpu_req_ready_o);
      bool m_a = (dut.mem_req_valid_o && dut.mem_req_ready_i);
      uint8_t nxt_id = dut.mem_req_id_o;
      bool gr = dut.cpu_rsp_valid_o != 0;
      uint64_t gd = UnpackMemRspRdata(dut.cpu_rsp_o);
      tick();
      if (acc) sent = true;
      m_pend = m_a;
      m_id   = nxt_id;
      if (gr) { got_rsp = true; got_d = gd; break; }
    }
    dut.cpu_req_valid_i = 0;
    dut.mem_rsp_valid_i = 0;
    dut.eval();
    return saw_mem_pbmt && got_rsp && (got_d == val);
  };

  if (!check_p0_bypass_pbmt(1, kRamPa1, 0xAABBCCDD11223344ULL) ||
      !check_p0_bypass_pbmt(2, kRamPa1 + 8, 0x5566778899AABBCCULL)) {
    return false;
  }

  std::printf("[PASS 4/7] P2-2 & P0-18 (`mosaic_l1_cache_path`): Port-1 blocked PBMT=NC/IO (ready=0), "
              "accepted PBMT=PMA (0x%016llx), Port-0 bypass exported exact mem_req_pbmt_o={1,2}\n",
              static_cast<unsigned long long>(p1_rdata));
  return true;
}

// ============================================================================
// RV64 Assembler + Sparse AXI4 RAM Harness for `Vw4_chimera_mpu_axi4_top`
// ============================================================================
constexpr uint64_t kProgM   = 0x80000000ULL;
constexpr uint64_t kTrapM   = 0x80004000ULL;
constexpr uint64_t kToHost  = 0x80005000ULL;
constexpr uint64_t kResBase = 0x80005800ULL;

constexpr uint32_t CSR_SSP      = 0x011;
constexpr uint32_t CSR_SATP     = 0x180;
constexpr uint32_t CSR_MSTATUS  = 0x300;
constexpr uint32_t CSR_MEDELEG  = 0x302;
constexpr uint32_t CSR_MTVEC    = 0x305;
constexpr uint32_t CSR_MENVCFG  = 0x30A;
constexpr uint32_t CSR_MEPC     = 0x341;
constexpr uint32_t CSR_MCAUSE   = 0x342;
constexpr uint32_t CSR_PMPCFG0  = 0x3A0;
constexpr uint32_t CSR_PMPADDR0 = 0x3B0;

constexpr uint64_t PTE_V       = 1ULL << 0;
constexpr uint64_t PTE_R       = 1ULL << 1;
constexpr uint64_t PTE_W       = 1ULL << 2;
constexpr uint64_t PTE_X       = 1ULL << 3;
constexpr uint64_t PTE_A       = 1ULL << 6;
constexpr uint64_t PTE_D       = 1ULL << 7;
constexpr uint64_t PTE_PBMT_NC = 1ULL << 61;
constexpr uint64_t PTE_PBMT_IO = 2ULL << 61;

constexpr uint64_t MakePte(uint64_t pa, uint64_t flags) {
  return (((pa >> 12) & 0xFFFFFFFFFFFULL) << 10) | flags;
}

constexpr uint32_t EncR(uint32_t f7, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
constexpr uint32_t EncI(int32_t imm, uint32_t rs1, uint32_t f3, uint32_t rd, uint32_t op) {
  return (static_cast<uint32_t>(imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
constexpr uint32_t EncS(int32_t imm, uint32_t rs2, uint32_t rs1, uint32_t f3, uint32_t op) {
  const uint32_t u = static_cast<uint32_t>(imm) & 0xFFFu;
  return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1Fu) << 7) | op;
}
constexpr uint32_t EncB(int32_t off, uint32_t rs2, uint32_t rs1, uint32_t f3) {
  const uint32_t u = static_cast<uint32_t>(off);
  return (((u >> 12) & 1u) << 31) | (((u >> 5) & 0x3Fu) << 25) | (rs2 << 20) |
         (rs1 << 15) | (f3 << 12) | (((u >> 1) & 0xFu) << 8) | (((u >> 11) & 1u) << 7) | 0x63u;
}
constexpr uint32_t EncU(uint32_t imm20, uint32_t rd, uint32_t op) {
  return ((imm20 & 0xFFFFFu) << 12) | (rd << 7) | op;
}
constexpr uint32_t EncJ(int32_t off, uint32_t rd) {
  const uint32_t u = static_cast<uint32_t>(off);
  return (((u >> 20) & 1u) << 31) | (((u >> 1) & 0x3FFu) << 21) | (((u >> 11) & 1u) << 20) |
         (((u >> 12) & 0xFFu) << 12) | (rd << 7) | 0x6Fu;
}

constexpr uint32_t Or(uint32_t rd, uint32_t rs1, uint32_t rs2)   { return EncR(0x00, rs2, rs1, 6, rd, 0x33); }
constexpr uint32_t Addi(uint32_t rd, uint32_t rs1, int32_t imm)  { return EncI(imm, rs1, 0, rd, 0x13); }
constexpr uint32_t Slli(uint32_t rd, uint32_t rs1, uint32_t sh)  { return EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 1, rd, 0x13); }
constexpr uint32_t Srli(uint32_t rd, uint32_t rs1, uint32_t sh)  { return EncI(static_cast<int32_t>(sh & 0x3Fu), rs1, 5, rd, 0x13); }
constexpr uint32_t Lui(uint32_t rd, uint32_t imm20)              { return EncU(imm20, rd, 0x37); }
constexpr uint32_t Ld(uint32_t rd, uint32_t rs1, int32_t imm)    { return EncI(imm, rs1, 3, rd, 0x03); }
constexpr uint32_t Sd(uint32_t rs2, uint32_t rs1, int32_t imm)   { return EncS(imm, rs2, rs1, 3, 0x23); }
constexpr uint32_t Beq(uint32_t rs1, uint32_t rs2, int32_t off)  { return EncB(off, rs2, rs1, 0); }
constexpr uint32_t Jal(uint32_t rd, int32_t off)                 { return EncJ(off, rd); }
constexpr uint32_t Csrrw(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 1, rd, 0x73); }
constexpr uint32_t Csrrs(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 2, rd, 0x73); }
constexpr uint32_t Csrrc(uint32_t rd, uint32_t csr, uint32_t rs1){ return EncI(static_cast<int32_t>(csr), rs1, 3, rd, 0x73); }
constexpr uint32_t SfenceVma(uint32_t rs1 = 0, uint32_t rs2 = 0) { return EncR(0x09, rs2, rs1, 0, 0, 0x73); }
constexpr uint32_t Sspush(uint32_t rs2)                          { return EncR(0x67, rs2, 0, 4, 0, 0x73); }
constexpr uint32_t Ecall()                                       { return 0x00000073u; }
constexpr uint32_t Mret()                                        { return 0x30200073u; }
constexpr uint32_t Fence()                                       { return 0x0FF0000Fu; }
constexpr uint32_t FenceI()                                      { return 0x0000100Fu; }
constexpr uint32_t CboInval(uint32_t rs1)                        { return EncI(0x000, rs1, 2, 0, 0x0F); }
constexpr uint32_t CboClean(uint32_t rs1)                        { return EncI(0x001, rs1, 2, 0, 0x0F); }
constexpr uint32_t CboFlush(uint32_t rs1)                        { return EncI(0x002, rs1, 2, 0, 0x0F); }
constexpr uint32_t CboZero(uint32_t rs1)                         { return EncI(0x004, rs1, 2, 0, 0x0F); }
constexpr uint32_t Nop()                                         { return Addi(0, 0, 0); }

class SparseAxiRam {
 public:
  void Write64(uint64_t addr, uint64_t val, uint8_t strb = 0xFFu) {
    const uint64_t base = addr & ~7ULL;
    uint64_t cur = Peek64(base);
    for (int b = 0; b < 8; ++b) {
      if ((strb >> b) & 1u) {
        const uint64_t m = 0xFFULL << (b * 8);
        cur = (cur & ~m) | (val & m);
      }
    }
    mem_[base] = cur;
    if (base == kToHost && (strb & 1u) && (val != 0)) tohost_ = val;
  }

  void Write32(uint64_t addr, uint32_t val) {
    const uint64_t shift = (addr & 4ULL) ? 32ULL : 0ULL;
    const uint8_t  strb  = (addr & 4ULL) ? 0xF0u : 0x0Fu;
    Write64(addr & ~7ULL, static_cast<uint64_t>(val) << shift, strb);
  }

  uint64_t Peek64(uint64_t addr) const {
    auto it = mem_.find(addr & ~7ULL);
    return (it == mem_.end()) ? 0ULL : it->second;
  }

  uint64_t tohost() const { return tohost_; }

 private:
  std::unordered_map<uint64_t, uint64_t> mem_;
  uint64_t tohost_ = 0;
};

struct RvAsm {
  SparseAxiRam* ram;
  uint64_t pc;

  void W(uint32_t insn) {
    ram->Write32(pc, insn);
    pc += 4;
  }

  void Li32(uint32_t rd, uint32_t v) {
    const uint32_t hi = (v + 0x800u) >> 12;
    const int32_t  lo = static_cast<int32_t>(v & 0xFFFu) - ((v & 0x800u) ? 0x1000 : 0);
    W(Lui(rd, hi & 0xFFFFFu));
    W(Addi(rd, rd, lo));
    W(Slli(rd, rd, 32));
    W(Srli(rd, rd, 32));
  }

  void Li(uint32_t rd, uint64_t v) {
    if (v <= 0xFFFFFFFFULL) {
      Li32(rd, static_cast<uint32_t>(v));
      return;
    }
    Li32(rd, static_cast<uint32_t>(v >> 32));
    W(Slli(rd, rd, 32));
    Li32(31, static_cast<uint32_t>(v & 0xFFFFFFFFULL));
    W(Or(rd, rd, 31));
  }

  void EmitPmpAllowAll() {
    Li(10, 0x003FFFFFFFFFFFFFULL);
    W(Csrrw(0, CSR_PMPADDR0, 10));
    Li32(10, 0x1Fu);
    W(Csrrw(0, CSR_PMPCFG0, 10));
  }

  void EmitEnterS(uint64_t s_entry, uint64_t ret_m_pc) {
    Li(27, ret_m_pc);
    Li(10, s_entry);
    W(Csrrw(0, CSR_MEPC, 10));
    Li(10, (3ULL << 11) | (1ULL << 39));
    W(Csrrc(0, CSR_MSTATUS, 10));
    Li32(10, 0x0800);
    W(Csrrs(0, CSR_MSTATUS, 10));
    W(Mret());
  }

  void ExitToHost(uint32_t code = 1) {
    W(Fence());
    Li(5, kResBase);
    W(CboFlush(5));
    W(Addi(5, 5, 64));
    W(CboFlush(5));
    W(Fence());
    Li(5, kToHost);
    Li32(6, code);
    W(Sd(6, 5, 0));
    W(CboFlush(5));
    W(Fence());
    W(Jal(0, 0));
  }
};

void EmitSimpleTrapHandler(SparseAxiRam* ram) {
  // Returns to M-mode at x27 on S-mode ecall (cause == 9); spins otherwise.
  RvAsm a{ram, kTrapM};
  a.W(Csrrs(29, CSR_MCAUSE, 0));
  a.W(Addi(30, 0, 9));
  const uint64_t br = a.pc; a.W(Nop());
  a.W(Jal(0, 0)); // Unexpected trap -> spin (caught by TB trap monitor!)
  const uint64_t lbl = a.pc;
  ram->Write32(br, Beq(29, 30, static_cast<int32_t>(lbl - br)));
  a.W(Csrrw(0, CSR_MEPC, 27));
  a.Li32(30, 0x1800);
  a.W(Csrrs(0, CSR_MSTATUS, 30)); // MPP = M
  a.W(Mret());
}

void MapSv48_4k(SparseAxiRam* ram, uint64_t l3_pa, uint64_t l2_pa, uint64_t l1_pa, uint64_t l0_pa,
                uint64_t va, uint64_t pa, uint64_t flags) {
  const uint64_t vpn3 = (va >> 39) & 0x1FFULL;
  const uint64_t vpn2 = (va >> 30) & 0x1FFULL;
  const uint64_t vpn1 = (va >> 21) & 0x1FFULL;
  const uint64_t vpn0 = (va >> 12) & 0x1FFULL;
  ram->Write64(l3_pa + vpn3 * 8ULL, MakePte(l2_pa, PTE_V));
  ram->Write64(l2_pa + vpn2 * 8ULL, MakePte(l1_pa, PTE_V));
  ram->Write64(l1_pa + vpn1 * 8ULL, MakePte(l0_pa, PTE_V));
  ram->Write64(l0_pa + vpn0 * 8ULL, MakePte(pa, flags));
}

struct AxiTxnRec {
  bool     is_write = false;
  uint64_t addr     = 0;
  uint8_t  len      = 0;
  uint8_t  cache    = 0;
  uint8_t  id       = 0;
  uint64_t cyc      = 0;
};

struct CmoRec {
  uint8_t  op         = 0;
  uint64_t pa         = 0;
  uint64_t ram_at_rise = 0;
  int      stall_cycs = 0;
  uint64_t cyc        = 0;
};

struct CohWrRec {
  uint64_t addr  = 0;
  uint8_t  bytes = 0;
  uint8_t  all   = 0;
  uint64_t cyc   = 0;
};

struct AxiSimOut {
  bool                  ok              = false;
  uint64_t              cycles          = 0;
  uint32_t              commits         = 0;
  uint32_t              unexpected_traps = 0;
  uint32_t              proto_errors    = 0;
  uint32_t              cmo_stab_errors = 0;
  std::vector<AxiTxnRec> axi_txns;
  std::vector<CmoRec>    cmo_txns;
  std::vector<CohWrRec>  coh_wrs;
};

AxiSimOut RunAxi4Top(SparseAxiRam* ram, int cmo_stall_cycles, uint64_t max_cycles = 80000) {
  auto dut = std::make_unique<Vw4_chimera_mpu_axi4_top>();
  AxiSimOut out;

  dut->clk_i              = 0;
  dut->rst_ni             = 0;
  dut->cache_en_i         = 1;
  dut->fab_dyn_i          = 1;
  dut->fab_sched_mode_i   = 0;
  dut->fe_bpu_en_i        = 1;
  dut->fe_fast_fetch_en_i = 1;
  dut->ztso_force_en_i    = 0;
  dut->snoop_inv_valid_i  = 0;
  dut->snoop_inv_all_i    = 0;
  dut->snoop_inv_pa_i     = 0;
  dut->irq_msip_i         = 0;
  dut->irq_mtip_i         = 0;
  dut->irq_meip_i         = 0;
  dut->irq_seip_i         = 0;
  dut->mtime_i            = 0;
  dut->pg16k_en_i         = 0;
  dut->entropy_seed_i     = 0xA501u;
  dut->chimera_cfg_valid_i  = 0;
  dut->chimera_cfg_op_i     = 0;
  dut->chimera_cfg_idx_i    = 0;
  dut->chimera_cfg_subword_i= 0;
  dut->chimera_cfg_data_i   = 0;
  dut->chimera_xcmd_valid_i = 0;
  dut->chimera_xcmd_op_i    = 0;
  dut->chimera_xcmd_arg_i   = 0;
  dut->coh_cmo_ready_i      = 1;
  dut->eval();

  struct AxiRdTxn {
    uint8_t  id    = 0;
    uint64_t addr  = 0;
    uint8_t  len   = 0;
    uint8_t  beat  = 0;
    uint8_t  lock  = 0;
    int      delay = 0;
  };
  std::deque<AxiRdTxn> rd_q;

  bool     aw_captured = false;
  bool     w_last_seen = false;
  uint8_t  wr_id       = 0;
  uint64_t wr_addr     = 0;
  uint8_t  wr_len      = 0;
  uint64_t wr_data_buf[8] = {0};
  uint8_t  wr_strb_buf[8] = {0};
  uint8_t  wr_w_cnt    = 0;
  bool     b_active    = false;
  int      b_delay     = 0;
  uint8_t  b_id        = 0;

  // CMO backpressure tracker
  bool     cmo_active   = false;
  int      cmo_rem      = 0;
  uint8_t  cmo_hold_op  = 0;
  uint64_t cmo_hold_pa  = 0;
  uint64_t cmo_rise_ram = 0;

  // AXI4 channel stability monitor
  bool     ar_prev_stall = false, aw_prev_stall = false, w_prev_stall = false;
  uint64_t ar_p_addr = 0, aw_p_addr = 0, w_p_data = 0;
  uint8_t  ar_p_len = 0, ar_p_cache = 0, aw_p_len = 0, aw_p_cache = 0, w_p_strb = 0, w_p_last = 0;

  uint64_t drain_after_tohost = 0;

  for (uint64_t cyc = 0; cyc < max_cycles; ++cyc) {
    const bool in_reset = (cyc < 6);
    dut->rst_ni  = in_reset ? 0 : 1;
    dut->mtime_i = 0x100000000ULL + cyc;

    dut->m_axi_arready_i = (!in_reset && (rd_q.size() < 4u)) ? 1 : 0;
    dut->m_axi_awready_i = (!in_reset && !aw_captured && !b_active) ? 1 : 0;
    dut->m_axi_wready_i  = (!in_reset && !w_last_seen && (wr_w_cnt < 8u) && !b_active) ? 1 : 0;

    if (!in_reset && !rd_q.empty() && (rd_q.front().delay == 0)) {
      const AxiRdTxn& r = rd_q.front();
      const uint64_t beat_addr = r.addr + static_cast<uint64_t>(r.beat) * 8ULL;
      dut->m_axi_rvalid_i = 1;
      dut->m_axi_rid_i    = r.id;
      dut->m_axi_rdata_i  = ram->Peek64(beat_addr);
      dut->m_axi_rresp_i  = r.lock ? 1 : 0;
      dut->m_axi_rlast_i  = (r.beat == r.len) ? 1 : 0;
    } else {
      dut->m_axi_rvalid_i = 0;
      dut->m_axi_rid_i    = 0;
      dut->m_axi_rdata_i  = 0;
      dut->m_axi_rresp_i  = 0;
      dut->m_axi_rlast_i  = 0;
    }

    dut->m_axi_bvalid_i = (!in_reset && b_active && (b_delay == 0)) ? 1 : 0;
    dut->m_axi_bid_i    = b_id;
    dut->m_axi_bresp_i  = 0;

    // Drive coh_cmo_ready_i: 0 while stalling, 1 once stall expires (or if cmo_stall_cycles == 0)
    dut->coh_cmo_ready_i = (cmo_stall_cycles == 0) ? 1 : ((cmo_active && cmo_rem == 0) ? 1 : 0);

    dut->eval();

    if (!in_reset) {
      // Check AXI stability
      if (ar_prev_stall && (!dut->m_axi_arvalid_o || dut->m_axi_araddr_o != ar_p_addr ||
                            dut->m_axi_arlen_o != ar_p_len || dut->m_axi_arcache_o != ar_p_cache)) {
        ++out.proto_errors;
      }
      if (aw_prev_stall && (!dut->m_axi_awvalid_o || dut->m_axi_awaddr_o != aw_p_addr ||
                            dut->m_axi_awlen_o != aw_p_len || dut->m_axi_awcache_o != aw_p_cache)) {
        ++out.proto_errors;
      }
      if (w_prev_stall && (!dut->m_axi_wvalid_o || dut->m_axi_wdata_o != w_p_data ||
                           dut->m_axi_wstrb_o != w_p_strb || dut->m_axi_wlast_o != w_p_last)) {
        ++out.proto_errors;
      }
      ar_prev_stall = (dut->m_axi_arvalid_o && !dut->m_axi_arready_i);
      ar_p_addr     = dut->m_axi_araddr_o;
      ar_p_len      = dut->m_axi_arlen_o;
      ar_p_cache    = dut->m_axi_arcache_o;
      aw_prev_stall = (dut->m_axi_awvalid_o && !dut->m_axi_awready_i);
      aw_p_addr     = dut->m_axi_awaddr_o;
      aw_p_len      = dut->m_axi_awlen_o;
      aw_p_cache    = dut->m_axi_awcache_o;
      w_prev_stall  = (dut->m_axi_wvalid_o && !dut->m_axi_wready_i);
      w_p_data      = dut->m_axi_wdata_o;
      w_p_strb      = dut->m_axi_wstrb_o;
      w_p_last      = dut->m_axi_wlast_o;

      // Monitor traps (cause == 9 is intentional S-mode ecall back to M-mode!)
      if (dut->trap_valid_o && dut->trap_cause_o != 9ULL) {
        ++out.unexpected_traps;
        std::fprintf(stderr, "UNEXPECTED TRAP at cyc=%llu cause=%llu tval=0x%llx epc=0x%llx\n",
                     static_cast<unsigned long long>(cyc),
                     static_cast<unsigned long long>(dut->trap_cause_o),
                     static_cast<unsigned long long>(dut->trap_tval_o),
                     static_cast<unsigned long long>(dut->trap_epc_o));
      }

      // Monitor coh_wr_valid_o (P2-4)
      if (dut->coh_wr_valid_o) {
        out.coh_wrs.push_back({dut->coh_wr_addr_o, dut->coh_wr_bytes_o, dut->coh_wr_all_o, cyc});
      }

      // Monitor coh_cmo_valid_o + backpressure stall (P0-17)
      if (cmo_stall_cycles == 0) {
        if (dut->coh_cmo_valid_o && dut->coh_cmo_ready_i) {
          out.cmo_txns.push_back({dut->coh_cmo_op_o, dut->coh_cmo_pa_o,
                                  ram->Peek64(dut->coh_cmo_pa_o), 0, cyc});
        }
      } else {
        if (!cmo_active) {
          if (dut->coh_cmo_valid_o) {
            cmo_active   = true;
            cmo_rem      = cmo_stall_cycles;
            cmo_hold_op  = dut->coh_cmo_op_o;
            cmo_hold_pa  = dut->coh_cmo_pa_o;
            cmo_rise_ram = ram->Peek64(dut->coh_cmo_pa_o);
          }
        } else {
          if (!dut->coh_cmo_valid_o || dut->coh_cmo_op_o != cmo_hold_op ||
              dut->coh_cmo_pa_o != cmo_hold_pa) {
            ++out.cmo_stab_errors;
          }
          if (cmo_rem == 0) {
            // Handshake happens on this rising edge!
            out.cmo_txns.push_back({cmo_hold_op, cmo_hold_pa, cmo_rise_ram, cmo_stall_cycles, cyc});
            cmo_active = false;
          } else {
            --cmo_rem;
          }
        }
      }

      // Advance AXI4 read channel
      if (!rd_q.empty()) {
        if (rd_q.front().delay > 0) {
          --rd_q.front().delay;
        } else if (dut->m_axi_rvalid_i && dut->m_axi_rready_o) {
          if (rd_q.front().beat == rd_q.front().len) rd_q.pop_front();
          else ++rd_q.front().beat;
        }
      }
      if (dut->m_axi_arvalid_o && dut->m_axi_arready_i) {
        out.axi_txns.push_back({false, dut->m_axi_araddr_o, dut->m_axi_arlen_o,
                                dut->m_axi_arcache_o, dut->m_axi_arid_o, cyc});
        rd_q.push_back({dut->m_axi_arid_o, dut->m_axi_araddr_o, dut->m_axi_arlen_o,
                        0, dut->m_axi_arlock_o, 1});
      }

      // Advance AXI4 write channel
      if (b_active) {
        if (b_delay > 0) --b_delay;
        else if (dut->m_axi_bvalid_i && dut->m_axi_bready_o) b_active = false;
      }
      if (!aw_captured && !b_active && dut->m_axi_awvalid_o && dut->m_axi_awready_i) {
        aw_captured = true;
        wr_id       = dut->m_axi_awid_o;
        wr_addr     = dut->m_axi_awaddr_o;
        wr_len      = dut->m_axi_awlen_o;
        out.axi_txns.push_back({true, dut->m_axi_awaddr_o, dut->m_axi_awlen_o,
                                dut->m_axi_awcache_o, dut->m_axi_awid_o, cyc});
      }
      if (!w_last_seen && !b_active && dut->m_axi_wvalid_o && dut->m_axi_wready_i) {
        wr_data_buf[wr_w_cnt] = dut->m_axi_wdata_o;
        wr_strb_buf[wr_w_cnt] = dut->m_axi_wstrb_o;
        ++wr_w_cnt;
        if (dut->m_axi_wlast_o) w_last_seen = true;
      }
      if (aw_captured && w_last_seen && !b_active) {
        for (uint8_t b = 0; b < wr_w_cnt; ++b) {
          ram->Write64(wr_addr + static_cast<uint64_t>(b) * 8ULL, wr_data_buf[b], wr_strb_buf[b]);
        }
        aw_captured = false;
        w_last_seen = false;
        wr_w_cnt    = 0;
        b_active    = true;
        b_delay     = 1;
        b_id        = wr_id;
      }
    }

    dut->clk_i = 1;
    dut->eval();
    dut->clk_i = 0;
    dut->eval();

    out.cycles  = cyc + 1;
    out.commits = dut->commit_ctr_o;

    if (ram->tohost() == 1ULL) {
      ++drain_after_tohost;
      if (drain_after_tohost >= 40) {
        out.ok = (out.unexpected_traps == 0 && out.proto_errors == 0 && out.cmo_stab_errors == 0);
        return out;
      }
    }
  }
  return out;
}

// ============================================================================
// TEST 5: P0-17 (`Vw4_chimera_mpu_axi4_top`) -- Zicbom External CMO Propagation
// ============================================================================
bool Test5_P017_ZicbomExternalCmoPropagation() {
  std::printf("--- [5/7] P0-17 (`w4_chimera_mpu_axi4_top`): Zicbom cbo.inval/clean/flush + 12c stall ---\n");
  SparseAxiRam ram;
  EmitSimpleTrapHandler(&ram);

  constexpr uint64_t kCmoInvalPa = 0x80020000ULL;
  constexpr uint64_t kCmoCleanPa = 0x80020040ULL;
  constexpr uint64_t kCmoFlushPa = 0x80020080ULL;
  constexpr uint64_t kCmoZeroPa  = 0x800200C0ULL;

  constexpr uint64_t kInitInval = 0x1111111111111111ULL;
  constexpr uint64_t kNewInval  = 0xAAAAAAAAAAAAAAAAULL;
  constexpr uint64_t kNewClean  = 0xBBBBBBBBBBBBBBBBULL;
  constexpr uint64_t kNewFlush  = 0xCCCCCCCCCCCCCCCCULL;
  constexpr uint64_t kInitZero  = 0xDDDDDDDDDDDDDDDDULL;

  ram.Write64(kCmoInvalPa, kInitInval);
  ram.Write64(kCmoCleanPa, 0x2222222222222222ULL);
  ram.Write64(kCmoFlushPa, 0x3333333333333333ULL);
  ram.Write64(kCmoZeroPa,  kInitZero);

  RvAsm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  // Enable CBIE=2'b11, CBCFE=1, CBZE=1 in menvcfg (bits [7:4] = 0xF0)
  m.Li32(10, 0xF0u);
  m.W(Csrrw(0, CSR_MENVCFG, 10));

  // Dirty all 4 target cache lines in WB-L1D
  m.Li(10, kCmoInvalPa); m.Li(11, kNewInval); m.W(Sd(11, 10, 0));
  m.Li(10, kCmoCleanPa); m.Li(11, kNewClean); m.W(Sd(11, 10, 0));
  m.Li(10, kCmoFlushPa); m.Li(11, kNewFlush); m.W(Sd(11, 10, 0));
  m.Li(10, kCmoZeroPa);  m.Li(11, kInitZero); m.W(Sd(11, 10, 0));
  m.W(Fence());

  // Execute Zicbom + Zicboz sequence!
  m.Li(10, kCmoInvalPa); m.W(CboInval(10));
  m.Li(10, kCmoCleanPa); m.W(CboClean(10));
  m.Li(10, kCmoFlushPa); m.W(CboFlush(10));
  m.Li(10, kCmoZeroPa);  m.W(CboZero(10));
  m.W(Fence());

  // Reload kCmoZeroPa (MUST be 0!) and kCmoInvalPa (MUST see pre-store RAM kInitInval!)
  m.Li(20, kResBase);
  m.Li(10, kCmoZeroPa);  m.W(Ld(12, 10, 0)); m.W(Sd(12, 20, 0));
  m.Li(10, kCmoInvalPa); m.W(Ld(13, 10, 0)); m.W(Sd(13, 20, 8));
  m.ExitToHost(1);

  const AxiSimOut r = RunAxi4Top(&ram, /*cmo_stall_cycles=*/12, 80000);
  if (!r.ok) {
    std::fprintf(stderr, "FAIL [P0-17]: sim failed! cyc=%llu traps=%u proto=%u cmo_stab=%u tohost=%llu\n",
                 static_cast<unsigned long long>(r.cycles), r.unexpected_traps, r.proto_errors,
                 r.cmo_stab_errors, static_cast<unsigned long long>(ram.tohost()));
    return false;
  }

  // Filter CMO events in our target test region 0x8002_0000..0x8002_00FF
  std::vector<CmoRec> target_cmos;
  for (const auto& c : r.cmo_txns) {
    if (c.pa >= kCmoInvalPa && c.pa <= kCmoZeroPa) target_cmos.push_back(c);
  }

  if (target_cmos.size() != 3 ||
      target_cmos[0].op != 1 || target_cmos[0].pa != kCmoInvalPa ||
      target_cmos[1].op != 2 || target_cmos[1].pa != kCmoCleanPa ||
      target_cmos[2].op != 3 || target_cmos[2].pa != kCmoFlushPa) {
    std::fprintf(stderr, "FAIL [P0-17]: unexpected target CMO sequence (count=%zu):\n", target_cmos.size());
    for (const auto& c : target_cmos) {
      std::fprintf(stderr, "  op=%u pa=0x%llx ram_at_rise=0x%016llx\n",
                   c.op, static_cast<unsigned long long>(c.pa),
                   static_cast<unsigned long long>(c.ram_at_rise));
    }
    return false;
  }

  // Critical ordering check: dirty WB MUST have drained to AXI4 RAM BEFORE coh_cmo_valid_o rose!
  if (target_cmos[1].ram_at_rise != kNewClean || target_cmos[2].ram_at_rise != kNewFlush) {
    std::fprintf(stderr, "FAIL [P0-17]: dirty WB had NOT reached RAM when coh_cmo_valid_o rose! "
                 "clean_ram=0x%016llx(exp 0x%016llx) flush_ram=0x%016llx(exp 0x%016llx)\n",
                 static_cast<unsigned long long>(target_cmos[1].ram_at_rise),
                 static_cast<unsigned long long>(kNewClean),
                 static_cast<unsigned long long>(target_cmos[2].ram_at_rise),
                 static_cast<unsigned long long>(kNewFlush));
    return false;
  }

  // Verify cbo.zero zeroed the line and cbo.inval discarded dirty bytes
  if (ram.Peek64(kResBase + 0) != 0ULL || ram.Peek64(kResBase + 8) != kInitInval) {
    std::fprintf(stderr, "FAIL [P0-17]: cbo semantics mismatch! zero_rd=0x%016llx inval_rd=0x%016llx\n",
                 static_cast<unsigned long long>(ram.Peek64(kResBase + 0)),
                 static_cast<unsigned long long>(ram.Peek64(kResBase + 8)));
    return false;
  }

  std::printf("[PASS 5/7] P0-17 (`w4_chimera_mpu_axi4_top`): cbo.inval(1)/clean(2)/flush(3) exported with "
              "12c stall stability, WB drained before valid rise, cbo.zero suppressed (cyc=%llu, commits=%u)\n",
              static_cast<unsigned long long>(r.cycles), r.commits);
  return true;
}

// ============================================================================
// TEST 6: P0-18 (`Vw4_chimera_mpu_axi4_top`) -- Live Sv48 Svpbmt -> AXI4 AxCACHE
// ============================================================================
bool Test6_P018_Sv48PbmtAxi4AxCache() {
  std::printf("--- [6/7] P0-18 (`w4_chimera_mpu_axi4_top`): Live Sv48 PBMT={PMA,NC,IO} -> AXI4 AxCACHE ---\n");
  SparseAxiRam ram;
  EmitSimpleTrapHandler(&ram);

  constexpr uint64_t kL3     = 0x80080000ULL;
  constexpr uint64_t kL2     = 0x80081000ULL;
  constexpr uint64_t kL1     = 0x80082000ULL;
  constexpr uint64_t kL0Code = 0x80083000ULL;
  constexpr uint64_t kL0Data = 0x80084000ULL;

  constexpr uint64_t kSCodePa = 0x80010000ULL;
  constexpr uint64_t kPaPma   = 0x80030000ULL;
  constexpr uint64_t kPaNc    = 0x80031000ULL;
  constexpr uint64_t kPaIo    = 0x80032000ULL;
  constexpr uint64_t kVaPma   = 0x0000000040000000ULL;
  constexpr uint64_t kVaNc    = 0x0000000040001000ULL;
  constexpr uint64_t kVaIo    = 0x0000000040002000ULL;

  constexpr uint64_t kInitPma = 0x0102030405060708ULL;
  constexpr uint64_t kWrPma   = 0xFEDCBA9876543210ULL;
  constexpr uint64_t kInitNc  = 0x1122334455667788ULL;
  constexpr uint64_t kWrNc    = 0xAABBCCDD11223344ULL;
  constexpr uint64_t kInitIo  = 0x5566778899AABBCCULL;
  constexpr uint64_t kWrIo    = 0xDEADFACECAFEBABEULL;

  ram.Write64(kPaPma, kInitPma);
  ram.Write64(kPaNc,  kInitNc);
  ram.Write64(kPaIo,  kInitIo);

  // Page tables (all 3 data pages inside cacheable PMA RAM, distinguished ONLY by Svpbmt!)
  // Both 0x8001_0000 (vpn2=2) and 0x4000_0000 (vpn2=1) share vpn3=0 -> share kL2!
  constexpr uint64_t kL1Lo = 0x80085000ULL;
  MapSv48_4k(&ram, kL3, kL2, kL1,   kL0Code, kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Data, kVaPma,   kPaPma,   PTE_V | PTE_R | PTE_W | PTE_A | PTE_D);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Data, kVaNc,    kPaNc,    PTE_V | PTE_R | PTE_W | PTE_A | PTE_D | PTE_PBMT_NC);
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Data, kVaIo,    kPaIo,    PTE_V | PTE_R | PTE_W | PTE_A | PTE_D | PTE_PBMT_IO);

  // S-mode workload
  {
    RvAsm s{&ram, kSCodePa};
    // 1) NC: ld -> x11, sd kWrNc, ld -> x12 (BOTH reads & write MUST bypass cache with AxCACHE=0010, LEN=0!)
    s.Li(10, kVaNc);
    s.W(Ld(11, 10, 0));
    s.Li(5, kWrNc);
    s.W(Sd(5, 10, 0));
    s.W(Fence());
    s.W(Ld(12, 10, 0));
    // 2) IO: ld -> x13, sd kWrIo, ld -> x14 (BOTH reads & write MUST bypass cache with AxCACHE=0000, LEN=0!)
    s.Li(10, kVaIo);
    s.W(Ld(13, 10, 0));
    s.Li(5, kWrIo);
    s.W(Sd(5, 10, 0));
    s.W(Fence());
    s.W(Ld(14, 10, 0));
    // 3) PMA: ld -> x15, sd kWrPma, cbo.flush (Refill AR & WB AW MUST use AxCACHE=1111, LEN=7!)
    s.Li(10, kVaPma);
    s.W(Ld(15, 10, 0));
    s.Li(5, kWrPma);
    s.W(Sd(5, 10, 0));
    s.W(CboFlush(10));
    s.W(Fence());
    s.W(Ecall());
  }

  // M-mode driver
  RvAsm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  m.EmitPmpAllowAll();
  // Enable PBMTE (bit 62) + CBIE/CBCFE/CBZE (0xF0)
  m.Li(10, (1ULL << 62) | 0xF0ULL);
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  m.Li(10, (9ULL << 60) | (kL3 >> 12)); // Sv48
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  constexpr uint64_t kRetM = 0x80000400ULL;
  m.EmitEnterS(kSCodePa, kRetM);

  {
    RvAsm m2{&ram, kRetM};
    m2.Li(20, kResBase);
    m2.W(Sd(11, 20, 0));
    m2.W(Sd(12, 20, 8));
    m2.W(Sd(13, 20, 16));
    m2.W(Sd(14, 20, 24));
    m2.W(Sd(15, 20, 32));
    m2.ExitToHost(1);
  }

  const AxiSimOut r = RunAxi4Top(&ram, /*cmo_stall_cycles=*/0, 80000);
  if (!r.ok) {
    std::fprintf(stderr, "FAIL [P0-18]: sim failed! cyc=%llu traps=%u proto=%u tohost=%llu\n",
                 static_cast<unsigned long long>(r.cycles), r.unexpected_traps, r.proto_errors,
                 static_cast<unsigned long long>(ram.tohost()));
    return false;
  }

  int ar_nc = 0, aw_nc = 0, ar_io = 0, aw_io = 0, ar_pma_b8 = 0, aw_pma_b8 = 0;
  for (const auto& t : r.axi_txns) {
    const uint64_t pg = t.addr & ~0xFFFULL;
    if (pg == kPaNc) {
      if (t.cache != 0x2u || t.len != 0u) {
        std::fprintf(stderr, "FAIL [P0-18]: NC %s at 0x%llx had AxCACHE=0x%x(exp 0x2) AxLEN=%u(exp 0)!\n",
                     t.is_write ? "AW" : "AR", static_cast<unsigned long long>(t.addr), t.cache, t.len);
        return false;
      }
      if (t.is_write) ++aw_nc; else ++ar_nc;
    } else if (pg == kPaIo) {
      if (t.cache != 0x0u || t.len != 0u) {
        std::fprintf(stderr, "FAIL [P0-18]: IO %s at 0x%llx had AxCACHE=0x%x(exp 0x0) AxLEN=%u(exp 0)!\n",
                     t.is_write ? "AW" : "AR", static_cast<unsigned long long>(t.addr), t.cache, t.len);
        return false;
      }
      if (t.is_write) ++aw_io; else ++ar_io;
    } else if (pg == kPaPma) {
      if (t.cache != 0xFu) {
        std::fprintf(stderr, "FAIL [P0-18]: PMA %s at 0x%llx had AxCACHE=0x%x(exp 0xF)!\n",
                     t.is_write ? "AW" : "AR", static_cast<unsigned long long>(t.addr), t.cache);
        return false;
      }
      if (!t.is_write && t.len == 7u) ++ar_pma_b8;
      if ( t.is_write && t.len == 7u) ++aw_pma_b8;
    }
  }

  if (ar_nc < 2 || aw_nc < 1 || ar_io < 2 || aw_io < 1 || ar_pma_b8 < 1 || aw_pma_b8 < 1) {
    std::fprintf(stderr, "FAIL [P0-18]: missing expected AXI4 txns! nc=(%d,%d) io=(%d,%d) pma_b8=(%d,%d)\n",
                 ar_nc, aw_nc, ar_io, aw_io, ar_pma_b8, aw_pma_b8);
    return false;
  }

  if (ram.Peek64(kResBase + 0)  != kInitNc  || ram.Peek64(kResBase + 8)  != kWrNc ||
      ram.Peek64(kResBase + 16) != kInitIo  || ram.Peek64(kResBase + 24) != kWrIo ||
      ram.Peek64(kResBase + 32) != kInitPma || ram.Peek64(kPaPma)        != kWrPma ||
      ram.Peek64(kPaNc)         != kWrNc    || ram.Peek64(kPaIo)         != kWrIo) {
    std::fprintf(stderr, "FAIL [P0-18]: data round-trip mismatch!\n");
    return false;
  }

  std::printf("[PASS 6/7] P0-18 (`w4_chimera_mpu_axi4_top`): Live Sv48 Svpbmt drove exact AXI4 AxCACHE! "
              "NC(0010,len=0): AR=%d AW=%d | IO(0000,len=0): AR=%d AW=%d | PMA(1111,len=7): AR=%d AW=%d\n",
              ar_nc, aw_nc, ar_io, aw_io, ar_pma_b8, aw_pma_b8);
  return true;
}

// ============================================================================
// TEST 7: P2-4 (`Vw4_chimera_mpu_axi4_top`) -- Svadu & Zicfiss coh_wr Broadcast
// ============================================================================
bool Test7_P24_SvaduAndZicfissCohWrBroadcast() {
  std::printf("--- [7/7] P2-4 (`w4_chimera_mpu_axi4_top`): Live Svadu PTE & Zicfiss sspush on coh_wr_o ---\n");
  SparseAxiRam ram;
  EmitSimpleTrapHandler(&ram);

  constexpr uint64_t kL3     = 0x80080000ULL;
  constexpr uint64_t kL2     = 0x80081000ULL;
  constexpr uint64_t kL1     = 0x80082000ULL;
  constexpr uint64_t kL0Code = 0x80083000ULL;
  constexpr uint64_t kL1Lo   = 0x80085000ULL;
  constexpr uint64_t kL0Data = 0x80084000ULL;

  constexpr uint64_t kSCodePa = 0x80010000ULL;
  constexpr uint64_t kPaAdu   = 0x80040000ULL;
  constexpr uint64_t kPaSs    = 0x80041000ULL;
  constexpr uint64_t kVaAdu   = 0x0000000040000000ULL;
  constexpr uint64_t kVaSs    = 0x0000000040001000ULL;

  constexpr uint64_t kPteAduPa = kL0Data + ((kVaAdu >> 12) & 0x1FFULL) * 8ULL;
  constexpr uint64_t kSsPushPa = kPaSs + 0xF8ULL;
  constexpr uint64_t kAduVal   = 0x0123456789ABCDEFULL;
  constexpr uint64_t kSsLink   = 0xCAFEBEEF12345678ULL;

  MapSv48_4k(&ram, kL3, kL2, kL1,   kL0Code, kSCodePa, kSCodePa, PTE_V | PTE_R | PTE_X | PTE_A | PTE_D);
  // Svadu target page: A=0, D=0 -> hardware PTW writes updated PTE directly to kPteAduPa!
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Data, kVaAdu,   kPaAdu,   PTE_V | PTE_R | PTE_W);
  // Zicfiss shadow-stack page: R=0, W=1, X=0, A=1, D=1 -> hardware CFI unit writes directly to kSsPushPa!
  MapSv48_4k(&ram, kL3, kL2, kL1Lo, kL0Data, kVaSs,    kPaSs,    PTE_V | PTE_W | PTE_A | PTE_D);

  {
    RvAsm s{&ram, kSCodePa};
    // 1) Store to kVaAdu (A=0,D=0) -> triggers Svadu direct dmem write to kPteAduPa!
    s.Li(10, kVaAdu);
    s.Li(11, kAduVal);
    s.W(Sd(11, 10, 0));
    s.W(Fence());
    // 2) ssp = kVaSs + 0x100, sspush x1 -> triggers Zicfiss direct dmem write to kSsPushPa!
    s.Li(6, kVaSs + 0x100ULL);
    s.W(Csrrw(0, CSR_SSP, 6));
    s.Li(1, kSsLink);
    s.W(Sspush(1));
    s.W(Fence());
    s.W(Ecall());
  }

  RvAsm m{&ram, kProgM};
  m.Li(10, kTrapM);
  m.W(Csrrw(0, CSR_MTVEC, 10));
  m.W(Csrrw(0, CSR_MEDELEG, 0));
  m.EmitPmpAllowAll();
  // Enable ADUE (bit 61) | SSE (bit 3) | CBIE/CBCFE/CBZE (0xF0)
  m.Li(10, (1ULL << 61) | (1ULL << 3) | 0xF0ULL);
  m.W(Csrrw(0, CSR_MENVCFG, 10));
  m.Li(10, (9ULL << 60) | (kL3 >> 12));
  m.W(Csrrw(0, CSR_SATP, 10));
  m.W(SfenceVma(0, 0));
  constexpr uint64_t kRetM = 0x80000400ULL;
  m.EmitEnterS(kSCodePa, kRetM);

  {
    RvAsm m2{&ram, kRetM};
    m2.ExitToHost(1);
  }

  const AxiSimOut r = RunAxi4Top(&ram, /*cmo_stall_cycles=*/0, 80000);
  if (!r.ok) {
    std::fprintf(stderr, "FAIL [P2-4]: sim failed! cyc=%llu traps=%u proto=%u tohost=%llu\n",
                 static_cast<unsigned long long>(r.cycles), r.unexpected_traps, r.proto_errors,
                 static_cast<unsigned long long>(ram.tohost()));
    return false;
  }

  int saw_adu_coh = 0, saw_ss_coh = 0;
  for (const auto& w : r.coh_wrs) {
    if (w.addr == kPteAduPa && w.bytes == 8u) ++saw_adu_coh;
    if (w.addr == kSsPushPa && w.bytes == 8u) ++saw_ss_coh;
  }

  const uint64_t final_pte = ram.Peek64(kPteAduPa);
  const uint64_t final_ss  = ram.Peek64(kSsPushPa);
  if (saw_adu_coh < 1 || saw_ss_coh < 1 ||
      (final_pte & (PTE_A | PTE_D)) != (PTE_A | PTE_D) || final_ss != kSsLink) {
    std::fprintf(stderr, "FAIL [P2-4]: coh_wr check failed! adu_coh=%d(pa=0x%llx) ss_coh=%d(pa=0x%llx) "
                 "pte=0x%016llx ss=0x%016llx(exp 0x%016llx)\n",
                 saw_adu_coh, static_cast<unsigned long long>(kPteAduPa),
                 saw_ss_coh, static_cast<unsigned long long>(kSsPushPa),
                 static_cast<unsigned long long>(final_pte),
                 static_cast<unsigned long long>(final_ss),
                 static_cast<unsigned long long>(kSsLink));
    return false;
  }

  std::printf("[PASS 7/7] P2-4 (`w4_chimera_mpu_axi4_top`): Live Svadu PTE write (0x%llx, count=%d) & "
              "Zicfiss sspush write (0x%llx, count=%d) BOTH broadcast on coh_wr_valid_o/coh_wr_addr_o!\n",
              static_cast<unsigned long long>(kPteAduPa), saw_adu_coh,
              static_cast<unsigned long long>(kSsPushPa), saw_ss_coh);
  return true;
}

}  // namespace

double sc_time_stamp() { return 0.0; }

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
  std::printf("=== Wave 24 Track R11: TOP-0 L1D / Zicbom / Svpbmt Coherence Directed RTL Suite ===\n");
  bool ok = true;
  ok = ok && Test1_P04_BankStoreMissInstallSnoopRace();
  ok = ok && Test2_P05_DualBankDirtyWriteSkid();
  ok = ok && Test3_P06_LegacySnoopDropAndScan();
  ok = ok && Test4_P22_CachePathPort1PbmtGuard();
  ok = ok && Test5_P017_ZicbomExternalCmoPropagation();
  ok = ok && Test6_P018_Sv48PbmtAxi4AxCache();
  ok = ok && Test7_P24_SvaduAndZicfissCohWrBroadcast();
  if (!ok) {
    std::fprintf(stderr, "OVERALL: FAIL\n");
    return 1;
  }
  std::printf("=== ALL 7/7 TOP-0 L1D / ZICBOM / SVPBMT COHERENCE DIRECTED RTL TESTS PASSED ===\n");
  return 0;
}
