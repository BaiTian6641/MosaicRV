// ============================================================================
// tb_core_nemu.cpp -- DUT capture driver for the NEMU reference difftest
// (NemuDutReferenceAdapter; parent case family nemu.difftest_capture).
//
// This testbench is deliberately NOT a verdict. It is the capture half of a
// differential pair: it runs one real MosaicRV core (the integrated
// mosaic_core behind sim/tb/mosaic_core_tb.sv, exactly the machine the
// registered vec.selfcheck_corpus / core.corpus cases run) over one existing
// immutable ELF, and it writes everything the host-side differential driver
// (tools/run_nemu_difftest.py) needs to hold the same program against the
// pinned NEMU reference in the x86_64 guest:
//
//   * <out>/capture.json  -- the run's architectural evidence: termination,
//                            tohost, signature words, geometry, the ELF's
//                            loadable segments, and READBACK WINDOWS: the
//                            final bytes of every RAM window the program
//                            could have touched (segment spans + the frozen
//                            test protocol words). This is the DUT side of
//                            the memory-effect comparison.
//   * <out>/events.bin    -- the canonical per-event architectural stream,
//                            one mosaic::EventRecord (schema v2,
//                            sim/common/event_codec.h) per retired
//                            instruction or trap, little-endian, schema
//                            header first. This is the frozen interface, not
//                            a private format.
//   * <out>/events.txt    -- the same records in the codec's canonical text
//                            form, one line per event, for a human diff.
//
// What this driver does NOT do (explicit, not silent):
//   * It does not compare the DUT against anything. PASS here means "the run
//     reached a defined termination and a complete capture was written", not
//     "the DUT is correct".
//   * It does not preload the program's expected results anywhere. The ELFs
//     it runs are existing files used as inputs, never mutated.
//   * The core's interrupt inputs (irq_soft/timer/ext, mtime) are tied low
//     for the whole run and the fact is recorded: the difftest intersection
//     is deterministic, interrupt-free bare metal, and a later interrupt
//     replay must state its own environment rule instead of inheriting this
//     one.
//   * Vector register-file contents are not captured: mosaic_vrf has no
//     read-all port (the interface gap the reference-integration scout
//     named), so vector state can only be compared at the memory/signature
//     level. The capture says so in "limits" instead of implying otherwise.
//
// The harness driving pattern is vec.selfcheck_corpus's (imem word responses,
// DataMem's endpoint protocol, BusResetGate reset traffic rule, progress
// stall rule); it is repeated here rather than invented differently, so a
// difference between this capture and the registered cases cannot come from
// the harness.
// ============================================================================

#include <verilated.h>

#include <sys/stat.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <fstream>
#include <map>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"
#include "elf_loader.h"
#include "event_codec.h"
#include "memory_model.h"
#include "mem_ref.h"
#include "mosaic_platform.h"
#include "sim_common.h"

namespace {

constexpr int kResetCycles = 4;      // vec.selfcheck_corpus's reset rule
constexpr int kSettleCycles = 64;    // enough post-tohost cycles for the park
                                     // loop to retire, so the replay's final
                                     // pc transition has an observed value
constexpr uint64_t kStallCycles = 200000;
// No event cap: the corpus crt0 legitimately zero-fills 25728 bytes of
// NOLOAD regions at four retire events per byte (~103K events) before main
// runs (tests/programs/src/crt0.S step 4), and the registered p0 ELF
// consumers (tb_core_corpus: 4M-cycle bound, unbounded event tap) carry no
// such bound. This capture is bounded exactly where they are: --max-cycles
// and the progress-stall rule.

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& what) { throw Failure{what}; }

std::string U64(uint64_t value) { return mosaic::Hex(value); }
std::string Dec(uint64_t value) { return std::to_string(value); }

// Verilator hands a wide port over as a VlWide indexed in 32-bit words, two
// per 64-bit lane; narrow ports arrive as plain scalars. Same helper as the
// corpus/event harnesses.
template <typename Wide>
uint64_t PayloadLane(const Wide& wide, uint32_t lane) {
  return static_cast<uint64_t>(wide[lane * 2]) |
         (static_cast<uint64_t>(wide[lane * 2 + 1]) << 32);
}
uint64_t PayloadLane(uint64_t value, uint32_t /*lane*/) { return value; }

// ---------------------------------------------------------------------------
// Minimal JSON emission (fixed field order; escaping rules as sim_common's).
// ---------------------------------------------------------------------------
std::string JsonEscape(const std::string& text) {
  std::string out;
  for (char c : text) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default: out.push_back(c);
    }
  }
  return out;
}
std::string Quoted(const std::string& text) { return "\"" + JsonEscape(text) + "\""; }
std::string HexJson(uint64_t value) { return Quoted(U64(value)); }
std::string Bool(bool value) { return value ? "true" : "false"; }

