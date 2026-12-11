// SPDX-License-Identifier: Apache-2.0
// Clean bare-metal wrapper around UNMODIFIED upstream wasm3 (MIT, pinned commit
// 28ecb9af6d2040e474a70f7cb7f43666740141fb). Uses dedicated 512 KiB DDR3 heap
// (`0x4038_0000`) + 64 KiB FreeRTOS DDR3 task stack with zero POSIX deps.
#include "soc_regs.h"
#include "rtos.h"
#include "../wasm_3d/wasm_payloads.h"
#include "bare_include/stdlib.h"
#include "bare_include/string.h"
#include "../third_party/wasm3/wasm3.h"

extern void   bare_heap_init(void *base, size_t size_bytes);
extern size_t bare_heap_get_peak(void);

static void init_vec_arrays(uint8_t *mem) {
    int32_t *a = (int32_t *)(void *)(mem + 0xB000U);
    int32_t *b = (int32_t *)(void *)(mem + 0xB200U);
    int32_t *c = (int32_t *)(void *)(mem + 0xB400U);
    for (int32_t i = 0; i < 128; ++i) {
        a[i] = (i * 37) - 911;
        b[i] = (i * 19) + 53;
        c[i] = 0;
    }
}

static int str_eq_local(const char *a, const char *b) {
    while (*a && *b) {
        if (*a != *b) return 0;
        ++a; ++b;
    }
    return (*a == '\0' && *b == '\0');
}

static void wasm3_begin_session(void) {
    st7735s_wait_dma();
    bare_heap_init((void *)(uintptr_t)DDR_WASM3_HEAP, DDR_WASM3_HEAP_SIZE);
}

void wasm3_end_session(void) {
    (void)0;
}

// ============================================================================
// 1. Run exact `render_3d.wasm` on unmodified upstream wasm3
// ============================================================================
int wasm3_run_3d(uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style,
                 uint32_t *px_out, uint32_t *crc_out,
                 uint64_t *compile_cyc_out, uint64_t *exec_cyc_out,
                 uint32_t *heap_peak_out) {
    wasm3_begin_session();

    uint64_t t_parse0 = csr_read(mcycle);
    IM3Environment env = m3_NewEnvironment();
    if (!env) return -1;
    IM3Runtime rt = m3_NewRuntime(env, 4096U, NULL);
    if (!rt) { m3_FreeEnvironment(env); return -2; }

    IM3Module mod = NULL;
    M3Result r = m3_ParseModule(env, &mod, g_wasm_3d_module, WASM_3D_MODULE_LEN);
    if (r) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -3; }

    r = m3_LoadModule(rt, mod);
    if (r) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -4; }

    r = m3_CompileModule(mod);
    if (r) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -5; }

    IM3Function fn = NULL;
    r = m3_FindFunction(&fn, rt, "render_frame");
    if (r || !fn) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -6; }
    uint64_t t_parse1 = csr_read(mcycle);

    size_t mem_sz = 0;
    uint8_t *m3_mem = m3_GetMemory(mod, &mem_sz, 0U);
    if (!m3_mem || mem_sz < 65536U) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -7; }
    memcpy(m3_mem + 0xA000U, chimera_get_scene_tables(), WASM_TABLES_LEN);

    uint32_t a0 = ay, a1 = ax, a2 = scene, a3 = style;
    const void *argptrs[4] = { &a0, &a1, &a2, &a3 };

    uint64_t t0 = csr_read(mcycle);
    r = m3_Call(fn, 4U, argptrs);
    uint64_t t1 = csr_read(mcycle);

    if (r) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -8; }

    uint32_t ret32 = 0;
    const void *retptrs[1] = { &ret32 };
    m3_GetResults(fn, 1U, retptrs);

    uint32_t crc = sw_crc32c(m3_mem + 0x1000U, 0xA000U - 0x1000U);
    if (px_out)          *px_out          = ret32;
    if (crc_out)         *crc_out         = crc;
    if (compile_cyc_out) *compile_cyc_out = t_parse1 - t_parse0;
    if (exec_cyc_out)    *exec_cyc_out    = t1 - t0;
    if (heap_peak_out)   *heap_peak_out   = (uint32_t)bare_heap_get_peak();

    m3_FreeRuntime(rt);
    m3_FreeEnvironment(env);
    wasm3_end_session();
    return 0;
}

