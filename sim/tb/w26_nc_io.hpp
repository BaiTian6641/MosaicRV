// SPDX-License-Identifier: Apache-2.0
// Included by tb_w24_top0_cluster_dma_coh.cpp in the two-hart audit build.
// Only the modeled slave and public sentinel injection pins drive the DUT.
// Internal observations below are read-only, sampled before the clock edge.

constexpr uint64_t kNcBase = 0x80021000, kIoBase = 0x80022000;
constexpr uint64_t kGuard = 0x67564534231201efULL;
constexpr uint64_t kPattern[2] = {0x91a2b3c4d5e6f780ULL, 0x8f9eadbccbdaf9c1ULL};
constexpr uint64_t kMail = 0x10020060;

uint64_t ByteMask(unsigned size) {
  return ~uint64_t(0) >> (64 - (8u << size));
}

struct NcOp {
  uint64_t addr, data;
  unsigned size, attr, hart, strb;
  bool write;
};

struct NcProbe {
  ClusterSim& sim;
  std::string inject;  // empty in the acceptance matrix
  bool sba = false, tripped = false;
  unsigned accepted = 0, completed = 0, faults = 0, protocol = 0;
  unsigned local_ret = 0, withdrawn_aw = 0, withdrawn_w = 0;
  unsigned dirty_put = 0, denied = 0;
  uint64_t retire_h1 = 0;
  uint64_t returned = 0;
  unsigned ar = 0, r = 0, aw = 0, w = 0, b = 0;
  unsigned ar_stall = 0, aw_stall = 0, w_stall = 0, r_delay = 0, b_delay = 0;
  unsigned aw_first = 0, w_first = 0, simultaneous = 0;
  unsigned ar_addr_bad = 0, aw_addr_bad = 0, ar_size_bad = 0, aw_size_bad = 0;
  unsigned rd_bad = 0, wr_bad = 0, lane_bad = 0;
  unsigned aw_wait = 0, w_wait = 0, ar_wait = 0, b_wait = 0, r_wait = 0;
  bool wr_live = false, got_aw = false, got_w = false, rd_live = false, got_ar = false;
  bool hold_aw = false, hold_w = false, hold_ar = false;
  bool allow_drain_aw = false, allow_drain_w = false;
  bool active = false;
  uint64_t aw_addr = 0, w_data = 0, r_data = 0;
  unsigned aw_id = 0, w_strb = 0, r_id = 0;
  unsigned id() const { return sba ? 15 : 14; }
  NcOp op{};
  std::vector<NcOp> requests;
  using Ax = std::tuple<uint64_t, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned>;
  using Payload = std::tuple<uint64_t, unsigned, unsigned>;
  Ax prev_ar{}, prev_aw{};
  Payload prev_w{};

  explicit NcProbe(ClusterSim& s) : sim(s) {
    sim.device = [this](bool& dr, bool& dw) { Step(dr, dw); };
  }
  ~NcProbe() { sim.device = {}; }
  NcProbe(const NcProbe&) = delete;
  NcProbe& operator=(const NcProbe&) = delete;

