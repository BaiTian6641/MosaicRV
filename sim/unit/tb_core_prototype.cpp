// ============================================================================
// tb_core_prototype.cpp -- CASE=p0.prototype_gate, work package I-080.
//
// The first real p0 functional prototype gate. The card (implementation-plan.md
// section I-080) freezes the p0 *no-cache* configuration, runs the p0 corpus
// through the two-cluster out-of-order core, and requires that the *dynamic
// dual-cluster path actually occurs* -- not that it could. Five trace
// conditions must each be observed at least once, with a location:
//
//   1. every built cluster was alive simultaneously;
//   2. a remote route occurred;
//   3. a writeback collision occurred;
//   4. an out-of-order completion occurred;
//   5. retirement stayed in order within a hart.
//
// ------------------------------------------------------------- the p0 config
//
// Every program is run **twice** through the same elaborated core, one toggle
// apart, exactly as CASE=fabric.integrated does:
//
//   * `fab_dyn_i = 0`  the fixed alternating cluster affinity (the baseline);
//   * `fab_dyn_i = 1`  the I-029 steering policy -- the dynamic dual-cluster
//                      path this gate is about.
//
// Everything else is the frozen p0 configuration and is *asserted*, not
// assumed: `cache_en_i = 0` (the no-cache choice -- I-042/I-043 exist and are
// green, so this is a configuration choice, not a capability hole), the I-060
// locality switches off, the I-084 vector coalescing switch untouched, and no
// lane-quota request. The DUT's own PMU cache counters are required to be zero,
// so a build that silently enabled the cache cannot pass as p0.
//
// The architecture is checked against the host oracle
// (`tools/host_oracle.py --all`), the same expectation CASE=core.corpus_sweep
// uses, so a fault injected into the dynamic route is caught as a divergence
// rather than passing as a "the trace conditions still occurred" run.
//
// --------------------------------------------------------- the remote route
//
// The integrated p0 core has **no remote-link endpoint**: `mosaic_remote_link`
// (I-028) is delivered as a standalone module and its own case is
// `remote.kill_with_delayed_response`, but the core does not instantiate it.
// The card's "remote route" is therefore defined here as the route that *does*
// exist in this machine -- a macro the dynamic steering executed in the other
// cluster than the fixed affinity executed it in, i.e. a route that crosses the
// cluster boundary the fixed baseline would have kept. It is observed by
// comparing the two runs' per-program-position cluster assignment, both taken
// from the DUT's own grant ports. That mapping (rather than a remote-link
// transaction) is stated in the report, and the standalone link's evidence is
// named there as the related-but-separate fact.
//
// The check can fail: a mutant that disables the steering (`MOSAIC_FAB_MUTANT_NO_DELTA`)
// leaves every position on its fixed cluster, and a mutant that pins every
// macro to cluster 0 (`MOSAIC_DISPATCH_MUTANT_SINGLE_CLUSTER`) starves every
// cluster past cluster 0 -- on the shipping two-cluster build that empties
// cluster 1, which is when the all-clusters-alive gate fails
// -- both are registered as this case's negative controls.
//
// ------------------------------------------------------- checkpoint modes
//
// Builds made by tools/run_p0_replay.py add Verilator `--savable` and
// -DMOSAIC_TB_CHECKPOINT (V-039). Three opt-in modes are recognised before the
// ordinary Options::Parse and never change the gate's ordinary behaviour:
//
//   --scan-settled <events>     run the gate unchanged while recording, for the
//                               dynamic run of every program, every *settled*
//                               cycle (no instruction or data transaction in
//                               flight) whose retire count is within the limit,
//                               into <out>/settle_scan.json. This is how the
//                               runner finds the nearest checkpoint before a
//                               first divergence without guessing about the
//                               machine's idle pattern.
//   --checkpoint-save <path>    with --checkpoint-program/--checkpoint-cycle/
//                               --checkpoint-events: run the schedule normally
//                               and, at that exact settled cycle of that
//                               program's dynamic run, write a full snapshot
//                               and stop. The snapshot is one VerilatedSave
//                               file: the generated model's complete state
//                               (every RTL register of every instance, whatever
//                               the injection define adds) followed by an
//                               explicit portable envelope with all harness
//                               state (memory model, bus queues with remaining
//                               delays, retire/event cursors, invariants,
//                               schedule and gate accumulators) and identity
//                               hashes. The RESULT line says SNAPSHOT.
//   --checkpoint-load <path>    with --checkpoint-program/--checkpoint-index:
//                               resume: restore the model and envelope, refuse
//                               on any identity mismatch (tool version, ELF
//                               hash, geometry, seed, injection token,
//                               schedule position), never run reset, and
//                               continue the schedule from the checkpoint.
//
// Save/restore is not thread-safe, so this harness keeps one model on one
// thread (the build passes --threads 1) and saves/restores on the main thread
// only. A binary without -DMOSAIC_TB_CHECKPOINT rejects the flags explicitly
// instead of silently ignoring them.
//
// V-038 component path and bounded waveform ROI (same opt-in discipline; a
// plain build refuses every flag below by name):
//   --single-image <elf> --reference-input <facts> [--program-name <name>]
//                               run ONE reduced image against independently
//                               executed architectural effects and final RAM.
//                               The RESULT detail names component scope;
//                               component scope; this is never full-gate
//                               acceptance.
//   --trace-fst|--trace-vcd <file> --trace-begin <c> --trace-end <c>
//                               bounded waveform ROI over the dynamic run's
//                               own cycle counter; the tracer is main-thread
//                               external state, never serialized into a
//                               snapshot. Requires the matching --trace
//                               Verilator flag and -DMOSAIC_TB_TRACE_* at
//                               build time; wrong format is refused, never
//                               rerouted.
// ============================================================================

#include <verilated.h>
#if defined(MOSAIC_TB_CHECKPOINT)
#include <verilated_save.h>
#endif
// Waveform ROI (V-039 follow-on to V-038). The format is a compile-time
// choice made by the build (--trace-fst/--trace-vcd on the verilator command
// plus the matching -DMOSAIC_TB_TRACE_* define); a binary compiled for one
// format refuses the other at flag-parse time instead of falling back.
#if defined(MOSAIC_TB_TRACE_FST)
#include <verilated_fst_c.h>
#elif defined(MOSAIC_TB_TRACE_VCD)
#include <verilated_vcd_c.h>
#endif
// One macro for "this build can actually trace": checkpoint codec (for the
// receipt's sha256) plus exactly the compiled waveform format(s).
#if defined(MOSAIC_TB_CHECKPOINT) && \
    (defined(MOSAIC_TB_TRACE_FST) || defined(MOSAIC_TB_TRACE_VCD))
#define MOSAIC_TB_TRACE 1
#endif

#include <cctype>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <map>
#include <memory>
#include <sstream>
#include <string>
#include <vector>

#include "Vmosaic_core_tb.h"

#include "elf_loader.h"
#include "event_tap.h"
#include "mem_ref.h"
#include "memory_model.h"
#include "mosaic_platform.h"
#include "sim_common.h"

#if defined(MOSAIC_TB_CHECKPOINT)
#include "checkpoint_codec.h"
using mosaic::CheckpointReader;
using mosaic::CheckpointWriter;
using mosaic::Sha256Hex;
using mosaic::ReadFileBytes;
using mosaic::Sha256;
#endif

using mosaic_ref::DataMem;

namespace {

constexpr int kResetCycles = 4;
constexpr int kSettleCycles = 8;
constexpr uint64_t kStallCycles = 50000;

#if defined(MOSAIC_TB_CHECKPOINT)
// Checkpoint encoding bounds and identity (V-039). Every serialized container
// carries one of these bounds; a snapshot claiming more is rejected, not
// trusted. The magic values are plain markers: "MOSAICPC" / "MOSAICPT".
constexpr uint64_t kEnvelopeMagic = UINT64_C(0x4d4f534149435043);
constexpr uint64_t kEnvelopeTailMagic = UINT64_C(0x4d4f534149435054);
constexpr uint32_t kEnvelopeVersion = 3;
constexpr uint8_t kPhaseDynRun = 1;
constexpr uint64_t kImemMaxQueued = 1u << 24;
constexpr uint32_t kImemCheckpointVersion = 1;
constexpr size_t kMaxIdentityString = 1u << 12;
constexpr size_t kMaxDetailString = 1u << 16;
#endif

// The four programs the gate runs, one input each. Between them they carry the
// dual-cluster ALU/branch path (p02), the shared MUL/DIV long-latency path that
// makes completion out of order (p11), and the ordered load/store path (p03).
struct ProgramChoice {
  const char* program;
  int input;
};

const ProgramChoice kPrograms[] = {
    {"p01_addsub", 0},
    {"p06_shiftlogic", 0},
    {"p11_bigmuldiv", 0},
    {"p12_memwalk", 0},
};

struct Failure {
  std::string what;
};

[[noreturn]] void Fail(const std::string& where, const std::string& detail) {
  throw Failure{where + ": " + detail};
}

std::string U64(uint64_t value) { return mosaic::Hex(value); }
std::string Dec(uint64_t value) { return std::to_string(value); }

// ============================================================================
// The loaded program image
// ============================================================================
class ProgImage {
 public:
  bool Load(const std::string& path, std::string* detail) {
    mosaic::Image image;
    const mosaic::LoadStatus status = mosaic::LoadElf(path, &image, detail);
    if (status != mosaic::LoadStatus::kOk) {
      *detail = std::string("ELF refused: ") + mosaic::LoadStatusName(status) + ": " +
                *detail;
      return false;
    }
    elf_ = image;
    entry_ = image.entry;
    for (const mosaic::Segment& seg : image.segments) {
      for (uint64_t off = 0; off + 4 <= seg.memsz; off += 4) {
        uint32_t word = 0;
        for (uint64_t b = 0; b < 4; b++) {
          if (off + b < seg.filesz) {
            word |= static_cast<uint32_t>(seg.data[off + b]) << (8 * b);
          }
        }
        words_[seg.vaddr + off] = word;
      }
      for (uint64_t i = 0; i < seg.filesz; ++i) {
        bytes_[seg.vaddr + i] = seg.data[i];
      }
    }
    return !words_.empty();
  }

  uint32_t Word(uint64_t addr) const {
    auto it = words_.find(addr);
    return (it == words_.end()) ? 0x00000073u : it->second;
  }

  uint64_t entry() const { return entry_; }
  const mosaic::Image& elf() const { return elf_; }

 private:
  std::map<uint64_t, uint32_t> words_;
  std::map<uint64_t, uint8_t> bytes_;
  mosaic::Image elf_;
  uint64_t entry_ = 0;
};

// ============================================================================
// Bounded waveform ROI (V-039). The tracer is EXTERNAL state, deliberately:
// it is owned by main(), never serialized into a snapshot, and never stored
// as a pointer inside checkpointed harness state. A capture or a resume
// closes/opens the trace file explicitly on the main thread (the only thread
// there is -- the build is --threads 1 and Save/Restore is not thread-safe),
// and every dump() carries a synthetic half-cycle tick (2*c-1 rising, 2*c
// falling), so both clock edges are visible and timestamps remain monotonic
// across a resumed cycle count. The ROI uses complete logical cycles, not
// physical timing; cycles outside it are not dumped.
// Requires a checkpoint build (-DMOSAIC_TB_CHECKPOINT): the metadata record
// reuses the codec's sha256, and the savable pairing is the supported
// combination. Anything else is refused at flag-parse time, not degraded.
// ============================================================================
#if defined(MOSAIC_TB_CHECKPOINT) && \
    (defined(MOSAIC_TB_TRACE_FST) || defined(MOSAIC_TB_TRACE_VCD))
class TraceSink {
 public:
  virtual ~TraceSink() = default;  // main closes explicitly while derived sink is alive
  void Dump(uint64_t cycle) {
    if (!open_) return;
    if (dumps_ != 0 && cycle <= last_dump_) {
      Fail("trace", "non-monotonic trace timestamp " + Dec(cycle) +
                        " after " + Dec(last_dump_));
    }
    dump_impl(cycle);
    if (dumps_ == 0) first_dump_ = cycle;
    last_dump_ = cycle;
    ++dumps_;
  }
  bool ok() const { return open_; }
  const std::string& error() const { return error_; }
  uint64_t dumps() const { return dumps_; }

  // Close the file and write its receipt beside it: the sha256 of the actual
  // waveform bytes, the actual dumped tick window and count. This receipt --
  // not the requested window -- is what the replay runner records as the ROI.
  void close() {
    if (!open_) return;
    close_impl();
    open_ = false;
    std::uint8_t digest[32];
    {
      std::ifstream file(path_, std::ios::binary);
      if (!file) Fail("trace", "the trace file vanished before receipt generation");
      mosaic::Sha256 hash;
      char bytes[65536];
      while (file.read(bytes, sizeof(bytes)) || file.gcount() != 0) {
        hash.Update(bytes, static_cast<size_t>(file.gcount()));
      }
      if (!file.eof()) Fail("trace", "waveform read failed during receipt generation");
      hash.Finish(digest);
    }
    char hex[65];
    for (int i = 0; i < 32; i++) {
      std::snprintf(hex + i * 2, 3, "%02x", digest[i]);
    }
    const std::string meta_path = path_ + ".meta.json";
    std::FILE* handle = std::fopen(meta_path.c_str(), "w");
    if (handle == nullptr) Fail("trace", "cannot write " + meta_path);
    std::fprintf(handle,
                 "{\n  \"file\": \"%s\",\n  \"format\": \"%s\",\n"
                 "  \"sha256\": \"%s\",\n  \"dumps\": %llu,\n"
                 "  \"first_tick\": %llu,\n  \"last_tick\": %llu,\n"
                 "  \"ticks_per_cycle\": 2,\n"
                 "  \"sampling\": \"rising and falling clock edges\",\n"
                 "  \"tool\": \"%s\",\n"
                 "  \"scope\": \"bounded waveform ROI around the replay's "
                 "first divergence; not a full-run trace\"\n}\n",
                 path_.c_str(), format_name(), hex,
                 static_cast<unsigned long long>(dumps_),
                 static_cast<unsigned long long>(first_dump_),
                 static_cast<unsigned long long>(last_dump_),
                 Verilated::productVersion());
    std::fclose(handle);
    std::printf("[trace] roi %s dumps=%llu ticks=[%llu..%llu] sha256=%s\n",
                path_.c_str(), static_cast<unsigned long long>(dumps_),
                static_cast<unsigned long long>(first_dump_),
                static_cast<unsigned long long>(last_dump_), hex);
  }

 protected:
  TraceSink(Vmosaic_core_tb* dut, const std::string& path)
      : dut_(dut), path_(path) {}
  Vmosaic_core_tb* dut_;
  std::string path_;
  bool open_ = false;
  std::string error_;
  uint64_t dumps_ = 0;
  uint64_t first_dump_ = 0;
  uint64_t last_dump_ = 0;
  virtual void dump_impl(uint64_t cycle) = 0;
  virtual void close_impl() = 0;
  virtual const char* format_name() const = 0;
};

#if defined(MOSAIC_TB_TRACE_FST)
class FstSink : public TraceSink {
 public:
  FstSink(Vmosaic_core_tb* dut, const std::string& path)
      : TraceSink(dut, path) {
    dut_->trace(&fst_, 9);  // the generated --trace model wires its signals
    fst_.open(path_.c_str());
    open_ = fst_.isOpen();
    if (!open_) error_ = "cannot open the FST trace file: " + path_;
  }
 protected:
  void dump_impl(uint64_t cycle) override { fst_.dump(cycle); }
  void close_impl() override { fst_.close(); }
  const char* format_name() const override { return "fst"; }
 private:
  VerilatedFstC fst_;
};
#endif

#if defined(MOSAIC_TB_TRACE_VCD)
class VcdSink : public TraceSink {
 public:
  VcdSink(Vmosaic_core_tb* dut, const std::string& path)
      : TraceSink(dut, path) {
    dut_->trace(&vcd_, 9);
    vcd_.open(path_.c_str());
    open_ = vcd_.isOpen();
    if (!open_) error_ = "cannot open the VCD trace file: " + path_;
  }
 protected:
  void dump_impl(uint64_t cycle) override { vcd_.dump(cycle); }
  void close_impl() override { vcd_.close(); }
  const char* format_name() const override { return "vcd"; }
 private:
  VerilatedVcdC vcd_;
};
#endif
#endif  // MOSAIC_TB_CHECKPOINT && trace format

// ============================================================================
// The instruction memory (one outstanding request, fixed latency)
// ============================================================================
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
  uint64_t ResponseWord() const { return img_->Word(ready_.front().addr); }

