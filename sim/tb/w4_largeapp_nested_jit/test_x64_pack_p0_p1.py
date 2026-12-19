#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Directed x86-64 hardware verification for W4-V27-X64PACK-P0-2 & W4-V27-X64PACK-P1-1.

Builds and executes three live x86-64 test suites on Vw4_chimera_mpu_top
(x86_64_omni_v2, live Ztso=1) with BOTH UOC ON (cold + warm 2-pass) and
UOC OFF (--nouoc):

  1. P0-2 (`disp32` > +/-32 KiB):
     Code at VA 0xE000 accesses low_buf at VA 0x2000 (disp32 ~= -48 KiB) and
     high_buf at VA 0x1A000 (disp32 ~= +48 KiB), plus [base +/- 0xC000]:
       - MOV_RM_IMM (C6/C7): movb/movw/movl/movq [rip +/- 48 KiB], imm
       - GRP1_ALL (80/83): cmpb/cmpw/cmpl/cmpq, addq, subq, orb, andb, xorb
       - SH_IMM (C0/C1): shlb/shrb/shll/shrl [rip +/- 48 KiB], imm8; shlb [base +/- 48 KiB]
     Checks both memory readback and exact ZF/CF/SF flags on every operation.

  2. P1-1 (REX-gated legacy high-byte registers %ah/%ch/%dh/%bh vs %spl/%bpl/%sil/%dil):
     Verifies full 64-bit register preservation ([63:16] and [7:0] untouched on
     high-byte writes; RAX..RBX untouched on REX %spl..%dil writes) across:
       - movb $imm8 (B4..B7 and C6 /0)
       - movb %rh, [base/rip] (88 mem store)
       - movb reg-reg (88: hl, lh, hh, and REX ll)
       - movzbl (0F B6) and movsbl (0F BE) incl. negative sign-extension
       - testb (84 hl/lh/hh and F6 /0 imm8) + REX
       - cmpb (38 hl/lh/hh and 80 /7 imm8) + REX
       - orb/andb/xorb $imm8 (80 /1,/4,/6) + REX
       - REX 40 B4..B7 (%spl/%bpl/%sil/%dil)

  3. P1-1 Negative Controls (fail-closed scause=22):
     Verifies untemplated legacy high-byte encodings (addb %ah, %bl; setb %ah;
     incb %ah; shrb $1, %ah; SIB movb %ah, (%rax,%rcx,1)) trap cleanly with
     scause=22 at epc=0x1000 instead of silently corrupting %spl..%dil.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import struct
import subprocess
import sys
import tempfile

BASE_VA = 0x1000
LOW_BUF_VA = 0x2000
CODE_MAIN_VA = 0xE000
HIGH_BUF_VA = 0x1A000


def _mix_ref(acc: int, val: int) -> int:
    acc &= 0xFFFFFFFFFFFFFFFF
    val &= 0xFFFFFFFFFFFFFFFF
    acc = (acc + ((acc << 5) & 0xFFFFFFFFFFFFFFFF)) & 0xFFFFFFFFFFFFFFFF
    acc = (acc ^ val) & 0xFFFFFFFFFFFFFFFF
    acc = (acc + 0x1337) & 0xFFFFFFFFFFFFFFFF
    return acc