// ============================================================================
// 2. Run exact `vec_scalar.wasm` on unmodified upstream wasm3
// ============================================================================
int wasm3_run_vec_scalar(uint32_t rounds, uint32_t bias,
                         uint32_t *sum_out, uint32_t *crc_out, uint64_t *exec_cyc_out) {
    wasm3_begin_session();
    IM3Environment env = m3_NewEnvironment();
    if (!env) return -1;
    IM3Runtime rt = m3_NewRuntime(env, 4096U, NULL);
    if (!rt) { m3_FreeEnvironment(env); return -2; }

    IM3Module mod = NULL;
    M3Result r = m3_ParseModule(env, &mod, g_wasm_vec_scalar_module, WASM_VEC_SCALAR_MOD_LEN);
    if (r) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -3; }
    r = m3_LoadModule(rt, mod);
    if (r) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -4; }
    r = m3_CompileModule(mod);
    if (r) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -5; }

    IM3Function fn = NULL;
    r = m3_FindFunction(&fn, rt, "vec_bench");
    if (r || !fn) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -6; }

    size_t mem_sz = 0;
    uint8_t *m3_mem = m3_GetMemory(mod, &mem_sz, 0U);
    if (!m3_mem || mem_sz < 65536U) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -7; }
    init_vec_arrays(m3_mem);

    uint32_t a0 = rounds, a1 = bias;
    const void *argptrs[2] = { &a0, &a1 };

    uint64_t t0 = csr_read(mcycle);
    r = m3_Call(fn, 2U, argptrs);
    uint64_t t1 = csr_read(mcycle);
    if (r) { m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -8; }

    uint32_t ret32 = 0;
    const void *retptrs[1] = { &ret32 };
    m3_GetResults(fn, 1U, retptrs);

    if (sum_out)      *sum_out      = ret32;
    if (crc_out)      *crc_out      = sw_crc32c(m3_mem + 0xB400U, 512U);
    if (exec_cyc_out) *exec_cyc_out = t1 - t0;

    m3_FreeRuntime(rt);
    m3_FreeEnvironment(env);
    wasm3_end_session();
    return 0;
}

// ============================================================================
// 3. Run malicious `.wasm` attack payload on unmodified upstream wasm3
// ============================================================================
int wasm3_run_attack(const uint8_t *mod_bytes, uint32_t mod_len, const char *export_name,
                     int *trapped_out, const char **err_out, uint64_t *cyc_out) {
    wasm3_begin_session();
    if (trapped_out) *trapped_out = 0;
    if (err_out)     *err_out     = "none";
    if (cyc_out)     *cyc_out     = 0ULL;

    uint64_t t0 = csr_read(mcycle);
    IM3Environment env = m3_NewEnvironment();
    if (!env) return -1;
    IM3Runtime rt = m3_NewRuntime(env, 4096U, NULL);
    if (!rt) { m3_FreeEnvironment(env); return -2; }

    IM3Module mod = NULL;
    M3Result r = m3_ParseModule(env, &mod, mod_bytes, mod_len);
    if (r) {
        if (trapped_out) *trapped_out = 1;
        if (err_out)     *err_out     = r;
        if (cyc_out)     *cyc_out     = csr_read(mcycle) - t0;
        m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -3;
    }
    r = m3_LoadModule(rt, mod);
    if (r) {
        if (trapped_out) *trapped_out = 1;
        if (err_out)     *err_out     = r;
        if (cyc_out)     *cyc_out     = csr_read(mcycle) - t0;
        m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -4;
    }

    IM3Function fn = NULL;
    r = m3_FindFunction(&fn, rt, export_name);
    if (r || !fn) {
        if (trapped_out) *trapped_out = 1;
        if (err_out)     *err_out     = r ? r : "nofunc";
        if (cyc_out)     *cyc_out     = csr_read(mcycle) - t0;
        m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -5;
    }

    bench_exec_pmu_begin();
    uint64_t te0 = csr_read(mcycle);
    r = m3_Call(fn, 0U, NULL);
    uint64_t te1 = csr_read(mcycle);
    bench_exec_pmu_end();

    if (cyc_out) *cyc_out = te1 - te0;
    if (r) {
        if (trapped_out) *trapped_out = 1;
        if (err_out)     *err_out     = r;
    }

    m3_FreeRuntime(rt);
    m3_FreeEnvironment(env);
    wasm3_end_session();
    return 0;
}