  void Accept(uint64_t addr, uint32_t id, uint32_t epoch) {
    inflight_.push_back(Entry{Request{addr, id, epoch}, 1});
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

  // True when nothing is queued or in flight: the settled condition a mid-run
  // checkpoint capture waits for (V-039).
  bool Quiescent() const { return inflight_.empty() && ready_.empty(); }

#if defined(MOSAIC_TB_CHECKPOINT)
  // V-039: the instruction port's outstanding requests (with remaining delays)
  // and pending responses are harness state a resumed process cannot
  // reconstruct, so they ride the snapshot explicitly.
  void SaveCheckpoint(CheckpointWriter* writer) const {
    writer->U32(kImemCheckpointVersion);
    writer->U64(inflight_.size());
    for (const Entry& entry : inflight_) {
      writer->U64(entry.req.addr);
      writer->U32(entry.req.id);
      writer->U32(entry.req.epoch);
      writer->I32(static_cast<int32_t>(entry.left));
    }
    writer->U64(ready_.size());
    for (const Request& req : ready_) {
      writer->U64(req.addr);
      writer->U32(req.id);
      writer->U32(req.epoch);
    }
  }

  bool RestoreCheckpoint(CheckpointReader* reader, std::string* detail) {
    uint32_t version = 0;
    uint64_t inflight_count = 0;
    uint64_t ready_count = 0;
    if (!reader->U32(&version) || !reader->Count(&inflight_count, kImemMaxQueued) ||
        !reader->Count(&ready_count, kImemMaxQueued)) {
      *detail = "instruction-memory checkpoint header truncated: " + reader->error();
      return false;
    }
    if (version != kImemCheckpointVersion) {
      *detail = "instruction-memory checkpoint version " + std::to_string(version) +
                " is not the supported version " +
                std::to_string(kImemCheckpointVersion);
      return false;
    }
    std::deque<Entry> inflight;
    for (uint64_t i = 0; i < inflight_count; ++i) {
      Entry entry;
      int32_t left = 0;
      if (!reader->U64(&entry.req.addr) || !reader->U32(&entry.req.id) ||
          !reader->U32(&entry.req.epoch) || !reader->I32(&left)) {
        *detail = "instruction-memory checkpoint in-flight queue truncated: " +
                  reader->error();
        return false;
      }
      if (left <= 0) {
        *detail = "instruction-memory checkpoint in-flight entry has no remaining delay";
        return false;
      }
      entry.left = left;
      inflight.push_back(entry);
    }
    std::deque<Request> ready;
    for (uint64_t i = 0; i < ready_count; ++i) {
      Request req;
      if (!reader->U64(&req.addr) || !reader->U32(&req.id) || !reader->U32(&req.epoch)) {
        *detail = "instruction-memory checkpoint response queue truncated: " +
                  reader->error();
        return false;
      }
      ready.push_back(req);
    }
    if (!reader->AtEnd()) {
      *detail = "instruction-memory checkpoint section has " +
                std::to_string(reader->remaining()) + " trailing bytes";
      return false;
    }
    inflight_ = std::move(inflight);
    ready_ = std::move(ready);
    return true;
  }
#endif

 private:
  struct Entry {
    Request req;
    int left = 0;
  };
  const ProgImage* img_;
  std::deque<Entry> inflight_;
  std::deque<Request> ready_;
};

// ============================================================================
// Geometry, read from the elaborated DUT
// ============================================================================
struct Geometry {
  uint32_t xlen = 0;
  uint32_t clusters = 0;
  uint32_t retire_width = 0;
  uint32_t rob_entries = 0;
  uint32_t rob_index_w = 0;
  uint32_t rob_gen_w = 0;
  uint32_t uop_index_w = 0;
  uint64_t reset_vector = 0;
  uint32_t seq_w = 0;
  uint32_t ret_id_w = 0;
};

Geometry ReadGeometry(Vmosaic_core_tb* dut) {
  Geometry g;
  g.xlen = dut->o_geom_xlen_o;
  g.clusters = dut->o_geom_clusters_o;
  g.retire_width = dut->o_geom_retire_width_o;
  g.rob_entries = dut->o_geom_rob_entries_o;
  g.rob_index_w = dut->o_geom_rob_index_w_o;
  g.rob_gen_w = dut->o_geom_rob_gen_w_o;
  g.uop_index_w = dut->o_geom_uop_index_w_o;
  g.reset_vector = dut->o_geom_reset_vector_o;
  g.seq_w = dut->o_geom_seq_w_o;
  g.ret_id_w = dut->o_geom_ret_id_w_o;
  return g;
}

template <typename Wide>
uint64_t PayloadLane(const Wide& wide, uint32_t lane) {
  return static_cast<uint64_t>(wide[lane * 2]) |
         (static_cast<uint64_t>(wide[lane * 2 + 1]) << 32);
}


template <typename Wide>
uint32_t WideWord(const Wide& wide, uint32_t index) {
  return static_cast<uint32_t>(wide[index]);
}

std::string FindRepoRoot() {
  std::string dir = ".";
  for (int depth = 0; depth < 8; ++depth) {
    std::FILE* probe = std::fopen((dir + "/config/profiles/p0.json").c_str(), "r");
    if (probe != nullptr) {
      std::fclose(probe);
      return dir;
    }
    dir += "/..";
  }
  return std::string();
}

// ============================================================================
// Source-register decode (RV64I + M + Zicsr), enough to find operand edges
// ============================================================================
// The gate does not need an architectural reference -- the host oracle is that
// -- it needs only the *operand edges* of a program, so that a value produced
// in one cluster and consumed in the other can be named. rs1 is bits [19:15]
// and rs2 is bits [24:20]; whether each is a register or an immediate field
// depends on the opcode, and that table is the whole of this function.
struct Operands {
  int rs1 = -1;
  int rs2 = -1;
};

Operands DecodeSources(uint32_t insn) {
  Operands out;
  const uint32_t opcode = insn & 0x7Fu;
  const int rs1 = static_cast<int>((insn >> 15) & 0x1Fu);
  const int rs2 = static_cast<int>((insn >> 20) & 0x1Fu);
  switch (opcode) {
    case 0x33:  // OP:         rd, rs1, rs2
    case 0x3B:  // OP-32
    case 0x63:  // BRANCH
    case 0x23:  // STORE
      out.rs1 = rs1;
      out.rs2 = rs2;
      break;
    case 0x13:  // OP-IMM
    case 0x1B:  // OP-IMM-32
    case 0x03:  // LOAD
    case 0x67:  // JALR
    case 0x73:  // SYSTEM (CSR*; ECALL/EBREAK have rs1 = x0)
    case 0x0F:  // MISC-MEM (FENCE; rs1 is a field, x0)
      out.rs1 = rs1;
      break;
    default:
      break;  // LUI, AUIPC, JAL, and anything else: no register source
  }
  return out;
}

// ============================================================================
// The host oracle, run as a subprocess (the same expectation CASE=core.corpus_sweep uses)
// ============================================================================
struct OracleRow {
  std::string program;
  int input = 0;
  uint64_t c = 0;
  uint64_t sig[4] = {0, 0, 0, 0};
};

bool IsProgramRow(const std::string& token) {
  if (token.size() < 5) return false;
  if (token[0] != 'p') return false;
  if (!std::isdigit(static_cast<unsigned char>(token[1]))) return false;
  if (!std::isdigit(static_cast<unsigned char>(token[2]))) return false;
  return token[3] == '_';
}

bool RunOracle(const std::string& repo, std::vector<OracleRow>* rows,
               std::string* detail) {
  const std::string command = "python3 " + repo + "/tools/host_oracle.py --all 2>&1";
  std::FILE* pipe = popen(command.c_str(), "r");
  if (pipe == nullptr) {
    *detail = "cannot start `" + command + "`";
    return false;
  }
  std::string output;
  char line[4096];
  while (std::fgets(line, sizeof(line), pipe) != nullptr) output += line;
  const int status = pclose(pipe);
  if (status != 0) {
    *detail = "`tools/host_oracle.py --all` exited " + Dec(static_cast<uint64_t>(status)) +
              "; the oracle disagrees with the corpus declaration, the golden file or "
              "its own input-sensitivity check:\n" + output;
    return false;
  }
  std::istringstream text(output);
  std::string row_text;
  while (std::getline(text, row_text)) {
    std::istringstream row(row_text);
    std::string name;
    if (!(row >> name)) continue;
    if (!IsProgramRow(name)) continue;
    std::string index, a, b, c, s0, s1, s2, s3, traps;
    if (!(row >> index >> a >> b >> c >> s0 >> s1 >> s2 >> s3 >> traps)) continue;
    OracleRow entry;
    entry.program = name;
    entry.input = std::atoi(index.c_str());
    entry.c = std::strtoull(c.c_str(), nullptr, 16);
    entry.sig[0] = std::strtoull(s0.c_str(), nullptr, 16);
    entry.sig[1] = std::strtoull(s1.c_str(), nullptr, 16);
    entry.sig[2] = std::strtoull(s2.c_str(), nullptr, 16);
    entry.sig[3] = std::strtoull(s3.c_str(), nullptr, 16);
    rows->push_back(entry);
  }
  if (rows->empty()) {
    *detail = "the oracle printed no rows:\n" + output;
    return false;
  }
  return true;
}

// ============================================================================
// One retired instruction
// ============================================================================
struct RetireRec {
  uint64_t seq = 0;
  uint64_t pc = 0;
  uint64_t insn = 0;
  uint64_t len = 0;
  uint64_t id = 0;
  uint64_t reg_we = 0;
  uint64_t rd = 0;
  uint64_t value = 0;
  uint64_t store = 0;
  uint64_t store_addr = 0;
  uint64_t store_data = 0;
  uint64_t store_size = 0;
  uint64_t csr_we = 0;
  uint64_t csr_addr = 0;
  uint64_t csr_value = 0;
  uint64_t trap = 0;
  uint64_t trap_cause = 0;
  uint64_t trap_tval = 0;
  int cluster = -1;   // the cluster the DUT granted this instruction's uop to
  uint64_t grant_cycle = 0;  // the cycle that uop was granted (trace location)

  bool operator==(const RetireRec& o) const {
    return seq == o.seq && pc == o.pc && insn == o.insn && len == o.len &&
           reg_we == o.reg_we && rd == o.rd && value == o.value && store == o.store &&
           store_addr == o.store_addr && store_data == o.store_data &&
           store_size == o.store_size && csr_we == o.csr_we && csr_addr == o.csr_addr &&
           csr_value == o.csr_value && trap == o.trap && trap_cause == o.trap_cause &&
           trap_tval == o.trap_tval;
  }
};

// The canonical-event projection of one retire record. The live observe path
// and the resumed process's EventTap rebuild both go through this one
// conversion, so a restored event stream cannot drift from an executed one.
mosaic::RetireEvent TapEventFromRec(const RetireRec& r) {
  mosaic::RetireEvent ev;
  ev.hart = 0;
  ev.seq = r.seq;
  ev.pc = r.pc;
  ev.insn = static_cast<uint32_t>(r.insn);
  ev.has_rd = (r.reg_we != 0);
  ev.rd = static_cast<uint8_t>(r.rd);
  ev.rd_value = r.value;
  ev.is_trap = (r.trap != 0);
  ev.cause = r.trap_cause;
  ev.tval = r.trap_tval;
  ev.is_store = (r.store != 0);
  ev.store_address = r.store_addr;
  ev.store_data = r.store_data;
  ev.store_size = static_cast<unsigned>(r.store_size);
  return ev;
}

// ============================================================================
// Trace conditions
// ============================================================================
struct Observation {
  bool seen = false;
  uint64_t cycle = 0;
  uint64_t event = 0;
  std::string detail;
};

struct TraceConditions {
  Observation all_clusters_alive;    // every built cluster holds un-retired in-flight work
  Observation all_clusters_iq;       // every built issue queue holds live uops at once
  Observation remote_route;
  Observation wb_collision;
  Observation ooo_completion;
  bool in_order = false;
  uint64_t retire_events = 0;
  std::string in_order_detail;
};

// ============================================================================
// One run's record
// ============================================================================
struct RunRecord {
  std::string program;
  int input = 0;
  bool fab_dyn = false;
  bool finished = false;
  bool passed = false;
  uint64_t cycles = 0;
  uint64_t retires_port = 0;
  uint64_t redirects = 0;
  uint64_t traps = 0;
  uint64_t rob_occupied_end = 0;
  uint64_t desc_live_end = 0;
  uint64_t invariant_violations = 0;
  std::string invariant_first;
  bool signature_readable = false;
  uint64_t signature[4] = {0, 0, 0, 0};

  // One entry per built cluster, read from the per-cluster arrays.
  std::vector<uint32_t> cluster_alu, cluster_br;
  uint32_t muldiv = 0;
  // One entry per routable target: words 0..clusters-1 the built clusters,
  // then the shared MUL/DIV+FP route and the LSU.
  std::vector<uint32_t> unit_issues;
  uint32_t wb_collision_ctr = 0;

  // Cache counters -- required to be zero for the frozen p0 no-cache build.
  uint32_t pmu_dcache_txn = 0, pmu_dcache_hit = 0, pmu_dcache_miss = 0;
  uint32_t pmu_dcache_refill = 0, pmu_dcache_wb = 0;

  std::vector<RetireRec> retires;      // in program order
  std::vector<int> cluster_by_pos;     // cluster of the uop at each program position
  TraceConditions trace;

};

#if defined(MOSAIC_TB_CHECKPOINT)
// Independently executed p0 reference facts. The binary contains the same
// ELF hash, complete architectural effects and final RAM; no DUT-derived
// expected values. The bytes are immutable inputs, not a live reference CPU.
class ReferenceFacts {
 public:
  void Load(const std::string& path, const std::vector<uint8_t>& elf_sha256) {
    std::ifstream file(path, std::ios::binary | std::ios::ate);
    if (!file) Fail("reference", "REFERENCE_INPUT_MISSING: " + path);
    const std::streamoff length = file.tellg();
    constexpr size_t kMaxEvents = 262144;
    constexpr size_t kHeaderBytes = 104;
    constexpr size_t kEventBytes = 128;
    const uint64_t maximum = kHeaderBytes + kMaxEvents * kEventBytes + MOSAIC_RAM_SIZE;
    if (length < static_cast<std::streamoff>(kHeaderBytes) ||
        static_cast<uint64_t>(length) > maximum) {
      Fail("reference", "REFERENCE_INPUT_LENGTH_INVALID");
    }
    bytes_.resize(static_cast<size_t>(length));
    file.seekg(0);
    if (!file.read(reinterpret_cast<char*>(bytes_.data()), length)) {
      Fail("reference", "REFERENCE_INPUT_TRUNCATED");
    }
    if (std::memcmp(bytes_.data(), "MOSREF01", 8) != 0 ||
        elf_sha256.size() != 32 ||
        std::memcmp(bytes_.data() + 8, elf_sha256.data(), 32) != 0) {
      Fail("reference", "REFERENCE_INPUT_ELF_OR_VERSION_MISMATCH");
    }
    count_ = Word(40);
    stop_pc_ = Word(48);
    ram_base_ = Word(56);
    ram_size_ = Word(64);
    if (count_ == 0 || count_ > kMaxEvents ||
        ram_base_ != MOSAIC_RAM_BASE || ram_size_ != MOSAIC_RAM_SIZE ||
        bytes_.size() != kHeaderBytes + count_ * kEventBytes + ram_size_) {
      Fail("reference", "REFERENCE_INPUT_BOUNDS_MISMATCH");
    }
    ram_offset_ = kHeaderBytes + count_ * kEventBytes;
    sha256_ = mosaic::Sha256Hex(bytes_.data(), bytes_.size());
  }

  const std::string& sha256() const { return sha256_; }
  uint64_t Signature(size_t index) const { return Word(72 + 8 * index); }
  uint64_t RamWord(uint64_t offset) const { return Word(ram_offset_ + offset); }
  uint64_t ram_base() const { return ram_base_; }
  uint64_t ram_size() const { return ram_size_; }

  bool CompareStep(size_t index, const RetireRec& actual, uint32_t seq_width,
                   std::string* detail) const {
    if (index >= count_) return CheckPark(actual, detail);
    if (index != 0 && actual.pc != Word(104 + (index - 1) * 128 + 8)) {
      *detail = "REFERENCE_EVENT_MISMATCH: prior next_pc at event " + Dec(index);
      return false;
    }
    return CompareRecord(index, actual, seq_width, false, 0, detail);
  }

