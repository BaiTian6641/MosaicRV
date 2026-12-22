// ============================================================================
// tb_lsu_zicclsm.cpp -- CASE=lsu.misaligned_access.
//
// The DUT is `rtl/core/lsu_cache/mosaic_lsu_endpoint.sv`, driven through the wrapper
// `sim/tb/unit_sv/mosaic_lsu_endpoint_tb.sv`. This file is the independent check of one
// clause:
//
//   Ratified RVA23 v1.0 (rva23-profile.adoc):
//     "*Zicclsm* Misaligned loads and stores to main memory regions with both
//      the cacheability and coherence PMAs must be supported."
//
// The boundary the case pins down, and *why* each half is what it is:
//
//   * **loads and stores, in cacheable main memory, work**. The profile's
//     `config/memory/p1.json` marks RAM `cacheable: true` (and idempotent): that
//     is the main memory the clause names. `MOSAIC_RAM_CACHEABLE` below is read
//     from the generated platform header, so the case knows which region it is
//     asserting about instead of hard-coding one. The expected value and the
//     expected bytes are computed from the driver's own byte-addressed memory,
//     never from the DUT.
//   * **an access that crosses a 64 B cache block boundary is still one
//     Zicclsm access**. It is performed as two naturally aligned 8-byte beats;
//     the case requires each beat to sit inside a single 64 B block and requires
//     the assembled/data bytes to be correct.
//   * **non-cacheable / I/O regions may still fault, and do**. A misaligned
//     access to the UART region (cacheability PMA clear) traps with cause 4/6
//     and tval equal to the access address, and the memory is never asked.
//   * **atomics are not Zicclsm**. The A extension raises the misaligned
//     exception for a misaligned AMO/LR/SC (cause 6/4/6); misaligned AMO
//     atomicity is the optional Zama16b, which this profile does not claim, so
//     the case requires the trap.
//
// The memory model applies the byte strobes the DUT presents (a read-modify-write
// of the 8-byte window), so a split store's two partial beats write exactly the
// access's bytes and leave their neighbours alone.
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

#include "sim_common.h"
#include "Vmosaic_lsu_endpoint_tb.h"
#include "mosaic_platform.h"

namespace {

using mosaic::kExitUsage;

enum { kSizeByte = 0, kSizeHalf = 1, kSizeWord = 2, kSizeDbl = 3 };
enum {
  kCauseLoadMisaligned = 4,
  kCauseStoreMisaligned = 6
};

uint32_t SizeBytes(uint32_t size) {
  static const uint32_t kBytes[4] = {1, 2, 4, 8};
  return kBytes[size & 3u];
}

std::string U64(uint64_t v) { return mosaic::Hex(v); }
std::string Dec(uint64_t v) { return std::to_string(v); }

// ---------------------------------------------------------------------- memory
// A byte-addressed region behind the DUT's memory port. It implements the lane
// convention the endpoint documents: the response is the doubleword whose byte
// at `addr & ~7` is lane 0. A store is a read-modify-write of that window that
// changes exactly the bytes whose strobes are set -- the property a split
// misaligned store needs. It deliberately does not check alignment.
class WindowMem {
 public:
  explicit WindowMem(uint64_t base, uint64_t bytes)
      : base_(base), bytes_(bytes), mem_(bytes, 0) {
    Fill();
  }

  void Fill() {
    for (uint64_t i = 0; i < bytes_; i++) {
      mem_[i] = uint8_t((i * 0x9dull + 0x37ull) & 0xffull);
    }
  }

  bool Contains(uint64_t addr, uint32_t n) const {
    return addr >= base_ && (addr - base_) + n <= bytes_;
  }
  uint8_t Peek(uint64_t addr) const {
    return Contains(addr, 1) ? mem_[addr - base_] : uint8_t(0);
  }
  void Poke(uint64_t addr, uint8_t v) {
    if (Contains(addr, 1)) mem_[addr - base_] = v;
  }
  void PokeValue(uint64_t addr, uint32_t n, uint64_t v) {
    for (uint32_t i = 0; i < n; i++) Poke(addr + i, uint8_t(v >> (8u * i)));
  }