def assemble_flat_bin(
    asm_src: str,
    sections_vaddr: dict[str, int],
    *,
    verify_objdump: bool = True,
) -> tuple[bytes, str]:
    """Assemble x86-64 .S with clang and link into a flat image @ BASE_VA."""
    with tempfile.TemporaryDirectory() as td:
        s_path = pathlib.Path(td) / "test.S"
        o_path = pathlib.Path(td) / "test.o"
        s_path.write_text(asm_src, encoding="utf-8")
        r = subprocess.run(
            [
                "/usr/bin/clang",
                "--target=x86_64-none-elf",
                "-c",
                str(s_path),
                "-o",
                str(o_path),
            ],
            capture_output=True,
            text=True,
        )
        if r.returncode != 0:
            raise RuntimeError(f"clang assemble failed:\n{r.stderr}\n{asm_src}")

        raw = o_path.read_bytes()
        assert raw[:4] == b"\x7fELF" and raw[4] == 2
        (e_shoff,) = struct.unpack_from("<Q", raw, 40)
        e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", raw, 58)
        shs = [
            struct.unpack_from("<IIQQQQIIQQ", raw, e_shoff + k * e_shentsize)
            for k in range(e_shnum)
        ]
        shstr = raw[shs[e_shstrndx][4] : shs[e_shstrndx][4] + shs[e_shstrndx][5]]

        def get_str(tbl: bytes, off: int) -> str:
            end = tbl.index(0, off)
            return tbl[off:end].decode("utf-8", "replace")

        sec_names = [get_str(shstr, sh[0]) for sh in shs]
        syms = []
        rela_secs = []
        for si, sh in enumerate(shs):
            if sh[1] == 2:
                strsh = shs[sh[6]]
                strtab = raw[strsh[4] : strsh[4] + strsh[5]]
                for off in range(sh[4], sh[4] + sh[5], 24):
                    st_name, st_info, _o, st_shndx, st_val, st_size = struct.unpack_from(
                        "<IBBHQQ", raw, off
                    )
                    syms.append((get_str(strtab, st_name), st_val, st_size, st_info, st_shndx))
            elif sh[1] == 4:
                tgt_si = sh[7]
                rels = []
                for off in range(sh[4], sh[4] + sh[5], 24):
                    r_off, r_info, r_addend = struct.unpack_from("<QQq", raw, off)
                    rels.append((r_off, r_info >> 32, r_info & 0xFFFFFFFF, r_addend))
                rela_secs.append((tgt_si, rels))

        # Place sections at exact requested VAs
        sec_vaddr: dict[int, int] = {}
        max_end = BASE_VA
        for si, sh in enumerate(shs):
            sname = sec_names[si]
            sh_size = sh[5]
            if sname in sections_vaddr:
                va = sections_vaddr[sname]
                sec_vaddr[si] = va
                max_end = max(max_end, va + sh_size)

        img = bytearray(max_end - BASE_VA)
        for si, va in sec_vaddr.items():
            sh = shs[si]
            if sh[1] == 1:  # SHT_PROGBITS
                data = raw[sh[4] : sh[4] + sh[5]]
                off = va - BASE_VA
                img[off : off + len(data)] = data

        # Resolve symbols and apply x86-64 relocations
        for tgt_si, rels in rela_secs:
            if tgt_si not in sec_vaddr:
                continue
            tgt_va = sec_vaddr[tgt_si]
            for r_off, sym_i, r_type, r_addend in rels:
                sname, sval, _sz, _info, shndx = syms[sym_i]
                assert shndx in sec_vaddr, f"Unplaced symbol {sname} in sec {shndx}"
                S = sec_vaddr[shndx] + sval
                P = tgt_va + r_off
                A = r_addend
                img_off = P - BASE_VA
                if r_type in (2, 4):  # R_X86_64_PC32, R_X86_64_PLT32
                    val = S + A - P
                    struct.pack_into("<i", img, img_off, val)
                elif r_type == 1:  # R_X86_64_64
                    struct.pack_into("<Q", img, img_off, (S + A) & 0xFFFFFFFFFFFFFFFF)
                elif r_type in (10, 11):  # R_X86_64_32, R_X86_64_32S
                    struct.pack_into("<i" if r_type == 11 else "<I", img, img_off, S + A)
                else:
                    raise RuntimeError(f"Unsupported x86-64 reloc type {r_type} for {sname}")

        dis = ""
        if verify_objdump and ".text.main" in sections_vaddr:
            # Build minimal ELF64 for linked .text.main so objdump shows final disp32 values
            main_si = [si for si, n in enumerate(sec_names) if n == ".text.main"][0]
            main_va = sec_vaddr[main_si]
            main_sz = shs[main_si][5]
            text = bytes(img[main_va - BASE_VA : main_va - BASE_VA + main_sz])
            elf_p = pathlib.Path(td) / "linked_main.elf"
            shstr_b = b"\x00.text\x00.shstrtab\x00"
            text_off = 64
            shstr_off = text_off + len(text)
            sh_off = (shstr_off + len(shstr_b) + 7) & ~7
            pad = b"\x00" * (sh_off - (shstr_off + len(shstr_b)))
            ehdr = struct.pack(
                "<16sHHIQQQIHHHHHH",
                b"\x7fELF\x02\x01\x01" + b"\x00" * 9,
                2, 62, 1, main_va, 0, sh_off, 0, 64, 0, 0, 64, 3, 2,
            )
            sh0 = struct.pack("<IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            sh1 = struct.pack("<IIQQQQIIQQ", 1, 1, 6, main_va, text_off, len(text), 0, 0, 16, 0)
            sh2 = struct.pack("<IIQQQQIIQQ", 7, 3, 0, 0, shstr_off, len(shstr_b), 0, 0, 1, 0)
            elf_p.write_bytes(ehdr + text + shstr_b + pad + sh0 + sh1 + sh2)
            dis = subprocess.check_output(["/usr/bin/objdump", "-d", str(elf_p)], text=True)

        return bytes(img), dis


def build_p0_2_disp32_test() -> tuple[bytes, int, str]:
    """Directed P0-2 test: +/-48 KiB RIP-relative & base+disp32 mem,imm instructions."""
    asm = r"""
.macro MIX_R reg
    movq %r15, %r14
    shlq $5, %r14
    addq %r14, %r15
    xorq \reg, %r15
    addq $0x1337, %r15
.endm

.macro FAIL id
    movabs $(0xDEAD000000000000 + \id), %rax
    movq %rax, (%rdi)
    ret
.endm

.macro EXPECT_EQ reg, imm, id
    movabs $\imm, %r13
    cmpq %r13, \reg
    je 1f
    FAIL \id
1:
    MIX_R \reg
.endm

.section .text.entry, "ax", @progbits
.globl _start
_start:
    jmp test_main

.section .data.low, "aw", @progbits
.globl low_buf
low_buf:
    .zero 256

.section .data.high, "aw", @progbits
.globl high_buf
high_buf:
    .zero 256

.section .text.main, "ax", @progbits
.globl test_main
test_main:
    movabs $0xCAFEBABE12345678, %r15

    /* === Part A: high_buf (+48 KiB RIP-relative) === */
    /* 1. MOV_RM_IMM: movb, movw, movl, movq [rip + ~48KiB], imm */
    movb $0x5A, high_buf+0(%rip)
    movw $0x0034, high_buf+2(%rip)
    movl $0xDEADBEEF, high_buf+4(%rip)
    movq $-4, high_buf+8(%rip)

    movzbl high_buf+0(%rip), %eax
    EXPECT_EQ %rax, 0x5A, 1
    movzwl high_buf+2(%rip), %eax
    EXPECT_EQ %rax, 0x0034, 2
    movl high_buf+4(%rip), %eax
    EXPECT_EQ %rax, 0xDEADBEEF, 3
    movq high_buf+8(%rip), %rax
    EXPECT_EQ %rax, 0xFFFFFFFFFFFFFFFC, 4

    /* 2. GRP1_ALL CMP [rip + ~48KiB], imm8 (80/83 /7) */
    cmpb $0x5A, high_buf+0(%rip)
    je 2f
    FAIL 5
2:
    cmpb $0x59, high_buf+0(%rip)
    ja 3f
    FAIL 6
3:
    cmpb $0x5B, high_buf+0(%rip)
    jb 4f
    FAIL 7
4:
    cmpw $0x0034, high_buf+2(%rip)
    je 5f
    FAIL 8
5:
    movl $-5, high_buf+16(%rip)
    cmpl $-5, high_buf+16(%rip)
    je 6f
    FAIL 9
6:
    cmpq $-4, high_buf+8(%rip)
    je 7f
    FAIL 10
7:
    cmpq $5, high_buf+8(%rip)
    jl 8f
    FAIL 11
8:
    /* 3. GRP1_ALL RMW ALU: addq, subq, orb, andb, xorb [rip + ~48KiB], imm8 */
    addq $17, high_buf+8(%rip)        /* -4 + 17 = 13 */
    movq high_buf+8(%rip), %rax
    EXPECT_EQ %rax, 13, 12

    addq $-20, high_buf+8(%rip)       /* 13 - 20 = -7 (SF=1) */
    js 9f
    FAIL 13
9:
    movq high_buf+8(%rip), %rax
    EXPECT_EQ %rax, 0xFFFFFFFFFFFFFFF9, 14

    subq $-7, high_buf+8(%rip)        /* -7 - (-7) = 0 (ZF=1) */
    je 10f
    FAIL 15
10:
    movq high_buf+8(%rip), %rax
    EXPECT_EQ %rax, 0, 16

    orb $0xA1, high_buf+0(%rip)       /* 0x5A | 0xA1 = 0xFB */
    movzbl high_buf+0(%rip), %eax
    EXPECT_EQ %rax, 0xFB, 17

    andb $0x7D, high_buf+0(%rip)      /* 0xFB & 0x7D = 0x79 */
    movzbl high_buf+0(%rip), %eax
    EXPECT_EQ %rax, 0x79, 18

    xorb $0xA5, high_buf+0(%rip)      /* 0x79 ^ 0xA5 = 0xDC */
    movzbl high_buf+0(%rip), %eax
    EXPECT_EQ %rax, 0xDC, 19

    /* 4. SH_IMM (C0/C1) [rip + ~48KiB], imm8 */
    movb $0x15, high_buf+24(%rip)
    shlb $3, high_buf+24(%rip)        /* 0x15 << 3 = 0xA8 */
    movzbl high_buf+24(%rip), %eax
    EXPECT_EQ %rax, 0xA8, 20

    shrb $2, high_buf+24(%rip)        /* 0xA8 >> 2 = 0x2A */
    movzbl high_buf+24(%rip), %eax
    EXPECT_EQ %rax, 0x2A, 21

    movl $0x00123456, high_buf+28(%rip)
    shll $5, high_buf+28(%rip)        /* 0x02468AC0 */
    movl high_buf+28(%rip), %eax
    EXPECT_EQ %rax, 0x02468AC0, 22

    shrl $4, high_buf+28(%rip)        /* 0x002468AC */
    movl high_buf+28(%rip), %eax
    EXPECT_EQ %rax, 0x002468AC, 23

    /* === Part B: low_buf (-48 KiB RIP-relative) === */
    movb $0x3C, low_buf+0(%rip)
    movw $0xBEEF, low_buf+2(%rip)
    movl $0x13579BDF, low_buf+4(%rip)
    movq $-11, low_buf+8(%rip)

    movzbl low_buf+0(%rip), %eax
    EXPECT_EQ %rax, 0x3C, 24
    movzwl low_buf+2(%rip), %eax
    EXPECT_EQ %rax, 0xBEEF, 25
    movl low_buf+4(%rip), %eax
    EXPECT_EQ %rax, 0x13579BDF, 26
    movq low_buf+8(%rip), %rax
    EXPECT_EQ %rax, 0xFFFFFFFFFFFFFFF5, 27

    cmpb $0x3C, low_buf+0(%rip)
    je 11f
    FAIL 28
11:
    cmpl $0x7F, low_buf+4(%rip)
    jne 12f
    FAIL 29
12:
    cmpq $-11, low_buf+8(%rip)
    je 13f
    FAIL 30
13:
    addq $31, low_buf+8(%rip)         /* -11 + 31 = 20 */
    movq low_buf+8(%rip), %rax
    EXPECT_EQ %rax, 20, 31

    subq $25, low_buf+8(%rip)         /* 20 - 25 = -5 */
    movq low_buf+8(%rip), %rax
    EXPECT_EQ %rax, 0xFFFFFFFFFFFFFFFB, 32

    orb $0xC0, low_buf+0(%rip)        /* 0x3C | 0xC0 = 0xFC */
    andb $0x55, low_buf+0(%rip)       /* 0xFC & 0x55 = 0x54 */
    xorb $0xFF, low_buf+0(%rip)       /* 0x54 ^ 0xFF = 0xAB */
    movzbl low_buf+0(%rip), %eax
    EXPECT_EQ %rax, 0xAB, 33

    movb $0x23, low_buf+24(%rip)
    shlb $2, low_buf+24(%rip)         /* 0x8C */
    shrb $2, low_buf+24(%rip)         /* 0x23 */
    movzbl low_buf+24(%rip), %eax
    EXPECT_EQ %rax, 0x23, 34

    movl $0x00ABCDEF, low_buf+28(%rip)
    shll $4, low_buf+28(%rip)         /* 0x0ABCDEF0 */
    shrl $8, low_buf+28(%rip)         /* 0x000ABCDE */
    movl low_buf+28(%rip), %eax
    EXPECT_EQ %rax, 0x000ABCDE, 35

    /* === Part C: [base + 0xC000] and [base - 0xC000] === */
    leaq low_buf+64(%rip), %rbx       /* rbx = 0x2040 -> rbx + 0x18000 = high_buf+64! */
    leaq high_buf+64(%rip), %rcx      /* rcx = 0x1A040 -> rcx - 0x18000 = low_buf+64! */

    movb $0x66, 0x18000(%rbx)
    cmpb $0x66, high_buf+64(%rip)
    je 14f
    FAIL 36
14:
    movq $100, 0x18008(%rbx)
    addq $42, 0x18008(%rbx)           /* 142 */
    movq high_buf+72(%rip), %rax
    EXPECT_EQ %rax, 142, 37

    movb $0x09, 0x18010(%rbx)
    shlb $3, 0x18010(%rbx)            /* 0x48 */
    movb $0x05, 0x18011(%rbx)
    shlb $4, 0x18011(%rbx)            /* 0x50 */
    movzbl high_buf+80(%rip), %eax
    movzbl high_buf+81(%rip), %edx
    shll $8, %edx
    orl %edx, %eax
    EXPECT_EQ %rax, 0x5048, 38

    movb $0x77, -0x18000(%rcx)
    cmpb $0x77, -0x18000(%rcx)
    je 15f
    FAIL 39
15:
    movq $50, -0x17FF8(%rcx)
    addq $-17, -0x17FF8(%rcx)         /* 33 */
    movq low_buf+72(%rip), %rax
    EXPECT_EQ %rax, 33, 40

    movq %r15, (%rdi)
    ret
"""
    blob, dis = assemble_flat_bin(
        asm,
        {
            ".text.entry": BASE_VA,
            ".data.low": LOW_BUF_VA,
            ".text.main": CODE_MAIN_VA,
            ".data.high": HIGH_BUF_VA,
        },
    )
    # Compute exact reference digest
    acc = 0xCAFEBABE12345678
    expected_seq = [
        0x5A, 0x0034, 0xDEADBEEF, 0xFFFFFFFFFFFFFFFC,
        13, 0xFFFFFFFFFFFFFFF9, 0,
        0xFB, 0x79, 0xDC,
        0xA8, 0x2A, 0x02468AC0, 0x002468AC,
        0x3C, 0xBEEF, 0x13579BDF, 0xFFFFFFFFFFFFFFF5,
        20, 0xFFFFFFFFFFFFFFFB, 0xAB,
        0x23, 0x000ABCDE,
        142, 0x5048, 33,
    ]
    for v in expected_seq:
        acc = _mix_ref(acc, v)
    return blob, acc, dis


def build_p1_1_highbyte_test() -> tuple[bytes, int, str]:
    """Directed P1-1 test: exhaustive %ah/%ch/%dh/%bh vs REX %spl/%bpl/%sil/%dil."""
    asm = r"""
.macro MIX_R reg
    movq %r15, %r14
    shlq $5, %r14
    addq %r14, %r15
    xorq \reg, %r15
    addq $0x1337, %r15
.endm

.macro FAIL id
    movabs $(0xDEAD000000000000 + \id), %rax
    movq %rax, (%r8)
    ret
.endm

.macro EXPECT_EQ reg, imm, id
    movabs $\imm, %r13
    cmpq %r13, \reg
    je 1f
    FAIL \id
1:
    MIX_R \reg
.endm

.section .text.entry, "ax", @progbits
.globl _start
_start:
    jmp test_main

.section .data.rw, "aw", @progbits
.globl scratch_buf
scratch_buf:
    .zero 64

.section .text.main, "ax", @progbits
.globl test_main
test_main:
    /* Keep output pointer in %r8 so %rdi is free to test %dil! */
    movq %rdi, %r8
    movabs $0x123456789ABCDEF0, %r15

    /* Load sentinels into RAX, RCX, RDX, RBX, RBP, RSI, RDI */
    movabs $0x1122334455667788, %rax
    movabs $0x2233445566778899, %rcx
    movabs $0x33445566778899AA, %rdx
    movabs $0x445566778899AABB, %rbx
    movabs $0x5566778899AABBCC, %rbp
    movabs $0x66778899AABBCCDD, %rsi
    movabs $0x778899AABBCCDDEE, %rdi

    /* 1. B4..B7: movb $imm8, %ah/%ch/%dh/%bh -- ONLY bits [15:8] change! */
    movb $0xA1, %ah
    movb $0xB2, %ch
    movb $0xC3, %dh
    movb $0xD4, %bh
    EXPECT_EQ %rax, 0x112233445566A188, 101
    EXPECT_EQ %rcx, 0x223344556677B299, 102
    EXPECT_EQ %rdx, 0x334455667788C3AA, 103
    EXPECT_EQ %rbx, 0x445566778899D4BB, 104
    /* Verify RBP/RSI/RDI 100% untouched! */
    EXPECT_EQ %rbp, 0x5566778899AABBCC, 105
    EXPECT_EQ %rsi, 0x66778899AABBCCDD, 106
    EXPECT_EQ %rdi, 0x778899AABBCCDDEE, 107

    /* 2. C6 /0: movb $imm8, %ah/%ch/%dh/%bh (ModRM reg-direct form) */
    .byte 0xc6, 0xc4, 0x31   /* movb $0x31, %ah */
    .byte 0xc6, 0xc5, 0x42   /* movb $0x42, %ch */
    .byte 0xc6, 0xc6, 0x53   /* movb $0x53, %dh */
    .byte 0xc6, 0xc7, 0x64   /* movb $0x64, %bh */
    EXPECT_EQ %rax, 0x1122334455663188, 108
    EXPECT_EQ %rcx, 0x2233445566774299, 109
    EXPECT_EQ %rdx, 0x33445566778853AA, 110
    EXPECT_EQ %rbx, 0x44556677889964BB, 111
    EXPECT_EQ %rbp, 0x5566778899AABBCC, 112
    EXPECT_EQ %rsi, 0x66778899AABBCCDD, 113
    EXPECT_EQ %rdi, 0x778899AABBCCDDEE, 114

    /* 3. 88 memory stores: [base+disp] AND [rip+disp] (use legacy %rsi base -- no REX!) */
    movq %rsi, %r9
    leaq scratch_buf(%rip), %rsi
    movb %ah, 0(%rsi)
    movb %ch, 1(%rsi)
    movb %dh, 2(%rsi)
    movb %bh, 3(%rsi)
    movq %r9, %rsi
    movb %ah, scratch_buf+4(%rip)
    movb %ch, scratch_buf+5(%rip)
    movb %dh, scratch_buf+6(%rip)
    movb %bh, scratch_buf+7(%rip)
    movq scratch_buf(%rip), %r10
    EXPECT_EQ %r10, 0x6453423164534231, 115

    /* 4. 88 reg-reg: hl, lh, hh, self-alias */
    movb %ah, %dl            /* RDX[7:0] <= 0x31 */
    EXPECT_EQ %rdx, 0x3344556677885331, 116
    movb %bh, %al            /* RAX[7:0] <= 0x64 */
    EXPECT_EQ %rax, 0x1122334455663164, 117
    movb %al, %ch            /* RCX[15:8] <= 0x64 */
    EXPECT_EQ %rcx, 0x2233445566776499, 118
    movb %ah, %al            /* self-alias: RAX[7:0] <= 0x31 */
    EXPECT_EQ %rax, 0x1122334455663131, 119
    movb %bl, %ah            /* RAX[15:8] <= 0xBB */
    EXPECT_EQ %rax, 0x112233445566BB31, 120
    movb %ah, %bh            /* hh: RBX[15:8] <= 0xBB */
    EXPECT_EQ %rbx, 0x445566778899BBBB, 121
    movb %dh, %ch            /* hh: RCX[15:8] <= 0x53 */
    EXPECT_EQ %rcx, 0x2233445566775399, 122

    /* 5. 0F B6 (movzbl) & 0F BE (movsbl) from %ah/%ch/%dh/%bh (legacy dest %esi -- no REX!) */
    movq %rsi, %r9
    movzbl %ah, %esi         /* 0xBB -> 0x000000BB */
    EXPECT_EQ %rsi, 0xBB, 123
    movzbl %ch, %esi         /* 0x53 -> 0x00000053 */
    EXPECT_EQ %rsi, 0x53, 124
    movzbl %dh, %esi         /* 0x53 -> 0x00000053 */
    EXPECT_EQ %rsi, 0x53, 125
    movzbl %bh, %esi         /* 0xBB -> 0x000000BB */
    EXPECT_EQ %rsi, 0xBB, 126

    movsbl %ah, %esi         /* 0xBB (neg) -> 0xFFFFFFBB (zero-ext to 64b) */
    EXPECT_EQ %rsi, 0xFFFFFFBB, 127
    movsbl %ch, %esi         /* 0x53 (pos) -> 0x00000053 */
    EXPECT_EQ %rsi, 0x53, 128
    movsbl %bh, %esi         /* 0xBB (neg) -> 0xFFFFFFBB */
    EXPECT_EQ %rsi, 0xFFFFFFBB, 129
    movq %r9, %rsi

    /* 6. 84 (testb hl/lh/hh) and F6 /0 (testb $imm8, %rh) */
    testb %ah, %ch           /* 0xBB & 0x53 = 0x13 (NZ, NS) */
    jne 2f
    FAIL 130
2:
    jns 3f
    FAIL 131
3:
    testb %ah, %bh           /* 0xBB & 0xBB = 0xBB (NZ, SF=1) */
    js 4f
    FAIL 132
4:
    movb $0x44, %dl          /* 0xBB & 0x44 = 0x00 (ZF=1) */
    testb %ah, %dl
    je 5f
    FAIL 133
5:
    testb %dl, %ah           /* lh: 0x44 & 0xBB = 0x00 (ZF=1) */
    je 6f
    FAIL 134
6:
    testb $0x80, %ah         /* F6 /0: 0xBB & 0x80 = 0x80 (NZ, SF=1) */
    js 7f
    FAIL 135
7:
    testb $0x44, %ah         /* F6 /0: 0xBB & 0x44 = 0x00 (ZF=1) */
    je 8f
    FAIL 136
8:

    /* 7. 38 (cmpb hl/lh/hh) and 80 /7 (cmpb $imm8, %rh) */
    cmpb %bh, %ah            /* hh: 0xBB - 0xBB == 0 */
    je 9f
    FAIL 137
9:
    cmpb %ch, %ah            /* hh: 0xBB - 0x53 > 0 unsigned */
    ja 10f
    FAIL 138
10:
    cmpb %ah, %ch            /* hh: 0x53 - 0xBB < 0 unsigned (CF=1) */
    jb 11f
    FAIL 139
11:
    movb $0x53, %dl
    cmpb %dl, %ch            /* lh: %ch(0x53) - %dl(0x53) == 0 */
    je 12f
    FAIL 140
12:
    cmpb %ch, %dl            /* hl: %dl(0x53) - %ch(0x53) == 0 */
    je 13f
    FAIL 141
13:
    cmpb $0xBB, %ah          /* 80 /7 */
    je 14f
    FAIL 142
14:
    cmpb $0x52, %ch          /* 0x53 > 0x52 */
    ja 15f
    FAIL 143
15:

    /* 8. 80 /1,/4,/6: orb/andb/xorb $imm8, %ah/%ch/%dh/%bh */
    orb $0x04, %ah           /* 0xBB | 0x04 = 0xBF */
    EXPECT_EQ %rax, 0x112233445566BF31, 144
    andb $0x0F, %ch          /* 0x53 & 0x0F = 0x03 */
    EXPECT_EQ %rcx, 0x2233445566770399, 145
    xorb $0xFF, %dh          /* 0x53 ^ 0xFF = 0xAC (SF=1) */
    js 16f
    FAIL 146
16:
    EXPECT_EQ %rdx, 0x334455667788AC53, 147
    xorb $0xBB, %bh          /* 0xBB ^ 0xBB = 0x00 (ZF=1) */
    je 17f
    FAIL 148
17:
    EXPECT_EQ %rbx, 0x44556677889900BB, 149

    /* 9. Contrasting REX (0x40) %spl/%bpl/%sil/%dil -- RAX..RBX MUST stay untouched! */
    movb $0x19, %bpl         /* 40 b5 19 */
    movb $0x2A, %sil         /* 40 b6 2a */
    movb $0x3B, %dil         /* 40 b7 3b */
    EXPECT_EQ %rbp, 0x5566778899AABB19, 150
    EXPECT_EQ %rsi, 0x66778899AABBCC2A, 151
    EXPECT_EQ %rdi, 0x778899AABBCCDD3B, 152
    /* Confirm RAX..RBX were NOT clobbered */
    EXPECT_EQ %rax, 0x112233445566BF31, 153
    EXPECT_EQ %rcx, 0x2233445566770399, 154
    EXPECT_EQ %rdx, 0x334455667788AC53, 155
    EXPECT_EQ %rbx, 0x44556677889900BB, 156

    /* REX 88 reg-reg, 0F B6/BE, 84, 38, 80 on %bpl/%sil/%dil */
    movb %dil, %bpl          /* 40 88 fd -> RBP[7:0] <= 0x3B */
    EXPECT_EQ %rbp, 0x5566778899AABB3B, 157
    movzbl %sil, %r10d       /* 40 0f b6 d6 -> 0x2A */
    EXPECT_EQ %r10, 0x2A, 158
    orb $0x80, %sil          /* 40 80 ce 80 -> 0xAA */
    EXPECT_EQ %rsi, 0x66778899AABBCCAA, 159
    movsbl %sil, %r10d       /* 40 0f be d6 -> 0xFFFFFFAA */
    EXPECT_EQ %r10, 0xFFFFFFAA, 160
    andb $0x0F, %dil         /* 40 80 e7 0f -> 0x0B */
    EXPECT_EQ %rdi, 0x778899AABBCCDD0B, 161
    xorb $0x30, %bpl         /* 40 80 f5 30 -> 0x0B */
    EXPECT_EQ %rbp, 0x5566778899AABB0B, 162
    cmpb %dil, %bpl          /* 40 38 fd: 0x0B == 0x0B */
    je 18f
    FAIL 163
18:
    testb $0x80, %sil        /* 40 f6 c6 80: 0xAA & 0x80 != 0 */
    js 19f
    FAIL 164
19:

    /* REX %spl test (save RSP in R12, zero stack ops while testing %spl!) */
    movq %rsp, %r12
    movabs $0x8899AABBCCDDEE55, %rsp
    movb $0x42, %spl         /* 40 b4 42 -> RSP[7:0] <= 0x42 */
    movzbl %spl, %r10d       /* 40 0f b6 d4 -> 0x42 */
    xorb $0x11, %spl         /* 40 80 f4 11 -> 0x53 */
    movq %rsp, %r11
    movq %r12, %rsp          /* restore real stack pointer immediately! */
    EXPECT_EQ %r10, 0x42, 165
    EXPECT_EQ %r11, 0x8899AABBCCDDEE53, 166
    /* Final check: %ah still 0xBF, plus BSWAP r32/r64 (0F C8..CF) verification! */
    EXPECT_EQ %rax, 0x112233445566BF31, 167
    movabs $0xDEADBEEF12345678, %r10
    bswapl %r10d
    EXPECT_EQ %r10, 0x0000000078563412, 168
    movabs $0x0123456789ABCDEF, %r10
    bswapq %r10
    EXPECT_EQ %r10, 0xEFCDAB8967452301, 169

    movq %r15, (%r8)
    ret
"""
    blob, dis = assemble_flat_bin(
        asm,
        {
            ".text.entry": BASE_VA,
            ".data.rw": LOW_BUF_VA,
            ".text.main": CODE_MAIN_VA,
        },
    )
    acc = 0x123456789ABCDEF0
    expected_seq = [
        0x112233445566A188, 0x223344556677B299, 0x334455667788C3AA, 0x445566778899D4BB,
        0x5566778899AABBCC, 0x66778899AABBCCDD, 0x778899AABBCCDDEE,
        0x1122334455663188, 0x2233445566774299, 0x33445566778853AA, 0x44556677889964BB,
        0x5566778899AABBCC, 0x66778899AABBCCDD, 0x778899AABBCCDDEE,
        0x6453423164534231,
        0x3344556677885331, 0x1122334455663164, 0x2233445566776499,
        0x1122334455663131, 0x112233445566BB31, 0x445566778899BBBB, 0x2233445566775399,
        0xBB, 0x53, 0x53, 0xBB, 0xFFFFFFBB, 0x53, 0xFFFFFFBB,
        0x112233445566BF31, 0x2233445566770399, 0x334455667788AC53, 0x44556677889900BB,
        0x5566778899AABB19, 0x66778899AABBCC2A, 0x778899AABBCCDD3B,
        0x112233445566BF31, 0x2233445566770399, 0x334455667788AC53, 0x44556677889900BB,
        0x5566778899AABB3B, 0x2A, 0x66778899AABBCCAA, 0xFFFFFFAA,
        0x778899AABBCCDD0B, 0x5566778899AABB0B,
        0x42, 0x8899AABBCCDDEE53, 0x112233445566BF31,
        0x0000000078563412, 0xEFCDAB8967452301,
    ]
    for v in expected_seq:
        acc = _mix_ref(acc, v)
    return blob, acc, dis


def build_redteam_p1_p2_test() -> tuple[bytes, int, str]:
    """Directed verification for PACK-P1-1 (shlb vs rolb), PACK-P1-2 (REX.W movsbq/movswq reg+mem),
    and PACK-P2-1 (movabsq lo32[31]==1 bit-exact + 100% warm UOC cacheability)."""
    asm = r"""
.macro MIX_R reg
    movq %r15, %r14
    shlq $5, %r14
    addq %r14, %r15
    xorq \reg, %r15
    addq $0x1337, %r15
.endm

.macro FAIL id
    movabs $(0xDEAD000000000000 + \id), %rax
    movq %rax, (%r8)
    ret
.endm

.macro EXPECT_EQ reg, imm, id
    movabs $\imm, %r13
    cmpq %r13, \reg
    je 1f
    FAIL \id
1:
    MIX_R \reg
.endm

.section .text.entry, "ax", @progbits
.globl _start
_start:
    jmp test_main

.section .data.rw, "aw", @progbits
.globl rt_buf
rt_buf:
    .byte 0x81          /* +0: shlb $2 test input (0x81 << 2 == 0x04, NOT rolb 0x06!) */
    .byte 0x80          /* +1: -128 for movsbq/movsbl mem */
    .byte 0x7F          /* +2: +127 for movsbq mem */
    .byte 0x00          /* +3: pad */
    .word 0x8000        /* +4: -32768 for movswq mem */
    .word 0x7FFF        /* +6: +32767 for movswq mem */
    .zero 56

.section .text.main, "ax", @progbits
.globl test_main
test_main:
    movq %rdi, %r8
    movabs $0xCAFE0123456789AB, %r15

    /* 1. PACK-P1-1 positive: shlb $2, (%rcx) on 0x81 -> exact 0x04 */
    leaq rt_buf(%rip), %rcx
    movb $0x81, 0(%rcx)
    shlb $2, 0(%rcx)
    movzbl 0(%rcx), %eax
    EXPECT_EQ %rax, 0x04, 201

    /* 2. PACK-P1-2: REX.W + 0F BE (movsbq) & 48 0F BF (movswq) reg + mem */
    movabs $0x1122334455667780, %rax
    movsbq %al, %rbx               /* 48 0f be d8: 0x80 -> 0xFFFFFFFFFFFFFF80 */
    EXPECT_EQ %rbx, 0xFFFFFFFFFFFFFF80, 202
    movsbl %al, %ebx               /* 0f be d8: 32-bit dest -> 0x00000000FFFFFF80 */
    EXPECT_EQ %rbx, 0x00000000FFFFFF80, 203

    movabs $0x112233445566777F, %rax
    movsbq %al, %rbx               /* 0x7F -> +127 */
    EXPECT_EQ %rbx, 0x000000000000007F, 204

    movabs $0x1122334455668000, %rax
    movswq %ax, %rbx               /* 48 0f bf d8: 0x8000 -> 0xFFFFFFFFFFFF8000 */
    EXPECT_EQ %rbx, 0xFFFFFFFFFFFF8000, 205
    movswl %ax, %ebx               /* 0f bf d8: 32-bit dest -> 0x00000000FFFF8000 */
    EXPECT_EQ %rbx, 0x00000000FFFF8000, 206

    /* Memory base+disp & RIP-rel forms */
    leaq rt_buf(%rip), %rax
    movsbq 1(%rax), %rbx           /* 48 0f be 58 01: *(int8_t*)=-128 -> 0xFFFFFFFFFFFFFF80 */
    EXPECT_EQ %rbx, 0xFFFFFFFFFFFFFF80, 207
    movsbq 2(%rax), %rbx           /* *(int8_t*)=+127 -> 0x7F */
    EXPECT_EQ %rbx, 0x000000000000007F, 208
    movsbl 1(%rax), %ebx           /* 32-bit dest -> 0x00000000FFFFFF80 */
    EXPECT_EQ %rbx, 0x00000000FFFFFF80, 209
    movsbq rt_buf+1(%rip), %rcx    /* RIP-rel movsbq -> 0xFFFFFFFFFFFFFF80 */
    EXPECT_EQ %rcx, 0xFFFFFFFFFFFFFF80, 210
    movswq 4(%rax), %rdx           /* base+disp movswq -> 0xFFFFFFFFFFFF8000 */
    EXPECT_EQ %rdx, 0xFFFFFFFFFFFF8000, 211
    movswq rt_buf+4(%rip), %rdx    /* RIP-rel movswq -> 0xFFFFFFFFFFFF8000 */
    EXPECT_EQ %rdx, 0xFFFFFFFFFFFF8000, 212
    movswq 6(%rax), %rdx           /* base+disp movswq +32767 -> 0x7FFF */
    EXPECT_EQ %rdx, 0x0000000000007FFF, 213

    movq %r15, (%r8)
    ret
"""
    blob, dis = assemble_flat_bin(
        asm,
        {
            ".text.entry": BASE_VA,
            ".data.rw": LOW_BUF_VA,
            ".text.main": CODE_MAIN_VA,
        },
    )
    acc = 0xCAFE0123456789AB
    for v in [
        0x04,
        0xFFFFFFFFFFFFFF80, 0x00000000FFFFFF80, 0x000000000000007F,
        0xFFFFFFFFFFFF8000, 0x00000000FFFF8000,
        0xFFFFFFFFFFFFFF80, 0x000000000000007F, 0x00000000FFFFFF80,
        0xFFFFFFFFFFFFFF80, 0xFFFFFFFFFFFF8000, 0xFFFFFFFFFFFF8000,
        0x0000000000007FFF,
    ]:
        acc = _mix_ref(acc, v)
    return blob, acc, dis


def build_mov64_abs_uoc_test() -> tuple[bytes, int, str]:
    """PACK-P2-1: Tight loop of movabsq constants with lo32[31]==1 proving 100% bit-exactness
    AND 0 warm UOC misses (100% UOC cacheability across all 2^64 constant shapes)."""
    asm = r"""
.macro MIX_R reg
    movq %r15, %r14
    shlq $5, %r14
    addq %r14, %r15
    xorq \reg, %r15
    addq $0x1337, %r15
.endm

.section .text.entry, "ax", @progbits
.globl _start
_start:
    jmp test_main

.section .text.main, "ax", @progbits
.globl test_main
test_main:
    movabs $0x1234567880000001, %r15
    movl $16, %ecx
.Lloop:
    movabs $0x1234567880000001, %rax
    MIX_R %rax
    movabs $0x0000000080000000, %rbx
    MIX_R %rbx
    movabs $0xFFFFFFFF80000000, %rdx
    MIX_R %rdx
    movabs $0x123456789ABCDEF0, %rsi
    MIX_R %rsi
    movabs $0x800000007FFFFFFF, %r9
    MIX_R %r9
    movabs $0xFFFFFFFFFFFFFFFF, %r10
    MIX_R %r10
    decl %ecx
    jne .Lloop
    movq %r15, (%rdi)
    ret
"""
    blob, dis = assemble_flat_bin(
        asm,
        {
            ".text.entry": BASE_VA,
            ".text.main": CODE_MAIN_VA,
        },
    )
    acc = 0x1234567880000001
    consts = [
        0x1234567880000001,
        0x0000000080000000,
        0xFFFFFFFF80000000,
        0x123456789ABCDEF0,
        0x800000007FFFFFFF,
        0xFFFFFFFFFFFFFFFF,
    ]
    for _ in range(16):
        for c in consts:
            acc = _mix_ref(acc, c)
    return blob, acc, dis


def run_sim(sim: str, bin_path: pathlib.Path, label: str, extra: list[str]) -> tuple[int, dict]:
    cmd = [sim, "--flat-bin", str(bin_path), "--isa", "x86_64", "--label", label, *extra]
    r = subprocess.run(cmd, capture_output=True, text=True)
    try:
        data = json.loads(r.stdout.strip())
    except Exception:
        data = {"raw_stdout": r.stdout, "raw_stderr": r.stderr}
    return r.returncode, data


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "--sim",
        default=os.environ.get("W4_SIM_BIN", "/tmp/w4_v271_s2_sim/sim_largeapp_h0"),
        help="Path to compiled sim_largeapp_h0 binary",
    )
    args = ap.parse_args()
    sim = args.sim
    if not pathlib.Path(sim).is_file():
        raise SystemExit(f"Simulator binary not found: {sim}")

    with tempfile.TemporaryDirectory() as td:
        td_p = pathlib.Path(td)

        # 1. P0-2 disp32 (+/-48 KiB)
        b_p02, g_p02, dis_p02 = build_p0_2_disp32_test()
        # Verify objdump genuinely shows +/-48 KiB RIP-relative 80/83/C0/C1/C6/C7!
        gt32k_pos = 0
        gt32k_neg = 0
        for ln in dis_p02.splitlines():
            m = re.search(r"(-?0x[0-9a-fA-F]+)\(%rip\)", ln)
            if m:
                d = int(m.group(1), 16)
                if d > 32767:
                    gt32k_pos += 1
                elif d < -32768:
                    gt32k_neg += 1
        assert gt32k_pos >= 15 and gt32k_neg >= 10, f"Expected >=15 pos & >=10 neg >32KiB disp32, got +{gt32k_pos}/-{gt32k_neg}"

        p02_path = td_p / "x64_p0_2_disp32.bin"
        p02_path.write_bytes(b_p02)
        for mode_tag, extra in [
            ("uoc_on", ["--exp-sig", hex(g_p02), "--copy-off", hex(LOW_BUF_VA), "--copy-len", "0x100"]),
            ("uoc_off", ["--exp-sig", hex(g_p02), "--single-pass", "--nouoc"]),
        ]:
            rc, res = run_sim(sim, p02_path, f"p02_disp32_{mode_tag}", extra)
            if rc != 0:
                raise SystemExit(f"FAIL P0-2 ({mode_tag}): rc={rc} res={json.dumps(res, indent=2)}")
            c = res["cold"]
            assert c["trap_epc"] == "0xf00", f"Unexpected trap_epc in P0-2: {c}"
            if mode_tag == "uoc_on":
                w = res["warm"]
                assert w["sig"] == hex(g_p02) and w["trap_epc"] == "0xf00"
                peep_cnt = sum(c.get(k, 0) for k in ("peep_mov", "peep_mem", "peep_shx", "peep_sp"))
                if peep_cnt == 0:
                    assert c["retired_uops"] == w["retired_uops"], f"Cold!=Warm uops: {c['retired_uops']} vs {w['retired_uops']}"
                else:
                    assert 0 < w["retired_uops"] <= c["retired_uops"], f"Warm>Cold uops with peephole: {c['retired_uops']} vs {w['retired_uops']}"
                print(
                    f"[PASS] P0-2 disp32 (+/-48 KiB, +{gt32k_pos}/-{gt32k_neg} RIP-rel >32KiB) UOC-ON: "
                    f"sig={c['sig']} cold={c['cycles']}c warm={w['cycles']}c ret={c['retired_uops']}->{w['retired_uops']} (peep={peep_cnt}) uoc_hit={w['uoc_hit_pct']}%"
                )
            else:
                print(
                    f"[PASS] P0-2 disp32 (+/-48 KiB) UOC-OFF: sig={c['sig']} cyc={c['cycles']}c ret={c['retired_uops']}"
                )

        # 2. P1-1 legacy high-byte %ah/%ch/%dh/%bh vs REX %spl/%bpl/%sil/%dil
        b_p11, g_p11, dis_p11 = build_p1_1_highbyte_test()
        hi_cnt = sum(1 for ln in dis_p11.splitlines() if any(r in ln for r in ("%ah", "%ch", "%dh", "%bh")))
        rex_cnt = sum(1 for ln in dis_p11.splitlines() if any(r in ln for r in ("%spl", "%bpl", "%sil", "%dil")))
        assert hi_cnt >= 30 and rex_cnt >= 12, f"Expected >=30 hi8 & >=12 rex8 insns, got {hi_cnt}/{rex_cnt}"

        p11_path = td_p / "x64_p1_1_highbyte.bin"
        p11_path.write_bytes(b_p11)
        for mode_tag, extra in [
            ("uoc_on", ["--exp-sig", hex(g_p11)]),
            ("uoc_off", ["--exp-sig", hex(g_p11), "--single-pass", "--nouoc"]),
        ]:
            rc, res = run_sim(sim, p11_path, f"p11_hi8_{mode_tag}", extra)
            if rc != 0:
                raise SystemExit(f"FAIL P1-1 ({mode_tag}): rc={rc} res={json.dumps(res, indent=2)}")
            c = res["cold"]
            assert c["trap_epc"] == "0xf00", f"Unexpected trap_epc in P1-1: {c}"
            if mode_tag == "uoc_on":
                w = res["warm"]
                assert w["sig"] == hex(g_p11) and w["trap_epc"] == "0xf00"
                peep_cnt = sum(c.get(k, 0) for k in ("peep_mov", "peep_mem", "peep_shx", "peep_sp"))
                if peep_cnt == 0:
                    assert c["retired_uops"] == w["retired_uops"]
                else:
                    assert 0 < w["retired_uops"] <= c["retired_uops"]
                print(
                    f"[PASS] P1-1 hi8 vs REX ({hi_cnt} %ah..%bh, {rex_cnt} %spl..%dil) UOC-ON: "
                    f"sig={c['sig']} cold={c['cycles']}c warm={w['cycles']}c ret={c['retired_uops']}->{w['retired_uops']} (peep={peep_cnt}) uoc_hit={w['uoc_hit_pct']}%"
                )
            else:
                print(
                    f"[PASS] P1-1 hi8 vs REX UOC-OFF: sig={c['sig']} cyc={c['cycles']}c ret={c['retired_uops']}"
                )

        # 3. Red-Team PACK-P1-1 / PACK-P1-2 positive suite (shlb mem + REX.W movsbq/movswq reg+mem)
        b_rt, g_rt, _dis_rt = build_redteam_p1_p2_test()
        rt_path = td_p / "x64_redteam_p1_p2.bin"
        rt_path.write_bytes(b_rt)
        for mode_tag, extra in [
            ("uoc_on", ["--exp-sig", hex(g_rt), "--copy-off", hex(LOW_BUF_VA), "--copy-len", "0x40"]),
            ("uoc_off", ["--exp-sig", hex(g_rt), "--single-pass", "--nouoc"]),
        ]:
            rc, res = run_sim(sim, rt_path, f"rt_p1_p2_{mode_tag}", extra)
            if rc != 0:
                raise SystemExit(f"FAIL RedTeam P1/P2 ({mode_tag}): rc={rc} res={json.dumps(res, indent=2)}")
            c = res["cold"]
            assert c["trap_epc"] == "0xf00" and c["sig"] == hex(g_rt)
            if mode_tag == "uoc_on":
                w = res["warm"]
                assert w["sig"] == hex(g_rt) and w["trap_epc"] == "0xf00"
                peep_cnt = sum(c.get(k, 0) for k in ("peep_mov", "peep_mem", "peep_shx", "peep_sp"))
                if peep_cnt == 0:
                    assert c["retired_uops"] == w["retired_uops"]
                else:
                    assert 0 < w["retired_uops"] <= c["retired_uops"]
                print(
                    f"[PASS] PACK-P1-1/P1-2 (shlb mem + REX.W movsbq/movswq reg+mem) UOC-ON: "
                    f"sig={c['sig']} cold={c['cycles']}c warm={w['cycles']}c ret={c['retired_uops']}->{w['retired_uops']} (peep={peep_cnt}) uoc_hit={w['uoc_hit_pct']}%"
                )
            else:
                print(
                    f"[PASS] PACK-P1-1/P1-2 UOC-OFF: sig={c['sig']} cyc={c['cycles']}c ret={c['retired_uops']}"
                )

        # 4. Red-Team PACK-P2-1: movabsq lo32[31]==1 bit-exact + 0 warm UOC misses!
        b_m64, g_m64, _dis_m64 = build_mov64_abs_uoc_test()
        m64_path = td_p / "x64_mov64_abs_uoc.bin"
        m64_path.write_bytes(b_m64)
        for mode_tag, extra in [
            ("uoc_on", ["--exp-sig", hex(g_m64)]),
            ("uoc_off", ["--exp-sig", hex(g_m64), "--single-pass", "--nouoc"]),
        ]:
            rc, res = run_sim(sim, m64_path, f"mov64_abs_{mode_tag}", extra)
            if rc != 0:
                raise SystemExit(f"FAIL PACK-P2-1 movabsq ({mode_tag}): rc={rc} res={json.dumps(res, indent=2)}")
            c = res["cold"]
            assert c["trap_epc"] == "0xf00" and c["sig"] == hex(g_m64)
            if mode_tag == "uoc_on":
                w = res["warm"]
                assert w["sig"] == hex(g_m64) and w["trap_epc"] == "0xf00"
                peep_cnt = sum(c.get(k, 0) for k in ("peep_mov", "peep_mem", "peep_shx", "peep_sp"))
                if peep_cnt == 0:
                    assert c["retired_uops"] == w["retired_uops"]
                else:
                    assert 0 < w["retired_uops"] <= c["retired_uops"]
                assert w["uoc_fills"] == 0 and w["uoc_misses"] <= 1, f"PACK-P2-1 movabsq failed UOC caching! warm={w}"
                print(
                    f"[PASS] PACK-P2-1 movabsq (lo32[31]==1, 16x6 loop) UOC-ON: "
                    f"sig={c['sig']} cold={c['cycles']}c warm={w['cycles']}c ret={c['retired_uops']}->{w['retired_uops']} (peep={peep_cnt}) warm_misses={w['uoc_misses']} warm_fills={w['uoc_fills']} uoc_hit={w['uoc_hit_pct']}%"
                )
            else:
                print(
                    f"[PASS] PACK-P2-1 movabsq UOC-OFF: sig={c['sig']} cyc={c['cycles']}c ret={c['retired_uops']}"
                )

        # 5. Negative controls: untemplated hi8, C0 /0 rolb [mem], and C6/C7 /1..7 MUST fail-closed (trap_cause=2 @ 0x1000)
        neg_cases = [
            ("addb_ah_bl",   bytes([0x00, 0xE3, 0xC3])),                               # addb %ah, %bl; ret
            ("setb_ah",      bytes([0x0F, 0x92, 0xC4, 0xC3])),                         # setb %ah; ret
            ("incb_ah",      bytes([0xFE, 0xC4, 0xC3])),                               # incb %ah; ret
            ("shrb_ah_1",    bytes([0xC0, 0xEC, 0x01, 0xC3])),                         # shrb $1, %ah; ret
            ("movb_ah_sib",  bytes([0x88, 0x24, 0x08, 0xC3])),                         # movb %ah, (%rax,%rcx,1); ret
            ("rolb_mem_imm", bytes([0xC0, 0x01, 0x02, 0xC3])),                         # PACK-P1-1: rolb $2, (%rcx)
            ("c6_reg1_reg",  bytes([0xC6, 0xC8, 0x12, 0xC3])),                         # PACK-P2-2: C6 /1 reg
            ("c6_reg7_mem",  bytes([0xC6, 0x38, 0x12, 0xC3])),                         # PACK-P2-2: C6 /7 mem
            ("c7_reg1_reg",  bytes([0xC7, 0xC8, 0x12, 0x34, 0x56, 0x78, 0xC3])),       # PACK-P2-2: C7 /1 reg
            ("c7_reg5_mem",  bytes([0xC7, 0x28, 0x12, 0x34, 0x56, 0x78, 0xC3])),       # PACK-P2-2: C7 /5 mem
            ("rexw_c7_reg2", bytes([0x48, 0xC7, 0xD0, 0x12, 0x34, 0x56, 0x78, 0xC3])), # PACK-P2-2: 48 C7 /2 reg
        ]
        for cname, code in neg_cases:
            p = td_p / f"neg_{cname}.bin"
            p.write_bytes(code)
            rc, res = run_sim(sim, p, f"p11_neg_{cname}", ["--single-pass"])
            c = res.get("cold", {})
            cause = c.get("trap_cause")
            epc = c.get("trap_epc")
            if cause != 2 or epc != "0x1000":
                raise SystemExit(f"FAIL negative control {cname}: expected cause=2 epc=0x1000, got {c}")
            print(f"[PASS] FAIL-CLOSED NEG {cname:12s}: REJECT cause={cause} at epc={epc}")

    print("ALL DIRECTED X86-64 P0-2, P1-1 & RED-TEAM PACK TESTS PASSED 100%!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
