// I-093: implemented Zkt list and the Zicond extension's DIEL obligation.
// Source: ratified v20260120 scalar-crypto 31.1.5 and Zicond 1.0.0.
// Each phase resets the actual core and executes an identical byte image, fixed
// addresses, one-cycle memory service and deterministic independent competition.
// Only the two loaded register DATA words differ. ISA results are computed here,
// never obtained from a DUT/model echo. Host retire/grant/writeback timestamps are
// diagnostic records, not additions to the frozen architectural RetireEvent.
// No claim is made about unimplemented crypto/seed or excluded HINT forms.
#include <verilated.h>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <filesystem>
#include <fstream>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>
#include "Vmosaic_core_tb.h"
#include "event_tap.h"
#include "memory_model.h"
#include "sim_common.h"

namespace {
constexpr uint64_t kPc = 0x80000000ull, kData = 0x80010000ull;
constexpr uint32_t kStop = 0x00000073;
constexpr uint64_t kExcEcallM = 11;  // the machine-mode environment-call cause
struct Failure { std::string text; };
void Require(mosaic::Reporter& r, bool ok, const std::string& label) {
  r.Check(ok, label);
  if (!ok) throw Failure{label};
}
uint32_t R(unsigned op, unsigned f7, unsigned f3, unsigned rd = 8,
           unsigned a = 8, unsigned b = 9) {
  return op | (rd << 7) | (f3 << 12) | (a << 15) | (b << 20) | (f7 << 25);
}
uint32_t I(unsigned op, unsigned imm, unsigned f3, unsigned rd = 8,
           unsigned a = 8) {
  return op | (rd << 7) | (f3 << 12) | (a << 15) | ((imm & 4095) << 20);
}
uint32_t CI(unsigned f3, unsigned imm, unsigned q = 1) {
  return (f3 << 13) | (((imm >> 5) & 1) << 12) | (8 << 7) |
         ((imm & 31) << 2) | q;
}
uint64_t Sext32(uint64_t x) {
  return (x & 0x80000000ull) ? (x | 0xffffffff00000000ull) : (x & 0xffffffffull);
}
uint64_t Sext12(unsigned x) {
  return (x & 2048) ? (uint64_t(x) | ~uint64_t(4095)) : x;
}
uint64_t Asr(uint64_t a, unsigned s, unsigned width = 64) {
  const uint64_t mask = width == 64 ? ~uint64_t(0) : 0xffffffffull;
  a &= mask;
  if (!s) return a;
  return (a >> s) | ((a >> (width - 1)) ? (mask ^ (mask >> s)) : 0);
}
enum class Math {
  Add, Sub, Sll, Slt, Sltu, Xor, Srl, Sra, Or, And,
  Addw, Subw, Sllw, Srlw, Sraw, Lui, Auipc,
  Mul, Mulh, Mulhsu, Mulhu, Mulw, Rol, Ror, Rolw, Rorw, Andn, Orn, Xnor, Rev8,
  Move, Not, Zextb, Eqz, Nez, Nop
};
struct Op {
  std::string name;
  uint32_t word;
  Math math;
  unsigned len = 4;
  bool immediate = false;
  uint64_t imm = 0;
  bool no_data = false;
};
uint64_t Answer(const Op& o, uint64_t a, uint64_t b, uint64_t pc) {
  if (o.immediate) b = o.imm;
  const unsigned s = b & 63, sw = b & 31;
  const unsigned __int128 p = static_cast<unsigned __int128>(a) * b;
  // High halves use the mathematical unsigned product and modular signed
  // corrections; no signed overflow or implementation-defined host shifts.
  switch (o.math) {
    case Math::Add: return a + b;
    case Math::Sub: return a - b;
    case Math::Sll: return a << s;
    case Math::Slt: return (a ^ (1ull << 63)) < (b ^ (1ull << 63));
    case Math::Sltu: return a < b;
    case Math::Xor: return a ^ b;
    case Math::Srl: return a >> s;
    case Math::Sra: return Asr(a, s);
    case Math::Or: return a | b;
    case Math::And: return a & b;
    case Math::Addw: return Sext32(uint32_t(a) + uint32_t(b));
    case Math::Subw: return Sext32(uint32_t(a) - uint32_t(b));
    case Math::Sllw: return Sext32(uint32_t(a) << sw);
    case Math::Srlw: return Sext32(uint32_t(a) >> sw);
    case Math::Sraw: return Sext32(Asr(a, sw, 32));
    case Math::Lui: return o.imm;
    case Math::Auipc: return pc + o.imm;
    case Math::Mul: return uint64_t(p);
    case Math::Mulhu: return uint64_t(p >> 64);
    case Math::Mulh: return uint64_t(p >> 64) - ((a >> 63) ? b : 0) - ((b >> 63) ? a : 0);
    case Math::Mulhsu: return uint64_t(p >> 64) - ((a >> 63) ? b : 0);
    case Math::Mulw: return Sext32(uint32_t(uint64_t(p)));
    case Math::Rol: return s ? ((a << s) | (a >> (64 - s))) : a;
    case Math::Ror: return s ? ((a >> s) | (a << (64 - s))) : a;
    case Math::Rolw: return Sext32((uint32_t(a) << sw) | (uint32_t(a) >> ((32 - sw) & 31)));
    case Math::Rorw: return Sext32((uint32_t(a) >> sw) | (uint32_t(a) << ((32 - sw) & 31)));
    case Math::Andn: return a & ~b;
    case Math::Orn: return a | ~b;
    case Math::Xnor: return ~(a ^ b);
    case Math::Rev8: {
      uint64_t v = 0;
      for (unsigned i = 0; i < 8; ++i) v |= ((a >> (i * 8)) & 255) << ((7 - i) * 8);
      return v;
    }
    case Math::Move: return b;
    case Math::Not: return ~a;
    case Math::Zextb: return a & 255;
    case Math::Eqz: return b == 0 ? 0 : a;
    case Math::Nez: return b != 0 ? 0 : a;
    case Math::Nop: return a;
  }
  throw Failure{"unknown ISA arithmetic"};
}
std::vector<Op> Operations() {
  std::vector<Op> v;
  auto reg = [&](const char* n, unsigned op, unsigned f7, unsigned f3, Math m) {
    v.push_back({n, R(op, f7, f3), m});
  };
  reg("add",0x33,0,0,Math::Add); reg("sub",0x33,0x20,0,Math::Sub);
  reg("sll",0x33,0,1,Math::Sll); reg("slt",0x33,0,2,Math::Slt);
  reg("sltu",0x33,0,3,Math::Sltu); reg("xor",0x33,0,4,Math::Xor);
  reg("srl",0x33,0,5,Math::Srl); reg("sra",0x33,0x20,5,Math::Sra);
  reg("or",0x33,0,6,Math::Or); reg("and",0x33,0,7,Math::And);
  reg("addw",0x3b,0,0,Math::Addw); reg("subw",0x3b,0x20,0,Math::Subw);
  reg("sllw",0x3b,0,1,Math::Sllw); reg("srlw",0x3b,0,5,Math::Srlw);
  reg("sraw",0x3b,0x20,5,Math::Sraw);
  reg("mul",0x33,1,0,Math::Mul); reg("mulh",0x33,1,1,Math::Mulh);
  reg("mulhsu",0x33,1,2,Math::Mulhsu); reg("mulhu",0x33,1,3,Math::Mulhu);
  reg("mulw",0x3b,1,0,Math::Mulw);
  reg("andn",0x33,0x20,7,Math::Andn); reg("orn",0x33,0x20,6,Math::Orn);
  reg("xnor",0x33,0x20,4,Math::Xnor); reg("rol",0x33,0x30,1,Math::Rol);
  reg("ror",0x33,0x30,5,Math::Ror);
  reg("rolw",0x3b,0x30,1,Math::Rolw); reg("rorw",0x3b,0x30,5,Math::Rorw);
  v.push_back({"rev8", I(0x13,0x6b8,5), Math::Rev8});
  reg("czero.eqz",0x33,7,5,Math::Eqz); reg("czero.nez",0x33,7,7,Math::Nez);
  // Immediate changes are separate control records, never secret-data sweeps.
  for (unsigned imm : {0u,1u,0x7ffu,0x800u,0xfffu}) {
    struct Form { const char* n; unsigned f3; Math m; };
    for (const Form& f : {Form{"addi",0,Math::Add}, {"slti",2,Math::Slt},
         {"sltiu",3,Math::Sltu}, {"xori",4,Math::Xor}, {"ori",6,Math::Or},
         {"andi",7,Math::And}})
      v.push_back({std::string(f.n)+".imm"+std::to_string(imm), I(0x13,imm,f.f3), f.m,4,true,Sext12(imm)});
    v.push_back({"addiw.imm"+std::to_string(imm), I(0x1b,imm,0), Math::Addw,4,true,Sext12(imm)});
  }
  for (unsigned s : {0u,1u,31u,32u,63u}) {
    v.push_back({"slli.sh"+std::to_string(s),I(0x13,s,1),Math::Sll,4,true,s});
    v.push_back({"srli.sh"+std::to_string(s),I(0x13,s,5),Math::Srl,4,true,s});
    v.push_back({"srai.sh"+std::to_string(s),I(0x13,0x400|s,5),Math::Sra,4,true,s});
    v.push_back({"rori.sh"+std::to_string(s),I(0x13,0x600|s,5),Math::Ror,4,true,s});
    if (s < 32) {
      v.push_back({"slliw.sh"+std::to_string(s),I(0x1b,s,1),Math::Sllw,4,true,s});
      v.push_back({"srliw.sh"+std::to_string(s),I(0x1b,s,5),Math::Srlw,4,true,s});
      v.push_back({"sraiw.sh"+std::to_string(s),I(0x1b,0x400|s,5),Math::Sraw,4,true,s});
      v.push_back({"roriw.sh"+std::to_string(s),I(0x1b,0x600|s,5),Math::Rorw,4,true,s});
    }
  }
  for (unsigned u : {1u,0x7ffffu,0x80000u,0xfffffu}) {
    const uint64_t val = Sext32(uint64_t(u) << 12);
    v.push_back({"lui.imm"+std::to_string(u),(u<<12)|(8<<7)|0x37,Math::Lui,4,false,val,true});
    v.push_back({"auipc.imm"+std::to_string(u),(u<<12)|(8<<7)|0x17,Math::Auipc,4,false,val,true});
  }
  for (unsigned ci : {1u,31u,32u,63u}) {
    const uint64_t imm = (ci & 32) ? (uint64_t(ci) | ~uint64_t(63)) : ci;
    v.push_back({"c.addi.imm"+std::to_string(ci),CI(0,ci),Math::Add,2,true,imm});
    v.push_back({"c.addiw.imm"+std::to_string(ci),CI(1,ci),Math::Addw,2,true,imm});
    v.push_back({"c.lui.imm"+std::to_string(ci),CI(3,ci),Math::Lui,2,false,imm<<12,true});
    // CB format uses the primed destination x8 (bits 9:7 = 0).
    v.push_back({"c.andi.imm"+std::to_string(ci),0x8801|((ci>>5)<<12)|((ci&31)<<2),Math::And,2,true,imm});
  }
  for (unsigned s : {1u,31u,32u,63u}) {
    v.push_back({"c.srli.sh"+std::to_string(s),0x8001|((s>>5)<<12)|((s&31)<<2),Math::Srl,2,true,s});
    v.push_back({"c.srai.sh"+std::to_string(s),0x8401|((s>>5)<<12)|((s&31)<<2),Math::Sra,2,true,s});
    v.push_back({"c.slli.sh"+std::to_string(s),CI(0,s,2),Math::Sll,2,true,s});
  }
  v.push_back({"c.sub",0x8c05,Math::Sub,2});
  v.push_back({"c.xor",0x8c25,Math::Xor,2});
  v.push_back({"c.or",0x8c45,Math::Or,2});
  v.push_back({"c.and",0x8c65,Math::And,2});
  v.push_back({"c.subw",0x9c05,Math::Subw,2});
  v.push_back({"c.addw",0x9c25,Math::Addw,2});
  v.push_back({"c.mv",0x8002|(8<<7)|(9<<2),Math::Move,2});
  v.push_back({"c.add",0x9002|(8<<7)|(9<<2),Math::Add,2});
  v.push_back({"c.mul",0x9c45,Math::Mul,2});
  v.push_back({"c.not",0x9c75,Math::Not,2});
  v.push_back({"c.zext.b",0x9c61,Math::Zextb,2});
  // Explicitly listed C.NOP is retained as an exempt, zero-data observation;
  // it is not used to widen the requirement to any other HINT encoding.
  v.push_back({"c.nop.exempt",0x0001,Math::Nop,2,false,0,true});
  return v;
}
struct Insn { uint32_t word, len, rd; uint64_t value; bool trap = false; };
std::vector<Insn> Program(const Op& op, uint64_t a, uint64_t b, uint64_t start) {
  const uint64_t target_pc = start + 24;
  const uint64_t out = Answer(op,a,b,target_pc);
  std::vector<Insn> p = {
    {(0x80010u<<12)|(20<<7)|0x37,4,20,0xffffffff80010000ull},
    {I(0x1b,0,0,20,20),4,20,0xffffffff80010000ull},
    // Clear the sign extension while preserving the fixed physical address.
    {I(0x13,32,1,20,20),4,20,0x8001000000000000ull},
    {I(0x13,32,5,20,20),4,20,kData},
    {I(0x03,0,3,8,20),4,8,a}, {I(0x03,8,3,9,20),4,9,b},
    {op.word,op.len,op.math == Math::Nop ? 0u : 8u,out},
    // A true dependent consumer prevents an early multiply being hidden behind
    // younger independent instructions at retirement.
    {R(0x33,0,0,10,8,9),4,10,out+b},
    {I(0x13,7,0,11,0),4,11,7},
    {I(0x13,13,0,12,0),4,12,13},
    {R(0x33,0,0,13,11,12),4,13,20},
    {R(0x33,0,4,14,10,13),4,14,(out+b)^20}
  };
  return p;
}
template <typename W> uint64_t Bits(const W& w, unsigned lsb, unsigned width) {
  if constexpr (std::is_integral<W>::value) {
    return (uint64_t(w) >> lsb) & (width == 64 ? ~uint64_t(0) : ((1ull << width) - 1));
  } else {
    uint64_t x = 0;
    for (unsigned j=0;j<width;++j) x |= uint64_t((w[(lsb+j)/32]>>((lsb+j)%32))&1) << j;
    return x;
  }
}
template <typename W> uint64_t Lane(const W& w, unsigned i) { return Bits(w,i*64,64); }
uint64_t Packed(uint64_t x, unsigned i, unsigned w) { return (x>>(i*w)) & ((1ull<<w)-1); }
struct Fetch { uint64_t addr; uint32_t id,epoch; };
struct Diagnostic { uint64_t cycle; unsigned kind; uint64_t identity; bool operator==(const Diagnostic& b) const { return cycle==b.cycle && kind==b.kind && identity==b.identity; } };
struct Run { mosaic::EventTap architectural; std::vector<uint64_t> retired_at; std::vector<Diagnostic> execution; uint64_t cycles=0; unsigned retired=0; };

Run Execute(Vmosaic_core_tb& d, mosaic::Reporter& reporter, const Op& op,
            uint64_t a, uint64_t b, bool dynamic, uint64_t& total,
            uint64_t max_cycles) {
  mosaic::MemoryModel mem;
  const auto program = Program(op,a,b,kPc + 12);
  // The trap vector and the handler the program installs: the ECALL is the
  // machine-mode environment-call exception (cause 11), and the handler reads
  // the entry back out of mcause/mepc and parks the machine with WFI. The
  // preamble and handler are byte-identical in every phase, so the
  // retire-timestamp invariance below covers them too.
  const uint64_t handler_pc = kPc + 0x400;
  std::vector<Insn> want;
  want.push_back({(21u<<7)|0x17,4,21,kPc});                                   // auipc x21,0
  want.push_back({I(0x13,0x400,0,21,21),4,21,handler_pc});                    // addi x21
  want.push_back({I(0x73,0x305,1,0,21),4,0,0});                               // csrw mtvec
  for (const auto& insn:program) want.push_back(insn);
  uint64_t pc=kPc;
  for (const auto& insn:want) {
    // Instructions obey IALIGN, not the data-port natural-alignment rule:
    // a legal 32-bit instruction may follow a compressed halfword at PC%4=2.
    for (unsigned byte=0;byte<insn.len;++byte)
      Require(reporter,mem.Write(pc+byte,1,(insn.word>>(8*byte))&255)==
          mosaic::AccessStatus::kOk,"scalar-diel image write");
    pc+=insn.len;
  }
  // A second 16-bit listed zero-data instruction aligns the stop word, without
  // leaving an uninitialised halfword that might become a different instruction.
  if (pc & 3) { mem.Write(pc,2,1); want.push_back({1,2,0,0}); pc+=2; }
  // The ECALL at `pc` is the program's architectural end: the trap entry's
  // lane sits in the stream exactly there.
  const uint64_t ecall_pc = pc;
  want.push_back({kStop,4,0,0,true});
  for (unsigned i=0;i<64;++i) mem.Write(pc+i*4,4,kStop);
  // The handler: read the entry back, then park. Park fillers behind it keep
  // the fetch window servable; a parked machine fetches nothing more.
  want.push_back({0x34202ef3u,4,29,kExcEcallM});
  want.push_back({0x34102f73u,4,30,ecall_pc});
  want.push_back({0x10500073u,4,0,0});
  for (unsigned i=0;i<4;++i)
    Require(reporter,mem.Write(handler_pc+4ull*i,4,(i==0 ? 0x34202ef3u :
        i==1 ? 0x34102f73u : 0x10500073u))==mosaic::AccessStatus::kOk,
        "scalar-diel handler image write");
  for (unsigned i=4;i<20;++i)
    Require(reporter,mem.Write(handler_pc+4ull*i,4,0x0000006fu)==
        mosaic::AccessStatus::kOk,"scalar-diel handler park write");
  mem.Write(kData,8,a); mem.Write(kData+8,8,b);
  std::deque<Fetch> fetches;
  std::deque<uint64_t> loads;
  mosaic::BusResetGate gate;
  Run run;
  unsigned phase_cycles=0;
  const unsigned rw=d.o_geom_retire_width_o, seqw=d.o_geom_seq_w_o;
  unsigned trap_pulses=0; uint64_t trap_cause=0,trap_tval=0,trap_epc=0;
  while (phase_cycles < 2000) {
    const bool rst=phase_cycles<4;
    Require(reporter,total < max_cycles,"scalar-diel max-cycles budget");
    d.rst=rst; d.fab_dyn_i=dynamic; d.cache_en_i=0;
    d.loc_llb_en_i=0; d.loc_pf_en_i=0;
    d.irq_soft_i=0; d.irq_timer_i=0; d.irq_ext_i=0; d.mtime_i=0;
    d.arb_head_valid_i=0; d.arb_head_retire_i=0;
    for (unsigned c=0;c<d.o_geom_clusters_o;++c) d.arb_req_valid_i[c]=0;
    d.lane_quota_req_i=0;
    d.imem_req_ready_i=!rst;
    d.imem_rsp_valid_i=!rst && !fetches.empty();
    d.imem_rsp_fault_i=0; d.imem_rsp_len_i=d.imem_rsp_valid_i?4:0;
    d.imem_rsp_rdata_i=0; d.imem_rsp_id_i=0; d.imem_rsp_epoch_i=0;
    if (d.imem_rsp_valid_i) {
      uint64_t lo=0,hi=0;
      const auto& f=fetches.front();
      Require(reporter,mem.Read(f.addr,2,&lo)==mosaic::AccessStatus::kOk &&
          mem.Read(f.addr+2,2,&hi)==mosaic::AccessStatus::kOk,"scalar-diel fixed instruction memory");
      d.imem_rsp_rdata_i=uint32_t(lo|(hi<<16)); d.imem_rsp_id_i=f.id; d.imem_rsp_epoch_i=f.epoch;
    }
    d.dmem_req_ready_i=!rst;
    d.dmem_rsp_valid_i=!rst && !loads.empty();
    d.dmem_rsp_rdata_i=loads.empty()?0:loads.front(); d.dmem_rsp_fault_i=0;
    d.eval();
    if (d.o_trap_valid_o) {
      ++trap_pulses; trap_cause=d.o_trap_cause_o; trap_tval=d.o_trap_tval_o;
      trap_epc=d.o_trap_epc_o;
    }
    if (!rst) {
      Require(reporter,d.o_commit_o==run.retired,"scalar-diel retire stream ownership");
      for (unsigned lane=0;lane<rw;++lane) if ((d.ev_valid_o>>lane)&1) {
        mosaic::RetireEvent e;
        e.hart=0; e.seq=Packed(d.ev_seq_o,lane,seqw); e.pc=Lane(d.ev_pc_o,lane);
        e.insn=uint32_t(Bits(d.ev_insn_o,lane*32,32));
        e.has_rd=Packed(d.ev_reg_we_o,lane,1); e.rd=Packed(d.ev_rd_o,lane,5);
        e.rd_value=Lane(d.ev_value_o,lane); e.is_trap=Packed(d.ev_trap_o,lane,1);
        e.is_store=Packed(d.ev_store_o,lane,1);
        e.insn_len=Packed(d.ev_len_o,lane,3);
        const size_t pos=run.architectural.size();
        Require(reporter,pos<want.size(),"scalar-diel no extra retirement");
        uint64_t expected_pc=kPc;
        for (size_t j=0;j<pos;++j) expected_pc+=want[j].len;
        // The trap entry redirects the stream into the handler at its own fixed
        // address; the length sum above only covers straight-line execution.
        const size_t handler_pos=want.size()-3;
        if (pos>=handler_pos) expected_pc=handler_pc+4ull*(pos-handler_pos);
        const auto& insn=want[pos];
        Require(reporter,e.pc==expected_pc && e.seq==pos && e.insn==insn.word &&
            Packed(d.ev_len_o,lane,3)==insn.len && e.is_trap==insn.trap && !e.is_store,
            "scalar-diel architectural identity "+op.name+" position="+std::to_string(pos));
        if (insn.trap) {
          // The trap entry: the ECALL's own identity, no register payload.
          Require(reporter,e.pc==ecall_pc && !e.has_rd,
              "scalar-diel trap entry "+op.name);
        } else {
          Require(reporter,e.has_rd==(insn.rd!=0) && (!e.has_rd || (e.rd==insn.rd && e.rd_value==insn.value)),
              "scalar-diel ISA result "+op.name+" position="+std::to_string(pos)+
              " expected="+mosaic::Hex(insn.value)+" actual="+mosaic::Hex(e.rd_value));
          ++run.retired;
        }
        run.architectural.Record(e); run.retired_at.push_back(phase_cycles);
      }
      for (unsigned c=0;c<d.o_geom_clusters_o;++c)
        if (d.o_c_grant_valid_o[c]) run.execution.push_back({phase_cycles,c,d.o_c_grant_uop_o[c]});
      if (d.o_wb_pub_valid_o) run.execution.push_back({phase_cycles,2,
          uint64_t(d.o_wb_pub_index_o)|(uint64_t(d.o_wb_pub_gen_o)<<32)});
      // The architectural end: the ECALL trapped once into the installed
      // handler and WFI retired; completion does not pin physical ROB occupancy.
      if (d.o_wfi_halt_o && run.architectural.size()==want.size()) {
        Require(reporter,
            trap_pulses==1 && trap_cause==kExcEcallM && trap_tval==0 &&
            trap_epc==ecall_pc &&
            d.o_csr_mcause_o==kExcEcallM && d.o_csr_mepc_o==ecall_pc &&
            d.o_csr_mtvec_o==handler_pc && d.o_csr_mtval_o==0 &&
            mem.access_fault_count()==0,
            "scalar-diel complete core execution "+op.name);
        run.cycles=phase_cycles;
        return run;
      }
    }
    // Pop old responses before accepting requests: newly accepted accesses are
    // never answered on the same edge. Timing is independent of their DATA.
    if (gate.MayDeliver(rst) && d.imem_rsp_valid_i && d.imem_rsp_ready_o) fetches.pop_front();
    if (gate.MayDeliver(rst) && d.dmem_rsp_valid_i && d.dmem_rsp_ready_o) loads.pop_front();
    if (gate.MayAccept(rst,d.imem_req_valid_o && d.imem_req_ready_i))
      fetches.push_back({d.imem_req_addr_o,uint32_t(d.imem_req_id_o),uint32_t(d.imem_req_epoch_o)});
    if (gate.MayAccept(rst,d.dmem_req_valid_o && d.dmem_req_ready_i)) {
      const uint64_t addr=d.dmem_req_addr_o;
      Require(reporter,!d.dmem_req_we_o && (addr==kData || addr==kData+8) && d.dmem_req_size_o==3,
          "scalar-diel fixed load control");
      uint64_t value=0;
      Require(reporter,mem.Read(addr,8,&value)==mosaic::AccessStatus::kOk,"scalar-diel load data");
      loads.push_back(value);
    }
    d.clk=1; d.eval(); d.clk=0; d.eval(); ++phase_cycles; ++total;
  }
  throw Failure{"scalar-diel core timeout "+op.name};
}
std::vector<std::pair<uint64_t,uint64_t>> Secrets(uint64_t seed) {
  const std::vector<uint64_t> edges={0,1,~uint64_t(0),1ull<<63,(1ull<<63)-1,
      0x7fffffffull,0x80000000ull,0xffffffffull,0x100000000ull,
      0x5555555555555555ull,0xaaaaaaaaaaaaaaaaull};
  std::vector<std::pair<uint64_t,uint64_t>> pairs;
  // Full cross-product includes zero in either slot and signed multiply corners.
  for (uint64_t a:edges) for (uint64_t b:edges) pairs.push_back({a,b});
  for (unsigned bit=0;bit<64;++bit) {
    pairs.push_back({1ull<<bit,bit}); pairs.push_back({~(1ull<<bit),63-bit});
  }
  mosaic::Rng rng(seed);
  for (unsigned i=0;i<32;++i) pairs.push_back({rng.Next(),rng.Next()});
  return pairs;
}
} // namespace