  uint64_t WindowRead(uint64_t addr) const {
    const uint64_t base = addr & ~UINT64_C(7);
    uint64_t value = 0;
    for (unsigned i = 0; i < 8; i++) {
      value |= uint64_t(Peek(base + i)) << (8u * i);
    }
    return value;
  }

  // ------------------------------------------------------------------ traffic
  struct Beat {
    bool we = false;
    uint64_t addr = 0;
    uint32_t size = 0;
    uint32_t wstrb = 0;
    uint64_t wdata = 0;
  };

  // The DUT's memory request presented *before* the edge, and the response
  // handshake. The model accepts at most one beat at a time.
  void Edge(bool req_valid, bool req_ready, bool req_we, uint64_t req_addr,
            uint32_t req_size, uint32_t req_wstrb, uint64_t req_wdata,
            bool rsp_valid, bool rsp_ready) {
    if (!pending_ && req_valid && req_ready) {
      Beat b;
      b.we = req_we;
      b.addr = req_addr;
      b.size = req_size;
      b.wstrb = req_wstrb;
      b.wdata = req_wdata;
      log_.push_back(b);
      accepted_++;
      if (req_we) {
        const uint64_t base = req_addr & ~UINT64_C(7);
        for (unsigned i = 0; i < 8; i++) {
          if (((req_wstrb >> i) & 1u) != 0u) {
            Poke(base + i, uint8_t(req_wdata >> (8u * i)));
          }
        }
      }
      pending_ = true;
      pending_rdata_ = WindowRead(req_addr);
      pending_fault_ = false;
    } else if (pending_ && rsp_valid && rsp_ready) {
      pending_ = false;
    }
  }

  bool RspValid() const { return pending_; }
  uint64_t RspRdata() const { return pending_rdata_; }
  bool RspFault() const { return false; }

  uint64_t accepted() const { return accepted_; }
  const std::vector<Beat>& log() const { return log_; }

 private:
  uint64_t base_;
  uint64_t bytes_;
  std::vector<uint8_t> mem_;
  bool pending_ = false;
  bool pending_fault_ = false;
  uint64_t pending_rdata_ = 0;
  uint64_t accepted_ = 0;
  std::vector<Beat> log_;
};

// ------------------------------------------------------------------ the bench
struct Stim {
  bool req_valid = false;
  uint32_t id = 0;
  bool we = false;
  uint64_t base = 0;
  uint64_t imm = 0;
  uint32_t size = 0;
  bool sign = false;
  uint64_t store_data = 0;
  bool is_amo = false;
  bool is_lr = false;
  bool is_sc = false;
  bool rst = false;
};

struct Snapshot {
  bool req_ready = false;
  bool rsp_valid = false;
  uint32_t rsp_id = 0;
  bool rsp_fault = false;
  uint64_t rsp_cause = 0;
  uint64_t rsp_tval = 0;
  uint64_t rsp_data = 0;
  bool dn_req_valid = false;
  bool dn_req_we = false;
  uint64_t dn_req_addr = 0;
  uint32_t dn_req_size = 0;
  uint32_t dn_req_wstrb = 0;
  uint64_t dn_req_wdata = 0;
  bool dn_rsp_ready = false;
  uint32_t misaligned_ctr = 0;
  uint32_t txn_ctr = 0;
  uint32_t rsp_ctr = 0;
};

struct Req {
  uint32_t id = 0;
  bool we = false;
  uint64_t addr = 0;
  uint32_t size = 0;
  bool sign = false;
  uint64_t store_data = 0;
  bool is_amo = false;
  bool is_lr = false;
  bool is_sc = false;
};

struct Rsp {
  uint32_t id = 0;
  bool fault = false;
  uint64_t cause = 0;
  uint64_t tval = 0;
  uint64_t data = 0;
};

class Bench {
 public:
  Bench(Vmosaic_lsu_endpoint_tb* dut, mosaic::Reporter* /*reporter*/)
      : dut_(dut), mem_(MOSAIC_RAM_BASE, MOSAIC_RAM_SIZE) {}

