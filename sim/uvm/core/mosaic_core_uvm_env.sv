// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/core/mosaic_core_uvm_env.sv
// Full IEEE 1800.2 Core UVM Verification Environment (`mosaic_core_uvm_env`):
//   - `uvm_core_bfm_base`: abstract live DUT bridge bound by `tb_uvm_core_top`
//   - `mosaic_core_driver` (`uvm_driver #(core_prog_item)`)
//   - `mosaic_core_monitor` (`uvm_monitor` with `uvm_analysis_port #(rvfi_commit_txn)`)
//   - `mosaic_core_agent` (`uvm_agent` connecting sequencer -> driver + monitor)
//   - `mosaic_core_uvm_env` (`uvm_env` connecting monitor.ap -> rvfi_scoreboard)
//   - Concrete UVM Tests:
//       * `test_rva23_rvv_rand`
//       * `test_mmu_pg16k_hext_rand`
//       * `test_chimera_aux6_rand`
//       * `test_elf_spike_golden` (CoreMark / Dhrystone Spike-golden check!)
//       * `test_all_combined`
//
// Strictly R01-compliant & Verilator 5.052 -Wall clean.
// ============================================================================

`ifndef MOSAIC_CORE_UVM_ENV_SV_
`define MOSAIC_CORE_UVM_ENV_SV_

