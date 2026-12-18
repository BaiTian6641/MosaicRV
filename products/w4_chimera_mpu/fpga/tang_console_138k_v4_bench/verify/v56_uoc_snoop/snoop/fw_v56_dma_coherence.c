// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// verify/v56_uoc_snoop/snoop/fw_v56_dma_coherence.c -- W1.5 v5.6 External
// Write-DMA HW Coherence firmware (CPU side of tb_v56_dma_coherence.cpp).
//
// Per round n (mode = n % 3: 0 = Bare M-mode cached, 1 = Sv39 PMA cached via
// MPRV, 2 = Sv39 Svpbmt NC alias via MPRV):
//   1. WARM : read 1 dword of every 32B line of the 4 KiB DMA buffer in the
//             round's mode -> lines live in Tile-L0 (last ~2 KiB) and/or the
//             16 KiB L1D (all 4 KiB) right before the DMA starts.
//   2. READY: post READY=n (SLV0 store, observed by the TB at the SLV0 port).
//   3. RACE : while the TB's M3 bursts are in flight, keep re-reading random
//             buffer lines (fill-vs-DMA race) and polling MBOX.seq (cached).
//   4. CHECK: once MBOX.seq == n, verify EVERY dword of [start, start+len)
//             equals pattern(n, pa) in the round's mode; accumulate stale
//             words in ERR and post ACK=n.
// MBOX.seq == 0xFFFFFFFF ends the test with a UART summary.
// ============================================================================

#include <stdint.h>
#include "../../../fw/rtos/soc_regs.h"
#include "../../../fw/thumb2/thumb2_payloads.h"

extern uint64_t v56_mprv_check(uint64_t va, uint64_t pa, uint64_t nwords, uint64_t seq, uint64_t mstatus_val);
extern uint64_t v56_mprv_touch(uint64_t va, uint64_t nlines, uint64_t mstatus_val);
extern uint64_t v56_launch_guest(uint64_t guest_pc, uint64_t mode_val, uint64_t wdt_quota);
extern void     v56_ic_evict(uint64_t stub_pa);
extern uint32_t v56_amoswap_w(uint64_t pa, uint32_t new_val);
extern uint64_t g_v56_trap_cause[3];
extern volatile uint64_t g_v56_guest_mtval;

#define RD_CSR(num)      ({ uint64_t __v; __asm__ volatile("csrr %0, " #num : "=r"(__v)); __v; })
#define WR_CSR(num, val) __asm__ volatile("csrw " #num ", %0" :: "r"((uint64_t)(val)))
#define SFENCE_VMA()     __asm__ volatile("sfence.vma zero, zero" ::: "memory")
#define FENCE_RW()       __asm__ volatile("fence rw, rw" ::: "memory")
#define FENCE_I()        __asm__ volatile("fence.i" ::: "memory")

#define PT_POOL_BASE     0x40000000ULL   // 4 x 4 KiB page-table pool
#define MBOX_PA          0x40004000ULL   // DMA-written mailbox line {start, len, magic, seq}
#define ACK_PA           0x40004040ULL   // CPU-written {ack, err, rounds, ready}
#define CRF_STAT_PA      0x40004080ULL   // CPU-written CRF telemetry {rets, dmisses, causes, crf_err}
#define CRF_CODE_PA      0x40005000ULL   // 256 B Bare Chimera guest code window (I$ line_idx = 0x280)
#define CRF_ARENA_PA     0x40005200ULL   // 4 KiB Bare Chimera guest linear memory
#define BUF_PA           0x40008000ULL   // 4 KiB DMA buffer (exactly one 4 KiB page)
#define CRF_IC_EVICT_PA  0x4000D020ULL   // Exact XOR-hashed direct-mapped I$ alias of 0x40005000 (0x281^1 == 0x280)
#define BUF_BYTES        4096ULL
#define VA_PMA_2M        0x40000000ULL   // Sv39 2 MiB identity (PBMT=PMA, cached)
#define VA_NC_2M         0x40200000ULL   // Sv39 2 MiB alias of PA 0x4000_0000 (PBMT=NC)

#define PTE_V (1ULL << 0)
#define PTE_R (1ULL << 1)
#define PTE_W (1ULL << 2)
#define PTE_A (1ULL << 6)
#define PTE_D (1ULL << 7)
#define PBMT_PMA 0ULL
#define PBMT_NC  1ULL

#define MSTATUS_MPP_M  (3ULL << 11)
#define MSTATUS_MPP_S  (1ULL << 11)
#define MSTATUS_MPRV   (1ULL << 17)

