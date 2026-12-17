# SPDX-License-Identifier: Apache-2.0
# Bit-exact EEMBC CoreMark 1.0 in Pure Python (CPython 3 & MicroPython compatible)
# Reference: tests/benchmarks/vendor/coremark/{core_main,core_list_join,core_matrix,core_state,core_util}.c
# Parameters: seed1=0, seed2=0, seed3=0x66, TOTAL_DATA_SIZE=2000 (blksize=666 per algorithm)
# Golden 64-bit signature: (seedcrc << 48) | (crclist << 32) | (crcmatrix << 16) | crcstate
#   seedcrc   = 0xE9F5
#   crclist   = 0xE714
#   crcmatrix = 0x1FD7
#   crcstate  = 0x8E3A
#   golden    = 0xE9F5E7141FD78E3A

ID_LIST = 1
ID_MATRIX = 2
ID_STATE = 4
ALL_ALGORITHMS_MASK = 7

CORE_START = 0
CORE_INVALID = 1
CORE_S1 = 2
CORE_S2 = 3
CORE_INT = 4
CORE_FLOAT = 5
CORE_EXPONENT = 6
CORE_SCIENTIFIC = 7
NUM_CORE_STATES = 8

_INTPAT = (b"5012", b"1234", b"-874", b"+122")
_FLOATPAT = (b"35.54400", b".1234500", b"-110.700", b"+0.64400")
_SCIPAT = (b"5.500e+3", b"-.123e-2", b"-87e+832", b"+0.6e-12")
_ERRPAT = (b"T0.3e-1F", b"-T.T++Tq", b"1T3.4e4z", b"34.0e-T^")


def _s16(v):
    v &= 0xFFFF
    if v >= 0x8000:
        return v - 0x10000
    return v


def _s32(v):
    v &= 0xFFFFFFFF
    if v >= 0x80000000:
        return v - 0x100000000
    return v


def crcu8(data, crc):
    data &= 0xFF
    crc &= 0xFFFF
    for _ in range(8):
        x16 = (data & 1) ^ (crc & 1)
        data >>= 1
        if x16 == 1:
            crc ^= 0x4002
            carry = 1
        else:
            carry = 0
        crc >>= 1
        if carry:
            crc |= 0x8000
        else:
            crc &= 0x7FFF
    return crc


def crcu16(newval, crc):
    newval &= 0xFFFF
    crc = crcu8(newval & 0xFF, crc)
    crc = crcu8((newval >> 8) & 0xFF, crc)
    return crc


def crc16(newval, crc):
    return crcu16(newval & 0xFFFF, crc)


def crcu32(newval, crc):
    crc = crc16(newval & 0xFFFF, crc)
    crc = crc16((newval >> 16) & 0xFFFF, crc)
    return crc


# ----------------------------------------------------------------------------
# Algorithm 1: Moore FSM State Machine (core_state.c)
# ----------------------------------------------------------------------------
def core_init_state(size, seed):
    p = bytearray(size)
    total = 0
    nxt = 0
    buf = b""
    lim = size - 1
    while (total + nxt + 1) < lim:
        if nxt > 0:
            for i in range(nxt):
                p[total + i] = buf[i]
            p[total + nxt] = 44  # ','
            total += nxt + 1
        seed = _s16(seed + 1)
        sel = seed & 0x7
        idx = (seed >> 3) & 0x3
        if sel <= 2:
            buf = _INTPAT[idx]
            nxt = 4
        elif sel <= 4:
            buf = _FLOATPAT[idx]
            nxt = 8
        elif sel <= 6:
            buf = _SCIPAT[idx]
            nxt = 8
        else:
            buf = _ERRPAT[idx]
            nxt = 8
    while total < size:
        p[total] = 0
        total += 1
    return p


def core_state_transition(mem, pos, transition_count):
    state = CORE_START
    while True:
        c = mem[pos]
        if c == 0 or state == CORE_INVALID:
            break
        if c == 44:  # ','
            pos += 1
            break
        if state == CORE_START:
            if 48 <= c <= 57:
                state = CORE_INT
            elif c == 43 or c == 45:  # '+' or '-'
                state = CORE_S1
            elif c == 46:  # '.'
                state = CORE_FLOAT
            else:
                state = CORE_INVALID
                transition_count[CORE_INVALID] += 1
            transition_count[CORE_START] += 1
        elif state == CORE_S1:
            if 48 <= c <= 57:
                state = CORE_INT
            elif c == 46:
                state = CORE_FLOAT
            else:
                state = CORE_INVALID
            transition_count[CORE_S1] += 1
        elif state == CORE_INT:
            if c == 46:
                state = CORE_FLOAT
                transition_count[CORE_INT] += 1
            elif not (48 <= c <= 57):
                state = CORE_INVALID
                transition_count[CORE_INT] += 1
        elif state == CORE_FLOAT:
            if c == 69 or c == 101:  # 'E' or 'e'
                state = CORE_S2
                transition_count[CORE_FLOAT] += 1
            elif not (48 <= c <= 57):
                state = CORE_INVALID
                transition_count[CORE_FLOAT] += 1
        elif state == CORE_S2:
            if c == 43 or c == 45:
                state = CORE_EXPONENT
            else:
                state = CORE_INVALID
            transition_count[CORE_S2] += 1
        elif state == CORE_EXPONENT:
            if 48 <= c <= 57:
                state = CORE_SCIENTIFIC
            else:
                state = CORE_INVALID
            transition_count[CORE_EXPONENT] += 1
        elif state == CORE_SCIENTIFIC:
            if not (48 <= c <= 57):
                state = CORE_INVALID
                transition_count[CORE_INVALID] += 1
        pos += 1
    return state, pos


