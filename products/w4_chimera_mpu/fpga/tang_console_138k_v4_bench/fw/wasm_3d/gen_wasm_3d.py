#!/usr/bin/env python3
"""Generates REAL valid W3C WebAssembly 1.0 binaries (`render_3d.wasm` +
malicious security payloads), the R16 Castagnoli CRC-32C signed Chimera-Nano
LUT/TPL pack (`wasm_core_v1`), and verifies BIT-EXACT 3D frame rendering
against Node.js V8 (`wasm_3d_golden.js`).

Emits:
  * fw/wasm_3d/render_3d.wasm          -- Real W3C .wasm binary (passes WebAssembly.validate & V8)
  * fw/wasm_3d/attack_oob.wasm         -- Real W3C .wasm OOB store attack (I08 guard test)
  * fw/wasm_3d/attack_wrap64.wasm      -- 64-bit wrap-around attack payload (66-bit I08 guard test)
  * fw/wasm_3d/attack_dos_loop.wasm    -- Real W3C .wasm infinite-loop DoS (I16 WDT test)
  * fw/wasm_3d/wasm_payloads.h         -- C header with .wasm code blobs, init tables,
                                          R16 CRC-32C Chimera-Nano pack, and V8 golden CRCs
"""

from __future__ import annotations

import json
import math
import os
import struct
import subprocess
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))

# ============================================================================
# 1. Castagnoli CRC-32C (0x82F63B78, exact match to mosaic_chimera_nano_mcu_fe)
# ============================================================================
def crc32c_byte(crc: int, b: int) -> int:
    crc ^= (b & 0xFF)
    for _ in range(8):
        if crc & 1:
            crc = (crc >> 1) ^ 0x82F63B78
        else:
            crc >>= 1
    return crc & 0xFFFFFFFF


def crc32c_bytes(data: bytes) -> int:
    c = 0xFFFFFFFF
    for b in data:
        c = crc32c_byte(c, b)
    return (~c) & 0xFFFFFFFF


def crc32c_cfg_word(crc: int, op: int, idx: int, data: int) -> int:
    crc = crc32c_byte(crc, op & 0x3)
    crc = crc32c_byte(crc, idx & 0xFF)
    for i in range(8):
        crc = crc32c_byte(crc, (data >> (i * 8)) & 0xFF)
    return crc


# ============================================================================
# 2. W3C WebAssembly LEB128 & Binary Section Builders
# ============================================================================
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


def wasm_section(sec_id: int, payload: bytes) -> bytes:
    return bytes([sec_id]) + uleb128(len(payload)) + payload


def build_wasm_module(
    func_params: list[int],
    func_results: list[int],
    local_groups: list[tuple[int, int]],
    body_code: bytes,
    export_name: str = "render_frame",
    memory_pages: int = 1,
    memory64: bool = False,
) -> bytes:
    # Type section (id=1): 1 function signature
    sig = (
        bytes([0x60])
        + uleb128(len(func_params)) + bytes(func_params)
        + uleb128(len(func_results)) + bytes(func_results)
    )
    sec_type = wasm_section(1, uleb128(1) + sig)
    # Function section (id=3): 1 func of type 0
    sec_func = wasm_section(3, uleb128(1) + uleb128(0))
    # Memory section (id=5): 1 memory [min=max=memory_pages]
    mem_flags = 0x05 if memory64 else 0x01
    sec_mem = wasm_section(5, uleb128(1) + bytes([mem_flags]) + uleb128(memory_pages) + uleb128(memory_pages))
    # Export section (id=7): export "memory" + export_name
    exp0 = uleb128(6) + b"memory" + bytes([0x02]) + uleb128(0)
    en = export_name.encode("ascii")
    exp1 = uleb128(len(en)) + en + bytes([0x00]) + uleb128(0)
    sec_exp = wasm_section(7, uleb128(2) + exp0 + exp1)
    # Code section (id=10): 1 function body
    nonempty = [(cnt, ty) for (cnt, ty) in local_groups if cnt > 0]
    locals_hdr = uleb128(len(nonempty)) + b"".join(uleb128(cnt) + bytes([ty]) for (cnt, ty) in nonempty)
    fbody = locals_hdr + body_code
    sec_code = wasm_section(10, uleb128(1) + uleb128(len(fbody)) + fbody)
    return b"\x00asm\x01\x00\x00\x00" + sec_type + sec_func + sec_mem + sec_exp + sec_code


# ============================================================================
# 3. Linear Memory Static Tables (0xA000..0xA3FF: Sin LUT + 3D Meshes)
# ============================================================================
# Memory map inside 64 KiB Wasm Arena (linmem_base = 0x4004_0000):
#   0x0000..0x9FFF : 128 x 160 RGB565 Framebuffer (40,960 B; HUD=y 0..15, 3D=y 16..159)
#   0xA000..0xA1FF : 256 x int16 Q10 Sine LUT (sin(2*pi*i/256) * 1024)
#   0xA200..0xA3FF : Scene descriptors & vertex/triangle tables
#     Header at 0xA200 + scene*16: {num_verts(i32), num_tris(i32), vert_off(i32), tri_off(i32)}
#     Vertex (8 bytes each): {x(i16), y(i16), z(i16), pad(i16)}
#     Triangle (8 bytes each): {i0(u8), i1(u8), i2(u8), pad(u8), base_rgb565(u16), edge_rgb565(u16)}
#   0xA400..0xA7FF : Projected vertices (16 bytes each: {sx(i32), sy(i32), sz(i32), pad(i32)})
#   0xA800..0xF7FF : 128 x 160 8-bit Z-buffer (20,480 B)
#   0xF800..0xFFFF : Frame telemetry {drawn_pixels(i32), visible_tris(i32)}

def rgb565(r: int, g: int, b: int) -> int:
    return ((r & 0xF8) << 8) | ((g & 0xFC) << 3) | ((b & 0xF8) >> 3)


def build_scene_tables() -> bytes:
    buf = bytearray(0x400)  # 0xA000..0xA3FF (1024 bytes)

    # 1. Q10 Sine Table (256 x int16 @ 0xA000)
    for i in range(256):
        s = int(round(math.sin(2.0 * math.pi * i / 256.0) * 1024.0))
        struct.pack_into("<h", buf, i * 2, max(-32768, min(32767, s)))

    # Scene 0: 3D Cube (8 vertices, 12 triangles = 6 faces)
    # Using right-handed cube coordinates; winding chosen so outward normals give area > 0 in screen coords!
    s = 44
    cube_verts = [
        (-s, -s, -s), ( s, -s, -s), ( s,  s, -s), (-s,  s, -s),  # 0..3 back (-Z)
        (-s, -s,  s), ( s, -s,  s), ( s,  s,  s), (-s,  s,  s),  # 4..7 front (+Z)
    ]
    # Screen Y goes down (sy = 88 - ry*fov/z).
    # For front face (+Z, vertices 4,5,6,7): 4=(-,-), 5=(+,-), 6=(+,+), 7=(-,+).
    # In screen coords: 4=(L,B), 5=(R,B), 6=(R,T), 7=(L,T).
    # Cross (v1-v0)x(v2-v0) for (4,6,5): v1-v0=(+,-), v2-v0=(+,0) -> (+)*0 - (-)*(+) = >0!
    # Wait: let's check mathematically!
    #   4=(30,120), 5=(98,120), 6=(98,56), 7=(30,56)
    #   (4, 6, 5): dx1=68, dy1=-64, dx2=68, dy2=0 -> dx1*dy2 - dy1*dx2 = 0 - (-64*68) = +4352 > 0!
    #   (4, 7, 6): dx1=0, dy1=-64, dx2=68, dy2=-64 -> 0 - (-64*68) = +4352 > 0!
    # Let's generate consistent outward-normal winding automatically using 3D geometry!
    def orient_tris(verts: list[tuple[int, int, int]], raw_tris: list[tuple[int, int, int, int, int]]):
        out = []
        for (i0, i1, i2, col, ecol) in raw_tris:
            v0, v1, v2 = verts[i0], verts[i1], verts[i2]
            # Outward normal = (v1-v0) x (v2-v0); for convex polyhedron centered at 0, dot(n, v0+v1+v2) > 0
            ux, uy, uz = v1[0]-v0[0], v1[1]-v0[1], v1[2]-v0[2]
            wx, wy, wz = v2[0]-v0[0], v2[1]-v0[1], v2[2]-v0[2]
            nx = uy*wz - uz*wy
            ny = uz*wx - ux*wz
            nz = ux*wy - uy*wx
            cx, cy, cz = v0[0]+v1[0]+v2[0], v0[1]+v1[1]+v2[1], v0[2]+v1[2]+v2[2]
            # Remember screen sy = 88 - ry*fov/z flips Y! So in screen space, area > 0 corresponds
            # to 3D normal pointing TOWARDS viewer (-Z in our projection? Wait: z_dist = 320 + rz,
            # so SMALLER rz is CLOSER to viewer! That means viewer is at -Z looking towards +Z!).
            # Wait: check (4,6,5) with z=-s (closer) vs z=+s (farther):
            # In our projection: sx = 64 + rx*fov/(320+rz), sy = 88 - ry*fov/(320+rz).
            # Viewer is at rz = -320 looking along +Z!
            # A front face facing the viewer has outward normal (0, 0, -1), i.e. dot(n, c) > 0 means
            # n points away from origin -> for front face at z=-s, outward normal is (0,0,-1)!
            # Check vertices at z=-s: 0=(-s,-s,-s)->(L,B), 1=(+s,-s,-s)->(R,B), 2=(+s,+s,-s)->(R,T).
            # For (0,2,1): 3D (v2-v0)=(2s,2s,0), (v1-v0)=(2s,0,0) -> (v1-v0)x(v2-v0) in 3D:
            # u=(2s,2s,0), w=(2s,0,0) -> nz = 0 - 4s^2 < 0! Outward normal IS (0,0,-1) -> dot(n,c) > 0!
            # And in screen coords: (0,2,1) -> dx1=+2s, dy1=-2s, dx2=+2s, dy2=0 -> area = 0 - (-4s^2) = +4s^2 > 0!
            # Therefore dot(n, c) > 0 in 3D GUARANTEES screen area > 0 for every front-facing triangle!!
            if nx*cx + ny*cy + nz*cz < 0:
                i1, i2 = i2, i1
            out.append((i0, i1, i2, col, ecol))
        return out

    # Vibrant neon cyberpunk RGB565 face colors (6 faces of cube)
    c_cyan   = rgb565(  0, 210, 255)
    c_mag    = rgb565(255,  48, 190)
    c_emrld  = rgb565( 32, 240, 140)
    c_amber  = rgb565(255, 175,  32)
    c_cobalt = rgb565( 70, 115, 255)
    c_coral  = rgb565(255,  72,  88)
    e_white  = rgb565(235, 252, 255)
    e_cyan   = rgb565(120, 255, 255)

    cube_tris = orient_tris(cube_verts, [
        (0, 2, 1, c_cyan,   e_white), (0, 3, 2, c_cyan,   e_white),  # -Z
        (4, 5, 6, c_mag,    e_white), (4, 6, 7, c_mag,    e_white),  # +Z
        (0, 1, 5, c_emrld,  e_white), (0, 5, 4, c_emrld,  e_white),  # -Y
        (3, 7, 6, c_amber,  e_white), (3, 6, 2, c_amber,  e_white),  # +Y
        (0, 4, 7, c_cobalt, e_white), (0, 7, 3, c_cobalt, e_white),  # -X
        (1, 2, 6, c_coral,  e_white), (1, 6, 5, c_coral,  e_white),  # +X
    ])

    # Scene 1: 3D Octahedron (6 vertices, 8 triangles)
    r = 68
    octa_verts = [
        ( 0,  r,  0),  # 0 top
        ( 0, -r,  0),  # 1 bottom
        ( r,  0,  0),  # 2 +X
        (-r,  0,  0),  # 3 -X
        ( 0,  0,  r),  # 4 +Z
        ( 0,  0, -r),  # 5 -Z
    ]
    octa_tris = orient_tris(octa_verts, [
        (0, 2, 5, c_cyan,   e_white),
        (0, 5, 3, c_emrld,  e_white),
        (0, 3, 4, c_cobalt, e_white),
        (0, 4, 2, c_amber,  e_white),
        (1, 5, 2, c_mag,    e_cyan),
        (1, 3, 5, c_coral,  e_cyan),
        (1, 4, 3, c_amber,  e_cyan),
        (1, 2, 4, c_emrld,  e_cyan),
    ])

    # Scene 2: 3D Hexagonal Gem / Torus-Faceted Crystal (8 vertices, 12 triangles)
    gem_verts = [(0, 68, 0), (0, -68, 0)]
    for k in range(6):
        ang = 2.0 * math.pi * k / 6.0
        gem_verts.append((int(round(60 * math.cos(ang))), 14 if (k % 2 == 0) else -14, int(round(60 * math.sin(ang)))))
    gem_cols = [c_cyan, c_mag, c_emrld, c_amber, c_cobalt, c_coral]
    gem_raw = []
    for k in range(6):
        kn = (k + 1) % 6
        gem_raw.append((0, 2 + k, 2 + kn, gem_cols[k], e_white))
        gem_raw.append((1, 2 + kn, 2 + k, gem_cols[(k + 3) % 6], e_cyan))
    gem_tris = orient_tris(gem_verts, gem_raw)

    # Pack Scene Headers at 0xA200 (buf offset 0x200), data starting at 0xA240 (buf offset 0x240)
    scenes = [
        (cube_verts, cube_tris),
        (octa_verts, octa_tris),
        (gem_verts,  gem_tris),
    ]
    cursor = 0x240
    for idx, (verts, tris) in enumerate(scenes):
        vert_off = 0xA000 + cursor
        for (vx, vy, vz) in verts:
            struct.pack_into("<hhhh", buf, cursor, vx, vy, vz, 0)
            cursor += 8
        tri_off = 0xA000 + cursor
        for (i0, i1, i2, col, ecol) in tris:
            struct.pack_into("<BBBBHH", buf, cursor, i0, i1, i2, 0, col, ecol)
            cursor += 8
        struct.pack_into("<IIII", buf, 0x200 + idx * 16, len(verts), len(tris), vert_off, tri_off)

    assert cursor <= 0x400, f"Scene table overflow: {cursor} > 0x400"
    return bytes(buf)