// ============================================================================
// 4. Run ANY dynamically uploaded `.wasm` binary (3D, Dhrystone, CoreMark, Attack)
// ============================================================================
int wasm3_run_dynamic(const uint8_t *mod_bytes, uint32_t mod_len, const char *export_name,
                      uint32_t argc, const uint32_t *args,
                      uint64_t *ret64_out, uint32_t *crc_out, int *has_crc_out,
                      uint64_t *compile_cyc_out, uint64_t *exec_cyc_out,
                      const char **err_out) {
    wasm3_begin_session();
    if (ret64_out)   *ret64_out   = 0ULL;
    if (crc_out)     *crc_out     = 0U;
    if (has_crc_out) *has_crc_out = 0;
    if (err_out)     *err_out     = "none";

    uint64_t tc0 = csr_read(mcycle);
    IM3Environment env = m3_NewEnvironment();
    if (!env) { if (err_out) *err_out = "no_env"; return -1; }
    IM3Runtime rt = m3_NewRuntime(env, 16384U, NULL);
    if (!rt) { m3_FreeEnvironment(env); if (err_out) *err_out = "no_rt"; return -2; }

    IM3Module mod = NULL;
    M3Result r = m3_ParseModule(env, &mod, mod_bytes, mod_len);
    if (r) { if (err_out) *err_out = r; m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -3; }
    r = m3_LoadModule(rt, mod);
    if (r) { if (err_out) *err_out = r; m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -4; }

    IM3Function fn = NULL;
    const char *ename = (export_name && export_name[0]) ? export_name : "render_frame";
    r = m3_FindFunction(&fn, rt, ename);
    if (r || !fn) {
        const char *fallbacks[] = { "run_dhrystone", "run_coremark", "vec_bench", "attack_oob", "attack_wrap32", "attack_dos", "main" };
        for (int k = 0; k < 7 && (!fn); ++k) {
            if (m3_FindFunction(&fn, rt, fallbacks[k]) == m3Err_none && fn) {
                ename = fallbacks[k];
                r = m3Err_none;
                break;
            }
        }
    }
    if (r || !fn) { if (err_out) *err_out = r ? r : "nofunc"; m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -5; }

    r = m3_CompileModule(mod);
    if (r) { if (err_out) *err_out = r; m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -6; }
    uint64_t tc1 = csr_read(mcycle);

    size_t mem_sz = 0;
    uint8_t *m3_mem = m3_GetMemory(mod, &mem_sz, 0U);
    if (m3_mem && mem_sz >= 65536U) {
        if (str_eq_local(ename, "render_frame")) {
            memcpy(m3_mem + 0xA000U, chimera_get_scene_tables(), WASM_TABLES_LEN);
        } else if (str_eq_local(ename, "vec_bench")) {
            init_vec_arrays(m3_mem);
        }
    }

    uint32_t expected_argc = m3_GetArgCount(fn);
    uint32_t use_argc = (argc < expected_argc) ? argc : expected_argc;
    if (use_argc > 4U) use_argc = 4U;
    uint32_t a_u32[4] = { 0, 0, 0, 0 };
    uint64_t a_u64[4] = { 0, 0, 0, 0 };
    const void *argptrs[4] = { NULL, NULL, NULL, NULL };
    for (uint32_t i = 0; i < use_argc; ++i) {
        M3ValueType t = m3_GetArgType(fn, i);
        if (t == c_m3Type_i64) {
            a_u64[i] = (uint64_t)args[i];
            argptrs[i] = &a_u64[i];
        } else {
            a_u32[i] = args[i];
            argptrs[i] = &a_u32[i];
        }
    }

    uint64_t t0 = csr_read(mcycle);
    r = m3_Call(fn, expected_argc, (expected_argc > 0U) ? argptrs : NULL);
    uint64_t t1 = csr_read(mcycle);

    if (compile_cyc_out) *compile_cyc_out = tc1 - tc0;
    if (exec_cyc_out)    *exec_cyc_out    = t1 - t0;

    if (r) {
        if (err_out) *err_out = r;
        m3_FreeRuntime(rt);
        m3_FreeEnvironment(env);
        wasm3_end_session();
        return 1;
    }

    if (m3_GetRetCount(fn) >= 1U) {
        M3ValueType rt0 = m3_GetRetType(fn, 0U);
        if (rt0 == c_m3Type_i64) {
            uint64_t r64 = 0;
            const void *rp[1] = { &r64 };
            m3_GetResults(fn, 1U, rp);
            if (ret64_out) *ret64_out = r64;
        } else {
            uint32_t r32 = 0;
            const void *rp[1] = { &r32 };
            m3_GetResults(fn, 1U, rp);
            if (ret64_out) *ret64_out = (uint64_t)r32;
        }
    }

    if (m3_mem && mem_sz >= 65536U) {
        if (str_eq_local(ename, "render_frame")) {
            if (crc_out)     *crc_out     = sw_crc32c(m3_mem + 0x1000U, 0xA000U - 0x1000U);
            if (has_crc_out) *has_crc_out = 1;
        } else if (str_eq_local(ename, "vec_bench")) {
            if (crc_out)     *crc_out     = sw_crc32c(m3_mem + 0xB400U, 512U);
            if (has_crc_out) *has_crc_out = 1;
        }
    }

    m3_FreeRuntime(rt);
    m3_FreeEnvironment(env);
    wasm3_end_session();
    return 0;
}