std::string Base64Encode(const std::vector<uint8_t>& bytes) {
  static const char kAlphabet[] =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  out.reserve((bytes.size() + 2) / 3 * 4);
  size_t i = 0;
  while (i + 2 < bytes.size()) {
    const uint32_t triple = (static_cast<uint32_t>(bytes[i]) << 16) |
                            (static_cast<uint32_t>(bytes[i + 1]) << 8) |
                            bytes[i + 2];
    out.push_back(kAlphabet[(triple >> 18) & 0x3F]);
    out.push_back(kAlphabet[(triple >> 12) & 0x3F]);
    out.push_back(kAlphabet[(triple >> 6) & 0x3F]);
    out.push_back(kAlphabet[triple & 0x3F]);
    i += 3;
  }
  const size_t rem = bytes.size() - i;
  if (rem == 1) {
    const uint32_t triple = static_cast<uint32_t>(bytes[i]) << 16;
    out.push_back(kAlphabet[(triple >> 18) & 0x3F]);
    out.push_back(kAlphabet[(triple >> 12) & 0x3F]);
    out += "==";
  } else if (rem == 2) {
    const uint32_t triple = (static_cast<uint32_t>(bytes[i]) << 16) |
                            (static_cast<uint32_t>(bytes[i + 1]) << 8);
    out.push_back(kAlphabet[(triple >> 18) & 0x3F]);
    out.push_back(kAlphabet[(triple >> 12) & 0x3F]);
    out.push_back(kAlphabet[(triple >> 6) & 0x3F]);
    out += "=";
  }
  return out;
}

// ---------------------------------------------------------------------------
// The program image: an existing immutable ELF, loaded read-only.
// ---------------------------------------------------------------------------
class ProgImage {
 public:
  bool Load(const std::string& path, std::string* detail) {
    const mosaic::LoadStatus status = mosaic::LoadElf(path, &elf_, detail);
    if (status != mosaic::LoadStatus::kOk) {
      *detail = std::string("ELF refused: ") + mosaic::LoadStatusName(status) +
                ": " + *detail;
      return false;
    }
    entry_ = elf_.entry;
    for (const mosaic::Segment& seg : elf_.segments) {
      // Whole-word map including any trailing partial word: a segment whose
      // memsz is not a multiple of 4 (a trailing compressed instruction) is
      // still fetched as a word, zero-filled beyond the segment -- matching
      // what the reference received from the same ELF bytes.
      const uint64_t words = (seg.memsz + 3) / 4;
      for (uint64_t w = 0; w < words; w++) {
        const uint64_t off = w * 4;
        uint32_t word = 0;
        for (uint64_t b = 0; b < 4; b++) {
          if (off + b < seg.filesz) {
            word |= static_cast<uint32_t>(seg.data[off + b]) << (8 * b);
          }
        }
        words_[seg.vaddr + off] = word;
      }
    }
    if (words_.empty()) {
      *detail = "the image has no words";
      return false;
    }
    return true;
  }

  uint32_t Word(uint64_t addr) const {
    auto it = words_.find(addr);
    if (it == words_.end()) return 0x00000073u;  // ECALL: a runaway fetch stops
    return it->second;
  }

  uint64_t entry() const { return entry_; }
  const mosaic::Image& elf() const { return elf_; }

 private:
  std::map<uint64_t, uint32_t> words_;
  mosaic::Image elf_;
  uint64_t entry_ = 0;
};

// ---------------------------------------------------------------------------
// Instruction memory: one-cycle handshake, one response per accepted request
// (the fetch unit's credit rule), exactly as the corpus harness serves it.
// ---------------------------------------------------------------------------
class Imem {
 public:
  struct Request {
    uint64_t addr = 0;
    uint32_t id = 0;
    uint32_t epoch = 0;
  };

  explicit Imem(const ProgImage* img) : img_(img) {}

  void Reset() {
    inflight_.clear();
    ready_.clear();
  }

  bool HasResponse() const { return !ready_.empty(); }
  const Request& Response() const { return ready_.front(); }
  uint32_t ResponseWord() const { return img_->Word(ready_.front().addr); }

  void Accept(uint64_t addr, uint32_t id, uint32_t epoch) {
    Entry entry;
    entry.req.addr = addr;
    entry.req.id = id;
    entry.req.epoch = epoch;
    entry.left = 1;
    inflight_.push_back(entry);
  }

  void PopResponse() { ready_.pop_front(); }

  void Advance() {
    for (size_t i = 0; i < inflight_.size();) {
      if (--inflight_[i].left == 0) {
        ready_.push_back(inflight_[i].req);
        inflight_.erase(inflight_.begin() + static_cast<long>(i));
      } else {
        ++i;
      }
    }
  }

