"""Independent host semantics for the programs-v1 workload corpus.

Suite `programs-v1` (docs/validation-plan.md §4, task V-074): 12 bare-metal
RV64IM workload programs x 3 inputs = 36 instances.  This module is the
independent reference for every instance: it re-executes each workload's
algorithm on the host from the declared inputs alone and derives

  * the exact expected bytes of the program's result buffer,
  * the deterministic work count (one unit per semantic step, computed by the
    same step counting the C program performs),
  * the four signature words (two folds over the result bytes, one
    algorithm-specific digest, one raw work count),
  * the guard-region fills.

Nothing here reads DUT output.  Where a second derivation exists on the host
(``sorted()`` vs the manual sort, ``hashlib`` vs the hand SHA-256 compression,
``zlib.crc32`` vs the bitwise loop, slice-assignment vs the explicit
memmove loop, trial division vs the sieve), ``_check`` asserts both agree, so
a transcription error in the primary derivation is a record-time failure, not
a silently wrong golden.

The C mirrors live in the generated sources emitted by prog_emit.py; the two
must stay step-for-step identical, and the shared arithmetic helpers below
(mosaic_mix / fnv1a / fold1) are the exact counterparts of the inline helpers
in tests/programs/prog/prog.h -- only u64 wrap arithmetic, so C and Python
agree bit for bit.
"""

from __future__ import annotations

import bisect
import hashlib
import zlib

MASK64 = (1 << 64) - 1
MASK32 = (1 << 32) - 1


class OracleError(Exception):
    pass


def u64(value: int) -> int:
    return value & MASK64


def _check(condition: bool, what: str) -> None:
    if not condition:
        raise OracleError("internal cross-check failed: %s" % what)


def rotl64(x: int, r: int) -> int:
    x &= MASK64
    return ((x << r) | (x >> (64 - r))) & MASK64


def rotr32(x: int, r: int) -> int:
    x &= MASK32
    return ((x >> r) | (x << (32 - r))) & MASK32


# ---------------------------------------------------------------------------
# shared arithmetic, mirroring tests/programs/prog/prog.h step for step
# ---------------------------------------------------------------------------

FNV_OFFSET = 0xCBF29CE484222325
FNV_PRIME = 0x100000001B3
FOLD1_SEED = 0x9E3779B97F4A7C15


def fnv1a(data: bytes) -> int:
    h = FNV_OFFSET
    for byte in data:
        h = ((h ^ byte) * FNV_PRIME) & MASK64
    return h


def fold1(data: bytes) -> int:
    h = FOLD1_SEED
    for i, byte in enumerate(data):
        h = (rotl64(h ^ byte, 7) + byte + (i + 1)) & MASK64
    return h


