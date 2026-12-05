# SPDX-License-Identifier: Apache-2.0
# ICsprout55 v2 (55nm 9T SVT/LVT/HVT, 1P6M) OpenROAD configuration fragment
export PLATFORM            := icsprout55_v2
export ICS55_PDK_ROOT      ?= /Users/flare/mosaic-ref/pdk/icsprout55-pdk
export ICS55_SRAM_ROOT     ?= /Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros
export TECH_LEF            := $(ICS55_PDK_ROOT)/prtech/techLEF/N551P6M_ecos.lef
export SC_LEF              := $(ICS55_PDK_ROOT)/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/lef/ICsprout55_9TSVT_basic.lef
export LIB_TT              := $(ICS55_PDK_ROOT)/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib
export LIB_SS              := $(ICS55_PDK_ROOT)/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ss_v1p08_125c_basic_nldm.lib
export LIB_FF              := $(ICS55_PDK_ROOT)/IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ff_v1p32_-40c_basic_nldm.lib
export IO_LEF              := $(ICS55_PDK_ROOT)/IP/IO/lef/IC055L_GPIO3P3V_CDG_6M.lef $(ICS55_PDK_ROOT)/IP/IO/lef/IC055L_PAD_1P6M_5IM_T4M2.lef
export PLACE_SITE          := SC9T_site
export MIN_ROUTING_LAYER   := MET1
export MAX_ROUTING_LAYER   := T4M2
export TIEHI_CELL_AND_PORT := TIEHIX1_9TSVT Y
export TIELO_CELL_AND_PORT := TIELOX1_9TSVT Y
export FILL_CELLS          := FILL1_9TSVT FILL2_9TSVT FILL4_9TSVT FILL8_9TSVT FILL16_9TSVT FILL32_9TSVT
export TAP_CELL            := TAPX1_9TSVT
export CTS_BUF_CELLS       := CLKBUFX1_9TSVT CLKBUFX2_9TSVT CLKBUFX4_9TSVT CLKBUFX8_9TSVT CLKBUFX12_9TSVT CLKBUFX16_9TSVT