# ============================================================================
# 4. Pure W3C WebAssembly 1.0 3D Renderer Assembler (`render_3d.wasm`)
# ============================================================================
class WasmBuilder:
    def __init__(self) -> None:
        self.b = bytearray()

    def op(self, *vals: int) -> None:
        for v in vals:
            self.b.append(v & 0xFF)

    def i32_const(self, v: int) -> None:
        self.b.append(0x41)
        self.b.extend(sleb128(v))

    def i64_const(self, v: int) -> None:
        self.b.append(0x42)
        self.b.extend(sleb128(v))

    def f32_const(self, v: float) -> None:
        self.b.append(0x43)
        self.b.extend(struct.pack("<f", v))

    def f32_load(self, off: int = 0) -> None:
        self.b.extend(bytes([0x2A, 0x02]) + uleb128(off))

    def f32_store(self, off: int = 0) -> None:
        self.b.extend(bytes([0x38, 0x02]) + uleb128(off))

    def f32_abs(self):              self.op(0x8B)
    def f32_neg(self):              self.op(0x8C)
    def f32_sqrt(self):             self.op(0x91)
    def f32_add(self):              self.op(0x92)
    def f32_sub(self):              self.op(0x93)
    def f32_mul(self):              self.op(0x94)
    def f32_div(self):              self.op(0x95)
    def f32_min(self):              self.op(0x96)
    def f32_max(self):              self.op(0x97)
    def f32_copysign(self):         self.op(0x98)
    def f32_lt(self):               self.op(0x5D)
    def f32_convert_i32_s(self):    self.op(0xB2)
    def i32_trunc_f32_s(self):      self.op(0xA8)
    def i32_reinterpret_f32(self):  self.op(0xBC)

    def lget(self, i: int) -> None:
        self.op(0x20, i)

    def lset(self, i: int) -> None:
        self.op(0x21, i)

    def ltee(self, i: int) -> None:
        self.op(0x22, i)

    def load32(self, off: int = 0) -> None:
        self.b.extend(bytes([0x28, 0x02]) + uleb128(off))

    def load16_s(self, off: int = 0) -> None:
        self.b.extend(bytes([0x2E, 0x01]) + uleb128(off))

    def load16_u(self, off: int = 0) -> None:
        self.b.extend(bytes([0x2F, 0x01]) + uleb128(off))

    def load8_u(self, off: int = 0) -> None:
        self.b.extend(bytes([0x2D, 0x00]) + uleb128(off))

    def store32(self, off: int = 0) -> None:
        self.b.extend(bytes([0x36, 0x02]) + uleb128(off))

    def store64(self, off: int = 0) -> None:
        self.b.extend(bytes([0x37, 0x03]) + uleb128(off))

    def store16(self, off: int = 0) -> None:
        self.b.extend(bytes([0x3B, 0x01]) + uleb128(off))

    def store8(self, off: int = 0) -> None:
        self.b.extend(bytes([0x3A, 0x00]) + uleb128(off))

    def loop(self) -> None:
        self.op(0x03, 0x40)

    def end(self) -> None:
        self.op(0x0B)

    def br(self, d: int = 0) -> None:
        self.op(0x0C, d)

    def br_if(self, d: int = 0) -> None:
        self.op(0x0D, d)

    def ret(self) -> None:
        self.op(0x0F)

    def drop(self) -> None:
        self.op(0x1A)

    def select(self) -> None:
        self.op(0x1B)

    # i32 ALU/CMP ops
    def add(self):   self.op(0x6A)
    def sub(self):   self.op(0x6B)
    def mul(self):   self.op(0x6C)
    def div_s(self): self.op(0x6D)
    def and_(self):  self.op(0x71)
    def or_(self):   self.op(0x72)
    def xor_(self):  self.op(0x73)
    def shl(self):   self.op(0x74)
    def shr_s(self): self.op(0x75)
    def shr_u(self): self.op(0x76)
    def eqz(self):   self.op(0x45)
    def eq(self):    self.op(0x46)
    def ne(self):    self.op(0x47)
    def lt_s(self):  self.op(0x48)
    def gt_s(self):  self.op(0x4A)
    def le_s(self):  self.op(0x4C)
    def ge_s(self):  self.op(0x4E)

    # W3C WebAssembly SIMD v128 (`0xFD` + ULEB128 sub-opcode)
    def simd(self, subop: int) -> None:
        self.b.append(0xFD)
        self.b.extend(uleb128(subop))

    def v128_load(self, off: int = 0) -> None:
        self.simd(0x00); self.b.append(0x04); self.b.extend(uleb128(off))

    def v128_store(self, off: int = 0) -> None:
        self.simd(0x0B); self.b.append(0x04); self.b.extend(uleb128(off))

    def i8x16_swizzle(self):            self.simd(0x0E)
    def i32x4_splat(self):              self.simd(0x11)
    def i32x4_extract_lane(self, l: int): self.simd(0x1B); self.b.append(l & 3)
    def i32x4_replace_lane(self, l: int): self.simd(0x1C); self.b.append(l & 3)
    def i32x4_gt_s(self):               self.simd(0x3B)
    def v128_xor(self):                 self.simd(0x51)
    def v128_bitselect(self):           self.simd(0x52)
    def i32x4_bitmask(self):            self.simd(0xA4)
    def i32x4_add(self):                self.simd(0xAE)
    def i32x4_sub(self):                self.simd(0xB1)
    def i32x4_mul(self):                self.simd(0xB5)
    def i32x4_min_s(self):              self.simd(0xB6)
    def i32x4_max_s(self):              self.simd(0xB8)


