/* tools/mosaic/p0_finite_support/finite.h -- emitted verbatim by
 * `python3 tools/host_oracle.py --record --p0-finite` to
 * <finite-dir>/../finite.h, next to the generated Makefile.
 *
 * Platform surface for the p0 finite corpora (docs/validation-plan.md §4):
 * suite scalar-directed-v1 (256 cases, V-025), suite scalar-random-v1
 * (seeds 0..999, V-036/V-037) and the 64 metamorphic-v1 input programs.
 *
 * Every constant below is transcribed from frozen configuration, not
 * invented here -- the same transcription rule as tests/programs/prog/prog.h:
 *
 *   - Region addresses/sizes : config/memory/p0.json          (profile p0)
 *   - Test protocol          : config/profiles/p0.json -> "test_protocol"
 *   - Corpus-local layout    : tools/mosaic/p0_finite_corpus.py -> LAYOUT
 *     (the Python layout table is authoritative; this header repeats it so
 *     the linker script and the audit can assert the same numbers)
 *
 * The instance sources under generated/ are emitted by
 * `python3 tools/host_oracle.py --record --p0-finite` and are NOT
 * hand-edited; this header, finite.ld and stamp_build_manifest.py are the
 * hand-written build-time support they compile against.
 *
 * ---------------------------------------------------------- instance protocol
 *
 *   1. crt0 establishes the stack, installs the shared trap handler
 *      (mtvec = 0x80000200, direct mode), zeroes the 16-byte .bss head
 *      (ledger count + program status) and jumps to the case entry at the
 *      frozen address 0x80002000.  Nothing else in RAM is assumed.
 *   2. The body loads its four declared input words from
 *      .mosaic.inputs at 0x800001C0, executes its declared scenario steps
 *      with one step-counter increment per emitted slot, folds its
 *      observation, GPR-image and ledger windows into the four signature
 *      words at 0x80000400 and terminates through the shared
 *      ECALL-with-marker path.  The two 64-byte guard regions flanking the
 *      observation/ledger window must stay zero for the whole run: any
 *      stray store there is a byte-level mismatch.
 *   3. Any trap is recoverable: the shared handler records cause/tval/epc in
 *      the ledger at 0x80001300 (32 bytes per slot), counts its own dynamic
 *      length into observation word 2 and resumes at epc+4.  A cause-1
 *      (instruction access fault) resumes at s9 instead, which the scenario
 *      must have loaded.  ECALL with s10 == TERMINATE_MARKER writes
 *      TOHOST = 1 (the frozen pass word) and parks.
 *   4. Expected results never appear in an image: the host oracle
 *      (tools/mosaic/p0_finite_oracle.py) derives the event trace, RAM
 *      bytes, transaction log and signatures from the declared steps alone;
 *      the consumer driver (sim/unit/tb_core_finite.cpp) compares the core
 *      against that derivation.
 */

#ifndef MOSAIC_P0_FINITE_FINITE_H
#define MOSAIC_P0_FINITE_FINITE_H

/* ------------------------------------------------------------------ */
/* Frozen memory map (config/memory/p0.json, profile p0)             */
/* ------------------------------------------------------------------ */
#define MOSAIC_RAM_BASE          0x80000000UL   /* 2 MiB  */
#define MOSAIC_RAM_SIZE          0x00200000UL

/* config/profiles/p0.json -> reset.reset_vector */
#define MOSAIC_RESET_VECTOR      0x80000000UL

/* ------------------------------------------------------------------ */
/* Frozen test protocol (config/profiles/p0.json -> test_protocol)    */
/* ------------------------------------------------------------------ */
#define MOSAIC_TOHOST            0x80001000UL   /* u64 in device window */
#define MOSAIC_FROMHOST          0x80001008UL
#define MOSAIC_SIGNATURE_BASE    0x80000400UL   /* 4 x u64 */
#define MOSAIC_SIGNATURE_WORDS   4
#define MOSAIC_PASS_CODE         1              /* TOHOST word for PASS   */

