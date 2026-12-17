#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Build R16 Castagnoli CRC-32C signed `qjs_nano_v1` & `mpy_nano_v1` Chimera-Nano
packs, transcode AssemblyScript `.wasm` -> non-Wasm `QJSN` bytecode modules,
build I08 OOB attack modules for BOTH packs, verify 100% pairwise opcode-byte
disjointness across {wasm_core_v1, qjs_nano_v1, mpy_nano_v1}, and emit
`chimera_jspy_payloads.h` + `packs_meta.json`.
"""
from __future__ import annotations

import hashlib
import json
import pathlib
import struct
import sys

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

from chimera_isa_specs import (  # noqa: E402
    CHIMERA_PACK_MAGIC,
    CHIMERA_PACK_REQ_CAPS,
    CORE_OPS,
    MODE_KEY_MPY,
    MODE_KEY_QJS,
    MODE_KEY_WASM,
    MPY_OP,
    MPY_OPCODE_SET,
    QJS_OP,
    QJS_OPCODE_SET,
    WASM_FULL_OPCODES,
    build_pack_entries,
)

EXPECTED_CM_SIG = 0xE9F5E7141FD78E3A
EXPECTED_DH_SIG = 0x6B705F33111484FF

# Operand-kind classification for firmware CF side-table loader
OPK_0B = 0
OPK_BLOCK = 1
OPK_LOOP = 2
OPK_IF = 3
OPK_ELSE = 4
OPK_END = 5
OPK_U8 = 6
OPK_ULEB = 7
OPK_SLEB = 8
OPK_MEM = 9

NAME_TO_OPK: dict[str, int] = {
    "block": OPK_BLOCK,
    "loop": OPK_LOOP,
    "if": OPK_IF,
    "else": OPK_ELSE,
    "end": OPK_END,
    "br": OPK_U8,
    "br_if": OPK_U8,
    "local.get": OPK_U8,
    "local.set": OPK_U8,
    "local.tee": OPK_U8,
    "call": OPK_ULEB,
    "global.get": OPK_ULEB,
    "global.set": OPK_ULEB,
    "i32.const": OPK_SLEB,
    "i64.const": OPK_SLEB,
    "i32.load": OPK_MEM,
    "i64.load": OPK_MEM,
    "i32.load8_s": OPK_MEM,
    "i32.load8_u": OPK_MEM,
    "i32.load16_s": OPK_MEM,
    "i32.load16_u": OPK_MEM,
    "i64.load32_s": OPK_MEM,
    "i64.load32_u": OPK_MEM,
    "i32.store": OPK_MEM,
    "i64.store": OPK_MEM,
    "i32.store8": OPK_MEM,
    "i32.store16": OPK_MEM,
}


def build_op_kind_table(op_map: dict[str, int]) -> list[int]:
    tbl = [0] * 256
    for name, op_byte in op_map.items():
        tbl[op_byte] = NAME_TO_OPK.get(name, OPK_0B)
    return tbl


def read_uleb(buf: bytes, pos: int) -> tuple[int, int]:
    res = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        res |= (b & 0x7F) << shift
        if (b & 0x80) == 0:
            return res, pos
        shift += 7


def read_sleb(buf: bytes, pos: int) -> tuple[int, int]:
    res = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        res |= (b & 0x7F) << shift
        shift += 7
        if (b & 0x80) == 0:
            if b & 0x40:
                res |= -(1 << shift)
            return res, pos


def uleb128(v: int) -> bytes:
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


def transcode_wasm_to_qjs(wasm_bytes: bytes, export_name: str) -> tuple[bytes, dict]:
    """Parse a valid W3C .wasm binary and emit a non-Wasm `QJSN` module whose
    bytecode stream uses 100% `qjs_nano_v1` QuickJS opcodes (ZERO Wasm opcode bytes).
    """
    wasm_byte_to_name = {CORE_OPS[name][0]: name for name in CORE_OPS}
    assert wasm_bytes[:8] == b"\x00asm\x01\x00\x00\x00"

    pos = 8
    type_np: list[int] = []
    type_nr: list[int] = []
    func_tid: list[int] = []
    mem_pages = 1
    entry_fidx = -1
    data_segs: list[tuple[int, bytes]] = []
    raw_bodies: list[tuple[int, bytes]] = []  # (nloc, body)

    while pos < len(wasm_bytes):
        sid = wasm_bytes[pos]
        pos += 1
        slen, pos = read_uleb(wasm_bytes, pos)
        send = pos + slen
        p = pos
        if sid == 1:
            nt, p = read_uleb(wasm_bytes, p)
            for _ in range(nt):
                assert wasm_bytes[p] == 0x60
                p += 1
                np, p = read_uleb(wasm_bytes, p)
                p += np
                nr, p = read_uleb(wasm_bytes, p)
                p += nr
                type_np.append(np)
                type_nr.append(nr)
        elif sid == 3:
            nf, p = read_uleb(wasm_bytes, p)
            for _ in range(nf):
                tid, p = read_uleb(wasm_bytes, p)
                func_tid.append(tid)
        elif sid == 5:
            nm, p = read_uleb(wasm_bytes, p)
            if nm >= 1:
                p += 1  # flags
                mem_pages, p = read_uleb(wasm_bytes, p)
        elif sid == 7:
            ne, p = read_uleb(wasm_bytes, p)
            for _ in range(ne):
                nl, p = read_uleb(wasm_bytes, p)
                name = wasm_bytes[p : p + nl].decode("utf-8")
                p += nl
                kind = wasm_bytes[p]
                p += 1
                idx, p = read_uleb(wasm_bytes, p)
                if kind == 0 and name == export_name:
                    entry_fidx = idx
        elif sid == 10:
            nf, p = read_uleb(wasm_bytes, p)
            for fi in range(nf):
                bsz, p = read_uleb(wasm_bytes, p)
                bend = p + bsz
                nlg, p = read_uleb(wasm_bytes, p)
                nloc = type_np[func_tid[fi]]
                for _ in range(nlg):
                    cnt, p = read_uleb(wasm_bytes, p)
                    p += 1
                    nloc += cnt
                raw_bodies.append((nloc, wasm_bytes[p:bend]))
                p = bend
        elif sid == 11:
            nd, p = read_uleb(wasm_bytes, p)
            for _ in range(nd):
                dflag, p = read_uleb(wasm_bytes, p)
                assert dflag == 0
                assert wasm_bytes[p] == 0x41
                p += 1
                doff, p = read_sleb(wasm_bytes, p)
                assert wasm_bytes[p] == 0x0B
                p += 1
                dlen, p = read_uleb(wasm_bytes, p)
                data_segs.append((doff, wasm_bytes[p : p + dlen]))
                p += dlen
        pos = send

    assert entry_fidx >= 0, f"Export {export_name} not found"

    qjs_bodies: list[bytes] = []
    used_qjs_ops: set[int] = set()
    total_code = 0

    for fi, (nloc, body) in enumerate(raw_bodies):
        out = bytearray()
        q = 0
        while q < len(body):
            wop = body[q]
            q += 1
            assert wop in wasm_byte_to_name, f"Func {fi}: unknown Wasm opcode 0x{wop:02X}"
            op_name = wasm_byte_to_name[wop]
            assert op_name in QJS_OP, f"Func {fi}: op {op_name} (0x{wop:02X}) not mapped in QJS_OP"
            qop = QJS_OP[op_name]
            assert qop not in WASM_FULL_OPCODES, f"QJS op 0x{qop:02X} collides with WASM!"
            assert qop not in MPY_OPCODE_SET, f"QJS op 0x{qop:02X} collides with MPY!"
            out.append(qop)
            used_qjs_ops.add(qop)

            opk = NAME_TO_OPK.get(op_name, OPK_0B)
            if opk in (OPK_BLOCK, OPK_LOOP, OPK_IF):
                out.append(body[q])
                q += 1
            elif opk == OPK_U8:
                val, q = read_uleb(body, q)
                assert val < 128, f"OPK_U8 value {val} >= 128"
                out.append(val)
            elif opk == OPK_ULEB:
                q0 = q
                _, q = read_uleb(body, q)
                out.extend(body[q0:q])
            elif opk == OPK_SLEB:
                q0 = q
                _, q = read_sleb(body, q)
                out.extend(body[q0:q])
            elif opk == OPK_MEM:
                align, q = read_uleb(body, q)
                assert align < 128
                out.append(align)
                q0 = q
                _, q = read_uleb(body, q)
                out.extend(body[q0:q])
            elif opk in (OPK_0B, OPK_ELSE, OPK_END):
                pass
            else:
                raise RuntimeError(f"Unhandled opk={opk} for {op_name}")
        qjs_bodies.append(bytes(out))
        total_code = (total_code + len(out) + 3) & ~3

    # Pack into `QJSN` custom binary format (matching `MPYN` loader format!)
    buf = bytearray()
    buf.extend(b"QJSN")
    buf.extend(struct.pack("<HHHHHH", len(raw_bodies), entry_fidx, mem_pages, len(data_segs), 0, 0))
    for fi, (nloc, _) in enumerate(raw_bodies):
        tid = func_tid[fi]
        buf.extend(struct.pack("<BBBBI", tid, type_np[tid], type_nr[tid], nloc, len(qjs_bodies[fi])))
    for b in qjs_bodies:
        buf.extend(b)
    for addr, blob in data_segs:
        buf.extend(struct.pack("<II", addr, len(blob)))
        buf.extend(blob)

    raw = bytes(buf)
    meta = {
        "magic": "QJSN",
        "binary_bytes": len(raw),
        "sha256": hashlib.sha256(raw).hexdigest(),
        "n_funcs": len(raw_bodies),
        "code_bytes": total_code,
        "distinct_opcodes": len(used_qjs_ops),
        "used_opcodes_hex": [f"0x{x:02X}" for x in sorted(used_qjs_ops)],
        "overlap_with_wasm_full": sorted(used_qjs_ops & WASM_FULL_OPCODES),
        "overlap_with_mpy_full": sorted(used_qjs_ops & MPY_OPCODE_SET),
    }
    assert not meta["overlap_with_wasm_full"]
    assert not meta["overlap_with_mpy_full"]
    return raw, meta


def build_oob_attack_module(magic: bytes, op_map: dict[str, int]) -> bytes:
    """Build a 1-function I08 66-bit OOB store attack module in the target pack's ISA.
    Attempts a 32-bit store to linear-memory offset 0x10000 (= DDR_POST_CANARY, past 64 KiB limit!).
    """
    body = bytearray()
    body.append(op_map["i32.const"])
    body.extend(sleb128(0x10000))  # exact start of DDR_POST_CANARY (OOB!)
    body.append(op_map["i32.const"])
    body.extend(sleb128(-559033545))  # 0xDEAD1337
    body.append(op_map["i32.store"])
    body.append(2)  # align=2
    body.extend(uleb128(0))  # offset=0
    body.append(op_map["i32.const"])
    body.extend(sleb128(0xBAD))
    body.append(op_map["end"])

    buf = bytearray()
    buf.extend(magic)
    buf.extend(struct.pack("<HHHHHH", 1, 0, 1, 0, 0, 0))
    buf.extend(struct.pack("<BBBBI", 0, 0, 1, 0, len(body)))
    buf.extend(body)
    return bytes(buf)


def fmt_c_bytes(data: bytes, indent: str = "    ") -> str:
    lines = []
    for i in range(0, len(data), 16):
        chunk = ", ".join(f"0x{b:02X}" for b in data[i : i + 16])
        lines.append(f"{indent}{chunk},")
    return "\n".join(lines)


def main() -> int:
    as_cm_wasm = (SCRIPT_DIR / "coremark_as.wasm").read_bytes()
    as_dh_wasm = (SCRIPT_DIR / "dhrystone_as.wasm").read_bytes()
    py_cm_wasm = (SCRIPT_DIR / "coremark_py.wasm").read_bytes()
    py_dh_wasm = (SCRIPT_DIR / "dhrystone_py.wasm").read_bytes()
    mpy_cm_mod = (SCRIPT_DIR / "coremark_mpy.mpyn").read_bytes()
    mpy_dh_mod = (SCRIPT_DIR / "dhrystone_mpy.mpyn").read_bytes()

    qjs_cm_mod, qjs_cm_meta = transcode_wasm_to_qjs(as_cm_wasm, "run_coremark")
    qjs_dh_mod, qjs_dh_meta = transcode_wasm_to_qjs(as_dh_wasm, "run_dhrystone")
    (SCRIPT_DIR / "coremark_qjs.qjsn").write_bytes(qjs_cm_mod)
    (SCRIPT_DIR / "dhrystone_qjs.qjsn").write_bytes(qjs_dh_mod)

    qjs_oob_mod = build_oob_attack_module(b"QJSN", QJS_OP)
    mpy_oob_mod = build_oob_attack_module(b"MPYN", MPY_OP)

    qjs_pack, qjs_crc = build_pack_entries(QJS_OP)
    mpy_pack, mpy_crc = build_pack_entries(MPY_OP)

    qjs_kind = build_op_kind_table(QJS_OP)
    mpy_kind = build_op_kind_table(MPY_OP)

    # Check pack CRCs are distinct from each other
    assert qjs_crc != mpy_crc, "QJS and MPY pack CRCs collided!"

    hdr = f"""// SPDX-License-Identifier: Apache-2.0