static volatile uint64_t *const MBOX     = (volatile uint64_t *)(uintptr_t)MBOX_PA;
static volatile uint64_t *const ACK      = (volatile uint64_t *)(uintptr_t)ACK_PA;
static volatile uint64_t *const CRF_STAT = (volatile uint64_t *)(uintptr_t)CRF_STAT_PA;

static void u_putc(char c) {
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint64_t)(uint8_t)c;
}
static void u_puts(const char *s) { while (*s) u_putc(*s++); }
static void u_put_u64(uint64_t v) {
    char buf[24]; int n = 0;
    if (v == 0ULL) { u_putc('0'); return; }
    while (v) { buf[n++] = (char)('0' + (v % 10ULL)); v /= 10ULL; }
    while (n > 0) u_putc(buf[--n]);
}

static uint32_t g_pt_next;
static uint64_t pt_alloc(void) {
    uint64_t pa = PT_POOL_BASE + ((uint64_t)g_pt_next++ << 12);
    volatile uint64_t *p = (volatile uint64_t *)(uintptr_t)pa;
    for (int i = 0; i < 512; ++i) p[i] = 0ULL;
    return pa;
}
static inline uint64_t make_pte(uint64_t pa, uint64_t flags, uint64_t pbmt) {
    return ((pbmt & 3ULL) << 61) | (((pa >> 12) & ((1ULL << 44) - 1ULL)) << 10) | flags;
}
static void pt_map_2m(uint64_t root_pa, uint64_t va, uint64_t pa, uint64_t flags, uint64_t pbmt) {
    uint64_t vpn2 = (va >> 30) & 0x1FFULL;
    uint64_t vpn1 = (va >> 21) & 0x1FFULL;
    volatile uint64_t *l2 = (volatile uint64_t *)(uintptr_t)root_pa;
    uint64_t l1_pa;
    if ((l2[vpn2] & PTE_V) == 0ULL) {
        l1_pa = pt_alloc();
        l2[vpn2] = make_pte(l1_pa, PTE_V, 0ULL);
    } else {
        l1_pa = ((l2[vpn2] >> 10) & ((1ULL << 44) - 1ULL)) << 12;
    }
    volatile uint64_t *l1 = (volatile uint64_t *)(uintptr_t)l1_pa;
    l1[vpn1] = make_pte(pa & ~0x1FFFFFULL, flags, pbmt);
}

static uint32_t g_lfsr = 0xACE1u;
static inline uint32_t lfsr_next(void) {
    uint32_t x = g_lfsr;
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    g_lfsr = x;
    return x;
}

static inline void chim_wait(void) { __asm__ volatile("nop; nop; nop; nop;"); }
static void chim_write_local(uint64_t idx, uint64_t val) {
    WR_CSR(0x7C8, idx);
    WR_CSR(0x7C9, val);
    chim_wait();
}
static inline uint64_t thumb2_mode_flush(void) {
    return (0x12ULL << 8) | (0xFFULL << 16) | (1ULL << 24) | (1ULL << 25) | (1ULL << 28);
}
static int load_thumb2_pack_v56(void) {
    if ((RD_CSR(0x7C1) & 7ULL) != 0ULL) { WR_CSR(0x7C1, 6ULL); chim_wait(); }
    WR_CSR(0x7C1, 7ULL | ((uint64_t)THUMB2_PACK_REQ_CAPS << 12));
    chim_wait();
    WR_CSR(0x7C1, 7ULL | (1ULL << 8));
    chim_wait();
    for (uint32_t i = 0; i < THUMB2_PACK_ENTRIES; ++i) {
        WR_CSR(0x7C2, ((uint64_t)g_chimera_thumb2_pack[i].idx << 8) | (uint64_t)g_chimera_thumb2_pack[i].op);
        WR_CSR(0x7C3, g_chimera_thumb2_pack[i].data);
        chim_wait();
    }
    WR_CSR(0x7C2, 2ULL);
    WR_CSR(0x7C3, (uint64_t)THUMB2_PACK_MAGIC | ((uint64_t)THUMB2_PACK_REQ_CAPS << 32));
    chim_wait();
    WR_CSR(0x7C2, 3ULL);
    WR_CSR(0x7C3, (uint64_t)THUMB2_PACK_CRC32C | ((uint64_t)THUMB2_PACK_ENTRIES << 32));
    chim_wait();
    WR_CSR(0x7C1, 2ULL);
    chim_wait();
    if ((RD_CSR(0x7C1) & 7ULL) != 2ULL) return -1;
    WR_CSR(0x7C1, 3ULL);
    chim_wait();
    if ((RD_CSR(0x7C1) & 7ULL) != 3ULL) return -2;
    for (uint32_t i = 0; i < 16U; ++i) {
        WR_CSR(0x7D0, ((uint64_t)i << 8) | (uint64_t)g_thumb2_gsubop_tbl[i]);
    }
    WR_CSR(0x7D3, 0xFFFFFFFEULL);
    return 0;
}

