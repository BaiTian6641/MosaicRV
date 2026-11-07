// ============================================================================
// tb_qos_fabric.cpp -- the memory QoS fabric composition case (I-062/V-063).
//
// The DUT is `mosaic_mem_fabric_top`: the four-class memory QoS fabric (WALK,
// SCALAR, PREFETCH, BULK) with its bank service layer, driven through the
// flattened simulation wrapper. The driver is the environment the fabric
// serves: four real consumers -- a data-side page walker and an instruction-
// side walker (WALK, each a chained PTE read where the next address comes
// from the data), a *dependent scalar chain* (SCALAR: a load whose result is
// the next load's address, plus the payload load that proves the bytes), a
// bounded vector stream (BULK) and a prefetch line reader (PREFETCH, beats
// tagged with the prefetcher's id, some lines cancelled mid-flight) -- and a
// banked external memory: byte-addressed, one transaction at a time
// (single-outstanding, tagless, exactly the core's `dmem`), service time set
// by the address's bank with bank 3 the slow hotspot.
//
// ---------------------------------------------------------------- the case
//
// The composition claims, and this driver checks per cycle and per request:
//
//   * conservation: the DUT's live-entry count is exactly the driver's own
//     accepted-not-resolved tally whenever no cancellation is awaiting its
//     fate, and within the cancelled window's bounds otherwise; `o_drop_ctr`
//     is always zero; the external port never takes a second transaction
//     while one is outstanding (the serialized limit is honoured);
//   * identity: the response that comes back on a tagless wire is re-identified
//     against the driver's own record of what was in service -- right egress,
//     right class (a prefetch beat never masquerades as demand), right tag,
//     right bytes -- and every entry is resolved exactly once (no duplicate
//     admission, no lost entry);
//   * order: per class, responses come back in admission order -- the
//     endpoint's and the walkers' in-order contract;
//   * bound: every wait is checked against the bound computed from the DUT's
//     own read-back geometry, and the per-class *maximum* wait the DUT
//     measures equals the driver's; per-class p50/p99/max are reported;
//   * reservation: in every window in which a class had work pending and bank
//     room at every grant, the class was granted at least its quota;
//   * cancellation: a cancelled prefetch line's queued beats are removed
//     unserved and never presented; the one beat already in service completes
//     exactly once; an unaccepted withdrawal changes nothing; ids are reused
//     only after resolution; removed + delivered partition the accepted set;
//   * assumption: the bounded-downstream assumption is monitored by the DUT
//     itself -- a deliberately over-held port is reported as a violation, not
//     absorbed into a bound.
//
// ---------------------------------------------------------------- the
// ---------------------------------------------------------------- controls
//
// The policy-off run (`qos_en = 0`, the naive throughput-first rule) and the
// policy-on run execute the same consumer program: the naive run must reach
// the card's fail mode (the walkers starve past the declared bound behind
// sustained bulk and prefetch), and the two runs must deliver *identical
// bytes per entry* and an identical final memory image -- a scheduling choice
// changes when, never what. A determinism phase replays the policy-on run
// exactly. Mutants (`-DMOSAIC_QF_MUTANT_*`, see the fabric header) are
// exercised by tools/run_qos_fabric_controls.py; every check above is written
// so exactly one of them breaks first.
// ============================================================================

#include <verilated.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <map>
#include <string>
#include <vector>

#include "sim_common.h"
#include "Vmosaic_qos_fabric_tb.h"

namespace {

// ================================================================ constants

constexpr int kMasters = 4;  // driver-facing masters, not fabric lanes
enum { MA_WALKD = 0, MA_WALKI = 1, MA_DC = 2, MA_VEC = 3 };
enum { CLS_WALK = 0, CLS_SCALAR = 1, CLS_PF = 2, CLS_BULK = 3 };

const char* kClsName[4] = {"WALK", "SCALAR", "PREFETCH", "BULK"};
const char* ClsName(uint32_t c) { return c < 4u ? kClsName[c] : "?"; }

// The memory the external port serves; every consumer address is inside it.
constexpr uint32_t kMemSize = 1u << 20;
constexpr uint64_t kWalkDBase = 0x000000ULL;  // data-side PTE chain
constexpr uint64_t kWalkIBase = 0x040000ULL;  // instruction-side PTE chain
constexpr uint64_t kChainBase = 0x080000ULL;  // scalar dependent chain
constexpr uint64_t kVecBase   = 0x0C0000ULL;  // vector stream (hotspot bank)
constexpr uint64_t kPfBase    = 0x0E0000ULL;  // prefetch lines

// Bank service times: bank = addr[sel_lsb +: 2]. The vector region is based at
// an offset whose addr[4:3] is 3, so sustained vector streaming hammers the
// slow bank -- the finite hotspot. The busy stretches come from the banks.
constexpr uint32_t kBankCycles[4] = {1, 2, 2, 4};

constexpr uint64_t CeilDiv(uint64_t a, uint64_t b) { return (a + b - 1) / b; }

std::string Dec(uint64_t v) { return std::to_string(v); }
std::string Hex64(uint64_t v) {
  char buf[32];
  std::snprintf(buf, sizeof(buf), "0x%016llx", static_cast<unsigned long long>(v));
  return std::string(buf);
}

// ================================================================ diagnostics

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

void Require(bool cond, const std::string& where, const std::string& detail) {
  if (!cond) Fail(where, detail);
}

// ============================================================ the memory model

// One transaction at a time, tagless, response held until taken. A write's
// bytes land when the transaction is accepted; a read samples at acceptance.
class MemModel {
 public:
  void Reset() {
    in_flight_ = false;
    busy_until_ = 0;
    hold_extra_ = 0;
    fault_next_ = false;
    refuse_ = false;
    rsp_offered_ = false;
  }
  void SetDecode(uint32_t sel_lsb, uint32_t banks) {
    sel_lsb_ = sel_lsb;
    bank_mask_ = banks - 1;
  }
  uint32_t BankOf(uint64_t addr) const {
    return static_cast<uint32_t>((addr >> sel_lsb_) & bank_mask_);
  }
  uint32_t ServiceOf(uint64_t addr) const { return kBankCycles[BankOf(addr)]; }
  void SetHoldExtra(uint32_t cycles) { hold_extra_ = cycles; }

  uint8_t* bytes() { return mem_; }

  bool req_ready() const { return !refuse_; }
  bool rsp_valid() const { return rsp_offered_; }
  uint64_t rsp_rdata() const { return sample_; }
  bool rsp_fault() const { return fault_rsp_; }

  // Per cycle, before eval: is the response being offered in this cycle?
  void Tick(uint64_t now) {
    rsp_offered_ = in_flight_ && (now >= busy_until_);
  }

  // Called from the harness's Apply, with the handshake observed this cycle.
  void Accept(uint64_t now, bool we, uint64_t addr, uint8_t wstrb, uint64_t wdata) {
    Require(!in_flight_, "memory model", "accepted a second outstanding transaction");
    in_flight_ = true;
    busy_until_ = now + ServiceOf(addr) + hold_extra_;
    fault_rsp_ = fault_next_;
    fault_next_ = false;
    if (we) {
      for (uint32_t b = 0; b < 8; b = b + 1) {
        if (wstrb & (1u << b)) {
          const uint64_t a = addr + b;
          Require(a < kMemSize, "memory model", "store outside the modelled memory");
          mem_[a] = static_cast<uint8_t>((wdata >> (8 * b)) & 0xffu);
        }
      }
      sample_ = 0;
    } else {
      Require(addr + 8 <= kMemSize, "memory model", "read outside the modelled memory");
      sample_ = 0;
      for (uint32_t b = 0; b < 8; b = b + 1) {
        sample_ |= static_cast<uint64_t>(mem_[addr + b]) << (8 * b);
      }
    }
  }
  void Take() {
    Require(in_flight_, "memory model", "response taken with nothing in flight");
    in_flight_ = false;
    rsp_offered_ = false;
  }

 private:
  uint8_t mem_[kMemSize] = {0};
  bool in_flight_ = false;
  bool rsp_offered_ = false;
  uint64_t busy_until_ = 0;
  uint32_t hold_extra_ = 0;
  bool refuse_ = false;
  bool fault_next_ = false;
  bool fault_rsp_ = false;
  uint64_t sample_ = 0;
  uint32_t sel_lsb_ = 3;
  uint32_t bank_mask_ = 3;
};

// ============================================================ the entry model

struct Entry {
  int master = 0;
  uint32_t cls = 0;
  uint64_t ord = 0;      // admission ordinal within its class
  uint8_t tag = 0;
  bool we = false;
  bool pf = false;       // dc master: a prefetch beat
  uint64_t addr = 0;
  uint64_t admit = 0;
  bool cancelled = false;
  bool resolved = false;
};

struct RspRec {
  uint64_t cycle = 0;    // relative to phase start
  int master = 0;
  uint32_t cls = 0;
  uint64_t ord = 0;
  uint8_t tag = 0;
  bool we = false;
  uint64_t rdata = 0;
};

// ================================================================ the harness

class Harness {
 public:
  Harness(Vmosaic_qos_fabric_tb* dut, mosaic::ClockDriver* clk, uint64_t max_cycles)
      : dut_(dut), clk_(clk), max_cycles_(max_cycles) {}

