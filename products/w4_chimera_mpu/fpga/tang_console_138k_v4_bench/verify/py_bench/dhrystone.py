# SPDX-License-Identifier: Apache-2.0
# Bit-exact Dhrystone 2.2 in Pure Python (CPython 3 & MicroPython compatible)
# Reference: tests/benchmarks/vendor/dhrystone/{dhrystone.c,dhrystone_main.c}
# Verification: all 22 architectural integrity checks + exact FNV-1a 64-bit hash
#   Golden 64-bit signature (N=200 runs): 0x6B705F33111484FF

Ident_1 = 0
Ident_2 = 1
Ident_3 = 2
Ident_4 = 3
Ident_5 = 4


class Record:
    def __init__(self):
        self.Ptr_Comp = None
        self.Discr = 0
        self.Enum_Comp = 0
        self.Int_Comp = 0
        self.Str_Comp = ""

    def assign_from(self, other):
        self.Ptr_Comp = other.Ptr_Comp
        self.Discr = other.Discr
        self.Enum_Comp = other.Enum_Comp
        self.Int_Comp = other.Int_Comp
        self.Str_Comp = other.Str_Comp


# Global state matching Dhrystone 2.2 C globals
Ptr_Glob = None
Next_Ptr_Glob = None
Int_Glob = 0
Bool_Glob = 0
Ch_1_Glob = ""
Ch_2_Glob = ""
Arr_1_Glob = None
Arr_2_Glob = None
Begin_Time = 0
End_Time = 0
User_Time = 0
_Fake_Time = 0
_N_Runs = 200
_Str_1_Loc = ""


def _next_time():
    global _Fake_Time
    _Fake_Time += 1000
    return _Fake_Time


def Func_1(Ch_1_Par_Val, Ch_2_Par_Val):
    global Ch_1_Glob
    Ch_1_Loc = Ch_1_Par_Val
    Ch_2_Loc = Ch_1_Loc
    if Ch_2_Loc != Ch_2_Par_Val:
        return Ident_1
    Ch_1_Glob = Ch_1_Loc
    return Ident_2


def Func_2(Str_1_Par_Ref, Str_2_Par_Ref):
    global Int_Glob
    Int_Loc = 2
    Ch_Loc = ""
    while Int_Loc <= 2:
        if Func_1(Str_1_Par_Ref[Int_Loc], Str_2_Par_Ref[Int_Loc + 1]) == Ident_1:
            Ch_Loc = "A"
            Int_Loc += 1
    if Ch_Loc >= "W" and Ch_Loc < "Z":
        Int_Loc = 7
    if Ch_Loc == "R":
        return 1
    if Str_1_Par_Ref > Str_2_Par_Ref:
        Int_Loc += 7
        Int_Glob = Int_Loc
        return 1
    return 0


def Func_3(Enum_Par_Val):
    Enum_Loc = Enum_Par_Val
    if Enum_Loc == Ident_3:
        return 1
    return 0


def Proc_6(Enum_Val_Par):
    Enum_Ref_Par = Enum_Val_Par
    if not Func_3(Enum_Val_Par):
        Enum_Ref_Par = Ident_4
    if Enum_Val_Par == Ident_1:
        Enum_Ref_Par = Ident_1
    elif Enum_Val_Par == Ident_2:
        if Int_Glob > 100:
            Enum_Ref_Par = Ident_1
        else:
            Enum_Ref_Par = Ident_4
    elif Enum_Val_Par == Ident_3:
        Enum_Ref_Par = Ident_2
    elif Enum_Val_Par == Ident_4:
        pass
    elif Enum_Val_Par == Ident_5:
        Enum_Ref_Par = Ident_3
    return Enum_Ref_Par


def Proc_7(Int_1_Par_Val, Int_2_Par_Val):
    Int_Loc = Int_1_Par_Val + 2
    return Int_2_Par_Val + Int_Loc


def Proc_8(Arr_1_Par_Ref, Arr_2_Par_Ref, Int_1_Par_Val, Int_2_Par_Val):
    global Int_Glob
    Int_Loc = Int_1_Par_Val + 5
    Arr_1_Par_Ref[Int_Loc] = Int_2_Par_Val
    Arr_1_Par_Ref[Int_Loc + 1] = Arr_1_Par_Ref[Int_Loc]
    Arr_1_Par_Ref[Int_Loc + 30] = Int_Loc
    row = Arr_2_Par_Ref[Int_Loc]
    for Int_Index in range(Int_Loc, Int_Loc + 2):
        row[Int_Index] = Int_Loc
    row[Int_Loc - 1] += 1
    Arr_2_Par_Ref[Int_Loc + 20][Int_Loc] = Arr_1_Par_Ref[Int_Loc]
    Int_Glob = 5