  void Step(bool& dr, bool& dw) {
    auto& d = *sim.dut;
#define NC_OBS(signal) d.rootp->w4_cluster_top__DOT__##signal
    // Independent finite pauses on all five channels, including W before AW.
    if (!rd_live && d.m_axi_arvalid_o && d.m_axi_arid_o == id()) {
      rd_live = true;
      ar_wait = 1 + (ar % 5);
    }
    if (!wr_live && (d.m_axi_awvalid_o || d.m_axi_wvalid_o) && d.m_axi_awid_o == id()) {
      wr_live = true;
      unsigned order = aw % 3;
      if (inject == "after_w") order = 1;
      aw_wait = order == 0 ? 1 : order == 1 ? 6 : 3;
      w_wait  = order == 0 ? 6 : order == 1 ? 1 : 3;
    }
    dr = rd_live;
    dw = wr_live;
    if (dr) {
      d.m_axi_arready_i = !got_ar && !ar_wait;
      d.m_axi_rvalid_i = got_ar && !r_wait;
      d.m_axi_rdata_i = r_data;
      d.m_axi_rid_i = r_id;
      d.m_axi_rresp_i = inject == "wait_r_err" ? 2 : 0;
      d.m_axi_rlast_i = 1;
    }
    if (dw) {
      d.m_axi_awready_i = !got_aw && !aw_wait;
      d.m_axi_wready_i = !got_w && !w_wait;
      d.m_axi_bvalid_i = got_aw && got_w && !b_wait;
      d.m_axi_bid_i = aw_id;
      d.m_axi_bresp_i = inject == "wait_b_err" ? 3 : 0;
    }
    const bool maintenance = sba ? (NC_OBS(cm_src_q) == 6 && NC_OBS(cm_state_q) == 1)
                                 : NC_OBS(nc_state_q) == 1;
    d.sentinel_inj_en_i = 0;
    if (!tripped && !inject.empty() &&
        (inject == "before" || inject == "read_before" ||
         (inject == "dirty" && d.mailbox0_o) ||
         (inject == "maintenance" && maintenance) ||
         (inject == "before_offer" && wr_live) ||
         (inject == "held" && hold_aw && hold_w) ||
         (inject == "after_aw" && got_aw && !got_w) ||
         (inject == "after_w" && got_w && !got_aw) ||
         ((inject == "wait_b" || inject == "wait_b_err") && got_aw && got_w) ||
         ((inject == "wait_r" || inject == "wait_r_err") && got_ar) ||
         (inject == "at_grant" && (sba ? NC_OBS(cm_state_q) == 9 : NC_OBS(nc_state_q) == 2)))) {
      d.sentinel_inj_en_i = 1;
      tripped = true;
      // Committed-Offer Drain Contract (Option 1): ONLY channels already
      // offered before clamp may finish their external handshake; no newly
      // offered AW/W is ever permitted once sentinel clamp trips.
      allow_drain_aw = hold_aw;
      allow_drain_w  = hold_w;
    }
    d.eval();
    if (d.retire_valid_obs_o & 2)
      retire_h1 = uint64_t(d.retire_pc_obs_o[2]) | (uint64_t(d.retire_pc_obs_o[3]) << 32);
    if ((d.tlc_put_fire_obs_o & d.tlc_dirty_wb_obs_o & 1) &&
        (d.tlc_a_address_obs_o[0] & ~63u) == kNcBase) {
      ++dirty_put;
      denied += (d.tlc_deny_dirty_wb_obs_o & 1);
    }
    if (tripped && (!d.cluster_bus_clamp_o ||
                    (d.m_axi_awvalid_o && !allow_drain_aw) ||
                    (d.m_axi_wvalid_o  && !allow_drain_w))) ++protocol;
    if ((NC_OBS(core_dmem_clamp_rsp_q) & NC_OBS(core_dmem_rsp_ready)) & 1) ++local_ret;
    const unsigned take = NC_OBS(nc_core_req_valid_c) & NC_OBS(nc_core_req_ready_w);
    const unsigned ret = NC_OBS(nc_core_rsp_valid_w) & NC_OBS(nc_core_rsp_ready_c);
    if (sba) {
      if (NC_OBS(sba_req_valid_w) && NC_OBS(sba_req_ready_c)) ++accepted;
      if (NC_OBS(sba_rsp_valid_c) && NC_OBS(sba_rsp_ready_w)) {
        ++completed;
        faults += NC_OBS(sba_rsp_err_c);
        returned = NC_OBS(sba_rsp_rdata_c);
      }
    } else {
      if (take) {
        const unsigned h = take == 1 ? 0 : 1;
        if (take == 3 || active) ++protocol;
        active = true;
        ++accepted;
        op = {NC_OBS(core_dmem_req_addr)[h], NC_OBS(core_dmem_req_wdata)[h],
              NC_OBS(core_dmem_req_size)[h], NC_OBS(core_dmem_req_pbmt)[h],
              h, NC_OBS(core_dmem_req_wstrb)[h], bool(NC_OBS(core_dmem_req_we) & take)};
        requests.push_back(op);
      }
      if (ret) {
        if (!active || ret != (1u << op.hart)) ++protocol;
        active = false;
        ++completed;
        faults += (NC_OBS(nc_core_rsp_fault_w) & ret) != 0;
        returned = NC_OBS(nc_core_rsp_rdata_w)[op.hart];
      }
    }
#undef NC_OBS
    const Ax addr_r{d.m_axi_araddr_o,d.m_axi_arsize_o,d.m_axi_arlen_o,d.m_axi_arcache_o,
                    d.m_axi_arid_o,d.m_axi_arburst_o,d.m_axi_arlock_o,d.m_axi_arprot_o,d.m_axi_arqos_o};
    const Ax addr_w{d.m_axi_awaddr_o,d.m_axi_awsize_o,d.m_axi_awlen_o,d.m_axi_awcache_o,
                    d.m_axi_awid_o,d.m_axi_awburst_o,d.m_axi_awlock_o,d.m_axi_awprot_o,d.m_axi_awqos_o};
    const Payload payload{d.m_axi_wdata_o,d.m_axi_wstrb_o,d.m_axi_wlast_o};
    if (hold_ar && (!d.m_axi_arvalid_o || addr_r != prev_ar)) ++protocol;
    if (hold_aw && (!d.m_axi_awvalid_o || addr_w != prev_aw)) ++protocol;
    if (hold_w && (!d.m_axi_wvalid_o || payload != prev_w)) ++protocol;
    withdrawn_aw += hold_aw && !d.m_axi_awvalid_o;
    withdrawn_w += hold_w && !d.m_axi_wvalid_o;
    hold_ar = dr && d.m_axi_arvalid_o && !d.m_axi_arready_i;
    hold_aw = dw && d.m_axi_awvalid_o && !d.m_axi_awready_i;
    hold_w = dw && d.m_axi_wvalid_o && !d.m_axi_wready_i;
    prev_ar = addr_r; prev_aw = addr_w; prev_w = payload;
    ar_stall += hold_ar; aw_stall += hold_aw; w_stall += hold_w;
    const Ax expect{op.addr, op.size, 0, op.attr == 1 ? 2u : 0u, 14, 1, 0, 0, 0};
    if (dr) {
      if (ar_wait) --ar_wait;
      if (r_wait) { --r_wait; ++r_delay; }
      if (d.m_axi_arvalid_o && d.m_axi_arready_i) {
        if (!sba && (!active || op.write || addr_r != expect)) ++rd_bad;
        ar_addr_bad += d.m_axi_araddr_o != op.addr;
        ar_size_bad += d.m_axi_arsize_o != op.size;
        const auto addr = d.m_axi_araddr_o;
        const unsigned size = d.m_axi_arsize_o;
        const unsigned offset = addr & 7;
        if (inject.empty())
          std::printf("BUS ch=AR h=%u pbmt=%u req=%llx size=%u addr=%llx axsize=%u len=%u cache=%u\n",
                      op.hart, op.attr, (unsigned long long)op.addr, op.size, (unsigned long long)addr,
                      size, d.m_axi_arlen_o, d.m_axi_arcache_o);
        if (size > 3 || (offset & ((1u << size) - 1))) ++protocol;
        const uint64_t mask = size <= 3 ? ByteMask(size) << (8 * offset) : 0;
        // Inactive bytes are deliberately unrelated to neighboring RAM.
        const uint64_t poison = (ar & 1) ? 0x5a5a5a5a5a5a5a5aULL : 0xa5a5a5a5a5a5a5a5ULL;
        r_data = (sim.RamRead64(addr & ~7ULL) & mask) | (poison & ~mask);
        r_id = d.m_axi_arid_o;
        r_wait = 2 + (ar++ % 5);
        got_ar = true;
      }
      if (d.m_axi_rvalid_i && d.m_axi_rready_o) {
        ++r; got_ar = rd_live = false;
      }
    }
    if (dw) {
      if (aw_wait) --aw_wait;
      if (w_wait) --w_wait;
      if (b_wait) { --b_wait; ++b_delay; }
      const bool af = d.m_axi_awvalid_o && d.m_axi_awready_i;
      const bool wf = d.m_axi_wvalid_o && d.m_axi_wready_i;
      if (af) {
        if (!sba && (!active || !op.write || addr_w != expect)) ++wr_bad;
        aw_addr_bad += d.m_axi_awaddr_o != op.addr;
        aw_size_bad += d.m_axi_awsize_o != op.size;
        aw_addr = d.m_axi_awaddr_o; aw_id = d.m_axi_awid_o;
        if (inject.empty())
          std::printf("BUS ch=AW h=%u pbmt=%u req=%llx size=%u addr=%llx axsize=%u len=%u cache=%u\n",
                      op.hart, op.attr, (unsigned long long)op.addr, op.size, (unsigned long long)aw_addr,
                      d.m_axi_awsize_o, d.m_axi_awlen_o, d.m_axi_awcache_o);
        ++aw; got_aw = true; allow_drain_aw = false;
      }
      if (wf) {
        w_data = d.m_axi_wdata_o; w_strb = d.m_axi_wstrb_o;
        if (inject.empty())
          std::printf("BUS ch=W h=%u pbmt=%u req=%llx size=%u strb=%02x data=%016llx\n",
                      op.hart, op.attr, (unsigned long long)op.addr, op.size,
                      w_strb, (unsigned long long)w_data);
        if (!d.m_axi_wlast_o) ++protocol;
        if (!sba && (op.size > 3 || !op.write || !active ||
            w_strb != op.strb || ((w_data ^ op.data) & (ByteMask(op.size) << (8 * (op.addr & 7)))))) ++lane_bad;
        ++w; got_w = true; allow_drain_w = false;
      }
      if ((af || wf) && got_aw && got_w) {
        if (af && wf) ++simultaneous;
        else if (af) ++w_first;
        else ++aw_first;
        sim.RamWrite64(aw_addr & ~7ULL, w_data, w_strb);
        b_wait = 2 + (aw % 5);
      }
      if (d.m_axi_bvalid_i && d.m_axi_bready_o) {
        ++b; got_aw = got_w = wr_live = false;
      }
    }
  }
};


