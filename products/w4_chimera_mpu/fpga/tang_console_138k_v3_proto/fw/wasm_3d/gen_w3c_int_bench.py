#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Generate and V8-verify two standard W3C WebAssembly 1.0 integer compute
benchmarks (`w3c_sieve_crc.wasm` and `w3c_matmul_int.wasm`) using structured
`loop`/`br_if`/`select` control flow so ALL THREE on-chip engines
(Chimera-Nano HW + unmodified upstream wasm3 MIT + SW-Ref) AND Node.js V8
execute the exact same `.wasm` binaries bit-for-bit!
"""
from __future__ import annotations

import os
import subprocess
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPT_DIR)
from gen_wasm_3d import build_wasm_module, sleb128, uleb128  # noqa: E402

I32 = 0x7F


class WasmAsm:
    def __init__(self) -> None:
        self.buf = bytearray()

    def op(self, *bs: int) -> None:
        self.buf.extend(bs)

    def i32_const(self, v: int) -> None:
        self.op(0x41)
        self.buf.extend(sleb128(v))

    def local_get(self, i: int) -> None:
        self.op(0x20)
        self.buf.extend(uleb128(i))

    def local_set(self, i: int) -> None:
        self.op(0x21)
        self.buf.extend(uleb128(i))

    def local_tee(self, i: int) -> None:
        self.op(0x22)
        self.buf.extend(uleb128(i))

    def i32_load(self, off: int = 0) -> None:
        self.op(0x28, 0x02)
        self.buf.extend(uleb128(off))

    def i32_load8_u(self, off: int = 0) -> None:
        self.op(0x2D, 0x00)
        self.buf.extend(uleb128(off))

    def i32_store(self, off: int = 0) -> None:
        self.op(0x36, 0x02)
        self.buf.extend(uleb128(off))

    def i32_store8(self, off: int = 0) -> None:
        self.op(0x3A, 0x00)
        self.buf.extend(uleb128(off))

    def select(self) -> None:
        self.op(0x1B)

    def loop(self) -> None:
        self.op(0x03, 0x40)

    def end(self) -> None:
        self.op(0x0B)

    def br_if(self, d: int) -> None:
        self.op(0x0D)
        self.buf.extend(uleb128(d))


def gen_sieve_crc() -> bytes:
    """sieve_crc(limit=2048, rounds=4) -> i32
    Structured loop/select W3C MVP Sieve of Eratosthenes + Castagnoli CRC-32C.
    Uses byte at offset `limit` as dummy sink when skipping composite `i`.
    Locals: 0=limit, 1=rounds, 2=i, 3=j, 4=acc, 5=count, 6=r, 7=bit, 8=m, 9=p
    """
    a = WasmAsm()
    # 1. Zero sieve[0..limit] (inclusive dummy sink at limit)
    a.i32_const(0); a.local_set(2)
    a.loop()
    a.local_get(2); a.i32_const(0); a.i32_store8(0)
    a.local_get(2); a.i32_const(1); a.op(0x6A); a.local_tee(2)
    a.local_get(0); a.op(0x4C); a.br_if(0)  # i <= limit
    a.end()

    # 2. Sieve of Eratosthenes: i = 2; while i*i < limit
    a.i32_const(2); a.local_set(2)
    a.loop()
    # p = (sieve[i] == 0)
    a.local_get(2); a.i32_load8_u(0); a.op(0x45); a.local_set(9)
    # j = select(i*i, limit, p)
    a.local_get(2); a.local_get(2); a.op(0x6C)
    a.local_get(0)
    a.local_get(9); a.select(); a.local_set(3)
    # Inner marking loop: always executes >=1 iter; writes dummy sink sieve[limit] if j >= limit
    a.loop()
    a.local_get(3); a.local_get(0); a.local_get(3); a.local_get(0); a.op(0x48); a.select()
    a.i32_const(1); a.i32_store8(0)
    a.local_get(3); a.local_get(2); a.op(0x6A); a.local_tee(3)
    a.local_get(0); a.op(0x48); a.br_if(0)  # j < limit
    a.end()
    a.local_get(2); a.i32_const(1); a.op(0x6A); a.local_tee(2)
    a.local_get(2); a.op(0x6C); a.local_get(0); a.op(0x48); a.br_if(0)  # i*i < limit
    a.end()

    # 3. Prime count & weighted hash over i = 2..limit-1
    a.i32_const(-1); a.local_set(4)  # acc = 0xFFFFFFFF
    a.i32_const(0);  a.local_set(5)  # count = 0
    a.i32_const(2);  a.local_set(2)
    a.loop()
    a.local_get(2); a.i32_load8_u(0); a.op(0x45); a.local_set(9)  # p = (sieve[i]==0)
    a.local_get(5); a.local_get(9); a.op(0x6A); a.local_set(5)    # count += p
    # acc = select(acc ^ (i * 0x9E3779B1), acc, p)
    a.local_get(4); a.local_get(2); a.i32_const(-1640531535); a.op(0x6C); a.op(0x73)
    a.local_get(4)
    a.local_get(9); a.select(); a.local_set(4)
    a.local_get(2); a.i32_const(1); a.op(0x6A); a.local_tee(2)
    a.local_get(0); a.op(0x48); a.br_if(0)  # i < limit
    a.end()

    # 4. Castagnoli CRC-32C (0x82F63B78 = -2097792136) over sieve[0..255] x rounds
    a.i32_const(0); a.local_set(6)
    a.loop()
    a.i32_const(0); a.local_set(2)
    a.loop()
    a.local_get(4); a.local_get(2); a.i32_load8_u(0); a.local_get(6); a.op(0x6A); a.op(0x73); a.local_set(4)
    a.i32_const(0); a.local_set(7)
    a.loop()
    a.i32_const(0); a.local_get(4); a.i32_const(1); a.op(0x71); a.op(0x6B); a.local_set(8)
    a.local_get(4); a.i32_const(1); a.op(0x76)
    a.local_get(8); a.i32_const(-2097792136); a.op(0x71)
    a.op(0x73); a.local_set(4)
    a.local_get(7); a.i32_const(1); a.op(0x6A); a.local_tee(7)
    a.i32_const(8); a.op(0x48); a.br_if(0)
    a.end()
    a.local_get(2); a.i32_const(1); a.op(0x6A); a.local_tee(2)
    a.i32_const(256); a.op(0x48); a.br_if(0)
    a.end()
    a.local_get(6); a.i32_const(1); a.op(0x6A); a.local_tee(6)
    a.local_get(1); a.op(0x48); a.br_if(0)
    a.end()

    # return (acc ^ 0xFFFFFFFF) ^ (count << 16)
    a.local_get(4); a.i32_const(-1); a.op(0x73)
    a.local_get(5); a.i32_const(16); a.op(0x74)
    a.op(0x73)
    a.op(0x0F)  # explicit W3C return
    a.end()
    return build_wasm_module([I32, I32], [I32], [(8, I32)], bytes(a.buf), export_name="sieve_crc", memory_pages=1)


def gen_matmul_int() -> bytes:
    """matmul_hash(n=16, seed=4951) -> i32
    Structured loop-only 16x16 integer matrix multiply C = A*B + FNV-1a digest.
    A at 0x0000, B at 0x1000, C at 0x2000.
    Locals: 0=n, 1=seed, 2=i, 3=j, 4=k, 5=sum, 6=hash, 7=idx, 8=nn
    """
    a = WasmAsm()
    # nn = n * n
    a.local_get(0); a.local_get(0); a.op(0x6C); a.local_set(8)

    # 1. Populate A & B with LCG
    a.i32_const(0); a.local_set(2)
    a.loop()
    a.local_get(1); a.i32_const(1664525); a.op(0x6C); a.i32_const(1013904223); a.op(0x6A); a.local_tee(1)
    a.i32_const(16); a.op(0x75); a.local_set(5)
    a.local_get(2); a.i32_const(2); a.op(0x74); a.local_get(5); a.i32_store(0x0000)
    a.local_get(1); a.i32_const(1664525); a.op(0x6C); a.i32_const(1013904223); a.op(0x6A); a.local_tee(1)
    a.i32_const(16); a.op(0x75); a.local_set(5)
    a.local_get(2); a.i32_const(2); a.op(0x74); a.local_get(5); a.i32_store(0x1000)
    a.local_get(2); a.i32_const(1); a.op(0x6A); a.local_tee(2)
    a.local_get(8); a.op(0x48); a.br_if(0)
    a.end()

    # 2. Triple-loop C[i,j] = sum_k A[i,k] * B[k,j] + FNV-1a digest
    a.i32_const(-2128831035); a.local_set(6)  # 0x811C9DC5
    a.i32_const(0); a.local_set(2)
    a.loop()
    a.i32_const(0); a.local_set(3)
    a.loop()
    a.i32_const(0); a.local_set(5)  # sum = 0
    a.i32_const(0); a.local_set(4)  # k = 0
    a.loop()
    a.local_get(2); a.local_get(0); a.op(0x6C); a.local_get(4); a.op(0x6A); a.i32_const(2); a.op(0x74); a.i32_load(0x0000)
    a.local_get(4); a.local_get(0); a.op(0x6C); a.local_get(3); a.op(0x6A); a.i32_const(2); a.op(0x74); a.i32_load(0x1000)
    a.op(0x6C)
    a.local_get(5); a.op(0x6A); a.local_set(5)
    a.local_get(4); a.i32_const(1); a.op(0x6A); a.local_tee(4)
    a.local_get(0); a.op(0x48); a.br_if(0)
    a.end()
    a.local_get(2); a.local_get(0); a.op(0x6C); a.local_get(3); a.op(0x6A); a.i32_const(2); a.op(0x74); a.local_set(7)
    a.local_get(7); a.local_get(5); a.i32_store(0x2000)
    a.local_get(6); a.local_get(5); a.op(0x73); a.i32_const(16777619); a.op(0x6C); a.local_set(6)
    a.local_get(3); a.i32_const(1); a.op(0x6A); a.local_tee(3)
    a.local_get(0); a.op(0x48); a.br_if(0)
    a.end()
    a.local_get(2); a.i32_const(1); a.op(0x6A); a.local_tee(2)
    a.local_get(0); a.op(0x48); a.br_if(0)
    a.end()

    a.local_get(6)
    a.op(0x0F)  # explicit W3C return
    a.end()
    return build_wasm_module([I32, I32], [I32], [(7, I32)], bytes(a.buf), export_name="matmul_hash", memory_pages=1)


def main() -> int:
    sieve_b = gen_sieve_crc()
    matmul_b = gen_matmul_int()
    p_sieve = os.path.join(SCRIPT_DIR, "w3c_sieve_crc.wasm")
    p_matmul = os.path.join(SCRIPT_DIR, "w3c_matmul_int.wasm")
    open(p_sieve, "wb").write(sieve_b)
    open(p_matmul, "wb").write(matmul_b)

    js = f"""
const fs = require('fs');
function run(p, fn, a, b) {{
  const buf = fs.readFileSync(p);
  if (!WebAssembly.validate(buf)) throw new Error('Invalid W3C wasm: ' + p);
  const inst = new WebAssembly.Instance(new WebAssembly.Module(buf), {{}});
  const r = inst.exports[fn](a, b) >>> 0;
  console.log(fn + '(' + a + ',' + b + ') bytes=' + buf.length + ' V8_HEX=0x' + r.toString(16).toUpperCase().padStart(8, '0'));
}}
run({p_sieve!r}, 'sieve_crc', 2048, 4);
run({p_matmul!r}, 'matmul_hash', 16, 4951);
"""
    subprocess.run(["node", "-e", js], check=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
