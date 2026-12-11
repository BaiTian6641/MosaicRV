// SPDX-License-Identifier: Apache-2.0
// Real W3C WebAssembly Game Boy Advance (ARM7TDMI + Mode 3/4 PPU) Emulator
// Target: Chimera-Nano Wasm MVP Hardware Accelerator & Node.js V8 Golden Oracle
//
// Fixed 4-page (256 KiB = 0x40000 B) Linear Memory Layout:
//   0x00000..0x03FFF : C shadow stack (g0 = 0x4000)
//   0x04000..0x0403F : Fixed telemetry struct (insns, pc, r7, frames)
//   0x04040..0x07FFF : .data / .bss (CPU regs, palette RAM, IO regs)
//   0x08000..0x0FFFF : GBA IWRAM (32 KiB, 0x03000000)
//   0x10000..0x1FFFF : GBA EWRAM (64 KiB, 0x02000000)
//   0x20000..0x2FFFF : GBA VRAM  (64 KiB, 0x06000000)
//   0x30000..0x33FFF : GBA ROM load buffer (16 KiB, 0x08000000)
//   0x34000..0x3CDFF : Rendered 128x142 RGB565 LE framebuffer (36,352 B)

#include <stdint.h>

#define TELEM_BASE    0x04000u
#define IWRAM_BASE    0x08000u
#define IWRAM_SIZE    0x08000u
#define EWRAM_BASE    0x10000u
#define EWRAM_SIZE    0x10000u
#define VRAM_BASE     0x20000u
#define VRAM_SIZE     0x10000u
#define ROM_BASE      0x30000u
#define ROM_MAX_SIZE  0x04000u
#define FB_BASE       0x34000u
#define FB_W          128u
#define FB_H          142u
#define FB_BYTES      (FB_W * FB_H * 2u) /* 36,352 bytes = 0x8E00 */

#define CPSR_N        0x80000000u
#define CPSR_Z        0x40000000u
#define CPSR_C        0x20000000u
#define CPSR_V        0x10000000u
#define CPSR_T        0x00000020u

#define INSNS_PER_LINE  32u
#define HBLANK_START    24u
#define VISIBLE_LINES   160u
#define TOTAL_LINES     228u

#define NOINLINE __attribute__((noinline))

// CPU & GBA Hardware State (placed in .bss at 0x04040..0x07FFF)
static uint32_t g_r[16];
static uint32_t g_cpsr;
static uint16_t g_pal[512];  // 1 KiB GBA Palette RAM (0x05000000)
static uint16_t g_io[512];   // 1 KiB GBA IO Registers (0x04000000..0x040003FF)

static uint32_t g_rom_len;
static uint32_t g_insns;
static uint32_t g_frames;
static uint32_t g_vcount;
static uint32_t g_line_cyc;
static uint32_t g_vblank_seen;
static uint32_t g_idle_hit;
static uint32_t g_vram_dirty;
static uint32_t g_branched;
static uint32_t g_sh_carry;

// ============================================================================
// Low-level Memory Utilities (volatile prevents clang 0xFC memory.fill!)
// ============================================================================
static NOINLINE void mem_zero_u32(uint32_t addr, uint32_t words) {
    volatile uint32_t *p = (volatile uint32_t *)(uintptr_t)addr;
    for (uint32_t i = 0; i < words; ++i) {
        p[i] = 0u;
    }
}

static inline uint32_t ror32(uint32_t v, uint32_t n) {
    n &= 31u;
    return n ? ((v >> n) | (v << (32u - n))) : v;
}

// ============================================================================
// GBA IO Registers (0x04000000..0x040003FF)
// ============================================================================
static NOINLINE uint16_t io_rd16(uint32_t off) {
    off &= 0x3FEu;
    if (off == 0x004u) {
        // DISPSTAT: bit0=VBlank (160..226), bit1=HBlank, bit2=VCount match
        uint16_t st = g_io[2] & 0xFFF8u;
        if (g_vcount >= 160u && g_vcount <= 226u) st |= 1u;
        if (g_line_cyc >= HBLANK_START) st |= 2u;
        if (g_vcount == ((uint32_t)(g_io[2] >> 8) & 0xFFu)) st |= 4u;
        return st;
    }
    if (off == 0x006u) {
        return (uint16_t)g_vcount;
    }
    if (off == 0x130u) {
        return 0x03FFu; // KEYINPUT: all keys released (active low)
    }
    return g_io[off >> 1];
}

static NOINLINE void io_wr16(uint32_t off, uint16_t val) {
    off &= 0x3FEu;
    if (off == 0x000u) {
        g_io[0] = val;
        g_vram_dirty = 1u;
    } else if (off == 0x004u) {
        g_io[2] = (g_io[2] & 0x0007u) | (val & 0xFFF8u);
    } else if (off != 0x006u && off != 0x130u) {
        g_io[off >> 1] = val;
    }
}

// ============================================================================
// GBA Memory Bus (EWRAM, IWRAM, IO, Palette, VRAM, ROM)
// ============================================================================
static NOINLINE uint32_t vram_map(uint32_t addr) {
    uint32_t off = addr & 0x1FFFFu;
    if (off >= 0x18000u) off -= 0x8000u;
    return off;
}

static NOINLINE uint8_t bus_rd8(uint32_t addr) {
    uint32_t region = addr >> 24;
    if (region == 0x02u) {
        return *(const uint8_t *)(uintptr_t)(EWRAM_BASE + (addr & (EWRAM_SIZE - 1u)));
    }
    if (region == 0x03u) {
        return *(const uint8_t *)(uintptr_t)(IWRAM_BASE + (addr & (IWRAM_SIZE - 1u)));
    }
    if (region == 0x04u) {
        uint32_t off = addr & 0xFFFFFFu;
        if (off < 0x400u) {
            uint16_t h = io_rd16(off & ~1u);
            return (uint8_t)((addr & 1u) ? (h >> 8) : (h & 0xFFu));
        }
        return 0u;
    }
    if (region == 0x05u) {
        uint16_t h = g_pal[(addr & 0x3FFu) >> 1];
        return (uint8_t)((addr & 1u) ? (h >> 8) : (h & 0xFFu));
    }
    if (region == 0x06u) {
        uint32_t off = vram_map(addr);
        if (off < VRAM_SIZE) {
            return *(const uint8_t *)(uintptr_t)(VRAM_BASE + off);
        }
        return 0u;
    }
    if (region >= 0x08u && region <= 0x0Du) {
        uint32_t off = addr & 0x01FFFFFFu;
        if (off < g_rom_len) {
            return *(const uint8_t *)(uintptr_t)(ROM_BASE + off);
        }
    }
    return 0u;
}

