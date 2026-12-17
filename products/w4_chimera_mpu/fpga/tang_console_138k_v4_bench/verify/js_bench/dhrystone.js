// SPDX-License-Identifier: Apache-2.0
// Faithful ES5.1 JavaScript port of Dhrystone 2.2 (Proc_1..Proc_8, Func_1..Func_3)
// Implements all 22 integrity checks and exact 64-bit FNV-1a architectural hash
// matching fw_v55_sv39_bench.c -> Golden 0x6B705F33111484FF (at N=200 runs).

var Ident_1 = 0;
var Ident_2 = 1;
var Ident_3 = 2;
var Ident_4 = 3;
var Ident_5 = 4;

var Ptr_Glob = null;
var Next_Ptr_Glob = null;
var Int_Glob = 0;
var Bool_Glob = 0;
var Ch_1_Glob = 0;
var Ch_2_Glob = 0;
var Arr_1_Glob = null;
var Arr_2_Glob = null;
var Begin_Time = 0;
var End_Time = 0;
var User_Time = 0;

function make_record() {
  return {
    Ptr_Comp: null,
    Discr: 0,
    Enum_Comp: 0,
    Int_Comp: 0,
    Str_Comp: ""
  };
}

function structassign(dst, src) {
  dst.Ptr_Comp = src.Ptr_Comp;
  dst.Discr = src.Discr;
  dst.Enum_Comp = src.Enum_Comp;
  dst.Int_Comp = src.Int_Comp;
  dst.Str_Comp = src.Str_Comp;
}

function dhry_strcmp(a, b) {
  var la = a.length;
  var lb = b.length;
  var n = la < lb ? la : lb;
  var i = 0;
  for (i = 0; i < n; i++) {
    var ca = a.charCodeAt(i);
    var cb = b.charCodeAt(i);
    if (ca !== cb) {
      return ca - cb;
    }
  }
  return la - lb;
}

function Func_3(Enum_Par_Val) {
  var Enum_Loc = Enum_Par_Val;
  if (Enum_Loc === Ident_3) {
    return 1;
  }
  return 0;
}

function Proc_6(Enum_Val_Par, Enum_Ref_Box) {
  Enum_Ref_Box.v = Enum_Val_Par;
  if (!Func_3(Enum_Val_Par)) {
    Enum_Ref_Box.v = Ident_4;
  }
  switch (Enum_Val_Par) {
    case Ident_1:
      Enum_Ref_Box.v = Ident_1;
      break;
    case Ident_2:
      if (Int_Glob > 100) {
        Enum_Ref_Box.v = Ident_1;
      } else {
        Enum_Ref_Box.v = Ident_4;
      }
      break;
    case Ident_3:
      Enum_Ref_Box.v = Ident_2;
      break;
    case Ident_4:
      break;
    case Ident_5:
      Enum_Ref_Box.v = Ident_3;
      break;
  }
}

function Proc_7(Int_1_Par_Val, Int_2_Par_Val, Int_Ref_Box) {
  var Int_Loc = (Int_1_Par_Val + 2) | 0;
  Int_Ref_Box.v = (Int_2_Par_Val + Int_Loc) | 0;
}

function Proc_8(Arr_1_Par_Ref, Arr_2_Par_Ref, Int_1_Par_Val, Int_2_Par_Val) {
  var Int_Index = 0;
  var Int_Loc = (Int_1_Par_Val + 5) | 0;
  Arr_1_Par_Ref[Int_Loc] = Int_2_Par_Val;
  Arr_1_Par_Ref[Int_Loc + 1] = Arr_1_Par_Ref[Int_Loc];
  Arr_1_Par_Ref[Int_Loc + 30] = Int_Loc;
  for (Int_Index = Int_Loc; Int_Index <= Int_Loc + 1; ++Int_Index) {
    Arr_2_Par_Ref[Int_Loc][Int_Index] = Int_Loc;
  }
  Arr_2_Par_Ref[Int_Loc][Int_Loc - 1] = (Arr_2_Par_Ref[Int_Loc][Int_Loc - 1] + 1) | 0;
  Arr_2_Par_Ref[Int_Loc + 20][Int_Loc] = Arr_1_Par_Ref[Int_Loc];
  Int_Glob = 5;
}

function Func_1(Ch_1_Par_Val, Ch_2_Par_Val) {
  var Ch_1_Loc = Ch_1_Par_Val;
  var Ch_2_Loc = Ch_1_Loc;
  if (Ch_2_Loc !== Ch_2_Par_Val) {
    return Ident_1;
  } else {
    Ch_1_Glob = Ch_1_Loc;
    return Ident_2;
  }
}

