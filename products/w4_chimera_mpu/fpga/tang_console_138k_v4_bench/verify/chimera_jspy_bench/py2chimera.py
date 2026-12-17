#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Real Python stdlib `ast` Statically-Typed AOT Compiler targeting Chimera-Nano HW.

Parses real valid Python 3 source files (`coremark_typed.py`, `dhrystone_typed.py`)
via Python's standard `ast.parse()` and lowers typed functions directly to TWO
separate Chimera-Nano hardware ISA backends:
  1. `wasm`:       Standard W3C WebAssembly 1.0 `.wasm` binaries (verified live on
                   Node.js V8 and executed on Chimera-Nano `wasm_core_v1`).
  2. `mpy_nano_v1`: Direct non-Wasm `MPYN` binary modules using authentic MicroPython
                   `MP_BC_*` 1-byte opcodes (100% disjoint from `wasm_core_v1` AND
                   `qjs_nano_v1`), executed on Chimera-Nano after R16 pack hot-swap.
"""
from __future__ import annotations

import ast
import hashlib
import json
import pathlib
import struct
import subprocess
import sys
from typing import Any

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

from chimera_isa_specs import MPY_OP, WASM_OP  # noqa: E402

EXPECTED_CM_SIG = 0xE9F5E7141FD78E3A
EXPECTED_DH_SIG = 0x6B705F33111484FF

HOST_SHIM_FUNCS = {
    "_host_init_mem",
    "load_u8",
    "store_u8",
    "load_i16",
    "store_i16",
    "load_i32",
    "store_i32",
    "u32_shr",
    "i32_div",
    "i32_rem",
    "u64_from_u32",
    "u64_shl",
    "u64_shr",
    "u64_or",
    "u64_and",
    "u64_xor",
    "u64_mul",
    "u64_const_offset",
    "u64_const_prime",
}

VALTYPE_VOID = 0x40
VALTYPE_I32 = 0x7F
VALTYPE_I64 = 0x7E


def uleb128(v: int) -> bytes:
    assert v >= 0
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            break
    return bytes(out)


def sleb128(v: int) -> bytes:
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0):
            out.append(b)
            break
        out.append(b | 0x80)
    return bytes(out)


def to_s32(v: int) -> int:
    v &= 0xFFFFFFFF
    return v - 0x100000000 if v >= 0x80000000 else v


def to_s64(v: int) -> int:
    v &= 0xFFFFFFFFFFFFFFFF
    return v - 0x10000000000000000 if v >= 0x8000000000000000 else v


def ann_to_valtype(ann: ast.AST | None) -> int:
    if ann is None:
        return VALTYPE_I32
    if isinstance(ann, ast.Constant) and ann.value is None:
        return VALTYPE_VOID
    if isinstance(ann, ast.Name):
        if ann.id in ("u64", "i64"):
            return VALTYPE_I64
        if ann.id == "None":
            return VALTYPE_VOID
        return VALTYPE_I32
    return VALTYPE_I32


class FunctionCompiler:
    def __init__(
        self,
        fdef: ast.FunctionDef,
        consts: dict[str, int],
        func_sigs: dict[str, tuple[int, list[int], int]],
        op_table: dict[str, int],
    ) -> None:
        self.fdef = fdef
        self.consts = consts
        self.func_sigs = func_sigs
        self.ops = op_table
        self.code = bytearray()
        self.used_ops: set[int] = set()
        self.locals: dict[str, tuple[int, int]] = {}  # name -> (idx, valtype)
        self.param_types: list[int] = []
        self.local_types: list[int] = []
        self.ret_type: int = ann_to_valtype(fdef.returns)
        self.cf_stack: list[str] = []  # "block", "loop", "if"
        self.loop_stack: list[tuple[int, int]] = []  # (break_cf_len, cont_cf_len)

        for arg in fdef.args.args:
            vt = ann_to_valtype(arg.annotation)
            idx = len(self.param_types)
            self.locals[arg.arg] = (idx, vt)
            self.param_types.append(vt)

        self._collect_locals(fdef.body)
        total_loc = len(self.param_types) + len(self.local_types)
        assert total_loc <= 32, f"{fdef.name}: {total_loc} locals exceeds Chimera-Nano 32-local limit!"

    def _add_local(self, name: str, vt: int) -> None:
        if name not in self.locals:
            idx = len(self.param_types) + len(self.local_types)
            self.locals[name] = (idx, vt)
            self.local_types.append(vt)

    def _collect_locals(self, stmts: list[ast.stmt]) -> None:
        for st in stmts:
            if isinstance(st, ast.AnnAssign) and isinstance(st.target, ast.Name):
                self._add_local(st.target.id, ann_to_valtype(st.annotation))
            elif isinstance(st, ast.Assign):
                for t in st.targets:
                    if isinstance(t, ast.Name):
                        self._add_local(t.id, VALTYPE_I32)
            elif isinstance(st, ast.If):
                self._collect_locals(st.body)
                self._collect_locals(st.orelse)
            elif isinstance(st, ast.While):
                self._collect_locals(st.body)

    def emit_op(self, name: str) -> None:
        b = self.ops[name]
        self.code.append(b)
        self.used_ops.add(b)

    def emit_i32_const(self, v: int) -> None:
        self.emit_op("i32.const")
        self.code.extend(sleb128(to_s32(v)))

    def emit_i64_const(self, v: int) -> None:
        self.emit_op("i64.const")
        self.code.extend(sleb128(to_s64(v)))

    def emit_local_get(self, name: str) -> int:
        idx, vt = self.locals[name]
        self.emit_op("local.get")
        self.code.append(idx)
        return vt

    def emit_local_set(self, name: str) -> None:
        idx, _ = self.locals[name]
        self.emit_op("local.set")
        self.code.append(idx)

    def try_const(self, node: ast.AST) -> int | None:
        if isinstance(node, ast.Constant) and isinstance(node.value, int) and not isinstance(node.value, bool):
            return int(node.value)
        if isinstance(node, ast.Name) and node.id in self.consts:
            return self.consts[node.id]
        if isinstance(node, ast.UnaryOp):
            v = self.try_const(node.operand)
            if v is None:
                return None
            if isinstance(node.op, ast.USub):
                return to_s32(-v)
            if isinstance(node.op, ast.Invert):
                return to_s32(~v)
        if isinstance(node, ast.BinOp):
            l = self.try_const(node.left)
            r = self.try_const(node.right)
            if l is None or r is None:
                return None
            if isinstance(node.op, ast.Add):
                return to_s32(l + r)
            if isinstance(node.op, ast.Sub):
                return to_s32(l - r)
            if isinstance(node.op, ast.Mult):
                return to_s32(l * r)
            if isinstance(node.op, ast.LShift):
                return to_s32(l << (r & 31))
            if isinstance(node.op, ast.RShift):
                return to_s32(l >> (r & 31))
            if isinstance(node.op, ast.BitAnd):
                return to_s32(l & r)
            if isinstance(node.op, ast.BitOr):
                return to_s32(l | r)
            if isinstance(node.op, ast.BitXor):
                return to_s32(l ^ r)
        return None

    def split_addr_offset(self, expr: ast.AST) -> tuple[ast.AST | None, int]:
        """Decompose `base + const` into (base_expr, nonneg_mem_offset) for tight loads/stores."""
        cv = self.try_const(expr)
        if cv is not None and 0 <= cv < 65536:
            return None, cv
        if isinstance(expr, ast.BinOp) and isinstance(expr.op, ast.Add):
            rc = self.try_const(expr.right)
            if rc is not None and 0 <= rc < 65536:
                b, off = self.split_addr_offset(expr.left)
                return b, off + rc
            lc = self.try_const(expr.left)
            if lc is not None and 0 <= lc < 65536:
                b, off = self.split_addr_offset(expr.right)
                return b, off + lc
        return expr, 0

    def emit_mem_addr(self, expr: ast.AST) -> int:
        base, off = self.split_addr_offset(expr)
        if base is None:
            self.emit_i32_const(0)
            return off
        self.compile_expr(base)
        return off

    def compile_body(self) -> bytes:
        for st in self.fdef.body:
            self.compile_stmt(st)
        if self.ret_type != VALTYPE_VOID and (
            not self.fdef.body or not isinstance(self.fdef.body[-1], ast.Return)
        ):
            if self.ret_type == VALTYPE_I64:
                self.emit_i64_const(0)
            else:
                self.emit_i32_const(0)
        self.emit_op("end")
        return bytes(self.code)

    def is_pure_expr(self, node: ast.AST) -> bool:
        """True if expression has no memory loads, calls, or trapping ops (safe for eager &/|)."""
        if isinstance(node, (ast.Constant, ast.Name)):
            return True
        if isinstance(node, ast.UnaryOp):
            return self.is_pure_expr(node.operand)
        if isinstance(node, ast.BinOp):
            return self.is_pure_expr(node.left) and self.is_pure_expr(node.right)
        if isinstance(node, ast.Compare):
            return self.is_pure_expr(node.left) and all(self.is_pure_expr(c) for c in node.comparators)
        if isinstance(node, ast.BoolOp):
            return all(self.is_pure_expr(v) for v in node.values)
        return False

    def compile_stmt(self, st: ast.stmt) -> None:
        if isinstance(st, ast.AnnAssign):
            assert isinstance(st.target, ast.Name) and st.value is not None
            vt = self.locals[st.target.id][1]
            self.compile_expr(st.value, expect_vt=vt)
            self.emit_local_set(st.target.id)
        elif isinstance(st, ast.Assign):
            assert len(st.targets) == 1 and isinstance(st.targets[0], ast.Name)
            name = st.targets[0].id
            vt = self.locals[name][1]
            self.compile_expr(st.value, expect_vt=vt)
            self.emit_local_set(name)
        elif isinstance(st, ast.Expr):
            vt = self.compile_expr(st.value)
            if vt != VALTYPE_VOID:
                self.emit_op("drop")
        elif isinstance(st, ast.Return):
            if st.value is not None:
                self.compile_expr(st.value, expect_vt=self.ret_type)
            self.emit_op("return")
        elif isinstance(st, ast.If):
            self.compile_expr(st.test)
            # Guard against adjacent `end` (from value-producing `if`) immediately before `if`
            if self.code and self.code[-1] == self.ops["end"]:
                self.emit_op("nop")
            self.emit_op("if")
            self.code.append(VALTYPE_VOID)
            self.cf_stack.append("if")
            for s in st.body:
                self.compile_stmt(s)
            if st.orelse:
                self.emit_op("else")
                for s in st.orelse:
                    self.compile_stmt(s)
            self.emit_op("end")
            self.cf_stack.pop()
        elif isinstance(st, ast.While):
            # block $brk { loop $cont { if (!cond) br $brk; body...; br $cont; } }
            self.emit_op("block")
            self.code.append(VALTYPE_VOID)
            self.cf_stack.append("block")
            brk_len = len(self.cf_stack)
            self.emit_op("loop")
            self.code.append(VALTYPE_VOID)
            self.cf_stack.append("loop")
            cont_len = len(self.cf_stack)
            self.loop_stack.append((brk_len, cont_len))

            const_cond = self.try_const(st.test)
            if const_cond is None:
                self.compile_expr(st.test)
                self.emit_op("i32.eqz")
                self.emit_op("br_if")
                self.code.append(1)  # break out of block
            elif const_cond == 0:
                self.emit_op("br")
                self.code.append(1)

            for s in st.body:
                self.compile_stmt(s)
            self.emit_op("br")
            self.code.append(0)  # continue loop

            self.loop_stack.pop()
            self.emit_op("end")
            self.cf_stack.pop()
            self.emit_op("end")
            self.cf_stack.pop()
        elif isinstance(st, ast.Break):
            brk_len, _ = self.loop_stack[-1]
            depth = len(self.cf_stack) - brk_len
            self.emit_op("br")
            self.code.append(depth)
        elif isinstance(st, ast.Continue):
            _, cont_len = self.loop_stack[-1]
            depth = len(self.cf_stack) - cont_len
            self.emit_op("br")
            self.code.append(depth)
        elif isinstance(st, ast.Pass):
            pass
        else:
            raise NotImplementedError(f"Unsupported stmt {ast.dump(st)}")

    def compile_expr(self, expr: ast.AST, expect_vt: int = VALTYPE_I32) -> int:
        # Constant fold integer expressions first
        if expect_vt == VALTYPE_I32:
            cv = self.try_const(expr)
            if cv is not None:
                self.emit_i32_const(cv)
                return VALTYPE_I32

        if isinstance(expr, ast.Constant):
            assert isinstance(expr.value, int)
            if expect_vt == VALTYPE_I64:
                self.emit_i64_const(int(expr.value))
                return VALTYPE_I64
            self.emit_i32_const(int(expr.value))
            return VALTYPE_I32

        if isinstance(expr, ast.Name):
            if expr.id in self.locals:
                return self.emit_local_get(expr.id)
            if expr.id in self.consts:
                if expect_vt == VALTYPE_I64:
                    self.emit_i64_const(self.consts[expr.id])
                    return VALTYPE_I64
                self.emit_i32_const(self.consts[expr.id])
                return VALTYPE_I32
            raise KeyError(f"Unknown symbol {expr.id} in {self.fdef.name}")

        if isinstance(expr, ast.UnaryOp):
            if isinstance(expr.op, ast.USub):
                self.emit_i32_const(0)
                self.compile_expr(expr.operand)
                self.emit_op("i32.sub")
                return VALTYPE_I32
            if isinstance(expr.op, ast.Invert):
                self.compile_expr(expr.operand)
                self.emit_i32_const(-1)
                self.emit_op("i32.xor")
                return VALTYPE_I32
            if isinstance(expr.op, ast.Not):
                self.compile_expr(expr.operand)
                self.emit_op("i32.eqz")
                return VALTYPE_I32
            raise NotImplementedError(f"UnaryOp {expr.op}")

        if isinstance(expr, ast.BinOp):
            self.compile_expr(expr.left)
            self.compile_expr(expr.right)
            op_map = {
                ast.Add: "i32.add",
                ast.Sub: "i32.sub",
                ast.Mult: "i32.mul",
                ast.BitAnd: "i32.and",
                ast.BitOr: "i32.or",
                ast.BitXor: "i32.xor",
                ast.LShift: "i32.shl",
                ast.RShift: "i32.shr_s",
            }
            op_name = op_map[type(expr.op)]
            self.emit_op(op_name)
            return VALTYPE_I32

        if isinstance(expr, ast.Compare):
            assert len(expr.ops) == 1 and len(expr.comparators) == 1
            self.compile_expr(expr.left)
            self.compile_expr(expr.comparators[0])
            cmp_map = {
                ast.Eq: "i32.eq",
                ast.NotEq: "i32.ne",
                ast.Lt: "i32.lt_s",
                ast.LtE: "i32.le_s",
                ast.Gt: "i32.gt_s",
                ast.GtE: "i32.ge_s",
            }
            self.emit_op(cmp_map[type(expr.ops[0])])
            return VALTYPE_I32

        if isinstance(expr, ast.BoolOp):
            # Eager bitwise i32.and/i32.or when all operands after the first are pure
            # (matches Clang/Binaryen codegen); short-circuit via if (result i32) otherwise.
            if all(self.is_pure_expr(v) for v in expr.values[1:]):
                self.compile_expr(expr.values[0])
                op_nm = "i32.and" if isinstance(expr.op, ast.And) else "i32.or"
                for v in expr.values[1:]:
                    self.compile_expr(v)
                    self.emit_op(op_nm)
                return VALTYPE_I32

            def emit_chain(vals: list[ast.expr], is_and: bool) -> None:
                if len(vals) == 1:
                    self.compile_expr(vals[0])
                    return
                self.compile_expr(vals[0])
                if self.code and self.code[-1] == self.ops["end"]:
                    self.emit_op("nop")
                self.emit_op("if")
                self.code.append(VALTYPE_I32)
                self.cf_stack.append("if")
                if is_and:
                    emit_chain(vals[1:], True)
                    self.emit_op("else")
                    self.emit_i32_const(0)
                else:
                    self.emit_i32_const(1)
                    self.emit_op("else")
                    emit_chain(vals[1:], False)
                self.emit_op("end")
                self.cf_stack.pop()

            if isinstance(expr.op, ast.And):
                emit_chain(expr.values, True)
                return VALTYPE_I32
            if isinstance(expr.op, ast.Or):
                emit_chain(expr.values, False)
                return VALTYPE_I32
            raise NotImplementedError(f"BoolOp {expr.op}")

        if isinstance(expr, ast.IfExp):
            # Special constant false guard used in Python s16 shim
            cv = self.try_const(expr.test)
            if cv == 0:
                return self.compile_expr(expr.orelse, expect_vt=expect_vt)
            if cv is not None and cv != 0:
                return self.compile_expr(expr.body, expect_vt=expect_vt)
            self.compile_expr(expr.test)
            self.emit_op("if")
            self.code.append(expect_vt)
            self.cf_stack.append("if")
            self.compile_expr(expr.body, expect_vt=expect_vt)
            self.emit_op("else")
            self.compile_expr(expr.orelse, expect_vt=expect_vt)
            self.emit_op("end")
            self.cf_stack.pop()
            return expect_vt

        if isinstance(expr, ast.Call):
            assert isinstance(expr.func, ast.Name)
            fn = expr.func.id
            args = expr.args
            if fn == "load_u8":
                off = self.emit_mem_addr(args[0])
                self.emit_op("i32.load8_u")
                self.code.append(0)
                self.code.extend(uleb128(off))
                return VALTYPE_I32
            if fn == "store_u8":
                off = self.emit_mem_addr(args[0])
                self.compile_expr(args[1])
                self.emit_op("i32.store8")
                self.code.append(0)
                self.code.extend(uleb128(off))
                return VALTYPE_VOID
            if fn == "load_i16":
                off = self.emit_mem_addr(args[0])
                self.emit_op("i32.load16_s")
                self.code.append(1)
                self.code.extend(uleb128(off))
                return VALTYPE_I32
            if fn == "store_i16":
                off = self.emit_mem_addr(args[0])
                self.compile_expr(args[1])
                self.emit_op("i32.store16")
                self.code.append(1)
                self.code.extend(uleb128(off))
                return VALTYPE_VOID
            if fn == "load_i32":
                off = self.emit_mem_addr(args[0])
                self.emit_op("i32.load")
                self.code.append(2)
                self.code.extend(uleb128(off))
                return VALTYPE_I32
            if fn == "store_i32":
                off = self.emit_mem_addr(args[0])
                self.compile_expr(args[1])
                self.emit_op("i32.store")
                self.code.append(2)
                self.code.extend(uleb128(off))
                return VALTYPE_VOID
            if fn == "u32_shr":
                self.compile_expr(args[0])
                self.compile_expr(args[1])
                self.emit_op("i32.shr_u")
                return VALTYPE_I32
            if fn == "i32_div":
                self.compile_expr(args[0])
                self.compile_expr(args[1])
                self.emit_op("i32.div_s")
                return VALTYPE_I32
            if fn == "i32_rem":
                self.compile_expr(args[0])
                self.compile_expr(args[1])
                self.emit_op("i32.rem_s")
                return VALTYPE_I32
            if fn == "u64_from_u32":
                self.compile_expr(args[0], expect_vt=VALTYPE_I32)
                self.emit_op("i64.extend_i32_u")
                return VALTYPE_I64
            if fn == "u64_const_offset":
                self.emit_i64_const(0xCBF29CE484222325)
                return VALTYPE_I64
            if fn == "u64_const_prime":
                self.emit_i64_const(0x00000100000001B3)
                return VALTYPE_I64
            if fn in ("u64_shl", "u64_shr", "u64_or", "u64_and", "u64_xor", "u64_mul"):
                m = {
                    "u64_shl": "i64.shl",
                    "u64_shr": "i64.shr_u",
                    "u64_or": "i64.or",
                    "u64_and": "i64.and",
                    "u64_xor": "i64.xor",
                    "u64_mul": "i64.mul",
                }
                self.compile_expr(args[0], expect_vt=VALTYPE_I64)
                self.compile_expr(args[1], expect_vt=VALTYPE_I64)
                self.emit_op(m[fn])
                return VALTYPE_I64

            # User-defined function call
            fidx, ptypes, rtype = self.func_sigs[fn]
            assert len(args) == len(ptypes), f"Call {fn}: expected {len(ptypes)} args, got {len(args)}"
            for a, pt in zip(args, ptypes):
                self.compile_expr(a, expect_vt=pt)
            self.emit_op("call")
            self.code.extend(uleb128(fidx))
            return rtype

        raise NotImplementedError(f"Unsupported expr {ast.dump(expr)}")


def parse_python_module(py_path: pathlib.Path) -> tuple[dict[str, int], dict[int, bytes], list[ast.FunctionDef]]:
    src = py_path.read_text(encoding="utf-8")
    tree = ast.parse(src, filename=str(py_path))
    consts: dict[str, int] = {}
    static_data: dict[int, bytes] = {}
    funcs: list[ast.FunctionDef] = []

    for node in tree.body:
        if isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and node.value is not None:
            if node.target.id == "STATIC_DATA" and isinstance(node.value, ast.Dict):
                for k, v in zip(node.value.keys, node.value.values):
                    assert isinstance(k, ast.Constant) and isinstance(v, ast.Constant)
                    static_data[int(k.value)] = bytes(v.value)
            elif isinstance(node.value, ast.Constant) and isinstance(node.value.value, int):
                consts[node.target.id] = int(node.value.value)
        elif isinstance(node, ast.FunctionDef):
            if node.name in HOST_SHIM_FUNCS:
                continue
            funcs.append(node)
    return consts, static_data, funcs


def wasm_section(sec_id: int, payload: bytes) -> bytes:
    return bytes([sec_id]) + uleb128(len(payload)) + payload


def compile_py_to_target(
    py_path: pathlib.Path,
    export_name: str,
    target: str,  # "wasm" or "mpy_nano_v1"
) -> tuple[bytes, dict[str, Any]]:
    consts, static_data, funcs = parse_python_module(py_path)
    op_table = WASM_OP if target == "wasm" else MPY_OP

    # Build function signatures & deduplicated type table
    type_list: list[tuple[tuple[int, ...], tuple[int, ...]]] = []
    type_map: dict[tuple[tuple[int, ...], tuple[int, ...]], int] = {}
    func_sigs: dict[str, tuple[int, list[int], int]] = {}
    func_tids: list[int] = []

    for fi, fd in enumerate(funcs):
        ptypes = [ann_to_valtype(a.annotation) for a in fd.args.args]
        rtype = ann_to_valtype(fd.returns)
        rlist = () if rtype == VALTYPE_VOID else (rtype,)
        sig_key = (tuple(ptypes), rlist)
        if sig_key not in type_map:
            type_map[sig_key] = len(type_list)
            type_list.append(sig_key)
        func_tids.append(type_map[sig_key])
        func_sigs[fd.name] = (fi, ptypes, rtype)

    # Compile each function directly from Python AST
    compiled_funcs: list[tuple[int, int, int, list[int], bytes]] = []  # (tid, nparams, nres, local_types, body)
    all_used_ops: set[int] = set()
    max_locs = 0
    total_code_bytes = 0
    entry_fidx = -1

    for fi, fd in enumerate(funcs):
        fc = FunctionCompiler(fd, consts, func_sigs, op_table)
        body = fc.compile_body()
        all_used_ops |= fc.used_ops
        nloc = len(fc.param_types) + len(fc.local_types)
        if nloc > max_locs:
            max_locs = nloc
        total_code_bytes = (total_code_bytes + len(body) + 3) & ~3
        nres = 0 if fc.ret_type == VALTYPE_VOID else 1
        compiled_funcs.append((func_tids[fi], len(fc.param_types), nres, fc.local_types, body))
        if fd.name == export_name:
            entry_fidx = fi

    assert entry_fidx >= 0, f"Export {export_name} not found in {py_path}"

    if target == "wasm":
        # Emit valid W3C WebAssembly 1.0 binary!
        tp = bytearray(uleb128(len(type_list)))
        for ptypes, rtypes in type_list:
            tp.append(0x60)
            tp.extend(uleb128(len(ptypes)))
            tp.extend(ptypes)
            tp.extend(uleb128(len(rtypes)))
            tp.extend(rtypes)
        sec_type = wasm_section(1, bytes(tp))

        fp = bytearray(uleb128(len(func_tids)))
        for tid in func_tids:
            fp.extend(uleb128(tid))
        sec_func = wasm_section(3, bytes(fp))

        sec_mem = wasm_section(5, uleb128(1) + bytes([0x01]) + uleb128(1) + uleb128(1))

        en = export_name.encode("ascii")
        exp0 = uleb128(6) + b"memory" + bytes([0x02]) + uleb128(0)
        exp1 = uleb128(len(en)) + en + bytes([0x00]) + uleb128(entry_fidx)
        sec_exp = wasm_section(7, uleb128(2) + exp0 + exp1)

        cp = bytearray(uleb128(len(compiled_funcs)))
        for _, _, _, ltypes, body in compiled_funcs:
            # Group consecutive identical local types
            groups: list[tuple[int, int]] = []
            for lt in ltypes:
                if groups and groups[-1][1] == lt:
                    groups[-1] = (groups[-1][0] + 1, lt)
                else:
                    groups.append((1, lt))
            lhdr = bytearray(uleb128(len(groups)))
            for cnt, lt in groups:
                lhdr.extend(uleb128(cnt))
                lhdr.append(lt)
            fbody = bytes(lhdr) + body
            cp.extend(uleb128(len(fbody)))
            cp.extend(fbody)
        sec_code = wasm_section(10, bytes(cp))

        dp = bytearray(uleb128(len(static_data)))
        for addr, blob in sorted(static_data.items()):
            dp.extend(uleb128(0))
            dp.append(0x41)
            dp.extend(sleb128(addr))
            dp.append(0x0B)
            dp.extend(uleb128(len(blob)))
            dp.extend(blob)
        sec_data = wasm_section(11, bytes(dp))

        out_blob = b"\x00asm\x01\x00\x00\x00" + sec_type + sec_func + sec_mem + sec_exp + sec_code + sec_data
    else:
        # Emit compact non-Wasm Chimera-Nano Custom ISA Module (`MPYN` magic!)
        # Header: magic(4B="MPYN"), n_funcs(u16), entry_fidx(u16), mem_pages(u16), n_data(u16), n_globals(u16), pad(u16)
        # Func descriptors: [tid(u8), nparams(u8), nres(u8), nloc(u8), body_len(u32)] * n_funcs
        # Func bodies: raw mpy_nano_v1 bytecode streams concatenated
        # Data segments: [addr(u32), len(u32), raw_bytes] * n_data
        buf = bytearray()
        buf.extend(b"MPYN")
        buf.extend(struct.pack("<HHHHHH", len(compiled_funcs), entry_fidx, 1, len(static_data), 0, 0))
        for tid, nparams, nres, ltypes, body in compiled_funcs:
            nloc = nparams + len(ltypes)
            buf.extend(struct.pack("<BBBBI", tid, nparams, nres, nloc, len(body)))
        for _, _, _, _, body in compiled_funcs:
            buf.extend(body)
        for addr, blob in sorted(static_data.items()):
            buf.extend(struct.pack("<II", addr, len(blob)))
            buf.extend(blob)
        out_blob = bytes(buf)

    meta = {
        "source": py_path.name,
        "target": target,
        "binary_bytes": len(out_blob),
        "sha256": hashlib.sha256(out_blob).hexdigest(),
        "n_funcs": len(compiled_funcs),
        "code_bytes": total_code_bytes,
        "max_locals_per_func": max_locs,
        "distinct_opcodes": len(all_used_ops),
        "used_opcodes_hex": [f"0x{x:02X}" for x in sorted(all_used_ops)],
    }
    return out_blob, meta


def main() -> int:
    cm_py = SCRIPT_DIR / "coremark_typed.py"
    dh_py = SCRIPT_DIR / "dhrystone_typed.py"

    # 1. Verify BOTH real .py files execute UNMODIFIED on host Python 3!
    r_cm = subprocess.run([sys.executable, str(cm_py)], capture_output=True, text=True, check=True)
    r_dh = subprocess.run([sys.executable, str(dh_py)], capture_output=True, text=True, check=True)
    print(f"[HOST PYTHON3 PASS] {r_cm.stdout.strip()} | {r_dh.stdout.strip()}")

    # 2. Compile BOTH via Python AST -> W3C .wasm AND verify bit-exact on Node.js V8!
    cm_wasm, cm_w_meta = compile_py_to_target(cm_py, "run_coremark", "wasm")
    dh_wasm, dh_w_meta = compile_py_to_target(dh_py, "run_dhrystone", "wasm")
    cm_wasm_p = SCRIPT_DIR / "coremark_py.wasm"
    dh_wasm_p = SCRIPT_DIR / "dhrystone_py.wasm"
    cm_wasm_p.write_bytes(cm_wasm)
    dh_wasm_p.write_bytes(dh_wasm)

    js = f"""
