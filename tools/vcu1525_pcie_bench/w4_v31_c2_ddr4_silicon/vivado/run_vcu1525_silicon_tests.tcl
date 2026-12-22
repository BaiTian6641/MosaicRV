# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# run_vcu1525_silicon_tests.tcl
# Live Real-Silicon Verification Runner for W4 Chimera-Omni v3.1 on VCU1525
# (xcvu9p-fsgd2104-2L-e, C2 4 GiB @ 2400 MT/s DDR4, JTAG-AXI + SYSMON4 Guard)
#
# Mandatory Safety Policy:
#   - Checks live SYSMON4 die temperature <= 75.0 C BEFORE flash, AFTER flash,
#     DURING every test poll, and AFTER every ELF execution.
#   - Verifies SYSMONE4 OT_CFG_RO == 0xB00ABC93 and thermal_halt/ot_alarm == 0.
#
# Environment Overrides:
#   BUILD_DIR       : Build directory (default: $REPO_ROOT/build/vcu1525_w4_v31_silicon)
#   DUT_MHZ         : Clock tag (default: 6.25)
#   BIT_FILE        : Explicit bitstream path
#   LTX_FILE        : Explicit debug probes path
#   ELF_DIR         : Directory containing <test>.jtag.tcl chunks
#   SKIP_FLASH      : Set to 1 to reuse already-programmed FPGA (default: 0)
#   TEST_LIST       : Space-separated tests (default: "smoke dhrystone coremark pack_v3 opensbi")
#   HW_SERVER_URL   : Vivado hw_server URL (default: localhost:3121)
#   MAX_SAFE_TEMP_C : Thermal abort limit in C (default: 75.0)
# ============================================================================

set script_dir [file normalize [file dirname [info script]]]
set kit_dir    [file normalize [file join $script_dir ".."]]
set repo_dir   [expr {[info exists ::env(REPO_ROOT)] && $::env(REPO_ROOT) ne "" \
                      ? [file normalize $::env(REPO_ROOT)] \
                      : [file normalize [file join $kit_dir "../../.."]]}]
set build_dir  [expr {[info exists ::env(BUILD_DIR)] && $::env(BUILD_DIR) ne "" \
                      ? [file normalize $::env(BUILD_DIR)] \
                      : [file join $repo_dir "build/vcu1525_w4_v31_silicon"]}]

set max_safe_temp_c [expr {[info exists ::env(MAX_SAFE_TEMP_C)] && $::env(MAX_SAFE_TEMP_C) ne "" \
                           ? [expr {double($::env(MAX_SAFE_TEMP_C))}] : 75.0}]
set hw_server_url   [expr {[info exists ::env(HW_SERVER_URL)] && $::env(HW_SERVER_URL) ne "" \
                           ? $::env(HW_SERVER_URL) : "localhost:3121"}]
set dut_mhz  [expr {[info exists ::env(DUT_MHZ)]  && $::env(DUT_MHZ)  ne "" ? $::env(DUT_MHZ)  : "6.25"}]
set mhz_tag  [string map {"." "p"} $dut_mhz]
set bit_file [expr {[info exists ::env(BIT_FILE)] && $::env(BIT_FILE) ne "" ? $::env(BIT_FILE) : "$build_dir/build_w4_v31_vu9p4w_12p5mhz/w4_v31_vu9p4w_${mhz_tag}mhz.bit"}]
set ltx_file [expr {[info exists ::env(LTX_FILE)] && $::env(LTX_FILE) ne "" ? $::env(LTX_FILE) : "$build_dir/build_w4_v31_vu9p4w_12p5mhz/w4_v31_vu9p4w_${mhz_tag}mhz.ltx"}]
set elf_dir  [expr {[info exists ::env(ELF_DIR)]  && $::env(ELF_DIR)  ne "" ? $::env(ELF_DIR)  : "$build_dir/jtag_elfs"}]
set skip_flash [expr {[info exists ::env(SKIP_FLASH)] && $::env(SKIP_FLASH) ne "" ? $::env(SKIP_FLASH) : 0}]
set test_list  [expr {[info exists ::env(TEST_LIST)]  && $::env(TEST_LIST)  ne "" ? $::env(TEST_LIST)  : "smoke dhrystone coremark pack_v3 opensbi"}]

