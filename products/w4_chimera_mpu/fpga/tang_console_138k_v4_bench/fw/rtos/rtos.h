// SPDX-License-Identifier: Apache-2.0
// Tang Console 138K v4 FreeRTOS-Kernel + Chimera-Nano Shared Firmware Header
#ifndef RTOS_H_
#define RTOS_H_

#include <stdint.h>

typedef enum {
    MODE_WASM_HW = 0,
    MODE_NATIVE  = 1,
    MODE_WASM_SW = 2,
    MODE_WASM3   = 3
} demo_mode_t;

typedef enum {
    PACK_WASM   = 0,
    PACK_THUMB2 = 1
} chimera_pack_id_t;

typedef enum {
    SCENE_CUBE = 0,
    SCENE_OCTA = 1,
    SCENE_GEM  = 2,
    SCENE_WIRE = 3
} demo_scene_t;

typedef enum {
    ATK_NONE   = 0,
    ATK_OOB    = 1,
    ATK_WRAP64 = 2,
    ATK_DOS    = 3,
    ATK_CFI    = 4,
    ATK_BADOP  = 5,
    ATK_CRC    = 6
} attack_req_t;

typedef enum {
    CRASH_NONE          = 0,
    CRASH_NATIVE_BREACH = 1,
    CRASH_SW_OOB_TRAP   = 2,
    CRASH_SW_WRAP_TRAP  = 3,
    CRASH_SW_DOS_HANG   = 4,
    CRASH_NATIVE_HANG   = 5
} crash_kind_t;

typedef enum {
    SW_WASM_OK           = 0,
    SW_WASM_TRAP_OOB     = 1,
    SW_WASM_TRAP_WRAP64  = 2,
    SW_WASM_TRAP_WDT     = 3,
    SW_WASM_TRAP_ILLEGAL = 4
} sw_wasm_status_t;

typedef struct {
    uint64_t magic;
    uint64_t tick_count;
    uint64_t ctx_switches;
    uint64_t isr_jitter_min_cyc;
    uint64_t isr_jitter_max_cyc;
    uint64_t isr_jitter_sum_cyc;
    uint64_t isr_jitter_samples;
    uint64_t guest_preemptions;
    uint64_t frames_rendered;
    uint64_t hw_wasm_cycles;
    uint64_t native_cycles;
    uint64_t wasm3_cycles;
    uint64_t sw_wasm_cycles;
    uint64_t traps_contained;
    uint64_t canary_corrupt_bytes;
    uint64_t last_trap_cause;
    uint64_t last_trap_tval;
    uint64_t last_frame_crc;
    uint64_t last_frame_pixels;
    uint64_t rv64a_atomic_ok;
    uint64_t zabha_zacas_ok;
    uint64_t unaligned_ok;
    uint64_t rvv_selftest_ok;
    uint64_t r16_tamper_rejected;
    uint64_t flash_boot_status;
    uint64_t flash_jedec_id;
    uint64_t native_breach_count;
    uint64_t native_breach_bytes;
    uint64_t sw_container_crashes;
    uint64_t sw_wdt_kills;
    uint64_t last_sw_hang_ms;
    uint64_t vpu_rvv_cycles;
    uint64_t vpu_v128_cycles;
    uint64_t vpu_wsca_cycles;
    uint64_t vpu_wasm3_cycles;
    uint64_t thumb2_ok;
    uint64_t pipe6_stb_ok;
    uint64_t ddr3_memtest_ok;
    uint64_t ddr3_contig_1m_ok;
    uint64_t l2_coherence_ok;
    uint64_t vpu_audit_ok;
    uint64_t fpu_audit_ok;
    uint64_t dtcm_selftest_ok;
    uint64_t gba_thumb_ok;
    uint64_t gba_hello_ok;
} rtos_telemetry_t;

