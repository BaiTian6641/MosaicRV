// Behavioral consumers for real allocation widths 1,2,3,4 with independent
// commit widths 4,3,2,1. No textual/implementation assertions.
#include "sim_common.h"
#include "verilated.h"
#include "Vmosaic_rename_width_tb.h"
#include <array>
#include <cstdint>
#include <cstdio>
#include <string>

namespace {
struct Dest { uint32_t tag = 0, gen = 0; };
template <class Wide> uint32_t Bits(const Wide& words, uint32_t start, uint32_t width) {
  uint32_t value = 0;
  for (uint32_t b = 0; b < width; ++b) value |= ((words[(start+b)/32] >> ((start+b)%32)) & 1u) << b;
  return value;
}
class Bench {
 public:
  Bench(mosaic::Reporter& rep, Vmosaic_rename_width_tb& dut) : rep(rep), d(dut) {}
  void Check(bool ok, const std::string& text) {
    ++checks;
    if (!ok) { ++failures; if (first.empty()) first = text; }
    rep.Check(ok, text);
  }
  void Idle() {
    for (int w = 0; w < 4; ++w) {
      d.wb_valid[w] = d.free_valid[w] = d.ckpt_valid[w] = d.squash[w] = d.flush_restore[w] = 0;
      d.br_ckpt_take[w] = d.br_ckpt_id[w] = d.br_rec_valid[w] = d.br_rec_id[w] = 0;
      d.wb_tag[w] = d.wb_gen[w] = d.free_tag[w] = d.free_gen[w] = 0;
      for (int k = 0; k < 4; ++k) {
        d.alloc_req[w][k] = d.alloc_rd[w][k] = d.alloc_is_fp[w][k] = 0;
        d.commit_valid[w][k] = d.commit_rd[w][k] = d.commit_is_fp[w][k] = 0;
        d.commit_tag[w][k] = d.commit_gen[w][k] = 0;
      }
      for (int s = 0; s < 12; ++s) d.rs_addr[w][s] = d.rs_is_fp[w][s] = 0;
    }
  }
  void Eval() { d.clk = 0; d.eval(); }
  void Edge() { Eval(); d.clk = 1; d.eval(); d.clk = 0; d.eval(); ++cycles; }
  void Reset() { Idle(); d.rst = 1; for (int i = 0; i < 4; ++i) Edge(); d.rst = 0; Eval(); }
  Dest New(int w, int k) { return {d.alloc_new_tag[w][k], d.alloc_new_gen[w][k]}; }
  uint32_t Base() const { return d.o_entries - d.o_arch_regs; }
  uint32_t Map(int w, bool fp, bool committed, uint32_t rd) {
    const auto& words = fp ? (committed ? d.dbg_cmt_map_fp[w] : d.dbg_spec_map_fp[w])
                           : (committed ? d.dbg_cmt_map[w] : d.dbg_spec_map[w]);
    return Bits(words, rd*(d.o_tag_w+d.o_gen_w), d.o_tag_w+d.o_gen_w);
  }
  uint32_t Packed(Dest v) const { return v.tag | (v.gen << d.o_tag_w); }
  void Request(int w, int k, uint32_t rd, bool fp = false) {
    d.alloc_req[w][k] = 1; d.alloc_rd[w][k] = rd; d.alloc_is_fp[w][k] = fp;
  }
  void Commit(int w, int k, Dest v, uint32_t rd, bool fp = false) {
    d.commit_valid[w][k] = 1; d.commit_rd[w][k] = rd; d.commit_is_fp[w][k] = fp;
    d.commit_tag[w][k] = v.tag; d.commit_gen[w][k] = v.gen;
  }
  void Write(int w, Dest v) { d.wb_valid[w] = 1; d.wb_tag[w] = v.tag; d.wb_gen[w] = v.gen; }
  mosaic::Reporter& rep;
  Vmosaic_rename_width_tb& d;
  uint64_t cycles = 0, checks = 0, failures = 0;
  std::string first;
};
}

