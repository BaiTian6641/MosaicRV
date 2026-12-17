# SPDX-License-Identifier: Apache-2.0
# Generates unmodified upstream MicroPython ports/embed C source pack outside git.

MICROPYTHON_TOP ?= /tmp/w15_py_src/micropython
BUILD           ?= /tmp/w15_py_src/embed_build
PACKAGE_DIR     ?= /tmp/w15_py_src/embed_pack/micropython_embed
MICROPY_USE_COMPILER_PLUGIN := none

CFLAGS += -ffreestanding -march=rv64imac_zba_zbb_zbc_zbs_zicond -mabi=lp64 -Ibare_compat -I../../fw/rtos/bare_include

# Include upstream MicroPython embed generator
include $(MICROPYTHON_TOP)/ports/embed/embed.mk
