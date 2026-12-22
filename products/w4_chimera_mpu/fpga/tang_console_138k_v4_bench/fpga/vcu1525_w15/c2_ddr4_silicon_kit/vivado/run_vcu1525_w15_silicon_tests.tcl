# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# run_vcu1525_w15_silicon_tests.tcl
# Live Real-Silicon Verification Runner for MosaicRV Lake Wingra W1.5 v5.8
# on Xilinx VCU1525 (xcvu9p-fsgd2104-2L-e, C2 4 GiB @ 2400 MT/s DDR4,
# JTAG-AXI + Mandatory 3-Layer SYSMONE4 Thermal Protection Guard).
#
# Mandatory Thermal Safety Policy:
#   - Checks live SYSMON4 die temperature <= 75.0 C BEFORE flash, AFTER flash,
#     BEFORE each ELF, DURING polling, AFTER each ELF, and FINAL_DONE.
#   - Verifies SYSMONE4 OT_CFG_RO == 0xB00ABC93 and thermal_halt/ot_alarm == 0.
#   - Immediately parks CPU in reset and aborts if die temp ever exceeds 75.0 C!
#
# Environment Overrides:
#   REPO_ROOT       : MosaicRV repository root (default: auto from script path)
#   BUILD_DIR       : Build output root (default: $REPO_ROOT/build/vcu1525_w15_v58_silicon)
#   DUT_MHZ         : Clock tag (default: 25)
#   BIT_FILE        : Explicit bitstream path
#   LTX_FILE        : Explicit debug probes path
#   ELF_DIR         : Directory containing <test>.jtag.tcl chunks
#   SKIP_FLASH      : Set to 1 to reuse already-programmed FPGA (default: 0)
#   TEST_LIST       : Space-separated tests (default: "smoke_vpu_zbc chimera_5isa_hook hyperpio_closedloop linux_rt_silicon")
#   HW_SERVER_URL   : Vivado hw_server URL (default: localhost:3121)
#   MAX_SAFE_TEMP_C : Thermal abort limit in C (default: 75.0)
# ============================================================================

set script_dir [file normalize [file dirname [info script]]]
set kit_dir    [file normalize [file join $script_dir ".."]]
set repo_dir   [expr {[info exists ::env(REPO_ROOT)] && $::env(REPO_ROOT) ne "" \
                      ? [file normalize $::env(REPO_ROOT)] \
                      : [file normalize [file join $kit_dir "../../../../../../.."]]}]
set build_dir  [expr {[info exists ::env(BUILD_DIR)] && $::env(BUILD_DIR) ne "" \
                      ? [file normalize $::env(BUILD_DIR)] \
                      : [file join $repo_dir "build/vcu1525_w15_v58_silicon"]}]

set max_safe_temp_c [expr {[info exists ::env(MAX_SAFE_TEMP_C)] && $::env(MAX_SAFE_TEMP_C) ne "" \
                           ? [expr {double($::env(MAX_SAFE_TEMP_C))}] : 75.0}]
set hw_server_url   [expr {[info exists ::env(HW_SERVER_URL)] && $::env(HW_SERVER_URL) ne "" \
                           ? $::env(HW_SERVER_URL) : "localhost:3121"}]
set dut_mhz    [expr {[info exists ::env(DUT_MHZ)]    && $::env(DUT_MHZ)    ne "" ? $::env(DUT_MHZ)    : "25"}]
set mhz_tag    [string map {"." "p"} $dut_mhz]
set bit_file   [expr {[info exists ::env(BIT_FILE)]   && $::env(BIT_FILE)   ne "" ? $::env(BIT_FILE)   : "$build_dir/build_w15_v58_c2_${mhz_tag}mhz/w15_v58_c2_${mhz_tag}mhz.bit"}]
set ltx_file   [expr {[info exists ::env(LTX_FILE)]   && $::env(LTX_FILE)   ne "" ? $::env(LTX_FILE)   : "$build_dir/build_w15_v58_c2_${mhz_tag}mhz/w15_v58_c2_${mhz_tag}mhz.ltx"}]
set elf_dir    [expr {[info exists ::env(ELF_DIR)]    && $::env(ELF_DIR)    ne "" ? $::env(ELF_DIR)    : "$build_dir/jtag_elfs"}]
set skip_flash [expr {[info exists ::env(SKIP_FLASH)] && $::env(SKIP_FLASH) ne "" ? $::env(SKIP_FLASH) : 0}]
set test_list  [expr {[info exists ::env(TEST_LIST)]  && $::env(TEST_LIST)  ne "" ? $::env(TEST_LIST)  : "smoke_vpu_zbc chimera_5isa_hook hyperpio_closedloop linux_rt_silicon"}]

