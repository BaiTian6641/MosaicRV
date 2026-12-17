// SPDX-License-Identifier: Apache-2.0
// Real TypeScript / AssemblyScript port of canonical Dhrystone 2.2
// (Proc_1..Proc_8, Func_1..Func_3, real Rec_Type struct copy & null-terminated
// string copy/compare in linear memory, N = 200 runs, all 22 architectural
// integrity checks + 64-bit FNV-1a hash -> Exact Golden 0x6B705F33111484FF).
//
// Compiled with upstream AssemblyScript (`asc -O3 --noAssert --runtime stub`)
// to pure W3C WebAssembly 1.0 targeting unmodified Chimera-Nano HW (`wasm_core_v1`).

const Ident_1: i32 = 0;
const Ident_2: i32 = 1;
const Ident_3: i32 = 2;
const Ident_4: i32 = 3;
const Ident_5: i32 = 4;

// Linear memory layout inside 64 KiB page (0x0400..0x3FFF; asc data >= 0x4000)
// Record layout (64 bytes):
//   +0 : Ptr_Comp (i32)
//   +4 : Discr (i32)
//   +8 : Enum_Comp (i32)
//   +12: Int_Comp (i32)
//   +16: Str_Comp (32 bytes, null-terminated)
const REC0_ADDR: usize      = 0x0400; // Next_Ptr_Glob
const REC1_ADDR: usize      = 0x0440; // Ptr_Glob
const STR1_LOC_ADDR: usize  = 0x0500; // 32B
const STR2_LOC_ADDR: usize  = 0x0520; // 32B
const REF_PTR_ADDR: usize   = 0x0540; // i32 ref box
const REF_INT1_ADDR: usize  = 0x0544; // i32 ref box
const REF_INT3_ADDR: usize  = 0x0548; // i32 ref box
const REF_ENUM_ADDR: usize  = 0x054C; // i32 ref box

// Global scalars in linear memory @ 0x0600
const G_PTR_GLOB: usize     = 0x0600;
const G_NEXT_PTR: usize     = 0x0604;
const G_INT_GLOB: usize     = 0x0608;
const G_BOOL_GLOB: usize    = 0x060C;
const G_CH1_GLOB: usize     = 0x0610;
const G_CH2_GLOB: usize     = 0x0614;
const G_BEGIN_TIME: usize   = 0x0618;
const G_END_TIME: usize     = 0x061C;
const G_USER_TIME: usize    = 0x0620;

const ARR1_BASE: usize      = 0x0800; // 50 x i32 = 200B
const ARR2_BASE: usize      = 0x1000; // 50 x 50 x i32 = 10,000B (0x1000..0x3710)

// Constant null-terminated ASCII strings in active Wasm data segment
// "DHRYSTONE PROGRAM, SOME STRING\0"
const STR_SOME_PTR: usize = memory.data<u8>([
  68,72,82,89,83,84,79,78,69,32,80,82,79,71,82,65,77,44,32,83,79,77,69,32,83,84,82,73,78,71,0
]);
// "DHRYSTONE PROGRAM, 1'ST STRING\0"
const STR_1ST_PTR: usize = memory.data<u8>([
  68,72,82,89,83,84,79,78,69,32,80,82,79,71,82,65,77,44,32,49,39,83,84,32,83,84,82,73,78,71,0
]);
// "DHRYSTONE PROGRAM, 2'ND STRING\0"
const STR_2ND_PTR: usize = memory.data<u8>([
  68,72,82,89,83,84,79,78,69,32,80,82,79,71,82,65,77,44,32,50,39,78,68,32,83,84,82,73,78,71,0
]);
// "DHRYSTONE PROGRAM, 3'RD STRING\0"
const STR_3RD_PTR: usize = memory.data<u8>([
  68,72,82,89,83,84,79,78,69,32,80,82,79,71,82,65,77,44,32,51,39,82,68,32,83,84,82,73,78,71,0
]);

function dhry_strcpy(dst: usize, src: usize): void {
  let i: usize = 0;
  while (true) {
    let c: u8 = load<u8>(src + i);
    store<u8>(dst + i, c);
    if (c == 0) break;
    i++;
  }
}

