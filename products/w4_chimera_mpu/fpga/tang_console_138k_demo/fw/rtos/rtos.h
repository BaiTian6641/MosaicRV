// SPDX-License-Identifier: Apache-2.0
// Preemptive RV64IMA + Chimera-Nano RTOS Shared Header
#ifndef RTOS_H_
#define RTOS_H_

#include <stdint.h>

typedef enum {
    MODE_WASM_HW = 0,
    MODE_NATIVE  = 1,
    MODE_WASM_SW = 2
} demo_mode_t;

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
    ATK_CRC    = 4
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

// Persistent RTOS Telemetry Block mirrored in DDR3 @ DDR_TELEM_BASE (0x4003_0000)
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
    uint64_t sw_wasm_cycles;
    uint64_t traps_contained;
    uint64_t canary_corrupt_bytes;
    uint64_t last_trap_cause;
    uint64_t last_trap_tval;
    uint64_t last_frame_crc;
    uint64_t last_frame_pixels;
    uint64_t rv64a_atomic_ok;
    uint64_t r16_tamper_rejected;
    uint64_t flash_boot_status;
    uint64_t flash_jedec_id;
    uint64_t native_breach_count;
    uint64_t native_breach_bytes;
    uint64_t sw_container_crashes;
    uint64_t sw_wdt_kills;
    uint64_t last_sw_hang_ms;
} rtos_telemetry_t;

typedef struct {
    volatile uint32_t con_lock;
    volatile uint32_t state_lock;
    volatile uint32_t mode;
    volatile uint32_t scene;
    volatile uint32_t pending_attack;
    volatile uint32_t attack_cycle_idx;
    volatile uint32_t alarm_ticks;
    volatile uint32_t btn_a_events;
    volatile uint32_t btn_b_events;
    volatile uint32_t cur_fps;
    volatile uint32_t active_fb;
    volatile uint32_t boot_bench_done;
    volatile uint32_t req_bench;
    volatile uint32_t req_showdown;
    volatile uint32_t req_l0bench;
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
} rtos_state_t;

extern rtos_state_t g_rtos;
extern volatile rtos_telemetry_t *const g_telem;

// Console I/O (thread-safe via RV64A amoswap.w spinlock!)
void con_putc(char c);
void con_puts(const char *s);
void con_put_u64(uint64_t v);
void con_put_hex(uint64_t v, int nibbles);
int  con_getc_nonblock(void);

// Chimera-Nano & SPI Flash
uint32_t sw_crc32c(const uint8_t *buf, uint32_t len);
void     container_init_canaries(void);
uint32_t container_verify_canaries(void);
uint32_t container_verify_canaries_detail(uint64_t *first_addr_out,
                                          uint64_t *expected_out,
                                          uint64_t *actual_out);
int      chimera_load_pack(int inject_tamper, uint32_t *out_fault, uint32_t *out_state);
void     chimera_stage_payloads(void);
uint64_t chimera_run_wasm_3d(uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style,
                             uint64_t *pixels_out, uint64_t *cycles_out);
uint64_t chimera_run_attack_payload(uint64_t code_addr, uint64_t wdt_quota, uint64_t *tval_out);
uint32_t spi_flash_read_jedec(void);
int      spi_flash_check_and_load(uint32_t *jedec_out, uint32_t *len_out, uint32_t *crc_out);

// ST7735S LCD & HUD / Crash Banners
void st7735s_init(uint32_t panel_80x160, uint32_t bgr_mode);
void st7735s_present_frame(uint64_t fb_base, uint64_t arena_base,
                           uint32_t mode, uint32_t scene,
                           uint32_t fps, uint32_t jit_us, uint32_t traps);
void st7735s_present_crash_screen(uint64_t fb_base, uint32_t crash_kind,
                                  uint32_t atk_kind, uint64_t fault_addr,
                                  uint64_t fault_val, uint32_t metric_val,
                                  uint32_t rtos_ticks);
void st7735s_wait_dma(void);

// Native RV64IMA & Honest SW Wasm 3D Renderers + Showdown Attack Runners
uint32_t render_3d_native(uint8_t *arena, uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style);
uint32_t render_3d_sw_wasm(uint8_t *arena, const uint8_t *code, uint32_t code_len,
                           uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style);
uint32_t sw_wasm_exec(uint8_t *arena, const uint8_t *code, uint32_t code_len,
                      uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style,
                      uint32_t *status_out, uint64_t *fault_addr_out);
void     native_plugin_attack_oob(uint8_t *arena);
void     native_plugin_attack_wrap64(uint8_t *arena);
void     native_plugin_attack_dos(void);

// RTOS Supervisor Watchdog Hard-Kill Wrapper (in start.S)
uint64_t rtos_run_guarded_container_asm(uint64_t (*fn)(uint64_t, uint64_t),
                                        uint64_t arg0, uint64_t arg1,
                                        uint64_t *wdt_killed_ticks_out);

// RTOS Scheduler & Tasks
void rtos_init_scheduler(void);
void rtos_yield(void);
void task0_realtime_entry(void);
void task1_shell_entry(void);
void task2_compute_entry(void);

#endif // RTOS_H_