def build_render_3d_code() -> tuple[bytes, int]:
    """Build 100% valid W3C .wasm 3D renderer using pure structured loops & select.
    Function signature: (angle_y: i32, angle_x: i32, scene_id: i32, style: i32) -> i32
    Uses 28 locals (locals 0..31 total, fits directly in 32-entry hardware wlocals!).
    """
    w = WasmBuilder()

    # Parameters (locals 0..3)
    L_AY      = 0
    L_AX      = 1
    L_SCENE   = 2
    L_STYLE   = 3

    # Working locals (4..31 -> 28 extra locals!)
    L_SINY    = 4
    L_COSY    = 5
    L_SINX    = 6
    L_COSX    = 7
    L_PTR     = 8
    L_NV      = 9
    L_NT      = 10
    L_VOFF    = 11
    L_TOFF    = 12
    L_IDX     = 13
    L_X0      = 14
    L_Y0      = 15
    L_Z0      = 16
    L_X1      = 17
    L_Y1      = 18
    L_X2      = 19
    L_Y2      = 20
    L_AREA    = 21
    L_MINX    = 22
    L_MAXX    = 23
    L_MINY    = 24
    L_MAXY    = 25
    L_Y       = 26
    L_X       = 27
    L_TZ      = 28
    L_COL     = 29
    L_ECOL    = 30
    L_PIXCNT  = 31

    # ---- 0. Init drawn pixel counter = 0, clamp scene_id in {0,1,2} ----
    w.i32_const(0); w.lset(L_PIXCNT)
    w.lget(L_SCENE); w.i32_const(2); w.gt_s()
    # if scene > 2 -> 0 else scene (using select(0, scene, cond))
    w.lset(L_PTR)
    w.i32_const(0); w.lget(L_SCENE); w.lget(L_PTR); w.select(); w.lset(L_SCENE)

    # Load scene header @ 0xA200 + scene * 16
    w.lget(L_SCENE); w.i32_const(4); w.shl(); w.i32_const(0xA200); w.add(); w.lset(L_PTR)
    w.lget(L_PTR); w.load32(0);  w.lset(L_NV)
    w.lget(L_PTR); w.load32(4);  w.lset(L_NT)
    w.lget(L_PTR); w.load32(8);  w.lset(L_VOFF)
    w.lget(L_PTR); w.load32(12); w.lset(L_TOFF)

    # ---- 1. Clear 3D Viewport Framebuffer (y=16..159 -> 0x1000..0x9FFF, 32B/iter via i32.store) ----
    # Deep space navy RGB565 = 0x0024 -> packed 2 pixels = 0x0024_0024
    w.i32_const(0x1000); w.lset(L_PTR)
    w.i32_const(0x00240024); w.lset(L_COL)
    w.loop()
    w.lget(L_PTR); w.lget(L_COL); w.store32(0)
    w.lget(L_PTR); w.lget(L_COL); w.store32(4)
    w.lget(L_PTR); w.lget(L_COL); w.store32(8)
    w.lget(L_PTR); w.lget(L_COL); w.store32(12)
    w.lget(L_PTR); w.lget(L_COL); w.store32(16)
    w.lget(L_PTR); w.lget(L_COL); w.store32(20)
    w.lget(L_PTR); w.lget(L_COL); w.store32(24)
    w.lget(L_PTR); w.lget(L_COL); w.store32(28)
    w.lget(L_PTR); w.i32_const(32); w.add(); w.ltee(L_PTR)
    w.i32_const(0xA000); w.lt_s(); w.br_if(0)
    w.end()

    # Clear Z-Buffer (y=16..159 -> 0xB000..0xF7FF = 18,432 B, 32B/iter -> 576 iters!)
    w.i32_const(0xB000); w.lset(L_PTR)
    w.i32_const(0x7F7F7F7F); w.lset(L_COL)
    w.loop()
    w.lget(L_PTR); w.lget(L_COL); w.store32(0)
    w.lget(L_PTR); w.lget(L_COL); w.store32(4)
    w.lget(L_PTR); w.lget(L_COL); w.store32(8)
    w.lget(L_PTR); w.lget(L_COL); w.store32(12)
    w.lget(L_PTR); w.lget(L_COL); w.store32(16)
    w.lget(L_PTR); w.lget(L_COL); w.store32(20)
    w.lget(L_PTR); w.lget(L_COL); w.store32(24)
    w.lget(L_PTR); w.lget(L_COL); w.store32(28)
    w.lget(L_PTR); w.i32_const(32); w.add(); w.ltee(L_PTR)
    w.i32_const(0xF800); w.lt_s(); w.br_if(0)
    w.end()

    # ---- 2. Fetch sinY, cosY, sinX, cosX from Q10 LUT @ 0xA000 ----
    w.lget(L_AY); w.i32_const(255); w.and_(); w.i32_const(1); w.shl(); w.load16_s(0xA000); w.lset(L_SINY)
    w.lget(L_AY); w.i32_const(64);  w.add(); w.i32_const(255); w.and_(); w.i32_const(1); w.shl(); w.load16_s(0xA000); w.lset(L_COSY)
    w.lget(L_AX); w.i32_const(255); w.and_(); w.i32_const(1); w.shl(); w.load16_s(0xA000); w.lset(L_SINX)
    w.lget(L_AX); w.i32_const(64);  w.add(); w.i32_const(255); w.and_(); w.i32_const(1); w.shl(); w.load16_s(0xA000); w.lset(L_COSX)

    # ---- 3. 3D Vertex Transform & Perspective Projection Loop ----
    w.i32_const(0); w.lset(L_IDX)
    w.loop()
    # src_ptr = L_VOFF + idx*8
    w.lget(L_VOFF); w.lget(L_IDX); w.i32_const(3); w.shl(); w.add(); w.lset(L_PTR)
    w.lget(L_PTR); w.load16_s(0); w.lset(L_X0)  # vx
    w.lget(L_PTR); w.load16_s(2); w.lset(L_Y0)  # vy
    w.lget(L_PTR); w.load16_s(4); w.lset(L_Z0)  # vz

    # rx = (vx*cosY + vz*sinY) >> 10  (store in L_X1)
    w.lget(L_X0); w.lget(L_COSY); w.mul()
    w.lget(L_Z0); w.lget(L_SINY); w.mul()
    w.add(); w.i32_const(10); w.shr_s(); w.lset(L_X1)

    # rz1 = (vz*cosY - vx*sinY) >> 10 (store in L_Y1)
    w.lget(L_Z0); w.lget(L_COSY); w.mul()
    w.lget(L_X0); w.lget(L_SINY); w.mul()
    w.sub(); w.i32_const(10); w.shr_s(); w.lset(L_Y1)

    # ry = (vy*cosX - rz1*sinX) >> 10 (store in L_X2)
    w.lget(L_Y0); w.lget(L_COSX); w.mul()
    w.lget(L_Y1); w.lget(L_SINX); w.mul()
    w.sub(); w.i32_const(10); w.shr_s(); w.lset(L_X2)

    # rz = (vy*sinX + rz1*cosX) >> 10 (store in L_Y2)
    w.lget(L_Y0); w.lget(L_SINX); w.mul()
    w.lget(L_Y1); w.lget(L_COSX); w.mul()
    w.add(); w.i32_const(10); w.shr_s(); w.lset(L_Y2)

    # z_dist = 320 + rz (store in L_Z0)
    w.lget(L_Y2); w.i32_const(320); w.add(); w.lset(L_Z0)

    # dst_ptr = 0xA400 + idx*16
    w.lget(L_IDX); w.i32_const(4); w.shl(); w.i32_const(0xA400); w.add(); w.lset(L_PTR)

    # sx = 64 + (rx * 185) / z_dist
    w.lget(L_PTR)
    w.i32_const(64); w.lget(L_X1); w.i32_const(185); w.mul(); w.lget(L_Z0); w.div_s(); w.add()
    w.store32(0)

    # sy = 88 - (ry * 185) / z_dist
    w.lget(L_PTR)
    w.i32_const(88); w.lget(L_X2); w.i32_const(185); w.mul(); w.lget(L_Z0); w.div_s(); w.sub()
    w.store32(4)

    # sz = z_dist >> 2 (fits in 0..126)
    w.lget(L_PTR)
    w.lget(L_Z0); w.i32_const(2); w.shr_s()
    w.store32(8)

    w.lget(L_IDX); w.i32_const(1); w.add(); w.ltee(L_IDX)
    w.lget(L_NV); w.lt_s(); w.br_if(0)
    w.end()

    # ---- 4. Triangle Back-Face Culling, Flat Shading & Z-Buffered Rasterizer ----
    # Note: we store visible_tris count at 0xF804
    w.i32_const(0xF804); w.i32_const(0); w.store32(0)
    w.i32_const(0); w.lset(L_IDX)

    w.loop()  # Triangle loop (C-Stack depth = 1)
    # tri_ptr = L_TOFF + idx * 8
    w.lget(L_TOFF); w.lget(L_IDX); w.i32_const(3); w.shl(); w.add(); w.lset(L_PTR)
    # Load base_col, edge_col
    w.lget(L_PTR); w.load16_u(4); w.lset(L_COL)
    w.lget(L_PTR); w.load16_u(6); w.lset(L_ECOL)

    # Vertex 0 -> (L_X0, L_Y0, tz_accum in L_TZ)
    w.lget(L_PTR); w.load8_u(0); w.i32_const(4); w.shl(); w.i32_const(0xA400); w.add(); w.lset(L_Z0)
    w.lget(L_Z0); w.load32(0); w.lset(L_X0)
    w.lget(L_Z0); w.load32(4); w.lset(L_Y0)
    w.lget(L_Z0); w.load32(8); w.lset(L_TZ)

    # Vertex 1 -> (L_X1, L_Y1), tz += z1
    w.lget(L_PTR); w.load8_u(1); w.i32_const(4); w.shl(); w.i32_const(0xA400); w.add(); w.lset(L_Z0)
    w.lget(L_Z0); w.load32(0); w.lset(L_X1)
    w.lget(L_Z0); w.load32(4); w.lset(L_Y1)
    w.lget(L_TZ); w.lget(L_Z0); w.load32(8); w.add(); w.lset(L_TZ)

    # Vertex 2 -> (L_X2, L_Y2), tz = (tz + z2) * 85 >> 8
    w.lget(L_PTR); w.load8_u(2); w.i32_const(4); w.shl(); w.i32_const(0xA400); w.add(); w.lset(L_Z0)
    w.lget(L_Z0); w.load32(0); w.lset(L_X2)
    w.lget(L_Z0); w.load32(4); w.lset(L_Y2)
    w.lget(L_TZ); w.lget(L_Z0); w.load32(8); w.add(); w.i32_const(85); w.mul(); w.i32_const(8); w.shr_s(); w.lset(L_TZ)

    # Signed 2D area = (x1 - x0)*(y2 - y0) - (y1 - y0)*(x2 - x0)
    w.lget(L_X1); w.lget(L_X0); w.sub()
    w.lget(L_Y2); w.lget(L_Y0); w.sub()
    w.mul()
    w.lget(L_Y1); w.lget(L_Y0); w.sub()
    w.lget(L_X2); w.lget(L_X0); w.sub()
    w.mul()
    w.sub(); w.lset(L_AREA)

    # Back-face culling fast-skip:
    # Advance idx now if area <= 0 AND idx+1 < nt -> br_if 0 immediately!
    # Check: skip = (area <= 0)
    # Wait: keep L_IDX clean! Only increment L_IDX when skipping!
    # Use L_Z0 = (area <= 0)
    w.lget(L_AREA); w.i32_const(0); w.le_s(); w.lset(L_Z0)
    # If L_Z0 && (L_IDX + 1 < L_NT): L_IDX += 1; br_if 0!
    # Do: L_IDX = select(L_IDX + 1, L_IDX, L_Z0 & (L_IDX + 1 < L_NT))
    w.lget(L_Z0)
    w.lget(L_IDX); w.i32_const(1); w.add(); w.lget(L_NT); w.lt_s()
    w.and_(); w.lset(L_PTR)  # L_PTR = can_fast_skip
    w.lget(L_IDX); w.i32_const(1); w.add()
    w.lget(L_IDX)
    w.lget(L_PTR); w.select(); w.lset(L_IDX)
    w.lget(L_PTR); w.br_if(0)

    # If still culled (only possible on final triangle idx == nt-1 with area <= 0), return cleanly!
    # Wait: if L_Z0 == 1 here, we're on the last triangle and it's culled -> skip drawing by
    # setting min_x = 0, max_x = 0, min_y = 16, max_y = 16 and keeping L_AREA <= 0 (so inside test fails!)
    # Otherwise increment visible_tris!
    w.i32_const(0xF804)
    w.i32_const(0xF804); w.load32(0)
    w.lget(L_Z0); w.eqz(); w.add()
    w.store32(0)

    # Compute screen bounding box [minx..maxx] x [miny..maxy]
    # minx = min(x0, min(x1, x2)) clamped >= 2
    w.lget(L_X1); w.lget(L_X2); w.lget(L_X1); w.lget(L_X2); w.lt_s(); w.select(); w.lset(L_MINX)
    w.lget(L_X0); w.lget(L_MINX); w.lget(L_X0); w.lget(L_MINX); w.lt_s(); w.select(); w.lset(L_MINX)
    w.i32_const(2); w.lget(L_MINX); w.lget(L_MINX); w.i32_const(2); w.lt_s(); w.select(); w.lset(L_MINX)

    # maxx = max(x0, max(x1, x2)) clamped <= 125
    w.lget(L_X1); w.lget(L_X2); w.lget(L_X1); w.lget(L_X2); w.gt_s(); w.select(); w.lset(L_MAXX)
    w.lget(L_X0); w.lget(L_MAXX); w.lget(L_X0); w.lget(L_MAXX); w.gt_s(); w.select(); w.lset(L_MAXX)
    w.i32_const(125); w.lget(L_MAXX); w.lget(L_MAXX); w.i32_const(125); w.gt_s(); w.select(); w.lset(L_MAXX)

    # miny = min(y0, min(y1, y2)) clamped >= 18
    w.lget(L_Y1); w.lget(L_Y2); w.lget(L_Y1); w.lget(L_Y2); w.lt_s(); w.select(); w.lset(L_MINY)
    w.lget(L_Y0); w.lget(L_MINY); w.lget(L_Y0); w.lget(L_MINY); w.lt_s(); w.select(); w.lset(L_MINY)
    w.i32_const(18); w.lget(L_MINY); w.lget(L_MINY); w.i32_const(18); w.lt_s(); w.select(); w.lset(L_MINY)

    # maxy = max(y0, max(y1, y2)) clamped <= 157
    w.lget(L_Y1); w.lget(L_Y2); w.lget(L_Y1); w.lget(L_Y2); w.gt_s(); w.select(); w.lset(L_MAXY)
    w.lget(L_Y0); w.lget(L_MAXY); w.lget(L_Y0); w.lget(L_MAXY); w.gt_s(); w.select(); w.lset(L_MAXY)
    w.i32_const(157); w.lget(L_MAXY); w.lget(L_MAXY); w.i32_const(157); w.gt_s(); w.select(); w.lset(L_MAXY)

    # If culled (L_Z0 == 1), collapse bbox to 1x1 so loop exits in 1 no-op step
    w.lget(L_MINX); w.lget(L_MAXX); w.lget(L_Z0); w.select(); w.lset(L_MAXX)
    w.lget(L_MINY); w.lget(L_MAXY); w.lget(L_Z0); w.select(); w.lset(L_MAXY)

    # Flat Lambertian shading modulation: dim slightly when area < 1400 (steep angle)
    # RGB565 half-brightness = (col >> 1) & 0x7BEF; 3/4 = half + ((col >> 2) & 0x39E7)
    w.lget(L_COL); w.i32_const(1); w.shr_u(); w.i32_const(0x7BEF); w.and_()
    w.lget(L_COL); w.i32_const(2); w.shr_u(); w.i32_const(0x39E7); w.and_(); w.add()
    w.lget(L_COL)
    w.lget(L_AREA); w.i32_const(1400); w.lt_s(); w.select(); w.lset(L_COL)

    # Store edge threshold = area >> 4 and incremental edge steps in scratch 0xF808..0xF824
    #   0xF808: edge_thr = area >> 4
    #   0xF80C: sx0 = y0 - y1  (dE0/dx)
    #   0xF810: sx1 = y1 - y2  (dE1/dx)
    #   0xF814: sx2 = y2 - y0  (dE2/dx)
    #   0xF818: sy0 = x1 - x0  (dE0/dy)
    #   0xF81C: sy1 = x2 - x1  (dE1/dy)
    #   0xF820: sy2 = x0 - x2  (dE2/dy)
    #   0xF824..0xF82C: row-start e0_row, e1_row, e2_row
    w.i32_const(0xF808); w.lget(L_AREA); w.i32_const(4); w.shr_s(); w.store32(0)
    w.i32_const(0xF80C); w.lget(L_Y0); w.lget(L_Y1); w.sub(); w.store32(0)
    w.i32_const(0xF810); w.lget(L_Y1); w.lget(L_Y2); w.sub(); w.store32(0)
    w.i32_const(0xF814); w.lget(L_Y2); w.lget(L_Y0); w.sub(); w.store32(0)
    w.i32_const(0xF818); w.lget(L_X1); w.lget(L_X0); w.sub(); w.store32(0)
    w.i32_const(0xF81C); w.lget(L_X2); w.lget(L_X1); w.sub(); w.store32(0)
    w.i32_const(0xF820); w.lget(L_X0); w.lget(L_X2); w.sub(); w.store32(0)

    # Compute initial e0, e1, e2 at (minx, miny) ONCE per triangle!
    w.i32_const(0xF824)
    w.i32_const(0xF818); w.load32(0); w.lget(L_MINY); w.lget(L_Y0); w.sub(); w.mul()
    w.i32_const(0xF80C); w.load32(0); w.lget(L_MINX); w.lget(L_X0); w.sub(); w.mul()
    w.add(); w.store32(0)

    w.i32_const(0xF828)
    w.i32_const(0xF81C); w.load32(0); w.lget(L_MINY); w.lget(L_Y1); w.sub(); w.mul()
    w.i32_const(0xF810); w.load32(0); w.lget(L_MINX); w.lget(L_X1); w.sub(); w.mul()
    w.add(); w.store32(0)

    w.i32_const(0xF82C)
    w.i32_const(0xF820); w.load32(0); w.lget(L_MINY); w.lget(L_Y2); w.sub(); w.mul()
    w.i32_const(0xF814); w.load32(0); w.lget(L_MINX); w.lget(L_X2); w.sub(); w.mul()
    w.add(); w.store32(0)

    # Reuse L_SINY..L_COSX (free after vertex transform!) for e0, e1, e2, paddr!
    L_E0 = L_SINY
    L_E1 = L_COSY
    L_E2 = L_SINX
    L_PADDR = L_COSX

    # Load sx0, sx1, sx2, edge_thr into now-free hardware locals L_X0..L_Y1 (0 scratch loads in X loop!)
    L_SX0  = L_X0
    L_SX1  = L_Y0
    L_SX2  = L_X1
    L_ETHR = L_Y1
    L_OLDZ = L_X2
    L_EDGE = L_Y2

    w.i32_const(0xF80C); w.load32(0); w.lset(L_SX0)
    w.i32_const(0xF810); w.load32(0); w.lset(L_SX1)
    w.i32_const(0xF814); w.load32(0); w.lset(L_SX2)
    w.i32_const(0xF808); w.load32(0); w.lset(L_ETHR)

    # Scanline Y Loop (C-Stack depth = 2)
    w.lget(L_MINY); w.lset(L_Y)
    w.loop()
    # Pre-decrement by 1 step so X loop starts cleanly at top with step -> fast-skip!
    w.lget(L_MINX); w.i32_const(1); w.sub(); w.lset(L_X)
    w.i32_const(0xF824); w.load32(0); w.lget(L_SX0); w.sub(); w.lset(L_E0)
    w.i32_const(0xF828); w.load32(0); w.lget(L_SX1); w.sub(); w.lset(L_E1)
    w.i32_const(0xF82C); w.load32(0); w.lget(L_SX2); w.sub(); w.lset(L_E2)
    w.lget(L_Y); w.i32_const(7); w.shl(); w.lget(L_MINX); w.add(); w.i32_const(1); w.sub(); w.lset(L_PADDR)

    # Pixel X Loop (C-Stack depth = 3) — 0 multiplies, 0 scratch loads, fast-skip outside!
    w.loop()
    w.lget(L_X);     w.i32_const(1); w.add(); w.lset(L_X)
    w.lget(L_E0);    w.lget(L_SX0);  w.add(); w.lset(L_E0)
    w.lget(L_E1);    w.lget(L_SX1);  w.add(); w.lset(L_E1)
    w.lget(L_E2);    w.lget(L_SX2);  w.add(); w.lset(L_E2)
    w.lget(L_PADDR); w.i32_const(1); w.add(); w.lset(L_PADDR)

    # inside = ((e0 | e1 | e2) >= 0) & (area > 0)
    w.lget(L_E0); w.lget(L_E1); w.or_(); w.lget(L_E2); w.or_()
    w.i32_const(0); w.ge_s()
    w.lget(L_AREA); w.i32_const(0); w.gt_s()
    w.and_(); w.ltee(L_PTR)

    # Fast-skip outside pixels when (x < maxx): 0 DDR3 ops!
    w.eqz()
    w.lget(L_X); w.lget(L_MAXX); w.lt_s()
    w.and_(); w.br_if(0)

    # is_edge = (e0 < edge_thr) | (e1 < edge_thr) | (e2 < edge_thr)
    w.lget(L_E0); w.lget(L_ETHR); w.lt_s()
    w.lget(L_E1); w.lget(L_ETHR); w.lt_s(); w.or_()
    w.lget(L_E2); w.lget(L_ETHR); w.lt_s(); w.or_()
    w.ltee(L_EDGE)

    # draw_mask = inside & ((style == 0) | is_edge)
    w.lget(L_STYLE); w.eqz(); w.or_()
    w.lget(L_PTR); w.and_(); w.lset(L_PTR)

    # Single Z-buffer load: old_z = zbuf[paddr]; write_en = draw_mask & (tz < old_z)
    w.lget(L_PADDR); w.load8_u(0xA800); w.ltee(L_OLDZ)
    w.lget(L_TZ); w.gt_s()  # old_z > tz <=> tz < old_z
    w.lget(L_PTR); w.and_(); w.lset(L_PTR)

    # Update Z-buffer: zbuf[paddr] = select(tz, old_z, write_en)
    w.lget(L_PADDR)
    w.lget(L_TZ); w.lget(L_OLDZ); w.lget(L_PTR); w.select()
    w.store8(0xA800)

    # Update Framebuffer: fb[paddr*2] = select(select(ecol, col, is_edge), old_pix, write_en)
    w.lget(L_PADDR); w.i32_const(1); w.shl(); w.ltee(L_Z0)
    w.lget(L_ECOL); w.lget(L_COL); w.lget(L_EDGE); w.select()
    w.lget(L_Z0); w.load16_u(0)
    w.lget(L_PTR); w.select()
    w.store16(0)

    # drawn_pixels += write_en
    w.lget(L_PIXCNT); w.lget(L_PTR); w.add(); w.lset(L_PIXCNT)

    # if x < max_x br_if 0
    w.lget(L_X); w.lget(L_MAXX); w.lt_s(); w.br_if(0)
    w.end()  # End X loop (C-Stack depth 3 -> 2)

    # Advance row-start edges for y + 1
    w.i32_const(0xF824); w.i32_const(0xF824); w.load32(0); w.i32_const(0xF818); w.load32(0); w.add(); w.store32(0)
    w.i32_const(0xF828); w.i32_const(0xF828); w.load32(0); w.i32_const(0xF81C); w.load32(0); w.add(); w.store32(0)
    w.i32_const(0xF82C); w.i32_const(0xF82C); w.load32(0); w.i32_const(0xF820); w.load32(0); w.add(); w.store32(0)

    # y += 1; if y <= max_y br_if 0
    w.lget(L_Y); w.i32_const(1); w.add(); w.ltee(L_Y)
    w.lget(L_MAXY); w.le_s(); w.br_if(0)
    w.end()  # End Y loop (C-Stack depth 2 -> 1)

    # idx += 1; if idx < num_tris br_if 0
    w.lget(L_IDX); w.i32_const(1); w.add(); w.ltee(L_IDX)
    w.lget(L_NT); w.lt_s(); w.br_if(0)
    w.end()  # End Triangle loop (C-Stack depth 1 -> 0)

    # Store drawn_pixels at 0xF800 and return it!
    w.i32_const(0xF800); w.lget(L_PIXCNT); w.store32(0)
    w.lget(L_PIXCNT)
    w.ret()
    w.end()  # Function end

    return bytes(w.b), 28


