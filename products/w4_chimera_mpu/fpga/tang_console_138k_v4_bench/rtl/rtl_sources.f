# Authoritative v4.1 Modular RTL Manifest (consumed by Makefile, Gowin TCL, Yosys/Slang, OSS, and .gprj)
# Canonical W1-Chimera-MCU Unified High-IPC Core + Core-Internal mosaic_tile_l0 +
# Pipelined Chimera-FE + Split-Channel AXI4 Crossbar + Hardware XIP Cache+Prefetcher + 256b L2.
rtl/mcu_core/mcu_core_pkg.sv
rtl/mcu_core/mcu_amo_alu.sv
rtl/mcu_core/mcu_muldiv_dsp.sv
rtl/mcu_core/mcu_bsram_uoc.sv
rtl/mcu_core/mcu_bpu.sv
rtl/mcu_core/mcu_fp_lane.sv
rtl/mcu_core/mcu_fp_divsqrt.sv
rtl/mcu_core/mcu_fpr_rf.sv
rtl/mcu_core/mcu_vpu_128.sv
rtl/mcu_core/mcu_icache_32k.sv
rtl/mcu_core/mcu_if_stage.sv
rtl/mcu_core/mcu_id_rf_stage.sv
rtl/mcu_core/mcu_ex_stage.sv
rtl/mem/w4_tile_l0_data_gw5a.sv
rtl/mcu_core/mcu_lsu_1p5.sv
rtl/mcu_core/mcu_csr_pmu_trap.sv
rtl/mcu_core/mcu_chimera_ucode_seq.sv
rtl/mcu_core/mcu_chimera_fillopt.sv
rtl/mcu_core/mcu_chimera_fe.sv
rtl/mcu_core/mcu_core_top.sv
rtl/mem/tang_bram_bootrom.sv
rtl/mem/tang_xip_cache_prefetch.sv
rtl/mem/tang_l2_cache_64k.sv
rtl/mem/tang_ddr3_subsys.sv
rtl/soc/rr_arbiter.sv
rtl/soc/skid_buffer.sv
rtl/soc/tang_axi4_reg_slice64.sv
rtl/soc/tang_axi4_smart_hub.sv
rtl/soc/tang_st7735s_spi_dma.sv
rtl/soc/tang_ws2812_ctrl.sv
rtl/soc/tang_gpio_btn_led.sv
rtl/soc/tang_spi_flash.sv
rtl/soc/tang_usb_cdc_soft.sv
rtl/soc/tang_uart_console.sv
rtl/soc/tang_console_138k_soc_top.sv