set ::JTAG_BURST_BEAT0_RIGHT 0
set ::ACTIVE_AXI ""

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
        puts [format "FATAL THERMAL ABORT (%s): TEMP=%.2f C > %.2f C! Parking DUT in reset!" $phase $temp_c $limit_c]
        if {$::ACTIVE_AXI ne ""} {
            catch { ctrl_wr64 $::ACTIVE_AXI 40 0000000000000000 "therm_abort_soc" }
            catch { ctrl_wr64 $::ACTIVE_AXI 28 0000000000000003 "therm_abort_sm" }
        }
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
    set probe_addr "000200FFF000"
    set w0 "1122334455667788"
    set w1 "AABBCCDDEEFF0099"
    set t "cal_wr"
    catch {delete_hw_axi_txn [get_hw_axi_txns -quiet $t]}
    create_hw_axi_txn $t $axi -address $probe_addr -data "${w0}${w1}" -len 2 -type write
    run_hw_axi -quiet [get_hw_axi_txns $t]

    set r0 [axi_rd64 $axi "000200FFF000" "cal_r0"]
    set r1 [axi_rd64 $axi "000200FFF008" "cal_r1"]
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
    axi_wr_burst64 $axi "000200FFF040" $test4 "cal_4w"
    for {set i 0} {$i < 4} {incr i} {
        set a [format "%012X" [expr {0x000200FFF040 + $i * 8}]]
        set g [axi_rd64 $axi $a "cal_4r_$i"]
        set e [lindex $test4 $i]
        if {$g ne $e} {
            puts "FATAL: 4-beat burst check failed at beat $i: exp=$e got=$g"
            exit 32
        }
    }
    puts "JTAG_BURST_4BEAT_VERIFY: PASS"
}

proc hold_w15_reset {axi} {
    # Ensure SYSMON guard SW reset is cleared so clk_dut runs for clean sync quiesce
    ctrl_wr64 $axi 28 0000000000000000 "sm_unrst"
    # SOC REG_CTRL (0x40): dut_run=0
    ctrl_wr64 $axi 40 0000000000000000 "soc_hold"
    for {set i 0} {$i < 50} {incr i} {
        set r40 [ctrl_rd64 $axi 40 "wait_q_$i"]
        set st  [hi32_u $r40]
        set run [expr {$st & 1}]
        set idl [expr {($st >> 2) & 1}]
        if {$run == 0 && $idl == 1} {
            return 1
        }
        after 10
    }
    puts "WARNING: hold_w15_reset quiesce timeout! r40=0x$r40"
    return 0
}

proc park_w15_final {axi} {
    hold_w15_reset $axi
    # Assert SYSMON guard sw_dut_rst_q=1 (park DUT safely in reset when finished)
    ctrl_wr64 $axi 28 0000000000000001 "sm_park"
}