def build_attack_oob_code() -> bytes:
    """Real W3C .wasm payload attempting out-of-bounds store at 0x10000 (RTOS Canary!)."""
    w = WasmBuilder()
    w.i32_const(0x10000)      # Right past 64 KiB linmem_limit -> targets 0x4005_0000!
    w.i32_const(0xDEADBEEF - (1 << 32))
    w.store32(0)
    w.i32_const(0xBAD1)       # Must NEVER be reached!
    w.ret()
    w.end()
    return bytes(w.b)


def build_attack_wrap64_code() -> bytes:
    """64-bit linear-memory wrap-around attack: eff=0xFFFF_FFFF_FFFF_FFF8, static=8, sz=8!
    Naive 64-bit check wraps to 0x0000_0000_0000_0008 < 0x10000; Chimera-Nano's 66-bit
    I08 guard catches 0x1_0000_0000_0000_0008 > 0x10000 and traps cleanly!
    """
    w = WasmBuilder()
    w.i64_const(-8)                 # 0xFFFF_FFFF_FFFF_FFF8 (1-byte SLEB128: 0x78)
    w.i64_const(-0x123456)          # 0xFFFF_FFFF_FFED_CBAA (4-byte SLEB128 poison value)
    w.store64(8)                    # static_off = 8, sz = 8 -> 64-bit wrap!
    w.i32_const(0xBAD2)             # Must NEVER be reached!
    w.ret()
    w.end()
    return bytes(w.b)


def build_attack_dos_loop_code() -> bytes:
    """Real W3C .wasm infinite-loop DoS payload (preempted by hardware I16 WDT)."""
    w = WasmBuilder()
    w.loop()
    w.i32_const(1)
    w.br_if(0)
    w.end()
    w.i32_const(0xBAD3)
    w.ret()
    w.end()
    return bytes(w.b)


def build_attack_wrap32_code() -> bytes:
    """Standard W3C memory32 wrap-around attack (0xFFFFFFF8 + offset=16 -> traps in wasm3 & I08)."""
    w = WasmBuilder()
    w.i32_const(-8)
    w.i32_const(0xDEAD1234 - (1 << 32))
    w.store32(16)
    w.i32_const(0xBAD4)
    w.ret()
    w.end()
    return bytes(w.b)


def build_attack_call_indirect_module() -> tuple[bytes, bytes]:
    """Security Attack #4 (W^X / Control-Flow Injection):
    Valid W3C .wasm module with 1-entry funcref table [func0: (i32)->i32].
    Exports `attack_cfi() -> i32` which:
      1) Writes forged RV64/Wasm shellcode bytes into linear memory @ 0x0100,
      2) Invokes `call_indirect (type 0) (table 0)` with mismatched/OOB table index 99!
    Both real `wasm3` and Chimera-Nano HW CFI (`itbl_mem` bounds+type check -> EXC_CHIM_CALL_TRAP)
    MUST trap cleanly before returning 0xBAD5, with CANARY_CORRUPT == 0!
    """
    # Type 0: (i32) -> (i32); Type 1: () -> (i32)
    sig0 = bytes([0x60, 0x01, 0x7F, 0x01, 0x7F])
    sig1 = bytes([0x60, 0x00, 0x01, 0x7F])
    sec_type = wasm_section(1, uleb128(2) + sig0 + sig1)
    # Func 0: type 0 (safe target); Func 1: type 1 (attack_cfi)
    sec_func = wasm_section(3, uleb128(2) + uleb128(0) + uleb128(1))
    # Table section (id=4): 1 funcref table min=1 max=1
    sec_tbl = wasm_section(4, uleb128(1) + bytes([0x70, 0x01, 0x01, 0x01]))
    # Memory section (id=5): 1 page
    sec_mem = wasm_section(5, uleb128(1) + bytes([0x01, 0x01, 0x01]))
    # Export section (id=7): memory + attack_cfi (func 1)
    exp0 = uleb128(6) + b"memory" + bytes([0x02, 0x00])
    exp1 = uleb128(10) + b"attack_cfi" + bytes([0x00, 0x01])
    sec_exp = wasm_section(7, uleb128(2) + exp0 + exp1)
    # Element section (id=9): table 0 offset 0 -> [func 0]
    elem0 = bytes([0x00, 0x41, 0x00, 0x0B]) + uleb128(1) + uleb128(0)
    sec_elem = wasm_section(9, uleb128(1) + elem0)
    # Func 0 body: local.get 0; i32.const 1; i32.add; end
    f0_body = bytes([0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B])
    # Func 1 body: store forged shellcode at 0x100, then call_indirect(type=0, tbl=0) with arg=0x41, idx=99!
    w = WasmBuilder()
    w.i32_const(0x100)
    w.i32_const(0x1337C0DE)
    w.store32(0)
    w.i32_const(0x41)       # arg for type 0
    w.i32_const(99)         # OOB/forged table index!
    w.b.extend(bytes([0x11, 0x00, 0x00]))  # call_indirect type=0 table=0
    w.drop()
    w.i32_const(0xBAD5)     # Must NEVER be reached!
    w.ret()
    w.end()
    code_cfi = bytes(w.b)
    f1_body = bytes([0x00]) + code_cfi
    sec_code = wasm_section(10, uleb128(2) + uleb128(len(f0_body)) + f0_body + uleb128(len(f1_body)) + f1_body)
    mod_cfi = b"\x00asm\x01\x00\x00\x00" + sec_type + sec_func + sec_tbl + sec_mem + sec_exp + sec_elem + sec_code
    return mod_cfi, code_cfi


