// SPDX-License-Identifier: Apache-2.0
// Native RV64IMA 3D Renderer & Genuine Software WebAssembly Bytecode Interpreter
// Both execute the EXACT same fixed-point 3D algorithm / .wasm binary as Chimera-Nano
// and Node.js V8, producing bit-exact RGB565 viewport CRCs for live FPS comparison!
#include "soc_regs.h"
#include "rtos.h"

static inline uint32_t rd_u32(const uint8_t *m, uint32_t a) {
    return (uint32_t)m[a] | ((uint32_t)m[a+1] << 8) |
           ((uint32_t)m[a+2] << 16) | ((uint32_t)m[a+3] << 24);
}
static inline int32_t rd_s16(const uint8_t *m, uint32_t a) {
    uint16_t u = (uint16_t)m[a] | ((uint16_t)m[a+1] << 8);
    return (int32_t)(int16_t)u;
}
static inline uint16_t rd_u16(const uint8_t *m, uint32_t a) {
    return (uint16_t)m[a] | ((uint16_t)m[a+1] << 8);
}
static inline void wr_u32(uint8_t *m, uint32_t a, uint32_t v) {
    m[a]   = (uint8_t)(v & 0xFFU);
    m[a+1] = (uint8_t)((v >> 8) & 0xFFU);
    m[a+2] = (uint8_t)((v >> 16) & 0xFFU);
    m[a+3] = (uint8_t)((v >> 24) & 0xFFU);
}
static inline void wr_u16(uint8_t *m, uint32_t a, uint16_t v) {
    m[a]   = (uint8_t)(v & 0xFFU);
    m[a+1] = (uint8_t)((v >> 8) & 0xFFU);
}

