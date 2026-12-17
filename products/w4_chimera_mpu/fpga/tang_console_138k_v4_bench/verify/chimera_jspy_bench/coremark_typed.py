#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Real Python 3 statically-typed port of canonical EEMBC CoreMark 1.0.

Executes UNMODIFIED on host Python 3 (`python3 coremark_typed.py`) producing
exact golden signature 0xE9F5E7141FD78E3A, AND compiles directly via Python
stdlib `ast` (`py2chimera.py`) into:
  - Engine 3 (`python_ast_to_wasm_chimera_hw`): W3C `.wasm` (verified on Node V8)
  - Engine 4 (`python_mpy_pack_chimera_hw`): direct `mpy_nano_v1` MP_BC_* bytecode
"""
from __future__ import annotations

import struct

# Type aliases recognized by both host Python 3 and py2chimera.py AST compiler
i32 = int
u32 = int
u64 = int

# ============================================================================
# Host Python 3 Linear-Memory Runtime Shim (compiled as HW intrinsics by AOT)
# ============================================================================
MEM = bytearray(65536)

STATIC_DATA: dict[int, bytes] = {
    0x4000: b"50121234-874+122",
    0x4010: b"35.54400.1234500-110.700+0.64400",
    0x4030: b"5.500e+3-.123e-2-87e+832+0.6e-12",
    0x4050: b"T0.3e-1F-T.T++Tq1T3.4e4z34.0e-T^",
}


def _host_init_mem() -> None:
    MEM[:] = b"\x00" * 65536
    for addr, blob in STATIC_DATA.items():
        MEM[addr : addr + len(blob)] = blob


def load_u8(addr: i32) -> i32:
    return MEM[addr]


def store_u8(addr: i32, val: i32) -> None:
    MEM[addr] = val & 0xFF


def load_i16(addr: i32) -> i32:
    return struct.unpack_from("<h", MEM, addr)[0]


def store_i16(addr: i32, val: i32) -> None:
    struct.pack_into("<h", MEM, addr, ((val + 32768) & 0xFFFF) - 32768)


def load_i32(addr: i32) -> i32:
    return struct.unpack_from("<i", MEM, addr)[0]


def store_i32(addr: i32, val: i32) -> None:
    struct.pack_into("<i", MEM, addr, ((val + 0x80000000) & 0xFFFFFFFF) - 0x80000000)


def u32_shr(x: i32, s: i32) -> i32:
    return (x & 0xFFFFFFFF) >> (s & 31)


def i32_div(a: i32, b: i32) -> i32:
    return int(a / b)


def i32_rem(a: i32, b: i32) -> i32:
    q = int(a / b)
    return a - q * b


def u64_from_u32(x: i32) -> u64:
    return x & 0xFFFFFFFF


def u64_shl(a: u64, s: u64) -> u64:
    return (a << (s & 63)) & 0xFFFFFFFFFFFFFFFF


def u64_or(a: u64, b: u64) -> u64:
    return (a | b) & 0xFFFFFFFFFFFFFFFF


# ============================================================================
# Canonical CoreMark 1.0 Constants & Linear-Memory Arena Map (0x0400..0x3FFF)
# ============================================================================
STATE_MEM_BASE: i32 = 0x0400
FINAL_CNT_BASE: i32 = 0x0700
TRACK_CNT_BASE: i32 = 0x0720
CURSOR_ADDR: i32 = 0x0740
LIST_HEAD_BASE: i32 = 0x0800
LIST_DATA_BASE: i32 = 0x0A00
SCRATCH_INFO_ADDR: i32 = 0x0B00
SCRATCH_INFO2: i32 = 0x0B08
POOL_NEXT_ADDR: i32 = 0x0B10
POOL_LIMIT_ADDR: i32 = 0x0B14
MAT_A_BASE: i32 = 0x1000
MAT_B_BASE: i32 = 0x1400
MAT_C_BASE: i32 = 0x1800

RES_SEED1: i32 = 0x2000
RES_SEED2: i32 = 0x2004
RES_SEED3: i32 = 0x2008
RES_SIZE: i32 = 0x200C
RES_LIST: i32 = 0x2010
RES_MAT_N: i32 = 0x2014
RES_CRC: i32 = 0x2018
RES_CRCLIST: i32 = 0x201C
RES_CRCMATRIX: i32 = 0x2020
RES_CRCSTATE: i32 = 0x2024
RES_SEEDCRC: i32 = 0x2028

INTPAT_PTR: i32 = 0x4000
FLOATPAT_PTR: i32 = 0x4010
SCIPAT_PTR: i32 = 0x4030
ERRPAT_PTR: i32 = 0x4050

CORE_START: i32 = 0
CORE_INVALID: i32 = 1
CORE_S1: i32 = 2
CORE_S2: i32 = 3
CORE_INT: i32 = 4
CORE_FLOAT: i32 = 5
CORE_EXPONENT: i32 = 6
CORE_SCIENTIFIC: i32 = 7
NUM_CORE_STATES: i32 = 8


def s16(x: i32) -> i32:
    return ((x & 0xFFFF) << 16) >> 16 if False else (((x + 32768) & 0xFFFF) - 32768)


def crcu8(data: i32, crc: i32) -> i32:
    d: i32 = data & 0xFF
    c: i32 = crc & 0xFFFF
    i: i32 = 0
    while i < 8:
        x16: i32 = (d & 1) ^ (c & 1)
        d = d >> 1
        carry: i32 = 0
        if x16 == 1:
            c = c ^ 0x4002
            carry = 1
        c = c >> 1
        if carry != 0:
            c = c | 0x8000
        else:
            c = c & 0x7FFF
        i = i + 1
    return c


def crcu16(newval: i32, crc: i32) -> i32:
    crc = crcu8(newval & 0xFF, crc)
    crc = crcu8((newval >> 8) & 0xFF, crc)
    return crc


def crc16(newval: i32, crc: i32) -> i32:
    return crcu16(newval & 0xFFFF, crc)


def crcu32(newval: i32, crc: i32) -> i32:
    crc = crc16(newval & 0xFFFF, crc)
    crc = crc16(u32_shr(newval, 16) & 0xFFFF, crc)
    return crc


# ============================================================================
# 1. State Machine Benchmark (core_state.c)
# ============================================================================
def core_init_state(size: i32, seed_in: i32, mem: i32) -> None:
    total: i32 = 0
    nxt: i32 = 0
    buf_ptr: i32 = 0
    lim: i32 = size - 1
    seed: i32 = s16(seed_in)
    while (total + nxt + 1) < lim:
        if nxt > 0:
            i: i32 = 0
            while i < nxt:
                store_u8(mem + total + i, load_u8(buf_ptr + i))
                i = i + 1
            store_u8(mem + total + nxt, 44)
            total = total + nxt + 1
        seed = s16(seed + 1)
        pat_idx: i32 = (seed >> 3) & 3
        kind: i32 = seed & 7
        if kind <= 2:
            buf_ptr = INTPAT_PTR + (pat_idx << 2)
            nxt = 4
        elif kind <= 4:
            buf_ptr = FLOATPAT_PTR + (pat_idx << 3)
            nxt = 8
        elif kind <= 6:
            buf_ptr = SCIPAT_PTR + (pat_idx << 3)
            nxt = 8
        else:
            buf_ptr = ERRPAT_PTR + (pat_idx << 3)
            nxt = 8
    while total < size:
        store_u8(mem + total, 0)
        total = total + 1


def inc_cnt(base: i32, st: i32) -> None:
    addr: i32 = base + (st << 2)
    store_i32(addr, load_i32(addr) + 1)


def core_state_transition(mem: i32, cursor_addr: i32, track_base: i32) -> i32:
    idx: i32 = load_i32(cursor_addr)
    state: i32 = CORE_START
    while state != CORE_INVALID:
        ch: i32 = load_u8(mem + idx)
        if ch == 0:
            break
        if ch == 44:
            idx = idx + 1
            break
        is_dig: i32 = 1 if (ch >= 48 and ch <= 57) else 0
        if state == CORE_START:
            if is_dig != 0:
                state = CORE_INT
            elif ch == 43 or ch == 45:
                state = CORE_S1
            elif ch == 46:
                state = CORE_FLOAT
            else:
                state = CORE_INVALID
                inc_cnt(track_base, CORE_INVALID)
            inc_cnt(track_base, CORE_START)
        elif state == CORE_S1:
            if is_dig != 0:
                state = CORE_INT
            elif ch == 46:
                state = CORE_FLOAT
            else:
                state = CORE_INVALID
            inc_cnt(track_base, CORE_S1)
        elif state == CORE_INT:
            if ch == 46:
                state = CORE_FLOAT
                inc_cnt(track_base, CORE_INT)
            elif is_dig == 0:
                state = CORE_INVALID
                inc_cnt(track_base, CORE_INT)
        elif state == CORE_FLOAT:
            if ch == 69 or ch == 101:
                state = CORE_S2
                inc_cnt(track_base, CORE_FLOAT)
            elif is_dig == 0:
                state = CORE_INVALID
                inc_cnt(track_base, CORE_FLOAT)
        elif state == CORE_S2:
            if ch == 43 or ch == 45:
                state = CORE_EXPONENT
            else:
                state = CORE_INVALID
            inc_cnt(track_base, CORE_S2)
        elif state == CORE_EXPONENT:
            if is_dig != 0:
                state = CORE_SCIENTIFIC
            else:
                state = CORE_INVALID
            inc_cnt(track_base, CORE_EXPONENT)
        elif state == CORE_SCIENTIFIC:
            if is_dig == 0:
                state = CORE_INVALID
                inc_cnt(track_base, CORE_INVALID)
        idx = idx + 1
    store_i32(cursor_addr, idx)
    return state


def core_bench_state(blksize: i32, mem: i32, seed1: i32, seed2: i32, step: i32, crc: i32) -> i32:
    i: i32 = 0
    while i < NUM_CORE_STATES:
        store_i32(FINAL_CNT_BASE + (i << 2), 0)
        store_i32(TRACK_CNT_BASE + (i << 2), 0)
        i = i + 1
    s1: i32 = seed1 & 0xFF
    s2: i32 = seed2 & 0xFF

    store_i32(CURSOR_ADDR, 0)
    while load_u8(mem + load_i32(CURSOR_ADDR)) != 0:
        fstate: i32 = core_state_transition(mem, CURSOR_ADDR, TRACK_CNT_BASE)
        inc_cnt(FINAL_CNT_BASE, fstate)
    p: i32 = 0
    while p < blksize:
        v: i32 = load_u8(mem + p)
        if v != 44:
            store_u8(mem + p, (v ^ s1) & 0xFF)
        p = p + step
    store_i32(CURSOR_ADDR, 0)
    while load_u8(mem + load_i32(CURSOR_ADDR)) != 0:
        fstate = core_state_transition(mem, CURSOR_ADDR, TRACK_CNT_BASE)
        inc_cnt(FINAL_CNT_BASE, fstate)
    p = 0
    while p < blksize:
        v = load_u8(mem + p)
        if v != 44:
            store_u8(mem + p, (v ^ s2) & 0xFF)
        p = p + step
    i = 0
    while i < NUM_CORE_STATES:
        crc = crcu32(load_i32(FINAL_CNT_BASE + (i << 2)), crc)
        crc = crcu32(load_i32(TRACK_CNT_BASE + (i << 2)), crc)
        i = i + 1
    return crc


# ============================================================================
# 2. Matrix Manipulation Benchmark (core_matrix.c)
# ============================================================================
def bit_extract(x: i32, frm: i32, to: i32) -> i32:
    return (x >> frm) & (~((-1) << to))


def core_init_matrix(blksize: i32, seed_in: i32) -> i32:
    seed: i32 = seed_in
    if seed == 0:
        seed = 1
    i: i32 = 0
    j: i32 = 0
    while j < blksize:
        i = i + 1
        j = i * i * 8
    n: i32 = i - 1
    nn: i32 = n * n
    k: i32 = 0
    while k < nn:
        store_i16(MAT_A_BASE + (k << 1), 0)
        store_i16(MAT_B_BASE + (k << 1), 0)
        store_i32(MAT_C_BASE + (k << 2), 0)
        k = k + 1
    order: i32 = 1
    i = 0
    while i < n:
        j = 0
        while j < n:
            seed = i32_rem(order * seed, 65536)
            val: i32 = s16(seed + order)
            val = s16(val & 0xFFFF)
            idx: i32 = i * n + j
            store_i16(MAT_B_BASE + (idx << 1), val)
            val = s16(val + order)
            val = s16(val & 0xFF)
            store_i16(MAT_A_BASE + (idx << 1), val)
            order = order + 1
            j = j + 1
        i = i + 1
    store_i32(RES_MAT_N, n)
    return n


def matrix_sum(n: i32, c_base: i32, clipval: i32) -> i32:
    tmp: i32 = 0
    prev: i32 = 0
    ret: i32 = 0
    i: i32 = 0
    while i < n:
        j: i32 = 0
        while j < n:
            cur: i32 = load_i32(c_base + ((i * n + j) << 2))
            tmp = tmp + cur
            if tmp > clipval:
                ret = s16(ret + 10)
                tmp = 0
            else:
                if cur > prev:
                    ret = s16(ret + 1)
            prev = cur
            j = j + 1
        i = i + 1
    return ret


def matrix_mul_const(n: i32, c_base: i32, a_base: i32, val: i32) -> None:
    i: i32 = 0
    while i < n:
        j: i32 = 0
        while j < n:
            idx: i32 = i * n + j
            store_i32(c_base + (idx << 2), load_i16(a_base + (idx << 1)) * val)
            j = j + 1
        i = i + 1


def matrix_add_const(n: i32, a_base: i32, val: i32) -> None:
    i: i32 = 0
    while i < n:
        j: i32 = 0
        while j < n:
            idx: i32 = i * n + j
            store_i16(a_base + (idx << 1), s16(load_i16(a_base + (idx << 1)) + val))
            j = j + 1
        i = i + 1


def matrix_mul_vect(n: i32, c_base: i32, a_base: i32, b_base: i32) -> None:
    i: i32 = 0
    while i < n:
        acc: i32 = 0
        j: i32 = 0
        while j < n:
            acc = acc + load_i16(a_base + ((i * n + j) << 1)) * load_i16(b_base + (j << 1))
            j = j + 1
        store_i32(c_base + (i << 2), acc)
        i = i + 1


def matrix_mul_matrix(n: i32, c_base: i32, a_base: i32, b_base: i32) -> None:
    i: i32 = 0
    while i < n:
        j: i32 = 0
        while j < n:
            acc: i32 = 0
            k: i32 = 0
            while k < n:
                acc = acc + load_i16(a_base + ((i * n + k) << 1)) * load_i16(b_base + ((k * n + j) << 1))
                k = k + 1
            store_i32(c_base + ((i * n + j) << 2), acc)
            j = j + 1
        i = i + 1


def matrix_mul_matrix_bitextract(n: i32, c_base: i32, a_base: i32, b_base: i32) -> None:
    i: i32 = 0
    while i < n:
        j: i32 = 0
        while j < n:
            acc: i32 = 0
            k: i32 = 0
            while k < n:
                tmp: i32 = load_i16(a_base + ((i * n + k) << 1)) * load_i16(b_base + ((k * n + j) << 1))
                acc = acc + bit_extract(tmp, 2, 4) * bit_extract(tmp, 5, 7)
                k = k + 1
            store_i32(c_base + ((i * n + j) << 2), acc)
            j = j + 1
        i = i + 1


def matrix_test(n: i32, c_base: i32, a_base: i32, b_base: i32, val: i32) -> i32:
    crc: i32 = 0
    clipval: i32 = s16(0xF000 | val)
    matrix_add_const(n, a_base, val)
    matrix_mul_const(n, c_base, a_base, val)
    crc = crc16(matrix_sum(n, c_base, clipval), crc)
    matrix_mul_vect(n, c_base, a_base, b_base)
    crc = crc16(matrix_sum(n, c_base, clipval), crc)
    matrix_mul_matrix(n, c_base, a_base, b_base)
    crc = crc16(matrix_sum(n, c_base, clipval), crc)
    matrix_mul_matrix_bitextract(n, c_base, a_base, b_base)
    crc = crc16(matrix_sum(n, c_base, clipval), crc)
    matrix_add_const(n, a_base, s16(0 - val))
    return s16(crc)


def core_bench_matrix(seed: i32, crc: i32) -> i32:
    return crc16(matrix_test(load_i32(RES_MAT_N), MAT_C_BASE, MAT_A_BASE, MAT_B_BASE, s16(seed)), crc)


# ============================================================================
# 3. Linked-List Benchmark (core_list_join.c)
# ============================================================================
def calc_func(info: i32, has_res: i32) -> i32:
    data: i32 = load_i16(info)
    optype: i32 = (data >> 7) & 1
    if optype != 0:
        return data & 0x7F
    flag: i32 = data & 7
    dtype: i32 = (data >> 3) & 0xF
    dtype = dtype | (dtype << 4)
    retval: i32 = 0
    if flag == 0:
        if dtype < 0x22:
            dtype = 0x22
        retval = s16(core_bench_state(
            load_i32(RES_SIZE), STATE_MEM_BASE,
            load_i32(RES_SEED1), load_i32(RES_SEED2), dtype, load_i32(RES_CRC)
        ))
        if load_i32(RES_CRCSTATE) == 0:
            store_i32(RES_CRCSTATE, retval & 0xFFFF)
    elif flag == 1:
        retval = s16(core_bench_matrix(dtype, load_i32(RES_CRC)))
        if load_i32(RES_CRCMATRIX) == 0:
            store_i32(RES_CRCMATRIX, retval & 0xFFFF)
    else:
        retval = data
    if has_res != 0:
        store_i32(RES_CRC, crcu16(retval & 0xFFFF, load_i32(RES_CRC)))
    retval = retval & 0x7F
    store_i16(info, s16((data & 0xFF00) | 0x80 | retval))
    return retval


def cmp_complex(a: i32, b: i32) -> i32:
    v1: i32 = calc_func(a, 1)
    v2: i32 = calc_func(b, 1)
    return v1 - v2


def cmp_idx(a: i32, b: i32, has_res: i32) -> i32:
    if has_res == 0:
        da: i32 = load_i16(a)
        db: i32 = load_i16(b)
        store_i16(a, s16((da & 0xFF00) | (0xFF & (da >> 8))))
        store_i16(b, s16((db & 0xFF00) | (0xFF & (db >> 8))))
    return load_i16(a + 2) - load_i16(b + 2)


def core_list_insert_new(insert_point: i32, info_src: i32) -> i32:
    idx: i32 = load_i32(POOL_NEXT_ADDR)
    limit: i32 = load_i32(POOL_LIMIT_ADDR)
    if (idx + 1) >= limit:
        return 0
    newitem: i32 = LIST_HEAD_BASE + (idx << 3)
    newinfo: i32 = LIST_DATA_BASE + (idx << 2)
    store_i32(POOL_NEXT_ADDR, idx + 1)
    store_i16(newinfo, load_i16(info_src))
    store_i16(newinfo + 2, load_i16(info_src + 2))
    store_i32(newitem, load_i32(insert_point))
    store_i32(newitem + 4, newinfo)
    store_i32(insert_point, newitem)
    return newitem


def core_list_remove(item: i32) -> i32:
    ret: i32 = load_i32(item)
    tmp: i32 = load_i32(item + 4)
    store_i32(item + 4, load_i32(ret + 4))
    store_i32(ret + 4, tmp)
    store_i32(item, load_i32(ret))
    store_i32(ret, 0)
    return ret


def core_list_undo_remove(item_removed: i32, item_modified: i32) -> i32:
    tmp: i32 = load_i32(item_removed + 4)
    store_i32(item_removed + 4, load_i32(item_modified + 4))
    store_i32(item_modified + 4, tmp)
    store_i32(item_removed, load_i32(item_modified))
    store_i32(item_modified, item_removed)
    return item_removed


def core_list_find(lst: i32, info: i32) -> i32:
    target_idx: i32 = load_i16(info + 2)
    if target_idx >= 0:
        while lst != 0 and load_i16(load_i32(lst + 4) + 2) != target_idx:
            lst = load_i32(lst)
        return lst
    else:
        target_d: i32 = load_i16(info)
        while lst != 0 and (load_i16(load_i32(lst + 4)) & 0xFF) != target_d:
            lst = load_i32(lst)
        return lst


def core_list_reverse(lst: i32) -> i32:
    nxt: i32 = 0
    while lst != 0:
        tmp: i32 = load_i32(lst)
        store_i32(lst, nxt)
        nxt = lst
        lst = tmp
    return nxt


def core_list_mergesort(lst: i32, use_complex: i32) -> i32:
    insize: i32 = 1
    while 1:
        p: i32 = lst
        lst = 0
        tail: i32 = 0
        nmerges: i32 = 0
        while p != 0:
            nmerges = nmerges + 1
            q: i32 = p
            psize: i32 = 0
            i: i32 = 0
            while i < insize:
                psize = psize + 1
                q = load_i32(q)
                if q == 0:
                    break
                i = i + 1
            qsize: i32 = insize
            while psize > 0 or (qsize > 0 and q != 0):
                e: i32 = 0
                if psize == 0:
                    e = q
                    q = load_i32(q)
                    qsize = qsize - 1
                elif qsize == 0 or q == 0:
                    e = p
                    p = load_i32(p)
                    psize = psize - 1
                else:
                    c: i32 = 0
                    if use_complex != 0:
                        c = cmp_complex(load_i32(p + 4), load_i32(q + 4))
                    else:
                        c = cmp_idx(load_i32(p + 4), load_i32(q + 4), 0)
                    if c <= 0:
                        e = p
                        p = load_i32(p)
                        psize = psize - 1
                    else:
                        e = q
                        q = load_i32(q)
                        qsize = qsize - 1
                if tail != 0:
                    store_i32(tail, e)
                else:
                    lst = e
                tail = e
            p = q
        store_i32(tail, 0)
        if nmerges <= 1:
            return lst
        insize = insize << 1
    return lst


def core_list_init(blksize: i32, seed: i32) -> i32:
    size: i32 = i32_div(blksize, 20) - 2
    store_i32(POOL_NEXT_ADDR, 1)
    store_i32(POOL_LIMIT_ADDR, size)

    lst: i32 = LIST_HEAD_BASE
    info0: i32 = LIST_DATA_BASE
    store_i32(lst, 0)
    store_i32(lst + 4, info0)
    store_i16(info0 + 2, 0)
    store_i16(info0, s16(0x8080))

    store_i16(SCRATCH_INFO_ADDR + 2, 0x7FFF)
    store_i16(SCRATCH_INFO_ADDR, s16(0xFFFF))
    core_list_insert_new(lst, SCRATCH_INFO_ADDR)

    i: i32 = 0
    while i < size:
        datpat: i32 = ((seed ^ i) & 0xFFFF) & 0xF
        dat: i32 = (datpat << 3) | (i & 7)
        store_i16(SCRATCH_INFO_ADDR, s16((dat << 8) | dat))
        core_list_insert_new(lst, SCRATCH_INFO_ADDR)
        i = i + 1

    finder: i32 = load_i32(lst)
    thresh: i32 = i32_div(size, 5)
    i = 1
    while load_i32(finder) != 0:
        if i < thresh:
            store_i16(load_i32(finder + 4) + 2, s16(i))
            i = i + 1
        else:
            pat: i32 = (i ^ seed) & 0xFFFF
            i = i + 1
            store_i16(load_i32(finder + 4) + 2, s16(0x3FFF & (((i & 7) << 8) | pat)))
        finder = load_i32(finder)
    lst = core_list_mergesort(lst, 0)
    return lst


def core_bench_list(finder_idx: i32) -> i32:
    retval: i32 = 0
    found: i32 = 0
    missed: i32 = 0
    lst: i32 = load_i32(RES_LIST)
    find_num: i32 = load_i32(RES_SEED3)
    store_i16(SCRATCH_INFO2, 0)
    store_i16(SCRATCH_INFO2 + 2, s16(finder_idx))

    i: i32 = 0
    while i < find_num:
        store_i16(SCRATCH_INFO2, s16(i & 0xFF))
        this_find: i32 = core_list_find(lst, SCRATCH_INFO2)
        lst = core_list_reverse(lst)
        if this_find == 0:
            missed = (missed + 1) & 0xFFFF
            retval = (retval + ((load_i16(load_i32(load_i32(lst) + 4)) >> 8) & 1)) & 0xFFFF
        else:
            found = (found + 1) & 0xFFFF
            d16: i32 = load_i16(load_i32(this_find + 4))
            if (d16 & 1) != 0:
                retval = (retval + ((d16 >> 9) & 1)) & 0xFFFF
            if load_i32(this_find) != 0:
                fnd: i32 = load_i32(this_find)
                store_i32(this_find, load_i32(fnd))
                store_i32(fnd, load_i32(lst))
                store_i32(lst, fnd)
        cur_idx: i32 = load_i16(SCRATCH_INFO2 + 2)
        if cur_idx >= 0:
            store_i16(SCRATCH_INFO2 + 2, s16(cur_idx + 1))
        i = i + 1

    retval = (retval + found * 4 - missed) & 0xFFFF
    if finder_idx > 0:
        lst = core_list_mergesort(lst, 1)
    remover: i32 = core_list_remove(load_i32(lst))
    finder: i32 = core_list_find(lst, SCRATCH_INFO2)
    if finder == 0:
        finder = load_i32(lst)
    while finder != 0:
        retval = crc16(load_i16(load_i32(lst + 4)), retval)
        finder = load_i32(finder)
    remover = core_list_undo_remove(remover, load_i32(lst))
    lst = core_list_mergesort(lst, 0)
    finder = load_i32(lst)
    while finder != 0:
        retval = crc16(load_i16(load_i32(lst + 4)), retval)
        finder = load_i32(finder)
    store_i32(RES_LIST, lst)
    return retval


def run_coremark() -> u64:
    total_size: i32 = 2000
    alg_size: i32 = i32_div(total_size, 3)
    seed1: i32 = 0
    seed2: i32 = 0
    seed3: i32 = 0x66

    store_i32(RES_SEED1, seed1)
    store_i32(RES_SEED2, seed2)
    store_i32(RES_SEED3, seed3)
    store_i32(RES_SIZE, alg_size)
    store_i32(RES_CRC, 0)
    store_i32(RES_CRCLIST, 0)
    store_i32(RES_CRCMATRIX, 0)
    store_i32(RES_CRCSTATE, 0)

    lst: i32 = core_list_init(alg_size, seed1)
    store_i32(RES_LIST, lst)
    core_init_matrix(alg_size, seed1 | (seed2 << 16))
    core_init_state(alg_size, seed1, STATE_MEM_BASE)

    seedcrc: i32 = 0
    seedcrc = crc16(seed1, seedcrc)
    seedcrc = crc16(seed2, seedcrc)
    seedcrc = crc16(seed3, seedcrc)
    seedcrc = crc16(alg_size, seedcrc)
    store_i32(RES_SEEDCRC, seedcrc)

    c1: i32 = core_bench_list(1)
    cur_crc: i32 = crcu16(c1, load_i32(RES_CRC))
    store_i32(RES_CRC, cur_crc)
    c2: i32 = core_bench_list(-1)
    cur_crc = crcu16(c2, load_i32(RES_CRC))
    store_i32(RES_CRC, cur_crc)
    store_i32(RES_CRCLIST, cur_crc)

    crclist: i32 = load_i32(RES_CRCLIST) & 0xFFFF
    crcmatrix: i32 = load_i32(RES_CRCMATRIX) & 0xFFFF
    crcstate: i32 = load_i32(RES_CRCSTATE) & 0xFFFF
    seedcrc = seedcrc & 0xFFFF

    if seedcrc != 0xE9F5 or crclist != 0xE714 or crcmatrix != 0x1FD7 or crcstate != 0x8E3A:
        return u64_from_u32(0)

    sig: u64 = u64_shl(u64_from_u32(seedcrc), u64_from_u32(48))
    sig = u64_or(sig, u64_shl(u64_from_u32(crclist), u64_from_u32(32)))
    sig = u64_or(sig, u64_shl(u64_from_u32(crcmatrix), u64_from_u32(16)))
    sig = u64_or(sig, u64_from_u32(crcstate))
    return sig


if __name__ == "__main__":
    _host_init_mem()
    got = run_coremark()
    print(f"COREMARK_PY_SIG=0x{got:016X} PASS={got == 0xE9F5E7141FD78E3A}")
    assert got == 0xE9F5E7141FD78E3A, f"Expected 0xE9F5E7141FD78E3A, got 0x{got:016X}"