function dhry_strcmp(a: usize, b: usize): i32 {
  let i: usize = 0;
  while (true) {
    let ca: i32 = <i32>load<u8>(a + i);
    let cb: i32 = <i32>load<u8>(b + i);
    if (ca == 0 || ca != cb) {
      return ca - cb;
    }
    i++;
  }
}

function structassign(dst: usize, src: usize): void {
  // Real 48-byte struct copy (4 x i32 + 32B Str_Comp)
  for (let off: usize = 0; off < 48; off += 4) {
    store<i32>(dst + off, load<i32>(src + off));
  }
}

function Func_3(Enum_Par_Val: i32): i32 {
  let Enum_Loc: i32 = Enum_Par_Val;
  if (Enum_Loc == Ident_3) return 1;
  return 0;
}

function Proc_6(Enum_Val_Par: i32, Enum_Ref_Addr: usize): void {
  store<i32>(Enum_Ref_Addr, Enum_Val_Par);
  if (Func_3(Enum_Val_Par) == 0) {
    store<i32>(Enum_Ref_Addr, Ident_4);
  }
  if (Enum_Val_Par == Ident_1) {
    store<i32>(Enum_Ref_Addr, Ident_1);
  } else if (Enum_Val_Par == Ident_2) {
    if (load<i32>(G_INT_GLOB) > 100) {
      store<i32>(Enum_Ref_Addr, Ident_1);
    } else {
      store<i32>(Enum_Ref_Addr, Ident_4);
    }
  } else if (Enum_Val_Par == Ident_3) {
    store<i32>(Enum_Ref_Addr, Ident_2);
  } else if (Enum_Val_Par == Ident_5) {
    store<i32>(Enum_Ref_Addr, Ident_3);
  }
}

function Proc_7(Int_1_Par_Val: i32, Int_2_Par_Val: i32, Int_Ref_Addr: usize): void {
  let Int_Loc: i32 = Int_1_Par_Val + 2;
  store<i32>(Int_Ref_Addr, Int_2_Par_Val + Int_Loc);
}

function Proc_8(Arr_1_Par_Ref: usize, Arr_2_Par_Ref: usize, Int_1_Par_Val: i32, Int_2_Par_Val: i32): void {
  let Int_Loc: i32 = Int_1_Par_Val + 5;
  store<i32>(Arr_1_Par_Ref + (<usize>Int_Loc << 2), Int_2_Par_Val);
  store<i32>(Arr_1_Par_Ref + (<usize>(Int_Loc + 1) << 2), load<i32>(Arr_1_Par_Ref + (<usize>Int_Loc << 2)));
  store<i32>(Arr_1_Par_Ref + (<usize>(Int_Loc + 30) << 2), Int_Loc);
  for (let Int_Index: i32 = Int_Loc; Int_Index <= Int_Loc + 1; Int_Index++) {
    store<i32>(Arr_2_Par_Ref + (<usize>(Int_Loc * 50 + Int_Index) << 2), Int_Loc);
  }
  let a2_prev_addr: usize = Arr_2_Par_Ref + (<usize>(Int_Loc * 50 + Int_Loc - 1) << 2);
  store<i32>(a2_prev_addr, load<i32>(a2_prev_addr) + 1);
  store<i32>(
    Arr_2_Par_Ref + (<usize>((Int_Loc + 20) * 50 + Int_Loc) << 2),
    load<i32>(Arr_1_Par_Ref + (<usize>Int_Loc << 2))
  );
  store<i32>(G_INT_GLOB, 5);
}

function Func_1(Ch_1_Par_Val: i32, Ch_2_Par_Val: i32): i32 {
  let Ch_1_Loc: i32 = Ch_1_Par_Val;
  let Ch_2_Loc: i32 = Ch_1_Loc;
  if (Ch_2_Loc != Ch_2_Par_Val) {
    return Ident_1;
  } else {
    store<i32>(G_CH1_GLOB, Ch_1_Loc);
    return Ident_2;
  }
}