def mix(x: int, k: int) -> int:
    """splitmix64 finalizer over (x, k) -- the corpus element expander."""
    z = u64(x + k)
    z = u64((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9)
    z = u64((z ^ (z >> 27)) * 0x94D049BB133111EB)
    return z ^ (z >> 31)


def _second_derivation_of_fnv1a(data: bytes) -> int:
    """FNV-1a rebuilt from 32-bit limb arithmetic instead of one 64x64
    multiply, so the fold itself has an independent derivation at record
    time: (h ^ b) * P mod 2^64 = lo*P_lo + ((lo*P_hi + hi*P_lo) << 32)."""
    h = FNV_OFFSET
    p_lo = FNV_PRIME & 0xFFFFFFFF
    p_hi = FNV_PRIME >> 32
    for byte in data:
        h ^= byte
        lo = h & 0xFFFFFFFF
        hi = h >> 32
        h = (lo * p_lo + ((lo * p_hi + hi * p_lo) << 32)) & MASK64
    return h


def _fold_selftest() -> None:
    probe = bytes(range(64)) + bytes([0xFF, 0x00, 0xA5, 0x5A])
    _check(fnv1a(probe) == _second_derivation_of_fnv1a(probe),
           "fnv1a limb derivation")
    _check(fnv1a(b"") == FNV_OFFSET, "fnv1a empty")
    _check(fold1(b"") == FOLD1_SEED, "fold1 empty")


# ---------------------------------------------------------------------------
# workload models
#
# Each model(name)(a, b, c) -> dict:
#   result     : the exact expected bytes of the program's result buffer
#   work       : the deterministic work count (signature word 3, raw)
#   sig2       : the algorithm-specific digest (signature word 2)
#   derivation : human-readable step log, recorded in the golden document
# Signature words 0/1 are the two shared folds over `result`; word 3 is work.
# ---------------------------------------------------------------------------

GUARD_LO = bytes([0xA5]) * 64
GUARD_HI = bytes([0x5A]) * 64

CHECK_GUARDS = 1          # in-program guard re-verify
CHECK_SEMANTIC = 2        # in-program semantic self-check (memcpy/memmove...)


def _shape_bytes(shape: int, a: int, length: int) -> bytes:
    """The common byte-stream shape selector shared by the byte workloads."""
    if shape == 0:
        return bytes(mix(mix(a, i), 0) & 0xFF for i in range(length))
    if shape == 1:
        return bytes(length)
    if shape == 2:
        return bytes([0xFF]) * length
    if shape == 3:
        return bytes((i ^ (a & 0xFF)) & 0xFF for i in range(length))
    raise OracleError("shape %d out of range" % shape)


def _insertion_elements(a: int, b: int, c: int, count: int) -> list:
    shape = c & 3
    values = []
    for i in range(count):
        if shape == 1:
            v = u64(a + i)
        elif shape == 2:
            v = u64(a - i)
        elif shape == 3:
            v = u64(a)
        else:
            v = mix(mix(a, i), b ^ c)
        values.append(v)
    return values


def _pack_words(words: list) -> bytes:
    return b"".join(w.to_bytes(8, "little") for w in words)


def w01_insertion_sort(a: int, b: int, c: int) -> dict:
    n = 16
    values = _insertion_elements(a, b, c, n)
    work = 0
    arr = list(values)
    for i in range(1, n):
        key = arr[i]
        j = i - 1
        while j >= 0:
            work += 1                       # one element comparison
            if arr[j] <= key:
                break
            arr[j + 1] = arr[j]
            j -= 1
        arr[j + 1] = key
    # second derivation: the manual sort must equal the host's own sort
    _check(arr == sorted(values), "w01 sorted() vs manual insertion sort")
    _check(sum(arr) % (1 << 64) == sum(values) % (1 << 64),
           "w01 sort must not change the element multiset")
    sig2 = u64(_xor_all(arr) ^ sum(arr))
    return {"result": _pack_words(arr), "work": work, "sig2": sig2,
            "derivation": [
                "16 elements from mosaic_mix(mix(a,i), b^c); shape c&3 "
                "(1: a+i ascending, 2: a-i descending, 3: all a)",
                "insertion sort ascending; work = element comparisons",
                "work=%d comparisons over %d elements" % (work, n),
            ]}


def _xor_all(words: list) -> int:
    acc = 0
    for word in words:
        acc ^= word
    return u64(acc)


def w02_heapsort(a: int, b: int, c: int) -> dict:
    n = 24
    values = _insertion_elements(a, b, c, n)
    arr = list(values)
    work = 0
    swaps = 0

    def sift_down(root: int, size: int) -> None:
        nonlocal work, swaps
        i = root
        while True:
            child = 2 * i + 1
            if child >= size:
                break
            if child + 1 < size:
                work += 1                   # two-candidate comparison
                if arr[child + 1] > arr[child]:
                    child += 1
            work += 1                       # parent vs child comparison
            if arr[i] >= arr[child]:
                break
            arr[i], arr[child] = arr[child], arr[i]
            swaps += 1
            i = child

    for i in range(n // 2 - 1, -1, -1):     # Floyd's build-heap
        sift_down(i, n)
    for end in range(n - 1, 0, -1):         # sort-down
        arr[0], arr[end] = arr[end], arr[0]
        swaps += 1
        sift_down(0, end)
    _check(arr == sorted(values), "w02 sorted() vs manual heapsort")
    sig2 = u64(_xor_all(arr) ^ swaps)
    return {"result": _pack_words(arr), "work": work, "sig2": sig2,
            "derivation": [
                "24 elements (same expander as w01); max-heap heapsort",
                "work = child-selection + parent/child comparisons in "
                "build-heap and sort-down sift-downs",
                "work=%d comparisons, %d swaps" % (work, swaps),
            ]}


def w03_crc32(a: int, b: int, c: int) -> dict:
    length = 64 + ((c >> 8) & 31)
    # b participates: it is folded into the seed word of the shape expander
    message = _shape_bytes(c & 3, mix(a, b), length)
    crc = 0xFFFFFFFF
    for byte in message:
        crc ^= byte
        for _bit in range(8):
            crc = (crc >> 1) ^ (0xEDB88320 if crc & 1 else 0)
    crc ^= 0xFFFFFFFF
    crc &= MASK32
    # second derivation: the host's own table-free loop vs zlib
    _check(crc == (zlib.crc32(message) & 0xFFFFFFFF),
           "w03 bitwise CRC-32 vs zlib.crc32")
    work = length * 8
    result = bytearray(128)
    result[:length] = message
    return {"result": bytes(result), "work": work, "sig2": crc,
            "derivation": [
                "message length %d = 64 + ((c>>8)&31); bytes from the "
                "common shape selector seeded with mix(a, b)" % length,
                "bitwise CRC-32 (reflected poly 0xEDB88320), init/final "
                "0xFFFFFFFF; work = bits processed",
                "CRC-32 = 0x%08x" % crc,
            ]}


def w04_sha256(a: int, b: int, c: int) -> dict:
    length = 16 + ((c >> 8) & 31)
    message = _shape_bytes(c & 3, mix(a, b), length)
    digest_hand = _sha256_hand(message)
    # independent truth: the host's hashlib
    _check(digest_hand == hashlib.sha256(message).digest(),
           "w04 hand SHA-256 vs hashlib")
    work = length + 64
    result = bytearray(64)
    result[:32] = digest_hand
    sig2 = int.from_bytes(digest_hand[0:8], "big")
    return {"result": bytes(result), "work": work, "sig2": sig2,
            "derivation": [
                "message length %d = 16 + ((c>>8)&31), one SHA-256 block; "
                "bytes from the common shape selector seeded with mix(a, b)"
                % length,
                "hand compression cross-checked against hashlib; "
                "work = %d message bytes + 64 rounds" % length,
                "digest = %s" % digest_hand.hex(),
            ]}


_SHA256_K = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]

_SHA256_IV = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
              0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]