 private:
  struct Entry {
    Request req;
    int left = 0;
  };
  const ProgImage* img_;
  std::deque<Entry> inflight_;
  std::deque<Request> ready_;
};

// ---------------------------------------------------------------------------
// One captured architectural event: field-for-field the ev_* ports, converted
// into a mosaic::EventRecord so the canonical codec owns the wire format.
// ---------------------------------------------------------------------------
struct VectorStoreBeat {
  uint64_t address;
  uint64_t data;
  uint8_t mask;
};

bool IsVectorStore(uint32_t insn) {
  const uint32_t width = (insn >> 12) & 7u;
  return (insn & 0x7fu) == 0x27u &&
      (width == 0 || width == 5 || width == 6 || width == 7);
}

struct CapEvent {
  uint8_t seq = 0;            // retire_seq, truncated to the schema's 8 bits
  uint64_t cycle = 0;
  bool is_trap = false;
  uint64_t pc = 0;            // pc_before
  uint64_t pc_after = 0;      // backfilled from the retire order; last = 0
  uint32_t insn_bits = 0;
  uint8_t insn_len = 0;
  uint64_t rob_id = 0;
  bool has_rd = false;
  uint8_t rd = 0;
  uint64_t rd_value = 0;
  bool csr_we = false;
  uint16_t csr_addr = 0;
  uint64_t csr_value = 0;
  bool is_store = false;
  uint64_t store_addr = 0;
  uint64_t store_data = 0;
  uint8_t store_size_code = 0;
  uint64_t trap_cause = 0;
  uint64_t trap_tval = 0;
  uint64_t trap_epc = 0;
  size_t vector_store_begin = 0;
  size_t vector_store_count = 0;
};

mosaic::EventRecord ToRecord(const CapEvent& event) {
  mosaic::EventRecord record{};
  std::memset(&record, 0, sizeof(record));
  record.retire_seq = event.seq;
  record.hart_id = 0;
  record.cycle = event.cycle;
  record.kind = static_cast<uint8_t>(event.is_trap ? mosaic::kEventKindTRAP
                                                   : mosaic::kEventKindRETIRE);
  record.pc_before = event.pc;
  record.pc_after = event.pc_after;
  record.insn_bits = event.insn_bits;
  record.insn_len = event.insn_len;
  record.rob_id = static_cast<uint16_t>(event.rob_id);
  record.gpr_write_valid = event.has_rd ? 1 : 0;
  record.rd = event.rd;
  record.rd_value = event.rd_value;
  record.csr_write_valid = event.csr_we ? 1 : 0;
  record.csr_addr = event.csr_addr;
  record.csr_value = event.csr_value;
  record.mem_is_store = event.is_store ? 1 : 0;
  record.mem_addr = event.store_addr;
  record.mem_data = event.store_data;
  record.mem_size = event.store_size_code;
  record.trap_cause = event.trap_cause;
  record.trap_tval = event.trap_tval;
  record.trap_epc = event.trap_epc;
  return record;
}

std::string EventJson(size_t index, const CapEvent& event,
                      const std::vector<VectorStoreBeat>& store_beats) {
  std::string out = "{\"idx\":" + Dec(index);
  out += ",\"kind\":" + Quoted(event.is_trap ? "TRAP" : "RETIRE");
  out += ",\"seq\":" + Dec(event.seq);
  out += ",\"cycle\":" + Dec(event.cycle);
  out += ",\"pc\":" + HexJson(event.pc);
  out += ",\"pc_after\":" + HexJson(event.pc_after);
  out += ",\"insn\":" + HexJson(event.insn_bits);
  out += ",\"insn_len\":" + Dec(event.insn_len);
  out += ",\"rob_id\":" + Dec(event.rob_id);
  out += ",\"has_rd\":" + Bool(event.has_rd);
  out += ",\"rd\":" + Dec(event.rd);
  out += ",\"rd_value\":" + HexJson(event.rd_value);
  out += ",\"csr_we\":" + Bool(event.csr_we);
  out += ",\"csr_addr\":" + Dec(event.csr_addr);
  out += ",\"csr_value\":" + HexJson(event.csr_value);
  out += ",\"is_store\":" + Bool(event.is_store);
  out += ",\"store_addr\":" + HexJson(event.store_addr);
  out += ",\"store_data\":" + HexJson(event.store_data);
  out += ",\"store_size_code\":" + Dec(event.store_size_code);
  out += ",\"is_trap\":" + Bool(event.is_trap);
  out += ",\"trap_cause\":" + HexJson(event.trap_cause);
  out += ",\"trap_tval\":" + HexJson(event.trap_tval);
  out += ",\"trap_epc\":" + HexJson(event.trap_epc);
  if (IsVectorStore(event.insn_bits)) {
    out += ",\"vector_store_beats\":[";
    for (size_t i = 0; i < event.vector_store_count; ++i) {
      const auto& beat = store_beats[event.vector_store_begin + i];
      if (i) out += ",";
      out += "{\"addr\":" + HexJson(beat.address) +
          ",\"data\":" + HexJson(beat.data) + ",\"mask\":" + Dec(beat.mask) + "}";
    }
    out += "]";
  }
  out += "}";
  return out;
}

