// Directed bank-level cases using the full-line AXI slave in tb_w24_moxor_l2_audit.cpp.
#pragma once

static void DriveDirtyC(BankAxiHarness& h, uint8_t op, uint64_t addr,
                        const Line64B& line, unsigned master = 0) {
  h.dut.tl_c_valid_i = 1U << master;
  SetField(h.dut.tl_c_opcode_i, master * 3, 3, op);
  SetField(h.dut.tl_c_param_i, master * 3, 3, 1);
  SetField(h.dut.tl_c_size_i, master * 3, 3, 6);
  SetField(h.dut.tl_c_source_i, master * 4, 4, 2);
  SetField(h.dut.tl_c_addr_i, master * 48, 48, addr);
  SetW512(reinterpret_cast<uint32_t*>(&h.dut.tl_c_line_i) + 16 * master, line);
}

static void EvaluateBank(BankAxiHarness& h) {
  h.DriveAxiComb();
  h.dut.clk_i = 0;
  h.dut.eval();
}

static bool AcceptDirtyC(BankAxiHarness& h, uint8_t op, uint64_t addr,
                         const Line64B& line) {
  DriveDirtyC(h, op, addr, line);
  for (unsigned i = 0; i < 100; ++i) {
    EvaluateBank(h);
    bool fire = (h.dut.tl_c_ready_o & 1) != 0;
    h.Step();
    if (fire) {
      h.dut.tl_c_valid_i = 0;
      return true;
    }
  }
  h.dut.tl_c_valid_i = 0;
  return false;
}