static NOINLINE uint16_t bus_rd16(uint32_t addr) {
    addr &= ~1u;
    uint32_t region = addr >> 24;
    if (region == 0x02u) {
        return *(const uint16_t *)(uintptr_t)(EWRAM_BASE + (addr & (EWRAM_SIZE - 1u)));
    }
    if (region == 0x03u) {
        return *(const uint16_t *)(uintptr_t)(IWRAM_BASE + (addr & (IWRAM_SIZE - 1u)));
    }
    if (region == 0x04u) {
        uint32_t off = addr & 0xFFFFFFu;
        return (off < 0x400u) ? io_rd16(off) : 0u;
    }
    if (region == 0x05u) {
        return g_pal[(addr & 0x3FFu) >> 1];
    }
    if (region == 0x06u) {
        uint32_t off = vram_map(addr);
        if (off + 1u < VRAM_SIZE) {
            return *(const uint16_t *)(uintptr_t)(VRAM_BASE + off);
        }
        return 0u;
    }
    if (region >= 0x08u && region <= 0x0Du) {
        uint32_t off = addr & 0x01FFFFFFu;
        if (off + 1u < g_rom_len) {
            return *(const uint16_t *)(uintptr_t)(ROM_BASE + off);
        }
    }
    return 0u;
}

static NOINLINE uint32_t bus_rd32(uint32_t addr) {
    addr &= ~3u;
    uint32_t region = addr >> 24;
    if (region == 0x02u) {
        return *(const uint32_t *)(uintptr_t)(EWRAM_BASE + (addr & (EWRAM_SIZE - 1u)));
    }
    if (region == 0x03u) {
        return *(const uint32_t *)(uintptr_t)(IWRAM_BASE + (addr & (IWRAM_SIZE - 1u)));
    }
    if (region == 0x04u) {
        uint32_t off = addr & 0xFFFFFFu;
        if (off < 0x400u) {
            return (uint32_t)io_rd16(off) | ((uint32_t)io_rd16(off + 2u) << 16);
        }
        return 0u;
    }
    if (region == 0x05u) {
        uint32_t idx = (addr & 0x3FCu) >> 1;
        return (uint32_t)g_pal[idx] | ((uint32_t)g_pal[idx + 1u] << 16);
    }
    if (region == 0x06u) {
        uint32_t off = vram_map(addr);
        if (off + 3u < VRAM_SIZE) {
            return *(const uint32_t *)(uintptr_t)(VRAM_BASE + off);
        }
        return 0u;
    }
    if (region >= 0x08u && region <= 0x0Du) {
        uint32_t off = addr & 0x01FFFFFFu;
        if (off + 3u < g_rom_len) {
            return *(const uint32_t *)(uintptr_t)(ROM_BASE + off);
        }
    }
    return 0u;
}

static NOINLINE void bus_wr8(uint32_t addr, uint8_t val) {
    uint32_t region = addr >> 24;
    if (region == 0x02u) {
        *(uint8_t *)(uintptr_t)(EWRAM_BASE + (addr & (EWRAM_SIZE - 1u))) = val;
    } else if (region == 0x03u) {
        *(uint8_t *)(uintptr_t)(IWRAM_BASE + (addr & (IWRAM_SIZE - 1u))) = val;
    } else if (region == 0x04u) {
        uint32_t off = addr & 0xFFFFFFu;
        if (off < 0x400u) {
            uint16_t cur = io_rd16(off & ~1u);
            if (addr & 1u) cur = (cur & 0x00FFu) | ((uint16_t)val << 8);
            else           cur = (cur & 0xFF00u) | (uint16_t)val;
            io_wr16(off & ~1u, cur);
        }
    } else if (region == 0x05u) {
        // Real GBA 8-bit write to Palette RAM writes duplicated byte as 16-bit
        uint16_t dup = (uint16_t)val | ((uint16_t)val << 8);
        g_pal[(addr & 0x3FFu) >> 1] = dup;
        g_vram_dirty = 1u;
    } else if (region == 0x06u) {
        // Real GBA 8-bit write to BG VRAM writes duplicated byte as 16-bit
        uint32_t off = vram_map(addr) & ~1u;
        if (off + 1u < VRAM_SIZE) {
            uint16_t dup = (uint16_t)val | ((uint16_t)val << 8);
            *(uint16_t *)(uintptr_t)(VRAM_BASE + off) = dup;
            g_vram_dirty = 1u;
        }
    }
}

static NOINLINE void bus_wr16(uint32_t addr, uint16_t val) {
    addr &= ~1u;
    uint32_t region = addr >> 24;
    if (region == 0x02u) {
        *(uint16_t *)(uintptr_t)(EWRAM_BASE + (addr & (EWRAM_SIZE - 1u))) = val;
    } else if (region == 0x03u) {
        *(uint16_t *)(uintptr_t)(IWRAM_BASE + (addr & (IWRAM_SIZE - 1u))) = val;
    } else if (region == 0x04u) {
        uint32_t off = addr & 0xFFFFFFu;
        if (off < 0x400u) io_wr16(off, val);
    } else if (region == 0x05u) {
        g_pal[(addr & 0x3FFu) >> 1] = val;
        g_vram_dirty = 1u;
    } else if (region == 0x06u) {
        uint32_t off = vram_map(addr);
        if (off + 1u < VRAM_SIZE) {
            *(uint16_t *)(uintptr_t)(VRAM_BASE + off) = val;
            g_vram_dirty = 1u;
        }
    }
}

static NOINLINE void bus_wr32(uint32_t addr, uint32_t val) {
    addr &= ~3u;
    uint32_t region = addr >> 24;
    if (region == 0x02u) {
        *(uint32_t *)(uintptr_t)(EWRAM_BASE + (addr & (EWRAM_SIZE - 1u))) = val;
    } else if (region == 0x03u) {
        *(uint32_t *)(uintptr_t)(IWRAM_BASE + (addr & (IWRAM_SIZE - 1u))) = val;
    } else if (region == 0x04u) {
        uint32_t off = addr & 0xFFFFFFu;
        if (off < 0x400u) {
            io_wr16(off, (uint16_t)(val & 0xFFFFu));
            io_wr16(off + 2u, (uint16_t)(val >> 16));
        }
    } else if (region == 0x05u) {
        uint32_t idx = (addr & 0x3FCu) >> 1;
        g_pal[idx]      = (uint16_t)(val & 0xFFFFu);
        g_pal[idx + 1u] = (uint16_t)(val >> 16);
        g_vram_dirty = 1u;
    } else if (region == 0x06u) {
        uint32_t off = vram_map(addr);
        if (off + 3u < VRAM_SIZE) {
            *(uint32_t *)(uintptr_t)(VRAM_BASE + off) = val;
            g_vram_dirty = 1u;
        }
    }
}

// ARM7TDMI unaligned LDR / LDRH / LDRSH helpers
static NOINLINE uint32_t ldr_u32(uint32_t addr) {
    uint32_t v = bus_rd32(addr);
    uint32_t rot = (addr & 3u) << 3;
    return rot ? ror32(v, rot) : v;
}

static NOINLINE uint32_t ldr_u16(uint32_t addr) {
    uint32_t v = (uint32_t)bus_rd16(addr);
    return (addr & 1u) ? ror32(v, 8u) : v;
}

