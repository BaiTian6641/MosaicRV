// SPDX-License-Identifier: Apache-2.0
// Real TypeScript / AssemblyScript port of canonical EEMBC CoreMark 1.0
// Seeds: (0, 0, 0x66), TOTAL_DATA_SIZE = 2000 (alg_size = 666), N = 1
// Executes all 3 canonical algorithms: Linked-List (find/reverse/mergesort/remove/undo),
// 16-bit Matrix (add/mul_const/mul_vect/mul_matrix/bitextract/sum), and
// Moore FSM State Machine + CRC16 -> Exact Golden 0xE9F5E7141FD78E3A.
//
// Compiled with upstream AssemblyScript (`asc -O3 --noAssert --runtime stub`)
// to pure W3C WebAssembly 1.0 targeting unmodified Chimera-Nano HW (`wasm_core_v1`).

// Deterministic linear-memory arena layout inside 64 KiB page (0x0400..0x3FFF; asc data >= 0x4000)
const STATE_MEM_BASE: usize    = 0x0400; // 666 bytes
const FINAL_CNT_BASE: usize    = 0x0700; // 8 x i32
const TRACK_CNT_BASE: usize    = 0x0720; // 8 x i32
const CURSOR_ADDR: usize       = 0x0740; // i32
const LIST_HEAD_BASE: usize    = 0x0800; // up to 48 x 8B { next: i32 @ +0, info: i32 @ +4 }
const LIST_DATA_BASE: usize    = 0x0A00; // up to 48 x 4B { data16: i16 @ +0, idx: i16 @ +2 }
const SCRATCH_INFO_ADDR: usize = 0x0B00; // 4B { data16: i16, idx: i16 }
const SCRATCH_INFO2: usize     = 0x0B08; // 4B { data16: i16, idx: i16 }
const POOL_NEXT_ADDR: usize    = 0x0B10; // i32
const POOL_LIMIT_ADDR: usize   = 0x0B14; // i32
const MAT_A_BASE: usize        = 0x1000; // 81 x i16
const MAT_B_BASE: usize        = 0x1400; // 81 x i16
const MAT_C_BASE: usize        = 0x1800; // 81 x i32

// Core results struct @ 0x2000 (4B fields)
const RES_BASE: usize          = 0x2000;
const RES_SEED1: usize         = RES_BASE + 0;
const RES_SEED2: usize         = RES_BASE + 4;
const RES_SEED3: usize         = RES_BASE + 8;
const RES_SIZE: usize          = RES_BASE + 12;
const RES_LIST: usize          = RES_BASE + 16;
const RES_MAT_N: usize         = RES_BASE + 20;
const RES_CRC: usize           = RES_BASE + 24;
const RES_CRCLIST: usize       = RES_BASE + 28;
const RES_CRCMATRIX: usize     = RES_BASE + 32;
const RES_CRCSTATE: usize      = RES_BASE + 36;
const RES_SEEDCRC: usize       = RES_BASE + 40;

// Moore FSM states
const CORE_START: i32      = 0;
const CORE_INVALID: i32    = 1;
const CORE_S1: i32         = 2;
const CORE_S2: i32         = 3;
const CORE_INT: i32        = 4;
const CORE_FLOAT: i32      = 5;
const CORE_EXPONENT: i32   = 6;
const CORE_SCIENTIFIC: i32 = 7;
const NUM_CORE_STATES: i32 = 8;