static void CheckWritebackResponse(uint8_t response) {
  BankAxiHarness h;
  h.Reset();
  constexpr uint64_t pa = 0x4000;
  constexpr uint64_t peer = 0xc040;
  const auto old_line = MakeRaw64Line(0x1111);
  const auto new_line = MakeRaw64Line(0x2222);
  const auto repaired_line = MakeRaw64Line(0x3333);
  h.InitLine(pa, old_line);
  h.InitLine(peer, MakeStar32Line(0x8888000000000000ULL, 0x31));
  auto acquire = h.DoA(0, pa, 0, 6, 1);
  AUDIT_CHECK(acquire.ok && !acquire.denied && LinesEqual(acquire.line, old_line),
              "WB %u: original owner receives exact old 64B", response);
  h.inj_b_err = response != 0;
  h.inj_b_resp = response;
  h.hold_b = true;
  h.dut.tl_d_ready_i = 0;
  h.dut.axi_awready_i = h.dut.axi_wready_i = 0;
  const bool accepted = AcceptDirtyC(h, 7, pa, new_line);
  bool held_ack = true;
  for (int n = 0; n < 3; ++n) {
    EvaluateBank(h);
    held_ack &= h.dut.tl_d_valid_o && h.dut.tl_d_opcode_o == 6 &&
                h.dut.tl_d_source_o == 2 && !h.dut.tl_d_denied_o;
    h.Step();
  }
  h.dut.tl_d_ready_i = 1;
  h.dut.axi_awready_i = 1;
  h.Step();  // ReleaseAck and AW, with W still stalled.
  h.dut.axi_wready_i = 1;
  h.dut.tl_a_valid_i = 1;
  SetField(h.dut.tl_a_opcode_i, 0, 3, 4);
  SetField(h.dut.tl_a_addr_i, 0, 48, pa);
  SetField(h.dut.tl_a_size_i, 0, 3, 3);
  SetField(h.dut.tl_a_source_i, 0, 4, 1);
  SetField(h.dut.tl_a_mask_i, 0, 8, 0xff);
  bool blocked = true;
  const auto ar_before = h.ar_cnt;
  for (int n = 0; n < 15; ++n) {
    EvaluateBank(h);
    blocked &= !(h.dut.tl_a_ready_o & 1) && !h.dut.axi_arvalid_o;
    h.Step();
  }
  h.hold_b = false;
  EvaluateBank(h);
  const bool b_fired = h.dut.axi_bvalid_i && h.dut.axi_bready_o;
  blocked &= !(h.dut.tl_a_ready_o & 1);
  h.Step();
  h.inj_b_err = false;
  AUDIT_CHECK(accepted && held_ack && b_fired && blocked && h.ar_cnt == ar_before,
              "WB %u: held ReleaseAck is stable; same-line A waits through B", response);

  // Keep the same A valid until DoA observes its handshake.
  h.dut.pod_fused_en_i = 1;
  auto immediate = h.DoA(0, pa, 0);
  bool immediate_ok = response ? (immediate.denied && immediate.corrupt && immediate.word == 0)
                               : (!immediate.denied && LinesEqual(immediate.line, new_line));
  const auto expected_dram = response ? old_line : new_line;
  AUDIT_CHECK(immediate.ok && immediate_ok && h.ar_cnt == ar_before &&
              LinesEqual(h.GetDramLine(pa), expected_dram) &&
              (h.sticky_ras_uncorr == (response != 0)),
              "WB %u: resident fastlane candidate has the required outcome", response);

  for (unsigned i = 1; i <= 8; ++i) {
    const auto other = pa + i * 0x400;
    const auto expected = MakeRaw64Line(0x100 + i);
    h.InitLine(other, expected);
    const auto read = h.DoA(0, other, 0);
    AUDIT_CHECK(read.ok && !read.denied && LinesEqual(read.line, expected),
                "WB %u: distinct same-set replacement %u served", response, i);
  }
  // Explicit invalidation also removes dependence on a particular replacement policy.
  h.dut.cmo_req_valid_i = 1;
  h.dut.cmo_req_all_i = 1;
  h.dut.cmo_req_op_i = 3;
  EvaluateBank(h);
  AUDIT_CHECK(h.dut.cmo_req_ready_o, "WB %u: whole-bank CMO accepted", response);
  h.Step();
  h.dut.cmo_req_valid_i = 0;
  h.dut.dom_flush_valid_i = 1;
  h.dut.dom_flush_id_i = 0;
  h.Step();
  h.dut.dom_flush_valid_i = 0;
  auto old_ar = h.ar_cnt;
  auto after = h.DoA(1, pa, 1, 4, 0, 0, 0xff, true, true);
  bool after_ok = response ? (after.denied && after.corrupt && after.word == 0 && h.ar_cnt == old_ar)
                           : (!after.denied && LinesEqual(after.line, new_line) && h.ar_cnt == old_ar + 1);
  AUDIT_CHECK(after.ok && after_ok,
              "WB %u: peer reread after replacement + CMO/domain flush (D=%d denied=%d corrupt=%d ARs=%u OLD=%d NEW=%d)",
              response, after.ok, after.denied, after.corrupt, unsigned(h.ar_cnt - old_ar),
              LinesEqual(after.line, old_line), LinesEqual(after.line, new_line));
  if (!response) return;

  const auto old_aw = h.aw_cnt;
  for (uint8_t op : {0, 1, 2, 3, 6, 7}) {
    auto d = h.DoA(1, pa, 1, op, 0, 0x4444);
    bool payload = (op == 2 || op == 3 || op == 6);
    AUDIT_CHECK(d.ok && d.denied && d.corrupt == payload && d.word == 0 &&
                h.aw_cnt == old_aw && h.ar_cnt == old_ar,
                "WB %u: quarantined A opcode %u denied without AXI access", response, op);
  }
  h.inj_b_err = true;
  bool repeat = h.SendReleaseData(0, pa, 0, new_line);
  h.inj_b_err = false;
  auto healthy = h.DoA(0, peer, 0);
  AUDIT_CHECK(repeat && healthy.ok && !healthy.denied &&
              LinesEqual(healthy.line, h.GetDramLine(peer)),
              "WB %u: duplicate fault on same PA leaves other line serviceable", response);
  bool repair = h.SendReleaseData(0, pa, 0, repaired_line);
  auto after_repair = h.DoA(0, pa, 0);
  AUDIT_CHECK(repair && LinesEqual(h.GetDramLine(pa), repaired_line) &&
              after_repair.ok && after_repair.denied && after_repair.corrupt,
              "WB %u: ordinary successful C write cannot clear quarantine", response);

  h.inj_b_err = true;
  h.inj_b_resp = (response == 2) ? 3 : 2;
  bool second = h.SendReleaseData(0, peer, 0, new_line);
  h.inj_b_err = false;
  old_ar = h.ar_cnt;
  for (auto address : {pa, peer, pa + 0x10000}) {
    auto d = h.DoA(0, address, 0);
    AUDIT_CHECK(second && d.ok && d.denied && d.corrupt && !d.word && old_ar == h.ar_cnt,
                "WB %u: second distinct failure contains address %llx",
                response, static_cast<unsigned long long>(address));
  }
  h.InitLine(peer, new_line);  // Model trusted restoration before system reset.
  h.Reset();
  auto restored = h.DoA(0, pa, 0);
  AUDIT_CHECK(restored.ok && !restored.denied && LinesEqual(restored.line, repaired_line),
              "WB %u: restored backing line readable after recovery reset", response);
}

