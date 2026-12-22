// ============================================================================
// tb_iq.cpp -- CASE=iq.wakeup_insert_select, work package I-022.
//
// Drives the two `mosaic_iq` instances in sim/tb/unit_sv/mosaic_iq_tb.sv and checks
// every one of them, every cycle, against an *independent* shadow model written
// from the prose contract at the top of rtl/core/backend/mosaic_iq.sv.
//
// ------------------------------------------------ independence of the model
//
// The shadow keeps, per slot, an entry with a 64-bit **absolute** age that never
// wraps, plus the two sources as {tag, generation, ready, value}, the uop
// identity, the operation, the immediate and the single destination. Three
// properties of that representation make it an oracle rather than a transcription:
//
//   * The DUT has a bounded age field and its "is A older than B" is a modular
//     comparison. The shadow's ages are unbounded 64-bit numbers and its
//     ordering is a plain `<`. A checker that reused the DUT's arithmetic would
//     agree with a DUT whose age logic is wrong; this one cannot, because the
//     two never share an expression.
//   * The shadow does not store the window invariant, it **checks** it: every
//     cycle, the live ages must span exactly `count - 1`. A DUT that let the
//     window grow is caught by that span check, with a message naming the span,
//     before it can produce a wrong selection.
//   * The shadow derives the bounded value the DUT should be storing by reducing
//     its own absolute age modulo the modulus, and compares it against the
//     observation port. So the width and the wrap are both exercised, and a
//     wrong modulus shows up as a wrong stored age rather than as a lucky
//     selection.
//
// The observation port is swept over every slot every cycle and every field is
// compared, so a defect that corrupts one slot cannot hide behind another.
//
// ---------------------------------------------------------- the two instances
//
// Cluster 0 and cluster 1 run the same directed stimulus against two separate
// shadows, and the directed phases additionally assert that a wakeup or a kill
// aimed at one cluster changes nothing in the other. That is the card's "local
// FUs only" as an observation rather than an assertion, and it is only
// checkable with two queues. In the randomised phase the two are driven from
// different seeds, so they disagree with each other as well as with themselves.
//
// --------------------------------------------------------------- the phases
//
//   1  reset-clean     nothing valid, nothing granted, counters zero
//   2  insert-basic    a uop goes in, is observed, is granted exactly once
//   3  oldest-ready    ready entries out of index order; the oldest by age wins
//                      every time, and the lowest index does not
//   4  same-cycle      the card's named case: dispatched this cycle, woken this
//                      cycle, selectable this cycle with the broadcast's value
//   5  producer-order  the same case with the producer *older* than the
//                      consumer, which a naive same-cycle rule gets wrong
//   6  age-wrap        the window walks all the way round the modulus with a
//                      full queue live; selection stays correct throughout
//   7  stale-wakeup    a matching tag with a stale generation is rejected and
//                      counted, and the entry stays not ready
//   8  duplicate-wu    a second broadcast for a satisfied operand changes
//                      nothing and is counted as a duplicate
//   9  back-pressure   the grant holds across cycles: same entry, same payload,
//                      accepted exactly once
//  10  kill            killed entries go, their slots come back, and a
//                      not-ready entry's age slot is released correctly
//  11  dst-conflict    two live uops naming one destination are reported
//  12  full-and-order  a full queue refuses inserts and issues in age order
//  13  refused-insert  a refused insert moves neither the allocation pointer
//                      nor the age, leaves no trace, and the next accepted
//                      insert lands where the shadow says
//  14  randomised      insert / wake / accept / kill against both shadows
//
// Coverage is counted and asserted at the end, so a stimulus change that stops
// reaching the wrap, the stale rejection, the duplicate, the full queue or the
// back-pressure fails the case instead of quietly passing over a shorter path.
// ============================================================================

#include "sim_common.h"
#include "verilated.h"
#include "Vmosaic_iq_tb.h"
#include "mosaic_platform.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>
#include <array>
#include <type_traits>

namespace {

// ---------------------------------------------------------------- geometry
// Independent geometry from raw profile inputs and the documented identity /
// bounded-age rules, never inferred from DUT observation or status pins.
constexpr unsigned CeilLog2(unsigned n) {
  unsigned bits = 0;
  for (unsigned v = n - 1; v; v >>= 1) ++bits;
  return bits;
}
constexpr unsigned kEntries = MOSAIC_CFG_IQ_ENTRIES;
constexpr unsigned kGrants = MOSAIC_CFG_ALU_PER_CLUSTER;
constexpr unsigned kClusters = 2;  // isolated fixture queues, not Core geometry
constexpr unsigned kXlen = MOSAIC_CFG_XLEN;
constexpr unsigned kTagW = CeilLog2(MOSAIC_CFG_INT_PRF_ENTRIES);
constexpr unsigned kRobIndexW = CeilLog2(MOSAIC_CFG_ROB_ENTRIES);
constexpr unsigned kGenW = kRobIndexW + 1;
constexpr unsigned kUopW = MOSAIC_CFG_MAX_UOPS_PER_MACRO <= 1
                             ? 1 : CeilLog2(MOSAIC_CFG_MAX_UOPS_PER_MACRO);
constexpr unsigned kAgeW = CeilLog2(4 * kEntries);
constexpr uint32_t kAgeMod = 1u << kAgeW;
constexpr unsigned kUopIdW = kRobIndexW + kGenW + kUopW;
constexpr uint32_t kGrantMask = (1u << kGrants) - 1u;
constexpr uint64_t kValueMask = kXlen == 64 ? UINT64_MAX : UINT32_MAX;
static_assert(kEntries >= 2 && kEntries <= 64 && kGrants >= 1 && kGrants <= 16 &&
              kGrants <= kEntries && kUopIdW <= 32 && kTagW <= 32 &&
              (kXlen == 32 || kXlen == 64),
              "IQ fixture prerequisite: depth 2..64, grants 1..16 <= depth, identity/tags <=32 bits, XLEN 32/64");

// Reset length, fixed and documented per the sim/common convention.
constexpr int kResetCycles = 4;

// The uop identity is {rob_index, rob_gen, uop_index}, most significant field
// first, which is the documented queue identity layout. Packing is independently
// derived from raw profile sizes. Every insertion, observation and exact-
// generation kill checks the resulting identity through the consumer pins.
constexpr uint32_t MakeUop(uint32_t rob_index, uint32_t rob_gen, uint32_t uop_index) {
  return ((rob_index & ((1u << kRobIndexW) - 1u)) << (kGenW + kUopW)) |
         ((rob_gen & ((1u << kGenW) - 1u)) << kUopW) |
         (uop_index & ((1u << kUopW) - 1u));
}
constexpr uint32_t UopRobIndex(uint32_t uop) { return uop >> (kGenW + kUopW); }
constexpr uint32_t UopRobGen(uint32_t uop) {
  return (uop >> kUopW) & ((1u << kGenW) - 1u);
}
// A sequence names distinct macros even when the fixture is deeper than the
// per-macro uop-index space or crosses the ROB-index modulus.
constexpr uint32_t SequenceUop(uint32_t sequence) {
  return MakeUop(sequence % MOSAIC_CFG_ROB_ENTRIES,
                 sequence / MOSAIC_CFG_ROB_ENTRIES, 0);
}

bool IsMacro(uint32_t uop, uint32_t rob_index, uint32_t rob_gen) {
  return UopRobIndex(uop) == rob_index && UopRobGen(uop) == rob_gen;
}

// The `mosaic_uop_pkg::uop_meta_t` packet, field by field. The shadow stores it
// as named fields and the DUT's flattened pins are read back into one of these,
// so a field the DUT swaps or truncates is named in the failure message rather
// than showing up only as "the packet differs".
struct Meta {
  uint32_t class_ = 0;       // uop_class_e, 3 bits
  uint64_t pc = 0;
  uint32_t alu_op = 0;       // mosaic_pkg::alu_op_e, 6 bits
  uint32_t md_op = 0;        // mosaic_pkg::md_op_e, 3 bits
  bool md_w = false;
  uint32_t br_funct = 0;     // 3 bits
  bool is_jal = false;
  bool is_jalr = false;
  bool writes_link = false;
  uint32_t mem_size = 0;     // 3 bits
  bool mem_signed = false;
  bool is_fence = false;
  bool is_fence_i = false;
};

// A metadata packet whose every field is a function of the uop identity, so no
// two uops the driver inserts carry the same packet and a field that is never
// varied cannot hide: a swapped or truncated field shows. It is deliberately
// not constant: a constant packet would test that the entry stores *a* packet,
// not that it stores *this uop's* packet.
inline Meta MakeMeta(uint32_t uop) {
  Meta m;
  m.class_ = uop % 6u;
  m.pc = (0x8000000000000000ull + (static_cast<uint64_t>(uop) << 4) + 0x4ull) & kValueMask;
  m.alu_op = uop % 64u;
  m.md_op = uop % 8u;
  m.md_w = ((uop >> 0) & 1u) != 0;
  m.br_funct = uop % 8u;
  m.is_jal = ((uop >> 1) & 1u) != 0;
  m.is_jalr = ((uop >> 2) & 1u) != 0;
  m.writes_link = ((uop >> 3) & 1u) != 0;
  m.mem_size = uop % 4u;
  m.mem_signed = ((uop >> 4) & 1u) != 0;
  m.is_fence = ((uop >> 5) & 1u) != 0;
  m.is_fence_i = ((uop >> 6) & 1u) != 0;
  return m;
}

// One source operand, as the shadow holds it and as the driver offers it.
struct Source {
  uint32_t tag = 0;
  uint32_t gen = 0;
  bool ready = false;
  uint64_t value = 0;
};

// One shadow entry. `age_abs` is absolute, unbounded, and never reduced: the
// bounded value the DUT should be storing is *derived* from it, never the reverse.
struct Entry {
  bool valid = false;
  unsigned lane = 0;
  bool granted = false;
  uint64_t age_abs = 0;
  uint32_t uop = 0;
  Meta meta;
  uint64_t imm = 0;
  Source s1;
  Source s2;
  uint32_t dst_tag = 0;
  uint32_t dst_gen = 0;
};

// What the shadow expects on the grant port this cycle.
struct ExpectedGrant {
  bool valid = false;
  bool from_ins = false;
  uint32_t uop = 0;
  Meta meta;
  uint64_t imm = 0;
  uint64_t a = 0;
  uint64_t b = 0;
  uint32_t dst_tag = 0;
  uint32_t dst_gen = 0;
  int slot = -1;   // -1 when the grant is the entry being offered on the insert port
  // Whether the functional unit *accepted* the grant this cycle. The entry only
  // leaves the queue on an acceptance, so this and not `valid` is what the
  // shadow's removals and its grant counter must key on. A grant that is offered
  // and refused changes nothing but the `granted` flag.
  bool accepted = false;
};
using Grants = std::array<ExpectedGrant, kGrants>;

// One cycle's stimulus. Both clusters get one of these; a phase fills the
// per-cluster fields differently where it means to.
struct Stimulus {
  bool ins_valid = false;
  uint32_t uop = 0;
  Meta meta;
  uint64_t imm = 0;
  Source s1;
  Source s2;
  uint32_t dst_tag = 0;
  uint32_t dst_gen = 0;

  bool wu_valid = false;
  uint32_t wu_tag = 0;
  uint32_t wu_gen = 0;
  uint64_t wu_val = 0;

  bool kill_valid = false;
  uint32_t kill_rob_index = 0;
  uint32_t kill_rob_gen = 0;
  bool kill_younger = false;

  bool grant_ready = true;
  uint32_t grant_enable = 1;
  uint32_t grant_ready_mask = UINT32_MAX;  // bool false still stalls every lane
};

// Mask a value to a port width. A driver that offers a number wider than the
// port it drives is testing something the hardware cannot express: the DUT sees
// the truncated value and any reference model that does not will disagree with
// it for a reason that has nothing to do with the queue. Every stimulus the
// driver builds is put through this once, so the shadow and the DUT are always
// looking at the same number.
template <unsigned W>
constexpr uint32_t Port(uint32_t value) {
  return static_cast<uint32_t>(static_cast<uint64_t>(value) & ((UINT64_C(1) << W) - 1));
}

// Per-cluster coverage, asserted at the end.
struct Coverage {
  uint64_t cycles = 0;
  uint64_t grants = 0;
  uint64_t grant_stalls = 0;      // grant_valid high, grant_ready low
  uint64_t same_cycle_wu = 0;     // offered entry woken by this cycle's broadcast
  uint64_t same_cycle_grant = 0;  // ... and selected the same cycle
  uint64_t producer_older = 0;    // producer resident and older than the consumer
  uint64_t stale_rejects = 0;
  uint64_t dup_rejects = 0;
  uint64_t wu_misses = 0;
  uint64_t kills = 0;
  uint64_t kill_younger_hits = 0;
  uint64_t dst_conflicts = 0;
  uint64_t full_cycles = 0;
  uint64_t empty_cycles = 0;
  uint64_t age_wraps = 0;         // independently observed forward age rollovers
  uint64_t max_occupancy = 0;
  uint64_t lowest_index_wrong = 0;  // cycles where oldest != lowest eligible index
  uint64_t kills_of_blocked = 0;  // killed an entry that was not ready
  bool saw_generation_advance = false;  // a tag was recycled with a new generation
};

// Verilator exposes every top-level port as a member, typed by the port's own
// width: `CData` for up to 8 bits, `SData` for 16, `IData` for 32, `QData` for
// 64. This struct uses exactly those types, so `&port` assigns without a cast
// and a port that changes width stops compiling rather than silently
// reinterpretation -- which is the point of typing them the way Verilator does
// rather than guessing uint32_t for everything and casting.
//
// The flattened metadata packet, as the wrapper exposes it. One member per
// field, typed to the port's own width, so the readback and the drive go
// through the same names the wrapper uses.
struct MetaPins {
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_class)>* class_;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_alu_op)>* alu_op;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_md_op)>* md_op;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_md_w)>* md_w;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_br_funct)>* br_funct;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_is_jal)>* is_jal;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_is_jalr)>* is_jalr;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_writes_link)>* writes_link;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_mem_size)>* mem_size;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_mem_signed)>* mem_signed;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_is_fence)>* is_fence;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_is_fence_i)>* is_fence_i;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_meta_pc)>* pc;
};

// One `Pins` per cluster, so both queues are driven and sampled through a
// single code path.
struct Pins {
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_valid)>* ins_valid;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_ready)>* ins_ready;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_uop)>* ins_uop;
  MetaPins ins_meta;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_imm)>* ins_imm;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_src1_tag)>* ins_src1_tag;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_src1_gen)>* ins_src1_gen;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_src1_ready)>* ins_src1_ready;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_src1_val)>* ins_src1_val;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_src2_tag)>* ins_src2_tag;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_src2_gen)>* ins_src2_gen;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_src2_ready)>* ins_src2_ready;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_src2_val)>* ins_src2_val;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_dst_tag)>* ins_dst_tag;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_dst_gen)>* ins_dst_gen;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_wu_valid)>* wu_valid;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_wu_tag)>* wu_tag;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_wu_gen)>* wu_gen;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_wu_val)>* wu_val;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_grant_valid)>* grant_valid;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_grant_ready)>* grant_ready;
  std::remove_reference_t<decltype(std::declval<Vmosaic_iq_tb&>().c0_grant_uop[0])>* grant_uop;
  MetaPins grant_meta;
  std::remove_reference_t<decltype(std::declval<Vmosaic_iq_tb&>().c0_grant_imm[0])>* grant_imm;
  std::remove_reference_t<decltype(std::declval<Vmosaic_iq_tb&>().c0_grant_a[0])>* grant_a;
  std::remove_reference_t<decltype(std::declval<Vmosaic_iq_tb&>().c0_grant_b[0])>* grant_b;
  std::remove_reference_t<decltype(std::declval<Vmosaic_iq_tb&>().c0_grant_dst_tag[0])>* grant_dst_tag;
  std::remove_reference_t<decltype(std::declval<Vmosaic_iq_tb&>().c0_grant_dst_gen[0])>* grant_dst_gen;
  std::remove_reference_t<decltype(std::declval<Vmosaic_iq_tb&>().c0_grant_index[0])>* grant_index;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_kill_valid)>* kill_valid;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_kill_rob_index)>* kill_rob_index;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_kill_rob_gen)>* kill_rob_gen;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_kill_younger)>* kill_younger;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_occupied)>* occupied;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_count)>* count;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_full)>* full;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_dst_conflict)>* dst_conflict;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_age_ctr)>* age_ctr;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_alloc_index)>* alloc_index;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_index)>* obs_index;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_valid)>* obs_valid;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_age)>* obs_age;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_ready)>* obs_ready;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_granted)>* obs_granted;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_uop)>* obs_uop;
  MetaPins obs_meta;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_imm)>* obs_imm;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_src1_tag)>* obs_src1_tag;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_src1_gen)>* obs_src1_gen;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_src2_tag)>* obs_src2_tag;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_src2_gen)>* obs_src2_gen;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_dst_tag)>* obs_dst_tag;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_dst_gen)>* obs_dst_gen;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_src1_ready)>* obs_src1_ready;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_src2_ready)>* obs_src2_ready;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_src1_val)>* obs_src1_val;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_obs_src2_val)>* obs_src2_val;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_ins_total)>* ins_total;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_grant_total)>* grant_total;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_kill_total)>* kill_total;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_wu_total)>* wu_total;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_wu_matched)>* wu_matched;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_wu_dup)>* wu_dup;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_wu_stale)>* wu_stale;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_wu_miss)>* wu_miss;
  std::remove_reference_t<decltype(Vmosaic_iq_tb::c0_grant_enable)>* grant_enable;
};
// Read the flattened metadata pins into the shadow's packet form. One field per
// line so a port whose width or meaning drifts is visible here rather than
// silently folded into a wider assignment.
Meta ReadMeta(const MetaPins& m, unsigned lane = 0) {
  Meta o;
  o.class_ = m.class_[lane];
  o.pc = m.pc[lane];
  o.alu_op = m.alu_op[lane];
  o.md_op = m.md_op[lane];
  o.md_w = (m.md_w[lane] != 0);
  o.br_funct = m.br_funct[lane];
  o.is_jal = (m.is_jal[lane] != 0);
  o.is_jalr = (m.is_jalr[lane] != 0);
  o.writes_link = (m.writes_link[lane] != 0);
  o.mem_size = m.mem_size[lane];
  o.mem_signed = (m.mem_signed[lane] != 0);
  o.is_fence = (m.is_fence[lane] != 0);
  o.is_fence_i = (m.is_fence_i[lane] != 0);
  return o;
}