// Pattern tables stored in static Wasm active data segment
// INTPAT:   "5012", "1234", "-874", "+122" (4 x 4 bytes = 16 bytes)
const INTPAT_PTR: usize = memory.data<u8>([
  53, 48, 49, 50,
  49, 50, 51, 52,
  45, 56, 55, 52,
  43, 49, 50, 50
]);
// FLOATPAT: "35.54400", ".1234500", "-110.700", "+0.64400" (4 x 8 bytes = 32 bytes)
const FLOATPAT_PTR: usize = memory.data<u8>([
  51, 53, 46, 53, 52, 52, 48, 48,
  46, 49, 50, 51, 52, 53, 48, 48,
  45, 49, 49, 48, 46, 55, 48, 48,
  43, 48, 46, 54, 52, 52, 48, 48
]);
// SCIPAT:   "5.500e+3", "-.123e-2", "-87e+832", "+0.6e-12" (4 x 8 bytes = 32 bytes)
const SCIPAT_PTR: usize = memory.data<u8>([
  53, 46, 53, 48, 48, 101, 43, 51,
  45, 46, 49, 50, 51, 101, 45, 50,
  45, 56, 55, 101, 43, 56, 51, 50,
  43, 48, 46, 54, 101, 45, 49, 50
]);
// ERRPAT:   "T0.3e-1F", "-T.T++Tq", "1T3.4e4z", "34.0e-T^" (4 x 8 bytes = 32 bytes)
const ERRPAT_PTR: usize = memory.data<u8>([
  84, 48, 46, 51, 101, 45, 49, 70,
  45, 84, 46, 84, 43, 43, 84, 113,
  49, 84, 51, 46, 52, 101, 52, 122,
  51, 52, 46, 48, 101, 45, 84, 94
]);

@inline
function s16(x: i32): i32 {
  return (x << 16) >> 16;
}

@inline
function u16(x: i32): i32 {
  return x & 0xffff;
}

function crcu8(data: i32, crc: i32): i32 {
  let d: i32 = data & 0xff;
  let c: i32 = crc & 0xffff;
  for (let i: i32 = 0; i < 8; i++) {
    let x16: i32 = (d & 1) ^ (c & 1);
    d >>= 1;
    let carry: i32 = 0;
    if (x16 == 1) {
      c ^= 0x4002;
      carry = 1;
    }
    c >>= 1;
    if (carry != 0) {
      c |= 0x8000;
    } else {
      c &= 0x7fff;
    }
  }
  return c;
}

function crcu16(newval: i32, crc: i32): i32 {
  crc = crcu8(newval & 0xff, crc);
  crc = crcu8((newval >> 8) & 0xff, crc);
  return crc;
}

function crc16(newval: i32, crc: i32): i32 {
  return crcu16(newval & 0xffff, crc);
}

function crcu32(newval: i32, crc: i32): i32 {
  crc = crc16(newval & 0xffff, crc);
  crc = crc16((newval >>> 16) & 0xffff, crc);
  return crc;
}

// ============================================================================
// 1. State Machine Benchmark (core_state.c)
// ============================================================================
function core_init_state(size: i32, seed_in: i32, mem: usize): void {
  let total: i32 = 0;
  let next: i32 = 0;
  let buf_ptr: usize = 0;
  let lim: i32 = size - 1;
  let seed: i32 = s16(seed_in);
  while ((total + next + 1) < lim) {
    if (next > 0) {
      for (let i: i32 = 0; i < next; i++) {
        store<u8>(mem + <usize>(total + i), load<u8>(buf_ptr + <usize>i));
      }
      store<u8>(mem + <usize>(total + next), 44); // ','
      total += next + 1;
    }
    seed = s16(seed + 1);
    let pat_idx: i32 = (seed >> 3) & 0x3;
    let kind: i32 = seed & 0x7;
    if (kind <= 2) {
      buf_ptr = INTPAT_PTR + <usize>(pat_idx << 2);
      next = 4;
    } else if (kind <= 4) {
      buf_ptr = FLOATPAT_PTR + <usize>(pat_idx << 3);
      next = 8;
    } else if (kind <= 6) {
      buf_ptr = SCIPAT_PTR + <usize>(pat_idx << 3);
      next = 8;
    } else {
      buf_ptr = ERRPAT_PTR + <usize>(pat_idx << 3);
      next = 8;
    }
  }
  while (total < size) {
    store<u8>(mem + <usize>total, 0);
    total++;
  }
}