void NcPageTables(ClusterSim& s) {
  std::fill(s.ram.begin(), s.ram.end(), 0);
  constexpr uint64_t pt = 0x80018000;
  s.RamWrite64(pt, MakePte(pt + 0x1000, kPteV));
  s.RamWrite64(pt + 0x1010, MakePte(pt + 0x2000, kPteV));
  s.RamWrite64(pt + 0x2000, MakePte(pt + 0x3000, kPteV));
  const uint64_t rw = kPteV | kPteR | kPteW | kPteA | kPteD;
  s.RamWrite64(pt + 0x1000, MakePte(0, rw | kPtePbmtIo));
  for (unsigned i = 0; i < 64; ++i) {
    uint64_t pa = kRamBase + i * 4096;
    s.RamWrite64(pt + 0x3000 + 8 * i, MakePte(pa, rw | (pa == kNcBase ? kPtePbmtNc :
                                                    pa == kIoBase ? kPtePbmtIo : kPteX)));
  }
  RvBuf boot{&s.ram, kRamBase};
  boot.W(RvBuf::Csrrs(A0, kCsrMhartid, X0));
  boot.W(RvBuf::Beq(A0, X0, 8));
  boot.W(RvBuf::Jal(X0, 0x4000 - 8));
  boot.W(RvBuf::Jal(X0, 0x100 - 12));
}