def core_bench_state(blksize, memblock, seed1, seed2, step, crc):
    final_counts = [0] * NUM_CORE_STATES
    track_counts = [0] * NUM_CORE_STATES

    pos = 0
    while memblock[pos] != 0:
        fstate, pos = core_state_transition(memblock, pos, track_counts)
        final_counts[fstate] += 1

    s1 = seed1 & 0xFF
    p = 0
    while p < blksize:
        if memblock[p] != 44:
            memblock[p] ^= s1
        p += step

    pos = 0
    while memblock[pos] != 0:
        fstate, pos = core_state_transition(memblock, pos, track_counts)
        final_counts[fstate] += 1

    s2 = seed2 & 0xFF
    p = 0
    while p < blksize:
        if memblock[p] != 44:
            memblock[p] ^= s2
        p += step

    for i in range(NUM_CORE_STATES):
        crc = crcu32(final_counts[i], crc)
        crc = crcu32(track_counts[i], crc)
    return crc


# ----------------------------------------------------------------------------
# Algorithm 2: 16-bit Matrix Manipulation (core_matrix.c)
# ----------------------------------------------------------------------------
class MatParams:
    def __init__(self):
        self.N = 0
        self.A = []
        self.B = []
        self.C = []


def core_init_matrix(blksize, seed, p):
    if seed == 0:
        seed = 1
    i = 0
    j = 0
    while j < blksize:
        i += 1
        j = i * i * 2 * 4
    N = i - 1
    nn = N * N
    A = [0] * nn
    B = [0] * nn
    C = [0] * nn
    order = 1
    for r in range(N):
        base = r * N
        for c in range(N):
            seed = (order * seed) % 65536
            val = _s16((seed + order) & 0xFFFF)
            B[base + c] = val
            val = _s16((val + order) & 0xFF)
            A[base + c] = val
            order += 1
    p.N = N
    p.A = A
    p.B = B
    p.C = C
    return N


def matrix_sum(N, C, clipval):
    tmp = 0
    prev = 0
    ret = 0
    nn = N * N
    for idx in range(nn):
        cur = C[idx]
        tmp = _s32(tmp + cur)
        if tmp > clipval:
            ret = _s16(ret + 10)
            tmp = 0
        else:
            if cur > prev:
                ret = _s16(ret + 1)
        prev = cur
    return ret


def matrix_add_const(N, A, val):
    nn = N * N
    for idx in range(nn):
        A[idx] = _s16(A[idx] + val)


def matrix_mul_const(N, C, A, val):
    nn = N * N
    for idx in range(nn):
        C[idx] = _s32(A[idx] * val)


def matrix_mul_vect(N, C, A, B):
    for i in range(N):
        acc = 0
        row = i * N
        for j in range(N):
            acc = _s32(acc + A[row + j] * B[j])
        C[i] = acc


def matrix_mul_matrix(N, C, A, B):
    for i in range(N):
        row = i * N
        for j in range(N):
            acc = 0
            for k in range(N):
                acc = _s32(acc + A[row + k] * B[k * N + j])
            C[row + j] = acc


def matrix_mul_matrix_bitextract(N, C, A, B):
    for i in range(N):
        row = i * N
        for j in range(N):
            acc = 0
            for k in range(N):
                tmp = _s32(A[row + k] * B[k * N + j])
                acc = _s32(acc + ((tmp >> 2) & 0xF) * ((tmp >> 5) & 0x7F))
            C[row + j] = acc


