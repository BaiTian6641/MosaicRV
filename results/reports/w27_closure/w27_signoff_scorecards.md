# Wave 27 Continuous Decision Scorecards (Phase 27.4A Frozen Unified RTL `002ec0db`)

- **Unified Frozen RTL SHA:** `002ec0dbf05b8b9fc042e4b4b51c6f7912462078` (`002ec0db`)
- **RVA23S64 Design Identities:** `p1=bdf503ca325d2fbd4c21b9dbf291feb43721d8f2f9b59fcf12ad797dd9864537` | `p3=833b612e7dc56c099d9ff1b2420e5f5a1c6141de5e9af4acc5e6a57119cbfd2a`
- **Product `ELAB_CFG_HASH`:** `W4_STD_PROD=0x5bb15599ff778996` | `W4_STD=0xb2113c9f3f0dc8f0` | `W2_CHIMERA_MCU=0x25e0f0f38406598b` | `W4_POD_F2=0xe66267ed02327886` | `W8_POD_F2=0xcff5c5a5a727ea35`
- **Machine-Readable Companion:** `results/reports/w27_closure/w27_signoff_scorecards.json`
- **Track 27.4B Handoff Contract:** All 55 nm ICS55 SS/TT Fmax, full-core+macro area, power, and energy/task columns carry explicit `PENDING_TRACK_27_4B_ICS55` tokens so Track 27.4B can populate physical post-STA/PnR measurements cleanly without schema drift.

---

## Table A: Microarchitecture and Silicon Scorecard (Unified RTL `002ec0db`)