static void CheckBackgroundQueue(bool fill_tail) {
  BankAxiHarness h;
  h.Reset();
  const unsigned n = fill_tail ? 3 : 2;
  constexpr uint64_t base = 0x10000;
  auto pa = [&](unsigned i) { return base + i * 64; };
  auto line = [](unsigned i) { return MakeRaw64Line(0x19191 + i); };
  h.dut.axi_wready_i = 0;
  bool queued = AcceptDirtyC(h, 5, pa(0), line(0));
  if (fill_tail) queued &= AcceptDirtyC(h, 5, pa(1), line(1));
  if (fill_tail) DriveDirtyC(h, 5, pa(2), line(2));
  h.dut.axi_wready_i = 1;
  bool held = true;
  for (int i = 0; i < 16 && !h.b_pending; ++i) {
    EvaluateBank(h);
    held &= !fill_tail || !(h.dut.tl_c_ready_o & 1);
    h.Step();
  }
  DriveDirtyC(h, 5, pa(n - 1), line(n - 1));
  EvaluateBank(h);
  bool same_edge = (h.dut.tl_c_ready_o & 1) && h.dut.axi_bvalid_i && h.dut.axi_bready_o;
  h.Step();
  h.dut.tl_c_valid_i = 0;
  h.DrainWb(55);
  bool exact = true;
  for (unsigned i = 0; i < n; ++i) exact &= LinesEqual(h.GetDramLine(pa(i)), line(i));
  AUDIT_CHECK(queued && held && same_edge && h.aw_cnt == n && exact,
              "WB queue: B + new C with %s tail drains all %u exact lines (held=%d concurrent=%d AW=%u exact=%d)",
              fill_tail ? "full" : "empty", n, held, same_edge, unsigned(h.aw_cnt), exact);
}

static void CheckSolicitedDirtyResponse(uint8_t response) {
  BankAxiHarness h;
  h.Reset();
  constexpr uint64_t pa = 0x4800;
  const auto old_line = MakeRaw64Line(0x5410);
  const auto owner_line = MakeRaw64Line(0x9892);
  h.InitLine(pa, old_line);
  auto owner = h.DoA(0, pa, 0, 6, 1);
  h.inj_b_err = response != 0;
  h.inj_b_resp = response;
  auto peer = h.DoA(1, pa, 0, 4, 0, 0, 0xff, true, true, &owner_line);
  h.inj_b_err = false;
  const bool first_ok = response ? (peer.denied && peer.corrupt && !peer.word)
                                 : (!peer.denied && LinesEqual(peer.line, owner_line));
  AUDIT_CHECK(owner.ok && !owner.denied && peer.ok && first_ok && h.aw_cnt == 1 &&
              LinesEqual(h.GetDramLine(pa), response ? old_line : owner_line),
              "WB %u: solicited dirty ProbeAckData has correct peer D and backing", response);
  h.dut.cmo_req_valid_i = h.dut.cmo_req_all_i = 1;
  h.dut.cmo_req_op_i = 3;
  EvaluateBank(h);
  const bool cmo_fire = h.dut.cmo_req_ready_o;
  h.Step();
  h.dut.cmo_req_valid_i = 0;
  const auto ar_before = h.ar_cnt;
  auto reread = h.DoA(0, pa, 0, 4, 0, 0, 0xff, true, true);
  const bool reread_ok = response ? (reread.denied && reread.corrupt && !reread.word &&
                                     h.ar_cnt == ar_before && h.sticky_ras_uncorr)
                                  : (!reread.denied && LinesEqual(reread.line, owner_line) &&
                                     h.ar_cnt == ar_before + 1);
  AUDIT_CHECK(cmo_fire && reread.ok && reread_ok,
              "WB %u: prior owner's dirty data survives eviction or remains contained (D=%d denied=%d corrupt=%d ARs=%u OLD=%d NEW=%d)",
              response, reread.ok, reread.denied, reread.corrupt, unsigned(h.ar_cnt - ar_before),
              LinesEqual(reread.line, old_line), LinesEqual(reread.line, owner_line));
}