  struct Observation {
    bool ready[kMasters] = {false, false, false, false};
    bool rsp_valid[kMasters] = {false, false, false, false};
    uint64_t rsp_rdata[kMasters] = {0, 0, 0, 0};
    bool rsp_pf = false;
    uint8_t rsp_tag = 0;
    bool dmem_req_valid = false;
    bool dmem_req_ready = false;
    bool dmem_req_we = false;
    uint64_t dmem_req_addr = 0;
    uint8_t dmem_req_wstrb = 0;
    uint64_t dmem_req_wdata = 0;
    bool dmem_rsp_ready = false;
    bool dmem_rsp_valid = false;  // the return we drove this cycle (ours, not a pin)
    uint32_t live = 0;
    uint32_t accept_ctr = 0;
    uint32_t cancel_ctr = 0;
    uint32_t drain_ctr = 0;
    uint32_t drop_ctr = 0;
    uint32_t grant_ctr = 0;
    uint32_t ret_ctr = 0;
    uint32_t busy_run_max = 0;
    bool viol = false;
    uint32_t bank_svc[4] = {0, 0, 0, 0};
  };

  struct Stim {
    bool valid[kMasters] = {false, false, false, false};
    uint64_t addr[kMasters] = {0, 0, 0, 0};
    bool we[kMasters] = {false, false, false, false};
    uint8_t wstrb[kMasters] = {0, 0, 0, 0};
    uint64_t wdata[kMasters] = {0, 0, 0, 0};
    bool pf = false;            // dc master: prefetch beat
    uint8_t tag = 0;            // dc master: the pf id
    bool cancel = false;        // dc master: withdraw a pf line
    uint8_t cancel_tag = 0;
  };

  void Phase(const std::string& name) { phase_ = name; }
  uint64_t cycles() const { return cycles_; }
  uint64_t checks() const { return checks_; }
  std::string Where() const { return phase_ + ": cycle " + Dec(cycles_); }

  void SetPolicy(bool on) { qos_en_ = on; }
  bool policy() const { return qos_en_; }
  MemModel& mem() { return mem_; }

  // ------------------------------------------------------------ geometry
  uint64_t bound() const { return bound_; }
  uint32_t quota(int c) const { return quota_[c]; }
  uint32_t geo(uint32_t which) const {
    switch (which) {
      case 0: return geo_window_;
      case 1: return geo_age_;
      case 2: return geo_dmax_;
      case 3: return geo_qdepth_;
      case 4: return geo_banks_;
      default: return geo_bdepth_;
    }
  }

  void Reset(int cycles) {
    mem_.Reset();
    live_.clear();
    for (int c = 0; c < 4; c = c + 1) {
      order_q_[c].clear();
      wait_max_[c] = 0;
      waits_[c].clear();
      ord_ctr_[c] = 0;
    }
    service_.clear();
    rsp_log_.clear();
    resolved_ = 0;
    cancelled_resolved_ = 0;
    cancelled_gone_ = 0;
    driver_accepts_ = 0;
    expect_violation_ = false;
    mem_in_flight_ = false;
    win_init_ = false;
    // A reset is applied with rst high for `cycles` cycles.
    for (int i = 0; i < cycles; i = i + 1) {
      Cycle(Stim(), true);
    }
    // Geometry read back once per reset and checked against the driver's model.
    geo_window_ = dut_->o_window_o;
    geo_age_ = dut_->o_age_limit_o;
    geo_dmax_ = dut_->o_d_max_o;
    geo_qdepth_ = dut_->o_qdepth_o;
    geo_banks_ = dut_->o_banks_o;
    geo_bdepth_ = dut_->o_bank_depth_o;
    const uint32_t sel_lsb = dut_->o_bank_sel_lsb_o;
    quota_[0] = dut_->o_quota0_o;
    quota_[1] = dut_->o_quota1_o;
    quota_[2] = dut_->o_quota2_o;
    quota_[3] = dut_->o_quota3_o;
    mem_.SetDecode(sel_lsb, geo_banks_);
    uint32_t min_q = quota_[0];
    for (int c = 1; c < 4; c = c + 1) min_q = std::min(min_q, quota_[c]);
    bound_ = geo_age_ + static_cast<uint64_t>(geo_dmax_ + 1) *
                           (4u * geo_qdepth_ +
                            geo_window_ * (CeilDiv(geo_qdepth_, min_q) + 1) +
                            geo_banks_ * geo_bdepth_) + 4;
  }

  // ------------------------------------------------------------- the run
  Observation Cycle(const Stim& s, bool rst = false) {
    if (cycles_ >= max_cycles_) {
      Fail(phase_, "max-cycles exhausted before the phase finished");
    }
    const uint64_t now = cycles_;
    mem_.Tick(now);

    dut_->rst = rst ? 1 : 0;
    dut_->qos_en_i = qos_en_ ? 1 : 0;

    dut_->ptw_req_valid_i = s.valid[MA_WALKD] ? 1 : 0;
    dut_->ptw_req_addr_i = s.addr[MA_WALKD];
    dut_->ptw_req_size_i = 3;
    dut_->iptw_req_valid_i = s.valid[MA_WALKI] ? 1 : 0;
    dut_->iptw_req_addr_i = s.addr[MA_WALKI];
    dut_->iptw_req_size_i = 3;
    dut_->dc_req_valid_i = s.valid[MA_DC] ? 1 : 0;
    dut_->dc_req_addr_i = s.addr[MA_DC];
    dut_->dc_req_size_i = 3;
    dut_->dc_req_we_i = s.we[MA_DC] ? 1 : 0;
    dut_->dc_req_wstrb_i = s.wstrb[MA_DC];
    dut_->dc_req_wdata_i = s.wdata[MA_DC];
    dut_->dc_req_pf_i = s.pf ? 1 : 0;
    dut_->dc_req_tag_i = s.tag;
    dut_->dc_pf_cancel_valid_i = s.cancel ? 1 : 0;
    dut_->dc_pf_cancel_tag_i = s.cancel_tag;
    dut_->vec_req_valid_i = s.valid[MA_VEC] ? 1 : 0;
    dut_->vec_req_addr_i = s.addr[MA_VEC];
    dut_->vec_req_size_i = 3;
    dut_->vec_req_we_i = s.we[MA_VEC] ? 1 : 0;
    dut_->vec_req_wstrb_i = s.wstrb[MA_VEC];
    dut_->vec_req_wdata_i = s.wdata[MA_VEC];
    dut_->ptw_rsp_ready_i = 1;
    dut_->iptw_rsp_ready_i = 1;
    dut_->dc_rsp_ready_i = 1;
    dut_->vec_rsp_ready_i = 1;
    dut_->dmem_req_ready_i = mem_.req_ready() ? 1 : 0;
    dut_->dmem_rsp_valid_i = mem_.rsp_valid() ? 1 : 0;
    dut_->dmem_rsp_rdata_i = mem_.rsp_rdata();
    dut_->dmem_rsp_fault_i = mem_.rsp_fault() ? 1 : 0;

    dut_->eval();

    Observation o;
    if (!rst) {
      for (int c = 0; c < 4; c = c + 1) {
        pre_pend_[c] = (Pend(c) > 0);
      }
      Capture(&o);
      Check(o, s, now);
    }

    dut_->clk = 1;
    dut_->eval();
    clk_->Tick();
    dut_->clk = 0;
    dut_->eval();

    if (!rst) {
      Apply(o, s, now);
      cycles_ = cycles_ + 1;
    } else {
      cycles_ = 0;
    }
    return o;
  }

  // ------------------------------------------------------ cancel support
  // Marks every unresolved beat of the pf line. The one already in service
  // will still answer (exactly once); the queued ones vanish. Call this in
  // the same cycle the cancel pulse is driven, and offer nothing on the dc
  // master that cycle, so "cancelled" never marks a same-cycle acceptance.
  void MarkCancelled(uint8_t tag) {
    for (Entry& e : live_) {
      if (!e.resolved && !e.cancelled && e.pf && e.master == MA_DC && e.tag == tag) {
        e.cancelled = true;
        cancelled_gone_ = cancelled_gone_ + 1;
      }
    }
  }