int main(int argc,char** argv) {
  mosaic::Options opt; std::string error;
  if (!mosaic::Options::Parse(argc,argv,&opt,&error)) { std::fprintf(stderr,"%s\n",error.c_str()); return mosaic::kExitUsage; }
  if (opt.case_id!="diel.scalar_core") return mosaic::kExitUsage;
  Verilated::commandArgs(argc,argv);
  mosaic::Reporter reporter(opt,std::string("Verilator ")+Verilated::productVersion());
  Vmosaic_core_tb dut; dut.clk=0; dut.rst=1; dut.eval();
  bool passed=true; uint64_t total=0,comparisons=0,phases=0;
  std::ofstream diagnostics;
  try {
    Require(reporter,dut.o_geom_xlen_o==64 && dut.o_geom_reset_vector_o==kPc,
        "scalar-diel RV64 execution environment");
    if (!opt.out_dir.empty()) {
      std::filesystem::create_directories(opt.out_dir);
      diagnostics.open(opt.out_dir+"/scalar_diel_timing.csv");
      Require(reporter,bool(diagnostics),"scalar-diel diagnostic file");
      diagnostics<<"operation,route,sweep,rs1_data,rs2_data,retire_position,host_cycle\n";
    }
    const auto ops=Operations(); const auto secrets=Secrets(opt.seed);
    for (bool dynamic:{false,true}) for (const auto& op:ops) {
      Run baseline;
      for (size_t sweep=0;sweep<secrets.size();++sweep) {
        const auto& secret=secrets[sweep];
        Run run=Execute(dut,reporter,op,secret.first,secret.second,dynamic,total,opt.max_cycles);
        ++phases;
        for (size_t j=0;j<run.retired_at.size();++j) if (diagnostics)
          diagnostics<<op.name<<','<<(dynamic?"dynamic-local-bypass":"fixed")<<','<<sweep<<','
              <<mosaic::Hex(secret.first)<<','<<mosaic::Hex(secret.second)<<','<<j<<','<<run.retired_at[j]<<'\n';
        if (sweep==0) { baseline=std::move(run); continue; }
        const std::string label="scalar-diel latency invariant "+op.name+" route="+
            (dynamic?"dynamic-local-bypass":"fixed")+" sweep="+std::to_string(sweep);
        // No histograms: every instruction's timestamp and the terminal cycle
        // must match, not merely the average or the program's total duration.
        Require(reporter,run.retired_at==baseline.retired_at && run.cycles==baseline.cycles,label);
        Require(reporter,run.execution==baseline.execution,"scalar-diel route/issue/writeback invariant "+op.name);
        ++comparisons;
      }
      std::printf("DIEL COVERED %s route=%s data_operands=%s sweeps=%zu\n",op.name.c_str(),
          dynamic?"dynamic-local-bypass":"fixed",op.no_data?"none (fixed-control observation)":"register DATA",secrets.size());
    }
  } catch (const Failure& f) {
    reporter.Mismatch(f.text,"correct architecture and identical timing for fixed control","contract violated");
    error=f.text; passed=false;
  } catch (const std::exception& e) {
    reporter.Check(false,std::string("scalar-diel harness error: ")+e.what()); error=e.what(); passed=false;
  }
  dut.final();
  return reporter.Finish(passed?"PASS":"FAIL","phases="+std::to_string(phases)+
      " comparisons="+std::to_string(comparisons)+" host_cycles="+std::to_string(total)+
      (passed?"":" "+error));
}