| Config | RTL SHA | Geometry / Top Switches | Iso-Freq Canon-5 Timed Cycles (`CM / Dhry / ILP4 / FPVec / GStress`) | Extended / Key Perf Summary | Errors | Bare L1 SRAM (Macros) | 55 nm ICS55 SS / TT Fmax | Full-Core+Macro Area | Power / Energy-per-Task | Promotion Verdict |
| :--- | :---: | :--- | :--- | :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| **W4 I64/D64 WCB=0 (Flagship Default)** | `002ec0db` | 4W / ROB128 / PRF160 / IQ 2x16 / LQ32 / SQ24 / LSU3 / MSHR4 / L1I 64KiB 4W / L1D 64KiB 4W / VLEN128 / `W27_CORE_WCB_EN=0, W27_CONFLICT_ST_ARB_EN=0, UOC_WAY4_HI_XOR_EN=0, SYNC_PRED_SRAM=1, ENABLE_TILE_L0=1` | `132,756 / 46,411 / 15,068 / 23,320 / 268,129` | canon5_geomean_vs_baseline: 1.0000x (+0.00%); all7_drain_geomean_lat18_40_80: 1.0000x / 1.0000x / 1.0000x | `0` | `1.52698 mm^2` (`136`) | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `KEEP_DEFAULT_FLAGSHIP` |
| **W4 I64/D64 WCB=1 (Opt-In Ready)** | `002ec0db` | 4W / ROB128 / PRF160 / IQ 2x16 / LQ32 / SQ24 / WCB 4x64B / LSU3 / MSHR4 / L1I 64KiB 4W / L1D 64KiB 4W / `W27_CORE_WCB_EN=1, W27_CONFLICT_ST_ARB_EN=0, UOC_WAY4_HI_XOR_EN=0, SYNC_PRED_SRAM=1` | `130,855 / 38,092 / 14,978 / 23,319 / 238,200` | canon5_geomean_lat18_40_80: +6.96% / +8.25% / +9.62%; all7_drain_geomean_lat18_40_80: +9.19% / +11.47% / +12.73% | `0` | `1.52698 mm^2` (`136`) | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `DEFAULT_OFF_RECOMMEND_W28_PROMOTION` |
| **W4 I32/D64 (Bounded-Code Secondary SKU)** | `002ec0db` | 4W / ROB128 / PRF160 / IQ 2x16 / LQ32 / SQ24 / L1I 32KiB 2W (256x2) / L1D 64KiB 4W (256x4) / `W27_CORE_WCB_EN=0, L1I_WAYS=2, L1D_WAYS=4, USE_ICS55_HARD_SRAM=1 (126 macros, -0.30079 mm^2 bare L1)` | `132,756 / 46,411 / 15,068 / 23,320 / 268,129` | canon5_geomean_lat18: 100.00% (worst +0.00%); data7_geomean_lat18: 100.00% (worst +0.00%) | `0` | `1.22619 mm^2` (`126`) | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `CONDITIONAL_SECONDARY_BOUNDED_CODE_SKU_ONLY` |
| **W4 I32/D32 2-Way (REJECTED)** | `002ec0db` | 4W / ROB128 / PRF160 / IQ 2x16 / LQ32 / SQ24 / L1I 32KiB 2W (256x2) / L1D 32KiB 2W (256x2) / `W27_CORE_WCB_EN=0, L1I_WAYS=2, L1D_WAYS=2, USE_ICS55_HARD_SRAM=1 (86 macros, -0.76349 mm^2 bare L1)` | `132,756 / 46,411 / 15,030 / 23,320 / 277,447` | canon5_geomean_lat18: 99.37% (worst +3.48% general_stress); data7_geomean_lat18: 32.58% (worst +763.99% d_conflict_4way_16k; +1,124.28% @lat40) | `0` | `0.76349 mm^2` (`86`) | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `REJECTED_FOR_GENERAL_MPU` |
| **W8 Pod SPLIT WCB=0 (Default Pod Mode)** | `002ec0db` | 2xW4 Split / ROB128 / PRF192 / IQ 4x16 / LQ32 / SQ24 / MSHR8 / L1I 32KiB + L1D 32KiB per slice + 16KiB Pod L0 / `TRUE_DONOR_POD_EN=1, W27_CORE_WCB_EN=0, W27_POD_REMOTE_ALU_EN=0, POD_STEER_MODE=1` | `138,867 / 49,298 / 16,144 / 24,689 / 286,507` | shared_l2_18c_dual_tp_vs_2xW4: 0.93446x (area break-even < 1.8689x W4); shared_l2_40c_dual_tp_vs_2xW4: 0.93104x (area break-even < 1.8621x W4) | `0` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `KEEP_SPLIT_DEFAULT_POD_MODE` |
| **W8 Pod SPLIT WCB=1 (Opt-In WCB Sensitivity)** | `002ec0db` | 2xW4 Split / ROB128 / PRF192 / IQ 4x16 / LQ32 / SQ24 / WCB 4x64B per slice / L1I 32KiB + L1D 32KiB + 16KiB Pod L0 / `TRUE_DONOR_POD_EN=1, W27_CORE_WCB_EN=1, W27_POD_REMOTE_ALU_EN=0` | `139,729 / 42,803 / 16,464 / 24,990 / 287,483` *(L2-18c)* | shared_l2_18c_makespan_gain_vs_wcb0: +8.23%; shared_l2_40c_makespan_gain_vs_wcb0: +8.02% | `0` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `OPT_IN_TRACK_WITH_WCB_PROMOTION` |
| **W8 Pod FUSED REM=0 (Opportunistic Idle-H1 Mode)** | `002ec0db` | 1xW8 Fused / ROB128 / PRF192 / IQ 4x16 / LQ32 / SQ24 / MSHR8 / 16KiB Unified Pod L0 / `TRUE_DONOR_POD_EN=1, W27_CORE_WCB_EN=0, W27_POD_REMOTE_ALU_EN=0, POD_STEER_MODE=1` | `144,337 / 49,187 / 15,467 / 26,301 / 291,949` | hysteresis_policy: Enter FUSED only when H1 idle, f_fused >= 0.96*f_split, and k_enter = clamp(ceil(T_sw/save), 3, 8) + cooldown=4 (0 thrash switches, 91-93% oracle gain); dirty_switch_cost_cycles: 3,373c (952c enter + 2,421c exit); clean 47c (21c + 26c) | `0` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `KEEP_DEFAULT_REM0_HYSTERESIS_FUSION_ONLY` |
| **W8 Pod FUSED REM=1 (Evaluated, Keep Default Off)** | `002ec0db` | 1xW8 Fused + Minimal Remote-ALU Steer during pod_serial_br_phase_c / `TRUE_DONOR_POD_EN=1, W27_CORE_WCB_EN=0, W27_POD_REMOTE_ALU_EN=1` | `143,930 / 49,218 / 15,396 / 26,514 / 291,627` | private_18c_geomean_vs_rem0: -0.003% (0.99997x); shared_l2_18c_geomean_vs_rem0: +0.031% (1.00031x) | `0` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `DO_NOT_PROMOTE_KEEP_DEFAULT_0` |
| **W2_CHIMERA_MCU (Canonical 2-Wide MCU + Nano)** | `002ec0db` | 2W (DEC/REN/DISP/RET=2) / ROB64 / PRF96 / LQ8 / SQ8 / LSU1 / FPU1 / VLEN128 mandatory / Chimera-Nano EMIT_W=2 UOC32 / `DEC_W=2 canonical SKU + 1-entry pend_uop1_*_q hold register defense-in-depth under DEC_W=1` | MCU verification suite (non-MPU target); RV64IMACV kernel 582c (67 commits, 6 vec retires), 2-uop cold+hot RVFI exact | tb_w25_5_mcu_family: 13/13 PASS (0 failed); tb_w27_271a_w2_mcu: 23/23 PASS (DEC_W=2) + 23/23 PASS (DEC_W=1 hold register) | `0` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PENDING_TRACK_27_4B_ICS55` | `PROMOTED_CANONICAL_W2_MCU_SKU` |

### Table A Supplement: Wave 27 Evaluated Secondary Toggles & Chimera Hot-Path

| Feature / Toggle | Default | Measured Effect on Unified RTL `002ec0db` | 55 nm ICS55 Impact | Decision |
| :--- | :---: | :--- | :---: | :--- |
| `W27_CONFLICT_ST_ARB_EN` (`A1_B0`) | `1'b0` | `+0.00%` on `general_stress` & `stream_write_burst`; regresses Dhrystone `+5.13%..+5.43%` | N/A | **REJECT (`KEEP 1'b0`)** |
| `W27_CORE_WCB_EN` (`A0_B1`) | `1'b0` | `+6.96%/+8.25%/+9.62%` Canon-5 GM (`+9.19%/+11.47%/+12.73%` All-7), Dhry `-17.92%`, `84/84` Spike exact, `+1..+2c` 1RW p99 | `PENDING_TRACK_27_4B_ICS55` | **Opt-In Ready (Recommend W28 Default-On)** |
| `W27_POD_REMOTE_ALU_EN` (`REM=1`) | `1'b0` | `-0.003%` private / `+0.031%` L2 GM; `loc_iq_stall=0` on 5/5; remote squashes `2.59x-2.86x` | `PENDING_TRACK_27_4B_ICS55` | **REJECT (`KEEP 1'b0`)** |
| `UOC_WAY4_HI_XOR_EN` | `1'b0` | Cures `1..16 MiB` stride (`99,066c -> 23,526c`, `4.211x`), 6-fn hotspot `8.15x`, `0.00%` ASLR regression; SW stagger `4.650x` at 0 HW cost | `PENDING_TRACK_27_4B_ICS55` | **Default `1'b0` + SW Stagger Default; SS STA in 27.4B** |
| UOC I08 Parallel-Prefix Bounds Guard | Always-On | Z3-proven bit-exact over `2^99` inputs; `msz[2]->oob` depth `20 -> 14` (`-30%`), `-841` UOC cells | `PENDING_TRACK_27_4B_ICS55` | **SHIPPED (`002ec0db`)** |