typedef struct {
    volatile uint32_t con_lock;
    volatile uint32_t state_lock;
    volatile uint32_t mode;
    volatile uint32_t scene;
    volatile uint32_t active_pack;
    volatile uint32_t pending_attack;
    volatile uint32_t attack_cycle_idx;
    volatile uint32_t alarm_ticks;
    volatile uint32_t btn_a_events;
    volatile uint32_t btn_b_events;
    volatile uint32_t cur_fps;
    volatile uint32_t active_fb;
    volatile uint32_t boot_bench_done;
    volatile uint32_t req_bench;
    volatile uint32_t req_cmbench;
    volatile uint32_t req_cachebench;
    volatile uint32_t req_rtbench;
    volatile uint32_t req_showdown;
    volatile uint32_t req_l0bench;
    volatile uint32_t req_vpubench;
    volatile uint32_t req_vputest;
    volatile uint32_t req_fputest;
    volatile uint32_t req_thumb2bench;
    volatile uint32_t req_wasm3bench;
    volatile uint32_t req_gbabench;
    volatile uint32_t req_mmubench;
    volatile uint32_t req_pack_swap;
    volatile uint32_t req_run_wasm;
    volatile uint32_t req_run_thumb2;
    volatile uint32_t req_recover;
    volatile uint32_t crash_screen;
    volatile uint32_t crash_atk;
    volatile uint64_t crash_addr;
    volatile uint64_t crash_val;
    volatile uint32_t crash_metric;
    volatile uint32_t sw_wdt_armed;
    volatile uint64_t sw_wdt_start_tick;
    volatile uint64_t sw_wdt_deadline_ticks;
    volatile uint64_t flash_wasm_pc;
    volatile uint64_t last_frame_cyc;
    volatile uint32_t angle_y;
    volatile uint32_t angle_x;
    // Deliberate illegal-insn trap test state (FP64 / vill=1)
    volatile uint32_t expect_illegal_trap;
    volatile uint32_t illegal_trap_caught;
    volatile uint64_t illegal_trap_tval;
    // Dynamic UART Loader state
    volatile uint32_t ul_active;
    volatile uint32_t ul_ready;
    volatile uint32_t ul_kind;
    volatile uint32_t ul_expected_len;
    volatile uint32_t ul_expected_crc;
    volatile uint32_t ul_received;
    volatile uint32_t ul_next_seq;
    char              dyn_export[32];
    uint32_t          dyn_argc;
    uint32_t          dyn_args[4];
} rtos_state_t;

extern rtos_state_t g_rtos;
extern volatile rtos_telemetry_t *const g_telem;

// FreeRTOS Tick ISR Jitter & FromISR Benchmark Hooks
void     rtos_jitter_reset_capture(uint32_t *buf, uint32_t cap);
uint32_t rtos_jitter_stop_capture(uint64_t *guest_preempt_out);
void     rtos_isr_sem_arm(void *sem_handle, uint64_t *isr_ts_out);

// Console I/O
void con_putc(char c);
void con_puts(const char *s);
void con_put_u64(uint64_t v);
void con_put_hex(uint64_t v, int nibbles);
int  con_getc_nonblock(void);

// Chimera-Nano Multi-ISA (Wasm + v128 + Multi-Func Loader + ARM Thumb-2) & SPI Flash
uint32_t sw_crc32c(const uint8_t *buf, uint32_t len);
const uint8_t *chimera_get_wasm_3d_code(void);
const uint8_t *chimera_get_scene_tables(void);
void     container_init_canaries(void);
uint32_t container_verify_canaries(void);
uint32_t container_verify_canaries_detail(uint64_t *first_addr_out,
                                          uint64_t *expected_out,
                                          uint64_t *actual_out);
int      chimera_load_pack(int inject_tamper, uint32_t *out_fault, uint32_t *out_state);
int      chimera_load_thumb2_pack(int inject_tamper, uint32_t *out_fault, uint32_t *out_state);
int      chimera_ensure_pack(uint32_t want_pack);
void     chimera_stage_payloads(void);
uint64_t chimera_run_wasm_3d(uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style,
                             uint64_t *pixels_out, uint64_t *cycles_out);
uint64_t chimera_run_wasm_func(uint64_t code_addr, uint32_t vloc_mask,
                               uint32_t argc, const uint32_t *args,
                               uint64_t wdt_quota, uint64_t *ret_out, uint64_t *cycles_out);
int      chimera_load_wasm_module(const uint8_t *mod, uint32_t mod_len,
                                  uint64_t arena_base, uint64_t arena_max_lim,
                                  const char *export_name,
                                  uint64_t *entry_pc_out, uint32_t *n_params_out,
                                  uint32_t *init_lim_out, uint32_t *load_cyc_out);
uint64_t chimera_exec_loaded_wasm(uint64_t entry_pc, uint64_t arena_base, uint32_t init_lim,
                                  uint32_t argc, const uint32_t *args,
                                  uint64_t wdt_quota, uint64_t *ret_out, uint64_t *cycles_out);
uint64_t chimera_run_wasm_module(const uint8_t *mod, uint32_t mod_len,
                                 uint64_t arena_base, uint64_t arena_max_lim,
                                 const char *export_name,
                                 uint32_t argc, const uint32_t *args,
                                 uint64_t wdt_quota,
                                 uint64_t *ret_out, uint64_t *load_cyc_out, uint64_t *exec_cyc_out);
