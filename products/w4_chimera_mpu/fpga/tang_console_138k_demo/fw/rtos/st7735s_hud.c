// SPDX-License-Identifier: Apache-2.0
// ST7735S Color SPI LCD Driver, 5x7 Bitmap HUD Renderer, & DDR3 Double-Buffer DMA
#include "soc_regs.h"
#include "rtos.h"

// Default ST7735S panel geometry (128x160 default; runtime 80x160 & BGR supported)
static uint16_t g_col_off = 0U;
static uint16_t g_row_off = 0U;
static uint16_t g_lcd_w   = 128U;
static uint16_t g_lcd_h   = 160U;

static void delay_cycles(uint64_t cyc) {
    uint64_t t0 = csr_read(mcycle);
    while ((csr_read(mcycle) - t0) < cyc) {}
}

static void lcd_wait_spi(void) {
    while (LCD_TXBYTE & 3ULL) {}
}

static void lcd_cmd(uint8_t c) {
    lcd_wait_spi();
    // bit9=use_dc_override, bit8=0 (CMD)
    LCD_TXBYTE = (uint64_t)c | (1ULL << 9);
}

static void lcd_dat(uint8_t d) {
    lcd_wait_spi();
    // bit9=use_dc_override, bit8=1 (DATA)
    LCD_TXBYTE = (uint64_t)d | (1ULL << 8) | (1ULL << 9);
}

void st7735s_wait_dma(void) {
    while (LCD_DMA_GO & 3ULL) {}
}

void st7735s_init(uint32_t panel_80x160, uint32_t bgr_mode) {
    g_lcd_w   = panel_80x160 ? 80U : 128U;
    g_lcd_h   = 160U;
    g_col_off = panel_80x160 ? 26U : 0U;
    g_row_off = panel_80x160 ? 1U  : 0U;

    // Hardware Reset Pulse on lcd_rst_n (B22), SCK div=1 (25 MHz @ 50 MHz)
    LCD_CTRL = (1ULL << 8) | (1ULL << 1) | 0ULL; // rst_n=0, cs_n=1
    delay_cycles(LCD_RESET_DELAY_CYC);
    LCD_CTRL = (1ULL << 8) | (1ULL << 1) | 1ULL; // rst_n=1, cs_n=1
    delay_cycles(LCD_RESET_DELAY_CYC);

    lcd_cmd(0x01U); // SWRESET
    delay_cycles(LCD_RESET_DELAY_CYC);
    lcd_cmd(0x11U); // SLPOUT
    delay_cycles(LCD_RESET_DELAY_CYC);

    lcd_cmd(0x3AU); // COLMOD: 16-bit RGB565
    lcd_dat(0x05U);

    lcd_cmd(0x36U); // MADCTL: MX/MY=0, bit3 = BGR
    lcd_dat(bgr_mode ? 0x08U : 0x00U);

    if (panel_80x160) {
        lcd_cmd(0x21U); // INVON typical for 0.96" 80x160 IPS ST7735S
    } else {
        lcd_cmd(0x20U); // INVOFF typical for 1.8" 128x160 ST7735S
    }

    lcd_cmd(0x29U); // DISPON
    lcd_wait_spi();
    LCD_CTRL = (1ULL << 8) | (1ULL << 1) | 1ULL; // CS high
}

static void st7735s_set_window(uint16_t x0, uint16_t y0, uint16_t x1, uint16_t y1) {
    uint16_t cx0 = x0 + g_col_off;
    uint16_t cx1 = x1 + g_col_off;
    uint16_t ry0 = y0 + g_row_off;
    uint16_t ry1 = y1 + g_row_off;

    lcd_cmd(0x2AU); // CASET
    lcd_dat((uint8_t)(cx0 >> 8)); lcd_dat((uint8_t)(cx0 & 0xFFU));
    lcd_dat((uint8_t)(cx1 >> 8)); lcd_dat((uint8_t)(cx1 & 0xFFU));

    lcd_cmd(0x2BU); // RASET
    lcd_dat((uint8_t)(ry0 >> 8)); lcd_dat((uint8_t)(ry0 & 0xFFU));
    lcd_dat((uint8_t)(ry1 >> 8)); lcd_dat((uint8_t)(ry1 & 0xFFU));

    lcd_cmd(0x2CU); // RAMWR
    lcd_wait_spi();
}