void EnterNc(RvBuf& b, unsigned h) {
  const uint64_t entry = b.pc + 0x100;
  b.Li32(T0, kRamBase + 0x9000 + 0x400 * h);
  b.W(RvBuf::Csrrw(X0, kCsrMtvec, T0));
  b.Li64(T0, T1, 0x3fffffffffffffffULL);
  b.W(RvBuf::Csrrw(X0, kCsrPmpaddr0, T0));
  b.Li32(T0, 15);
  b.W(RvBuf::Csrrw(X0, kCsrPmpcfg0, T0));
  b.Li64(T0, T1, 1ULL << 62);
  b.W(RvBuf::Csrrw(X0, kCsrMenvcfg, T0));
  b.Li64(T0, T1, (9ULL << 60) | (0x80018000 >> 12));
  b.W(RvBuf::Csrrw(X0, kCsrSatp, T0));
  b.W(RvBuf::SfenceVma());
  b.Li32(T0, 0x800);
  b.W(RvBuf::Csrrw(X0, kCsrMstatus, T0));
  b.Li32(T0, entry);
  b.W(RvBuf::Csrrw(X0, kCsrMepc, T0));
  b.W(RvBuf::Mret());
  b.pc = entry;
  b.Li32(S0, kNcBase);
  b.Li32(S1, kIoBase);
  b.Li32(S2, kMail);
}

template <typename Fn>
void ForLanes(Fn action) {
  for (unsigned attr = 1; attr <= 2; ++attr) {
    unsigned slot = 0;
    for (unsigned size = 0; size < 4; ++size)
      for (unsigned lane = 0; lane < 8; lane += 1u << size)
        action(attr, size, lane, 8 * slot++ + lane);
  }
}