// ---------------------------------------------------------------------------
// The capture harness.
// ---------------------------------------------------------------------------
struct Geometry {
  uint32_t xlen = 0;
  uint32_t clusters = 0;
  uint32_t retire_width = 0;
  uint32_t seq_w = 0;
  uint32_t ret_id_w = 0;
  uint64_t reset_vector = 0;
};

Geometry ReadGeometry(Vmosaic_core_tb* dut) {
  Geometry g;
  g.xlen = dut->o_geom_xlen_o;
  g.clusters = dut->o_geom_clusters_o;
  g.retire_width = dut->o_geom_retire_width_o;
  g.seq_w = dut->o_geom_seq_w_o;
  g.ret_id_w = dut->o_geom_ret_id_w_o;
  g.reset_vector = dut->o_geom_reset_vector_o;
  return g;
}

struct Termination {
  bool finished = false;   // the program wrote tohost
  bool stalled = false;
  bool timed_out = false;
  bool pc_after_unobserved = false;  // the last event's next pc had no
                                     // observed successor and no stable
                                     // park; the capture is then incomplete
  bool defined() const {
    return finished && !pc_after_unobserved;
  }
  const char* reason() const {
    if (pc_after_unobserved) return "pc_after_unobserved";
    if (finished) return "tohost";
    if (timed_out) return "timed_out";
    if (stalled) return "stalled";
    return "none";
  }
};

class Harness {
 public:
  Harness(Vmosaic_core_tb* dut, const ProgImage* img, mosaic::MemoryModel* mem,
          uint64_t max_cycles)
      : dut_(dut), imem_(img), dmem_(mem), max_cycles_(max_cycles) {}

  void Run() {
    TieEnvironment();
    dut_->clk = 0;
    dut_->rst = 1;
    dut_->eval();
    for (int i = 0; i < kResetCycles; i++) Cycle(true);

    while (true) {
      Cycle(false);
      if (dmem_.model()->finished()) {
        term_.finished = true;
        break;
      }
      if (cycles_ >= max_cycles_) {
        term_.timed_out = true;
        break;
      }
      if (cycles_ - last_progress_ > kStallCycles) {
        term_.stalled = true;
        break;
      }
    }
    for (int i = 0; i < kSettleCycles; i++) Cycle(false);

    // The DUT's own retire order defines pc_after: event i's next pc is
    // event i+1's pc_before. For the LAST event the next pc is a real
    // architectural value, so it is either observed (a stable park: the
    // final two events retire the same pc, so the next pc IS that pc) or
    // the capture declares itself incomplete -- a zero is never emitted as
    // a next pc.
    for (size_t i = 0; i + 1 < events_.size(); i++) {
      events_[i].pc_after = events_[i + 1].pc;
    }
    if (!events_.empty()) {
      if (events_.size() >= 2 &&
          events_[events_.size() - 1].pc == events_[events_.size() - 2].pc) {
        events_.back().pc_after = events_.back().pc;
      } else {
        term_.pc_after_unobserved = true;
      }
    } else {
      term_.pc_after_unobserved = true;
    }
  }

  const Termination& term() const { return term_; }
  const std::vector<CapEvent>& events() const { return events_; }
  uint64_t cycles() const { return cycles_; }
  const std::vector<VectorStoreBeat>& vector_store_beats() const {
    return vector_store_beats_;
  }

 private:
  void TieEnvironment() {
    // Explicit environment: no interrupt input of any kind, no external
    // writes. Recorded in capture.json so a later interrupt replay must
    // state its own rule rather than inherit this one.
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = 0;
    dut_->ext_write_valid_i = 0;
    dut_->ext_write_addr_i = 0;
    dut_->ext_write_bytes_i = 0;
    // Runtime fabric/cache/locality switches stay at their reset values:
    // this capture is the same machine the registered corpus/vec cases run.
    dut_->fab_dyn_i = 0;
    dut_->cache_en_i = 0;
    dut_->loc_llb_en_i = 0;
    dut_->loc_pf_en_i = 0;
    dut_->loc_pf_conf_thresh_i = 0;
    dut_->loc_snoop_all_i = 0;
    dut_->lane_quota_req_i = 0;
    dut_->lane_quota_val_i = 0;
    dut_->vec_coalesce_dis_i = 0;
  }

