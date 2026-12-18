# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# program_vcu1525.tcl -- Safe JTAG Bitstream Programmer + Immediate SYSMONE4
# Thermal Verification for Xilinx VCU1525 (`xcvu9p_0`, `IDCODE = 0x14B31093`).
#
# Usage:
#   BITFILE=/path/to/vcu1525_w15_xcvu9p-fsgd2104-2L-e.bit \
#     vivado -mode batch -nojournal -nolog -source program_vcu1525.tcl
# ==============================================================================

if {![info exists ::env(BITFILE)] || $::env(BITFILE) eq ""} {
    puts "ERROR: Set BITFILE=/path/to/bitstream.bit"
    exit 1
}
set bitfile [file normalize $::env(BITFILE)]
if {![file exists $bitfile]} {
    puts "ERROR: Bitstream not found: $bitfile"
    exit 1
}

set ltxfile ""
if {[info exists ::env(LTXFILE)] && [file exists $::env(LTXFILE)]} {
    set ltxfile [file normalize $::env(LTXFILE)]
} else {
    set cand "[file rootname $bitfile].ltx"
    if {[file exists $cand]} { set ltxfile $cand }
}

set hw_url "localhost:3121"
if {[info exists ::env(HW_SERVER_URL)] && $::env(HW_SERVER_URL) ne ""} {
    set hw_url $::env(HW_SERVER_URL)
}

open_hw_manager
connect_hw_server -url $hw_url
open_hw_target

set dev [lindex [get_hw_devices xcvu9p*] 0]
if {$dev eq ""} {
    puts "ERROR: No xcvu9p JTAG device found! Devices: [get_hw_devices]"
    exit 2
}
current_hw_device $dev
refresh_hw_device $dev

set sm [get_hw_sysmons -of_objects $dev]
set pre_temp [get_property TEMPERATURE $sm]
set pre_vcc  [get_property VCCINT $sm]
puts "PRE_PROGRAM_SYSMON: DEVICE=$dev IDCODE=0x[get_property IDCODE_HEX $dev] TEMP=${pre_temp}C VCCINT=${pre_vcc}V"
if {$pre_temp > 75.0} {
    puts "FATAL THERMAL ABORT: Pre-program die temperature ${pre_temp}C > 75.0C!"
    exit 3
}

set_property PROGRAM.FILE $bitfile $dev
if {$ltxfile ne ""} {
    set_property PROBES.FILE $ltxfile $dev
}

puts "Programming $dev with $bitfile ..."
program_hw_devices $dev
refresh_hw_device $dev

set sm [get_hw_sysmons -of_objects $dev]
set post_temp [get_property TEMPERATURE $sm]
set post_vcc  [get_property VCCINT $sm]
set post_aux  [get_property VCCAUX $sm]
set post_bram [get_property VCCBRAM $sm]
puts "POST_PROGRAM_SYSMON: TEMP=${post_temp}C VCCINT=${post_vcc}V VCCAUX=${post_aux}V VCCBRAM=${post_bram}V"
if {$post_temp > 75.0} {
    puts "FATAL THERMAL ABORT: Post-program die temperature ${post_temp}C > 75.0C!"
    exit 4
}

set axi_cores [get_hw_axis -of_objects $dev]
puts "DETECTED_HW_AXIS=$axi_cores"
close_hw_target
disconnect_hw_server
exit 0
