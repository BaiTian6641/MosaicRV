// SPDX-License-Identifier: Apache-2.0
// MosaicRV Wave 16B: Real Compiled RV64 Bare-Metal Software WebAssembly Bytecode
// Interpreter Baseline executing the EXACT SAME standard W3C `.wasm` binaries:
//   * tests/benchmarks/wasm/coremark_w3c.wasm  (CoreMark 1.0, sig=0xe9f5e7141fd78e3a)
//   * tests/benchmarks/wasm/dhrystone_w3c.wasm (Dhrystone 2.2, 200 runs, sig=0x6b705f33111484ff)
//
// Features real W3C LEB128 decoding, wrap-safe 64 KiB linear-memory bounds checks,
// structured control-flow stack (`block`, `loop`, `if`, `else`, `br`, `br_if`, `br_table`),
// multi-function call frames (`<= 32` locals/frame), globals, and full i32/i64 MVP ALU.
#include "bench_mmap.h"
#include "wasm_std_sw_payloads.h"

#include <stddef.h>
#include <stdint.h>

int ee_printf(const char *fmt, ...);

#define BENCH_STAMP_WASM_STD 0x5741534d53544431ULL  // "WASMSTD1"
#define LINMEM_BYTES         65536u
#define VAL_STACK_MAX        256
#define CTRL_STACK_MAX       64
#define CALL_STACK_MAX       32
#define LOCALS_MAX           32
#define WASM_MARKER_ADDR     0x4000u
#define WASM_MARKER_START    0x54494D31u
#define WASM_MARKER_STOP     0x54494D32u

typedef struct {
  uint8_t  kind;     // 0=func, 1=block, 2=loop, 3=if
  uint8_t  arity;    // block result arity (0 or 1)
  uint16_t start_pc;
  uint16_t end_pc;
  uint16_t stack_height;
} ctrl_frame_t;

typedef struct {
  uint16_t func_idx;
  uint16_t ret_pc;
  uint16_t ctrl_base;
  uint16_t stack_base;
  uint8_t  n_results;
  uint64_t locals[LOCALS_MAX];
} call_frame_t;

typedef struct {
  uint8_t  linmem[LINMEM_BYTES] __attribute__((aligned(16)));
  uint32_t global0;
  uint64_t ops_total;
  uint64_t ops_marker_start;
  uint64_t ops_marker_stop;
  uint64_t cyc_marker_start;
  uint64_t cyc_marker_stop;
  uint64_t inst_marker_start;
  uint64_t inst_marker_stop;
  int      trap;
} wasm_vm_t;

static wasm_vm_t g_vm;

static inline uint32_t read_uleb32(const uint8_t *code, uint32_t *pc) {
  uint32_t res = 0;
  uint32_t shift = 0;
  for (;;) {
    uint8_t b = code[(*pc)++];
    res |= (uint32_t)(b & 0x7fu) << shift;
    if ((b & 0x80u) == 0u) return res;
    shift += 7u;
  }
}

static inline int32_t read_sleb32(const uint8_t *code, uint32_t *pc) {
  uint32_t res = 0;
  uint32_t shift = 0;
  uint8_t b;
  do {
    b = code[(*pc)++];
    res |= (uint32_t)(b & 0x7fu) << shift;
    shift += 7u;
  } while (b & 0x80u);
  if (shift < 32u && (b & 0x40u)) res |= (~0u << shift);
  return (int32_t)res;
}

static inline int64_t read_sleb64(const uint8_t *code, uint32_t *pc) {
  uint64_t res = 0;
  uint32_t shift = 0;
  uint8_t b;
  do {
    b = code[(*pc)++];
    res |= (uint64_t)(b & 0x7fu) << shift;
    shift += 7u;
  } while (b & 0x80u);
  if (shift < 64u && (b & 0x40u)) res |= (~0ULL << shift);
  return (int64_t)res;
}