  void Observe() {
    const uint32_t ret_width = dut_->o_geom_retire_width_o;
    const uint32_t mask =
        (ret_width >= 32) ? 0xFFFFFFFFu : ((1u << ret_width) - 1u);
    const uint32_t valid = static_cast<uint32_t>(dut_->ev_valid_o) & mask;
    if (valid == 0) return;
    // The lane rule: lane i only exists on top of lane i-1 (dense prefix).
    if ((valid & (valid + 1u)) != 0) {
      Fail("ev_valid is not a dense prefix: " + U64(valid));
    }
    const uint32_t seq_w = dut_->o_geom_seq_w_o;
    const uint32_t ret_id_w = dut_->o_geom_ret_id_w_o;
    for (uint32_t lane = 0; lane < ret_width && lane < 32; lane++) {
      if ((valid & (1u << lane)) == 0) continue;
      CapEvent event;
      event.cycle = cycles_;
      event.seq = static_cast<uint8_t>(
          mosaic::PackedField(dut_->ev_seq_o, lane, seq_w) & 0xFFu);
      event.pc = PayloadLane(dut_->ev_pc_o, lane);
      event.insn_bits = static_cast<uint32_t>(
          mosaic::PackedField(dut_->ev_insn_o, lane, 32));
      event.insn_len =
          static_cast<uint8_t>(mosaic::PackedField(dut_->ev_len_o, lane, 3) & 0x7u);
      event.rob_id = (ret_id_w > 0 && ret_id_w <= 64)
                         ? mosaic::PackedField(dut_->ev_id_o, lane, ret_id_w)
                         : 0;
      event.has_rd = mosaic::PackedField(dut_->ev_reg_we_o, lane, 1) != 0;
      event.rd =
          static_cast<uint8_t>(mosaic::PackedField(dut_->ev_rd_o, lane, 5));
      event.rd_value = PayloadLane(dut_->ev_value_o, lane);
      event.csr_we = mosaic::PackedField(dut_->ev_csr_we_o, lane, 1) != 0;
      event.csr_addr = static_cast<uint16_t>(
          mosaic::PackedField(dut_->ev_csr_addr_o, lane, 12));
      event.csr_value = PayloadLane(dut_->ev_csr_value_o, lane);
      event.is_trap = mosaic::PackedField(dut_->ev_trap_o, lane, 1) != 0;
      event.is_store = mosaic::PackedField(dut_->ev_store_o, lane, 1) != 0;
      event.store_addr = PayloadLane(dut_->ev_store_addr_o, lane);
      event.store_data = PayloadLane(dut_->ev_store_data_o, lane);
      event.store_size_code = static_cast<uint8_t>(
          mosaic::PackedField(dut_->ev_store_size_o, lane, 3) & 0x7u);
      event.trap_cause = PayloadLane(dut_->ev_trap_cause_o, lane);
      event.trap_tval = PayloadLane(dut_->ev_trap_tval_o, lane);
      event.trap_epc = event.pc;  // the trapping instruction's own pc
      if (IsVectorStore(event.insn_bits)) {
        if (vector_store_beats_.size() != pending_store_begin_ &&
            pending_store_pc_ != event.pc)
          Fail("vector store beats do not belong to the retiring macro");
        event.vector_store_begin = pending_store_begin_;
        event.vector_store_count = vector_store_beats_.size() - pending_store_begin_;
        pending_store_begin_ = vector_store_beats_.size();
      }
      events_.push_back(event);
    }
  }

  void Cycle(bool rst) {
    dut_->rst = rst ? 1 : 0;

    dut_->imem_req_ready_i = 1;
    if (imem_.HasResponse()) {
      const Imem::Request& r = imem_.Response();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = static_cast<uint64_t>(imem_.ResponseWord());
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = r.id;
      dut_->imem_rsp_epoch_i = r.epoch;
      dut_->imem_rsp_len_i = 4;
    } else {
      dut_->imem_rsp_valid_i = 0;
      dut_->imem_rsp_rdata_i = 0;
      dut_->imem_rsp_fault_i = 0;
      dut_->imem_rsp_id_i = 0;
      dut_->imem_rsp_epoch_i = 0;
      dut_->imem_rsp_len_i = 0;
    }

    dut_->dmem_req_ready_i = 1;
    if (dmem_.HasResponse()) {
      const mosaic_ref::DataMem::Rsp& r = dmem_.CurrentResponse();
      dut_->dmem_rsp_valid_i = 1;
      dut_->dmem_rsp_rdata_i = r.rdata;
      dut_->dmem_rsp_fault_i = r.fault ? 1 : 0;
    } else {
      dut_->dmem_rsp_valid_i = 0;
      dut_->dmem_rsp_rdata_i = 0;
      dut_->dmem_rsp_fault_i = 0;
    }

    for (uint32_t c = 0; c < dut_->o_geom_clusters_o; c++) {
      dut_->arb_req_valid_i[c] = 0;
    }
    dut_->arb_head_valid_i = 0;
    dut_->arb_head_retire_i = 0;

    dut_->eval();
    if (!rst) Observe();

    if (bus_reset_.MayAccept(rst, (dut_->imem_req_valid_o != 0) &&
                                      (dut_->imem_req_ready_i != 0))) {
      imem_.Accept(dut_->imem_req_addr_o, dut_->imem_req_id_o,
                   dut_->imem_req_epoch_o);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->imem_rsp_valid_i != 0) &&
        (dut_->imem_rsp_ready_o != 0)) {
      imem_.PopResponse();
    }
    imem_.Advance();