---

## Table B: Platform (Real-RTL Shared-L2) and External Reference Scorecard

### B.1 Real-RTL Shared-L2 Dual-Task Platform Shootout (`mosaic_l2_coh_dir` 256 KiB, 4 Banks, 64-bit Outer DRAM)

| Scenario | All-6 `W8 SPLIT / 2xW4` Agg TP | Astra-3 `W8 / 2xW4` Agg TP | All-6 Iso-Freq Area Break-Even (`x W4`) | Req. Discount vs `2xW4` | Task Completion `p50 / p99` (norm vs W4 solo): `2xW4` vs `W8 Pod` | Max L2/DMEM `p99` Latency (`2xW4` vs `W8 Pod`) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| `dram_18c_wcb0` | **`0.93446x`** | `0.94493x` | **`< 1.8689x`** | `6.55%` | `1.0024x / 1.1258x` vs `1.0648x / 1.2590x` | `125c` vs `156c` |
| `dram_18c_wcb1` | **`0.92697x`** | `0.93442x` | **`< 1.8539x`** | `7.30%` | `1.0043x / 1.2775x` vs `1.0784x / 1.4249x` | `135c` vs `161c` |
| `dram_40c_wcb0` | **`0.93104x`** | `0.94868x` | **`< 1.8621x`** | `6.90%` | `1.0151x / 1.3163x` vs `1.0755x / 1.5188x` | `250c` vs `319c` |
| `dram_40c_wcb1` | **`0.92761x`** | `0.94381x` | **`< 1.8552x`** | `7.24%` | `1.0157x / 1.4624x` vs `1.0936x / 1.6824x` | `277c` vs `327c` |

