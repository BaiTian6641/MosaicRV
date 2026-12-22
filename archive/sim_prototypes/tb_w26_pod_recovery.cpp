// SPDX-License-Identifier: Apache-2.0
// Reuse the normal Pod memory, reset and benchmark oracles. Do not write RTL
// internals. Compile against the same Verilated W8 archive as the profiler.
#define main profile_main
#include "tb_w25_5_perf_profiler.cpp"
#undef main
#include "Vw8_pod_top___024root.h"
#define OBS_POD(name) sim.dut.rootp->w8_pod_top__DOT__u_pod_core__DOT__i_pod__DOT__##name
#include "w26_lq_watch.hpp"

static unsigned transition(PodProfSim &sim, bool fuse) {
    const auto start = sim.cycle;
    sim.fuse_req = fuse;
    sim.split_req = !fuse;
    sim.sw_coop_ack = true;
    do {
        sim.Step();
        if (sim.cycle-start >= 20000) {
            std::fprintf(stderr,"transition timeout state=%u mode=%u\n",
                         sim.dut.dcls_fsm_state_code_o,sim.dut.dcls_active_mode_o);
            std::exit(3);
        }
    } while (sim.dut.dcls_active_mode_o != unsigned(fuse) ||
             sim.dut.dcls_fsm_state_code_o != (fuse ? kFsFusedRun : 0));
    sim.fuse_req = sim.split_req = sim.sw_coop_ack = false;
    return unsigned(sim.cycle-start);
}

// Executable counterexample. Warm one line, then hold the oldest cold load
// while 30 younger hits write back. A dependent final miss pins the new ROB
// head. Independent NOPs let a taken branch reuse an old load's ROB index.
static void holeProgram(FlatRam &ram) {
    unsigned pc=0;
    auto emit=[&](uint32_t insn) {
        for (int i=0;i<4;++i) ram.mem.at(pc++)=uint8_t(insn>>(8*i));
    };
    auto ld=[&](unsigned rd,unsigned rs,unsigned off) {
        emit((off<<20)|(rs<<15)|(3<<12)|(rd<<7)|3);
    };
    emit(0x10097);                     // auipc x1,0x10
    ld(2,1,0);                         // warm line, x2 = 0
    emit((2<<20)|(1<<15)|(3<<7)|0x33); // add x3,x1,x2
    emit(0x00100513); emit(0x00100593); // x10 = x11 = 1
    ld(4,3,512);
    for (int k=1;k<31;++k) ld(5+k%5,3,(k%8)*8);
    ld(12,4,768);
    for (int k=32;k<149;++k) emit(0x13);
    emit((10<<20)|(11<<15)|(4<<8)|0x63); // beq x11,x10,+8
    emit(0x00300613);                  // wrong path x12 = 3
    emit(0x0ff0000f);                  // fence rwio,rwio
    const unsigned off=unsigned(kToHostAddr-kRamBase)-pc;
    emit(0x1097);                      // auipc x1,0x1, then sd x12,-pc(x1)
    emit(((off&0xfe0)<<20)|(12<<20)|(1<<15)|(3<<12)|((off&31)<<7)|0x23);
    emit(0x0ff0000f); emit(0x100f); emit(0x6f);
    ram.Write64Strobe(0x80010200,0x80010000,255);
    ram.Write64Strobe(0x80010300,1,255);
}

static int hole(bool dual) {
    PodProfSim sim;
    holeProgram(sim.ram0);
    if (dual) holeProgram(sim.ram1);
    sim.core_en=dual?3:0;
    sim.Reset(120);
    if (!dual) {
        transition(sim,true);
        sim.core_en=3;
    }
    LqWatch c0,c1;
    bool ok=true;
    unsigned drain=0;
    for (; sim.cycle<4096; sim.Step()) {
        if (WATCH_CORE_(0,br_rec_fire_c)) {
            std::printf("CUT edge=%llu branch=%u head=%u keep=%u slots(index/gen/ctrl)",
                (unsigned long long)sim.cycle+1, WATCH_CORE_(0,br_rec_idx_c),
                WATCH_CORE_(0,u_rob__DOT__g_st__DOT__head_ptr),WATCH_CORE_(0,br_rec_keep_cnt_c));
            for (unsigned i=0;i<32;++i) {
                unsigned p=(WATCH_LQ_(0,head_q)+i)&31;
                if (!(WATCH_LQ_(0,slot_valid_q)&(1u<<p))) continue;
                unsigned bits=WATCH_LQ_(0,alloc_desc_q)[p][5];
                std::printf(" %u(%u/%u/%02x)",p,(bits>>15)&127,(bits>>7)&255,WATCH_LQ_(0,ctrl_q)[p]);
            }
            std::puts("");
        }
        // Keep stepping after the first mismatch to capture the architectural
        // consequence of the legacy pointer error.
        if (ok && (!WATCH_LQ(c0,0) || (dual && !WATCH_LQ(c1,1)))) ok=false;
        if (sim.ram0.tohost_written && (!dual || sim.ram1.tohost_written) && ++drain==8) break;
    }
    c0.report(0);
    if (dual) c1.report(1);
    std::printf("END mode=%s cycle=%llu tohost=%llu/%llu pc=%08x count=%u/%u head=%u tail=%u mask=%08x\n",
        dual?"dual":"fused",(unsigned long long)sim.cycle,(unsigned long long)sim.ram0.tohost_val,
        (unsigned long long)sim.ram1.tohost_val,unsigned(sim.dut.c0_arch_pc_o),
        WATCH_LQ_(0,count_q),WATCH_LQ_(1,count_q),WATCH_LQ_(0,head_q),WATCH_LQ_(0,tail_q),WATCH_LQ_(0,slot_valid_q));
    if (!ok || drain!=8 || sim.ram0.tohost_val!=1 || WATCH_LQ_(0,count_q) || !c0.recoveries) return 1;
    if (dual) return sim.ram1.tohost_val!=1 || WATCH_LQ_(1,count_q) || !c1.recoveries;
    return !c0.interior || !c0.sparse;
}