    if (bus_reset_.MayAccept(rst, (dut_->dmem_req_valid_o != 0) &&
                                      (dut_->dmem_req_ready_i != 0))) {
      mosaic_ref::DataMem::Request r;
      r.we = dut_->dmem_req_we_o != 0;
      r.addr = dut_->dmem_req_addr_o;
      r.size = dut_->dmem_req_size_o;
      r.wstrb = dut_->dmem_req_wstrb_o;
      r.wdata = dut_->dmem_req_wdata_o;
      if (r.we && dut_->o_mem_req_owner_o == 3) {
        const uint64_t macro_pc = dut_->o_dbg_head_pc_o;
        if (vector_store_beats_.size() == pending_store_begin_)
          pending_store_pc_ = macro_pc;
        else if (pending_store_pc_ != macro_pc)
          Fail("vector store changed architectural owner before retiring");
        vector_store_beats_.push_back({r.addr & ~UINT64_C(7), r.wdata,
                                      static_cast<uint8_t>(r.wstrb)});
      }
      dmem_.Accept(r, cycles_);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->dmem_rsp_valid_i != 0) &&
        (dut_->dmem_rsp_ready_o != 0)) {
      dmem_.PopResponse();
    }
    dmem_.Advance();

    dut_->clk = 0;
    dut_->eval();
    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;

    const bool progressed = (dut_->o_commit_o != last_commit_) ||
                            (dut_->o_wb_pub_valid_o != 0) ||
                            (dut_->o_dbg_alloc_ctr_o != last_alloc_);
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    if (progressed) last_progress_ = cycles_;
  }

  Vmosaic_core_tb* dut_;
  Imem imem_;
  mosaic_ref::DataMem dmem_;
  mosaic::BusResetGate bus_reset_;
  uint64_t max_cycles_ = 0;
  uint64_t cycles_ = 0;
  uint64_t last_commit_ = 0;
  uint64_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
  std::vector<CapEvent> events_;
  std::vector<VectorStoreBeat> vector_store_beats_;
  size_t pending_store_begin_ = 0;
  uint64_t pending_store_pc_ = 0;
  Termination term_;
};

// ---------------------------------------------------------------------------
// Artifacts
// ---------------------------------------------------------------------------
bool WriteBytes(const std::string& path, const std::vector<uint8_t>& data,
                std::string* detail) {
  std::ofstream out(path, std::ios::binary);
  if (!out) {
    *detail = "cannot open " + path;
    return false;
  }
  out.write(reinterpret_cast<const char*>(data.data()),
            static_cast<std::streamsize>(data.size()));
  if (!out) {
    *detail = "short write to " + path;
    return false;
  }
  return true;
}