/* ------------------------------------------------------------------ */
/* Finite-corpus layout (tools/mosaic/p0_finite_corpus.py -> LAYOUT)  */
/* ------------------------------------------------------------------ */
#define MOSAIC_FIN_BOOT_BASE     0x80000000UL
#define MOSAIC_FIN_BOOT_LIMIT    0x800001C0UL
#define MOSAIC_FIN_INPUTS_BASE   0x800001C0UL   /* 4 x u64 declared inputs */
#define MOSAIC_FIN_HANDLER_BASE  0x80000200UL   /* mtvec target, direct    */
#define MOSAIC_FIN_HANDLER_END   0x80000400UL
#define MOSAIC_FIN_LEDGER_COUNT  0x80001100UL   /* u64 trap count (.bss)   */
#define MOSAIC_FIN_PROG_STATUS   0x80001108UL   /* u64, 0 when clean       */
#define MOSAIC_FIN_BSS_END       0x80001110UL
#define MOSAIC_FIN_GUARD_LO      0x80001140UL   /* 64 bytes, must stay zero */
#define MOSAIC_FIN_OBS           0x80001180UL   /* 16 x u64                */
#define MOSAIC_FIN_GPR_SCRATCH   0x80001200UL   /* 256 bytes               */
#define MOSAIC_FIN_LEDGER        0x80001300UL   /* 64 slots x 32 bytes     */
#define MOSAIC_FIN_LEDGER_END    0x80001B00UL
#define MOSAIC_FIN_GUARD_HI      0x80001B00UL   /* 64 bytes, must stay zero */
#define MOSAIC_FIN_RAMDATA_END   0x80001B40UL
#define MOSAIC_FIN_PROGTEXT      0x80002000UL   /* frozen case entry       */
#define MOSAIC_FIN_PROGTEXT_END  0x8000A000UL
#define MOSAIC_FIN_STACK_TOP     0x8000C000UL
#define MOSAIC_FIN_SAFE_BASE     0x80010000UL   /* 32 KiB scratch window   */
#define MOSAIC_FIN_SAFE_SIZE     0x00008000UL

/* Observation-region word indices (p0_finite_isa.py). */
#define MOSAIC_FIN_OBS_STEP_COUNT      0
#define MOSAIC_FIN_OBS_SETUP_COUNT     1
#define MOSAIC_FIN_OBS_HANDLER_COUNT   2
#define MOSAIC_FIN_OBS_TERM_COUNT      3
#define MOSAIC_FIN_OBS_TRAP_COUNT      4
#define MOSAIC_FIN_OBS_ID_WORD         5
#define MOSAIC_FIN_OBS_SEED_WORD       6
#define MOSAIC_FIN_OBS_RESERVED        7
#define MOSAIC_FIN_OBS_CKPT0           8
#define MOSAIC_FIN_OBS_CKPT1           9
#define MOSAIC_FIN_OBS_CKPT2          10
#define MOSAIC_FIN_OBS_CKPT3          11
#define MOSAIC_FIN_OBS_GPR_FOLD       12
/* word 13 is reserved (reads zero; the per-case primary assertion travels
 * through the golden's declared bins instead of an observation word) */

/* The shared handler keeps t0 through the mscratch exchange; t1/t2/t3 and
 * t4/t5/t6 (x6, x7, x28..x31) are dead across any trap, and mscratch is
 * left holding handler scratch.  x26 (s10) is the termination marker and
 * x27 (s11) the step counter: the handler touches neither. */
#ifndef __ASSEMBLER__
#define MOSAIC_FIN_TERM_MARKER    0xC0FFEE01UL
#define MOSAIC_FIN_OBS_BASE_REG   30
#define MOSAIC_FIN_SCRATCH_REG    31
#define MOSAIC_FIN_MARKER_REG     26
#define MOSAIC_FIN_STEP_REG       27
#endif

#endif /* MOSAIC_P0_FINITE_FINITE_H */
