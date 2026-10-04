// Real queue/pool consumer: data, identities, faults, memory bytes and reservation.
#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <stdexcept>
#include <string>
#include <vector>
#include <map>
#include "Vmosaic_lsu_count_tb.h"
#include "mosaic_platform.h"
#include "sim_common.h"

namespace {
struct Beat { uint32_t id; uint64_t addr, data; uint8_t strb; bool write; };
struct Result { uint32_t gen, tag, dst_gen; uint64_t data, cause, tval; uint8_t mask; bool fault; };
class Bench {
 public:
  Vmosaic_lsu_count_tb dut;
  std::vector<Beat> beats;
  std::vector<Result> results;
  std::map<uint64_t,uint8_t> memory;
  uint64_t cycles = 0;
  uint64_t checks = 0;
  void Require(bool ok, const char* name) {
    ++checks;
    if (!ok) throw std::runtime_error(name);
  }
  void Eval() { dut.clk = 0; dut.eval(); }
  void Tick() {
    Eval();
    if (!dut.rst && dut.mem_valid && dut.mem_ready)
      beats.push_back({dut.mem_id,dut.mem_addr,dut.mem_data,uint8_t(dut.mem_strb),bool(dut.mem_we)});
    if (!dut.rst && dut.result_valid && dut.result_ready)
      results.push_back({dut.result_gen,dut.result_tag,dut.result_dst_gen,dut.result_data,
                         dut.result_cause,dut.result_tval,uint8_t(dut.result_mask),bool(dut.result_fault)});
    dut.clk = 1; dut.eval();
    dut.clk = 0; dut.eval();
    ++cycles;
  }
  void Idle(unsigned n = 1) { for (unsigned i=0;i<n;++i) Tick(); }
  void Reset() {
    dut.load_valid = 0; dut.store_valid = 0; dut.store_commit = 0;
    dut.atomic_valid = 0; dut.atomic_lr = 0; dut.atomic_sc = 0;
    dut.flush = 0; dut.rsp_valid = 0; dut.mem_ready = 1; dut.result_ready = 1;
    dut.rst = 1; Idle(3); dut.rst = 0; Eval();
    beats.clear(); results.clear(); memory.clear();
  }
  void Load(uint32_t gen, uint64_t addr) {
    dut.load_gen = gen; dut.load_addr = addr; dut.load_valid = 1;
    for (unsigned n=0;n<80;++n) { Eval(); if (dut.load_ready) { Tick(); dut.load_valid=0; return; } Tick(); }
    Require(false,"load_allocation_progress");
  }
  void Store(uint32_t gen, uint64_t addr, uint64_t value) {
    dut.store_gen=gen; dut.store_addr=addr; dut.store_data=value; dut.store_valid=1;
    Eval(); Require(dut.store_ready,"store_allocation_progress"); Tick(); dut.store_valid=0;
  }
  void Commit(uint32_t gen) { dut.commit_gen=gen; dut.store_commit=1; Tick(); dut.store_commit=0; }
  Beat WaitBeat(size_t count) {
    for (unsigned n=0;n<80 && beats.size()<count;++n) Tick();
    Require(beats.size()>=count,"memory_beat_progress");
    return beats[count-1];
  }
  void Respond(const Beat& b, uint64_t data, bool fault=false) {
    dut.rsp_id=b.id; dut.rsp_data=data; dut.rsp_fault=fault; dut.rsp_valid=1;
    Eval(); Require(dut.rsp_ready,"response_owned_until_consumed");
    if (b.write && !fault) for (unsigned byte=0;byte<8;++byte)
      if (b.strb & (1u<<byte)) memory[(b.addr & ~uint64_t(7))+byte]=uint8_t(b.data>>(8*byte));
    Tick(); dut.rsp_valid=0; Eval();
  }
  void WaitResults(size_t count) {
    for (unsigned n=0;n<80 && results.size()<count;++n) Tick();
    Require(results.size()==count,"ordered_result_progress");
  }
  void Identity(const Result& r, uint32_t gen) {
    Require(r.gen==gen && r.tag==gen && r.dst_gen==gen+1,"destination_identity_preserved");
  }
  uint64_t Read(uint64_t addr) {
    uint64_t value=0;
    for (unsigned b=0;b<8;++b) value |= uint64_t(memory[addr+b])<<(8*b);
    return value;
  }
  void TwoLoads() {
    Reset();
    Load(1,0x80001000); Beat first=WaitBeat(1);
    Load(2,0x80002000);
    if (MOSAIC_CFG_LSU_UNITS==2) {
      Beat second=WaitBeat(2);
      Require(first.id!=second.id,"two_physical_load_pipe_ids");
      Respond(second,0x8877665544332211ull,true);
      Idle(8); Require(results.empty(),"younger_fault_cannot_retire_before_older_load");
      Respond(first,0x1122334455667788ull);
    } else {
      Idle(8); Require(beats.size()==1,"one_pipe_cannot_accept_second_load");
      Respond(first,0x1122334455667788ull);
      Beat second=WaitBeat(2); Respond(second,0x8877665544332211ull,true);
    }
    WaitResults(2); Identity(results[0],1); Identity(results[1],2);
    Require(!results[0].fault && results[0].data==0x1122334455667788ull,"older_load_owns_data");
    Require(results[1].fault && results[1].cause==5 && results[1].tval==0x80002000,
            "younger_load_owns_fault");
  }
  void Snapshot() {
    Reset();
    constexpr uint64_t addr=0x80003000, value=0xfedcba9876543210ull;
    Store(1,addr,value); Load(2,addr); Beat read=WaitBeat(1);
    Commit(1);
    if (MOSAIC_CFG_LSU_UNITS==2) {
      Beat write=WaitBeat(2); Eval();
      Require(write.write && dut.sq_count==0,"forward_source_removed_while_load_inflight");
      Respond(write,0); Idle(4);
      Respond(read,0x0102030405060708ull);
    } else {
      Respond(read,0x0102030405060708ull);
      Beat write=WaitBeat(2); Respond(write,0);
    }
    WaitResults(1); Identity(results[0],2);
    Require(results[0].data==value && results[0].mask==0xff,
            "forwarding_snapshot_survives_store_removal_bytes");
    Require(Read(addr)==value,"committed_store_writes_exact_bytes");
  }
  void OrderedStores() {
    Reset();
    constexpr uint64_t addr=0x80004000;
    Store(1,addr,0x1111111111111111ull); Store(2,addr,0x2222222222222222ull);
    Commit(1); Commit(2); Beat first=WaitBeat(1);
    Idle(12);
    if (beats.size()>1) {
      // A second hit completing before the older miss visibly reverses bytes.
      Respond(beats[1],0); Respond(first,0); Idle(12);
    } else {
      Load(3,addr); Idle(8);
      Require(beats.size()==1,"memory_load_waits_accepted_store_ack");
      Respond(first,0); Beat second=WaitBeat(2); Respond(second,0);
      Beat read=WaitBeat(3); Respond(read,Read(addr)); WaitResults(1);
      Require(results[0].data==0x2222222222222222ull,"load_after_stores_observes_youngest_bytes");
    }
    Require(Read(addr)==0x2222222222222222ull,"ordinary_stores_keep_final_byte_order");
  }
  void SerialDrain() {
    Reset();
    Load(1,0x80005000); Beat first=WaitBeat(1);
    dut.atomic_valid=1; dut.atomic_gen=2; dut.atomic_lr=1;
    Load(2,0x80006000); Idle(12);
    Require(beats.size()==1,"lr_waits_all_ordinary_pipes_drain");
    Respond(first,0x1111); Beat lr=WaitBeat(2); Respond(lr,0x2222);
    WaitResults(2); Require(dut.reservation_valid,"live_lr_establishes_central_reservation");
  }
  void CancelStalledRequest() {
    Reset();
    dut.mem_ready=0;
    Load(1,0x80009000);
    for (unsigned n=0;n<80 && !dut.mem_valid;++n) Tick();
    Require(dut.mem_valid,"speculative_load_reaches_stalled_memory_port");
    Tick();
    dut.flush=1; Tick(); dut.flush=0;
    Load(2,0x8000a000);
    dut.mem_ready=1;
    for (unsigned n=0;n<80 && beats.empty();++n) Tick();
    Require(!beats.empty(),"cancelled_stalled_request_releases_memory_selection");
    Require(beats.size()==1 && beats[0].addr==0x8000a000 && !beats[0].write,
            "cancelled_unaccepted_load_never_reaches_memory");
    Respond(beats[0],0x3141592653589793ull); WaitResults(1);
    Identity(results[0],2);
    Require(results[0].data==0x3141592653589793ull && !results[0].fault,
            "load_after_stalled_cancellation_owns_result_bytes");
  }
  void KilledLr() {
    Reset();
    dut.atomic_valid=1; dut.atomic_gen=1; dut.atomic_lr=1;
    Load(1,0x80007000); Beat old=WaitBeat(1);
    dut.flush=1; Tick(); dut.flush=0; dut.atomic_valid=0; dut.atomic_lr=0; Eval();
    Require(!dut.reservation_valid,"flush_clears_reservation");
    Load(2,0x80008000); Idle(8);
    // Old physical ownership must survive even though architectural liveness is gone.
    Require((dut.busy_mask & (1u<<old.id))!=0,"killed_pipe_retains_old_response_owner");
    for (size_t i=1;i<beats.size();++i)
      Require(beats[i].id!=old.id,"no_pipe_reuse_before_old_response_absorption");
    Respond(old,0xdeadbeef); Idle(6);
    Require(!dut.reservation_valid && dut.reservation_sets==0,"killed_lr_cannot_resurrect_reservation");
    Beat next=WaitBeat(2); Respond(next,0x0123456789abcdefull); WaitResults(1);
    Identity(results[0],2);
    Require(results[0].data==0x0123456789abcdefull,"late_killed_response_cannot_corrupt_new_load_bytes");
    dut.atomic_valid=1; dut.atomic_gen=3; dut.atomic_sc=1;
    Load(3,0x80008000);
    dut.flush=1; Eval();
    Require(!dut.reservation_consume,"flush_cycle_killed_sc_never_consumes_reservation");
    Tick(); dut.flush=0; Idle(8);
  }
};
}
int main(int argc,char** argv) {
  mosaic::Options options; std::string error;
  if (!mosaic::Options::Parse(argc,argv,&options,&error)) { std::fprintf(stderr,"%s\n",error.c_str()); return mosaic::kExitUsage; }
  Verilated::commandArgs(argc,argv);
  mosaic::Reporter reporter(options,std::string("Verilator ")+Verilated::productVersion());
  Bench bench; bool passed=true; std::string detail;
  try {
    bench.TwoLoads(); bench.Snapshot(); bench.OrderedStores(); bench.SerialDrain(); bench.KilledLr();
    bench.CancelStalledRequest();
    detail="physical LSU count data/fault/ordering/reservation consumer: "+std::to_string(bench.checks)+
           " checks, "+std::to_string(bench.cycles)+" cycles";
  } catch (const std::exception& e) {
    passed=false; detail=e.what(); reporter.Mismatch(detail,"architectural bytes, identities and reservation hold","consumer contract violated");
  }
  bench.dut.final(); reporter.Check(passed,"physical LSU resource consumer");
  return reporter.Finish(passed ? "PASS" : "FAIL",detail);
}