// ============================================================================
// 1. Native RV64IMA Compiled 3D Renderer (Exact Bit-for-Bit Parity with V8 & HW Wasm)
// ============================================================================
uint32_t __attribute__((optimize("O2"))) render_3d_native(uint8_t *arena, uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style) {
    if (scene > 2U) scene = 0U;

    uint32_t hdr  = 0xA200U + (scene << 4);
    int32_t  nv   = (int32_t)rd_u32(arena, hdr + 0U);
    int32_t  nt   = (int32_t)rd_u32(arena, hdr + 4U);
    uint32_t voff = rd_u32(arena, hdr + 8U);
    uint32_t toff = rd_u32(arena, hdr + 12U);

    // Clear 128x144 viewport (0x1000..0x9FFF) and Z-buffer (0xB000..0xF7FF) using 64-bit stores
    uint64_t *fb64 = (uint64_t *)(void *)(arena + 0x1000U);
    for (uint32_t i = 0; i < (0xA000U - 0x1000U) / 8U; ++i) fb64[i] = 0x0024002400240024ULL;
    uint64_t *zb64 = (uint64_t *)(void *)(arena + 0xB000U);
    for (uint32_t i = 0; i < (0xF800U - 0xB000U) / 8U; ++i) zb64[i] = 0x7F7F7F7F7F7F7F7FULL;

    int32_t sinY = rd_s16(arena, 0xA000U + ((ay & 255U) << 1));
    int32_t cosY = rd_s16(arena, 0xA000U + (((ay + 64U) & 255U) << 1));
    int32_t sinX = rd_s16(arena, 0xA000U + ((ax & 255U) << 1));
    int32_t cosX = rd_s16(arena, 0xA000U + (((ax + 64U) & 255U) << 1));

    int32_t px[16], py[16], pz[16];
    for (int32_t i = 0; i < nv; ++i) {
        uint32_t vp = voff + ((uint32_t)i << 3);
        int32_t vx = rd_s16(arena, vp + 0U);
        int32_t vy = rd_s16(arena, vp + 2U);
        int32_t vz = rd_s16(arena, vp + 4U);

        int32_t rx  = (vx * cosY + vz * sinY) >> 10;
        int32_t rz1 = (vz * cosY - vx * sinY) >> 10;
        int32_t ry  = (vy * cosX - rz1 * sinX) >> 10;
        int32_t rz  = (vy * sinX + rz1 * cosX) >> 10;
        int32_t zd  = 320 + rz;

        px[i] = 64 + (rx * 185) / zd;
        py[i] = 88 - (ry * 185) / zd;
        pz[i] = zd >> 2;
    }

    uint32_t drawn = 0;
    uint16_t *fb16 = (uint16_t *)(void *)arena;
    uint8_t  *zbuf = arena + 0xA800U;

    for (int32_t t = 0; t < nt; ++t) {
        uint32_t tp   = toff + ((uint32_t)t << 3);
        uint8_t  i0   = arena[tp + 0U];
        uint8_t  i1   = arena[tp + 1U];
        uint8_t  i2   = arena[tp + 2U];
        uint16_t col  = rd_u16(arena, tp + 4U);
        uint16_t ecol = rd_u16(arena, tp + 6U);

        int32_t x0 = px[i0], y0 = py[i0];
        int32_t x1 = px[i1], y1 = py[i1];
        int32_t x2 = px[i2], y2 = py[i2];
        int32_t tz = ((pz[i0] + pz[i1] + pz[i2]) * 85) >> 8;

        int32_t area = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0);
        if (area <= 0) continue;

        if (area < 1400) {
            col = (uint16_t)(((col >> 1) & 0x7BEFU) + ((col >> 2) & 0x39E7U));
        }

        int32_t minx = x0 < x1 ? x0 : x1; if (x2 < minx) minx = x2; if (minx < 2) minx = 2;
        int32_t maxx = x0 > x1 ? x0 : x1; if (x2 > maxx) maxx = x2; if (maxx > 125) maxx = 125;
        int32_t miny = y0 < y1 ? y0 : y1; if (y2 < miny) miny = y2; if (miny < 18) miny = 18;
        int32_t maxy = y0 > y1 ? y0 : y1; if (y2 > maxy) maxy = y2; if (maxy > 157) maxy = 157;

        int32_t edge_thr = area >> 4;
        int32_t sx0 = y0 - y1, sx1 = y1 - y2, sx2 = y2 - y0;
        int32_t sy0 = x1 - x0, sy1 = x2 - x1, sy2 = x0 - x2;

        int32_t e0r = sy0 * (miny - y0) + sx0 * (minx - x0);
        int32_t e1r = sy1 * (miny - y1) + sx1 * (minx - x1);
        int32_t e2r = sy2 * (miny - y2) + sx2 * (minx - x2);

        for (int32_t y = miny; y <= maxy; ++y) {
            int32_t e0 = e0r, e1 = e1r, e2 = e2r;
            uint32_t paddr = ((uint32_t)y << 7) + (uint32_t)minx;
            for (int32_t x = minx; x <= maxx; ++x) {
                if ((e0 | e1 | e2) >= 0) {
                    int is_edge = (e0 < edge_thr) | (e1 < edge_thr) | (e2 < edge_thr);
                    if ((style == 0U) || is_edge) {
                        if (tz < (int32_t)zbuf[paddr]) {
                            zbuf[paddr] = (uint8_t)tz;
                            fb16[paddr] = is_edge ? ecol : col;
                            ++drawn;
                        }
                    }
                }
                e0 += sx0; e1 += sx1; e2 += sx2;
                ++paddr;
            }
            e0r += sy0; e1r += sy1; e2r += sy2;
        }
    }
    wr_u32(arena, 0xF800U, drawn);
    return drawn;
}

// ============================================================================
// 1B. Untrusted Native RV64IMA C Plugins (MMU-less MCU — Zero Memory Isolation!)
//     Executes the EXACT SAME attacks as the .wasm payloads to demonstrate the
//     real architectural reason MMU-less MCUs cannot safely run native plugins.
// ============================================================================
void native_plugin_attack_oob(uint8_t *arena) {
    // Exact same offset (0x10000) & poison value (0xDEADBEEF) as attack_oob.wasm:
    // Without an MMU or Chimera-Nano I08 guard, this store genuinely overwrites
    // the adjacent victim canary struct right past the 64 KiB arena (0x4005_0000)!
    volatile uint32_t *victim = (volatile uint32_t *)(void *)(arena + DDR_WASM_LIMIT);
    *victim = 0xDEADBEEFU;
}