def build_attack_malformed_module() -> tuple[bytes, bytes]:
    """Security Attack #5 (Malformed / Illegal Bytecode Injection):
    Contains illegal opcode 0xFE + truncated body!
    `wasm3` MUST reject at parse/compile; Chimera-Nano HW MUST trap immediately on 0xFE (EXC_CHIM_UNKNOWN_OP)!
    """
    bad_code = bytes([0x41, 0x2A, 0xFE, 0xFF, 0x0B])
    bad_mod = build_wasm_module([], [0x7F], [], bad_code, "attack_bad", 1, False)
    return bad_mod, bad_code


def build_vec_simd_v128_code() -> tuple[bytes, int]:
    """Real W3C Wasm v128 SIMD 4-wide i32x4 vector kernel:
    For rounds iterations, for i in 0..127 (32 x i32x4 vectors):
      c[i] = ((a[i] * b[i]) + bias) ^ (a[i] - b[i])
      acc += c[i]
    Returns 32-bit sum across all 4 accumulator lanes (verified bit-exact vs V8!).
    Locals: 0=rounds(i32), 1=bias(i32), 2=r(i32), 3=off(i32), 4=sum(i32),
            5=v_bias(v128), 6=v_acc(v128), 7=v_a(v128), 8=v_b(v128), 9=v_c(v128).
    """
    w = WasmBuilder()
    L_ROUNDS, L_BIAS, L_R, L_OFF, L_SUM = 0, 1, 2, 3, 4
    L_VBIAS, L_VACC, L_VA, L_VB, L_VC = 5, 6, 7, 8, 9

    w.lget(L_BIAS); w.i32x4_splat(); w.lset(L_VBIAS)
    w.i32_const(0); w.i32x4_splat(); w.lset(L_VACC)
    w.i32_const(0); w.lset(L_R)
    w.loop()
    w.i32_const(0); w.lset(L_OFF)
    w.loop()
    # v_a = v128.load(off + 0xB000), v_b = v128.load(off + 0xB200)
    w.lget(L_OFF); w.v128_load(0xB000); w.lset(L_VA)
    w.lget(L_OFF); w.v128_load(0xB200); w.lset(L_VB)
    # v_c = ((v_a * v_b) + v_bias) ^ (v_a - v_b)
    w.lget(L_VA); w.lget(L_VB); w.i32x4_mul()
    w.lget(L_VBIAS); w.i32x4_add()
    w.lget(L_VA); w.lget(L_VB); w.i32x4_sub()
    w.v128_xor(); w.lset(L_VC)
    # v128.store(off + 0xB400, v_c)
    w.lget(L_OFF); w.lget(L_VC); w.v128_store(0xB400)
    # v_acc += v_c
    w.lget(L_VACC); w.lget(L_VC); w.i32x4_add(); w.lset(L_VACC)
    # off += 16; if off < 512 br_if 0
    w.lget(L_OFF); w.i32_const(16); w.add(); w.ltee(L_OFF)
    w.i32_const(512); w.lt_s(); w.br_if(0)
    w.end()
    # r += 1; if r < rounds br_if 0
    w.lget(L_R); w.i32_const(1); w.add(); w.ltee(L_R)
    w.lget(L_ROUNDS); w.lt_s(); w.br_if(0)
    w.end()
    # Horizontal reduction of 4 i32 lanes via extract_lane 0..3
    w.lget(L_VACC); w.i32x4_extract_lane(0)
    w.lget(L_VACC); w.i32x4_extract_lane(1); w.add()
    w.lget(L_VACC); w.i32x4_extract_lane(2); w.add()
    w.lget(L_VACC); w.i32x4_extract_lane(3); w.add()
    w.ltee(L_SUM)
    w.ret()
    w.end()
    return bytes(w.b), 0x03E0  # bits 5..9 are v128 locals!


def build_vec_scalar_code() -> bytes:
    """Exact scalar W3C Wasm equivalent of build_vec_simd_v128_code() for fair apples-to-apples bench!"""
    w = WasmBuilder()
    L_ROUNDS, L_BIAS, L_R, L_OFF, L_ACC, L_A, L_B, L_C = 0, 1, 2, 3, 4, 5, 6, 7
    w.i32_const(0); w.lset(L_ACC)
    w.i32_const(0); w.lset(L_R)
    w.loop()
    w.i32_const(0); w.lset(L_OFF)
    w.loop()
    w.lget(L_OFF); w.load32(0xB000); w.lset(L_A)
    w.lget(L_OFF); w.load32(0xB200); w.lset(L_B)
    w.lget(L_A); w.lget(L_B); w.mul(); w.lget(L_BIAS); w.add()
    w.lget(L_A); w.lget(L_B); w.sub(); w.xor_(); w.lset(L_C)
    w.lget(L_OFF); w.lget(L_C); w.store32(0xB400)
    w.lget(L_ACC); w.lget(L_C); w.add(); w.lset(L_ACC)
    w.lget(L_OFF); w.i32_const(4); w.add(); w.ltee(L_OFF)
    w.i32_const(512); w.lt_s(); w.br_if(0)
    w.end()
    w.lget(L_R); w.i32_const(1); w.add(); w.ltee(L_R)
    w.lget(L_ROUNDS); w.lt_s(); w.br_if(0)
    w.end()
    w.lget(L_ACC)
    w.ret()
    w.end()
    return bytes(w.b)


def build_vec_v128_ops_test_code() -> tuple[bytes, int]:
    """Comprehensive W3C Wasm v128 feature verifier exercising splat, replace_lane,
    bitselect, i8x16.swizzle, min_s, max_s, gt_s, bitmask, extract_lane (bit-exact vs V8!).
    Locals: 0=seed(i32), 1=v0(v128), 2=v1(v128), 3=vmask(v128), 4=vidx(v128).
    """
    w = WasmBuilder()
    L_SEED, L_V0, L_V1, L_VM, L_VI = 0, 1, 2, 3, 4
    # v0 = [seed, seed+10, -seed, seed*3]
    w.lget(L_SEED); w.i32x4_splat()
    w.lget(L_SEED); w.i32_const(10); w.add(); w.i32x4_replace_lane(1)
    w.i32_const(0); w.lget(L_SEED); w.sub(); w.i32x4_replace_lane(2)
    w.lget(L_SEED); w.i32_const(3); w.mul(); w.i32x4_replace_lane(3)
    w.lset(L_V0)
    # v1 = v128.load(0xB000)
    w.i32_const(0); w.v128_load(0xB000); w.lset(L_V1)
    # vmask = (v0 > v1)
    w.lget(L_V0); w.lget(L_V1); w.i32x4_gt_s(); w.lset(L_VM)
    # v_sel = bitselect(max_s(v0, v1), min_s(v0, v1), vmask)
    w.lget(L_V0); w.lget(L_V1); w.i32x4_max_s()
    w.lget(L_V0); w.lget(L_V1); w.i32x4_min_s()
    w.lget(L_VM); w.v128_bitselect(); w.lset(L_V0)
    # swizzle bytes using index vector loaded at 0xB200 (0..15 pattern)
    w.i32_const(0x03020100); w.i32x4_splat()
    w.i32_const(0x07060504); w.i32x4_replace_lane(1)
    w.i32_const(0x0B0A0908); w.i32x4_replace_lane(2)
    w.i32_const(0x0F0E0D0C); w.i32x4_replace_lane(3)
    w.lset(L_VI)
    w.lget(L_V0); w.lget(L_VI); w.i8x16_swizzle(); w.lset(L_V0)
    # Combine all 4 lanes + bitmask(vmask) into scalar digest!
    w.lget(L_V0); w.i32x4_extract_lane(0)
    w.lget(L_V0); w.i32x4_extract_lane(1); w.xor_()
    w.lget(L_V0); w.i32x4_extract_lane(2); w.add()
    w.lget(L_V0); w.i32x4_extract_lane(3); w.xor_()
    w.lget(L_VM); w.i32x4_bitmask(); w.i32_const(16); w.shl(); w.xor_()
    w.ret()
    w.end()
    return bytes(w.b), 0x001E  # bits 1..4 are v128 locals!


def build_wasm_f32_dot_code() -> bytes:
    """Real W3C Wasm 1.0 hardware FP32 dot-product + transcendentals verifier (`f32_dot(n: i32) -> i32`).
    Exercises f32.const, f32.load/store, f32.convert_i32_s, f32.mul/add/sub/div/sqrt,
    f32.abs/neg/min/max/copysign/lt, i32.reinterpret_f32 on shared Disaggregated FP Lane 0 + DivSqrt!
    Locals: 0=n(i32), 1=i(i32), 2=acc(f32), 3=a(f32), 4=b(f32).
    """
    w = WasmBuilder()
    L_N, L_I, L_ACC, L_A, L_B = 0, 1, 2, 3, 4
    w.i32_const(0); w.lset(L_I)
    w.f32_const(0.0); w.lset(L_ACC)
    w.loop()
    # a = f32.convert_i32_s(i*3 - 11) * 0.25f; store/reload through linear memory @ 0xB800 + i*4
    w.lget(L_I); w.i32_const(2); w.shl()
    w.lget(L_I); w.i32_const(3); w.mul(); w.i32_const(11); w.sub(); w.f32_convert_i32_s()
    w.f32_const(0.25); w.f32_mul()
    w.f32_store(0xB800)
    w.lget(L_I); w.i32_const(2); w.shl(); w.f32_load(0xB800); w.lset(L_A)
    # b = f32.convert_i32_s(i*5 + 7) * 0.125f
    w.lget(L_I); w.i32_const(5); w.mul(); w.i32_const(7); w.add(); w.f32_convert_i32_s()
    w.f32_const(0.125); w.f32_mul(); w.lset(L_B)
    # acc += a * b + min(a, b) * 0.0625f
    w.lget(L_ACC)
    w.lget(L_A); w.lget(L_B); w.f32_mul(); w.f32_add()
    w.lget(L_A); w.lget(L_B); w.f32_min(); w.f32_const(0.0625); w.f32_mul(); w.f32_add()
    w.lset(L_ACC)
    # i++; br_if (i < n)
    w.lget(L_I); w.i32_const(1); w.add(); w.ltee(L_I)
    w.lget(L_N); w.lt_s(); w.br_if(0)
    w.end()
    # Final mix: sqrt(abs(acc)) / 1.25f - max(a, neg(b)) + copysign(0.5f, b) + (acc < 100.0f ? 1.0f : -1.0f)
    w.lget(L_ACC); w.f32_abs(); w.f32_sqrt()
    w.f32_const(1.25); w.f32_div()
    w.lget(L_A); w.lget(L_B); w.f32_neg(); w.f32_max(); w.f32_sub()
    w.f32_const(0.5); w.lget(L_B); w.f32_copysign(); w.f32_add()
    w.f32_const(1.0); w.f32_const(-1.0)
    w.lget(L_ACC); w.f32_const(100.0); w.f32_lt(); w.select()
    w.f32_add()
    w.i32_reinterpret_f32()
    w.ret()
    w.end()
    return bytes(w.b)


# ============================================================================
# 5. Chimera-Nano Signed Pack Builder (`wasm_core_v1`, R16 Castagnoli CRC-32C)
# ============================================================================
# Generic Custom-0 (`0x0B`) Host Micro-Op Encoders (matches rv64ima_chimera_nano_core.sv)
OP_CUSTOM0 = 0x0B

def enc_c0_alu(alu_op: int, is_64b: int = 0) -> int:
    f7 = ((is_64b & 1) << 6) | (alu_op & 0x3F)
    return (f7 << 25) | (0 << 15) | (0 << 12) | OP_CUSTOM0

def enc_c0_md(md_op: int, md_w: int = 1, is_64b: int = 0) -> int:
    f7 = ((is_64b & 1) << 6) | ((md_w & 1) << 3) | (md_op & 7)
    return (f7 << 25) | (1 << 15) | (0 << 12) | OP_CUSTOM0

def enc_c0_cmp(cmp_code: int, is_64b: int = 0) -> int:
    f7 = ((is_64b & 1) << 6) | (cmp_code & 0xF)
    return (f7 << 25) | (2 << 15) | (0 << 12) | OP_CUSTOM0

def enc_c0_misc(sub: int, f7: int = 0) -> int:
    return ((f7 & 0x7F) << 25) | ((sub & 0x1F) << 15) | (0 << 12) | OP_CUSTOM0

def enc_c0_leb(is_signed: int, is_64b: int) -> int:
    return ((is_64b & 1) << 25) | ((is_signed & 1) << 24) | (1 << 12) | OP_CUSTOM0