  bool Compare(const RunRecord& actual, uint32_t seq_width,
               std::string* detail) const {
    const size_t comparable = std::min(static_cast<size_t>(count_),
                                       actual.retires.size());
    for (size_t i = 0; i < comparable; ++i) {
      const bool next_observed = i + 1 < actual.retires.size();
      const uint64_t next_pc = next_observed ? actual.retires[i + 1].pc : 0;
      if (!CompareRecord(i, actual.retires[i], seq_width,
                         next_observed, next_pc, detail)) return false;
    }
    if (actual.retires.size() <= count_) {
      *detail = "REFERENCE_TRANSITION_UNOBSERVED: complete trace and park required";
      return false;
    }
    for (size_t i = count_; i < actual.retires.size(); ++i) {
      if (!CheckPark(actual.retires[i], detail)) return false;
    }
    *detail = Dec(count_) + " independent events and strict park suffix agree";
    return true;
  }

 private:
  bool CheckPark(const RetireRec& r, std::string* detail) const {
    if (r.pc == stop_pc_ && r.insn == 0x0000006fu &&
        !r.reg_we && !r.store && !r.csr_we && !r.trap) return true;
    *detail = "REFERENCE_POST_EXIT_EVENT: unexpected architectural effect";
    return false;
  }

  bool CompareRecord(size_t index, const RetireRec& r, uint32_t seq_width,
                     bool next_observed, uint64_t next_pc,
                     std::string* detail) const {
    static const char* fields[16] = {
        "pc", "next_pc", "insn", "reg_we", "rd", "value",
        "store", "store_addr", "store_data", "store_size",
        "csr_we", "csr_addr", "csr_value", "trap", "cause", "tval"};
    if (r.seq != (index & ((UINT64_C(1) << seq_width) - 1))) {
      *detail = "REFERENCE_SEQUENCE_MISMATCH: event " + Dec(index);
      return false;
    }
    const uint64_t values[16] = {
        r.pc, next_pc, r.insn, r.reg_we, r.rd, r.value,
        r.store, r.store_addr, r.store_data, r.store_size,
        r.csr_we, r.csr_addr, r.csr_value, r.trap, r.trap_cause, r.trap_tval};
    for (size_t field = 0; field < 16; ++field) {
      if (field == 1 && !next_observed) continue;
      if ((field == 4 || field == 5) && !r.reg_we) continue;
      if (field >= 7 && field <= 9 && !r.store) continue;
      if ((field == 11 || field == 12) && !r.csr_we) continue;
      if ((field == 14 || field == 15) && !r.trap) continue;
      uint64_t got = values[field];
      uint64_t expected = Word(104 + index * 128 + field * 8);
      if (field == 8) {
        const uint64_t size = Word(104 + index * 128 + 9 * 8);
        if (size > 3) Fail("reference", "REFERENCE_STORE_WIDTH_INVALID");
        const uint64_t mask = size == 3
                                  ? UINT64_MAX
                                  : (UINT64_C(1) << (8 * (1u << size))) - 1;
        got &= mask;
        expected &= mask;
      }
      if (got != expected) {
        *detail = "REFERENCE_EVENT_MISMATCH: event " + Dec(index) +
                  " field=" + fields[field] + " expected=" + U64(expected) +
                  " actual=" + U64(got);
        return false;
      }
    }
    return true;
  }

  uint64_t Word(size_t offset) const {
    uint64_t value = 0;
    for (unsigned i = 0; i < 8; ++i) {
      value |= static_cast<uint64_t>(bytes_[offset + i]) << (8 * i);
    }
    return value;
  }
  std::vector<uint8_t> bytes_;
  std::string sha256_;
  uint64_t count_ = 0;
  uint64_t stop_pc_ = 0;
  uint64_t ram_base_ = 0;
  uint64_t ram_size_ = 0;
  size_t ram_offset_ = 0;
};

// ---------------------------------------------------------------------------
// Explicit envelope encoding for the harness half of the snapshot (V-039).
// Every field is positional, every container is bounded: the load path walks
// the exact same sequence and rejects any version, identity or bound mismatch
// instead of guessing. cluster_by_pos is NOT serialized -- it is recomputed
// from retires exactly as Run() derives it.
// ---------------------------------------------------------------------------
constexpr size_t kMaxRetireRecords = 1u << 24;
constexpr size_t kMaxNamedTable = 1u << 16;

void PutObservation(CheckpointWriter* w, const Observation& o) {
  w->Bool(o.seen);
  w->U64(o.cycle);
  w->U64(o.event);
  w->Str(o.detail);
}

bool GetObservation(CheckpointReader* r, Observation* o, std::string* detail) {
  if (!r->Bool(&o->seen) || !r->U64(&o->cycle) || !r->U64(&o->event) ||
      !r->Str(&o->detail, kMaxDetailString)) {
    *detail = "observation truncated: " + r->error();
    return false;
  }
  return true;
}

void PutTraceConditions(CheckpointWriter* w, const TraceConditions& t) {
  PutObservation(w, t.all_clusters_alive);
  PutObservation(w, t.all_clusters_iq);
  PutObservation(w, t.remote_route);
  PutObservation(w, t.wb_collision);
  PutObservation(w, t.ooo_completion);
  w->Bool(t.in_order);
  w->U64(t.retire_events);
  w->Str(t.in_order_detail);
}

bool GetTraceConditions(CheckpointReader* r, TraceConditions* t, std::string* detail) {
  if (!GetObservation(r, &t->all_clusters_alive, detail) ||
      !GetObservation(r, &t->all_clusters_iq, detail) ||
      !GetObservation(r, &t->remote_route, detail) ||
      !GetObservation(r, &t->wb_collision, detail) ||
      !GetObservation(r, &t->ooo_completion, detail)) {
    return false;
  }
  if (!r->Bool(&t->in_order) || !r->U64(&t->retire_events) ||
      !r->Str(&t->in_order_detail, kMaxDetailString)) {
    *detail = "trace conditions truncated: " + r->error();
    return false;
  }
  return true;
}

void PutRetireRec(CheckpointWriter* w, const RetireRec& x) {
  w->U64(x.seq);
  w->U64(x.pc);
  w->U64(x.insn);
  w->U64(x.len);
  w->U64(x.id);
  w->U64(x.reg_we);
  w->U64(x.rd);
  w->U64(x.value);
  w->U64(x.store);
  w->U64(x.store_addr);
  w->U64(x.store_data);
  w->U64(x.store_size);
  w->U64(x.csr_we);
  w->U64(x.csr_addr);
  w->U64(x.csr_value);
  w->U64(x.trap);
  w->U64(x.trap_cause);
  w->U64(x.trap_tval);
  w->I32(static_cast<int32_t>(x.cluster));
  w->U64(x.grant_cycle);
}

bool GetRetireRec(CheckpointReader* r, RetireRec* x, std::string* detail) {
  int32_t cluster = 0;
  if (!r->U64(&x->seq) || !r->U64(&x->pc) || !r->U64(&x->insn) || !r->U64(&x->len) ||
      !r->U64(&x->id) || !r->U64(&x->reg_we) || !r->U64(&x->rd) || !r->U64(&x->value) ||
      !r->U64(&x->store) || !r->U64(&x->store_addr) || !r->U64(&x->store_data) ||
      !r->U64(&x->store_size) || !r->U64(&x->csr_we) || !r->U64(&x->csr_addr) ||
      !r->U64(&x->csr_value) || !r->U64(&x->trap) || !r->U64(&x->trap_cause) ||
      !r->U64(&x->trap_tval) || !r->I32(&cluster) || !r->U64(&x->grant_cycle)) {
    *detail = "retire record truncated: " + r->error();
    return false;
  }
  x->cluster = static_cast<int>(cluster);
  return true;
}

void PutU32Vector(CheckpointWriter* w, const std::vector<uint32_t>& v) {
  w->U64(v.size());
  for (uint32_t x : v) w->U32(x);
}

bool GetU32Vector(CheckpointReader* r, std::vector<uint32_t>* v, std::string* detail) {
  uint64_t n = 0;
  if (!r->Count(&n, kMaxNamedTable)) {
    *detail = "counter vector truncated: " + r->error();
    return false;
  }
  v->assign(static_cast<size_t>(n), 0);
  for (uint32_t& x : *v) {
    if (!r->U32(&x)) {
      *detail = "counter vector truncated: " + r->error();
      return false;
    }
  }
  return true;
}

void PutRunRecord(CheckpointWriter* w, const RunRecord& rec) {
  w->Str(rec.program);
  w->I32(static_cast<int32_t>(rec.input));
  w->Bool(rec.fab_dyn);
  w->Bool(rec.finished);
  w->Bool(rec.passed);
  w->U64(rec.cycles);
  w->U64(rec.retires_port);
  w->U64(rec.redirects);
  w->U64(rec.traps);
  w->U64(rec.rob_occupied_end);
  w->U64(rec.desc_live_end);
  w->U64(rec.invariant_violations);
  w->Str(rec.invariant_first);
  w->Bool(rec.signature_readable);
  for (int i = 0; i < 4; i++) w->U64(rec.signature[i]);
  PutU32Vector(w, rec.cluster_alu);
  PutU32Vector(w, rec.cluster_br);
  w->U32(rec.muldiv);
  PutU32Vector(w, rec.unit_issues);
  w->U32(rec.wb_collision_ctr);
  w->U32(rec.pmu_dcache_txn);
  w->U32(rec.pmu_dcache_hit);
  w->U32(rec.pmu_dcache_miss);
  w->U32(rec.pmu_dcache_refill);
  w->U32(rec.pmu_dcache_wb);
  w->U64(rec.retires.size());
  for (const RetireRec& r : rec.retires) PutRetireRec(w, r);
  PutTraceConditions(w, rec.trace);
}

bool GetRunRecord(CheckpointReader* r, RunRecord* rec, std::string* detail) {
  int32_t input = 0;
  if (!r->Str(&rec->program, kMaxIdentityString) || !r->I32(&input) ||
      !r->Bool(&rec->fab_dyn) || !r->Bool(&rec->finished) || !r->Bool(&rec->passed) ||
      !r->U64(&rec->cycles) || !r->U64(&rec->retires_port) || !r->U64(&rec->redirects) ||
      !r->U64(&rec->traps) || !r->U64(&rec->rob_occupied_end) ||
      !r->U64(&rec->desc_live_end) || !r->U64(&rec->invariant_violations) ||
      !r->Str(&rec->invariant_first, kMaxDetailString) ||
      !r->Bool(&rec->signature_readable)) {
    *detail = "run record truncated: " + r->error();
    return false;
  }
  rec->input = static_cast<int>(input);
  for (int i = 0; i < 4; i++) {
    if (!r->U64(&rec->signature[i])) {
      *detail = "run record signature truncated: " + r->error();
      return false;
    }
  }
  if (!GetU32Vector(r, &rec->cluster_alu, detail) ||
      !GetU32Vector(r, &rec->cluster_br, detail) || !r->U32(&rec->muldiv) ||
      !GetU32Vector(r, &rec->unit_issues, detail) || !r->U32(&rec->wb_collision_ctr) ||
      !r->U32(&rec->pmu_dcache_txn) || !r->U32(&rec->pmu_dcache_hit) ||
      !r->U32(&rec->pmu_dcache_miss) || !r->U32(&rec->pmu_dcache_refill) ||
      !r->U32(&rec->pmu_dcache_wb)) {
    *detail = "run record counters truncated: " + r->error() + " / " + *detail;
    return false;
  }
  uint64_t retire_count = 0;
  if (!r->Count(&retire_count, kMaxRetireRecords)) {
    *detail = "run record retire stream truncated: " + r->error();
    return false;
  }
  rec->retires.resize(static_cast<size_t>(retire_count));
  for (RetireRec& x : rec->retires) {
    if (!GetRetireRec(r, &x, detail)) return false;
  }
  if (!GetTraceConditions(r, &rec->trace, detail)) return false;
  rec->cluster_by_pos.clear();
  rec->cluster_by_pos.reserve(rec->retires.size());
  for (const RetireRec& x : rec->retires) rec->cluster_by_pos.push_back(x.cluster);
  return true;
}

#ifndef MOSAIC_TB_CHECKPOINT_BUILD_ID
#error "Checkpoint builds must carry their exact source/config identity"
#endif
#define MOSAIC_CHECKPOINT_STRINGIFY_INNER(value) #value
#define MOSAIC_CHECKPOINT_STRINGIFY(value) MOSAIC_CHECKPOINT_STRINGIFY_INNER(value)
const char* CheckpointBuildId() {
  return MOSAIC_CHECKPOINT_STRINGIFY(MOSAIC_TB_CHECKPOINT_BUILD_ID);
}
const char* CompiledReferenceId() {
#if defined(MOSAIC_TB_REFERENCE_INPUT_SHA256)
  return MOSAIC_CHECKPOINT_STRINGIFY(MOSAIC_TB_REFERENCE_INPUT_SHA256);
#else
  return "";
#endif
}
#undef MOSAIC_CHECKPOINT_STRINGIFY
#undef MOSAIC_CHECKPOINT_STRINGIFY_INNER

// The injection compiled into THIS binary. The snapshot records it, and the
// resumed process refuses a snapshot whose token does not match: an injection
// switch is compile-time, so a build with a different one is a different fault.
const char* InjectionToken() {
#if defined(MOSAIC_FAB_MUTANT_DYN_SWAP_SRC)
  return "MOSAIC_FAB_MUTANT_DYN_SWAP_SRC";
#else
  return "none";
#endif
}

// Thrown from the cycle hook when a requested snapshot has been written; main
// catches this, not the generic Failure, and answers with RESULT SNAPSHOT.
struct CheckpointCaptured {
  std::string path;
  uint64_t cycle = 0;
  uint64_t events = 0;
  std::string sha256;
  std::string program;
  uint32_t program_index = 0;
  std::vector<uint8_t> elf_sha256;  // 32 raw bytes, as captured
};
#endif  // MOSAIC_TB_CHECKPOINT

// ============================================================================
// The runner
// ============================================================================
class Runner {
 public:
  Runner(Vmosaic_core_tb* dut, const Geometry& g) : dut_(dut), g_(g) {}

#if defined(MOSAIC_TB_CHECKPOINT)
  // Mid-run capture wiring (V-039). All pointers are main-owned and only read
  // between cycles; a null pointer disables the corresponding hook.
  struct SettleScan {
    uint64_t limit_events = 0;
    bool capped = false;
    struct Point {
      std::string program;
      uint64_t cycle = 0;
      uint64_t events = 0;
    };
    std::vector<Point> points;
    static constexpr size_t kMaxPoints = 1u << 20;
  };
  struct CaptureRequest {
    std::string program;
    uint64_t cycle = 0;
    uint64_t events = 0;
    std::string path;
  };
  struct ScheduleContext {
    uint32_t program_index = 0;
    std::vector<uint8_t> elf_sha256;   // 32 raw bytes
    const RunRecord* fixed_record = nullptr;
    const TraceConditions* gate = nullptr;
    const std::string* remote_route_program = nullptr;
    uint64_t remote_route_pos = 0;
  };
  void SetScan(SettleScan* scan) { scan_ = scan; }
  void SetCapture(const CaptureRequest* capture) { capture_ = capture; }
  void SetScheduleContext(const ScheduleContext* schedule) { schedule_ = schedule; }
  bool CompareReferenceRam(const ReferenceFacts& reference, std::string* detail) {
    for (uint64_t offset = 0; offset < reference.ram_size(); offset += 8) {
      uint64_t actual = 0;
      if (dut_mem_.Read(reference.ram_base() + offset, 8, &actual) !=
          mosaic::AccessStatus::kOk) {
        *detail = "REFERENCE_RAM_UNOBSERVED: addr=" +
                  U64(reference.ram_base() + offset);
        return false;
      }
      const uint64_t expected = reference.RamWord(offset);
      if (actual != expected) {
        *detail = "REFERENCE_RAM_MISMATCH: addr=" +
                  U64(reference.ram_base() + offset) + " expected=" +
                  U64(expected) + " actual=" + U64(actual);
        return false;
      }
    }
    *detail = Dec(reference.ram_size()) + " independent final RAM bytes agree";
    return true;
  }
  void SetReference(const ReferenceFacts* reference) { reference_ = reference; }
  // The waveform tracer is main-owned external state (never checkpointed);
  // the Runner only forwards the run's own cycle counter inside the window.
#if defined(MOSAIC_TB_TRACE)
  void SetTracer(TraceSink* tracer, uint64_t begin, uint64_t end) {
    tracer_ = tracer;
    trace_begin_ = begin;
    trace_end_ = end;
  }
#endif
#endif

