# SPDX-License-Identifier: Apache-2.0
# ==============================================================================
# flash_c2_32b_2400_verify.tcl -- Live USB-JTAG Flash & Full 4 GiB DDR4
# Calibration / Anti-Aliasing / Walking-1-0 / 128B Burst / DM_n Verifier
# for VCU1525 Slot C2 (Bank 46 + Bank 47, 32-bit @ 2400 MT/s).
#
# Environment Overrides:
#   REPO_ROOT       : Path to MosaicRV repository root
#   BUILD_DIR       : Build directory containing c2_32b_2400.{bit,ltx}
#   BIT_FILE        : Explicit bitstream path override
#   LTX_FILE        : Explicit debug probes path override
#   HW_SERVER_URL   : Vivado hw_server URL (default: localhost:3121)
#   MAX_SAFE_TEMP_C : Live SYSMON4 abort ceiling in C (default: 75.0)
# ==============================================================================

set script_dir [file normalize [file dirname [info script]]]
set repo_root  [expr {[info exists ::env(REPO_ROOT)] && $::env(REPO_ROOT) ne "" \
                      ? [file normalize $::env(REPO_ROOT)] \
                      : [file normalize [file join $script_dir "../../../.."]]}]
set build_dir  [expr {[info exists ::env(BUILD_DIR)] && $::env(BUILD_DIR) ne "" \
                      ? [file normalize $::env(BUILD_DIR)] \
                      : [file join $repo_root "build/vcu1525_c2_32b_2400"]}]
set max_safe_temp_c [expr {[info exists ::env(MAX_SAFE_TEMP_C)] && $::env(MAX_SAFE_TEMP_C) ne "" \
                           ? [expr {double($::env(MAX_SAFE_TEMP_C))}] : 75.0}]
set hw_server_url   [expr {[info exists ::env(HW_SERVER_URL)] && $::env(HW_SERVER_URL) ne "" \
                           ? $::env(HW_SERVER_URL) : "localhost:3121"}]
set bit_file        [expr {[info exists ::env(BIT_FILE)] && $::env(BIT_FILE) ne "" \
                           ? $::env(BIT_FILE) : [file join $build_dir "c2_32b_2400.bit"]}]
set ltx_file        [expr {[info exists ::env(LTX_FILE)] && $::env(LTX_FILE) ne "" \
                           ? $::env(LTX_FILE) : [file join $build_dir "c2_32b_2400.ltx"]}]

proc check_sysmon {dev limit_c phase} {
    set sms [get_hw_sysmons -quiet -of_objects $dev]
    if {[llength $sms] == 0} { puts "FATAL THERMAL ABORT ($phase): no sysmon!"; exit 98 }
    set sm [lindex $sms 0]
    refresh_hw_sysmon $sm
    set temp_c  [get_property TEMPERATURE $sm]
    set vccint  [get_property VCCINT $sm]
    set vccaux  [get_property VCCAUX $sm]
    set vccbram [get_property VCCBRAM $sm]
    puts [format "SYSMON_%s: TEMP=%.2f C | VCCINT=%.3f V | VCCAUX=%.3f V | VCCBRAM=%.3f V" \
        $phase $temp_c $vccint $vccaux $vccbram]
    if {$temp_c > $limit_c} {
        puts [format "FATAL THERMAL ABORT (%s): TEMP=%.2f C > %.2f C!" $phase $temp_c $limit_c]
        exit 99
    }
    return $temp_c
}
proc axi_rd64 {axi addr_hex tag} {
    set t "rd64_${tag}"
    catch {delete_hw_axi_txn [get_hw_axi_txns -quiet $t]}
    create_hw_axi_txn $t $axi -address $addr_hex -len 1 -type read
    run_hw_axi [get_hw_axi_txns $t]
    return [string toupper [get_property DATA [get_hw_axi_txns $t]]]
}
proc axi_wr64 {axi addr_hex data_hex tag} {
    set t "wr64_${tag}"
    catch {delete_hw_axi_txn [get_hw_axi_txns -quiet $t]}
    create_hw_axi_txn $t $axi -address $addr_hex -data $data_hex -len 1 -type write
    run_hw_axi [get_hw_axi_txns $t]
}

