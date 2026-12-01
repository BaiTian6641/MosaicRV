# ============================================================================
# OpenROAD / LibreLane Configuration -- IHP 130nm 5-Metal Pure CMOS
# (`ihp-sg13cmos5l`: Metal1-Metal4 Signal Routing + TopMetal1 Thick PDN)
# Product: MosaicRV W4-Chimera-MPU / W1-MCU
#
# Metal Stack (Strictly 5 Metal Layers -- NO Metal5, NO TopMetal2):
#   Metal1    (H, 0.42 um, thin local / stdcell rails)
#   Metal2    (V, 0.48 um, signal & vertical I/O pins)
#   Metal3    (H, 0.42 um, signal, clock & horizontal I/O pins)
#   Metal4    (V, 0.48 um, signal, clock & vertical PDN stripes / I/O pins)
#   TopMetal1 (H, 2.00 um thick, 3.28 um pitch, dedicated PDN horizontal mesh)
# ============================================================================

export PLATFORM               = ihp-sg13cmos5l
export PDK_ROOT              ?= /tmp/ihp_sg13cmos5l_pdk
export DESIGN_NAME            = w4_chimera_mpu_variant_wishbone
export DESIGN_NICKNAME        = w4_chimera_mpu_ihp_cmos5l

export TECH_LEF               = $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/lef/sg13cmos5l_tech.lef
export SC_LEF                 = $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/lef/sg13cmos5l_stdcell.lef
export LIB_FILES              = $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_typ_1p20V_25C.lib
export SDC_FILE               = $(DESIGN_HOME)/products/w4_chimera_mpu/nodes/ihp_sg13cmos5l/constraints.sdc

export PLACE_SITE             = CoreSite
export CORE_UTILIZATION       = 32
export PLACE_DENSITY          = 0.48
export CORE_ASPECT_RATIO      = 1.0
export CORE_MARGIN            = 12

# Strictly 5-metal routing discipline: signals/clocks in Metal2-Metal4,
# TopMetal1 reserved for low-resistance 2.0 um PDN distribution.
export MIN_ROUTING_LAYER      = Metal2
export MAX_ROUTING_LAYER      = Metal4
export MIN_CLK_ROUTING_LAYER  = Metal3
export IO_PLACER_H            = Metal3
export IO_PLACER_V            = Metal2 Metal4
export FP_PDN_RAIL_LAYER      = Metal1
export FP_PDN_VERTICAL_LAYER  = Metal4
export FP_PDN_HORIZONTAL_LAYER = TopMetal1

export TIEHI_CELL_AND_PORT    = sg13cmos5l_tiehi L_HI
export TIELO_CELL_AND_PORT    = sg13cmos5l_tielo L_LO
export MIN_BUF_CELL_AND_PORTS = sg13cmos5l_buf_1 A X
export ABC_DRIVER_CELL        = sg13cmos5l_buf_4
export CTS_ROOT_BUFFER        = sg13cmos5l_buf_8
export CTS_CLK_BUFFERS        = sg13cmos5l_buf_1 sg13cmos5l_buf_2 sg13cmos5l_buf_4 sg13cmos5l_buf_8 sg13cmos5l_buf_16
export FILL_CELLS             = sg13cmos5l_fill_1 sg13cmos5l_fill_2 sg13cmos5l_decap_4 sg13cmos5l_decap_8
export DONT_USE_CELLS         = sg13cmos5l_lgcp_1 sg13cmos5l_sighold sg13cmos5l_slgcp_1 sg13cmos5l_dfrbp_2 sg13cmos5l_sdf* sg13cmos5l_dlh* sg13cmos5l_dll* sg13cmos5l_ebufn* sg13cmos5l_einvn* sg13cmos5l_nor4* sg13cmos5l_or4* sg13cmos5l_a221oi*

# Enable when IHP RM_IHPSG13_1P_* SRAM macros & sg13cmos5l_lgcp_1 are linked
# export VERILOG_DEFINES += -DUSE_IHP_CMOS5L_SRAM_MACROS -DUSE_IHP_CMOS5L_ICG_CELL
export ADDITIONAL_LEFS       ?=
export ADDITIONAL_LIBS       ?=
export ADDITIONAL_GDS        ?=

export TNS_END_PERCENT        = 100