  RunRecord Run(const ProgImage& image, const std::string& program, int input,
                bool fab_dyn, uint64_t max_cycles, mosaic::EventTap* tap) {
    RunRecord record;
    record.program = program;
    record.input = input;
    record.fab_dyn = fab_dyn;
    program_ = program;

    dut_mem_ = mosaic::MemoryModel();
    {
      std::string detail;
      if (!dut_mem_.LoadImage(image.elf(), &detail)) Fail("setup", detail);
    }
    // crt0 reads FROMHOST and overwrites input word 0 with it when non-zero.
    // The corpus programs are built with input 0, so FROMHOST stays zero; the
    // input word the memory model was loaded with is the declared one.
    (void)input;

    Imem imem(&image);
    DataMem dmem(&dut_mem_);
    imem.Reset();
    dmem.Reset();

    cycles_ = 0;
    violations_ = 0;
    seq_width_ = g_.seq_w;
    ret_id_width_ = g_.ret_id_w;
    invariant_first_.clear();
    last_commit_ = 0;
    last_alloc_ = 0;
    last_progress_ = 0;
    retires_.clear();
#if defined(MOSAIC_TB_CHECKPOINT)
    reference_failure_.clear();
#endif
    fab_dyn_ = fab_dyn;
    cluster_by_index_.assign(static_cast<size_t>(g_.rob_entries), -1);
    grant_cycle_.assign(static_cast<size_t>(g_.rob_entries), 0);
    inflight_.assign(g_.clusters, 0);
    trace_ = TraceConditions{};
    tap_ = tap;

    dut_->clk = 0;
    dut_->rst = 1;
    dut_->fab_dyn_i = fab_dyn ? 1 : 0;
    dut_->eval();
    for (int i = 0; i < kResetCycles; i++) Cycle(true, &imem, &dmem);

    const RunStatus status = DriveCore(&imem, &dmem, max_cycles);
    if (status != RunStatus::kReferenceMismatch) {
      for (int i = 0; i < kSettleCycles; i++) Cycle(false, &imem, &dmem);
    }
    FinishRecord(&record, status);
    if (!record.finished && status != RunStatus::kReferenceMismatch) {
      std::string why = "the run did not reach the program's exit protocol";
      if (status == RunStatus::kStalled) {
        why = "no commit and no allocation for " + Dec(kStallCycles) + " cycles";
      } else {
        why = "the cycle bound was reached";
      }
      Fail(fab_dyn ? "dynamic run" : "fixed run", why + " (" + program + ")");
    }
    return record;
  }

#if defined(MOSAIC_TB_CHECKPOINT)
  // Continue the CURRENT program's dynamic run from a loaded snapshot. Every
  // bit of machine and harness state was restored by LoadCheckpoint; this
  // method deliberately runs no reset and no reset-adjacent preamble, and the
  // model is never reloaded from the image (the image is re-read only to serve
  // further instruction fetches, under the hash the snapshot binds).
  RunRecord ResumeRun(const ProgImage& image, const std::string& program, int input,
                      bool fab_dyn, uint64_t max_cycles, mosaic::EventTap* tap) {
    RunRecord record;
    record.program = program;
    record.input = input;
    record.fab_dyn = fab_dyn;
    program_ = program;

    fab_dyn_ = fab_dyn;
    seq_width_ = g_.seq_w;
    ret_id_width_ = g_.ret_id_w;
    tap_ = tap;

    Imem imem(&image);
    DataMem dmem(&dut_mem_);
    {
      CheckpointReader reader(imem_snapshot_.data(), imem_snapshot_.size());
      std::string detail;
      if (!imem.RestoreCheckpoint(&reader, &detail)) Fail("resume", detail);
      if (!reader.AtEnd()) Fail("resume", "instruction-memory snapshot has trailing bytes");
    }
    {
      CheckpointReader reader(dmem_snapshot_.data(), dmem_snapshot_.size());
      std::string detail;
      if (!dmem.RestoreCheckpoint(&reader, &detail)) Fail("resume", detail);
      if (!reader.AtEnd()) Fail("resume", "data-memory snapshot has trailing bytes");
    }
    imem_snapshot_.clear();
    imem_snapshot_.shrink_to_fit();
    dmem_snapshot_.clear();
    dmem_snapshot_.shrink_to_fit();

    const RunStatus status = DriveCore(&imem, &dmem, max_cycles);
    if (status != RunStatus::kReferenceMismatch) {
      for (int i = 0; i < kSettleCycles; i++) Cycle(false, &imem, &dmem);
    }
    FinishRecord(&record, status);
    if (!record.finished && status != RunStatus::kReferenceMismatch) {
      std::string why = "the run did not reach the program's exit protocol";
      if (status == RunStatus::kStalled) {
        why = "no commit and no allocation for " + Dec(kStallCycles) + " cycles";
      } else {
        why = "the cycle bound was reached";
      }
      Fail(fab_dyn ? "resumed dynamic run" : "resumed fixed run", why + " (" + program + ")");
    }
    return record;
  }

  // Identity inputs the envelope records at capture and re-checks at load.
  void SetRunIdentity(uint64_t seed, uint64_t max_cycles) {
    options_seed_ = seed;
    options_max_cycles_ = max_cycles;
  }

  struct SnapshotHeader {
    std::string program;
    uint32_t program_index = 0;
    uint64_t events = 0;
    uint64_t cycle = 0;
    std::string envelope_sha256;
  };

  // Restore one snapshot taken by WriteSnapshot: generated model state first
  // (VerilatedRestore; a stream from a different model aborts right there),
  // then the explicit envelope, validated field by field against THIS build's
  // identity before any of it is trusted. Portable metadata mismatches return
  // false with a reason; malformed native framing and oversized lengths fail
  // through Verilator's fatal path. A snapshot never falls back to reset.
  // The event tap is rebuilt
  // from the restored retire stream through the same conversion the live
  // observe path uses, so the canonical event stream continues seamlessly.
  bool LoadCheckpoint(const std::string& path, const std::vector<uint8_t>& elf_sha256,
                      uint64_t seed, uint64_t max_cycles,
                      const std::string& expect_program, uint32_t expect_program_index,
                      mosaic::EventTap* tap, RunRecord* fixed_record,
                      TraceConditions* gate, std::string* remote_route_program,
                      uint64_t* remote_route_pos, SnapshotHeader* header,
                      std::string* detail) {
    constexpr uint64_t kMaxEnvelope = UINT64_C(1) << 30;
    std::vector<uint8_t> envelope;
    {
      VerilatedRestore is;
      is.open(path);
      if (!is.isOpen()) {
        *detail = "cannot open the snapshot file: " + path;
        return false;
      }
      is >> *dut_;  // generated full-model state; mismatch aborts (fail-closed)
      uint64_t size = 0;
      is >> size;
      if (size > kMaxEnvelope) {
        *detail = "snapshot envelope length " + std::to_string(size) +
                  " exceeds the " + std::to_string(kMaxEnvelope) + " byte bound";
        // The unread envelope cannot be closed normally: close() validates the
        // trailer at the current cursor. Report the bound before that fatal
        // destructor path can replace it with an end-signature error.
        VL_FATAL_MT(path.c_str(), 0, "", detail->c_str());
        return false;
      }
      envelope.resize(static_cast<size_t>(size));
      is.read(envelope.data(), envelope.size());
      is.close();  // VerilatedRestore validates its end-of-file signature here
      if (is.isOpen()) {
        *detail = "the snapshot file did not close cleanly (truncated?)";
        return false;
      }
    }

    CheckpointReader r(envelope.data(), envelope.size());
    uint64_t magic = 0;
    uint32_t version = 0;
    std::string tool_version;
    std::string saved_build_id, saved_injection;
    std::vector<uint8_t> saved_elf(32, 0);
    std::string program;
    uint32_t program_index = 0;
    uint8_t phase = 0;
    uint64_t events = 0;
    uint64_t cycle = 0;
    bool fab_dyn = false;
    uint64_t saved_seed = 0;
    uint64_t saved_max_cycles = 0;
    if (!r.U64(&magic) || !r.U32(&version) || !r.Str(&tool_version, kMaxIdentityString) ||
        !r.Str(&saved_build_id, kMaxIdentityString) ||
        !r.Str(&saved_injection, kMaxIdentityString) ||
        !r.Bytes(saved_elf.data(), saved_elf.size()) ||
        !r.Str(&program, kMaxIdentityString) || !r.U32(&program_index) || !r.U8(&phase) ||
        !r.U64(&events) || !r.U64(&cycle) || !r.Bool(&fab_dyn) || !r.U64(&saved_seed) ||
        !r.U64(&saved_max_cycles)) {
      *detail = "snapshot envelope header truncated: " + r.error();
      return false;
    }
    if (magic != kEnvelopeMagic) {
      *detail = "the file is not this harness's snapshot envelope";
      return false;
    }
    if (version != kEnvelopeVersion) {
      *detail = "snapshot envelope version " + std::to_string(version) +
                " is not the supported version " + std::to_string(kEnvelopeVersion);
      return false;
    }
    if (tool_version != Verilated::productVersion()) {
      *detail = "snapshot was written by Verilator '" + tool_version + "', this binary is '" +
                Verilated::productVersion() + "'";
      return false;
    }
    if (saved_build_id != CheckpointBuildId() || saved_injection != InjectionToken()) {
      *detail = "snapshot source/config/build or injection identity mismatch";
      return false;
    }
    if (saved_elf != elf_sha256) {
      *detail = "snapshot was taken over a different program image (ELF hash mismatch)";
      return false;
    }
    if (program != expect_program) {
      *detail = "snapshot names program '" + program + "' but resume was asked for '" +
                expect_program + "'";
      return false;
    }
    if (program_index != expect_program_index) {
      *detail = "snapshot program index " + std::to_string(program_index) +
                " does not match the schedule position " +
                std::to_string(expect_program_index);
      return false;
    }
    if (phase != kPhaseDynRun) {
      *detail = "snapshot phase is not the dynamic run";
      return false;
    }
    if (!fab_dyn) {
      *detail = "snapshot was not taken in the dynamic configuration";
      return false;
    }
    if (saved_seed != seed || saved_max_cycles != max_cycles) {
      *detail = "snapshot seed/max-cycles (" + std::to_string(saved_seed) + "/" +
                std::to_string(saved_max_cycles) + ") do not match this run's (" +
                std::to_string(seed) + "/" + std::to_string(max_cycles) + ")";
      return false;
    }
    Geometry saved_geom;
    if (!r.U32(&saved_geom.xlen) || !r.U32(&saved_geom.clusters) ||
        !r.U32(&saved_geom.retire_width) || !r.U32(&saved_geom.rob_entries) ||
        !r.U32(&saved_geom.rob_index_w) || !r.U32(&saved_geom.rob_gen_w) ||
        !r.U32(&saved_geom.uop_index_w) || !r.U64(&saved_geom.reset_vector) ||
        !r.U32(&saved_geom.seq_w) || !r.U32(&saved_geom.ret_id_w)) {
      *detail = "snapshot geometry truncated: " + r.error();
      return false;
    }
    if (saved_geom.xlen != g_.xlen || saved_geom.clusters != g_.clusters ||
        saved_geom.retire_width != g_.retire_width ||
        saved_geom.rob_entries != g_.rob_entries ||
        saved_geom.rob_index_w != g_.rob_index_w ||
        saved_geom.rob_gen_w != g_.rob_gen_w ||
        saved_geom.uop_index_w != g_.uop_index_w ||
        saved_geom.reset_vector != g_.reset_vector || saved_geom.seq_w != g_.seq_w ||
        saved_geom.ret_id_w != g_.ret_id_w) {
      *detail = "snapshot geometry does not match this build's elaborated config";
      return false;
    }

    uint64_t context_time = 0;
    uint64_t saved_cycles = 0;
    uint64_t saved_violations = 0;
    if (!r.U64(&context_time) || !r.U64(&saved_cycles) || !r.U64(&saved_violations) ||
        !r.U64(&last_commit_) || !r.U64(&last_alloc_) || !r.U64(&last_progress_) ||
        !r.Str(&invariant_first_, kMaxDetailString) || !r.U32(&seq_width_) ||
        !r.U32(&ret_id_width_)) {
      *detail = "snapshot harness cursors truncated: " + r.error();
      return false;
    }
    cycles_ = saved_cycles;
    violations_ = saved_violations;
    Verilated::time(context_time);

    uint64_t retire_count = 0;
    if (!r.Count(&retire_count, kMaxRetireRecords)) {
      *detail = "snapshot retire stream truncated: " + r.error();
      return false;
    }
    retires_.clear();
    retires_.reserve(static_cast<size_t>(retire_count));
    for (uint64_t i = 0; i < retire_count; ++i) {
      RetireRec rec;
      if (!GetRetireRec(&r, &rec, detail)) return false;
      retires_.push_back(rec);
      tap->Record(TapEventFromRec(rec));  // rebuild the canonical event stream
    }
    uint64_t table_len = 0;
    if (!r.Count(&table_len, kMaxNamedTable) ||
        static_cast<size_t>(table_len) != static_cast<size_t>(g_.rob_entries)) {
      *detail = "snapshot cluster-by-index table does not match the ROB size";
      return false;
    }
    cluster_by_index_.assign(static_cast<size_t>(table_len), -1);
    for (int& c : cluster_by_index_) {
      int32_t v = 0;
      if (!r.I32(&v)) {
        *detail = "snapshot cluster table truncated: " + r.error();
        return false;
      }
      c = static_cast<int>(v);
    }
    if (!r.Count(&table_len, kMaxNamedTable) ||
        static_cast<size_t>(table_len) != static_cast<size_t>(g_.rob_entries)) {
      *detail = "snapshot grant-cycle table does not match the ROB size";
      return false;
    }
    grant_cycle_.assign(static_cast<size_t>(table_len), 0);
    for (uint64_t& t : grant_cycle_) {
      if (!r.U64(&t)) {
        *detail = "snapshot grant-cycle table truncated: " + r.error();
        return false;
      }
    }
    if (!r.Count(&table_len, kMaxNamedTable) ||
        static_cast<size_t>(table_len) != static_cast<size_t>(g_.clusters)) {
      *detail = "snapshot in-flight table does not match the cluster count";
      return false;
    }
    inflight_.assign(static_cast<size_t>(table_len), 0);
    for (int& n : inflight_) {
      int64_t v = 0;
      if (!r.I64(&v) || v < 0) {
        *detail = "snapshot in-flight table truncated or negative: " + r.error();
        return false;
      }
      n = static_cast<int>(v);
    }
    if (!GetTraceConditions(&r, &trace_, detail)) return false;

    // Instruction and data port queues: stored as bounded sub-sections for
    // ResumeRun to decode into the fresh port objects it constructs, and
    // length-checked here so corruption is caught at load.
    uint64_t section_len = 0;
    if (!r.U64(&section_len) || section_len > r.remaining()) {
      *detail = "snapshot instruction-port section length is out of bounds";
      return false;
    }
    imem_snapshot_.assign(envelope.begin() + static_cast<long>(r.consumed()),
                          envelope.begin() + static_cast<long>(r.consumed() + section_len));
    if (!r.Skip(static_cast<size_t>(section_len))) {
      *detail = "snapshot instruction-port section skipped past the end: " + r.error();
      return false;
    }
    if (!r.U64(&section_len) || section_len > r.remaining()) {
      *detail = "snapshot data-port section length is out of bounds";
      return false;
    }
    dmem_snapshot_.assign(envelope.begin() + static_cast<long>(r.consumed()),
                          envelope.begin() + static_cast<long>(r.consumed() + section_len));
    if (!r.Skip(static_cast<size_t>(section_len))) {
      *detail = "snapshot data-port section skipped past the end: " + r.error();
      return false;
    }

    if (!r.U64(&section_len) || section_len > r.remaining()) {
      *detail = "snapshot memory section length is out of bounds";
      return false;
    }
    CheckpointReader memory_section(envelope.data() + r.consumed(),
                                    static_cast<size_t>(section_len));
    std::string mem_detail;
    if (!dut_mem_.RestoreCheckpoint(&memory_section, &mem_detail)) {
      *detail = "snapshot memory state rejected: " + mem_detail;
      return false;
    }
    if (!r.Skip(static_cast<size_t>(section_len))) return false;

    uint8_t observe_knob = 0;
    uint8_t accept_knob = 0;
    uint64_t presented = 0;
    uint64_t accepted = 0;
    if (!r.U8(&observe_knob) || !r.U8(&accept_knob) || !r.U64(&presented) ||
        !r.U64(&accepted)) {
      *detail = "snapshot bus-reset state truncated: " + r.error();
      return false;
    }
    // The bus-reset knobs are run constants, not machine state: a snapshot
    // taken with a negative control engaged is not a shipping snapshot.
    if (observe_knob != 0 || accept_knob != 0 || presented != 0 || accepted != 0) {
      *detail = "snapshot records reset-time bus traffic or an engaged negative "
                "control; refusing to resume it";
      return false;
    }

    if (!GetTraceConditions(&r, gate, detail)) return false;
    if (!r.Str(remote_route_program, kMaxIdentityString) || !r.U64(remote_route_pos)) {
      *detail = "snapshot schedule accumulators truncated: " + r.error();
      return false;
    }
    if (!GetRunRecord(&r, fixed_record, detail)) return false;

    uint64_t tail = 0;
    if (!r.U64(&tail) || tail != kEnvelopeTailMagic) {
      *detail = "snapshot tail signature missing or wrong: the envelope is "
                "truncated or from a different schema";
      return false;
    }
    if (!r.AtEnd()) {
      *detail = "snapshot envelope has " + std::to_string(r.remaining()) +
                " trailing bytes";
      return false;
    }

    header->program = program;
    header->program_index = program_index;
    header->events = events;
    header->cycle = cycle;
    header->envelope_sha256 = Sha256Hex(envelope.data(), envelope.size());
    return true;
  }
#endif

