#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Real Accelerator, Graphics & Packet-Processing Corpus + Oracles:
  - T13: Khronos SPIR-V 32-bit binary shader (8-lane divergent SIMT FP32 + OpDot + OpSelectionMerge)
         and 64-bit ML/TOSA 32xINT8 / 16xBF16 GEMM + CONV2D VLEN=256 micro-tile descriptors.
  - T14: Wire-format P4_16 Ethernet/802.1Q/MPLS/IPv4(RFC1071)/IPv6/SRv6/UDP/TCP/QUIC-short captures
         (+ malformed/truncated negative controls) and RFC 9669 eBPF XDP filter/redirect program.
"""
from __future__ import annotations

import struct
from typing import Any, Dict, List, Tuple

MASK32 = 0xFFFFFFFF
MASK64 = 0xFFFFFFFFFFFFFFFF


def _f32(x: float) -> float:
    return struct.unpack("<f", struct.pack("<f", x))[0]


def _f32_bits(x: float) -> int:
    return struct.unpack("<I", struct.pack("<f", x))[0]


def _bits_to_f32(b: int) -> float:
    return struct.unpack("<f", struct.pack("<I", b & MASK32))[0]


def _f32_to_bf16_bits(x: float) -> int:
    """IEEE-754 float32 -> bfloat16 with round-to-nearest-even."""
    u = _f32_bits(x)
    if (u & 0x7FFFFFFF) > 0x7F800000:
        return (u >> 16) | 0x0040
    lzb = (u >> 16) & 1
    u_rnd = (u + 0x7FFF + lzb) & MASK32
    return (u_rnd >> 16) & 0xFFFF


def _bf16_bits_to_f32(b: int) -> float:
    return _bits_to_f32((b & 0xFFFF) << 16)


def _sext(v: int, bits: int) -> int:
    s = 1 << (bits - 1)
    m = (1 << bits) - 1
    v &= m
    return (v ^ s) - s


# =============================================================================
# 1. T13A: Khronos Binary SPIR-V Shader (8-Lane Divergent FP32 + OpDot)
# =============================================================================

SPV_MAGIC = 0x07230203
SPV_OP = {
    "OpCapability": 17,
    "OpMemoryModel": 14,
    "OpEntryPoint": 15,
    "OpTypeVoid": 19,
    "OpTypeBool": 20,
    "OpTypeFloat": 22,
    "OpTypeVector": 23,
    "OpTypeFunction": 33,
    "OpConstant": 43,
    "OpFunction": 54,
    "OpFunctionParameter": 55,
    "OpFunctionEnd": 56,
    "OpFAdd": 129,
    "OpFMul": 133,
    "OpDot": 148,
    "OpFOrdGreaterThan": 186,
    "OpPhi": 245,
    "OpSelectionMerge": 247,
    "OpLabel": 248,
    "OpBranch": 249,
    "OpBranchConditional": 250,
    "OpReturnValue": 253,
}


def spv_inst(opcode: int, *words: int) -> List[int]:
    wc = 1 + len(words)
    return [((wc & 0xFFFF) << 16) | (opcode & 0xFFFF), *[w & MASK32 for w in words]]


def build_spirv_divergent_shader() -> Tuple[bytes, int]:
    """Emit a valid Khronos SPIR-V v1.5 32b LE binary shader with OpDot & OpSelectionMerge."""
    # IDs:
    T_BOOL = 1
    T_F32 = 2
    T_VEC4 = 3
    T_FN = 4
    C_THRESH = 5   # 1.5f
    C_SCALE = 6    # 1.25f
    C_BIAS = 7     # 0.5f
    FN_ID = 8
    P_A = 9        # vec4 a
    P_B = 10       # vec4 b
    L_ENTRY = 11
    L_THEN = 12
    L_ELSE = 13
    L_MERGE = 14
    R_DOT = 15
    R_COND = 16
    R_THEN = 17
    R_ELSE = 18
    R_PHI = 19
    R_OUT = 20
    BOUND = 21

    body: List[int] = []
    # Preamble metadata & types (incl. canonical OpEntryPoint GLCompute %FN_ID "main")
    body += spv_inst(SPV_OP["OpCapability"], 1)                        # Shader
    body += spv_inst(SPV_OP["OpMemoryModel"], 0, 1)                    # Logical, GLSL450
    # OpEntryPoint (wc=5, 20B): ExecutionModel=GLCompute(5), EntryPoint=%FN_ID, Name="main\0" (2 LE words)
    body += spv_inst(SPV_OP["OpEntryPoint"], 5, FN_ID, 0x6E69616D, 0x00000000)
    body += spv_inst(SPV_OP["OpTypeBool"], T_BOOL)
    body += spv_inst(SPV_OP["OpTypeFloat"], T_F32, 32)
    body += spv_inst(SPV_OP["OpTypeVector"], T_VEC4, T_F32, 4)
    body += spv_inst(SPV_OP["OpTypeFunction"], T_FN, T_F32, T_VEC4, T_VEC4)
    body += spv_inst(SPV_OP["OpConstant"], T_F32, C_THRESH, _f32_bits(1.5))
    body += spv_inst(SPV_OP["OpConstant"], T_F32, C_SCALE, _f32_bits(1.25))
    body += spv_inst(SPV_OP["OpConstant"], T_F32, C_BIAS, _f32_bits(0.5))

    # Function shader(vec4 a, vec4 b) -> float:
    body += spv_inst(SPV_OP["OpFunction"], T_F32, FN_ID, 0, T_FN)
    body += spv_inst(SPV_OP["OpFunctionParameter"], T_VEC4, P_A)
    body += spv_inst(SPV_OP["OpFunctionParameter"], T_VEC4, P_B)
    body += spv_inst(SPV_OP["OpLabel"], L_ENTRY)
    body += spv_inst(SPV_OP["OpDot"], T_F32, R_DOT, P_A, P_B)
    body += spv_inst(SPV_OP["OpFOrdGreaterThan"], T_BOOL, R_COND, R_DOT, C_THRESH)
    body += spv_inst(SPV_OP["OpSelectionMerge"], L_MERGE, 0)
    body += spv_inst(SPV_OP["OpBranchConditional"], R_COND, L_THEN, L_ELSE)

    body += spv_inst(SPV_OP["OpLabel"], L_THEN)
    body += spv_inst(SPV_OP["OpFMul"], T_F32, R_THEN, R_DOT, C_SCALE)
    body += spv_inst(SPV_OP["OpBranch"], L_MERGE)

    body += spv_inst(SPV_OP["OpLabel"], L_ELSE)
    body += spv_inst(SPV_OP["OpFAdd"], T_F32, R_ELSE, R_DOT, C_BIAS)
    body += spv_inst(SPV_OP["OpBranch"], L_MERGE)

    body += spv_inst(SPV_OP["OpLabel"], L_MERGE)
    body += spv_inst(SPV_OP["OpPhi"], T_F32, R_PHI, R_THEN, L_THEN, R_ELSE, L_ELSE)
    body += spv_inst(SPV_OP["OpFAdd"], T_F32, R_OUT, R_PHI, R_DOT)
    body += spv_inst(SPV_OP["OpReturnValue"], R_OUT)
    body += spv_inst(SPV_OP["OpFunctionEnd"])

    hdr = [SPV_MAGIC, 0x00010500, 0x00000000, BOUND, 0x00000000]
    words = hdr + body
    n_insns = 1  # count binary header + instructions
    idx = 5
    while idx < len(words):
        wc = (words[idx] >> 16) & 0xFFFF
        assert wc >= 1
        idx += wc
        n_insns += 1
    assert idx == len(words)
    return b"".join(w.to_bytes(4, "little") for w in words), n_insns


def parse_and_exec_spirv_8lane(spv_bytes: bytes, vec4_pairs_8waves: List[List[Tuple[List[float], List[float]]]]) -> Dict[str, Any]:
    """Decode Khronos SPIR-V binary word-stream and simulate 8-lane divergent SIMT FP32 execution."""
    words = [struct.unpack_from("<I", spv_bytes, i)[0] for i in range(0, len(spv_bytes), 4)]
    assert words[0] == SPV_MAGIC and words[1] == 0x00010500
    pos = 5
    consts: Dict[int, float] = {}
    lbl_pc: Dict[int, int] = {}
    insns: List[Tuple[int, List[int]]] = []
    fn_entry = None
    entry_point_info: Optional[Dict[str, Any]] = None
    while pos < len(words):
        w0 = words[pos]
        wc = (w0 >> 16) & 0xFFFF
        op = w0 & 0xFFFF
        ops = words[pos + 1 : pos + wc]
        if op == SPV_OP["OpEntryPoint"]:
            name_raw = b"".join(w.to_bytes(4, "little") for w in ops[2:])
            ep_name = name_raw.split(b"\x00", 1)[0].decode("utf-8")
            entry_point_info = {"exec_model": ops[0], "fn_id": ops[1], "name": ep_name}
        elif op == SPV_OP["OpConstant"]:
            consts[ops[1]] = _bits_to_f32(ops[2])
        elif op == SPV_OP["OpLabel"]:
            lbl_pc[ops[0]] = len(insns)
            if fn_entry is None:
                fn_entry = len(insns)
        insns.append((op, ops))
        pos += wc
    assert fn_entry is not None
    assert entry_point_info is not None and entry_point_info["name"] == "main" and entry_point_info["fn_id"] == 8

    wave_hashes: List[int] = []
    diverge_branches = 0
    total_lanes = 0
    steps = 0
    # Execute across 8 warps * 8 lanes = 64 invocations using reconvergence stack on OpSelectionMerge!
    for wave in vec4_pairs_8waves:
        assert len(wave) == 8
        lane_regs: List[Dict[int, Any]] = [dict(consts) for _ in range(8)]
        for l in range(8):
            lane_regs[l][9] = [_f32(x) for x in wave[l][0]]
            lane_regs[l][10] = [_f32(x) for x in wave[l][1]]
        prev_lbl = [0] * 8

        # Structured CFG SIMT traversal starting at fn_entry with active_mask = 0xFF
        pc = fn_entry
        active_mask = 0xFF
        # reconv stack holds (merge_pc, resume_mask, pending_work: List[(pc, mask)])
        merge_stack: List[Tuple[int, int, List[Tuple[int, int]]]] = []
        ret_vals = [0.0] * 8

        cur_lbl = [0] * 8
        while pc < len(insns):
            steps += 1
            op, ops = insns[pc]
            if op == SPV_OP["OpLabel"]:
                for l in range(8):
                    if (active_mask >> l) & 1:
                        prev_lbl[l] = cur_lbl[l]
                        cur_lbl[l] = ops[0]
                pc += 1
            elif op == SPV_OP["OpDot"]:
                _, rid, a_id, b_id = ops
                for l in range(8):
                    if (active_mask >> l) & 1:
                        va, vb = lane_regs[l][a_id], lane_regs[l][b_id]
                        acc = _f32(0.0)
                        for k in range(4):
                            acc = _f32(acc + _f32(va[k] * vb[k]))
                        lane_regs[l][rid] = acc
                pc += 1
            elif op == SPV_OP["OpFMul"]:
                _, rid, x_id, y_id = ops
                for l in range(8):
                    if (active_mask >> l) & 1:
                        lane_regs[l][rid] = _f32(lane_regs[l][x_id] * lane_regs[l][y_id])
                pc += 1
            elif op == SPV_OP["OpFAdd"]:
                _, rid, x_id, y_id = ops
                for l in range(8):
                    if (active_mask >> l) & 1:
                        lane_regs[l][rid] = _f32(lane_regs[l][x_id] + lane_regs[l][y_id])
                pc += 1
            elif op == SPV_OP["OpFOrdGreaterThan"]:
                _, rid, x_id, y_id = ops
                for l in range(8):
                    if (active_mask >> l) & 1:
                        lane_regs[l][rid] = lane_regs[l][x_id] > lane_regs[l][y_id]
                pc += 1
            elif op == SPV_OP["OpSelectionMerge"]:
                merge_lbl = ops[0]
                merge_stack.append((lbl_pc[merge_lbl], active_mask, []))
                pc += 1
            elif op == SPV_OP["OpBranchConditional"]:
                cond_id, t_lbl, f_lbl = ops
                t_mask = 0
                f_mask = 0
                for l in range(8):
                    if (active_mask >> l) & 1:
                        if lane_regs[l][cond_id]:
                            t_mask |= 1 << l
                        else:
                            f_mask |= 1 << l
                if t_mask and f_mask:
                    diverge_branches += 1
                m_pc, full_m, pend = merge_stack.pop()
                if f_mask:
                    pend.append((lbl_pc[f_lbl], f_mask))
                if t_mask:
                    merge_stack.append((m_pc, full_m, pend))
                    pc = lbl_pc[t_lbl]
                    active_mask = t_mask
                else:
                    nxt_pc, nxt_m = pend.pop()
                    merge_stack.append((m_pc, full_m, pend))
                    pc = nxt_pc
                    active_mask = nxt_m
            elif op == SPV_OP["OpBranch"]:
                tgt_pc = lbl_pc[ops[0]]
                if merge_stack and tgt_pc == merge_stack[-1][0]:
                    m_pc, full_m, pend = merge_stack[-1]
                    if pend:
                        nxt_pc, nxt_m = pend.pop()
                        pc = nxt_pc
                        active_mask = nxt_m
                    else:
                        merge_stack.pop()
                        pc = m_pc
                        active_mask = full_m
                else:
                    pc = tgt_pc
            elif op == SPV_OP["OpPhi"]:
                _, rid = ops[0], ops[1]
                pairs = [(ops[i], ops[i + 1]) for i in range(2, len(ops), 2)]
                for l in range(8):
                    if (active_mask >> l) & 1:
                        for val_id, inc_lbl in pairs:
                            if prev_lbl[l] == inc_lbl:
                                lane_regs[l][rid] = lane_regs[l][val_id]
                                break
                pc += 1
            elif op == SPV_OP["OpReturnValue"]:
                vid = ops[0]
                for l in range(8):
                    if (active_mask >> l) & 1:
                        ret_vals[l] = lane_regs[l][vid]
                        total_lanes += 1
                break
            else:
                raise ValueError(f"Unexpected SPIR-V opcode {op} at pc={pc}")

        # Hash 8 IEEE-754 float32 outputs deterministically
        h = 0x811C9DC5
        for rv in ret_vals:
            h = ((h ^ _f32_bits(rv)) * 0x01000193) & MASK32
        wave_hashes.append(h)

    return {
        "wave_hashes_hex": [f"0x{x:08x}" for x in wave_hashes],
        "final_hash_hex": f"0x{wave_hashes[-1]:08x}",
        "total_lanes_executed": total_lanes,
        "divergent_branches": diverge_branches,
        "steps": steps,
    }


# =============================================================================
# 2. T13B: Custom 64-bit Chimera-Omni ML Micro-Tile Descriptor IR (VLEN=256)
#    Note: Compact 64-bit hardware tile-MAC descriptor IR inspired by TOSA
#    GEMM/CONV2D lowered micro-kernels (NOT binary Arm TOSA FlatBuffer).
# =============================================================================

TOSA_OP = {
    "GEMM_INT8_32X": 0xE0,
    "CONV2D_INT8_32X": 0xE1,
    "GEMM_BF16_16X": 0xE2,
    "CONV2D_BF16_16X": 0xE3,
    "TILE_LOAD_V256": 0xE4,
    "TILE_STORE_V256": 0xE5,
    "TILE_RET": 0xE6,
}


def pack_tosa_desc(op: int, dst: int, lhs: int, rhs: int, k_iters: int, mode: int = 0, scale_imm: int = 0) -> bytes:
    """Pack a custom 64-bit Chimera-Omni ML VLEN=256 micro-tile descriptor word."""
    assert 1 <= k_iters <= 16
    w = (
        (op & 0xFF)
        | ((dst & 0xFF) << 8)
        | ((lhs & 0xFF) << 16)
        | ((rhs & 0xFF) << 24)
        | ((k_iters & 0xFF) << 32)
        | ((mode & 0xFF) << 40)
        | ((scale_imm & 0xFFFF) << 48)
    )
    return w.to_bytes(8, "little")


def exec_tosa_tile_stream(
    stream: bytes,
    int8_tiles: Dict[int, List[List[int]]],
    bf16_tiles: Dict[int, List[List[int]]],
) -> Dict[str, Any]:
    """Execute custom 64-bit Chimera-Omni ML VLEN=256 micro-tile descriptor stream (loop_tile_mac 1..16)."""
    assert len(stream) % 8 == 0
    acc_i32 = {r: [0] * 32 for r in range(16)}
    acc_f32 = {r: [0.0] * 16 for r in range(16)}
    mac_ops = 0
    tile_steps = 0
    ret_sig = 0
    for off in range(0, len(stream), 8):
        w = int.from_bytes(stream[off : off + 8], "little")
        op = w & 0xFF
        dst = (w >> 8) & 0xFF
        lhs = (w >> 16) & 0xFF
        rhs = (w >> 24) & 0xFF
        k_iters = (w >> 32) & 0xFF
        tile_steps += 1
        if op in (TOSA_OP["GEMM_INT8_32X"], TOSA_OP["CONV2D_INT8_32X"]):
            for k in range(k_iters):
                a_row = int8_tiles[lhs][k]
                b_row = int8_tiles[rhs][k]
                for lane in range(32):
                    acc_i32[dst][lane] += _sext(a_row[lane], 8) * _sext(b_row[lane], 8)
                    mac_ops += 1
        elif op in (TOSA_OP["GEMM_BF16_16X"], TOSA_OP["CONV2D_BF16_16X"]):
            for k in range(k_iters):
                a_row = bf16_tiles[lhs][k]
                b_row = bf16_tiles[rhs][k]
                for lane in range(16):
                    va = _bf16_bits_to_f32(a_row[lane])
                    vb = _bf16_bits_to_f32(b_row[lane])
                    acc_f32[dst][lane] = _f32(acc_f32[dst][lane] + _f32(va * vb))
                    mac_ops += 1
        elif op == TOSA_OP["TILE_LOAD_V256"]:
            acc_i32[dst] = [0] * 32
            acc_f32[dst] = [0.0] * 16
        elif op == TOSA_OP["TILE_STORE_V256"]:
            for x in acc_i32[dst]:
                ret_sig = (ret_sig * 1315423911 + (x & MASK32)) & MASK32
            for f in acc_f32[dst]:
                ret_sig = (ret_sig * 1315423911 + _f32_bits(f)) & MASK32
        elif op == TOSA_OP["TILE_RET"]:
            return {"signature": ret_sig, "tile_steps": tile_steps, "mac_ops": mac_ops,
                    "acc_i32_0_4": acc_i32[dst][:4], "acc_bf16_0_4": [round(x, 4) for x in acc_f32[dst + 1][:4]]}
        else:
            raise ValueError(f"Unsupported TOSA op 0x{op:02x}")
    raise RuntimeError("TOSA stream fell off end")


def build_spirv_ml_corpus() -> Dict[str, Any]:
    spv_bytes, spv_insns = build_spirv_divergent_shader()
    # 8 warps * 8 lanes: half lanes exceed 1.5f threshold, half take else branch -> real divergence!
    waves: List[List[Tuple[List[float], List[float]]]] = []
    for w in range(8):
        lanes = []
        for l in range(8):
            s = (w * 8 + l) + 1
            a = [0.25 * ((s + k) % 5 + 1) for k in range(4)]
            b = [0.5 if ((l + w) & 1) == 0 else 0.15 for _ in range(4)]
            lanes.append((a, b))
        waves.append(lanes)
    spv_res = parse_and_exec_spirv_8lane(spv_bytes, waves)
    assert spv_res["divergent_branches"] == 8 and spv_res["total_lanes_executed"] == 64

    # Independent scalar reference for Wave 7 lane 0..7
    ref_wave7_h = 0x811C9DC5
    for a, b in waves[7]:
        d = _f32(0.0)
        for k in range(4):
            d = _f32(d + _f32(_f32(a[k]) * _f32(b[k])))
        p = _f32(d * _f32(1.25)) if d > _f32(1.5) else _f32(d + _f32(0.5))
        ref_wave7_h = ((ref_wave7_h ^ _f32_bits(_f32(p + d))) * 0x01000193) & MASK32
    assert f"0x{ref_wave7_h:08x}" == spv_res["final_hash_hex"]

    # ML/TOSA 32xINT8 + 16xBF16 micro-tile stream (2 x 16-iter loops = 32 x (32+16) = 1536 MACs!)
    int8_tiles = {
        0: [[((k * 7 + i * 3) % 23) - 11 for i in range(32)] for k in range(16)],
        1: [[((k * 5 + i * 11) % 19) - 9 for i in range(32)] for k in range(16)],
    }
    bf16_tiles = {
        0: [[_f32_to_bf16_bits(0.125 * ((k + i) % 9 - 4)) for i in range(16)] for k in range(16)],
        1: [[_f32_to_bf16_bits(0.25 * ((k * 3 + i) % 7 - 3)) for i in range(16)] for k in range(16)],
    }
    tosa_stream = (
        pack_tosa_desc(TOSA_OP["TILE_LOAD_V256"], 0, 0, 0, 1)
        + pack_tosa_desc(TOSA_OP["TILE_LOAD_V256"], 1, 0, 0, 1)
        + pack_tosa_desc(TOSA_OP["GEMM_INT8_32X"], 0, 0, 1, 16)
        + pack_tosa_desc(TOSA_OP["CONV2D_INT8_32X"], 0, 0, 1, 8, mode=1)
        + pack_tosa_desc(TOSA_OP["GEMM_BF16_16X"], 1, 0, 1, 16)
        + pack_tosa_desc(TOSA_OP["CONV2D_BF16_16X"], 1, 0, 1, 8, mode=1)
        + pack_tosa_desc(TOSA_OP["TILE_STORE_V256"], 0, 0, 0, 1)
        + pack_tosa_desc(TOSA_OP["TILE_STORE_V256"], 1, 0, 0, 1)
        + pack_tosa_desc(TOSA_OP["TILE_RET"], 0, 0, 0, 1)
    )
    tosa_res = exec_tosa_tile_stream(tosa_stream, int8_tiles, bf16_tiles)
    # Cross-check INT8 GEMM+CONV2D independent python sum
    ref_i32 = [
        sum(int8_tiles[0][k][l] * int8_tiles[1][k][l] for k in range(16))
        + sum(int8_tiles[0][k][l] * int8_tiles[1][k][l] for k in range(8))
        for l in range(4)
    ]
    assert tosa_res["acc_i32_0_4"] == ref_i32

    return {
        "target_id": "T13",
        "mode_val": "0x18",
        "spirv_shader": {
            "bytes": len(spv_bytes),
            "insn_count": spv_insns,
            "hex": spv_bytes.hex(),
            "exec": spv_res,
        },
        "ml_tosa_vlen256": {
            "ir_format": "custom_chimera_omni_64b_ml_tile_descriptor_ir",
            "bytes": len(tosa_stream),
            "desc_count": len(tosa_stream) // 8,
            "hex": tosa_stream.hex(),
            "exec": tosa_res,
        },
        "golden_outputs": {
            "spirv_wave_final_hash": spv_res["final_hash_hex"],
            "tosa_signature_hex": f"0x{tosa_res['signature']:08x}",
            "tosa_mac_ops": tosa_res["mac_ops"],
        },
    }


# =============================================================================
# 3. T14: Wire-Format P4_16 Packets + RFC 1071 Checksum + RFC 9669 eBPF XDP
# =============================================================================

def rfc1071_checksum(data: bytes) -> int:
    """Compute canonical RFC 1071 16-bit ones'-complement header checksum."""
    assert len(data) % 2 == 0
    s = 0
    for i in range(0, len(data), 2):
        s += (data[i] << 8) | data[i + 1]
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return (~s) & 0xFFFF