proc decode_uart_bram {axi uart_bytes} {
    if {$uart_bytes <= 0} { return "" }
    set cap [expr {$uart_bytes > 8192 ? 8192 : $uart_bytes}]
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

proc run_w15_elf {dev axi name tcl_path timeout_ms limit_c} {
    puts ""
    puts "=================================================================="
    puts " RUNNING REAL-SILICON W1.5 v5.8 TEST: $name ($tcl_path)"
    puts "=================================================================="
    check_sysmon $dev $limit_c "PRE_${name}"

    if {![file exists $tcl_path]} {
        puts "FATAL: Missing ELF chunk file: $tcl_path"
        exit 35
    }
    uplevel #0 [list source -notrace $tcl_path]

    # 1. Hold Lake Wingra core cleanly in reset & confirm AXI/L2 fabric idle
    hold_w15_reset $axi

    # 2. Load ELF chunks into real C2 DDR4 (0x0002_0000_0000 == W1.5 PA 0x4000_0000)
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

    # 3. Spot-verify loaded DDR4 words before releasing reset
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
            park_w15_final $axi
            exit 33
        }
        incr spot_n
    }
    puts "ELF_DDR4_VERIFY ($name): $spot_ok / $spot_n spots EXACT"

    # 4. Clear UART Capture BRAM + perf counters while in reset, then release dut_run=1
    ctrl_wr64 $axi 40 0000000000000006 "clr_${name}"
    after 5
    ctrl_wr64 $axi 40 0000000000000001 "run_${name}"

    # 5. Poll for tohost_seen with live SYSMON thermal guard
    set t0 [clock milliseconds]
    set done 0
    set poll_i 0
    while {([clock milliseconds] - $t0) < $timeout_ms} {
        set r40 [ctrl_rd64 $axi 40 "poll_${name}_${poll_i}"]
        set st  [hi32_u $r40]
        set th_seen [expr {($st >> 1) & 1}]
        set th_trip [expr {($st >> 6) & 1}]
        if {$th_trip} {
            puts "FATAL: Hardware SYSMONE4 thermal trip latched during $name!"
            park_w15_final $axi
            exit 99
        }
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

    # Brief settle for final UART byte & park core cleanly in reset
    after 25
    hold_w15_reset $axi

    # 6. Read all Control BAR telemetry registers verbatim (preserved across reset!)
    set r40 [ctrl_rd64 $axi 40 "post40_${name}"]
    set r48 [ctrl_rd64 $axi 48 "post48_${name}"]
    set r50 [ctrl_rd64 $axi 50 "post50_${name}"]
    set r58 [ctrl_rd64 $axi 58 "post58_${name}"]
    set r60 [ctrl_rd64 $axi 60 "post60_${name}"]
    set r68 [ctrl_rd64 $axi 68 "post68_${name}"]
    set r70 [ctrl_rd64 $axi 70 "post70_${name}"]
    set r78 [ctrl_rd64 $axi 78 "post78_${name}"]
    set r80 [ctrl_rd64 $axi 80 "post80_${name}"]
    set r90 [ctrl_rd64 $axi 90 "post90_${name}"]
    set r98 [ctrl_rd64 $axi 98 "post98_${name}"]
    set rA0 [ctrl_rd64 $axi A0 "postA0_${name}"]
    set rA8 [ctrl_rd64 $axi A8 "postA8_${name}"]
    set rB0 [ctrl_rd64 $axi B0 "postB0_${name}"]
    set rB8 [ctrl_rd64 $axi B8 "postB8_${name}"]

    set st         [hi32_u $r40]
    set th_seen    [expr {($st >> 1) & 1}]
    set cal_ok     [expr {($st >> 4) & 1}]
    set hub_tmo    [expr {($st >> 5) & 1}]
    set th_trip    [expr {($st >> 6) & 1}]
    set pmod_led   [expr {($st >> 8) & 0xFF}]
    set uart_len   [expr {($st >> 16) & 0x3FFF}]

    set th_cyc     [u64_val $r50]
    set th_ins     [u64_val $r58]
    set ipc        [expr {$th_cyc > 0 ? (double($th_ins) / double($th_cyc)) : 0.0}]
    set ddr_rd     [lo32_u $r78]
    set ddr_wr     [hi32_u $r78]
    set axi_rerr   [lo32_u $r80]
    set axi_werr   [hi32_u $r80]
    set l2_hits    [lo32_u $r90]
    set l2_miss    [hi32_u $r90]
    set l1d_hits   [lo32_u $r98]
    set ic_hits    [hi32_u $r98]
    set mmu_hits   [lo32_u $rA0]
    set mmu_walks  [hi32_u $rA0]
    set dma_snoops [lo32_u $rA8]
    set eth_fcs    [hi32_hex $rA8]
    set i2c_rx32   [lo32_hex $rB0]
    set uart_echo  [hi32_hex $rB0]

    puts [format "RESULT_%s: done=%d wall_ms=%d tohost_seen=%d tohost=0x%s tohost_cyc=%lld tohost_ins=%lld ipc=%.3f" \
        $name $done $elapsed_ms $th_seen $r48 $th_cyc $th_ins $ipc]
    puts [format "PERF_%s:   live_mcycle=%lld live_minstret=%lld live_pc=0x%s tohost_pc=0x%s" \
        $name [u64_val $r68] [u64_val $r70] $r60 $rB8]
    puts [format "MEM_%s:    ddr_rd=%lld ddr_wr=%lld axi_err=%lld/%lld l2=%lld/%lld l1d=%lld ic=%lld mmu=%lld/%lld dma_snoops=%lld" \
        $name $ddr_rd $ddr_wr $axi_rerr $axi_werr $l2_hits $l2_miss $l1d_hits $ic_hits $mmu_hits $mmu_walks $dma_snoops]
    puts [format "HPIO_%s:   eth_fcs=0x%s i2c_rx32=0x%s uart_echo=0x%s pmod_led=0x%02X cal=%d hub_tmo=%d therm_trip=%d uart_len=%d" \
        $name $eth_fcs $i2c_rx32 $uart_echo $pmod_led $cal_ok $hub_tmo $th_trip $uart_len]

    if {$uart_len > 0} {
        set utxt [decode_uart_bram $axi $uart_len]
        puts "----- UART_BEGIN ($name, $uart_len bytes) -----"
        puts $utxt
        puts "----- UART_END ($name) -----"
    }

    check_sysmon $dev $limit_c "POST_${name}"

    # Strict full-64-bit tohost PASS check: lower 48 bits MUST equal 000000000001 (rejects DEAD!)
    set pass_lo48 [string range $r48 4 15]
    if {!$done || !$th_seen || $pass_lo48 ne "000000000001" || $axi_rerr != 0 || $axi_werr != 0} {
        puts "TEST_STATUS_${name}: FAIL (done=$done th_seen=$th_seen tohost=0x$r48 axi_err=$axi_rerr/$axi_werr)"
        return 0
    }
    puts "TEST_STATUS_${name}: PASS"
    return 1
}