def matrix_test(N, C, A, B, val):
    crc = 0
    clipval = _s16(0xF000 | (val & 0xFFFF))

    matrix_add_const(N, A, val)
    matrix_mul_const(N, C, A, val)
    crc = crc16(matrix_sum(N, C, clipval), crc)

    matrix_mul_vect(N, C, A, B)
    crc = crc16(matrix_sum(N, C, clipval), crc)

    matrix_mul_matrix(N, C, A, B)
    crc = crc16(matrix_sum(N, C, clipval), crc)

    matrix_mul_matrix_bitextract(N, C, A, B)
    crc = crc16(matrix_sum(N, C, clipval), crc)

    matrix_add_const(N, A, -val)
    return _s16(crc)


def core_bench_matrix(p, seed, crc):
    return crc16(matrix_test(p.N, p.C, p.A, p.B, _s16(seed)), crc)


# ----------------------------------------------------------------------------
# Algorithm 3: Linked-List Processing & Iterative Mergesort (core_list_join.c)
# ----------------------------------------------------------------------------
class ListData:
    def __init__(self, data16=0, idx=0):
        self.data16 = data16
        self.idx = idx


class ListHead:
    def __init__(self, nxt=None, info=None):
        self.next = nxt
        self.info = info


class CoreResults:
    def __init__(self):
        self.seed1 = 0
        self.seed2 = 0
        self.seed3 = 0
        self.size = 0
        self.iterations = 1
        self.execs = ALL_ALGORITHMS_MASK
        self.list = None
        self.mat = MatParams()
        self.state_mem = None
        self.crc = 0
        self.crclist = 0
        self.crcmatrix = 0
        self.crcstate = 0
        self.err = 0


def calc_func(info, res):
    data = info.data16
    optype = (data >> 7) & 1
    if optype:
        return data & 0x007F
    flag = data & 0x7
    dtype = (data >> 3) & 0xF
    dtype |= dtype << 4
    if flag == 0:
        if dtype < 0x22:
            dtype = 0x22
        retval = core_bench_state(
            res.size, res.state_mem, res.seed1, res.seed2, dtype, res.crc
        )
        if res.crcstate == 0:
            res.crcstate = retval
    elif flag == 1:
        retval = core_bench_matrix(res.mat, dtype, res.crc)
        if res.crcmatrix == 0:
            res.crcmatrix = retval
    else:
        retval = data
    res.crc = crcu16(retval, res.crc)
    retval &= 0x007F
    info.data16 = (data & 0xFF00) | 0x0080 | retval
    return retval


def cmp_complex(a, b, res):
    val1 = calc_func(a, res)
    val2 = calc_func(b, res)
    return val1 - val2


def cmp_idx(a, b, res):
    if res is None:
        a.data16 = (a.data16 & 0xFF00) | (0x00FF & (a.data16 >> 8))
        b.data16 = (b.data16 & 0xFF00) | (0x00FF & (b.data16 >> 8))
    return a.idx - b.idx


def core_list_find(lst, info):
    if info.idx >= 0:
        target = info.idx
        while lst is not None and lst.info.idx != target:
            lst = lst.next
        return lst
    target = info.data16
    while lst is not None and (lst.info.data16 & 0xFF) != target:
        lst = lst.next
    return lst


def core_list_reverse(lst):
    nxt = None
    while lst is not None:
        tmp = lst.next
        lst.next = nxt
        nxt = lst
        lst = tmp
    return nxt


def core_list_remove(item):
    ret = item.next
    tmp = item.info
    item.info = ret.info
    ret.info = tmp
    item.next = item.next.next
    ret.next = None
    return ret


def core_list_undo_remove(item_removed, item_modified):
    tmp = item_removed.info
    item_removed.info = item_modified.info
    item_modified.info = tmp
    item_removed.next = item_modified.next
    item_modified.next = item_removed
    return item_removed


def core_list_mergesort(lst, cmp_fn, res):
    insize = 1
    while True:
        p = lst
        lst = None
        tail = None
        nmerges = 0

        while p is not None:
            nmerges += 1
            q = p
            psize = 0
            for _ in range(insize):
                psize += 1
                q = q.next
                if q is None:
                    break
            qsize = insize

            while psize > 0 or (qsize > 0 and q is not None):
                if psize == 0:
                    e = q
                    q = q.next
                    qsize -= 1
                elif qsize == 0 or q is None:
                    e = p
                    p = p.next
                    psize -= 1
                elif cmp_fn(p.info, q.info, res) <= 0:
                    e = p
                    p = p.next
                    psize -= 1
                else:
                    e = q
                    q = q.next
                    qsize -= 1

                if tail is not None:
                    tail.next = e
                else:
                    lst = e
                tail = e

            p = q

        tail.next = None
        if nmerges <= 1:
            return lst
        insize *= 2