open_hw_manager
connect_hw_server -url $hw_server_url -allow_non_jtag
set tgts [get_hw_targets]
if {[llength $tgts] == 0} { puts "ERROR: NO_JTAG_TARGETS_FOUND"; exit 20 }
open_hw_target [lindex $tgts 0]
set dev [lindex [get_hw_devices xcvu9p*] 0]
current_hw_device $dev
refresh_hw_device $dev
puts "DEVICE=[get_property NAME $dev] IDCODE=[get_property IDCODE $dev]"
check_sysmon $dev $max_safe_temp_c "PRE_C2_32B_2400"

set_property PROGRAM.FILE $bit_file $dev
if {[file exists $ltx_file]} {
    set_property PROBES.FILE  $ltx_file $dev
    set_property FULL_PROBES.FILE $ltx_file $dev
}
program_hw_devices $dev
after 2500
refresh_hw_device $dev
check_sysmon $dev $max_safe_temp_c "POST_C2_32B_2400"

set axi [lindex [get_hw_axis -quiet] 0]
set r00 [axi_rd64 $axi 0000000000000000 "m00"]
set r08 [axi_rd64 $axi 0000000000000008 "m08"]
set r10 [axi_rd64 $axi 0000000000000010 "m10"]
set r18 [axi_rd64 $axi 0000000000000018 "m18"]
set st32 [expr "0x[string range $r08 end-7 end]"]
set cal_done [expr {($st32 >> 1) & 1}]
puts "CTRL_BAR_00=0x$r00 | CTRL_BAR_08=0x$r08 | CTRL_BAR_10=0x$r10 | CTRL_BAR_18=0x$r18 | ddr4_calib_done=$cal_done"

set mig [lindex [get_hw_migs -quiet -of_objects $dev] 0]
if {$mig ne ""} {
    refresh_hw_mig $mig
    report_hw_mig $mig
}