def rfc1071_verify(hdr: bytes) -> bool:
    s = 0
    for i in range(0, len(hdr), 2):
        s += (hdr[i] << 8) | hdr[i + 1]
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return (s & 0xFFFF) == 0xFFFF


def _eth(dst: bytes, src: bytes, etype: int) -> bytes:
    assert len(dst) == 6 and len(src) == 6
    return dst + src + struct.pack(">H", etype)


def _ipv4(
    total_len: int,
    proto: int,
    src_ip: bytes,
    dst_ip: bytes,
    bad_csum: bool = False,
    ver_ihl: int = 0x45,
    ttl: int = 64,
) -> bytes:
    pre = struct.pack(">BBHHHBBH4s4s", ver_ihl, 0, total_len, 0x1A2B, 0x4000, ttl & 0xFF, proto, 0, src_ip, dst_ip)
    csum = rfc1071_checksum(pre)
    if bad_csum:
        csum ^= 0x0001
    return pre[:10] + struct.pack(">H", csum) + pre[12:]


def _ipv6(plen: int, nexthdr: int, src_ip: bytes, dst_ip: bytes) -> bytes:
    return struct.pack(">IHBB16s16s", (6 << 28) | 0, plen, nexthdr, 64, src_ip, dst_ip)


def parse_p4_packet_oracle(pkt: bytes) -> Dict[str, Any]:
    """Reference P4_16 parser state machine matching p4_ebpf_v1 header graph + RFC 1071."""
    if len(pkt) < 14:
        return {"ok": False, "trap": "TRUNCATED_ETH", "hdr_len": 0}
    etype = struct.unpack_from(">H", pkt, 12)[0]
    pos = 14
    parsed = ["ETH"]
    vlan_id = None
    mpls_labels: List[int] = []
    l3_proto = None
    ipv4_csum_ok = None
    srv6_segs = 0
    quic_dcid = None

    if etype == 0x8100:
        if pos + 4 > len(pkt): return {"ok": False, "trap": "TRUNCATED_VLAN"}
        tci, etype = struct.unpack_from(">HH", pkt, pos)
        vlan_id = tci & 0x0FFF
        pos += 4
        parsed.append("VLAN")

    if etype == 0x8847:
        while True:
            if pos + 4 > len(pkt): return {"ok": False, "trap": "TRUNCATED_MPLS"}
            lse, = struct.unpack_from(">I", pkt, pos)
            mpls_labels.append(lse >> 12)
            bos = (lse >> 8) & 1
            pos += 4
            parsed.append("MPLS")
            if bos:
                if pos >= len(pkt): return {"ok": False, "trap": "TRUNCATED_AFTER_MPLS"}
                ver = (pkt[pos] >> 4) & 0xF
                etype = 0x0800 if ver == 4 else (0x86DD if ver == 6 else 0xBAD0)
                break

    if etype == 0x0800:
        if pos + 20 > len(pkt): return {"ok": False, "trap": "TRUNCATED_IPV4"}
        v_ihl = pkt[pos]
        if v_ihl != 0x45:
            return {"ok": False, "trap": "BAD_IPV4_VER_IHL"}
        ipv4_csum_ok = rfc1071_verify(pkt[pos : pos + 20])
        if not ipv4_csum_ok:
            return {"ok": False, "trap": "BAD_IPV4_CSUM"}
        l3_proto = pkt[pos + 9]
        pos += 20
        parsed.append("IPV4")
    elif etype == 0x86DD:
        if pos + 40 > len(pkt): return {"ok": False, "trap": "TRUNCATED_IPV6"}
        if (pkt[pos] >> 4) != 6:
            return {"ok": False, "trap": "BAD_IPV6_VER"}
        l3_proto = pkt[pos + 6]
        pos += 40
        parsed.append("IPV6")
    else:
        return {"ok": False, "trap": f"UNKNOWN_ETHERTYPE_0x{etype:04x}"}

    if l3_proto == 43:  # SRv6 Routing Header
        if pos + 8 > len(pkt): return {"ok": False, "trap": "TRUNCATED_SRV6"}
        nh, extlen, rtype, seg_left = pkt[pos : pos + 4]
        if rtype != 4: return {"ok": False, "trap": "BAD_SRV6_RTYPE"}
        srh_bytes = (extlen + 1) * 8
        if pos + srh_bytes > len(pkt): return {"ok": False, "trap": "TRUNCATED_SRV6_SIDS"}
        srv6_segs = seg_left
        l3_proto = nh
        pos += srh_bytes
        parsed.append("SRV6")

    dport = None
    if l3_proto == 17:  # UDP
        if pos + 8 > len(pkt): return {"ok": False, "trap": "TRUNCATED_UDP"}
        sport, dport, _ulen, _ucsum = struct.unpack_from(">HHHH", pkt, pos)
        pos += 8
        parsed.append("UDP")
        if dport == 443 and pos + 13 <= len(pkt) and (pkt[pos] & 0xC0) == 0x40:
            quic_dcid = pkt[pos + 1 : pos + 9].hex()
            pos += 13
            parsed.append("QUIC_SHORT")
    elif l3_proto == 6:  # TCP
        if pos + 20 > len(pkt): return {"ok": False, "trap": "TRUNCATED_TCP"}
        sport, dport = struct.unpack_from(">HH", pkt, pos)
        pos += 20
        parsed.append("TCP")
    else:
        return {"ok": False, "trap": f"UNKNOWN_L4_PROTO_{l3_proto}"}

    return {
        "ok": True,
        "parsed": parsed,
        "hdr_len": pos,
        "vlan_id": vlan_id,
        "mpls_labels": mpls_labels,
        "ipv4_csum_ok": ipv4_csum_ok,
        "srv6_segs": srv6_segs,
        "dport": dport,
        "quic_dcid": quic_dcid,
    }