// Drive the flattened metadata pins from the packet the shadow holds.
void WriteMeta(const MetaPins& m, const Meta& v) {
  *m.class_ = static_cast<uint8_t>(v.class_);
  *m.pc = v.pc;
  *m.alu_op = static_cast<uint8_t>(v.alu_op);
  *m.md_op = static_cast<uint8_t>(v.md_op);
  *m.md_w = v.md_w;
  *m.br_funct = static_cast<uint8_t>(v.br_funct);
  *m.is_jal = v.is_jal;
  *m.is_jalr = v.is_jalr;
  *m.writes_link = v.writes_link;
  *m.mem_size = static_cast<uint8_t>(v.mem_size);
  *m.mem_signed = v.mem_signed;
  *m.is_fence = v.is_fence;
  *m.is_fence_i = v.is_fence_i;
}

// Compare a metadata packet field by field, naming each field, so a swapped or
// truncated bit is reported by name rather than as "the packet differs".
void CheckMeta(mosaic::Reporter& rep, const std::string& at, const Meta& got, const Meta& want) {
  rep.Check(got.class_ == want.class_, at + "meta class");
  rep.Check(got.pc == want.pc, at + "meta pc");
  rep.Check(got.alu_op == want.alu_op, at + "meta alu_op");
  rep.Check(got.md_op == want.md_op, at + "meta md_op");
  rep.Check(got.md_w == want.md_w, at + "meta md_w");
  rep.Check(got.br_funct == want.br_funct, at + "meta br_funct");
  rep.Check(got.is_jal == want.is_jal, at + "meta is_jal");
  rep.Check(got.is_jalr == want.is_jalr, at + "meta is_jalr");
  rep.Check(got.writes_link == want.writes_link, at + "meta writes_link");
  rep.Check(got.mem_size == want.mem_size, at + "meta mem_size");
  rep.Check(got.mem_signed == want.mem_signed, at + "meta mem_signed");
  rep.Check(got.is_fence == want.is_fence, at + "meta is_fence");
  rep.Check(got.is_fence_i == want.is_fence_i, at + "meta is_fence_i");
}

// The independent shadow.
class Shadow {
 public:
  explicit Shadow(const char* name) : name_(name) {}

  const char* name() const { return name_; }
  const Entry& slot(unsigned i) const { return slots_[i]; }
  unsigned count() const { return count_; }
  unsigned alloc_ptr() const { return alloc_ptr_; }
  uint64_t age_ctr_abs() const { return age_ctr_abs_; }

  // ---- predictions for the cycle about to be sampled ----

  unsigned expected_alloc_slot() const {
    for (unsigned k = 0; k < kEntries; k++) {
      unsigned p = (alloc_ptr_ + k) % kEntries;
      if (!slots_[p].valid) return p;
    }
    return alloc_ptr_;
  }

  bool expected_ins_ready() const { return count_ < kEntries; }

  // Is the entry being offered this cycle ready, after this cycle's broadcast?
  bool ins_ready_now(const Stimulus& st) const {
    // The `expected_ins_ready` term is the whole point: a full queue refuses the
    // insertion, so the entry it would have created does not exist and must not
    // be offered as a grant. Omitting it makes the shadow grant an entry the
    // hardware never admitted -- which is exactly what it did, on the first cycle
    // the randomised phase filled the queue while offering a ready uop.
    return expected_ins_ready() && Ready(st.s1, st) && Ready(st.s2, st);
  }

  // The kill set: every live uop of the named macro, plus everything younger
  // than the oldest of them.
  std::vector<int> kill_set(const Stimulus& st) const {
    std::vector<int> out;
    if (!st.kill_valid) return out;
    int ref = -1;
    for (unsigned i = 0; i < kEntries; i++) {
      if (!slots_[i].valid) continue;
      if (!IsMacro(slots_[i].uop, st.kill_rob_index, st.kill_rob_gen)) continue;
      if (ref < 0 || slots_[i].age_abs < slots_[ref].age_abs) ref = static_cast<int>(i);
    }
    if (ref < 0) return out;
    for (unsigned i = 0; i < kEntries; i++) {
      if (!slots_[i].valid) continue;
      if (IsMacro(slots_[i].uop, st.kill_rob_index, st.kill_rob_gen) ||
          (st.kill_younger && slots_[i].age_abs > slots_[ref].age_abs)) {
        out.push_back(static_cast<int>(i));
      }
    }
    return out;
  }

  int pending_slot() const {
    for (unsigned i = 0; i < kEntries; i++) {
      if (slots_[i].valid && slots_[i].granted) return static_cast<int>(i);
    }
    return -1;
  }

  // The oldest live slot by absolute age, or -1.
  int oldest_live() const {
    int best = -1;
    for (unsigned i = 0; i < kEntries; i++) {
      if (!slots_[i].valid) continue;
      if (best < 0 || slots_[i].age_abs < slots_[best].age_abs) best = static_cast<int>(i);
    }
    return best;
  }

  // The resident that should be presented: the oldest entry that is ready after
  // this cycle's broadcast and has not already been presented. Plain 64-bit
  // comparison -- this is the check that the DUT's modular comparison has to
  // agree with.
  int expected_winner(const Stimulus& st) const {
    int best = -1;
    const std::vector<int> killed = kill_set(st);
    for (unsigned i = 0; i < kEntries; i++) {
      if (!slots_[i].valid || slots_[i].granted) continue;
      if (std::find(killed.begin(), killed.end(), static_cast<int>(i)) != killed.end())
        continue;
      if (!Ready(slots_[i].s1, st) || !Ready(slots_[i].s2, st)) continue;
      if (best < 0 || slots_[i].age_abs < slots_[best].age_abs) best = static_cast<int>(i);
    }
    return best;
  }

  // The lowest-index eligible resident, recorded only so the test can report how
  // often "oldest" and "lowest index" disagree -- a phase that never makes them
  // disagree proves nothing about oldest-ready selection.
  int lowest_index_eligible(const Stimulus& st) const {
    for (unsigned i = 0; i < kEntries; i++) {
      if (!slots_[i].valid || slots_[i].granted) continue;
      if (Ready(slots_[i].s1, st) && Ready(slots_[i].s2, st)) return static_cast<int>(i);
    }
    return -1;
  }

  Grants expected_grants(const Stimulus& st, bool ins_on) const {
    Grants out{};
    const auto killed = kill_set(st);
    std::array<bool, kEntries> reserved{};
    for (unsigned i = 0; i < kEntries; ++i)
      reserved[i] = slots_[i].valid && slots_[i].granted;
    bool insert_reserved = false;
    for (unsigned lane = 0; lane < kGrants; ++lane) {
      ExpectedGrant& g = out[lane];
      int held = -1;
      for (unsigned i = 0; i < kEntries; ++i)
        if (slots_[i].valid && slots_[i].granted && slots_[i].lane == lane)
          held = static_cast<int>(i);
      if (held >= 0) {
        if (std::find(killed.begin(), killed.end(), held) != killed.end()) continue;
        g.slot = held;
      } else {
        if (!(st.grant_enable & (1u << lane))) continue;
        int best = -1;
        for (unsigned i = 0; i < kEntries; ++i) {
          const Entry& e = slots_[i];
          if (!e.valid || reserved[i] || (lane && e.meta.class_ != 0) ||
              std::find(killed.begin(), killed.end(), static_cast<int>(i)) != killed.end() ||
              !Ready(e.s1, st) || !Ready(e.s2, st)) continue;
          if (best < 0 || e.age_abs < slots_[best].age_abs) best = static_cast<int>(i);
        }
        if (best >= 0) {
          g.slot = best;
          reserved[best] = true;
        } else if (!insert_reserved && ins_on && ins_ready_now(st) &&
                   (!lane || st.meta.class_ == 0)) {
          g.from_ins = true;
          insert_reserved = true;
        } else continue;
      }
      g.valid = true;
      g.accepted = st.grant_ready && (st.grant_ready_mask & (1u << lane));
      if (g.from_ins) {
        g.uop = st.uop; g.meta = st.meta; g.imm = st.imm;
        g.a = Value(st.s1, st); g.b = Value(st.s2, st);
        g.dst_tag = st.dst_tag; g.dst_gen = st.dst_gen;
      } else FillFromSlot(g, g.slot, st);
    }
    return out;
  }

  // The slots that leave the queue this cycle: the granted resident (if any) and
  // the kill set, unioned, so an entry that is both granted and killed leaves
  // once.
  std::vector<int> rm_set(const Stimulus& st, const Grants& grants) const {
    std::vector<int> out = kill_set(st);
    for (const ExpectedGrant& g : grants) {
      if (g.accepted && !g.from_ins && g.slot >= 0 &&
          std::find(out.begin(), out.end(), g.slot) == out.end()) out.push_back(g.slot);
    }
    return out;
  }

  // Exactly-once: does the offered entry collide with a live destination, or do
  // two live entries already collide?
  bool expected_dst_conflict(const Stimulus& st, bool ins_on) const {
    // The offered entry is folded in only when it will really be taken: a full
    // queue refuses it, so it names no destination this cycle.
    const bool ins_fire = ins_on && expected_ins_ready();
    for (unsigned i = 0; i < kEntries; i++) {
      if (!slots_[i].valid) continue;
      for (unsigned j = i + 1; j < kEntries; j++) {
        if (!slots_[j].valid) continue;
        if (slots_[i].dst_tag == slots_[j].dst_tag &&
            slots_[i].dst_gen == slots_[j].dst_gen) {
          return true;
        }
      }
      if (ins_fire && slots_[i].dst_tag == st.dst_tag && slots_[i].dst_gen == st.dst_gen) {
        return true;
      }
    }
    return false;
  }

  enum class WuClass { kNone, kMatched, kDup, kStale, kMiss };

  // Classified against the state at the *start* of the cycle, and against the
  // offered entry only when it will really be taken, which is what the RTL's
  // `ins_fire` term means. Calling this after the shadow has been advanced would
  // describe the next cycle instead of this one.
  WuClass classify(const Stimulus& st, bool ins_on) const {
    if (!st.wu_valid) return WuClass::kNone;
    const bool ins_fire = ins_on && expected_ins_ready();
    bool hit = false, dup = false, seen = false;
    for (unsigned i = 0; i < kEntries; i++) {
      if (!slots_[i].valid) continue;
      if (slots_[i].s1.tag == st.wu_tag || slots_[i].s2.tag == st.wu_tag) seen = true;
      hit |= Hit(st, slots_[i].s1) || Hit(st, slots_[i].s2);
      dup |= Dup(st, slots_[i].s1) || Dup(st, slots_[i].s2);
    }
    if (ins_fire) {
      hit |= Hit(st, st.s1) || Hit(st, st.s2);
      dup |= Dup(st, st.s1) || Dup(st, st.s2);
    }
    if (hit) return WuClass::kMatched;
    if (dup) return WuClass::kDup;
    if (seen) return WuClass::kStale;
    return WuClass::kMiss;
  }

  // ---- advance the shadow across the edge the DUT is about to take ----
  void step(const Stimulus& st, bool ins_on, const Grants& grants) {
    // Classified before anything is advanced: the classification describes the
    // broadcast as the DUT saw it, against the state it saw it in.
    const WuClass cls = classify(st, ins_on);
    const std::vector<int> killed = kill_set(st);
    const std::vector<int> rm = rm_set(st, grants);
    const bool ins_fire = ins_on && expected_ins_ready();
    const bool ins_taken = ins_fire && std::any_of(grants.begin(), grants.end(),
        [](const ExpectedGrant& g) { return g.accepted && g.from_ins; });
    // Ages before anything is torn down, because the slide decisions are all
    // made against the ages as they were at the start of the cycle.
    uint64_t pre[kEntries];
    for (unsigned i = 0; i < kEntries; i++) pre[i] = slots_[i].age_abs;

    // The slot an insertion takes, chosen from the state as it stands at the
    // START of the cycle. The hardware's allocator scans `slot_valid` before this
    // edge's removals are applied, so a slot freed by this cycle's kill or grant
    // is NOT available to an insertion in the same cycle. Choosing it after the
    // removals is the same family of defect as the two above -- the model and
    // the hardware applying the rule at different points -- and it shows up
    // exactly on a cycle that both removes and inserts, which is why the
    // randomised phase reached it and the directed phases did not.
    unsigned alloc_slot = alloc_ptr_;
    for (unsigned k = 0; k < kEntries; k++) {
      const unsigned probe = (alloc_ptr_ + k) % kEntries;
      if (!slots_[probe].valid) { alloc_slot = probe; break; }
    }

    // The base is the *oldest live entry*, and it slides only when that entry
    // itself is the one leaving -- not whenever the oldest element of some
    // removal list happens to be it.
    const int base = oldest_live();
    const bool base_removed =
        base >= 0 && std::find(rm.begin(), rm.end(), base) != rm.end();

    // 1. Removals: every survivor steps down once for each removed entry that
    //    was older than it, except the base's own removal, which slides the
    //    window up instead of dragging it down.
    for (unsigned i = 0; i < kEntries; i++) {
      if (!slots_[i].valid) continue;
      const bool going = std::find(rm.begin(), rm.end(), static_cast<int>(i)) != rm.end();
      if (going) continue;
      uint64_t shift = 0;
      for (int j : rm) {
        if (pre[j] < pre[i]) shift++;
      }
      // The base's own removal is not a hole below anybody -- there is nobody
      // below it -- so it must not drag the whole window down. That exception is
      // the only way the age field ever wraps.
      if (base_removed && pre[base] < pre[i]) shift--;
      slots_[i].age_abs -= shift;
    }

    // 2. The broadcast reaches the residents it names -- tag *and* generation,
    //    and only operands that are not ready already.
    if (st.wu_valid) {
      for (unsigned i = 0; i < kEntries; i++) {
        if (!slots_[i].valid) continue;
        if (Hit(st, slots_[i].s1)) { slots_[i].s1.ready = true; slots_[i].s1.value = st.wu_val; }
        if (Hit(st, slots_[i].s2)) { slots_[i].s2.ready = true; slots_[i].s2.value = st.wu_val; }
      }
    }

    // 3. Removals take effect.
    for (int i : rm) {
      slots_[i].valid = false;
      slots_[i].granted = false;
    }

    // 4. The insertion, unless it was granted straight out of the insert port.
    if (ins_fire && !ins_taken) {
      const unsigned p = alloc_slot;
      Entry e;
      e.valid = true;
      e.age_abs = age_ctr_abs_ - static_cast<uint64_t>(rm.size()) + (base_removed ? 1 : 0);
      e.uop = st.uop;
      e.meta = st.meta;
      e.imm = st.imm;
      e.s1 = st.s1;
      e.s2 = st.s2;
      e.dst_tag = st.dst_tag;
      e.dst_gen = st.dst_gen;
      if (st.wu_valid) {
        if (Hit(st, e.s1)) { e.s1.ready = true; e.s1.value = st.wu_val; }
        if (Hit(st, e.s2)) { e.s2.ready = true; e.s2.value = st.wu_val; }
      }
      for (unsigned lane = 0; lane < kGrants; ++lane)
        if (grants[lane].valid && !grants[lane].accepted && grants[lane].from_ins) {
          e.granted = true;
          e.lane = lane;
        }
      slots_[p] = e;
      alloc_ptr_ = (p + 1) % kEntries;  // already inside `ins_fire && !ins_taken`
    }

    // 5. A resident that was presented and not accepted becomes the
    //    outstanding grant.
    for (unsigned lane = 0; lane < kGrants; ++lane) {
      const ExpectedGrant& g = grants[lane];
      if (g.valid && !g.accepted && !g.from_ins) {
        slots_[g.slot].granted = true;
        slots_[g.slot].lane = lane;
      }
    }

    // 6. The counter moves down with every removal, up by one for a base slide,
    //    and up by one for an insertion that becomes resident.
    age_ctr_abs_ = age_ctr_abs_ - static_cast<uint64_t>(rm.size()) +
                   (base_removed ? 1 : 0) + ((ins_fire && !ins_taken) ? 1 : 0);

    recount();
    ins_total_ += ins_fire ? 1 : 0;
    for (const ExpectedGrant& g : grants) grant_total_ += g.accepted ? 1 : 0;
    // An entry that is granted and killed in the same cycle has left by the
    // grant, so it is counted once, as a grant -- the same rule the hardware
    // applies with `kill_only_mask = kill_mask & ~grant_rm_mask`. Counting it
    // here as well is what put the conservation tally one ahead.
    uint32_t killed_only = 0;
    for (int i : killed) {
      const bool also_granted = std::any_of(grants.begin(), grants.end(),
          [i](const ExpectedGrant& g) { return g.accepted && !g.from_ins && g.slot == i; });
      if (!also_granted) killed_only++;
    }
    kill_total_ += killed_only;
    switch (cls) {
      case WuClass::kNone: break;
      case WuClass::kMatched: wu_matched_++; wu_total_++; break;
      case WuClass::kDup: wu_dup_++; wu_total_++; break;
      case WuClass::kStale: wu_stale_++; wu_total_++; break;
      case WuClass::kMiss: wu_miss_++; wu_total_++; break;
    }
  }