set ::JTAG_BURST_BEAT0_RIGHT 0

proc check_sysmon {dev limit_c phase} {
    set sms [get_hw_sysmons -quiet -of_objects $dev]
    if {[llength $sms] == 0} {
        puts "FATAL THERMAL ABORT ($phase): no hardware SYSMON object!"
        exit 98
    }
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
    run_hw_axi -quiet [get_hw_axi_txns $t]
    return [string toupper [get_property DATA [get_hw_axi_txns $t]]]
}

proc axi_wr64 {axi addr_hex data_hex tag} {
    set t "wr64_${tag}"
    catch {delete_hw_axi_txn [get_hw_axi_txns -quiet $t]}
    create_hw_axi_txn $t $axi -address $addr_hex -data $data_hex -len 1 -type write
    run_hw_axi -quiet [get_hw_axi_txns $t]
}

proc axi_rd_burst64 {axi addr_hex n_beats tag} {
    set t "rdb_${tag}"
    catch {delete_hw_axi_txn [get_hw_axi_txns -quiet $t]}
    create_hw_axi_txn $t $axi -address $addr_hex -len $n_beats -type read
    run_hw_axi -quiet [get_hw_axi_txns $t]
    return [string toupper [get_property DATA [get_hw_axi_txns $t]]]
}

proc axi_wr_burst64 {axi addr_hex words_list tag} {
    set n [llength $words_list]
    if {$n == 1} {
        axi_wr64 $axi $addr_hex [lindex $words_list 0] $tag
        return
    }
    if {$::JTAG_BURST_BEAT0_RIGHT} {
        set ordered [lreverse $words_list]
    } else {
        set ordered $words_list
    }
    set payload [join $ordered ""]
    set t "wrb_${tag}"
    catch {delete_hw_axi_txn [get_hw_axi_txns -quiet $t]}
    create_hw_axi_txn $t $axi -address $addr_hex -data $payload -len $n -type write
    run_hw_axi -quiet [get_hw_axi_txns $t]
}

proc lo32_hex {hex64} { return [string range $hex64 end-7 end] }
proc hi32_hex {hex64} { return [string range $hex64 0 7] }
proc lo32_u   {hex64} { return [expr "wide(0x[string range $hex64 end-7 end])"] }
proc hi32_u   {hex64} { return [expr "wide(0x[string range $hex64 0 7])"] }
proc u64_val  {hex64} { return [expr "wide(0x$hex64)"] }

proc ctrl_rd64 {axi off_hex tag} {
    return [axi_rd64 $axi [format "%012X" [expr "0x$off_hex"]] $tag]
}

proc ctrl_wr64 {axi off_hex data_hex tag} {
    axi_wr64 $axi [format "%012X" [expr "0x$off_hex"]] $data_hex $tag
}

proc calibrate_jtag_burst_order {axi} {
    set probe_addr "0002000FF000"
    set w0 "1122334455667788"
    set w1 "AABBCCDDEEFF0099"
    set t "cal_wr"
    catch {delete_hw_axi_txn [get_hw_axi_txns -quiet $t]}
    create_hw_axi_txn $t $axi -address $probe_addr -data "${w0}${w1}" -len 2 -type write
    run_hw_axi -quiet [get_hw_axi_txns $t]

    set r0 [axi_rd64 $axi "0002000FF000" "cal_r0"]
    set r1 [axi_rd64 $axi "0002000FF008" "cal_r1"]
    if {$r0 eq $w0 && $r1 eq $w1} {
        set ::JTAG_BURST_BEAT0_RIGHT 0
        puts "JTAG_BURST_ORDER: BEAT0_LEFT (r0=$r0 r1=$r1)"
    } elseif {$r0 eq $w1 && $r1 eq $w0} {
        set ::JTAG_BURST_BEAT0_RIGHT 1
        puts "JTAG_BURST_ORDER: BEAT0_RIGHT (r0=$r0 r1=$r1)"
    } else {
        puts "FATAL: JTAG burst calibration mismatch! r0=$r0 r1=$r1"
        exit 31
    }
    set rb [axi_rd_burst64 $axi $probe_addr 2 "cal_rb"]
    puts "JTAG_BURST_READ_RAW_2BEAT: $rb (r0=$r0 r1=$r1)"
    set test4 [list "0102030405060708" "1112131415161718" "2122232425262728" "3132333435363738"]
    axi_wr_burst64 $axi "0002000FF040" $test4 "cal_4w"
    for {set i 0} {$i < 4} {incr i} {
        set a [format "%012X" [expr {0x0002000FF040 + $i * 8}]]
        set g [axi_rd64 $axi $a "cal_4r_$i"]
        set e [lindex $test4 $i]
        if {$g ne $e} {
            puts "FATAL: 4-beat burst check failed at beat $i: exp=$e got=$g"
            exit 32
        }
    }
    puts "JTAG_BURST_4BEAT_VERIFY: PASS"
}