if {$cal_done} {
    puts "=== C2 32-BIT (4 GiB) @ 2400 MT/s CALIBRATED!! RUNNING FULL 4 GiB NON-DESTRUCTIVE VERIFICATION ==="
    set test_pairs [list \
        000200000000 5A5A3C3CA5A5C3C3 \
        000200001000 1122334455667788 \
        000210000000 04000000A1B2C3D4 \
        000220000000 08000000DEADBEEF \
        000240000000 10000000CAFEBABE \
        000280000000 20000000FEEDFACE \
        0002C0000000 3000000013572468 \
        0002FFFFF000 3FFFFFF0A55AF00D \
        0002FFFFFF00 3FFFFFFF89ABCDEF \
        0002FFFFFFF8 3FFFFFFFDEAD1234 \
    ]
    set saved [list]
    set idx 0
    foreach {addr pat} $test_pairs {
        lappend saved [axi_rd64 $axi $addr "sv_$idx"]
        incr idx
    }
    set idx 0
    foreach {addr pat} $test_pairs {
        axi_wr64 $axi $addr $pat "wr_$idx"
        incr idx
    }
    set pass_cnt 0
    set tot_cnt 0
    set idx 0
    foreach {addr pat} $test_pairs {
        set got [axi_rd64 $axi $addr "rd_$idx"]
        set ok [expr {$got eq $pat}]
        if {$ok} { incr pass_cnt }
        incr tot_cnt
        puts "ANTI_ALIAS_4G_C2 addr=0x$addr wrote=0x$pat read=0x$got match=$ok"
        incr idx
    }
    set idx 0
    foreach {addr pat} $test_pairs {
        axi_wr64 $axi $addr [lindex $saved $idx] "rs_$idx"
        incr idx
    }
    puts "ANTI_ALIAS_SUMMARY_C2_4G: $pass_cnt / $tot_cnt PASSED"

    set wpass 0
    set wtot 0
    foreach baddr {000200002000 000280002000} {
        set orig [axi_rd64 $axi $baddr "wsv"]
        for {set b 0} {$b < 64} {incr b} {
            set w1 [format "%016llX" [expr {wide(1) << $b}]]
            axi_wr64 $axi $baddr $w1 "w1_$b"
            set g1 [axi_rd64 $axi $baddr "r1_$b"]
            if {$g1 eq $w1} { incr wpass } else { puts "WALK1_FAIL addr=0x$baddr bit=$b exp=$w1 got=$g1" }
            incr wtot
            set w0 [format "%016llX" [expr {(~(wide(1) << $b)) & 0xFFFFFFFFFFFFFFFF}]]
            axi_wr64 $axi $baddr $w0 "w0_$b"
            set g0 [axi_rd64 $axi $baddr "r0_$b"]
            if {$g0 eq $w0} { incr wpass } else { puts "WALK0_FAIL addr=0x$baddr bit=$b exp=$w0 got=$g0" }
            incr wtot
        }
        axi_wr64 $axi $baddr $orig "wrs"
    }
    puts "WALKING_64B_SUMMARY_C2_4G: $wpass / $wtot PASSED"

    # Multi-beat AXI4 burst test (16 beats x 8B = 128B) across 0 GiB, 2 GiB, and 4 GiB-256B
    set bpass 0
    set btot 0
    foreach baddr {000200004000 000280004000 0002FFFFFF00} {
        set pat16 "0123456789ABCDEF_FEDCBA9876543210_55AA55AA33CC33CC_AA55AA55CC33CC33_DEADBEEFCAFEBABE_13579BDF2468ACE0_0F0F0F0FF0F0F0F0_A5A5A5A55A5A5A5A_1111222233334444_5555666677778888_9999AAAABBBBCCCC_DDDDEEEEFFFF0000_0001000200030004_8000400020001000_00FF00FF00FF00FF_FF00FF00FF00FF00"
        set pat16_clean [string map {"_" ""} $pat16]
        catch {delete_hw_axi_txn [get_hw_axi_txns -quiet b_sv]}
        create_hw_axi_txn b_sv $axi -address $baddr -len 16 -type read
        run_hw_axi [get_hw_axi_txns b_sv]
        set b_orig [string toupper [get_property DATA [get_hw_axi_txns b_sv]]]
        catch {delete_hw_axi_txn [get_hw_axi_txns -quiet b_wr]}
        create_hw_axi_txn b_wr $axi -address $baddr -data $pat16_clean -len 16 -type write
        run_hw_axi [get_hw_axi_txns b_wr]
        catch {delete_hw_axi_txn [get_hw_axi_txns -quiet b_rd]}
        create_hw_axi_txn b_rd $axi -address $baddr -len 16 -type read
        run_hw_axi [get_hw_axi_txns b_rd]
        set b_got [string toupper [get_property DATA [get_hw_axi_txns b_rd]]]
        catch {delete_hw_axi_txn [get_hw_axi_txns -quiet b_rs]}
        create_hw_axi_txn b_rs $axi -address $baddr -data $b_orig -len 16 -type write
        run_hw_axi [get_hw_axi_txns b_rs]
        set ok [expr {$b_got eq $pat16_clean}]
        if {$ok} { incr bpass }
        incr btot
        puts "BURST_128B_C2_4G addr=0x$baddr match=$ok"
    }
    puts "BURST_128B_SUMMARY_C2_4G: $bpass / $btot PASSED"

    puts "=== DM_n CALIBRATION MARGIN ACROSS BYTES 0..3 ==="
    for {set b 0} {$b < 4} {incr b} {
        set dl [get_property -quiet "WRITE_COMPLEX_DQS_TO_DM_MARGIN_LEFT_BYTE$b" $mig]
        set dr [get_property -quiet "WRITE_COMPLEX_DQS_TO_DM_MARGIN_RIGHT_BYTE$b" $mig]
        set sl [get_property -quiet "WRITE_DQS_TO_DM_MARGIN_LEFT_BYTE$b" $mig]
        set sr [get_property -quiet "WRITE_DQS_TO_DM_MARGIN_RIGHT_BYTE$b" $mig]
        puts "  BYTE$b DM_MARGIN: simple=(L=$sl,R=$sr) complex=(L=$dl,R=$dr)"
    }
    check_sysmon $dev $max_safe_temp_c "POST_4G_TEST_C2_32B_2400"
} else {
    puts "=== C2 32-BIT @ 2400 MT/s DID NOT CALIBRATE - DUMPING DIAGNOSTICS ==="
    foreach p [lsort [list_property $mig]] {
        if {[string match "*WRLVL*" $p] || [string match "*DQS_GATE*" $p] || [string match "*CAL_ERROR*" $p] || [string match "*BUS_DATA*" $p] || [string match "*WARNING_NOTICE*" $p]} {
            set v [get_property -quiet $p $mig]
            if {$v ne "" && $v ne "000" && $v ne "00"} {
                puts [format "  %-58s = %s" $p $v]
            }
        }
    }
}
close_hw_target
disconnect_hw_server
close_hw_manager