 private:
  enum class RunStatus { kPass, kStalled, kTimeout, kReferenceMismatch };

  // The post-reset body of a run: cycle until the exit protocol, the cycle
  // bound or the stall bound. Shared by the from-reset and the resumed run so
  // the two cannot drift.
  RunStatus DriveCore(Imem* imem, DataMem* dmem, uint64_t max_cycles) {
    RunStatus status = RunStatus::kTimeout;
    while (true) {
      Cycle(false, imem, dmem);
#if defined(MOSAIC_TB_CHECKPOINT)
      if (!reference_failure_.empty()) return RunStatus::kReferenceMismatch;
#endif
      if (dut_mem_.finished()) {
        status = RunStatus::kPass;
        break;
      }
      if (cycles_ >= max_cycles) break;
      if (cycles_ - last_progress_ > kStallCycles) {
        status = RunStatus::kStalled;
        break;
      }
    }
    return status;
  }

  // Snapshot the live machine into a RunRecord (end-of-run ports, counters,
  // retire stream, signature read-back). Shared by both run paths.
  void FinishRecord(RunRecord* record, RunStatus status) {
    record->finished = (status == RunStatus::kPass);
    record->passed = dut_mem_.passed();
    record->cycles = cycles_;
    record->retires_port = dut_->o_commit_o;
    record->redirects = dut_->o_redirect_o;
    record->traps = dut_->o_csr_trap_o;
    record->rob_occupied_end = dut_->o_rob_occupied_o;
    record->desc_live_end = dut_->o_desc_live_o;
    record->invariant_violations = violations_;
    record->invariant_first = invariant_first_;
    record->retires = retires_;
    record->trace = trace_;
    record->wb_collision_ctr = dut_->o_wb_collision_o;
    record->pmu_dcache_txn = dut_->o_pmu_dcache_txn_ctr_o;
    record->pmu_dcache_hit = dut_->o_pmu_dcache_hit_ctr_o;
    record->pmu_dcache_miss = dut_->o_pmu_dcache_miss_ctr_o;
    record->pmu_dcache_refill = dut_->o_pmu_dcache_refill_ctr_o;
    record->pmu_dcache_wb = dut_->o_pmu_dcache_wb_ctr_o;
    record->cluster_alu.assign(g_.clusters, 0);
    record->cluster_br.assign(g_.clusters, 0);
    for (uint32_t c = 0; c < g_.clusters; c++) {
      record->cluster_alu[c] = dut_->o_c_alu_o[c];
      record->cluster_br[c] = dut_->o_c_br_o[c];
    }
    record->muldiv = dut_->o_muldiv_o;
    record->unit_issues.assign(g_.clusters + 2, 0);
    for (uint32_t u = 0; u < g_.clusters + 2; ++u) {
      record->unit_issues[u] = WideWord(dut_->o_fab_unit_issues_o, u);
    }
    for (const RetireRec& r : retires_) record->cluster_by_pos.push_back(r.cluster);
    {
      std::vector<uint64_t> words;
      if (dut_mem_.ReadSignature(&words) && words.size() == 4) {
        record->signature_readable = true;
        for (int k = 0; k < 4; k++) record->signature[k] = words[k];
      }
    }
  }

  void Note(const std::string& text) {
    violations_++;
    if (invariant_first_.empty()) {
      invariant_first_ = "cycle " + Dec(cycles_) + ": " + text;
    }
  }

  void Observe() {
    const uint32_t mask = (g_.retire_width >= 32)
                              ? 0xFFFFFFFFu
                              : ((1u << g_.retire_width) - 1u);
    const uint32_t valid = static_cast<uint32_t>(dut_->ev_valid_o) & mask;

    // ------------------------------------------------------- trace condition 1
    // Every built cluster held live work at the same instant. Two observations,
    // both reported: the strong one is that each cluster has at least one
    // granted, un-retired uop in flight (the "alive" the card means); the
    // secondary one is the built issue queues' own occupancy counts being
    // non-zero in one cycle.
    if (!trace_.all_clusters_alive.seen) {
      bool all_alive = g_.clusters > 0;
      for (uint32_t c = 0; c < g_.clusters; c++) {
        if (inflight_[c] <= 0) all_alive = false;
      }
      if (all_alive) {
        std::string in_flight;
        for (uint32_t c = 0; c < g_.clusters; c++) {
          if (!in_flight.empty()) in_flight += " ";
          in_flight += Dec(inflight_[c]);
        }
        trace_.all_clusters_alive.seen = true;
        trace_.all_clusters_alive.cycle = cycles_;
        trace_.all_clusters_alive.event = retires_.size();
        trace_.all_clusters_alive.detail = "in flight [" + in_flight + "]";
      }
    }
    if (!trace_.all_clusters_iq.seen) {
      bool all_live = g_.clusters > 0;
      for (uint32_t c = 0; c < g_.clusters; c++) {
        if (dut_->o_c_count_o[c] == 0) all_live = false;
      }
      if (all_live) {
        std::string occ;
        for (uint32_t c = 0; c < g_.clusters; c++) {
          if (!occ.empty()) occ += " ";
          occ += Dec(dut_->o_c_count_o[c]);
        }
        trace_.all_clusters_iq.seen = true;
        trace_.all_clusters_iq.cycle = cycles_;
        trace_.all_clusters_iq.event = retires_.size();
        trace_.all_clusters_iq.detail = "iq_occ=[" + occ + "]";
      }
    }

    // ------------------------------------------------------- trace condition 3
    // A writeback collision: the DUT's own arbiter counter advanced.
    if (!trace_.wb_collision.seen && dut_->o_wb_collision_o > 0) {
      trace_.wb_collision.seen = true;
      trace_.wb_collision.cycle = cycles_;
      trace_.wb_collision.event = retires_.size();
      trace_.wb_collision.detail = "arbiter collisions=" + Dec(dut_->o_wb_collision_o);
    }

    // ------------------------------------------------------- trace condition 4
    // An out-of-order completion: a completion is published for a ROB entry that
    // is not the head, while the head is occupied and not yet complete.
    if (!trace_.ooo_completion.seen && dut_->o_wb_pub_valid_o != 0 &&
        dut_->o_dbg_head_valid_o != 0 && dut_->o_dbg_head_complete_o == 0 &&
        dut_->o_wb_pub_index_o != dut_->o_dbg_head_index_o) {
      trace_.ooo_completion.seen = true;
      trace_.ooo_completion.cycle = cycles_;
      trace_.ooo_completion.event = retires_.size();
      trace_.ooo_completion.detail =
          "completed rob_index=" + Dec(dut_->o_wb_pub_index_o) +
          " while head rob_index=" + Dec(dut_->o_dbg_head_index_o) +
          " is occupied and incomplete";
    }

    // ------------------------------------------------------------ grant trace
    // The cluster each uop is granted to, keyed by rob index. The ROB frees an
    // index only when its previous occupant retires, so an index-keyed map
    // cleared at retire is unambiguous.
    for (uint32_t c = 0; c < g_.clusters; c++) {
      if (dut_->o_c_grant_valid_o[c] == 0) continue;
      const uint64_t index = GrantIndex(dut_->o_c_grant_uop_o[c]);
      if (index < g_.rob_entries) {
        cluster_by_index_[index] = static_cast<int>(c);
        grant_cycle_[index] = cycles_;
      }
      inflight_[c]++;
    }

    // --------------------------------------------------------- retire stream
    for (uint32_t lane = 0; lane < g_.retire_width && lane < 32; lane++) {
      if ((valid & (1u << lane)) == 0) continue;
      RetireRec r;
      r.seq = mosaic::PackedField(dut_->ev_seq_o, lane, seq_width_);
      r.pc = PayloadLane(dut_->ev_pc_o, lane);
      r.insn = mosaic::PackedField(dut_->ev_insn_o, lane, 32);
      r.len = mosaic::PackedField(dut_->ev_len_o, lane, 3);
      r.id = mosaic::PackedField(dut_->ev_id_o, lane, ret_id_width_);
      r.reg_we = mosaic::PackedField(dut_->ev_reg_we_o, lane, 1);
      r.rd = mosaic::PackedField(dut_->ev_rd_o, lane, 5);
      r.value = PayloadLane(dut_->ev_value_o, lane);
      r.store = mosaic::PackedField(dut_->ev_store_o, lane, 1);
      r.store_addr = PayloadLane(dut_->ev_store_addr_o, lane);
      r.store_data = PayloadLane(dut_->ev_store_data_o, lane);
      r.store_size = mosaic::PackedField(dut_->ev_store_size_o, lane, 3);
      r.csr_we = mosaic::PackedField(dut_->ev_csr_we_o, lane, 1);
      r.csr_addr = mosaic::PackedField(dut_->ev_csr_addr_o, lane, 12);
      r.csr_value = PayloadLane(dut_->ev_csr_value_o, lane);
      r.trap = mosaic::PackedField(dut_->ev_trap_o, lane, 1);
      r.trap_cause = PayloadLane(dut_->ev_trap_cause_o, lane);
      r.trap_tval = PayloadLane(dut_->ev_trap_tval_o, lane);
      // The lane's ROB index: lane 0 is the head, lane 1 the entry behind it.
      if (dut_->o_dbg_head_valid_o != 0) {
        const uint64_t index = (static_cast<uint64_t>(dut_->o_dbg_head_index_o) + lane) %
                               g_.rob_entries;
        r.cluster = cluster_by_index_[index];
        r.grant_cycle = grant_cycle_[index];
        cluster_by_index_[index] = -1;
      }
      if (r.cluster >= 0) inflight_[r.cluster]--;
      retires_.push_back(r);
#if defined(MOSAIC_TB_CHECKPOINT)
      if (reference_ != nullptr && reference_failure_.empty()) {
        reference_->CompareStep(retires_.size() - 1, r, g_.seq_w,
                                &reference_failure_);
      }
#endif
      if (tap_ != nullptr) tap_->Record(TapEventFromRec(r));
    }

    // ------------------------------------------------------- in-order retire
    // The event port's own sequence is per-hart monotonic and the retire unit
    // publishes in program order; a reordered retirement would break it.
    if (!retires_.empty()) {
      const uint64_t n = retires_.size();
      const uint64_t seq_mask = (UINT64_C(1) << g_.seq_w) - 1;
      if (n >= 2 && retires_[n - 1].seq != ((retires_[n - 2].seq + 1) & seq_mask)) {
        Note("retire sequence did not advance by one at event " + Dec(n - 1) +
             " (seq " + Dec(retires_[n - 2].seq) + " -> " +
             Dec(retires_[n - 1].seq) + ")");
      }
    }

    // --------------------------------------------------- standing invariants
    if (dut_->o_squash_nc_o != 0 || dut_->o_squash_under_o != 0 ||
        dut_->o_journal_ovf_o != 0) {
      Note("recovery counters: squash_nc=" + Dec(dut_->o_squash_nc_o) + " under=" +
           Dec(dut_->o_squash_under_o) + " journal=" + Dec(dut_->o_journal_ovf_o));
    }
    if (dut_->o_rob_occupied_o > g_.rob_entries) {
      Note("ROB occupancy " + Dec(dut_->o_rob_occupied_o) + " exceeds " +
           Dec(g_.rob_entries));
    }
    if (dut_->o_mem_lq_query_mismatch_o != 0) {
      Note("the load queue's forwarding-query cross-check tripped: " +
           Dec(dut_->o_mem_lq_query_mismatch_o));
    }
    if (dut_->o_mem_sq_auth_o > dut_->o_mem_sq_occupied_o) {
      Note("store-queue authorised prefix " + Dec(dut_->o_mem_sq_auth_o) +
           " exceeds occupancy " + Dec(dut_->o_mem_sq_occupied_o));
    }

    const bool progressed = (dut_->o_commit_o != last_commit_) ||
                            (dut_->o_wb_pub_valid_o != 0) ||
                            (dut_->o_dbg_alloc_ctr_o != last_alloc_);
    last_commit_ = dut_->o_commit_o;
    last_alloc_ = dut_->o_dbg_alloc_ctr_o;
    if (progressed) last_progress_ = cycles_;
  }

  uint64_t GrantIndex(uint64_t grant_uop) const {
    const uint32_t shift = g_.rob_gen_w + g_.uop_index_w;
    return (grant_uop >> shift) & ((UINT64_C(1) << g_.rob_index_w) - 1);
  }

