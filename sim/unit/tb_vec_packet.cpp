// Checks concurrent completion identity and actual forwarded producer bytes.
#include <verilated.h>
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <exception>
#include <stdexcept>
#include <string>
#include "sim_common.h"
#include "Vmosaic_vec_packet_tb.h"

int main(int argc, char** argv) {
  mosaic::Options options;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &options, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str());
    return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  mosaic::Reporter rep(options, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_vec_packet_tb d;
  uint64_t cycles = 0;
  auto step = [&]() {
    if (++cycles > options.max_cycles) throw std::runtime_error("packet consumer cycle limit");
    d.clk = 0; d.eval();
    const unsigned accepted = d.accept_o;
    d.clk = 1; d.eval();
    d.clk = 0; d.eval();
    return accepted;
  };
  auto progress = [&](unsigned bits, unsigned count, const std::string& name) {
    rep.Check(mosaic::PackedField(d.chain_bitmap_o, 0, 64) == bits &&
              mosaic::PackedField(d.chain_bitmap_o, 1, 64) == 0,
              name + ": chain contains only accepted producer packets");
    rep.Check(mosaic::PackedField(d.desc_bitmap_o, 0, 64) == bits &&
              mosaic::PackedField(d.desc_bitmap_o, 1, 64) == 0 && d.desc_count_o == count,
              name + ": descriptor records every distinct concurrent packet once");
  };
  auto allocate = [&]() {
    d.packet_valid_i = 0; d.consumer_req_i = 0; d.consumer_alloc_i = 0;
    d.cancel_i = 1; step(); d.cancel_i = 0;
    d.gen_i = 3; d.gen0_i = 3;
    rep.Check(d.alloc_ready_o, "packet descriptor reusable after cancellation");
    d.alloc_i = 1; step(); d.alloc_i = 0;
    d.consumer_alloc_i = 1; step(); d.consumer_alloc_i = 0;
  };
  auto forwarded = [&](unsigned index, uint64_t expected, const std::string& name) {
    d.consumer_index_i = index; d.consumer_req_i = 1; d.eval();
    rep.Check(d.consumer_ready_o && d.consumer_accept_o,
              name + ": accepted element available to real dependent consumer");
    rep.Check(d.consumer_data_o == expected,
              name + ": architectural-byte producer[" + std::to_string(index) +
              "] expected=" + mosaic::Hex(expected, 2) +
              " actual=" + mosaic::Hex(d.consumer_data_o, 2));
    step(); d.consumer_req_i = 0;
  };
  try {
    d.clk = 0; d.rst = 1; d.alloc_i = 0; d.cancel_i = 0;
    d.gen_i = 0; d.gen0_i = 0; d.packet_valid_i = 0; d.packet_index_i = 0;
    d.data0_i = 0; d.data1_i = 0; d.consumer_alloc_i = 0;
    d.consumer_req_i = 0; d.consumer_index_i = 0;
    step(); step(); d.rst = 0; step();
    if (d.slots_o < 2 || d.slots_o > 8) throw std::runtime_error("packet fixture requires P=2..8");

    allocate();
    const unsigned live = std::min(unsigned(d.slots_o), 4u);
    uint64_t indices = 0;
    for (unsigned p = 0; p < unsigned(d.slots_o); ++p) indices |= uint64_t(p) << (7 * p);
    d.packet_index_i = indices; d.packet_valid_i = (1u << d.slots_o) - 1;
    d.data0_i = 0x12; d.data1_i = 0x34;
    rep.Check(step() == (1u << live) - 1, "concurrent packets: all distinct in-vl slots accepted");
    d.packet_valid_i = 0;
    progress((1u << live) - 1, live, "concurrent packets");
    for (unsigned p = 0; p < live; ++p)
      forwarded(p, p == 0 ? 0x12 : 0x34 + p - 1, "concurrent-forwarded-bytes");

    allocate();
    d.packet_index_i = 2 | (uint64_t(2) << 7); d.packet_valid_i = 3;
    d.data0_i = 0x56; d.data1_i = 0xee;
    rep.Check(step() == 1, "same-cycle duplicate: first physical slot wins");
    d.packet_valid_i = 0;
    progress(1u << 2, 1, "same-cycle duplicate");
    forwarded(2, 0x56, "duplicate-does-not-overwrite-byte");

    allocate();
    d.packet_index_i = 3 | (uint64_t(3) << 7); d.packet_valid_i = 3;
    d.gen0_i = 2; d.data0_i = 0xba; d.data1_i = 0x78;
    const unsigned stale_accepted = step();
    d.packet_valid_i = 0;
    progress(1u << 3, 1, "stale-first");
    forwarded(3, 0x78, "current-generation-forwarded-byte");
    rep.Check(stale_accepted == 2, "stale-first: valid later slot is not hidden by stale index");
    d.gen0_i = 3; d.packet_index_i = 4 | (uint64_t(3) << 7); d.packet_valid_i = 3;
    d.data0_i = 0xff; d.data1_i = 0xaa;
    rep.Check(step() == 0, "idx==vl and prior duplicate both refused");
    d.packet_valid_i = 0;
    progress(1u << 3, 1, "refused packets preserve progress");
    forwarded(3, 0x78, "refused-packets-preserve-byte");
  } catch (const std::exception& e) {
    rep.Check(false, std::string("packet consumer aborted: ") + e.what());
  }
  d.final();
  return rep.Finish(rep.failures() ? "FAIL" : "PASS", "concurrent-producer-byte-oracle P=" +
                    std::to_string(d.slots_o));
}