void RunNcLanes(ClusterSim& s) {
  NcPageTables(s);
  for (unsigned h = 0; h < 2; ++h) {
    RvBuf b{&s.ram, kRamBase + (h ? 0x4000 : 0x100)};
    EnterNc(b, h);
    b.Li64(T0, T1, kPattern[h]);
    ForLanes([&](unsigned attr, unsigned size, unsigned, unsigned off) {
      const unsigned imm = off + h * 256;
      s.RamWrite64((attr == 1 ? kNcBase : kIoBase) + (imm & ~7u), kGuard);
      b.W(RvBuf::EncS(imm, T0, attr == 1 ? S0 : S1, size, 0x23));
    });
    // Separate MMIO barriers keep speculative polling out of the device counts.
    b.W(RvBuf::Fence());
    b.Li32(T0, 1);
    b.W(RvBuf::Sd(T0, S2, 16 + 8 * h));
    b.W(RvBuf::Ld(T1, S2, 16 + 8 * (1 - h)));
    b.W(RvBuf::Beq(T1, X0, -4));
    b.W(RvBuf::Fence());
    ForLanes([&](unsigned attr, unsigned size, unsigned, unsigned off) {
      const unsigned imm = off + (1 - h) * 256;
      const unsigned rs = attr == 1 ? S0 : S1;
      const uint64_t mask = ByteMask(size);
      // Every pattern has the sign bit set at each subword width. A mismatch
      // spins at that comparison, so two wrong values cannot cancel out.
      b.W(RvBuf::EncI(imm, rs, size == 3 ? 3 : 4 + size, T0, 0x03));
      b.Li64(T2, T1, kPattern[1-h] & mask);
      b.W(RvBuf::Bne(T0, T2, 0));
      if (size != 3) {
        b.W(RvBuf::EncI(imm, rs, size, T0, 0x03));
        b.Li64(T2, T1, kPattern[1-h] | ~mask);
        b.W(RvBuf::Bne(T0, T2, 0));
      }
    });
    b.W(RvBuf::Fence());
    b.Li32(T0, 0x600d + h);
    b.W(RvBuf::Sd(T0, S2, 8 * h));
    b.W(RvBuf::Jal(X0, 0));
  }
  s.Reset();
  NcProbe dev(s);
  for (int n = 0; n < 80000 && (!s.dut->mailbox0_o || !s.dut->mailbox1_o); ++n) s.Tick();
  for (int n = 0; n < 128; ++n) s.Tick();
  if (!s.dut->mailbox0_o || !s.dut->mailbox1_o) s.DumpDbg("lanes");
  CheckEq(s.dut->mailbox0_o, 0x600d, "hart 0 checked every hart 1 store");
  CheckEq(s.dut->mailbox1_o, 0x600e, "hart 1 checked every hart 0 store");
  unsigned rows = 0;
  for (unsigned h = 0; h < 2; ++h) {
    ForLanes([&](unsigned attr, unsigned size, unsigned lane, unsigned off) {
      const uint64_t addr = (attr == 1 ? kNcBase : kIoBase) + 256 * h + off;
      const uint64_t mask = ByteMask(size) << (8 * lane);
      const uint64_t expect = (kGuard & ~mask) | ((kPattern[h] << (8 * lane)) & mask);
      unsigned writes = 0, reads = 0;
      for (const auto& req : dev.requests) {
        if (req.addr != addr || req.attr != attr || req.size != size) continue;
        if (req.write && req.hart == h && req.strb == (((1u << (1u << size)) - 1) << lane) &&
            ((req.data ^ expect) & mask) == 0) ++writes;
        if (!req.write && req.hart != h) ++reads;
      }
      const uint64_t data = s.RamRead64(addr & ~7ULL);
      const bool ok = writes == 1 && reads == (size == 3 ? 1u : 2u) && data == expect;
      std::printf("LANE writer=%u pbmt=%u size=%u lane=%u addr=%llx writes=%u reads=%u data=%016llx ok=%u\n",
                  h, attr, size, lane, (unsigned long long)addr, writes, reads, (unsigned long long)data, ok);
      rows += ok;
    });
  }
  std::fflush(stdout);
  Check(rows == 60, "all 60 writer / PBMT / naturally aligned lane combinations");
  Check(dev.accepted == 176 && dev.completed == 176 && !dev.faults && !dev.active, "one response each");
  Check(dev.ar == 116 && dev.r == 116 && dev.aw == 60 && dev.w == 60 && dev.b == 60, "AXI counts");
  Check(!dev.rd_bad, "ARADDR ARSIZE ARLEN ARCACHE ARID ARBURST");
  Check(!dev.wr_bad, "AWADDR AWSIZE AWLEN AWCACHE AWID AWBURST");
  Check(!dev.lane_bad && !dev.protocol && !s.dut->cluster_bus_clamp_o, "payload stability and lanes");
  Check(dev.aw_first == 20 && dev.w_first == 20 && dev.simultaneous == 20, "all AW/W orders");
  Check(dev.ar_stall && dev.aw_stall && dev.w_stall && dev.r_delay && dev.b_delay, "all pauses observed");
  std::printf("MATRIX rows=%u in=%u out=%u faults=%u ar=%u r=%u aw=%u w=%u b=%u ar_bad=%u aw_bad=%u ar_addr_bad=%u aw_addr_bad=%u ar_size_bad=%u aw_size_bad=%u lane_bad=%u protocol=%u ar_stall=%u aw_stall=%u w_stall=%u r_delay=%u b_delay=%u aw_first=%u w_first=%u same=%u cycles=%llu\n",
              rows,dev.accepted,dev.completed,dev.faults,dev.ar,dev.r,dev.aw,dev.w,dev.b,dev.rd_bad,
              dev.wr_bad,dev.ar_addr_bad,dev.aw_addr_bad,dev.ar_size_bad,dev.aw_size_bad,dev.lane_bad,dev.protocol,dev.ar_stall,dev.aw_stall,dev.w_stall,dev.r_delay,
              dev.b_delay,dev.aw_first,dev.w_first,dev.simultaneous,(unsigned long long)s.cycle);
}