// Compact 5x7 bitmap font (5 columns, LSB=top row)
static void get_glyph_5x7(char ch, uint8_t cols[5]) {
    cols[0] = cols[1] = cols[2] = cols[3] = cols[4] = 0;
    switch (ch) {
        case '0': cols[0]=0x3E; cols[1]=0x51; cols[2]=0x49; cols[3]=0x45; cols[4]=0x3E; break;
        case '1': cols[0]=0x00; cols[1]=0x42; cols[2]=0x7F; cols[3]=0x40; cols[4]=0x00; break;
        case '2': cols[0]=0x42; cols[1]=0x61; cols[2]=0x51; cols[3]=0x49; cols[4]=0x46; break;
        case '3': cols[0]=0x21; cols[1]=0x41; cols[2]=0x45; cols[3]=0x4B; cols[4]=0x31; break;
        case '4': cols[0]=0x18; cols[1]=0x14; cols[2]=0x12; cols[3]=0x7F; cols[4]=0x10; break;
        case '5': cols[0]=0x27; cols[1]=0x45; cols[2]=0x45; cols[3]=0x45; cols[4]=0x39; break;
        case '6': cols[0]=0x3C; cols[1]=0x4A; cols[2]=0x49; cols[3]=0x49; cols[4]=0x30; break;
        case '7': cols[0]=0x01; cols[1]=0x71; cols[2]=0x09; cols[3]=0x05; cols[4]=0x03; break;
        case '8': cols[0]=0x36; cols[1]=0x49; cols[2]=0x49; cols[3]=0x49; cols[4]=0x36; break;
        case '9': cols[0]=0x06; cols[1]=0x49; cols[2]=0x49; cols[3]=0x29; cols[4]=0x1E; break;
        case 'A': cols[0]=0x7E; cols[1]=0x11; cols[2]=0x11; cols[3]=0x11; cols[4]=0x7E; break;
        case 'B': cols[0]=0x7F; cols[1]=0x49; cols[2]=0x49; cols[3]=0x49; cols[4]=0x36; break;
        case 'C': cols[0]=0x3E; cols[1]=0x41; cols[2]=0x41; cols[3]=0x41; cols[4]=0x22; break;
        case 'D': cols[0]=0x7F; cols[1]=0x41; cols[2]=0x41; cols[3]=0x22; cols[4]=0x1C; break;
        case 'E': cols[0]=0x7F; cols[1]=0x49; cols[2]=0x49; cols[3]=0x49; cols[4]=0x41; break;
        case 'F': cols[0]=0x7F; cols[1]=0x09; cols[2]=0x09; cols[3]=0x09; cols[4]=0x01; break;
        case 'G': cols[0]=0x3E; cols[1]=0x41; cols[2]=0x49; cols[3]=0x49; cols[4]=0x7A; break;
        case 'H': cols[0]=0x7F; cols[1]=0x08; cols[2]=0x08; cols[3]=0x08; cols[4]=0x7F; break;
        case 'I': cols[0]=0x00; cols[1]=0x41; cols[2]=0x7F; cols[3]=0x41; cols[4]=0x00; break;
        case 'J': cols[0]=0x20; cols[1]=0x40; cols[2]=0x41; cols[3]=0x3F; cols[4]=0x01; break;
        case 'K': cols[0]=0x7F; cols[1]=0x08; cols[2]=0x14; cols[3]=0x22; cols[4]=0x41; break;
        case 'M': cols[0]=0x7F; cols[1]=0x02; cols[2]=0x0C; cols[3]=0x02; cols[4]=0x7F; break;
        case 'N': cols[0]=0x7F; cols[1]=0x04; cols[2]=0x08; cols[3]=0x10; cols[4]=0x7F; break;
        case 'O': cols[0]=0x3E; cols[1]=0x41; cols[2]=0x41; cols[3]=0x41; cols[4]=0x3E; break;
        case 'P': cols[0]=0x7F; cols[1]=0x09; cols[2]=0x09; cols[3]=0x09; cols[4]=0x06; break;
        case 'R': cols[0]=0x7F; cols[1]=0x09; cols[2]=0x19; cols[3]=0x29; cols[4]=0x46; break;
        case 'S': cols[0]=0x46; cols[1]=0x49; cols[2]=0x49; cols[3]=0x49; cols[4]=0x31; break;
        case 'T': cols[0]=0x01; cols[1]=0x01; cols[2]=0x7F; cols[3]=0x01; cols[4]=0x01; break;
        case 'U': cols[0]=0x3F; cols[1]=0x40; cols[2]=0x40; cols[3]=0x40; cols[4]=0x3F; break;
        case 'V': cols[0]=0x1F; cols[1]=0x20; cols[2]=0x40; cols[3]=0x20; cols[4]=0x1F; break;
        case 'W': cols[0]=0x3F; cols[1]=0x40; cols[2]=0x38; cols[3]=0x40; cols[4]=0x3F; break;
        case 'X': cols[0]=0x63; cols[1]=0x14; cols[2]=0x08; cols[3]=0x14; cols[4]=0x63; break;
        case ':': cols[0]=0x00; cols[1]=0x36; cols[2]=0x36; cols[3]=0x00; cols[4]=0x00; break;
        case '-': cols[0]=0x08; cols[1]=0x08; cols[2]=0x08; cols[3]=0x08; cols[4]=0x08; break;
        case '#': cols[0]=0x14; cols[1]=0x7F; cols[2]=0x14; cols[3]=0x7F; cols[4]=0x14; break;
        default: break;
    }
}