def _sha256_hand(message: bytes) -> bytes:
    """One-block SHA-256 over a message shorter than 56 bytes."""
    _check(0 < len(message) < 56, "w04 one-block message length")
    padded = bytearray(message)
    padded.append(0x80)
    padded += bytes(56 - len(padded))
    padded += (len(message) * 8).to_bytes(8, "big")
    _check(len(padded) == 64, "w04 padded block size")
    w = [int.from_bytes(padded[4 * i:4 * i + 4], "big") for i in range(16)]
    for t in range(16, 64):
        s0 = rotr32(w[t - 15], 7) ^ rotr32(w[t - 15], 18) ^ (w[t - 15] >> 3)
        s1 = rotr32(w[t - 2], 17) ^ rotr32(w[t - 2], 19) ^ (w[t - 2] >> 10)
        w.append((w[t - 16] + s0 + w[t - 7] + s1) & MASK32)
    a, b, c, d, e, f, g, h = _SHA256_IV
    for t in range(64):
        big_s1 = rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25)
        ch = (e & f) ^ (~e & g)
        t1 = (h + big_s1 + ch + _SHA256_K[t] + w[t]) & MASK32
        big_s0 = rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22)
        maj = (a & b) ^ (a & c) ^ (b & c)
        t2 = (big_s0 + maj) & MASK32
        h = g
        g = f
        f = e
        e = (d + t1) & MASK32
        d = c
        c = b
        b = a
        a = (t1 + t2) & MASK32
    out = [(x + y) & MASK32 for x, y in zip(_SHA256_IV, [a, b, c, d, e, f, g, h])]
    return b"".join(word.to_bytes(4, "big") for word in out)


def w05_linked_list(a: int, b: int, c: int) -> dict:
    n = 24
    shape = c & 3
    values = []
    for i in range(n):
        if shape == 1:
            v = u64(a + i)
        elif shape == 2:
            v = u64(a - i)
        elif shape == 3:
            v = u64(a)
        else:
            v = mix(mix(a, i + 0x77), b ^ c)
        values.append(v)

    # insert into a sorted linked list; work += one comparison per visited node
    work = 0
    order = []                              # the list, kept sorted
    for v in values:
        pos = 0
        while pos < len(order):
            work += 1
            if order[pos] >= v:
                break
            pos += 1
        order.insert(pos, v)
    _check(order == sorted(values), "w05 insertion order vs sorted()")

    # single deletion pass: unlink every node whose value has (v & 3) == 2
    deleted = [v for v in order if (v & 3) == 2]
    remaining = [v for v in order if (v & 3) != 2]
    work += len(order)                      # one step per visited node
    work += len(remaining)                  # one step per traversal node
    _check(sorted(deleted + remaining) == sorted(values),
           "w05 deletion removes exactly the (v&3)==2 nodes")
    sig2 = u64(len(remaining) ^ _xor_all(remaining) ^ sum(remaining))
    result_words = remaining + [0] * (n - len(remaining))
    return {"result": _pack_words(result_words), "work": work, "sig2": sig2,
            "derivation": [
                "24 values (shape c&3; normal expander mix(mix(a,i+0x77),"
                "b^c)); insert sorted into an index-pool linked list",
                "single deletion pass unlinks every node with (v&3)==2, "
                "then one traversal writes the survivors",
                "work = insert comparisons + deletion-pass steps + "
                "traversal steps; %d nodes remain after deleting %d"
                % (len(remaining), len(deleted)),
            ]}