int main(int argc,char **argv) {
    if (argc == 3 && std::string(argv[1])=="hole") {
        if (std::string(argv[2])=="fused") return hole(false);
        if (std::string(argv[2])=="dual") return hole(true);
    }
    if (argc != 4 || (std::string(argv[2])!="dual" && std::string(argv[2])!="fused")) return 2;
    const std::string test=argv[1], mode=argv[2], dir=argv[3];
    const bool two=mode=="dual";
    PodProfSim sim;
    sim.core_en = 0;
    sim.Reset(18);
    auto enter=transition(sim,true);
    for (int i=0;i<4;++i) sim.Step();
    auto leave=transition(sim,false);
    std::printf("empty entry=%u exit=%u\n",enter,leave);
    std::fflush(stdout);
    std::array<uint64_t,4> gold;
    std::string elf;
    if (test=="dhry") {
        elf="tests/benchmarks/elf/dhrystone_rva23.elf";
        gold=kDhrystoneGoldenSig;
    } else if (test=="cm") {
        elf="tests/benchmarks/elf/coremark_perf_rva23.elf";
        gold=kCoreMarkGoldenSig;
    } else if (test=="ilp4") {
        elf=dir+"/ilp4_matvec_rva23.elf";
        std::ifstream sig(dir+"/ilp4_matvec_rva23.spike.sig");
        for(auto& n:gold) if(!(sig>>std::hex>>n)) return 4;
        if(gold[0]!=0x494c503400060000ull || gold[3]!=0x494c50344d564543ull) return 4;
    } else return 2;
    if(!sim.ram0.LoadElf64(elf) || (two&&!sim.ram1.LoadElf64(elf))) return 4;
    sim.core_en = two?3:0;
    sim.Reset(18);
    auto start=sim.cycle;
    if(!two) {
        enter=transition(sim,true);
        sim.core_en=3;
    }
    uint64_t finish[2]={0,0};
    LqWatch q0,q1;
    unsigned histogram[16]={};
    while(sim.cycle-start<1500000 && (!finish[0] || (two&&!finish[1]))) {
        if (!WATCH_LQ(q0,0) || (two && !WATCH_LQ(q1,1))) return 6;
        auto before=sim.dut.c0_local_exec_cnt_o;
        sim.Step();
        unsigned delta=sim.dut.c0_local_exec_cnt_o-before;
        if(delta>4) return 5;
        ++histogram[delta];
        if(!finish[0] && sim.ram0.tohost_written) finish[0]=sim.cycle-start;
        if(!finish[1] && sim.ram1.tohost_written) finish[1]=sim.cycle-start;
    }
    q0.report(0);
    if (two) q1.report(1);
    for(int i=0;i<(two?2:1);++i) {
        const auto &r=i?sim.ram1:sim.ram0;
        if(!finish[i] || r.tohost_val!=1 || !CheckSig(r,gold,i?"c1":"c0") ||
           !r.Get64(kTelemCycles) || !r.Get64(kTelemInstret)) return 1;
        std::printf("hart=%d finished=%llu timed=%llu inst=%llu\n", i,
            (unsigned long long)finish[i], (unsigned long long)r.Get64(kTelemCycles),
            (unsigned long long)r.Get64(kTelemInstret));
    }
    std::printf("local_exec_delta_hist");
    for(auto count: histogram) std::printf(" %u",count);
    std::printf("\n");
    std::fflush(stdout);
    if(!two) {
        const unsigned loaded=transition(sim,false);
        std::printf("fused entry=%u exit_after_tohost=%u\n",enter,loaded);
    }
    return 0;
}