@inline
function ee_isdigit(c: i32): bool {
  return (c >= 48) && (c <= 57);
}

@inline
function inc_cnt(base: usize, st: i32): void {
  let addr: usize = base + (<usize>st << 2);
  store<i32>(addr, load<i32>(addr) + 1);
}

function core_state_transition(mem: usize, cursor_addr: usize, track_base: usize): i32 {
  let idx: i32 = load<i32>(cursor_addr);
  let state: i32 = CORE_START;
  while (state != CORE_INVALID) {
    let ch: i32 = <i32>load<u8>(mem + <usize>idx);
    if (ch == 0) {
      break;
    }
    if (ch == 44) { // ','
      idx++;
      break;
    }
    if (state == CORE_START) {
      if (ee_isdigit(ch)) {
        state = CORE_INT;
      } else if (ch == 43 || ch == 45) {
        state = CORE_S1;
      } else if (ch == 46) {
        state = CORE_FLOAT;
      } else {
        state = CORE_INVALID;
        inc_cnt(track_base, CORE_INVALID);
      }
      inc_cnt(track_base, CORE_START);
    } else if (state == CORE_S1) {
      if (ee_isdigit(ch)) {
        state = CORE_INT;
      } else if (ch == 46) {
        state = CORE_FLOAT;
      } else {
        state = CORE_INVALID;
      }
      inc_cnt(track_base, CORE_S1);
    } else if (state == CORE_INT) {
      if (ch == 46) {
        state = CORE_FLOAT;
        inc_cnt(track_base, CORE_INT);
      } else if (!ee_isdigit(ch)) {
        state = CORE_INVALID;
        inc_cnt(track_base, CORE_INT);
      }
    } else if (state == CORE_FLOAT) {
      if (ch == 69 || ch == 101) {
        state = CORE_S2;
        inc_cnt(track_base, CORE_FLOAT);
      } else if (!ee_isdigit(ch)) {
        state = CORE_INVALID;
        inc_cnt(track_base, CORE_FLOAT);
      }
    } else if (state == CORE_S2) {
      if (ch == 43 || ch == 45) {
        state = CORE_EXPONENT;
      } else {
        state = CORE_INVALID;
      }
      inc_cnt(track_base, CORE_S2);
    } else if (state == CORE_EXPONENT) {
      if (ee_isdigit(ch)) {
        state = CORE_SCIENTIFIC;
      } else {
        state = CORE_INVALID;
      }
      inc_cnt(track_base, CORE_EXPONENT);
    } else if (state == CORE_SCIENTIFIC) {
      if (!ee_isdigit(ch)) {
        state = CORE_INVALID;
        inc_cnt(track_base, CORE_INVALID);
      }
    }
    idx++;
  }
  store<i32>(cursor_addr, idx);
  return state;
}

function core_bench_state(blksize: i32, mem: usize, seed1: i32, seed2: i32, step: i32, crc: i32): i32 {
  for (let i: i32 = 0; i < NUM_CORE_STATES; i++) {
    store<i32>(FINAL_CNT_BASE + (<usize>i << 2), 0);
    store<i32>(TRACK_CNT_BASE + (<usize>i << 2), 0);
  }
  let s1: i32 = seed1 & 0xff;
  let s2: i32 = seed2 & 0xff;

  store<i32>(CURSOR_ADDR, 0);
  while (load<u8>(mem + <usize>load<i32>(CURSOR_ADDR)) != 0) {
    let fstate: i32 = core_state_transition(mem, CURSOR_ADDR, TRACK_CNT_BASE);
    inc_cnt(FINAL_CNT_BASE, fstate);
  }
  let p: i32 = 0;
  while (p < blksize) {
    let v: i32 = <i32>load<u8>(mem + <usize>p);
    if (v != 44) {
      store<u8>(mem + <usize>p, <u8>((v ^ s1) & 0xff));
    }
    p += step;
  }
  store<i32>(CURSOR_ADDR, 0);
  while (load<u8>(mem + <usize>load<i32>(CURSOR_ADDR)) != 0) {
    let fstate: i32 = core_state_transition(mem, CURSOR_ADDR, TRACK_CNT_BASE);
    inc_cnt(FINAL_CNT_BASE, fstate);
  }
  p = 0;
  while (p < blksize) {
    let v: i32 = <i32>load<u8>(mem + <usize>p);
    if (v != 44) {
      store<u8>(mem + <usize>p, <u8>((v ^ s2) & 0xff));
    }
    p += step;
  }
  for (let i: i32 = 0; i < NUM_CORE_STATES; i++) {
    crc = crcu32(load<i32>(FINAL_CNT_BASE + (<usize>i << 2)), crc);
    crc = crcu32(load<i32>(TRACK_CNT_BASE + (<usize>i << 2)), crc);
  }
  return crc;
}

