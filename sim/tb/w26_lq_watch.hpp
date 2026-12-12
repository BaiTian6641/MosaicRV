// SPDX-License-Identifier: Apache-2.0
// W26 P2 / STD_PROD: ROB128, LQ32, packed alloc_desc_t[182:0].
// Non-intrusive: reconstruct the stable filter in *queue order*, independent
// of the DUT's priority encoders. Check the registered state one edge later.
#pragma once
struct LqWatch {
    unsigned recoveries=0, trimmed=0, interior=0, sparse=0, max_keep=0;
    uint32_t expected=0, eh=0, et=0;
    bool check=false;

    template<class Slots>
    bool sample(uint64_t edge, unsigned hart, unsigned h, unsigned t, unsigned n,
                uint32_t live, bool reset_queue, bool rec, unsigned rh, unsigned keep,
                const Slots& desc) {
        const unsigned span = n && h==t ? 32 : (t-h)&31;
        const uint32_t arc = span==32 ? ~0u : ((1u<<span)-1);
        const uint32_t rotated = (live>>h) | (live<<((32-h)&31));
        if (__builtin_popcount(live)!=n || (rotated & ~arc) ||
            (!n && h!=t) || (n && (!(rotated&1) || !(live & (1u<<((t-1)&31))))) ||
            (check && (h!=eh || t!=et || live!=expected))) {
            std::fprintf(stderr,"LQ mismatch cycle=%llu hart=%u h=%u t=%u n=%u mask=%08x pending=%d expected=%08x h=%u t=%u\n",
                (unsigned long long)edge,hart,h,t,n,live,check,expected,eh,et);
            return false;
        }
        sparse += span!=n;
        check = rec && !reset_queue;
        if (!check) return true;
        ++recoveries;
        max_keep=std::max(max_keep,keep);
        expected=0; eh=et=h;
        bool gap=false, hole=false;
        for (unsigned i=0;i<span;++i) {
            unsigned p=(h+i)&31;
            if (!(live & (1u<<p))) continue;
            unsigned rob=(desc[p][5]>>15)&127;
            if (((rob-rh)&127)>=keep) {
                if (expected) gap=true;
                continue;
            }
            if (gap) hole=true;
            if (!expected) eh=p;
            expected|=1u<<p;
            et=(p+1)&31;
        }
        interior+=hole;
        if (expected && eh!=h) ++trimmed;
        if (hole || (expected && eh!=h && trimmed<=2)) {
            std::fprintf(stderr,"REC edge=%llu hart=%u h=%u t=%u live=%08x rh=%u keep=%u -> %08x h=%u t=%u interior=%d\n",
                (unsigned long long)edge+1,hart,h,t,live,rh,keep,expected,eh,et,hole);
        }
        return true;
    }
    void report(unsigned hart) const {
        std::printf("RING hart=%u recoveries=%u trim=%u interior=%u sparse=%u max_keep=%u\n",
                    hart,recoveries,trimmed,interior,sparse,max_keep);
    }
};
#define WATCH_CORE_(c,s) OBS_POD(u_c##c##__DOT__##s)
#define WATCH_LQ_(c,s) WATCH_CORE_(c,u_lq__DOT__##s)
#define WATCH_LQ(w,c) (w).sample(sim.cycle,c,WATCH_LQ_(c,head_q),WATCH_LQ_(c,tail_q), \
    WATCH_LQ_(c,count_q),WATCH_LQ_(c,slot_valid_q),WATCH_CORE_(c,lq_flush), \
    WATCH_CORE_(c,br_rec_fire_c),WATCH_CORE_(c,u_rob__DOT__g_st__DOT__head_ptr), \
    WATCH_CORE_(c,br_rec_keep_cnt_c),WATCH_LQ_(c,alloc_desc_q))