#### Detailed Per-Workload Shared-L2 Runtime, Throughput, Bandwidth & Latency (`WCB=0` and `WCB=1`)

| Lat / WCB | Workload | `2xW4` Makespan (`tc / tot`) | `2xW4` WS | `2xW4` L2 HR / BConf / DRAM (`Rd+Wr`, B/c) | `2xW4` DMEM `p50/p99` | `W8 SPLIT` Makespan (`tc / tot`) | `W8 SPLIT` WS | `W8 SPLIT` L2 HR / BConf / DRAM (`Rd+Wr`, B/c) | `W8 SPLIT` DMEM `p50/p99` | `W8 / 2xW4` TP | `SPLIT / 2xFU` |
| :---: | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| `18c` / `WCB=0` | `2x_coremark` | `135,803 / 179,215` | `1.9989` | `3.08%` / `6` / `786+116` (`0.322`) | `37 / 76` | `142,285 / 185,789` | `1.9082` | `2.90%` / `10` / `805+116` (`0.317`) | `46 / 65` | `0.9546x` | `2.061x` |
| `18c` / `WCB=0` | `2x_dhrystone` | `47,413 / 68,676` | `2.0027` | `3.22%` / `3` / `632+356` (`0.921`) | `34 / 34` | `49,794 / 72,112` | `1.8847` | `2.49%` / `8` / `627+356` (`0.872`) | `51 / 51` | `0.9411x` | `2.000x` |
| `18c` / `WCB=0` | `2x_ilp4` | `15,573 / 69,796` | `1.9819` | `0.73%` / `2` / `1225+1164` (`2.191`) | `90 / 90` | `16,661 / 69,884` | `1.8614` | `3.48%` / `2` / `1220+1187` (`2.204`) | `5 / 49` | `0.9392x` | `1.890x` |
| `18c` / `WCB=0` | `2x_general_stress` | `343,718 / 506,282` | `1.7778` | `6.94%` / `265` / `12093+11238` (`2.949`) | `35 / 125` | `384,301 / 550,395` | `1.5889` | `7.18%` / `481` / `13654+11830` (`2.963`) | `35 / 156` | `0.8938x` | `1.730x` |
| `18c` / `WCB=0` | `mix_coremark_gstress` | `304,982 / 467,962` | `1.9976` | `11.62%` / `0` / `6102+5677` (`1.611`) | `36 / 67` | `325,814 / 492,021` | `1.8929` | `13.64%` / `1` / `6716+5973` (`1.651`) | `44 / 62` | `0.9476x` | `1.470x` |
| `18c` / `WCB=0` | `mix_fpvec_dhrystone` | `46,643 / 66,336` | `2.0073` | `18.01%` / `0` / `478+269` (`0.721`) | `29 / 29` | `50,478 / 70,186` | `1.8705` | `18.14%` / `0` / `483+269` (`0.686`) | `29 / 29` | `0.9318x` | `1.518x` |
| `18c` / `WCB=1` | `2x_coremark` | `134,435 / 177,402` | `1.9955` | `2.96%` / `6` / `786+116` (`0.325`) | `37 / 71` | `139,741 / 182,784` | `1.9182` | `2.79%` / `10` / `802+116` (`0.321`) | `43 / 71` | `0.9612x` | `2.078x` |
| `18c` / `WCB=1` | `2x_dhrystone` | `38,587 / 59,736` | `1.9955` | `3.12%` / `8` / `622+356` (`1.048`) | `46 / 46` | `42,865 / 64,055` | `1.7950` | `2.48%` / `8` / `628+356` (`0.983`) | `40 / 40` | `0.8995x` | `2.076x` |
| `18c` / `WCB=1` | `2x_ilp4` | `15,523 / 66,514` | `1.9948` | `0.56%` / `4` / `1234+1164` (`2.307`) | `47 / 52` | `16,384 / 66,365` | `1.8823` | `3.98%` / `7` / `1232+1188` (`2.334`) | `5 / 29` | `0.9436x` | `1.934x` |
| `18c` / `WCB=1` | `2x_general_stress` | `341,719 / 492,016` | `1.5667` | `6.93%` / `289` / `12079+11238` (`3.033`) | `57 / 135` | `381,279 / 532,498` | `1.4062` | `7.20%` / `584` / `13671+11830` (`3.065`) | `57 / 161` | `0.8975x` | `1.541x` |
| `18c` / `WCB=1` | `mix_coremark_gstress` | `270,255 / 384,536` | `1.9822` | `11.62%` / `5` / `6098+5677` (`1.96`) | `49 / 84` | `291,342 / 407,354` | `1.8683` | `13.29%` / `8` / `6742+5973` (`1.998`) | `62 / 109` | `0.9425x` | `1.507x` |
| `18c` / `WCB=1` | `mix_fpvec_dhrystone` | `38,332 / 55,667` | `2.0010` | `18.32%` / `3` / `477+269` (`0.858`) | `29 / 29` | `42,571 / 59,789` | `1.8394` | `18.41%` / `2` / `483+269` (`0.805`) | `29 / 29` | `0.9192x` | `1.677x` |
| `40c` / `WCB=0` | `2x_coremark` | `142,852 / 194,376` | `1.9702` | `2.85%` / `5` / `783+116` (`0.296`) | `76 / 205` | `148,628 / 200,341` | `1.8946` | `3.14%` / `7` / `803+116` (`0.294`) | `111 / 204` | `0.9616x` | `2.030x` |
| `40c` / `WCB=0` | `2x_dhrystone` | `47,344 / 80,956` | `1.9833` | `3.27%` / `7` / `622+356` (`0.773`) | `93 / 93` | `51,184 / 84,584` | `1.8345` | `2.17%` / `7` / `631+356` (`0.747`) | `159 / 159` | `0.9250x` | `1.953x` |
| `40c` / `WCB=0` | `2x_ilp4` | `16,210 / 94,115` | `1.9494` | `0.48%` / `2` / `1231+1164` (`1.629`) | `162 / 164` | `16,848 / 93,315` | `1.8711` | `3.33%` / `1` / `1218+1186` (`1.649`) | `5 / 87` | `0.9599x` | `1.929x` |
| `40c` / `WCB=0` | `2x_general_stress` | `492,228 / 752,626` | `1.5205` | `6.97%` / `459` / `12083+11239` (`1.983`) | `79 / 250` | `567,848 / 828,766` | `1.3169` | `7.20%` / `594` / `13643+11830` (`1.967`) | `79 / 319` | `0.8661x` | `1.451x` |
| `40c` / `WCB=0` | `mix_coremark_gstress` | `374,021 / 599,798` | `1.9826` | `11.57%` / `7` / `6100+5677` (`1.257`) | `94 / 161` | `407,260 / 636,059` | `1.8658` | `13.63%` / `7` / `6711+5973` (`1.276`) | `95 / 164` | `0.9411x` | `1.382x` |
| `40c` / `WCB=0` | `mix_fpvec_dhrystone` | `46,901 / 74,417` | `1.9897` | `18.04%` / `0` / `477+269` (`0.642`) | `51 / 51` | `50,754 / 78,077` | `1.8623` | `17.75%` / `0` / `482+269` (`0.616`) | `63 / 63` | `0.9360x` | `1.516x` |
| `40c` / `WCB=1` | `2x_coremark` | `138,828 / 189,442` | `1.9716` | `2.61%` / `15` / `783+116` (`0.304`) | `81 / 129` | `143,458 / 194,706` | `1.9034` | `2.78%` / `13` / `803+116` (`0.302`) | `92 / 158` | `0.9654x` | `2.058x` |
| `40c` / `WCB=1` | `2x_dhrystone` | `39,049 / 71,561` | `1.9785` | `3.73%` / `11` / `620+356` (`0.873`) | `69 / 69` | `43,184 / 76,140` | `1.7926` | `2.79%` / `10` / `628+356` (`0.827`) | `69 / 69` | `0.9060x` | `2.089x` |
| `40c` / `WCB=1` | `2x_ilp4` | `16,316 / 93,705` | `1.9346` | `0.89%` / `5` / `1225+1164` (`1.632`) | `150 / 150` | `17,031 / 92,980` | `1.8595` | `3.86%` / `15` / `1219+1188` (`1.657`) | `8 / 198` | `0.9611x` | `1.867x` |
| `40c` / `WCB=1` | `2x_general_stress` | `491,526 / 749,650` | `1.3686` | `6.96%` / `340` / `12079+11238` (`1.991`) | `123 / 265` | `565,564 / 824,425` | `1.1902` | `7.19%` / `683` / `13661+11830` (`1.979`) | `123 / 327` | `0.8697x` | `1.321x` |
| `40c` / `WCB=1` | `mix_coremark_gstress` | `338,200 / 498,951` | `1.9456` | `11.61%` / `8` / `6097+5677` (`1.51`) | `124 / 277` | `371,282 / 534,066` | `1.8359` | `13.66%` / `7` / `6706+5973` (`1.519`) | `140 / 242` | `0.9436x` | `1.404x` |
| `40c` / `WCB=1` | `mix_fpvec_dhrystone` | `38,547 / 63,161` | `1.9881` | `18.18%` / `5` / `477+269` (`0.756`) | `51 / 51` | `42,752 / 67,291` | `1.8358` | `17.67%` / `2` / `480+269` (`0.712`) | `69 / 69` | `0.9234x` | `1.681x` |