function Func_2(Str_1_Par_Ref, Str_2_Par_Ref) {
  var Int_Loc = 2;
  var Ch_Loc = 0;
  while (Int_Loc <= 2) {
    if (Func_1(Str_1_Par_Ref.charCodeAt(Int_Loc), Str_2_Par_Ref.charCodeAt(Int_Loc + 1)) === Ident_1) {
      Ch_Loc = 65; // 'A'
      Int_Loc += 1;
    }
  }
  if (Ch_Loc >= 87 && Ch_Loc < 90) { // 'W'..'Z'
    Int_Loc = 7;
  }
  if (Ch_Loc === 82) { // 'R'
    return 1;
  } else {
    if (dhry_strcmp(Str_1_Par_Ref, Str_2_Par_Ref) > 0) {
      Int_Loc += 7;
      Int_Glob = Int_Loc;
      return 1;
    } else {
      return 0;
    }
  }
}

function Proc_3(Ptr_Ref_Box) {
  if (Ptr_Glob !== null) {
    Ptr_Ref_Box.v = Ptr_Glob.Ptr_Comp;
  }
  var int_box = { v: Ptr_Glob.Int_Comp };
  Proc_7(10, Int_Glob, int_box);
  Ptr_Glob.Int_Comp = int_box.v;
}

function Proc_1(Ptr_Val_Par) {
  var Next_Record = Ptr_Val_Par.Ptr_Comp;
  structassign(Ptr_Val_Par.Ptr_Comp, Ptr_Glob);
  Ptr_Val_Par.Int_Comp = 5;
  Next_Record.Int_Comp = Ptr_Val_Par.Int_Comp;
  Next_Record.Ptr_Comp = Ptr_Val_Par.Ptr_Comp;
  var ptr_box = { v: Next_Record.Ptr_Comp };
  Proc_3(ptr_box);
  Next_Record.Ptr_Comp = ptr_box.v;
  if (Next_Record.Discr === Ident_1) {
    Next_Record.Int_Comp = 6;
    var enum_box = { v: Next_Record.Enum_Comp };
    Proc_6(Ptr_Val_Par.Enum_Comp, enum_box);
    Next_Record.Enum_Comp = enum_box.v;
    Next_Record.Ptr_Comp = Ptr_Glob.Ptr_Comp;
    var int_box = { v: Next_Record.Int_Comp };
    Proc_7(Next_Record.Int_Comp, 10, int_box);
    Next_Record.Int_Comp = int_box.v;
  } else {
    structassign(Ptr_Val_Par, Ptr_Val_Par.Ptr_Comp);
  }
}

function Proc_2(Int_Ref_Box) {
  var Int_Loc = (Int_Ref_Box.v + 10) | 0;
  var Enum_Loc = 0;
  do {
    if (Ch_1_Glob === 65) { // 'A'
      Int_Loc = (Int_Loc - 1) | 0;
      Int_Ref_Box.v = (Int_Loc - Int_Glob) | 0;
      Enum_Loc = Ident_1;
    }
  } while (Enum_Loc !== Ident_1);
}

function Proc_4() {
  var Bool_Loc = (Ch_1_Glob === 65) ? 1 : 0;
  Bool_Glob = Bool_Loc | Bool_Glob;
  Ch_2_Glob = 66; // 'B'
}

function Proc_5() {
  Ch_1_Glob = 65; // 'A'
  Bool_Glob = 0;
}

// ============================================================================
// Exact 64-bit Unsigned FNV-1a using 16-bit limbs (100% pure ES5.1, zero BigInt)
// Prime = 0x00000100_000001B3 = (0x0000, 0x0100, 0x0000, 0x01B3)
// Offset = 0xCBF29CE4_84222325 = (0xCBF2, 0x9CE4, 0x8422, 0x2325)
// ============================================================================
function fnv1a_mul_prime(h) {
  // h = [h0, h1, h2, h3] little-endian 16-bit limbs
  // prime = 0x1B3 + (0x100 << 32) = 435 + (256 << 32)
  var a0 = h[0];
  var a1 = h[1];
  var a2 = h[2];
  var a3 = h[3];

  var t0 = a0 * 0x1b3;
  var c0 = t0 >>> 16;
  var r0 = t0 & 0xffff;

  var t1 = a1 * 0x1b3 + c0;
  var c1 = t1 >>> 16;
  var r1 = t1 & 0xffff;

  var t2 = a2 * 0x1b3 + a0 * 0x100 + c1;
  var c2 = t2 >>> 16;
  var r2 = t2 & 0xffff;

  var t3 = a3 * 0x1b3 + a1 * 0x100 + c2;
  var r3 = t3 & 0xffff;

  h[0] = r0;
  h[1] = r1;
  h[2] = r2;
  h[3] = r3;
}

