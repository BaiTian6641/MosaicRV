// SPDX-License-Identifier: Apache-2.0
// MosaicRV Wave 16A-2: Real Compiled RV64GC+B Bare-Metal Software WebAssembly
// Bytecode Interpreter Baseline (`wasm_sw_interp_rv64gc.elf`).
//
// Executes the EXACT 5 W3C `.wasm` benchmarks from `tools/chimera/wasm_benchmarks.py`
// (`wasm_coremark_kernel`, `wasm_dhrystone_kernel`, `wasm_fp_polybench`,
// `wasm_simd128_matmul`, `wasm_threads_sandbox`) directly on real `W4-Chimera-MPU`
// hardware (and Spike golden) with real LEB128 decoding, 64 KiB wrap-safe linear-memory
// bounds checks, structured control-flow stack, IEEE-754 FP64, v128 SIMD, and atomics.

#include "bench_mmap.h"
#include "wasm_sw_payloads.h"

#include <stddef.h>
#include <stdint.h>

int ee_printf(const char *fmt, ...);

#define BENCH_STAMP_WASM_SW 0x5741534d53573031ULL  // "WASMSW01"
#define LINMEM_BYTES        65536u
#define VAL_STACK_MAX       64
#define CTRL_STACK_MAX      32
#define CALL_STACK_MAX      16

typedef union {
  uint64_t u64;
  int64_t  i64;
  uint32_t u32;
  int32_t  i32;
  double   f64;
  uint32_t v32[4];
} wasm_val_t;

typedef struct {
  uint8_t  kind;     // 0=func, 1=block, 2=loop, 3=if
  uint16_t start_pc; // loop restart PC
  uint16_t end_pc;   // block/if end PC
} ctrl_frame_t;

typedef struct {
  uint8_t  func_idx;
  uint16_t ret_pc;
  uint8_t  ctrl_base;
  wasm_val_t locals[16];
} call_frame_t;

static uint8_t g_linmem[LINMEM_BYTES] __attribute__((aligned(16)));

static inline uint32_t read_uleb32(const uint8_t *code, uint16_t *pc) {
  uint32_t res = 0;
  uint32_t shift = 0;
  for (;;) {
    uint8_t b = code[(*pc)++];
    res |= (uint32_t)(b & 0x7fu) << shift;
    if ((b & 0x80u) == 0u) return res;
    shift += 7u;
  }
}

static inline int32_t read_sleb32(const uint8_t *code, uint16_t *pc) {
  uint32_t res = 0;
  uint32_t shift = 0;
  uint8_t b;
  do {
    b = code[(*pc)++];
    res |= (uint32_t)(b & 0x7fu) << shift;
    shift += 7u;
  } while (b & 0x80u);
  if (shift < 32u && (b & 0x40u)) {
    res |= (~0u << shift);
  }
  return (int32_t)res;
}

static inline double f64_from_bits(uint64_t u) {
  double d;
  __builtin_memcpy(&d, &u, 8);
  return d;
}

static inline uint64_t f64_to_bits(double d) {
  uint64_t u;
  __builtin_memcpy(&u, &d, 8);
  return u;
}

static inline double wasm_f64_nearest(double a) {
  if (a != a || a == 0.0) return a;
  const double two52 = 4503599627370496.0;  // 2^52
  if (a >= two52 || a <= -two52) return a;
  double res;
  if (a > 0.0) {
    res = (a + two52) - two52;
  } else {
    res = (a - two52) + two52;
    if (res == 0.0) res = -0.0;
  }
  return res;
}

static inline double wasm_f64_min(double a, double b) {
  if (a != a || b != b) return a + b;
  if (a == 0.0 && b == 0.0) {
    return ((f64_to_bits(a) | f64_to_bits(b)) >> 63) ? -0.0 : 0.0;
  }
  return (a < b) ? a : b;
}

static inline double wasm_f64_max(double a, double b) {
  if (a != a || b != b) return a + b;
  if (a == 0.0 && b == 0.0) {
    return ((f64_to_bits(a) & f64_to_bits(b)) >> 63) ? -0.0 : 0.0;
  }
  return (a > b) ? a : b;
}