static void hud_draw_str(volatile uint16_t *fb, int x, int y, const char *s, uint16_t fg) {
    while (*s && x <= 122) {
        uint8_t cols[5];
        get_glyph_5x7(*s, cols);
        for (int cx = 0; cx < 5; ++cx) {
            uint8_t bits = cols[cx];
            for (int cy = 0; cy < 7; ++cy) {
                if ((bits >> cy) & 1U) {
                    fb[(y + cy) * 128 + (x + cx)] = fg;
                }
            }
        }
        x += 6;
        ++s;
    }
}

static void fmt_u2(char *dst, uint32_t v) {
    if (v > 99U) v = 99U;
    dst[0] = (char)('0' + (v / 10U));
    dst[1] = (char)('0' + (v % 10U));
    dst[2] = '\0';
}

void st7735s_present_frame(uint64_t fb_base, uint64_t arena_base,
                           uint32_t mode, uint32_t scene,
                           uint32_t fps, uint32_t jit_us, uint32_t traps) {
    // Wait for prior DMA transfer before overwriting back buffer if needed
    st7735s_wait_dma();

    // 1. Clear 16-row HUD bar in fb_base (rows 0..15 -> 0x0000..0x07FF) to dark slate + accent line
    volatile uint64_t *fb64 = (volatile uint64_t *)(uintptr_t)fb_base;
    uint64_t bg4 = 0x0842084208420842ULL;
    for (uint32_t i = 0; i < (15U * 128U * 2U) / 8U; ++i) {
        fb64[i] = bg4;
    }
    uint64_t sep4 = (traps > 0U && g_rtos.alarm_ticks > 0U)
                  ? 0xF800F800F800F800ULL   // Red divider when trap alarm active
                  : 0x07FF07FF07FF07FFULL;  // Neon cyan divider
    for (uint32_t i = (15U * 128U * 2U) / 8U; i < (16U * 128U * 2U) / 8U; ++i) {
        fb64[i] = sep4;
    }

    // 2. Render crisp 5x7 HUD telemetry onto fb_base
    volatile uint16_t *fb16 = (volatile uint16_t *)(uintptr_t)fb_base;
    const char *mode_str = (mode == MODE_WASM_HW) ? "WASM-HW"
                         : (mode == MODE_NATIVE)  ? "RV64IMA" : "WASM-SW";
    uint16_t mode_col = (mode == MODE_WASM_HW) ? 0x07ECu  // Emerald
                      : (mode == MODE_NATIVE)  ? 0x07FFu  // Cyan
                                               : 0xFD20u; // Amber
    hud_draw_str(fb16, 2, 1, mode_str, mode_col);

    char num[4];
    hud_draw_str(fb16, 50, 1, "F:", 0xBDF7u);
    fmt_u2(num, fps);
    hud_draw_str(fb16, 62, 1, num, 0xFFFFu);

    hud_draw_str(fb16, 80, 1, "J:", 0xBDF7u);
    fmt_u2(num, jit_us);
    hud_draw_str(fb16, 92, 1, num, 0x07E0u);
    hud_draw_str(fb16, 104, 1, "US", 0xBDF7u);

    const char *sc_str = (scene == SCENE_CUBE) ? "CUBE"
                       : (scene == SCENE_OCTA) ? "OCTA"
                       : (scene == SCENE_GEM)  ? "GEM" : "WIRE";
    hud_draw_str(fb16, 2, 8, sc_str, 0xFFE0u);

    if (traps == 0U) {
        hud_draw_str(fb16, 44, 8, "SANDBOX:OK", 0x07E0u);
    } else {
        hud_draw_str(fb16, 44, 8, "TRAP#", 0xF800u);
        fmt_u2(num, traps);
        hud_draw_str(fb16, 74, 8, num, 0xF800u);
        hud_draw_str(fb16, 90, 8, "SAFE", 0x07E0u);
    }

    // 3. Fast 64-bit blit of 128x144 3D viewport (rows 16..159 = 0x1000..0x9FFF)
    volatile uint64_t *src64 = (volatile uint64_t *)(uintptr_t)(arena_base + 0x1000ULL);
    volatile uint64_t *dst64 = (volatile uint64_t *)(uintptr_t)(fb_base + 0x1000ULL);
    const uint32_t words64 = (144U * 128U * 2U) / 8U; // 4,608 doublewords = 36,864 bytes
    for (uint32_t i = 0; i < words64; ++i) {
        dst64[i] = src64[i];
    }

    // 4. Launch Hardware ST7735S SPI DMA Framebuffer Streamer (DDR3 -> PMOD0 @ 25 MHz!)
    st7735s_set_window(0U, 0U, g_lcd_w - 1U, g_lcd_h - 1U);
    LCD_DMA_BASE = fb_base;
    LCD_DMA_LEN  = (uint64_t)g_lcd_w * (uint64_t)g_lcd_h * 2ULL;
    LCD_DMA_GO   = 3ULL; // bit0=GO, bit1=swap RGB565 LE->BE wire order
}
