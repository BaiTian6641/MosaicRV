/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sw/chimera_stack/thunklibs/chimera_frame_pmu.h
 * W4 Chimera-Omni v3.1 Phase 6A -- Domain 3: ChimeraFrame Hardware PMU &
 * UEXIT Deoptimization Profiler Header (`0xDC0..0xDC1`, `0x800..0x804`)
 *
 * Exact bitfield contract from `rtl/core/backend/mosaic_core.sv`:
 *   0xDC0 (`schimera_v31_stat`, S/M RO):
 *     [15:0]  d3_fused_ctr      (D3 macro-fusion count)
 *     [31:16] d3_elided_ctr     (D3 move/nop elision count)
 *     [47:32] hook_hit_ctr      (Slot-0 Escapement Hook CAM non-speculative hits)
 *     [63:48] l1_uoc_hit_ctr    (Shared 1024x4 L1-UOC hit count)
 *   0xDC1 (`schimera_v31_smt_t1`, S/M RO):
 *     [31:0]  fp_int_borrow_ctr (Idle u_fp Int64 borrow count)
 *     [47:32] smt_coissue_ctr   (SMT 4+4 dual-track co-issue cycles)
 *     [63:48] smt_t1_issue_ctr  (SMT Track B issued uops)
 * ============================================================================
 */

#ifndef MOSAIC_W4_V31_CHIMERA_FRAME_PMU_H_
#define MOSAIC_W4_V31_CHIMERA_FRAME_PMU_H_

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define CF_CSR_V31_STAT            0xDC0U
#define CF_CSR_V31_SMT_T1          0xDC1U
#define CF_CSR_UCHIMERA_EXIT_PC    0x801U
#define CF_CSR_UCHIMERA_EXIT_INFO  0x802U

#define CF_UEXIT_MAX_BUCKETS       32U

typedef struct {
    uint64_t raw_dc0;
    uint64_t raw_dc1;
    uint64_t mcycle;
    uint64_t minstret;
    uint32_t d3_fused;
    uint32_t d3_elided;
    uint32_t slot0_hook_hits;
    uint32_t l1_uoc_hits;
    uint32_t l1_uoc_misses_est; /* Derived from guest fetches - l1_uoc_hits */
    uint32_t fp_int_borrow;
    uint32_t smt_coissue_cyc;
    uint32_t smt_t1_issue;
} chimera_frame_sample_t;

typedef struct {
    uint64_t exit_pc;
    uint64_t exit_info;
    uint32_t mode_key;
    uint32_t reason_code;
    uint32_t hit_count;
} chimera_uexit_bucket_t;

typedef struct {
    uint32_t total_uexits;
    uint32_t bucket_count;
    chimera_uexit_bucket_t buckets[CF_UEXIT_MAX_BUCKETS];
} chimera_uexit_profile_t;

static inline void chimera_frame_decode(uint64_t raw_dc0,
                                        uint64_t raw_dc1,
                                        uint64_t mcycle,
                                        uint64_t minstret,
                                        uint32_t guest_fetches,
                                        chimera_frame_sample_t *out) {
    if (!out) {
        return;
    }
    out->raw_dc0         = raw_dc0;
    out->raw_dc1         = raw_dc1;
    out->mcycle          = mcycle;
    out->minstret        = minstret;
    out->d3_fused        = (uint32_t)((raw_dc0 >> 0) & 0xFFFFULL);
    out->d3_elided       = (uint32_t)((raw_dc0 >> 16) & 0xFFFFULL);
    out->slot0_hook_hits = (uint32_t)((raw_dc0 >> 32) & 0xFFFFULL);
    out->l1_uoc_hits     = (uint32_t)((raw_dc0 >> 48) & 0xFFFFULL);
    out->l1_uoc_misses_est = (guest_fetches > out->l1_uoc_hits)
                             ? (guest_fetches - out->l1_uoc_hits) : 0U;
    out->fp_int_borrow   = (uint32_t)(raw_dc1 & 0xFFFFFFFFULL);
    out->smt_coissue_cyc = (uint32_t)((raw_dc1 >> 32) & 0xFFFFULL);
    out->smt_t1_issue    = (uint32_t)((raw_dc1 >> 48) & 0xFFFFULL);
}

static inline void chimera_uexit_record(chimera_uexit_profile_t *prof,
                                        uint64_t exit_pc,
                                        uint64_t exit_info) {
    if (!prof) {
        return;
    }
    prof->total_uexits += 1U;
    /* Hardware UCHIMERA_EXIT_INFO (0x802): [0]=valid, [15:8]=mode_key, [23:16]=reason */
    uint32_t mode_key = (uint32_t)((exit_info >> 8) & 0xFFULL);
    uint32_t reason   = (uint32_t)((exit_info >> 16) & 0xFFULL);
    if (prof->bucket_count > CF_UEXIT_MAX_BUCKETS) {
        prof->bucket_count = CF_UEXIT_MAX_BUCKETS;
    }
    uint32_t count = prof->bucket_count;
    for (uint32_t i = 0; i < count; ++i) {
        if (prof->buckets[i].exit_pc == exit_pc &&
            prof->buckets[i].mode_key == mode_key &&
            prof->buckets[i].reason_code == reason) {
            prof->buckets[i].hit_count += 1U;
            return;
        }
    }
    if (count < CF_UEXIT_MAX_BUCKETS) {
        chimera_uexit_bucket_t *b = &prof->buckets[count];
        prof->bucket_count = count + 1U;
        b->exit_pc     = exit_pc;
        b->exit_info   = exit_info;
        b->mode_key    = mode_key;
        b->reason_code = reason;
        b->hit_count   = 1U;
    }
}

#if defined(__riscv) && (__riscv_xlen == 64)
static inline void chimera_frame_hw_read(chimera_frame_sample_t *out, uint32_t guest_fetches) {
    uint64_t dc0 = 0, dc1 = 0, cyc = 0, ins = 0;
    __asm__ volatile("csrr %0, 0xDC0" : "=r"(dc0));
    __asm__ volatile("csrr %0, 0xDC1" : "=r"(dc1));
    __asm__ volatile("csrr %0, 0xC00" : "=r"(cyc));
    __asm__ volatile("csrr %0, 0xC02" : "=r"(ins));
    chimera_frame_decode(dc0, dc1, cyc, ins, guest_fetches, out);
}

static inline void chimera_uexit_hw_capture(chimera_uexit_profile_t *prof) {
    uint64_t epc = 0, einfo = 0;
    __asm__ volatile("csrr %0, 0x801" : "=r"(epc));
    __asm__ volatile("csrr %0, 0x802" : "=r"(einfo));
    chimera_uexit_record(prof, epc, einfo);
}
#endif

#ifdef __cplusplus
}
#endif

#endif /* MOSAIC_W4_V31_CHIMERA_FRAME_PMU_H_ */