package mosaic_core_uvm_env_pkg;
  import mosaic_uvm_pkg::*;
  import mosaic_rvfi_sb_pkg::*;
  import mosaic_seq_common_pkg::*;
  import seq_rva23_rvv_rand_pkg::*;
  import seq_mmu_pg16k_hext_rand_pkg::*;
  import seq_chimera_aux6_rand_pkg::*;

  // ------------------------------------------------ Abstract Live DUT BFM
  virtual class uvm_core_bfm_base;
    uvm_analysis_port #(rvfi_commit_txn) mon_ap;
    mosaic_rvfi_scoreboard               sb_ref;
    longint unsigned                     total_sim_cycles;

    function new();
      mon_ap           = null;
      sb_ref           = null;
      total_sim_cycles = 64'd0;
    endfunction

    pure virtual task execute_prog(core_prog_item item);
  endclass

  // ---------------------------------------------------- Core UVM Monitor
  class mosaic_core_monitor extends uvm_monitor;
    uvm_analysis_port #(rvfi_commit_txn) ap;
    uvm_core_bfm_base                    bfm;

    function new(string name = "mosaic_core_monitor", uvm_component parent = null);
      super.new(name, parent);
      ap  = new("ap");
      bfm = null;
    endfunction

    virtual function string get_type_name();
      return "mosaic_core_monitor";
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      if (bfm != null) begin
        bfm.mon_ap = ap;
      end
    endfunction
  endclass

  // ----------------------------------------------------- Core UVM Driver
  class mosaic_core_driver extends uvm_driver #(core_prog_item);
    uvm_core_bfm_base bfm;
    bit               stop_driver;
    int unsigned      items_driven;

    function new(string name = "mosaic_core_driver", uvm_component parent = null);
      super.new(name, parent);
      bfm          = null;
      stop_driver  = 1'b0;
      items_driven = 0;
    endfunction

    virtual function string get_type_name();
      return "mosaic_core_driver";
    endfunction

    virtual task run_phase(uvm_phase phase);
      automatic core_prog_item req;
      super.run_phase(phase);
      if (seq_item_port == null || bfm == null) begin
        uvm_report_fatal("DRV", "seq_item_port or bfm not bound!");
        return;
      end
      while (!stop_driver) begin
        seq_item_port.get_next_item(req);
        if (req == null) begin
          seq_item_port.item_done();
          break;
        end
        uvm_report_info("DRV", {"Driving ", req.prog_name, " on live w4_chimera_mpu_top"}, UVM_HIGH);
        bfm.execute_prog(req);
        items_driven = items_driven + 1;
        seq_item_port.item_done();
      end
    endtask
  endclass

  // ------------------------------------------------------ Core UVM Agent
  class mosaic_core_agent extends uvm_agent;
    uvm_sequencer #(core_prog_item) sqr;
    mosaic_core_driver              drv;
    mosaic_core_monitor             mon;
    uvm_core_bfm_base               bfm;

    function new(string name = "mosaic_core_agent", uvm_component parent = null,
                 uvm_core_bfm_base bfm_h = null);
      super.new(name, parent);
      bfm = bfm_h;
      sqr = null;
      drv = null;
      mon = null;
    endfunction

    virtual function string get_type_name();
      return "mosaic_core_agent";
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      sqr = new("sqr", this);
      drv = new("drv", this);
      mon = new("mon", this);
      drv.bfm = bfm;
      mon.bfm = bfm;
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      drv.seq_item_port = sqr;
    endfunction
  endclass

  // -------------------------------------------------- Core UVM Environment
  class mosaic_core_uvm_env extends uvm_env;
    mosaic_core_agent      agent;
    mosaic_rvfi_scoreboard sb;
    uvm_core_bfm_base      bfm;

    function new(string name = "mosaic_core_uvm_env", uvm_component parent = null,
                 uvm_core_bfm_base bfm_h = null);
      super.new(name, parent);
      bfm   = bfm_h;
      agent = null;
      sb    = null;
    endfunction

    virtual function string get_type_name();
      return "mosaic_core_uvm_env";
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      agent = new("agent", this, bfm);
      sb    = new("sb", this);
      if (bfm != null) begin
        bfm.sb_ref = sb;
      end
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      super.connect_phase(phase);
      agent.mon.ap.connect(sb.analysis_export);
    endfunction
  endclass

  // --------------------------------------------------- Base Core UVM Test
  virtual class mosaic_core_base_test extends uvm_test;
    mosaic_core_uvm_env env;
    uvm_core_bfm_base   bfm;
    int unsigned        seed_val;
    int unsigned        inject_fault_mode;
    string              cov_out_path;

    function new(string name = "mosaic_core_base_test", uvm_core_bfm_base bfm_h = null,
                 int unsigned seed = 1, int unsigned fault_mode = 0, string cov_path = "");
      super.new(name, null);
      bfm               = bfm_h;
      seed_val          = seed;
      inject_fault_mode = fault_mode;
      cov_out_path      = cov_path;
      env               = null;
    endfunction

    virtual function void build_phase(uvm_phase phase);
      super.build_phase(phase);
      env = new("env", this, bfm);
    endfunction

    virtual function void start_of_simulation_phase(uvm_phase phase);
      super.start_of_simulation_phase(phase);
      env.sb.inject_fault_mode = inject_fault_mode;
      if (inject_fault_mode != 0) begin
        uvm_report_server::get_server().set_quiet_errors(1'b1);
      end
    endfunction

    virtual task run_sequences();
    endtask

    virtual task run_phase(uvm_phase phase);
      super.run_phase(phase);
      phase.raise_objection(get_name());
      fork
        env.agent.drv.run_phase(phase);
        begin
          run_sequences();
          // Terminate driver loop cleanly
          env.agent.drv.stop_driver = 1'b1;
          env.agent.sqr.put_item(null);
        end
      join
      phase.drop_objection(get_name());
    endtask

    virtual function void report_phase(uvm_phase phase);
      automatic uvm_report_server srv = uvm_report_server::get_server();
      super.report_phase(phase);
      if (cov_out_path != "") begin
        if (!env.sb.cov_db.export_json(
                cov_out_path, get_name(), seed_val,
                env.sb.total_commits, bfm.total_sim_cycles,
                srv.get_severity_count(UVM_ERROR), srv.get_sva_error_count())) begin
          uvm_report_error("TEST", {"Could not export coverage JSON: ", cov_out_path});
        end
      end
    endfunction
  endclass

  // ----------------------------------------- Concrete Test 1: RVA23 + RVV
  class test_rva23_rvv_rand extends mosaic_core_base_test;
    function new(uvm_core_bfm_base bfm_h, int unsigned seed, int unsigned fault_mode, string cov_path);
      super.new("test_rva23_rvv_rand", bfm_h, seed, fault_mode, cov_path);
    endfunction

    virtual task run_sequences();
      automatic seq_rva23_rvv_rand s1 = new("seq_rva23_rvv_rand", seed_val, env.sb);
      s1.start(env.agent.sqr);
    endtask
  endclass

  // ----------------------------------------- Concrete Test 2: MMU/PG16K/H-Ext
  class test_mmu_pg16k_hext_rand extends mosaic_core_base_test;
    function new(uvm_core_bfm_base bfm_h, int unsigned seed, int unsigned fault_mode, string cov_path);
      super.new("test_mmu_pg16k_hext_rand", bfm_h, seed, fault_mode, cov_path);
    endfunction

    virtual task run_sequences();
      automatic seq_mmu_pg16k_hext_rand s2 = new("seq_mmu_pg16k_hext_rand", seed_val, env.sb);
      s2.start(env.agent.sqr);
    endtask
  endclass

  // ----------------------------------------- Concrete Test 3: Chimera/aux6
  class test_chimera_aux6_rand extends mosaic_core_base_test;
    function new(uvm_core_bfm_base bfm_h, int unsigned seed, int unsigned fault_mode, string cov_path);
      super.new("test_chimera_aux6_rand", bfm_h, seed, fault_mode, cov_path);
    endfunction

    virtual task run_sequences();
      automatic seq_chimera_aux6_rand s3 = new("seq_chimera_aux6_rand", seed_val, env.sb);
      s3.start(env.agent.sqr);
    endtask
  endclass

  // ----------------------------------------- Concrete Test 4: Spike-Golden ELF
  class seq_elf_spike_golden extends uvm_sequence #(core_prog_item);
    string                 elf_path;
    longint unsigned       sig0, sig1, sig2, sig3;
    mosaic_rvfi_scoreboard m_sb;

    function new(string name, string path,
                 longint unsigned s0, longint unsigned s1,
                 longint unsigned s2, longint unsigned s3,
                 mosaic_rvfi_scoreboard sb);
      super.new(name);
      elf_path = path;
      sig0     = s0;
      sig1     = s1;
      sig2     = s2;
      sig3     = s3;
      m_sb     = sb;
    endfunction

    virtual task body();
      automatic core_prog_item req = new("elf_spike_golden_item");
      uvm_mem_clear();
      uvm_mem_set_tohost_addr(K_ELF_TOHOST);
      if (uvm_mem_load_elf64(elf_path) == 0) begin
        uvm_report_error("SEQ_ELF", {"Failed to load ELF64 binary: ", elf_path});
        return;
      end
      req.prog_name      = elf_path;
      req.reset_pc       = K_PROG_M;
      req.tohost_addr    = K_ELF_TOHOST;
      req.max_cycles     = 8000000;
      req.cache_en       = 1'b1;
      req.bpu_en         = 1'b1;
      req.fast_fetch_en  = 1'b1;
      req.load_dbt_pack  = 1'b0;
      req.elf_mode       = 1'b1;
      req.imem_stall_pct = 0;
      req.dmem_stall_pct = 0;

      start_item(req);
      finish_item(req);

      if (!req.completed_ok) begin
        uvm_report_error("SEQ_ELF", {"ELF execution timed out: ", elf_path});
      end else if (m_sb != null) begin
        if (!m_sb.verify_elf_signature(elf_path, sig0, sig1, sig2, sig3)) begin
          uvm_report_error("SEQ_ELF", {"Spike-golden signature mismatch on ", elf_path});
        end
      end
    endtask
  endclass

  class test_elf_spike_golden extends mosaic_core_base_test;
    string           elf_path;
    longint unsigned sig0, sig1, sig2, sig3;

    function new(uvm_core_bfm_base bfm_h, int unsigned seed, int unsigned fault_mode,
                 string cov_path, string epath,
                 longint unsigned s0, longint unsigned s1,
                 longint unsigned s2, longint unsigned s3);
      super.new("test_elf_spike_golden", bfm_h, seed, fault_mode, cov_path);
      elf_path = epath;
      sig0     = s0;
      sig1     = s1;
      sig2     = s2;
      sig3     = s3;
    endfunction

    virtual task run_sequences();
      automatic seq_elf_spike_golden se = new("seq_elf_spike_golden", elf_path, sig0, sig1, sig2, sig3, env.sb);
      se.start(env.agent.sqr);
    endtask
  endclass

  // ----------------------------------------- Concrete Test 5: All 3 Combined
  class test_all_combined extends mosaic_core_base_test;
    function new(uvm_core_bfm_base bfm_h, int unsigned seed, int unsigned fault_mode, string cov_path);
      super.new("test_all_combined", bfm_h, seed, fault_mode, cov_path);
    endfunction

    virtual task run_sequences();
      automatic seq_rva23_rvv_rand      s1 = new("seq_rva23_rvv_rand",      seed_val, env.sb);
      automatic seq_mmu_pg16k_hext_rand s2 = new("seq_mmu_pg16k_hext_rand", seed_val, env.sb);
      automatic seq_chimera_aux6_rand   s3 = new("seq_chimera_aux6_rand",   seed_val, env.sb);
      s1.start(env.agent.sqr);
      s2.start(env.agent.sqr);
      s3.start(env.agent.sqr);
    endtask
  endclass

endpackage : mosaic_core_uvm_env_pkg

`endif // MOSAIC_CORE_UVM_ENV_SV_