static NOINLINE uint32_t ldr_s16(uint32_t addr) {
    if (addr & 1u) {
        return (uint32_t)(int32_t)(int8_t)bus_rd8(addr);
    }
    return (uint32_t)(int32_t)(int16_t)bus_rd16(addr);
}

// ============================================================================
// ARM7TDMI Condition Codes, Flags & Barrel Shifter
// ============================================================================
static NOINLINE uint32_t check_cond(uint32_t cond) {
    uint32_t n = (g_cpsr >> 31) & 1u;
    uint32_t z = (g_cpsr >> 30) & 1u;
    uint32_t c = (g_cpsr >> 29) & 1u;
    uint32_t v = (g_cpsr >> 28) & 1u;
    uint32_t res = 0u;
    switch (cond & 0xEu) {
        case 0x0u: res = z; break;
        case 0x2u: res = c; break;
        case 0x4u: res = n; break;
        case 0x6u: res = v; break;
        case 0x8u: res = c & (z ^ 1u); break;
        case 0xAu: res = (n == v) ? 1u : 0u; break;
        case 0xCu: res = (z == 0u && n == v) ? 1u : 0u; break;
        default:   res = 1u; break;
    }
    return (cond & 1u) ? (res ^ 1u) : res;
}

static NOINLINE void set_nz(uint32_t v) {
    uint32_t cpsr = g_cpsr & ~(CPSR_N | CPSR_Z);
    if (v & 0x80000000u) cpsr |= CPSR_N;
    if (v == 0u)         cpsr |= CPSR_Z;
    g_cpsr = cpsr;
}

static NOINLINE void set_nzc(uint32_t v, uint32_t carry) {
    uint32_t cpsr = g_cpsr & ~(CPSR_N | CPSR_Z | CPSR_C);
    if (v & 0x80000000u) cpsr |= CPSR_N;
    if (v == 0u)         cpsr |= CPSR_Z;
    if (carry)           cpsr |= CPSR_C;
    g_cpsr = cpsr;
}

static NOINLINE uint32_t alu_add(uint32_t a, uint32_t b, uint32_t cin, uint32_t setf) {
    uint64_t sum = (uint64_t)a + (uint64_t)b + (uint64_t)cin;
    uint32_t res = (uint32_t)sum;
    if (setf) {
        uint32_t cpsr = g_cpsr & ~(CPSR_N | CPSR_Z | CPSR_C | CPSR_V);
        if (res & 0x80000000u) cpsr |= CPSR_N;
        if (res == 0u)         cpsr |= CPSR_Z;
        if (sum >> 32)         cpsr |= CPSR_C;
        if (((~(a ^ b)) & (a ^ res)) & 0x80000000u) cpsr |= CPSR_V;
        g_cpsr = cpsr;
    }
    return res;
}

static NOINLINE uint32_t alu_sub(uint32_t a, uint32_t b, uint32_t cin, uint32_t setf) {
    uint64_t sum = (uint64_t)a + (uint64_t)(~b) + (uint64_t)cin;
    uint32_t res = (uint32_t)sum;
    if (setf) {
        uint32_t cpsr = g_cpsr & ~(CPSR_N | CPSR_Z | CPSR_C | CPSR_V);
        if (res & 0x80000000u) cpsr |= CPSR_N;
        if (res == 0u)         cpsr |= CPSR_Z;
        if (sum >> 32)         cpsr |= CPSR_C;
        if (((a ^ b) & (a ^ res)) & 0x80000000u) cpsr |= CPSR_V;
        g_cpsr = cpsr;
    }
    return res;
}

// Barrel shifter: immediate shift (imm5 == 0 has special ARM meanings)
static NOINLINE uint32_t shift_imm(uint32_t val, uint32_t type, uint32_t amt) {
    uint32_t c = (g_cpsr >> 29) & 1u;
    if (type == 0u) { // LSL
        if (amt != 0u) {
            c = (val >> (32u - amt)) & 1u;
            val <<= amt;
        }
    } else if (type == 1u) { // LSR
        if (amt == 0u) {
            c = val >> 31;
            val = 0u;
        } else {
            c = (val >> (amt - 1u)) & 1u;
            val >>= amt;
        }
    } else if (type == 2u) { // ASR
        if (amt == 0u) {
            c = val >> 31;
            val = c ? 0xFFFFFFFFu : 0u;
        } else {
            c = (val >> (amt - 1u)) & 1u;
            val = (uint32_t)((int32_t)val >> amt);
        }
    } else { // ROR / RRX
        if (amt == 0u) {
            uint32_t old_c = c;
            c = val & 1u;
            val = (old_c << 31) | (val >> 1);
        } else {
            val = ror32(val, amt);
            c = val >> 31;
        }
    }
    g_sh_carry = c;
    return val;
}

// Barrel shifter: register shift (bottom 8 bits of Rs)
static NOINLINE uint32_t shift_reg(uint32_t val, uint32_t type, uint32_t amt) {
    uint32_t c = (g_cpsr >> 29) & 1u;
    amt &= 0xFFu;
    if (amt != 0u) {
        if (type == 0u) { // LSL
            if (amt < 32u) {
                c = (val >> (32u - amt)) & 1u;
                val <<= amt;
            } else if (amt == 32u) {
                c = val & 1u;
                val = 0u;
            } else {
                c = 0u;
                val = 0u;
            }
        } else if (type == 1u) { // LSR
            if (amt < 32u) {
                c = (val >> (amt - 1u)) & 1u;
                val >>= amt;
            } else if (amt == 32u) {
                c = val >> 31;
                val = 0u;
            } else {
                c = 0u;
                val = 0u;
            }
        } else if (type == 2u) { // ASR
            if (amt < 32u) {
                c = (val >> (amt - 1u)) & 1u;
                val = (uint32_t)((int32_t)val >> amt);
            } else {
                c = val >> 31;
                val = c ? 0xFFFFFFFFu : 0u;
            }
        } else { // ROR
            uint32_t r = amt & 31u;
            if (r != 0u) {
                val = ror32(val, r);
            }
            c = val >> 31;
        }
    }
    g_sh_carry = c;
    return val;
}

// ============================================================================
// GBA BIOS HLE SWI (Div, DivArm, CpuSet)
// ============================================================================
static NOINLINE void bios_swi(uint32_t num) {
    if (num == 0x06u || num == 0x07u) {
        int32_t a = (int32_t)(num == 0x07u ? g_r[1] : g_r[0]);
        int32_t b = (int32_t)(num == 0x07u ? g_r[0] : g_r[1]);
        if (b != 0) {
            int32_t q = a / b;
            int32_t rem = a % b;
            g_r[0] = (uint32_t)q;
            g_r[1] = (uint32_t)rem;
            g_r[3] = (uint32_t)(q < 0 ? -q : q);
        }
    }
}

