# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# build_gowin_flash.tcl -- Turnkey Official Gowin EDA (`gw_sh`) Build for
# Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`, `GW5AST-138B`):
#   * 6-Stage Overlapped RV64IMACV Core + 1.5-LSU 4-Entry Posted Store Buffer
#   * Canonical Chimera-Nano (`R01=0`, Wasm+v128 + ARM Thumb-2) + 512-BSRAM-UOC
#   * VLEN=128 VPU with 16 x MULTALU27X18 Hard GW5AST DSPs
#   * 3-Tier Physical Memory:
#       2 KiB Unmodified Canonical `mosaic_tile_l0` -> 64 KiB BSRAM L2 Cache ->
#       REAL Physical 1 GiB DDR3 SDRAM (`2x H5TQ4G63EFR-RDC`, 400 MHz / 1:4)
#   * Hard PLL (`PLL_L[0]`): 50/60 MHz SoC + 48.000 MHz USB-CDC + 400 MHz DDR3
#   * Real Winbond W25Q64 MSPI Flash (`L12/T19/P22/R22`, `use_mspi_as_gpio=1`)
# ============================================================================

set script_dir [file dirname [file normalize [info script]]]
set demo_dir   [file normalize "$script_dir/.."]
set repo_root  [file normalize "$demo_dir/../../../.."]
set stage_dir  "$demo_dir/build/gowin_src"
set ddr_inc    "$demo_dir/build/gowin_ddr_inc"
set fw_hex     "$demo_dir/fw/bootrom/bootrom.hex"
set gw_ide     "/Applications/GowinIDE.app/Contents/Resources/Gowin_EDA/IDE"
set pll_init_v "$gw_ide/ipcore/PLL_ADV/data/PLL/pll_init.v"
set gw_ddr_dir "$gw_ide/ipcore/DDR3/data/ddr3_1_4code_hs"

if {![file exists $fw_hex]} {
    error "Missing firmware hex: $fw_hex (run `make fw` first!)"
}

file mkdir $stage_dir
file mkdir $ddr_inc

# Generate direct GW5AST-138B 8x DPB Stage-0 BootROM (`16 KiB`, `WRITE_MODE0=2'b00`, bit-exact from bootrom.hex!)
exec python3 "$demo_dir/scripts/gen_gowin_dpb_bootrom.py" "$fw_hex" "$stage_dir/tang_bram_bootrom.sv" 2048

# Generate Official Sipeed Tang Console 138K 1 GiB DDR3 Parameters (2x H5TQ4G63EFR-RDC, 400MHz 1:4)
set f [open "$ddr_inc/ddr3_name.v" w]
puts $f "`define module_name_ddr DDR3_Memory_Interface_Top"
puts $f "`define getname(oriName,tmodule_name) \\~oriName.tmodule_name "
close $f

set f [open "$ddr_inc/DDR3_define.v" w]
puts $f "`define DDR3_PHY_MC"
puts $f "`define EBR_BASED"
puts $f "`define ARORA_138K"
close $f

set f [open "$ddr_inc/gwmc_param.v" w]
puts $f {parameter DRAM_TYPE = "DDR3";
parameter nCK_PER_CLK = 4;
parameter tCK = 3200;
parameter REG_CTRL = "OFF";
parameter DQ_WIDTH = 32;
parameter DRAM_WIDTH = 16;
parameter ECC = "OFF";
parameter RANK_WIDTH = 1;
parameter BANK_WIDTH = 3;
parameter ROW_WIDTH = 15;
parameter COL_WIDTH = 10;
parameter S_AXI_AWID_WIDTH = 4;
parameter S_AXI_ARID_WIDTH = 4;
parameter Arbitration_Mode = "MODE4";
parameter tRP = 15000;
parameter tRRD = 10000;
parameter tRTP = 7500;
parameter tRCD = 15000;
parameter tRC = 55000;
parameter tRAS = 37500;
parameter tFAW = 40000;
parameter tWTR = 7500;
parameter tCKE = 10000;
parameter tREFI = 7800000;
parameter tRFC = 260000;
parameter tDLLK = 512;
parameter BURST_MODE = "8";
parameter BURST_LEN = 1;
parameter BURST_TYPE = "SEQ";
parameter CL = 6;
parameter CWL = 5;
parameter AL = "0";
parameter SLOT_0_CONFIG = 8'b00000001;
parameter SLOT_1_CONFIG = 8'b00000000;
parameter RTT_NOM = "40";
parameter RTT_WR = "OFF";
parameter USER_REFRESH = "OFF";
parameter ADDR_CMD_MODE = "1T";
parameter OUTPUT_DRV = "HIGH";}
close $f