// ============================================================================
// 2. Matrix Manipulation Benchmark (core_matrix.c)
// ============================================================================
@inline
function matrix_clip(x: i32, y: i32): i32 {
  return s16(y != 0 ? (x & 0x0ff) : (x & 0x0ffff));
}

@inline
function matrix_big(x: i32): i32 {
  return s16(0xf000 | x);
}

@inline
function bit_extract(x: i32, from: i32, to: i32): i32 {
  return (x >> from) & (~(-1 << to));
}

function core_init_matrix(blksize: i32, seed_in: i32): i32 {
  let seed: i32 = seed_in;
  if (seed == 0) seed = 1;
  let i: i32 = 0;
  let j: i32 = 0;
  while (j < blksize) {
    i++;
    j = i * i * 8;
  }
  let N: i32 = i - 1;
  let NN: i32 = N * N;
  for (let k: i32 = 0; k < NN; k++) {
    store<i16>(MAT_A_BASE + (<usize>k << 1), 0);
    store<i16>(MAT_B_BASE + (<usize>k << 1), 0);
    store<i32>(MAT_C_BASE + (<usize>k << 2), 0);
  }
  let order: i32 = 1;
  for (i = 0; i < N; i++) {
    for (j = 0; j < N; j++) {
      seed = (order * seed) % 65536;
      let val: i32 = s16(seed + order);
      val = matrix_clip(val, 0);
      let idx: usize = <usize>(i * N + j);
      store<i16>(MAT_B_BASE + (idx << 1), <i16>val);
      val = s16(val + order);
      val = matrix_clip(val, 1);
      store<i16>(MAT_A_BASE + (idx << 1), <i16>val);
      order++;
    }
  }
  store<i32>(RES_MAT_N, N);
  return N;
}

function matrix_sum(N: i32, C: usize, clipval: i32): i32 {
  let tmp: i32 = 0;
  let prev: i32 = 0;
  let ret: i32 = 0;
  for (let i: i32 = 0; i < N; i++) {
    for (let j: i32 = 0; j < N; j++) {
      let cur: i32 = load<i32>(C + (<usize>(i * N + j) << 2));
      tmp += cur;
      if (tmp > clipval) {
        ret = s16(ret + 10);
        tmp = 0;
      } else {
        ret = s16(ret + (cur > prev ? 1 : 0));
      }
      prev = cur;
    }
  }
  return ret;
}

function matrix_mul_const(N: i32, C: usize, A: usize, val: i32): void {
  for (let i: i32 = 0; i < N; i++) {
    for (let j: i32 = 0; j < N; j++) {
      let idx: usize = <usize>(i * N + j);
      store<i32>(C + (idx << 2), <i32>load<i16>(A + (idx << 1)) * val);
    }
  }
}

function matrix_add_const(N: i32, A: usize, val: i32): void {
  for (let i: i32 = 0; i < N; i++) {
    for (let j: i32 = 0; j < N; j++) {
      let idx: usize = <usize>(i * N + j);
      store<i16>(A + (idx << 1), <i16>s16(<i32>load<i16>(A + (idx << 1)) + val));
    }
  }
}

