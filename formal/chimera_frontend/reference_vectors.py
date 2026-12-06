# SPDX-License-Identifier: Apache-2.0
"""Check published bytes independently with LLVM MC and a WebAssembly engine."""
import json
import re
import subprocess


def encoded(triple, assembly, extra_args=()):
    result = subprocess.run(
        ["clang", "-cc1as", "-triple", triple, *extra_args, "-filetype", "asm", "-show-encoding", "-o", "-", "-"],
        input=assembly + "\n", text=True, capture_output=True, check=True)
    return [bytes(int(byte, 16) for byte in row.split(",")).hex()
            for row in re.findall(r"encoding: \[([^\]]+)\]", result.stdout)]


def wasm_module(code):
    # () -> i32, single exported function f, no locals. Every section here is <128 B.
    def section(kind, body):
        return bytes([kind, len(body)]) + body
    body = b"\x00" + code + b"\x0b"
    return (b"\x00asm\x01\x00\x00\x00" + section(1, bytes.fromhex("01 60 00 01 7f"))
            + section(3, b"\x01\x00") + section(7, bytes.fromhex("01 01 66 00 00"))
            + section(10, bytes([1, len(body)]) + body)).hex()


def main():
    a64_hex = encoded(
        "aarch64-none-elf",
        "\n".join([
            "nop",
            "add x0, x1, x2",
            "add x0, x1, #1",
            "add sp, sp, #16",
            "add x3, xzr, x1",
            "cmp sp, #0",
            "csel x0, x1, x2, eq",
            "svc #0",
        ]),
        extra_args=("-target-feature", "+v8.2a"),
    )
    assert a64_hex == [
        "1f2003d5",
        "2000028b",
        "20040091",
        "ff430091",
        "e303018b",
        "ff0300f1",
        "2000829a",
        "010000d4",
    ], a64_hex

    x86_hex = encoded(
        "x86_64-pc-linux",
        "\n".join([
            "nop",
            "bsrl %ecx, %eax",
            "bsrq %rcx, %rax",
            "lzcntl %ecx, %eax",
            "tzcntl %ecx, %eax",
            "addl %ecx, %eax",
            "syscall",
            "vpaddd %ymm2, %ymm1, %ymm0",
        ]),
        extra_args=("-target-feature", "+avx2,+bmi,+lzcnt"),
    )
    assert x86_hex == [
        "90",
        "0fbdc1",
        "480fbdc1",
        "f30fbdc1",
        "f30fbcc1",
        "01c8",
        "0f05",
        "c5f5fec2",
    ], x86_hex

    cases = []
    def case(name, insns, expected):
        cases.append([name, wasm_module(insns), expected])
    for count in (13, 14):
        # One selector, all indices including default reach the same block end.
        table = bytes([0x0e, count]) + bytes(count + 1)
        case(f"br_table_{len(table)}B", bytes.fromhex("02 40 41 00") + table + bytes.fromhex("0b 41 07"), 7)
    for suffix, expected in ((b"\x00\x00", 0), (b"\x01\x00", 65536)):
        literal = bytes.fromhex("fd 0c") + bytes(14) + suffix
        case(f"v128.const_lane3_{expected}", literal + bytes.fromhex("fd 1b 03"), expected)
    case("padded_i32_zero", bytes.fromhex("41 80 80 80 80 00"), 0)
    case("invalid_i32_last", bytes.fromhex("41 80 80 80 80 08"), None)
    case("invalid_i64_last", b"\x42" + b"\x80"*9 + b"\x01\xa7", None)
    case("valid_i64_2pow35", b"\x42" + b"\x80"*5 + bytes.fromhex("01 42 23 88 a7"), 1)
    case("valid_i64_min_padded", b"\x42" + b"\x80"*9 + bytes.fromhex("7f 42 3f 88 a7"), 1)
    program = """
const fs = require('fs');
for (const [name, hex, want] of JSON.parse(fs.readFileSync(0, 'utf8'))) {
    const bytes = Buffer.from(hex, 'hex');
    const valid = WebAssembly.validate(bytes);
    if (valid !== (want !== null)) throw Error(name + ' validation=' + valid);
    if (valid && new WebAssembly.Instance(new WebAssembly.Module(bytes)).exports.f() !== want)
        throw Error(name + ' wrong result');
    console.log(name + ' ' + (valid ? 'valid result=' + want : 'invalid'));
}
"""
    subprocess.run(["node", "-e", program], input=json.dumps(cases), text=True, check=True)
    print(f"PASS: {len(a64_hex) + len(x86_hex)} assembly encodings and {len(cases)} independent Wasm modules.")


if __name__ == "__main__":
    main()