proc stage_sv {src dst_dir fw_hex_abs {prepend_defs ""}} {
    set bn  [file tail $src]
    set dst "$dst_dir/$bn"
    set in  [open $src r]
    set txt [read $in]
    close $in
    regsub -all {`default_nettype[ \t]+none} $txt {// gowin_synth_compat: default_nettype none} txt
    regsub -all {"fw/bootrom/bootrom\.hex"} $txt "\"$fw_hex_abs\"" txt
    regsub -all {"fw/rtos/firmware\.hex"} $txt "\"$fw_hex_abs\"" txt
    for {set b 0} {$b < 8} {incr b} {
        regsub -all "\"fw_b${b}\\.hex\"" $txt "\"$dst_dir/fw_b${b}.hex\"" txt
    }
    if {$prepend_defs ne ""} {
        set txt "$prepend_defs\n$txt"
    }
    set out [open $dst w]
    puts -nonewline $out $txt
    close $out
    return $dst
}

# Stage include headers
foreach hdr [concat [glob -nocomplain "$demo_dir/config/*.svh"] \
                    [glob -nocomplain "$repo_root/rtl/core/*.svh"] \
                    [glob -nocomplain "$repo_root/rtl/common/*.svh"]] {
    stage_sv $hdr $stage_dir $fw_hex
}

# Target Device: Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0`)
set_device -name GW5AST-138B GW5AST-LV138PG484AC1/I0

# Official Gowin GW5AST-138B Hard PLL Calibration + DDR3 Memory Interface v5.9 IP
add_file -type verilog $pll_init_v
add_file -type verilog "$gw_ddr_dir/ddr3_1_4code_hs.v"
add_file -type verilog "$gw_ddr_dir/DDR3_TOP.v"

# Canonical MosaicRV RTL (100% unmodified source -> staged verbatim minus EX3094 pragma)
set canon_rtl_files [list \
    "$repo_root/rtl/core/mosaic_pkg.sv" \
    "$repo_root/rtl/common/mosaic_icg.sv" \
    "$repo_root/rtl/core/mosaic_decoder.sv" \
    "$repo_root/rtl/core/mosaic_alu.sv" \
    "$repo_root/rtl/core/mosaic_branch_cmp.sv" \
    "$repo_root/rtl/core/mosaic_branch_target.sv" \
    "$repo_root/rtl/core/mosaic_muldiv.sv" \
    "$repo_root/rtl/core/mosaic_amo_alu.sv" \
    "$repo_root/rtl/core/mosaic_ptw.sv" \
    "$repo_root/rtl/core/mosaic_ptw2.sv" \
    "$repo_root/rtl/core/mosaic_tlb.sv" \
    "$repo_root/rtl/core/mosaic_pmp.sv" \
    "$repo_root/rtl/core/mosaic_chimera_nano_mcu_fe.sv" \
    "$repo_root/rtl/core/mosaic_tile_l0_bank.sv" \
    "$repo_root/rtl/core/mosaic_tile_l0.sv" \
]

# Stage FPGA-Fit mosaic_cfg_pkg.svh (MOSAIC_PMP_ENTRIES=4) ahead of $demo_dir/config in -include_path
stage_sv "$demo_dir/config/mosaic_cfg_pkg.svh" $stage_dir $fw_hex "`define GOWIN_FPGA_FIT"

foreach f $canon_rtl_files {
    set sf [stage_sv $f $stage_dir $fw_hex]
    add_file -type verilog $sf
}

# Modular v4 SoC RTL loaded from single authoritative manifest `rtl/rtl_sources.f`
# GW5AST-138B pragmatic FPGA-fit defines (strictly FPGA-only; frozen A0 core RTL/security intact):
#   - GOWIN_FPGA_FIT:        BSRAM I$/L1D-valid, 1-wide Pipe-0 + 1-lane FP + DSP offload, 1024-entry UOC, non-spec FE_STREAM, 64b SoC refills
#   - GOWIN_FPGA_FIT_NOPAIR: bypasses dynamic 2-op pair matcher in mcu_chimera_fe for clean CLS / 10 MHz closure
#   - GOWIN_DISABLE_USB_CDC: disables unused soft USB-CDC PHY to reclaim CLS/routing (UART console primary)
set fit_defs "`define GOWIN_FPGA_FIT\n`define GOWIN_FPGA_FIT_NOPAIR\n`define GOWIN_DISABLE_USB_CDC"
set ddr_defs "`define GOWIN_EXT_PLL\n`define GOWIN_DDR3_EMIF\n`define TANG138K_ENABLE_DDR3_PINS\n$fit_defs"
set mf [open "$demo_dir/rtl/rtl_sources.f" r]
set manifest_lines [split [read $mf] "\n"]
close $mf

foreach raw_line $manifest_lines {
    set rel [string trim $raw_line]
    if {$rel eq "" || [string match "#*" $rel]} { continue }
    if {$rel eq "rtl/mem/tang_bram_bootrom.sv"} {
        # Replaced by direct 8x GW5A DPB BootROM generated above
        add_file -type verilog "$stage_dir/tang_bram_bootrom.sv"
    } elseif {$rel eq "rtl/mem/tang_ddr3_subsys.sv" || $rel eq "rtl/mem/w4_tile_l0_data_gw5a.sv" || $rel eq "rtl/mcu_core/mcu_l1d_cache_16k.sv" || $rel eq "rtl/mcu_core/mcu_fpr_rf.sv" || $rel eq "rtl/soc/tang_console_138k_soc_top.sv"} {
        add_file -type verilog [stage_sv "$demo_dir/$rel" $stage_dir $fw_hex $ddr_defs]
    } else {
        add_file -type verilog [stage_sv "$demo_dir/$rel" $stage_dir $fw_hex $fit_defs]
    }
}

# Gowin Hard-PLL + DDR3 Top Wrapper
add_file -type verilog [stage_sv "$demo_dir/rtl/soc/tang_console_138k_v4_gowin_top.sv" $stage_dir $fw_hex $ddr_defs]

# Physical Pin (incl. 65 DDR3 SSTL15 pins + INS_LOC) & Timing Constraints
add_file -type cst "$demo_dir/constraints/tang_console_138k_v3_ddr3.cst"
add_file -type sdc "$demo_dir/constraints/tang_console_138k_demo.sdc"

# Project Options (SV2017, MSPI/CPU as GPIO for real W25Q64, compressed .fs)
set_option -verilog_std sysv2017
set_option -top_module tang_console_138k_v4_gowin_top
set_option -include_path "$ddr_inc;$gw_ddr_dir;$stage_dir;$demo_dir/config;$repo_root/rtl/common;$repo_root/rtl/core;$demo_dir/rtl;$demo_dir/rtl/mcu_core;$demo_dir/rtl/mem;$demo_dir/rtl/soc"
set_option -use_mspi_as_gpio 1
set_option -use_sspi_as_gpio 1
set_option -use_cpu_as_gpio 1
set_option -use_done_as_gpio 0
set_option -bit_compress 1
set_option -output_base_name tang_console_138k_v4
set_option -frequency 10
set_option -maxfan 200
set_option -resource_sharing 1
set_option -enable_dsrm 1
set_option -convert_sdp32_36_to_sdp16_18 1
set_option -rw_check_on_ram 0
set_option -replicate_resources 0
set_option -timing_driven 1
set_option -place_option 4
set_option -route_option 0
set_option -route_maxfan 500
set_option -correct_hold_violation 1
set_option -gen_sdf 0
set_option -gen_posp 0
set_option -gen_text_timing_rpt 1

# Run Synthesis, Place & Route, Timing Report, and Bitstream Generation
run all

puts "========================================================================"
puts " DONE: Official Gowin EDA Bitstream at impl/pnr/tang_console_138k_v4.fs"
puts "========================================================================"