function matrix_mul_vect(N: i32, C: usize, A: usize, B: usize): void {
  for (let i: i32 = 0; i < N; i++) {
    let acc: i32 = 0;
    for (let j: i32 = 0; j < N; j++) {
      acc += <i32>load<i16>(A + (<usize>(i * N + j) << 1)) * <i32>load<i16>(B + (<usize>j << 1));
    }
    store<i32>(C + (<usize>i << 2), acc);
  }
}

function matrix_mul_matrix(N: i32, C: usize, A: usize, B: usize): void {
  for (let i: i32 = 0; i < N; i++) {
    for (let j: i32 = 0; j < N; j++) {
      let acc: i32 = 0;
      for (let k: i32 = 0; k < N; k++) {
        acc += <i32>load<i16>(A + (<usize>(i * N + k) << 1)) * <i32>load<i16>(B + (<usize>(k * N + j) << 1));
      }
      store<i32>(C + (<usize>(i * N + j) << 2), acc);
    }
  }
}

function matrix_mul_matrix_bitextract(N: i32, C: usize, A: usize, B: usize): void {
  for (let i: i32 = 0; i < N; i++) {
    for (let j: i32 = 0; j < N; j++) {
      let acc: i32 = 0;
      for (let k: i32 = 0; k < N; k++) {
        let tmp: i32 = <i32>load<i16>(A + (<usize>(i * N + k) << 1)) * <i32>load<i16>(B + (<usize>(k * N + j) << 1));
        acc += bit_extract(tmp, 2, 4) * bit_extract(tmp, 5, 7);
      }
      store<i32>(C + (<usize>(i * N + j) << 2), acc);
    }
  }
}

function matrix_test(N: i32, C: usize, A: usize, B: usize, val: i32): i32 {
  let crc: i32 = 0;
  let clipval: i32 = matrix_big(val);
  matrix_add_const(N, A, val);
  matrix_mul_const(N, C, A, val);
  crc = crc16(matrix_sum(N, C, clipval), crc);
  matrix_mul_vect(N, C, A, B);
  crc = crc16(matrix_sum(N, C, clipval), crc);
  matrix_mul_matrix(N, C, A, B);
  crc = crc16(matrix_sum(N, C, clipval), crc);
  matrix_mul_matrix_bitextract(N, C, A, B);
  crc = crc16(matrix_sum(N, C, clipval), crc);
  matrix_add_const(N, A, s16(-val));
  return s16(crc);
}

function core_bench_matrix(seed: i32, crc: i32): i32 {
  return crc16(matrix_test(load<i32>(RES_MAT_N), MAT_C_BASE, MAT_A_BASE, MAT_B_BASE, s16(seed)), crc);
}

// ============================================================================
// 3. Linked-List Benchmark (core_list_join.c)
// ============================================================================
@inline
function node_next(p: usize): usize {
  return <usize>load<i32>(p);
}
@inline
function set_node_next(p: usize, v: usize): void {
  store<i32>(p, <i32>v);
}
@inline
function node_info(p: usize): usize {
  return <usize>load<i32>(p + 4);
}
@inline
function set_node_info(p: usize, v: usize): void {
  store<i32>(p + 4, <i32>v);
}
@inline
function info_data16(p: usize): i32 {
  return <i32>load<i16>(p);
}
@inline
function set_info_data16(p: usize, v: i32): void {
  store<i16>(p, <i16>v);
}
@inline
function info_idx(p: usize): i32 {
  return <i32>load<i16>(p + 2);
}
@inline
function set_info_idx(p: usize, v: i32): void {
  store<i16>(p + 2, <i16>v);
}