  uint64_t LiveUnresolved() const {
    uint64_t n = 0;
    for (const Entry& e : live_) {
      if (!e.resolved && !e.cancelled) n = n + 1;
    }
    return n + dut_->o_live_ctr_o;
  }
  uint64_t LiveTag(uint8_t tag) const {
    uint64_t n = 0;
    for (const Entry& e : live_) {
      if (!e.resolved && e.pf && e.tag == tag) n = n + 1;
    }
    return n;
  }

  void Drain(const std::string& where, uint64_t guard) {
    uint64_t left = guard;
    Stim s;
    while (LiveUnresolved() > 0 || !service_.empty() || mem_in_flight_) {
      Require(left-- > 0, where,
              "the fabric did not drain (live_unres=" + Dec(LiveUnresolved()) +
                  " dut_live=" + Dec(dut_->o_live_ctr_o) +
                  " pend=" + Dec(dut_->o_pend0_o) + "/" + Dec(dut_->o_pend1_o) + "/" +
                  Dec(dut_->o_pend2_o) + "/" + Dec(dut_->o_pend3_o) +
                  " bcnt=" + Dec(dut_->o_bankcnt0_o) + "/" + Dec(dut_->o_bankcnt1_o) + "/" +
                  Dec(dut_->o_bankcnt2_o) + "/" + Dec(dut_->o_bankcnt3_o) +
                  " cancel=" + Dec(dut_->o_cancel_ctr_o) +
                  " drain=" + Dec(dut_->o_drain_ctr_o) +
                  " grant=" + Dec(dut_->o_grant_ctr_o) +
                  " ret=" + Dec(dut_->o_ret_ctr_o) +
                  " bsvc=" + Dec(dut_->o_banksvc0_o) + "/" + Dec(dut_->o_banksvc1_o) +
                  " svc=" + Dec(service_.size()) +
                  " inflight=" + Dec(mem_in_flight_) + ")");
      Cycle(s);
    }
  }

  // End-of-phase accounting: the cancel partition and the max-wait cross-check.
  void FinishPhase(bool check_max) {
    const std::string where = Where();
    const Observation o = SampleNow();
    const uint64_t dut_removed =
        static_cast<uint64_t>(o.cancel_ctr) + static_cast<uint64_t>(o.drain_ctr);
    Require(dut_removed == cancelled_gone_ - cancelled_resolved_, where,
            "cancel accounting: the DUT removed " + Dec(dut_removed) +
                " queued entries; the driver accounted " +
                Dec(cancelled_gone_ - cancelled_resolved_) +
                " (a cancelled entry was served after all, or a served one was "
                "counted as removed)");
    if (check_max && qos_en_) {
      for (int c = 0; c < 4; c = c + 1) {
        Require(static_cast<uint64_t>(DutMaxWait(c)) == wait_max_[c], where,
                "max wait: the DUT measured " + Dec(DutMaxWait(c)) + " for class " +
                    std::string(ClsName(c)) + ", the driver " + Dec(wait_max_[c]));
      }
    }
  }

  void ExpectViolation(bool on) { expect_violation_ = on; }

  uint32_t BankSvc(int b) const {
    switch (b) {
      case 0: return dut_->o_banksvc0_o;
      case 1: return dut_->o_banksvc1_o;
      case 2: return dut_->o_banksvc2_o;
      default: return dut_->o_banksvc3_o;
    }
  }
  uint32_t BankMaxW(int b) const {
    switch (b) {
      case 0: return dut_->o_bankmaxw0_o;
      case 1: return dut_->o_bankmaxw1_o;
      case 2: return dut_->o_bankmaxw2_o;
      default: return dut_->o_bankmaxw3_o;
    }
  }

  // ------------------------------------------------------- the log access
  const std::vector<RspRec>& rsp_log() const { return rsp_log_; }
  uint64_t wait_max_of(int c) const { return wait_max_[c]; }
  uint64_t wait_count_of(int c) const { return waits_[c].size(); }
  uint64_t WaitPercentile(int c, uint32_t pct) const {
    if (waits_[c].empty()) return 0;
    std::vector<uint64_t> v = waits_[c];
    std::sort(v.begin(), v.end());
    const uint64_t idx = (static_cast<uint64_t>(v.size()) * pct + 99) / 100;
    return v[std::min<uint64_t>(idx > 0 ? idx - 1 : 0, v.size() - 1)];
  }

 private:
  // The ownership proof of one service: made at the serialization point, it
  // carries the full identity of the entry that went out -- class and
  // admission ordinal are the key, everything else is checked against it.
  // No storage index: the record survives on its own.
  struct SvcRec {
    int master = 0;
    uint32_t cls = 0;
    uint64_t ord = 0;
    bool pf = false;
    bool we = false;
    uint8_t tag = 0;
    uint64_t addr = 0;
    uint64_t sample = 0;
    uint64_t admit = 0;
    bool cancelled = false;
  };

  uint32_t DutMaxWait(int c) const {
    switch (c) {
      case 0: return dut_->o_maxw0_o;
      case 1: return dut_->o_maxw1_o;
      case 2: return dut_->o_maxw2_o;
      default: return dut_->o_maxw3_o;
    }
  }

  Observation SampleNow() {
    Observation o;
    Capture(&o);
    return o;
  }

  static uint32_t ClsOf(int master, bool pf) {
    if (master == MA_WALKD || master == MA_WALKI) return CLS_WALK;
    if (master == MA_VEC) return CLS_BULK;
    return pf ? CLS_PF : CLS_SCALAR;
  }

  void Capture(Observation* o) {
    o->ready[MA_WALKD] = dut_->ptw_req_ready_o != 0;
    o->ready[MA_WALKI] = dut_->iptw_req_ready_o != 0;
    o->ready[MA_DC] = dut_->dc_req_ready_o != 0;
    o->ready[MA_VEC] = dut_->vec_req_ready_o != 0;
    o->rsp_valid[MA_WALKD] = dut_->ptw_rsp_valid_o != 0;
    o->rsp_valid[MA_WALKI] = dut_->iptw_rsp_valid_o != 0;
    o->rsp_valid[MA_DC] = dut_->dc_rsp_valid_o != 0;
    o->rsp_valid[MA_VEC] = dut_->vec_rsp_valid_o != 0;
    o->rsp_rdata[MA_WALKD] = dut_->ptw_rsp_rdata_o;
    o->rsp_rdata[MA_WALKI] = dut_->iptw_rsp_rdata_o;
    o->rsp_rdata[MA_DC] = dut_->dc_rsp_rdata_o;
    o->rsp_rdata[MA_VEC] = dut_->vec_rsp_rdata_o;
    o->rsp_pf = dut_->dc_rsp_pf_o != 0;
    o->rsp_tag = static_cast<uint8_t>(dut_->dc_rsp_tag_o & 0xffu);
    o->dmem_req_valid = dut_->dmem_req_valid_o != 0;
    o->dmem_req_ready = dut_->dmem_req_ready_i != 0;
    o->dmem_req_we = dut_->dmem_req_we_o != 0;
    o->dmem_req_addr = dut_->dmem_req_addr_o;
    o->dmem_req_wstrb = static_cast<uint8_t>(dut_->dmem_req_wstrb_o & 0xffu);
    o->dmem_req_wdata = dut_->dmem_req_wdata_o;
    o->dmem_rsp_ready = dut_->dmem_rsp_ready_o != 0;
    o->dmem_rsp_valid = mem_.rsp_valid();  // the return we drove this cycle
    o->live = dut_->o_live_ctr_o;
    o->accept_ctr = dut_->o_accept_ctr_o;
    o->cancel_ctr = dut_->o_cancel_ctr_o;
    o->drain_ctr = dut_->o_drain_ctr_o;
    o->drop_ctr = dut_->o_drop_ctr_o;
    o->grant_ctr = dut_->o_grant_ctr_o;
    o->ret_ctr = dut_->o_ret_ctr_o;
    o->busy_run_max = dut_->o_busy_run_max_o;
    o->viol = dut_->o_assumption_violated_o != 0;
    o->bank_svc[0] = BankSvc(0);
    o->bank_svc[1] = BankSvc(1);
    o->bank_svc[2] = BankSvc(2);
    o->bank_svc[3] = BankSvc(3);
  }

