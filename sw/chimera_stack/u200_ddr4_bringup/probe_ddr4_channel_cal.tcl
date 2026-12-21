# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# sw/chimera_stack/u200_ddr4_bringup/probe_ddr4_channel_cal.tcl
# Standalone Vivado Hardware Manager Probe for Alveo U200 / VCU1525
# (`xcvu9p_0`, IDCODE=0x14B31093, target localhost:3121/xilinx_tcf/Xilinx/21440289I02NA)
#
# Performs:
#   1. Pre-flight SYSMONE4 die temperature & rail check (aborts if T > 75.0 C!).
#   2. Optional bitstream flash (`BITSTREAM_C0` / `BITSTREAM_C1`) to auto-identify
#      which DDR4 channel (C0 vs C1) corresponds to the physically installed
#      Lexar 8 GiB DDR4-3200 Non-ECC 1Rx8 UDIMM (`X005BA0VF9`) in slot 1.
#   3. Queries UltraScale+ DDR4 MIG hardware debug core (`get_hw_migs`) for
#      `CAL_STATUS` / `init_calib_complete == 1`.
#   4. Runs non-destructive JTAG-AXI (`hw_axi_1`) read/write pattern smoke test
#      at `0x8000_0000`, `0x8010_0000`, `0x9000_0000`, `0xFFFF_F000`.
#   5. Post-flight SYSMONE4 thermal check (`<= 75.0 C`).
# ==============================================================================

set max_safe_temp_c 75.0
if {[info exists ::env(MAX_SAFE_TEMP_C)] && $::env(MAX_SAFE_TEMP_C) ne ""} {
    set max_safe_temp_c [expr {double($::env(MAX_SAFE_TEMP_C))}]
}

set hw_server_url "localhost:3121"
if {[info exists ::env(HW_SERVER_URL)] && $::env(HW_SERVER_URL) ne ""} {
    set hw_server_url $::env(HW_SERVER_URL)
}

proc check_sysmon_thermal {dev limit_c phase} {
    set sysmons [get_hw_sysmons -of_objects $dev]
    if {[llength $sysmons] == 0} {
        puts "WARN: [$phase] No hw_sysmon object exposed on $dev."
        return 0.0
    }
    set sm [lindex $sysmons 0]
    refresh_hw_sysmon $sm
    set temp_c  [get_property TEMPERATURE $sm]
    set vccint  [get_property VCCINT $sm]
    set vccaux  [get_property VCCAUX $sm]
    set vccbram [get_property VCCBRAM $sm]
    puts [format "SYSMON [%s]: TEMP=%.2f C | VCCINT=%.3f V | VCCAUX=%.3f V | VCCBRAM=%.3f V" \
          $phase $temp_c $vccint $vccaux $vccbram]
    if {$temp_c > $limit_c} {
        puts [format "FATAL THERMAL ABORT [%s]: TEMP=%.2f C exceeds safe limit %.2f C!" \
              $phase $temp_c $limit_c]
        exit 99
    }
    return $temp_c
}

proc test_ddr4_jtag_axi {} {
    set axis [get_hw_axis -quiet]
    if {[llength $axis] == 0} {
        puts "WARN: No jtag_axi hw_axi core detected in active design."
        return 0
    }
    set axi [lindex $axis 0]
    set test_addrs [list 0x80000000 0x80100000 0x90000000 0xFFFFF000]
    set test_pats  [list 0x5A5A3C3C 0xDEADBEEF 0x13572468 0xCAFEBABE]
    set ok_cnt 0
    for {set i 0} {$i < [llength $test_addrs]} {incr i} {
        set addr [lindex $test_addrs $i]
        set pat  [lindex $test_pats  $i]
        set wtxn "wr_ddr4_$i"
        set rtxn "rd_ddr4_$i"
        catch {delete_hw_axi_txn [get_hw_axi_txns -quiet $wtxn]}
        catch {delete_hw_axi_txn [get_hw_axi_txns -quiet $rtxn]}
        create_hw_axi_txn $wtxn $axi -address $addr -data $pat -len 1 -size 32 -type write
        run_hw_axi [get_hw_axi_txns $wtxn]
        create_hw_axi_txn $rtxn $axi -address $addr -len 1 -size 32 -type read
        run_hw_axi [get_hw_axi_txns $rtxn]
        set got [string toupper [get_property DATA [get_hw_axi_txns $rtxn]]]
        set exp [string toupper [string range $pat 2 end]]
        puts "DDR4_SMOKE addr=$addr wrote=$exp read=$got"
        if {$got eq $exp} {
            incr ok_cnt
        }
    }
    return [expr {$ok_cnt == [llength $test_addrs]}]
}

proc probe_active_mig {dev label} {
    refresh_hw_device $dev
    set migs [get_hw_migs -quiet -of_objects $dev]
    if {[llength $migs] == 0} {
        puts "MIG [$label]: No hw_mig debug core found (ensure .ltx probes loaded)."
        return 0
    }
    set mig [lindex $migs 0]
    refresh_hw_mig $mig
    set cal_status [get_property CAL_STATUS $mig]
    puts "MIG [$label]: CAL_STATUS=$cal_status"
    if {[string toupper $cal_status] eq "PASS"} {
        set axi_ok [test_ddr4_jtag_axi]
        puts "MIG [$label]: init_calib_complete=1 | JTAG-AXI smoke=$axi_ok"
        return $axi_ok
    }
    return 0
}

open_hw_manager
connect_hw_server -url $hw_server_url -allow_non_jtag
open_hw_target

set devs [get_hw_devices xcvu9p_*]
if {[llength $devs] == 0} {
    puts "ERROR: No xcvu9p_* device found on JTAG chain!"
    exit 2
}
set dev [lindex $devs 0]
current_hw_device $dev
refresh_hw_device $dev

check_sysmon_thermal $dev $max_safe_temp_c "PRE_PROBE"

set matched_channel "NONE"
foreach ch [list C0 C1] {
    set bit_env "BITSTREAM_${ch}"
    set ltx_env "PROBES_${ch}"
    if {[info exists ::env($bit_env)] && $::env($bit_env) ne "" && [file exists $::env($bit_env)]} {
        puts "=== Flashing candidate DDR4 channel $ch: $::env($bit_env) ==="
        set_property PROGRAM.FILE $::env($bit_env) $dev
        if {[info exists ::env($ltx_env)] && $::env($ltx_env) ne "" && [file exists $::env($ltx_env)]} {
            set_property PROBES.FILE $::env($ltx_env) $dev
        }
        program_hw_devices $dev
        after 500
        check_sysmon_thermal $dev $max_safe_temp_c "POST_FLASH_${ch}"
        if {[probe_active_mig $dev $ch]} {
            set matched_channel $ch
            break
        }
    }
}

if {$matched_channel eq "NONE"} {
    # Probe whatever image is already loaded on the FPGA
    if {[probe_active_mig $dev "ACTIVE"]} {
        set matched_channel "ACTIVE_PASS"
    }
}

check_sysmon_thermal $dev $max_safe_temp_c "POST_PROBE"
puts "DDR4_CHANNEL_PROBE_RESULT=$matched_channel"

close_hw_target
disconnect_hw_server
close_hw_manager

if {$matched_channel eq "NONE"} {
    puts "ERROR: DDR4 calibration did not reach init_calib_complete == 1 on probed channels."
    exit 1
}
exit 0