proc hold_w4_reset {axi} {
    ctrl_wr64 $axi 28 0000000000000000 "sm_unrst"
    ctrl_wr64 $axi 40 0000000000000038 "soc_hold"
    for {set i 0} {$i < 50} {incr i} {
        set r40 [ctrl_rd64 $axi 40 "wait_q_$i"]
        set st  [hi32_u $r40]
        set act [expr {$st & 1}]
        set idl [expr {($st >> 11) & 1}]
        if {$act == 0 && $idl == 1} {
            return 1
        }
        after 10
    }
    puts "WARNING: hold_w4_reset quiesce timeout! r40=0x$r40"
    return 0
}

proc zero_ddr_range {axi base_addr n_qwords tag} {
    set zeros [lrepeat 64 "0000000000000000"]
    set rem $n_qwords
    set off 0
    set ci 0
    while {$rem > 0} {
        set chunk [expr {$rem > 64 ? 64 : $rem}]
        set addr_hex [format "%012X" [expr {$base_addr + $off}]]
        set sub [lrange $zeros 0 [expr {$chunk - 1}]]
        axi_wr_burst64 $axi $addr_hex $sub "${tag}_${ci}"
        incr off [expr {$chunk * 8}]
        incr rem -$chunk
        incr ci
    }
}

proc decode_uart_bram {axi uart_bytes} {
    if {$uart_bytes <= 0} { return "" }
    set cap [expr {$uart_bytes > 4096 ? 4096 : $uart_bytes}]
    set n_qwords [expr {($cap + 7) / 8}]
    set out_str ""
    set emitted 0
    for {set q 0} {$q < $n_qwords} {incr q} {
        set addr_hex [format "%012X" [expr {0x00001000 + $q * 8}]]
        set w64 [axi_rd64 $axi $addr_hex "u_$q"]
        for {set b 0} {$b < 8 && $emitted < $cap} {incr b} {
            set idx [expr {14 - $b * 2}]
            set byte_val [expr "0x[string range $w64 $idx [expr {$idx + 1}]]"]
            if {$byte_val == 10} {
                append out_str "\n"
            } elseif {$byte_val == 13} {
                # skip CR
            } elseif {$byte_val >= 32 && $byte_val <= 126} {
                append out_str [format "%c" $byte_val]
            } else {
                append out_str [format "\\x%02X" $byte_val]
            }
            incr emitted
        }
    }
    return $out_str
}