static void CheckRefillAndDBackpressure() {
  BankAxiHarness h;
  h.Reset();
  constexpr uint64_t pa = 0x2080;
  const auto prior = MakeRaw64Line(0x92a7);
  const auto returned = MakeRaw64Line(0x31fa);
  h.InitLine(pa, prior);
  auto offer_get = [&] {
    h.dut.tl_a_valid_i = 1;
    SetField(h.dut.tl_a_opcode_i, 0, 3, 4);
    SetField(h.dut.tl_a_size_i, 0, 3, 3);
    SetField(h.dut.tl_a_source_i, 0, 4, 3);
    SetField(h.dut.tl_a_addr_i, 0, 48, pa);
    SetField(h.dut.tl_a_mask_i, 0, 8, 0xff);
  };
  h.dut.axi_arready_i = h.dut.tl_d_ready_i = 0;
  offer_get();
  EvaluateBank(h);
  const bool first_a = h.dut.tl_a_ready_o & 1;
  h.Step();
  h.dut.tl_a_valid_i = 0;
  for (unsigned i = 0; i < 12 && !h.dut.axi_arvalid_o; ++i) h.Step();
  DriveDirtyC(h, 5, pa, returned);
  bool ordered = first_a;
  for (unsigned i = 0; i < 4; ++i) {
    EvaluateBank(h);
    ordered &= h.dut.axi_arvalid_o && h.dut.axi_araddr_o == pa && !(h.dut.tl_c_ready_o & 1);
    h.Step();
  }
  h.dut.axi_arready_i = 1;
  for (unsigned i = 0; i < 24 && !h.dut.tl_d_valid_o; ++i) {
    EvaluateBank(h);
    ordered &= !(h.dut.tl_c_ready_o & 1);
    h.Step();
  }
  for (unsigned i = 0; i < 4; ++i) {
    EvaluateBank(h);
    ordered &= h.dut.tl_d_valid_o && !h.dut.tl_d_denied_o && h.dut.tl_d_source_o == 3 &&
               !(h.dut.tl_c_ready_o & 1) &&
               LinesEqual(GetW512(reinterpret_cast<const uint32_t*>(&h.dut.tl_d_line_o)), prior);
    h.Step();
  }
  h.dut.tl_d_ready_i = 1;
  h.Step();  // Earlier A completes, only now may the same-line C transfer custody.
  h.inj_b_err = true;
  h.inj_b_resp = 3;
  EvaluateBank(h);
  const bool c_fire = h.dut.tl_c_ready_o & 1;
  h.Step();
  h.dut.tl_c_valid_i = 0;
  h.DrainWb(24);
  h.inj_b_err = false;
  AUDIT_CHECK(ordered && c_fire && h.b_err_cnt == 1 && h.ar_cnt == 1 &&
              LinesEqual(h.GetDramLine(pa), prior),
              "WB: outstanding refill and stalled earlier D retain ownership until pending C fires");
  h.dut.tl_d_ready_i = 0;
  offer_get();
  EvaluateBank(h);
  bool held = h.dut.tl_a_ready_o & 1;
  h.Step();
  h.dut.tl_a_valid_i = 0;
  for (unsigned i = 0; i < 6; ++i) {
    EvaluateBank(h);
    held &= h.dut.tl_d_valid_o && h.dut.tl_d_opcode_o == 1 && h.dut.tl_d_source_o == 3 &&
            h.dut.tl_d_master_o == 0 && h.dut.tl_d_denied_o && h.dut.tl_d_corrupt_o &&
            !h.dut.tl_d_data_o && !h.dut.tl_b_valid_o && !h.dut.axi_arvalid_o &&
            LinesEqual(GetW512(reinterpret_cast<const uint32_t*>(&h.dut.tl_d_line_o)), MakeZeroLine());
    h.Step();
  }
  h.dut.tl_d_ready_i = 1;
  h.Step();
  AUDIT_CHECK(held && !h.dut.tl_d_valid_o && h.ar_cnt == 1,
              "WB: denied zero-data D is stable through six downstream stalls");
}

// Leave the previous A's hit in way 1. The current A needs way 0, the
// replacement pointer's next victim. Remaining 4:2 tags use ZERO payloads.
static void CheckLookupCollision(bool same_set) {
  BankAxiHarness h;
  h.Reset();
  h.dut.ras_mode_i = 0;
  constexpr uint64_t base = 0x4000, stride = 0x400;
  const auto wanted = MakeRaw64Line(0xAAAABBBB11112222ULL);
  const auto incoming = MakeRaw64Line(0x23456789ABCDBBAAULL);
  bool installed = true;
  for (unsigned way = 0; way < 4; ++way) {
    auto line = way == 0 ? wanted : MakeRaw64Line(0x3333BBAA22448822ULL + way);
    if (way >= BANK_DATA_WAYS) line = MakeZeroLine();
    installed &= h.SendReleaseData(0, base + way * stride, 0, line);
    h.DrainWb(24);
  }
  auto prior = h.DoA(0, base + stride, 0);
  const auto before = h.ar_cnt;
  h.dut.tl_a_valid_i = 1;
  SetField(h.dut.tl_a_addr_i, 0, 48, base);
  EvaluateBank(h);
  const bool a_fire = (h.dut.tl_a_ready_o & 1U) != 0;
  h.Step();
  h.dut.tl_a_valid_i = 0;
  const uint64_t c_pa = base + 4 * stride + (same_set ? 0 : 64);
  DriveDirtyC(h, 5, c_pa, incoming, 1);
  bool c_fire = false, c_in_lookup = false, d_fire = false, denied = false, corrupt = false;
  Line64B got = {};
  for (unsigned cycle = 0; cycle < 64 && !(c_fire && d_fire); ++cycle) {
    EvaluateBank(h);
    const bool c_now = (h.dut.tl_c_valid_i & h.dut.tl_c_ready_o) != 0;
    if (cycle == 0) c_in_lookup = c_now;
    if (h.dut.tl_d_valid_o && h.dut.tl_d_ready_i && h.dut.tl_d_opcode_o == 1) {
      d_fire = true;
      denied = h.dut.tl_d_denied_o;
      corrupt = h.dut.tl_d_corrupt_o;
      got = GetW512(reinterpret_cast<const uint32_t*>(&h.dut.tl_d_line_o));
    }
    h.Step();
    if (c_now) {
      c_fire = true;
      h.dut.tl_c_valid_i = 0;
    }
  }
  h.dut.tl_c_valid_i = 0;
  h.DrainWb(24);
  printf("  B1d geometry=4:%d same_set=%d A=%d C_lookup=%d C=%d D=%d denied=%d corrupt=%d AR=%llu exact_A=%d exact_C=%d backing_C=%d\n",
         BANK_DATA_WAYS, same_set, a_fire, c_in_lookup, c_fire, d_fire, denied, corrupt,
         static_cast<unsigned long long>(h.ar_cnt - before), LinesEqual(got, wanted),
         LinesEqual(got, incoming), LinesEqual(h.GetDramLine(c_pa), incoming));
  AUDIT_CHECK(installed && prior.ok && !prior.denied && a_fire && c_fire && d_fire &&
              c_in_lookup == !same_set && !denied && !corrupt && h.ar_cnt == before &&
              LinesEqual(got, wanted) && LinesEqual(h.GetDramLine(c_pa), incoming),
              "B1d: lookup with same_set=%u returns A without AR and commits independent C", same_set);
}