function fnv1a_u64_u32(h, val32) {
  var v = val32 >>> 0;
  var i = 0;
  for (i = 0; i < 8; i++) {
    var b = (i < 4) ? ((v >>> (i * 8)) & 0xff) : 0;
    h[0] ^= b;
    fnv1a_mul_prime(h);
  }
}

function hash_str_u64(h, s) {
  var i = 0;
  for (i = 0; i < s.length; i++) {
    fnv1a_u64_u32(h, s.charCodeAt(i) & 0xff);
  }
  fnv1a_u64_u32(h, 0xff);
}

var g_dhry_str1 = "DHRYSTONE PROGRAM, 1'ST STRING";
var g_dhry_last_hi = 0;
var g_dhry_last_lo = 0;
var g_dhry_last_runs = 0;

function dhrystone_setup() {
  Arr_1_Glob = new Array(50);
  Arr_2_Glob = new Array(50);
  var i = 0;
  var j = 0;
  for (i = 0; i < 50; i++) {
    Arr_1_Glob[i] = 0;
    var row = new Array(50);
    for (j = 0; j < 50; j++) {
      row[j] = 0;
    }
    Arr_2_Glob[i] = row;
  }
  Int_Glob = 0;
  Bool_Glob = 0;
  Ch_1_Glob = 0;
  Ch_2_Glob = 0;
  Next_Ptr_Glob = make_record();
  Ptr_Glob = make_record();
  Ptr_Glob.Ptr_Comp = Next_Ptr_Glob;
  Ptr_Glob.Discr = Ident_1;
  Ptr_Glob.Enum_Comp = Ident_3;
  Ptr_Glob.Int_Comp = 40;
  Ptr_Glob.Str_Comp = "DHRYSTONE PROGRAM, SOME STRING";
  Arr_2_Glob[8][7] = 10;
  Begin_Time = 1000;
  End_Time = 2000;
  User_Time = End_Time - Begin_Time;
}

function dhrystone_loop(runs) {
  var Int_1_Loc = 0;
  var Int_2_Loc = 0;
  var Int_3_Loc = 0;
  var Ch_Index = 0;
  var Enum_Loc = 0;
  var Str_1_Loc = g_dhry_str1;
  var Str_2_Loc = "";
  var Run_Index = 0;
  var box_i3 = { v: 0 };
  var box_i1 = { v: 0 };
  var box_en = { v: 0 };

  for (Run_Index = 1; Run_Index <= runs; ++Run_Index) {
    Proc_5();
    Proc_4();
    Int_1_Loc = 2;
    Int_2_Loc = 3;
    Str_2_Loc = "DHRYSTONE PROGRAM, 2'ND STRING";
    Enum_Loc = Ident_2;
    Bool_Glob = Func_2(Str_1_Loc, Str_2_Loc) ? 0 : 1;
    while (Int_1_Loc < Int_2_Loc) {
      Int_3_Loc = (5 * Int_1_Loc - Int_2_Loc) | 0;
      box_i3.v = Int_3_Loc;
      Proc_7(Int_1_Loc, Int_2_Loc, box_i3);
      Int_3_Loc = box_i3.v;
      Int_1_Loc = (Int_1_Loc + 1) | 0;
    }
    Proc_8(Arr_1_Glob, Arr_2_Glob, Int_1_Loc, Int_3_Loc);
    Proc_1(Ptr_Glob);
    for (Ch_Index = 65; Ch_Index <= Ch_2_Glob; ++Ch_Index) {
      if (Enum_Loc === Func_1(Ch_Index, 67)) { // 'C'
        box_en.v = Enum_Loc;
        Proc_6(Ident_1, box_en);
        Enum_Loc = box_en.v;
        Str_2_Loc = "DHRYSTONE PROGRAM, 3'RD STRING";
        Int_2_Loc = Run_Index;
        Int_Glob = Run_Index;
      }
    }
    Int_2_Loc = (Int_2_Loc * Int_1_Loc) | 0;
    Int_1_Loc = (Int_2_Loc / Int_3_Loc) | 0;
    Int_2_Loc = (7 * (Int_2_Loc - Int_3_Loc) - Int_1_Loc) | 0;
    box_i1.v = Int_1_Loc;
    Proc_2(box_i1);
    Int_1_Loc = box_i1.v;
  }
  g_dhry_last_runs = runs;
  return Int_1_Loc;
}