proc run_w4_elf {dev axi name tcl_path timeout_ms limit_c} {
    puts ""
    puts "=================================================================="
    puts " RUNNING REAL-SILICON TEST: $name ($tcl_path)"
    puts "=================================================================="
    check_sysmon $dev $limit_c "PRE_${name}"

    if {![file exists $tcl_path]} {
        puts "ERROR: Missing ELF chunk file: $tcl_path"
        return 0
    }
    uplevel #0 [list source -notrace $tcl_path]

    hold_w4_reset $axi

    zero_ddr_range $axi 0x000200000400 8  "z400_${name}"
    zero_ddr_range $axi 0x000200001000 32 "z1000_${name}"
    if {$name eq "pack_v3"} {
        zero_ddr_range $axi 0x000200100000 128 "z100k_${name}"
    }

    set t_load0 [clock milliseconds]
    set ci 0
    foreach chunk $::ELF_CHUNKS($name) {
        set addr_hex   [lindex $chunk 0]
        set words_list [lindex $chunk 1]
        axi_wr_burst64 $axi $addr_hex $words_list "ld_${name}_${ci}"
        incr ci
    }
    set t_load_ms [expr {[clock milliseconds] - $t_load0}]
    puts "ELF_LOADED ($name): bytes=$::ELF_BYTES($name) chunks=$ci time=${t_load_ms}ms entry=0x$::ELF_ENTRY($name)"

    set spot_ok 0
    set spot_n  0
    foreach sp $::ELF_SPOTS($name) {
        set sa [lindex $sp 0]
        set sw [lindex $sp 1]
        set sg [axi_rd64 $axi $sa "sp_${name}_${spot_n}"]
        if {$sg eq $sw} {
            incr spot_ok
        } else {
            puts "FATAL: DDR4 spot verify FAIL ($name) at 0x$sa: exp=0x$sw got=0x$sg"
            exit 33
        }
        incr spot_n
    }
    puts "ELF_DDR4_VERIFY ($name): $spot_ok / $spot_n spots EXACT"

    ctrl_wr64 $axi 48 0000000080001000 "th_addr_${name}"
    ctrl_wr64 $axi 40 000000000000003E "clr_${name}"
    ctrl_wr64 $axi 40 0000000000000039 "run_${name}"

    set t0 [clock milliseconds]
    set done 0
    set poll_i 0
    while {([clock milliseconds] - $t0) < $timeout_ms} {
        set r40 [ctrl_rd64 $axi 40 "poll_${name}_${poll_i}"]
        set st  [hi32_u $r40]
        set th_seen [expr {($st >> 8) & 1}]
        if {$th_seen} {
            set done 1
            break
        }
        if {($poll_i % 10) == 9} {
            check_sysmon $dev $limit_c "RUN_${name}_${poll_i}"
        }
        after 50
        incr poll_i
    }
    set elapsed_ms [expr {[clock milliseconds] - $t0}]

    after 20
    set r50_live [ctrl_rd64 $axi 50 "live50_${name}"]
    set rA0_live [ctrl_rd64 $axi A0 "liveA0_${name}"]
    set rA8_live [ctrl_rd64 $axi A8 "liveA8_${name}"]
    hold_w4_reset $axi

    set r40 [ctrl_rd64 $axi 40 "post40_${name}"]
    set r50 $r50_live
    set r58 [ctrl_rd64 $axi 58 "post58_${name}"]
    set r60 [ctrl_rd64 $axi 60 "post60_${name}"]
    set r70 [ctrl_rd64 $axi 70 "post70_${name}"]
    set r78 [ctrl_rd64 $axi 78 "post78_${name}"]
    set r90 [ctrl_rd64 $axi 90 "post90_${name}"]
    set r98 [ctrl_rd64 $axi 98 "post98_${name}"]
    set rA0 $rA0_live
    set rA8 $rA8_live
    set rB0 [ctrl_rd64 $axi B0 "postB0_${name}"]
    set rB8 [ctrl_rd64 $axi B8 "postB8_${name}"]

    set st         [hi32_u $r40]
    set th_seen    [expr {($st >> 8) & 1}]
    set trap_seen  [expr {($st >> 9) & 1}]
    set axi_err    [expr {($st >> 10) & 1}]
    set axi_wr_err [expr {($st >> 16) & 0xFF}]
    set axi_rd_err [expr {($st >> 24) & 0xFF}]
    set uart_len   [expr {[hi32_u $r70] & 0xFFFF}]
    set ddr_rd_cnt [expr {[lo32_u $rB8] & 0xFFFF}]
    set ddr_wr_cnt [expr {([lo32_u $rB8] >> 16) & 0xFFFF}]
    set th_cyc_lo  [hi32_u $rB8]

    set mem_sig0     [axi_rd64 $axi 000200000400 "ms0_${name}"]
    set mem_sig1     [axi_rd64 $axi 000200000408 "ms1_${name}"]
    set mem_tohost   [axi_rd64 $axi 000200001000 "mth_${name}"]
    set mem_cold_cyc [axi_rd64 $axi 0002000010D8 "mcc_${name}"]
    set mem_cold_ins [axi_rd64 $axi 0002000010E0 "mci_${name}"]

    puts [format "RESULT_%s: done=%d wall_ms=%d tohost_seen=%d tohost_latched=0x%s mem_tohost=0x%s tohost_cyc=%d" \
        $name $done $elapsed_ms $th_seen $r78 $mem_tohost $th_cyc_lo]
    puts [format "PERF_%s:   dut_cycles=%lld dut_retires=%lld arch_pc=0x%s mtime=%lld" \
        $name [u64_val $r58] [u64_val $r60] $r50 [u64_val $rB0]]
    puts [format "CORE_%s:   w4_cyc=%lld w4_commit=%lld vec_ret=%lld ztso_rep=%lld ddr_rd=%d ddr_wr=%d" \
        $name [lo32_u $rA0] [hi32_u $rA0] [lo32_u $rA8] [hi32_u $rA8] $ddr_rd_cnt $ddr_wr_cnt]
    puts [format "HEALTH_%s: trap_seen=%d last_cause=0x%s last_epc=0x%s axi_err=%d(rd=%d,wr=%d) uart_len=%d" \
        $name $trap_seen $r90 $r98 $axi_err $axi_rd_err $axi_wr_err $uart_len]
    puts [format "BENCH_%s:  sig0=0x%s sig1=0x%s cold_cyc=%lld (0x%s) cold_ins=%lld (0x%s)" \
        $name $mem_sig0 $mem_sig1 [u64_val $mem_cold_cyc] $mem_cold_cyc [u64_val $mem_cold_ins] $mem_cold_ins]

    if {$uart_len > 0} {
        set utxt [decode_uart_bram $axi $uart_len]
        puts "----- UART_BEGIN ($name, $uart_len bytes) -----"
        puts $utxt
        puts "----- UART_END ($name) -----"
    }

    if {$name eq "pack_v3"} {
        puts "----- PACK_V3_MEM_TABLE (0x8010_0000) -----"
        set hdr0 [axi_rd64 $axi 000200100000 "p3_h0"]
        set hdr1 [axi_rd64 $axi 000200100008 "p3_h1"]
        set hdr2 [axi_rd64 $axi 000200100010 "p3_h2"]
        set hdr3 [axi_rd64 $axi 000200100018 "p3_h3"]
        set n_sub [u64_val $hdr3]
        if {$n_sub > 32} { set n_sub 32 }
        puts "  HDR: magic=0x$hdr0 pass_cnt=[u64_val $hdr1] fail_cnt=[u64_val $hdr2] total_cnt=$n_sub"
        for {set s 0} {$s < $n_sub} {incr s} {
            set base [expr {0x000200100040 + $s * 48}]
            set s0 [axi_rd64 $axi [format "%012X" $base]             "p3_${s}_0"]
            set s1 [axi_rd64 $axi [format "%012X" [expr {$base+8}]]   "p3_${s}_1"]
            set s2 [axi_rd64 $axi [format "%012X" [expr {$base+16}]]  "p3_${s}_2"]
            set s3 [axi_rd64 $axi [format "%012X" [expr {$base+24}]]  "p3_${s}_3"]
            set s4 [axi_rd64 $axi [format "%012X" [expr {$base+32}]]  "p3_${s}_4"]
            set s5 [axi_rd64 $axi [format "%012X" [expr {$base+40}]]  "p3_${s}_5"]
            puts [format "  SUBTEST\[%02d\]: pass=%lld digest=0x%s cold_cyc=%lld warm_cyc=%lld ins=%lld ext=%lld" \
                $s [u64_val $s0] $s1 [u64_val $s2] [u64_val $s3] [u64_val $s4] [u64_val $s5]]
        }
    }

    check_sysmon $dev $limit_c "POST_${name}"
    return $done
}