// ============================================================================
// ARM Instruction Handlers (split for <= 31 Wasm locals per function!)
// ============================================================================
static NOINLINE void arm_dp(uint32_t op) {
    uint32_t is_imm = (op >> 25) & 1u;
    uint32_t alu    = (op >> 21) & 0xFu;
    uint32_t setf   = (op >> 20) & 1u;
    uint32_t rn_idx = (op >> 16) & 0xFu;
    uint32_t rd_idx = (op >> 12) & 0xFu;
    uint32_t rn     = g_r[rn_idx];
    uint32_t op2;

    if (is_imm) {
        uint32_t imm = op & 0xFFu;
        uint32_t rot = ((op >> 8) & 0xFu) << 1;
        op2 = rot ? ror32(imm, rot) : imm;
        g_sh_carry = rot ? (op2 >> 31) : ((g_cpsr >> 29) & 1u);
    } else {
        uint32_t rm_idx = op & 0xFu;
        uint32_t stype  = (op >> 5) & 3u;
        uint32_t rm     = g_r[rm_idx];
        if ((op >> 4) & 1u) {
            if (rm_idx == 15u) rm += 4u;
            if (rn_idx == 15u) rn += 4u;
            op2 = shift_reg(rm, stype, g_r[(op >> 8) & 0xFu]);
        } else {
            op2 = shift_imm(rm, stype, (op >> 7) & 0x1Fu);
        }
    }

    uint32_t c_in = (g_cpsr >> 29) & 1u;
    uint32_t res = 0u;
    uint32_t write_rd = 1u;
    uint32_t logic = 0u;

    switch (alu) {
        case 0x0u: res = rn & op2; logic = 1u; break;
        case 0x1u: res = rn ^ op2; logic = 1u; break;
        case 0x2u: res = alu_sub(rn, op2, 1u, setf); break;
        case 0x3u: res = alu_sub(op2, rn, 1u, setf); break;
        case 0x4u: res = alu_add(rn, op2, 0u, setf); break;
        case 0x5u: res = alu_add(rn, op2, c_in, setf); break;
        case 0x6u: res = alu_sub(rn, op2, c_in, setf); break;
        case 0x7u: res = alu_sub(op2, rn, c_in, setf); break;
        case 0x8u: res = rn & op2; write_rd = 0u; logic = 1u; break;
        case 0x9u: res = rn ^ op2; write_rd = 0u; logic = 1u; break;
        case 0xAu: (void)alu_sub(rn, op2, 1u, 1u); write_rd = 0u; break;
        case 0xBu: (void)alu_add(rn, op2, 0u, 1u); write_rd = 0u; break;
        case 0xCu: res = rn | op2; logic = 1u; break;
        case 0xDu: res = op2;      logic = 1u; break;
        case 0xEu: res = rn & ~op2; logic = 1u; break;
        default:   res = ~op2;     logic = 1u; break;
    }

    if (logic && setf) {
        set_nzc(res, g_sh_carry);
    }
    if (write_rd) {
        if (rd_idx == 15u) {
            g_r[15] = res & ~3u;
            g_branched = 1u;
        } else {
            g_r[rd_idx] = res;
        }
    }
}

static NOINLINE void arm_mul(uint32_t op) {
    uint32_t setf = (op >> 20) & 1u;
    uint32_t rd   = (op >> 16) & 0xFu;
    uint32_t rn   = (op >> 12) & 0xFu;
    uint32_t rs   = (op >> 8) & 0xFu;
    uint32_t rm   = op & 0xFu;

    if ((op >> 23) & 1u) {
        // Multiply Long (UMULL/UMLAL/SMULL/SMLAL)
        uint32_t is_signed = (op >> 22) & 1u;
        uint32_t accum     = (op >> 21) & 1u;
        uint64_t prod;
        if (is_signed) {
            prod = (uint64_t)((int64_t)(int32_t)g_r[rm] * (int64_t)(int32_t)g_r[rs]);
        } else {
            prod = (uint64_t)g_r[rm] * (uint64_t)g_r[rs];
        }
        if (accum) {
            prod += ((uint64_t)g_r[rd] << 32) | (uint64_t)g_r[rn];
        }
        g_r[rn] = (uint32_t)prod;
        g_r[rd] = (uint32_t)(prod >> 32);
        if (setf) {
            uint32_t cpsr = g_cpsr & ~(CPSR_N | CPSR_Z);
            if (prod >> 63) cpsr |= CPSR_N;
            if (prod == 0u) cpsr |= CPSR_Z;
            g_cpsr = cpsr;
        }
    } else {
        // MUL / MLA (handles Rd == Rm cleanly, used by text.asm!)
        uint32_t accum = (op >> 21) & 1u;
        uint32_t res = g_r[rm] * g_r[rs] + (accum ? g_r[rn] : 0u);
        g_r[rd] = res;
        if (setf) set_nz(res);
    }
}

static NOINLINE void arm_half(uint32_t op) {
    uint32_t pre   = (op >> 24) & 1u;
    uint32_t up    = (op >> 23) & 1u;
    uint32_t imm   = (op >> 22) & 1u;
    uint32_t wb    = (op >> 21) & 1u;
    uint32_t load  = (op >> 20) & 1u;
    uint32_t rn    = (op >> 16) & 0xFu;
    uint32_t rd    = (op >> 12) & 0xFu;
    uint32_t sh    = (op >> 5) & 3u;
    uint32_t off   = imm ? (((op >> 4) & 0xF0u) | (op & 0xFu)) : g_r[op & 0xFu];
    uint32_t base  = g_r[rn];
    uint32_t mod   = up ? (base + off) : (base - off);
    uint32_t addr  = pre ? mod : base;

    if (!pre || wb) {
        g_r[rn] = mod;
    }
    if (load) {
        uint32_t val;
        if (sh == 1u)      val = ldr_u16(addr);
        else if (sh == 2u) val = (uint32_t)(int32_t)(int8_t)bus_rd8(addr);
        else               val = ldr_s16(addr);
        if (rd == 15u) {
            g_r[15] = val & ~3u;
            g_branched = 1u;
        } else {
            g_r[rd] = val;
        }
    } else if (sh == 1u) {
        uint32_t v = g_r[rd] + ((rd == 15u) ? 4u : 0u);
        bus_wr16(addr, (uint16_t)v);
    }
}

static NOINLINE void arm_sdt(uint32_t op) {
    uint32_t is_reg = (op >> 25) & 1u;
    uint32_t pre    = (op >> 24) & 1u;
    uint32_t up     = (op >> 23) & 1u;
    uint32_t byte   = (op >> 22) & 1u;
    uint32_t wb     = (op >> 21) & 1u;
    uint32_t load   = (op >> 20) & 1u;
    uint32_t rn     = (op >> 16) & 0xFu;
    uint32_t rd     = (op >> 12) & 0xFu;
    uint32_t off;

    if (is_reg) {
        off = shift_imm(g_r[op & 0xFu], (op >> 5) & 3u, (op >> 7) & 0x1Fu);
    } else {
        off = op & 0xFFFu;
    }

    uint32_t base = g_r[rn];
    uint32_t mod  = up ? (base + off) : (base - off);
    uint32_t addr = pre ? mod : base;

    if (load) {
        uint32_t val = byte ? (uint32_t)bus_rd8(addr) : ldr_u32(addr);
        if (!pre || wb) g_r[rn] = mod;
        if (rd == 15u) {
            g_r[15] = val & ~3u;
            g_branched = 1u;
        } else {
            g_r[rd] = val;
        }
    } else {
        uint32_t val = g_r[rd] + ((rd == 15u) ? 4u : 0u);
        if (!pre || wb) g_r[rn] = mod;
        if (byte) bus_wr8(addr, (uint8_t)val);
        else      bus_wr32(addr, val);
    }
}