function dhrystone_verify(runs, normalize_to_200) {
  var failed = 0;
  if (!(Int_Glob === 5)) failed++;
  if (!(Bool_Glob === 1)) failed++;
  if (!(Ch_1_Glob === 65)) failed++;
  if (!(Ch_2_Glob === 66)) failed++;
  if (!(Arr_1_Glob[8] === 7)) failed++;
  if (!(Arr_1_Glob[9] === 7)) failed++;
  if (!(Arr_1_Glob[38] === 8)) failed++;
  if (!(Arr_2_Glob[8][7] === runs + 10)) failed++;
  if (!(Arr_2_Glob[8][8] === 8)) failed++;
  if (!(Arr_2_Glob[8][9] === 8)) failed++;
  if (!(Arr_2_Glob[28][8] === 7)) failed++;
  if (!(Ptr_Glob.Ptr_Comp === Next_Ptr_Glob)) failed++;
  if (!(Next_Ptr_Glob.Ptr_Comp === Next_Ptr_Glob)) failed++;
  if (!(Ptr_Glob.Discr === Ident_1)) failed++;
  if (!(Ptr_Glob.Enum_Comp === Ident_3)) failed++;
  if (!(Ptr_Glob.Int_Comp === 17)) failed++;
  if (!(dhry_strcmp(Ptr_Glob.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") === 0)) failed++;
  if (!(Next_Ptr_Glob.Discr === Ident_1)) failed++;
  if (!(Next_Ptr_Glob.Enum_Comp === Ident_2)) failed++;
  if (!(Next_Ptr_Glob.Int_Comp === 18)) failed++;
  if (!(dhry_strcmp(Next_Ptr_Glob.Str_Comp, "DHRYSTONE PROGRAM, SOME STRING") === 0)) failed++;
  if (!(User_Time === End_Time - Begin_Time && User_Time > 0)) failed++;
  if (failed !== 0) {
    g_dhry_last_hi = 0;
    g_dhry_last_lo = 0;
    return "0000000000000000";
  }

  var a2_87 = normalize_to_200 ? (Arr_2_Glob[8][7] - runs + 200) : Arr_2_Glob[8][7];
  var h = [0x2325, 0x8422, 0x9ce4, 0xcbf2];
  fnv1a_u64_u32(h, Int_Glob);
  fnv1a_u64_u32(h, Bool_Glob);
  fnv1a_u64_u32(h, Ch_1_Glob);
  fnv1a_u64_u32(h, Ch_2_Glob);
  fnv1a_u64_u32(h, Arr_1_Glob[8]);
  fnv1a_u64_u32(h, Arr_1_Glob[9]);
  fnv1a_u64_u32(h, Arr_1_Glob[38]);
  fnv1a_u64_u32(h, a2_87);
  fnv1a_u64_u32(h, Arr_2_Glob[8][8]);
  fnv1a_u64_u32(h, Arr_2_Glob[8][9]);
  fnv1a_u64_u32(h, Arr_2_Glob[28][8]);
  fnv1a_u64_u32(h, Ptr_Glob.Discr);
  fnv1a_u64_u32(h, Ptr_Glob.Enum_Comp);
  fnv1a_u64_u32(h, Ptr_Glob.Int_Comp);
  hash_str_u64(h, Ptr_Glob.Str_Comp);
  fnv1a_u64_u32(h, Next_Ptr_Glob.Discr);
  fnv1a_u64_u32(h, Next_Ptr_Glob.Enum_Comp);
  fnv1a_u64_u32(h, Next_Ptr_Glob.Int_Comp);
  hash_str_u64(h, Next_Ptr_Glob.Str_Comp);

  g_dhry_last_hi = (((h[3] << 16) | h[2]) >>> 0);
  g_dhry_last_lo = (((h[1] << 16) | h[0]) >>> 0);
  return hex8_d(g_dhry_last_hi) + hex8_d(g_dhry_last_lo);
}

function hex8_d(v) {
  var h = (v >>> 0).toString(16).toUpperCase();
  while (h.length < 8) {
    h = "0" + h;
  }
  return h;
}

function dhrystone_sig_hi() {
  return g_dhry_last_hi;
}

function dhrystone_sig_lo() {
  return g_dhry_last_lo;
}

function dhrystone_run(runs) {
  dhrystone_setup();
  dhrystone_loop(runs);
  return dhrystone_verify(runs, runs !== 200);
}

if (typeof process !== "undefined" && typeof console !== "undefined") {
  var sig200 = dhrystone_run(200);
  var sig20 = dhrystone_run(20);
  console.log("DHRYSTONE_JS_N200_SIG=0x" + sig200 + " PASS=" + (sig200 === "6B705F33111484FF"));
  console.log("DHRYSTONE_JS_N20_NORM_SIG=0x" + sig20 + " PASS=" + (sig20 === "6B705F33111484FF"));
  if (sig200 !== "6B705F33111484FF" || sig20 !== "6B705F33111484FF") {
    process.exit(1);
  }
}