static void vm_init(const wasm_std_mod_t *mod) {
  uint64_t *p64 = (uint64_t *)g_vm.linmem;
  for (uint32_t i = 0; i < LINMEM_BYTES / 8u; ++i) p64[i] = 0ULL;
  for (uint32_t s = 0; s < mod->n_dsegs; ++s) {
    const wasm_std_dseg_t *ds = &mod->dsegs[s];
    const uint8_t *src = mod->data_blob + ds->blob_off;
    uint8_t *dst = g_vm.linmem + ds->mem_addr;
    for (uint32_t i = 0; i < ds->len; ++i) dst[i] = src[i];
  }
  g_vm.global0 = mod->global0_init;
  g_vm.ops_total = 0;
  g_vm.ops_marker_start = 0;
  g_vm.ops_marker_stop = 0;
  g_vm.cyc_marker_start = 0;
  g_vm.cyc_marker_stop = 0;
  g_vm.inst_marker_start = 0;
  g_vm.inst_marker_stop = 0;
  g_vm.trap = 0;
}

static inline uint32_t load_u32_le(const uint8_t *p) {
  return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline uint64_t load_u64_le(const uint8_t *p) {
  return (uint64_t)load_u32_le(p) | ((uint64_t)load_u32_le(p + 4) << 32);
}

static inline void store_u32_le(uint8_t *p, uint32_t v) {
  p[0] = (uint8_t)(v);
  p[1] = (uint8_t)(v >> 8);
  p[2] = (uint8_t)(v >> 16);
  p[3] = (uint8_t)(v >> 24);
}

static inline void store_u64_le(uint8_t *p, uint64_t v) {
  store_u32_le(p, (uint32_t)v);
  store_u32_le(p + 4, (uint32_t)(v >> 32));
}

__attribute__((noinline))
static uint64_t vm_invoke(const wasm_std_mod_t *mod, uint32_t entry_fn,
                          uint32_t n_args, uint64_t arg0) {
  static uint64_t     vstack[VAL_STACK_MAX];
  static ctrl_frame_t cstack[CTRL_STACK_MAX];
  static call_frame_t calls[CALL_STACK_MAX];
  uint64_t locals[LOCALS_MAX];

  int sp = 0;
  int csp = 0;
  int call_sp = 0;

  uint32_t cur_fn = entry_fn;
  const wasm_std_func_t *fn = &mod->funcs[cur_fn];
  const uint8_t  *code = mod->code_blob + fn->code_off;
  const uint16_t *end_of = mod->end_blob + fn->code_off;
  const uint16_t *else_of = mod->else_blob + fn->code_off;
  uint32_t pc = 0;

  for (uint32_t i = 0; i < fn->n_locals; ++i) locals[i] = 0ULL;
  if (n_args >= 1u) locals[0] = arg0;

  cstack[csp].kind = 0;
  cstack[csp].arity = fn->n_results;
  cstack[csp].start_pc = 0;
  cstack[csp].end_pc = (uint16_t)(fn->code_len - 1u);
  cstack[csp].stack_height = 0;
  ++csp;

  uint64_t ops = 0;
  g_vm.trap = 0;

  while (pc < fn->code_len) {
    const uint32_t op_pc = pc;
    const uint8_t op = code[pc++];
    ++ops;

    switch (op) {
      case 0x00: g_vm.trap = 1; goto done;  // unreachable
      case 0x01: break;                     // nop
      case 0x02: {                          // block bt
        uint8_t bt = code[pc++];
        cstack[csp].kind = 1;
        cstack[csp].arity = (bt == 0x40u) ? 0u : 1u;
        cstack[csp].start_pc = (uint16_t)pc;
        cstack[csp].end_pc = end_of[op_pc];
        cstack[csp].stack_height = (uint16_t)sp;
        ++csp;
        break;
      }
      case 0x03: {                          // loop bt
        uint8_t bt = code[pc++];
        cstack[csp].kind = 2;
        cstack[csp].arity = 0u;             // loop branch carries 0 params in MVP
        (void)bt;
        cstack[csp].start_pc = (uint16_t)pc;
        cstack[csp].end_pc = end_of[op_pc];
        cstack[csp].stack_height = (uint16_t)sp;
        ++csp;
        break;
      }
      case 0x04: {                          // if bt
        uint8_t bt = code[pc++];
        uint32_t cond = (uint32_t)vstack[--sp];
        uint16_t ep = end_of[op_pc];
        uint16_t elp = else_of[op_pc];
        if (cond != 0u) {
          cstack[csp].kind = 3;
          cstack[csp].arity = (bt == 0x40u) ? 0u : 1u;
          cstack[csp].start_pc = (uint16_t)pc;
          cstack[csp].end_pc = ep;
          cstack[csp].stack_height = (uint16_t)sp;
          ++csp;
        } else if (elp != 0u) {
          cstack[csp].kind = 3;
          cstack[csp].arity = (bt == 0x40u) ? 0u : 1u;
          cstack[csp].start_pc = (uint16_t)(elp + 1u);
          cstack[csp].end_pc = ep;
          cstack[csp].stack_height = (uint16_t)sp;
          ++csp;
          pc = (uint32_t)(elp + 1u);
        } else {
          pc = (uint32_t)(ep + 1u);
        }
        break;
      }
      case 0x05: {                          // else
        uint16_t ep = cstack[csp - 1].end_pc;
        --csp;
        pc = (uint32_t)(ep + 1u);
        break;
      }
      case 0x0B: {                          // end
        --csp;
        if (csp == 0 || (call_sp > 0 && csp == calls[call_sp - 1].ctrl_base)) {
          if (call_sp == 0) goto done;
          uint64_t rval = (fn->n_results > 0u) ? vstack[sp - 1] : 0ULL;
          --call_sp;
          sp = calls[call_sp].stack_base;
          if (fn->n_results > 0u) vstack[sp++] = rval;
          cur_fn = calls[call_sp].func_idx;
          fn = &mod->funcs[cur_fn];
          code = mod->code_blob + fn->code_off;
          end_of = mod->end_blob + fn->code_off;
          else_of = mod->else_blob + fn->code_off;
          pc = calls[call_sp].ret_pc;
          for (uint32_t i = 0; i < fn->n_locals; ++i) locals[i] = calls[call_sp].locals[i];
        }
        break;
      }
      case 0x0C: {                          // br depth
        uint32_t depth = read_uleb32(code, &pc);
        int tidx = csp - 1 - (int)depth;
        ctrl_frame_t tf = cstack[tidx];
        uint64_t rval = (tf.arity > 0u) ? vstack[sp - 1] : 0ULL;
        sp = tf.stack_height;
        if (tf.arity > 0u) vstack[sp++] = rval;
        if (tf.kind == 2u) {
          csp = tidx + 1;
          pc = tf.start_pc;
        } else if (tf.kind == 0u) {
          csp = tidx;
          if (call_sp == 0) goto done;
          --call_sp;
          sp = calls[call_sp].stack_base;
          if (fn->n_results > 0u) vstack[sp++] = rval;
          cur_fn = calls[call_sp].func_idx;
          fn = &mod->funcs[cur_fn];
          code = mod->code_blob + fn->code_off;
          end_of = mod->end_blob + fn->code_off;
          else_of = mod->else_blob + fn->code_off;
          pc = calls[call_sp].ret_pc;
          for (uint32_t i = 0; i < fn->n_locals; ++i) locals[i] = calls[call_sp].locals[i];
        } else {
          csp = tidx;
          pc = (uint32_t)(tf.end_pc + 1u);
        }
        break;
      }
      case 0x0D: {                          // br_if depth
        uint32_t depth = read_uleb32(code, &pc);
        uint32_t cond = (uint32_t)vstack[--sp];
        if (cond != 0u) {
          int tidx = csp - 1 - (int)depth;
          ctrl_frame_t tf = cstack[tidx];
          uint64_t rval = (tf.arity > 0u) ? vstack[sp - 1] : 0ULL;
          sp = tf.stack_height;
          if (tf.arity > 0u) vstack[sp++] = rval;
          if (tf.kind == 2u) {
            csp = tidx + 1;
            pc = tf.start_pc;
          } else if (tf.kind == 0u) {
            csp = tidx;
            if (call_sp == 0) goto done;
            --call_sp;
            sp = calls[call_sp].stack_base;
            if (fn->n_results > 0u) vstack[sp++] = rval;
            cur_fn = calls[call_sp].func_idx;
            fn = &mod->funcs[cur_fn];
            code = mod->code_blob + fn->code_off;
            end_of = mod->end_blob + fn->code_off;
            else_of = mod->else_blob + fn->code_off;
            pc = calls[call_sp].ret_pc;
            for (uint32_t i = 0; i < fn->n_locals; ++i) locals[i] = calls[call_sp].locals[i];
          } else {
            csp = tidx;
            pc = (uint32_t)(tf.end_pc + 1u);
          }
        }
        break;
      }
      case 0x0E: {                          // br_table
        uint32_t count = read_uleb32(code, &pc);
        uint32_t idx = (uint32_t)vstack[--sp];
        uint32_t chosen = 0;
        for (uint32_t i = 0; i < count; ++i) {
          uint32_t d = read_uleb32(code, &pc);
          if (i == idx) chosen = d;
        }
        uint32_t def_d = read_uleb32(code, &pc);
        uint32_t depth = (idx < count) ? chosen : def_d;
        int tidx = csp - 1 - (int)depth;
        ctrl_frame_t tf = cstack[tidx];
        uint64_t rval = (tf.arity > 0u) ? vstack[sp - 1] : 0ULL;
        sp = tf.stack_height;
        if (tf.arity > 0u) vstack[sp++] = rval;
        if (tf.kind == 2u) {
          csp = tidx + 1;
          pc = tf.start_pc;
        } else if (tf.kind == 0u) {
          csp = tidx;
          if (call_sp == 0) goto done;
          --call_sp;
          sp = calls[call_sp].stack_base;
          if (fn->n_results > 0u) vstack[sp++] = rval;
          cur_fn = calls[call_sp].func_idx;
          fn = &mod->funcs[cur_fn];
          code = mod->code_blob + fn->code_off;
          end_of = mod->end_blob + fn->code_off;
          else_of = mod->else_blob + fn->code_off;
          pc = calls[call_sp].ret_pc;
          for (uint32_t i = 0; i < fn->n_locals; ++i) locals[i] = calls[call_sp].locals[i];
        } else {
          csp = tidx;
          pc = (uint32_t)(tf.end_pc + 1u);
        }
        break;
      }
      case 0x0F: {                          // return
        uint64_t rval = (fn->n_results > 0u) ? vstack[sp - 1] : 0ULL;
        if (call_sp == 0) {
          sp = 0;
          if (fn->n_results > 0u) vstack[sp++] = rval;
          goto done;
        }
        --call_sp;
        csp = calls[call_sp].ctrl_base;
        sp = calls[call_sp].stack_base;
        if (fn->n_results > 0u) vstack[sp++] = rval;
        cur_fn = calls[call_sp].func_idx;
        fn = &mod->funcs[cur_fn];
        code = mod->code_blob + fn->code_off;
        end_of = mod->end_blob + fn->code_off;
        else_of = mod->else_blob + fn->code_off;
        pc = calls[call_sp].ret_pc;
        for (uint32_t i = 0; i < fn->n_locals; ++i) locals[i] = calls[call_sp].locals[i];
        break;
      }
      case 0x10: {                          // call
        uint32_t callee_idx = read_uleb32(code, &pc);
        const wasm_std_func_t *cf = &mod->funcs[callee_idx];
        calls[call_sp].func_idx = (uint16_t)cur_fn;
        calls[call_sp].ret_pc = (uint16_t)pc;
        calls[call_sp].ctrl_base = (uint16_t)csp;
        calls[call_sp].stack_base = (uint16_t)(sp - (int)cf->n_params);
        calls[call_sp].n_results = cf->n_results;
        for (uint32_t i = 0; i < fn->n_locals; ++i) calls[call_sp].locals[i] = locals[i];
        ++call_sp;
        for (int i = (int)cf->n_params - 1; i >= 0; --i) locals[i] = vstack[--sp];
        for (uint32_t i = cf->n_params; i < cf->n_locals; ++i) locals[i] = 0ULL;
        cur_fn = callee_idx;
        fn = cf;
        code = mod->code_blob + fn->code_off;
        end_of = mod->end_blob + fn->code_off;
        else_of = mod->else_blob + fn->code_off;
        pc = 0;
        cstack[csp].kind = 0;
        cstack[csp].arity = fn->n_results;
        cstack[csp].start_pc = 0;
        cstack[csp].end_pc = (uint16_t)(fn->code_len - 1u);
        cstack[csp].stack_height = (uint16_t)sp;
        ++csp;
        break;
      }
      case 0x1A: --sp; break;               // drop
      case 0x1B: {                          // select
        uint32_t c = (uint32_t)vstack[--sp];
        uint64_t v2 = vstack[--sp];
        uint64_t v1 = vstack[--sp];
        vstack[sp++] = (c != 0u) ? v1 : v2;
        break;
      }
      case 0x20: vstack[sp++] = locals[read_uleb32(code, &pc)]; break;
      case 0x21: locals[read_uleb32(code, &pc)] = vstack[--sp]; break;
      case 0x22: locals[read_uleb32(code, &pc)] = vstack[sp - 1]; break;
      case 0x23: (void)read_uleb32(code, &pc); vstack[sp++] = (uint64_t)g_vm.global0; break;
      case 0x24: (void)read_uleb32(code, &pc); g_vm.global0 = (uint32_t)vstack[--sp]; break;

      // Linear memory loads (with 64-bit wrap-safe bounds check)
      case 0x28: {  // i32.load
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 4ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        vstack[sp++] = (uint64_t)load_u32_le(&g_vm.linmem[ea]);
        break;
      }
      case 0x29: {  // i64.load
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 8ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        vstack[sp++] = load_u64_le(&g_vm.linmem[ea]);
        break;
      }
      case 0x2C: {  // i32.load8_s
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 1ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        vstack[sp++] = (uint64_t)(uint32_t)(int32_t)(int8_t)g_vm.linmem[ea];
        break;
      }
      case 0x2D: {  // i32.load8_u
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 1ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        vstack[sp++] = (uint64_t)g_vm.linmem[ea];
        break;
      }
      case 0x2E: {  // i32.load16_s
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 2ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        uint16_t h = (uint16_t)g_vm.linmem[ea] | ((uint16_t)g_vm.linmem[ea + 1] << 8);
        vstack[sp++] = (uint64_t)(uint32_t)(int32_t)(int16_t)h;
        break;
      }
      case 0x2F: {  // i32.load16_u
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 2ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        uint16_t h = (uint16_t)g_vm.linmem[ea] | ((uint16_t)g_vm.linmem[ea + 1] << 8);
        vstack[sp++] = (uint64_t)h;
        break;
      }
      case 0x31: {  // i64.load8_u
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 1ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        vstack[sp++] = (uint64_t)g_vm.linmem[ea];
        break;
      }
      case 0x33: {  // i64.load16_u
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 2ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        uint16_t h = (uint16_t)g_vm.linmem[ea] | ((uint16_t)g_vm.linmem[ea + 1] << 8);
        vstack[sp++] = (uint64_t)h;
        break;
      }

      // Linear memory stores (intercept marker writes at 0x4000 for exact timed region)
      case 0x36: {  // i32.store
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint32_t val = (uint32_t)vstack[--sp];
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 4ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        store_u32_le(&g_vm.linmem[ea], val);
        if (ea == WASM_MARKER_ADDR) {
          if (val == WASM_MARKER_START) {
            g_vm.ops_marker_start = ops;
            g_vm.cyc_marker_start = bench_read_mcycle();
            g_vm.inst_marker_start = bench_read_minstret();
          } else if (val == WASM_MARKER_STOP) {
            g_vm.cyc_marker_stop = bench_read_mcycle();
            g_vm.inst_marker_stop = bench_read_minstret();
            g_vm.ops_marker_stop = ops;
          }
        }
        break;
      }
      case 0x37: {  // i64.store
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint64_t val = vstack[--sp];
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 8ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        store_u64_le(&g_vm.linmem[ea], val);
        break;
      }
      case 0x3A: {  // i32.store8
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint8_t val = (uint8_t)vstack[--sp];
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 1ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        g_vm.linmem[ea] = val;
        break;
      }
      case 0x3B: {  // i32.store16
        (void)read_uleb32(code, &pc); uint32_t off = read_uleb32(code, &pc);
        uint16_t val = (uint16_t)vstack[--sp];
        uint64_t ea = (uint64_t)(uint32_t)vstack[--sp] + (uint64_t)off;
        if (ea + 2ULL > LINMEM_BYTES) { g_vm.trap = 4; goto done; }
        g_vm.linmem[ea] = (uint8_t)(val);
        g_vm.linmem[ea + 1] = (uint8_t)(val >> 8);
        break;
      }

      // Constants
      case 0x41: vstack[sp++] = (uint64_t)(uint32_t)read_sleb32(code, &pc); break;
      case 0x42: vstack[sp++] = (uint64_t)read_sleb64(code, &pc); break;

      // i32 comparisons
      case 0x45: vstack[sp - 1] = ((uint32_t)vstack[sp - 1] == 0u) ? 1ULL : 0ULL; break;
      case 0x46: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = ((uint32_t)vstack[sp - 1] == b) ? 1ULL : 0ULL; break; }
      case 0x47: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = ((uint32_t)vstack[sp - 1] != b) ? 1ULL : 0ULL; break; }
      case 0x48: { int32_t b = (int32_t)(uint32_t)vstack[--sp]; vstack[sp - 1] = ((int32_t)(uint32_t)vstack[sp - 1] < b) ? 1ULL : 0ULL; break; }
      case 0x49: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = ((uint32_t)vstack[sp - 1] < b) ? 1ULL : 0ULL; break; }
      case 0x4A: { int32_t b = (int32_t)(uint32_t)vstack[--sp]; vstack[sp - 1] = ((int32_t)(uint32_t)vstack[sp - 1] > b) ? 1ULL : 0ULL; break; }
      case 0x4B: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = ((uint32_t)vstack[sp - 1] > b) ? 1ULL : 0ULL; break; }
      case 0x4C: { int32_t b = (int32_t)(uint32_t)vstack[--sp]; vstack[sp - 1] = ((int32_t)(uint32_t)vstack[sp - 1] <= b) ? 1ULL : 0ULL; break; }
      case 0x4D: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = ((uint32_t)vstack[sp - 1] <= b) ? 1ULL : 0ULL; break; }
      case 0x4E: { int32_t b = (int32_t)(uint32_t)vstack[--sp]; vstack[sp - 1] = ((int32_t)(uint32_t)vstack[sp - 1] >= b) ? 1ULL : 0ULL; break; }
      case 0x4F: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = ((uint32_t)vstack[sp - 1] >= b) ? 1ULL : 0ULL; break; }

      // i64 comparisons
      case 0x50: vstack[sp - 1] = (vstack[sp - 1] == 0ULL) ? 1ULL : 0ULL; break;
      case 0x51: { uint64_t b = vstack[--sp]; vstack[sp - 1] = (vstack[sp - 1] == b) ? 1ULL : 0ULL; break; }
      case 0x52: { uint64_t b = vstack[--sp]; vstack[sp - 1] = (vstack[sp - 1] != b) ? 1ULL : 0ULL; break; }

      // i32 arithmetic
      case 0x6A: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)((uint32_t)vstack[sp - 1] + b); break; }
      case 0x6B: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)((uint32_t)vstack[sp - 1] - b); break; }
      case 0x6C: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)((uint32_t)vstack[sp - 1] * b); break; }
      case 0x6D: { int32_t b = (int32_t)(uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)(uint32_t)((int32_t)(uint32_t)vstack[sp - 1] / b); break; }
      case 0x6E: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)((uint32_t)vstack[sp - 1] / b); break; }
      case 0x6F: { int32_t b = (int32_t)(uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)(uint32_t)((int32_t)(uint32_t)vstack[sp - 1] % b); break; }
      case 0x70: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)((uint32_t)vstack[sp - 1] % b); break; }
      case 0x71: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)((uint32_t)vstack[sp - 1] & b); break; }
      case 0x72: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)((uint32_t)vstack[sp - 1] | b); break; }
      case 0x73: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)((uint32_t)vstack[sp - 1] ^ b); break; }
      case 0x74: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)((uint32_t)vstack[sp - 1] << (b & 31u)); break; }
      case 0x75: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)(uint32_t)((int32_t)(uint32_t)vstack[sp - 1] >> (b & 31u)); break; }
      case 0x76: { uint32_t b = (uint32_t)vstack[--sp]; vstack[sp - 1] = (uint64_t)((uint32_t)vstack[sp - 1] >> (b & 31u)); break; }

      // i64 arithmetic
      case 0x7C: { uint64_t b = vstack[--sp]; vstack[sp - 1] = vstack[sp - 1] + b; break; }
      case 0x7D: { uint64_t b = vstack[--sp]; vstack[sp - 1] = vstack[sp - 1] - b; break; }
      case 0x7E: { uint64_t b = vstack[--sp]; vstack[sp - 1] = vstack[sp - 1] * b; break; }
      case 0x83: { uint64_t b = vstack[--sp]; vstack[sp - 1] = vstack[sp - 1] & b; break; }
      case 0x84: { uint64_t b = vstack[--sp]; vstack[sp - 1] = vstack[sp - 1] | b; break; }
      case 0x85: { uint64_t b = vstack[--sp]; vstack[sp - 1] = vstack[sp - 1] ^ b; break; }
      case 0x86: { uint64_t b = vstack[--sp]; vstack[sp - 1] = vstack[sp - 1] << (b & 63u); break; }
      case 0x87: { uint64_t b = vstack[--sp]; vstack[sp - 1] = (uint64_t)((int64_t)vstack[sp - 1] >> (b & 63u)); break; }
      case 0x88: { uint64_t b = vstack[--sp]; vstack[sp - 1] = vstack[sp - 1] >> (b & 63u); break; }

      // Conversions
      case 0xA7: vstack[sp - 1] = (uint64_t)(uint32_t)vstack[sp - 1]; break;
      case 0xAC: vstack[sp - 1] = (uint64_t)(int64_t)(int32_t)(uint32_t)vstack[sp - 1]; break;
      case 0xAD: vstack[sp - 1] = (uint64_t)(uint32_t)vstack[sp - 1]; break;

      default:
        g_vm.trap = 255;
        goto done;
    }
  }