  // ---- the shadow's own tallies ----
  uint32_t ins_total() const { return ins_total_; }
  uint32_t grant_total() const { return grant_total_; }
  uint32_t kill_total() const { return kill_total_; }
  uint32_t wu_total() const { return wu_total_; }
  uint32_t wu_matched() const { return wu_matched_; }
  uint32_t wu_dup() const { return wu_dup_; }
  uint32_t wu_stale() const { return wu_stale_; }
  uint32_t wu_miss() const { return wu_miss_; }

  // The stored value of an entry's first source, and whether it is ready. Used
  // by the stale and duplicate phases, which assert on the operand a wakeup did
  // or did not touch rather than on a counter alone.
  uint64_t s1_value(unsigned i) const { return slots_[i].s1.value; }
  bool s1_ready(unsigned i) const { return slots_[i].s1.ready; }
  bool entry_valid(unsigned i) const { return slots_[i].valid; }
  uint64_t age_of(unsigned i) const { return slots_[i].age_abs; }

  // Which slot holds a given uop identity, or -1. The driver names uops and
  // the hardware names slots; a phase that assumed "the first entry I inserted
  // is in slot 0" would be asserting about the allocation pointer rather than
  // about the queue.
  int slot_of(uint32_t uop) const {
    for (unsigned i = 0; i < kEntries; i++) {
      if (slots_[i].valid && slots_[i].uop == uop) return static_cast<int>(i);
    }
    return -1;
  }

  // The slot an insertion would occupy, and whether a kill of the named macro
  // would remove anything other than that macro's own uops -- i.e. whether
  // `kill_younger` is removing a genuine suffix.
  bool kill_removes_younger(const Stimulus& st) const {
    if (!st.kill_valid || !st.kill_younger) return false;
    const std::vector<int> killed = kill_set(st);
    for (int i : killed) {
      if (!IsMacro(slots_[i].uop, st.kill_rob_index, st.kill_rob_gen)) return true;
    }
    return false;
  }

  // Was any killed entry not yet ready? The card asks for the age slot of a
  // not-yet-ready entry to be released correctly, which is a different case
  // from killing a ready one.
  bool kill_includes_blocked(const Stimulus& st) const {
    for (int i : kill_set(st)) {
      if (!(slots_[i].s1.ready && slots_[i].s2.ready)) return true;
    }
    return false;
  }

  // The bounded stored value derived from an absolute age.
  static uint32_t Stored(uint64_t abs) { return static_cast<uint32_t>(abs % kAgeMod); }

  // The invariant the age design rests on: the live ages span exactly
  // count - 1. Returns the span, or -1 when the queue is empty.
  long long age_span() const {
    int oldest = oldest_live();
    if (oldest < 0) return -1;
    uint64_t lo = slots_[oldest].age_abs, hi = lo;
    for (unsigned i = 0; i < kEntries; i++) {
      if (!slots_[i].valid) continue;
      lo = std::min(lo, slots_[i].age_abs);
      hi = std::max(hi, slots_[i].age_abs);
    }
    return static_cast<long long>(hi - lo);
  }

 private:
  // Does this broadcast name this source, with the right generation, and is the
  // source still waiting for it?
  static bool Hit(const Stimulus& st, const Source& s) {
    return st.wu_valid && !s.ready && s.tag == st.wu_tag && s.gen == st.wu_gen;
  }
  // A second broadcast for an operand that already holds this exact value.
  static bool Dup(const Stimulus& st, const Source& s) {
    return st.wu_valid && s.ready && s.tag == st.wu_tag && s.gen == st.wu_gen;
  }
  static bool Ready(const Source& s, const Stimulus& st) { return s.ready || Hit(st, s); }
  static uint64_t Value(const Source& s, const Stimulus& st) {
    return Hit(st, s) ? st.wu_val : s.value;
  }

  void FillFromSlot(ExpectedGrant& g, int slot, const Stimulus& st) const {
    const Entry& e = slots_[slot];
    g.uop = e.uop;
    g.meta = e.meta;
    g.imm = e.imm;
    g.a = Value(e.s1, st);
    g.b = Value(e.s2, st);
    g.dst_tag = e.dst_tag;
    g.dst_gen = e.dst_gen;
  }

  void recount() {
    count_ = 0;
    for (unsigned i = 0; i < kEntries; i++) {
      if (slots_[i].valid) count_++;
    }
  }

  const char* name_;
  Entry slots_[kEntries];
  unsigned count_ = 0;
  unsigned alloc_ptr_ = 0;
  uint64_t age_ctr_abs_ = 0;
  uint32_t ins_total_ = 0, grant_total_ = 0, kill_total_ = 0;
  uint32_t wu_total_ = 0, wu_matched_ = 0, wu_dup_ = 0, wu_stale_ = 0, wu_miss_ = 0;
};

}  // namespace

// ===========================================================================
// The driver: owns the clock, drives both clusters, and compares every DUT
// output against the shadow every cycle.
// ===========================================================================
namespace {

class Bench {
 public:
  Bench(const mosaic::Options& options, mosaic::Reporter& reporter, Vmosaic_iq_tb* top)
      : rep_(reporter), top_(top), options_(options), cycles_(0) {
    // Directed single-lane phases retain their semantic stimulus; the same
    // shadow then exercises every configured lane, without a fresh DUT reset.
    top_->c0_grant_enable = 1;
    top_->c1_grant_enable = 1;
    auto add = [&](const char* name, Pins pins, uint64_t salt) {
      Instance inst;
      inst.shadow = new Shadow(name);
      inst.pins = pins;
      inst.rng = mosaic::Rng(options.seed + salt);
      inst.cluster = inst_.size();
      inst_.push_back(inst);
    };
    // Two isolated fixture queues; this is not the physical Core cluster count.
    add("c0", PinsFor0(), options.seed ^ 0x9e3779b97f4a7c15ull);
    add("c1", PinsFor1(), options.seed ^ 0x517cc1b727220a95ull);
  }

  ~Bench() {
    for (Instance& i : inst_) delete i.shadow;
  }

  bool Resetting() const { return clk_.in_reset(); }
  void PulseReset(int cycles) { clk_.BeginReset(cycles); }
  uint64_t cycles() const { return cycles_; }
  int failures() const { return rep_.failures(); }
  int checks() const { return rep_.checks(); }
  int reset_cycles() const { return clk_.reset_cycles(); }

  // ---- one cycle, for both clusters -------------------------------------
  // `st` is applied to cluster 0; cluster 1 gets `st1` when the phase wants them
  // to differ and `st` otherwise.
  void Step(const Stimulus& st, const Stimulus* st1 = nullptr) {
    // Every field is brought to the width of the port it drives, once, here. The
    // shadow is then driven from the same clamped values as the hardware, so a
    // disagreement can only mean the queue is wrong -- never that the driver
    // offered something the pins cannot carry.
    Stimulus a = st;
    Stimulus b = st1 ? *st1 : st;
    Clamp(a);
    Clamp(b);
    for (unsigned c = 0; c < inst_.size(); c++) {
      Drive(inst_[c].pins, (c == 0) ? a : b);
    }
    Settle();
    for (unsigned c = 0; c < inst_.size(); c++) {
      const Stimulus& s = (c == 0) ? a : b;
      CheckOne(inst_[c], s);
    }
    Edge();
    for (unsigned c = 0; c < inst_.size(); c++) {
      const Stimulus& s = (c == 0) ? a : b;
      inst_[c].shadow->step(s, s.ins_valid, inst_[c].expected_all);
    }
    // The hardware has now taken the edge; read what it settled to, so a phase
    // can compare it with the shadow's state, which was advanced across the same
    // edge one line above.
    top_->clk = 0;
    top_->eval();
    for (unsigned c = 0; c < inst_.size(); c++) {
      const Pins& p = inst_[c].pins;
      Instance& in = inst_[c];
      in.post_grant_valid = (*p.grant_valid & 1u) != 0;
      in.post_grant_uop = *p.grant_uop;
      in.post_grant_dst_tag = *p.grant_dst_tag;
      in.post_grant_a = *p.grant_a;
      in.post_dst_conflict = (*p.dst_conflict != 0);
      in.post_full = (*p.full != 0);
      in.post_ins_ready = (*p.ins_ready != 0);
      in.post_wu_stale = *p.wu_stale;
      in.post_count = *p.count;
      in.post_alloc_index = *p.alloc_index;
      in.post_age_ctr = *p.age_ctr;
      in.post_ins_total = *p.ins_total;
      in.post_grant_total = *p.grant_total;
      in.post_kill_total = *p.kill_total;
    }
    clk_.Tick();
    cycles_++;
  }

  // A cycle with no stimulus at all, used to let a queue settle.
  void Idle() {
    Stimulus s;
    Step(s);
  }

  // Empty cluster 0's queue for real.
  //
  // `Idle` cannot do this: a *blocked* entry is never granted, so a run of idle
  // cycles leaves every blocked entry sitting in the queue, and a phase that
  // assumes a clean start is then asserting about a queue it did not build. So
  // the entries are killed one at a time, oldest first, naming the macro the
  // shadow says is there. This is a driver convenience, not a check: the
  // per-cycle shadow comparison is still what validates every one of those
  // cycles.
  void DrainQueue() {
    for (unsigned guard = 0; guard < 4 * kEntries &&
         (shadow(0)->count() || shadow(1)->count()); ++guard) {
      Stimulus s[kClusters];
      for (unsigned c = 0; c < kClusters; ++c) {
        const int oldest = shadow(c)->oldest_live();
        if (oldest >= 0) {
          const uint32_t id = shadow(c)->slot(oldest).uop;
          s[c] = Kill(UopRobIndex(id), UopRobGen(id), false);
        }
      }
      Step(s[0], &s[1]);
    }
  }

  // A stimulus with the functional unit refusing, so an inserted uop stays
  // queued. Phases that are building a state rather than exercising the accept
  // path use this; a phase that forgets it gets a queue that never fills, which
  // is a silent way to test nothing.
  static Stimulus Hold(Stimulus s) {
    s.grant_ready = false;
    return s;
  }

  // Convenience: a stimulus that is nothing but an insert.
  Stimulus InsertOnly(uint32_t uop, bool s1_ready = true, bool s2_ready = true,
                      uint32_t s1_tag = 0, uint32_t s1_gen = 0,
                      uint32_t s2_tag = 0, uint32_t s2_gen = 0,
                      uint32_t dst_tag = 0, uint32_t dst_gen = 0) {
    Stimulus s;
    s.ins_valid = true;
    s.uop = uop;
    s.meta = MakeMeta(uop);
    s.imm = 0x1000u + uop;
    s.s1 = Source{s1_tag, s1_gen, s1_ready, 0x1111u + uop};
    s.s2 = Source{s2_tag, s2_gen, s2_ready, 0x2222u + uop};
    s.dst_tag = dst_tag;
    s.dst_gen = dst_gen;
    return s;
  }

  Stimulus Wakeup(uint32_t tag, uint32_t gen, uint64_t value) {
    Stimulus s;
    s.wu_valid = true;
    s.wu_tag = tag;
    s.wu_gen = gen;
    s.wu_val = value;
    return s;
  }

  Stimulus Kill(uint32_t rob_index, uint32_t rob_gen, bool younger) {
    Stimulus s;
    s.kill_valid = true;
    s.kill_rob_index = rob_index;
    s.kill_rob_gen = rob_gen;
    s.kill_younger = younger;
    return s;
  }

  // Overlays: `Merge` is a stimulus combination, so a phase can express "insert
  // this and wake that in the same cycle" without hand-building both.
  static Stimulus Merge(const Stimulus& base, const Stimulus& other) {
    Stimulus s = base;
    if (other.ins_valid) { s.ins_valid = true; s.uop = other.uop; s.meta = other.meta;
                           s.imm = other.imm; s.s1 = other.s1; s.s2 = other.s2;
                           s.dst_tag = other.dst_tag; s.dst_gen = other.dst_gen; }
    if (other.wu_valid) { s.wu_valid = true; s.wu_tag = other.wu_tag; s.wu_gen = other.wu_gen;
                          s.wu_val = other.wu_val; }
    if (other.kill_valid) { s.kill_valid = true; s.kill_rob_index = other.kill_rob_index;
                            s.kill_rob_gen = other.kill_rob_gen;
                            s.kill_younger = other.kill_younger; }
    s.grant_ready = other.grant_ready;
    return s;
  }

  Shadow* shadow(unsigned c) { return inst_[c].shadow; }
  // The resident the shadow picked on the last cycle, and the lowest-index
  // eligible one, so a phase can assert on the arbitration decision itself.
  int last_winner(unsigned c) const { return inst_[c].last_winner; }
  // What the DUT presented on the cycle the driver last checked.
  bool seen_grant_valid(unsigned c) const { return inst_[c].seen_grant_valid; }
  uint32_t seen_grant_uop(unsigned c) const { return inst_[c].seen_grant_uop; }
  const Meta& seen_grant_meta(unsigned c) const { return inst_[c].seen_grant_meta; }
  uint64_t seen_grant_a(unsigned c) const { return inst_[c].seen_grant_a; }
  bool seen_ins_valid(unsigned c) const { return inst_[c].seen_ins_valid; }
  bool seen_dst_conflict(unsigned c) const { return inst_[c].seen_dst_conflict; }
  uint32_t seen_grant_dst_tag(unsigned c) const { return inst_[c].seen_grant_dst_tag; }
  uint32_t seen_wu_stale(unsigned c) const { return inst_[c].seen_wu_stale; }
  bool seen_full(unsigned c) const { return inst_[c].seen_full; }
  bool seen_ins_ready(unsigned c) const { return inst_[c].seen_ins_ready; }
  bool seen_grant_ready(unsigned c) const { return inst_[c].seen_grant_ready; }
  bool post_grant_valid(unsigned c) const { return inst_[c].post_grant_valid; }
  uint32_t post_grant_uop(unsigned c) const { return inst_[c].post_grant_uop; }
  uint32_t post_grant_dst_tag(unsigned c) const { return inst_[c].post_grant_dst_tag; }
  uint64_t post_grant_a(unsigned c) const { return inst_[c].post_grant_a; }
  bool post_dst_conflict(unsigned c) const { return inst_[c].post_dst_conflict; }
  bool post_full(unsigned c) const { return inst_[c].post_full; }
  bool post_ins_ready(unsigned c) const { return inst_[c].post_ins_ready; }
  uint32_t post_wu_stale(unsigned c) const { return inst_[c].post_wu_stale; }
  uint32_t post_count(unsigned c) const { return inst_[c].post_count; }
  uint32_t post_alloc_index(unsigned c) const { return inst_[c].post_alloc_index; }
  uint32_t post_age_ctr(unsigned c) const { return inst_[c].post_age_ctr; }
  uint32_t post_ins_total(unsigned c) const { return inst_[c].post_ins_total; }
  uint32_t post_grant_total(unsigned c) const { return inst_[c].post_grant_total; }
  uint32_t post_kill_total(unsigned c) const { return inst_[c].post_kill_total; }