bool WriteCapture(const std::string& path, const mosaic::Options& options,
                  const ProgImage& image, const Geometry& geometry,
                  const Termination& term, uint64_t cycles, size_t event_count,
                  const std::vector<CapEvent>& events,
                  const std::vector<VectorStoreBeat>& store_beats,
                  uint64_t commit_count, uint64_t illegal_count, uint64_t fcsr,
                  mosaic::MemoryModel* mem, const std::string& limits_note,
                  std::string* detail) {
  std::ofstream out(path);
  if (!out) {
    *detail = "cannot open " + path;
    return false;
  }

  std::vector<uint64_t> signature;
  const bool have_sig = mem->ReadSignature(&signature);
  const uint64_t tohost = mem->exit_code();

  out << "{\n";
  out << " \"driver\": \"tb_core_nemu\", \"schema\": 1,\n";
  out << " \"case\": " << Quoted(options.case_id) << ",\n";
  out << " \"image\": " << Quoted(options.image) << ",\n";
  out << " \"profile\": " << Quoted(MOSAIC_PROFILE_NAME) << ",\n";
  out << " \"entry\": " << HexJson(image.entry()) << ",\n";
  out << " \"reset_vector\": " << HexJson(geometry.reset_vector) << ",\n";
  out << " \"geometry\": {\"xlen\": " << geometry.xlen
      << ", \"clusters\": " << geometry.clusters
      << ", \"retire_width\": " << geometry.retire_width
      << ", \"seq_w\": " << geometry.seq_w
      << ", \"ret_id_w\": " << geometry.ret_id_w << "},\n";
  out << " \"termination\": {\"finished\": " << Bool(term.finished)
      << ", \"passed\": " << Bool(term.finished &&
                                  tohost == MOSAIC_TEST_PASS_CODE)
      << ", \"stalled\": " << Bool(term.stalled)
      << ", \"timed_out\": " << Bool(term.timed_out)
      << ", \"defined\": " << Bool(term.defined())
      << ", \"reason\": " << Quoted(term.reason()) << "},\n";
  out << " \"tohost\": " << HexJson(tohost) << ",\n";
  out << " \"cycles\": " << cycles << ",\n";
  out << " \"counters\": {\"commit\": " << commit_count
      << ", \"illegal\": " << illegal_count << "},\n";
  out << " \"fcsr_end_state\": " << HexJson(fcsr) << ",\n";
  out << " \"signature_read\": " << Bool(have_sig) << ",\n";
  out << " \"signature_words\": [";
  for (size_t i = 0; i < signature.size(); i++) {
    out << (i ? ", " : "") << HexJson(signature[i]);
  }
  out << "],\n";
  out << " \"protocol\": {\"tohost\": " << HexJson(MOSAIC_TOHOST)
      << ", \"fromhost\": " << HexJson(MOSAIC_FROMHOST)
      << ", \"signature\": " << HexJson(MOSAIC_SIGNATURE_ADDR)
      << ", \"signature_words\": " << MOSAIC_SIGNATURE_WORDS << "},\n";
  out << " \"environment\": {\"irq_soft\": 0, \"irq_timer\": 0, \"irq_ext\": 0,"
      << " \"mtime\": 0, \"ext_write\": 0},\n";

  // Loadable segments, then the readback windows built from them plus the
  // frozen protocol words. The bytes are the DUT's final memory contents.
  const std::vector<mosaic::Segment>& segments = image.elf().segments;
  out << " \"segments\": [";
  for (size_t i = 0; i < segments.size(); i++) {
    const mosaic::Segment& seg = segments[i];
    out << (i ? ",\n   " : "\n   ") << "{\"vaddr\": " << HexJson(seg.vaddr)
        << ", \"filesz\": " << Dec(seg.filesz) << ", \"memsz\": " << Dec(seg.memsz)
        << ", \"flags\": " << seg.flags << "}";
  }
  if (!segments.empty()) out << "\n ";
  out << "],\n";

  std::vector<std::pair<uint64_t, uint64_t>> spans;
  for (const mosaic::Segment& seg : segments) {
    if (seg.memsz > 0) spans.emplace_back(seg.vaddr, seg.memsz);
  }
  spans.emplace_back(MOSAIC_SIGNATURE_ADDR,
                     static_cast<uint64_t>(MOSAIC_SIGNATURE_WORDS) * 8);
  spans.emplace_back(MOSAIC_TOHOST, 16);  // tohost + fromhost

  out << " \"windows\": [";
  std::string window_error;
  for (size_t w = 0; w < spans.size(); w++) {
    const uint64_t addr = spans[w].first;
    const uint64_t length = spans[w].second;
    std::vector<uint8_t> bytes(static_cast<size_t>(length));
    for (uint64_t off = 0; off < length; off++) {
      uint64_t byte = 0;
      if (mem->Read(addr + off, 1, &byte) != mosaic::AccessStatus::kOk) {
        window_error = "window at " + U64(addr) + " unreadable at offset " +
                       Dec(off) + " (the capture would be silently partial)";
        break;
      }
      bytes[static_cast<size_t>(off)] = static_cast<uint8_t>(byte);
    }
    if (!window_error.empty()) break;
    out << (w ? "," : "") << "\n  {\"addr\": " << HexJson(addr)
        << ", \"len\": " << Dec(length)
        << ", \"data_b64\": " << Quoted(Base64Encode(bytes)) << "}";
  }
  if (!window_error.empty()) {
    *detail = window_error;
    return false;
  }
  if (!spans.empty()) out << "\n ";
  out << "],\n";

  out << " \"event_count\": " << event_count << ",\n";
  out << " \"events\": [";
  for (size_t i = 0; i < events.size(); i++) {
    out << (i ? ",\n  " : "\n  ") << EventJson(i, events[i], store_beats);
  }
  if (!events.empty()) out << "\n ";
  out << "],\n";
  out << " \"limits\": " << Quoted(limits_note) << "\n";
  out << "}\n";
  return out.good();
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  if (options.image.empty()) {
    std::fprintf(stderr, "tb_core_nemu requires --image <elf>\n");
    return mosaic::kExitUsage;
  }
  if (options.out_dir.empty()) {
    std::fprintf(stderr, "tb_core_nemu requires --out <dir>\n");
    return mosaic::kExitUsage;
  }
  mosaic::Reporter reporter(options, "tb_core_nemu/1");

  try {
    ProgImage image;
    std::string detail;
    if (!image.Load(options.image, &detail)) {
      Fail("image: " + detail);
    }

    Vmosaic_core_tb dut;
    dut.clk = 0;
    dut.rst = 1;
    dut.eval();
    const Geometry geometry = ReadGeometry(&dut);
    if (geometry.xlen != 64) {
      Fail("geometry: the profile is not 64-bit");
    }
    if (geometry.reset_vector != MOSAIC_RESET_VECTOR) {
      Fail("geometry: reset vector " + U64(geometry.reset_vector) +
           " is not the platform's " + U64(MOSAIC_RESET_VECTOR));
    }
    if (image.entry() != geometry.reset_vector) {
      Fail("image: entry " + U64(image.entry()) +
           " is not the reset vector; the DUT cannot start anywhere else");
    }

    mosaic::MemoryModel mem;
    if (!mem.LoadImage(image.elf(), &detail)) {
      Fail("memory: " + detail);
    }

    Harness harness(&dut, &image, &mem, options.max_cycles);
    harness.Run();

    const Termination& term = harness.term();
    reporter.Check(term.defined(),
                   std::string("the run reached a defined termination (") +
                       term.reason() + ")");
    // Every retired lane became exactly one event record; the commit counter
    // is the machine's own count of the same thing.
    reporter.Check(static_cast<uint64_t>(dut.o_commit_o) ==
                       harness.events().size(),
                   "the commit counter equals the captured event count (counter=" +
                       Dec(dut.o_commit_o) + " events=" +
                       Dec(harness.events().size()) + ")");
    reporter.Check(dut.o_illegal_o == 0,
                   "the run raised no illegal-decode stop (counter=" +
                       Dec(dut.o_illegal_o) + ")");

    // Canonical binary stream: schema v2 records, one per event.
    std::vector<uint8_t> encoded;
    encoded.reserve(harness.events().size() * mosaic::kEventRecordBytes);
    size_t bad_records = 0;
    for (const CapEvent& event : harness.events()) {
      uint8_t buffer[mosaic::kEventRecordBytes];
      size_t written = 0;
      const mosaic::EncodeStatus status = mosaic::EncodeEvent(
          ToRecord(event), MOSAIC_EVENT_SCHEMA_VERSION, buffer, sizeof(buffer),
          &written);
      if (status != mosaic::EncodeStatus::kOk ||
          written != mosaic::kEventRecordBytes) {
        bad_records++;
        continue;
      }
      encoded.insert(encoded.end(), buffer, buffer + written);
    }
    reporter.Check(bad_records == 0,
                   "every captured event encoded into the canonical schema");

    ::mkdir(options.out_dir.c_str(), 0755);
    const std::string bin_path = options.out_dir + "/events.bin";
    const std::string txt_path = options.out_dir + "/events.txt";
    const std::string json_path = options.out_dir + "/capture.json";

    std::string wdetail;
    if (!WriteBytes(bin_path, encoded, &wdetail)) {
      Fail("events.bin: " + wdetail);
    }
    {
      std::ofstream txt(txt_path);
      if (!txt) Fail("cannot open " + txt_path);
      txt << "# tb_core_nemu canonical event stream (text form of events.bin;\n"
          << "# records are config/contracts/event_v1.json schema v2,\n"
          << "# serialised by sim/common/event_codec.h)\n";
      char line[1024];
      for (size_t i = 0; i < harness.events().size(); i++) {
        if (mosaic::FormatEvent(ToRecord(harness.events()[i]), line,
                                sizeof(line)) == 0) {
          Fail("the canonical text form refused event " + Dec(i));
        }
        txt << line << "\n";
      }
    }

    const char* kLimits =
        "vrf/vl/vtype not captured (no VRF read-all port); fcsr captured "
        "only at end state, not per instruction; platform counters "
        "unsynchronised vs any reference; "
        "MEM_VISIBLE kind not emitted by this driver; the last event's "
        "pc_after is the observed park pc or the capture is incomplete";
    if (!WriteCapture(json_path, options, image, geometry, term, harness.cycles(),
                      harness.events().size(), harness.events(),
                      harness.vector_store_beats(), dut.o_commit_o,
                      dut.o_illegal_o, dut.o_csr_fcsr_o, &mem,
                      kLimits, &wdetail)) {
      Fail("capture.json: " + wdetail);
    }

    const std::string verdict =
        (term.defined() && reporter.failures() == 0) ? "PASS" : "FAIL";
    return reporter.Finish(verdict,
                           std::string("termination=") + term.reason() +
                               " events=" + Dec(harness.events().size()) +
                               " tohost=" + U64(mem.exit_code()));
  } catch (const Failure& failure) {
    reporter.Finish("FAIL", failure.what);
    return mosaic::kExitFail;
  }
}