def ebpf_insn(op: int, dst: int, src: int, off: int = 0, imm: int = 0) -> bytes:
    return struct.pack("<BBhi", op & 0xFF, ((src & 0xF) << 4) | (dst & 0xF), off, _sext(imm & MASK32, 32))


def exec_ebpf_xdp(prog: bytes, mem: Dict[int, bytes], r1_ctx: int) -> Tuple[int, int]:
    """Architectural RFC 9669 eBPF reference VM (supports core eBPF + SDIV/SMOD/MOVSX)."""
    insns = [struct.unpack_from("<BBhi", prog, i) for i in range(0, len(prog), 8)]
    R = [0] * 11
    R[1] = r1_ctx
    pc = 0
    steps = 0

    def read_mem(addr: int, sz: int) -> int:
        # mem keyed by base address (pkt=0x1000)
        raw = mem[0x1000]
        off = addr - 0x1000
        return int.from_bytes(raw[off : off + sz], "little")

    while pc < len(insns):
        steps += 1
        op, regs, off, imm = insns[pc]
        dst = regs & 0xF
        src = (regs >> 4) & 0xF
        pc += 1
        if op == 0xB7:   R[dst] = imm & MASK64                          # mov64 imm
        elif op == 0xBF:                                                # mov64 / RFC 9669 movsx64!
            if off == 8:    R[dst] = _sext(R[src] & 0xFF, 8) & MASK64
            elif off == 16: R[dst] = _sext(R[src] & 0xFFFF, 16) & MASK64
            elif off == 32: R[dst] = _sext(R[src] & MASK32, 32) & MASK64
            else:           R[dst] = R[src] & MASK64
        elif op == 0x07: R[dst] = (R[dst] + imm) & MASK64               # add64 imm
        elif op == 0x0F: R[dst] = (R[dst] + R[src]) & MASK64            # add64 reg
        elif op == 0x37:                                                # div64 / RFC 9669 sdiv64 (off=1)!
            if off == 1:
                a, b = _sext(R[dst], 64), _sext(imm, 32)
                R[dst] = (0 if b == 0 else int(a / b)) & MASK64
            else:
                u = imm & MASK32
                R[dst] = (0 if u == 0 else (R[dst] // u)) & MASK64
        elif op == 0x47: R[dst] = (R[dst] | (imm & MASK64)) & MASK64    # or64 imm (RFC 9669 sext32->64)
        elif op == 0x57: R[dst] = (R[dst] & (imm & MASK64)) & MASK64    # and64 imm (RFC 9669 sext32->64)
        elif op == 0x67: R[dst] = (R[dst] << (imm & 63)) & MASK64       # lsh64 imm
        elif op == 0x77: R[dst] = (R[dst] >> (imm & 63)) & MASK64       # rsh64 imm
        elif op == 0xA7: R[dst] = (R[dst] ^ (imm & MASK64)) & MASK64    # xor64 imm (RFC 9669 sext32->64)
        elif op == 0xAF: R[dst] = (R[dst] ^ R[src]) & MASK64            # xor64 reg
        elif op == 0x71: R[dst] = read_mem((R[src] + off) & MASK64, 1)  # ldxb
        elif op == 0x69: R[dst] = read_mem((R[src] + off) & MASK64, 2)  # ldxh
        elif op == 0x61: R[dst] = read_mem((R[src] + off) & MASK64, 4)  # ldxw
        elif op == 0x05: pc += off                                      # ja
        elif op == 0x15:                                                # jeq imm
            if R[dst] == (imm & MASK64): pc += off
        elif op == 0x55:                                                # jne imm
            if R[dst] != (imm & MASK64): pc += off
        elif op == 0x95:                                                # exit
            return R[0] & MASK64, steps
        else:
            raise ValueError(f"Unsupported eBPF op 0x{op:02x}")
    raise RuntimeError("eBPF fell off end")


def build_p4_ebpf_corpus() -> Dict[str, Any]:
    # Packet 1: Eth(14) + IPv4(20) + UDP(8) + 22B payload = 64B (hdr_len = 42)
    p1 = (
        _eth(bytes.fromhex("001b21abcdef"), bytes.fromhex("0242ac110002"), 0x0800)
        + _ipv4(50, 17, bytes([10, 1, 2, 3]), bytes([192, 168, 10, 20]))
        + struct.pack(">HHHH", 51820, 443, 30, 0)
        + bytes((i * 11 + 5) & 0xFF for i in range(22))
    )
    assert len(p1) == 64

    # Packet 2: Eth(14) + VLAN(4) + IPv6(40) + UDP(8) + QUIC Short(13) + 11B payload = 90B (hdr_len = 79)
    p2 = (
        _eth(bytes.fromhex("005056010203"), bytes.fromhex("0242ac110003"), 0x8100)
        + struct.pack(">HH", 0x6064, 0x86DD)  # VID=100, PCP=3 -> IPv6
        + _ipv6(32, 17, bytes.fromhex("20010db8" + "00" * 11 + "01"), bytes.fromhex("20010db8" + "00" * 11 + "02"))
        + struct.pack(">HHHH", 54321, 443, 32, 0)
        + bytes([0x43]) + bytes.fromhex("1122334455667788") + struct.pack(">I", 0x0000002A)
        + b"OMNI_QUIC!!"
    )
    assert len(p2) == 90

    # Packet 3: Eth(14) + 2xMPLS(8) + IPv6(40) + SRv6(8 + 2*16 = 40) + TCP(20) = 122B hdr (+ 8B payload = 130B)
    p3 = (
        _eth(bytes.fromhex("02005e102030"), bytes.fromhex("0242ac110004"), 0x8847)
        + struct.pack(">I", (1001 << 12) | 0x0040)           # MPLS0 S=0 TTL=64
        + struct.pack(">I", (2002 << 12) | (1 << 8) | 0x03F) # MPLS1 S=1 TTL=63
        + _ipv6(68, 43, bytes.fromhex("fc00" + "00" * 13 + "01"), bytes.fromhex("fc00" + "00" * 13 + "02"))
        + struct.pack(">BBBBHH", 6, 4, 4, 1, 1 << 8, 0)      # SRH: nh=6(TCP), extlen=4(40B), type=4, segLeft=1, lastEntry=1
        + bytes.fromhex("fc00" + "00" * 13 + "11")
        + bytes.fromhex("fc00" + "00" * 13 + "22")
        + struct.pack(">HHIIHHHH", 443, 8080, 0x10203040, 0x50607080, 0x5012, 65535, 0, 0)
        + b"SRV6_OK!"
    )
    assert len(p3) == 130

    # Packet 4 (P1-4): Broadcast MAC FF:FF:FF:FF:FF:FF + IPv4(20) + TCP(20) + 10B payload = 64B (hdr_len = 54)
    p4_bcast = (
        _eth(bytes.fromhex("ffffffffffff"), bytes.fromhex("0242ac110005"), 0x0800)
        + _ipv4(50, 6, bytes([10, 0, 0, 1]), bytes([10, 0, 0, 2]), ttl=128)
        + struct.pack(">HHIIHHHH", 12345, 80, 0x01020304, 0x05060708, 0x5018, 32768, 0, 0)
        + b"BCAST_TCP!"
    )
    assert len(p4_bcast) == 64

    # Packet 5 (P1-4): IPv6 multicast MAC 33:33:00:00:00:01 + IPv6(40) + UDP(8) + 8B payload = 70B (hdr_len = 62)
    p5_mcast6 = (
        _eth(bytes.fromhex("333300000001"), bytes.fromhex("0242ac110006"), 0x86DD)
        + _ipv6(16, 17, bytes.fromhex("fe80" + "00" * 13 + "01"), bytes.fromhex("ff02" + "00" * 13 + "01"))
        + struct.pack(">HHHH", 5353, 5353, 16, 0)
        + b"MCASTV6!"
    )
    assert len(p5_mcast6) == 70

    # Packet 6 (P1-4 + P2-4): eBPF-opcode-colliding MAC B7:07:69:95:05:BF + IPv4(ttl=0xFE negative byte!) + UDP(8) + 14B = 56B (hdr_len = 42)
    p6_ebpf_mac = (
        _eth(bytes.fromhex("b707699505bf"), bytes.fromhex("0242ac110007"), 0x0800)
        + _ipv4(42, 17, bytes([10, 1, 2, 3]), bytes([192, 168, 10, 20]), ttl=0xFE)
        + struct.pack(">HHHH", 40000, 53, 22, 0)
        + b"EBPF_MAC_TEST!"
    )
    assert len(p6_ebpf_mac) == 56

    # Negative controls
    p_neg_trunc = p1[:10]
    p_neg_bad_etype = _eth(bytes.fromhex("001b21abcdef"), bytes.fromhex("0242ac110002"), 0xDEAD) + bytes(16)
    p_neg_bad_csum = (
        _eth(bytes.fromhex("001b21abcdef"), bytes.fromhex("0242ac110002"), 0x0800)
        + _ipv4(50, 17, bytes([10, 1, 2, 3]), bytes([192, 168, 10, 20]), bad_csum=True)
        + struct.pack(">HHHH", 51820, 443, 30, 0)
    )
    p_neg_bad_ihl = (
        _eth(bytes.fromhex("001b21abcdef"), bytes.fromhex("0242ac110002"), 0x0800)
        + _ipv4(50, 17, bytes([10, 1, 2, 3]), bytes([192, 168, 10, 20]), ver_ihl=0x35)
        + struct.pack(">HHHH", 51820, 443, 30, 0)
    )

    o1 = parse_p4_packet_oracle(p1)
    o2 = parse_p4_packet_oracle(p2)
    o3 = parse_p4_packet_oracle(p3)
    o4 = parse_p4_packet_oracle(p4_bcast)
    o5 = parse_p4_packet_oracle(p5_mcast6)
    o6 = parse_p4_packet_oracle(p6_ebpf_mac)
    assert o1["ok"] and o1["parsed"] == ["ETH", "IPV4", "UDP"] and o1["hdr_len"] == 42 and o1["ipv4_csum_ok"]
    assert o2["ok"] and o2["parsed"] == ["ETH", "VLAN", "IPV6", "UDP", "QUIC_SHORT"] and o2["hdr_len"] == 79
    assert o3["ok"] and o3["parsed"] == ["ETH", "MPLS", "MPLS", "IPV6", "SRV6", "TCP"] and o3["hdr_len"] == 122
    assert o4["ok"] and o4["parsed"] == ["ETH", "IPV4", "TCP"] and o4["hdr_len"] == 54 and o4["ipv4_csum_ok"]
    assert o5["ok"] and o5["parsed"] == ["ETH", "IPV6", "UDP"] and o5["hdr_len"] == 62
    assert o6["ok"] and o6["parsed"] == ["ETH", "IPV4", "UDP"] and o6["hdr_len"] == 42 and o6["ipv4_csum_ok"]
    assert not parse_p4_packet_oracle(p_neg_trunc)["ok"]
    assert not parse_p4_packet_oracle(p_neg_bad_etype)["ok"]
    assert not parse_p4_packet_oracle(p_neg_bad_csum)["ok"]
    assert not parse_p4_packet_oracle(p_neg_bad_ihl)["ok"]

    # RFC 9669 eBPF XDP Filter/Redirect program + core ebpf_core_v1-compatible program
    # Core eBPF XDP filter: inspects EtherType[12..13], IPv4 proto[23], UDP dport[36..37] -> returns XDP_REDIRECT(4) if UDP:443, else XDP_DROP(1)/XDP_PASS(2)
    xdp_core = b"".join([
        ebpf_insn(0x69, 2, 1, off=12),              # 0: r2 = *(u16*)(pkt + 12) (BE EtherType in LE u16: 0x0008 for IPv4)
        ebpf_insn(0x55, 2, 0, off=5, imm=0x0008),   # 1: if r2 != 0x0008 -> 7 (XDP_PASS)
        ebpf_insn(0x71, 3, 1, off=23),              # 2: r3 = proto
        ebpf_insn(0x55, 3, 0, off=3, imm=17),       # 3: if r3 != 17 -> 7 (XDP_PASS)
        ebpf_insn(0x69, 4, 1, off=36),              # 4: r4 = udp dport (443 BE = 0xbb01)
        ebpf_insn(0x15, 4, 0, off=3, imm=0xBB01),   # 5: if r4 == 0xBB01 -> 9 (XDP_REDIRECT)
        ebpf_insn(0x05, 0, 0, off=4),               # 6: ja -> 11 (XDP_DROP)
        ebpf_insn(0xB7, 0, 0, imm=2),               # 7: r0 = XDP_PASS(2)
        ebpf_insn(0x95, 0, 0),                      # 8: exit
        ebpf_insn(0xB7, 0, 0, imm=4),               # 9: r0 = XDP_REDIRECT(4)
        ebpf_insn(0x95, 0, 0),                      # 10: exit
        ebpf_insn(0xB7, 0, 0, imm=1),               # 11: r0 = XDP_DROP(1)
        ebpf_insn(0x95, 0, 0),                      # 12: exit
    ])
    # Full RFC 9669 eBPF XDP program using SDIV64(off=1) + MOVSX8(off=8) on BOTH positive & negative (>=0x80) bytes
    # + 64-bit sign-extended XOR64_IMM (0xA7 imm=-1)!
    xdp_rfc9669 = b"".join([
        ebpf_insn(0x69, 2, 1, off=12),              # 0: r2 = *(u16*)(pkt + 12)
        ebpf_insn(0x55, 2, 0, off=14, imm=0x0008),  # 1: if r2 != 0x0008 -> 16 (XDP_PASS)
        ebpf_insn(0x71, 3, 1, off=22),              # 2: r3 = ttl (0x40 on p1, 0xFE on p6_ebpf_mac)
        ebpf_insn(0xBF, 5, 3, off=8),               # 3: RFC 9669 MOVSX8: r5 = sext8(ttl) (+64 on p1, -2 on p6)
        ebpf_insn(0x71, 7, 1, off=30),              # 4: r7 = dst_ip[0] (0xC0 = 192 >= 0x80 on p1 & p6!)
        ebpf_insn(0xBF, 8, 7, off=8),               # 5: RFC 9669 MOVSX8 (neg byte!): r8 = sext8(0xC0) = -64
        ebpf_insn(0x0F, 5, 8),                      # 6: r5 = sext8(ttl) + sext8(dst_ip[0]) (0 on p1, -66 on p6)
        ebpf_insn(0xB7, 6, 0, imm=-32),             # 7: r6 = -32
        ebpf_insn(0x37, 6, 0, off=1, imm=4),        # 8: RFC 9669 SDIV64: r6 = -32 / 4 = -8
        ebpf_insn(0x0F, 5, 6),                      # 9: r5 = r5 + (-8) (-8 on p1, -74 on p6)
        ebpf_insn(0xA7, 5, 0, imm=-1),              # 10: RFC 9669 XOR64 imm64(sext32(-1)): -8^-1=7, -74^-1=73
        ebpf_insn(0x15, 5, 0, off=2, imm=7),        # 11: if r5 == 7  -> 14 (XDP_REDIRECT)
        ebpf_insn(0x15, 5, 0, off=1, imm=73),       # 12: if r5 == 73 -> 14 (XDP_REDIRECT for ttl=0xFE)
        ebpf_insn(0x05, 0, 0, off=4),               # 13: mismatch -> 18 (XDP_DROP)
        ebpf_insn(0xB7, 0, 0, imm=4),               # 14: r0 = XDP_REDIRECT(4)
        ebpf_insn(0x95, 0, 0),                      # 15: exit
        ebpf_insn(0xB7, 0, 0, imm=2),               # 16: r0 = XDP_PASS(2)
        ebpf_insn(0x95, 0, 0),                      # 17: exit
        ebpf_insn(0xB7, 0, 0, imm=1),               # 18: r0 = XDP_DROP(1)
        ebpf_insn(0x95, 0, 0),                      # 19: exit
    ])

    # Unit self-check: RFC 9669 64-bit sign-extension of imm32 on OR64(0x47)/AND64(0x57)/XOR64(0xA7)
    alu64_sext_test = b"".join([
        ebpf_insn(0xB7, 0, 0, imm=0),               # r0 = 0
        ebpf_insn(0x47, 0, 0, imm=-16),             # r0 |= sext64(-16) -> 0xFFFFFFFFFFFFFFF0
        ebpf_insn(0x57, 0, 0, imm=-256),            # r0 &= sext64(-256) -> 0xFFFFFFFFFFFFFF00
        ebpf_insn(0xA7, 0, 0, imm=-1),              # r0 ^= sext64(-1) -> 0x00000000000000FF
        ebpf_insn(0x95, 0, 0),
    ])
    r_sext_chk, _ = exec_ebpf_xdp(alu64_sext_test, {0x1000: p1}, 0x1000)
    assert r_sext_chk == 0xFF, f"RFC 9669 ALU64 imm sign-extension broken: 0x{r_sext_chk:016x}"

    r_p1_core, _ = exec_ebpf_xdp(xdp_core, {0x1000: p1}, 0x1000)
    r_p2_core, _ = exec_ebpf_xdp(xdp_core, {0x1000: p2}, 0x1000)
    r_p1_rfc, _ = exec_ebpf_xdp(xdp_rfc9669, {0x1000: p1}, 0x1000)
    r_p2_rfc, _ = exec_ebpf_xdp(xdp_rfc9669, {0x1000: p2}, 0x1000)
    r_p6_rfc, _ = exec_ebpf_xdp(xdp_rfc9669, {0x1000: p6_ebpf_mac}, 0x1000)
    assert r_p1_core == 4 and r_p2_core == 2
    assert r_p1_rfc == 4 and r_p2_rfc == 2 and r_p6_rfc == 4

    return {
        "target_id": "T14",
        "mode_val": "0x19",
        "packets": {
            "pkt_eth_ipv4_udp": {"bytes": len(p1), "hdr_bytes": o1["hdr_len"], "hex": p1.hex(), "oracle": o1},
            "pkt_eth_vlan_ipv6_udp_quic": {"bytes": len(p2), "hdr_bytes": o2["hdr_len"], "hex": p2.hex(), "oracle": o2},
            "pkt_eth_mpls2_ipv6_srv6_tcp": {"bytes": len(p3), "hdr_bytes": o3["hdr_len"], "hex": p3.hex(), "oracle": o3},
            "pkt_eth_bcast_ipv4_tcp": {"bytes": len(p4_bcast), "hdr_bytes": o4["hdr_len"], "hex": p4_bcast.hex(), "oracle": o4},
            "pkt_eth_ipv6_mcast_udp": {"bytes": len(p5_mcast6), "hdr_bytes": o5["hdr_len"], "hex": p5_mcast6.hex(), "oracle": o5},
            "pkt_eth_ebpf_colliding_mac": {"bytes": len(p6_ebpf_mac), "hdr_bytes": o6["hdr_len"], "hex": p6_ebpf_mac.hex(), "oracle": o6},
        },
        "negative_controls": {
            "truncated_eth": {"hex": p_neg_trunc.hex(), "expected_status": "need_more"},
            "bad_ethertype": {"hex": p_neg_bad_etype.hex(), "expected_status": "reject"},
            "bad_ipv4_csum": {"hex": p_neg_bad_csum.hex(), "oracle_trap": "BAD_IPV4_CSUM"},
            "bad_ipv4_ihl": {"hex": p_neg_bad_ihl.hex(), "expected_status": "reject"},
        },
        "ebpf_programs": {
            "xdp_core_filter": {"bytes": len(xdp_core), "insn_count": len(xdp_core) // 8, "hex": xdp_core.hex(), "p1_action": r_p1_core, "p2_action": r_p2_core},
            "xdp_rfc9669_redirect": {
                "bytes": len(xdp_rfc9669),
                "insn_count": len(xdp_rfc9669) // 8,
                "hex": xdp_rfc9669.hex(),
                "p1_action": r_p1_rfc,
                "p2_action": r_p2_rfc,
                "p6_neg_ttl_action": r_p6_rfc,
                "neg_byte_movsx8_and_alu64_sext_verified": True,
            },
        },
        "golden_outputs": {
            "p1_hdr_len": o1["hdr_len"],
            "p2_hdr_len": o2["hdr_len"],
            "p3_hdr_len": o3["hdr_len"],
            "p4_bcast_hdr_len": o4["hdr_len"],
            "p5_mcast6_hdr_len": o5["hdr_len"],
            "p6_ebpf_mac_hdr_len": o6["hdr_len"],
            "xdp_p1_action": r_p1_rfc,
            "xdp_p2_action": r_p2_rfc,
            "xdp_p6_neg_ttl_action": r_p6_rfc,
        },
    }


if __name__ == "__main__":
    t13 = build_spirv_ml_corpus()
    t14 = build_p4_ebpf_corpus()
    print("T13 SPIRV:", t13["spirv_shader"]["bytes"], "B insns=", t13["spirv_shader"]["insn_count"], t13["golden_outputs"])
    print("T13 TOSA :", t13["ml_tosa_vlen256"]["bytes"], "B descs=", t13["ml_tosa_vlen256"]["desc_count"], t13["ml_tosa_vlen256"]["exec"])
    print("T14 P4   :", {k: (v["bytes"], v["hdr_bytes"]) for k, v in t14["packets"].items()}, t14["golden_outputs"])
    print("T14 eBPF :", {k: (v["bytes"], v["insn_count"]) for k, v in t14["ebpf_programs"].items()})
