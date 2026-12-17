#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Real Python 3 statically-typed port of canonical Dhrystone 2.2 (N=200).

Executes UNMODIFIED on host Python 3 (`python3 dhrystone_typed.py`) producing
exact golden signature 0x6B705F33111484FF, AND compiles directly via Python
stdlib `ast` (`py2chimera.py`) into:
  - Engine 3 (`python_ast_to_wasm_chimera_hw`): W3C `.wasm` (verified on Node V8)
  - Engine 4 (`python_mpy_pack_chimera_hw`): direct `mpy_nano_v1` MP_BC_* bytecode
"""
from __future__ import annotations

import struct

i32 = int
u32 = int
u64 = int

# ============================================================================
# Host Python 3 Linear-Memory Runtime Shim (compiled as HW intrinsics by AOT)
# ============================================================================
MEM = bytearray(65536)

STATIC_DATA: dict[int, bytes] = {
    0x4000: b"DHRYSTONE PROGRAM, SOME STRING\x00",
    0x4020: b"DHRYSTONE PROGRAM, 1'ST STRING\x00",
    0x4040: b"DHRYSTONE PROGRAM, 2'ND STRING\x00",
    0x4060: b"DHRYSTONE PROGRAM, 3'RD STRING\x00",
}


def _host_init_mem() -> None:
    MEM[:] = b"\x00" * 65536
    for addr, blob in STATIC_DATA.items():
        MEM[addr : addr + len(blob)] = blob


def load_u8(addr: i32) -> i32:
    return MEM[addr]


def store_u8(addr: i32, val: i32) -> None:
    MEM[addr] = val & 0xFF


def load_i32(addr: i32) -> i32:
    return struct.unpack_from("<i", MEM, addr)[0]


def store_i32(addr: i32, val: i32) -> None:
    struct.pack_into("<i", MEM, addr, ((val + 0x80000000) & 0xFFFFFFFF) - 0x80000000)


def i32_div(a: i32, b: i32) -> i32:
    return int(a / b)


def u64_const_offset() -> u64:
    return 0xCBF29CE484222325


def u64_const_prime() -> u64:
    return 0x00000100000001B3


def u64_from_u32(x: i32) -> u64:
    return x & 0xFFFFFFFF


def u64_shr(a: u64, s: u64) -> u64:
    return (a & 0xFFFFFFFFFFFFFFFF) >> (s & 63)


def u64_and(a: u64, b: u64) -> u64:
    return (a & b) & 0xFFFFFFFFFFFFFFFF


def u64_xor(a: u64, b: u64) -> u64:
    return (a ^ b) & 0xFFFFFFFFFFFFFFFF


def u64_mul(a: u64, b: u64) -> u64:
    return (a * b) & 0xFFFFFFFFFFFFFFFF


# ============================================================================
# Canonical Dhrystone 2.2 Constants & Linear-Memory Layout (0x0400..0x3FFF)
# ============================================================================
Ident_1: i32 = 0
Ident_2: i32 = 1
Ident_3: i32 = 2
Ident_4: i32 = 3
Ident_5: i32 = 4

REC0_ADDR: i32 = 0x0400
REC1_ADDR: i32 = 0x0440
STR1_LOC_ADDR: i32 = 0x0500
STR2_LOC_ADDR: i32 = 0x0520
REF_INT1_ADDR: i32 = 0x0544
REF_INT3_ADDR: i32 = 0x0548
REF_ENUM_ADDR: i32 = 0x054C

G_PTR_GLOB: i32 = 0x0600
G_NEXT_PTR: i32 = 0x0604
G_INT_GLOB: i32 = 0x0608
G_BOOL_GLOB: i32 = 0x060C
G_CH1_GLOB: i32 = 0x0610
G_CH2_GLOB: i32 = 0x0614
G_BEGIN_TIME: i32 = 0x0618
G_END_TIME: i32 = 0x061C
G_USER_TIME: i32 = 0x0620

ARR1_BASE: i32 = 0x0800
ARR2_BASE: i32 = 0x1000

STR_SOME_PTR: i32 = 0x4000
STR_1ST_PTR: i32 = 0x4020
STR_2ND_PTR: i32 = 0x4040
STR_3RD_PTR: i32 = 0x4060


def dhry_strcpy(dst: i32, src: i32) -> None:
    i: i32 = 0
    while 1:
        c: i32 = load_u8(src + i)
        store_u8(dst + i, c)
        if c == 0:
            break
        i = i + 1


def dhry_strcmp(a: i32, b: i32) -> i32:
    i: i32 = 0
    while 1:
        ca: i32 = load_u8(a + i)
        cb: i32 = load_u8(b + i)
        if ca == 0 or ca != cb:
            return ca - cb
        i = i + 1
    return 0


def structassign(dst: i32, src: i32) -> None:
    off: i32 = 0
    while off < 48:
        store_i32(dst + off, load_i32(src + off))
        off = off + 4


def Func_3(Enum_Par_Val: i32) -> i32:
    Enum_Loc: i32 = Enum_Par_Val
    if Enum_Loc == Ident_3:
        return 1
    return 0


def Proc_6(Enum_Val_Par: i32, Enum_Ref_Addr: i32) -> None:
    store_i32(Enum_Ref_Addr, Enum_Val_Par)
    if Func_3(Enum_Val_Par) == 0:
        store_i32(Enum_Ref_Addr, Ident_4)
    if Enum_Val_Par == Ident_1:
        store_i32(Enum_Ref_Addr, Ident_1)
    elif Enum_Val_Par == Ident_2:
        if load_i32(G_INT_GLOB) > 100:
            store_i32(Enum_Ref_Addr, Ident_1)
        else:
            store_i32(Enum_Ref_Addr, Ident_4)
    elif Enum_Val_Par == Ident_3:
        store_i32(Enum_Ref_Addr, Ident_2)
    elif Enum_Val_Par == Ident_5:
        store_i32(Enum_Ref_Addr, Ident_3)


def Proc_7(Int_1_Par_Val: i32, Int_2_Par_Val: i32, Int_Ref_Addr: i32) -> None:
    Int_Loc: i32 = Int_1_Par_Val + 2
    store_i32(Int_Ref_Addr, Int_2_Par_Val + Int_Loc)


def Proc_8(Arr_1_Par_Ref: i32, Arr_2_Par_Ref: i32, Int_1_Par_Val: i32, Int_2_Par_Val: i32) -> None:
    Int_Loc: i32 = Int_1_Par_Val + 5
    store_i32(Arr_1_Par_Ref + (Int_Loc << 2), Int_2_Par_Val)
    store_i32(Arr_1_Par_Ref + ((Int_Loc + 1) << 2), load_i32(Arr_1_Par_Ref + (Int_Loc << 2)))
    store_i32(Arr_1_Par_Ref + ((Int_Loc + 30) << 2), Int_Loc)
    Int_Index: i32 = Int_Loc
    while Int_Index <= Int_Loc + 1:
        store_i32(Arr_2_Par_Ref + ((Int_Loc * 50 + Int_Index) << 2), Int_Loc)
        Int_Index = Int_Index + 1
    a2_prev_addr: i32 = Arr_2_Par_Ref + ((Int_Loc * 50 + Int_Loc - 1) << 2)
    store_i32(a2_prev_addr, load_i32(a2_prev_addr) + 1)
    store_i32(
        Arr_2_Par_Ref + (((Int_Loc + 20) * 50 + Int_Loc) << 2),
        load_i32(Arr_1_Par_Ref + (Int_Loc << 2)),
    )
    store_i32(G_INT_GLOB, 5)


def Func_1(Ch_1_Par_Val: i32, Ch_2_Par_Val: i32) -> i32:
    Ch_1_Loc: i32 = Ch_1_Par_Val
    Ch_2_Loc: i32 = Ch_1_Loc
    if Ch_2_Loc != Ch_2_Par_Val:
        return Ident_1
    else:
        store_i32(G_CH1_GLOB, Ch_1_Loc)
        return Ident_2


def Func_2(Str_1_Par_Ref: i32, Str_2_Par_Ref: i32) -> i32:
    Int_Loc: i32 = 2
    Ch_Loc: i32 = 0
    while Int_Loc <= 2:
        if Func_1(load_u8(Str_1_Par_Ref + Int_Loc), load_u8(Str_2_Par_Ref + Int_Loc + 1)) == Ident_1:
            Ch_Loc = 65
            Int_Loc = Int_Loc + 1
    if Ch_Loc >= 87 and Ch_Loc < 90:
        Int_Loc = 7
    if Ch_Loc == 82:
        return 1
    else:
        if dhry_strcmp(Str_1_Par_Ref, Str_2_Par_Ref) > 0:
            Int_Loc = Int_Loc + 7
            store_i32(G_INT_GLOB, Int_Loc)
            return 1
        else:
            return 0


def Proc_3(Ptr_Ref_Addr: i32) -> None:
    pg: i32 = load_i32(G_PTR_GLOB)
    if pg != 0:
        store_i32(Ptr_Ref_Addr, load_i32(pg))
    Proc_7(10, load_i32(G_INT_GLOB), pg + 12)


def Proc_1(Ptr_Val_Par: i32) -> None:
    Next_Record: i32 = load_i32(Ptr_Val_Par)
    pg: i32 = load_i32(G_PTR_GLOB)
    structassign(Next_Record, pg)
    store_i32(Ptr_Val_Par + 12, 5)
    store_i32(Next_Record + 12, load_i32(Ptr_Val_Par + 12))
    store_i32(Next_Record, load_i32(Ptr_Val_Par))
    Proc_3(Next_Record)
    if load_i32(Next_Record + 4) == Ident_1:
        store_i32(Next_Record + 12, 6)
        Proc_6(load_i32(Ptr_Val_Par + 8), Next_Record + 8)
        store_i32(Next_Record, load_i32(pg))
        Proc_7(load_i32(Next_Record + 12), 10, Next_Record + 12)
    else:
        structassign(Ptr_Val_Par, load_i32(Ptr_Val_Par))


def Proc_2(Int_Ref_Addr: i32) -> None:
    Int_Loc: i32 = load_i32(Int_Ref_Addr) + 10
    Enum_Loc: i32 = 0
    while 1:
        if load_i32(G_CH1_GLOB) == 65:
            Int_Loc = Int_Loc - 1
            store_i32(Int_Ref_Addr, Int_Loc - load_i32(G_INT_GLOB))
            Enum_Loc = Ident_1
        if Enum_Loc == Ident_1:
            break


def Proc_4() -> None:
    Bool_Loc: i32 = 1 if load_i32(G_CH1_GLOB) == 65 else 0
    store_i32(G_BOOL_GLOB, Bool_Loc | load_i32(G_BOOL_GLOB))
    store_i32(G_CH2_GLOB, 66)


def Proc_5() -> None:
    store_i32(G_CH1_GLOB, 65)
    store_i32(G_BOOL_GLOB, 0)


def fnv1a_u64(h: u64, val: u64) -> u64:
    i: i32 = 0
    while i < 8:
        b: u64 = u64_and(u64_shr(val, u64_from_u32(i << 3)), u64_from_u32(0xFF))
        h = u64_xor(h, b)
        h = u64_mul(h, u64_const_prime())
        i = i + 1
    return h


def hash_str_u64(h: u64, s: i32) -> u64:
    i: i32 = 0
    while 1:
        c: i32 = load_u8(s + i)
        if c == 0:
            break
        h = fnv1a_u64(h, u64_from_u32(c))
        i = i + 1
    return fnv1a_u64(h, u64_from_u32(0xFF))


def dhrystone_setup() -> None:
    i: i32 = 0
    while i < 50:
        store_i32(ARR1_BASE + (i << 2), 0)
        i = i + 1
    i = 0
    while i < 2500:
        store_i32(ARR2_BASE + (i << 2), 0)
        i = i + 1
    store_i32(G_INT_GLOB, 0)
    store_i32(G_BOOL_GLOB, 0)
    store_i32(G_CH1_GLOB, 0)
    store_i32(G_CH2_GLOB, 0)
    off: i32 = 0
    while off < 64:
        store_i32(REC0_ADDR + off, 0)
        store_i32(REC1_ADDR + off, 0)
        off = off + 4
    store_i32(G_NEXT_PTR, REC0_ADDR)
    store_i32(G_PTR_GLOB, REC1_ADDR)
    store_i32(REC1_ADDR, REC0_ADDR)
    store_i32(REC1_ADDR + 4, Ident_1)
    store_i32(REC1_ADDR + 8, Ident_3)
    store_i32(REC1_ADDR + 12, 40)
    dhry_strcpy(REC1_ADDR + 16, STR_SOME_PTR)
    dhry_strcpy(STR1_LOC_ADDR, STR_1ST_PTR)
    store_i32(ARR2_BASE + ((8 * 50 + 7) << 2), 10)
    store_i32(G_BEGIN_TIME, 1000)
    store_i32(G_END_TIME, 2000)
    store_i32(G_USER_TIME, 1000)


def dhrystone_loop(runs: i32) -> i32:
    Int_1_Loc: i32 = 0
    Int_2_Loc: i32 = 0
    Int_3_Loc: i32 = 0
    Enum_Loc: i32 = 0
    Run_Index: i32 = 1
    while Run_Index <= runs:
        Proc_5()
        Proc_4()
        Int_1_Loc = 2
        Int_2_Loc = 3
        dhry_strcpy(STR2_LOC_ADDR, STR_2ND_PTR)
        Enum_Loc = Ident_2
        f2: i32 = Func_2(STR1_LOC_ADDR, STR2_LOC_ADDR)
        store_i32(G_BOOL_GLOB, 1 if f2 == 0 else 0)
        while Int_1_Loc < Int_2_Loc:
            Int_3_Loc = 5 * Int_1_Loc - Int_2_Loc
            store_i32(REF_INT3_ADDR, Int_3_Loc)
            Proc_7(Int_1_Loc, Int_2_Loc, REF_INT3_ADDR)
            Int_3_Loc = load_i32(REF_INT3_ADDR)
            Int_1_Loc = Int_1_Loc + 1
        Proc_8(ARR1_BASE, ARR2_BASE, Int_1_Loc, Int_3_Loc)
        Proc_1(load_i32(G_PTR_GLOB))
        ch2: i32 = load_i32(G_CH2_GLOB)
        Ch_Index: i32 = 65
        while Ch_Index <= ch2:
            if Enum_Loc == Func_1(Ch_Index, 67):
                store_i32(REF_ENUM_ADDR, Enum_Loc)
                Proc_6(Ident_1, REF_ENUM_ADDR)
                Enum_Loc = load_i32(REF_ENUM_ADDR)
                dhry_strcpy(STR2_LOC_ADDR, STR_3RD_PTR)
                Int_2_Loc = Run_Index
                store_i32(G_INT_GLOB, Run_Index)
            Ch_Index = Ch_Index + 1
        Int_2_Loc = Int_2_Loc * Int_1_Loc
        Int_1_Loc = i32_div(Int_2_Loc, Int_3_Loc)
        Int_2_Loc = 7 * (Int_2_Loc - Int_3_Loc) - Int_1_Loc
        store_i32(REF_INT1_ADDR, Int_1_Loc)
        Proc_2(REF_INT1_ADDR)
        Int_1_Loc = load_i32(REF_INT1_ADDR)
        Run_Index = Run_Index + 1
    return Int_1_Loc


def dhrystone_verify(runs: i32) -> u64:
    pg: i32 = load_i32(G_PTR_GLOB)
    npg: i32 = load_i32(G_NEXT_PTR)
    failed: i32 = 0

    if load_i32(G_INT_GLOB) != 5:
        failed = failed + 1
    if load_i32(G_BOOL_GLOB) != 1:
        failed = failed + 1
    if load_i32(G_CH1_GLOB) != 65:
        failed = failed + 1
    if load_i32(G_CH2_GLOB) != 66:
        failed = failed + 1
    if load_i32(ARR1_BASE + (8 << 2)) != 7:
        failed = failed + 1
    if load_i32(ARR1_BASE + (9 << 2)) != 7:
        failed = failed + 1
    if load_i32(ARR1_BASE + (38 << 2)) != 8:
        failed = failed + 1
    if load_i32(ARR2_BASE + ((8 * 50 + 7) << 2)) != runs + 10:
        failed = failed + 1
    if load_i32(ARR2_BASE + ((8 * 50 + 8) << 2)) != 8:
        failed = failed + 1
    if load_i32(ARR2_BASE + ((8 * 50 + 9) << 2)) != 8:
        failed = failed + 1
    if load_i32(ARR2_BASE + ((28 * 50 + 8) << 2)) != 7:
        failed = failed + 1
    if load_i32(pg) != npg:
        failed = failed + 1
    if load_i32(npg) != npg:
        failed = failed + 1
    if load_i32(pg + 4) != Ident_1:
        failed = failed + 1
    if load_i32(pg + 8) != Ident_3:
        failed = failed + 1
    if load_i32(pg + 12) != 17:
        failed = failed + 1
    if dhry_strcmp(pg + 16, STR_SOME_PTR) != 0:
        failed = failed + 1
    if load_i32(npg + 4) != Ident_1:
        failed = failed + 1
    if load_i32(npg + 8) != Ident_2:
        failed = failed + 1
    if load_i32(npg + 12) != 18:
        failed = failed + 1
    if dhry_strcmp(npg + 16, STR_SOME_PTR) != 0:
        failed = failed + 1
    ut: i32 = load_i32(G_USER_TIME)
    if ut != load_i32(G_END_TIME) - load_i32(G_BEGIN_TIME) or ut <= 0:
        failed = failed + 1
    if failed != 0:
        return u64_from_u32(0)

    h: u64 = u64_const_offset()
    h = fnv1a_u64(h, u64_from_u32(load_i32(G_INT_GLOB)))
    h = fnv1a_u64(h, u64_from_u32(load_i32(G_BOOL_GLOB)))
    h = fnv1a_u64(h, u64_from_u32(load_i32(G_CH1_GLOB)))
    h = fnv1a_u64(h, u64_from_u32(load_i32(G_CH2_GLOB)))
    h = fnv1a_u64(h, u64_from_u32(load_i32(ARR1_BASE + (8 << 2))))
    h = fnv1a_u64(h, u64_from_u32(load_i32(ARR1_BASE + (9 << 2))))
    h = fnv1a_u64(h, u64_from_u32(load_i32(ARR1_BASE + (38 << 2))))
    h = fnv1a_u64(h, u64_from_u32(load_i32(ARR2_BASE + ((8 * 50 + 7) << 2))))
    h = fnv1a_u64(h, u64_from_u32(load_i32(ARR2_BASE + ((8 * 50 + 8) << 2))))
    h = fnv1a_u64(h, u64_from_u32(load_i32(ARR2_BASE + ((8 * 50 + 9) << 2))))
    h = fnv1a_u64(h, u64_from_u32(load_i32(ARR2_BASE + ((28 * 50 + 8) << 2))))
    h = fnv1a_u64(h, u64_from_u32(load_i32(pg + 4)))
    h = fnv1a_u64(h, u64_from_u32(load_i32(pg + 8)))
    h = fnv1a_u64(h, u64_from_u32(load_i32(pg + 12)))
    h = hash_str_u64(h, pg + 16)
    h = fnv1a_u64(h, u64_from_u32(load_i32(npg + 4)))
    h = fnv1a_u64(h, u64_from_u32(load_i32(npg + 8)))
    h = fnv1a_u64(h, u64_from_u32(load_i32(npg + 12)))
    h = hash_str_u64(h, npg + 16)
    return h


def run_dhrystone() -> u64:
    dhrystone_setup()
    dhrystone_loop(200)
    return dhrystone_verify(200)


if __name__ == "__main__":
    _host_init_mem()
    got = run_dhrystone()
    print(f"DHRYSTONE_PY_SIG=0x{got:016X} PASS={got == 0x6B705F33111484FF}")
    assert got == 0x6B705F33111484FF, f"Expected 0x6B705F33111484FF, got 0x{got:016X}"