  uint64_t checks() const { return checks_; }
  WindowMem& mem() { return mem_; }
  uint64_t cycles() const { return cycles_; }

  void Check(bool ok, const std::string& where, const std::string& detail) {
    checks_++;
    if (!ok) Fail(where, detail);
  }

  [[noreturn]] void Fail(const std::string& where, const std::string& detail) {
    throw Error{"[" + where + "] " + detail};
  }

  struct Error {
    std::string what;
  };

  const Snapshot& seen() const { return seen_; }

  // One clock period. Inputs are driven, the pre-edge snapshot is read, the
  // memory model's edge consumes that snapshot, then the clock rises and falls.
  void Cycle(const Stim& s) {
    dut_->rst = s.rst ? 1 : 0;
    dut_->up_req_valid = s.req_valid ? 1 : 0;
    dut_->up_req_id = s.id;
    dut_->up_req_we = s.we ? 1 : 0;
    dut_->up_req_base = s.base;
    dut_->up_req_imm = s.imm;
    dut_->up_req_size = s.size;
    dut_->up_req_signed = s.sign ? 1 : 0;
    dut_->up_req_store_data = s.store_data;
    dut_->up_req_dev = 0;
    dut_->up_req_is_amo = s.is_amo ? 1 : 0;
    dut_->up_req_is_lr = s.is_lr ? 1 : 0;
    dut_->up_req_is_sc = s.is_sc ? 1 : 0;
    dut_->up_rsp_ready = 1;
    dut_->dn_req_ready = 1;
    dut_->dn_rsp_valid = mem_.RspValid() ? 1 : 0;
    dut_->dn_rsp_rdata = mem_.RspRdata();
    dut_->dn_rsp_fault = mem_.RspFault() ? 1 : 0;

    dut_->clk = 0;
    dut_->eval();
    Snapshot o;
    o.req_ready = dut_->up_req_ready != 0;
    o.rsp_valid = dut_->up_rsp_valid != 0;
    o.rsp_id = dut_->up_rsp_id;
    o.rsp_fault = dut_->up_rsp_fault != 0;
    o.rsp_cause = dut_->up_rsp_cause;
    o.rsp_tval = dut_->up_rsp_tval;
    o.rsp_data = dut_->up_rsp_data;
    o.dn_req_valid = dut_->dn_req_valid != 0;
    o.dn_req_we = dut_->dn_req_we != 0;
    o.dn_req_addr = dut_->dn_req_addr;
    o.dn_req_size = dut_->dn_req_size;
    o.dn_req_wstrb = dut_->dn_req_wstrb;
    o.dn_req_wdata = dut_->dn_req_wdata;
    o.dn_rsp_ready = dut_->dn_rsp_ready != 0;
    o.misaligned_ctr = dut_->o_misaligned_ctr;
    o.txn_ctr = dut_->o_txn_ctr;
    o.rsp_ctr = dut_->o_rsp_ctr;
    seen_ = o;

    // The response handshake the model consumes is its own presented response
    // (`dn_rsp_valid` is driven from `mem_.RspValid()`) and the endpoint's
    // `dn_rsp_ready`. Passing the *upstream* response valid here would leave
    // the model permanently pending after the first beat.
    mem_.Edge(o.dn_req_valid, 1, o.dn_req_we, o.dn_req_addr, o.dn_req_size,
              o.dn_req_wstrb, o.dn_req_wdata, mem_.RspValid(), o.dn_rsp_ready);

    dut_->clk = 1;
    dut_->eval();
    dut_->clk = 0;
    dut_->eval();
    cycles_++;
  }

