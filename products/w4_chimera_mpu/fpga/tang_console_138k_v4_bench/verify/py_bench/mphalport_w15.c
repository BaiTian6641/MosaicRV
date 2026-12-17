/* SPDX-License-Identifier: Apache-2.0 */
/* Bare-metal W1.5 UART stdout HAL for MicroPython ports/embed (replaces stdio printf) */
#include <stddef.h>
#include <stdint.h>
#include "soc_regs.h"
#include "py/mphal.h"

static inline void w15_uart_putc(char c) {
    while (CON_STATUS & 1ULL) {}
    CON_TXDATA = (uint64_t)(uint8_t)c;
}

void mp_hal_stdout_tx_strn_cooked(const char *str, size_t len) {
    for (size_t i = 0; i < len; ++i) {
        if (str[i] == '\n') {
            w15_uart_putc('\r');
        }
        w15_uart_putc(str[i]);
    }
}