uint64_t chimera_run_attack_payload(uint64_t code_addr, uint64_t wdt_quota, uint64_t *tval_out);
uint64_t chimera_run_thumb2(uint64_t code_addr,
                            uint32_t r0, uint32_t r1, uint32_t r2, uint32_t r3,
                            uint32_t sp_init, uint64_t wdt_quota,
                            uint64_t *r0_out, uint64_t *cycles_out);
int      wasm_extract_first_func(const uint8_t *mod, uint32_t mod_len,
                                 const uint8_t **code_ptr_out, uint32_t *code_len_out,
                                 uint32_t *vloc_mask_out);
uint32_t spi_flash_read_jedec(void);
int      spi_flash_check_and_load(uint32_t *jedec_out, uint32_t *len_out, uint32_t *crc_out);

// Unmodified Upstream wasm3 (MIT) Runner (`wasm3_runner.c`)
int wasm3_run_3d(uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style,
                 uint32_t *px_out, uint32_t *crc_out,
                 uint64_t *compile_cyc_out, uint64_t *exec_cyc_out, uint32_t *heap_peak_out);
int wasm3_run_vec_scalar(uint32_t rounds, uint32_t bias,
                         uint32_t *sum_out, uint32_t *crc_out, uint64_t *exec_cyc_out);
int wasm3_run_attack(const uint8_t *mod, uint32_t mod_len, const char *export_name,
                     int *trapped_out, const char **err_out, uint64_t *cyc_out);
int wasm3_run_dynamic(const uint8_t *mod, uint32_t mod_len, const char *export_name,
                      uint32_t argc, const uint32_t *args,
                      uint64_t *ret64_out, uint32_t *crc_out, int *has_crc_out,
                      uint64_t *compile_cyc_out, uint64_t *exec_cyc_out,
                      const char **err_out);
int wasm3_run_std_bench(const uint8_t *mod, uint32_t mod_len, const char *export_name,
                        uint64_t *sig64_out, uint64_t *compile_cyc_out,
                        uint64_t *exec_cyc_out, uint32_t *heap_peak_out, const char **err_out);

// ST7735S LCD & HUD / GBA / Crash Banners
void st7735s_init(uint32_t panel_80x160, uint32_t bgr_mode);
void st7735s_set_offset(uint16_t col, uint16_t row, int bgr_opt);
void st7735s_get_offset(uint16_t *col_out, uint16_t *row_out, uint32_t *bgr_out);
void st7735s_present_frame(uint64_t fb_base, uint64_t arena_base,
                           uint32_t mode, uint32_t scene,
                           uint32_t fps, uint32_t jit_us, uint32_t traps);
void st7735s_present_gba_frame(uint64_t fb_base, uint64_t gba_fb_addr,
                               const char *rom_name, uint32_t insns,
                               uint32_t r7_code, uint32_t fb_crc);
void st7735s_present_crash_screen(uint64_t fb_base, uint32_t crash_kind,
                                  uint32_t atk_kind, uint64_t fault_addr,
                                  uint64_t fault_val, uint32_t metric_val,
                                  uint32_t rtos_ticks);
void st7735s_wait_dma(void);

// Native RV64IMAC & Honest SW Reference Wasm Renderers + Attack Runners
uint32_t render_3d_native(uint8_t *arena, uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style);
uint32_t render_3d_sw_wasm(uint8_t *arena, const uint8_t *code, uint32_t code_len,
                           uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style);
uint32_t sw_wasm_exec(uint8_t *arena, const uint8_t *code, uint32_t code_len,
                      uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style,
                      uint32_t *status_out, uint64_t *fault_addr_out);
void     native_plugin_attack_oob(uint8_t *arena);
void     native_plugin_attack_wrap64(uint8_t *arena);
void     native_plugin_attack_dos(void);

// v4 Benchmark Suites (bench_std.c, bench_cache_rt.c, bench_showdown.c)
void     bench_exec_pmu_begin(void);
void     bench_exec_pmu_end(void);
void     run_cmbench_suite(void);
void     run_cachebench_suite(void);
void     run_rtbench_suite(void);
int      run_vpu_audit_selftest(int verbose);
void     run_gbabench_suite(void);
void     run_showdown_v4(uint32_t which_atk);
void     run_mmubench_suite(void);

// RTOS Supervisor Watchdog Hard-Kill Wrapper (in start.S)
uint64_t rtos_run_guarded_container_asm(uint64_t (*fn)(uint64_t, uint64_t),
                                        uint64_t arg0, uint64_t arg1,
                                        uint64_t *wdt_killed_ticks_out);

// FreeRTOS Scheduler & Tasks
void rtos_init_scheduler(void);
void rtos_yield(void);
void task0_realtime_entry(void *arg);
void task1_shell_entry(void *arg);
void task2_compute_entry(void *arg);

#endif // RTOS_H_