### B.2 Structured External Reference Comparison Slots (`scripts/run_w27_external_ref_bench.py`)

Harness `--self-test` verified **10/10 PASS** (exact RV64 Spike 5-ELF SHA-256 lock, Kunminghu V3 iso-freq vs wall-clock separation, native C `ilp4` bit-exact hash parity `0x5e0602627085d77e`, and strict `--no-cross-isa-ipc` negative rejection).

#### Target 1: XiangShan Kunminghu V3 (`c0b1d3f9`, Same-ISA RV64IMACV/RVA23 Identical ELF)

| Workload | Identical RV64 ELF SHA-256 (first 16 hex) | MosaicRV W4 `WCB=0` (`lat18`) | MosaicRV W4 `WCB=1` (`lat18`) | Kunminghu V3 (`c0b1d3f9`) Cycles | Iso-Freq Cycle Ratio (`KMH / Mosaic`) | Actual-Freq Wall-Clock Ratio |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| `coremark_perf_rva23` | `f6e9018ff1a8399a...` | `132,756c` | `130,855c` | `PENDING_EXTERNAL_RUN_KMHV3` | `PENDING_EXTERNAL_RUN_KMHV3` | `PENDING_EXTERNAL_RUN_KMHV3` |
| `dhrystone_rva23` | `0f8afdda3ff64cf2...` | `46,411c` | `38,092c` | `PENDING_EXTERNAL_RUN_KMHV3` | `PENDING_EXTERNAL_RUN_KMHV3` | `PENDING_EXTERNAL_RUN_KMHV3` |
| `ilp4_matvec_rva23` | `1b347bf6c0ce95e1...` | `15,068c` | `14,978c` | `PENDING_EXTERNAL_RUN_KMHV3` | `PENDING_EXTERNAL_RUN_KMHV3` | `PENDING_EXTERNAL_RUN_KMHV3` |
| `fp_vec_bench_rv64gcv` | `950ada6173b66c60...` | `23,320c` | `23,319c` | `PENDING_EXTERNAL_RUN_KMHV3` | `PENDING_EXTERNAL_RUN_KMHV3` | `PENDING_EXTERNAL_RUN_KMHV3` |
| `general_stress_rv64gcv` | `c876922d58004f8f...` | `268,129c` | `238,200c` | `PENDING_EXTERNAL_RUN_KMHV3` | `PENDING_EXTERNAL_RUN_KMHV3` | `PENDING_EXTERNAL_RUN_KMHV3` |

