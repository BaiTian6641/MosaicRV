// SPDX-License-Identifier: Apache-2.0
// Faithful ES5.1 JavaScript port of EEMBC CoreMark 1.0
// Seeds: (0, 0, 0x66), TOTAL_DATA_SIZE = 2000 (size = 666 per algorithm)
// All 3 real algorithms: Linked-List (find/reverse/mergesort/remove/undo),
// 16-bit Matrix (add/mul_const/mul_vect/mul_matrix/bitextract/sum), and
// Moore FSM State Machine + CRC16 -> Exact Golden 0xE9F5E7141FD78E3A.

function s16(x) {
  return (x << 16) >> 16;
}

function u16(x) {
  return x & 0xffff;
}

function crcu8(data, crc) {
  var i = 0;
  var x16 = 0;
  var carry = 0;
  data = data & 0xff;
  crc = crc & 0xffff;
  for (i = 0; i < 8; i++) {
    x16 = (data & 1) ^ (crc & 1);
    data >>= 1;
    if (x16 === 1) {
      crc ^= 0x4002;
      carry = 1;
    } else {
      carry = 0;
    }
    crc >>= 1;
    if (carry) {
      crc |= 0x8000;
    } else {
      crc &= 0x7fff;
    }
  }
  return crc;
}

function crcu16(newval, crc) {
  crc = crcu8(newval & 0xff, crc);
  crc = crcu8((newval >> 8) & 0xff, crc);
  return crc;
}

function crc16(newval, crc) {
  return crcu16(newval & 0xffff, crc);
}

function crcu32(newval, crc) {
  crc = crc16(newval & 0xffff, crc);
  crc = crc16((newval >>> 16) & 0xffff, crc);
  return crc;
}

// ============================================================================
// 1. State Machine Benchmark (core_state.c)
// ============================================================================
var CORE_START = 0;
var CORE_INVALID = 1;
var CORE_S1 = 2;
var CORE_S2 = 3;
var CORE_INT = 4;
var CORE_FLOAT = 5;
var CORE_EXPONENT = 6;
var CORE_SCIENTIFIC = 7;
var NUM_CORE_STATES = 8;

var INTPAT = ["5012", "1234", "-874", "+122"];
var FLOATPAT = ["35.54400", ".1234500", "-110.700", "+0.64400"];
var SCIPAT = ["5.500e+3", "-.123e-2", "-87e+832", "+0.6e-12"];
var ERRPAT = ["T0.3e-1F", "-T.T++Tq", "1T3.4e4z", "34.0e-T^"];

function core_init_state(size, seed, mem) {
  var total = 0;
  var next = 0;
  var i = 0;
  var buf = "";
  var lim = size - 1;
  seed = s16(seed);
  while ((total + next + 1) < lim) {
    if (next > 0) {
      for (i = 0; i < next; i++) {
        mem[total + i] = buf.charCodeAt(i);
      }
      mem[total + i] = 44; // ','
      total += next + 1;
    }
    seed = s16(seed + 1);
    switch (seed & 0x7) {
      case 0:
      case 1:
      case 2:
        buf = INTPAT[(seed >> 3) & 0x3];
        next = 4;
        break;
      case 3:
      case 4:
        buf = FLOATPAT[(seed >> 3) & 0x3];
        next = 8;
        break;
      case 5:
      case 6:
        buf = SCIPAT[(seed >> 3) & 0x3];
        next = 8;
        break;
      case 7:
        buf = ERRPAT[(seed >> 3) & 0x3];
        next = 8;
        break;
      default:
        break;
    }
  }
  while (total < size) {
    mem[total] = 0;
    total++;
  }
}

function ee_isdigit(c) {
  return (c >= 48 && c <= 57) ? 1 : 0;
}