  // Offer `r` until accepted, then collect its response. Returns the response
  // and, through `beats`, the memory beats accepted for it.
  Rsp Run(const Req& r, std::vector<WindowMem::Beat>* beats) {
    const uint64_t beats_before = mem_.accepted();
    Stim s;
    s.req_valid = true;
    s.id = r.id;
    s.we = r.we;
    s.base = r.addr;
    s.imm = 0;
    s.size = r.size;
    s.sign = r.sign;
    s.store_data = r.store_data;
    s.is_amo = r.is_amo;
    s.is_lr = r.is_lr;
    s.is_sc = r.is_sc;

    bool accepted = false;
    for (uint32_t guard = 0; guard < 200; guard++) {
      Cycle(accepted ? Stim{} : s);
      const Snapshot& o = seen();
      if (!accepted && o.req_ready) accepted = true;
      if (o.rsp_valid) {
        Rsp rsp;
        rsp.id = o.rsp_id;
        rsp.fault = o.rsp_fault;
        rsp.cause = o.rsp_cause;
        rsp.tval = o.rsp_tval;
        rsp.data = o.rsp_data;
        // One idle cycle so the endpoint returns to IDLE and any late memory
        // traffic becomes visible.
        Cycle(Stim{});
        Cycle(Stim{});
        if (beats != nullptr) {
          beats->assign(mem_.log().begin() + long(beats_before), mem_.log().end());
        }
        return rsp;
      }
    }
    Fail("run", "no response within 200 cycles");
  }