// Use the actual trap path, not a bus-only test: a split into two aligned
// windows would be indistinguishable from normal accesses at the cluster.
void RunNcMisaligned(ClusterSim& s) {
  NcPageTables(s);
  for (unsigned h = 0; h < 2; ++h) {
    RvBuf b{&s.ram, kRamBase + (h ? 0x4000 : 0x100)};
    EnterNc(b, h);
    b.Li32(S4, 0);
    b.Li64(T3, T4, kPattern[h]);
    // Same physical RAM PMA, no PBMT override: retain a split within one line.
    b.Li32(S3, 0x80020000 + 128 * h);
    b.W(RvBuf::Sd(T3, S3, 5));
    b.W(RvBuf::Fence());
    b.W(RvBuf::Ld(A1, S3, 5));
    b.W(RvBuf::Bne(A1, T3, 0));
    const unsigned base = h ? S1 : S0;
    for (unsigned size = 1; size <= 3; ++size)
      for (unsigned lane = 1; lane < 8; ++lane) {
        if (!(lane & ((1u << size) - 1))) continue;
        for (bool write : {false, true}) {
          b.W(RvBuf::Addi(S5, base, lane));
          b.W(RvBuf::Addi(S6, X0, write ? 6 : 4));
          b.W((S7 << 7) | 0x17);  // AUIPC S7, 0
          b.W(RvBuf::Addi(S7, S7, 8));
          b.W(write ? RvBuf::EncS(lane, T3, base, size, 0x23)
                    : RvBuf::EncI(lane, base, size, A1, 0x03));
          b.W(RvBuf::Fence());
        }
      }
    b.W(RvBuf::Addi(S4, S4, 0x100));
    b.W(RvBuf::Sd(S4, S2, 8 * h));
    b.W(RvBuf::Jal(X0, 0));
    b.pc = kRamBase + 0x9000 + 0x400 * h;
    b.W(RvBuf::Csrrs(T0, kCsrMcause, X0));
    b.W(RvBuf::Bne(T0, S6, 0));
    b.W(RvBuf::Csrrs(T0, 0x343, X0));  // mtval
    b.W(RvBuf::Bne(T0, S5, 0));
    b.W(RvBuf::Csrrs(T0, kCsrMepc, X0));
    b.W(RvBuf::Bne(T0, S7, 0));
    b.W(RvBuf::Addi(T0, T0, 4));
    b.W(RvBuf::Csrrw(X0, kCsrMepc, T0));
    b.W(RvBuf::Addi(S4, S4, 1));
    b.W(RvBuf::Mret());
  }
  s.Reset();
  NcProbe dev(s);
  for (unsigned i = 0; i < 40000 && (!s.dut->mailbox0_o || !s.dut->mailbox1_o); ++i) s.Tick();
  if (!s.dut->mailbox0_o || !s.dut->mailbox1_o) s.DumpDbg("misaligned");
  CheckEq(s.dut->mailbox0_o, 0x122, "NC: 34 traps and PMA split");
  CheckEq(s.dut->mailbox1_o, 0x122, "IO: 34 traps and PMA split");
  Check(!dev.accepted && !dev.ar && !dev.aw && !dev.w, "no device traffic for misalignment");
  std::printf("MISALIGN m0=%llu m1=%llu in=%u ar=%u aw=%u w=%u\n",
              (unsigned long long)s.dut->mailbox0_o,(unsigned long long)s.dut->mailbox1_o,
              dev.accepted,dev.ar,dev.aw,dev.w);
}