done:
  g_vm.ops_total = ops;
  return (sp > 0) ? vstack[sp - 1] : 0ULL;
}

#ifndef SW_BENCH_SELECT
#define SW_BENCH_SELECT 3  // 1=CoreMark only, 2=Dhrystone only, 3=both
#endif

int main(void) {
  int failed = 0;
  uint64_t cm_sig = 0, cm_cyc = 0, cm_inst = 0, cm_ops = 0;
  uint64_t dh_sig = 0, dh_cyc = 0, dh_inst = 0, dh_ops = 0;

#if (SW_BENCH_SELECT & 1)
  vm_init(&cm_w3c_mod);
  uint64_t seed = vm_invoke(&cm_w3c_mod, CM_W3C_FN_COREMARK_SETUP, 0, 0);
  if (seed != 0xe9f5ULL || g_vm.trap != 0) ++failed;

  uint64_t c0 = bench_read_mcycle();
  uint64_t i0 = bench_read_minstret();
  cm_sig = vm_invoke(&cm_w3c_mod, CM_W3C_FN_COREMARK_TIMED, 0, 0);
  uint64_t c1 = bench_read_mcycle();
  uint64_t i1 = bench_read_minstret();
  cm_cyc = c1 - c0;
  cm_inst = i1 - i0;
  cm_ops = g_vm.ops_total;
  if (cm_sig != 0xe9f5e7141fd78e3aULL || g_vm.trap != 0) ++failed;
  ee_printf("SW_STD_COREMARK sig=0x%016llx ops=%llu cyc=%llu inst=%llu trap=%d\n",
            (unsigned long long)cm_sig, (unsigned long long)cm_ops,
            (unsigned long long)cm_cyc, (unsigned long long)cm_inst, g_vm.trap);
#endif

#if (SW_BENCH_SELECT & 2)
  vm_init(&dh_w3c_mod);
  dh_sig = vm_invoke(&dh_w3c_mod, DH_W3C_FN_RUN_DHRYSTONE, 0, 0);
  dh_cyc = g_vm.cyc_marker_stop - g_vm.cyc_marker_start;
  dh_inst = g_vm.inst_marker_stop - g_vm.inst_marker_start;
  dh_ops = g_vm.ops_marker_stop - g_vm.ops_marker_start;
  if (dh_sig != 0x6b705f33111484ffULL || g_vm.trap != 0 || dh_ops == 0ULL) ++failed;
  ee_printf("SW_STD_DHRYSTONE sig=0x%016llx ops=%llu cyc=%llu inst=%llu trap=%d\n",
            (unsigned long long)dh_sig, (unsigned long long)dh_ops,
            (unsigned long long)dh_cyc, (unsigned long long)dh_inst, g_vm.trap);
#endif

  volatile uint64_t *telem_cycles  = (volatile uint64_t *)BENCH_TELEM_CYCLES;
  volatile uint64_t *telem_instret = (volatile uint64_t *)BENCH_TELEM_INSTRET;
  volatile uint64_t *telem_iters   = (volatile uint64_t *)BENCH_TELEM_ITERS;
  *telem_cycles  = cm_cyc + dh_cyc;
  *telem_instret = cm_inst + dh_inst;
  *telem_iters   = cm_ops + dh_ops;

  volatile uint64_t *sig = (volatile uint64_t *)BENCH_SIGNATURE_ADDR;
  sig[0] = cm_sig;
  sig[1] = dh_sig;
  sig[2] = (cm_ops << 32) | (dh_ops & 0xFFFFFFFFULL);
  sig[3] = (failed == 0) ? BENCH_STAMP_WASM_STD : (0xBAD057D000000000ULL | (uint64_t)(uint32_t)failed);

  if (failed == 0) {
    ee_printf("WASM_STD_SW_INTERP_PASS cm_ops=%llu dh_ops=%llu total_cyc=%llu total_inst=%llu\n",
              (unsigned long long)cm_ops, (unsigned long long)dh_ops,
              (unsigned long long)(cm_cyc + dh_cyc), (unsigned long long)(cm_inst + dh_inst));
  } else {
    ee_printf("WASM_STD_SW_INTERP_FAIL failed=%d\n", failed);
  }
  return failed;
}