  // ------------------------------------------------------------- the checks
  void Check(const Observation& o, const Stim& s, uint64_t now) {
    checks_ = checks_ + 1;
    const std::string where = Where();

    // Stimulus discipline: the dc master presents at most one request per
    // cycle, and a cancel cycle offers nothing on dc (so a cancellation can
    // never mark a same-cycle acceptance).
    if (s.cancel) {
      Require(!s.valid[MA_DC], where, "driver discipline: a cancel cycle offers nothing on dc");
    }

    // Conservation. With no cancellation awaiting its fate the count is
    // exact; inside a cancel window the in-service cancelled entry (if any)
    // is still held by the DUT, so the check is the exact interval.
    uint64_t unresolved = 0;
    uint64_t unresolved_cancelled = 0;
    for (const Entry& e : live_) {
      if (!e.resolved) {
        unresolved = unresolved + 1;
        if (e.cancelled) unresolved_cancelled = unresolved_cancelled + 1;
      }
    }
    const uint64_t lower = unresolved - unresolved_cancelled;
    const uint64_t upper = unresolved;
    Require(o.live >= lower && o.live <= upper, where,
            "conservation: the DUT holds " + Dec(o.live) + " live entries; the driver's "
            "resolved tally is [" + Dec(lower) + ", " + Dec(upper) + "]");

    Require(o.drop_ctr == 0, where,
            "loss: o_drop_ctr is " + Dec(o.drop_ctr) + ", it must stay zero");

    if (o.viol && !expect_violation_) {
      Fail(where, "the DUT reported a downstream assumption violation the stimulus "
                  "did not cause");
    }

    // Egress handshakes: identity, order, bytes, exactly-once, waits.
    for (int m = 0; m < kMasters; m = m + 1) {
      if (!o.rsp_valid[m]) continue;
      Require(!service_.empty(), where,
              "response with no transaction in service (aliasing or duplication)");
      const SvcRec rec = service_.front();
      service_.pop_front();
      Require(rec.master == m, where,
              "identity: the response routed to master " + Dec(m) +
                  " belongs to master " + Dec(rec.master));
      const uint32_t want_cls = ClsOf(rec.master, rec.pf);
      if (m == MA_DC) {
        Require(o.rsp_pf == rec.pf, where,
                std::string("origin: a dc-egress response is marked ") +
                    (o.rsp_pf ? "PREFETCH" : "SCALAR") + " but the entry in service was " +
                    (rec.pf ? "a prefetch beat" : "demand"));
      }
      Require(o.rsp_tag == rec.tag, where,
              "identity: the response carries tag " + Dec(o.rsp_tag) + ", the entry in "
              "service carried " + Dec(rec.tag));
      if (!rec.we) {
        Require(o.rsp_rdata[m] == rec.sample, where,
                "bytes: master " + Dec(m) + " got " + Hex64(o.rsp_rdata[m]) +
                    ", the memory returned " + Hex64(rec.sample) + " for address " +
                    Hex64(rec.addr));
      }

      // Exactly-once per entry, and per-class in-order delivery, both by
      // identity (class, admission ordinal) -- never by a storage index. The
      // service record IS the ownership proof: it was made at the
      // serialization point and carries the identity of the entry that went
      // out. A cancelled entry that was queued (and so removed unserved)
      // never answers; it is skipped here. A cancelled entry that was in
      // service answers first -- single outstanding means service order is
      // response order -- so the skip can only ever skip entries whose
      // response will never come.
      Entry* e = FindLive(rec.cls, rec.ord);
      Require(e != nullptr, where,
              "ownership: no live entry carries the identity of the entry in "
              "service (class " + std::string(ClsName(rec.cls)) + ", ordinal " +
                  Dec(rec.ord) + ")");
      if (e != nullptr) {
        Require(!e->resolved, where,
                "duplicate: entry (class " + std::string(ClsName(rec.cls)) + ", tag " +
                    Dec(e->tag) + ", ordinal " + Dec(e->ord) + ") was resolved twice");
        Require(rec.admit == e->admit, where,
                "ownership: the service record's admission stamp " + Dec(rec.admit) +
                    " disagrees with the live entry's " + Dec(e->admit));
      }
      Require(!order_q_[want_cls].empty(), where,
              "order: a response arrived for class " + std::string(ClsName(want_cls)) +
                  " with an empty order queue");
      while (!order_q_[want_cls].empty() && order_q_[want_cls].front() != rec.ord) {
        Entry* front = FindLive(want_cls, order_q_[want_cls].front());
        Require(front != nullptr && front->cancelled && !front->resolved, where,
                "order: class " + std::string(ClsName(want_cls)) +
                    " responded out of order: entry ordinal " + Dec(rec.ord) +
                    " answered while ordinal " + Dec(order_q_[want_cls].front()) +
                    " is older and was never withdrawn");
        order_q_[want_cls].pop_front();
      }
      Require(!order_q_[want_cls].empty(), where,
              "order: the responding entry is missing from its class order queue");
      if (!order_q_[want_cls].empty()) {
        order_q_[want_cls].pop_front();
      }
      if (e != nullptr) {
        e->resolved = true;
        if (e->cancelled) cancelled_resolved_ = cancelled_resolved_ + 1;
      }
      resolved_ = resolved_ + 1;

      // The wait, per class: per-request maximum, not an average. Measured
      // from the record's own admission stamp, not from a lookup.
      const uint64_t wait = now - rec.admit;
      if (qos_en_) {
        Require(wait <= bound_, where,
                "wait bound: class " + std::string(ClsName(want_cls)) + " tag " +
                    Dec(rec.tag) + " waited " + Dec(wait) +
                    " cycles, above the declared bound " + Dec(bound_));
      }
      waits_[want_cls].push_back(wait);
      if (wait > wait_max_[want_cls]) wait_max_[want_cls] = wait;
      if (rec.master == MA_WALKD && !walkd_answered_) {
        walkd_answered_ = true;
        walkd_first_wait_ = wait;
      }

      RspRec r;
      r.cycle = now;
      r.master = m;
      r.cls = want_cls;
      r.ord = rec.ord;
      r.tag = rec.tag;
      r.we = rec.we;
      r.rdata = o.rsp_rdata[m];
      rsp_log_.push_back(r);
    }

    // Window bookkeeping for the reservation check.
    if (qos_en_) {
      if (!win_init_) {
        win_init_ = true;
        win_index_seen_ = dut_->o_window_index_o;
        win_grants_seen_ = dut_->o_window_grants_o;
        win_charges_ = 0;
        for (int c = 0; c < 4; c = c + 1) {
          win_clsgrant_base_[c] = ClsGrant(c);
        }
      } else {
        if (dut_->o_window_grants_o != win_grants_seen_) {
          win_grants_seen_ = dut_->o_window_grants_o;
          win_charges_ = win_charges_ + 1;
          for (int c = 0; c < 4; c = c + 1) {
            win_pend_all_[c] = win_pend_all_[c] && last_pre_pend_[c];
            win_room_all_[c] = win_room_all_[c] && BankRoomVisible(c);
            win_used_last_[c] = ClsGrant(c) - win_clsgrant_base_[c];
          }
        }
        if (dut_->o_window_index_o != win_index_seen_) {
          CloseWindow();
          win_index_seen_ = dut_->o_window_index_o;
          win_charges_ = 0;
          for (int c = 0; c < 4; c = c + 1) {
            win_clsgrant_base_[c] = ClsGrant(c);
          }
        }
      }
      for (int c = 0; c < 4; c = c + 1) {
        last_pre_pend_[c] = pre_pend_[c];
      }
    }
  }

  void CloseWindow() {
    if (win_charges_ == 0) return;
    for (int c = 0; c < 4; c = c + 1) {
      if (win_pend_all_[c] && win_room_all_[c]) {
        Require(win_used_last_[c] >= quota_[c], Where(),
                "reservation: class " + std::string(ClsName(c)) +
                    " was pending with room at every grant of a window and received " +
                    Dec(win_used_last_[c]) + " of its quota " + Dec(quota_[c]));
      }
      win_pend_all_[c] = true;
      win_room_all_[c] = true;
    }
  }

  bool ClassPending(int c) const {
    for (const Entry& e : live_) {
      if (!e.resolved && !e.cancelled &&
          ClsOf(e.master, e.pf) == static_cast<uint32_t>(c)) {
        return true;
      }
    }
    return false;
  }

  // Identity lookup: (class, admission ordinal) is the key. Ordinals are
  // unique per class by construction (monotone per-class counters) and
  // live_ is append-only, so a returned reference stays valid for the phase.
  Entry* FindLive(uint32_t cls, uint64_t ord) {
    for (Entry& e : live_) {
      if (e.cls == cls && e.ord == ord) return &e;
    }
    return nullptr;
  }

  // The class head (its oldest uncancelled entry) is what could be blocked;
  // its bank is the one whose fullness would hold the class back.
  bool BankRoomVisible(int c) const {
    uint64_t oldest = ~0ULL;
    uint64_t addr = 0;
    bool found = false;
    for (const Entry& e : live_) {
      if (e.resolved || e.cancelled) continue;
      if (ClsOf(e.master, e.pf) != static_cast<uint32_t>(c)) continue;
      if (e.admit < oldest) {
        oldest = e.admit;
        addr = e.addr;
        found = true;
      }
    }
    if (!found) return true;
    const uint32_t b = mem_.BankOf(addr);
    uint32_t cnt = 0;
    switch (b) {
      case 0: cnt = dut_->o_bankcnt0_o; break;
      case 1: cnt = dut_->o_bankcnt1_o; break;
      case 2: cnt = dut_->o_bankcnt2_o; break;
      default: cnt = dut_->o_bankcnt3_o; break;
    }
    return cnt < geo_bdepth_;
  }

