/* tests/programs/prog/prog.ld
 *
 * Section layout for the programs-v1 workload corpus (suite programs-v1).
 *
 * Sources of every frozen constant below:
 *   config/memory/p0.json        regions
 *   config/profiles/p0.json      reset_vector, test_protocol
 *
 * Same plan as tests/programs/linker/mosaic_p0.ld, restated for this corpus:
 *
 *   0x80000000  .text.init   reset path + runtime helpers (prog_crt0.S,
 *                            prog_runtime.c)
 *               .rodata      transition tables and compiled-in inputs
 *               .data
 *   0x80000400  .signature   frozen, 4 x 8 bytes, NOLOAD
 *   0x80001000  TOHOST/FROMHOST device window -- NEVER mapped by this image
 *   0x80001100  .bss         workload buffers, guards, status (NOLOAD)
 *   0x80001400  .progtext    the workload program's .text
 *               .stack       8 KiB
 *               .trapstack   2 KiB
 *
 * Layout rules enforced here (a violation is a link error):
 *   - .text.init starts at exactly the frozen reset vector 0x80000000.
 *   - The boot region (text.init + rodata + data) ends before the frozen
 *     signature area at 0x80000400.
 *   - The signature area is its own output section at exactly 0x80000400.
 *   - No output section touches the tohost/fromhost window at 0x80001000.
 *   - The image stays inside the 2 MiB RAM and never reaches boot_rom.
 *   - .bss, .stack and .trapstack are NOLOAD: address space and a memsz in
 *     the program headers, but no file bytes.
 *
 * tohost/fromhost are plain (non-PROVIDE) assignments at the frozen test
 * protocol addresses for the same reason mosaic_p0.ld uses plain assignments:
 * PROVIDE would not materialise them, and a host that looks for the
 * conventional names (Spike's HTIF, audit/check_p0_isa.py) would not find
 * them.  tests/programs/audit/check_p0_isa.py asserts their values against
 * config/profiles/p0.json, so a profile change fails the audit instead of
 * passing unnoticed.
 */

OUTPUT_FORMAT("elf64-littleriscv")
OUTPUT_ARCH(riscv)
ENTRY(_start)

/* ---- frozen map (config/memory/p0.json) ---- */
__boot_rom_base = 0x00000000;
__boot_rom_end  = 0x00001000;
__ram_base      = 0x80000000;
__ram_end       = 0x80200000;      /* ram base + 2 MiB */

/* ---- frozen test protocol (config/profiles/p0.json) ---- */
__signature_base  = 0x80000400;
__signature_words = 4;

/* ---- firmware-owned layout ---- */
__tohost_base    = 0x80001000;
__fromhost_base  = 0x80001008;
__bss_base       = 0x80001100;
__progtext_base  = 0x80001400;

tohost   = 0x80001000;
fromhost = 0x80001008;

/* Distinct RX/RW load segments; no RWX diagnostic suppression. Separate
 * signature/work-data segments keep the test protocol gap out of every load. */
PHDRS
{
    boot_code PT_LOAD FLAGS(5);
    boot_data PT_LOAD FLAGS(6);
    signature PT_LOAD FLAGS(6);
    work_data PT_LOAD FLAGS(6);
    work_code PT_LOAD FLAGS(5);
    stacks PT_LOAD FLAGS(6);
}

SECTIONS
{
    /* ============ boot region: everything reachable at reset ============ */
    . = __ram_base;

    .text.init : ALIGN(4)
    {
        KEEP(*(.text.init))
        KEEP(*(.text.boot))
    } :boot_code

    /* Own output section, like mosaic_p0.ld: the padding between it and
     * .text.init belongs to neither section, so the loadable image contains
     * no zero word a fetch could land on and no padding the disassembly
     * audit would have to whitelist. */
    .rodata : ALIGN(8)
    {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    } :boot_code

    .data : ALIGN(8)
    {
        *(.data .data.*)
        *(.sdata .sdata.*)
        *(.got .got.plt)
    } :boot_data
    __boot_end = .;

    /* ============ frozen signature area ============ */
    . = __signature_base;
    .signature __signature_base (NOLOAD) : ALIGN(8)
    {
        __signature_start = .;
        KEEP(*(.signature))
        . = . + (__signature_words * 8);
        __signature_end = .;
    } :signature

    /* ============ workload RAM: bss above the device window ============ */
    . = __bss_base;
    .bss (NOLOAD) : ALIGN(8)
    {
        __bss_start = .;
        KEEP(*(.mosaic.guard_lo))
        *(.sbss .sbss.*)
        *(.bss .bss.*)
        *(COMMON)
        KEEP(*(.mosaic.guard_hi))
        . = ALIGN(8);
        __bss_end = .;
    } :work_data

    /* ============ program region ============ */
    . = __progtext_base;
    .progtext : ALIGN(4)
    {
        *(.text .text.*)
    } :work_code

    .stack (NOLOAD) : ALIGN(16)
    {
        __stack_section_start = .;
        KEEP(*(.stack))
        __stack_section_end = .;
    } :stacks

    .trapstack (NOLOAD) : ALIGN(16)
    {
        __trapstack_section_start = .;
        KEEP(*(.trapstack))
        __trapstack_section_end = .;
    } :stacks

    __image_end = .;

    /DISCARD/ :
    {
        *(.comment)
        *(.note .note.*)
        *(.eh_frame .eh_frame_hdr)
        *(.riscv.attributes.unlinked)
    }
}

/* .riscv.attributes is deliberately NOT discarded: it carries the ISA string
 * the audit compares against the frozen rv64im_zicsr_zifencei expansion. */

/* ---------------------------------------------------------------- */
/* Invariants.  A violation is a link error, not a silent surprise.  */
/* ---------------------------------------------------------------- */

ASSERT(__ram_base == 0x80000000,
       "reset vector must be 0x80000000 (config/profiles/p0.json)")
ASSERT(__signature_base == 0x80000400,
       "signature area must be 0x80000400 (config/profiles/p0.json test_protocol)")
ASSERT(__boot_end <= __signature_base,
       "boot region (.text.init/.rodata/.data) runs past 0x80000400")
ASSERT(__signature_end <= __tohost_base,
       "signature area must not reach the tohost/fromhost window")
ASSERT(__bss_base >= __fromhost_base + 8,
       ".bss must start above the tohost/fromhost window at 0x80001000")
ASSERT(__bss_end <= __progtext_base,
       ".bss must not overrun the program code region")
ASSERT(__trapstack_section_end <= __ram_end,
       "image runs past the end of RAM (2 MiB)")
ASSERT(__image_end > __boot_rom_end,
       "image must live in RAM, never in boot_rom")
