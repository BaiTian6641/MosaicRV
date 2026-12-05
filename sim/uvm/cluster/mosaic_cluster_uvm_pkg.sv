// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/cluster/mosaic_cluster_uvm_pkg.sv
//
// Self-contained IEEE 1800.2-aligned SystemVerilog UVM Base Package for
// MosaicRV Wave 23 Track 23-B (Cluster Coherence Litmus, Bus/IRQ/Debug,
// and DCLS/TMR/Coh-Sentinel Fault-Injection Verification on Verilator 5.052).
//
// Contents:
//   1. IEEE 1800.2 UVM Reporting, Phased Lifecycle, Factory/Hierarchy:
//      uvm_object, uvm_sequence_item, uvm_sequence, uvm_component,
//      uvm_sequencer, uvm_driver, uvm_monitor, uvm_scoreboard, uvm_agent,
//      uvm_env, uvm_test, uvm_root, uvm_tlm_analysis_port, uvm_report_server.
//   2. Deterministic Constrained-Random PRNG (`uvm_rng`) + Typed UVM
//      Sequence Items for all 3 Cluster Verification Suites.
//   3. Live Functional Cross-Coverage Collector (`cluster_cov_collector`)
//      spanning 239 hardware cross-bins across Coherence/MoXOR (94 bins),
//      Bus/IRQ/Debug (71 bins), and DCLS/TMR/Sentinel (74 bins), emitting
//      `cluster_uvm_coverage.json`.
//   4. Non-Vacuous Negative-Control Proof Hooks (`uvm_sva_fail` &
//      `uvm_sb_fail` routing to `neg_ctrl_caught_mask` under `--negative-control`).
// ============================================================================

`ifndef MOSAIC_CLUSTER_UVM_PKG_SV_
`define MOSAIC_CLUSTER_UVM_PKG_SV_