__attribute__((noinline))
static uint64_t run_wasm_sw_case(const wasm_sw_case_t *c, uint32_t *out_ops, int *out_trap) {
  wasm_val_t vstack[VAL_STACK_MAX];
  ctrl_frame_t cstack[CTRL_STACK_MAX];
  call_frame_t calls[CALL_STACK_MAX];
  int sp = 0;
  int csp = 0;
  int call_sp = 0;

  // Initialize function 0 frame
  uint8_t cur_fn = 0;
  const wasm_sw_func_t *fn = &c->funcs[0];
  uint16_t pc = 0;
  wasm_val_t locals[16];
  for (int i = 0; i < 16; ++i) { locals[i].v32[0] = 0; locals[i].v32[1] = 0; locals[i].v32[2] = 0; locals[i].v32[3] = 0; }
  locals[0].u64 = c->arg0;

  cstack[csp].kind = 0;
  cstack[csp].start_pc = 0;
  cstack[csp].end_pc = (uint16_t)(fn->code_len - 1u);
  ++csp;

  uint32_t ops = 0;
  *out_trap = 0;

  while (pc < fn->code_len) {
    const uint16_t op_pc = pc;
    const uint8_t op = fn->code[pc++];
    ++ops;

    switch (op) {
      case 0x03: {  // loop
        ++pc;  // blocktype
        cstack[csp].kind = 2;
        cstack[csp].start_pc = pc;
        cstack[csp].end_pc = fn->end_of[op_pc];
        ++csp;
        break;
      }
      case 0x04: {  // if
        ++pc;  // blocktype
        uint32_t cond = vstack[--sp].u32;
        uint16_t end_pc = fn->end_of[op_pc];
        uint16_t else_pc = fn->else_of[op_pc];
        if (cond != 0u) {
          cstack[csp].kind = 3;
          cstack[csp].start_pc = pc;
          cstack[csp].end_pc = end_pc;
          ++csp;
        } else if (else_pc != 0u) {
          cstack[csp].kind = 3;
          cstack[csp].start_pc = (uint16_t)(else_pc + 1u);
          cstack[csp].end_pc = end_pc;
          ++csp;
          pc = (uint16_t)(else_pc + 1u);
        } else {
          pc = (uint16_t)(end_pc + 1u);
        }
        break;
      }
      case 0x05: {  // else (reached from end of true-branch -> jump to end)
        uint16_t end_pc = cstack[csp - 1].end_pc;
        --csp;
        pc = (uint16_t)(end_pc + 1u);
        break;
      }
      case 0x0B: {  // end
        --csp;
        if (csp == 0 || (call_sp > 0 && csp == calls[call_sp - 1].ctrl_base)) {
          if (call_sp == 0) {
            *out_ops = ops;
            return (sp > 0) ? vstack[sp - 1].u64 : 0ULL;
          }
          --call_sp;
          cur_fn = calls[call_sp].func_idx;
          fn = &c->funcs[cur_fn];
          pc = calls[call_sp].ret_pc;
          for (int i = 0; i < 16; ++i) locals[i] = calls[call_sp].locals[i];
        }
        break;
      }
      case 0x0D: {  // br_if depth
        uint32_t depth = read_uleb32(fn->code, &pc);
        uint32_t cond = vstack[--sp].u32;
        if (cond != 0u) {
          int target_idx = csp - 1 - (int)depth;
          ctrl_frame_t tf = cstack[target_idx];
          if (tf.kind == 2) {  // loop -> restart
            csp = target_idx + 1;
            pc = tf.start_pc;
          } else {
            csp = target_idx;
            pc = (uint16_t)(tf.end_pc + 1u);
          }
        }
        break;
      }
      case 0x10: {  // call func_idx
        uint32_t callee_idx = read_uleb32(fn->code, &pc);
        const wasm_sw_func_t *cf = &c->funcs[callee_idx];
        calls[call_sp].func_idx = cur_fn;
        calls[call_sp].ret_pc = pc;
        calls[call_sp].ctrl_base = (uint8_t)csp;
        for (int i = 0; i < 16; ++i) calls[call_sp].locals[i] = locals[i];
        ++call_sp;
        for (int i = (int)cf->n_params - 1; i >= 0; --i) {
          locals[i] = vstack[--sp];
        }
        for (int i = (int)cf->n_params; i < 16; ++i) {
          locals[i].v32[0] = 0; locals[i].v32[1] = 0; locals[i].v32[2] = 0; locals[i].v32[3] = 0;
        }
        cur_fn = (uint8_t)callee_idx;
        fn = cf;
        pc = 0;
        cstack[csp].kind = 0;
        cstack[csp].start_pc = 0;
        cstack[csp].end_pc = (uint16_t)(fn->code_len - 1u);
        ++csp;
        break;
      }
      case 0x1B: {  // select
        uint32_t cond = vstack[--sp].u32;
        wasm_val_t v2 = vstack[--sp];
        wasm_val_t v1 = vstack[--sp];
        vstack[sp++] = (cond != 0u) ? v1 : v2;
        break;
      }
      case 0x20: {  // local.get
        uint32_t idx = read_uleb32(fn->code, &pc);
        vstack[sp++] = locals[idx];
        break;
      }
      case 0x21: {  // local.set
        uint32_t idx = read_uleb32(fn->code, &pc);
        locals[idx] = vstack[--sp];
        break;
      }
      case 0x22: {  // local.tee
        uint32_t idx = read_uleb32(fn->code, &pc);
        locals[idx] = vstack[sp - 1];
        break;
      }
      case 0x28: {  // i32.load
        (void)read_uleb32(fn->code, &pc);
        uint32_t off = read_uleb32(fn->code, &pc);
        uint64_t ea = (uint64_t)vstack[--sp].u32 + (uint64_t)off;
        if (ea + 4ULL > LINMEM_BYTES) { *out_trap = 1; *out_ops = ops; return 0; }
        uint32_t v;
        __builtin_memcpy(&v, &g_linmem[ea], 4);
        vstack[sp++].u64 = (uint64_t)v;
        break;
      }
      case 0x2B: {  // f64.load
        (void)read_uleb32(fn->code, &pc);
        uint32_t off = read_uleb32(fn->code, &pc);
        uint64_t ea = (uint64_t)vstack[--sp].u32 + (uint64_t)off;
        if (ea + 8ULL > LINMEM_BYTES) { *out_trap = 1; *out_ops = ops; return 0; }
        uint64_t v;
        __builtin_memcpy(&v, &g_linmem[ea], 8);
        vstack[sp++].u64 = v;
        break;
      }
      case 0x36: {  // i32.store
        (void)read_uleb32(fn->code, &pc);
        uint32_t off = read_uleb32(fn->code, &pc);
        uint32_t val = vstack[--sp].u32;
        uint64_t ea = (uint64_t)vstack[--sp].u32 + (uint64_t)off;
        if (ea + 4ULL > LINMEM_BYTES) { *out_trap = 1; *out_ops = ops; return 0; }
        __builtin_memcpy(&g_linmem[ea], &val, 4);
        break;
      }
      case 0x39: {  // f64.store
        (void)read_uleb32(fn->code, &pc);
        uint32_t off = read_uleb32(fn->code, &pc);
        uint64_t val = vstack[--sp].u64;
        uint64_t ea = (uint64_t)vstack[--sp].u32 + (uint64_t)off;
        if (ea + 8ULL > LINMEM_BYTES) { *out_trap = 1; *out_ops = ops; return 0; }
        __builtin_memcpy(&g_linmem[ea], &val, 8);
        break;
      }
      case 0x41: {  // i32.const
        int32_t imm = read_sleb32(fn->code, &pc);
        vstack[sp++].u64 = (uint64_t)(uint32_t)imm;
        break;
      }
      case 0x44: {  // f64.const
        uint64_t bits;
        __builtin_memcpy(&bits, &fn->code[pc], 8);
        pc = (uint16_t)(pc + 8u);
        vstack[sp++].u64 = bits;
        break;
      }
      case 0x48: {  // i32.lt_s
        int32_t b = vstack[--sp].i32;
        int32_t a = vstack[--sp].i32;
        vstack[sp++].u64 = (a < b) ? 1ULL : 0ULL;
        break;
      }
      case 0x67: {  // i32.clz
        uint32_t a = vstack[sp - 1].u32;
        vstack[sp - 1].u64 = (a == 0u) ? 32ULL : (uint64_t)__builtin_clz(a);
        break;
      }
      case 0x6A: {  // i32.add
        uint32_t b = vstack[--sp].u32;
        uint32_t a = vstack[--sp].u32;
        vstack[sp++].u64 = (uint64_t)(uint32_t)(a + b);
        break;
      }
      case 0x6C: {  // i32.mul
        uint32_t b = vstack[--sp].u32;
        uint32_t a = vstack[--sp].u32;
        vstack[sp++].u64 = (uint64_t)(uint32_t)(a * b);
        break;
      }
      case 0x71: {  // i32.and
        uint32_t b = vstack[--sp].u32;
        uint32_t a = vstack[--sp].u32;
        vstack[sp++].u64 = (uint64_t)(a & b);
        break;
      }
      case 0x73: {  // i32.xor
        uint32_t b = vstack[--sp].u32;
        uint32_t a = vstack[--sp].u32;
        vstack[sp++].u64 = (uint64_t)(a ^ b);
        break;
      }
      case 0x74: {  // i32.shl
        uint32_t b = vstack[--sp].u32 & 31u;
        uint32_t a = vstack[--sp].u32;
        vstack[sp++].u64 = (uint64_t)(uint32_t)(a << b);
        break;
      }
      case 0x76: {  // i32.shr_u
        uint32_t b = vstack[--sp].u32 & 31u;
        uint32_t a = vstack[--sp].u32;
        vstack[sp++].u64 = (uint64_t)(a >> b);
        break;
      }
      case 0x77: {  // i32.rotl
        uint32_t b = vstack[--sp].u32 & 31u;
        uint32_t a = vstack[--sp].u32;
        uint32_t r = (b == 0u) ? a : ((a << b) | (a >> (32u - b)));
        vstack[sp++].u64 = (uint64_t)r;
        break;
      }
      case 0x9E: {  // f64.nearest
        double a = f64_from_bits(vstack[sp - 1].u64);
        vstack[sp - 1].u64 = f64_to_bits(wasm_f64_nearest(a));
        break;
      }
      case 0xA0: {  // f64.add
        double b = f64_from_bits(vstack[--sp].u64);
        double a = f64_from_bits(vstack[--sp].u64);
        vstack[sp++].u64 = f64_to_bits(a + b);
        break;
      }
      case 0xA1: {  // f64.sub
        double b = f64_from_bits(vstack[--sp].u64);
        double a = f64_from_bits(vstack[--sp].u64);
        vstack[sp++].u64 = f64_to_bits(a - b);
        break;
      }
      case 0xA2: {  // f64.mul
        double b = f64_from_bits(vstack[--sp].u64);
        double a = f64_from_bits(vstack[--sp].u64);
        vstack[sp++].u64 = f64_to_bits(a * b);
        break;
      }
      case 0xA4: {  // f64.min
        double b = f64_from_bits(vstack[--sp].u64);
        double a = f64_from_bits(vstack[--sp].u64);
        vstack[sp++].u64 = f64_to_bits(wasm_f64_min(a, b));
        break;
      }
      case 0xA5: {  // f64.max
        double b = f64_from_bits(vstack[--sp].u64);
        double a = f64_from_bits(vstack[--sp].u64);
        vstack[sp++].u64 = f64_to_bits(wasm_f64_max(a, b));
        break;
      }
      case 0xFD: {  // Wasm SIMD128 (scalar SW emulation inside RV64GC interpreter)
        uint32_t sub = read_uleb32(fn->code, &pc);
        if (sub == 0x00u) {  // v128.load
          (void)read_uleb32(fn->code, &pc);
          uint32_t off = read_uleb32(fn->code, &pc);
          uint64_t ea = (uint64_t)vstack[--sp].u32 + (uint64_t)off;
          if (ea + 16ULL > LINMEM_BYTES) { *out_trap = 1; *out_ops = ops; return 0; }
          __builtin_memcpy(&vstack[sp].v32[0], &g_linmem[ea], 16);
          ++sp;
        } else if (sub == 0x0Bu) {  // v128.store
          (void)read_uleb32(fn->code, &pc);
          uint32_t off = read_uleb32(fn->code, &pc);
          wasm_val_t v = vstack[--sp];
          uint64_t ea = (uint64_t)vstack[--sp].u32 + (uint64_t)off;
          if (ea + 16ULL > LINMEM_BYTES) { *out_trap = 1; *out_ops = ops; return 0; }
          __builtin_memcpy(&g_linmem[ea], &v.v32[0], 16);
        } else if (sub == 0x11u) {  // i32x4.splat
          uint32_t s = vstack[sp - 1].u32;
          vstack[sp - 1].v32[0] = s;
          vstack[sp - 1].v32[1] = s;
          vstack[sp - 1].v32[2] = s;
          vstack[sp - 1].v32[3] = s;
        } else if (sub == 0xAEu) {  // i32x4.add
          wasm_val_t b = vstack[--sp];
          wasm_val_t a = vstack[--sp];
          for (int l = 0; l < 4; ++l) vstack[sp].v32[l] = a.v32[l] + b.v32[l];
          ++sp;
        } else if (sub == 0xB5u) {  // i32x4.mul
          wasm_val_t b = vstack[--sp];
          wasm_val_t a = vstack[--sp];
          for (int l = 0; l < 4; ++l) vstack[sp].v32[l] = a.v32[l] * b.v32[l];
          ++sp;
        } else {
          *out_trap = 2; *out_ops = ops; return 0;
        }
        break;
      }
      case 0xFE: {  // Wasm Threads Atomics (with RV64A seq_cst fence/AMO)
        uint32_t sub = read_uleb32(fn->code, &pc);
        (void)read_uleb32(fn->code, &pc);
        uint32_t off = read_uleb32(fn->code, &pc);
        if (sub == 0x10u) {  // i32.atomic.load
          uint64_t ea = (uint64_t)vstack[--sp].u32 + (uint64_t)off;
          if (ea + 4ULL > LINMEM_BYTES || (ea & 3ULL)) { *out_trap = 1; *out_ops = ops; return 0; }
          uint32_t v = __atomic_load_n((volatile uint32_t *)&g_linmem[ea], __ATOMIC_SEQ_CST);
          vstack[sp++].u64 = (uint64_t)v;
        } else if (sub == 0x17u) {  // i32.atomic.store
          uint32_t val = vstack[--sp].u32;
          uint64_t ea = (uint64_t)vstack[--sp].u32 + (uint64_t)off;
          if (ea + 4ULL > LINMEM_BYTES || (ea & 3ULL)) { *out_trap = 1; *out_ops = ops; return 0; }
          __atomic_store_n((volatile uint32_t *)&g_linmem[ea], val, __ATOMIC_SEQ_CST);
        } else if (sub == 0x1Eu) {  // i32.atomic.rmw.add
          uint32_t val = vstack[--sp].u32;
          uint64_t ea = (uint64_t)vstack[--sp].u32 + (uint64_t)off;
          if (ea + 4ULL > LINMEM_BYTES || (ea & 3ULL)) { *out_trap = 1; *out_ops = ops; return 0; }
          uint32_t oldv = __atomic_fetch_add((volatile uint32_t *)&g_linmem[ea], val, __ATOMIC_SEQ_CST);
          vstack[sp++].u64 = (uint64_t)oldv;
        } else if (sub == 0x48u) {  // i32.atomic.rmw.cmpxchg
          uint32_t repl = vstack[--sp].u32;
          uint32_t exp = vstack[--sp].u32;
          uint64_t ea = (uint64_t)vstack[--sp].u32 + (uint64_t)off;
          if (ea + 4ULL > LINMEM_BYTES || (ea & 3ULL)) { *out_trap = 1; *out_ops = ops; return 0; }
          uint32_t cur = exp;
          __atomic_compare_exchange_n(
              (volatile uint32_t *)&g_linmem[ea], &cur, repl, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
          vstack[sp++].u64 = (uint64_t)cur;
        } else {
          *out_trap = 3; *out_ops = ops; return 0;
        }
        break;
      }
      default:
        *out_trap = 4;
        *out_ops = ops;
        return 0;
    }
  }
  *out_ops = ops;
  return (sp > 0) ? vstack[sp - 1].u64 : 0ULL;
}

int main(void) {
  uint64_t total_cycles = 0;
  uint64_t total_instret = 0;
  uint32_t pass_mask = 0;
  int passed = 0;
  int failed = 0;
  uint64_t comb = 0xcbf29ce484222325ULL;

  for (int i = 0; i < WASM_SW_NUM_CASES; ++i) {
    const wasm_sw_case_t *c = &kWasmSwCases[i];
    // Reset linear memory prefix & zero tail up to 4 KiB used by benchmarks
    for (uint32_t k = 0; k < 4096u; ++k) {
      g_linmem[k] = (k < c->init_mem_len) ? c->init_mem[k] : 0u;
    }
    __asm__ volatile("" : : "r"(g_linmem) : "memory");

    uint32_t ops = 0;
    int trap = 0;
    uint64_t i0 = bench_read_minstret();
    uint64_t c0 = bench_read_mcycle();
    uint64_t got = run_wasm_sw_case(c, &ops, &trap);
    uint64_t c1 = bench_read_mcycle();
    uint64_t i1 = bench_read_minstret();

    uint64_t dc = c1 - c0;
    uint64_t di = i1 - i0;
    total_cycles += dc;
    total_instret += di;

    int ok = (trap == 0 && got == c->expected_res);
    comb = bench_fnv1a_update(comb, got);
    if (ok) {
      pass_mask |= (1u << (unsigned)i);
      ++passed;
    } else {
      ++failed;
    }
    ee_printf("WASM_SW %-22s got=0x%016llx exp=0x%016llx ops=%u cyc=%llu instret=%llu status=%s\n",
              c->name,
              (unsigned long long)got,
              (unsigned long long)c->expected_res,
              ops,
              (unsigned long long)dc,
              (unsigned long long)di,
              ok ? "PASS" : "FAIL");
  }

  volatile uint64_t *telem_cycles = (volatile uint64_t *)BENCH_TELEM_CYCLES;
  volatile uint64_t *telem_instret = (volatile uint64_t *)BENCH_TELEM_INSTRET;
  volatile uint64_t *telem_iters = (volatile uint64_t *)BENCH_TELEM_ITERS;
  *telem_cycles = total_cycles;
  *telem_instret = total_instret;
  *telem_iters = (uint64_t)WASM_SW_NUM_CASES;

  volatile uint64_t *sig = (volatile uint64_t *)BENCH_SIGNATURE_ADDR;
  sig[0] = 0x5741534d00000000ULL | ((uint64_t)(uint16_t)passed << 16) | (uint64_t)(uint16_t)failed;
  sig[1] = comb;
  sig[2] = ((uint64_t)WASM_SW_NUM_CASES << 32) | (uint64_t)pass_mask;
  sig[3] = (failed == 0) ? BENCH_STAMP_WASM_SW
                         : (0xBAD0574100000000ULL | (uint64_t)(uint32_t)failed);

  ee_printf("WASM_SW_SUMMARY passed=%d/%d total_cyc=%llu total_instret=%llu comb=0x%016llx\n",
            passed, WASM_SW_NUM_CASES,
            (unsigned long long)total_cycles,
            (unsigned long long)total_instret,
            (unsigned long long)comb);
  return failed;
}