  // One slot out of a cluster's observation port, read after the clock has
  // settled. This is a synthesizable status port (obs_index is driven, obs_* is
  // combinational over register state), not a functional interface, so a phase
  // may read it directly; it is routed through here so the phase does not reach
  // through `top()` and so the two clusters go through one code path.
  struct ObservedSlot { bool valid; uint32_t uop; };
  ObservedSlot ObserveSlot(unsigned c, unsigned idx) {
    Instance& in = inst_[c];
    *in.pins.obs_index = idx;
    top_->eval();
    ObservedSlot o;
    o.valid = (*in.pins.obs_valid != 0);
    o.uop = *in.pins.obs_uop;
    *in.pins.obs_index = 0;
    top_->eval();
    return o;
  }
  uint32_t seen_ins_uop(unsigned c) const { return inst_[c].seen_ins_uop; }
  const ExpectedGrant& last_expected(unsigned c) const { return inst_[c].expected; }
  const ExpectedGrant& seen_grant(unsigned c, unsigned lane) const {
    return inst_[c].previous_grants[lane];
  }
  int last_lowest_index(unsigned c) const { return inst_[c].last_lowest_index; }
  Coverage& coverage(unsigned c) { return inst_[c].cov; }
  // The per-cluster random stream, so the randomised phase can give the two
  // queues different stimulus and they disagree with each other as well as with
  // their own shadows.
  mosaic::Rng& RngFor(unsigned c) { return inst_[c].rng; }

  Vmosaic_iq_tb* top() { return top_; }

  // Walk cluster 0's allocation pointer round to slot 0.
  //
  // The pointer advances by one per accepted insertion and is periodic in the
  // queue depth, so a phase cannot choose where the *next* insert lands by
  // inserting a full queue -- that just returns the pointer to where it was.
  // What matters for oldest-ready is that a *low* slot ends up holding the
  // *youngest* entry, and that only happens when a low slot has been freed and
  // the pointer has come back round to it. So: drain, then insert-and-kill a
  // throwaway entry once per step until the pointer reads 0.
  void AlignAllocPtr() {
    Shadow* sh = shadow(0);
    DrainQueue();
    // Drain first, so each throwaway macro can be killed before reuse.
    for (uint32_t i = 0; i < kEntries + 1 && sh->alloc_ptr() != 0; i++) {
      const uint32_t rob = 48u + i;
      Stimulus s = Blocked(MakeUop(rob, 0, 0), 0x3fu + i, 1, 0x3fu, 1);
      s.grant_ready = false;
      Step(s);
      // Kill it straight back out, so the queue does not fill up while walking
      // the pointer round.
      Stimulus k = Kill(rob, 0, /*younger=*/false);
      k.grant_ready = false;
      Step(k);
    }
  }

  // A tag/generation pair the driver has not used, so a wakeup aimed at it is a
  // genuine miss rather than an accidental hit.
  uint32_t fresh_tag() { return next_tag_++; }

  // Drive an entry that is blocked on a specific (tag, generation) pair.
  Stimulus Blocked(uint32_t uop, uint32_t tag, uint32_t gen, uint32_t dst_tag, uint32_t dst_gen) {
    Stimulus s;
    s.ins_valid = true;
    s.uop = uop;
    s.meta = MakeMeta(uop);
    s.imm = 0x2000u + uop;
    s.s1 = Source{tag, gen, false, 0};
    s.s2 = Source{0, 0, true, 0x3333u + uop};   // second source already present
    s.dst_tag = dst_tag;
    s.dst_gen = dst_gen;
    return s;
  }

  // ---- phase helpers ----------------------------------------------------

  // Assert the DUT's whole visible state on every slot of one cluster.
  void CheckSlots(unsigned c);

  // Report coverage across both clusters and fail if a discriminating
  // situation was never reached.
  void ReportCoverage();

 private:
  // One cluster's state: its shadow, its pins, its own coverage, and the two
  // pieces of last-cycle grant state the stall check needs.
  struct Instance {
    Shadow* shadow = nullptr;
    Pins pins{};
    // `mosaic::Rng` has no default constructor, so the vector's copy is
    // constructed from a fixed seed and then replaced per cluster below.
    mosaic::Rng rng{1};
    Coverage cov{};
    ExpectedGrant expected{};
    Grants expected_all{};
    Grants previous_grants{};
    unsigned cluster = 0;
    // The grant the DUT presented *on the cycle that was checked*. A phase that
    // reads the top-level grant after `Step` returns is reading the next cycle's
    // combinational value, which is one edge too late.
    uint32_t seen_grant_uop = 0;
    Meta seen_grant_meta;
    uint64_t seen_grant_a = 0, seen_grant_b = 0;
    bool seen_grant_valid = false;
    bool seen_ins_valid = false;
    uint32_t seen_ins_uop = 0;
    bool seen_dst_conflict = false;
    uint32_t seen_grant_dst_tag = 0;
    uint32_t seen_wu_stale = 0;
    bool seen_grant_ready = false;   // was the FU accepting on the snapshot cycle
    bool seen_full = false;
    bool seen_ins_ready = false;
    // The same values again, read AFTER the edge -- the hardware's settled state
    // for the cycle that was just taken, which is the one the shadow has also
    // just advanced to. A phase comparing state must use these, not `seen_*`.
    bool post_grant_valid = false;
    uint32_t post_grant_uop = 0, post_grant_dst_tag = 0;
    uint64_t post_grant_a = 0;
    bool post_dst_conflict = false, post_full = false, post_ins_ready = false;
    uint32_t post_wu_stale = 0;
    // The settled state after the edge, for the status and conservation words
    // a phase checks across a refusal: occupancy, the allocation pointer, the
    // age counter and the three conservation tallies.
    uint32_t post_count = 0, post_alloc_index = 0, post_age_ctr = 0;
    uint32_t post_ins_total = 0, post_grant_total = 0, post_kill_total = 0;
    uint64_t last_age_abs = 0;
    // The resident the shadow picked this cycle, and the lowest-index eligible
    // one, both computed at check time against the state the DUT was in. A
    // phase needs these to assert on the *decision*, not to re-derive it from
    // the state after the edge.
    int last_winner = -1;
    int last_lowest_index = -1;
  };

  void Drive(const Pins& p, const Stimulus& s);

  // Clamp to widths independently derived from raw profile inputs.
  static void Clamp(Stimulus& s) {
    s.uop = Port<kUopIdW>(s.uop);
    s.s1.tag = Port<kTagW>(s.s1.tag);
    s.s1.gen = Port<kGenW>(s.s1.gen);
    s.s2.tag = Port<kTagW>(s.s2.tag);
    s.s2.gen = Port<kGenW>(s.s2.gen);
    s.dst_tag = Port<kTagW>(s.dst_tag);
    s.dst_gen = Port<kGenW>(s.dst_gen);
    s.wu_tag = Port<kTagW>(s.wu_tag);
    s.wu_gen = Port<kGenW>(s.wu_gen);
    s.kill_rob_index = Port<kRobIndexW>(s.kill_rob_index);
    s.kill_rob_gen = Port<kGenW>(s.kill_rob_gen);
    s.imm &= kValueMask;
    s.s1.value &= kValueMask;
    s.s2.value &= kValueMask;
    s.wu_val &= kValueMask;
    s.meta.pc &= kValueMask;
    s.grant_enable &= kGrantMask;
    s.grant_ready_mask &= kGrantMask;
  }
  void Settle();
  void Edge();
  void CheckOne(Instance& inst, const Stimulus& s);

  Pins PinsFor0();
  Pins PinsFor1();