static NOINLINE void arm_bdt(uint32_t op) {
    uint32_t pre   = (op >> 24) & 1u;
    uint32_t up    = (op >> 23) & 1u;
    uint32_t wb    = (op >> 21) & 1u;
    uint32_t load  = (op >> 20) & 1u;
    uint32_t rn    = (op >> 16) & 0xFu;
    uint32_t rlist = op & 0xFFFFu;
    uint32_t base  = g_r[rn];

    if (rlist == 0u) {
        // ARM7TDMI empty register list quirk
        uint32_t new_b = up ? (base + 0x40u) : (base - 0x40u);
        uint32_t addr = up ? (pre ? base + 4u : base) : (pre ? new_b : new_b + 4u);
        if (load) {
            g_r[15] = bus_rd32(addr) & ~3u;
            g_branched = 1u;
        } else {
            bus_wr32(addr, g_r[15] + 4u);
        }
        if (wb) g_r[rn] = new_b;
        return;
    }

    uint32_t cnt = 0u;
    for (uint32_t i = 0; i < 16u; ++i) {
        if ((rlist >> i) & 1u) ++cnt;
    }

    uint32_t bytes = cnt << 2;
    uint32_t new_b = up ? (base + bytes) : (base - bytes);
    uint32_t addr  = up ? (pre ? base + 4u : base) : (pre ? new_b : new_b + 4u);
    addr &= ~3u;

    if (load) {
        for (uint32_t i = 0; i < 16u; ++i) {
            if ((rlist >> i) & 1u) {
                uint32_t v = bus_rd32(addr);
                addr += 4u;
                if (i == 15u) {
                    g_r[15] = v & ~3u;
                    g_branched = 1u;
                } else {
                    g_r[i] = v;
                }
            }
        }
        if (wb && !((rlist >> rn) & 1u)) {
            g_r[rn] = new_b;
        }
    } else {
        uint32_t first = 1u;
        for (uint32_t i = 0; i < 16u; ++i) {
            if ((rlist >> i) & 1u) {
                uint32_t v;
                if (i == 15u)              v = g_r[15] + 4u;
                else if (i == rn && wb && !first) v = new_b;
                else                       v = g_r[i];
                bus_wr32(addr, v);
                addr += 4u;
                first = 0u;
            }
        }
        if (wb) g_r[rn] = new_b;
    }
}

static NOINLINE void step_arm(void) {
    uint32_t pc = g_r[15] & ~3u;
    uint32_t op = bus_rd32(pc);
    uint32_t cond = op >> 28;
    if (cond != 0xEu && !check_cond(cond)) {
        g_r[15] = pc + 4u;
        return;
    }

    g_r[15] = pc + 8u;
    g_branched = 0u;

    if ((op & 0x0FFFFFF0u) == 0x012FFF10u) {
        // BX Rm
        uint32_t target = g_r[op & 0xFu];
        if (target & 1u) {
            g_cpsr |= CPSR_T;
            g_r[15] = target & ~1u;
        } else {
            g_cpsr &= ~CPSR_T;
            g_r[15] = target & ~3u;
        }
        g_branched = 1u;
    } else if ((op & 0x0E000000u) == 0x0A000000u) {
        // B / BL
        if (op == 0xEAFFFFFEu) {
            g_idle_hit = 1u;
        }
        if ((op >> 24) & 1u) {
            g_r[14] = pc + 4u;
        }
        int32_t off = (int32_t)(op & 0x00FFFFFFu);
        if (off & 0x00800000) off |= (int32_t)0xFF000000u;
        g_r[15] = (g_r[15] + ((uint32_t)off << 2)) & ~3u;
        g_branched = 1u;
    } else if ((op & 0x0F000000u) == 0x0F000000u) {
        bios_swi((op >> 16) & 0xFFu);
    } else if ((op & 0x0E000000u) == 0x08000000u) {
        arm_bdt(op);
    } else if ((op & 0x0C000000u) == 0x04000000u) {
        arm_sdt(op);
    } else if ((op & 0x0FC000F0u) == 0x00000090u || (op & 0x0F8000F0u) == 0x00800090u) {
        arm_mul(op);
    } else if ((op & 0x0E000090u) == 0x00000090u && ((op >> 5) & 3u) != 0u) {
        arm_half(op);
    } else if ((op & 0x0FBF0FFFu) == 0x010F0000u) {
        // MRS Rd, CPSR
        g_r[(op >> 12) & 0xFu] = g_cpsr;
    } else if ((op & 0x0DB0F000u) == 0x0120F000u) {
        // MSR CPSR_f, Rm/#imm (flags field)
        uint32_t val;
        if ((op >> 25) & 1u) {
            val = ror32(op & 0xFFu, ((op >> 8) & 0xFu) << 1);
        } else {
            val = g_r[op & 0xFu];
        }
        if ((op >> 19) & 1u) {
            g_cpsr = (g_cpsr & 0x0FFFFFFFu) | (val & 0xF0000000u);
        }
    } else if ((op & 0x0C000000u) == 0x00000000u) {
        arm_dp(op);
    }

    if (!g_branched) {
        g_r[15] = pc + 4u;
    }
}

// ============================================================================
// Thumb Instruction Handlers (all 19 ARM7TDMI Thumb formats!)
// ============================================================================
static NOINLINE void thumb_alu(uint16_t op) {
    uint32_t alu = (op >> 6) & 0xFu;
    uint32_t rs  = (op >> 3) & 7u;
    uint32_t rd  = op & 7u;
    uint32_t a   = g_r[rd];
    uint32_t b   = g_r[rs];
    uint32_t res = 0u;

    switch (alu) {
        case 0x0u: res = a & b; set_nz(res); g_r[rd] = res; break;
        case 0x1u: res = a ^ b; set_nz(res); g_r[rd] = res; break;
        case 0x2u: res = shift_reg(a, 0u, b); set_nzc(res, g_sh_carry); g_r[rd] = res; break;
        case 0x3u: res = shift_reg(a, 1u, b); set_nzc(res, g_sh_carry); g_r[rd] = res; break;
        case 0x4u: res = shift_reg(a, 2u, b); set_nzc(res, g_sh_carry); g_r[rd] = res; break;
        case 0x5u: g_r[rd] = alu_add(a, b, (g_cpsr >> 29) & 1u, 1u); break;
        case 0x6u: g_r[rd] = alu_sub(a, b, (g_cpsr >> 29) & 1u, 1u); break;
        case 0x7u: res = shift_reg(a, 3u, b); set_nzc(res, g_sh_carry); g_r[rd] = res; break;
        case 0x8u: set_nz(a & b); break;
        case 0x9u: g_r[rd] = alu_sub(0u, b, 1u, 1u); break;
        case 0xAu: (void)alu_sub(a, b, 1u, 1u); break;
        case 0xBu: (void)alu_add(a, b, 0u, 1u); break;
        case 0xCu: res = a | b; set_nz(res); g_r[rd] = res; break;
        case 0xDu: res = a * b; set_nz(res); g_r[rd] = res; break;
        case 0xEu: res = a & ~b; set_nz(res); g_r[rd] = res; break;
        default:   res = ~b; set_nz(res); g_r[rd] = res; break;
    }
}