// Eject the SRAM copy to distinguish sticky containment from a still-resident
// failing cache line. A subsequent peer reads from a different master.
static bool FlushBankData(BankAxiHarness& h) {
  h.dut.cmo_req_valid_i = 1;
  h.dut.cmo_req_all_i = 1;
  h.dut.cmo_req_op_i = 1;
  for (unsigned i = 0; i < 100; ++i) {
    EvaluateBank(h);
    const bool accepted = h.dut.cmo_req_ready_o;
    h.Step();
    if (accepted) {
      h.dut.cmo_req_valid_i = h.dut.cmo_req_all_i = 0;
      return true;
    }
  }
  h.dut.cmo_req_valid_i = h.dut.cmo_req_all_i = 0;
  return false;
}

static void CheckTaggedPut(bool tagged, bool read_failure, unsigned response, int beat) {
  BankAxiHarness h;
  h.Reset();
  constexpr uint64_t pa = 0x1000;
  const auto backing = MakeRaw64Line(0x9a4f12ace);
  auto updated = backing;
  updated[3] ^= 0x1020304050607080ULL;
  h.InitLine(pa, backing);
  if (!read_failure) h.DoA(0, pa, 0);
  h.inj_r_err = read_failure && response;
  h.inj_r_resp = response;
  h.inj_r_beat = beat;
  h.inj_b_err = !read_failure && response;
  h.inj_b_resp = response;
  const bool pin = SetL1Writeback(h.dut, tagged ? 1 : 0, 0);
  auto put = h.DoA(0, pa + 24, 0, 0, 0, updated[3]);
  SetL1Writeback(h.dut, 0, 0);
  h.inj_r_err = h.inj_b_err = false;
  const bool flushed = FlushBankData(h);
  const auto before = h.ar_cnt;
  auto peer = h.DoA(1, pa, 0, 4, 0, 0, 0xff, true, true);
  const bool blocked = tagged && response;
  printf("  A-drain pin=%d tagged=%d source=%c resp=%u beat=%d RAS=%d AW=%llu denied=%d corrupt=%d AR=%llu OLD=%d NEW=%d\n",
         pin, tagged, read_failure ? 'R' : 'B', response, beat, h.sticky_ras_uncorr,
         static_cast<unsigned long long>(h.aw_cnt), peer.denied, peer.corrupt,
         static_cast<unsigned long long>(h.ar_cnt - before), LinesEqual(peer.line, backing), LinesEqual(peer.line, updated));
  AUDIT_CHECK(put.ok && put.denied == bool(response) && !put.corrupt && flushed &&
              h.aw_cnt == (read_failure && response ? 0U : 1U) &&
              h.r_err_beats == unsigned(read_failure && response) && h.b_err_cnt == unsigned(!read_failure && response) &&
              peer.ok && peer.denied == blocked && peer.corrupt == blocked && h.ar_cnt - before == unsigned(!blocked) &&
              (!blocked || h.sticky_ras_uncorr) &&
              LinesEqual(peer.line, blocked ? MakeZeroLine() : (response ? backing : updated)),
              "A-drain: tagged=%d %c%u beat=%d reports exact transaction and post-CMO peer result", tagged, read_failure ? 'R' : 'B', response, beat);
}