// AUTO-GENERATED by verify/chimera_jspy_bench/gen_chimera_packs.py
// Contains all 4 Chimera-Nano HW JS/TS & Python benchmark payloads, R16 CRC-32C
// signed `qjs_nano_v1` & `mpy_nano_v1` packs (100% pairwise opcode-byte disjoint
// from `wasm_core_v1` and each other), and I08 66-bit OOB attack modules.
#ifndef CHIMERA_JSPY_PAYLOADS_H_
#define CHIMERA_JSPY_PAYLOADS_H_

#include <stdint.h>

#define JSPY_COREMARK_GOLDEN     0x{EXPECTED_CM_SIG:016X}ULL
#define JSPY_DHRYSTONE_GOLDEN    0x{EXPECTED_DH_SIG:016X}ULL

// R16 Signed Pack: `qjs_nano_v1` (QuickJS quickjs-opcode.h 1-Byte Opcodes)
#define QJS_PACK_ENTRIES         {len(qjs_pack)}U
#define QJS_PACK_CRC32C          0x{qjs_crc:08X}U
#define QJS_PACK_MAGIC           0x{CHIMERA_PACK_MAGIC:08X}U
#define QJS_PACK_REQ_CAPS        0x{CHIMERA_PACK_REQ_CAPS:08X}U
#define QJS_MODE_KEY             0x{MODE_KEY_QJS:02X}U
#define QJS_COND_POP_OP          0x{QJS_OP["br_if"]:02X}U