def w06_binary_search(a: int, b: int, c: int) -> dict:
    # >> 8 keeps base <= 2^56 so base + 4*31 + 4 cannot wrap: the table is
    # strictly increasing by construction for every input word.
    base = mix(mix(a, 0x5EED), b) >> 8
    table = [u64(base + 4 * i) for i in range(32)]
    mid_index = 8 + (c & 15)
    _check(0 < mid_index < 31, "w06 middle index in range")
    keys = [
        table[0],                            # first (present)
        table[31],                           # last (present)
        table[mid_index],                    # middle (present)
        u64(base + 2),                       # between t[0] and t[1] (absent)
        u64(base - 1),                       # below every element (absent)
        u64(base + 4 * 32 + 4),              # above every element (absent)
    ]
    result_words = []
    work = 0
    for key in keys:
        # half-open [lo, hi): the unsigned-safe form.  The closed-form
        # "hi = m - 1" underflows for a key below table[0], which on the DUT
        # is a wild load, not an empty interval.
        lo, hi = 0, 32
        found_index = None
        probes = 0
        while lo < hi:
            probes += 1
            work += 1
            m = (lo + hi) >> 1
            if table[m] == key:
                found_index = m
                break
            if table[m] < key:
                lo = m + 1
            else:
                hi = m
        # second derivation: presence/index vs the host's own bisect
        pos = bisect.bisect_left(table, key)
        expected = pos if pos < 32 and table[pos] == key else None
        _check(found_index == expected,
               "w06 manual binary search vs bisect for key %#x" % key)
        packed = (probes << 32) | (found_index
                                   if found_index is not None else 0xFFFFFFFF)
        result_words.append(u64(packed))
    sig2 = u64(_xor_all(result_words) ^ work)
    return {"result": _pack_words(result_words), "work": work, "sig2": sig2,
            "derivation": [
                "32-entry table t[i] = base + 4*i with base = "
                "mix(mix(a,0x5EED), b); six keys: first/last/middle "
                "present, between/below/above absent",
                "work = total loop probes over the six searches; "
                "res[j] = (probes << 32) | index or 0xffffffff",
                "middle index = %d; total probes = %d" % (mid_index, work),
            ]}


def w07_matmul(a: int, b: int, c: int) -> dict:
    shape = c & 3
    a_mat = [[mix(mix(a, r * 4 + s), 0xA0) for s in range(4)] for r in range(4)]
    if shape == 1:
        b_mat = [[1 if r == s else 0 for s in range(4)] for r in range(4)]
    elif shape == 2:
        b_mat = [[2 for _ in range(4)] for _ in range(4)]
    elif shape == 3:
        b_mat = [[mix(mix(b, r * 4 + s), 0xB0) if r >= s else 0
                  for s in range(4)] for r in range(4)]
    else:
        b_mat = [[mix(mix(b, r * 4 + s), 0xB0) for s in range(4)]
                 for r in range(4)]
    if shape == 2:
        a_mat = [[MASK64 for _ in range(4)] for _ in range(4)]

    c_mat = [[0] * 4 for _ in range(4)]
    work = 0
    for r in range(4):
        for k in range(4):
            acc = 0
            for s in range(4):
                if b_mat[s][k] != 0:
                    work += 1               # one multiply-accumulate executed
                    acc = u64(acc + a_mat[r][s] * b_mat[s][k])
            c_mat[r][k] = acc
    # second derivation: independent accumulation via generator + sum
    for r in range(4):
        for k in range(4):
            acc2 = u64(sum(a_mat[r][s] * b_mat[s][k]
                           for s in range(4) if b_mat[s][k] != 0))
            _check(c_mat[r][k] == acc2, "w07 sum() derivation at (%d,%d)"
                   % (r, k))
    flat = [c_mat[r][k] for r in range(4) for k in range(4)]
    sig2 = u64(_xor_all(flat) ^ sum(flat))
    return {"result": _pack_words(flat), "work": work, "sig2": sig2,
            "derivation": [
                "4x4 u64 matmul, wrap mod 2^64; A from a, B from b; "
                "shape c&3 (1: identity B, 2: A=all-ones B=all-2 wrap, "
                "3: lower-triangular B)",
                "work = multiply-accumulates with non-zero B factor",
                "work=%d MACs" % work,
            ]}


