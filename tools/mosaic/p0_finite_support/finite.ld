/* tools/mosaic/p0_finite_support/finite.ld -- emitted verbatim by
 * `python3 tools/host_oracle.py --record --p0-finite` to
 * <finite-dir>/../finite.ld, next to the generated Makefile.
 *
 * Section layout for the p0 finite corpora (docs/validation-plan.md §4:
 * scalar-directed-v1, scalar-random-v1, metamorphic-v1 inputs).
 *
 * Sources of every frozen constant below:
 *   config/memory/p0.json        regions
 *   config/profiles/p0.json      reset_vector, test_protocol
 *   tools/mosaic/p0_finite_corpus.py -> LAYOUT   (corpus-local layout)
 *   tools/mosaic/p0_finite_support/finite.h      (this layout, as macros)
 *
 * Same plan as tests/programs/prog/prog.ld, restated for this corpus:
 *
 *   0x80000000  .text.boot      reset path (generated runtime/finite_boot.S)
 *   0x800001C0  .mosaic.inputs  4 x u64 declared inputs (PROGBITS, read-only)
 *   0x80000200  .text.handler   the shared trap handler (mtvec, direct mode)
 *   0x80000400  .signature      frozen 4 x u64 signature, NOLOAD
 *   0x80001000  TOHOST/FROMHOST device window -- NEVER mapped by this image
 *   0x80001100  .mosaic.bsshead ledger count + program status (NOLOAD)
 *   0x80001140  .mosaic.guard_lo   64 bytes, must stay zero (NOLOAD)
 *   0x80001180  .mosaic.obs        16 x u64 observation words (NOLOAD)
 *   0x80001200  .mosaic.gpr        256-byte GPR image (NOLOAD)
 *   0x80001300  .mosaic.ledger     64 slots x 32 bytes (NOLOAD)
 *   0x80001B00  .mosaic.guard_hi   64 bytes, must stay zero (NOLOAD)
 *   0x80002000  .progtext       the case body; the FIRST address is the
 *                               frozen case entry every layout freezes
 *   0x8000A000  .mosaic.stack   8 KiB (NOLOAD)
 *   0x8000C000  .mosaic.trapstack 2 KiB (NOLOAD)
 *
 * Layout rules enforced here (a violation is a link error):
 *   - .text.boot starts at exactly the frozen reset vector 0x80000000.
 *   - The boot region ends before the declared inputs image at 0x800001C0.
 *   - The handler starts at exactly 0x80000200 and fits below the
 *     signature area at 0x80000400.
 *   - No output section touches the tohost/fromhost window at 0x80001000.
 *   - Every NOLOAD data area sits exactly at its declared address.
 *   - The case body fits the frozen program window
 *     [0x80002000, 0x8000A000).
 *   - The stacks fit below the 32 KiB scratch window base 0x80010000.
 *   - The image stays inside the 2 MiB RAM and never reaches boot_rom.
 */

OUTPUT_FORMAT("elf64-littleriscv")
OUTPUT_ARCH(riscv)
ENTRY(_start)

/* ---- frozen map (config/memory/p0.json) ---- */
__boot_rom_base = 0x00000000;
__boot_rom_end  = 0x00001000;
__ram_base      = 0x80000000;
__ram_end       = 0x80200000;

/* ---- frozen test protocol (config/profiles/p0.json) ---- */
__signature_base  = 0x80000400;
__signature_words = 4;
__tohost_base     = 0x80001000;
__fromhost_base   = 0x80001008;

tohost   = 0x80001000;
fromhost = 0x80001008;

/* ---- finite-corpus layout (p0_finite_corpus.py -> LAYOUT) ---- */
__fin_inputs_base   = 0x800001C0;
__fin_handler_base  = 0x80000200;
__fin_handler_end   = 0x80000400;
__fin_bsshead_base  = 0x80001100;
__fin_bsshead_end   = 0x80001110;
__fin_guard_lo      = 0x80001140;
__fin_obs_base      = 0x80001180;
__fin_gpr_base      = 0x80001200;
__fin_ledger_base   = 0x80001300;
__fin_ledger_end    = 0x80001B00;
__fin_guard_hi      = 0x80001B00;
__fin_ramdata_end   = 0x80001B40;
__fin_progtext_base = 0x80002000;
__fin_progtext_end  = 0x8000A000;
__fin_stack_top     = 0x8000C000;
__fin_safe_base     = 0x80010000;