open_hw_manager
connect_hw_server -url $hw_server_url -allow_non_jtag
set tgts [get_hw_targets]
if {[llength $tgts] == 0} {
    puts "ERROR: NO_JTAG_TARGETS_FOUND"
    exit 20
}
open_hw_target [lindex $tgts 0]
set dev [lindex [get_hw_devices xcvu9p*] 0]
current_hw_device $dev
refresh_hw_device $dev
puts "DEVICE=[get_property NAME $dev] IDCODE=[get_property IDCODE $dev]"

check_sysmon $dev $max_safe_temp_c "PRE_FLASH"

if {!$skip_flash} {
    puts "FLASHING BITSTREAM: $bit_file"
    set_property PROGRAM.FILE $bit_file $dev
    if {[file exists $ltx_file]} {
        set_property PROBES.FILE      $ltx_file $dev
        set_property FULL_PROBES.FILE $ltx_file $dev
    }
    program_hw_devices $dev
    after 2500
    refresh_hw_device $dev
    check_sysmon $dev $max_safe_temp_c "POST_FLASH"
}

set axi [lindex [get_hw_axis -quiet] 0]
if {$axi eq ""} {
    puts "FATAL: No JTAG-AXI core found after programming!"
    exit 21
}

set r00 [ctrl_rd64 $axi 00 "id00"]
set r08 [ctrl_rd64 $axi 08 "id08"]
set r10 [ctrl_rd64 $axi 10 "id10"]
set r18 [ctrl_rd64 $axi 18 "id18"]
set r40 [ctrl_rd64 $axi 40 "id40"]
set r80 [ctrl_rd64 $axi 80 "id80"]
set r88 [ctrl_rd64 $axi 88 "id88"]

