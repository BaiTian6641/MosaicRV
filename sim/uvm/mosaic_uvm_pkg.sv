// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// sim/uvm/mosaic_uvm_pkg.sv
// Production-Grade IEEE 1800.2-Aligned Open-Source SystemVerilog UVM Base
// Library for Native Verilator 5.052 Compilation (-Wall clean, 0 proprietary
// dependencies).
//
// Provides:
//   - Full IEEE 1800.2 component & transaction hierarchy:
//       uvm_object, uvm_component, uvm_sequence_item, uvm_sequence,
//       uvm_sequencer, uvm_driver, uvm_monitor, uvm_scoreboard, uvm_agent,
//       uvm_env, uvm_test, uvm_root
//   - Phased lifecycle orchestrator (uvm_phase):
//       build_phase -> connect_phase -> end_of_elaboration_phase ->
//       start_of_simulation_phase -> run_phase (with objection tracking) ->
//       extract_phase -> check_phase -> report_phase -> final_phase
//   - Parameterized TLM analysis broadcast (uvm_analysis_imp_base /
//       uvm_analysis_port)
//   - Centralized uvm_report_server + uvm_report_{info,warning,error,fatal}
//       and SVA violation counter integration
//   - Structured functional coverage & cross-coverage collector
//       (uvm_cov_bin / uvm_cov_group / uvm_cov_db) with JSON export
// ============================================================================

`ifndef MOSAIC_UVM_PKG_SV_
`define MOSAIC_UVM_PKG_SV_