package mosaic_cluster_uvm_pkg;

  // ==========================================================================
  // 1. IEEE 1800.2 UVM Enumerations & Reporting Server
  // ==========================================================================
  typedef enum int unsigned {
    UVM_INFO    = 0,
    UVM_WARNING = 1,
    UVM_ERROR   = 2,
    UVM_FATAL   = 3
  } uvm_severity_e;

  typedef enum int unsigned {
    UVM_NONE   = 0,
    UVM_LOW    = 100,
    UVM_MEDIUM = 200,
    UVM_HIGH   = 300,
    UVM_DEBUG  = 500
  } uvm_verbosity_e;

  typedef enum int unsigned {
    UVM_PHASE_BUILD          = 0,
    UVM_PHASE_CONNECT        = 1,
    UVM_PHASE_END_OF_ELAB    = 2,
    UVM_PHASE_START_OF_SIM   = 3,
    UVM_PHASE_RUN            = 4,
    UVM_PHASE_EXTRACT        = 5,
    UVM_PHASE_CHECK          = 6,
    UVM_PHASE_REPORT         = 7,
    UVM_PHASE_FINAL          = 8
  } uvm_phase_e;

  // Negative-control fault channels (6 distinct protocol/safety fault classes)
  localparam int unsigned NEG_CTRL_NUM_PROBES = 6;
  localparam int unsigned NEG_SWMR_VIOL       = 0;
  localparam int unsigned NEG_AXI4_VALID_DROP = 1;
  localparam int unsigned NEG_TLC_VALID_DROP  = 2;
  localparam int unsigned NEG_MOXOR_CORRUPT   = 3;
  localparam int unsigned NEG_DCLS_ESC_STORE  = 4;
  localparam int unsigned NEG_TMR_BYPASS      = 5;

  class uvm_report_server;
    int unsigned info_cnt;
    int unsigned warn_cnt;
    int unsigned error_cnt;
    int unsigned fatal_cnt;
    int unsigned sva_eval_cnt;
    int unsigned active_sva_eval_cnt;
    int unsigned monitor_tick_cnt;
    int unsigned sva_viol_cnt;
    int unsigned sb_check_cnt;
    /* verilator lint_off UNUSEDSIGNAL */
    int unsigned txn_total_cnt;
    int unsigned txn_coh_cnt;
    int unsigned txn_bus_cnt;
    int unsigned txn_dcls_cnt;
    int unsigned seeds_executed;
    /* verilator lint_on UNUSEDSIGNAL */

    uvm_verbosity_e max_verbosity;

    // Negative-control proof state
    bit          neg_ctrl_active;
    int unsigned neg_ctrl_probe_id;
    logic [NEG_CTRL_NUM_PROBES-1:0] neg_ctrl_caught_mask;
    int unsigned neg_ctrl_kills;

    static uvm_report_server m_inst = null;

    function new();
      info_cnt             = 0;
      warn_cnt             = 0;
      error_cnt            = 0;
      fatal_cnt            = 0;
      sva_eval_cnt         = 0;
      active_sva_eval_cnt  = 0;
      monitor_tick_cnt     = 0;
      sva_viol_cnt         = 0;
      sb_check_cnt         = 0;
      txn_total_cnt        = 0;
      txn_coh_cnt          = 0;
      txn_bus_cnt          = 0;
      txn_dcls_cnt         = 0;
      seeds_executed       = 0;
      max_verbosity        = UVM_LOW;
      neg_ctrl_active      = 1'b0;
      neg_ctrl_probe_id    = 0;
      neg_ctrl_caught_mask = '0;
      neg_ctrl_kills       = 0;
    endfunction

    static function uvm_report_server get_server();
      if (m_inst == null) begin
        m_inst = new();
      end
      return m_inst;
    endfunction

    function void report(
      uvm_severity_e  sev,
      string          id,
      string          msg,
      uvm_verbosity_e verb = UVM_MEDIUM
    );
      case (sev)
        UVM_INFO: begin
          info_cnt++;
          if (verb <= max_verbosity) begin
            $display("[UVM_INFO]  [%s] %s", id, msg);
          end
        end
        UVM_WARNING: begin
          warn_cnt++;
          $display("[UVM_WARN]  [%s] %s", id, msg);
        end
        UVM_ERROR: begin
          if (neg_ctrl_active) begin
            if (neg_ctrl_probe_id < NEG_CTRL_NUM_PROBES) begin
              if (!neg_ctrl_caught_mask[neg_ctrl_probe_id]) begin
                neg_ctrl_caught_mask[neg_ctrl_probe_id] = 1'b1;
                neg_ctrl_kills++;
                $display("[NEG_CTRL_CAUGHT] probe=%0d [%s] %s", neg_ctrl_probe_id, id, msg);
              end
            end
          end else begin
            error_cnt++;
            $display("[UVM_ERROR] [%s] %s", id, msg);
          end
        end
        UVM_FATAL: begin
          fatal_cnt++;
          $display("[UVM_FATAL] [%s] %s", id, msg);
          $fatal(1, "[UVM_FATAL] [%s] %s", id, msg);
        end
        default: begin
          info_cnt++;
        end
      endcase
    endfunction

    function void record_sva_eval(bit active = 1'b1);
      monitor_tick_cnt++;
      if (active) begin
        active_sva_eval_cnt++;
        sva_eval_cnt++;
      end
    endfunction

    function void record_sva_violation(string tag, string msg);
      if (neg_ctrl_active) begin
        if (neg_ctrl_probe_id < NEG_CTRL_NUM_PROBES) begin
          if (!neg_ctrl_caught_mask[neg_ctrl_probe_id]) begin
            neg_ctrl_caught_mask[neg_ctrl_probe_id] = 1'b1;
            neg_ctrl_kills++;
            $display("[NEG_CTRL_SVA_CAUGHT] probe=%0d [%s] %s", neg_ctrl_probe_id, tag, msg);
          end
        end
      end else begin
        sva_viol_cnt++;
        error_cnt++;
        $display("[SVA_VIOLATION/UVM_ERROR] [%s] %s", tag, msg);
      end
    endfunction

    function void record_sb_check(bit ok, string tag, string msg);
      sb_check_cnt++;
      if (!ok) begin
        report(UVM_ERROR, tag, msg, UVM_NONE);
      end
    endfunction
  endclass

  // Global helper functions callable directly from SVA `else` clauses & modules
  function automatic void uvm_sva_tick(bit active = 1'b1);
    uvm_report_server srv;
    srv = uvm_report_server::get_server();
    srv.record_sva_eval(active);
  endfunction

  function automatic void uvm_sva_fail(string tag, string msg);
    uvm_report_server srv;
    srv = uvm_report_server::get_server();
    srv.record_sva_violation(tag, msg);
  endfunction

  function automatic void uvm_sb_check(bit ok, string tag, string msg);
    uvm_report_server srv;
    srv = uvm_report_server::get_server();
    srv.record_sb_check(ok, tag, msg);
  endfunction

  function automatic void uvm_info_msg(
    string id,
    string msg,
    uvm_verbosity_e verb = UVM_LOW
  );
    uvm_report_server srv;
    srv = uvm_report_server::get_server();
    srv.report(UVM_INFO, id, msg, verb);
  endfunction

  function automatic void uvm_err_msg(string id, string msg);
    uvm_report_server srv;
    srv = uvm_report_server::get_server();
    srv.report(UVM_ERROR, id, msg, UVM_NONE);
  endfunction

  // ==========================================================================
  // 2. Deterministic SplitMix64 / XorShift64* PRNG for Multi-Seed UVM
  // ==========================================================================
  class uvm_rng;
    logic [63:0] state;

    function new(int unsigned seed = 32'd1);
      reseed(seed);
    endfunction

    function void reseed(int unsigned seed);
      logic [63:0] z;
      z = {32'h9E37_79B9, seed} + 64'h9E37_79B9_7F4A_7C15;
      z = (z ^ (z >> 30)) * 64'hBF58_476D_1CE4_E5B9;
      z = (z ^ (z >> 27)) * 64'h94D0_49BB_1331_11EB;
      z = z ^ (z >> 31);
      state = (z == 64'd0) ? 64'hA5A5_5A5A_CAFE_BABE : z;
    endfunction

    function logic [63:0] next64();
      logic [63:0] x;
      x = state;
      x = x ^ (x >> 12);
      x = x ^ (x << 25);
      x = x ^ (x >> 27);
      state = x;
      return x * 64'h2545_F491_4F6C_DD1D;
    endfunction

    function int unsigned next32();
      logic [63:0] v;
      v = next64();
      return v[63:32] ^ v[31:0];
    endfunction

    function int unsigned urange(int unsigned lo, int unsigned hi);
      int unsigned span;
      int unsigned r;
      if (hi <= lo) return lo;
      span = (hi - lo) + 1;
      r = next32();
      return lo + (r % span);
    endfunction

    function bit coin(int unsigned pct_true);
      return (urange(0, 99) < pct_true);
    endfunction
  endclass

  // ==========================================================================
  // 3. IEEE 1800.2 UVM Base Classes & Phased Component Tree
  // ==========================================================================
  class uvm_object;
    string m_name;

    function new(string name = "uvm_object");
      m_name = name;
    endfunction

    virtual function string get_name();
      return m_name;
    endfunction

    virtual function string get_type_name();
      return "uvm_object";
    endfunction

    virtual function string convert2string();
      return m_name;
    endfunction
  endclass

  class uvm_sequence_item extends uvm_object;
    int unsigned txn_id;
    int unsigned seed_id;

    function new(string name = "uvm_sequence_item");
      super.new(name);
      txn_id  = 0;
      seed_id = 0;
    endfunction

    virtual function string get_type_name();
      return "uvm_sequence_item";
    endfunction

    virtual function string convert2string();
      return $sformatf("%s(txn=%0d,seed=%0d)", m_name, txn_id, seed_id);
    endfunction

    virtual function void do_randomize(uvm_rng rng);
      txn_id = rng.next32();
    endfunction
  endclass

  class uvm_component extends uvm_object;
    uvm_component m_parent;
    uvm_component m_children[$];

    function new(string name = "uvm_component", uvm_component parent = null);
      super.new(name);
      m_parent = parent;
      if (parent != null) begin
        parent.add_child(this);
      end
    endfunction

    function void add_child(uvm_component child);
      m_children.push_back(child);
    endfunction

    virtual function string get_full_name();
      if (m_parent == null) return m_name;
      return {m_parent.get_full_name(), ".", m_name};
    endfunction

    virtual function void build_phase();
    endfunction

    virtual function void connect_phase();
    endfunction

    virtual function void end_of_elaboration_phase();
    endfunction

    virtual function void start_of_simulation_phase();
    endfunction

    virtual task run_phase();
    endtask

    virtual function void extract_phase();
    endfunction

    virtual function void check_phase();
    endfunction

    virtual function void report_phase();
    endfunction

    virtual function void final_phase();
    endfunction

    function void run_build_tree();
      build_phase();
      for (int i = 0; i < m_children.size(); i++) begin
        m_children[i].run_build_tree();
      end
    endfunction

    function void run_connect_tree();
      for (int i = 0; i < m_children.size(); i++) begin
        m_children[i].run_connect_tree();
      end
      connect_phase();
    endfunction

    function void run_elab_tree();
      for (int i = 0; i < m_children.size(); i++) begin
        m_children[i].run_elab_tree();
      end
      end_of_elaboration_phase();
    endfunction

    function void run_start_sim_tree();
      for (int i = 0; i < m_children.size(); i++) begin
        m_children[i].run_start_sim_tree();
      end
      start_of_simulation_phase();
    endfunction

    function void run_extract_tree();
      for (int i = 0; i < m_children.size(); i++) begin
        m_children[i].run_extract_tree();
      end
      extract_phase();
    endfunction

    function void run_check_tree();
      for (int i = 0; i < m_children.size(); i++) begin
        m_children[i].run_check_tree();
      end
      check_phase();
    endfunction

    function void run_report_tree();
      for (int i = 0; i < m_children.size(); i++) begin
        m_children[i].run_report_tree();
      end
      report_phase();
    endfunction

    function void run_final_tree();
      for (int i = 0; i < m_children.size(); i++) begin
        m_children[i].run_final_tree();
      end
      final_phase();
    endfunction
  endclass

  // Typed TLM Analysis Subscriber & Broadcast Port
  virtual class uvm_subscriber #(type T = uvm_sequence_item) extends uvm_component;
    function new(string name = "uvm_subscriber", uvm_component parent = null);
      super.new(name, parent);
    endfunction
    pure virtual function void write(T t);
  endclass

  class uvm_tlm_analysis_port #(type T = uvm_sequence_item) extends uvm_object;
    uvm_subscriber #(T) m_subs[$];

    function new(string name = "ap");
      super.new(name);
    endfunction

    function void connect(uvm_subscriber #(T) sub);
      m_subs.push_back(sub);
    endfunction

    function void write(T t);
      for (int i = 0; i < m_subs.size(); i++) begin
        m_subs[i].write(t);
      end
    endfunction
  endclass

  class uvm_sequencer #(type REQ = uvm_sequence_item) extends uvm_component;
    REQ m_fifo[$];
    int unsigned issued_cnt;

    function new(string name = "uvm_sequencer", uvm_component parent = null);
      super.new(name, parent);
      issued_cnt = 0;
    endfunction

    function void put_item(REQ item);
      m_fifo.push_back(item);
      issued_cnt++;
    endfunction

    function bit has_item();
      return (m_fifo.size() > 0);
    endfunction

    function REQ get_next_item();
      return m_fifo.pop_front();
    endfunction
  endclass

  class uvm_sequence #(type REQ = uvm_sequence_item) extends uvm_object;
    uvm_rng m_rng;
    int unsigned seed;

    function new(string name = "uvm_sequence", int unsigned s = 1);
      super.new(name);
      seed  = s;
      m_rng = new(s);
    endfunction

    virtual function void set_seed(int unsigned s);
      seed = s;
      m_rng.reseed(s);
    endfunction

    virtual task body();
    endtask
  endclass

  class uvm_driver #(type REQ = uvm_sequence_item) extends uvm_component;
    uvm_sequencer #(REQ) seqr;
    int unsigned driven_cnt;

    function new(string name = "uvm_driver", uvm_component parent = null);
      super.new(name, parent);
      seqr       = null;
      driven_cnt = 0;
    endfunction

    function int unsigned get_driven_cnt();
      return driven_cnt;
    endfunction
  endclass

  class uvm_monitor extends uvm_component;
    int unsigned observed_cnt;

    function new(string name = "uvm_monitor", uvm_component parent = null);
      super.new(name, parent);
      observed_cnt = 0;
    endfunction

    function int unsigned get_observed_cnt();
      return observed_cnt;
    endfunction
  endclass

  class uvm_scoreboard extends uvm_component;
    int unsigned pass_cnt;
    int unsigned fail_cnt;

    function new(string name = "uvm_scoreboard", uvm_component parent = null);
      super.new(name, parent);
      pass_cnt = 0;
      fail_cnt = 0;
    endfunction

    function void check_eq64(
      logic [63:0] got,
      logic [63:0] exp,
      string       tag,
      string       desc
    );
      if (got === exp) begin
        pass_cnt++;
        uvm_sb_check(1'b1, tag, desc);
      end else begin
        fail_cnt++;
        uvm_sb_check(
          1'b0,
          tag,
          $sformatf("%s mismatch: got=0x%016x exp=0x%016x", desc, got, exp)
        );
      end
    endfunction

    function void check_cond(bit cond, string tag, string desc);
      if (cond) begin
        pass_cnt++;
        uvm_sb_check(1'b1, tag, desc);
      end else begin
        fail_cnt++;
        uvm_sb_check(1'b0, tag, desc);
      end
    endfunction
  endclass

  class uvm_agent extends uvm_component;
    function new(string name = "uvm_agent", uvm_component parent = null);
      super.new(name, parent);
    endfunction
  endclass

  class uvm_env extends uvm_component;
    function new(string name = "uvm_env", uvm_component parent = null);
      super.new(name, parent);
    endfunction
  endclass

  class uvm_test extends uvm_component;
    function new(string name = "uvm_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction
  endclass

  class uvm_root extends uvm_component;
    static uvm_root m_root = null;

    function new();
      super.new("uvm_root", null);
    endfunction

    static function uvm_root get();
      if (m_root == null) m_root = new();
      return m_root;
    endfunction

    task run_test(uvm_test t);
      add_child(t);
      t.run_build_tree();
      t.run_connect_tree();
      t.run_elab_tree();
      t.run_start_sim_tree();
      t.run_phase();
      t.run_extract_tree();
      t.run_check_tree();
      t.run_report_tree();
      t.run_final_tree();
    endtask
  endclass

  // ==========================================================================
  // 4. Typed Transaction Items for All 3 Cluster Verification Suites
  // ==========================================================================
  /* verilator lint_off UNUSEDSIGNAL */

  // Suite 1: Multicore Coherence Litmus + MoXOR-L2 + MoXOR-RAS
  typedef enum int unsigned {
    LITMUS_MP      = 0,
    LITMUS_SB      = 1,
    LITMUS_LB      = 2,
    LITMUS_IRIW    = 3,
    LITMUS_WRC     = 4,
    LITMUS_CORR    = 5,
    LITMUS_LR_SC   = 6,
    LITMUS_FAR_AMO = 7,
    LITMUS_FENCE_I = 8
  } litmus_kind_e;

  typedef enum int unsigned {
    MOXOR_ZERO_0B      = 0,
    MOXOR_STAR_XOR_16B = 1,
    MOXOR_TPL_XOR_16B  = 2,
    MOXOR_STAR_XOR_32B = 3,
    MOXOR_TPL_XOR_32B  = 4,
    MOXOR_RAW_64B      = 5
  } moxor_enc_e;

  class coh_litmus_item extends uvm_sequence_item;
    rand logic [0:0]  cluster_is_6m;  // 0=4M/2B, 1=6M/4B (3-Pod non-pow2)
    rand logic [3:0]  litmus_kind;    // 0..8 -> litmus_kind_e
    rand logic [2:0]  master_a;       // 0..3 or 0..5
    rand logic [2:0]  master_b;       // distinct peer master
    rand logic [2:0]  master_c;       // 3rd master for IRIW/WRC
    rand logic [1:0]  dom_id;         // 0..3
    rand logic [1:0]  target_bank;    // 0..1 (4M/2B) or 0..3 (6M/4B)
    rand logic [1:0]  barrier_kind;   // 0=FENCE.I, 1=SFENCE.VMA, 2=HFENCE, 3=PG16K
    rand logic [3:0]  amo_op;         // 0..9 (ADD..SWAP + ZACAS_CAS)
    rand logic [0:0]  use_ztso;       // 0=RVWMO, 1=Ztso
    rand logic [0:0]  ztso_holdoff;   // 1 = assert ztso_snoop_busy_i during probe
    rand logic [2:0]  enc_target;     // 0..5 -> moxor_enc_e
    rand logic [0:0]  ras_mirror_en;  // 0=PERF, 1=POD_DCLS mirror
    logic [47:0]      addr_x;
    logic [47:0]      addr_y;
    logic [63:0]      val_a;
    logic [63:0]      val_b;

    function new(string name = "coh_litmus_item");
      super.new(name);
      cluster_is_6m = 1'b0;
      litmus_kind   = 4'd0;
      master_a      = 3'd0;
      master_b      = 3'd1;
      master_c      = 3'd2;
      dom_id        = 2'd0;
      target_bank   = 2'd0;
      barrier_kind  = 2'd0;
      amo_op        = 4'd0;
      use_ztso      = 1'b0;
      ztso_holdoff  = 1'b0;
      enc_target    = 3'd0;
      ras_mirror_en = 1'b0;
      addr_x        = 48'h0000_0001_0000;
      addr_y        = 48'h0000_0001_0040;
      val_a         = 64'd0;
      val_b         = 64'd0;
    endfunction

    virtual function string get_type_name();
      return "coh_litmus_item";
    endfunction

    // Compute 48-bit physical address whose bijective XOR bank hash hits `bk`
    // bank[k] = pa[6+k] ^ pa[12+k] ^ pa[18+k]
    static function logic [47:0] make_bank_pa(
      logic [1:0]  bk,
      int unsigned set_idx,
      int unsigned page_tag
    );
      logic [47:0] pa;
      logic [1:0]  cur_h;
      pa = 48'h0000_0002_0000;
      pa[11:6]  = 6'(set_idx & 6'h3F);
      pa[17:12] = 6'(page_tag & 6'h3F);
      pa[23:18] = 6'((page_tag >> 6) & 6'h3F);
      // Adjust pa[7:6] so xor_bank_hash(pa) == bk
      cur_h[0] = pa[6] ^ pa[12] ^ pa[18];
      cur_h[1] = pa[7] ^ pa[13] ^ pa[19];
      pa[7:6]  = pa[7:6] ^ cur_h ^ bk;
      return pa;
    endfunction

    virtual function void do_randomize(uvm_rng rng);
      int unsigned n_m;
      int unsigned n_b;
      int unsigned s0;
      int unsigned s1;
      int unsigned ptag;
      super.do_randomize(rng);
      cluster_is_6m = rng.coin(55);
      n_m           = cluster_is_6m ? 6 : 4;
      n_b           = cluster_is_6m ? 4 : 2;
      litmus_kind   = 4'(rng.urange(0, 8));
      master_a      = 3'(rng.urange(0, n_m - 1));
      master_b      = 3'((int'(master_a) + rng.urange(1, n_m - 1)) % n_m);
      master_c      = 3'((int'(master_b) + rng.urange(1, n_m - 1)) % n_m);
      if (master_c == master_a) master_c = 3'((int'(master_c) + 1) % n_m);
      dom_id        = 2'(rng.urange(0, 3));
      target_bank   = 2'(rng.urange(0, n_b - 1));
      barrier_kind  = 2'(rng.urange(0, 3));
      amo_op        = 4'(rng.urange(0, 9));
      use_ztso      = rng.coin(50);
      ztso_holdoff  = rng.coin(45);
      enc_target    = 3'(rng.urange(0, 5));
      ras_mirror_en = rng.coin(50);
      s0            = rng.urange(0, 15);
      s1            = (s0 + rng.urange(1, 7)) & 15;
      ptag          = rng.urange(1, 31);
      addr_x        = make_bank_pa(target_bank, s0, ptag);
      addr_y        = make_bank_pa(2'((int'(target_bank) + 1) % n_b), s1, ptag + 1);
      val_a         = rng.next64() | 64'h1;
      val_b         = rng.next64() | 64'h2;
    endfunction
  endclass

  // Suite 2: Bus (AXI4 + TileLink TL-C), IRQ (ACLINT+PLIC+APLIC+IMSIC), Debug (JTAG+DM)
  class bus_irq_dbg_item extends uvm_sequence_item;
    rand logic [1:0]  axi_kind;      // 0=IMEM_B8, 1=DMEM_RD_B8, 2=DMEM_WR_B8, 3=SINGLE_MMIO_AMO
    rand logic [1:0]  axi_resp;      // 0=OKAY, 1=SLVERR(2'b10), 2=DECERR(2'b11)
    rand logic [0:0]  axi_stall;     // 0=no stall, 1=random backpressure
    rand logic [1:0]  tlc_kind;      // 0=ACQ_B8, 1=PROBE_CLEAN, 2=PROBE_DIRTY_B8, 3=VOL_REL_DIRTY_B8
    rand logic [0:0]  tlc_stall;     // 0=no stall, 1=random backpressure
    rand logic [2:0]  hart_sel;      // 0..3 (or 0..5)
    rand logic [1:0]  aclint_ch;     // 0=MSWI, 1=MTIMER, 2=SSWI
    rand logic [0:0]  plic_edge;     // 0=level, 1=edge
    rand logic [1:0]  plic_scen;     // 0=highest_prio, 1=lowest_id_tie, 2=thresh_mask
    rand logic [1:0]  aia_path;      // 0=APLIC_MSI_EDGE, 1=APLIC_MSI_LEVEL, 2=APLIC_DIRECT_GENMSI
    rand logic [1:0]  imsic_target;  // 0=M_FILE, 1=S_FILE, 2=GUEST_HGEIP
    rand logic [0:0]  imsic_be;      // 0=LE, 1=BE
    rand logic [0:0]  imsic_race;    // 0=normal claim, 1=concurrent MSI+claim race
    rand logic [2:0]  jtag_op;       // 0..7 debug ops
    logic [63:0]      bus_addr;
    logic [63:0]      bus_wdata;
    logic [2:0]       guest_id;      // 1..4
    logic [5:0]       msi_id;        // 1..63

    function new(string name = "bus_irq_dbg_item");
      super.new(name);
      axi_kind     = 2'd0;
      axi_resp     = 2'd0;
      axi_stall    = 1'b0;
      tlc_kind     = 2'd0;
      tlc_stall    = 1'b0;
      hart_sel     = 3'd0;
      aclint_ch    = 2'd0;
      plic_edge    = 1'b0;
      plic_scen    = 2'd0;
      aia_path     = 2'd0;
      imsic_target = 2'd0;
      imsic_be     = 1'b0;
      imsic_race   = 1'b0;
      jtag_op      = 3'd0;
      bus_addr     = 64'h8000_0000;
      bus_wdata    = 64'd0;
      guest_id     = 3'd1;
      msi_id       = 6'd1;
    endfunction

    virtual function string get_type_name();
      return "bus_irq_dbg_item";
    endfunction

    virtual function void do_randomize(uvm_rng rng);
      int unsigned line_off;
      super.do_randomize(rng);
      axi_kind     = 2'(rng.urange(0, 3));
      axi_resp     = 2'(rng.urange(0, 2));
      axi_stall    = rng.coin(50);
      tlc_kind     = 2'(rng.urange(0, 3));
      tlc_stall    = rng.coin(50);
      hart_sel     = 3'(rng.urange(0, 3));
      aclint_ch    = 2'(rng.urange(0, 2));
      plic_edge    = rng.coin(50);
      plic_scen    = 2'(rng.urange(0, 2));
      aia_path     = 2'(rng.urange(0, 2));
      imsic_target = 2'(rng.urange(0, 2));
      imsic_be     = rng.coin(50);
      imsic_race   = rng.coin(50);
      jtag_op      = 3'(rng.urange(0, 7));
      line_off     = rng.urange(0, 31) * 64;
      bus_addr     = (axi_kind == 2'd3)
                     ? (64'h0000_0000_1000_0000 + {52'd0, 12'(line_off)})
                     : (64'h0000_0000_8000_0000 + {52'd0, 12'(line_off)});
      bus_wdata    = rng.next64();
      guest_id     = 3'(rng.urange(1, 4));
      msi_id       = 6'(rng.urange(2, 55));
    endfunction
  endclass

  // Suite 3: DCLS Tri-Mode + 6-Core XVER/TMR/Peer-Audit + 4-Bank Coh-Sentinel
  class dcls_tmr_fault_item extends uvm_sequence_item;
    rand logic [2:0]  dcls_trans;     // 0..5 mode transitions
    rand logic [3:0]  dcls_fault_ch;  // 0..9 (8 inj_field_sel + FSM_SEU + ECC_DBE)
    rand logic [1:0]  xver_mode;      // 0=PERF, 1=POD_DCLS, 2=CLUSTER_TMR, 3=PEER_AUDIT
    rand logic [1:0]  tmr_skew_sel;   // 0=D0, 1=D2, 2=D4
    rand logic [1:0]  tmr_fault_pat;  // 0=SLICE0, 1=SLICE1, 2=SLICE2, 3=TRIPLE_UNCORR
    rand logic [2:0]  audit_bad_core; // 0..5
    rand logic [0:0]  audit_dual_grp; // 0=single 6-core group, 1=two 3-core groups
    rand logic [2:0]  sent_cause;     // 0..5 (SWMR,DOM,RAS,WDG,TAGP,PRCTP), 6=RAIL_SEU, 7=BIST
    rand logic [1:0]  sent_bank;      // 0..3
    logic [63:0]      fault_mask64;

    function new(string name = "dcls_tmr_fault_item");
      super.new(name);
      dcls_trans     = 3'd0;
      dcls_fault_ch  = 4'd0;
      xver_mode      = 2'd2;
      tmr_skew_sel   = 2'd0;
      tmr_fault_pat  = 2'd0;
      audit_bad_core = 3'd0;
      audit_dual_grp = 1'b0;
      sent_cause     = 3'd0;
      sent_bank      = 2'd0;
      fault_mask64   = 64'h1;
    endfunction

    virtual function string get_type_name();
      return "dcls_tmr_fault_item";
    endfunction

    virtual function void do_randomize(uvm_rng rng);
      super.do_randomize(rng);
      dcls_trans     = 3'(rng.urange(0, 5));
      dcls_fault_ch  = 4'(rng.urange(0, 9));
      xver_mode      = 2'(rng.urange(0, 3));
      tmr_skew_sel   = 2'(rng.urange(0, 2));
      tmr_fault_pat  = 2'(rng.urange(0, 3));
      audit_bad_core = 3'(rng.urange(0, 5));
      audit_dual_grp = rng.coin(50);
      sent_cause     = 3'(rng.urange(0, 7));
      sent_bank      = 2'(rng.urange(0, 3));
      fault_mask64   = rng.next64() | 64'h1;
    endfunction
  endclass

  /* verilator lint_on UNUSEDSIGNAL */

  // ==========================================================================
  // 5. Functional Cross-Coverage Collector (239 Cross-Bins -> JSON Export)
  // ==========================================================================
  class cluster_cov_collector extends uvm_component;
    // Suite 1: Coherence & MoXOR (94 bins)
    int unsigned cx_cluster_x_litmus   [0:1][0:8];   // 18
    int unsigned cx_master_x_bank_6m4b [0:5][0:3];   // 24
    int unsigned cx_prct_x_probe       [0:1][0:2];   // 6
    int unsigned cx_moxor_mode_x_ras   [0:5][0:1];   // 12
    int unsigned cx_moxor_ras_recovery [0:3];        // 4
    int unsigned cx_dom_iso_x_barrier  [0:3][0:3];   // 16
    int unsigned cx_far_amo_ops        [0:9];        // 10
    int unsigned cx_order_x_snoop      [0:1][0:1];   // 4

    // Suite 2: Bus, IRQ & Debug (71 bins)
    int unsigned cx_axi4_burst_x_resp  [0:3][0:2][0:1]; // 24
    int unsigned cx_tlc_op_x_burst     [0:3][0:1];      // 8
    int unsigned cx_aclint_mode_x_hart [0:2][0:3];      // 12
    int unsigned cx_plic_trig_x_prio   [0:1][0:2];      // 6
    int unsigned cx_aia_src_x_target   [0:2][0:2];      // 9
    int unsigned cx_imsic_race_x_end   [0:1][0:1];      // 4
    int unsigned cx_jtag_dbg_ops       [0:7];           // 8

    // Suite 3: DCLS, TMR & Coh-Sentinel (74 bins)
    int unsigned cx_dcls_mode_trans    [0:5];        // 6
    int unsigned cx_dcls_fault_ch      [0:9];        // 10
    int unsigned cx_tmr_skew_x_fault   [0:2][0:3];   // 12
    int unsigned cx_xver_mode_x_event  [0:3][0:1];   // 8
    int unsigned cx_audit_fence_cores  [0:5][0:1];   // 12
    int unsigned cx_sentinel_cause_bk  [0:5][0:3];   // 24
    int unsigned cx_sentinel_rail_bist [0:1];        // 2

    function new(string name = "cluster_cov_collector", uvm_component parent = null);
      super.new(name, parent);
      reset_bins();
    endfunction

    function void reset_bins();
      for (int i = 0; i < 2; i++) for (int j = 0; j < 9; j++) cx_cluster_x_litmus[i][j] = 0;
      for (int i = 0; i < 6; i++) for (int j = 0; j < 4; j++) cx_master_x_bank_6m4b[i][j] = 0;
      for (int i = 0; i < 2; i++) for (int j = 0; j < 3; j++) cx_prct_x_probe[i][j] = 0;
      for (int i = 0; i < 6; i++) for (int j = 0; j < 2; j++) cx_moxor_mode_x_ras[i][j] = 0;
      for (int i = 0; i < 4; i++) cx_moxor_ras_recovery[i] = 0;
      for (int i = 0; i < 4; i++) for (int j = 0; j < 4; j++) cx_dom_iso_x_barrier[i][j] = 0;
      for (int i = 0; i < 10; i++) cx_far_amo_ops[i] = 0;
      for (int i = 0; i < 2; i++) for (int j = 0; j < 2; j++) cx_order_x_snoop[i][j] = 0;

      for (int i = 0; i < 4; i++)
        for (int j = 0; j < 3; j++)
          for (int k = 0; k < 2; k++) cx_axi4_burst_x_resp[i][j][k] = 0;
      for (int i = 0; i < 4; i++) for (int j = 0; j < 2; j++) cx_tlc_op_x_burst[i][j] = 0;
      for (int i = 0; i < 3; i++) for (int j = 0; j < 4; j++) cx_aclint_mode_x_hart[i][j] = 0;
      for (int i = 0; i < 2; i++) for (int j = 0; j < 3; j++) cx_plic_trig_x_prio[i][j] = 0;
      for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++) cx_aia_src_x_target[i][j] = 0;
      for (int i = 0; i < 2; i++) for (int j = 0; j < 2; j++) cx_imsic_race_x_end[i][j] = 0;
      for (int i = 0; i < 8; i++) cx_jtag_dbg_ops[i] = 0;

      for (int i = 0; i < 6; i++) cx_dcls_mode_trans[i] = 0;
      for (int i = 0; i < 10; i++) cx_dcls_fault_ch[i] = 0;
      for (int i = 0; i < 3; i++) for (int j = 0; j < 4; j++) cx_tmr_skew_x_fault[i][j] = 0;
      for (int i = 0; i < 4; i++) for (int j = 0; j < 2; j++) cx_xver_mode_x_event[i][j] = 0;
      for (int i = 0; i < 6; i++) for (int j = 0; j < 2; j++) cx_audit_fence_cores[i][j] = 0;
      for (int i = 0; i < 6; i++) for (int j = 0; j < 4; j++) cx_sentinel_cause_bk[i][j] = 0;
      for (int i = 0; i < 2; i++) cx_sentinel_rail_bist[i] = 0;
    endfunction

    // Suite 1 sample helpers
    function void sample_litmus(int unsigned cl, int unsigned kind);
      if (cl < 2 && kind < 9) cx_cluster_x_litmus[cl][kind]++;
    endfunction
    function void sample_6m4b_mb(int unsigned m, int unsigned b);
      if (m < 6 && b < 4) cx_master_x_bank_6m4b[m][b]++;
    endfunction
    function void sample_prct(int unsigned cl, int unsigned tr);
      if (cl < 2 && tr < 3) cx_prct_x_probe[cl][tr]++;
    endfunction
    function void sample_moxor_mode(int unsigned em, int unsigned ras);
      if (em < 6 && ras < 2) cx_moxor_mode_x_ras[em][ras]++;
    endfunction
    function void sample_moxor_ras(int unsigned ev);
      if (ev < 4) cx_moxor_ras_recovery[ev]++;
    endfunction
    function void sample_dom_barrier(int unsigned d, int unsigned bk);
      if (d < 4 && bk < 4) cx_dom_iso_x_barrier[d][bk]++;
    endfunction
    function void sample_far_amo(int unsigned op);
      if (op < 10) cx_far_amo_ops[op]++;
    endfunction
    function void sample_order_snoop(int unsigned ztso, int unsigned hold);
      if (ztso < 2 && hold < 2) cx_order_x_snoop[ztso][hold]++;
    endfunction

    // Suite 2 sample helpers
    function void sample_axi4(int unsigned k, int unsigned r, int unsigned st);
      if (k < 4 && r < 3 && st < 2) cx_axi4_burst_x_resp[k][r][st]++;
    endfunction
    function void sample_tlc(int unsigned op, int unsigned st);
      if (op < 4 && st < 2) cx_tlc_op_x_burst[op][st]++;
    endfunction
    function void sample_aclint(int unsigned ch, int unsigned h);
      if (ch < 3 && h < 4) cx_aclint_mode_x_hart[ch][h]++;
    endfunction
    function void sample_plic(int unsigned ed, int unsigned sc);
      if (ed < 2 && sc < 3) cx_plic_trig_x_prio[ed][sc]++;
    endfunction
    function void sample_aia(int unsigned p, int unsigned t);
      if (p < 3 && t < 3) cx_aia_src_x_target[p][t]++;
    endfunction
    function void sample_imsic_race(int unsigned be, int unsigned rc);
      if (be < 2 && rc < 2) cx_imsic_race_x_end[be][rc]++;
    endfunction
    function void sample_jtag(int unsigned op);
      if (op < 8) cx_jtag_dbg_ops[op]++;
    endfunction

    // Suite 3 sample helpers
    function void sample_dcls_trans(int unsigned tr);
      if (tr < 6) cx_dcls_mode_trans[tr]++;
    endfunction
    function void sample_dcls_fault(int unsigned ch);
      if (ch < 10) cx_dcls_fault_ch[ch]++;
    endfunction
    function void sample_tmr_skew_fault(int unsigned sk, int unsigned fp);
      if (sk < 3 && fp < 4) cx_tmr_skew_x_fault[sk][fp]++;
    endfunction
    function void sample_xver_mode(int unsigned m, int unsigned ev);
      if (m < 4 && ev < 2) cx_xver_mode_x_event[m][ev]++;
    endfunction
    function void sample_audit_fence(int unsigned c, int unsigned grp);
      if (c < 6 && grp < 2) cx_audit_fence_cores[c][grp]++;
    endfunction
    function void sample_sentinel_bk(int unsigned cause, int unsigned bk);
      if (cause < 6 && bk < 4) cx_sentinel_cause_bk[cause][bk]++;
    endfunction
    function void sample_sentinel_rb(int unsigned rb);
      if (rb < 2) cx_sentinel_rail_bist[rb]++;
    endfunction

    function void count_suite1(output int unsigned hit, output int unsigned total);
      hit   = 0;
      total = 94;
      for (int i = 0; i < 2; i++) for (int j = 0; j < 9; j++) if (cx_cluster_x_litmus[i][j] > 0) hit++;
      for (int i = 0; i < 6; i++) for (int j = 0; j < 4; j++) if (cx_master_x_bank_6m4b[i][j] > 0) hit++;
      for (int i = 0; i < 2; i++) for (int j = 0; j < 3; j++) if (cx_prct_x_probe[i][j] > 0) hit++;
      for (int i = 0; i < 6; i++) for (int j = 0; j < 2; j++) if (cx_moxor_mode_x_ras[i][j] > 0) hit++;
      for (int i = 0; i < 4; i++) if (cx_moxor_ras_recovery[i] > 0) hit++;
      for (int i = 0; i < 4; i++) for (int j = 0; j < 4; j++) if (cx_dom_iso_x_barrier[i][j] > 0) hit++;
      for (int i = 0; i < 10; i++) if (cx_far_amo_ops[i] > 0) hit++;
      for (int i = 0; i < 2; i++) for (int j = 0; j < 2; j++) if (cx_order_x_snoop[i][j] > 0) hit++;
    endfunction

    function void count_suite2(output int unsigned hit, output int unsigned total);
      hit   = 0;
      total = 71;
      for (int i = 0; i < 4; i++)
        for (int j = 0; j < 3; j++)
          for (int k = 0; k < 2; k++) if (cx_axi4_burst_x_resp[i][j][k] > 0) hit++;
      for (int i = 0; i < 4; i++) for (int j = 0; j < 2; j++) if (cx_tlc_op_x_burst[i][j] > 0) hit++;
      for (int i = 0; i < 3; i++) for (int j = 0; j < 4; j++) if (cx_aclint_mode_x_hart[i][j] > 0) hit++;
      for (int i = 0; i < 2; i++) for (int j = 0; j < 3; j++) if (cx_plic_trig_x_prio[i][j] > 0) hit++;
      for (int i = 0; i < 3; i++) for (int j = 0; j < 3; j++) if (cx_aia_src_x_target[i][j] > 0) hit++;
      for (int i = 0; i < 2; i++) for (int j = 0; j < 2; j++) if (cx_imsic_race_x_end[i][j] > 0) hit++;
      for (int i = 0; i < 8; i++) if (cx_jtag_dbg_ops[i] > 0) hit++;
    endfunction

    function void count_suite3(output int unsigned hit, output int unsigned total);
      hit   = 0;
      total = 74;
      for (int i = 0; i < 6; i++) if (cx_dcls_mode_trans[i] > 0) hit++;
      for (int i = 0; i < 10; i++) if (cx_dcls_fault_ch[i] > 0) hit++;
      for (int i = 0; i < 3; i++) for (int j = 0; j < 4; j++) if (cx_tmr_skew_x_fault[i][j] > 0) hit++;
      for (int i = 0; i < 4; i++) for (int j = 0; j < 2; j++) if (cx_xver_mode_x_event[i][j] > 0) hit++;
      for (int i = 0; i < 6; i++) for (int j = 0; j < 2; j++) if (cx_audit_fence_cores[i][j] > 0) hit++;
      for (int i = 0; i < 6; i++) for (int j = 0; j < 4; j++) if (cx_sentinel_cause_bk[i][j] > 0) hit++;
      for (int i = 0; i < 2; i++) if (cx_sentinel_rail_bist[i] > 0) hit++;
    endfunction

    function real total_coverage_pct();
      int unsigned h1, t1, h2, t2, h3, t3;
      int unsigned h_all, t_all;
      count_suite1(h1, t1);
      count_suite2(h2, t2);
      count_suite3(h3, t3);
      h_all = h1 + h2 + h3;
      t_all = t1 + t2 + t3;
      return (t_all == 0) ? 0.0 : (100.0 * real'(h_all) / real'(t_all));
    endfunction

    // Emit machine-readable JSON cross-coverage artifact
    function void write_json(string path, int unsigned base_seed);
      int fd;
      int unsigned h1, t1, h2, t2, h3, t3;
      int unsigned h_all, t_all;
      real pct_all, pct1, pct2, pct3;
      uvm_report_server srv;

      // Per-covergroup counts
      int unsigned cg_lit_h, cg_6m_h, cg_prct_h, cg_mox_h, cg_ras_h, cg_dom_h, cg_amo_h, cg_ord_h;
      int unsigned cg_axi_h, cg_tlc_h, cg_acl_h, cg_pli_h, cg_aia_h, cg_ims_h, cg_jtg_h;
      int unsigned cg_dtr_h, cg_df_h, cg_tmr_h, cg_xvr_h, cg_aud_h, cg_snt_h;

      srv = uvm_report_server::get_server();
      count_suite1(h1, t1);
      count_suite2(h2, t2);
      count_suite3(h3, t3);
      h_all   = h1 + h2 + h3;
      t_all   = t1 + t2 + t3;
      pct_all = 100.0 * real'(h_all) / real'(t_all);
      pct1    = 100.0 * real'(h1) / real'(t1);
      pct2    = 100.0 * real'(h2) / real'(t2);
      pct3    = 100.0 * real'(h3) / real'(t3);

      cg_lit_h = 0; for (int i=0;i<2;i++) for (int j=0;j<9;j++) if (cx_cluster_x_litmus[i][j]>0) cg_lit_h++;
      cg_6m_h  = 0; for (int i=0;i<6;i++) for (int j=0;j<4;j++) if (cx_master_x_bank_6m4b[i][j]>0) cg_6m_h++;
      cg_prct_h= 0; for (int i=0;i<2;i++) for (int j=0;j<3;j++) if (cx_prct_x_probe[i][j]>0) cg_prct_h++;
      cg_mox_h = 0; for (int i=0;i<6;i++) for (int j=0;j<2;j++) if (cx_moxor_mode_x_ras[i][j]>0) cg_mox_h++;
      cg_ras_h = 0; for (int i=0;i<4;i++) if (cx_moxor_ras_recovery[i]>0) cg_ras_h++;
      cg_dom_h = 0; for (int i=0;i<4;i++) for (int j=0;j<4;j++) if (cx_dom_iso_x_barrier[i][j]>0) cg_dom_h++;
      cg_amo_h = 0; for (int i=0;i<10;i++) if (cx_far_amo_ops[i]>0) cg_amo_h++;
      cg_ord_h = 0; for (int i=0;i<2;i++) for (int j=0;j<2;j++) if (cx_order_x_snoop[i][j]>0) cg_ord_h++;

      cg_axi_h = 0; for (int i=0;i<4;i++) for (int j=0;j<3;j++) for (int k=0;k<2;k++) if (cx_axi4_burst_x_resp[i][j][k]>0) cg_axi_h++;
      cg_tlc_h = 0; for (int i=0;i<4;i++) for (int j=0;j<2;j++) if (cx_tlc_op_x_burst[i][j]>0) cg_tlc_h++;
      cg_acl_h = 0; for (int i=0;i<3;i++) for (int j=0;j<4;j++) if (cx_aclint_mode_x_hart[i][j]>0) cg_acl_h++;
      cg_pli_h = 0; for (int i=0;i<2;i++) for (int j=0;j<3;j++) if (cx_plic_trig_x_prio[i][j]>0) cg_pli_h++;
      cg_aia_h = 0; for (int i=0;i<3;i++) for (int j=0;j<3;j++) if (cx_aia_src_x_target[i][j]>0) cg_aia_h++;
      cg_ims_h = 0; for (int i=0;i<2;i++) for (int j=0;j<2;j++) if (cx_imsic_race_x_end[i][j]>0) cg_ims_h++;
      cg_jtg_h = 0; for (int i=0;i<8;i++) if (cx_jtag_dbg_ops[i]>0) cg_jtg_h++;

      cg_dtr_h = 0; for (int i=0;i<6;i++) if (cx_dcls_mode_trans[i]>0) cg_dtr_h++;
      cg_df_h  = 0; for (int i=0;i<10;i++) if (cx_dcls_fault_ch[i]>0) cg_df_h++;
      cg_tmr_h = 0; for (int i=0;i<3;i++) for (int j=0;j<4;j++) if (cx_tmr_skew_x_fault[i][j]>0) cg_tmr_h++;
      cg_xvr_h = 0; for (int i=0;i<4;i++) for (int j=0;j<2;j++) if (cx_xver_mode_x_event[i][j]>0) cg_xvr_h++;
      cg_aud_h = 0; for (int i=0;i<6;i++) for (int j=0;j<2;j++) if (cx_audit_fence_cores[i][j]>0) cg_aud_h++;
      cg_snt_h = 0; for (int i=0;i<6;i++) for (int j=0;j<4;j++) if (cx_sentinel_cause_bk[i][j]>0) cg_snt_h++;
      for (int i=0;i<2;i++) if (cx_sentinel_rail_bist[i]>0) cg_snt_h++;

      fd = $fopen(path, "w");
      if (fd == 0) begin
        uvm_err_msg("COV_JSON", $sformatf("Failed to open coverage output path: %s", path));
        return;
      end

      $fwrite(fd, "{\n");
      $fwrite(fd, "  \"suite\": \"MosaicRV Wave 23 Track 23-B Cluster/Bus/RAS IEEE 1800.2 UVM Suite\",\n");
      $fwrite(fd, "  \"simulator\": \"Verilator 5.052\",\n");
      $fwrite(fd, "  \"base_seed\": %0d,\n", base_seed);
      $fwrite(fd, "  \"seeds_executed\": %0d,\n", srv.seeds_executed);
      $fwrite(fd, "  \"uvm_errors\": %0d,\n", srv.error_cnt);
      $fwrite(fd, "  \"uvm_fatals\": %0d,\n", srv.fatal_cnt);
      $fwrite(fd, "  \"active_sva_evals\": %0d,\n", srv.active_sva_eval_cnt);
      $fwrite(fd, "  \"total_monitor_ticks\": %0d,\n", srv.monitor_tick_cnt);
      $fwrite(fd, "  \"sva_evaluations\": %0d,\n", srv.active_sva_eval_cnt);
      $fwrite(fd, "  \"sva_violations\": %0d,\n", srv.sva_viol_cnt);
      $fwrite(fd, "  \"scoreboard_checks\": %0d,\n", srv.sb_check_cnt);
      $fwrite(fd, "  \"transactions\": {\n");
      $fwrite(fd, "    \"total\": %0d,\n", srv.txn_total_cnt);
      $fwrite(fd, "    \"coherence_litmus_moxor\": %0d,\n", srv.txn_coh_cnt);
      $fwrite(fd, "    \"bus_irq_debug\": %0d,\n", srv.txn_bus_cnt);
      $fwrite(fd, "    \"dcls_tmr_sentinel\": %0d\n", srv.txn_dcls_cnt);
      $fwrite(fd, "  },\n");
      $fwrite(fd, "  \"functional_cross_coverage\": {\n");
      $fwrite(fd, "    \"hit_bins\": %0d,\n", h_all);
      $fwrite(fd, "    \"total_bins\": %0d,\n", t_all);
      $fwrite(fd, "    \"coverage_pct\": %0.2f,\n", pct_all);
      $fwrite(fd, "    \"gate_min_pct\": 95.00,\n");
      $fwrite(fd, "    \"gate_pass\": %s\n", (pct_all >= 95.0 && srv.error_cnt == 0 && srv.sva_viol_cnt == 0) ? "true" : "false");
      $fwrite(fd, "  },\n");
      $fwrite(fd, "  \"suites\": {\n");
      $fwrite(fd, "    \"seq_multicore_coherence_litmus\": {\n");
      $fwrite(fd, "      \"hit_bins\": %0d, \"total_bins\": %0d, \"coverage_pct\": %0.2f,\n", h1, t1, pct1);
      $fwrite(fd, "      \"covergroups\": {\n");
      $fwrite(fd, "        \"cx_cluster_x_litmus\": {\"hit\": %0d, \"total\": 18},\n", cg_lit_h);
      $fwrite(fd, "        \"cx_master_x_bank_6m4b\": {\"hit\": %0d, \"total\": 24},\n", cg_6m_h);
      $fwrite(fd, "        \"cx_prct_x_probe\": {\"hit\": %0d, \"total\": 6},\n", cg_prct_h);
      $fwrite(fd, "        \"cx_moxor_mode_x_ras\": {\"hit\": %0d, \"total\": 12},\n", cg_mox_h);
      $fwrite(fd, "        \"cx_moxor_ras_recovery\": {\"hit\": %0d, \"total\": 4},\n", cg_ras_h);
      $fwrite(fd, "        \"cx_dom_iso_x_barrier\": {\"hit\": %0d, \"total\": 16},\n", cg_dom_h);
      $fwrite(fd, "        \"cx_far_amo_ops\": {\"hit\": %0d, \"total\": 10},\n", cg_amo_h);
      $fwrite(fd, "        \"cx_order_x_snoop\": {\"hit\": %0d, \"total\": 4}\n", cg_ord_h);
      $fwrite(fd, "      }\n");
      $fwrite(fd, "    },\n");
      $fwrite(fd, "    \"seq_bus_irq_debug_rand\": {\n");
      $fwrite(fd, "      \"hit_bins\": %0d, \"total_bins\": %0d, \"coverage_pct\": %0.2f,\n", h2, t2, pct2);
      $fwrite(fd, "      \"covergroups\": {\n");
      $fwrite(fd, "        \"cx_axi4_burst_x_resp\": {\"hit\": %0d, \"total\": 24},\n", cg_axi_h);
      $fwrite(fd, "        \"cx_tlc_op_x_burst\": {\"hit\": %0d, \"total\": 8},\n", cg_tlc_h);
      $fwrite(fd, "        \"cx_aclint_mode_x_hart\": {\"hit\": %0d, \"total\": 12},\n", cg_acl_h);
      $fwrite(fd, "        \"cx_plic_trig_x_prio\": {\"hit\": %0d, \"total\": 6},\n", cg_pli_h);
      $fwrite(fd, "        \"cx_aia_src_x_target\": {\"hit\": %0d, \"total\": 9},\n", cg_aia_h);
      $fwrite(fd, "        \"cx_imsic_race_x_endian\": {\"hit\": %0d, \"total\": 4},\n", cg_ims_h);
      $fwrite(fd, "        \"cx_jtag_dbg_ops\": {\"hit\": %0d, \"total\": 8}\n", cg_jtg_h);
      $fwrite(fd, "      }\n");
      $fwrite(fd, "    },\n");
      $fwrite(fd, "    \"seq_dcls_tmr_fault_inject\": {\n");
      $fwrite(fd, "      \"hit_bins\": %0d, \"total_bins\": %0d, \"coverage_pct\": %0.2f,\n", h3, t3, pct3);
      $fwrite(fd, "      \"covergroups\": {\n");
      $fwrite(fd, "        \"cx_dcls_mode_trans\": {\"hit\": %0d, \"total\": 6},\n", cg_dtr_h);
      $fwrite(fd, "        \"cx_dcls_fault_channels\": {\"hit\": %0d, \"total\": 10},\n", cg_df_h);
      $fwrite(fd, "        \"cx_tmr_skew_x_fault\": {\"hit\": %0d, \"total\": 12},\n", cg_tmr_h);
      $fwrite(fd, "        \"cx_xver_mode_x_event\": {\"hit\": %0d, \"total\": 8},\n", cg_xvr_h);
      $fwrite(fd, "        \"cx_audit_fence_cores\": {\"hit\": %0d, \"total\": 12},\n", cg_aud_h);
      $fwrite(fd, "        \"cx_sentinel_cause_x_bank_and_rail\": {\"hit\": %0d, \"total\": 26}\n", cg_snt_h);
      $fwrite(fd, "      }\n");
      $fwrite(fd, "    }\n");
      $fwrite(fd, "  }\n");
      $fwrite(fd, "}\n");
      $fclose(fd);
    endfunction
  endclass

endpackage : mosaic_cluster_uvm_pkg

`endif // MOSAIC_CLUSTER_UVM_PKG_SV_