def core_list_init(blksize, seed):
    per_item = 16 + 4  # 16 + sizeof(list_data)
    size = (blksize // per_item) - 2
    pool_idx = 0

    def insert_new(insert_point, data16, idx_val):
        nonlocal pool_idx
        if (pool_idx + 1) >= size:
            return None
        pool_idx += 1
        node = ListHead(insert_point.next, ListData(data16 & 0xFFFF, idx_val))
        insert_point.next = node
        return node

    head = ListHead(None, ListData(0x8080, 0x0000))
    pool_idx = 1
    insert_new(head, 0xFFFF, 0x7FFF)

    for i in range(size):
        datpat = (seed ^ i) & 0xF
        dat = (datpat << 3) | (i & 0x7)
        d16 = (dat << 8) | dat
        insert_new(head, d16, 0x7FFF)

    finder = head.next
    i = 1
    limit = size // 5
    while finder.next is not None:
        if i < limit:
            finder.info.idx = i
            i += 1
        else:
            pat = (i ^ seed) & 0xFFFF
            i += 1
            finder.info.idx = 0x3FFF & (((i & 0x07) << 8) | pat)
        finder = finder.next

    return core_list_mergesort(head, cmp_idx, None)


def core_bench_list(res, finder_idx):
    retval = 0
    found = 0
    missed = 0
    lst = res.list
    find_num = res.seed3
    info = ListData(0, finder_idx)

    for i in range(find_num):
        info.data16 = i & 0xFF
        this_find = core_list_find(lst, info)
        lst = core_list_reverse(lst)
        if this_find is None:
            missed += 1
            retval = (retval + ((lst.next.info.data16 >> 8) & 1)) & 0xFFFF
        else:
            found += 1
            if this_find.info.data16 & 0x1:
                retval = (retval + ((this_find.info.data16 >> 9) & 1)) & 0xFFFF
            if this_find.next is not None:
                finder = this_find.next
                this_find.next = finder.next
                finder.next = lst.next
                lst.next = finder
        if info.idx >= 0:
            info.idx += 1

    retval = (retval + found * 4 - missed) & 0xFFFF
    if finder_idx > 0:
        lst = core_list_mergesort(lst, cmp_complex, res)
    remover = core_list_remove(lst.next)

    finder = core_list_find(lst, info)
    if finder is None:
        finder = lst.next
    while finder is not None:
        retval = crc16(lst.info.data16, retval)
        finder = finder.next

    remover = core_list_undo_remove(remover, lst.next)
    lst = core_list_mergesort(lst, cmp_idx, None)

    finder = lst.next
    while finder is not None:
        retval = crc16(lst.info.data16, retval)
        finder = finder.next

    res.list = lst
    return retval


def iterate(res):
    res.crc = 0
    res.crclist = 0
    res.crcmatrix = 0
    res.crcstate = 0
    for i in range(res.iterations):
        crc = core_bench_list(res, 1)
        res.crc = crcu16(crc, res.crc)
        crc = core_bench_list(res, -1)
        res.crc = crcu16(crc, res.crc)
        if i == 0:
            res.crclist = res.crc


# ----------------------------------------------------------------------------
# Harness API (called identically on host CPython 3 and bare-metal MicroPython)
# ----------------------------------------------------------------------------
_RES = None


def coremark_setup(iterations=1):
    global _RES
    res = CoreResults()
    res.seed1 = 0
    res.seed2 = 0
    res.seed3 = 0x66
    res.iterations = iterations
    res.execs = ALL_ALGORITHMS_MASK
    res.size = 2000 // 3  # 666 bytes per algorithm
    res.list = core_list_init(res.size, res.seed1)
    core_init_matrix(res.size, res.seed1 | (res.seed2 << 16), res.mat)
    res.state_mem = core_init_state(res.size, res.seed1)
    _RES = res
    return res


def coremark_timed():
    iterate(_RES)
    return 0


def coremark_verify():
    res = _RES
    seedcrc = 0
    seedcrc = crc16(res.seed1, seedcrc)
    seedcrc = crc16(res.seed2, seedcrc)
    seedcrc = crc16(res.seed3, seedcrc)
    seedcrc = crc16(res.size, seedcrc)

    ok = (
        seedcrc == 0xE9F5
        and res.crclist == 0xE714
        and res.crcmatrix == 0x1FD7
        and res.crcstate == 0x8E3A
        and (res.iterations != 1 or res.crc == 0xE714)
    )
    if not ok:
        return 0
    return (seedcrc << 48) | (res.crclist << 32) | (res.crcmatrix << 16) | res.crcstate


def coremark_run_all(iterations=1):
    coremark_setup(iterations)
    coremark_timed()
    return coremark_verify()


if __name__ == "__main__":
    sig = coremark_run_all(1)
    print("CoreMark 1.0 sig=0x%016X exp=0xE9F5E7141FD78E3A %s" % (
        sig, "PASS" if sig == 0xE9F5E7141FD78E3A else "FAIL"
    ))
    assert sig == 0xE9F5E7141FD78E3A