// A diagnostic, not a waiver. Observe actual AXI and DM handshakes through a
// sticky sentinel trip. Never drive internal state or manufacture a completion.
void RunNcClamp(ClusterSim& s, bool sba, const std::string& phase) {
  const bool read = phase == "wait_r" || phase == "wait_r_err" || phase == "read_before";
  NcPageTables(s);
  RvBuf b{&s.ram, kRamBase + 0x4000};
  b.W(RvBuf::Jal(X0, 0));
  b.pc = kRamBase + 0x100;
  if (!sba) {
    EnterNc(b, 0);
    b.Li32(T0, 0x56);
    b.W(read ? RvBuf::Lbu(T1, S0, 5) : RvBuf::Sb(T0, S0, 5));
    b.W(RvBuf::Fence());
  }
  b.W(RvBuf::Jal(X0, 0));
  s.RamWrite64(kNcBase, kGuard);
  s.Reset();
  s.dut->ras_mode_i = 3;
  NcProbe dev(s);
  dev.sba = sba;
  dev.inject = phase;
  if (sba) {
    s.JtagInitDmi();
    s.DmiTxn(0x38, (3u << 17) | (read ? (1u << 20) : 0), 2);
    s.DmiTxn(0x3a, 0, 2);
    s.DmiTxn(0x39, kNcBase, 2);
    if (!read) {
      s.DmiTxn(0x3d, 0x81726354, 2);
      s.DmiTxn(0x3c, 0x56473829, 2);
    }
  }
  for (unsigned i = 0; i < 8000 && !dev.tripped; ++i) s.Tick();
  for (unsigned i = 0; i < (phase == "before" || phase == "read_before" ? 4000u : 512u); ++i)
    s.Tick();
  const uint32_t sbcs = sba ? s.DmiTxn(0x38, 0, 1) : 0;
  const bool clamp = dev.tripped && s.dut->sentinel_fault_o && s.dut->cluster_bus_clamp_o;
  const bool refused = phase == "before" || phase == "maintenance" ||
                       phase == "at_grant" || phase == "before_offer";
  const bool fault = refused || phase == "wait_r_err" || phase == "wait_b_err";
  const bool local = phase == "before" && !sba;
  const uint64_t read_mask = sba ? ~0ULL : 0xffULL << 40;
  const unsigned busy = (sbcs >> 21) & 1, err = (sbcs >> 12) & 7;
  const uint64_t stored = sba ? 0x8172635456473829ULL : (kGuard & ~read_mask) | (0x56ULL << 40);
  const bool ok = clamp && dev.accepted == !local && dev.completed == !local &&
                  dev.local_ret == local && dev.faults == (fault && !local) && !dev.protocol &&
                  !busy && (!sba || err == (fault ? 2u : 0u)) &&
                  dev.ar == read && dev.r == read && dev.aw == (!read && !refused) &&
                  dev.w == dev.aw && dev.b == dev.aw &&
                  (!read || fault || !((dev.returned ^ kGuard) & read_mask)) &&
                  s.RamRead64(kNcBase) == (read || refused ? kGuard : stored);
  std::printf("CLAMP src=%s phase=%s trip=%u in=%u out=%u local=%u fault=%u ar=%u r=%u aw=%u w=%u b=%u drop_aw=%u drop_w=%u protocol=%u busy=%u err=%u ok=%u\n",
              sba ? "SBA" : "NC",phase.c_str(),clamp,dev.accepted,dev.completed,dev.local_ret,
              dev.faults,dev.ar,dev.r,dev.aw,dev.w,dev.b,dev.withdrawn_aw,dev.withdrawn_w,
              dev.protocol,busy,err,ok);
  std::fflush(stdout);
  Check(ok, std::string(sba ? "SBA " : "NC ") + phase);
}