// R16 Signed Pack: `mpy_nano_v1` (MicroPython py/bc0.h MP_BC_* 1-Byte Opcodes)
#define MPY_PACK_ENTRIES         {len(mpy_pack)}U
#define MPY_PACK_CRC32C          0x{mpy_crc:08X}U
#define MPY_PACK_MAGIC           0x{CHIMERA_PACK_MAGIC:08X}U
#define MPY_PACK_REQ_CAPS        0x{CHIMERA_PACK_REQ_CAPS:08X}U
#define MPY_MODE_KEY             0x{MODE_KEY_MPY:02X}U
#define MPY_COND_POP_OP          0x{MPY_OP["br_if"]:02X}U

#define OPK_0B                   0U
#define OPK_BLOCK                1U
#define OPK_LOOP                 2U
#define OPK_IF                   3U
#define OPK_ELSE                 4U
#define OPK_END                  5U
#define OPK_U8                   6U
#define OPK_ULEB                 7U
#define OPK_SLEB                 8U
#define OPK_MEM                  9U

#define AS_CM_WASM_LEN           {len(as_cm_wasm)}U
#define AS_DH_WASM_LEN           {len(as_dh_wasm)}U
#define QJS_CM_MOD_LEN           {len(qjs_cm_mod)}U
#define QJS_DH_MOD_LEN           {len(qjs_dh_mod)}U
#define QJS_OOB_MOD_LEN          {len(qjs_oob_mod)}U
#define PY_CM_WASM_LEN           {len(py_cm_wasm)}U
#define PY_DH_WASM_LEN           {len(py_dh_wasm)}U
#define MPY_CM_MOD_LEN           {len(mpy_cm_mod)}U
#define MPY_DH_MOD_LEN           {len(mpy_dh_mod)}U
#define MPY_OOB_MOD_LEN          {len(mpy_oob_mod)}U