static NOINLINE void thumb_hireg_bx(uint16_t op) {
    uint32_t sub = (op >> 8) & 3u;
    uint32_t rd  = (op & 7u) | (((op >> 7) & 1u) << 3);
    uint32_t rs  = ((op >> 3) & 7u) | (((op >> 6) & 1u) << 3);
    uint32_t b   = g_r[rs];

    if (sub == 0u) { // ADD Rd, Rs (no flags)
        uint32_t res = g_r[rd] + b;
        if (rd == 15u) {
            g_r[15] = res & ~1u;
            g_branched = 1u;
        } else {
            g_r[rd] = res;
        }
    } else if (sub == 1u) { // CMP Rd, Rs
        (void)alu_sub(g_r[rd], b, 1u, 1u);
    } else if (sub == 2u) { // MOV Rd, Rs (no flags)
        if (rd == 15u) {
            g_r[15] = b & ~1u;
            g_branched = 1u;
        } else {
            g_r[rd] = b;
        }
    } else { // BX Rs
        if (rs == 15u) b &= ~3u;
        if (b & 1u) {
            g_cpsr |= CPSR_T;
            g_r[15] = b & ~1u;
        } else {
            g_cpsr &= ~CPSR_T;
            g_r[15] = b & ~3u;
        }
        g_branched = 1u;
    }
}

static NOINLINE void thumb_ldst_reg(uint16_t op) {
    uint32_t rd   = op & 7u;
    uint32_t rb   = (op >> 3) & 7u;
    uint32_t ro   = (op >> 6) & 7u;
    uint32_t addr = g_r[rb] + g_r[ro];
    uint32_t sub  = (op >> 9) & 7u;

    switch (sub) {
        case 0u: bus_wr32(addr, g_r[rd]); break;                  // STR
        case 1u: bus_wr16(addr, (uint16_t)g_r[rd]); break;        // STRH
        case 2u: bus_wr8(addr, (uint8_t)g_r[rd]); break;          // STRB
        case 3u: g_r[rd] = (uint32_t)(int32_t)(int8_t)bus_rd8(addr); break; // LDSB
        case 4u: g_r[rd] = ldr_u32(addr); break;                  // LDR
        case 5u: g_r[rd] = ldr_u16(addr); break;                  // LDRH
        case 6u: g_r[rd] = (uint32_t)bus_rd8(addr); break;        // LDRB
        default: g_r[rd] = ldr_s16(addr); break;                  // LDSH
    }
}

static NOINLINE void thumb_push_pop(uint16_t op, uint32_t pc) {
    uint32_t load  = (op >> 11) & 1u;
    uint32_t pclr  = (op >> 8) & 1u;
    uint32_t rlist = op & 0xFFu;

    if (rlist == 0u && pclr == 0u) {
        if (load) {
            g_r[15] = bus_rd32(g_r[13]) & ~1u;
            g_r[13] += 0x40u;
            g_branched = 1u;
        } else {
            g_r[13] -= 0x40u;
            bus_wr32(g_r[13], pc + 6u);
        }
        return;
    }

    uint32_t cnt = pclr;
    for (uint32_t i = 0; i < 8u; ++i) {
        if ((rlist >> i) & 1u) ++cnt;
    }

    if (load) {
        uint32_t addr = g_r[13] & ~3u;
        for (uint32_t i = 0; i < 8u; ++i) {
            if ((rlist >> i) & 1u) {
                g_r[i] = bus_rd32(addr);
                addr += 4u;
            }
        }
        if (pclr) {
            g_r[15] = bus_rd32(addr) & ~1u;
            g_branched = 1u;
        }
        g_r[13] += cnt << 2;
    } else {
        g_r[13] -= cnt << 2;
        uint32_t addr = g_r[13] & ~3u;
        for (uint32_t i = 0; i < 8u; ++i) {
            if ((rlist >> i) & 1u) {
                bus_wr32(addr, g_r[i]);
                addr += 4u;
            }
        }
        if (pclr) {
            bus_wr32(addr, g_r[14]);
        }
    }
}

static NOINLINE void thumb_ldm_stm(uint16_t op, uint32_t pc) {
    uint32_t load  = (op >> 11) & 1u;
    uint32_t rb    = (op >> 8) & 7u;
    uint32_t rlist = op & 0xFFu;

    if (rlist == 0u) {
        if (load) {
            g_r[15] = bus_rd32(g_r[rb]) & ~1u;
            g_r[rb] += 0x40u;
            g_branched = 1u;
        } else {
            bus_wr32(g_r[rb], pc + 6u);
            g_r[rb] += 0x40u;
        }
        return;
    }

    uint32_t cnt = 0u;
    for (uint32_t i = 0; i < 8u; ++i) {
        if ((rlist >> i) & 1u) ++cnt;
    }

    uint32_t old_rb = g_r[rb];
    uint32_t new_rb = old_rb + (cnt << 2);
    uint32_t addr   = old_rb & ~3u;

    if (load) {
        for (uint32_t i = 0; i < 8u; ++i) {
            if ((rlist >> i) & 1u) {
                g_r[i] = bus_rd32(addr);
                addr += 4u;
            }
        }
        if (!((rlist >> rb) & 1u)) {
            g_r[rb] = new_rb;
        }
    } else {
        uint32_t first = 1u;
        for (uint32_t i = 0; i < 8u; ++i) {
            if ((rlist >> i) & 1u) {
                uint32_t v = (i == rb && !first) ? new_rb : g_r[i];
                bus_wr32(addr, v);
                addr += 4u;
                first = 0u;
            }
        }
        g_r[rb] = new_rb;
    }
}