int main(int argc, char** argv) {
  mosaic::Options opt;
  std::string error;
  if (!mosaic::Options::Parse(argc, argv, &opt, &error)) {
    std::fprintf(stderr, "%s\n", error.c_str()); return mosaic::kExitUsage;
  }
  Verilated::commandArgs(argc, argv);
  mosaic::Reporter rep(opt, std::string("Verilator ") + Verilated::productVersion());
  Vmosaic_rename_width_tb dut;
  Bench b(rep, dut);
  b.Reset();
  // Differential single-lane equivalent stream: all widths must produce the
  // same identities, architectural maps, occupancy and live undo depth.
  for (uint32_t rd : {5u, 5u, 9u, 0u, 12u}) {
    b.Idle();
    for (int w = 0; w < 4; ++w) b.Request(w, 0, rd);
    b.Eval();
    for (int w = 1; w < 4; ++w) {
      b.Check(dut.alloc_accepted[w][0] == dut.alloc_accepted[0][0] &&
              dut.alloc_new_tag[w][0] == dut.alloc_new_tag[0][0] &&
              dut.alloc_new_gen[w][0] == dut.alloc_new_gen[0][0], "single-lane differential identities");
    }
    b.Edge(); b.Idle(); b.Eval();
    for (int w = 1; w < 4; ++w) b.Check(b.Map(w, false, false, rd) == b.Map(0, false, false, rd) &&
        dut.free_count[w] == dut.free_count[0] && dut.dbg_j_len[w] == dut.dbg_j_len[0], "single-lane differential state");
  }

  for (int w = 0; w < 4; ++w) {
    const int n = w+1, c = 4-w;
    const std::string label = "width " + std::to_string(n) + ": ";
    b.Reset();
    b.Check(dut.free_count[w] == b.Base() && dut.journal_free_count[w] == dut.o_journal,
            label + "reset ownership and journal capacity");
    // Checkpoint and full WAW bundle share an edge. Every later source picks
    // its immediately preceding writer, while lane zero reads the old map.
    dut.ckpt_valid[w] = 1;
    std::array<Dest,4> ids{};
    for (int k = 0; k < n; ++k) {
      b.Request(w, k, 5);
      for (int s = 0; s < 3; ++s) dut.rs_addr[w][3*k+s] = 5;
    }
    b.Eval();
    for (int k = 0; k < n; ++k) {
      ids[k] = b.New(w,k);
      b.Check(dut.alloc_accepted[w][k] && dut.alloc_new_valid[w][k], label + "whole N-lane bundle accepted");
      b.Check(dut.alloc_old_tag[w][k] == (k ? ids[k-1].tag : 5u), label + "WAW old mapping follows older prefix");
      for (int s = 0; s < 3; ++s) b.Check(dut.rs_tag[w][3*k+s] == (k ? ids[k-1].tag : 5u) &&
          bool(dut.rs_bypass[w][3*k+s]) == (k != 0) && !dut.rs_ready[w][3*k+s], label + "RAW youngest older writer is not-ready");
    }
    b.Edge(); b.Idle(); b.Eval();
    b.Check(dut.free_count[w] == b.Base()-n && dut.dbg_j_len[w] == n &&
        b.Map(w,false,false,5) == b.Packed(ids[n-1]), label + "all lanes change live ownership");
    // Commit chunks obey independent C, including intermediate WAW releases.
    for (int at = 0; at < n; at += c) {
      b.Idle();
      const int count = n-at < c ? n-at : c;
      for (int k = 0; k < count; ++k) b.Commit(w,k,ids[at+k],5);
      b.Edge(); b.Idle(); b.Eval();
      const int left = n-at-count;
      b.Check(dut.dbg_j_len[w] == left && dut.free_count[w] == b.Base()-left &&
              b.Map(w,false,true,5) == b.Packed(ids[at+count-1]), label + "ordered commits free each intermediate WAW tag");
    }
    b.Check(dut.ckpt_committed[w], label + "fully committed bundle reaches boundary");
    // Fill all commit lanes independently of allocation width.
    b.Reset();
    for (int k = 0; k < c; ++k) {
      b.Idle(); b.Request(w,0,5); b.Eval(); ids[k] = b.New(w,0); b.Edge();
    }
    b.Idle(); for (int k = 0; k < c; ++k) b.Commit(w,k,ids[k],5);
    b.Eval();
    for (int k = 0; k < c; ++k) b.Check(dut.commit_accepted[w][k], label + "every independent commit lane accepts");
    b.Edge(); b.Idle(); b.Eval();
    b.Check(dut.free_count[w] == b.Base() && dut.dbg_j_len[w] == 0 &&
        b.Map(w,false,true,5) == b.Packed(ids[c-1]), label + "full commit-width WAW bundle frees intermediates");
    // Squash of a checkpoint-cycle bundle restores mapping, validity, free set.
    b.Reset(); dut.ckpt_valid[w] = 1;
    for (int k = 0; k < n; ++k) b.Request(w,k,7);
    b.Eval(); for (int k = 0; k < n; ++k) ids[k] = b.New(w,k);
    b.Edge(); b.Idle(); dut.squash[w] = 1; b.Eval();
    b.Check(dut.squash_accepted[w], label + "committed checkpoint accepts squash");
    b.Edge(); b.Idle(); b.Eval();
    b.Check(dut.free_count[w] == b.Base() && dut.dbg_j_len[w] == 0 && b.Map(w,false,false,7) == 7,
            label + "checkpoint-cycle allocations roll back exactly");
    for (int k = 0; k < n; ++k) b.Check(!Bits(dut.dbg_gen_valid[w],ids[k].tag,1) &&
        !Bits(dut.dbg_wb_done[w],ids[k].tag,1), label + "squash restores tag validity/readiness");
    b.Write(w,ids[n-1]); b.Eval();
    b.Check(dut.wb_stale[w] && !dut.wb_accepted[w], label + "discarded generation is stale");
    // A commit on the squash edge is permanent, not an undo candidate.
    b.Reset(); dut.ckpt_valid[w] = 1;
    for (int k = 0; k < n; ++k) b.Request(w,k,7);
    b.Eval(); for (int k = 0; k < n; ++k) ids[k] = b.New(w,k);
    b.Edge(); b.Idle(); b.Commit(w,0,ids[0],7); dut.squash[w] = 1; b.Edge();
    b.Idle(); b.Eval();
    b.Check(dut.free_count[w] == b.Base() && dut.dbg_j_len[w] == 0 &&
        b.Map(w,false,false,7) == b.Packed(ids[0]) && b.Map(w,false,true,7) == b.Packed(ids[0]) &&
        Bits(dut.dbg_gen_valid[w],ids[0].tag,1), label + "squash preserves same-edge committed identity");
    // A non-boundary checkpoint must refuse delta squash without changing maps.
    b.Idle(); b.Request(w,0,8); b.Edge(); b.Idle(); dut.ckpt_valid[w] = 1; b.Edge();
    b.Idle(); dut.squash[w] = 1; b.Eval();
    b.Check(dut.squash_not_committed[w] && !dut.squash_accepted[w], label + "noncommitted checkpoint rejected");
    b.Edge(); b.Idle();
    // Full flush preserves same-edge commits and rejects allocation.
    dut.flush_restore[w] = 1; b.Request(w,0,9); b.Eval();
    b.Check(dut.alloc_squashed[w][0] && !dut.alloc_accepted[w][0], label + "flush owns allocation cycle");
    b.Edge(); b.Idle(); b.Eval();
    b.Check(dut.free_count[w] == b.Base() && dut.ckpt_committed[w] && dut.dbg_j_len[w] == 0,
            label + "full flush reclaims uncommitted state");
    if (n >= 3) {
      b.Reset();
      for (int k = 0; k < n; ++k) {
        b.Request(w,k,5,k%2 != 0);
        for (int s = 0; s < 3; ++s) dut.rs_addr[w][3*k+s] = 5;
        dut.rs_is_fp[w][3*k+1] = dut.rs_is_fp[w][3*k+2] = 1;
      }
      b.Eval();
      for (int k = 0; k < n; ++k) ids[k] = b.New(w,k);
      b.Check(!dut.rs_bypass[w][4] && !dut.rs_bypass[w][5] && dut.alloc_old_tag[w][1] == 0 &&
          dut.alloc_old_tag[w][2] == ids[0].tag && dut.rs_tag[w][6] == ids[0].tag &&
          dut.rs_tag[w][7] == ids[1].tag && dut.rs_tag[w][8] == ids[1].tag,
          label + "mixed-namespace RAW and WAW skip unrelated older writer");
      if (n == 4) b.Check(dut.alloc_old_tag[w][3] == ids[1].tag &&
          dut.rs_tag[w][9] == ids[2].tag && dut.rs_tag[w][10] == ids[1].tag && dut.rs_tag[w][11] == ids[1].tag,
          label + "lane three selects newest older writer in each namespace");
      b.Edge(); b.Idle(); b.Eval();
      b.Check(b.Map(w,false,false,5) == b.Packed(ids[2]) &&
          b.Map(w,true,false,5) == b.Packed(ids[n == 4 ? 3 : 1]), label + "mixed-namespace final maps remain independent");
    }
    // FP f0 is real; integer x0 is not. Namespace-equal indexes cannot bypass.
    b.Reset(); b.Request(w,0,0,true); dut.rs_addr[w][0] = 0;
    if (n > 1) {
      b.Request(w,1,0,false);
      dut.rs_is_fp[w][4] = dut.rs_is_fp[w][5] = 1;
    }
    b.Eval(); Dest fp = b.New(w,0);
    b.Check(dut.alloc_new_valid[w][0] && !dut.alloc_is_x0[w][0], label + "FP f0 allocates a real tag");
    if (n > 1) b.Check(!dut.alloc_new_valid[w][1] && dut.alloc_is_x0[w][1] &&
        dut.rs_is_x0[w][3] && !dut.rs_bypass[w][3] && dut.rs_bypass[w][4] && !dut.rs_ready[w][4] &&
        dut.rs_bypass[w][5] && !dut.rs_ready[w][5], label + "FP and integer RAW namespaces stay separate");
    b.Edge(); b.Idle(); b.Commit(w,0,fp,0,true); b.Edge(); b.Idle();
    b.Check(b.Map(w,true,true,0) == b.Packed(fp) && dut.free_count[w] == b.Base()-1,
            label + "FP sentinel is never freed");
    b.Request(w,0,5); b.Eval(); Dest younger = b.New(w,0); b.Edge(); b.Idle();
    b.Commit(w,0,younger,5); dut.flush_restore[w] = 1; b.Edge(); b.Idle(); b.Eval();
    b.Check(b.Map(w,false,false,5) == b.Packed(younger) && b.Map(w,true,false,0) == b.Packed(fp) &&
        dut.free_count[w] == b.Base()-1, label + "flush preserves post-commit integer and FP maps");
    b.Write(w,younger); b.Eval(); b.Check(dut.wb_accepted[w], label + "current generation writes once");
    b.Edge(); b.Eval(); b.Check(dut.wb_duplicate[w] && !dut.wb_accepted[w], label + "duplicate producer rejected");
    b.Idle(); Dest stale = younger; stale.gen ^= 1u; b.Write(w,stale); b.Eval();
    b.Check(dut.wb_stale[w] && !dut.wb_accepted[w], label + "wrong generation writeback rejected");
    dut.free_valid[w] = 1; dut.free_tag[w] = stale.tag; dut.free_gen[w] = stale.gen; b.Eval();
    b.Check(dut.free_stale[w] && !dut.free_accepted[w], label + "wrong generation release rejected");

    // Atomic physical-tag preflight: leave fewer tags than the N-wide request.
    if (n > 1) {
      b.Reset();
      for (uint32_t i = 0; i < b.Base()-unsigned(n)+1; ++i) {
        b.Idle(); b.Request(w,0,5); b.Edge();
      }
      b.Idle(); for (int k = 0; k < n; ++k) b.Request(w,k,6);
      b.Eval(); const uint32_t map_before = b.Map(w,false,false,6);
      for (int k = 0; k < n; ++k) b.Check(!dut.alloc_accepted[w][k] && dut.alloc_exhausted[w][k], label + "tag preflight refuses whole bundle");
      b.Edge(); b.Idle(); b.Eval();
      b.Check(dut.free_count[w] == unsigned(n)-1 && b.Map(w,false,false,6) == map_before,
              label + "refused bundle consumes no tags or map writes");
    }
    // Journal preflight independent of physical free capacity. Explicit frees
    // let the consumer hold an unretired journal while returning physical tags.
    b.Reset();
    for (uint32_t i = 0; i < dut.o_journal; ++i) {
      b.Idle(); b.Request(w,0,5); b.Eval(); Dest v = b.New(w,0); b.Edge();
      b.Idle(); dut.free_valid[w] = 1; dut.free_tag[w] = v.tag; dut.free_gen[w] = v.gen; b.Edge();
    }
    b.Idle(); b.Request(w,0,6); b.Eval();
    b.Check(dut.free_count[w] == b.Base() && dut.journal_free_count[w] == 0 &&
        !dut.alloc_accepted[w][0] && dut.alloc_exhausted[w][0] && !dut.journal_overflow[w], label + "journal capacity refuses before mutation");
    b.Edge(); b.Idle(); b.Eval();
    b.Check(dut.dbg_j_len[w] == dut.o_journal && b.Map(w,false,false,6) == 6,
            label + "journal refusal preserves exact undo state");
    // Force physical reuse with a real generation increment, clearing the
    // journal each cycle so resource preflight cannot hide the ABA scenario.
    b.Reset();
    Dest original{};
    for (uint32_t i = 0; i < b.Base(); ++i) {
      b.Idle(); dut.ckpt_valid[w] = 1; b.Request(w,0,5); b.Eval();
      Dest v = b.New(w,0); if (i == 0) original = v;
      b.Edge(); b.Idle(); dut.free_valid[w] = 1;
      dut.free_tag[w] = v.tag; dut.free_gen[w] = v.gen; b.Edge();
    }
    b.Idle(); dut.ckpt_valid[w] = 1; b.Request(w,0,5); b.Eval();
    Dest recycled = b.New(w,0);
    b.Check(recycled.tag == original.tag && recycled.gen == original.gen+1, label + "recycled physical tag advances generation");
    b.Edge(); b.Idle(); b.Write(w,original); b.Eval();
    b.Check(dut.wb_stale[w] && !dut.wb_accepted[w], label + "previous owner cannot write recycled tag");
    b.Idle(); b.Write(w,recycled); b.Eval();
    b.Check(dut.wb_accepted[w] && !dut.wb_stale[w], label + "new owner writes recycled tag");

    // Wave 11A: 1-cycle checkpointed free_bits restore with intervening older
    // commit (and wrong-path tag reallocation) + nested checkpoint recovery.
    b.Reset();
    // 1. Older instruction allocates x5 (supersedes initial arch tag 5 once committed).
    b.Idle(); b.Request(w, 0, 5); b.Eval();
    Dest older_x5 = b.New(w, 0);
    b.Edge();
    // 2. Branch checkpoint cid=1 taken at lane 0 (e.g., JAL x6), plus younger wrong-path
    //    instructions on remaining lanes if n > 1.
    b.Idle();
    b.Request(w, 0, 6);
    dut.br_ckpt_take[w] = 1u;
    dut.br_ckpt_id[w]   = 1u;  // lane 0 -> cid 1
    for (int k = 1; k < n; ++k) b.Request(w, k, 7 + k);
    b.Eval();
    Dest br_x6 = b.New(w, 0);
    std::array<Dest, 4> wp_same{};
    for (int k = 1; k < n; ++k) wp_same[k] = b.New(w, k);
    b.Edge();
    // 3. Intervening cycle: older_x5 retires! Arch tag 5 is freed AFTER ckpt 1 was taken!
    //    Also allocate a younger wrong-path x10 on the same cycle.
    b.Idle();
    b.Commit(w, 0, older_x5, 5);
    b.Request(w, 0, 10);
    b.Eval();
    Dest wp_x10 = b.New(w, 0);
    b.Edge();
    // 4. Take nested ckpt cid=2 on a younger branch (x11), then allocate more wrong-path x12.
    b.Idle();
    b.Request(w, 0, 11);
    dut.br_ckpt_take[w] = 1u;
    dut.br_ckpt_id[w]   = 2u;  // lane 0 -> cid 2
    b.Eval();
    Dest br2_x11 = b.New(w, 0);
    b.Edge();
    b.Idle(); b.Request(w, 0, 12); b.Eval(); Dest wp_x12 = b.New(w, 0); b.Edge();
    // 5. Recover nested ckpt cid=2 first: x12 freed, arch tag 5 MUST still be free!
    b.Idle(); dut.br_rec_valid[w] = 1; dut.br_rec_id[w] = 2; b.Edge();
    b.Idle(); b.Eval();
    b.Check(Bits(dut.dbg_free_mask[w], 5u, 1) == 1u &&
            Bits(dut.dbg_free_mask[w], wp_x12.tag, 1) == 1u &&
            Bits(dut.dbg_free_mask[w], br2_x11.tag, 1) == 0u &&
            b.Map(w, false, false, 11) == b.Packed(br2_x11) &&
            b.Map(w, false, false, 12) == 12u,
            label + "nested br_rec restores cid=2 free_bits and preserves older freed tag");
    // 6. Now recover outer ckpt cid=1: ALL wrong-path tags after br_x6 freed, AND arch
    //    tag 5 (freed by commit strictly between ckpt 1 take and cid=1 recovery) MUST be free!
    b.Idle(); dut.br_rec_valid[w] = 1; dut.br_rec_id[w] = 1; b.Edge();
    b.Idle(); b.Eval();
    b.Check(Bits(dut.dbg_free_mask[w], 5u, 1) == 1u,
            label + "br_rec preserves tag freed by commit after checkpoint take (kills NO_FREED_SINCE)");
    b.Check(Bits(dut.dbg_free_mask[w], older_x5.tag, 1) == 0u &&
            Bits(dut.dbg_free_mask[w], br_x6.tag, 1) == 0u &&
            Bits(dut.dbg_free_mask[w], wp_x10.tag, 1) == 1u &&
            Bits(dut.dbg_free_mask[w], br2_x11.tag, 1) == 1u &&
            dut.free_count[w] == b.Base() - 1u &&
            dut.dbg_j_len[w] == 1u &&
            b.Map(w, false, false, 5) == b.Packed(older_x5) &&
            b.Map(w, false, false, 6) == b.Packed(br_x6) &&
            b.Map(w, false, false, 10) == 10u,
            label + "br_rec restores exact outer free_mask, free_count, spec_map, and j_len");
    for (int k = 1; k < n; ++k) {
      b.Check(Bits(dut.dbg_free_mask[w], wp_same[k].tag, 1) == 1u &&
              b.Map(w, false, false, 7u + unsigned(k)) == 7u + unsigned(k),
              label + "br_rec frees same-cycle younger lanes after checkpoint lane");
    }
    // 7. Same-cycle commit + br_rec_valid_i: tag 6 freed on recovery edge itself stays free.
    b.Idle(); b.Request(w, 0, 14); b.Eval(); Dest wp_x14 = b.New(w, 0); b.Edge();
    b.Idle();
    b.Commit(w, 0, br_x6, 6);
    dut.br_rec_valid[w] = 1; dut.br_rec_id[w] = 1;
    b.Edge(); b.Idle(); b.Eval();
    b.Check(Bits(dut.dbg_free_mask[w], 5u, 1) == 1u &&
            Bits(dut.dbg_free_mask[w], 6u, 1) == 1u &&
            Bits(dut.dbg_free_mask[w], wp_x14.tag, 1) == 1u &&
            dut.free_count[w] == b.Base() &&
            dut.dbg_j_len[w] == 0u,
            label + "same-cycle commit + br_rec frees both committed predecessor and wrong-path tag");
  }
  const std::string detail = "allocation widths 1/2/3/4, independent commit widths 4/3/2/1; " + std::to_string(b.checks) + " behavioral checks";
  return rep.Finish(b.failures ? "FAIL" : "PASS", b.failures ? b.first : detail);
}