function core_state_transition(mem, cursor, transition_count) {
  var idx = cursor.p;
  var state = CORE_START;
  var ch = 0;
  for (; mem[idx] !== 0 && state !== CORE_INVALID; idx++) {
    ch = mem[idx];
    if (ch === 44) { // ','
      idx++;
      break;
    }
    switch (state) {
      case CORE_START:
        if (ee_isdigit(ch)) {
          state = CORE_INT;
        } else if (ch === 43 || ch === 45) { // '+' or '-'
          state = CORE_S1;
        } else if (ch === 46) { // '.'
          state = CORE_FLOAT;
        } else {
          state = CORE_INVALID;
          transition_count[CORE_INVALID]++;
        }
        transition_count[CORE_START]++;
        break;
      case CORE_S1:
        if (ee_isdigit(ch)) {
          state = CORE_INT;
          transition_count[CORE_S1]++;
        } else if (ch === 46) {
          state = CORE_FLOAT;
          transition_count[CORE_S1]++;
        } else {
          state = CORE_INVALID;
          transition_count[CORE_S1]++;
        }
        break;
      case CORE_INT:
        if (ch === 46) {
          state = CORE_FLOAT;
          transition_count[CORE_INT]++;
        } else if (!ee_isdigit(ch)) {
          state = CORE_INVALID;
          transition_count[CORE_INT]++;
        }
        break;
      case CORE_FLOAT:
        if (ch === 69 || ch === 101) { // 'E' or 'e'
          state = CORE_S2;
          transition_count[CORE_FLOAT]++;
        } else if (!ee_isdigit(ch)) {
          state = CORE_INVALID;
          transition_count[CORE_FLOAT]++;
        }
        break;
      case CORE_S2:
        if (ch === 43 || ch === 45) {
          state = CORE_EXPONENT;
          transition_count[CORE_S2]++;
        } else {
          state = CORE_INVALID;
          transition_count[CORE_S2]++;
        }
        break;
      case CORE_EXPONENT:
        if (ee_isdigit(ch)) {
          state = CORE_SCIENTIFIC;
          transition_count[CORE_EXPONENT]++;
        } else {
          state = CORE_INVALID;
          transition_count[CORE_EXPONENT]++;
        }
        break;
      case CORE_SCIENTIFIC:
        if (!ee_isdigit(ch)) {
          state = CORE_INVALID;
          transition_count[CORE_INVALID]++;
        }
        break;
      default:
        break;
    }
  }
  cursor.p = idx;
  return state;
}

function core_bench_state(blksize, mem, seed1, seed2, step, crc) {
  var final_counts = [0, 0, 0, 0, 0, 0, 0, 0];
  var track_counts = [0, 0, 0, 0, 0, 0, 0, 0];
  var cursor = { p: 0 };
  var p = 0;
  var i = 0;
  var fstate = 0;
  var s1 = seed1 & 0xff;
  var s2 = seed2 & 0xff;

  while (mem[cursor.p] !== 0) {
    fstate = core_state_transition(mem, cursor, track_counts);
    final_counts[fstate]++;
  }
  p = 0;
  while (p < blksize) {
    if (mem[p] !== 44) {
      mem[p] = (mem[p] ^ s1) & 0xff;
    }
    p += step;
  }
  cursor.p = 0;
  while (mem[cursor.p] !== 0) {
    fstate = core_state_transition(mem, cursor, track_counts);
    final_counts[fstate]++;
  }
  p = 0;
  while (p < blksize) {
    if (mem[p] !== 44) {
      mem[p] = (mem[p] ^ s2) & 0xff;
    }
    p += step;
  }
  for (i = 0; i < NUM_CORE_STATES; i++) {
    crc = crcu32(final_counts[i], crc);
    crc = crcu32(track_counts[i], crc);
  }
  return crc;
}

// ============================================================================
// 2. Matrix Manipulation Benchmark (core_matrix.c)
// ============================================================================
function matrix_clip(x, y) {
  return s16(y ? (x & 0x0ff) : (x & 0x0ffff));
}

function matrix_big(x) {
  return s16(0xf000 | x);
}

function bit_extract(x, from, to) {
  return (x >> from) & (~(0xffffffff << to));
}

function core_init_matrix(blksize, seed, p) {
  var N = 0;
  var order = 1;
  var val = 0;
  var i = 0;
  var j = 0;
  seed = seed | 0;
  if (seed === 0) {
    seed = 1;
  }
  while (j < blksize) {
    i++;
    j = i * i * 2 * 4;
  }
  N = i - 1;
  var NN = N * N;
  var A = new Array(NN);
  var B = new Array(NN);
  var C = new Array(NN);
  for (i = 0; i < NN; i++) {
    A[i] = 0;
    B[i] = 0;
    C[i] = 0;
  }
  for (i = 0; i < N; i++) {
    for (j = 0; j < N; j++) {
      seed = ((order * seed) | 0) % 65536;
      val = s16(seed + order);
      val = matrix_clip(val, 0);
      B[i * N + j] = val;
      val = s16(val + order);
      val = matrix_clip(val, 1);
      A[i * N + j] = val;
      order++;
    }
  }
  p.A = A;
  p.B = B;
  p.C = C;
  p.N = N;
  return N;
}