static NOINLINE void thumb_hi(uint16_t op, uint32_t pc) {
    uint32_t hi4 = op >> 12;
    if (hi4 == 0x8u) {
        // Load/Store halfword imm5*2
        uint32_t off = ((op >> 6) & 0x1Fu) << 1;
        uint32_t addr = g_r[(op >> 3) & 7u] + off;
        uint32_t rd = op & 7u;
        if ((op >> 11) & 1u) g_r[rd] = ldr_u16(addr);
        else                 bus_wr16(addr, (uint16_t)g_r[rd]);
    } else if (hi4 == 0x9u) {
        // SP-relative Load/Store
        uint32_t addr = g_r[13] + ((op & 0xFFu) << 2);
        uint32_t rd = (op >> 8) & 7u;
        if ((op >> 11) & 1u) g_r[rd] = ldr_u32(addr);
        else                 bus_wr32(addr, g_r[rd]);
    } else if (hi4 == 0xAu) {
        // Load address (PC or SP)
        uint32_t rd = (op >> 8) & 7u;
        uint32_t off = (op & 0xFFu) << 2;
        g_r[rd] = (((op >> 11) & 1u) ? g_r[13] : (g_r[15] & ~3u)) + off;
    } else if (hi4 == 0xBu) {
        if ((op >> 8) == 0xB0u) {
            uint32_t off = (op & 0x7Fu) << 2;
            if (op & 0x80u) g_r[13] -= off;
            else            g_r[13] += off;
        } else if ((op & 0xF600u) == 0xB400u) {
            thumb_push_pop(op, pc);
        }
    } else if (hi4 == 0xCu) {
        thumb_ldm_stm(op, pc);
    } else if (hi4 == 0xDu) {
        uint32_t cond = (op >> 8) & 0xFu;
        if (cond == 0xFu) {
            bios_swi(op & 0xFFu);
        } else if (cond < 0xEu && check_cond(cond)) {
            int32_t off = (int32_t)(int8_t)(op & 0xFFu);
            g_r[15] = (g_r[15] + ((uint32_t)off << 1)) & ~1u;
            g_branched = 1u;
        }
    } else if ((op >> 11) == 0x1Cu) {
        // Unconditional B
        if (op == 0xE7FEu) g_idle_hit = 1u;
        int32_t off = (int32_t)(op & 0x7FFu);
        if (off & 0x400) off |= (int32_t)0xFFFFF800u;
        g_r[15] = (g_r[15] + ((uint32_t)off << 1)) & ~1u;
        g_branched = 1u;
    } else if ((op >> 11) == 0x1Eu) {
        // BL prefix
        int32_t off = (int32_t)(op & 0x7FFu);
        if (off & 0x400) off |= (int32_t)0xFFFFF800u;
        g_r[14] = g_r[15] + ((uint32_t)off << 12);
    } else if ((op >> 11) == 0x1Fu) {
        // BL suffix
        uint32_t target = (g_r[14] + ((op & 0x7FFu) << 1)) & ~1u;
        g_r[14] = (pc + 2u) | 1u;
        g_r[15] = target;
        g_branched = 1u;
    }
}

static NOINLINE void step_thumb(void) {
    uint32_t pc = g_r[15] & ~1u;
    uint16_t op = bus_rd16(pc);
    g_r[15] = pc + 4u;
    g_branched = 0u;

    uint32_t hi4 = op >> 12;
    if (hi4 >= 8u) {
        thumb_hi(op, pc);
    } else if (hi4 < 2u) {
        uint32_t sub = (op >> 11) & 3u;
        uint32_t rd  = op & 7u;
        uint32_t rs  = (op >> 3) & 7u;
        if (sub < 3u) {
            uint32_t res = shift_imm(g_r[rs], sub, (op >> 6) & 0x1Fu);
            set_nzc(res, g_sh_carry);
            g_r[rd] = res;
        } else {
            uint32_t op2 = ((op >> 10) & 1u) ? ((op >> 6) & 7u) : g_r[(op >> 6) & 7u];
            if ((op >> 9) & 1u) g_r[rd] = alu_sub(g_r[rs], op2, 1u, 1u);
            else                g_r[rd] = alu_add(g_r[rs], op2, 0u, 1u);
        }
    } else if (hi4 < 4u) {
        uint32_t sub = (op >> 11) & 3u;
        uint32_t rd  = (op >> 8) & 7u;
        uint32_t imm = op & 0xFFu;
        if (sub == 0u)      { g_r[rd] = imm; set_nz(imm); }
        else if (sub == 1u) { (void)alu_sub(g_r[rd], imm, 1u, 1u); }
        else if (sub == 2u) { g_r[rd] = alu_add(g_r[rd], imm, 0u, 1u); }
        else                { g_r[rd] = alu_sub(g_r[rd], imm, 1u, 1u); }
    } else if (hi4 == 4u) {
        uint32_t sub = (op >> 10) & 3u;
        if (sub == 0u)      thumb_alu(op);
        else if (sub == 1u) thumb_hireg_bx(op);
        else {
            uint32_t rd = (op >> 8) & 7u;
            uint32_t addr = (g_r[15] & ~3u) + ((op & 0xFFu) << 2);
            g_r[rd] = bus_rd32(addr);
        }
    } else if (hi4 == 5u) {
        thumb_ldst_reg(op);
    } else {
        // Load/Store with immediate offset (hi4 == 6 or 7)
        uint32_t rd  = op & 7u;
        uint32_t rb  = (op >> 3) & 7u;
        uint32_t imm = (op >> 6) & 0x1Fu;
        uint32_t load = (op >> 11) & 1u;
        if (hi4 == 6u) {
            uint32_t addr = g_r[rb] + (imm << 2);
            if (load) g_r[rd] = ldr_u32(addr);
            else      bus_wr32(addr, g_r[rd]);
        } else {
            uint32_t addr = g_r[rb] + imm;
            if (load) g_r[rd] = (uint32_t)bus_rd8(addr);
            else      bus_wr8(addr, (uint8_t)g_r[rd]);
        }
    }

    if (!g_branched) {
        g_r[15] = pc + 2u;
    }
}

// ============================================================================
// GBA PPU Renderer: Mode 4 (240x160 8bpp) & Mode 3 (240x160 15bpp) -> 128x142 RGB565
// ============================================================================
static inline uint16_t bgr555_to_rgb565(uint16_t c) {
    uint32_t r = (uint32_t)(c & 0x1Fu);
    uint32_t g = (uint32_t)((c >> 5) & 0x1Fu);
    uint32_t b = (uint32_t)((c >> 10) & 0x1Fu);
    uint32_t g6 = (g << 1) | (g >> 4);
    return (uint16_t)((r << 11) | (g6 << 5) | b);
}

static inline uint16_t avg_rgb565(uint16_t a, uint16_t b) {
    return (uint16_t)((a & b) + (((a ^ b) & 0xF7DEu) >> 1));
}

static NOINLINE uint16_t ppu_sample_m4(uint32_t vbase, uint32_t row_off, uint32_t gx) {
    uint32_t off = vbase + row_off + gx;
    if (off >= VRAM_SIZE) return 0u;
    uint8_t idx = *(const uint8_t *)(uintptr_t)(VRAM_BASE + off);
    return bgr555_to_rgb565(g_pal[idx]);
}