def w08_memcpy(a: int, b: int, c: int) -> dict:
    n = 128 + ((c >> 8) & 63)
    src_off = (b >> 56) & 7
    dst_off = (a >> 56) & 7
    _check(src_off + n <= 256 and dst_off + n <= 256,
           "w08 regions inside the buffers")
    src_region = _shape_bytes(c & 3, mix(a, b), n)
    buf_src = bytearray(256)
    buf_src[src_off:src_off + n] = src_region
    result = bytearray(256)
    result[dst_off:dst_off + n] = src_region   # non-overlapping copy
    # second derivation: slice assignment vs explicit element loop
    manual = bytearray(256)
    for i in range(n):
        manual[dst_off + i] = buf_src[src_off + i]
    _check(bytes(result) == bytes(manual), "w08 copy vs element loop")
    work = n
    sig2 = u64(fnv1a(bytes(buf_src)) ^ work)
    return {"result": bytes(result), "work": work, "sig2": sig2,
            "derivation": [
                "n=%d bytes (128 + ((c>>8)&63)); source at +0x%x, "
                "destination at +0x%x (both may be unaligned); the two "
                "256-byte buffers never overlap" % (n, src_off, dst_off),
                "in-program check: destination equals source byte-for-byte "
                "(identity, not an oracle constant); work = bytes copied",
                "result buffer holds the copy at +0x%x; the untouched tail "
                "must stay the zero crt0 left" % dst_off,
            ]}


def w09_memmove(a: int, b: int, c: int) -> dict:
    n = 96 + ((c >> 8) & 31)
    base = 64
    shift = (b >> 48) & 63
    direction = (b >> 44) & 1
    dst = base - shift if direction else base + shift
    _check(0 <= dst and dst + n <= 256, "w09 destination inside the buffer")
    region = _shape_bytes(c & 3, mix(a, b), n)
    pristine = bytearray(256)
    pristine[base:base + n] = region
    # primary derivation: the explicit forward/backward byte loop the C
    # program performs
    moved = bytearray(pristine)
    if dst < base:
        for i in range(n):
            moved[dst + i] = pristine[base + i]
    else:
        for i in range(n - 1, -1, -1):
            moved[dst + i] = pristine[base + i]
    # second derivation: slice assignment IS the as-if-through-temp semantics
    sliced = bytearray(pristine)
    sliced[dst:dst + n] = pristine[base:base + n]
    _check(bytes(moved) == bytes(sliced), "w09 loop vs slice semantics")
    work = n
    sig2 = u64(fnv1a(bytes(moved)) ^ shift ^ n)
    return {"result": bytes(moved), "work": work, "sig2": sig2,
            "derivation": [
                "n=%d bytes at +0x40 moved to +0x%x (overlap shift %d, "
                "direction %s); shift 0 is the full-overlap no-op case"
                % (n, dst, shift, "backward" if direction else "forward"),
                "in-program check: the whole 256-byte buffer equals its "
                "pristine pre-move copy with the as-if-temp move applied",
                "work = bytes moved",
            ]}


_FSM_TABLE = ((1, 0, 2, 3),
              (1, 2, 0, 3),
              (3, 3, 2, 1),
              (0, 1, 2, 3))


def w10_fsm_parser(a: int, b: int, c: int) -> dict:
    length = 32 + ((c >> 8) & 31)
    stream = _shape_bytes(c & 3, mix(a, b), length)
    accept_state = (a >> 56) & 3
    state = 0
    visits = [0, 0, 0, 0]
    for byte in stream:
        state = _FSM_TABLE[state][(byte >> 6) & 3]
        visits[state] += 1
    _check(sum(visits) == length, "w10 every byte causes one transition")
    accept = 1 if state == accept_state else 0
    work = length
    result_words = [visits[0], visits[1], visits[2], visits[3],
                    state, accept, length,
                    u64(fnv1a(stream) ^ state ^ accept)]
    sig2 = u64(_xor_all(result_words[:7]) ^ (MASK64 if accept else 0))
    return {"result": _pack_words(result_words), "work": work, "sig2": sig2,
            "derivation": [
                "4-state FSM, class = byte>>6, transition table "
                "T=%s; stream length %d from the common shape selector"
                % (list(_FSM_TABLE), length),
                "work = transitions; res = per-state visit counts, final "
                "state, accept (final state == (a>>56)&3), length, "
                "stream fold",
                "final state %d, accept=%d" % (state, accept),
            ]}


