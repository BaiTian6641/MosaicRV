# ICsprout55 v2 (55nm 9T) Node Integration Pack

Target foundry process: **ICsprout 55nm Logic Low-Leakage (`ICsprout55 v2`, tag `v2-2026.10.28-r1`)**, 9-track standard cells (`SC9T_site`, `0.200 x 1.800 um`), `1P6M` metal stack (`MET1`–`MET5` + `T4M2` + `RDL`), `1.20 V` core / `2.50 V` IO (`3.3 V` tolerant `IC055L_GPIO3P3V_CDG_6M`), paired with official ECOS Factory `ics55_ecos_sram` (`TMHDSPZ055ABA`) single-port hard SRAM macros.

## Wrapper Inventory
- [`w4_sram_1rw_ics55.sv`](w4_sram_1rw_ics55.sv): Parameterized 1RW single-port SRAM wrapper mapping `(128x64, 256x128, 512x64, 128x32, 256x64, 256x32)` onto official `ics55_ecos_sram_*` macros (`CEB`/`GWEB`/`WEB` active-low, `MARE=0, MAR=4'b1000`), including negative-control mutant hooks (`MOSAIC_ICS55_MUTANT_BAD_WEB`, `MOSAIC_ICS55_MUTANT_BAD_LAT`).
- [`w4_icg_ics55.sv`](w4_icg_ics55.sv): Integrated Clock Gate wrapper mapping to `CKGTX1_9TSVT` (`CK`/`E`/`TE`/`Q`) with glitch-free behavioral fallback.
- [`w4_l1i_data_ics55.sv`](w4_l1i_data_ics55.sv): `W4_STD_PROD` 64 KiB L1I wrapper instantiating `16x ics55_ecos_sram_256x128_m4` (`~0.5316 mm^2` bare) + optional `4x ics55_ecos_sram_256x64_m4_ww` tags (`~0.0700 mm^2` bare).
- [`w4_l1d_data_ics55.sv`](w4_l1d_data_ics55.sv): `W4_STD_PROD` 64 KiB 2-Bank L1D wrapper instantiating `64x ics55_ecos_sram_128x64_m4_vt2` (`~0.8135 mm^2` bare) + optional `16x ics55_ecos_sram_128x32_m4_ww` tags (`~0.1119 mm^2` bare).

## Evidence Tier & Shuttle Signoff Boundary
- **Verified locally:** Public tech LEF (`N551P6M_ecos.lef`), 9T SVT/LVT/HVT LEF + NLDM Liberty, IO pad LEF/Liberty, official `ics55_ecos_sram_*` LEF + 8-corner Liberty + behavioral Verilog models.
- **Open shuttle-signoff gates (NOT claimed done):** Frozen foundry shuttle PDK revision, foundry-calibrated QRC/StarRC/OpenRCX signoff RCX extraction rules, licensed Calibre full-chip DRC/LVS/ANT on merged GDSII, and ECOS/foundry SRAM GDSII/CDL merge.