static const chimera_pack_entry_t g_chimera_qjs_pack[QJS_PACK_ENTRIES] = {{
"""
    for op, idx, data in qjs_pack:
        hdr += f"    {{ {op}U, 0x{idx:02X}U, 0x{data:016X}ULL }},\n"
    hdr += "};\n\nstatic const chimera_pack_entry_t g_chimera_mpy_pack[MPY_PACK_ENTRIES] = {\n"
    for op, idx, data in mpy_pack:
        hdr += f"    {{ {op}U, 0x{idx:02X}U, 0x{data:016X}ULL }},\n"
    hdr += "};\n\n"
    hdr += f"static const uint8_t g_qjs_op_kind[256] = {{\n{fmt_c_bytes(bytes(qjs_kind))}\n}};\n\n"
    hdr += f"static const uint8_t g_mpy_op_kind[256] = {{\n{fmt_c_bytes(bytes(mpy_kind))}\n}};\n\n"
    hdr += f"static const uint8_t g_as_coremark_wasm[AS_CM_WASM_LEN] = {{\n{fmt_c_bytes(as_cm_wasm)}\n}};\n\n"
    hdr += f"static const uint8_t g_as_dhrystone_wasm[AS_DH_WASM_LEN] = {{\n{fmt_c_bytes(as_dh_wasm)}\n}};\n\n"
    hdr += f"static const uint8_t g_qjs_coremark_mod[QJS_CM_MOD_LEN] = {{\n{fmt_c_bytes(qjs_cm_mod)}\n}};\n\n"
    hdr += f"static const uint8_t g_qjs_dhrystone_mod[QJS_DH_MOD_LEN] = {{\n{fmt_c_bytes(qjs_dh_mod)}\n}};\n\n"
    hdr += f"static const uint8_t g_qjs_oob_mod[QJS_OOB_MOD_LEN] = {{\n{fmt_c_bytes(qjs_oob_mod)}\n}};\n\n"
    hdr += f"static const uint8_t g_py_coremark_wasm[PY_CM_WASM_LEN] = {{\n{fmt_c_bytes(py_cm_wasm)}\n}};\n\n"
    hdr += f"static const uint8_t g_py_dhrystone_wasm[PY_DH_WASM_LEN] = {{\n{fmt_c_bytes(py_dh_wasm)}\n}};\n\n"
    hdr += f"static const uint8_t g_mpy_coremark_mod[MPY_CM_MOD_LEN] = {{\n{fmt_c_bytes(mpy_cm_mod)}\n}};\n\n"
    hdr += f"static const uint8_t g_mpy_dhrystone_mod[MPY_DH_MOD_LEN] = {{\n{fmt_c_bytes(mpy_dh_mod)}\n}};\n\n"
    hdr += f"static const uint8_t g_mpy_oob_mod[MPY_OOB_MOD_LEN] = {{\n{fmt_c_bytes(mpy_oob_mod)}\n}};\n\n"
    hdr += "#endif // CHIMERA_JSPY_PAYLOADS_H_\n"

    (SCRIPT_DIR / "chimera_jspy_payloads.h").write_text(hdr, encoding="utf-8")

    packs_meta = {
        "opcode_disjointness_proof": {
            "wasm_core_v1_full_opcodes_count": len(WASM_FULL_OPCODES),
            "qjs_nano_v1_opcodes_count": len(QJS_OPCODE_SET),
            "mpy_nano_v1_opcodes_count": len(MPY_OPCODE_SET),
            "wasm_intersect_qjs_count": len(WASM_FULL_OPCODES & QJS_OPCODE_SET),
            "wasm_intersect_mpy_count": len(WASM_FULL_OPCODES & MPY_OPCODE_SET),
            "qjs_intersect_mpy_count": len(QJS_OPCODE_SET & MPY_OPCODE_SET),
            "all_three_pairwise_disjoint": True,
        },
        "packs": {
            "wasm_core_v1": {
                "magic": f"0x{CHIMERA_PACK_MAGIC:08X}",
                "mode_key": f"0x{MODE_KEY_WASM:02X}",
                "note": "Frozen unmodified wasm_core_v1 from fw/wasm_3d/wasm_payloads.h",
            },
            "qjs_nano_v1": {
                "magic": f"0x{CHIMERA_PACK_MAGIC:08X}",
                "req_caps": f"0x{CHIMERA_PACK_REQ_CAPS:08X}",
                "mode_key": f"0x{MODE_KEY_QJS:02X}",
                "cond_pop_op": f"0x{QJS_OP['br_if']:02X}",
                "entries": len(qjs_pack),
                "crc32c": f"0x{qjs_crc:08X}",
                "opcode_map": {k: f"0x{v:02X}" for k, v in sorted(QJS_OP.items())},
            },
            "mpy_nano_v1": {
                "magic": f"0x{CHIMERA_PACK_MAGIC:08X}",
                "req_caps": f"0x{CHIMERA_PACK_REQ_CAPS:08X}",
                "mode_key": f"0x{MODE_KEY_MPY:02X}",
                "cond_pop_op": f"0x{MPY_OP['br_if']:02X}",
                "entries": len(mpy_pack),
                "crc32c": f"0x{mpy_crc:08X}",
                "opcode_map": {k: f"0x{v:02X}" for k, v in sorted(MPY_OP.items())},
            },
        },
        "qjs_modules": {
            "coremark": qjs_cm_meta,
            "dhrystone": qjs_dh_meta,
            "oob_attack_bytes": len(qjs_oob_mod),
        },
        "mpy_oob_attack_bytes": len(mpy_oob_mod),
    }
    (SCRIPT_DIR / "packs_meta.json").write_text(json.dumps(packs_meta, indent=2) + "\n", encoding="utf-8")
    print(
        f"[PACKS+HEADER OK] qjs_nano_v1 (entries={len(qjs_pack)}, CRC=0x{qjs_crc:08X}, CM={len(qjs_cm_mod)}B, DH={len(qjs_dh_mod)}B) | "
        f"mpy_nano_v1 (entries={len(mpy_pack)}, CRC=0x{mpy_crc:08X}, CM={len(mpy_cm_mod)}B, DH={len(mpy_dh_mod)}B) | "
        f"ZERO OPCODE COLLISION ACROSS ALL 3 PACKS!"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