def w11_sieve(a: int, b: int, c: int) -> dict:
    n = 192 + (a & 63)
    composite = [False] * (n + 1)
    work = 0
    i = 2
    while i * i <= n:
        if not composite[i]:
            j = i * i
            while j <= n:
                if not composite[j]:
                    composite[j] = True
                    work += 1               # one crossing-out store
                j += i
        i += 1
    primes = [i for i in range(2, n + 1) if not composite[i]]
    # second derivation: trial division must find the same prime set
    def is_prime(x: int) -> bool:
        if x < 2:
            return False
        d = 2
        while d * d <= x:
            if x % d == 0:
                return False
            d += 1
        return True
    _check(primes == [x for x in range(2, n + 1) if is_prime(x)],
           "w11 sieve vs trial division")
    tag = u64(u64(n * b) ^ _xor_all(primes) ^ u64(c * FOLD1_SEED))
    result_words = [len(primes), _xor_all(primes), primes[-1], work, tag,
                    0, 0, 0]
    sig2 = u64(len(primes) ^ _xor_all(primes) ^ primes[-1])
    return {"result": _pack_words(result_words), "work": work, "sig2": sig2,
            "derivation": [
                "sieve of Eratosthenes over N=%d (192 + (a&63)); work = "
                "crossing-out stores" % n,
                "res = prime count, xor of primes, largest prime, work, "
                "input tag u64(n*b)^xor(primes)^u64(c*gold)",
                "%d primes <= %d; largest %d" % (len(primes), n, primes[-1]),
            ]}


def w12_rle(a: int, b: int, c: int) -> dict:
    length = 80
    cap = 16 + ((b >> 52) & 15)
    stream = _shape_bytes(c & 3, mix(a, b), length)
    out = bytearray()
    pairs = 0
    i = 0
    while i < length:
        run = 1
        while (i + run < length and stream[i + run] == stream[i]
               and run < cap):
            run += 1
        out.append(run)
        out.append(stream[i])
        pairs += 1
        i += run
    work = length + pairs
    # second derivation: decode must reproduce the stream exactly
    decoded = bytearray()
    for p in range(pairs):
        decoded += bytes([out[2 * p + 1]]) * out[2 * p]
        _check(out[2 * p] <= cap, "w12 run length respects the cap")
    _check(bytes(decoded) == stream, "w12 decode(encode) == stream")
    result = bytearray(192)
    result[:2 * pairs] = out
    sig2 = u64(pairs ^ fnv1a(bytes(out)))
    return {"result": bytes(result), "work": work, "sig2": sig2,
            "derivation": [
                "80-byte stream from the common shape selector; run-length "
                "encode into (count, byte) pairs with the count capped at "
                "%d (long runs split)" % cap,
                "work = bytes consumed + pairs written",
                "%d pairs from %d bytes" % (pairs, length),
            ]}


MODELS = {
    "w01_insertion_sort": w01_insertion_sort,
    "w02_heapsort": w02_heapsort,
    "w03_crc32": w03_crc32,
    "w04_sha256": w04_sha256,
    "w05_linked_list": w05_linked_list,
    "w06_binary_search": w06_binary_search,
    "w07_matmul": w07_matmul,
    "w08_memcpy": w08_memcpy,
    "w09_memmove": w09_memmove,
    "w10_fsm_parser": w10_fsm_parser,
    "w11_sieve": w11_sieve,
    "w12_rle": w12_rle,
}


def signature_for(model_result: dict) -> list:
    """The four signature words: two shared folds over the result bytes, the
    algorithm-specific digest, the raw work count."""
    return [
        fnv1a(model_result["result"]),
        fold1(model_result["result"]),
        u64(model_result["sig2"]),
        u64(model_result["work"]),
    ]


def evaluate(name: str, a: int, b: int, c: int) -> dict:
    if name not in MODELS:
        raise OracleError("no model registered for %r" % (name,))
    result = MODELS[name](u64(a), u64(b), u64(c))
    result["sig"] = signature_for(result)
    result["result_hex"] = result["result"].hex()
    return result