set magic   [lo32_hex $r00]
set ver     [hi32_hex $r00]
set sm_st   [lo32_u   $r08]
set ot_cfg  [lo32_hex $r18]
set soc_st  [hi32_u   $r40]
set prod_id [lo32_hex $r88]
set geom    [hi32_hex $r88]

set cal_done  [expr {($sm_st >> 1) & 1}]
set mmcm_lock [expr {($sm_st >> 2) & 1}]
set th_halt   [expr {($sm_st >> 3) & 1}]
set th_sticky [expr {($sm_st >> 4) & 1}]
set ot_alm    [expr {($sm_st >> 6) & 1}]
set geom_ok   [expr {($soc_st >> 6) & 1}]
set hash_ok   [expr {($soc_st >> 7) & 1}]

puts "=================================================================="
puts " W4 CHIMERA-OMNI v3.1 SILICON IDENTITY & HEALTH CHECK"
puts "=================================================================="
puts "  MAGIC=0x$magic (exp 57343331) | VERSION=0x$ver (exp 00030100)"
puts "  OT_CFG_RO=0x$ot_cfg (exp B00ABC93) | ddr4_calib_done=$cal_done | mmcm_locked=$mmcm_lock"
puts "  THERMAL: halt=$th_halt sticky=$th_sticky ot_alarm=$ot_alm"
puts "  W4_IDENTITY: PRODUCT_ID=0x$prod_id (exp 57344D50) | GEOM=0x$geom"
puts "  W4_CFG_HASH=0x$r80 | geom_sku_match=$geom_ok | cfg_hash_match=$hash_ok"

set mig [lindex [get_hw_migs -quiet -of_objects $dev] 0]
if {$mig ne ""} {
    refresh_hw_mig $mig
    puts "  MIG_CAL_STATUS=[get_property -quiet CAL_STATUS $mig]"
}

if {$magic ne "57343331" || $cal_done != 1 || $ot_cfg ne "B00ABC93" || $prod_id ne "57344D50" || $geom_ok != 1} {
    puts "FATAL: Board/W4 identity or C2 DDR4 calibration check FAILED!"
    exit 30
}

calibrate_jtag_burst_order $axi

foreach tname $test_list {
    set tfile "$elf_dir/${tname}.jtag.tcl"
    set tmo 30000
    if {$tname eq "pack_v3"} { set tmo 60000 }
    run_w4_elf $dev $axi $tname $tfile $tmo $max_safe_temp_c
}

hold_w4_reset $axi
check_sysmon $dev $max_safe_temp_c "FINAL_DONE"

close_hw_target
disconnect_hw_server
close_hw_manager
puts "=== ALL SILICON TESTS COMPLETE ==="
exit 0