// WB owner, PBMT peer and debug master all name the same physical line.
// The owner observes NEW before marking its private write ready. The host
// observes OLD in backing memory. No forbidden mailbox writes after clamp.
void RunNcDirtyRead(ClusterSim& s, bool clamp) {
  NcPageTables(s);
  s.RamWrite64(kNcBase, kGuard);
  RvBuf owner{&s.ram, kRamBase + 0x100}, peer{&s.ram, kRamBase + 0x4000};
  owner.Li32(S0, kNcBase);
  owner.W(RvBuf::Ld(T0, S0, 0));
  owner.Li64(T1, T2, kPattern[0]);
  owner.W(RvBuf::Sd(T1, S0, 0));
  owner.W(RvBuf::Fence());
  owner.W(RvBuf::Ld(T0, S0, 0));
  owner.W(RvBuf::Bne(T0, T1, 0));
  owner.Li32(S2, kMail);
  owner.Li32(T0, 1);
  owner.W(RvBuf::Sd(T0, S2, 0));
  owner.W(RvBuf::Jal(X0, 0));
  EnterNc(peer, 1);
  peer.W(RvBuf::Ld(T0, S2, 0));
  peer.W(RvBuf::Beq(T0, X0, -4));
  peer.W(RvBuf::Fence());
  const uint64_t load_pc = peer.pc;
  peer.W(RvBuf::Ld(A1, S0, 0));
  peer.Li64(T1, T2, kPattern[0]);
  peer.W(RvBuf::Bne(A1, T1, 0));
  const uint64_t good_pc = peer.pc;
  peer.W(RvBuf::Jal(X0, 0));
  peer.pc = kRamBase + 0x9400;
  peer.W(RvBuf::Csrrs(T0, kCsrMcause, X0));
  peer.Li32(T1, 5);
  peer.W(RvBuf::Bne(T0, T1, 0));
  peer.W(RvBuf::Csrrs(T0, kCsrMepc, X0));
  peer.Li32(T1, load_pc);
  peer.W(RvBuf::Bne(T0, T1, 0));
  const uint64_t fault_pc = peer.pc;
  peer.W(RvBuf::Jal(X0, 0));
  s.Reset();
  s.dut->ras_mode_i = 3;
  NcProbe dev(s);
  dev.inject = clamp ? "dirty" : "clean";
  for (unsigned i=0; i<12000 && !s.dut->mailbox0_o; ++i) s.Tick();
  const bool owner_ok = s.dut->mailbox0_o == 1 && s.RamRead64(kNcBase) == kGuard;
  for (unsigned i=0; i<12000 && !dev.completed; ++i) s.Tick();
  for (unsigned i=0; i<512; ++i) s.Tick();
  const unsigned nc_ar = dev.ar, nc_fault = dev.faults;
  const uint64_t nc_data = dev.returned;
  const bool peer_ok = dev.accepted == 1 && dev.completed == 1 && nc_ar == !clamp &&
                       nc_fault == clamp && dev.retire_h1 == (clamp ? fault_pc : good_pc);
  dev.sba = true;
  s.JtagInitDmi();
  const auto dbg_data = s.SbaRead64(kNcBase);
  const auto sbcs = s.DmiTxn(0x38, 0, 1);
  const unsigned busy = (sbcs >> 21) & 1, err = (sbcs >> 12) & 7;
  const bool ok = owner_ok && peer_ok && dev.dirty_put == 8 && dev.denied == (clamp ? 8u : 0u) &&
                  dev.tripped == clamp && bool(s.dut->cluster_bus_clamp_o) == clamp &&
                  dev.completed == 2 && dev.accepted == 2 && dev.faults == 2u * clamp &&
                  dev.ar == 2u * !clamp && !busy && err == (clamp ? 2u : 0u) && !dev.protocol &&
                  s.RamRead64(kNcBase) == (clamp ? kGuard : kPattern[0]) &&
                  (clamp || (dbg_data == kPattern[0] && nc_data == kPattern[0]));
  std::printf("DIRTY clamp=%u owner=%u put=%u deny=%u nc_ar=%u nc_fault=%u nc_data=%016llx pc=%llx sba_ar=%u busy=%u err=%u sba_data=%016llx ok=%u\n",
              clamp,owner_ok,dev.dirty_put,dev.denied,nc_ar,nc_fault,(unsigned long long)nc_data,
              (unsigned long long)dev.retire_h1,dev.ar-nc_ar,busy,err,(unsigned long long)dbg_data,ok);
  std::fflush(stdout);
  Check(ok, "PBMT peer and SBA respect dirty owner or quarantine");
}

int RunNcAudit(ClusterSim& sim, const std::string& mode) {
  if (mode == "--nc-lanes") RunNcLanes(sim);
  else if (mode == "--nc-misaligned") RunNcMisaligned(sim);
  else if (mode == "--clamp-dirty") {
    RunNcDirtyRead(sim, false);
    RunNcDirtyRead(sim, true);
  }
  else if (mode == "--clamp-local" || mode == "--clamp-flight") {
    for (bool dbg : {false, true}) {
      if (mode == "--clamp-local") {
        for (const char* phase : {"before","maintenance","at_grant","before_offer","read_before",
                                  "wait_r","wait_b","wait_r_err","wait_b_err"})
          RunNcClamp(sim, dbg, phase);
      } else {
        for (const char* phase : {"held","after_aw","after_w"}) RunNcClamp(sim, dbg, phase);
      }
    }
  } else return 2;
  std::printf("NC checks=%d failures=%d\n", g_pass, g_fail);
  return g_fail ? 1 : 0;
}