def Proc_3(Ptr_Ref_Par):
    if Ptr_Glob is not None:
        Ptr_Ref_Par = Ptr_Glob.Ptr_Comp
    Ptr_Glob.Int_Comp = Proc_7(10, Int_Glob)
    return Ptr_Ref_Par


def Proc_1(Ptr_Val_Par):
    Next_Record = Ptr_Val_Par.Ptr_Comp
    Next_Record.assign_from(Ptr_Glob)
    Ptr_Val_Par.Int_Comp = 5
    Next_Record.Int_Comp = Ptr_Val_Par.Int_Comp
    Next_Record.Ptr_Comp = Ptr_Val_Par.Ptr_Comp
    Next_Record.Ptr_Comp = Proc_3(Next_Record.Ptr_Comp)
    if Next_Record.Discr == Ident_1:
        Next_Record.Int_Comp = 6
        Next_Record.Enum_Comp = Proc_6(Ptr_Val_Par.Enum_Comp)
        Next_Record.Ptr_Comp = Ptr_Glob.Ptr_Comp
        Next_Record.Int_Comp = Proc_7(Next_Record.Int_Comp, 10)
    else:
        Ptr_Val_Par.assign_from(Ptr_Val_Par.Ptr_Comp)


def Proc_2(Int_Par_Ref):
    Int_Loc = Int_Par_Ref + 10
    Enum_Loc = -1
    while True:
        if Ch_1_Glob == "A":
            Int_Loc -= 1
            Int_Par_Ref = Int_Loc - Int_Glob
            Enum_Loc = Ident_1
        if Enum_Loc == Ident_1:
            break
    return Int_Par_Ref


def Proc_4():
    global Bool_Glob, Ch_2_Glob
    Bool_Loc = 1 if Ch_1_Glob == "A" else 0
    Bool_Glob = Bool_Loc | Bool_Glob
    Ch_2_Glob = "B"


def Proc_5():
    global Ch_1_Glob, Bool_Glob
    Ch_1_Glob = "A"
    Bool_Glob = 0


def dhrystone_setup(n_runs=200):
    global Ptr_Glob, Next_Ptr_Glob, Int_Glob, Bool_Glob, Ch_1_Glob, Ch_2_Glob
    global Arr_1_Glob, Arr_2_Glob, Begin_Time, End_Time, User_Time
    global _Fake_Time, _N_Runs, _Str_1_Loc

    _N_Runs = n_runs
    _Fake_Time = 0
    Begin_Time = 0
    End_Time = 0
    User_Time = 0
    Int_Glob = 0
    Bool_Glob = 0
    Ch_1_Glob = ""
    Ch_2_Glob = ""

    Arr_1_Glob = [0] * 50
    Arr_2_Glob = [[0] * 50 for _ in range(50)]
    Arr_2_Glob[8][7] = 10

    Next_Ptr_Glob = Record()
    Ptr_Glob = Record()
    Ptr_Glob.Ptr_Comp = Next_Ptr_Glob
    Ptr_Glob.Discr = Ident_1
    Ptr_Glob.Enum_Comp = Ident_3
    Ptr_Glob.Int_Comp = 40
    Ptr_Glob.Str_Comp = "DHRYSTONE PROGRAM, SOME STRING"
    _Str_1_Loc = "DHRYSTONE PROGRAM, 1'ST STRING"


def dhrystone_timed():
    global Bool_Glob, Int_Glob, Begin_Time, End_Time, User_Time

    Str_1_Loc = _Str_1_Loc
    n_runs = _N_Runs
    Begin_Time = _next_time()

    for Run_Index in range(1, n_runs + 1):
        Proc_5()
        Proc_4()
        Int_1_Loc = 2
        Int_2_Loc = 3
        Str_2_Loc = "DHRYSTONE PROGRAM, 2'ND STRING"
        Enum_Loc = Ident_2
        Bool_Glob = 0 if Func_2(Str_1_Loc, Str_2_Loc) else 1
        while Int_1_Loc < Int_2_Loc:
            Int_3_Loc = 5 * Int_1_Loc - Int_2_Loc
            Int_3_Loc = Proc_7(Int_1_Loc, Int_2_Loc)
            Int_1_Loc += 1
        Proc_8(Arr_1_Glob, Arr_2_Glob, Int_1_Loc, Int_3_Loc)
        Proc_1(Ptr_Glob)
        ch_end = ord(Ch_2_Glob)
        ch_code = 65  # 'A'
        while ch_code <= ch_end:
            if Enum_Loc == Func_1(chr(ch_code), "C"):
                Enum_Loc = Proc_6(Ident_1)
                Str_2_Loc = "DHRYSTONE PROGRAM, 3'RD STRING"
                Int_2_Loc = Run_Index
                Int_Glob = Run_Index
            ch_code += 1
        Int_2_Loc = Int_2_Loc * Int_1_Loc
        Int_1_Loc = Int_2_Loc // Int_3_Loc
        Int_2_Loc = 7 * (Int_2_Loc - Int_3_Loc) - Int_1_Loc
        Int_1_Loc = Proc_2(Int_1_Loc)

    End_Time = _next_time()
    User_Time = End_Time - Begin_Time
    return 0