function calc_func(info: usize, has_res: i32): i32 {
  let data: i32 = info_data16(info);
  let optype: i32 = (data >> 7) & 1;
  if (optype != 0) {
    return data & 0x007f;
  }
  let flag: i32 = data & 0x7;
  let dtype: i32 = (data >> 3) & 0xf;
  dtype |= dtype << 4;
  let retval: i32 = 0;
  if (flag == 0) {
    if (dtype < 0x22) dtype = 0x22;
    retval = s16(core_bench_state(
      load<i32>(RES_SIZE), STATE_MEM_BASE,
      load<i32>(RES_SEED1), load<i32>(RES_SEED2), dtype, load<i32>(RES_CRC)
    ));
    if (load<i32>(RES_CRCSTATE) == 0) {
      store<i32>(RES_CRCSTATE, u16(retval));
    }
  } else if (flag == 1) {
    retval = s16(core_bench_matrix(dtype, load<i32>(RES_CRC)));
    if (load<i32>(RES_CRCMATRIX) == 0) {
      store<i32>(RES_CRCMATRIX, u16(retval));
    }
  } else {
    retval = data;
  }
  if (has_res != 0) {
    store<i32>(RES_CRC, crcu16(u16(retval), load<i32>(RES_CRC)));
  }
  retval &= 0x007f;
  set_info_data16(info, s16((data & 0xff00) | 0x0080 | retval));
  return retval;
}

function cmp_complex(a: usize, b: usize): i32 {
  let val1: i32 = calc_func(a, 1);
  let val2: i32 = calc_func(b, 1);
  return val1 - val2;
}

function cmp_idx(a: usize, b: usize, has_res: i32): i32 {
  if (has_res == 0) {
    let da: i32 = info_data16(a);
    let db: i32 = info_data16(b);
    set_info_data16(a, s16((da & 0xff00) | (0x00ff & (da >> 8))));
    set_info_data16(b, s16((db & 0xff00) | (0x00ff & (db >> 8))));
  }
  return info_idx(a) - info_idx(b);
}

function core_list_insert_new(insert_point: usize, info_src: usize): usize {
  let idx: i32 = load<i32>(POOL_NEXT_ADDR);
  let limit: i32 = load<i32>(POOL_LIMIT_ADDR);
  if ((idx + 1) >= limit) {
    return 0;
  }
  let newitem: usize = LIST_HEAD_BASE + (<usize>idx << 3);
  let newinfo: usize = LIST_DATA_BASE + (<usize>idx << 2);
  store<i32>(POOL_NEXT_ADDR, idx + 1);
  set_info_data16(newinfo, info_data16(info_src));
  set_info_idx(newinfo, info_idx(info_src));
  set_node_next(newitem, node_next(insert_point));
  set_node_info(newitem, newinfo);
  set_node_next(insert_point, newitem);
  return newitem;
}

function core_list_remove(item: usize): usize {
  let ret: usize = node_next(item);
  let tmp: usize = node_info(item);
  set_node_info(item, node_info(ret));
  set_node_info(ret, tmp);
  set_node_next(item, node_next(ret));
  set_node_next(ret, 0);
  return ret;
}

function core_list_undo_remove(item_removed: usize, item_modified: usize): usize {
  let tmp: usize = node_info(item_removed);
  set_node_info(item_removed, node_info(item_modified));
  set_node_info(item_modified, tmp);
  set_node_next(item_removed, node_next(item_modified));
  set_node_next(item_modified, item_removed);
  return item_removed;
}

function core_list_find(list: usize, info: usize): usize {
  let target_idx: i32 = info_idx(info);
  if (target_idx >= 0) {
    while (list != 0 && info_idx(node_info(list)) != target_idx) {
      list = node_next(list);
    }
    return list;
  } else {
    let target_d: i32 = info_data16(info);
    while (list != 0 && (info_data16(node_info(list)) & 0xff) != target_d) {
      list = node_next(list);
    }
    return list;
  }
}

function core_list_reverse(list: usize): usize {
  let next: usize = 0;
  while (list != 0) {
    let tmp: usize = node_next(list);
    set_node_next(list, next);
    next = list;
    list = tmp;
  }
  return next;
}