static NOINLINE uint16_t ppu_sample_m3(uint32_t row_off, uint32_t gx) {
    uint32_t off = (row_off + gx) << 1;
    if (off + 1u >= VRAM_SIZE) return 0u;
    uint16_t raw = *(const uint16_t *)(uintptr_t)(VRAM_BASE + off);
    return bgr555_to_rgb565(raw);
}

static NOINLINE void ppu_render(void) {
    uint16_t *fb = (uint16_t *)(uintptr_t)FB_BASE;
    uint32_t dispcnt = (uint32_t)g_io[0];
    uint32_t mode = dispcnt & 7u;
    uint32_t vbase = (dispcnt & 0x10u) ? 0xA000u : 0x0000u;

    if (dispcnt & 0x80u) {
        // Forced blank -> white
        for (uint32_t i = 0; i < FB_W * FB_H; ++i) fb[i] = 0xFFFFu;
    } else if (mode == 4u) {
        for (uint32_t y = 0; y < FB_H; ++y) {
            uint32_t gy = (y * 160u) / FB_H;
            uint32_t row_off = gy * 240u;
            uint32_t dst_row = y * FB_W;
            for (uint32_t x = 0; x < FB_W; ++x) {
                uint32_t gx0 = (x * 240u) >> 7;
                uint32_t gx1 = ((x + 1u) * 240u) >> 7;
                uint16_t c0 = ppu_sample_m4(vbase, row_off, gx0);
                if (gx1 > gx0 + 1u) {
                    uint16_t c1 = ppu_sample_m4(vbase, row_off, gx0 + 1u);
                    c0 = avg_rgb565(c0, c1);
                }
                fb[dst_row + x] = c0;
            }
        }
    } else if (mode == 3u) {
        for (uint32_t y = 0; y < FB_H; ++y) {
            uint32_t gy = (y * 160u) / FB_H;
            uint32_t row_off = gy * 240u;
            uint32_t dst_row = y * FB_W;
            for (uint32_t x = 0; x < FB_W; ++x) {
                uint32_t gx0 = (x * 240u) >> 7;
                uint32_t gx1 = ((x + 1u) * 240u) >> 7;
                uint16_t c0 = ppu_sample_m3(row_off, gx0);
                if (gx1 > gx0 + 1u) {
                    uint16_t c1 = ppu_sample_m3(row_off, gx0 + 1u);
                    c0 = avg_rgb565(c0, c1);
                }
                fb[dst_row + x] = c0;
            }
        }
    } else {
        uint16_t bg = bgr555_to_rgb565(g_pal[0]);
        for (uint32_t i = 0; i < FB_W * FB_H; ++i) fb[i] = bg;
    }

    g_frames += 1u;
    g_vram_dirty = 0u;
}

static NOINLINE void ppu_tick(void) {
    g_line_cyc += 1u;
    if (g_line_cyc >= INSNS_PER_LINE) {
        g_line_cyc = 0u;
        g_vcount += 1u;
        if (g_vcount == VISIBLE_LINES) {
            g_vblank_seen += 1u;
            ppu_render();
        } else if (g_vcount >= TOTAL_LINES) {
            g_vcount = 0u;
        }
    }
}

static NOINLINE void cpu_step(void) {
    if (g_cpsr & CPSR_T) step_thumb();
    else                 step_arm();
    g_insns += 1u;
    ppu_tick();
}

// ============================================================================
// Castagnoli CRC-32C (0x82F63B78) over 36,352-byte RGB565 Framebuffer
// ============================================================================
static NOINLINE uint32_t crc32c_fb(void) {
    const uint8_t *buf = (const uint8_t *)(uintptr_t)FB_BASE;
    uint32_t c = 0xFFFFFFFFu;
    for (uint32_t i = 0; i < FB_BYTES; ++i) {
        c ^= (uint32_t)buf[i];
        for (uint32_t b = 0; b < 8u; ++b) {
            c = (c & 1u) ? ((c >> 1) ^ 0x82F63B78u) : (c >> 1);
        }
    }
    return ~c;
}

static NOINLINE void write_telemetry(void) {
    volatile uint32_t *t = (volatile uint32_t *)(uintptr_t)TELEM_BASE;
    t[0] = g_insns;
    t[1] = g_r[15];
    t[2] = g_r[7];
    t[3] = g_frames;
}

// ============================================================================
// Exported W3C WebAssembly API
// ============================================================================
int32_t gba_init(int32_t rom_len) {
    if (rom_len < 0) rom_len = 0;
    if ((uint32_t)rom_len > ROM_MAX_SIZE) rom_len = (int32_t)ROM_MAX_SIZE;

    mem_zero_u32(IWRAM_BASE, IWRAM_SIZE >> 2);
    mem_zero_u32(EWRAM_BASE, EWRAM_SIZE >> 2);
    mem_zero_u32(VRAM_BASE,  VRAM_SIZE  >> 2);
    mem_zero_u32(FB_BASE,    FB_BYTES   >> 2);

    for (uint32_t i = 0; i < 16u; ++i)  g_r[i] = 0u;
    for (uint32_t i = 0; i < 512u; ++i) g_pal[i] = 0u;
    for (uint32_t i = 0; i < 512u; ++i) g_io[i] = 0u;

    g_r[13] = 0x03007F00u; // Post-BIOS GBA USR/SYS stack pointer in IWRAM
    g_r[15] = 0x08000000u; // ROM entry point
    g_cpsr  = 0x0000001Fu; // System mode, ARM state
    g_io[0x130u >> 1] = 0x03FFu;

    g_rom_len     = (uint32_t)rom_len;
    g_insns       = 0u;
    g_frames      = 0u;
    g_vcount      = 0u;
    g_line_cyc    = 0u;
    g_vblank_seen = 0u;
    g_idle_hit    = 0u;
    g_vram_dirty  = 1u;
    g_branched    = 0u;
    g_sh_carry    = 0u;

    write_telemetry();
    return 0;
}

int32_t gba_step_frame(int32_t insns_per_frame) {
    uint32_t limit = (insns_per_frame > 0)
                   ? (uint32_t)insns_per_frame
                   : (TOTAL_LINES * INSNS_PER_LINE);
    for (uint32_t i = 0; i < limit; ++i) {
        cpu_step();
    }
    if (g_vram_dirty || g_frames == 0u) {
        ppu_render();
    }
    write_telemetry();
    return (int32_t)g_frames;
}

int64_t gba_run_test(int32_t rom_len, int32_t max_insns) {
    gba_init(rom_len);
    uint32_t limit = (max_insns > 0) ? (uint32_t)max_insns : 0u;
    for (uint32_t i = 0; i < limit; ++i) {
        cpu_step();
        if (g_idle_hit && g_frames >= 1u) {
            break;
        }
    }
    if (g_vram_dirty || g_frames == 0u) {
        ppu_render();
    }
    uint32_t crc = crc32c_fb();
    write_telemetry();
    return (int64_t)(((uint64_t)g_r[7] << 32) | (uint64_t)crc);
}