  void Cycle(bool rst, Imem* imem, DataMem* dmem) {
    dut_->rst = rst ? 1 : 0;
    dut_->fab_dyn_i = fab_dyn_ ? 1 : 0;
    // The frozen p0 configuration, driven explicitly so the case cannot be
    // fooled by a default: no cache, no locality, no vector coalescing change,
    // no lane-quota request.
    dut_->cache_en_i = 0;
    dut_->loc_llb_en_i = 0;
    dut_->loc_pf_en_i = 0;
    dut_->loc_pf_conf_thresh_i = 0;
    dut_->loc_snoop_all_i = 0;
    dut_->vec_coalesce_dis_i = 0;
    dut_->lane_quota_req_i = 0;
    dut_->lane_quota_val_i = 0;

    dut_->imem_req_ready_i = 1;
    if (imem->HasResponse()) {
      const Imem::Request& r = imem->Response();
      dut_->imem_rsp_valid_i = 1;
      dut_->imem_rsp_rdata_i = static_cast<uint32_t>(imem->ResponseWord());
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
    if (dmem->HasResponse()) {
      const DataMem::Rsp& r = dmem->CurrentResponse();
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
    dut_->irq_soft_i = 0;
    dut_->irq_timer_i = 0;
    dut_->irq_ext_i = 0;
    dut_->mtime_i = 0;
    dut_->ext_write_valid_i = 0;
    dut_->ext_write_addr_i = 0;
    dut_->ext_write_bytes_i = 0;

    dut_->eval();

    if (!rst) Observe();

    if (bus_reset_.MayAccept(rst, (dut_->imem_req_valid_o != 0) &&
                                      (dut_->imem_req_ready_i != 0))) {
      imem->Accept(dut_->imem_req_addr_o, dut_->imem_req_id_o, dut_->imem_req_epoch_o);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->imem_rsp_valid_i != 0) &&
        (dut_->imem_rsp_ready_o != 0)) {
      imem->PopResponse();
    }
    imem->Advance();

    if (bus_reset_.MayAccept(rst, (dut_->dmem_req_valid_o != 0) &&
                                      (dut_->dmem_req_ready_i != 0))) {
      DataMem::Request r;
      r.we = dut_->dmem_req_we_o != 0;
      r.addr = dut_->dmem_req_addr_o;
      r.size = dut_->dmem_req_size_o;
      r.wstrb = dut_->dmem_req_wstrb_o;
      r.wdata = dut_->dmem_req_wdata_o;
      dmem->Accept(r, cycles_);
    }
    if (bus_reset_.MayDeliver(rst) && (dut_->dmem_rsp_valid_i != 0) &&
        (dut_->dmem_rsp_ready_o != 0)) {
      dmem->PopResponse();
    }
    dmem->Advance();

#if defined(MOSAIC_TB_TRACE)
    const bool trace_cycle = tracer_ != nullptr && fab_dyn_ &&
                             cycles_ + 1 >= trace_begin_ &&
                             cycles_ + 1 < trace_end_;
#endif
    dut_->clk = 0;
    dut_->eval();
    dut_->clk = 1;
    dut_->eval();
#if defined(MOSAIC_TB_TRACE)
    if (trace_cycle) tracer_->Dump((cycles_ + 1) * 2 - 1);
#endif
    dut_->clk = 0;
    dut_->eval();
    ++cycles_;

#if defined(MOSAIC_TB_TRACE)
    // The falling edge completes the same ROI cycle as the rising-edge dump.
    // The tracer is external and never changes the DUT or snapshot timeline.
    if (trace_cycle) tracer_->Dump(cycles_ * 2);
#endif

#if defined(MOSAIC_TB_CHECKPOINT)
    // End-of-cycle hook: the flops have taken their edge, the bus queues have
    // been updated, and `cycles_` counts this cycle. A cycle is *settled* when
    // neither port has anything in flight -- the only state point at which a
    // mid-run snapshot is taken, so the capture position is defined by the
    // machine's own quiescence and not by a guess about its idle pattern.
    if (scan_ != nullptr || capture_ != nullptr) {
      const bool settled = imem->Quiescent() && dmem->Quiescent();
      if (settled) {
        if (scan_ != nullptr && fab_dyn_ &&
            retires_.size() <= scan_->limit_events &&
            scan_->points.size() < SettleScan::kMaxPoints) {
          scan_->points.push_back(SettleScan::Point{program_, cycles_, retires_.size()});
        } else if (scan_ != nullptr && fab_dyn_ &&
                   retires_.size() <= scan_->limit_events) {
          scan_->capped = true;
        }
        if (capture_ != nullptr && fab_dyn_ && program_ == capture_->program &&
            cycles_ == capture_->cycle) {
          if (retires_.size() != capture_->events) {
            Fail("checkpoint",
                 "the capture cycle is settled but carries " +
                     Dec(static_cast<uint64_t>(retires_.size())) + " retire events, "
                     "not the " + Dec(capture_->events) +
                     " the settle scan recorded: the two processes are not executing "
                     "the same timeline");
          }
          CheckpointCaptured done;
          done.path = capture_->path;
          done.cycle = cycles_;
          done.events = retires_.size();
          done.program = program_;
          done.program_index = schedule_->program_index;
          done.elf_sha256 = schedule_->elf_sha256;
          if (!WriteSnapshot(imem, dmem, capture_->path, &done.sha256)) {
            Fail("checkpoint", "snapshot write failed: " + capture_->path);
          }
          throw CheckpointCaptured{done};
        }
      } else if (capture_ != nullptr && fab_dyn_ && program_ == capture_->program &&
                 cycles_ == capture_->cycle) {
        Fail("checkpoint",
             "the requested capture cycle " + Dec(capture_->cycle) +
                 " is not settled (a bus transaction is in flight): refusing to "
                 "snapshot a partially-written state point");
      }
    }
#endif
  }

#if defined(MOSAIC_TB_CHECKPOINT)
  // -------------------------------------------------------------- snapshot
  // One VerilatedSave file: the generated model's full state first (every RTL
  // register of every instance -- including whatever the injection define
  // adds), then one length-prefixed portable envelope with all harness state.
  // Only called from the Cycle hook, which owns the bus-model pointers.
  bool WriteSnapshot(Imem* imem, DataMem* dmem, const std::string& path,
                     std::string* sha_hex) {
    CheckpointWriter w;
    w.U64(kEnvelopeMagic);
    w.U32(kEnvelopeVersion);
    w.Str(Verilated::productVersion());
    w.Str(CheckpointBuildId());
    w.Str(InjectionToken());
    if (schedule_->elf_sha256.size() != 32) return false;
    w.Bytes(schedule_->elf_sha256.data(), schedule_->elf_sha256.size());
    w.Str(program_);
    w.U32(schedule_->program_index);
    w.U8(kPhaseDynRun);
    w.U64(retires_.size());
    w.U64(cycles_);
    w.Bool(fab_dyn_);
    w.U64(options_seed_);
    w.U64(options_max_cycles_);
    w.U32(g_.xlen);
    w.U32(g_.clusters);
    w.U32(g_.retire_width);
    w.U32(g_.rob_entries);
    w.U32(g_.rob_index_w);
    w.U32(g_.rob_gen_w);
    w.U32(g_.uop_index_w);
    w.U64(g_.reset_vector);
    w.U32(g_.seq_w);
    w.U32(g_.ret_id_w);
    // DUT context time: this harness drives clk manually and never advances
    // the context clock, so the domain is the constant recorded here (and the
    // resumed process is set back to exactly that value).
    w.U64(Verilated::time());
    w.U64(cycles_);
    w.U64(violations_);
    w.U64(last_commit_);
    w.U64(last_alloc_);
    w.U64(last_progress_);
    w.Str(invariant_first_);
    w.U32(seq_width_);
    w.U32(ret_id_width_);
    w.U64(retires_.size());
    for (const RetireRec& r : retires_) PutRetireRec(&w, r);
    w.U64(cluster_by_index_.size());
    for (int c : cluster_by_index_) w.I32(static_cast<int32_t>(c));
    w.U64(grant_cycle_.size());
    for (uint64_t t : grant_cycle_) w.U64(t);
    w.U64(inflight_.size());
    for (int n : inflight_) w.I64(static_cast<int64_t>(n));
    PutTraceConditions(&w, trace_);
    // The port queues ride as bounded, length-prefixed sub-sections: the load
    // path slices them out and ResumeRun decodes them into the fresh port
    // objects it constructs.
    {
      CheckpointWriter iw;
      imem->SaveCheckpoint(&iw);
      w.U64(iw.size());
      w.Bytes(iw.data().data(), iw.size());
    }
    {
      CheckpointWriter dw;
      dmem->SaveCheckpoint(&dw);
      w.U64(dw.size());
      w.Bytes(dw.data().data(), dw.size());
    }
    {
      CheckpointWriter memory;
      dut_mem_.SaveCheckpoint(&memory);
      w.U64(memory.size());
      w.Bytes(memory.data().data(), memory.size());
    }
    w.U8(bus_reset_.observe_reset_traffic() ? 1 : 0);
    w.U8(bus_reset_.accept_during_reset_control() ? 1 : 0);
    w.U64(bus_reset_.presented_during_reset());
    w.U64(bus_reset_.accepted_during_reset());
    PutTraceConditions(&w, *schedule_->gate);
    w.Str(*schedule_->remote_route_program);
    w.U64(schedule_->remote_route_pos);
    PutRunRecord(&w, *schedule_->fixed_record);
    w.U64(kEnvelopeTailMagic);

    const std::vector<uint8_t>& envelope = w.data();
    VerilatedSave os;
    os.open(path);
    if (!os.isOpen()) return false;
    os << *dut_;  // generated full-model state (--savable)
    os << static_cast<uint64_t>(envelope.size());
    os.write(envelope.data(), envelope.size());
    os.close();
    if (os.isOpen()) return false;  // close() must have flushed and shut it
    *sha_hex = Sha256Hex(envelope.data(), envelope.size());
    return true;
  }
#endif

  Vmosaic_core_tb* dut_;
  mosaic::BusResetGate bus_reset_;
  Geometry g_;
  mosaic::MemoryModel dut_mem_;
  mosaic::EventTap* tap_ = nullptr;
  uint32_t seq_width_ = 0;
  uint32_t ret_id_width_ = 0;
  uint64_t cycles_ = 0;
  uint64_t violations_ = 0;
  uint64_t last_commit_ = 0;
  uint64_t last_alloc_ = 0;
  uint64_t last_progress_ = 0;
  bool fab_dyn_ = false;
  std::string invariant_first_;
  std::vector<RetireRec> retires_;
  std::vector<int> cluster_by_index_;
  std::vector<uint64_t> grant_cycle_;
  std::vector<int> inflight_;  // one un-retired-grant counter per built cluster
  TraceConditions trace_;
  std::string program_;  // the run in progress (checkpoint hooks key on it)

#if defined(MOSAIC_TB_CHECKPOINT)
  SettleScan* scan_ = nullptr;
  const CaptureRequest* capture_ = nullptr;
  const ScheduleContext* schedule_ = nullptr;
#if defined(MOSAIC_TB_TRACE)
  TraceSink* tracer_ = nullptr;
  uint64_t trace_begin_ = 0;
  uint64_t trace_end_ = 0;
#endif
  std::vector<uint8_t> imem_snapshot_;  // sub-sections decoded by ResumeRun
  std::vector<uint8_t> dmem_snapshot_;
  uint64_t options_seed_ = 0;
  uint64_t options_max_cycles_ = 0;
  const ReferenceFacts* reference_ = nullptr;  // immutable, compile-bound snapshot input
  std::string reference_failure_;  // empty at every supported pre-difference snapshot
#endif
};

// ============================================================================
// Operand-edge analysis: a value produced in one cluster and consumed in the
// other is the cross-cluster route the machine's wakeup/PRF path carries.
// ============================================================================
struct RouteStats {
  uint64_t cross_cluster_edges = 0;
  std::string first;
};

RouteStats CrossClusterRoutes(const RunRecord& run) {
  RouteStats stats;
  std::vector<int> last_writer(32, -1);
  for (size_t j = 0; j < run.retires.size(); ++j) {
    const RetireRec& r = run.retires[j];
    if (r.len != 4) continue;  // the p0 corpus is not compressed
    const Operands ops = DecodeSources(static_cast<uint32_t>(r.insn));
    for (int src : {ops.rs1, ops.rs2}) {
      if (src <= 0) continue;
      const int producer = last_writer[src];
      if (producer < 0) continue;
      const int pc_cluster = run.cluster_by_pos[producer];
      const int cc_cluster = run.cluster_by_pos[j];
      if (pc_cluster >= 0 && cc_cluster >= 0 && pc_cluster != cc_cluster) {
        stats.cross_cluster_edges++;
        if (stats.first.empty()) {
          stats.first = "producer position " + Dec(producer) + " (cluster " +
                        Dec(pc_cluster) + ") -> consumer position " + Dec(j) +
                        " (cluster " + Dec(cc_cluster) + "), register x" +
                        Dec(src);
        }
      }
    }
    if (r.reg_we != 0 && r.rd != 0) last_writer[r.rd] = static_cast<int>(j);
  }
  return stats;
}

std::string SigLine(const uint64_t sig[4]) {
  return U64(sig[0]) + " " + U64(sig[1]) + " " + U64(sig[2]) + " " + U64(sig[3]);
}

// ---------------------------------------------------------------------------
// Checkpoint command line (V-039). Parsed before the ordinary Options so the
// checkpoint flags can be removed from what Options::Parse sees; an ordinary
// build (no -DMOSAIC_TB_CHECKPOINT) answers with an explicit refusal instead
// of letting the flags fall through as "unrecognised argument".
// ---------------------------------------------------------------------------
struct CheckpointCli {
  enum Mode { kNone, kScan, kSave, kLoad };
  Mode mode = kNone;
  bool present = false;
  uint64_t scan_limit = 0;
  std::string save_path;
  std::string load_path;
  std::string program;      // save: capture program; load: expected program
  uint64_t cycle = 0;       // save: capture cycle within that program's dyn run
  uint64_t events = 0;      // save: expected retire count at the capture cycle
  uint32_t index = 0;       // load: expected schedule position of `program`
  // ---- V-038/V-039 additions (component path and waveform ROI) ----
  // --single-image: run ONE program image instead of the registered
  // four-program schedule. This is a component run whose RESULT line can
  // never be the full gate's acceptance; the runner records the scope.
  std::string single_image;
  std::string program_name = "p01_addsub";  // stable image/snapshot label
  std::string reference_input;  // independently executed reference facts
  // --trace-fst/--trace-vcd: a bounded waveform ROI window [begin, end).
  std::string trace_path;
  bool trace_fst = false;
  uint64_t trace_begin = 0;
  uint64_t trace_end = 0;
};

bool ParseU64Arg(const char* text, uint64_t* out) {
  if (text == nullptr || *text == '\0') return false;
  char* end = nullptr;
  const unsigned long long value = std::strtoull(text, &end, 10);
  if (end == text || *end != '\0') return false;
  *out = static_cast<uint64_t>(value);
  return true;
}

bool ParseCheckpointArgs(int argc, char** argv, CheckpointCli* cli,
                         std::vector<char*>* filtered, std::string* error) {
  filtered->push_back(argv[0]);
  auto bad = [error](const std::string& why) {
    *error = why;
    return false;
  };
  for (int i = 1; i < argc; ++i) {
    const std::string flag = argv[i];
    const bool has_value = (i + 1) < argc;
    const char* value = has_value ? argv[i + 1] : "";
    if (flag == "--scan-settled") {
      if (!has_value) return bad("--scan-settled expects an event limit");
      cli->present = true;
      cli->mode = CheckpointCli::kScan;
      if (!ParseU64Arg(value, &cli->scan_limit) || cli->scan_limit == 0) {
        return bad("--scan-settled expects a positive event limit");
      }
      ++i;
      continue;
    }
    if (flag == "--checkpoint-save" || flag == "--checkpoint-load" ||
        flag == "--checkpoint-program" || flag == "--checkpoint-cycle" ||
        flag == "--checkpoint-events" || flag == "--checkpoint-index") {
      cli->present = true;
      if (!has_value) return bad(flag + " expects a value");
      if (flag == "--checkpoint-save") {
        cli->save_path = value;
        if (cli->mode == CheckpointCli::kNone) cli->mode = CheckpointCli::kSave;
      } else if (flag == "--checkpoint-load") {
        cli->load_path = value;
        if (cli->mode == CheckpointCli::kNone) cli->mode = CheckpointCli::kLoad;
      } else if (flag == "--checkpoint-program") {
        cli->program = value;
      } else if (flag == "--checkpoint-cycle") {
        if (!ParseU64Arg(value, &cli->cycle)) return bad("--checkpoint-cycle expects a number");
      } else if (flag == "--checkpoint-events") {
        if (!ParseU64Arg(value, &cli->events)) return bad("--checkpoint-events expects a number");
      } else {
        uint64_t index = 0;
        if (!ParseU64Arg(value, &index)) return bad("--checkpoint-index expects a number");
        cli->index = static_cast<uint32_t>(index);
      }
      ++i;
      continue;
    }
    if (flag == "--single-image" || flag == "--program-name" ||
        flag == "--reference-input" || flag == "--trace-fst" ||
        flag == "--trace-vcd" || flag == "--trace-begin" ||
        flag == "--trace-end") {
      if (!has_value) return bad(flag + " expects a value");
      if (flag == "--single-image") {
        cli->single_image = value;
      } else if (flag == "--program-name") {
        cli->program_name = value;
      } else if (flag == "--reference-input") {
        cli->reference_input = value;
      } else if (flag == "--trace-fst") {
        cli->trace_path = value;
        cli->trace_fst = true;
      } else if (flag == "--trace-vcd") {
        cli->trace_path = value;
        cli->trace_fst = false;
      } else if (flag == "--trace-begin") {
        if (!ParseU64Arg(value, &cli->trace_begin))
          return bad("--trace-begin expects a cycle number");
      } else {
        if (!ParseU64Arg(value, &cli->trace_end))
          return bad("--trace-end expects a cycle number");
      }
      ++i;
      continue;
    }
    filtered->push_back(argv[i]);
  }
#if defined(MOSAIC_TB_CHECKPOINT)
  const bool checkpoint_requested = cli->present;
#endif
  if (!cli->single_image.empty() || !cli->reference_input.empty() ||
      !cli->trace_path.empty() || cli->trace_begin != 0 || cli->trace_end != 0) {
    // Extended (V-038/V-039) flags force the same validation path as the
    // checkpoint flags, so a plain build can never silently ignore them.
    cli->present = true;
  }
  if (!cli->present) return true;
#if !defined(MOSAIC_TB_CHECKPOINT)
  (void)cli;
  return bad(
      "--single-image, --trace-* and the checkpoint flags need a binary built "
      "for the V-038/V-039 replay (Verilator --savable with "
      "-DMOSAIC_TB_CHECKPOINT); this build has no component, waveform or "
      "snapshot support, and none of the flags is ever silently ignored");
#else
  if (!cli->single_image.empty()) {
    if (cli->reference_input.empty()) {
      return bad("--single-image needs --reference-input: independently "
                 "executed architectural events and final RAM are required");
    }
    if (cli->program_name.empty()) {
      return bad("--program-name must provide a stable image label");
    }
    if (cli->mode == CheckpointCli::kLoad && cli->index != 0) {
      return bad("a single-image schedule has exactly one position; "
                 "--checkpoint-index must be 0");
    }
  }
  if (!cli->trace_path.empty() || cli->trace_begin != 0 || cli->trace_end != 0) {
#if defined(MOSAIC_TB_TRACE_FST)
    const bool fst_built = true;
#else
    const bool fst_built = false;
#endif
#if defined(MOSAIC_TB_TRACE_VCD)
    const bool vcd_built = true;
#else
    const bool vcd_built = false;
#endif
    const bool trace_supported = cli->trace_fst ? fst_built : vcd_built;
    if (!trace_supported) {
      return bad(std::string("--trace-") + (cli->trace_fst ? "fst" : "vcd") +
                 " needs a binary verilated with the matching --trace flag and "
                 "-DMOSAIC_TB_TRACE_" + (cli->trace_fst ? "FST" : "VCD") +
                 " on a checkpoint build; this binary was compiled for a "
                 "different (or no) waveform format, and there is no fallback");
    }
    if (cli->trace_path.empty() || cli->trace_begin == 0 || cli->trace_end == 0) {
      return bad("--trace-fst needs --trace-begin and --trace-end: only a "
                 "bounded ROI window is captured, never an unbounded trace");
    }
    if (cli->trace_begin >= cli->trace_end) {
      return bad("--trace-begin must be strictly below --trace-end");
    }
  }
  int modes = 0;
  if (cli->mode == CheckpointCli::kScan) modes++;
  if (!cli->save_path.empty()) modes++;
  if (!cli->load_path.empty()) modes++;
  if (modes != 1 && (checkpoint_requested || modes != 0)) {
    return bad("choose exactly one of --scan-settled, --checkpoint-save, --checkpoint-load");
  }
  if (cli->mode == CheckpointCli::kSave) {
    if (cli->save_path.empty() || cli->program.empty() || cli->cycle == 0) {
      return bad("--checkpoint-save needs --checkpoint-program and --checkpoint-cycle");
    }
  }
  if (cli->mode == CheckpointCli::kLoad &&
      (cli->load_path.empty() || cli->program.empty())) {
    return bad("--checkpoint-load needs --checkpoint-program and --checkpoint-index");
  }
  return true;
#endif
}

}  // namespace

int main(int argc, char** argv) {
  CheckpointCli cli;
  std::string cli_error;
  std::vector<char*> filtered_argv;
  if (!ParseCheckpointArgs(argc, argv, &cli, &filtered_argv, &cli_error)) {
    std::fprintf(stderr, "%s\n", cli_error.c_str());
    return mosaic::kExitUsage;
  }
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(static_cast<int>(filtered_argv.size()),
                              filtered_argv.data(), &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
#if defined(MOSAIC_TB_TRACE)
  Verilated::traceEverOn(true);
#endif

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_core_tb dut;

  std::string detail;
  bool passed = true;
  // Component mode (V-038): one image instead of the registered schedule.
  // The RESULT line then covers exactly that one image's component checks,
  // never the full prototype_gate acceptance; the detail says so.
  const bool single_image = !cli.single_image.empty();
#if defined(MOSAIC_TB_CHECKPOINT)
  ReferenceFacts reference;
#endif
#if defined(MOSAIC_TB_TRACE)
  // The tracer outlives the try block so a capture or failure path can close
  // its file explicitly; it is main-thread external state either way.
  std::unique_ptr<TraceSink> tracer;
#endif
  try {
    const std::string repo = FindRepoRoot();
    if (repo.empty()) {
      Fail("setup", "cannot find the repository root: no config/profiles/p0.json "
                    "above the working directory");
    }

    std::vector<OracleRow> oracle;
    {
      std::string oracle_detail;
      if (!RunOracle(repo, &oracle, &oracle_detail)) Fail("setup", oracle_detail);
    }
    auto oracle_lookup = [&](const std::string& program, int input) -> const OracleRow* {
      for (const OracleRow& row : oracle) {
        if (row.program == program && row.input == input) return &row;
      }
      return nullptr;
    };

    // The wrapper's geometry read-back settles on `eval`.
    dut.clk = 0;
    dut.rst = 1;
    dut.fab_dyn_i = 0;
    dut.eval();
    const Geometry geom = ReadGeometry(&dut);
    if (geom.retire_width == 0 || geom.rob_entries == 0) {
      Fail("setup", "the wrapper's geometry read-back is zero: the generated "
                    "config package did not elaborate");
    }
    // The gate aggregates the five trace conditions across every program and
    // every configuration; the dynamic configuration is the one the conditions
    // are asserted on.
    TraceConditions gate;
    std::string remote_route_program;
    uint64_t remote_route_pos = 0;

    // Component mode replaces the registered schedule with exactly one image
    // (the caller's file), labelled with the program whose oracle row still
    // applies. The snapshot envelope binds the ACTUAL image by sha256, so the
    // reduced binary cannot be confused with the original.
    std::vector<ProgramChoice> schedule_choices(
        kPrograms, kPrograms + sizeof(kPrograms) / sizeof(kPrograms[0]));
    if (single_image) {
      schedule_choices.assign(1, ProgramChoice{cli.program_name.c_str(), 0});
      std::printf("p0.prototype_gate [COMPONENT single-image]: image=%s "
                  "program=%s retire_width=%u rob=%u -- this run "
                  "covers ONE minimized image only and is NOT full "
                  "prototype_gate acceptance\n",
                  cli.single_image.c_str(), cli.program_name.c_str(),
                  geom.retire_width, geom.rob_entries);
    } else {
      std::printf("p0.prototype_gate: retire_width=%u rob=%u index_w=%u "
                  "gen_w=%u uop_w=%u programs=%zu\n",
                  geom.retire_width, geom.rob_entries, geom.rob_index_w,
                  geom.rob_gen_w, geom.uop_index_w,
                  sizeof(kPrograms) / sizeof(kPrograms[0]));
    }

    Runner runner(&dut, geom);
    const uint64_t max_cycles = options.max_cycles;
#if defined(MOSAIC_TB_TRACE)
    // The tracer lives on the main thread for the whole process (there is no
    // other thread: --threads 1), is opened before the schedule and closed
    // after it, and is NEVER serialized: a snapshot stores model + envelope
    // state only, and a resumed process opens its own trace file fresh.
    if (!cli.trace_path.empty()) {
#if defined(MOSAIC_TB_TRACE_FST) || defined(MOSAIC_TB_TRACE_VCD)
      if (cli.trace_fst) {
#if defined(MOSAIC_TB_TRACE_FST)
        tracer = std::unique_ptr<TraceSink>(
            std::make_unique<FstSink>(&dut, cli.trace_path));
#else
        Fail("setup", "this binary traces VCD only; --trace-fst is refused, "
                      "not silently rerouted");
#endif
      } else {
#if defined(MOSAIC_TB_TRACE_VCD)
        tracer = std::unique_ptr<TraceSink>(
            std::make_unique<VcdSink>(&dut, cli.trace_path));
#else
        Fail("setup", "this binary traces FST only; --trace-vcd is refused, "
                      "not silently rerouted");
#endif
      }
      if (!tracer->ok()) Fail("setup", tracer->error());
      runner.SetTracer(tracer.get(), cli.trace_begin, cli.trace_end);
#endif
    }
#endif
#if defined(MOSAIC_TB_CHECKPOINT)
    runner.SetRunIdentity(options.seed, max_cycles);
    Runner::SettleScan scan;
    Runner::CaptureRequest capture;
    Runner::ScheduleContext schedule;
    Runner::SnapshotHeader snapshot_header;
    if (cli.mode == CheckpointCli::kScan) {
      scan.limit_events = cli.scan_limit;
      runner.SetScan(&scan);
    }
    if (cli.mode == CheckpointCli::kSave) {
      capture.program = cli.program;
      capture.cycle = cli.cycle;
      capture.events = cli.events;
      capture.path = cli.save_path;
      runner.SetCapture(&capture);
    }
    runner.SetScheduleContext(&schedule);
    bool resumed = false;
    RunRecord resumed_fixed;
#endif

    // The gate aggregates the five trace conditions across every program and
    // every configuration; the dynamic configuration is the one the conditions
    // are asserted on.
    const size_t kProgramCount = schedule_choices.size();
    for (size_t program_index = 0; program_index < kProgramCount; program_index++) {
      const ProgramChoice& choice = schedule_choices[program_index];
      const std::string prog = choice.program;
      std::string elf_path = repo + "/tests/programs/build/" + prog +
                             ".i" + Dec(static_cast<uint64_t>(choice.input)) + ".elf";
      if (single_image) elf_path = cli.single_image;
#if defined(MOSAIC_TB_CHECKPOINT)
      // A resume runs only the schedule from the checkpoint's program on:
      // earlier programs are covered by the capture process's own records.
      if (cli.mode == CheckpointCli::kLoad && !resumed &&
          !(cli.index == program_index && cli.program == prog)) {
        continue;
      }
      {
        std::vector<uint8_t> elf_bytes;
        if (!ReadFileBytes(elf_path, &elf_bytes)) {
          Fail("setup", "cannot read the program image " + elf_path);
        }
        schedule.program_index = static_cast<uint32_t>(program_index);
        schedule.elf_sha256.assign(32, 0);
        Sha256 elf_hash;
        elf_hash.Update(elf_bytes.data(), elf_bytes.size());
        elf_hash.Finish(schedule.elf_sha256.data());
        if (single_image) {
          reference.Load(cli.reference_input, schedule.elf_sha256);
          const std::string compiled_reference = CompiledReferenceId();
          if (!compiled_reference.empty() &&
              reference.sha256() != compiled_reference) {
            Fail("reference", "REFERENCE_INPUT_BUILD_MISMATCH: immutable facts changed");
          }
          if ((cli.mode == CheckpointCli::kSave ||
               cli.mode == CheckpointCli::kLoad) && compiled_reference.empty()) {
            Fail("reference", "REFERENCE_SNAPSHOT_UNBOUND: rebuild with facts identity");
          }
          runner.SetReference(&reference);
        }
        schedule.gate = &gate;
        schedule.remote_route_program = &remote_route_program;
        schedule.remote_route_pos = remote_route_pos;
      }
#endif
      ProgImage image;
      std::string load_detail;
      if (!image.Load(elf_path, &load_detail)) {
        Fail("setup", load_detail + " (build the corpus with `make -C tests/programs all`)");
      }
      if (image.entry() != geom.reset_vector) {
        Fail("setup", "the image's entry " + U64(image.entry()) +
                          " is not the profile's reset vector " + U64(geom.reset_vector));
      }

      mosaic::EventTap tap;
      RunRecord fixed;
      RunRecord dyn;
#if defined(MOSAIC_TB_CHECKPOINT)
      if (cli.mode == CheckpointCli::kLoad && !resumed) {
        // The cursor program: restore the snapshot and continue its dynamic
        // run. No reset is run and the model is not reloaded from the image.
        if (!runner.LoadCheckpoint(cli.load_path, schedule.elf_sha256, options.seed,
                                   max_cycles, prog,
                                   static_cast<uint32_t>(program_index), &tap,
                                   &resumed_fixed, &gate, &remote_route_program,
                                   &remote_route_pos, &snapshot_header, &load_detail)) {
          Fail("resume", load_detail);
        }
        schedule.fixed_record = &resumed_fixed;
        resumed = true;
        std::printf("[checkpoint] resumed '%s' (index %u) at cycle %llu with %llu "
                    "retire events; envelope %s\n",
                    snapshot_header.program.c_str(), snapshot_header.program_index,
                    static_cast<unsigned long long>(snapshot_header.cycle),
                    static_cast<unsigned long long>(snapshot_header.events),
                    snapshot_header.envelope_sha256.c_str());
        fixed = resumed_fixed;
        dyn = runner.ResumeRun(image, prog, choice.input, true, max_cycles, &tap);
      } else
#endif
      {
#if defined(MOSAIC_TB_CHECKPOINT)
        // A capture firing during this program's dynamic run must serialize
        // this program's completed fixed run with it.
        schedule.fixed_record = &fixed;
#endif
        fixed = runner.Run(image, prog, choice.input, false, max_cycles, nullptr);
        dyn = runner.Run(image, prog, choice.input, true, max_cycles, &tap);
      }
      // Save the dynamic retire event stream immediately, before any check can
      // abort the run: the injected-fault replay compares these files, and an
      // injected build that fails a check must still leave its trace on disk.
      if (!options.out_dir.empty()) {
        std::string save_detail;
        const std::string path = options.out_dir + "/events." + prog + ".txt";
        if (!tap.Save(path, &save_detail)) {
          Fail("setup", "cannot save the event stream: " + save_detail);
        }
      }

#if defined(MOSAIC_TB_CHECKPOINT)
      if (single_image) {
        std::string compare_detail;
        const bool equal = reference.Compare(dyn, geom.seq_w, &compare_detail);
        reporter.Check(equal, "independent component architectural comparison: " +
                              compare_detail);
        const bool memory_equal = runner.CompareReferenceRam(reference, &compare_detail);
        reporter.Check(memory_equal, "independent component RAM comparison: " +
                                     compare_detail);
      }
#endif

      auto slash_list = [](const std::vector<uint32_t>& v) {
        std::string s;
        for (size_t i = 0; i < v.size(); i++) {
          if (!s.empty()) s += "/";
          s += Dec(v[i]);
        }
        return s;
      };
      auto space_list = [](const std::vector<uint32_t>& v) {
        std::string s;
        for (size_t i = 0; i < v.size(); i++) {
          if (!s.empty()) s += " ";
          s += Dec(v[i]);
        }
        return s;
      };
      std::printf("  %-14s in%d fixed(cycles=%llu alu=[%s] br=[%s] md=%u) "
                  "dyn(cycles=%llu alu=[%s] br=[%s] md=%u grants=[%s] "
                  "wbcoll=%u)\n",
                  prog.c_str(), choice.input,
                  static_cast<unsigned long long>(fixed.cycles),
                  slash_list(fixed.cluster_alu).c_str(),
                  slash_list(fixed.cluster_br).c_str(), fixed.muldiv,
                  static_cast<unsigned long long>(dyn.cycles),
                  slash_list(dyn.cluster_alu).c_str(),
                  slash_list(dyn.cluster_br).c_str(), dyn.muldiv,
                  space_list(dyn.unit_issues).c_str(), dyn.wb_collision_ctr);

      // ---- the architecture: fixed == dynamic == the oracle -----------------
      const OracleRow* row = oracle_lookup(prog, choice.input);
      bool sig_ok = dyn.signature_readable;
      uint64_t expected_signature[4] = {};
      if (!single_image) {
        sig_ok = sig_ok && row != nullptr;
        if (row != nullptr) {
          for (int k = 0; k < 4; ++k) expected_signature[k] = row->sig[k];
        }
      }
#if defined(MOSAIC_TB_CHECKPOINT)
      if (single_image) {
        for (int k = 0; k < 4; ++k) expected_signature[k] = reference.Signature(k);
      }
#endif
      for (int k = 0; sig_ok && k < 4; ++k) {
        sig_ok = dyn.signature[k] == expected_signature[k];
      }
      reporter.Check(sig_ok,
                     "the dynamic p0 configuration matches independent signature (" +
                     prog + "): expected " + SigLine(expected_signature) +
                     " got " + SigLine(dyn.signature));

      bool same_stream = (fixed.retires.size() == dyn.retires.size());
      if (same_stream) {
        for (size_t i = 0; i < fixed.retires.size(); ++i) {
          if (!(fixed.retires[i] == dyn.retires[i])) {
            same_stream = false;
            std::printf("    ARCHITECTURE DIVERGES at retire %zu: fixed %s pc=%s / "
                        "dynamic %s pc=%s\n",
                        i, Dec(fixed.retires[i].value).c_str(),
                        U64(fixed.retires[i].pc).c_str(),
                        Dec(dyn.retires[i].value).c_str(),
                        U64(dyn.retires[i].pc).c_str());
            break;
          }
        }
      }
      reporter.Check(same_stream,
                     "the fixed and dynamic p0 configurations retire the same "
                     "architecture (" + prog + ".i" +
                         Dec(static_cast<uint64_t>(choice.input)) + ", " +
                         Dec(dyn.retires.size()) + " events)");

      // ---- the frozen no-cache configuration --------------------------------
      const bool cache_silent = dyn.pmu_dcache_txn == 0 && dyn.pmu_dcache_hit == 0 &&
                                dyn.pmu_dcache_miss == 0 && dyn.pmu_dcache_refill == 0 &&
                                dyn.pmu_dcache_wb == 0;
      reporter.Check(cache_silent,
                     "the p0 configuration is the no-cache configuration (" +
                         prog + "): the L1D's PMU counters are all zero "
                         "(txn/hit/miss/refill/wb=" + Dec(dyn.pmu_dcache_txn) + "/" +
                         Dec(dyn.pmu_dcache_hit) + "/" + Dec(dyn.pmu_dcache_miss) + "/" +
                         Dec(dyn.pmu_dcache_refill) + "/" + Dec(dyn.pmu_dcache_wb) + ")");

      // ---- the invariants ---------------------------------------------------
      for (const RunRecord* r : {&fixed, &dyn}) {
        const std::string label = r->fab_dyn ? "dynamic" : "fixed";
        if (r->invariant_violations != 0) {
          std::printf("    %s invariant first (%s): %s\n", label.c_str(), prog.c_str(),
                      r->invariant_first.c_str());
        }
        reporter.Check(r->invariant_violations == 0,
                       label + " configuration (" + prog +
                           "): the machine's invariants hold every cycle");
        reporter.Check(r->rob_occupied_end == 0 && r->desc_live_end == 0,
                       label + " configuration (" + prog +
                           "): the ROB and the descriptor store drain at the exit protocol");
        reporter.Check(r->passed,
                       label + " configuration (" + prog +
                           "): the program's own exit protocol declares success");
      }

      // The fixed baseline is a live machine too: a mutant that pins every
      // macro to cluster 0 (the I-023 fail mode) must not pass this gate,
      // because a build with more than one cluster then never gets every
      // cluster alive. The dynamic steering would route around it in the
      // dynamic run, so the fixed run is where the property is asserted. The
      // shipping profile's wording is kept bit-for-bit so the control keeps
      // biting by name: on the default two-cluster build this check is the
      // two-cluster liveness the card wrote, not a loosened all-of-N form.
      // (Gate-only: a single-image component run asserts the architecture,
      // not the gate's multi-program liveness conditions.)
      if (!single_image) {
        const std::string alive_what =
            (geom.clusters == 2)
                ? std::string("two clusters were alive simultaneously")
                : Dec(geom.clusters) + " built clusters were alive simultaneously";
        reporter.Check(fixed.trace.all_clusters_alive.seen,
                       alive_what + " (fixed baseline, " + prog +
                           "): every built cluster held un-retired work" +
                           (fixed.trace.all_clusters_alive.seen
                                ? " -- first at cycle " +
                                      Dec(fixed.trace.all_clusters_alive.cycle)
                                : " -- never"));
      }

      // ---- trace condition 5: in-order retirement within a hart -------------
      // The retire port's per-hart sequence is assigned in retirement order and
      // its field is truncated to the contract width, so the k-th event must
      // carry seq == k (mod 2^seq_w). A dropped, duplicated or reordered retire
      // event breaks the +1 chain; the architectural order itself is separately
      // checked by the oracle signature above.
      const uint64_t seq_mod = (UINT64_C(1) << geom.seq_w) - 1;
      bool in_order = !dyn.retires.empty();
      std::string in_order_why;
      for (size_t i = 0; i < dyn.retires.size(); ++i) {
        if (dyn.retires[i].seq != (i & seq_mod)) {
          in_order = false;
          in_order_why = "event " + Dec(i) + " carried seq " +
                         Dec(dyn.retires[i].seq);
          break;
        }
      }
      gate.in_order = gate.in_order || in_order;
      gate.retire_events += dyn.retires.size();
      if (in_order) {
        gate.in_order_detail = prog + ": " + Dec(dyn.retires.size()) +
                               " events, seq == event index mod " + Dec(seq_mod + 1);
      }
      reporter.Check(in_order,
                     "retirement stayed in order within a hart (" + prog +
                         ", dynamic): the per-hart sequence advances by one per event for "
                         "all " + Dec(dyn.retires.size()) + " events" +
                         (in_order_why.empty() ? "" : " -- " + in_order_why));

      // ---- the dynamic all-clusters path actually occurred ------------------
      if (!gate.all_clusters_alive.seen && dyn.trace.all_clusters_alive.seen) {
        gate.all_clusters_alive = dyn.trace.all_clusters_alive;
        gate.all_clusters_alive.detail += " (" + prog + ")";
      }
      if (!gate.all_clusters_iq.seen && dyn.trace.all_clusters_iq.seen) {
        gate.all_clusters_iq = dyn.trace.all_clusters_iq;
        gate.all_clusters_iq.detail += " (" + prog + ")";
      }
      if (!gate.wb_collision.seen && dyn.trace.wb_collision.seen) {
        gate.wb_collision = dyn.trace.wb_collision;
        gate.wb_collision.detail += " (" + prog + ")";
      }
      if (!gate.ooo_completion.seen && dyn.trace.ooo_completion.seen) {
        gate.ooo_completion = dyn.trace.ooo_completion;
        gate.ooo_completion.detail += " (" + prog + ")";
      }

      // A remote route: a program position the dynamic steering executed in a
      // different cluster than the fixed affinity did.
      if (!gate.remote_route.seen) {
        size_t n = std::min(fixed.cluster_by_pos.size(), dyn.cluster_by_pos.size());
        for (size_t p = 0; p < n; ++p) {
          const int fc = fixed.cluster_by_pos[p];
          const int dc = dyn.cluster_by_pos[p];
          if (fc >= 0 && dc >= 0 && fc != dc) {
            gate.remote_route.seen = true;
            gate.remote_route.cycle = dyn.retires[p].grant_cycle;
            gate.remote_route.event = p;
            gate.remote_route.detail = "program position " + Dec(p) + " (pc " +
                                       U64(dyn.retires[p].pc) + ") granted at cycle " +
                                       Dec(dyn.retires[p].grant_cycle) + ": fixed cluster " +
                                       Dec(fc) + " -> dynamic cluster " + Dec(dc);
            remote_route_program = prog;
            remote_route_pos = p;
            break;
          }
        }
      }

      // Supplementary: the cross-cluster operand edges the shared wakeup/PRF
      // path carried in this program.
      const RouteStats routes = CrossClusterRoutes(dyn);
      std::printf("    cross-cluster operand edges (dynamic, %s): %llu%s%s\n",
                  prog.c_str(),
                  static_cast<unsigned long long>(routes.cross_cluster_edges),
                  routes.first.empty() ? "" : " first: ",
                  routes.first.c_str());

      // The dynamic configuration changed something measurable.
      bool changed = fixed.muldiv != dyn.muldiv || fixed.cycles != dyn.cycles;
      for (uint32_t c = 0; c < geom.clusters; c++) {
        changed = changed || fixed.cluster_alu[c] != dyn.cluster_alu[c] ||
                  fixed.cluster_br[c] != dyn.cluster_br[c];
      }
      reporter.Check(changed,
                     "the dynamic p0 configuration changed something measurable (" +
                         prog + ")");
    }

#if defined(MOSAIC_TB_CHECKPOINT)
    // A resume must have actually reached and loaded its snapshot; falling off
    // the schedule without loading is a setup error, not a quiet success.
    if (cli.mode == CheckpointCli::kLoad && !resumed) {
      Fail("resume", "the schedule never reached the checkpoint's program/index "
                     "(--checkpoint-index " + Dec(static_cast<uint64_t>(cli.index)) +
                         ", program '" + cli.program + "'); nothing was resumed");
    }
    // Persist the settle scan: the runner uses it to pick the settled capture
    // cycle nearest before a first divergence, and as proof of where the
    // machine is idle. Written even when the run later fails its checks.
    if (cli.mode == CheckpointCli::kScan && !options.out_dir.empty()) {
      auto json_str = [](const std::string& s) {
        std::string out;
        for (char c : s) {
          if (c == '"' || c == '\\') out += '\\';
          out += c;
        }
        return out;
      };
      const std::string scan_path = options.out_dir + "/settle_scan.json";
      std::FILE* handle = std::fopen(scan_path.c_str(), "w");
      if (handle == nullptr) Fail("setup", "cannot write " + scan_path);
      std::fprintf(handle,
                   "{\n  \"schema_version\": 1,\n  \"injection\": \"%s\",\n"
                   "  \"tool\": \"%s\",\n  \"limit_events\": %llu,\n"
                   "  \"capped\": %s,\n  \"points\": [\n",
                   InjectionToken(), json_str(Verilated::productVersion()).c_str(),
                   static_cast<unsigned long long>(scan.limit_events),
                   scan.capped ? "true" : "false");
      for (size_t i = 0; i < scan.points.size(); ++i) {
        const Runner::SettleScan::Point& p = scan.points[i];
        std::fprintf(handle,
                     "    {\"program\": \"%s\", \"cycle\": %llu, \"events\": %llu}%s\n",
                     json_str(p.program).c_str(), static_cast<unsigned long long>(p.cycle),
                     static_cast<unsigned long long>(p.events),
                     i + 1 < scan.points.size() ? "," : "");
      }
      std::fprintf(handle, "  ]\n}\n");
      std::fclose(handle);
      std::printf("[checkpoint] settle scan: %zu points within %llu events -> %s\n",
                  scan.points.size(), static_cast<unsigned long long>(scan.limit_events),
                  scan_path.c_str());
    }
#endif

    // The waveform ROI file is complete now that the last windowed cycle ran;
    // close it and write its receipt before any verdict is formed.
#if defined(MOSAIC_TB_TRACE)
    if (tracer) tracer->close();
#endif

    // ---- the five trace-condition gate checks (GATE ONLY) -----------------
    // A single-image component run asserts the architecture of one minimized
    // image; the multi-program liveness/steering conditions below belong to
    // the registered four-program gate and are not claimed there.
    if (!single_image) {
    // ---- trace condition 2: a remote route --------------------------------
    reporter.Check(gate.remote_route.seen,
                   "a remote route occurred: the dynamic steering executed a macro in "
                   "the other cluster than the fixed affinity" +
                       (gate.remote_route.seen
                            ? std::string(" -- first at ") + gate.remote_route.detail +
                                  " in " + remote_route_program + ", program position " +
                                  Dec(remote_route_pos)
                            : std::string(" -- none occurred")));

    // ---- trace condition 1: every built cluster alive simultaneously -------
    {
      const std::string alive_what =
          (geom.clusters == 2)
              ? std::string("two clusters were alive simultaneously")
              : Dec(geom.clusters) + " built clusters were alive simultaneously";
      reporter.Check(gate.all_clusters_alive.seen,
                     alive_what + ": every built issue queue held live "
                     "uops in the same cycle" +
                         (gate.all_clusters_alive.seen
                              ? std::string(" -- first at cycle ") +
                                    Dec(gate.all_clusters_alive.cycle) + ", " +
                                    gate.all_clusters_alive.detail
                              : std::string(" -- never")));
    }

    // ---- trace condition 3: a writeback collision --------------------------
    reporter.Check(gate.wb_collision.seen,
                   "a writeback collision occurred: the arbiter delayed a same-bank "
                   "completion" +
                       (gate.wb_collision.seen
                            ? std::string(" -- first at cycle ") +
                                  Dec(gate.wb_collision.cycle) + ", " +
                                  gate.wb_collision.detail
                            : std::string(" -- never")));

    // ---- trace condition 4: an out-of-order completion ---------------------
    reporter.Check(gate.ooo_completion.seen,
                   "an out-of-order completion occurred: a completion was published for "
                   "a ROB entry that is not the occupied, incomplete head" +
                       (gate.ooo_completion.seen
                            ? std::string(" -- first at cycle ") +
                                  Dec(gate.ooo_completion.cycle) + ", " +
                                  gate.ooo_completion.detail
                            : std::string(" -- never")));

    // ---- trace condition 5: in-order retirement within a hart --------------
    reporter.Check(gate.in_order,
                   "retirement stayed in order within a hart across the gate (" +
                       gate.in_order_detail + ")");
    }  // end of the gate-only trace-condition checks

    // The p0 capability advertisement is a *report* boundary, not a check: the
    // falsifiable statement that the cache is off is the per-program L1D PMU
    // counter check above, and what p0 does or does not advertise is named in
    // results/reports/p0.prototype_gate.md rather than asserted here.

    passed = (reporter.failures() == 0);
    std::printf("[trace] all built clusters alive (in flight): %s\n",
                gate.all_clusters_alive.seen
                    ? ("cycle " + Dec(gate.all_clusters_alive.cycle) + ", " +
                       gate.all_clusters_alive.detail).c_str()
                    : "never");
    std::printf("[trace] all built clusters alive (IQ occupancy): %s\n",
                gate.all_clusters_iq.seen
                    ? ("cycle " + Dec(gate.all_clusters_iq.cycle) + ", " +
                       gate.all_clusters_iq.detail).c_str()
                    : "never");
    std::printf("[trace] remote route: %s\n",
                gate.remote_route.seen
                    ? (gate.remote_route.detail + " in " + remote_route_program +
                       ", program position " + Dec(remote_route_pos)).c_str()
                    : "never");
    std::printf("[trace] writeback collision: %s\n",
                gate.wb_collision.seen
                    ? ("cycle " + Dec(gate.wb_collision.cycle) + ", " +
                       gate.wb_collision.detail).c_str()
                    : "never");
    std::printf("[trace] out-of-order completion: %s\n",
                gate.ooo_completion.seen
                    ? ("cycle " + Dec(gate.ooo_completion.cycle) + ", " +
                       gate.ooo_completion.detail).c_str()
                    : "never");
    std::printf("[trace] in-order retirement: %s\n", gate.in_order_detail.c_str());
    detail = (single_image
                  ? "single-image component (minimized " + cli.program_name +
                        " image; NOT full prototype_gate acceptance); image=" +
                        cli.single_image
                  : "programs=" + Dec(sizeof(kPrograms) / sizeof(kPrograms[0]))) +
             " clusters=" + Dec(geom.clusters) +
             " all_clusters_alive=" +
             (gate.all_clusters_alive.seen ? "cycle " + Dec(gate.all_clusters_alive.cycle)
                                           : "never") +
             " all_clusters_iq=" +
             (gate.all_clusters_iq.seen ? "cycle " + Dec(gate.all_clusters_iq.cycle)
                                        : "never") +
             " remote_route=" +
             (gate.remote_route.seen ? gate.remote_route.detail : "never") +
             " wb_collision=" +
             (gate.wb_collision.seen ? "cycle " + Dec(gate.wb_collision.cycle) : "never") +
             " ooo_completion=" +
             (gate.ooo_completion.seen ? "cycle " + Dec(gate.ooo_completion.cycle)
                                       : "never") +
             " in_order_retires=" + Dec(gate.retire_events);
#if defined(MOSAIC_TB_CHECKPOINT)
  } catch (const CheckpointCaptured& cc) {
    // The tracer is external state: close its file (and write its receipt)
    // before the snapshot verdict, so the ROI on disk is exactly the
    // captured prefix of the run, never dangling.
#if defined(MOSAIC_TB_TRACE)
    if (tracer) tracer->close();
#endif
    // A capture is not a gate verdict: the RESULT line says exactly what
    // happened (Finish maps anything but PASS/BLOCKED to a nonzero exit, and
    // the replay runner accepts only this spelling for a capture run).
    char elf_hex[65];
    for (size_t i = 0; i < 32; i++) {
      std::snprintf(elf_hex + i * 2, 3, "%02x", cc.elf_sha256[i]);
    }
    std::printf("[checkpoint] saved %s program=%s index=%u cycle=%llu events=%llu "
                "envelope_sha256=%s\n",
                cc.path.c_str(), cc.program.c_str(), cc.program_index,
                static_cast<unsigned long long>(cc.cycle),
                static_cast<unsigned long long>(cc.events), cc.sha256.c_str());
    if (!options.out_dir.empty()) {
      const std::string record_path = options.out_dir + "/checkpoint.json";
      std::FILE* handle = std::fopen(record_path.c_str(), "w");
      if (handle != nullptr) {
        std::fprintf(handle,
                     "{\n  \"program\": \"%s\",\n  \"program_index\": %u,\n"
                     "  \"cycle\": %llu,\n  \"events\": %llu,\n"
                     "  \"envelope_sha256\": \"%s\",\n  \"elf_sha256\": \"%s\",\n"
                     "  \"injection\": \"%s\",\n  \"tool\": \"%s\",\n"
                     "  \"build_identity\": \"%s\",\n"
                     "  \"snapshot\": \"%s\"\n}\n",
                     cc.program.c_str(), cc.program_index,
                     static_cast<unsigned long long>(cc.cycle),
                     static_cast<unsigned long long>(cc.events), cc.sha256.c_str(),
                     elf_hex, InjectionToken(), Verilated::productVersion(),
                     CheckpointBuildId(), cc.path.c_str());
        std::fclose(handle);
      }
    }
    detail = "checkpoint captured at cycle " + Dec(cc.cycle) + " with " +
             Dec(cc.events) + " retire events; envelope " + cc.sha256;
    dut.final();
    return reporter.Finish("SNAPSHOT", detail);
#endif
  } catch (const Failure& f) {
#if defined(MOSAIC_TB_TRACE)
    if (tracer) tracer->close();
#endif
    reporter.Mismatch(f.what, "the p0 prototype gate", "contract violated");
    passed = false;
    detail = "contract violated: " + f.what;
  }

  dut.final();
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
