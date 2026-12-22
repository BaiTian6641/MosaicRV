/* SPDX-License-Identifier: Apache-2.0 */
/* Parameterized OpenSBI + DTB blob wrapper.
 * Assemble with:
 *   riscv64-elf-gcc -c -x assembler-with-cpp \
 *     -DOPENSBI_BIN='"build/opensbi_fw_dynamic.bin"' \
 *     -DDTB_BIN='"build/w4_v31_vcu1525_c2_noplic.dtb"' \
 *     fw/w4_opensbi_blobs_noplic.S -o build/w4_opensbi_blobs_noplic.o
 */
#ifndef OPENSBI_BIN
#define OPENSBI_BIN "opensbi_fw_dynamic.bin"
#endif
#ifndef DTB_BIN
#define DTB_BIN "w4_v31_vcu1525_c2_noplic.dtb"
#endif

.section .opensbi_bin, "ax"
.globl _opensbi_blob
_opensbi_blob:
    .incbin OPENSBI_BIN

.section .dtb_bin, "a"
.globl _dtb_blob
_dtb_blob:
    .incbin DTB_BIN