  uint32_t Used(int c) const {
    switch (c) {
      case 0: return dut_->o_used0_o;
      case 1: return dut_->o_used1_o;
      case 2: return dut_->o_used2_o;
      default: return dut_->o_used3_o;
    }
  }
  uint32_t Pend(int c) const {
    switch (c) {
      case 0: return dut_->o_pend0_o;
      case 1: return dut_->o_pend1_o;
      case 2: return dut_->o_pend2_o;
      default: return dut_->o_pend3_o;
    }
  }
  uint32_t ClsGrant(int c) const {
    switch (c) {
      case 0: return dut_->o_clsgrant0_o;
      case 1: return dut_->o_clsgrant1_o;
      case 2: return dut_->o_clsgrant2_o;
      default: return dut_->o_clsgrant3_o;
    }
  }

  // -------------------------------------------------------------- the apply
  void Apply(const Observation& o, const Stim& s, uint64_t now) {
    // Admissions. The per-class ordinal is the entry's identity: it keys the
    // order queue, the service records and the resolution marks, so nothing
    // in the model depends on a storage index. Under any policy the k-th
    // admitted entry of a class is the same request (every consumer is
    // closed-loop over its own responses or paced by acceptances, so the
    // offer sequence per class is policy-independent) -- which is what makes
    // the data-identity comparison across policies well-defined.
    for (int m = 0; m < kMasters; m = m + 1) {
      if (s.valid[m] && o.ready[m]) {
        Entry e;
        const bool pf = s.pf && m == MA_DC;
        e.master = m;
        e.cls = ClsOf(m, pf);
        e.ord = ord_ctr_[e.cls];
        ord_ctr_[e.cls] = ord_ctr_[e.cls] + 1;
        e.tag = pf ? s.tag : 0;
        e.we = s.we[m];
        e.pf = pf;
        e.addr = s.addr[m];
        e.admit = now;
        live_.push_back(e);
        order_q_[e.cls].push_back(e.ord);
        driver_accepts_ = driver_accepts_ + 1;
      }
    }
    Require(dut_->o_accept_ctr_o == driver_accepts_, Where(),
            "admission: the DUT counted " + Dec(dut_->o_accept_ctr_o) + " acceptances, the "
            "driver " + Dec(driver_accepts_) + " (a duplicate or a lost admission)");

    // The external port's transaction, taken this edge. Its ownership proof is
    // built here, at the serialization point, by identity: the unique
    // unresolved entry whose (we, addr) matches the transaction on the wire.
    if (o.dmem_req_valid && o.dmem_req_ready) {
      Entry match;
      bool found = false;
      uint32_t matches = 0;
      for (const Entry& e : live_) {
        if (e.resolved || e.cancelled) continue;
        if (e.we == o.dmem_req_we && e.addr == o.dmem_req_addr) {
          match = e;
          found = true;
          matches = matches + 1;
        }
      }
      if (matches == 0) {
        for (const Entry& e : live_) {
          if (e.resolved || !e.cancelled) continue;
          if (e.we == o.dmem_req_we && e.addr == o.dmem_req_addr) {
            match = e;
            found = true;
            matches = matches + 1;
          }
        }
      }
      Require(matches == 1, Where(),
              "identity: the transaction in service matches " + Dec(matches) +
                  " unresolved live entries (live addresses must be unique)");
      Require(found, Where(), "identity: no live entry matches the transaction");
      SvcRec rec;
      rec.master = match.master;
      rec.cls = match.cls;
      rec.ord = match.ord;
      rec.pf = match.pf;
      rec.we = match.we;
      rec.tag = match.tag;
      rec.addr = o.dmem_req_addr;
      rec.admit = match.admit;
      rec.cancelled = match.cancelled;
      mem_.Accept(now, o.dmem_req_we, o.dmem_req_addr, o.dmem_req_wstrb,
                  o.dmem_req_wdata);
      rec.sample = mem_.rsp_rdata();
      service_.push_back(rec);
      mem_in_flight_ = true;
    }
    if (o.dmem_rsp_valid && o.dmem_rsp_ready) {
      mem_.Take();
      mem_in_flight_ = false;
    }
  }

  Vmosaic_qos_fabric_tb* dut_;
  mosaic::ClockDriver* clk_;
  uint64_t max_cycles_;
  std::string phase_ = "init";
  bool qos_en_ = true;
  MemModel mem_;

  uint64_t cycles_ = 0;
  uint64_t checks_ = 0;

  std::vector<Entry> live_;
  std::deque<uint64_t> order_q_[4];
  std::deque<SvcRec> service_;
  std::vector<RspRec> rsp_log_;
  bool mem_in_flight_ = false;
  bool expect_violation_ = false;

  uint64_t resolved_ = 0;
  uint64_t cancelled_resolved_ = 0;
  uint64_t cancelled_gone_ = 0;
  uint64_t driver_accepts_ = 0;
  uint64_t ord_ctr_[4] = {0, 0, 0, 0};

  bool win_init_ = false;
  uint32_t win_index_seen_ = 0;
  uint32_t win_grants_seen_ = 0;
  uint32_t win_charges_ = 0;
  bool win_pend_all_[4] = {true, true, true, true};
  bool win_room_all_[4] = {true, true, true, true};
  uint32_t win_used_last_[4] = {0, 0, 0, 0};
  uint32_t win_clsgrant_base_[4] = {0, 0, 0, 0};
  bool pre_pend_[4] = {false, false, false, false};
  bool last_pre_pend_[4] = {false, false, false, false};

  uint64_t wait_max_[4] = {0, 0, 0, 0};
  std::vector<uint64_t> waits_[4];
  bool walkd_answered_ = false;
  uint64_t walkd_first_wait_ = 0;

  uint32_t geo_window_ = 8;
  uint32_t geo_age_ = 32;
  uint32_t geo_dmax_ = 4;
  uint32_t geo_qdepth_ = 4;
  uint32_t geo_banks_ = 4;
  uint32_t geo_bdepth_ = 4;
  uint32_t quota_[4] = {1, 4, 1, 2};
  uint64_t bound_ = 0;
};

// ======================================================== the consumer program

// The consumers are the same machines under every policy: a walker cannot
// offer its next PTE read before the previous one returned (the addresses are
// chained through the data), the scalar chain advances only on its own
// responses, the vector stream paces on acceptances, and the prefetcher
// offers a line's beats back to back. That is what makes the naive-control
// comparison honest: the same program, only the selection rule differs.
class Consumers {
 public:
  static constexpr int kChainNodes = 48;
  static constexpr int kWalkDLen = 8;
  static constexpr int kWalkILen = 6;
  static constexpr int kVecBeats = 40;
  static constexpr int kPfLines = 40;
  static constexpr int kPfBeats = 4;

  void ResetProgram() {
    chain_idx_ = 0;
    chain_sub_ = 0;
    chain_addr_ = kChainBase;
    chain_link_ = 0;
    chain_waiting_ = false;
    wd_level_ = 0;
    wd_waiting_ = false;
    wi_level_ = 0;
    wi_waiting_ = false;
    vec_stores_ = 0;
    vec_loads_ = 0;
    pf_line_ = 0;
    pf_beat_ = 0;
    pf_offered_ = false;
    pf_cancel_pend_ = false;
    pf_cancel_tag_ = 0;
  }

  bool AllDone() const {
    return wd_level_ >= kWalkDLen && wi_level_ >= kWalkILen &&
           chain_idx_ >= kChainNodes && vec_loads_ >= kVecBeats &&
           pf_line_ >= kPfLines;
  }