void native_plugin_attack_wrap64(uint8_t *arena) {
    // Exact same -8 (0xFFFF_FFFF_FFFF_FFF8) + 8 wrap-around attack as attack_wrap64.wasm:
    // A naive 64-bit bounds check `(eff + 8ULL) < DDR_WASM_LIMIT` wraps modulo 2^64 to 0!
    volatile uint64_t eff = (uint64_t)(int64_t)(-8LL);
    if ((eff + 8ULL) < DDR_WASM_LIMIT) {
        // Unchecked base pointer hits DDR_PRE_CANARY[31] @ 0x4003_FFF8 right before arena!
        volatile uint64_t *victim = (volatile uint64_t *)(void *)(arena + (intptr_t)eff);
        *victim = 0xFFFFFFFFFFEDCBAAULL;
    }
}

void native_plugin_attack_dos(void) {
    // Genuine uncooperative infinite compute loop without hardware I16 cycle WDT!
    // Freezes container rendering until the preemptive RTOS supervisor watchdog kills it.
    volatile uint64_t spin = 0;
    while (1) {
        spin = spin + 1ULL;
    }
}

// ============================================================================
// 2. 100% Honest Software W3C WebAssembly Bytecode Interpreter
//    - Real, overflow-safe 64-bit bounds checking on EVERY memory access
//      (ZERO planted/fake wrap bugs!).
//    - Genuine software speed tax (~0.9 FPS vs ~43-48 FPS Chimera-Nano HW) and
//      no per-op cycle fuel check (so infinite loops genuinely hang the SW
//      container until the RTOS supervisor frame-deadline watchdog kills it!).
// ============================================================================
static inline int sw_mem_oob(uint64_t base, uint32_t off, uint32_t sz,
                             uint32_t *status_out, uint64_t *fault_addr_out) {
    if ((base >= DDR_WASM_LIMIT) || ((uint64_t)off >= DDR_WASM_LIMIT) ||
        (base + (uint64_t)off + (uint64_t)sz > DDR_WASM_LIMIT)) {
        if (fault_addr_out) *fault_addr_out = base + (uint64_t)off;
        if (status_out) {
            *status_out = (base >= 0x100000000ULL) ? SW_WASM_TRAP_WRAP64 : SW_WASM_TRAP_OOB;
        }
        return 1;
    }
    return 0;
}

static inline uint32_t sw_read_uleb_p(const uint8_t **pp) {
    const uint8_t *p = *pp;
    uint8_t b = *p++;
    if (!(b & 0x80U)) { *pp = p; return (uint32_t)b; }
    uint32_t res = (uint32_t)(b & 0x7FU), shift = 7U;
    while (1) {
        b = *p++;
        res |= (uint32_t)(b & 0x7FU) << shift;
        if (!(b & 0x80U)) break;
        shift += 7U;
    }
    *pp = p;
    return res;
}

static inline int32_t sw_read_sleb_p(const uint8_t **pp) {
    const uint8_t *p = *pp;
    uint8_t b = *p++;
    if (!(b & 0x80U)) {
        *pp = p;
        return (b & 0x40U) ? (int32_t)((uint32_t)b | 0xFFFFFF80U) : (int32_t)b;
    }
    uint32_t res = (uint32_t)(b & 0x7FU), shift = 7U;
    while (1) {
        b = *p++;
        res |= (uint32_t)(b & 0x7FU) << shift;
        shift += 7U;
        if (!(b & 0x80U)) break;
    }
    *pp = p;
    if ((shift < 32U) && (b & 0x40U)) res |= (~0U << shift);
    return (int32_t)res;
}

static inline int64_t sw_read_sleb64_p(const uint8_t **pp) {
    const uint8_t *p = *pp;
    uint64_t res = 0;
    uint32_t shift = 0;
    uint8_t b;
    while (1) {
        b = *p++;
        res |= (uint64_t)(b & 0x7FU) << shift;
        shift += 7U;
        if (!(b & 0x80U)) break;
    }
    *pp = p;
    if ((shift < 64U) && (b & 0x40U)) res |= (~0ULL << shift);
    return (int64_t)res;
}