function core_list_mergesort(list: usize, use_complex: i32): usize {
  let insize: i32 = 1;
  while (true) {
    let p: usize = list;
    list = 0;
    let tail: usize = 0;
    let nmerges: i32 = 0;
    while (p != 0) {
      nmerges++;
      let q: usize = p;
      let psize: i32 = 0;
      for (let i: i32 = 0; i < insize; i++) {
        psize++;
        q = node_next(q);
        if (q == 0) break;
      }
      let qsize: i32 = insize;
      while (psize > 0 || (qsize > 0 && q != 0)) {
        let e: usize = 0;
        if (psize == 0) {
          e = q;
          q = node_next(q);
          qsize--;
        } else if (qsize == 0 || q == 0) {
          e = p;
          p = node_next(p);
          psize--;
        } else {
          let c: i32 = use_complex != 0
            ? cmp_complex(node_info(p), node_info(q))
            : cmp_idx(node_info(p), node_info(q), 0);
          if (c <= 0) {
            e = p;
            p = node_next(p);
            psize--;
          } else {
            e = q;
            q = node_next(q);
            qsize--;
          }
        }
        if (tail != 0) {
          set_node_next(tail, e);
        } else {
          list = e;
        }
        tail = e;
      }
      p = q;
    }
    set_node_next(tail, 0);
    if (nmerges <= 1) {
      return list;
    }
    insize <<= 1;
  }
}

function core_list_init(blksize: i32, seed: i32): usize {
  let size: i32 = (blksize / 20) - 2; // per_item = 16 + 4 = 20 -> size = 31
  store<i32>(POOL_NEXT_ADDR, 1);
  store<i32>(POOL_LIMIT_ADDR, size);

  let list: usize = LIST_HEAD_BASE;
  let info0: usize = LIST_DATA_BASE;
  set_node_next(list, 0);
  set_node_info(list, info0);
  set_info_idx(info0, 0x0000);
  set_info_data16(info0, s16(0x8080));

  set_info_idx(SCRATCH_INFO_ADDR, 0x7fff);
  set_info_data16(SCRATCH_INFO_ADDR, s16(0xffff));
  core_list_insert_new(list, SCRATCH_INFO_ADDR);

  for (let i: i32 = 0; i < size; i++) {
    let datpat: i32 = u16(seed ^ i) & 0xf;
    let dat: i32 = (datpat << 3) | (i & 0x7);
    set_info_data16(SCRATCH_INFO_ADDR, s16((dat << 8) | dat));
    core_list_insert_new(list, SCRATCH_INFO_ADDR);
  }
  let finder: usize = node_next(list);
  let thresh: i32 = size / 5;
  let i: i32 = 1;
  while (node_next(finder) != 0) {
    if (i < thresh) {
      set_info_idx(node_info(finder), s16(i));
      i++;
    } else {
      let pat: i32 = u16(i ^ seed);
      i++;
      set_info_idx(node_info(finder), s16(0x3fff & (((i & 0x07) << 8) | pat)));
    }
    finder = node_next(finder);
  }
  list = core_list_mergesort(list, 0);
  return list;
}