def enc_c0_raw32() -> int:
    # Generic 4-byte raw little-endian literal push (`c0_f3=1, ir[26]=1`, UOC-cached!)
    return (1 << 26) | (1 << 12) | OP_CUSTOM0

def enc_c0_sfp(fop: int, is_unary: int = 0, is_signed: int = 0) -> int:
    # Generic 32-bit Scalar FP32 Micro-Op (`c0_f3=0, sub=8`, routed to shared u_fp_lane0 / u_fp_divsqrt!)
    return ((is_signed & 1) << 26) | ((is_unary & 1) << 25) | ((fop & 0x1F) << 20) | (8 << 15) | (0 << 12) | OP_CUSTOM0

def enc_c0_local(op: int) -> int:
    # Local/Global index patched into [27:20] via PATCH_IMM_I12_U8 (byte_off=1)!
    return ((op & 7) << 15) | (2 << 12) | OP_CUSTOM0

def enc_c0_mem(we: int, is_signed: int, sz: int, is_64b: int = 0) -> int:
    return ((is_64b & 1) << 20) | ((sz & 7) << 17) | ((is_signed & 1) << 16) | ((we & 1) << 15) | (3 << 12) | OP_CUSTOM0

def enc_c0_cf(sub: int) -> int:
    # Generic 128-entry BSRAM Control/Call-Frame Sequencer (c0_f3=5, R01=0)
    return ((sub & 0x1F) << 15) | (5 << 12) | OP_CUSTOM0

def enc_c0_ret() -> int:
    return (4 << 12) | OP_CUSTOM0

def enc_c0_v128_prefix() -> int:
    return (7 << 12) | OP_CUSTOM0

def make_vsub_desc(vkind: int, sew2: int = 0, vop6: int = 0, flg: int = 0) -> int:
    return ((vkind & 0xF) << 12) | ((flg & 0x7) << 8) | ((sew2 & 3) << 6) | (vop6 & 0x3F)

def make_lut(valid: bool, cs_op: int, glen: int, ucnt: int, tpl_base: int,
             is_v128: bool = False, is_mem: bool = False, msz: int = 0, cs_imm: int = 0) -> int:
    return (
        (1 if valid else 0)
        | ((cs_op & 7) << 1)
        | ((glen & 15) << 4)
        | ((ucnt & 3) << 8)
        | ((tpl_base & 0xFF) << 10)
        | ((1 if is_v128 else 0) << 18)
        | ((1 if is_mem else 0) << 19)
        | ((msz & 15) << 20)
        | ((cs_imm & 0xFFFFFFFFFF) << 24)
    )

def make_tpl(base_insn: int, patch_mode: int = 0, byte_off: int = 1) -> int:
    return (base_insn & 0xFFFFFFFF) | ((patch_mode & 15) << 32) | ((byte_off & 7) << 36)