def _fnv1a_u64(h, val):
    mask = 0xFFFFFFFFFFFFFFFF
    prime = 0x100000001B3
    val &= mask
    for i in range(8):
        h ^= (val >> (i * 8)) & 0xFF
        h = (h * prime) & mask
    return h


def _hash_str_u64(h, s):
    for ch in s:
        h = _fnv1a_u64(h, ord(ch))
    return _fnv1a_u64(h, 0xFF)


def dhrystone_verify():
    failed = 0
    if Int_Glob != 5:
        failed += 1
    if Bool_Glob != 1:
        failed += 1
    if Ch_1_Glob != "A":
        failed += 1
    if Ch_2_Glob != "B":
        failed += 1
    if Arr_1_Glob[8] != 7:
        failed += 1
    if Arr_1_Glob[9] != 7:
        failed += 1
    if Arr_1_Glob[38] != 8:
        failed += 1
    if Arr_2_Glob[8][7] != 10 + _N_Runs:
        failed += 1
    if Arr_2_Glob[8][8] != 8:
        failed += 1
    if Arr_2_Glob[8][9] != 8:
        failed += 1
    if Arr_2_Glob[28][8] != 7:
        failed += 1
    if Ptr_Glob.Ptr_Comp is not Next_Ptr_Glob:
        failed += 1
    if Next_Ptr_Glob.Ptr_Comp is not Next_Ptr_Glob:
        failed += 1
    if Ptr_Glob.Discr != Ident_1:
        failed += 1
    if Ptr_Glob.Enum_Comp != Ident_3:
        failed += 1
    if Ptr_Glob.Int_Comp != 17:
        failed += 1
    if Ptr_Glob.Str_Comp != "DHRYSTONE PROGRAM, SOME STRING":
        failed += 1
    if Next_Ptr_Glob.Discr != Ident_1:
        failed += 1
    if Next_Ptr_Glob.Enum_Comp != Ident_2:
        failed += 1
    if Next_Ptr_Glob.Int_Comp != 18:
        failed += 1
    if Next_Ptr_Glob.Str_Comp != "DHRYSTONE PROGRAM, SOME STRING":
        failed += 1
    if not (User_Time == End_Time - Begin_Time and User_Time > 0):
        failed += 1
    if failed != 0:
        return 0

    h = 0xCBF29CE484222325
    h = _fnv1a_u64(h, Int_Glob & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Bool_Glob & 0xFFFFFFFF)
    h = _fnv1a_u64(h, ord(Ch_1_Glob))
    h = _fnv1a_u64(h, ord(Ch_2_Glob))
    h = _fnv1a_u64(h, Arr_1_Glob[8] & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Arr_1_Glob[9] & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Arr_1_Glob[38] & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Arr_2_Glob[8][7] & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Arr_2_Glob[8][8] & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Arr_2_Glob[8][9] & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Arr_2_Glob[28][8] & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Ptr_Glob.Discr & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Ptr_Glob.Enum_Comp & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Ptr_Glob.Int_Comp & 0xFFFFFFFF)
    h = _hash_str_u64(h, Ptr_Glob.Str_Comp)
    h = _fnv1a_u64(h, Next_Ptr_Glob.Discr & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Next_Ptr_Glob.Enum_Comp & 0xFFFFFFFF)
    h = _fnv1a_u64(h, Next_Ptr_Glob.Int_Comp & 0xFFFFFFFF)
    h = _hash_str_u64(h, Next_Ptr_Glob.Str_Comp)
    return h


def dhrystone_run_all(n_runs=200):
    dhrystone_setup(n_runs)
    dhrystone_timed()
    return dhrystone_verify()


if __name__ == "__main__":
    sig = dhrystone_run_all(200)
    print("Dhrystone 2.2 (N=200) sig=0x%016X exp=0x6B705F33111484FF %s" % (
        sig, "PASS" if sig == 0x6B705F33111484FF else "FAIL"
    ))
    assert sig == 0x6B705F33111484FF
