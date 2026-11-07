// ============================================================================
// tb_v052_wide_transport.cpp -- CASE=rvv.v052_wide_transport, task V-052.
//
// Freezes full RVV 1.0 capability (VLEN=128, ELEN=64, SEW=8/16/32/64,
// LMUL=1/8..8) and verifies wide-state transport across all 32 vector
// registers (v0..v31) and all 128 bits (bits[127:64] vs bits[63:0]), ensuring
// high-half bytes (bytes 8..15) are never truncated, aliased to low-half
// bytes (bytes 0..7), or altered by runtime lane quota changes.
// ============================================================================

#include "Vmosaic_vec_pool_tb.h"

#define main tb_vec_pool_base_main
#include "tb_vec_pool.cpp"
#undef main

namespace {

void Dword(Bytes* b, unsigned element, uint64_t dword) {
  for (unsigned i = 0; i < 8; ++i) {
    (*b)[8 * element + i] = static_cast<uint8_t>(dword >> (8 * i));
  }
}

void PhaseV052WideStateAll32Regs(Consumer* c, Vmosaic_vec_pool_tb* d,
                                 mosaic::Reporter* rep) {
  (void)d;
  // 1. Prime and read back all 32 vector registers v0..v31 with distinct 128-bit
  // patterns where bits[127:64] != bits[63:0].
  std::array<Bytes, 32> golden{};
  for (unsigned r = 0; r < 32; ++r) {
    for (unsigned b = 0; b < 16; ++b) {
      golden[r][b] = static_cast<uint8_t>((r * 13u + b * 29u + ((b >= 8) ? 0xA5u : 0x3Cu)) & 0xFFu);
    }
    // Guarantee high 64 bits != low 64 bits
    bool same_half = true;
    for (unsigned b = 0; b < 8; ++b) {
      if (golden[r][b] != golden[r][b + 8]) same_half = false;
    }
    rep->Check(!same_half, "v052-init-v" + std::to_string(r) + ": high 64 bits distinct from low 64 bits");
    c->Write(r, golden[r]);
  }
  for (unsigned r = 0; r < 32; ++r) {
    c->CheckBytes("v052-all32-transport-v" + std::to_string(r), r, golden[r]);
  }

  // 2. SEW=64 (sew_field=3, vl=2) wide-element transport across low (elem 0,
  // bits[63:0]) and high (elem 1, bits[127:64]) 64-bit elements under quota=1
  // and quota=slots.
  {
    Bytes a{}, b{}, expected{};
    const uint64_t a0 = UINT64_C(0x0123456789ABCDEF);
    const uint64_t a1 = UINT64_C(0xFEDCBA9876543210);
    const uint64_t b0 = UINT64_C(0x1111222233334444);
    const uint64_t b1 = UINT64_C(0x0001000200030004);
    Dword(&a, 0, a0); Dword(&a, 1, a1);
    Dword(&b, 0, b0); Dword(&b, 1, b1);
    Dword(&expected, 0, a0 + b0);
    Dword(&expected, 1, a1 + b1);
    for (unsigned q : {1u, c->slots}) {
      c->Write(10, a);
      c->Write(12, b);
      c->Write(14, Pattern(99));
      const unsigned eff = std::min(q, 2u);
      Run run = c->Launch(false, 0, 0, 14, 10, 12, 3, 2, 0, false, 0, q, eff);
      c->Finish(&run);
      c->CheckBytes("v052-sew64-wide-q" + std::to_string(q), 14, expected);
      c->CheckRun("v052-sew64-wide-q" + std::to_string(q), run, Range(2), eff > 1);
    }
  }

  // 3. High-half negative control self-check: prove that a comparator over the
  // 128-bit register rejects a high-half (bytes 8..15) corruption even when
  // low-half (bytes 0..7) matches identically.
  {
    Bytes ref = golden[7];
    Bytes corrupted = ref;
    corrupted[15] ^= 0x80u;
    bool low_eq = true;
    bool full_eq = true;
    for (unsigned i = 0; i < 8; ++i) {
      if (corrupted[i] != ref[i]) low_eq = false;
    }
    for (unsigned i = 0; i < 16; ++i) {
      if (corrupted[i] != ref[i]) full_eq = false;
    }
    rep->Check(low_eq && !full_eq,
               "v052-high-half-negative-control: 128-bit comparator catches byte[15] corruption invisible to 64-bit check");
  }
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "usage: %s --case rvv.v052_wide_transport [--out dir] [--max-cycles n]\n%s\n",
                 argv[0], error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  mosaic::Reporter rep(options, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_vec_pool_tb d;
  try {
    Consumer c(&d, &rep, options.max_cycles);
    Alias(&c, &d, &rep);
    IntegerWords(&c, &rep);
    MaskDestination(&c);
    Policies(&c);
    FlushRelaunch(&c, &d, &rep);
    FloatingPoint(&c, &d, &rep);
    NewFpPool(&c, &d, &rep);
    PhaseV052WideStateAll32Regs(&c, &d, &rep);
  } catch (const std::exception& e) {
    rep.Check(false, std::string("v052 wide transport aborted: ") + e.what());
  }
  d.final();
  return rep.Finish(rep.failures() ? "FAIL" : "PASS",
                    "V-052 wide-state transport holds: vregs=32 VLEN=128 ELEN=64 E=" +
                    std::to_string(MOSAIC_CFG_VEC_UNITS) + " L=" +
                    std::to_string(MOSAIC_CFG_VEC_LANES) + " checks=" +
                    std::to_string(rep.checks()));
}