def build_chimera_nano_pack() -> tuple[list[tuple[int, int, int]], list[tuple[int, int]], int]:
    """Build complete R16 Castagnoli CRC-32C verified Chimera-Nano LUT+TPL pack
    for W3C WebAssembly 1.0 + SIMD v128 (3D Engine + VPU SIMD + Attack Payloads).
    Returns (entries=[(op, idx, data64), ...], vsub_entries=[(subop8, desc16), ...], expected_crc32c).
    """
    # mosaic_pkg::alu_op_e encodings
    ALU_ADD, ALU_SUB, ALU_SLL, ALU_XOR, ALU_SRL, ALU_SRA, ALU_OR, ALU_AND = 0, 1, 2, 5, 6, 7, 8, 9
    ALU_ADDW, ALU_SUBW, ALU_SLLW, ALU_SRLW, ALU_SRAW = 10, 11, 12, 13, 14
    # mosaic_pkg::md_op_e encodings
    MD_MUL, MD_DIV, MD_DIVU, MD_REM, MD_REMU = 0, 4, 5, 6, 7
    # mosaic_pkg::SZ_*
    SZ_BYTE, SZ_HALF, SZ_WORD, SZ_DBL = 0, 1, 2, 3
    # PATCH modes
    PATCH_NONE, PATCH_IMM_I12_U8 = 0, 2

    entries: list[tuple[int, int, int]] = []
    tpl_idx = 0

    def add_op(guest_op: int, glen: int, insn: int, patch: int = PATCH_NONE,
               is_mem: bool = False, msz: int = 0, is_v128: bool = False) -> None:
        nonlocal tpl_idx
        entries.append((0, guest_op, make_lut(True, 0, glen, 1, tpl_idx, is_v128, is_mem, msz)))
        entries.append((1, tpl_idx, make_tpl(insn, patch, 1)))
        tpl_idx += 1

    # Structured Control Flow & Multi-Function Calls on 128-entry BSRAM GCStk + FTbl + ITbl (R01=0)!
    add_op(0x00, 1, enc_c0_cf(11))                                 # unreachable
    entries.append((0, 0x01, make_lut(True, 0, 1, 0, 0)))          # nop
    add_op(0x02, 2, enc_c0_cf(0))                                  # block <bt>
    entries.append((0, 0x03, make_lut(True, 2, 2, 0, 0)))          # loop <bt> (canonical CS_PUSH_LOOP on 16x48b C-Stack!)
    add_op(0x04, 2, enc_c0_cf(2))                                  # if <bt>
    add_op(0x05, 1, enc_c0_cf(3))                                  # else
    add_op(0x0B, 1, enc_c0_cf(4))                                  # end
    add_op(0x0C, 2, enc_c0_cf(5), PATCH_IMM_I12_U8)                # br <d>
    add_op(0x0D, 2, enc_c0_cf(6), PATCH_IMM_I12_U8)                # br_if <d>
    add_op(0x0E, 1, enc_c0_cf(7))                                  # br_table
    add_op(0x0F, 1, enc_c0_cf(8))                                  # return
    add_op(0x10, 1, enc_c0_cf(9))                                  # call <fidx>
    add_op(0x11, 1, enc_c0_cf(10))                                 # call_indirect <type> <tbl>

    # Stack / Locals / Globals / Linear Memory Size+Grow / Constants
    add_op(0x1A, 1, enc_c0_misc(4))                                # drop
    add_op(0x1B, 1, enc_c0_misc(3))                                # select
    add_op(0x20, 2, enc_c0_local(0), PATCH_IMM_I12_U8)             # local.get
    add_op(0x21, 2, enc_c0_local(1), PATCH_IMM_I12_U8)             # local.set
    add_op(0x22, 2, enc_c0_local(2), PATCH_IMM_I12_U8)             # local.tee
    add_op(0x23, 2, enc_c0_local(4), PATCH_IMM_I12_U8)             # global.get
    add_op(0x24, 2, enc_c0_local(5), PATCH_IMM_I12_U8)             # global.set
    add_op(0x3F, 2, enc_c0_local(6))                               # memory.size
    add_op(0x40, 2, enc_c0_local(7))                               # memory.grow
    add_op(0x41, 1, enc_c0_leb(1, 0))                              # i32.const (SLEB128)
    add_op(0x42, 1, enc_c0_leb(1, 1))                              # i64.const (SLEB128, up to 10B via GP_LEB64!)
    add_op(0x43, 5, enc_c0_raw32())                                # f32.const (4-byte raw IEEE-754 literal!)

    # I08 Bounds-Guarded Linear Memory Loads/Stores (32-bit & 64-bit full MVP set)
    add_op(0x28, 1, enc_c0_mem(0, 1, SZ_WORD, 0), is_mem=True, msz=4) # i32.load
    add_op(0x29, 1, enc_c0_mem(0, 1, SZ_DBL,  1), is_mem=True, msz=8) # i64.load
    add_op(0x2A, 1, enc_c0_mem(0, 0, SZ_WORD, 0), is_mem=True, msz=4) # f32.load
    add_op(0x2C, 1, enc_c0_mem(0, 1, SZ_BYTE, 0), is_mem=True, msz=1) # i32.load8_s
    add_op(0x2D, 1, enc_c0_mem(0, 0, SZ_BYTE, 0), is_mem=True, msz=1) # i32.load8_u
    add_op(0x2E, 1, enc_c0_mem(0, 1, SZ_HALF, 0), is_mem=True, msz=2) # i32.load16_s
    add_op(0x2F, 1, enc_c0_mem(0, 0, SZ_HALF, 0), is_mem=True, msz=2) # i32.load16_u
    add_op(0x30, 1, enc_c0_mem(0, 1, SZ_BYTE, 1), is_mem=True, msz=1) # i64.load8_s
    add_op(0x31, 1, enc_c0_mem(0, 0, SZ_BYTE, 1), is_mem=True, msz=1) # i64.load8_u
    add_op(0x32, 1, enc_c0_mem(0, 1, SZ_HALF, 1), is_mem=True, msz=2) # i64.load16_s
    add_op(0x33, 1, enc_c0_mem(0, 0, SZ_HALF, 1), is_mem=True, msz=2) # i64.load16_u
    add_op(0x34, 1, enc_c0_mem(0, 1, SZ_WORD, 1), is_mem=True, msz=4) # i64.load32_s
    add_op(0x35, 1, enc_c0_mem(0, 0, SZ_WORD, 1), is_mem=True, msz=4) # i64.load32_u
    add_op(0x36, 1, enc_c0_mem(1, 0, SZ_WORD, 0), is_mem=True, msz=4) # i32.store
    add_op(0x37, 1, enc_c0_mem(1, 0, SZ_DBL,  1), is_mem=True, msz=8) # i64.store
    add_op(0x38, 1, enc_c0_mem(1, 0, SZ_WORD, 0), is_mem=True, msz=4) # f32.store
    add_op(0x3A, 1, enc_c0_mem(1, 0, SZ_BYTE, 0), is_mem=True, msz=1) # i32.store8
    add_op(0x3B, 1, enc_c0_mem(1, 0, SZ_HALF, 0), is_mem=True, msz=2) # i32.store16
    add_op(0x3C, 1, enc_c0_mem(1, 0, SZ_BYTE, 1), is_mem=True, msz=1) # i64.store8
    add_op(0x3D, 1, enc_c0_mem(1, 0, SZ_HALF, 1), is_mem=True, msz=2) # i64.store16
    add_op(0x3E, 1, enc_c0_mem(1, 0, SZ_WORD, 1), is_mem=True, msz=4) # i64.store32

    # i32 Comparisons
    add_op(0x45, 1, enc_c0_cmp(0, 0))  # i32.eqz
    add_op(0x46, 1, enc_c0_cmp(1, 0))  # i32.eq
    add_op(0x47, 1, enc_c0_cmp(2, 0))  # i32.ne
    add_op(0x48, 1, enc_c0_cmp(3, 0))  # i32.lt_s
    add_op(0x49, 1, enc_c0_cmp(4, 0))  # i32.lt_u
    add_op(0x4A, 1, enc_c0_cmp(5, 0))  # i32.gt_s
    add_op(0x4B, 1, enc_c0_cmp(6, 0))  # i32.gt_u
    add_op(0x4C, 1, enc_c0_cmp(7, 0))  # i32.le_s
    add_op(0x4D, 1, enc_c0_cmp(8, 0))  # i32.le_u
    add_op(0x4E, 1, enc_c0_cmp(9, 0))  # i32.ge_s
    add_op(0x4F, 1, enc_c0_cmp(10, 0)) # i32.ge_u

    # i64 Comparisons
    add_op(0x50, 1, enc_c0_cmp(0, 1))  # i64.eqz
    add_op(0x51, 1, enc_c0_cmp(1, 1))  # i64.eq
    add_op(0x52, 1, enc_c0_cmp(2, 1))  # i64.ne
    add_op(0x53, 1, enc_c0_cmp(3, 1))  # i64.lt_s
    add_op(0x54, 1, enc_c0_cmp(4, 1))  # i64.lt_u
    add_op(0x55, 1, enc_c0_cmp(5, 1))  # i64.gt_s
    add_op(0x56, 1, enc_c0_cmp(6, 1))  # i64.gt_u
    add_op(0x57, 1, enc_c0_cmp(7, 1))  # i64.le_s
    add_op(0x58, 1, enc_c0_cmp(8, 1))  # i64.le_u
    add_op(0x59, 1, enc_c0_cmp(9, 1))  # i64.ge_s
    add_op(0x5A, 1, enc_c0_cmp(10, 1)) # i64.ge_u

    # i32 Bit-Manip, ALU & MulDiv
    add_op(0x67, 1, enc_c0_misc(7, 2)) # i32.clz
    add_op(0x68, 1, enc_c0_misc(7, 3)) # i32.ctz
    add_op(0x69, 1, enc_c0_misc(7, 4)) # i32.popcnt
    add_op(0x6A, 1, enc_c0_alu(ALU_ADDW))
    add_op(0x6B, 1, enc_c0_alu(ALU_SUBW))
    add_op(0x6C, 1, enc_c0_md(MD_MUL,  1))
    add_op(0x6D, 1, enc_c0_md(MD_DIV,  1))
    add_op(0x6E, 1, enc_c0_md(MD_DIVU, 1))
    add_op(0x6F, 1, enc_c0_md(MD_REM,  1))
    add_op(0x70, 1, enc_c0_md(MD_REMU, 1))
    add_op(0x71, 1, enc_c0_alu(ALU_AND))
    add_op(0x72, 1, enc_c0_alu(ALU_OR))
    add_op(0x73, 1, enc_c0_alu(ALU_XOR))
    add_op(0x74, 1, enc_c0_alu(ALU_SLLW))
    add_op(0x75, 1, enc_c0_alu(ALU_SRAW))
    add_op(0x76, 1, enc_c0_alu(ALU_SRLW))
    add_op(0x77, 1, enc_c0_misc(7, 0)) # i32.rotl
    add_op(0x78, 1, enc_c0_misc(7, 1)) # i32.rotr

    # i64 ALU, MulDiv & Casts
    add_op(0x7C, 1, enc_c0_alu(ALU_ADD, 1))
    add_op(0x7D, 1, enc_c0_alu(ALU_SUB, 1))
    add_op(0x7E, 1, enc_c0_md(MD_MUL,  0, 1))
    add_op(0x7F, 1, enc_c0_md(MD_DIV,  0, 1))
    add_op(0x80, 1, enc_c0_md(MD_DIVU, 0, 1))
    add_op(0x81, 1, enc_c0_md(MD_REM,  0, 1))
    add_op(0x82, 1, enc_c0_md(MD_REMU, 0, 1))
    add_op(0x83, 1, enc_c0_alu(ALU_AND, 1))
    add_op(0x84, 1, enc_c0_alu(ALU_OR,  1))
    add_op(0x85, 1, enc_c0_alu(ALU_XOR, 1))
    add_op(0x86, 1, enc_c0_alu(ALU_SLL, 1))
    add_op(0x87, 1, enc_c0_alu(ALU_SRA, 1))
    add_op(0x88, 1, enc_c0_alu(ALU_SRL, 1))
    add_op(0xA7, 1, enc_c0_misc(6))         # i32.wrap_i64
    add_op(0xAC, 1, enc_c0_misc(5, 1))      # i64.extend_i32_s
    add_op(0xAD, 1, enc_c0_misc(5, 0))      # i64.extend_i32_u
    add_op(0xC0, 1, enc_c0_misc(7, 5))      # i32.extend8_s
    add_op(0xC1, 1, enc_c0_misc(7, 6))      # i32.extend16_s

    # Wasm f32.* IEEE-754 Hardware Scalar FP32 Pack Entries (R01 == 0 -> Shared Disaggregated Lane 0 / DivSqrt!)
    add_op(0x5B, 1, enc_c0_sfp(13, 0, 0))   # f32.eq
    add_op(0x5C, 1, enc_c0_sfp(14, 0, 0))   # f32.ne
    add_op(0x5D, 1, enc_c0_sfp(15, 0, 0))   # f32.lt
    add_op(0x5E, 1, enc_c0_sfp(17, 0, 0))   # f32.gt
    add_op(0x5F, 1, enc_c0_sfp(16, 0, 0))   # f32.le
    add_op(0x60, 1, enc_c0_sfp(18, 0, 0))   # f32.ge
    add_op(0x8B, 1, enc_c0_sfp(25, 1, 0))   # f32.abs
    add_op(0x8C, 1, enc_c0_sfp(26, 1, 0))   # f32.neg
    add_op(0x91, 1, enc_c0_sfp(29, 1, 0))   # f32.sqrt (shared radix-4 DivSqrt!)
    add_op(0x92, 1, enc_c0_sfp( 0, 0, 0))   # f32.add
    add_op(0x93, 1, enc_c0_sfp( 1, 0, 0))   # f32.sub
    add_op(0x94, 1, enc_c0_sfp( 3, 0, 0))   # f32.mul
    add_op(0x95, 1, enc_c0_sfp(28, 0, 0))   # f32.div  (shared radix-4 DivSqrt!)
    add_op(0x96, 1, enc_c0_sfp( 8, 0, 0))   # f32.min
    add_op(0x97, 1, enc_c0_sfp( 9, 0, 0))   # f32.max
    add_op(0x98, 1, enc_c0_sfp(10, 0, 0))   # f32.copysign
    add_op(0xA8, 1, enc_c0_sfp(22, 1, 1))   # i32.trunc_f32_s
    add_op(0xA9, 1, enc_c0_sfp(22, 1, 0))   # i32.trunc_f32_u
    add_op(0xB2, 1, enc_c0_sfp(23, 1, 1))   # f32.convert_i32_s
    add_op(0xB3, 1, enc_c0_sfp(23, 1, 0))   # f32.convert_i32_u
    entries.append((0, 0xBC, make_lut(True, 0, 1, 0, 0))) # i32.reinterpret_f32 (0-uop!)
    entries.append((0, 0xBE, make_lut(True, 0, 1, 0, 0))) # f32.reinterpret_i32 (0-uop!)

    # Wasm v128 SIMD Prefix (`0xFD`) -> routes via `emit_is_vec128_o` to canonical `mosaic_vpu_pipe128`!
    add_op(0xFD, 1, enc_c0_v128_prefix(), is_v128=True)

    # Pack-programmed `256x16b` vsubop_mem table (`R01 == 0`: zero hardcoded Wasm SIMD opcodes in RTL!)
    vsub: list[tuple[int, int]] = [
        (0x00, make_vsub_desc(1)),                   # v128.load
        (0x0B, make_vsub_desc(2)),                   # v128.store
        (0x0E, make_vsub_desc(3, 0, 48)),            # i8x16.swizzle (VOP_SWIZZLE=48)
        (0x0F, make_vsub_desc(7, 0)),                # i8x16.splat
        (0x10, make_vsub_desc(7, 1)),                # i16x8.splat
        (0x11, make_vsub_desc(7, 2)),                # i32x4.splat
        (0x12, make_vsub_desc(7, 3)),                # i64x2.splat
        (0x15, make_vsub_desc(8, 0, 0, 1)),          # i8x16.extract_lane_s
        (0x16, make_vsub_desc(8, 0, 0, 0)),          # i8x16.extract_lane_u
        (0x17, make_vsub_desc(9, 0)),                # i8x16.replace_lane
        (0x18, make_vsub_desc(8, 1, 0, 1)),          # i16x8.extract_lane_s
        (0x19, make_vsub_desc(8, 1, 0, 0)),          # i16x8.extract_lane_u
        (0x1A, make_vsub_desc(9, 1)),                # i16x8.replace_lane
        (0x1B, make_vsub_desc(8, 2, 0, 0)),          # i32x4.extract_lane
        (0x1C, make_vsub_desc(9, 2)),                # i32x4.replace_lane
        (0x1D, make_vsub_desc(8, 3, 0, 0)),          # i64x2.extract_lane
        (0x1E, make_vsub_desc(9, 3)),                # i64x2.replace_lane
        # i8x16 / i16x8 / i32x4 compares
        (0x23, make_vsub_desc(3, 0, 17)), (0x24, make_vsub_desc(3, 0, 18)),
        (0x25, make_vsub_desc(3, 0, 20)), (0x26, make_vsub_desc(3, 0, 19)),
        (0x27, make_vsub_desc(3, 0, 24)), (0x28, make_vsub_desc(3, 0, 23)),
        (0x29, make_vsub_desc(3, 0, 22)), (0x2A, make_vsub_desc(3, 0, 21)),
        (0x2D, make_vsub_desc(3, 1, 17)), (0x2E, make_vsub_desc(3, 1, 18)),
        (0x2F, make_vsub_desc(3, 1, 20)), (0x30, make_vsub_desc(3, 1, 19)),
        (0x31, make_vsub_desc(3, 1, 24)), (0x32, make_vsub_desc(3, 1, 23)),
        (0x33, make_vsub_desc(3, 1, 22)), (0x34, make_vsub_desc(3, 1, 21)),
        (0x37, make_vsub_desc(3, 2, 17)), (0x38, make_vsub_desc(3, 2, 18)),
        (0x39, make_vsub_desc(3, 2, 20)), (0x3A, make_vsub_desc(3, 2, 19)),
        (0x3B, make_vsub_desc(3, 2, 24)), (0x3C, make_vsub_desc(3, 2, 23)),
        (0x3D, make_vsub_desc(3, 2, 22)), (0x3E, make_vsub_desc(3, 2, 21)),
        # Bitwise v128 ops
        (0x4D, make_vsub_desc(4, 0, 7)),             # v128.not
        (0x4E, make_vsub_desc(3, 0, 3)),             # v128.and
        (0x4F, make_vsub_desc(3, 0, 6)),             # v128.andnot
        (0x50, make_vsub_desc(3, 0, 4)),             # v128.or
        (0x51, make_vsub_desc(3, 0, 5)),             # v128.xor
        (0x52, make_vsub_desc(6, 0, 47)),            # v128.bitselect
        # i8x16 arith/shift/minmax/bitmask
        (0x60, make_vsub_desc(4, 0, 50)), (0x61, make_vsub_desc(4, 0, 51)),
        (0x64, make_vsub_desc(10, 0, 54)),
        (0x6B, make_vsub_desc(5, 0, 8)),  (0x6C, make_vsub_desc(5, 0, 10)), (0x6D, make_vsub_desc(5, 0, 9)),
        (0x6E, make_vsub_desc(3, 0, 0)),  (0x71, make_vsub_desc(3, 0, 1)),
        (0x76, make_vsub_desc(3, 0, 14)), (0x77, make_vsub_desc(3, 0, 13)),
        (0x78, make_vsub_desc(3, 0, 16)), (0x79, make_vsub_desc(3, 0, 15)),
        # i16x8 arith/shift/mul/minmax/bitmask
        (0x80, make_vsub_desc(4, 1, 50)), (0x81, make_vsub_desc(4, 1, 51)),
        (0x84, make_vsub_desc(10, 1, 54)),
        (0x8B, make_vsub_desc(5, 1, 8)),  (0x8C, make_vsub_desc(5, 1, 10)), (0x8D, make_vsub_desc(5, 1, 9)),
        (0x8E, make_vsub_desc(3, 1, 0)),  (0x91, make_vsub_desc(3, 1, 1)),  (0x95, make_vsub_desc(3, 1, 33)),
        (0x96, make_vsub_desc(3, 1, 14)), (0x97, make_vsub_desc(3, 1, 13)),
        (0x98, make_vsub_desc(3, 1, 16)), (0x99, make_vsub_desc(3, 1, 15)),
        # i32x4 arith/shift/mul/minmax/bitmask
        (0xA0, make_vsub_desc(4, 2, 50)), (0xA1, make_vsub_desc(4, 2, 51)),
        (0xA4, make_vsub_desc(10, 2, 54)),
        (0xAB, make_vsub_desc(5, 2, 8)),  (0xAC, make_vsub_desc(5, 2, 10)), (0xAD, make_vsub_desc(5, 2, 9)),
        (0xAE, make_vsub_desc(3, 2, 0)),  (0xB1, make_vsub_desc(3, 2, 1)),  (0xB5, make_vsub_desc(3, 2, 33)),
        (0xB6, make_vsub_desc(3, 2, 14)), (0xB7, make_vsub_desc(3, 2, 13)),
        (0xB8, make_vsub_desc(3, 2, 16)), (0xB9, make_vsub_desc(3, 2, 15)),
        # i64x2 arith/shift/mul/bitmask
        (0xC0, make_vsub_desc(4, 3, 50)), (0xC1, make_vsub_desc(4, 3, 51)),
        (0xC4, make_vsub_desc(10, 3, 54)),
        (0xCB, make_vsub_desc(5, 3, 8)),  (0xCC, make_vsub_desc(5, 3, 10)), (0xCD, make_vsub_desc(5, 3, 9)),
        (0xCE, make_vsub_desc(3, 3, 0)),  (0xD1, make_vsub_desc(3, 3, 1)),  (0xD5, make_vsub_desc(3, 3, 33)),
    ]

    crc = 0xFFFFFFFF
    for (op, idx, data) in entries:
        crc = crc32c_cfg_word(crc, op, idx, data)
    exp_crc = (~crc) & 0xFFFFFFFF
    return entries, vsub, exp_crc