  mosaic::Reporter& rep_;
  Vmosaic_iq_tb* top_;
  mosaic::Options options_;
  mosaic::ClockDriver clk_;
  uint64_t cycles_ = 0;
  std::vector<Instance> inst_;
  uint32_t next_tag_ = 0x40;   // well clear of the tags the phases allocate
};

// --- pin wiring -----------------------------------------------------------

Pins Bench::PinsFor0() {
  Vmosaic_iq_tb* t = top_;
  Pins p{};
  p.ins_valid = &t->c0_ins_valid; p.ins_ready = &t->c0_ins_ready;
  p.ins_uop = &t->c0_ins_uop;
  p.ins_meta.class_ = &t->c0_ins_meta_class; p.ins_meta.pc = &t->c0_ins_meta_pc;
  p.ins_meta.alu_op = &t->c0_ins_meta_alu_op; p.ins_meta.md_op = &t->c0_ins_meta_md_op;
  p.ins_meta.md_w = &t->c0_ins_meta_md_w; p.ins_meta.br_funct = &t->c0_ins_meta_br_funct;
  p.ins_meta.is_jal = &t->c0_ins_meta_is_jal; p.ins_meta.is_jalr = &t->c0_ins_meta_is_jalr;
  p.ins_meta.writes_link = &t->c0_ins_meta_writes_link;
  p.ins_meta.mem_size = &t->c0_ins_meta_mem_size; p.ins_meta.mem_signed = &t->c0_ins_meta_mem_signed;
  p.ins_meta.is_fence = &t->c0_ins_meta_is_fence; p.ins_meta.is_fence_i = &t->c0_ins_meta_is_fence_i;
  p.ins_imm = &t->c0_ins_imm;
  p.ins_src1_tag = &t->c0_ins_src1_tag; p.ins_src1_gen = &t->c0_ins_src1_gen;
  p.ins_src1_ready = &t->c0_ins_src1_ready; p.ins_src1_val = &t->c0_ins_src1_val;
  p.ins_src2_tag = &t->c0_ins_src2_tag; p.ins_src2_gen = &t->c0_ins_src2_gen;
  p.ins_src2_ready = &t->c0_ins_src2_ready; p.ins_src2_val = &t->c0_ins_src2_val;
  p.ins_dst_tag = &t->c0_ins_dst_tag; p.ins_dst_gen = &t->c0_ins_dst_gen;
  p.wu_valid = &t->c0_wu_valid; p.wu_tag = &t->c0_wu_tag; p.wu_gen = &t->c0_wu_gen;
  p.wu_val = &t->c0_wu_val;
  p.grant_valid = &t->c0_grant_valid; p.grant_ready = &t->c0_grant_ready;
  p.grant_enable = &t->c0_grant_enable;
  p.grant_uop = &t->c0_grant_uop[0];
  p.grant_meta.class_ = &t->c0_grant_meta_class[0]; p.grant_meta.pc = &t->c0_grant_meta_pc[0];
  p.grant_meta.alu_op = &t->c0_grant_meta_alu_op[0]; p.grant_meta.md_op = &t->c0_grant_meta_md_op[0];
  p.grant_meta.md_w = &t->c0_grant_meta_md_w[0]; p.grant_meta.br_funct = &t->c0_grant_meta_br_funct[0];
  p.grant_meta.is_jal = &t->c0_grant_meta_is_jal[0]; p.grant_meta.is_jalr = &t->c0_grant_meta_is_jalr[0];
  p.grant_meta.writes_link = &t->c0_grant_meta_writes_link[0];
  p.grant_meta.mem_size = &t->c0_grant_meta_mem_size[0];
  p.grant_meta.mem_signed = &t->c0_grant_meta_mem_signed[0];
  p.grant_meta.is_fence = &t->c0_grant_meta_is_fence[0];
  p.grant_meta.is_fence_i = &t->c0_grant_meta_is_fence_i[0];
  p.grant_imm = &t->c0_grant_imm[0]; p.grant_a = &t->c0_grant_a[0]; p.grant_b = &t->c0_grant_b[0];
  p.grant_dst_tag = &t->c0_grant_dst_tag[0]; p.grant_dst_gen = &t->c0_grant_dst_gen[0];
  p.grant_index = &t->c0_grant_index[0];
  p.kill_valid = &t->c0_kill_valid; p.kill_rob_index = &t->c0_kill_rob_index;
  p.kill_rob_gen = &t->c0_kill_rob_gen; p.kill_younger = &t->c0_kill_younger;
  p.occupied = &t->c0_occupied; p.count = &t->c0_count; p.full = &t->c0_full;
  p.dst_conflict = &t->c0_dst_conflict; p.age_ctr = &t->c0_age_ctr;
  p.alloc_index = &t->c0_alloc_index;
  p.obs_index = &t->c0_obs_index; p.obs_valid = &t->c0_obs_valid;
  p.obs_age = &t->c0_obs_age; p.obs_ready = &t->c0_obs_ready;
  p.obs_granted = &t->c0_obs_granted; p.obs_uop = &t->c0_obs_uop;
  p.obs_src1_tag = &t->c0_obs_src1_tag; p.obs_src1_gen = &t->c0_obs_src1_gen;
  p.obs_src2_tag = &t->c0_obs_src2_tag; p.obs_src2_gen = &t->c0_obs_src2_gen;
  p.obs_meta.class_ = &t->c0_obs_meta_class; p.obs_meta.pc = &t->c0_obs_meta_pc;
  p.obs_meta.alu_op = &t->c0_obs_meta_alu_op; p.obs_meta.md_op = &t->c0_obs_meta_md_op;
  p.obs_meta.md_w = &t->c0_obs_meta_md_w; p.obs_meta.br_funct = &t->c0_obs_meta_br_funct;
  p.obs_meta.is_jal = &t->c0_obs_meta_is_jal; p.obs_meta.is_jalr = &t->c0_obs_meta_is_jalr;
  p.obs_meta.writes_link = &t->c0_obs_meta_writes_link;
  p.obs_meta.mem_size = &t->c0_obs_meta_mem_size; p.obs_meta.mem_signed = &t->c0_obs_meta_mem_signed;
  p.obs_meta.is_fence = &t->c0_obs_meta_is_fence; p.obs_meta.is_fence_i = &t->c0_obs_meta_is_fence_i;
  p.obs_imm = &t->c0_obs_imm;
  p.obs_dst_tag = &t->c0_obs_dst_tag; p.obs_dst_gen = &t->c0_obs_dst_gen;
  p.obs_src1_ready = &t->c0_obs_src1_ready; p.obs_src2_ready = &t->c0_obs_src2_ready;
  p.obs_src1_val = &t->c0_obs_src1_val; p.obs_src2_val = &t->c0_obs_src2_val;
  p.ins_total = &t->c0_ins_total; p.grant_total = &t->c0_grant_total;
  p.kill_total = &t->c0_kill_total; p.wu_total = &t->c0_wu_total;
  p.wu_matched = &t->c0_wu_matched; p.wu_dup = &t->c0_wu_dup;
  p.wu_stale = &t->c0_wu_stale; p.wu_miss = &t->c0_wu_miss;
  return p;
}

Pins Bench::PinsFor1() {
  Vmosaic_iq_tb* t = top_;
  Pins p{};
  p.ins_valid = &t->c1_ins_valid; p.ins_ready = &t->c1_ins_ready;
  p.ins_uop = &t->c1_ins_uop;
  p.ins_meta.class_ = &t->c1_ins_meta_class; p.ins_meta.pc = &t->c1_ins_meta_pc;
  p.ins_meta.alu_op = &t->c1_ins_meta_alu_op; p.ins_meta.md_op = &t->c1_ins_meta_md_op;
  p.ins_meta.md_w = &t->c1_ins_meta_md_w; p.ins_meta.br_funct = &t->c1_ins_meta_br_funct;
  p.ins_meta.is_jal = &t->c1_ins_meta_is_jal; p.ins_meta.is_jalr = &t->c1_ins_meta_is_jalr;
  p.ins_meta.writes_link = &t->c1_ins_meta_writes_link;
  p.ins_meta.mem_size = &t->c1_ins_meta_mem_size; p.ins_meta.mem_signed = &t->c1_ins_meta_mem_signed;
  p.ins_meta.is_fence = &t->c1_ins_meta_is_fence; p.ins_meta.is_fence_i = &t->c1_ins_meta_is_fence_i;
  p.ins_imm = &t->c1_ins_imm;
  p.ins_src1_tag = &t->c1_ins_src1_tag; p.ins_src1_gen = &t->c1_ins_src1_gen;
  p.ins_src1_ready = &t->c1_ins_src1_ready; p.ins_src1_val = &t->c1_ins_src1_val;
  p.ins_src2_tag = &t->c1_ins_src2_tag; p.ins_src2_gen = &t->c1_ins_src2_gen;
  p.ins_src2_ready = &t->c1_ins_src2_ready; p.ins_src2_val = &t->c1_ins_src2_val;
  p.ins_dst_tag = &t->c1_ins_dst_tag; p.ins_dst_gen = &t->c1_ins_dst_gen;
  p.wu_valid = &t->c1_wu_valid; p.wu_tag = &t->c1_wu_tag; p.wu_gen = &t->c1_wu_gen;
  p.wu_val = &t->c1_wu_val;
  p.grant_valid = &t->c1_grant_valid; p.grant_ready = &t->c1_grant_ready;
  p.grant_enable = &t->c1_grant_enable;
  p.grant_uop = &t->c1_grant_uop[0];
  p.grant_meta.class_ = &t->c1_grant_meta_class[0]; p.grant_meta.pc = &t->c1_grant_meta_pc[0];
  p.grant_meta.alu_op = &t->c1_grant_meta_alu_op[0]; p.grant_meta.md_op = &t->c1_grant_meta_md_op[0];
  p.grant_meta.md_w = &t->c1_grant_meta_md_w[0]; p.grant_meta.br_funct = &t->c1_grant_meta_br_funct[0];
  p.grant_meta.is_jal = &t->c1_grant_meta_is_jal[0]; p.grant_meta.is_jalr = &t->c1_grant_meta_is_jalr[0];
  p.grant_meta.writes_link = &t->c1_grant_meta_writes_link[0];
  p.grant_meta.mem_size = &t->c1_grant_meta_mem_size[0];
  p.grant_meta.mem_signed = &t->c1_grant_meta_mem_signed[0];
  p.grant_meta.is_fence = &t->c1_grant_meta_is_fence[0];
  p.grant_meta.is_fence_i = &t->c1_grant_meta_is_fence_i[0];
  p.grant_imm = &t->c1_grant_imm[0]; p.grant_a = &t->c1_grant_a[0]; p.grant_b = &t->c1_grant_b[0];
  p.grant_dst_tag = &t->c1_grant_dst_tag[0]; p.grant_dst_gen = &t->c1_grant_dst_gen[0];
  p.grant_index = &t->c1_grant_index[0];
  p.kill_valid = &t->c1_kill_valid; p.kill_rob_index = &t->c1_kill_rob_index;
  p.kill_rob_gen = &t->c1_kill_rob_gen; p.kill_younger = &t->c1_kill_younger;
  p.occupied = &t->c1_occupied; p.count = &t->c1_count; p.full = &t->c1_full;
  p.dst_conflict = &t->c1_dst_conflict; p.age_ctr = &t->c1_age_ctr;
  p.alloc_index = &t->c1_alloc_index;
  p.obs_index = &t->c1_obs_index; p.obs_valid = &t->c1_obs_valid;
  p.obs_age = &t->c1_obs_age; p.obs_ready = &t->c1_obs_ready;
  p.obs_granted = &t->c1_obs_granted; p.obs_uop = &t->c1_obs_uop;
  p.obs_src1_tag = &t->c1_obs_src1_tag; p.obs_src1_gen = &t->c1_obs_src1_gen;
  p.obs_src2_tag = &t->c1_obs_src2_tag; p.obs_src2_gen = &t->c1_obs_src2_gen;
  p.obs_meta.class_ = &t->c1_obs_meta_class; p.obs_meta.pc = &t->c1_obs_meta_pc;
  p.obs_meta.alu_op = &t->c1_obs_meta_alu_op; p.obs_meta.md_op = &t->c1_obs_meta_md_op;
  p.obs_meta.md_w = &t->c1_obs_meta_md_w; p.obs_meta.br_funct = &t->c1_obs_meta_br_funct;
  p.obs_meta.is_jal = &t->c1_obs_meta_is_jal; p.obs_meta.is_jalr = &t->c1_obs_meta_is_jalr;
  p.obs_meta.writes_link = &t->c1_obs_meta_writes_link;
  p.obs_meta.mem_size = &t->c1_obs_meta_mem_size; p.obs_meta.mem_signed = &t->c1_obs_meta_mem_signed;
  p.obs_meta.is_fence = &t->c1_obs_meta_is_fence; p.obs_meta.is_fence_i = &t->c1_obs_meta_is_fence_i;
  p.obs_imm = &t->c1_obs_imm;
  p.obs_dst_tag = &t->c1_obs_dst_tag; p.obs_dst_gen = &t->c1_obs_dst_gen;
  p.obs_src1_ready = &t->c1_obs_src1_ready; p.obs_src2_ready = &t->c1_obs_src2_ready;
  p.obs_src1_val = &t->c1_obs_src1_val; p.obs_src2_val = &t->c1_obs_src2_val;
  p.ins_total = &t->c1_ins_total; p.grant_total = &t->c1_grant_total;
  p.kill_total = &t->c1_kill_total; p.wu_total = &t->c1_wu_total;
  p.wu_matched = &t->c1_wu_matched; p.wu_dup = &t->c1_wu_dup;
  p.wu_stale = &t->c1_wu_stale; p.wu_miss = &t->c1_wu_miss;
  return p;
}

void Bench::Drive(const Pins& p, const Stimulus& s) {
  *p.ins_valid = s.ins_valid;
  *p.ins_uop = s.uop;
  WriteMeta(p.ins_meta, s.meta);
  *p.ins_imm = s.imm;
  *p.ins_src1_tag = s.s1.tag;
  *p.ins_src1_gen = s.s1.gen;
  *p.ins_src1_ready = s.s1.ready;
  *p.ins_src1_val = s.s1.value;
  *p.ins_src2_tag = s.s2.tag;
  *p.ins_src2_gen = s.s2.gen;
  *p.ins_src2_ready = s.s2.ready;
  *p.ins_src2_val = s.s2.value;
  *p.ins_dst_tag = s.dst_tag;
  *p.ins_dst_gen = s.dst_gen;
  *p.wu_valid = s.wu_valid;
  *p.wu_tag = s.wu_tag;
  *p.wu_gen = s.wu_gen;
  *p.wu_val = s.wu_val;
  *p.grant_ready = s.grant_ready ? s.grant_ready_mask : 0;
  *p.grant_enable = s.grant_enable;
  *p.kill_valid = s.kill_valid;
  *p.kill_rob_index = s.kill_rob_index;
  *p.kill_rob_gen = s.kill_rob_gen;
  *p.kill_younger = s.kill_younger;
}

// Settle the combinational outputs with the clock low, so the sampling below
// sees the grant and readiness the DUT presents *this* cycle, not the ones the
// previous edge left behind.
void Bench::Settle() {
  top_->clk = 0;
  top_->eval();
}

// The rising edge. `mosaic::ClockDriver` counts cycles and owns the reset
// schedule but it does not own the wire, so the wire is driven here: the inputs
// are already in place and already checked against the shadow, so this is the
// edge both sides commit to. The shadow is advanced by the caller immediately
// after, in the same order the hardware will have applied them.
void Bench::Edge() {
  top_->clk = 1;
  top_->eval();
  top_->clk = 0;
  top_->eval();
}


void Bench::CheckOne(Instance& inst, const Stimulus& s) {
  const Pins& p = inst.pins;
  const std::string who = inst.shadow->name();
  Shadow* sh = inst.shadow;
  inst.cov.cycles++;

  // ---- what the shadow says should happen, before the edge ----
  inst.expected_all = sh->expected_grants(s, s.ins_valid);
  inst.expected = inst.expected_all[0];

  // ---- insert handshake ----
  const bool expect_ready = sh->expected_ins_ready();
  rep_.Check(*p.ins_ready == expect_ready,
             who + ": ins_ready == (count < DEPTH)");
  if (s.ins_valid && !expect_ready) inst.cov.full_cycles++;
  if (sh->count() == 0) inst.cov.empty_cycles++;
  inst.cov.max_occupancy = std::max<uint64_t>(inst.cov.max_occupancy, sh->count());

  // The slot an accepted insert would take, and that the allocation pointer
  // rolls over.
  rep_.Check(*p.alloc_index == sh->expected_alloc_slot(),
             who + ": alloc_index is the first free slot from the pointer");

  // ---- occupancy, valid vector, age counter ----
  uint64_t occupied = 0;
  for (unsigned i = 0; i < kEntries; i++) {
    if (sh->slot(i).valid) occupied |= UINT64_C(1) << i;
  }
  rep_.Check(*p.occupied == occupied,
             who + ": the valid vector is exactly the shadow's live slots");
  rep_.Check(*p.count == sh->count(), who + ": o_count == the shadow's occupancy");
  rep_.Check((*p.full != 0) == (sh->count() == kEntries), who + ": o_full matches occupancy");
  rep_.Check(*p.age_ctr == Shadow::Stored(sh->age_ctr_abs()),
             who + ": o_age_ctr is the shadow's absolute counter reduced modulo the age width");

  // The window invariant, checked rather than assumed. This is the assertion
  // that makes the age design's safety claim testable.
  const long long span = sh->age_span();
  if (sh->count() > 0) {
    rep_.Check(span == static_cast<long long>(sh->count()) - 1,
               who + ": live ages span exactly count-1 (the window is contiguous)");
  }
  if (sh->count() == kEntries) {
    // A full queue is where a too-narrow modulus breaks, so note that the
    // situation was reached at all.
    inst.cov.max_occupancy = kEntries;
  }

  // Check every configured lane against the absolute-age oracle, including
  // idle/disabled lanes and held lanes whose neighbours accept or are killed.
  const auto killed = sh->kill_set(s);
  for (unsigned lane = 0; lane < kGrants; ++lane) {
    const ExpectedGrant& g = inst.expected_all[lane];
    const std::string at = who + " lane " + std::to_string(lane) + ": ";
    const bool valid = (*p.grant_valid & (1u << lane)) != 0;
    rep_.Check(valid == g.valid, at + "oldest-ready / held grant valid");
    if (g.valid) {
      inst.cov.grants++;
      if (!g.accepted) inst.cov.grant_stalls++;
      if (g.from_ins) inst.cov.same_cycle_grant++;
      rep_.Check(p.grant_uop[lane] == g.uop, at + "identity");
      CheckMeta(rep_, at, ReadMeta(p.grant_meta, lane), g.meta);
      rep_.Check(p.grant_imm[lane] == g.imm, at + "immediate");
      rep_.Check(p.grant_a[lane] == g.a && p.grant_b[lane] == g.b, at + "operands");
      rep_.Check(p.grant_dst_tag[lane] == g.dst_tag &&
                 p.grant_dst_gen[lane] == g.dst_gen, at + "destination version");
      rep_.Check(p.grant_index[lane] == (g.from_ins ? sh->expected_alloc_slot() :
                 static_cast<unsigned>(g.slot)), at + "slot ownership");
      for (unsigned other = 0; other < lane; ++other)
        if (*p.grant_valid & (1u << other))
          rep_.Check(p.grant_index[lane] != p.grant_index[other], at + "no duplicate slot");
    }
    const ExpectedGrant& previous = inst.previous_grants[lane];
    const bool withdrawn = std::find(killed.begin(), killed.end(), previous.slot) != killed.end();
    if (previous.valid && !previous.accepted && !withdrawn) {
      rep_.Check(valid && p.grant_uop[lane] == previous.uop, at + "stalled lane holds identity");
      rep_.Check(p.grant_a[lane] == previous.a && p.grant_b[lane] == previous.b &&
                 p.grant_imm[lane] == previous.imm, at + "stalled payload remains stable");
      rep_.Check(p.grant_dst_tag[lane] == previous.dst_tag &&
                 p.grant_dst_gen[lane] == previous.dst_gen, at + "stalled destination stable");
      CheckMeta(rep_, at + "stalled ", ReadMeta(p.grant_meta, lane), previous.meta);
    }
    ExpectedGrant& snapshot = inst.previous_grants[lane];
    snapshot.valid = valid;
    snapshot.accepted = valid && ((*p.grant_ready & (1u << lane)) != 0);
    snapshot.slot = p.grant_index[lane];
    snapshot.uop = p.grant_uop[lane];
    snapshot.meta = ReadMeta(p.grant_meta, lane);
    snapshot.imm = p.grant_imm[lane];
    snapshot.a = p.grant_a[lane]; snapshot.b = p.grant_b[lane];
    snapshot.dst_tag = p.grant_dst_tag[lane]; snapshot.dst_gen = p.grant_dst_gen[lane];
  }
  const bool grant_valid = (*p.grant_valid & 1u) != 0;

  // Oldest versus lowest index: recorded so a phase that never makes them
  // disagree is visible as such rather than passing quietly.
  const int win = sh->expected_winner(s);
  const int low = sh->lowest_index_eligible(s);
  inst.last_winner = win;
  inst.last_lowest_index = low;
  if (win >= 0 && low >= 0 && win != low) inst.cov.lowest_index_wrong++;
  // The same disagreement, one step later in the cycle: the entry being offered
  // is a candidate in its own right, and if it is younger than the resident
  // winner *and* would land in a lower slot, then "lowest index" names it and
  // "oldest" does not. This is the case the directed phase builds by hand.
  if (s.ins_valid && win >= 0 && sh->ins_ready_now(s) &&
      sh->expected_alloc_slot() < static_cast<unsigned>(win)) {
    inst.cov.lowest_index_wrong++;
  }

  // ---- exactly-once destination ----
  rep_.Check((*p.dst_conflict != 0) == sh->expected_dst_conflict(s, s.ins_valid),
             who + ": o_dst_conflict matches the shadow's duplicate-destination search");
  if (*p.dst_conflict) inst.cov.dst_conflicts++;

  // ---- wakeup classification, and what it did ----
  const Shadow::WuClass cls = sh->classify(s, s.ins_valid);
  if (cls == Shadow::WuClass::kStale) inst.cov.stale_rejects++;
  if (cls == Shadow::WuClass::kDup) inst.cov.dup_rejects++;
  if (cls == Shadow::WuClass::kMiss) inst.cov.wu_misses++;
  rep_.Check(*p.wu_total == sh->wu_total(), who + ": o_wu_total");
  rep_.Check(*p.wu_matched == sh->wu_matched(), who + ": o_wu_matched");
  rep_.Check(*p.wu_dup == sh->wu_dup(), who + ": o_wu_dup");
  rep_.Check(*p.wu_stale == sh->wu_stale(), who + ": o_wu_stale");
  rep_.Check(*p.wu_miss == sh->wu_miss(), who + ": o_wu_miss");
  // The four wakeup outcomes are mutually exclusive and exhaustive.
  rep_.Check(*p.wu_matched + *p.wu_dup + *p.wu_stale + *p.wu_miss == *p.wu_total,
             who + ": every broadcast is classified exactly once");

  // The same-cycle enqueue-and-wakeup situation, counted from the shadow's own
  // view of it: the offered entry is dispatched *and* enabled by this cycle's
  // broadcast. `same_cycle_grant` above is the stronger half -- that such an
  // entry was actually selected.
  if (s.ins_valid && s.wu_valid &&
      ((!s.s1.ready && s.s1.tag == s.wu_tag && s.s1.gen == s.wu_gen) ||
       (!s.s2.ready && s.s2.tag == s.wu_tag && s.s2.gen == s.wu_gen))) {
    inst.cov.same_cycle_wu++;
  }
  // The producer-older case: a resident entry that this same broadcast names is
  // older than the entry being offered. A "same-cycle producer jumps the queue"
  // rule would hand the grant to the fresh one, and this counts how often the
  // situation was present for the per-cycle grant check to judge.
  if (s.ins_valid && s.wu_valid) {
    for (unsigned i = 0; i < kEntries; i++) {
      const Entry& e = sh->slot(i);
      if (!e.valid) continue;
      const bool producer_hit = (!e.s1.ready && e.s1.tag == s.wu_tag && e.s1.gen == s.wu_gen) ||
                                (!e.s2.ready && e.s2.tag == s.wu_tag && e.s2.gen == s.wu_gen);
      if (producer_hit) inst.cov.producer_older++;
    }
  }

  // Kills, counted from the shadow's kill set so the coverage cannot be claimed
  // by a phase that merely asserted something.
  if (s.kill_valid) {
    if (sh->kill_set(s).empty() == false) {
      inst.cov.kills++;
      if (sh->kill_includes_blocked(s)) inst.cov.kills_of_blocked++;
      if (sh->kill_removes_younger(s)) inst.cov.kill_younger_hits++;
    }
  }

  // ---- conservation ----
  rep_.Check(*p.ins_total == sh->ins_total(), who + ": o_ins_total");
  rep_.Check(*p.grant_total == sh->grant_total(), who + ": o_grant_total");
  rep_.Check(*p.kill_total == sh->kill_total(), who + ": o_kill_total");
  rep_.Check(*p.ins_total == *p.grant_total + *p.kill_total + *p.count,
             who + ": ins_total == grant_total + kill_total + count");


  // ---- every slot, field by field ----
  CheckSlots(inst.cluster);

  inst.seen_grant_valid = grant_valid;
  inst.seen_grant_uop = *p.grant_uop;
  inst.seen_grant_meta = ReadMeta(p.grant_meta);
  inst.seen_grant_a = *p.grant_a;
  inst.seen_grant_b = *p.grant_b;
  inst.seen_ins_valid = s.ins_valid;
  inst.seen_grant_ready = s.grant_ready && (s.grant_ready_mask & 1u);
  inst.seen_ins_uop = s.uop;
  inst.seen_dst_conflict = (*p.dst_conflict != 0);
  inst.seen_grant_dst_tag = *p.grant_dst_tag;
  inst.seen_wu_stale = *p.wu_stale;
  inst.seen_full = (*p.full != 0);
  inst.seen_ins_ready = (*p.ins_ready != 0);

  const uint64_t age_abs = sh->age_ctr_abs();
  if (age_abs / kAgeMod > inst.last_age_abs / kAgeMod)
    inst.cov.age_wraps += age_abs / kAgeMod - inst.last_age_abs / kAgeMod;
  inst.last_age_abs = age_abs;

  // A tag whose generation has been seen before is the shape a recycled physical
  // register has; note that the run produced one.
  if (s.wu_valid) {
    for (unsigned i = 0; i < kEntries; i++) {
      const Entry& e = sh->slot(i);
      if (e.valid && e.s1.tag == s.wu_tag && e.s1.gen != s.wu_gen) {
        inst.cov.saw_generation_advance = true;
      }
    }
  }
}

void Bench::CheckSlots(unsigned c) {
  Instance& inst = inst_[c];
  const Pins& p = inst.pins;
  const std::string who = inst.shadow->name();
  Shadow* sh = inst.shadow;
  for (unsigned i = 0; i < kEntries; i++) {
    *p.obs_index = i;
    top_->eval();
    const Entry& e = sh->slot(i);
    const std::string at = who + " slot " + std::to_string(i) + ": ";
    rep_.Check((*p.obs_valid != 0) == e.valid, at + "valid bit");
    if (e.valid) {
      rep_.Check(*p.obs_age == Shadow::Stored(e.age_abs), at + "age");
      rep_.Check((*p.obs_ready != 0) == (e.s1.ready && e.s2.ready), at + "readiness");
      rep_.Check((*p.obs_granted != 0) == e.granted, at + "held ownership bit");
      rep_.Check(*p.obs_uop == e.uop, at + "uop identity");
      CheckMeta(rep_, at, ReadMeta(p.obs_meta), e.meta);
      rep_.Check(*p.obs_imm == e.imm, at + "immediate");
      rep_.Check(*p.obs_dst_tag == e.dst_tag, at + "dst tag");
      rep_.Check(*p.obs_dst_gen == e.dst_gen, at + "dst generation");
      rep_.Check(*p.obs_src1_tag == e.s1.tag, at + "source 1 tag");
      rep_.Check(*p.obs_src1_gen == e.s1.gen, at + "source 1 generation");
      rep_.Check(*p.obs_src2_tag == e.s2.tag, at + "source 2 tag");
      rep_.Check(*p.obs_src2_gen == e.s2.gen, at + "source 2 generation");
      rep_.Check((*p.obs_src1_ready != 0) == e.s1.ready, at + "source 1 readiness");
      rep_.Check((*p.obs_src2_ready != 0) == e.s2.ready, at + "source 2 readiness");
      rep_.Check(*p.obs_src1_val == e.s1.value, at + "source 1 value");
      rep_.Check(*p.obs_src2_val == e.s2.value, at + "source 2 value");
    }
  }
  *p.obs_index = 0;
  top_->eval();
}

void Bench::ReportCoverage() {
  for (unsigned c = 0; c < inst_.size(); c++) {
    const std::string who = inst_[c].shadow->name();
    rep_.Check(inst_[c].cov.grants > 0, who + ": granted at least one uop");
    rep_.Check(inst_[c].cov.grant_stalls >= 4, who + ": held the grant under back-pressure");
    rep_.Check(inst_[c].cov.same_cycle_wu >= 1, who + ": enqueued and woken in one cycle");
    rep_.Check(inst_[c].cov.same_cycle_grant >= 1,
               who + ": the same-cycle entry was actually selected");
    rep_.Check(inst_[c].cov.producer_older >= 1,
               who + ": the same-cycle producer was older than its consumer");
    rep_.Check(inst_[c].cov.stale_rejects >= 1, who + ": rejected a stale generation");
    rep_.Check(inst_[c].cov.dup_rejects >= 1, who + ": refused a duplicate broadcast");
    rep_.Check(inst_[c].cov.wu_misses >= 1, who + ": broadcast a tag nobody was waiting for");
    rep_.Check(inst_[c].cov.kills >= 1, who + ": killed at least one entry");
    rep_.Check(inst_[c].cov.kill_younger_hits >= 1, who + ": killed a suffix with kill_younger");
    rep_.Check(inst_[c].cov.kills_of_blocked >= 1, who + ": killed a not-ready entry");
    rep_.Check(inst_[c].cov.dst_conflicts >= 1, who + ": reported a duplicate destination");
    rep_.Check(inst_[c].cov.max_occupancy == kEntries, who + ": filled the queue to capacity");
    rep_.Check(inst_[c].cov.full_cycles > 0, who + ": refused an insert into a full queue");
    rep_.Check(inst_[c].cov.age_wraps > 0, who + ": the age counter wrapped at least once");
    rep_.Check(inst_[c].cov.lowest_index_wrong > 0,
               who + ": oldest-ready and lowest-index disagreed at least once");
    rep_.Check(inst_[c].cov.saw_generation_advance, who + ": saw a generation advance on a tag");
  }
}

}  // namespace