function core_bench_list(finder_idx: i32): i32 {
  let retval: i32 = 0;
  let found: i32 = 0;
  let missed: i32 = 0;
  let list: usize = <usize>load<i32>(RES_LIST);
  let find_num: i32 = load<i32>(RES_SEED3);
  set_info_data16(SCRATCH_INFO2, 0);
  set_info_idx(SCRATCH_INFO2, s16(finder_idx));

  for (let i: i32 = 0; i < find_num; i++) {
    set_info_data16(SCRATCH_INFO2, s16(i & 0xff));
    let this_find: usize = core_list_find(list, SCRATCH_INFO2);
    list = core_list_reverse(list);
    if (this_find == 0) {
      missed = u16(missed + 1);
      retval = u16(retval + ((info_data16(node_info(node_next(list))) >> 8) & 1));
    } else {
      found = u16(found + 1);
      let d16: i32 = info_data16(node_info(this_find));
      if ((d16 & 0x1) != 0) {
        retval = u16(retval + ((d16 >> 9) & 1));
      }
      if (node_next(this_find) != 0) {
        let finder: usize = node_next(this_find);
        set_node_next(this_find, node_next(finder));
        set_node_next(finder, node_next(list));
        set_node_next(list, finder);
      }
    }
    let cur_idx: i32 = info_idx(SCRATCH_INFO2);
    if (cur_idx >= 0) {
      set_info_idx(SCRATCH_INFO2, s16(cur_idx + 1));
    }
  }
  retval = u16(retval + found * 4 - missed);
  if (finder_idx > 0) {
    list = core_list_mergesort(list, 1);
  }
  let remover: usize = core_list_remove(node_next(list));
  let finder: usize = core_list_find(list, SCRATCH_INFO2);
  if (finder == 0) {
    finder = node_next(list);
  }
  while (finder != 0) {
    retval = crc16(info_data16(node_info(list)), retval);
    finder = node_next(finder);
  }
  remover = core_list_undo_remove(remover, node_next(list));
  list = core_list_mergesort(list, 0);
  finder = node_next(list);
  while (finder != 0) {
    retval = crc16(info_data16(node_info(list)), retval);
    finder = node_next(finder);
  }
  store<i32>(RES_LIST, <i32>list);
  return retval;
}

// ============================================================================
// 4. Canonical CoreMark 1.0 Entry Export (`run_coremark`)
// ============================================================================
export function run_coremark(): u64 {
  let total_size: i32 = 2000;
  let alg_size: i32 = total_size / 3; // 666
  let seed1: i32 = 0;
  let seed2: i32 = 0;
  let seed3: i32 = 0x66;

  store<i32>(RES_SEED1, seed1);
  store<i32>(RES_SEED2, seed2);
  store<i32>(RES_SEED3, seed3);
  store<i32>(RES_SIZE, alg_size);
  store<i32>(RES_CRC, 0);
  store<i32>(RES_CRCLIST, 0);
  store<i32>(RES_CRCMATRIX, 0);
  store<i32>(RES_CRCSTATE, 0);

  let list: usize = core_list_init(alg_size, seed1);
  store<i32>(RES_LIST, <i32>list);
  core_init_matrix(alg_size, seed1 | (seed2 << 16));
  core_init_state(alg_size, seed1, STATE_MEM_BASE);

  let seedcrc: i32 = 0;
  seedcrc = crc16(seed1, seedcrc);
  seedcrc = crc16(seed2, seedcrc);
  seedcrc = crc16(seed3, seedcrc);
  seedcrc = crc16(alg_size, seedcrc);
  store<i32>(RES_SEEDCRC, seedcrc);

  // N = 1 iteration (matches canonical coremark_w3c.wasm run_coremark)
  let c1: i32 = core_bench_list(1);
  let cur_crc: i32 = crcu16(c1, load<i32>(RES_CRC));
  store<i32>(RES_CRC, cur_crc);
  let c2: i32 = core_bench_list(-1);
  cur_crc = crcu16(c2, load<i32>(RES_CRC));
  store<i32>(RES_CRC, cur_crc);
  store<i32>(RES_CRCLIST, cur_crc);

  let crclist: i32 = load<i32>(RES_CRCLIST) & 0xffff;
  let crcmatrix: i32 = load<i32>(RES_CRCMATRIX) & 0xffff;
  let crcstate: i32 = load<i32>(RES_CRCSTATE) & 0xffff;
  seedcrc &= 0xffff;

  if (seedcrc != 0xe9f5 || crclist != 0xe714 || crcmatrix != 0x1fd7 || crcstate != 0x8e3a) {
    return 0;
  }
  return (<u64>seedcrc << 48) | (<u64>crclist << 32) | (<u64>crcmatrix << 16) | <u64>crcstate;
}