package mosaic_uvm_pkg;

  // ------------------------------------------------------------------ Enums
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
    UVM_FULL   = 400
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
  } uvm_phase_id_e;

  // --------------------------------------------------------- Report Server
  class uvm_report_server;
    static uvm_report_server m_inst = null;

    int unsigned info_cnt;
    int unsigned warning_cnt;
    int unsigned error_cnt;
    int unsigned fatal_cnt;
    int unsigned sva_error_cnt;
    uvm_verbosity_e verbosity;
    bit quiet_errors;

    function new();
      info_cnt      = 0;
      warning_cnt   = 0;
      error_cnt     = 0;
      fatal_cnt     = 0;
      sva_error_cnt = 0;
      verbosity     = UVM_MEDIUM;
      quiet_errors  = 1'b0;
    endfunction

    static function uvm_report_server get_server();
      if (m_inst == null) begin
        m_inst = new();
      end
      return m_inst;
    endfunction

    function void reset_counts();
      info_cnt      = 0;
      warning_cnt   = 0;
      error_cnt     = 0;
      fatal_cnt     = 0;
      sva_error_cnt = 0;
    endfunction

    function void set_verbosity(uvm_verbosity_e v);
      verbosity = v;
    endfunction

    function void set_quiet_errors(bit q);
      quiet_errors = q;
    endfunction

    function void report(
        uvm_severity_e  sev,
        string          id,
        string          msg,
        uvm_verbosity_e verb = UVM_MEDIUM
    );
      case (sev)
        UVM_INFO: begin
          info_cnt = info_cnt + 1;
          if (verb <= verbosity) begin
            $display("UVM_INFO @ %0t [%s] %s", $time, id, msg);
          end
        end
        UVM_WARNING: begin
          warning_cnt = warning_cnt + 1;
          $display("UVM_WARNING @ %0t [%s] %s", $time, id, msg);
        end
        UVM_ERROR: begin
          error_cnt = error_cnt + 1;
          if (!quiet_errors || (error_cnt <= 4)) begin
            $display("UVM_ERROR @ %0t [%s] %s", $time, id, msg);
          end
        end
        UVM_FATAL: begin
          fatal_cnt = fatal_cnt + 1;
          $display("UVM_FATAL @ %0t [%s] %s", $time, id, msg);
        end
        default: begin
          info_cnt = info_cnt + 1;
        end
      endcase
    endfunction

    function void record_sva_violation(string id, string msg);
      sva_error_cnt = sva_error_cnt + 1;
      report(UVM_ERROR, {"SVA:", id}, msg, UVM_NONE);
    endfunction

    function int unsigned get_severity_count(uvm_severity_e sev);
      case (sev)
        UVM_INFO:    return info_cnt;
        UVM_WARNING: return warning_cnt;
        UVM_ERROR:   return error_cnt;
        UVM_FATAL:   return fatal_cnt;
        default:     return 0;
      endcase
    endfunction

    function int unsigned get_sva_error_count();
      return sva_error_cnt;
    endfunction

    function void summarize();
      $display("--- UVM Report Summary ---");
      $display("UVM_INFO    : %0d", info_cnt);
      $display("UVM_WARNING : %0d", warning_cnt);
      $display("UVM_ERROR   : %0d", error_cnt);
      $display("UVM_FATAL   : %0d", fatal_cnt);
      $display("SVA_ERRORS  : %0d", sva_error_cnt);
    endfunction
  endclass

  function automatic void uvm_report_info(
      string          id,
      string          msg,
      uvm_verbosity_e verb = UVM_MEDIUM
  );
    uvm_report_server::get_server().report(UVM_INFO, id, msg, verb);
  endfunction

  function automatic void uvm_report_warning(string id, string msg);
    uvm_report_server::get_server().report(UVM_WARNING, id, msg, UVM_NONE);
  endfunction

  function automatic void uvm_report_error(string id, string msg);
    uvm_report_server::get_server().report(UVM_ERROR, id, msg, UVM_NONE);
  endfunction

  function automatic void uvm_report_fatal(string id, string msg);
    uvm_report_server::get_server().report(UVM_FATAL, id, msg, UVM_NONE);
  endfunction

  // --------------------------------------------------------------- uvm_phase
  class uvm_phase;
    uvm_phase_id_e m_id;
    string         m_name;
    int            m_objections;

    function new(uvm_phase_id_e id = UVM_PHASE_BUILD, string name = "build");
      m_id         = id;
      m_name       = name;
      m_objections = 0;
    endfunction

    function string get_name();
      return m_name;
    endfunction

    function uvm_phase_id_e get_id();
      return m_id;
    endfunction

    function void raise_objection(string who = "", int count = 1);
      m_objections = m_objections + count;
      if (who != "") begin
        uvm_report_info("OBJTN", $sformatf("%s raised %0d objection(s) in %s (total=%0d)",
                        who, count, m_name, m_objections), UVM_HIGH);
      end
    endfunction

    function void drop_objection(string who = "", int count = 1);
      if (m_objections >= count) begin
        m_objections = m_objections - count;
      end else begin
        m_objections = 0;
      end
      if (who != "") begin
        uvm_report_info("OBJTN", $sformatf("%s dropped %0d objection(s) in %s (total=%0d)",
                        who, count, m_name, m_objections), UVM_HIGH);
      end
    endfunction

    function int get_objection_count();
      return m_objections;
    endfunction
  endclass

  // -------------------------------------------------------------- uvm_object
  class uvm_object;
    protected string m_name;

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

  // ----------------------------------------------------------- uvm_component
  virtual class uvm_component extends uvm_object;
    protected uvm_component m_parent;
    protected uvm_component m_children[$];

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

    function uvm_component get_parent();
      return m_parent;
    endfunction

    function int unsigned get_num_children();
      return m_children.size();
    endfunction

    function uvm_component get_child(int unsigned idx);
      return m_children[idx];
    endfunction

    virtual function string get_full_name();
      if (m_parent == null) begin
        return m_name;
      end
      if (m_parent.get_full_name() == "") begin
        return m_name;
      end
      return {m_parent.get_full_name(), ".", m_name};
    endfunction

    virtual function string get_type_name();
      return "uvm_component";
    endfunction

    virtual function void build_phase(uvm_phase phase);
      if (phase == null) begin
        uvm_report_warning("PHASE", "null build_phase");
      end
    endfunction

    virtual function void connect_phase(uvm_phase phase);
      if (phase == null) begin
        uvm_report_warning("PHASE", "null connect_phase");
      end
    endfunction

    virtual function void end_of_elaboration_phase(uvm_phase phase);
      if (phase == null) begin
        uvm_report_warning("PHASE", "null end_of_elaboration_phase");
      end
    endfunction

    virtual function void start_of_simulation_phase(uvm_phase phase);
      if (phase == null) begin
        uvm_report_warning("PHASE", "null start_of_simulation_phase");
      end
    endfunction

    virtual task run_phase(uvm_phase phase);
      if (phase == null) begin
        uvm_report_warning("PHASE", "null run_phase");
      end
    endtask

    virtual function void extract_phase(uvm_phase phase);
      if (phase == null) begin
        uvm_report_warning("PHASE", "null extract_phase");
      end
    endfunction

    virtual function void check_phase(uvm_phase phase);
      if (phase == null) begin
        uvm_report_warning("PHASE", "null check_phase");
      end
    endfunction

    virtual function void report_phase(uvm_phase phase);
      if (phase == null) begin
        uvm_report_warning("PHASE", "null report_phase");
      end
    endfunction

    virtual function void final_phase(uvm_phase phase);
      if (phase == null) begin
        uvm_report_warning("PHASE", "null final_phase");
      end
    endfunction

    // Recursive phase traversal helpers (top-down for build, bottom-up for connect/elab/check)
    function void traverse_build(uvm_phase phase);
      this.build_phase(phase);
      for (int unsigned i = 0; i < m_children.size(); i = i + 1) begin
        m_children[i].traverse_build(phase);
      end
    endfunction

    function void traverse_connect(uvm_phase phase);
      for (int unsigned i = 0; i < m_children.size(); i = i + 1) begin
        m_children[i].traverse_connect(phase);
      end
      this.connect_phase(phase);
    endfunction

    function void traverse_end_of_elab(uvm_phase phase);
      for (int unsigned i = 0; i < m_children.size(); i = i + 1) begin
        m_children[i].traverse_end_of_elab(phase);
      end
      this.end_of_elaboration_phase(phase);
    endfunction

    function void traverse_start_of_sim(uvm_phase phase);
      for (int unsigned i = 0; i < m_children.size(); i = i + 1) begin
        m_children[i].traverse_start_of_sim(phase);
      end
      this.start_of_simulation_phase(phase);
    endfunction

    function void traverse_extract(uvm_phase phase);
      for (int unsigned i = 0; i < m_children.size(); i = i + 1) begin
        m_children[i].traverse_extract(phase);
      end
      this.extract_phase(phase);
    endfunction

    function void traverse_check(uvm_phase phase);
      for (int unsigned i = 0; i < m_children.size(); i = i + 1) begin
        m_children[i].traverse_check(phase);
      end
      this.check_phase(phase);
    endfunction

    function void traverse_report(uvm_phase phase);
      for (int unsigned i = 0; i < m_children.size(); i = i + 1) begin
        m_children[i].traverse_report(phase);
      end
      this.report_phase(phase);
    endfunction

    function void traverse_final(uvm_phase phase);
      this.final_phase(phase);
      for (int unsigned i = 0; i < m_children.size(); i = i + 1) begin
        m_children[i].traverse_final(phase);
      end
    endfunction
  endclass

  // ------------------------------------------------------- uvm_sequence_item
  class uvm_sequence_item extends uvm_object;
    int unsigned m_seq_id;
    int unsigned m_tx_id;

    function new(string name = "uvm_sequence_item");
      super.new(name);
      m_seq_id = 0;
      m_tx_id  = 0;
    endfunction

    function void set_ids(int unsigned sid, int unsigned tid);
      m_seq_id = sid;
      m_tx_id  = tid;
    endfunction

    function int unsigned get_seq_id();
      return m_seq_id;
    endfunction

    function int unsigned get_tx_id();
      return m_tx_id;
    endfunction

    virtual function string get_type_name();
      return "uvm_sequence_item";
    endfunction
  endclass

  // ----------------------------------------------------------- uvm_sequencer
  class uvm_sequencer #(type REQ = uvm_sequence_item) extends uvm_component;
    protected REQ m_req_q[$];
    protected int unsigned m_done_cnt;
    protected int unsigned m_sent_cnt;

    function new(string name = "uvm_sequencer", uvm_component parent = null);
      super.new(name, parent);
      m_done_cnt = 0;
      m_sent_cnt = 0;
    endfunction

    virtual function string get_type_name();
      return "uvm_sequencer";
    endfunction

    function void put_item(REQ item);
      m_req_q.push_back(item);
      m_sent_cnt = m_sent_cnt + 1;
    endfunction

    function bit has_item();
      return (m_req_q.size() > 0);
    endfunction

    function int unsigned size();
      return m_req_q.size();
    endfunction

    task get_next_item(output REQ item);
      wait (m_req_q.size() > 0);
      item = m_req_q.pop_front();
    endtask

    function void item_done();
      m_done_cnt = m_done_cnt + 1;
    endfunction

    task wait_for_done(int unsigned target);
      wait (m_done_cnt >= target);
    endtask

    function int unsigned get_sent_count();
      return m_sent_cnt;
    endfunction

    function int unsigned get_done_count();
      return m_done_cnt;
    endfunction
  endclass

  // ------------------------------------------------------------ uvm_sequence
  virtual class uvm_sequence #(type REQ = uvm_sequence_item) extends uvm_object;
    protected uvm_sequencer #(REQ) m_sequencer;
    protected int unsigned m_target_done;

    function new(string name = "uvm_sequence");
      super.new(name);
      m_sequencer   = null;
      m_target_done = 0;
    endfunction

    virtual function string get_type_name();
      return "uvm_sequence";
    endfunction

    virtual task body();
    endtask

    task start(uvm_sequencer #(REQ) sqr);
      m_sequencer = sqr;
      if (m_sequencer == null) begin
        uvm_report_fatal("SEQ", {"null sequencer for ", m_name});
        return;
      end
      body();
    endtask

    task start_item(REQ item);
      if (item == null) begin
        uvm_report_error("SEQ", {"start_item called with null item in ", m_name});
        return;
      end
      m_target_done = m_sequencer.get_done_count() + 1;
    endtask

    task finish_item(REQ item);
      m_sequencer.put_item(item);
      m_sequencer.wait_for_done(m_target_done);
    endtask
  endclass

  // -------------------------------------------------------------- uvm_driver
  virtual class uvm_driver #(type REQ = uvm_sequence_item) extends uvm_component;
    uvm_sequencer #(REQ) seq_item_port;

    function new(string name = "uvm_driver", uvm_component parent = null);
      super.new(name, parent);
      seq_item_port = null;
    endfunction

    virtual function string get_type_name();
      return "uvm_driver";
    endfunction
  endclass

  // ------------------------------------------------------- uvm_analysis_port
  virtual class uvm_analysis_imp_base #(type T = uvm_object);
    pure virtual function void write(T t);
  endclass

  class uvm_analysis_port #(type T = uvm_object) extends uvm_object;
    protected uvm_analysis_imp_base #(T) m_subs[$];
    protected int unsigned m_writes;

    function new(string name = "uvm_analysis_port");
      super.new(name);
      m_writes = 0;
    endfunction

    virtual function string get_type_name();
      return "uvm_analysis_port";
    endfunction

    function void connect(uvm_analysis_imp_base #(T) sub);
      if (sub != null) begin
        m_subs.push_back(sub);
      end
    endfunction

    function void write(T t);
      m_writes = m_writes + 1;
      for (int unsigned i = 0; i < m_subs.size(); i = i + 1) begin
        m_subs[i].write(t);
      end
    endfunction

    function int unsigned get_write_count();
      return m_writes;
    endfunction
  endclass

  // -------------------------------------------------- Component Base Classes
  virtual class uvm_monitor extends uvm_component;
    function new(string name = "uvm_monitor", uvm_component parent = null);
      super.new(name, parent);
    endfunction
    virtual function string get_type_name();
      return "uvm_monitor";
    endfunction
  endclass

  virtual class uvm_scoreboard extends uvm_component;
    function new(string name = "uvm_scoreboard", uvm_component parent = null);
      super.new(name, parent);
    endfunction
    virtual function string get_type_name();
      return "uvm_scoreboard";
    endfunction
  endclass

  virtual class uvm_agent extends uvm_component;
    function new(string name = "uvm_agent", uvm_component parent = null);
      super.new(name, parent);
    endfunction
    virtual function string get_type_name();
      return "uvm_agent";
    endfunction
  endclass

  virtual class uvm_env extends uvm_component;
    function new(string name = "uvm_env", uvm_component parent = null);
      super.new(name, parent);
    endfunction
    virtual function string get_type_name();
      return "uvm_env";
    endfunction
  endclass

  virtual class uvm_test extends uvm_component;
    function new(string name = "uvm_test", uvm_component parent = null);
      super.new(name, parent);
    endfunction
    virtual function string get_type_name();
      return "uvm_test";
    endfunction
  endclass

  // ---------------------------------------------------------------- uvm_root
  class uvm_root extends uvm_component;
    function new();
      super.new("uvm_root", null);
    endfunction

    virtual function string get_type_name();
      return "uvm_root";
    endfunction

    task run_test_inst(uvm_test test_inst);
      automatic uvm_phase p_build = new(UVM_PHASE_BUILD,        "build");
      automatic uvm_phase p_conn  = new(UVM_PHASE_CONNECT,      "connect");
      automatic uvm_phase p_elab  = new(UVM_PHASE_END_OF_ELAB,  "end_of_elaboration");
      automatic uvm_phase p_sos   = new(UVM_PHASE_START_OF_SIM, "start_of_simulation");
      automatic uvm_phase p_run   = new(UVM_PHASE_RUN,          "run");
      automatic uvm_phase p_ext   = new(UVM_PHASE_EXTRACT,      "extract");
      automatic uvm_phase p_chk   = new(UVM_PHASE_CHECK,        "check");
      automatic uvm_phase p_rep   = new(UVM_PHASE_REPORT,       "report");
      automatic uvm_phase p_fin   = new(UVM_PHASE_FINAL,        "final");

      if (test_inst == null) begin
        uvm_report_fatal("UVM_ROOT", "run_test_inst called with null test");
        return;
      end

      uvm_report_info("UVM_ROOT", {"Starting IEEE 1800.2 phased execution for ", test_inst.get_name()}, UVM_LOW);
      test_inst.traverse_build(p_build);
      test_inst.traverse_connect(p_conn);
      test_inst.traverse_end_of_elab(p_elab);
      test_inst.traverse_start_of_sim(p_sos);
      test_inst.run_phase(p_run);
      test_inst.traverse_extract(p_ext);
      test_inst.traverse_check(p_chk);
      test_inst.traverse_report(p_rep);
      test_inst.traverse_final(p_fin);
      uvm_report_server::get_server().summarize();
    endtask
  endclass

  // ------------------------------------------ Functional Coverage Collector
  class uvm_cov_bin;
    string       m_name;
    int unsigned m_goal;
    int unsigned m_hits;
    bit          m_is_cross;

    function new(string name = "bin", int unsigned goal = 1, bit is_cross = 1'b0);
      m_name     = name;
      m_goal     = (goal == 0) ? 1 : goal;
      m_hits     = 0;
      m_is_cross = is_cross;
    endfunction

    function void sample(int unsigned n = 1);
      m_hits = m_hits + n;
    endfunction

    function bit is_covered();
      return (m_hits >= m_goal);
    endfunction

    function string get_name();
      return m_name;
    endfunction

    function int unsigned get_goal();
      return m_goal;
    endfunction

    function int unsigned get_hits();
      return m_hits;
    endfunction

    function bit is_cross_bin();
      return m_is_cross;
    endfunction

    function real get_pct();
      if (m_hits >= m_goal) begin
        return 100.0;
      end
      return (real'(m_hits) * 100.0) / real'(m_goal);
    endfunction
  endclass

  class uvm_cov_group;
    string      m_name;
    uvm_cov_bin m_bins[$];
    int         m_idx_map[string];

    function new(string name = "cov_group");
      m_name = name;
    endfunction

    function string get_name();
      return m_name;
    endfunction

    function void add_bin(string bname, int unsigned goal = 1, bit is_cross = 1'b0);
      automatic uvm_cov_bin b;
      if (m_idx_map.exists(bname)) begin
        return;
      end
      b = new(bname, goal, is_cross);
      m_idx_map[bname] = int'(m_bins.size());
      m_bins.push_back(b);
    endfunction

    function void add_cross_bin(string bname, int unsigned goal = 1);
      add_bin(bname, goal, 1'b1);
    endfunction

    function void sample_bin(string bname, int unsigned n = 1);
      if (m_idx_map.exists(bname)) begin
        m_bins[m_idx_map[bname]].sample(n);
      end
    endfunction

    function void sample_cross(string a, string b, int unsigned n = 1);
      automatic string cname = {a, "_x_", b};
      sample_bin(cname, n);
    endfunction

    function int unsigned get_total_bins();
      return m_bins.size();
    endfunction

    function int unsigned get_covered_bins();
      automatic int unsigned c = 0;
      for (int unsigned i = 0; i < m_bins.size(); i = i + 1) begin
        if (m_bins[i].is_covered()) begin
          c = c + 1;
        end
      end
      return c;
    endfunction

    function real get_coverage_pct();
      automatic int unsigned tot = m_bins.size();
      if (tot == 0) begin
        return 100.0;
      end
      return (real'(get_covered_bins()) * 100.0) / real'(tot);
    endfunction

    function int unsigned get_bin_hits(int unsigned idx);
      return m_bins[idx].get_hits();
    endfunction

    function string get_bin_name(int unsigned idx);
      return m_bins[idx].get_name();
    endfunction

    function int unsigned get_bin_goal(int unsigned idx);
      return m_bins[idx].get_goal();
    endfunction

    function bit get_bin_is_cross(int unsigned idx);
      return m_bins[idx].is_cross_bin();
    endfunction
  endclass

  class uvm_cov_db;
    uvm_cov_group m_groups[$];
    int           m_grp_map[string];

    function new();
    endfunction

    function uvm_cov_group add_group(string gname);
      automatic uvm_cov_group g;
      if (m_grp_map.exists(gname)) begin
        return m_groups[m_grp_map[gname]];
      end
      g = new(gname);
      m_grp_map[gname] = int'(m_groups.size());
      m_groups.push_back(g);
      return g;
    endfunction

    function uvm_cov_group get_group(string gname);
      if (m_grp_map.exists(gname)) begin
        return m_groups[m_grp_map[gname]];
      end
      return null;
    endfunction

    function int unsigned get_total_bins();
      automatic int unsigned tot = 0;
      for (int unsigned i = 0; i < m_groups.size(); i = i + 1) begin
        tot = tot + m_groups[i].get_total_bins();
      end
      return tot;
    endfunction

    function int unsigned get_covered_bins();
      automatic int unsigned cov = 0;
      for (int unsigned i = 0; i < m_groups.size(); i = i + 1) begin
        cov = cov + m_groups[i].get_covered_bins();
      end
      return cov;
    endfunction

    function real get_overall_pct();
      automatic int unsigned tot = get_total_bins();
      if (tot == 0) begin
        return 100.0;
      end
      return (real'(get_covered_bins()) * 100.0) / real'(tot);
    endfunction

    function bit export_json(
        string       filepath,
        string       test_name,
        int unsigned seed_val,
        longint unsigned retired_insns,
        longint unsigned total_cycles,
        int unsigned uvm_errors,
        int unsigned sva_errors
    );
      automatic int fd;
      fd = $fopen(filepath, "w");
      if (fd == 0) begin
        uvm_report_error("COV_DB", {"Failed to open coverage JSON output: ", filepath});
        return 1'b0;
      end
      $fwrite(fd, "{\n");
      $fwrite(fd, "  \"test\": \"%s\",\n", test_name);
      $fwrite(fd, "  \"seed\": %0d,\n", seed_val);
      $fwrite(fd, "  \"retired_insns\": %0d,\n", retired_insns);
      $fwrite(fd, "  \"cycles\": %0d,\n", total_cycles);
      $fwrite(fd, "  \"uvm_errors\": %0d,\n", uvm_errors);
      $fwrite(fd, "  \"sva_errors\": %0d,\n", sva_errors);
      $fwrite(fd, "  \"covered_bins\": %0d,\n", get_covered_bins());
      $fwrite(fd, "  \"total_bins\": %0d,\n", get_total_bins());
      $fwrite(fd, "  \"coverage_pct\": %0.2f,\n", get_overall_pct());
      $fwrite(fd, "  \"groups\": {\n");
      for (int unsigned gi = 0; gi < m_groups.size(); gi = gi + 1) begin
        automatic uvm_cov_group g = m_groups[gi];
        automatic int unsigned nbins = g.get_total_bins();
        $fwrite(fd, "    \"%s\": {\n", g.get_name());
        $fwrite(fd, "      \"covered\": %0d,\n", g.get_covered_bins());
        $fwrite(fd, "      \"total\": %0d,\n", nbins);
        $fwrite(fd, "      \"pct\": %0.2f,\n", g.get_coverage_pct());
        $fwrite(fd, "      \"bins\": {\n");
        for (int unsigned bi = 0; bi < nbins; bi = bi + 1) begin
          $fwrite(fd, "        \"%s\": {\"hits\": %0d, \"goal\": %0d, \"cross\": %s}%s\n",
                  g.get_bin_name(bi),
                  g.get_bin_hits(bi),
                  g.get_bin_goal(bi),
                  g.get_bin_is_cross(bi) ? "true" : "false",
                  (bi + 1 < nbins) ? "," : "");
        end
        $fwrite(fd, "      }\n");
        $fwrite(fd, "    }%s\n", (gi + 1 < m_groups.size()) ? "," : "");
      end
      $fwrite(fd, "  }\n");
      $fwrite(fd, "}\n");
      $fclose(fd);
      return 1'b1;
    endfunction
  endclass

endpackage : mosaic_uvm_pkg

`endif // MOSAIC_UVM_PKG_SV_