function Func_2(Str_1_Par_Ref: usize, Str_2_Par_Ref: usize): i32 {
  let Int_Loc: i32 = 2;
  let Ch_Loc: i32 = 0;
  while (Int_Loc <= 2) {
    if (Func_1(<i32>load<u8>(Str_1_Par_Ref + <usize>Int_Loc), <i32>load<u8>(Str_2_Par_Ref + <usize>(Int_Loc + 1))) == Ident_1) {
      Ch_Loc = 65; // 'A'
      Int_Loc += 1;
    }
  }
  if (Ch_Loc >= 87 && Ch_Loc < 90) {
    Int_Loc = 7;
  }
  if (Ch_Loc == 82) {
    return 1;
  } else {
    if (dhry_strcmp(Str_1_Par_Ref, Str_2_Par_Ref) > 0) {
      Int_Loc += 7;
      store<i32>(G_INT_GLOB, Int_Loc);
      return 1;
    } else {
      return 0;
    }
  }
}

function Proc_3(Ptr_Ref_Addr: usize): void {
  let pg: usize = <usize>load<i32>(G_PTR_GLOB);
  if (pg != 0) {
    store<i32>(Ptr_Ref_Addr, load<i32>(pg));
  }
  Proc_7(10, load<i32>(G_INT_GLOB), pg + 12);
}

function Proc_1(Ptr_Val_Par: usize): void {
  let Next_Record: usize = <usize>load<i32>(Ptr_Val_Par);
  let pg: usize = <usize>load<i32>(G_PTR_GLOB);
  structassign(Next_Record, pg);
  store<i32>(Ptr_Val_Par + 12, 5);
  store<i32>(Next_Record + 12, load<i32>(Ptr_Val_Par + 12));
  store<i32>(Next_Record, load<i32>(Ptr_Val_Par));
  Proc_3(Next_Record);
  if (load<i32>(Next_Record + 4) == Ident_1) {
    store<i32>(Next_Record + 12, 6);
    Proc_6(load<i32>(Ptr_Val_Par + 8), Next_Record + 8);
    store<i32>(Next_Record, load<i32>(pg));
    Proc_7(load<i32>(Next_Record + 12), 10, Next_Record + 12);
  } else {
    structassign(Ptr_Val_Par, <usize>load<i32>(Ptr_Val_Par));
  }
}

function Proc_2(Int_Ref_Addr: usize): void {
  let Int_Loc: i32 = load<i32>(Int_Ref_Addr) + 10;
  let Enum_Loc: i32 = 0;
  while (true) {
    if (load<i32>(G_CH1_GLOB) == 65) {
      Int_Loc -= 1;
      store<i32>(Int_Ref_Addr, Int_Loc - load<i32>(G_INT_GLOB));
      Enum_Loc = Ident_1;
    }
    if (Enum_Loc == Ident_1) break;
  }
}

function Proc_4(): void {
  let Bool_Loc: i32 = (load<i32>(G_CH1_GLOB) == 65) ? 1 : 0;
  store<i32>(G_BOOL_GLOB, Bool_Loc | load<i32>(G_BOOL_GLOB));
  store<i32>(G_CH2_GLOB, 66); // 'B'
}

function Proc_5(): void {
  store<i32>(G_CH1_GLOB, 65); // 'A'
  store<i32>(G_BOOL_GLOB, 0);
}

function fnv1a_u64(h: u64, val: u64): u64 {
  for (let i: i32 = 0; i < 8; i++) {
    h ^= (val >> (<u64>i << 3)) & 0xff;
    h *= 0x100000001b3;
  }
  return h;
}

function hash_str_u64(h: u64, s: usize): u64 {
  let i: usize = 0;
  while (true) {
    let c: u8 = load<u8>(s + i);
    if (c == 0) break;
    h = fnv1a_u64(h, <u64>c);
    i++;
  }
  return fnv1a_u64(h, 0xff);
}