static void CheckTaggedPutDbe() {
  BankAxiHarness h;
  h.Reset();
  constexpr uint64_t pa = 0x1000;
  const auto backing = MakeRaw64Line(0x35e8);
  h.InitLine(pa, backing);
  h.dut.ras_mode_i = 1;
  auto initial = h.DoA(0, pa, 0, 6, 1);
  h.dut.ras_mode_i = 0; h.Step();
  h.dut.ras_mode_i = 1; h.Step();
  h.InjectMbistDbe(0, 0, 0);
  SetL1Writeback(h.dut, 1, 0);
  auto put = h.DoA(0, pa, 0, 1, 0, 0x99, 1);
  SetL1Writeback(h.dut, 0, 0);
  const bool flushed = FlushBankData(h);
  const auto before = h.ar_cnt;
  auto peer = h.DoA(1, pa, 0, 4, 0, 0, 0xff, true, true);
  AUDIT_CHECK(initial.ok && put.ok && put.denied && !put.corrupt && h.sticky_ras_uncorr && flushed &&
              peer.ok && peer.denied && peer.corrupt && h.aw_cnt == 0 && h.ar_cnt == before &&
              LinesEqual(peer.line, MakeZeroLine()) && LinesEqual(h.GetDramLine(pa), backing),
              "A-drain: tagged PutPartial with terminal dirty DBE remains contained after CMO");
}

static void CheckDirtyRetry(bool tagged) {
  BankAxiHarness h;
  h.Reset();
  constexpr uint64_t pa = 0x3000;
  auto actual = MakeRaw64Line(0xc572);
  h.InitLine(pa, actual);
  h.inj_b_err = true;
  SetL1Writeback(h.dut, tagged, 0);
  auto first = h.DoA(0, pa, 0, 0, 0, 0x941);
  h.inj_b_err = false;
  // A slave may have modified some bytes before its failed response.
  actual[1] ^= 0x3b5a10;
  h.SetDramWord(pa + 8, actual[1]);
  const auto aw = h.aw_cnt, ar = h.ar_cnt;
  SetL1Writeback(h.dut, 0, 0);
  auto retry = h.DoA(0, pa, 0, 0, 0, 0xc1);
  if (!tagged) actual[0] = 0xc1;
  SetL1Writeback(h.dut, 1, 0);
  auto l1_retry = h.DoA(0, pa + 16, 0, 0, 0, 0xc2);
  SetL1Writeback(h.dut, 0, 0);
  if (!tagged) actual[2] = 0xc2;
  AUDIT_CHECK(first.ok && first.denied && retry.ok && l1_retry.ok &&
              retry.denied == tagged && l1_retry.denied == tagged &&
              h.aw_cnt - aw == (tagged ? 0U : 2U) && h.ar_cnt - ar == (tagged ? 0U : 1U) &&
              LinesEqual(h.GetDramLine(pa), actual),
              "A-drain: original tagged=%d ordinary and tagged retries preserve or repair independently committed bytes", tagged);
}

static void CheckSimultaneousTaggedErrors() {
  BankAxiHarness h;
  h.Reset();
  constexpr uint64_t pa = 0x1000, other = 0x2040;
  h.InitLine(pa, MakeRaw64Line(0xab15));
  h.hold_r = h.hold_b = true;
  h.dut.tl_a_valid_i = 1;
  SetL1Writeback(h.dut, 1, 0);
  SetField(h.dut.tl_a_opcode_i, 0, 3, 0);
  SetField(h.dut.tl_a_size_i, 0, 3, 3);
  SetField(h.dut.tl_a_mask_i, 0, 8, 0xff);
  SetField(h.dut.tl_a_data_i, 0, 64, 0x9a7453);
  SetField(h.dut.tl_a_addr_i, 0, 48, pa);
  EvaluateBank(h);
  const bool accepted = h.dut.tl_a_ready_o & 1;
  h.Step(); h.dut.tl_a_valid_i = 0;
  SetL1Writeback(h.dut, 0, 0);
  for (unsigned i = 0; i < 40 && !h.r_act; ++i) h.Step();
  h.inj_b_err = true; h.inj_b_resp = 3;
  const bool bg = AcceptDirtyC(h, 5, other, MakeRaw64Line(0xa0c9));
  for (unsigned i = 0; i < 40 && !h.b_pending; ++i) h.Step();
  h.inj_r_err = true; h.inj_r_resp = 2; h.inj_r_beat = 0;
  h.hold_r = h.hold_b = false;
  EvaluateBank(h);
  const bool both = h.dut.axi_rvalid_i && h.dut.axi_rready_o && h.dut.axi_bvalid_i && h.dut.axi_bready_o;
  h.Step(); h.inj_r_err = h.inj_b_err = false;
  h.DrainWb(28);
  const auto before = h.ar_cnt;
  auto third = h.DoA(1, pa + 0x80, 0, 4, 0, 0, 0xff, true, true);
  AUDIT_CHECK(accepted && bg && both && h.r_err_beats == 1 && h.b_err_cnt == 1 && h.sticky_ras_uncorr &&
              third.ok && third.denied && third.corrupt && LinesEqual(third.line, MakeZeroLine()) && h.ar_cnt == before,
              "A-drain: simultaneous tagged R error and independent background B error deny a third PA");
}