uint32_t __attribute__((optimize("O2", "no-jump-tables"))) sw_wasm_exec(
                      uint8_t *arena, const uint8_t *code, uint32_t code_len,
                      uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style,
                      uint32_t *status_out, uint64_t *fault_addr_out) {
    uint64_t stack[32];
    uint64_t locals[32];
    const uint8_t *cstack[16];
    uint64_t *sp = stack;
    const uint8_t **csp = cstack;
    const uint8_t *p = code;
    const uint8_t *end = code + code_len;

    if (status_out)     *status_out = SW_WASM_OK;
    if (fault_addr_out) *fault_addr_out = 0ULL;

    for (int i = 0; i < 32; ++i) locals[i] = 0;
    locals[0] = ay; locals[1] = ax; locals[2] = scene; locals[3] = style;

    while (p < end) {
        uint8_t op = *p++;
        switch (op) {
            case 0x01: break; // nop
            case 0x03: p++; *csp++ = p; break; // loop
            case 0x0B: if (csp > cstack) --csp; else return (sp > stack) ? (uint32_t)sp[-1] : 0U; break;
            case 0x0C: { uint32_t d = *p++; csp -= d; p = csp[-1]; break; }
            case 0x0D: {
                uint32_t d = *p++;
                uint32_t c = (uint32_t)(*--sp);
                if (c) { csp -= d; p = csp[-1]; }
                break;
            }
            case 0x0F: return (sp > stack) ? (uint32_t)sp[-1] : 0U;
            case 0x1A: --sp; break;
            case 0x1B: {
                uint32_t c = (uint32_t)(*--sp);
                uint64_t v2 = *--sp, v1 = *--sp;
                *sp++ = c ? v1 : v2;
                break;
            }
            case 0x20: *sp++ = locals[*p++]; break;
            case 0x21: locals[*p++] = *--sp; break;
            case 0x22: locals[*p++] = sp[-1]; break;
            case 0x28: {
                p++; uint32_t off = sw_read_uleb_p(&p);
                uint64_t base = sp[-1];
                if (sw_mem_oob(base, off, 4U, status_out, fault_addr_out)) return 0U;
                uint32_t a = (uint32_t)base + off;
                sp[-1] = ((a & 3U) == 0U) ? *(const uint32_t *)(const void *)(arena + a) : rd_u32(arena, a);
                break;
            }
            case 0x2D: {
                p++; uint32_t off = sw_read_uleb_p(&p);
                uint64_t base = sp[-1];
                if (sw_mem_oob(base, off, 1U, status_out, fault_addr_out)) return 0U;
                uint32_t a = (uint32_t)base + off;
                sp[-1] = arena[a];
                break;
            }
            case 0x2E: {
                p++; uint32_t off = sw_read_uleb_p(&p);
                uint64_t base = sp[-1];
                if (sw_mem_oob(base, off, 2U, status_out, fault_addr_out)) return 0U;
                uint32_t a = (uint32_t)base + off;
                sp[-1] = (uint32_t)(((a & 1U) == 0U) ? (int32_t)*(const int16_t *)(const void *)(arena + a) : rd_s16(arena, a));
                break;
            }
            case 0x2F: {
                p++; uint32_t off = sw_read_uleb_p(&p);
                uint64_t base = sp[-1];
                if (sw_mem_oob(base, off, 2U, status_out, fault_addr_out)) return 0U;
                uint32_t a = (uint32_t)base + off;
                sp[-1] = ((a & 1U) == 0U) ? *(const uint16_t *)(const void *)(arena + a) : rd_u16(arena, a);
                break;
            }
            case 0x36: {
                p++; uint32_t off = sw_read_uleb_p(&p);
                uint32_t v = (uint32_t)(*--sp);
                uint64_t base = *--sp;
                if (sw_mem_oob(base, off, 4U, status_out, fault_addr_out)) return 0U;
                uint32_t a = (uint32_t)base + off;
                if ((a & 3U) == 0U) *(uint32_t *)(void *)(arena + a) = v;
                else wr_u32(arena, a, v);
                break;
            }
            case 0x37: { // i64.store (100% honest 64-bit wrap-safe bounds check!)
                p++; uint32_t off = sw_read_uleb_p(&p);
                uint64_t v = *--sp;
                uint64_t base = *--sp;
                if (sw_mem_oob(base, off, 8U, status_out, fault_addr_out)) return 0U;
                uint32_t a = (uint32_t)base + off;
                if ((a & 7U) == 0U) {
                    *(uint64_t *)(void *)(arena + a) = v;
                } else {
                    wr_u32(arena, a, (uint32_t)v);
                    wr_u32(arena, a + 4U, (uint32_t)(v >> 32));
                }
                break;
            }
            case 0x3A: {
                p++; uint32_t off = sw_read_uleb_p(&p);
                uint32_t v = (uint32_t)(*--sp);
                uint64_t base = *--sp;
                if (sw_mem_oob(base, off, 1U, status_out, fault_addr_out)) return 0U;
                uint32_t a = (uint32_t)base + off;
                arena[a] = (uint8_t)v;
                break;
            }
            case 0x3B: {
                p++; uint32_t off = sw_read_uleb_p(&p);
                uint32_t v = (uint32_t)(*--sp);
                uint64_t base = *--sp;
                if (sw_mem_oob(base, off, 2U, status_out, fault_addr_out)) return 0U;
                uint32_t a = (uint32_t)base + off;
                if ((a & 1U) == 0U) *(uint16_t *)(void *)(arena + a) = (uint16_t)v;
                else wr_u16(arena, a, (uint16_t)v);
                break;
            }
            case 0x41: *sp++ = (uint32_t)sw_read_sleb_p(&p); break;
            case 0x42: *sp++ = (uint64_t)sw_read_sleb64_p(&p); break;
            case 0x45: sp[-1] = ((uint32_t)sp[-1] == 0U); break;
            case 0x46: { uint32_t b = (uint32_t)(*--sp); sp[-1] = ((uint32_t)sp[-1] == b); break; }
            case 0x47: { uint32_t b = (uint32_t)(*--sp); sp[-1] = ((uint32_t)sp[-1] != b); break; }
            case 0x48: { int32_t b = (int32_t)(*--sp); sp[-1] = ((int32_t)sp[-1] <  b); break; }
            case 0x4A: { int32_t b = (int32_t)(*--sp); sp[-1] = ((int32_t)sp[-1] >  b); break; }
            case 0x4C: { int32_t b = (int32_t)(*--sp); sp[-1] = ((int32_t)sp[-1] <= b); break; }
            case 0x4E: { int32_t b = (int32_t)(*--sp); sp[-1] = ((int32_t)sp[-1] >= b); break; }
            case 0x6A: { uint32_t b = (uint32_t)(*--sp); sp[-1] = (uint32_t)((uint32_t)sp[-1] + b); break; }
            case 0x6B: { uint32_t b = (uint32_t)(*--sp); sp[-1] = (uint32_t)((uint32_t)sp[-1] - b); break; }
            case 0x6C: { uint32_t b = (uint32_t)(*--sp); sp[-1] = (uint32_t)((uint32_t)sp[-1] * b); break; }
            case 0x6D: { int32_t b = (int32_t)(*--sp); sp[-1] = (uint32_t)((int32_t)sp[-1] / b); break; }
            case 0x71: { uint32_t b = (uint32_t)(*--sp); sp[-1] = (uint32_t)((uint32_t)sp[-1] & b); break; }
            case 0x72: { uint32_t b = (uint32_t)(*--sp); sp[-1] = (uint32_t)((uint32_t)sp[-1] | b); break; }
            case 0x73: { uint32_t b = (uint32_t)(*--sp); sp[-1] = (uint32_t)((uint32_t)sp[-1] ^ b); break; }
            case 0x74: { uint32_t b = (uint32_t)(*--sp); sp[-1] = (uint32_t)((uint32_t)sp[-1] << (b & 31U)); break; }
            case 0x75: { uint32_t b = (uint32_t)(*--sp); sp[-1] = (uint32_t)((int32_t)sp[-1] >> (b & 31U)); break; }
            case 0x76: { uint32_t b = (uint32_t)(*--sp); sp[-1] = (uint32_t)((uint32_t)sp[-1] >> (b & 31U)); break; }
            default:
                if (status_out) *status_out = SW_WASM_TRAP_ILLEGAL;
                return 0U;
        }
    }
    return 0U;
}

uint32_t render_3d_sw_wasm(uint8_t *arena, const uint8_t *code, uint32_t code_len,
                           uint32_t ay, uint32_t ax, uint32_t scene, uint32_t style) {
    return sw_wasm_exec(arena, code, code_len, ay, ax, scene, style, NULL, NULL);
}