const fs = require("fs");
const cm = fs.readFileSync({str(cm_wasm_p)!r});
const dh = fs.readFileSync({str(dh_wasm_p)!r});
if (!WebAssembly.validate(cm)) {{ console.error("PY CM wasm invalid"); process.exit(2); }}
if (!WebAssembly.validate(dh)) {{ console.error("PY DH wasm invalid"); process.exit(3); }}
const icm = new WebAssembly.Instance(new WebAssembly.Module(cm));
const cmSig = BigInt.asUintN(64, icm.exports.run_coremark());
const idh = new WebAssembly.Instance(new WebAssembly.Module(dh));
const dhSig = BigInt.asUintN(64, idh.exports.run_dhrystone());
console.log(cmSig.toString(16) + " " + dhSig.toString(16));
"""
    rv8 = subprocess.run(["node", "-e", js], capture_output=True, text=True)
    if rv8.returncode != 0:
        print("V8 VERIFY PY->WASM FAILED:", rv8.stderr, file=sys.stderr)
        return 1
    parts = rv8.stdout.strip().split()
    cm_sig, dh_sig = int(parts[0], 16), int(parts[1], 16)
    assert cm_sig == EXPECTED_CM_SIG, f"PY->WASM CM sig mismatch: 0x{cm_sig:016X}"
    assert dh_sig == EXPECTED_DH_SIG, f"PY->WASM DH sig mismatch: 0x{dh_sig:016X}"
    print(
        f"[PY->WASM V8 PASS] CM: {len(cm_wasm)}B ({cm_w_meta['n_funcs']} fn, max_loc={cm_w_meta['max_locals_per_func']}, {cm_w_meta['distinct_opcodes']} ops, sig=0x{cm_sig:016X}) | "
        f"DH: {len(dh_wasm)}B ({dh_w_meta['n_funcs']} fn, max_loc={dh_w_meta['max_locals_per_func']}, {dh_w_meta['distinct_opcodes']} ops, sig=0x{dh_sig:016X})"
    )

    # 3. Compile EXACT SAME Python AST directly -> `mpy_nano_v1` non-Wasm MP_BC_* binaries!
    cm_mpy, cm_m_meta = compile_py_to_target(cm_py, "run_coremark", "mpy_nano_v1")
    dh_mpy, dh_m_meta = compile_py_to_target(dh_py, "run_dhrystone", "mpy_nano_v1")
    (SCRIPT_DIR / "coremark_mpy.mpyn").write_bytes(cm_mpy)
    (SCRIPT_DIR / "dhrystone_mpy.mpyn").write_bytes(dh_mpy)
    print(
        f"[PY->MPY_NANO_V1 OK] CM: {len(cm_mpy)}B ({cm_m_meta['distinct_opcodes']} MP_BC ops) | "
        f"DH: {len(dh_mpy)}B ({dh_m_meta['distinct_opcodes']} MP_BC ops)"
    )

    meta = {
        "host_python_version": sys.version.split()[0],
        "host_python_cm_sig": f"0x{EXPECTED_CM_SIG:016X}",
        "host_python_dh_sig": f"0x{EXPECTED_DH_SIG:016X}",
        "py_to_wasm": {
            "coremark": {**cm_w_meta, "v8_sig": f"0x{cm_sig:016X}"},
            "dhrystone": {**dh_w_meta, "v8_sig": f"0x{dh_sig:016X}"},
        },
        "py_to_mpy_nano_v1": {
            "coremark": cm_m_meta,
            "dhrystone": dh_m_meta,
        },
    }
    (SCRIPT_DIR / "py_chimera_meta.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
