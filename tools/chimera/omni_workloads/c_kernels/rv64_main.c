/* SPDX-License-Identifier: Apache-2.0 */
/* Bare-metal RVA23 Spike & Verilator driver for Chimera-Omni same-C kernels. */
#include <stdint.h>
#include "bench_mmap.h"
#include "omni_kernels.h"

volatile unsigned long mosaic_bench_status = 0;

int main(void) {
    volatile uint64_t *sig = (volatile uint64_t *)BENCH_SIGNATURE_ADDR;
    uint64_t i0 = bench_read_minstret();
    uint32_t s0 = omni_crc32_bench(64u, 0x12345678u);
    uint32_t s1 = omni_mat_vec_dot(8u);
    uint32_t s2 = omni_state_fsm_crc(128u, 0x87654321u);
    uint32_t s3 = omni_bitmanip_mix(64u, 0x0F1E2D3Cu);
    uint64_t s_all = omni_run_all();
    uint64_t i1 = bench_read_minstret();

    sig[0] = ((uint64_t)s0 << 32) | (uint64_t)s1;
    sig[1] = ((uint64_t)s2 << 32) | (uint64_t)s3;
    sig[2] = s_all;
    sig[3] = i1 - i0;
    return 0;
}