// ============================================================================
// 5. Run Standard Benchmark `.wasm` (CoreMark 1.0 / Dhrystone 2.2) on Real wasm3
//    Uses 64 KiB FreeRTOS DDR3 Task Stack + 512 KiB DDR_WASM3_HEAP!
// ============================================================================
int wasm3_run_std_bench(const uint8_t *mod_bytes, uint32_t mod_len, const char *export_name,
                        uint64_t *sig64_out, uint64_t *compile_cyc_out,
                        uint64_t *exec_cyc_out, uint32_t *heap_peak_out, const char **err_out) {
    wasm3_begin_session();
    if (sig64_out)       *sig64_out       = 0ULL;
    if (compile_cyc_out) *compile_cyc_out = 0ULL;
    if (exec_cyc_out)    *exec_cyc_out    = 0ULL;
    if (heap_peak_out)   *heap_peak_out   = 0U;
    if (err_out)         *err_out         = "none";

    uint64_t tc0 = csr_read(mcycle);
    IM3Environment env = m3_NewEnvironment();
    if (!env) { if (err_out) *err_out = "no_env"; return -1; }
    IM3Runtime rt = m3_NewRuntime(env, 16384U, NULL);
    if (!rt) { m3_FreeEnvironment(env); if (err_out) *err_out = "no_rt"; return -2; }

    IM3Module mod = NULL;
    M3Result r = m3_ParseModule(env, &mod, mod_bytes, mod_len);
    if (r) { if (err_out) *err_out = r; m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -3; }
    r = m3_LoadModule(rt, mod);
    if (r) { if (err_out) *err_out = r; m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -4; }

    IM3Function fn = NULL;
    r = m3_FindFunction(&fn, rt, export_name);
    if (r || !fn) { if (err_out) *err_out = r ? r : "nofunc"; m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -5; }

    r = m3_CompileModule(mod);
    if (r) { if (err_out) *err_out = r; m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -6; }
    uint64_t tc1 = csr_read(mcycle);

    bench_exec_pmu_begin();
    uint64_t te0 = csr_read(mcycle);
    r = m3_Call(fn, 0U, NULL);
    uint64_t te1 = csr_read(mcycle);
    bench_exec_pmu_end();
    if (r) { if (err_out) *err_out = r; m3_FreeRuntime(rt); m3_FreeEnvironment(env); return -7; }

    uint64_t ret64 = 0ULL;
    const void *retptrs[1] = { &ret64 };
    m3_GetResults(fn, 1U, retptrs);

    if (sig64_out)       *sig64_out       = ret64;
    if (compile_cyc_out) *compile_cyc_out = tc1 - tc0;
    if (exec_cyc_out)    *exec_cyc_out    = te1 - te0;
    if (heap_peak_out)   *heap_peak_out   = (uint32_t)bare_heap_get_peak();

    m3_FreeRuntime(rt);
    m3_FreeEnvironment(env);
    wasm3_end_session();
    return 0;
}