# ============================================================================
# Main Hardware Session
# ============================================================================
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
set ::ACTIVE_AXI $axi

# Read Board Control & Identity BAR
set r00 [ctrl_rd64 $axi 00 "id00"]
set r08 [ctrl_rd64 $axi 08 "id08"]
set r10 [ctrl_rd64 $axi 10 "id10"]
set r18 [ctrl_rd64 $axi 18 "id18"]
set r88 [ctrl_rd64 $axi 88 "id88"]

set magic   [lo32_hex $r00]
set ver     [hi32_hex $r00]
set sm_st   [lo32_u   $r08]
set ot_cfg  [lo32_hex $r18]
set prod_id [lo32_hex $r88]
set cap_id  [hi32_hex $r88]

set cal_done  [expr {($sm_st >> 1) & 1}]
set mmcm_lock [expr {($sm_st >> 2) & 1}]
set th_halt   [expr {($sm_st >> 3) & 1}]
set th_sticky [expr {($sm_st >> 4) & 1}]
set ot_alm    [expr {($sm_st >> 6) & 1}]
set eoc_seen  [expr {($sm_st >> 7) & 1}]

puts "=================================================================="
puts " LAKE WINGRA W1.5 v5.8 SILICON IDENTITY & HEALTH CHECK"
puts "=================================================================="
puts "  MAGIC=0x$magic (exp 57313538) | VERSION=0x$ver (exp 00050800)"
puts "  OT_CFG_RO=0x$ot_cfg (exp B00ABC93) | ddr4_calib_done=$cal_done | mmcm_locked=$mmcm_lock"
puts "  THERMAL: halt=$th_halt sticky=$th_sticky ot_alarm=$ot_alm eoc_seen=$eoc_seen"
puts "  SYSMON_RAW: r08_hi=0x[hi32_hex $r08] r10=0x$r10"
puts "  W15_IDENTITY: PRODUCT_ID=0x$prod_id (exp 4C573538) | CAP=0x$cap_id (exp 00080128)"

set mig [lindex [get_hw_migs -quiet -of_objects $dev] 0]
if {$mig ne ""} {
    refresh_hw_mig $mig
    puts "  MIG_CAL_STATUS=[get_property -quiet CAL_STATUS $mig]"
}

if {$magic ne "57313538" || $ver ne "00050800" || $cal_done != 1 || $mmcm_lock != 1 ||
    $ot_cfg ne "B00ABC93" || $th_halt != 0 || $ot_alm != 0 || $prod_id ne "4C573538" || $cap_id ne "00080128"} {
    puts "FATAL: Board/W1.5 identity or C2 DDR4 calibration check FAILED!"
    park_w15_final $axi
    exit 30
}

# Calibrate multi-beat JTAG-AXI ordering empirically on real C2 DDR4
calibrate_jtag_burst_order $axi

# Execute all 4 Lake Wingra W1.5 v5.8 real-silicon ELF tests
set all_pass 1
set n_pass 0
set n_total 0
foreach tname $test_list {
    incr n_total
    set tfile "$elf_dir/${tname}.jtag.tcl"
    set tmo 30000
    set ok [run_w15_elf $dev $axi $tname $tfile $tmo $max_safe_temp_c]
    if {$ok} {
        incr n_pass
    } else {
        set all_pass 0
    }
}

# Park W1.5 core safely in reset at end of run
park_w15_final $axi
check_sysmon $dev $max_safe_temp_c "FINAL_DONE"

close_hw_target
disconnect_hw_server
close_hw_manager

puts "=================================================================="
puts " W1.5 v5.8 REAL-SILICON SUITE SUMMARY: $n_pass / $n_total PASS"
puts "=================================================================="
if {!$all_pass} {
    exit 40
}
exit 0