// Live Bare Chimera Context-Retention Filter (CRF) Bytecode-Overwrite Test:
//   Exercises CSR_CHIM_MODE[25]=1 (`chim_guest_flush_i`) WITHOUT fence.i and
//   WITHOUT touching bounds/decode CSRs across:
//     Step 0 (`keep`): outside-window store -> 0 UOC misses, returns 0x11
//     Step 1 (`tap0`): CPU posted STB store (`sh`) -> UOC flushes, returns 0x22
//     Step 2 (`tap1`): CPU non-posted AMO (`amoswap.w`) -> UOC flushes, returns 0x33
//     Step 3 (`tap2`): External M3 Write-DMA (`snoop_inv`) -> UOC flushes, returns 0x44
static uint64_t run_crf_live_test(void) {
    uint64_t crf_err = 0ULL;
    if (load_thumb2_pack_v56() != 0) return 0x8000ULL;

    volatile uint16_t *tcode = (volatile uint16_t *)(uintptr_t)CRF_CODE_PA;
    tcode[0] = 0x2011U;   // movs r0, #0x11
    tcode[1] = 0x4770U;   // bx   lr
    *(volatile uint32_t *)(uintptr_t)CRF_IC_EVICT_PA = 0x00008067U; // native `ret`
    FENCE_I();            // ONE-TIME setup fence.i ONLY; ZERO fence.i below!

    WR_CSR(0x7C4, CRF_ARENA_PA);
    WR_CSR(0x7C5, 0x1000ULL);
    WR_CSR(0x7DB, CRF_CODE_PA);
    WR_CSR(0x7E2, 0x100ULL);

    const uint64_t m_fl = thumb2_mode_flush();

    // Warmup launches #1 & #2: sync crf_ctx_sig_q == crf_mode_sig_q and fill UOC
    chim_write_local(14, 0xFFFFFFFFULL);
    (void)v56_launch_guest(CRF_CODE_PA, m_fl, 50000ULL);
    chim_write_local(14, 0xFFFFFFFFULL);
    (void)v56_launch_guest(CRF_CODE_PA, m_fl, 50000ULL);

    // Step 0: outside-window store must NOT dirty CRF; relaunch w/ bit25=1 retains UOC!
    CRF_STAT[0] = 0ULL;
    FENCE_RW();
    uint64_t m0 = RD_CSR(0x7D6);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c0 = v56_launch_guest(CRF_CODE_PA, m_fl, 50000ULL);
    uint64_t dm0 = RD_CSR(0x7D6) - m0;
    uint64_t r0 = g_v56_guest_mtval & 0xFFFFULL;
    if (c0 != 27ULL || r0 != 0x11ULL || dm0 != 0ULL) crf_err |= 1ULL;

    // Step 1 (`tap0`): CPU posted store (`sh`) inside [CRF_CODE_PA, +0x100), NO fence.i!
    tcode[0] = 0x2022U;   // movs r0, #0x22
    FENCE_RW();
    v56_ic_evict(CRF_IC_EVICT_PA);
    uint64_t m1 = RD_CSR(0x7D6);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c1 = v56_launch_guest(CRF_CODE_PA, m_fl, 50000ULL);
    uint64_t dm1 = RD_CSR(0x7D6) - m1;
    uint64_t r1 = g_v56_guest_mtval & 0xFFFFULL;
    if (c1 != 27ULL || r1 != 0x22ULL || dm1 == 0ULL) crf_err |= 2ULL;

    // Confirm 0x22 is now warm & retained in UOC before Step 2 mutates via tap1
    uint64_t mw1 = RD_CSR(0x7D6);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t cw1 = v56_launch_guest(CRF_CODE_PA, m_fl, 50000ULL);
    if (cw1 != 27ULL || (g_v56_guest_mtval & 0xFFFFULL) != 0x22ULL || (RD_CSR(0x7D6) - mw1) != 0ULL) crf_err |= 4ULL;

    // Step 2 (`tap1`): CPU non-posted 1.0-LSU AMO store (`amoswap.w`), NO fence.i!
    (void)v56_amoswap_w(CRF_CODE_PA, 0x47702033U); // movs r0, #0x33; bx lr
    v56_ic_evict(CRF_IC_EVICT_PA);
    uint64_t m2 = RD_CSR(0x7D6);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c2 = v56_launch_guest(CRF_CODE_PA, m_fl, 50000ULL);
    uint64_t dm2 = RD_CSR(0x7D6) - m2;
    uint64_t r2 = g_v56_guest_mtval & 0xFFFFULL;
    if (c2 != 27ULL || r2 != 0x33ULL || dm2 == 0ULL) crf_err |= 8ULL;

    // Confirm 0x33 is now warm & retained in UOC before Step 3 mutates via M3 Write-DMA tap2
    uint64_t mw2 = RD_CSR(0x7D6);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t cw2 = v56_launch_guest(CRF_CODE_PA, m_fl, 50000ULL);
    if (cw2 != 27ULL || (g_v56_guest_mtval & 0xFFFFULL) != 0x33ULL || (RD_CSR(0x7D6) - mw2) != 0ULL) crf_err |= 16ULL;

    // Step 3 (`tap2`): External M3 Write-DMA overwrites CRF_CODE_PA w/ 0x47702044 (NO CPU store, NO fence.i!)
    MBOX[3] = 0ULL;
    ACK[3]  = 0xC0DE0001ULL;
    FENCE_RW();
    while (MBOX[3] != 0xC0DE0044ULL) {}
    v56_ic_evict(CRF_IC_EVICT_PA);
    uint64_t m3 = RD_CSR(0x7D6);
    chim_write_local(14, 0xFFFFFFFFULL);
    uint64_t c3 = v56_launch_guest(CRF_CODE_PA, m_fl, 50000ULL);
    uint64_t dm3 = RD_CSR(0x7D6) - m3;
    uint64_t r3 = g_v56_guest_mtval & 0xFFFFULL;
    if (c3 != 27ULL || r3 != 0x44ULL || dm3 == 0ULL) crf_err |= 32ULL;

    MBOX[3] = 0ULL;
    ACK[3]  = 0ULL;
    CRF_STAT[0] = ((r3  & 0xFFFFULL) << 48) | ((r2  & 0xFFFFULL) << 32) | ((r1  & 0xFFFFULL) << 16) | (r0  & 0xFFFFULL);
    CRF_STAT[1] = ((dm3 & 0xFFFFULL) << 48) | ((dm2 & 0xFFFFULL) << 32) | ((dm1 & 0xFFFFULL) << 16) | (dm0 & 0xFFFFULL);
    CRF_STAT[2] = ((c3  & 0xFFFFULL) << 48) | ((c2  & 0xFFFFULL) << 32) | ((c1  & 0xFFFFULL) << 16) | (c0  & 0xFFFFULL);
    CRF_STAT[3] = crf_err;
    FENCE_RW();

    u_puts("[V56_CRF] keep_r="); u_put_u64(r0); u_puts("(dm="); u_put_u64(dm0);
    u_puts(") tap0_r="); u_put_u64(r1); u_puts("(dm="); u_put_u64(dm1);
    u_puts(") tap1_r="); u_put_u64(r2); u_puts("(dm="); u_put_u64(dm2);
    u_puts(") tap2_r="); u_put_u64(r3); u_puts("(dm="); u_put_u64(dm3);
    u_puts(") crf_err="); u_put_u64(crf_err); u_putc('\n');
    return crf_err;
}