  // One cycle of offers. The dc master carries the scalar chain and the
  // prefetch beats (at most one of them per cycle: the cache's demand has
  // the line path first, exactly as in the core).
  Harness::Stim Step() {
    Harness::Stim s;
    if (!ChainWaiting() && chain_idx_ < kChainNodes) {
      s.valid[MA_DC] = true;
      s.addr[MA_DC] = chain_sub_ == 0 ? chain_addr_ : chain_addr_ + 8u;
      s.pf = false;
    }
    if (s.valid[MA_DC]) return s;  // demand first
    if (pf_cancel_pend_) {
      // A cancel cycle: the withdrawal goes out, nothing is offered on dc.
      s.cancel = true;
      s.cancel_tag = pf_cancel_tag_;
      pf_cancel_pend_ = false;
      return s;
    }
    if (!wd_waiting_ && wd_level_ < kWalkDLen) {
      s.valid[MA_WALKD] = true;
      s.addr[MA_WALKD] = kWalkDBase + 8u * static_cast<uint64_t>(wd_level_);
    }
    if (!wi_waiting_ && wi_level_ < kWalkILen) {
      s.valid[MA_WALKI] = true;
      s.addr[MA_WALKI] = kWalkIBase + 8u * static_cast<uint64_t>(wi_level_);
    }
    if (vec_stores_ < kVecBeats) {
      s.valid[MA_VEC] = true;
      s.we[MA_VEC] = true;
      s.addr[MA_VEC] = kVecBase + 0x18u + 32u * static_cast<uint64_t>(vec_stores_);
      s.wstrb[MA_VEC] = 0xff;
      s.wdata[MA_VEC] = 0xBEEF000000000000ull + 0x10000ull * vec_stores_ + 0xC0ull;
    } else if (vec_loads_ < kVecBeats) {
      s.valid[MA_VEC] = true;
      s.addr[MA_VEC] = kVecBase + 0x18u + 32u * static_cast<uint64_t>(vec_loads_);
    }
    if (pf_line_ < kPfLines && !pf_offered_) {
      s.valid[MA_DC] = true;
      s.pf = true;
      s.addr[MA_DC] = kPfBase + 32u * static_cast<uint64_t>(pf_line_) +
                      8u * static_cast<uint64_t>(pf_beat_);
      s.tag = static_cast<uint8_t>(pf_line_ & 0xffu);
    }
    return s;
  }

  void OnAccepted(const Harness::Stim& s, const Harness::Observation& o) {
    if (s.valid[MA_WALKD] && o.ready[MA_WALKD]) wd_waiting_ = true;
    if (s.valid[MA_WALKI] && o.ready[MA_WALKI]) wi_waiting_ = true;
    if (s.valid[MA_DC] && o.ready[MA_DC] && !s.pf) {
      chain_waiting_ = true;
    }
    if (s.valid[MA_VEC] && o.ready[MA_VEC]) {
      if (s.we[MA_VEC]) {
        vec_stores_ = vec_stores_ + 1;
      } else {
        vec_loads_ = vec_loads_ + 1;
      }
    }
  }

  void OnResponse(int master, bool pf, uint64_t rdata) {
    if (master == MA_WALKD) {
      wd_waiting_ = false;
      wd_level_ = wd_level_ + 1;
    } else if (master == MA_WALKI) {
      wi_waiting_ = false;
      wi_level_ = wi_level_ + 1;
    } else if (master == MA_DC && !pf) {
      // The dependent chain: the link load's *data* is the next node's
      // address; the payload load completes the node. The chain advances only
      // on its own responses -- that is what makes it dependent.
      chain_waiting_ = false;
      if (chain_sub_ == 0) {
        chain_link_ = rdata;
        chain_sub_ = 1;
      } else {
        chain_sub_ = 0;
        chain_idx_ = chain_idx_ + 1;
        chain_addr_ = chain_link_;  // the loaded link is the next address
      }
    }
    // A pf response advances nothing: the beats are acceptance-paced.
  }

  // Cancellation schedule: every 4th line (line index 2, 6, 10, ...) is
  // withdrawn once its first two beats are accepted -- its later beats are
  // queued or not yet offered. The driver issues the withdrawal on the next
  // cycle, offering nothing on dc, so a cancellation never marks a
  // same-cycle acceptance.
  bool ArmCancel(uint8_t* tag_out) {
    if (pf_beat_ == 2 && (pf_line_ % 4) == 2 && pf_line_ < kPfLines) {
      *tag_out = static_cast<uint8_t>(pf_line_ & 0xffu);
      return true;
    }
    return false;
  }
  void PendCancel(uint8_t tag) {
    pf_cancel_pend_ = true;
    pf_cancel_tag_ = tag;
  }
  bool cancel_pending() const { return pf_cancel_pend_; }
  uint8_t pending_tag() const { return pf_cancel_tag_; }

  void OnPfAccepted() {
    pf_offered_ = false;
    pf_beat_ = pf_beat_ + 1;
    if (pf_beat_ == kPfBeats) {
      pf_beat_ = 0;
      pf_line_ = pf_line_ + 1;
    }
  }
  // The line was withdrawn: its remaining beats are never offered; the id is
  // dead. (Reuse of the id is exercised in the directed cancel phase.)
  void OnCancelled() {
    pf_offered_ = false;
    pf_cancel_pend_ = false;
    pf_beat_ = 0;
    pf_line_ = pf_line_ + 1;
  }

  bool ChainWaiting() const { return chain_waiting_; }