function matrix_sum(N, C, clipval) {
  var tmp = 0;
  var prev = 0;
  var cur = 0;
  var ret = 0;
  var i = 0;
  var j = 0;
  for (i = 0; i < N; i++) {
    for (j = 0; j < N; j++) {
      cur = C[i * N + j];
      tmp = (tmp + cur) | 0;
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

function matrix_mul_const(N, C, A, val) {
  var i = 0;
  var j = 0;
  for (i = 0; i < N; i++) {
    for (j = 0; j < N; j++) {
      C[i * N + j] = (A[i * N + j] * val) | 0;
    }
  }
}

function matrix_add_const(N, A, val) {
  var i = 0;
  var j = 0;
  for (i = 0; i < N; i++) {
    for (j = 0; j < N; j++) {
      A[i * N + j] = s16(A[i * N + j] + val);
    }
  }
}

function matrix_mul_vect(N, C, A, B) {
  var i = 0;
  var j = 0;
  var acc = 0;
  for (i = 0; i < N; i++) {
    acc = 0;
    for (j = 0; j < N; j++) {
      acc = (acc + ((A[i * N + j] * B[j]) | 0)) | 0;
    }
    C[i] = acc;
  }
}

function matrix_mul_matrix(N, C, A, B) {
  var i = 0;
  var j = 0;
  var k = 0;
  var acc = 0;
  for (i = 0; i < N; i++) {
    for (j = 0; j < N; j++) {
      acc = 0;
      for (k = 0; k < N; k++) {
        acc = (acc + ((A[i * N + k] * B[k * N + j]) | 0)) | 0;
      }
      C[i * N + j] = acc;
    }
  }
}

function matrix_mul_matrix_bitextract(N, C, A, B) {
  var i = 0;
  var j = 0;
  var k = 0;
  var acc = 0;
  var tmp = 0;
  for (i = 0; i < N; i++) {
    for (j = 0; j < N; j++) {
      acc = 0;
      for (k = 0; k < N; k++) {
        tmp = (A[i * N + k] * B[k * N + j]) | 0;
        acc = (acc + ((bit_extract(tmp, 2, 4) * bit_extract(tmp, 5, 7)) | 0)) | 0;
      }
      C[i * N + j] = acc;
    }
  }
}

function matrix_test(N, C, A, B, val) {
  var crc = 0;
  var clipval = matrix_big(val);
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

function core_bench_matrix(p, seed, crc) {
  return crc16(matrix_test(p.N, p.C, p.A, p.B, s16(seed)), crc);
}

// ============================================================================
// 3. Linked-List Benchmark (core_list_join.c)
// ============================================================================
function calc_func(info, res) {
  var data = info.data16;
  var retval = 0;
  var optype = (data >> 7) & 1;
  if (optype) {
    return data & 0x007f;
  } else {
    var flag = data & 0x7;
    var dtype = (data >> 3) & 0xf;
    dtype |= dtype << 4;
    switch (flag) {
      case 0:
        if (dtype < 0x22) {
          dtype = 0x22;
        }
        retval = s16(core_bench_state(res.size, res.state_mem, res.seed1, res.seed2, dtype, res.crc));
        if (res.crcstate === 0) {
          res.crcstate = u16(retval);
        }
        break;
      case 1:
        retval = s16(core_bench_matrix(res.mat, dtype, res.crc));
        if (res.crcmatrix === 0) {
          res.crcmatrix = u16(retval);
        }
        break;
      default:
        retval = data;
        break;
    }
    res.crc = crcu16(u16(retval), res.crc);
    retval = retval & 0x007f;
    info.data16 = s16((data & 0xff00) | 0x0080 | retval);
    return retval;
  }
}

function cmp_complex(a, b, res) {
  var val1 = calc_func(a, res);
  var val2 = calc_func(b, res);
  return val1 - val2;
}

function cmp_idx(a, b, res) {
  if (res === null) {
    a.data16 = s16((a.data16 & 0xff00) | (0x00ff & (a.data16 >> 8)));
    b.data16 = s16((b.data16 & 0xff00) | (0x00ff & (b.data16 >> 8)));
  }
  return a.idx - b.idx;
}

function core_list_insert_new(insert_point, info, pool) {
  if ((pool.next_node + 1) >= pool.limit) {
    return null;
  }
  var newitem = {
    next: insert_point.next,
    info: { data16: info.data16, idx: info.idx }
  };
  pool.next_node++;
  insert_point.next = newitem;
  return newitem;
}

function core_list_remove(item) {
  var ret = item.next;
  var tmp = item.info;
  item.info = ret.info;
  ret.info = tmp;
  item.next = ret.next;
  ret.next = null;
  return ret;
}

function core_list_undo_remove(item_removed, item_modified) {
  var tmp = item_removed.info;
  item_removed.info = item_modified.info;
  item_modified.info = tmp;
  item_removed.next = item_modified.next;
  item_modified.next = item_removed;
  return item_removed;
}

function core_list_find(list, info) {
  if (info.idx >= 0) {
    while (list !== null && list.info.idx !== info.idx) {
      list = list.next;
    }
    return list;
  } else {
    while (list !== null && (list.info.data16 & 0xff) !== info.data16) {
      list = list.next;
    }
    return list;
  }
}

function core_list_reverse(list) {
  var next = null;
  var tmp = null;
  while (list !== null) {
    tmp = list.next;
    list.next = next;
    next = list;
    list = tmp;
  }
  return next;
}

function core_list_mergesort(list, cmp, res) {
  var p = null;
  var q = null;
  var e = null;
  var tail = null;
  var insize = 1;
  var nmerges = 0;
  var psize = 0;
  var qsize = 0;
  var i = 0;

  while (true) {
    p = list;
    list = null;
    tail = null;
    nmerges = 0;
    while (p !== null) {
      nmerges++;
      q = p;
      psize = 0;
      for (i = 0; i < insize; i++) {
        psize++;
        q = q.next;
        if (q === null) {
          break;
        }
      }
      qsize = insize;
      while (psize > 0 || (qsize > 0 && q !== null)) {
        if (psize === 0) {
          e = q;
          q = q.next;
          qsize--;
        } else if (qsize === 0 || q === null) {
          e = p;
          p = p.next;
          psize--;
        } else if (cmp(p.info, q.info, res) <= 0) {
          e = p;
          p = p.next;
          psize--;
        } else {
          e = q;
          q = q.next;
          qsize--;
        }
        if (tail !== null) {
          tail.next = e;
        } else {
          list = e;
        }
        tail = e;
      }
      p = q;
    }
    tail.next = null;
    if (nmerges <= 1) {
      return list;
    }
    insize *= 2;
  }
}

function core_list_init(blksize, seed) {
  var per_item = 16 + 4;
  var size = ((blksize / per_item) | 0) - 2;
  var pool = { next_node: 1, limit: size };
  var list = {
    next: null,
    info: { idx: 0x0000, data16: s16(0x8080) }
  };
  var info = { idx: 0x7fff, data16: s16(0xffff) };
  core_list_insert_new(list, info, pool);

  var i = 0;
  var datpat = 0;
  var dat = 0;
  for (i = 0; i < size; i++) {
    datpat = u16(seed ^ i) & 0xf;
    dat = (datpat << 3) | (i & 0x7);
    info.data16 = s16((dat << 8) | dat);
    core_list_insert_new(list, info, pool);
  }
  var finder = list.next;
  var thresh = (size / 5) | 0;
  i = 1;
  while (finder.next !== null) {
    if (i < thresh) {
      finder.info.idx = s16(i++);
    } else {
      var pat = u16((i++) ^ seed);
      finder.info.idx = s16(0x3fff & (((i & 0x07) << 8) | pat));
    }
    finder = finder.next;
  }
  list = core_list_mergesort(list, cmp_idx, null);
  return list;
}

function core_bench_list(res, finder_idx) {
  var retval = 0;
  var found = 0;
  var missed = 0;
  var list = res.list;
  var find_num = res.seed3;
  var this_find = null;
  var finder = null;
  var remover = null;
  var info = { data16: 0, idx: s16(finder_idx) };
  var i = 0;

  for (i = 0; i < find_num; i++) {
    info.data16 = s16(i & 0xff);
    this_find = core_list_find(list, info);
    list = core_list_reverse(list);
    if (this_find === null) {
      missed = u16(missed + 1);
      retval = u16(retval + ((list.next.info.data16 >> 8) & 1));
    } else {
      found = u16(found + 1);
      if (this_find.info.data16 & 0x1) {
        retval = u16(retval + ((this_find.info.data16 >> 9) & 1));
      }
      if (this_find.next !== null) {
        finder = this_find.next;
        this_find.next = finder.next;
        finder.next = list.next;
        list.next = finder;
      }
    }
    if (info.idx >= 0) {
      info.idx = s16(info.idx + 1);
    }
  }
  retval = u16(retval + found * 4 - missed);
  if (finder_idx > 0) {
    list = core_list_mergesort(list, cmp_complex, res);
  }
  remover = core_list_remove(list.next);
  finder = core_list_find(list, info);
  if (finder === null) {
    finder = list.next;
  }
  while (finder !== null) {
    retval = crc16(list.info.data16, retval);
    finder = finder.next;
  }
  remover = core_list_undo_remove(remover, list.next);
  list = core_list_mergesort(list, cmp_idx, null);
  finder = list.next;
  while (finder !== null) {
    retval = crc16(list.info.data16, retval);
    finder = finder.next;
  }
  return retval;
}

// ============================================================================
// 4. CoreMark 1.0 Setup & Timed Iterate Driver
// ============================================================================
var g_cm_res = null;
var g_cm_seedcrc = 0;

function coremark_setup(iterations) {
  var total_size = 2000;
  var alg_size = (total_size / 3) | 0; // 666
  var seed1 = 0;
  var seed2 = 0;
  var seed3 = 0x66;
  var state_mem = new Array(alg_size);
  var i = 0;
  for (i = 0; i < alg_size; i++) {
    state_mem[i] = 0;
  }
  var res = {
    seed1: seed1,
    seed2: seed2,
    seed3: seed3,
    size: alg_size,
    iterations: iterations,
    list: null,
    mat: { N: 0, A: null, B: null, C: null },
    state_mem: state_mem,
    crc: 0,
    crclist: 0,
    crcmatrix: 0,
    crcstate: 0
  };
  res.list = core_list_init(alg_size, seed1);
  core_init_matrix(alg_size, seed1 | (seed2 << 16), res.mat);
  core_init_state(alg_size, seed1, res.state_mem);

  var seedcrc = 0;
  seedcrc = crc16(seed1, seedcrc);
  seedcrc = crc16(seed2, seedcrc);
  seedcrc = crc16(seed3, seedcrc);
  seedcrc = crc16(alg_size, seedcrc);

  g_cm_res = res;
  g_cm_seedcrc = seedcrc;
  return seedcrc;
}

function coremark_iterate() {
  var res = g_cm_res;
  var i = 0;
  var crc = 0;
  var iters = res.iterations;
  res.crc = 0;
  res.crclist = 0;
  res.crcmatrix = 0;
  res.crcstate = 0;
  for (i = 0; i < iters; i++) {
    crc = core_bench_list(res, 1);
    res.crc = crcu16(crc, res.crc);
    crc = core_bench_list(res, -1);
    res.crc = crcu16(crc, res.crc);
    if (i === 0) {
      res.crclist = res.crc;
    }
  }
  return res.crc;
}

function coremark_sig_hi() {
  return (((g_cm_seedcrc & 0xffff) << 16) | (g_cm_res.crclist & 0xffff)) >>> 0;
}

function coremark_sig_lo() {
  return (((g_cm_res.crcmatrix & 0xffff) << 16) | (g_cm_res.crcstate & 0xffff)) >>> 0;
}

function hex8(v) {
  var h = (v >>> 0).toString(16).toUpperCase();
  while (h.length < 8) {
    h = "0" + h;
  }
  return h;
}

function coremark_run(iterations) {
  coremark_setup(iterations);
  coremark_iterate();
  if (g_cm_seedcrc !== 0xe9f5 || g_cm_res.crclist !== 0xe714 ||
      g_cm_res.crcmatrix !== 0x1fd7 || g_cm_res.crcstate !== 0x8e3a ||
      (iterations === 1 && g_cm_res.crc !== 0xe714)) {
    return "0000000000000000";
  }
  return hex8(coremark_sig_hi()) + hex8(coremark_sig_lo());
}

if (typeof process !== "undefined" && typeof console !== "undefined") {
  var sig = coremark_run(1);
  console.log("COREMARK_JS_SIG=0x" + sig + " PASS=" + (sig === "E9F5E7141FD78E3A"));
  if (sig !== "E9F5E7141FD78E3A") {
    process.exit(1);
  }
}