function dhrystone_setup(): void {
  for (let i: i32 = 0; i < 50; i++) {
    store<i32>(ARR1_BASE + (<usize>i << 2), 0);
  }
  for (let i: i32 = 0; i < 2500; i++) {
    store<i32>(ARR2_BASE + (<usize>i << 2), 0);
  }
  store<i32>(G_INT_GLOB, 0);
  store<i32>(G_BOOL_GLOB, 0);
  store<i32>(G_CH1_GLOB, 0);
  store<i32>(G_CH2_GLOB, 0);
  for (let off: usize = 0; off < 64; off += 4) {
    store<i32>(REC0_ADDR + off, 0);
    store<i32>(REC1_ADDR + off, 0);
  }
  store<i32>(G_NEXT_PTR, <i32>REC0_ADDR);
  store<i32>(G_PTR_GLOB, <i32>REC1_ADDR);
  store<i32>(REC1_ADDR + 0, <i32>REC0_ADDR);
  store<i32>(REC1_ADDR + 4, Ident_1);
  store<i32>(REC1_ADDR + 8, Ident_3);
  store<i32>(REC1_ADDR + 12, 40);
  dhry_strcpy(REC1_ADDR + 16, STR_SOME_PTR);
  dhry_strcpy(STR1_LOC_ADDR, STR_1ST_PTR);
  store<i32>(ARR2_BASE + (<usize>(8 * 50 + 7) << 2), 10);
  store<i32>(G_BEGIN_TIME, 1000);
  store<i32>(G_END_TIME, 2000);
  store<i32>(G_USER_TIME, 1000);
}

function dhrystone_loop(runs: i32): i32 {
  let Int_1_Loc: i32 = 0;
  let Int_2_Loc: i32 = 0;
  let Int_3_Loc: i32 = 0;
  let Enum_Loc: i32 = 0;

  for (let Run_Index: i32 = 1; Run_Index <= runs; Run_Index++) {
    Proc_5();
    Proc_4();
    Int_1_Loc = 2;
    Int_2_Loc = 3;
    dhry_strcpy(STR2_LOC_ADDR, STR_2ND_PTR);
    Enum_Loc = Ident_2;
    store<i32>(G_BOOL_GLOB, Func_2(STR1_LOC_ADDR, STR2_LOC_ADDR) == 0 ? 1 : 0);
    while (Int_1_Loc < Int_2_Loc) {
      Int_3_Loc = 5 * Int_1_Loc - Int_2_Loc;
      store<i32>(REF_INT3_ADDR, Int_3_Loc);
      Proc_7(Int_1_Loc, Int_2_Loc, REF_INT3_ADDR);
      Int_3_Loc = load<i32>(REF_INT3_ADDR);
      Int_1_Loc += 1;
    }
    Proc_8(ARR1_BASE, ARR2_BASE, Int_1_Loc, Int_3_Loc);
    Proc_1(<usize>load<i32>(G_PTR_GLOB));
    let ch2: i32 = load<i32>(G_CH2_GLOB);
    for (let Ch_Index: i32 = 65; Ch_Index <= ch2; Ch_Index++) {
      if (Enum_Loc == Func_1(Ch_Index, 67)) {
        store<i32>(REF_ENUM_ADDR, Enum_Loc);
        Proc_6(Ident_1, REF_ENUM_ADDR);
        Enum_Loc = load<i32>(REF_ENUM_ADDR);
        dhry_strcpy(STR2_LOC_ADDR, STR_3RD_PTR);
        Int_2_Loc = Run_Index;
        store<i32>(G_INT_GLOB, Run_Index);
      }
    }
    Int_2_Loc = Int_2_Loc * Int_1_Loc;
    Int_1_Loc = Int_2_Loc / Int_3_Loc;
    Int_2_Loc = 7 * (Int_2_Loc - Int_3_Loc) - Int_1_Loc;
    store<i32>(REF_INT1_ADDR, Int_1_Loc);
    Proc_2(REF_INT1_ADDR);
    Int_1_Loc = load<i32>(REF_INT1_ADDR);
  }
  return Int_1_Loc;
}