 private:
  int chain_idx_ = 0;
  int chain_sub_ = 0;
  uint64_t chain_addr_ = kChainBase;
  uint64_t chain_link_ = 0;
  bool chain_waiting_ = false;
  int wd_level_ = 0;
  bool wd_waiting_ = false;
  int wi_level_ = 0;
  bool wi_waiting_ = false;
  int vec_stores_ = 0;
  int vec_loads_ = 0;
  int pf_line_ = 0;
  int pf_beat_ = 0;
  bool pf_offered_ = false;
  bool pf_cancel_pend_ = false;
  uint8_t pf_cancel_tag_ = 0;
};

// Seed the memory image the consumers read: the PTE chains, the scalar
// chain's links and payloads. The vector region is written by the vector
// stores themselves; prefetch lines are never written.
void SeedMemory(MemModel& mem) {
  uint8_t* m = mem.bytes();
  for (int j = 0; j < 7; j = j + 1) {
    const uint64_t v = kWalkDBase + 8u * (j + 1);
    for (uint32_t b = 0; b < 8; b = b + 1) {
      m[kWalkDBase + 8u * j + b] = static_cast<uint8_t>((v >> (8 * b)) & 0xffu);
    }
  }
  for (uint32_t b = 0; b < 8; b = b + 1) m[kWalkDBase + 8u * 7 + b] = 0;
  for (int j = 0; j < 5; j = j + 1) {
    const uint64_t v = kWalkIBase + 8u * (j + 1);
    for (uint32_t b = 0; b < 8; b = b + 1) {
      m[kWalkIBase + 8u * j + b] = static_cast<uint8_t>((v >> (8 * b)) & 0xffu);
    }
  }
  for (uint32_t b = 0; b < 8; b = b + 1) m[kWalkIBase + 8u * 5 + b] = 0;
  for (int i = 0; i < Consumers::kChainNodes; i = i + 1) {
    const uint64_t link = (i + 1 < Consumers::kChainNodes)
                              ? (kChainBase + 16u * (i + 1))
                              : 0;
    const uint64_t magic = 0xA5C3000000000000ull + 0x100ull * i;
    const uint64_t base = kChainBase + 16u * static_cast<uint64_t>(i);
    for (uint32_t b = 0; b < 8; b = b + 1) {
      m[base + b] = static_cast<uint8_t>((link >> (8 * b)) & 0xffu);
      m[base + 8u + b] = static_cast<uint8_t>((magic >> (8 * b)) & 0xffu);
    }
  }
}

// One pass of the full consumer program. The chain's link loads double as the
// bytes proof: the link value the *memory* returned is what the chain follows.
void ProcessResponses(const Harness::Observation& o, Consumers& cons) {
  for (int m = 0; m < kMasters; m = m + 1) {
    if (o.rsp_valid[m]) {
      const bool pf = (m == MA_DC) && o.rsp_pf;
      cons.OnResponse(m, pf, o.rsp_rdata[m]);
    }
  }
}

uint64_t RunMixed(Harness* h, Consumers& cons, bool with_cancels, uint64_t guard) {
  cons.ResetProgram();
  uint64_t t = 0;
  while (!cons.AllDone() || h->LiveUnresolved() > 0) {
    Require(t++ < guard, h->Where(), "the mixed run exceeded its cycle guard");
    if (with_cancels && cons.cancel_pending()) {
      // The withdrawal goes out alone: nothing is offered on dc this cycle,
      // so a cancellation can never mark a same-cycle acceptance.
      Harness::Stim c;
      c.cancel = true;
      c.cancel_tag = cons.pending_tag();
      const Harness::Observation o = h->Cycle(c);
      ProcessResponses(o, cons);
      h->MarkCancelled(cons.pending_tag());
      cons.OnCancelled();
      continue;
    }
    const Harness::Stim s = cons.Step();
    const Harness::Observation o = h->Cycle(s);
    ProcessResponses(o, cons);
    bool any_accepted = false;
    for (int m = 0; m < kMasters; m = m + 1) {
      if (s.valid[m] && o.ready[m]) {
        any_accepted = true;
        if (m == MA_DC && s.pf) {
          cons.OnPfAccepted();
          uint8_t tag = 0;
          if (with_cancels && cons.ArmCancel(&tag)) cons.PendCancel(tag);
        }
      }
    }
    if (any_accepted) {
      cons.OnAccepted(s, o);
    }
  }
  return t;
}

// ================================================================ the phases

void PhaseGeometry(Harness* h, mosaic::Reporter* rep) {
  h->Phase("geometry");
  h->Reset(4);
  Require(h->bound() > h->geo(1), "geometry", "the declared bound collapsed");
  Require(h->geo(4) == 4 && h->geo(0) == 8, "geometry",
          "the DUT's bank geometry is not the one this driver models");
  std::printf("  [geo]   quotas W/SC/PF/BK = %u/%u/%u/%u, age=%u dmax=%u, bound=%llu\n",
              h->quota(0), h->quota(1), h->quota(2), h->quota(3), h->geo(1), h->geo(2),
              static_cast<unsigned long long>(h->bound()));
  rep->Check(true, "geometry: the policy's read-back is the policy this driver drives; "
                   "the waiting bound is computed from the DUT's own constants");
}

// ------------------------------------------------------------ 2. mixed proof

void PhaseMixed(Harness* h, Consumers& cons, mosaic::Reporter* rep) {
  h->Phase("mixed");
  h->SetPolicy(true);
  h->Reset(4);
  SeedMemory(h->mem());
  const uint64_t taken = RunMixed(h, cons, /*with_cancels=*/true, 40000);
  h->FinishPhase(/*check_max=*/true);

  // The hotspot: the vector stream all landed in bank 3, the slow one -- the
  // busy stretches came from the banks, and every wait was still within the
  // declared bound (checked per request above), maximums included.
  Require(h->BankSvc(3) > h->BankSvc(0) && h->BankSvc(3) > h->BankSvc(1) &&
              h->BankSvc(3) > h->BankSvc(2),
          "mixed", "the hotspot bank did not dominate the service counts");
  Require(h->BankMaxW(3) > 0, "mixed", "the hotspot bank never queued an entry");

  for (int c = 0; c < 4; c = c + 1) {
    std::printf("  [wait]  %-8s n=%llu p50=%llu p99=%llu max=%llu (bound %llu)\n",
                ClsName(c), static_cast<unsigned long long>(h->wait_count_of(c)),
                static_cast<unsigned long long>(h->WaitPercentile(c, 50)),
                static_cast<unsigned long long>(h->WaitPercentile(c, 99)),
                static_cast<unsigned long long>(h->wait_max_of(c)),
                static_cast<unsigned long long>(h->bound()));
  }
  std::printf("  [mixed] cycles=%llu hotspot bank svc=%u/%u/%u/%u\n",
              static_cast<unsigned long long>(taken), h->BankSvc(0), h->BankSvc(1),
              h->BankSvc(2), h->BankSvc(3));
  rep->Check(true, "mixed: the finite hotspot run (dependent scalar chain, two "
                   "walkers, vector stream, prefetch lines with mid-line "
                   "cancellations) completed with every wait within the declared "
                   "bound, every byte correct, per-class order held, no lost or "
                   "duplicated entry, and the hotspot bank visibly the busiest");
}

// --------------------------------------------------------- 3. directed cancel

// Offer one prefetch beat until the dc master takes it.
void OfferPfBeat(Harness* h, uint8_t tag, int beat, bool* accepted) {
  Harness::Stim s;
  s.valid[MA_DC] = true;
  s.pf = true;
  s.tag = tag;
  s.addr[MA_DC] = kPfBase + 32ull * tag + 8ull * beat;
  uint64_t guard = 0;
  while (true) {
    Require(guard++ < 5000, h->Where(), "the pf beat was never accepted");
    const Harness::Observation o = h->Cycle(s);
    if (o.ready[MA_DC]) {
      *accepted = true;
      return;
    }
  }
}

// One withdrawal cycle: nothing else is offered on dc.
Harness::Observation CancelLine(Harness* h, uint8_t tag) {
  Harness::Stim s;
  s.cancel = true;
  s.cancel_tag = tag;
  const Harness::Observation o = h->Cycle(s);
  h->MarkCancelled(tag);
  return o;
}

uint64_t CountPfRsp(const std::vector<RspRec>& log, size_t from, uint8_t tag) {
  uint64_t n = 0;
  for (size_t i = from; i < log.size(); i = i + 1) {
    if (log[i].cls == CLS_PF && log[i].tag == tag) n = n + 1;
  }
  return n;
}

void PhaseCancel(Harness* h, mosaic::Reporter* rep) {
  h->Phase("directed:cancel");
  h->SetPolicy(true);
  h->Reset(4);
  SeedMemory(h->mem());

  // (a) Two beats accepted, then the line withdrawn: at most the one beat
  // already in service answers; the queued one is removed and never answers.
  bool acc0 = false;
  bool acc1 = false;
  OfferPfBeat(h, 0x21, 0, &acc0);
  OfferPfBeat(h, 0x21, 1, &acc1);
  Require(acc0 && acc1, "directed:cancel", "the line's first two beats were not both accepted");
  const size_t log0 = h->rsp_log().size();
  (void)CancelLine(h, 0x21);
  h->Drain(h->Where(), 20000);
  h->FinishPhase(false);
  const uint64_t n21 = CountPfRsp(h->rsp_log(), log0, 0x21);
  Require(n21 <= 1, "directed:cancel",
          "the cancelled line produced " + Dec(n21) +
              " responses; at most the one in-service beat may answer");

  // (b) An unaccepted withdrawal (no live entry carries the tag) changes
  // nothing: no removal, no response, no counter movement.
  const Harness::Observation before = CancelLine(h, 0xEE);
  h->Drain(h->Where(), 100);
  const Harness::Observation after = h->Cycle(Harness::Stim());
  Require(after.cancel_ctr == before.cancel_ctr && after.drain_ctr == before.drain_ctr,
          "directed:cancel", "a withdrawal with no match moved the removal counters");

  // (c) The id is reused only after the line resolved: four beats under the
  // reused tag, all four answered, in order.
  const size_t log1 = h->rsp_log().size();
  for (int b = 0; b < 4; b = b + 1) {
    bool acc = false;
    OfferPfBeat(h, 0x21, b, &acc);
    Require(acc, "directed:cancel", "a reused-id beat was refused");
  }
  h->Drain(h->Where(), 20000);
  Require(CountPfRsp(h->rsp_log(), log1, 0x21) == 4, "directed:cancel",
          "the reused id's four beats did not all answer");
  h->FinishPhase(false);

  // (d) Same-tag burst until the PREFETCH class queue visibly refuses: at that
  // refusal the queue holds QDEPTH unresolved beats of ONE tag (a cancelled
  // line whose beats queued together). A shipping withdrawal removes all of
  // them (and every bank-resident match), so at most the one beat already in
  // service answers afterwards; a withdrawal that removes only the oldest
  // matching entry leaks the rest into service, and they answer -- the
  // cancelled/reused-id defect, caught by count.
  bool refused = false;
  int filled = 0;
  {
    const uint8_t tag = 0x40;
    uint64_t guard = 0;
    while (!refused && filled < 24) {
      Require(guard++ < 8000, h->Where(), "the queue never refused a beat");
      Harness::Stim s;
      s.valid[MA_DC] = true;
      s.pf = true;
      s.tag = tag;
      s.addr[MA_DC] = kPfBase + 32ull * tag + 8ull * static_cast<uint64_t>(filled);
      const Harness::Observation o = h->Cycle(s);
      if (o.ready[MA_DC]) {
        filled = filled + 1;
      } else {
        refused = true;
      }
    }
  }
  Require(refused, "directed:cancel", "the queue never refused a beat");
  const size_t logc = h->rsp_log().size();
  (void)CancelLine(h, 0x40);
  h->Drain(h->Where(), 40000);
  const uint64_t n_after = CountPfRsp(h->rsp_log(), logc, 0x40);
  Require(n_after <= 1, "directed:cancel",
          "the cancelled line produced " + Dec(n_after) +
              " responses after the withdrawal; at most the one beat already in "
              "service may answer, so a withdrawal that removed only the oldest "
              "matching entry leaked cancelled beats into service");
  h->FinishPhase(true);

  std::printf("  [cancel] line-cancel, no-match, reuse-after-drain, full-queue\n");
  rep->Check(true, "cancellation: a cancelled line's queued beats are removed unserved "
                   "and never presented, the in-service beat completes exactly once, "
                   "an unaccepted withdrawal changes nothing, the id is reused only "
                   "after resolution, and removed + delivered partition the accepted set");
}

// ------------------------------------------------------------- 4. assumption

void PhaseAssumption(Harness* h, mosaic::Reporter* rep) {
  h->Phase("directed:assumption");
  h->SetPolicy(true);
  h->Reset(4);
  SeedMemory(h->mem());

  // Hold the port's response far past D_MAX while work is pending: the DUT
  // must report the violation, stickily, instead of quietly absorbing it into
  // a fairness bound.
  h->mem().SetHoldExtra(12);
  h->ExpectViolation(true);
  Harness::Stim s;
  s.valid[MA_DC] = true;
  s.addr[MA_DC] = kChainBase;
  bool accepted = false;
  uint64_t guard = 0;
  while (!accepted) {
    Require(guard++ < 200, h->Where(), "the walk was never admitted");
    const Harness::Observation o = h->Cycle(s);
    if (o.ready[MA_DC]) accepted = true;
  }
  s = Harness::Stim();
  bool viol = false;
  guard = 0;
  while (!viol) {
    Require(guard++ < 200, h->Where(), "the violation was never reported");
    const Harness::Observation o = h->Cycle(s);
    viol = o.viol;
  }
  h->mem().SetHoldExtra(0);
  h->Drain(h->Where(), 5000);
  Require(h->Cycle(s).busy_run_max >= 8, "directed:assumption",
          "the busy-run monitor did not grow past D_MAX while the port was held");
  h->ExpectViolation(false);
  h->Reset(4);  // the flag is sticky until reset; later phases need it clear
  std::printf("  [assume] sticky violation reported, busy_run_max past D_MAX\n");
  rep->Check(true, "assumption: a port held past the declared bound is reported as an "
                   "assumption violation, not as a bound");
}

// ------------------------------------------------------------ 5. naive control

void PhaseNaive(Harness* h, Consumers& cons, mosaic::Reporter* rep) {
  h->Phase("naive");
  h->SetPolicy(false);
  h->Reset(4);
  SeedMemory(h->mem());
  const uint64_t taken = RunMixed(h, cons, /*with_cancels=*/false, 60000);
  h->FinishPhase(false);

  // The fail mode, measured: under the throughput-first rule the walkers
  // wait past the declared policy bound behind sustained bulk and prefetch.
  const uint64_t walk_max = h->wait_max_of(CLS_WALK);
  Require(walk_max > h->bound(), "naive",
          "the naive run did not reach the card's fail mode: the walkers were never "
          "starved past the declared bound (" + Dec(walk_max) + " <= " + Dec(h->bound()) +
          "), so the stimulus cannot distinguish the policies");
  std::printf("  [naive] cycles=%llu walk max wait=%llu > bound=%llu (fail mode reached)\n",
              static_cast<unsigned long long>(taken),
              static_cast<unsigned long long>(walk_max),
              static_cast<unsigned long long>(h->bound()));
  rep->Check(true, "naive: the same program under the throughput-first rule starves the "
                   "walkers past the declared bound -- the stimulus provably reaches the "
                   "fail mode the shipping rule prevents");
}

// --------------------------------------------------------- 6. data identity

void PhaseDataIdentity(Harness* h, Consumers& cons, mosaic::Reporter* rep) {
  std::map<uint64_t, uint64_t> off_map;
  std::vector<uint8_t> off_img;
  std::vector<RspRec> off_log;

  h->Phase("data_identity:off");
  h->SetPolicy(false);
  h->Reset(4);
  SeedMemory(h->mem());
  (void)RunMixed(h, cons, false, 60000);
  h->FinishPhase(false);
  for (const RspRec& r : h->rsp_log()) {
    if (!r.we) {
      const uint64_t key = (static_cast<uint64_t>(r.cls) << 40) | r.ord;
      off_map[key] = r.rdata;
    }
  }
  off_img.assign(h->mem().bytes(), h->mem().bytes() + kMemSize);
  off_log = h->rsp_log();

  h->Phase("data_identity:on");
  h->SetPolicy(true);
  h->Reset(4);
  SeedMemory(h->mem());
  (void)RunMixed(h, cons, false, 60000);
  h->FinishPhase(false);
  std::map<uint64_t, uint64_t> on_map;
  for (const RspRec& r : h->rsp_log()) {
    if (!r.we) {
      const uint64_t key = (static_cast<uint64_t>(r.cls) << 40) | r.ord;
      on_map[key] = r.rdata;
    }
  }
  const std::vector<uint8_t> on_img(h->mem().bytes(), h->mem().bytes() + kMemSize);
  const std::vector<RspRec>& on_log = h->rsp_log();

  Require(off_map.size() == on_map.size(), "data_identity",
          "the two policies resolved different numbers of loads (" + Dec(off_map.size()) +
              " vs " + Dec(on_map.size()) + ")");
  for (const auto& kv : off_map) {
    const auto it = on_map.find(kv.first);
    Require(it != on_map.end() && it->second == kv.second, "data_identity",
            "the load (class " + std::string(ClsName(
                                     static_cast<uint32_t>(kv.first >> 40))) +
                ", ordinal " + Dec(kv.first & ((1ull << 40) - 1)) + ") returned " +
                Hex64(it == on_map.end() ? 0 : it->second) + " with the policy on and " +
                Hex64(kv.second) + " with it off");
  }
  Require(off_img == on_img, "data_identity", "the final memory image differs");
  bool schedules_differ = off_log.size() != on_log.size();
  if (!schedules_differ) {
    for (size_t i = 0; i < off_log.size(); i = i + 1) {
      if (off_log[i].cycle != on_log[i].cycle || off_log[i].cls != on_log[i].cls ||
          off_log[i].ord != on_log[i].ord || off_log[i].master != on_log[i].master) {
        schedules_differ = true;
        break;
      }
    }
  }
  Require(schedules_differ, "data_identity",
          "the two schedules are identical, so the stimulus cannot distinguish "
          "the policies");
  std::printf("  [ident] loads=%llu image identical; schedules differ (off=%llu, "
              "on=%llu responses)\n",
              static_cast<unsigned long long>(off_map.size()),
              static_cast<unsigned long long>(off_log.size()),
              static_cast<unsigned long long>(on_log.size()));
  rep->Check(true, "data identity: the same consumer program returns identical bytes per "
                   "request and lands an identical memory image under both policies -- a "
                   "scheduling choice changes when, never what");
}

// ------------------------------------------------------------ 7. determinism

void PhaseDeterminism(Harness* h, Consumers& cons, mosaic::Reporter* rep, uint64_t seed) {
  (void)seed;  // the consumer program is closed-loop and seed-independent
  h->Phase("determinism");
  h->SetPolicy(true);
  h->Reset(4);
  SeedMemory(h->mem());
  RunMixed(h, cons, false, 40000);
  const std::vector<RspRec> a = h->rsp_log();

  h->Phase("determinism");
  h->Reset(4);
  SeedMemory(h->mem());
  RunMixed(h, cons, false, 40000);
  const std::vector<RspRec> b = h->rsp_log();

  Require(a.size() == b.size(), "determinism",
          "run A produced " + Dec(a.size()) + " responses, run B " + Dec(b.size()));
  for (size_t i = 0; i < a.size(); i = i + 1) {
    Require(a[i].cycle == b[i].cycle && a[i].master == b[i].master &&
                a[i].cls == b[i].cls && a[i].ord == b[i].ord && a[i].tag == b[i].tag &&
                a[i].rdata == b[i].rdata,
            "determinism",
            "response " + Dec(i) + " differs: A(cycle " + Dec(a[i].cycle) + ", class " +
                ClsName(a[i].cls) + ", ordinal " + Dec(a[i].ord) + ") vs B(cycle " +
                Dec(b[i].cycle) + ", class " + ClsName(b[i].cls) + ", ordinal " +
                Dec(b[i].ord) + ")");
  }
  std::printf("  [det]   responses=%llu reproduced exactly\n",
              static_cast<unsigned long long>(a.size()));
  rep->Check(true, "determinism: the same program and seed reproduce the whole response "
                   "sequence exactly");
}

}  // namespace

// ============================================================================
// main
// ============================================================================

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  mosaic::Reporter reporter(options, std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_qos_fabric_tb dut;
  Harness harness(&dut, &clk, options.max_cycles);
  Consumers consumers;

  std::string detail;
  bool passed = true;
  try {
    PhaseGeometry(&harness, &reporter);
    PhaseCancel(&harness, &reporter);
    PhaseAssumption(&harness, &reporter);
    PhaseMixed(&harness, consumers, &reporter);
    PhaseNaive(&harness, consumers, &reporter);
    PhaseDataIdentity(&harness, consumers, &reporter);
    PhaseDeterminism(&harness, consumers, &reporter, options.seed);

    detail = "the memory QoS fabric composition holds: " +
             Dec(harness.checks()) + " per-cycle checks over " +
             Dec(harness.cycles()) + " cycles";
  } catch (const Failure& f) {
    reporter.Mismatch(f.what, "contract holds", "contract violated");
    passed = false;
    detail = "contract violated after " + Dec(harness.checks()) + " checks: " + f.what;
  }

  dut.final();
  reporter.Check(passed, "no contract violation in any phase");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