void main_v56_dma(void) {
    // Phase 0: Bare M-mode (`satp == 0`, `dtcm_en == 0` -> `uoc_keep_allow_i == 1`)
    // live Chimera CRF bytecode-overwrite test across tap0, tap1, tap2!
    L0_CTRL = l0_make_ctrl(1U, 0U, 0U, 0U, 1U);
    WR_CSR(0x3A0, 0ULL);
    WR_CSR(0x3B7, 0x003FFFFFFFFFFFFFULL);
    WR_CSR(0x3A0, 0x1FULL << 56);
    WR_CSR(0x30A, 1ULL << 62);              // menvcfg.PBMTE = 1
    WR_CSR(satp, 0ULL);
    SFENCE_VMA();

    ACK[0] = 0ULL; ACK[1] = 0ULL; ACK[2] = 0ULL; ACK[3] = 0ULL;
    CRF_STAT[0] = 0ULL; CRF_STAT[1] = 0ULL; CRF_STAT[2] = 0ULL; CRF_STAT[3] = 0xDEADULL;
    FENCE_RW();

    u_puts("\n=== W1.5 v5.6 EXTERNAL WRITE-DMA HW COHERENCE (CPU side) ===\n");
    uint64_t crf_err = run_crf_live_test();

    // Phase 1: Tile-L0 + DTCM on, Sv39 PMA + Svpbmt NC page tables active
    L0_CTRL = l0_make_ctrl(1U, 1U, 0U, 0U, 1U);
    g_pt_next = 0U;
    uint64_t root = pt_alloc();
    pt_map_2m(root, VA_PMA_2M, 0x40000000ULL, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D, PBMT_PMA);
    pt_map_2m(root, VA_NC_2M,  0x40000000ULL, PTE_V | PTE_R | PTE_W | PTE_A | PTE_D, PBMT_NC);
    WR_CSR(satp, (8ULL << 60) | (1ULL << 44) | (root >> 12));
    SFENCE_VMA();

    const uint64_t ms_bare = MSTATUS_MPP_M;
    const uint64_t ms_sv39 = MSTATUS_MPP_S | MSTATUS_MPRV;

    ACK[1] = crf_err;  // err
    ACK[2] = 0ULL;     // rounds
    ACK[0] = 0ULL;     // ack
    FENCE_RW();

    uint64_t err_total = crf_err, rounds = 0ULL, words = 0ULL;
    uint64_t mode_rounds[3] = {0ULL, 0ULL, 0ULL};
    uint64_t sink = 0ULL;

    for (uint64_t n = 1ULL; ; ++n) {
        const uint32_t mode = (uint32_t)(n % 3ULL);
        const uint64_t va_base = (mode == 0U) ? BUF_PA
                               : (mode == 1U) ? (VA_PMA_2M + (BUF_PA - 0x40000000ULL))
                                              : (VA_NC_2M  + (BUF_PA - 0x40000000ULL));
        const uint64_t ms = (mode == 0U) ? ms_bare : ms_sv39;

        // 1. WARM (all 128 lines; L1D keeps all, Tile-L0 keeps the most recent ~2 KiB)
        sink ^= v56_mprv_touch(va_base, BUF_BYTES / 32ULL, ms);

        // 2. READY
        ACK[3] = n;
        FENCE_RW();

        // 3. RACE + poll (mailbox poll is a plain cached M-mode load)
        uint64_t seq;
        while ((seq = MBOX[3]) != n && seq != 0xFFFFFFFFULL) {
            uint32_t r = lfsr_next();
            uint64_t off = (uint64_t)(r & 0x7FU) << 5;          // random 32B line
            uint64_t nl  = 1ULL + ((r >> 8) & 3U);
            if (off + (nl << 5) > BUF_BYTES) nl = 1ULL;
            sink ^= v56_mprv_touch(va_base + off, nl, ms);
        }
        if (seq == 0xFFFFFFFFULL) break;

        // 4. CHECK the DMA-written region in the round's mode
        uint64_t start = MBOX[0];
        uint64_t len   = MBOX[1];
        uint64_t magic = MBOX[2];
        uint64_t bad   = 0ULL;
        if (magic != (0x56C0DE00ULL ^ n) || start + (len << 3) > BUF_BYTES || len == 0ULL) {
            bad = 0x10000ULL;   // corrupted / stale mailbox
        } else {
            bad = v56_mprv_check(va_base + start, BUF_PA + start, len, n, ms);
            // Re-check the same region a 2nd time (now L0/L1D-resident if cacheable)
            bad += v56_mprv_check(va_base + start, BUF_PA + start, len, n, ms);
            words += 2ULL * len;
        }
        err_total += bad;
        rounds++;
        mode_rounds[mode]++;
        ACK[1] = err_total;
        ACK[2] = rounds;
        FENCE_RW();
        ACK[0] = n;
        FENCE_RW();
    }

    u_puts("[V56_DMA_CPU] rounds="); u_put_u64(rounds);
    u_puts(" bare="); u_put_u64(mode_rounds[0]);
    u_puts(" sv39_pma="); u_put_u64(mode_rounds[1]);
    u_puts(" sv39_nc="); u_put_u64(mode_rounds[2]);
    u_puts(" words_checked="); u_put_u64(words);
    u_puts(" stale="); u_put_u64(err_total);
    u_puts(" trap="); u_put_u64(g_v56_trap_cause[0]);
    u_puts(" sink="); u_put_u64(sink & 1ULL);
    u_puts("\n[V56_DMA_DONE]\n");
    ACK[0] = 0xFFFFFFFFULL;
    FENCE_RW();
    for (;;) { __asm__ volatile("wfi"); }
}