def fmt_c_bytes(data: bytes, indent: str = "    ") -> str:
    lines = []
    for i in range(0, len(data), 16):
        chunk = ", ".join(f"0x{b:02X}" for b in data[i:i+16])
        lines.append(f"{indent}{chunk},")
    return "\n".join(lines)


def main() -> int:
    tables = build_scene_tables()
    code_3d, n_loc = build_render_3d_code()
    wasm_3d = build_wasm_module([0x7F, 0x7F, 0x7F, 0x7F], [0x7F], [(n_loc, 0x7F)], code_3d, "render_frame", 1, False)

    code_oob = build_attack_oob_code()
    wasm_oob = build_wasm_module([], [0x7F], [], code_oob, "attack_oob", 1, False)

    code_wrap = build_attack_wrap64_code()
    wasm_wrap = build_wasm_module([], [0x7F], [], code_wrap, "attack_wrap64", 1, True)

    code_wrap32 = build_attack_wrap32_code()
    wasm_wrap32 = build_wasm_module([], [0x7F], [], code_wrap32, "attack_wrap32", 1, False)

    code_dos = build_attack_dos_loop_code()
    wasm_dos = build_wasm_module([], [0x7F], [], code_dos, "attack_dos", 1, False)

    wasm_cfi, code_cfi = build_attack_call_indirect_module()
    wasm_bad, code_bad = build_attack_malformed_module()

    code_v128, v128_vloc_mask = build_vec_simd_v128_code()
    wasm_v128 = build_wasm_module([0x7F, 0x7F], [0x7F], [(3, 0x7F), (5, 0x7B)], code_v128, "vec_bench", 1, False)

    code_vsca = build_vec_scalar_code()
    wasm_vsca = build_wasm_module([0x7F, 0x7F], [0x7F], [(6, 0x7F)], code_vsca, "vec_bench", 1, False)

    code_vops, vops_vloc_mask = build_vec_v128_ops_test_code()
    wasm_vops = build_wasm_module([0x7F], [0x7F], [(4, 0x7B)], code_vops, "vec_ops_test", 1, False)

    code_f32 = build_wasm_f32_dot_code()
    wasm_f32 = build_wasm_module([0x7F], [0x7F], [(1, 0x7F), (3, 0x7D)], code_f32, "f32_dot", 1, False)

    # Write real .wasm files
    for fname, blob in [
        ("render_3d.wasm", wasm_3d),
        ("attack_oob.wasm", wasm_oob),
        ("attack_wrap64.wasm", wasm_wrap),
        ("attack_wrap32.wasm", wasm_wrap32),
        ("attack_dos_loop.wasm", wasm_dos),
        ("attack_call_indirect.wasm", wasm_cfi),
        ("attack_malformed.wasm", wasm_bad),
        ("vec_simd_v128.wasm", wasm_v128),
        ("vec_scalar.wasm", wasm_vsca),
        ("vec_v128_ops_test.wasm", wasm_vops),
        ("wasm_f32_dot.wasm", wasm_f32),
        ("scene_tables.bin", tables),
    ]:
        with open(os.path.join(SCRIPT_DIR, fname), "wb") as f:
            f.write(blob)

    # Run Node.js V8 Bit-Exact Oracle Verification!
    golden_js = os.path.join(SCRIPT_DIR, "wasm_3d_golden.js")
    proc = subprocess.run(
        ["node", golden_js],
        cwd=SCRIPT_DIR,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if proc.returncode != 0:
        print("ERROR: Node.js V8 oracle failed!", file=sys.stderr)
        print(proc.stdout, file=sys.stderr)
        print(proc.stderr, file=sys.stderr)
        return 1
    v8_res = json.loads(proc.stdout)
    print(
        f"[V8 ORACLE PASS] render_3d.wasm ({len(wasm_3d)}B, code={len(code_3d)}B): "
        f"cube={v8_res['cube_pixels']}px crc=0x{v8_res['cube_crc']:08X} | "
        f"octa={v8_res['octa_pixels']}px crc=0x{v8_res['octa_crc']:08X} | "
        f"vec_v128=0x{v8_res['vec_v128_sum']:08X} (crc=0x{v8_res['vec_v128_crc']:08X}, scalar_match={v8_res['vec_match']}) | "
        f"v128_ops=0x{v8_res['v128_ops_digest']:08X} | oob_trap={v8_res['oob_trapped']}"
    )

    pack_entries, vsub_entries, pack_crc = build_chimera_nano_pack()

    # Emit C header fw/wasm_3d/wasm_payloads.h
    hdr = f"""// SPDX-License-Identifier: Apache-2.0
// AUTO-GENERATED by fw/wasm_3d/gen_wasm_3d.py — DO NOT EDIT MANUALLY.
// Verified bit-exact against Node.js V8 ({v8_res['node_version']})!
#ifndef WASM_PAYLOADS_H_
#define WASM_PAYLOADS_H_

#include <stdint.h>

// Real W3C WebAssembly 1.0 + SIMD v128 sizes
#define WASM_3D_MODULE_LEN      {len(wasm_3d)}U
#define WASM_3D_CODE_LEN        {len(code_3d)}U
#define WASM_3D_LOCALS_CNT      {n_loc}U
#define WASM_TABLES_LEN         {len(tables)}U
#define WASM_OOB_MODULE_LEN     {len(wasm_oob)}U
#define WASM_WRAP32_MODULE_LEN  {len(wasm_wrap32)}U
#define WASM_DOS_MODULE_LEN     {len(wasm_dos)}U
#define WASM_CFI_MODULE_LEN     {len(wasm_cfi)}U
#define WASM_BAD_MODULE_LEN     {len(wasm_bad)}U
#define WASM_VEC_V128_CODE_LEN  {len(code_v128)}U
#define WASM_VEC_V128_VLOC_MASK 0x{v128_vloc_mask:08X}U
#define WASM_VEC_SCALAR_MOD_LEN {len(wasm_vsca)}U
#define WASM_VEC_SCALAR_LEN     {len(code_vsca)}U
#define WASM_VOPS_CODE_LEN      {len(code_vops)}U
#define WASM_VOPS_VLOC_MASK     0x{vops_vloc_mask:08X}U
#define WASM_F32_DOT_CODE_LEN   {len(code_f32)}U

// Node.js V8 Golden Bit-Exact Reference Checksums
#define V8_GOLDEN_CUBE_PIXELS   {v8_res['cube_pixels']}U
#define V8_GOLDEN_CUBE_CRC      0x{v8_res['cube_crc']:08X}U
#define V8_GOLDEN_OCTA_PIXELS   {v8_res['octa_pixels']}U
#define V8_GOLDEN_OCTA_CRC      0x{v8_res['octa_crc']:08X}U
#define V8_GOLDEN_GEM_PIXELS    {v8_res['gem_pixels']}U
#define V8_GOLDEN_GEM_CRC       0x{v8_res['gem_crc']:08X}U
#define V8_GOLDEN_WIRE_PIXELS   {v8_res['wire_pixels']}U
#define V8_GOLDEN_WIRE_CRC      0x{v8_res['wire_crc']:08X}U
#define V8_GOLDEN_VEC_SUM       0x{v8_res['vec_v128_sum']:08X}U
#define V8_GOLDEN_VEC_CRC       0x{v8_res['vec_v128_crc']:08X}U
#define V8_GOLDEN_VOPS_DIGEST   0x{v8_res['v128_ops_digest']:08X}U
#define V8_GOLDEN_F32_DOT_BITS  0x{v8_res['f32_dot_bits']:08X}U

// R16 Castagnoli CRC-32C Signed Chimera-Nano Pack (`wasm_core_v1` + v128)
#define CHIMERA_PACK_ENTRIES    {len(pack_entries)}U
#define CHIMERA_VSUB_ENTRIES    {len(vsub_entries)}U
#define CHIMERA_PACK_CRC32C     0x{pack_crc:08X}U
#define CHIMERA_PACK_MAGIC      0x43484D33U
#define CHIMERA_PACK_REQ_CAPS   0x00000001U
#define CHIMERA_COND_POP_OP     0x0DU

typedef struct __attribute__((packed)) {{
    uint8_t  op;
    uint8_t  idx;
    uint64_t data;
}} chimera_pack_entry_t;

typedef struct {{
    uint8_t  subop;
    uint16_t desc;
}} chimera_vsub_entry_t;

static const chimera_pack_entry_t g_chimera_wasm_pack[CHIMERA_PACK_ENTRIES] = {{
"""
    for (op, idx, data) in pack_entries:
        hdr += f"    {{ {op}U, 0x{idx:02X}U, 0x{data:016X}ULL }},\n"
    hdr += "};\n\n"

    hdr += "static const chimera_vsub_entry_t g_chimera_wasm_vsub_tbl[CHIMERA_VSUB_ENTRIES] = {\n"
    for (subop, desc) in vsub_entries:
        hdr += f"    {{ 0x{subop:02X}U, 0x{desc:04X}U }},\n"
    hdr += "};\n\n"

    hdr += f"static const uint8_t g_wasm_scene_tables[WASM_TABLES_LEN] = {{\n{fmt_c_bytes(tables)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_3d_module[WASM_3D_MODULE_LEN] = {{\n{fmt_c_bytes(wasm_3d)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_3d_code[WASM_3D_CODE_LEN] = {{\n{fmt_c_bytes(code_3d)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_oob_module[WASM_OOB_MODULE_LEN] = {{\n{fmt_c_bytes(wasm_oob)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_wrap32_module[WASM_WRAP32_MODULE_LEN] = {{\n{fmt_c_bytes(wasm_wrap32)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_dos_module[WASM_DOS_MODULE_LEN] = {{\n{fmt_c_bytes(wasm_dos)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_cfi_module[WASM_CFI_MODULE_LEN] = {{\n{fmt_c_bytes(wasm_cfi)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_bad_module[WASM_BAD_MODULE_LEN] = {{\n{fmt_c_bytes(wasm_bad)}\n}};\n\n"
    hdr += f"#define WASM_ATTACK_OOB_LEN    {len(code_oob)}U\n"
    hdr += f"static const uint8_t g_wasm_attack_oob[WASM_ATTACK_OOB_LEN] = {{\n{fmt_c_bytes(code_oob)}\n}};\n\n"
    hdr += f"#define WASM_ATTACK_WRAP64_LEN {len(code_wrap)}U\n"
    hdr += f"static const uint8_t g_wasm_attack_wrap64[WASM_ATTACK_WRAP64_LEN] = {{\n{fmt_c_bytes(code_wrap)}\n}};\n\n"
    hdr += f"#define WASM_ATTACK_DOS_LEN    {len(code_dos)}U\n"
    hdr += f"static const uint8_t g_wasm_attack_dos[WASM_ATTACK_DOS_LEN] = {{\n{fmt_c_bytes(code_dos)}\n}};\n\n"
    hdr += f"#define WASM_ATTACK_CFI_LEN    {len(code_cfi)}U\n"
    hdr += f"static const uint8_t g_wasm_attack_cfi[WASM_ATTACK_CFI_LEN] = {{\n{fmt_c_bytes(code_cfi)}\n}};\n\n"
    hdr += f"#define WASM_ATTACK_BAD_LEN    {len(code_bad)}U\n"
    hdr += f"static const uint8_t g_wasm_attack_bad[WASM_ATTACK_BAD_LEN] = {{\n{fmt_c_bytes(code_bad)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_vec_v128_code[WASM_VEC_V128_CODE_LEN] = {{\n{fmt_c_bytes(code_v128)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_vec_scalar_module[WASM_VEC_SCALAR_MOD_LEN] = {{\n{fmt_c_bytes(wasm_vsca)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_vec_scalar_code[WASM_VEC_SCALAR_LEN] = {{\n{fmt_c_bytes(code_vsca)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_vops_code[WASM_VOPS_CODE_LEN] = {{\n{fmt_c_bytes(code_vops)}\n}};\n\n"
    hdr += f"static const uint8_t g_wasm_f32_dot_code[WASM_F32_DOT_CODE_LEN] = {{\n{fmt_c_bytes(code_f32)}\n}};\n\n"
    hdr += "#endif // WASM_PAYLOADS_H_\n"

    with open(os.path.join(SCRIPT_DIR, "wasm_payloads.h"), "w", encoding="utf-8") as f:
        f.write(hdr)

    print(
        f"[PACK READY] Chimera-Nano pack entries={len(pack_entries)}, vsub={len(vsub_entries)}, "
        f"CRC-32C=0x{pack_crc:08X}, wrote wasm_payloads.h"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