#### Target 2: Intel Xeon Platinum 8480+ (Sapphire Rapids, Native x86-64 `-O3 -march=sapphirerapids`)

| Metric | Policy / Measurement Contract | Value |
| :--- | :--- | :--- |
| Compiler & ISA Flags | `gcc -O3 -march=sapphirerapids -fno-omit-frame-pointer` | `PENDING_EXTERNAL_RUN_XEON_8480P` |
| Core & NUMA Pinning | `numactl --cpunodebind=0 --membind=0 taskset -c 0` | `PENDING_EXTERNAL_RUN_XEON_8480P` |
| Frequency / Turbo / SMT Policy | `scaling_governor=performance`, `no_turbo=1`, `smt=off` logged verbatim | `PENDING_EXTERNAL_RUN_XEON_8480P` |
| Wall-Clock / Throughput | Monotonic wall seconds and tasks/s across canonical equivalents | `PENDING_EXTERNAL_RUN_XEON_8480P` |
| Latency (`p50` / `p99`) | Per-sample distribution (`p50_us`, `p99_us`) | `PENDING_EXTERNAL_RUN_XEON_8480P` |
| Memory Bandwidth & RAPL Energy | Triad `GB/s` + `/sys/class/powercap/intel-rapl:0/energy_uj` (`mJ/task`) | `PENDING_EXTERNAL_RUN_XEON_8480P` |
| **Cross-ISA IPC Division** | **Enforced by `--no-cross-isa-ipc` schema & validator** | **`FORBIDDEN_BY_METHODOLOGY`** |