static void CheckClampedOpcode(unsigned opcode, unsigned dirty_mask, unsigned deny_mask) {
  BankAxiHarness h;
  h.Reset();
  constexpr uint64_t pa = 0x4000, data = 0x5bd34067a10c9ef1ULL;
  const auto old = MakeRaw64Line(0x5a3c);
  auto expected = old;
  h.InitLine(pa, old);
  const bool blocked = (dirty_mask & deny_mask & 1) && opcode <= 1;
  SetL1Writeback(h.dut, dirty_mask, 0);
  const bool enabled = SetDeniedWriteback(h.dut, deny_mask, 0);
  auto first = h.DoA(0, pa, 0, opcode, 0, data, opcode == 1 ? 0x0f : 0xff);
  SetL1Writeback(h.dut, 0, 0);
  SetDeniedWriteback(h.dut, 0, 0);
  const auto first_ar = h.ar_cnt, first_aw = h.aw_cnt;
  if (!blocked) {
    if (opcode == 0) expected[0] = data;
    if (opcode == 1) expected[0] = (old[0] & 0xffffffff00000000ULL) | (data & 0xffffffff);
    if (opcode == 3) expected[0] = old[0] ^ data;
  }
  auto peer = h.DoA(1, pa, 0, 4, 0, 0, 0xff, true, true);
  printf("  clamp-op pin=%d opcode=%u dirty_mask=%u deny_mask=%u first_denied=%d RAS=%d AR=%llu AW=%llu peer_denied=%d peer_AR=%llu\n",
         enabled, opcode, dirty_mask, deny_mask, first.denied, h.sticky_ras_uncorr,
         (unsigned long long)first_ar, (unsigned long long)first_aw, peer.denied, (unsigned long long)(h.ar_cnt - first_ar));
  AUDIT_CHECK(first.ok && first.denied == blocked && !first.corrupt && peer.ok && peer.denied == blocked &&
              peer.corrupt == blocked && h.sticky_ras_uncorr == blocked &&
              first_ar == (blocked ? 0U : 1U) && first_aw == (!blocked && opcode != 4 ? 1U : 0U) &&
              (!blocked || (first.word == 0 && LinesEqual(first.line, MakeZeroLine()) && h.ar_cnt == first_ar)) &&
              LinesEqual(h.GetDramLine(pa), expected) && LinesEqual(peer.line, blocked ? MakeZeroLine() : expected),
              "A-clamp: opcode=%u dirty_mask=%u deny_mask=%u obeys source and opcode", opcode, dirty_mask, deny_mask);
}

static void CheckRepeatedClamp(bool same) {
  BankAxiHarness h;
  h.Reset();
  constexpr uint64_t x = 0x4000, z = 0x4880;
  const uint64_t y = same ? x + 8 : x + 0x400;
  const auto healthy = MakeRaw64Line(0x5913);
  h.InitLine(z, healthy);
  SetL1Writeback(h.dut, 1, 0); SetDeniedWriteback(h.dut, 1, 0);
  auto first = h.DoA(0, x, 0, 0, 0, 0xab);
  auto next = h.DoA(0, y, 0, 1, 0, 0xcd, 3);
  SetL1Writeback(h.dut, 0, 0); SetDeniedWriteback(h.dut, 0, 0);
  auto peer_x = h.DoA(1, x, 0, 4, 0, 0, 0xff, true, true);
  auto peer_y = h.DoA(1, y, 0, 4, 0, 0, 0xff, true, true);
  const auto ar_before = h.ar_cnt, aw_before = h.aw_cnt;
  auto third = h.DoA(1, z, 0, 4, 0, 0, 0xff, true, true);
  AUDIT_CHECK(first.ok && first.denied && next.ok && next.denied && peer_x.ok && peer_x.denied && peer_x.corrupt &&
              peer_y.ok && peer_y.denied && peer_y.corrupt && !ar_before && !aw_before && third.ok &&
              third.denied == !same && third.corrupt == !same && h.ar_cnt == unsigned(same) &&
              LinesEqual(third.line, same ? healthy : MakeZeroLine()),
              "A-clamp: repeat_same_line=%d denied X/Y with no AXI and precise third-line policy", same);
}

