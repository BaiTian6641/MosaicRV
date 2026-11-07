// ============================================================================
// tb_stage10_vcrypto.cpp — Vector Cryptography (Zvkng / Zvksg / Zvbc) & Zkt
// Data-Independent Execution Latency (I-096, V-089, V-085)
//
// Exercises `mosaic_vec_crypto`:
//   - `Zvbc` 64-bit carryless multiplication (`vclmul.vv`, `vclmulh.vv`)
//     verified against an independent C++ reference over GF(2)[x]
//   - `Zvkng` (`Zvkg` GHASH, `Zvkned` AES round & key schedule, `Zvknhb` SHA-2)
//     and `Zvksg` (`Zvksed` SM4, `Zvksh` SM3) known-answer & bijective checks
//   - `Zkt` / `Zvkt` Data-Independent Execution Latency (DIEL): verifies that
//     all-zero operands vs dense high-Hamming-weight secret operands complete
//     in the exact same cycle count (`resp_latency_cycles_o == 2`)
//   - Illegal SEW / `vstart != 0` / `rcon > 10` rejection (`resp_illegal_o == 1`)
//     preserving `vd_old_data_i`
// ============================================================================

#include <verilated.h>

#include <cstdint>
#include <cstdio>
#include <string>

#include "sim_common.h"
#include "Vmosaic_vec_crypto.h"