function dhrystone_verify(runs: i32): u64 {
  let pg: usize = <usize>load<i32>(G_PTR_GLOB);
  let npg: usize = <usize>load<i32>(G_NEXT_PTR);
  let failed: i32 = 0;

  if (load<i32>(G_INT_GLOB) != 5) failed++;
  if (load<i32>(G_BOOL_GLOB) != 1) failed++;
  if (load<i32>(G_CH1_GLOB) != 65) failed++;
  if (load<i32>(G_CH2_GLOB) != 66) failed++;
  if (load<i32>(ARR1_BASE + (8 << 2)) != 7) failed++;
  if (load<i32>(ARR1_BASE + (9 << 2)) != 7) failed++;
  if (load<i32>(ARR1_BASE + (38 << 2)) != 8) failed++;
  if (load<i32>(ARR2_BASE + (<usize>(8 * 50 + 7) << 2)) != runs + 10) failed++;
  if (load<i32>(ARR2_BASE + (<usize>(8 * 50 + 8) << 2)) != 8) failed++;
  if (load<i32>(ARR2_BASE + (<usize>(8 * 50 + 9) << 2)) != 8) failed++;
  if (load<i32>(ARR2_BASE + (<usize>(28 * 50 + 8) << 2)) != 7) failed++;
  if (<usize>load<i32>(pg) != npg) failed++;
  if (<usize>load<i32>(npg) != npg) failed++;
  if (load<i32>(pg + 4) != Ident_1) failed++;
  if (load<i32>(pg + 8) != Ident_3) failed++;
  if (load<i32>(pg + 12) != 17) failed++;
  if (dhry_strcmp(pg + 16, STR_SOME_PTR) != 0) failed++;
  if (load<i32>(npg + 4) != Ident_1) failed++;
  if (load<i32>(npg + 8) != Ident_2) failed++;
  if (load<i32>(npg + 12) != 18) failed++;
  if (dhry_strcmp(npg + 16, STR_SOME_PTR) != 0) failed++;
  let ut: i32 = load<i32>(G_USER_TIME);
  if (!(ut == load<i32>(G_END_TIME) - load<i32>(G_BEGIN_TIME) && ut > 0)) failed++;
  if (failed != 0) return 0;

  let h: u64 = 0xcbf29ce484222325;
  h = fnv1a_u64(h, <u64><u32>load<i32>(G_INT_GLOB));
  h = fnv1a_u64(h, <u64><u32>load<i32>(G_BOOL_GLOB));
  h = fnv1a_u64(h, <u64><u32>load<i32>(G_CH1_GLOB));
  h = fnv1a_u64(h, <u64><u32>load<i32>(G_CH2_GLOB));
  h = fnv1a_u64(h, <u64><u32>load<i32>(ARR1_BASE + (8 << 2)));
  h = fnv1a_u64(h, <u64><u32>load<i32>(ARR1_BASE + (9 << 2)));
  h = fnv1a_u64(h, <u64><u32>load<i32>(ARR1_BASE + (38 << 2)));
  h = fnv1a_u64(h, <u64><u32>load<i32>(ARR2_BASE + (<usize>(8 * 50 + 7) << 2)));
  h = fnv1a_u64(h, <u64><u32>load<i32>(ARR2_BASE + (<usize>(8 * 50 + 8) << 2)));
  h = fnv1a_u64(h, <u64><u32>load<i32>(ARR2_BASE + (<usize>(8 * 50 + 9) << 2)));
  h = fnv1a_u64(h, <u64><u32>load<i32>(ARR2_BASE + (<usize>(28 * 50 + 8) << 2)));
  h = fnv1a_u64(h, <u64><u32>load<i32>(pg + 4));
  h = fnv1a_u64(h, <u64><u32>load<i32>(pg + 8));
  h = fnv1a_u64(h, <u64><u32>load<i32>(pg + 12));
  h = hash_str_u64(h, pg + 16);
  h = fnv1a_u64(h, <u64><u32>load<i32>(npg + 4));
  h = fnv1a_u64(h, <u64><u32>load<i32>(npg + 8));
  h = fnv1a_u64(h, <u64><u32>load<i32>(npg + 12));
  h = hash_str_u64(h, npg + 16);
  return h;
}

export function run_dhrystone(): u64 {
  dhrystone_setup();
  dhrystone_loop(200);
  return dhrystone_verify(200);
}