static void CheckClampedDuringBackground(bool same, bool b_error, bool coincident) {
  BankAxiHarness h;
  h.Reset();
  constexpr uint64_t x = 0x5000, z = 0x5880;
  const uint64_t y = same ? x : x + 0x400;
  const auto fresh = MakeRaw64Line(0x3bac);
  h.InitLine(z, fresh);
  h.hold_b = true;
  h.inj_b_err = b_error;
  h.inj_b_resp = 3;
  const bool bg = AcceptDirtyC(h, 5, x, MakeRaw64Line(0x45ac));
  for (unsigned n = 0; n < 40 && !h.b_pending; ++n) h.Step();
  h.dut.tl_d_ready_i = 0;
  h.dut.tl_a_valid_i = 2;
  SetField(h.dut.tl_a_opcode_i, 3, 3, 0);
  SetField(h.dut.tl_a_size_i, 3, 3, 3);
  SetField(h.dut.tl_a_addr_i, 48, 48, y);
  SetField(h.dut.tl_a_mask_i, 8, 8, 255);
  SetL1Writeback(h.dut, 2, 0); SetDeniedWriteback(h.dut, 2, 0);
  h.hold_b = !coincident;
  EvaluateBank(h);
  const bool accepted = h.dut.tl_a_ready_o == 2;
  const bool b_at_a = h.dut.axi_bvalid_i && h.dut.axi_bready_o;
  h.Step(); h.dut.tl_a_valid_i = 0;
  SetL1Writeback(h.dut, 0, 0); SetDeniedWriteback(h.dut, 0, 0);
  bool stable = true;
  for (unsigned n = 0; n < 4; ++n) {
    EvaluateBank(h);
    stable &= h.dut.tl_d_valid_o && h.dut.tl_d_master_o == 1 && h.dut.tl_d_opcode_o == 0 &&
              h.dut.tl_d_denied_o && !h.dut.tl_d_corrupt_o && !h.dut.tl_d_data_o && !h.dut.axi_arvalid_o &&
              !h.dut.tl_b_valid_o && LinesEqual(GetW512(reinterpret_cast<uint32_t*>(&h.dut.tl_d_line_o)), MakeZeroLine());
    h.Step();
  }
  h.dut.tl_d_ready_i = 1; h.hold_b = false; h.Step(); h.DrainWb(18);
  const auto ar = h.ar_cnt, aw = h.aw_cnt;
  auto peer = h.DoA(1, y, 0, 4, 0, 0, 0xff, true, true);
  auto third = h.DoA(1, z, 0, 4, 0, 0, 0xff, true, true);
  const bool global = b_error && !same;
  AUDIT_CHECK(bg && accepted && b_at_a == coincident && stable && !ar && aw == 1 &&
              h.b_err_cnt == unsigned(b_error) && peer.ok && peer.denied && peer.corrupt &&
              third.ok && third.denied == global && third.corrupt == global && h.ar_cnt == unsigned(!global) &&
              LinesEqual(third.line, global ? MakeZeroLine() : fresh),
              "A-clamp: held background B same_line=%d error=%d coincident=%d keeps D stable and accounts for both lines", same, b_error, coincident);
}

static void RunWritebackContainmentCases() {
  for (unsigned opcode : {0U, 1U}) {
    CheckClampedOpcode(opcode, 1, 1);
    CheckClampedOpcode(opcode, 0, 1);
    CheckClampedOpcode(opcode, 1, 0);
  }
  CheckClampedOpcode(0, 1, 2);
  CheckClampedOpcode(3, 1, 1);
  CheckClampedOpcode(4, 1, 1);
  for (bool same : {false, true}) {
    CheckRepeatedClamp(same);
    for (bool error : {false, true})
      for (bool coincident : {false, true}) CheckClampedDuringBackground(same, error, coincident);
  }
  for (unsigned response : {0U, 2U, 3U}) {
    CheckTaggedPut(true, false, response, -1);
    CheckTaggedPut(false, false, response, -1);
    for (int beat : {0, 3, 7}) CheckTaggedPut(true, true, response, beat);
    CheckTaggedPut(false, true, response, 3);
  }
  CheckTaggedPutDbe();
  CheckDirtyRetry(false);
  CheckDirtyRetry(true);
  CheckSimultaneousTaggedErrors();
  CheckLookupCollision(true);
  CheckLookupCollision(false);
  for (uint8_t response : {0, 2, 3}) {
    CheckWritebackResponse(response);
    CheckSolicitedDirtyResponse(response);
  }
  CheckBackgroundQueue(false);
  CheckBackgroundQueue(true);
  CheckRefillAndDBackpressure();
}