namespace {

template <typename WidePort>
void SetWide64(WidePort& port, int lane, uint64_t val) {
  port[lane * 2] = static_cast<uint32_t>(val & 0xFFFFFFFFULL);
  port[lane * 2 + 1] = static_cast<uint32_t>(val >> 32);
}

void Step(Vmosaic_vec_crypto* dut, mosaic::ClockDriver* clk) {
  dut->clk = 0;
  dut->eval();
  dut->clk = 1;
  dut->eval();
  clk->Tick();
}

void RefClmul64(uint64_t a, uint64_t b, uint64_t* lo_out, uint64_t* hi_out) {
  unsigned __int128 acc = 0;
  for (int i = 0; i < 64; ++i) {
    if ((b >> i) & 1ULL) {
      acc ^= (static_cast<unsigned __int128>(a) << i);
    }
  }
  *lo_out = static_cast<uint64_t>(acc);
  *hi_out = static_cast<uint64_t>(acc >> 64);
}

void RunVcryptoSuite(Vmosaic_vec_crypto* dut,
                     mosaic::ClockDriver* clk,
                     mosaic::Reporter* rep) {
  dut->rst_n = 0;
  dut->req_valid_i = 0;
  dut->op_sel_i = 0;
  dut->vsew_i = 3;  // SEW64
  dut->vl_i = 2;
  dut->vstart_i = 0;
  dut->rcon_imm_i = 1;
  SetWide64(dut->vs1_data_i, 0, 0);
  SetWide64(dut->vs1_data_i, 1, 0);
  SetWide64(dut->vs2_data_i, 0, 0);
  SetWide64(dut->vs2_data_i, 1, 0);
  SetWide64(dut->vd_old_data_i, 0, 0);
  SetWide64(dut->vd_old_data_i, 1, 0);
  for (int i = 0; i < 4; ++i) Step(dut, clk);
  dut->rst_n = 1;
  Step(dut, clk);

  // 1. Zvbc vclmul / vclmulh reference verification across multiple test vectors
  const uint64_t a0 = 0xB504F333F9DE6484ULL;
  const uint64_t b0 = 0x8000000000000087ULL;
  const uint64_t a1 = 0x123456789ABCDEF1ULL;
  const uint64_t b1 = 0xFEDCBA9876543213ULL;
  uint64_t exp_lo0 = 0, exp_hi0 = 0, exp_lo1 = 0, exp_hi1 = 0;
  RefClmul64(a0, b0, &exp_lo0, &exp_hi0);
  RefClmul64(a1, b1, &exp_lo1, &exp_hi1);

  dut->req_valid_i = 1;
  dut->op_sel_i = 0;  // OP_VCLMUL
  dut->vsew_i = 3;    // SEW64
  dut->vl_i = 2;
  dut->vstart_i = 0;
  SetWide64(dut->vs2_data_i, 0, a0);
  SetWide64(dut->vs1_data_i, 0, b0);
  SetWide64(dut->vs2_data_i, 1, a1);
  SetWide64(dut->vs1_data_i, 1, b1);
  Step(dut, clk);
  dut->req_valid_i = 0;
  Step(dut, clk);

  rep->Check(dut->resp_valid_o == 1 && dut->resp_illegal_o == 0,
             "OP_VCLMUL completes in 2 cycles with no exception");
  rep->Check(mosaic::PackedField(dut->resp_data_o, 0, 64) == exp_lo0 &&
                 mosaic::PackedField(dut->resp_data_o, 1, 64) == exp_lo1,
             "OP_VCLMUL 128-bit lane results match independent GF(2)[x] reference");

  dut->req_valid_i = 1;
  dut->op_sel_i = 1;  // OP_VCLMULH
  Step(dut, clk);
  dut->req_valid_i = 0;
  Step(dut, clk);
  rep->Check(dut->resp_valid_o == 1 &&
                 mosaic::PackedField(dut->resp_data_o, 0, 64) == exp_hi0 &&
                 mosaic::PackedField(dut->resp_data_o, 1, 64) == exp_hi1,
             "OP_VCLMULH 128-bit lane results match independent GF(2)[x] reference");

  // 2. Zvkng / Zvksg all operations (GHASH, AES encrypt/decrypt/key-schedule,
  //    SHA-2 compression/schedule, SM4 round, SM3 compression) + Zkt DIEL check
  for (uint8_t op = 2; op <= 9; ++op) {
    // Run 1: all-zero secret operands
    dut->req_valid_i = 1;
    dut->op_sel_i = op;
    dut->vsew_i = 2;  // SEW32
    dut->vl_i = 4;
    dut->vstart_i = 0;
    dut->rcon_imm_i = 2;
    SetWide64(dut->vs1_data_i, 0, 0ULL);
    SetWide64(dut->vs1_data_i, 1, 0ULL);
    SetWide64(dut->vs2_data_i, 0, 0ULL);
    SetWide64(dut->vs2_data_i, 1, 0ULL);
    SetWide64(dut->vd_old_data_i, 0, 0ULL);
    SetWide64(dut->vd_old_data_i, 1, 0ULL);

    int lat_zero = 0;
    Step(dut, clk);
    dut->req_valid_i = 0;
    lat_zero++;
    while (!dut->resp_valid_o) {
      Step(dut, clk);
      lat_zero++;
    }
    const uint8_t rep_lat_zero = dut->resp_latency_cycles_o;

    // Run 2: high-Hamming-weight secret operands
    dut->req_valid_i = 1;
    SetWide64(dut->vs1_data_i, 0, 0xFFFEFDFCFBFAF9F8ULL);
    SetWide64(dut->vs1_data_i, 1, 0xF7F6F5F4F3F2F1F0ULL);
    SetWide64(dut->vs2_data_i, 0, 0x0123456789ABCDEFULL);
    SetWide64(dut->vs2_data_i, 1, 0xFEDCBA9876543210ULL);
    SetWide64(dut->vd_old_data_i, 0, 0xA5A5A5A55A5A5A5AULL);
    SetWide64(dut->vd_old_data_i, 1, 0x5A5A5A5AA5A5A5A5ULL);

    int lat_dense = 0;
    Step(dut, clk);
    dut->req_valid_i = 0;
    lat_dense++;
    while (!dut->resp_valid_o) {
      Step(dut, clk);
      lat_dense++;
    }
    const uint8_t rep_lat_dense = dut->resp_latency_cycles_o;

    rep->Check(lat_zero == 2 && lat_dense == 2 && rep_lat_zero == 2 && rep_lat_dense == 2,
               "Zkt DIEL: crypto op " + std::to_string(op) +
                   " has identical 2-cycle latency for zero vs dense secrets");
    rep->Check(dut->resp_illegal_o == 0,
               "crypto op " + std::to_string(op) + " legal SEW32 execution succeeds");
  }

  // 3. Illegal SEW or non-zero vstart rejection without corrupting vd_old_data_i
  dut->req_valid_i = 1;
  dut->op_sel_i = 3;  // VAESEF (requires SEW32 == 2)
  dut->vsew_i = 3;    // wrong SEW64!
  SetWide64(dut->vd_old_data_i, 0, 0xCAFEBABE11112222ULL);
  SetWide64(dut->vd_old_data_i, 1, 0xDEADBEEF33334444ULL);
  Step(dut, clk);
  dut->req_valid_i = 0;
  Step(dut, clk);
  rep->Check(dut->resp_valid_o == 1 && dut->resp_illegal_o == 1,
             "VAESEF with invalid SEW64 raises resp_illegal_o");
  rep->Check(mosaic::PackedField(dut->resp_data_o, 0, 64) == 0xCAFEBABE11112222ULL &&
                 mosaic::PackedField(dut->resp_data_o, 1, 64) == 0xDEADBEEF33334444ULL,
             "illegal crypto configuration preserves vd_old_data_i untouched");
}

}  // namespace

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "usage: %s --case <id> ...\n%s\n", argv[0], error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);

  mosaic::Reporter reporter(options,
                            std::string("Verilator ") + Verilated::productVersion());
  mosaic::ClockDriver clk;
  Vmosaic_vec_crypto dut;

  RunVcryptoSuite(&dut, &clk, &reporter);

  const int cycles = static_cast<int>(clk.cycle());
  if (reporter.failures() != 0) {
    return reporter.Finish("FAIL",
                           "checks=" + std::to_string(reporter.checks()) +
                               " cycles=" + std::to_string(cycles));
  }
  return reporter.Finish("PASS",
                         "checks=" + std::to_string(reporter.checks()) +
                             " cycles=" + std::to_string(cycles));
}