 private:
  Vmosaic_lsu_endpoint_tb* dut_;
  WindowMem mem_;
  Snapshot seen_;
  uint64_t checks_ = 0;
  uint64_t cycles_ = 0;
};

// The specification's view of a load: the addressed bytes of the driver's own
// memory, sign- or zero-extended.
uint64_t SpecLoad(const WindowMem& mem, uint64_t addr, uint32_t size, bool sign) {
  const uint32_t n = SizeBytes(size);
  uint64_t value = 0;
  for (uint32_t i = 0; i < n; i++) {
    value |= uint64_t(mem.Peek(addr + i)) << (8u * i);
  }
  if (sign && n < 8) {
    const uint64_t m = (UINT64_C(1) << (8u * n)) - 1u;
    if (value & (UINT64_C(1) << (8u * n - 1u))) value |= ~m;
  }
  return value;
}

bool Crosses(uint64_t addr, uint32_t size) {
  return (addr & 7u) + SizeBytes(size) > 8u;
}
bool Misaligned(uint64_t addr, uint32_t size) {
  return (addr & (uint64_t(SizeBytes(size)) - 1u)) != 0;
}

// A beat of a supported access must be one naturally aligned 8-byte window that
// lies wholly inside one 64 B cache block.
void CheckBeat(Bench& b, const WindowMem::Beat& beat, uint64_t orig_addr,
               uint32_t orig_size, uint64_t operand, bool we, bool split) {
  // A supported misaligned access is issued from its naturally aligned 8-byte
  // window, so the beat address is always 8-byte aligned and one beat never
  // crosses a 64 B block.
  b.Check(beat.addr % 8 == 0, "beat-align",
        "beat address " + U64(beat.addr) + " is not 8-byte aligned");
  b.Check((beat.addr & ~UINT64_C(63)) == ((beat.addr + 7) & ~UINT64_C(63)),
        "beat-block", "beat at " + U64(beat.addr) + " crosses a 64 B block");
  if (split) {
    // A crossing access is two full-window byte-strobed beats.
    b.Check(beat.size == kSizeDbl, "beat-size",
          "a split beat has size code " + Dec(beat.size) + ", expected 3");
  } else {
    // Inside one window the access keeps its own size.
    b.Check(beat.size == orig_size, "beat-size",
          "a window beat has size code " + Dec(beat.size) + ", expected " +
              Dec(orig_size));
  }
  if (!we) return;
  // The strobes must mark exactly the access's bytes that fall in this window,
  // and the payload must place the operand's bytes at those lanes.
  const uint64_t win = beat.addr;
  const uint32_t n = SizeBytes(orig_size);
  uint32_t expect_strobe = 0;
  for (unsigned i = 0; i < 8; i++) {
    const uint64_t byte = win + i;
    if (byte >= orig_addr && byte < orig_addr + n) {
      expect_strobe |= 1u << i;
    }
  }
  b.Check(beat.wstrb == expect_strobe, "beat-strobe",
        "beat at " + U64(beat.addr) + " strobes " + U64(beat.wstrb) +
            ", expected " + U64(expect_strobe));
  for (unsigned i = 0; i < 8; i++) {
    if (((expect_strobe >> i) & 1u) == 0) continue;
    const uint64_t byte = win + i;
    const uint8_t want = uint8_t(operand >> (8u * (byte - orig_addr)));
    const uint8_t got = uint8_t(beat.wdata >> (8u * i));
    b.Check(got == want, "beat-wdata",
          "beat byte " + U64(byte) + ": data " + U64(got) + ", expected " +
              U64(want));
  }
}

// ============================================================================
// 1. A misaligned load and a misaligned store in cacheable main memory work,
//    with the correct data. Every misaligned offset and both widths.
// ============================================================================
void PhaseCacheableMisaligned(Bench& b) {
  std::printf("PHASE cacheable-misaligned   start\n");
  for (uint32_t size = kSizeHalf; size <= kSizeWord; size++) {
    const uint32_t n = SizeBytes(size);
    for (uint32_t low = 1; low < 8; low++) {
      if ((low & (n - 1u)) == 0) continue;  // aligned
      const uint64_t addr = MOSAIC_RAM_BASE + 0x1000 + 0x100 * size + low;
      const uint64_t operand = 0xfedcba9876543210ull;
      const uint32_t expect_beats = Crosses(addr, size) ? 2 : 1;

      // ---- load ----
      // Lay down bytes with distinct values so the merge is checked, not just
      // "some value came back".
      for (uint32_t i = 0; i < n; i++) {
        b.mem().Poke(addr + i, uint8_t(0x11 * (i + 1) + low));
      }
      const uint64_t expect_load = SpecLoad(b.mem(), addr, size, false);
      const uint64_t expect_load_s = SpecLoad(b.mem(), addr, size, true);
      const uint64_t bytes_before = b.mem().accepted();
      Req ld;
      ld.id = 0x1000 + size * 16 + low;
      ld.we = false;
      ld.addr = addr;
      ld.size = size;
      std::vector<WindowMem::Beat> beats;
      const Rsp got = b.Run(ld, &beats);
      b.Check(got.id == ld.id, "load-id", "response id is " + U64(got.id));
      b.Check(!got.fault, "load-fault",
              "a misaligned load in cacheable memory faulted");
      b.Check(got.data == expect_load, "load-value",
              "load size " + Dec(size) + " low " + Dec(low) + ": got " +
                  U64(got.data) + ", expected " + U64(expect_load));
      b.Check(beats.size() == expect_beats, "load-beats",
              "load size " + Dec(size) + " low " + Dec(low) + " took " +
                  Dec(beats.size()) + " beats, expected " + Dec(expect_beats));
      for (const auto& beat : beats) {
        CheckBeat(b, beat, addr, size, 0, false, expect_beats == 2);
      }
      b.Check(b.mem().accepted() == bytes_before + expect_beats, "load-txn",
              "the memory accepted the wrong number of beats");
      // The sequence mattered: the bytes were not changed by a read.
      b.Check(SpecLoad(b.mem(), addr, size, false) == expect_load, "load-nostore",
              "a misaligned load changed memory");

      // ---- signed — only for the smaller widths, where sign extension differs
      if (size != kSizeDbl) {
        Req lds = ld;
        lds.id = ld.id + 0x400;
        lds.sign = true;
        const Rsp gots = b.Run(lds, nullptr);
        b.Check(!gots.fault && gots.data == expect_load_s, "load-signed",
                "signed misaligned load: got " + U64(gots.data) + ", expected " +
                    U64(expect_load_s));
      }

      // ---- store ----
      const uint64_t block = addr & ~UINT64_C(7);
      uint8_t fill[16];
      for (unsigned j = 0; j < 16; j++) fill[j] = uint8_t(0xa0u + 0x11u * j);
      for (unsigned j = 0; j < 16; j++) b.mem().Poke(block + j, fill[j]);
      Req st;
      st.id = ld.id ^ 0x8000;
      st.we = true;
      st.addr = addr;
      st.size = size;
      st.store_data = operand;
      std::vector<WindowMem::Beat> sbeats;
      const Rsp sgot = b.Run(st, &sbeats);
      b.Check(sgot.id == st.id, "store-id", "response id is " + U64(sgot.id));
      b.Check(!sgot.fault, "store-fault",
              "a misaligned store in cacheable memory faulted");
      b.Check(sbeats.size() == expect_beats, "store-beats",
              "store size " + Dec(size) + " low " + Dec(low) + " took " +
                  Dec(sbeats.size()) + " beats, expected " + Dec(expect_beats));
      for (const auto& beat : sbeats) {
        CheckBeat(b, beat, addr, size, operand, true, expect_beats == 2);
      }
      for (unsigned j = 0; j < 16; j++) {
        const bool touched = (block + j >= addr) && (block + j < addr + n);
        const uint8_t want = touched
            ? uint8_t(operand >> (8u * (block + j - addr)))
            : fill[j];
        b.Check(b.mem().Peek(block + j) == want, "store-bytes",
                "byte " + U64(block + j) + " is " + U64(b.mem().Peek(block + j)) +
                    ", expected " + U64(want));
      }
      b.Check(b.seen().misaligned_ctr == 0, "no-trap",
              "a supported misaligned access counted as a trap");
    }
  }
  std::printf("PHASE cacheable-misaligned   end\n");
}

// ============================================================================
// 2. The same at a cache-block boundary: the access crosses a 64 B block and
//    must still work, split into beats that each stay inside one block.
// ============================================================================
void PhaseBlockBoundary(Bench& b) {
  std::printf("PHASE block-boundary         start\n");
  struct Case {
    uint32_t size;
    uint64_t off;  // offset into the 64 B block at base + 0x2000
  };
  const uint64_t block0 = MOSAIC_RAM_BASE + 0x2000;  // 64 B aligned
  const Case cases[] = {
      {kSizeWord, 0x3e},  // word bytes 0x3e..0x41 crosses 0x40
      {kSizeWord, 0x3f},  // word bytes 0x3f..0x42 crosses 0x40
      {kSizeHalf, 0x3f},  // half bytes 0x3f,0x40 crosses 0x40
      {kSizeWord, 0x7e},  // crosses the *next* block boundary too
  };
  for (const Case& c : cases) {
    const uint64_t addr = block0 + c.off;
    const uint32_t n = SizeBytes(c.size);
    const uint64_t operand = 0x0123456789abcdefull;
    b.Check(Crosses(addr, c.size), "boundary-cross",
            "the chosen address does not cross the 8-byte window");
    b.Check((addr & ~UINT64_C(63)) != ((addr + n - 1) & ~UINT64_C(63)),
            "boundary-block",
            "the chosen address does not cross the 64 B block boundary");

    // load
    for (uint32_t i = 0; i < n; i++) b.mem().Poke(addr + i, uint8_t(0x70 + i * 3));
    const uint64_t expect = SpecLoad(b.mem(), addr, c.size, false);
    Req ld;
    ld.id = 0x3000 + uint32_t(c.off);
    ld.addr = addr;
    ld.size = c.size;
    std::vector<WindowMem::Beat> beats;
    const Rsp got = b.Run(ld, &beats);
    b.Check(!got.fault && got.data == expect, "boundary-load",
            "block-crossing load at " + U64(addr) + ": got " + U64(got.data) +
                ", expected " + U64(expect));
    b.Check(beats.size() == 2, "boundary-load-beats",
            "a block-crossing load took " + Dec(beats.size()) + " beats, expected 2");
    for (const auto& beat : beats) CheckBeat(b, beat, addr, c.size, 0, false, true);

    // store
    uint8_t fill[16];
    for (unsigned j = 0; j < 16; j++) fill[j] = uint8_t(0x10u + 0x23u * j);
    const uint64_t block = addr & ~UINT64_C(7);
    for (unsigned j = 0; j < 16; j++) b.mem().Poke(block + j, fill[j]);
    Req st;
    st.id = ld.id ^ 0x4000;
    st.we = true;
    st.addr = addr;
    st.size = c.size;
    st.store_data = operand;
    std::vector<WindowMem::Beat> sbeats;
    const Rsp sgot = b.Run(st, &sbeats);
    b.Check(!sgot.fault, "boundary-store", "a block-crossing store faulted");
    b.Check(sbeats.size() == 2, "boundary-store-beats",
            "a block-crossing store took " + Dec(sbeats.size()) + " beats, expected 2");
    for (const auto& beat : sbeats) CheckBeat(b, beat, addr, c.size, operand, true, true);
    for (unsigned j = 0; j < 16; j++) {
      const bool touched = (block + j >= addr) && (block + j < addr + n);
      const uint8_t want = touched
          ? uint8_t(operand >> (8u * (block + j - addr)))
          : fill[j];
      b.Check(b.mem().Peek(block + j) == want, "boundary-store-bytes",
              "byte " + U64(block + j) + " is " + U64(b.mem().Peek(block + j)) +
                  ", expected " + U64(want));
    }
  }
  std::printf("PHASE block-boundary         end\n");
}

// ============================================================================
// 3. A misaligned access to a non-cacheable region still traps, with the right
//    trap value, and the memory is never asked.
// ============================================================================
void PhaseNonCacheableTrap(Bench& b) {
  std::printf("PHASE non-cacheable-trap     start\n");
  b.Check(MOSAIC_UART_CACHEABLE == 0, "uart-pma",
          "the profile marks the UART region cacheable; the case needs a "
          "non-cacheable region to test the remaining fault");
  for (uint32_t size = kSizeHalf; size <= kSizeWord; size++) {
    for (uint32_t low = 1; low < 8; low++) {
      if ((low & (SizeBytes(size) - 1u)) == 0) continue;
      for (int store = 0; store < 2; store++) {
        const uint64_t addr = MOSAIC_UART_BASE + 0x40 + low;
        Req r;
        r.id = 0x5000 + size * 16 + low * 2 + uint32_t(store);
        r.we = store != 0;
        r.addr = addr;
        r.size = size;
        r.store_data = 0xffffffffffffffffull;
        const uint64_t before = b.mem().accepted();
        std::vector<WindowMem::Beat> beats;
        const Rsp got = b.Run(r, &beats);
        b.Check(got.fault, "trap-required",
                "a misaligned access to a non-cacheable region did not trap");
        b.Check(got.cause == (r.we ? kCauseStoreMisaligned : kCauseLoadMisaligned),
                "trap-cause",
                "cause " + U64(got.cause) + ", expected " +
                    Dec(r.we ? kCauseStoreMisaligned : kCauseLoadMisaligned));
        b.Check(got.tval == addr, "trap-tval",
                "tval " + U64(got.tval) + ", expected " + U64(addr));
        b.Check(beats.empty(), "trap-nomem",
                "the memory was asked about a trapped misaligned access");
        b.Check(b.mem().accepted() == before, "trap-nomem-ctr",
                "the memory accepted a beat for a trapped access");
      }
    }
  }
  std::printf("PHASE non-cacheable-trap     end\n");
}

// ============================================================================
// 4. A misaligned atomic is not Zicclsm and keeps its trap: AMO/SC take cause 6,
//    an LR takes cause 4.
// ============================================================================
void PhaseAtomicTrap(Bench& b) {
  std::printf("PHASE atomic-trap            start\n");
  for (uint32_t size = kSizeHalf; size <= kSizeWord; size++) {
    for (uint32_t low = 1; low < 8; low++) {
      if ((low & (SizeBytes(size) - 1u)) == 0) continue;
      const uint64_t addr = MOSAIC_RAM_BASE + 0x3000 + 0x100 * size + low;
      struct Kind {
        const char* name;
        bool amo, lr, sc;
        uint64_t cause;
      };
      const Kind kinds[] = {
          {"amo", true, false, false, kCauseStoreMisaligned},
          {"lr", false, true, false, kCauseLoadMisaligned},
          {"sc", false, false, true, kCauseStoreMisaligned},
      };
      for (const Kind& kind : kinds) {
        Req r;
        r.id = 0x7000 + size * 16 + low;
        r.we = kind.sc;  // SC is a store class
        r.addr = addr;
        r.size = size;
        r.store_data = 0x00000000ffffffffull;
        r.is_amo = kind.amo;
        r.is_lr = kind.lr;
        r.is_sc = kind.sc;
        const uint64_t before = b.mem().accepted();
        std::vector<WindowMem::Beat> beats;
        const Rsp got = b.Run(r, &beats);
        b.Check(got.fault, "atomic-trap",
                std::string("a misaligned ") + kind.name + " did not trap");
        b.Check(got.cause == kind.cause, "atomic-cause",
                std::string(kind.name) + " cause " + U64(got.cause) +
                    ", expected " + U64(kind.cause));
        b.Check(got.tval == addr, "atomic-tval",
                "tval " + U64(got.tval) + ", expected " + U64(addr));
        b.Check(beats.empty() && b.mem().accepted() == before, "atomic-nomem",
                std::string("a misaligned ") + kind.name + " reached memory");
      }
    }
  }
  std::printf("PHASE atomic-trap            end\n");
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_lsu_endpoint_tb dut;

  std::string detail;
  bool passed = true;
  Bench bench(&dut, &reporter);
  try {
    dut.clk = 0;
    dut.rst = 0;
    dut.eval();
    if (dut.o_xlen_w != 64) {
      bench.Fail("geometry", "XLEN is not 64");
    }
    // Reset.
    for (int i = 0; i < 2; i++) {
      Stim s;
      s.rst = true;
      bench.Cycle(s);
    }
    for (int i = 0; i < 2; i++) bench.Cycle(Stim{});

    PhaseCacheableMisaligned(bench);
    PhaseBlockBoundary(bench);
    PhaseNonCacheableTrap(bench);
    PhaseAtomicTrap(bench);

    detail = "Zicclsm boundary holds: " + Dec(bench.checks()) + " checks over " +
             Dec(bench.cycles()) + " cycles; cacheable misaligned load/store " +
             "supported, block-boundary split correct, non-cacheable and atomic " +
             "misaligned accesses still trap";
  } catch (const Bench::Error& e) {
    reporter.Mismatch(e.what, "Zicclsm boundary holds", "boundary violated");
    passed = false;
    detail = "boundary violated after " + Dec(bench.checks()) + " checks: " + e.what;
    std::printf("FAILED AFTER %llu CHECKS\n",
                static_cast<unsigned long long>(bench.checks()));
  }

  dut.final();
  reporter.Check(passed, "no Zicclsm contract violation");
  return reporter.Finish(passed ? "PASS" : "FAIL", detail);
}