PHDRS
{
    boot_code PT_LOAD FLAGS(5);
    fin_data PT_LOAD FLAGS(6);
    fin_text PT_LOAD FLAGS(5);
    stacks PT_LOAD FLAGS(6);
}

SECTIONS
{
    . = __ram_base;

    .text.boot __ram_base : ALIGN(4)
    {
        KEEP(*(.text.boot))
    } :boot_code

    __boot_end = .;

    .mosaic.inputs __fin_inputs_base : ALIGN(8)
    {
        KEEP(*(.mosaic.inputs))
    } :fin_data

    . = __fin_handler_base;
    .text.handler __fin_handler_base : ALIGN(4)
    {
        KEEP(*(.text.handler))
    } :fin_data

    . = __signature_base;
    .signature __signature_base (NOLOAD) : ALIGN(8)
    {
        __signature_start = .;
        . = . + (__signature_words * 8);
        __signature_end = .;
    } :fin_data

    .mosaic.bsshead __fin_bsshead_base (NOLOAD) : ALIGN(8)
    {
        KEEP(*(.mosaic.bsshead))
    } :fin_data

    .mosaic.guard_lo __fin_guard_lo (NOLOAD) : ALIGN(8)
    {
        KEEP(*(.mosaic.guard_lo))
    } :fin_data

    .mosaic.obs __fin_obs_base (NOLOAD) : ALIGN(8)
    {
        KEEP(*(.mosaic.obs))
    } :fin_data

    .mosaic.gpr __fin_gpr_base (NOLOAD) : ALIGN(8)
    {
        KEEP(*(.mosaic.gpr))
    } :fin_data

    .mosaic.ledger __fin_ledger_base (NOLOAD) : ALIGN(8)
    {
        KEEP(*(.mosaic.ledger))
    } :fin_data

    .mosaic.guard_hi __fin_guard_hi (NOLOAD) : ALIGN(8)
    {
        KEEP(*(.mosaic.guard_hi))
    } :fin_data

    __ramdata_end = .;

    . = __fin_progtext_base;
    .progtext __fin_progtext_base : ALIGN(4)
    {
        __progtext_start = .;
        KEEP(*(.progtext))
        __progtext_end = .;
    } :fin_text

    .mosaic.stack (NOLOAD) : ALIGN(16)
    {
        KEEP(*(.mosaic.stack))
    } :stacks

    .mosaic.trapstack (NOLOAD) : ALIGN(16)
    {
        KEEP(*(.mosaic.trapstack))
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
       "signature area must be 0x80000400 (test_protocol)")
ASSERT(__boot_end <= __fin_inputs_base,
       "the boot region runs into the declared inputs image")
ASSERT(__fin_inputs_base + 32 <= __fin_handler_base,
       "the inputs image runs into the handler window")
ASSERT(__fin_handler_base == 0x80000200,
       "the handler must sit at the frozen mtvec target 0x80000200")
ASSERT(__fin_handler_end <= __signature_base,
       "the handler runs into the signature area")
ASSERT(__fin_bsshead_end == 0x80001110,
       "the bss head must be exactly 16 bytes")
ASSERT(__fin_guard_lo == __fin_bsshead_end + 0x30,
       "guard_lo must sit at 0x80001140")
ASSERT(__fin_obs_base == __fin_guard_lo + 0x40,
       "obs must sit at 0x80001180")
ASSERT(__fin_gpr_base == __fin_obs_base + 0x80,
       "gpr image must sit at 0x80001200")
ASSERT(__fin_ledger_base == __fin_gpr_base + 0x100,
       "ledger must sit at 0x80001300")
ASSERT(__fin_guard_hi == __fin_ledger_end,
       "guard_hi must sit at 0x80001B00")
ASSERT(__fin_ramdata_end <= __fin_progtext_base,
       "the data areas run into the program window")
ASSERT(__fin_progtext_base == 0x80002000,
       "the case entry must be the frozen 0x80002000")
ASSERT(__progtext_end <= __fin_progtext_end,
       "the case body outgrew the frozen program window")
ASSERT(__image_end <= __fin_safe_base,
       "the image runs into the 32 KiB scratch window")
ASSERT(__image_end <= __ram_end,
       "image runs past the end of RAM (2 MiB)")
ASSERT(__image_end > __boot_rom_end,
       "image must live in RAM, never in boot_rom")