// ===========================================================================
// The phases. Each is a small script of Stimulus values, so what the DUT is
// being asked to do is readable in the order it is asked.
// ===========================================================================
namespace {


// Phase 2: one uop in, observed, granted once, gone.
//
// The uop is dispatched *blocked*, so it becomes resident rather than being
// granted straight out of the insert port; the phase then enables it and checks
// it is granted exactly once and then gone. A fully-ready insert would be
// granted in the same cycle it was dispatched, which is a real behaviour but
// makes a poor "it went in and stayed" check.
void PhaseInsertBasic(Bench& bench, mosaic::Reporter& rep) {
  const uint32_t tag = bench.fresh_tag();
  Stimulus ins = bench.Blocked(MakeUop(4, 0, 0), tag, 1, /*dst*/ 9, 3);
  ins.grant_ready = false;
  bench.Step(ins);
  const int slot = bench.shadow(0)->slot_of(MakeUop(4, 0, 0));
  rep.Check(bench.shadow(0)->count() == 1, "insert-basic: the blocked entry is resident");
  rep.Check(slot >= 0, "insert-basic: it landed in a free slot");
  rep.Check(!bench.shadow(0)->s1_ready(static_cast<unsigned>(slot)),
            "insert-basic: it is still waiting for its operand");

  // Enable it. The FU is still refusing, so it is offered and held.
  Stimulus wu = bench.Wakeup(tag, 1, 0x0f0f0f0f0f0f0f0full);
  wu.grant_ready = false;
  bench.Step(wu);
  rep.Check(bench.seen_grant_valid(0), "insert-basic: the enabled entry is offered");
  rep.Check(bench.seen_grant_uop(0) == MakeUop(4, 0, 0), "insert-basic: it is the right uop");
  rep.Check(bench.seen_grant_a(0) == (0x0f0f0f0f0f0f0f0full & kValueMask),
            "insert-basic: the granted operand is the broadcast's value");

  // Accept it.
  Stimulus accept;
  accept.grant_ready = true;
  bench.Step(accept);
  rep.Check(bench.shadow(0)->count() == 0, "insert-basic: the queue is empty again");
  rep.Check(bench.shadow(0)->grant_total() == 1, "insert-basic: granted exactly once");
}

// Phase 3: free the lowest slot, then offer a younger ready entry into it
// while a higher-index older resident wakes. Index order must lose to age.
void PhaseOldestReady(Bench& bench, mosaic::Reporter& rep) {
  Shadow* sh = bench.shadow(0);
  bench.AlignAllocPtr();
  for (unsigned i = 0; i < kEntries; ++i)
    bench.Step(bench.Hold(bench.Blocked(SequenceUop(8 + i), 0x50 + i, 1, 0x30 + i, 1)));
  const uint32_t victim = SequenceUop(8);
  bench.Step(bench.Hold(bench.Kill(UopRobIndex(victim), UopRobGen(victim), false)));
  const unsigned resident = kEntries - 1;
  const uint32_t older = sh->slot(resident).uop;
  const Source source = sh->slot(resident).s1;
  const uint32_t younger = SequenceUop(8 + kEntries);
  rep.Check(sh->expected_alloc_slot() == 0, "oldest-ready: reuse freed lowest slot");
  Stimulus ins = bench.Blocked(younger, source.tag, source.gen, 0x40, 1);
  bench.Step(Bench::Merge(ins, bench.Wakeup(source.tag, source.gen, 0x5eed5eed5eed5eedull)));
  rep.Check(bench.seen_grant_uop(0) == older && bench.seen_grant_uop(0) != younger,
            "oldest-ready: higher-index older resident wins over younger insert");
  const int queued = sh->slot_of(younger);
  rep.Check(queued == 0 && sh->s1_ready(0), "oldest-ready: younger candidate remains in lowest slot");
  rep.Check(bench.coverage(0).lowest_index_wrong > 0,
            "oldest-ready: oldest and lowest-index decisions disagreed");
  bench.Idle();
  rep.Check(bench.seen_grant_uop(0) == younger, "oldest-ready: younger candidate issues next");
}

// Phase 4: the card's named same-cycle case. An entry dispatched this cycle
// whose operand is produced this cycle must be selectable this cycle, and it
// must carry the broadcast's value rather than the value on the insert bus.
void PhaseSameCycle(Bench& bench, mosaic::Reporter& rep) {
  Shadow* sh = bench.shadow(0);
  bench.DrainQueue();

  const uint32_t tag = bench.fresh_tag();
  Stimulus ins = bench.Blocked(MakeUop(12, 0, 0), tag, 5, /*dst*/ 0x50, 2);
  // Offer the insert bus a *wrong* value, so a grant carrying anything other than
  // the broadcast's number cannot pass by accident.
  ins.s1.value = 0xdead0000dead0000ull;
  Stimulus wu = bench.Wakeup(tag, 5, 0x0123456789abcdefull);
  Stimulus both = Bench::Merge(ins, wu);
  both.grant_ready = false;   // offered, and held

  const unsigned slot = sh->expected_alloc_slot();
  bench.Step(both);
  rep.Check(sh->s1_ready(slot), "same-cycle: the entry dispatched this cycle took the broadcast");
  rep.Check(sh->s1_value(slot) == (0x0123456789abcdefull & kValueMask),
            "same-cycle: it took the broadcast's value, not the insert bus's");
  rep.Check(bench.seen_grant_valid(0),
            "same-cycle: the entry is selectable in the cycle it was dispatched");
  rep.Check(bench.seen_grant_uop(0) == MakeUop(12, 0, 0),
            "same-cycle: and it is the entry that was just dispatched");
  rep.Check(bench.seen_grant_a(0) == (0x0123456789abcdefull & kValueMask),
            "same-cycle: the grant carries the broadcast's value");
  rep.Check(bench.coverage(0).same_cycle_wu >= 1,
            "same-cycle: an enqueue and a wakeup happened in one cycle");
  rep.Check(bench.coverage(0).same_cycle_grant >= 1,
            "same-cycle: that entry was selected in the same cycle");

  // Now accept it, with no new stimulus, so exactly one entry is consumed.
  Stimulus accept;
  accept.grant_ready = true;
  bench.Step(accept);
  rep.Check(sh->count() == 0, "same-cycle: the entry left after being accepted");
}

// Phase 5: the same case, but with the producer *older* than the consumer.
//
// A resident entry P is blocked on tag T. The consumer C -- which reads P's
// result -- is offered on the insert port in the same cycle, also blocked on T,
// and the broadcast for T arrives in that cycle. A naive "a same-cycle producer
// jumps the queue" rule hands the grant to C, because C looks freshly enabled.
// The correct answer is P: P is older. The shadow picks by absolute age, and the
// phase asserts the producer is the entry granted.
void PhaseProducerOrder(Bench& bench, mosaic::Reporter& rep) {
  Shadow* sh = bench.shadow(0);
  bench.DrainQueue();

  const uint32_t tag = bench.fresh_tag();
  // The producer: older, blocked, waiting for the broadcast.
  Stimulus prod = bench.Blocked(MakeUop(14, 0, 0), tag, 9, /*dst*/ 0x60, 4);
  prod.grant_ready = false;
  bench.Step(prod);
  const int prod_slot = sh->slot_of(MakeUop(14, 0, 0));
  rep.Check(prod_slot >= 0, "producer-order: the producer is resident");

  // The consumer, offered in the same cycle the producer's result is broadcast.
  // It goes into the next free slot at the youngest age.
  const unsigned cons_slot = sh->expected_alloc_slot();
  Stimulus cons = bench.Blocked(SequenceUop(15), tag, 9, /*dst*/ 0x62, 4);
  cons.s1.value = 0xbad0000bad000000ull;
  Stimulus wu = bench.Wakeup(tag, 9, 0xfeedfacecafebeefull);
  Stimulus both = Bench::Merge(cons, wu);
  both.grant_ready = false;

  bench.Step(both);
  // After the edge both are resident: the producer enabled, the consumer enabled
  // in its dispatch cycle, and the producer still older.
  rep.Check(sh->entry_valid(cons_slot) && sh->s1_ready(cons_slot),
            "producer-order: the consumer was enabled by the same-cycle broadcast");
  rep.Check(sh->s1_value(cons_slot) == (0xfeedfacecafebeefull & kValueMask),
            "producer-order: the consumer holds the broadcast's value");
  rep.Check(sh->age_of(static_cast<unsigned>(prod_slot)) < sh->age_of(cons_slot),
            "producer-order: the producer is older than its consumer");
  rep.Check(bench.seen_grant_uop(0) == sh->slot(prod_slot).uop,
            "producer-order: the older producer was selected, not the fresh consumer");
  rep.Check(bench.seen_grant_a(0) == (0xfeedfacecafebeefull & kValueMask),
            "producer-order: the grant carries the producer's woken operand");
  rep.Check(bench.coverage(0).producer_older >= 1,
            "producer-order: the discriminating situation was reached");
}

// Phase 6: retain a full bounded window across multiple age rollovers.
// A full queue cannot admit a replacement on its removal edge: refill on the
// following cycle. Use distinct macro identities, not overflowing uop indices.
void PhaseAgeWrap(Bench& bench, mosaic::Reporter& rep) {
  bench.DrainQueue();
  Shadow* sh = bench.shadow(0);
  uint32_t sequence = 200;
  auto insert = [&]() {
    const uint32_t id = SequenceUop(sequence++);
    const uint32_t tag = Port<kTagW>(sequence);
    const uint32_t gen = Port<kGenW>(sequence >> kTagW);
    bench.Step(bench.Hold(bench.Blocked(id, tag, gen, tag, gen)));
  };
  for (unsigned i = 0; i < kEntries; ++i) insert();
  const uint64_t initial_age = sh->age_ctr_abs();
  for (unsigned i = 0; i < 3 * kAgeMod; ++i) {
    const Entry oldest = sh->slot(static_cast<unsigned>(sh->oldest_live()));
    rep.Check(sh->count() == kEntries, "age-wrap: full window before oldest removal");
    bench.Step(bench.Wakeup(oldest.s1.tag, oldest.s1.gen, 0x5a5a0000u + i));
    rep.Check(bench.seen_grant_uop(0) == oldest.uop, "age-wrap: absolute oldest issued");
    insert();
  }
  rep.Check(sh->age_ctr_abs() >= initial_age + 3 * kAgeMod,
            "age-wrap: the full window crossed multiple age moduli");
  rep.Check(sh->age_span() == static_cast<long long>(kEntries) - 1,
            "age-wrap: full window remained contiguous after rollover");
}

// Phase 7: a stale generation is rejected.
//
// An entry is blocked on (tag T, generation G). A broadcast arrives for tag T
// with a generation that is *not* G -- the shape a response has when the
// physical register was recycled and re-issued. The entry must not become ready,
// the broadcast must be counted as stale rather than absorbed, and the queue's
// contents must be unchanged. The phase then sends the *correct* generation and
// checks the entry does become ready, so the rejection is discriminating rather
// than a broadcast port that never works.
void PhaseStaleWakeup(Bench& bench, mosaic::Reporter& rep) {
  Shadow* sh = bench.shadow(0);
  bench.DrainQueue();

  const uint32_t tag = bench.fresh_tag();
  Stimulus ins = bench.Blocked(MakeUop(24, 0, 0), tag, 0x11, /*dst*/ 0x80, 3);
  ins.grant_ready = false;
  bench.Step(ins);
  rep.Check(!bench.shadow(0)->s1_ready(static_cast<unsigned>(sh->slot_of(MakeUop(24, 0, 0)))),
            "stale: the entry is blocked before the broadcast");

  // Stale: same tag, generation one below.
  Stimulus stale = bench.Wakeup(tag, 0x10, 0xaaaa0000bbbb0000ull);
  stale.grant_ready = false;
  bench.Step(stale);
  rep.Check(!bench.shadow(0)->s1_ready(static_cast<unsigned>(sh->slot_of(MakeUop(24, 0, 0)))),
            "stale: a matching tag with a stale generation did NOT make the entry ready");
  rep.Check(bench.shadow(0)->s1_value(static_cast<unsigned>(sh->slot_of(MakeUop(24, 0, 0)))) == 0,
            "stale: no value was written into the blocked operand");
  rep.Check(bench.post_wu_stale(0) == bench.shadow(0)->wu_stale(),
            "stale: the rejection is counted");
  rep.Check(bench.coverage(0).stale_rejects >= 1, "stale: the rejection was observed");

  // Positive control: the correct generation does enable it, so the previous
  // check is about the generation and not about a dead wakeup port.
  Stimulus good = bench.Wakeup(tag, 0x11, 0x5555666677778888ull);
  good.grant_ready = false;
  bench.Step(good);
  rep.Check(bench.shadow(0)->s1_ready(static_cast<unsigned>(sh->slot_of(MakeUop(24, 0, 0)))),
            "stale: the correct generation does enable the entry");

  // A tag nobody is waiting for: a miss, counted as its own outcome.
  Stimulus miss = bench.Wakeup(bench.fresh_tag(), 1, 0x99);
  miss.grant_ready = false;
  bench.Step(miss);
  rep.Check(bench.coverage(0).wu_misses >= 1, "stale-phase: a broadcast for an unwaited tag");
}

// Phase 8: a second broadcast for an operand that already holds the value. The
// stored value must not change and the broadcast must be counted as a duplicate
// rather than absorbed silently -- this is the "a duplicate producer for one
// destination" rule at the operand level.
void PhaseDuplicateWakeup(Bench& bench, mosaic::Reporter& rep) {
  Shadow* sh = bench.shadow(0);
  bench.DrainQueue();

  const uint32_t tag = bench.fresh_tag();
  Stimulus ins = bench.Blocked(MakeUop(26, 0, 0), tag, 2, /*dst*/ 0x90, 1);
  ins.grant_ready = false;
  bench.Step(ins);
  Stimulus first = bench.Wakeup(tag, 2, 0x1111222233334444ull);
  first.grant_ready = false;
  bench.Step(first);
  rep.Check(bench.shadow(0)->s1_ready(static_cast<unsigned>(sh->slot_of(MakeUop(26, 0, 0)))),
            "duplicate: the first broadcast took");

  // A second broadcast for the same (tag, generation), carrying a *different*
  // value. It must be refused: the operand already holds its final value.
  Stimulus again = bench.Wakeup(tag, 2, 0x9999888877776666ull);
  again.grant_ready = false;
  bench.Step(again);
  rep.Check(bench.shadow(0)->s1_value(static_cast<unsigned>(sh->slot_of(MakeUop(26, 0, 0)))) ==
                (0x1111222233334444ull & kValueMask),
            "duplicate: a second broadcast did not overwrite the stored value");
  rep.Check(bench.coverage(0).dup_rejects >= 1, "duplicate: the second broadcast was refused");
  rep.Check(bench.post_grant_a(0) == (0x1111222233334444ull & kValueMask),
            "duplicate: the grant still carries the first value");
}

// Phase 9: five cycles of refusal, injecting younger ready candidates up to
// capacity. Every payload and ownership field is checked in the cycle path.
void PhaseBackPressure(Bench& bench, mosaic::Reporter& rep) {
  bench.DrainQueue();

  Stimulus first = bench.InsertOnly(MakeUop(28, 0, 0), true, true, 0, 0, 0, 0, 0xa0, 1);
  first.grant_ready = false;
  bench.Step(first);
  rep.Check(bench.seen_grant_valid(0), "back-pressure: a grant is on offer");
  // The identity of the offered entry, read from the cycle that was just
  // checked (`seen_*` is the pre-edge snapshot). Reading the top-level wire
  // after `Step` returns would sample the next cycle's combinational value --
  // one edge too late, and a different cycle from every `seen_grant_uop` below.
  const uint32_t held = bench.seen_grant_uop(0);

  // Five cycles of refusal, with a *newer* ready uop offered every cycle. Each
  // of those is younger than the held one, so a queue that re-arbitrated would
  // keep the held entry (it is still the oldest) -- which is why the check that
  // matters is the *payload and identity* stability plus the count of grants.
  uint64_t grants_before = bench.coverage(0).grants;
  for (int i = 0; i < 5; i++) {
    Stimulus ins;
    if (static_cast<unsigned>(i) < kEntries - 1)
      ins = bench.InsertOnly(SequenceUop(300 + i), true, true,
                             0, 0, 0, 0, 0xa1 + i, 1);
    ins.grant_ready = false;
    bench.Step(ins);
    rep.Check(bench.seen_grant_uop(0) == held,
              "back-pressure: the same entry is still offered after " +
                  std::to_string(i + 1) + " stalled cycles");
  }
  rep.Check(bench.coverage(0).grants > grants_before,
            "back-pressure: the grant was re-presented on each stalled cycle");
  rep.Check(bench.coverage(0).grant_stalls >= 5, "back-pressure: five stalled cycles observed");

  // Release the FU. The held entry is taken; the younger ones are still queued
  // and must come out in age order afterwards.
  Stimulus release;
  release.grant_ready = true;
  bench.Step(release);
  const int held_slot_after = bench.shadow(0)->pending_slot();
  rep.Check(held_slot_after < 0, "back-pressure: the held grant was consumed once accepted");
  rep.Check(bench.shadow(0)->count() == std::min(5u, kEntries - 1),
            "back-pressure: every admitted younger entry remains queued");

  // And they drain in age order, which the per-cycle shadow check enforces.
  for (unsigned i = 0; i < kEntries + 1 && bench.shadow(0)->count() > 0; ++i) bench.Idle();
}

// Phase 10: kill.
//
// (a) a single not-ready entry is killed, its slot comes back, and the age it
//     held is released so the next insertion lands at the top of the window
//     rather than in a hole;
// (b) `kill_younger` removes a suffix -- a whole macro plus everything younger
//     -- and the older entries survive untouched, which is the "flush keeps the
//     necessary entries" half of the card.
void PhaseKill(Bench& bench, mosaic::Reporter& rep) {
  bench.DrainQueue();
  const unsigned pairs = kEntries >= 4 && MOSAIC_CFG_MAX_UOPS_PER_MACRO >= 2 ? 2 : 1;
  for (unsigned i = 0; i < pairs; ++i) {
    bench.Step(bench.Hold(bench.Blocked(MakeUop(30, 1, i), 0x91 + i, 1, 0xb0 + i, 1)));
    bench.Step(bench.Hold(bench.InsertOnly(MakeUop(30, 0, i), true, true,
                                          0, 0, 0, 0, 0xb2 + i, 1)));
  }
  bench.Step(bench.Hold(bench.Kill(30, 1, false)));
  rep.Check(bench.shadow(0)->count() == pairs,
            "kill: exact macro generation removed; alternate generation survives");
  rep.Check(bench.shadow(0)->age_span() == static_cast<long long>(pairs) - 1,
            "kill: survivors close age holes");
  bench.DrainQueue();
  const unsigned older_count = std::min(3u, kEntries - 1);
  for (unsigned i = 0; i < older_count; ++i)
    bench.Step(bench.Hold(bench.InsertOnly(SequenceUop(400 + i))));
  const uint32_t tail = SequenceUop(400 + older_count);
  bench.Step(bench.Hold(bench.InsertOnly(tail)));
  bench.Step(bench.Hold(bench.Kill(UopRobIndex(tail), UopRobGen(tail), true)));
  rep.Check(bench.shadow(0)->count() == older_count,
            "kill-younger: older entries survive a tail kill");
  bench.DrainQueue();
  const unsigned keep = kEntries >= 3 ? 1 : 0;
  for (unsigned i = 0; i < keep + 2; ++i)
    bench.Step(bench.Hold(bench.InsertOnly(SequenceUop(500 + i))));
  const uint32_t middle = SequenceUop(500 + keep);
  bench.Step(bench.Hold(bench.Kill(UopRobIndex(middle), UopRobGen(middle), true)));
  rep.Check(bench.shadow(0)->count() == keep,
            "kill-younger: named macro and genuinely younger macro removed");
  rep.Check(bench.coverage(0).kill_younger_hits > 0, "kill-younger: suffix was exercised");
  bench.DrainQueue();
}

// Phase 11: exactly-once ownership. Two live uops naming one destination is a
// second producer for a destination, and it must be *reported*, not merged.
void PhaseDstConflict(Bench& bench, mosaic::Reporter& rep) {
  bench.DrainQueue();

  bench.Step(bench.Hold(bench.InsertOnly(SequenceUop(800), true, true, 0, 0, 0, 0, 0xe0, 7)));
  rep.Check(!bench.seen_dst_conflict(0), "dst-conflict: a single destination is not a conflict");
  // A second uop naming the same (tag, generation).
  Stimulus dup = bench.InsertOnly(SequenceUop(801), true, true, 0, 0, 0, 0, 0xe0, 7);
  dup.grant_ready = false;
  bench.Step(dup);
  rep.Check(bench.seen_dst_conflict(0),
            "dst-conflict: two live uops naming one destination are reported");
  rep.Check(bench.coverage(0).dst_conflicts >= 1, "dst-conflict: the report was observed");
  // The same tag with a different generation is a *different* physical register
  // version, so it is not a conflict -- the generation is what makes it so.
  bench.DrainQueue();
  bench.Step(bench.Hold(bench.InsertOnly(SequenceUop(800), true, true, 0, 0, 0, 0, 0xe1, 7)));
  Stimulus other_gen = bench.InsertOnly(SequenceUop(801), true, true, 0, 0, 0, 0, 0xe1, 8);
  other_gen.grant_ready = false;
  bench.Step(other_gen);
  rep.Check(!bench.seen_dst_conflict(0),
            "dst-conflict: the same tag with a new generation is a new destination");
}

// Phase 12: a full queue refuses inserts, and the entries it holds issue in age
// order with no gaps. The per-cycle shadow check does the ordering; the phase
// asserts the refusal and the drain.
void PhaseFullAndOrder(Bench& bench, mosaic::Reporter& rep) {
  bench.DrainQueue();

  for (int i = 0; i < static_cast<int>(kEntries); i++) {
    bench.Step(bench.Hold(bench.InsertOnly(SequenceUop(600 + i), true, true,
                                           0, 0, 0, 0, 0x78 + i, 1)));
  }
  rep.Check(bench.shadow(0)->count() == kEntries, "full: the queue is at capacity");
  rep.Check(bench.post_full(0), "full: o_full is high");
  // One more: must be refused, and must change nothing.
  Stimulus over = bench.InsertOnly(SequenceUop(600 + kEntries), true, true, 0, 0, 0, 0, 0xff, 1);
  over.grant_ready = false;
  bench.Step(over);
  rep.Check(!bench.post_ins_ready(0), "full: a full queue refuses an insert");
  rep.Check(bench.shadow(0)->count() == kEntries, "full: the refused insert changed nothing");
  rep.Check(bench.coverage(0).full_cycles > 0, "full: the refusal was observed");

  // Drain: the shadow checks the order of every issue.
  uint32_t next_expected = 0x78;
  for (unsigned i = 0; i < kEntries + 1; ++i) {
    bench.Idle();
    // This one asks "what was granted *during* the cycle just taken", so it reads
    // the pre-edge snapshot: before the edge the DUT's grant output is the entry
    // it presented on that cycle. The post-edge snapshot would be the *next*
    // entry, because the granted one has already left.
    // Only an *accepted* grant is an issue. A grant that is held across cycles is
    // presented on each of them, and counting the held repeats would walk the
    // expected sequence forward once per cycle instead of once per uop.
    if (bench.seen_grant_valid(0) && bench.seen_grant_ready(0)) {
      rep.Check(bench.seen_grant_dst_tag(0) == Port<kTagW>(next_expected),
                "full: entries issue in age order: got destination tag " +
                    std::to_string(bench.seen_grant_dst_tag(0)) + ", expected " +
                    std::to_string(next_expected));
      if (next_expected < 0x78 + kEntries) next_expected++;
    }
  }
  rep.Check(bench.shadow(0)->count() == 0, "full: the queue drained");
}

// Phase 13: the refused-insert path, directed.
//
// The open question from the earlier session was whether a *refused* insert --
// one offered while the queue is full -- advances the allocation pointer or
// consumes an age. The randomised phase reaches a full queue, but only by
// chance and never at a known allocation pointer, so on its own it cannot
// separate "the refusal happened" from "the refusal changed the bookkeeping".
// This phase builds the situation deterministically and asserts its four
// consequences separately. The shadow decides acceptance from its own occupancy
// (`count_ < kEntries`), so it models refusal rather than echoing the DUT's
// decision: if it were fed the DUT's answer there would be nothing to check.
void PhaseRefusedInsert(Bench& bench, mosaic::Reporter& rep) {
  Shadow* sh = bench.shadow(0);
  bench.DrainQueue();

  // Fill to capacity with *blocked* entries, so nothing leaves on its own and
  // no grant is on offer: the queue stays exactly as built across the refusal.
  // Each entry gets its own ROB index so the later kill removes exactly one
  // macro rather than all of them.
  for (uint32_t i = 0; i < kEntries; i++) {
    Stimulus s = bench.Blocked(SequenceUop(700 + i), 0x30u + i, 1, /*dst*/ 0x40u + i, 1);
    s.grant_ready = false;
    bench.Step(s);
  }
  rep.Check(sh->count() == kEntries, "refused: the queue is at capacity");
  rep.Check(bench.post_full(0) && bench.post_count(0) == kEntries,
            "refused: o_full and o_count agree that it is full");

  const unsigned before_ptr = sh->alloc_ptr();
  const uint64_t before_age = sh->age_ctr_abs();
  const uint32_t before_ins = sh->ins_total();
  const uint32_t before_kills = sh->kill_total();

  // The refused insert. It is ready on both sources so that if the queue
  // wrongly admitted it, it would be immediately selectable and the mistake
  // would show on the grant port rather than lying latent in a slot.
  const uint32_t refused_uop = SequenceUop(700 + kEntries);
  Stimulus over = bench.InsertOnly(refused_uop, true, true, 0, 0, 0, 0, /*dst*/ 0x7e, 1);
  over.grant_ready = false;
  bench.Step(over);

  // (a) the DUT refused, and neither pointer nor age moved. The comparisons are
  // against the DUT's settled state (post_*) and the shadow's independent
  // bookkeeping; a DUT that advanced on the refusal disagrees with one or both.
  rep.Check(bench.seen_ins_valid(0) && !bench.seen_ins_ready(0),
            "refused: ins_valid high with ins_ready low is a real refusal");
  rep.Check(!bench.post_ins_ready(0), "refused: the DUT still reports not-ready");
  rep.Check(bench.post_count(0) == kEntries, "refused: o_count is unchanged");
  rep.Check(bench.post_alloc_index(0) == sh->expected_alloc_slot(),
            "refused: o_alloc_index did not advance past the shadow's slot");
  rep.Check(bench.post_age_ctr(0) == Shadow::Stored(sh->age_ctr_abs()),
            "refused: o_age_ctr did not advance");
  rep.Check(sh->alloc_ptr() == before_ptr, "refused: the shadow's pointer did not advance");
  rep.Check(sh->age_ctr_abs() == before_age,
            "refused: the shadow's age counter did not advance");
  rep.Check(bench.post_ins_total(0) == before_ins && sh->ins_total() == before_ins,
            "refused: no insert was counted by either side");

  // (b) the refused entry is not silently dropped from the far side: it is not
  // resident, and the slot the allocator would have used still holds what was
  // there -- the DUT's own observation port is asked, not its refusal decision.
  const int would_be = static_cast<int>(sh->expected_alloc_slot());
  rep.Check(sh->slot_of(refused_uop) < 0, "refused: the shadow never admitted the entry");
  const Bench::ObservedSlot at = bench.ObserveSlot(0, static_cast<unsigned>(would_be));
  rep.Check(at.valid && at.uop != refused_uop,
            "refused: the refused entry did not appear in the observation port");
  rep.Check(at.valid && at.uop == sh->slot(static_cast<unsigned>(would_be)).uop,
            "refused: the far side still holds the shadow's resident");

  // (c) the next accepted insert lands where the shadow says. Free exactly one
  // slot by killing the oldest macro, then insert; the refusal left the
  // allocation pointer where it was, so the slot the shadow predicts is the one
  // the DUT must use -- verified through the observation port, not the DUT's
  // alloc_index alone.
  const int oldest = sh->oldest_live();
  rep.Check(oldest >= 0, "refused: there is an oldest resident to free");
  const uint32_t victim = sh->slot(static_cast<unsigned>(oldest)).uop;
  Stimulus k = bench.Kill(UopRobIndex(victim), UopRobGen(victim), /*younger=*/false);
  k.grant_ready = false;
  bench.Step(k);
  rep.Check(sh->count() == kEntries - 1, "refused: the kill freed exactly one slot");

  const unsigned expect_slot = sh->expected_alloc_slot();
  const uint32_t next_uop = SequenceUop(701 + kEntries);
  Stimulus next = bench.Blocked(next_uop, 0x3f, 1, /*dst*/ 0x7f, 1);
  next.grant_ready = false;
  bench.Step(next);
  rep.Check(bench.seen_ins_ready(0), "refused: the queue accepts again once it has room");
  rep.Check(sh->slot_of(next_uop) == static_cast<int>(expect_slot),
            "refused: the next insert landed at the shadow's slot");
  const Bench::ObservedSlot placed = bench.ObserveSlot(0, expect_slot);
  rep.Check(placed.valid && placed.uop == next_uop,
            "refused: the DUT put the next insert in that slot");
  rep.Check(sh->slot_of(refused_uop) < 0, "refused: the refused entry is still absent");

  // (d) conservation still balances, on the DUT and against the shadow.
  rep.Check(bench.post_ins_total(0) ==
                bench.post_grant_total(0) + bench.post_kill_total(0) + bench.post_count(0),
            "refused: ins_total == grant_total + kill_total + count");
  rep.Check(bench.post_ins_total(0) == sh->ins_total() &&
                bench.post_grant_total(0) == sh->grant_total() &&
                bench.post_kill_total(0) == sh->kill_total() &&
                bench.post_count(0) == sh->count(),
            "refused: the conservation counters match the shadow");
  rep.Check(sh->kill_total() == before_kills + 1,
            "refused: exactly the one injected kill was counted");

  // Leave the queue empty for the randomised phase. The entries this phase
  // built are permanently blocked -- their source tags are never broadcast --
  // so an undrained queue would sit full for the whole randomised run and
  // silently starve it of the insert/select traffic it exists to generate.
  bench.DrainQueue();
  rep.Check(sh->count() == 0, "refused: the phase left the queue empty");
}

// Phase 14: randomised traffic against both shadows. Each cluster has its own
// seed, so the two disagree with each other as well as with their own models.
// `cap` is the absolute cycle budget: the loop stops if it is reached, so an
// overrun is attributed to this phase rather than left to the runner's timeout.
// The caller's `cycles` budget is always smaller, so this never shortens a
// normal run.
void PhaseRandom(Bench& bench, uint64_t cycles, uint64_t cap) {
  const uint32_t tag_pool = 0x100;
  uint32_t sequence[kClusters] = {1000, 2000};

  for (uint64_t i = 0; i < cycles; ++i) {
    if (bench.cycles() >= cap) break;
    Stimulus s[2];
    for (unsigned c = 0; c < kClusters; c++) {
      mosaic::Rng& rng = bench.RngFor(c);
      Stimulus& t = s[c];
      t.grant_ready = rng.Chance(70);
      t.grant_enable = kGrantMask;
      t.grant_ready_mask = static_cast<uint32_t>(rng.Next()) & kGrantMask;
      t.ins_valid = rng.Chance(55);
      if (t.ins_valid) {
        do { t.uop = SequenceUop(sequence[c]++); }
        while (bench.shadow(c)->slot_of(t.uop) >= 0);
        t.meta = MakeMeta(t.uop);
        t.imm = rng.Next();
        t.s1.ready = rng.Chance(60);
        t.s1.value = rng.Next();
        if (!t.s1.ready) {
          t.s1.tag = tag_pool + static_cast<uint32_t>(rng.Below(24));
          t.s1.gen = static_cast<uint32_t>(rng.Below(8));
        } else {
          t.s1.tag = 0;
          t.s1.gen = 0;
        }
        t.s2.ready = rng.Chance(70);
        t.s2.value = rng.Next();
        if (!t.s2.ready) {
          t.s2.tag = tag_pool + static_cast<uint32_t>(rng.Below(24));
          t.s2.gen = static_cast<uint32_t>(rng.Below(8));
        } else {
          t.s2.tag = 0;
          t.s2.gen = 0;
        }
        t.dst_tag = tag_pool + static_cast<uint32_t>(rng.Below(24));
        t.dst_gen = static_cast<uint32_t>(rng.Below(8));
      }
      t.wu_valid = rng.Chance(45);
      if (t.wu_valid) {
        t.wu_tag = tag_pool + static_cast<uint32_t>(rng.Below(24));
        t.wu_gen = static_cast<uint32_t>(rng.Below(8));
        t.wu_val = rng.Next();
      }
      t.kill_valid = rng.Chance(10);
      if (t.kill_valid) {
        const int oldest = bench.shadow(c)->oldest_live();
        const uint32_t id = oldest >= 0 ? bench.shadow(c)->slot(oldest).uop : SequenceUop(sequence[c]);
        t.kill_rob_index = UopRobIndex(id);
        t.kill_rob_gen = UopRobGen(id);
        t.kill_younger = rng.Chance(50);
      }
    }
    bench.Step(s[0], &s[1]);
  }
}

// Phase 15: all configured lanes use the same independent shadow. Rotate a
// surgical kill through every held lane, accept a neighbour, recycle the slot,
// and verify isolation from a second queue waiting on identical identities.
void PhaseMultiGrant(Bench& bench, mosaic::Reporter& rep) {
  for (unsigned target = 0; target < kGrants; ++target) {
    bench.DrainQueue();
    const uint32_t base = 3000 + target * (kGrants + 1);
    for (unsigned i = 0; i < kGrants; ++i) {
      Stimulus ins = bench.Blocked(SequenceUop(base + i), 9, 3, 40 + i, 3);
      ins.meta.class_ = 0;
      ins.meta.alu_op = 0;
      ins.s2.value = 10 + i;
      ins.grant_enable = 0;
      ins.grant_ready = false;
      bench.Step(ins);
    }
    Stimulus quiet;
    quiet.grant_enable = 0;
    quiet.grant_ready = false;
    Stimulus stale = bench.Wakeup(9, 2, 999);
    stale.grant_enable = kGrantMask;
    stale.grant_ready = false;
    bench.Step(stale, &quiet);
    for (unsigned lane = 0; lane < kGrants; ++lane)
      rep.Check(!bench.seen_grant(0, lane).valid, "multigrant: stale wake enables no lane");
    Stimulus good = bench.Wakeup(9, 3, 100);
    good.grant_enable = kGrantMask;
    good.grant_ready = false;
    bench.Step(good, &quiet);
    for (unsigned lane = 0; lane < kGrants; ++lane) {
      rep.Check(bench.seen_grant(0, lane).valid &&
                bench.seen_grant(0, lane).uop == SequenceUop(base + lane),
                "multigrant: each lane owns its unique oldest-ready candidate");
      rep.Check(!bench.seen_grant(1, lane).valid, "multigrant: wakeup remains local");
    }
    // Disable new arbitration: outstanding ownership must remain on every lane.
    bench.Step(quiet, &quiet);
    Stimulus duplicate = bench.Wakeup(9, 3, 999);
    duplicate.grant_enable = 0;
    duplicate.grant_ready = false;
    bench.Step(duplicate, &quiet);
    const uint32_t victim = SequenceUop(base + target);
    Stimulus wrong_kill = bench.Kill(UopRobIndex(victim), UopRobGen(victim) + 1, false);
    wrong_kill.grant_enable = 0;
    wrong_kill.grant_ready = false;
    bench.Step(wrong_kill, &quiet);
    rep.Check(bench.shadow(0)->count() == kGrants,
              "multigrant: wrong-generation kill preserves held ownership");
    const uint32_t grants_before = bench.shadow(0)->grant_total();
    const uint32_t kills_before = bench.shadow(0)->kill_total();
    Stimulus kill = bench.Kill(UopRobIndex(victim), UopRobGen(victim), false);
    kill.grant_enable = kGrantMask;
    kill.grant_ready_mask = kGrants > 1 ? 1u << ((target + 1) % kGrants) : 0;
    bench.Step(kill, &quiet);
    rep.Check(!bench.seen_grant(0, target).valid,
              "multigrant: kill withdraws this lane before acceptance");
    rep.Check(bench.shadow(0)->kill_total() == kills_before + 1 &&
              bench.shadow(0)->grant_total() == grants_before + (kGrants > 1 ? 1 : 0),
              "multigrant: killed owner and accepted neighbour each leave once");
    rep.Check(bench.shadow(1)->count() == kGrants,
              "multigrant: kill leaves other fixture queue untouched");
    Stimulus reuse = bench.Blocked(SequenceUop(base + kGrants), 9, 4, 40 + target, 4);
    reuse.meta.class_ = 0;
    reuse.grant_enable = 1u << target;
    reuse.grant_ready = false;
    bench.Step(reuse, &quiet);
    Stimulus old = bench.Wakeup(9, 3, 100);
    old.grant_enable = 1u << target;
    old.grant_ready = false;
    bench.Step(old, &quiet);
    const int replacement = bench.shadow(0)->slot_of(reuse.uop);
    rep.Check(replacement >= 0 && !bench.shadow(0)->s1_ready(replacement),
              "multigrant: recycled operand rejects previous generation");
    Stimulus new_wake = bench.Wakeup(9, 4, 110);
    new_wake.grant_enable = 1u << target;
    new_wake.grant_ready = false;
    bench.Step(new_wake, &quiet);
    rep.Check(bench.seen_grant(0, target).valid &&
              bench.seen_grant(0, target).uop == reuse.uop,
              "multigrant: withdrawn lane acquires recycled candidate");
    Stimulus accept;
    accept.grant_enable = kGrantMask;
    bench.Step(accept, &quiet);
    rep.Check(bench.shadow(0)->count() == 0,
              "multigrant: every surviving and reused candidate accepted without loss");
  }
  bench.DrainQueue();
  // Additional lanes may not take shared-route classes, even when those entries
  // are older and ready. Lane zero can take the same non-ALU entry afterwards.
  if (kGrants > 1) {
    Stimulus non_alu = bench.InsertOnly(SequenceUop(5000));
    non_alu.meta.class_ = 1;
    non_alu.grant_enable = 0;
    non_alu.grant_ready = false;
    bench.Step(non_alu);
    Stimulus extras;
    extras.grant_enable = kGrantMask & ~1u;
    bench.Step(extras);
    rep.Check(bench.shadow(0)->count() == 1 && !bench.seen_grant(0, 1).valid,
              "multigrant: ALU-only extras cannot consume shared-route entry");
    extras.grant_enable = kGrantMask;
    bench.Step(extras);
    rep.Check(bench.seen_grant(0, 0).accepted && bench.shadow(0)->count() == 0,
              "multigrant: lane zero consumes the non-ALU entry");
  }
  bench.DrainQueue();
  // A real accepted ALU producer's payload supplies its consumer broadcast.
  // The consumer cannot issue on a stale response; its exact-generation wake
  // carries the accepted producer's sum, not an arbitrary fixture constant.
  Stimulus producer = bench.InsertOnly(SequenceUop(6000), true, true,
                                       0, 0, 0, 0, 40, 3);
  producer.meta.class_ = 0;
  producer.meta.alu_op = 0;
  producer.s1.value = 100; producer.s2.value = 10;
  producer.grant_enable = 0;
  producer.grant_ready = false;
  bench.Step(producer);
  Stimulus consumer = bench.Blocked(SequenceUop(6001), 40, 3, 41, 3);
  consumer.meta.class_ = 0;
  consumer.grant_enable = 0;
  consumer.grant_ready = false;
  bench.Step(consumer);
  Stimulus quiet;
  quiet.grant_enable = 0;
  quiet.grant_ready = false;
  Stimulus accept;
  accept.grant_enable = kGrantMask;
  bench.Step(accept, &quiet);
  const ExpectedGrant produced = bench.seen_grant(0, 0);
  rep.Check(produced.accepted && produced.uop == producer.uop,
            "consumer: producer was genuinely accepted by its FU");
  const uint64_t result = (produced.a + produced.b) & kValueMask;
  Stimulus stale = bench.Wakeup(40, 2, 999);
  stale.grant_enable = kGrantMask;
  bench.Step(stale, &quiet);
  rep.Check(bench.shadow(0)->count() == 1 && !bench.seen_grant(0, 0).valid,
            "consumer: stale producer response cannot issue consumer");
  Stimulus wake = bench.Wakeup(40, 3, result);
  wake.grant_enable = kGrantMask;
  bench.Step(wake, &quiet);
  rep.Check(bench.seen_grant(0, 0).accepted &&
            bench.seen_grant(0, 0).uop == consumer.uop &&
            bench.seen_grant(0, 0).a == 110 && bench.shadow(0)->count() == 0,
            "consumer: accepted dependent carries producer's actual computed result");
  rep.Check(bench.shadow(1)->count() == 2, "consumer: other queue received no response");
  bench.DrainQueue();
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options opt;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &opt, &error)) {
    std::fprintf(stderr,
                 "usage: %s --case <id> [--out <dir>] [--seed <n>] "
                 "[--max-cycles <n>] [--verbose]\n%s\n",
                 argv[0], error.c_str());
    return mosaic::kExitUsage;
  }

  Verilated::commandArgs(argc, argv);
  mosaic::Reporter rep(opt, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_iq_tb* top = new Vmosaic_iq_tb;

  Bench bench(opt, rep, top);
  bool aborted = false;
  std::string abort_reason;
  const char* phase_name = "startup";

  // The hard cycle budget. Called after every phase and once per randomised
  // iteration; the reason names the phase that was executing, so an overrun is
  // attributed instead of surfacing as a bare runner timeout.
  auto out_of_cycles = [&]() {
    if (!aborted && bench.cycles() >= opt.max_cycles) {
      aborted = true;
      abort_reason = "exceeded --max-cycles=" + std::to_string(opt.max_cycles) +
                     " while running phase '" + phase_name + "'";
    }
    return aborted;
  };
  auto phase = [&](const char* name, void (*fn)(Bench&, mosaic::Reporter&)) {
    if (aborted) return;
    phase_name = name;
    fn(bench, rep);
    out_of_cycles();
  };


  // ---- phase 1: reset ------------------------------------------------------
  phase_name = "reset";
  // rst is asserted for the reset schedule, then released. The first settled
  // cycle after the final reset edge is the one the checks are made on: nothing
  // may be valid, nothing granted, every counter zero, and no transfer reported
  // during the reset cycles themselves.
  bench.PulseReset(kResetCycles);
  top->rst = 1;
  for (int i = 0; i < kResetCycles; i++) {
    top->clk = 0; top->eval();
    top->clk = 1; top->eval();
    rep.Check(!top->c0_ins_ready, "reset: ins_ready is low while rst is high");
    rep.Check(!top->c0_grant_valid, "reset: grant_valid is low while rst is high");
  }
  top->clk = 0; top->eval();
  top->rst = 0;
  top->eval();
  rep.Check(top->c0_count == 0, "reset: the queue is empty after reset");
  rep.Check(top->c0_occupied == 0, "reset: no slot is valid after reset");
  rep.Check(top->c0_ins_total == 0 && top->c0_grant_total == 0 && top->c0_kill_total == 0,
            "reset: the conservation counters are zero");
  rep.Check(top->c0_wu_total == 0 && top->c0_wu_stale == 0 && top->c0_wu_matched == 0,
            "reset: the wakeup counters are zero");
  rep.Check(top->c0_age_ctr == 0, "reset: the age counter is zero");
  // Both clusters clean, not just cluster 0.
  rep.Check(top->c1_count == 0 && top->c1_occupied == 0, "reset: cluster 1 is clean too");
  out_of_cycles();

  // ---- phases 2..13 --------------------------------------------------------
  // refused-insert runs first: it is the only phase that (a) reaches a refused
  // insert with the allocation pointer and age counter checked by name, and
  // (b) does so before any other phase offers an insert into a full queue, so
  // under `MOSAIC_IQ_MUTANT_REFUSED_INSERT_ADVANCES` its named check is the
  // *first* failure reported rather than a generic per-cycle mismatch found
  // later. Every phase drains its queue at entry, so the order is free.
  phase("refused-insert", PhaseRefusedInsert);
  phase("insert-basic", PhaseInsertBasic);
  phase("oldest-ready", PhaseOldestReady);
  phase("same-cycle", PhaseSameCycle);
  phase("producer-order", PhaseProducerOrder);
  phase("age-wrap", PhaseAgeWrap);
  phase("stale-wakeup", PhaseStaleWakeup);
  phase("duplicate-wakeup", PhaseDuplicateWakeup);
  phase("back-pressure", PhaseBackPressure);
  phase("kill", PhaseKill);
  phase("dst-conflict", PhaseDstConflict);
  phase("full-and-order", PhaseFullAndOrder);
  phase("multi-grant", PhaseMultiGrant);

  // ---- phase 14: randomised ------------------------------------------------
  if (!aborted) {
    phase_name = "randomised";
    const uint64_t budget = opt.max_cycles > bench.cycles() + 1
                                ? opt.max_cycles - bench.cycles() - 1 : 0;
    PhaseRandom(bench, budget, opt.max_cycles);
    out_of_cycles();
  }

  bench.ReportCoverage();
  const uint64_t total_cycles = bench.cycles();
  top->final();
  delete top;

  if (aborted) {
    std::fprintf(stderr, "ABORT: %s\n", abort_reason.c_str());
    return rep.Finish("FAIL", abort_reason);
  }
  if (bench.failures() > 0) {
    std::string detail = std::to_string(bench.failures()) + " failed of " +
                         std::to_string(bench.checks()) + " checks over " +
                         std::to_string(total_cycles) + " cycles";
    return rep.Finish("FAIL", detail);
  }
  std::string detail = std::to_string(bench.checks()) + " checks over " +
                       std::to_string(total_cycles) + " cycles, " +
                       std::to_string(bench.reset_cycles()) + " reset cycles, 2 isolated queues";
  return rep.Finish("PASS", detail);
}
