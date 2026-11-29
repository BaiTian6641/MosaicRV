# ============================================================================
# OpenROAD Flow Scripts (ORFS) Configuration -- IHP 130nm SG13G2 (ihp-sg13g2)
# Product: MosaicRV W4-Chimera-MPU (Wishbone B4 or AXI4 Top)
# ============================================================================

export PLATFORM               = ihp-sg13g2
export DESIGN_NAME            = w4_chimera_mpu_wishbone_top
export DESIGN_NICKNAME        = w4_chimera_mpu_ihp130

export SDC_FILE               = $(DESIGN_HOME)/products/w4_chimera_mpu/nodes/ihp_sg13g2/constraints.sdc

export CORE_UTILIZATION       = 45
export PLACE_DENSITY_LB_ADDON = 0.12
export CORE_ASPECT_RATIO      = 1.0
export CORE_MARGIN            = 12

export SYNTH_HIERARCHICAL     = 1
export SYNTH_MINIMUM_KEEP_SIZE = 5000
export TIEHI_CELL_AND_PORT    = sg13g2_tiehi L_HI
export TIELO_CELL_AND_PORT    = sg13g2_tielo L_LO

# Enable when IHP RM_IHPSG13_1P_* SRAM macros & sg13g2_lgcp_1 are in LIB/LEF
# export VERILOG_DEFINES += -DUSE_IHP_SRAM_MACROS -DUSE_IHP_ICG_CELL
export ADDITIONAL_LEFS       ?=
export ADDITIONAL_LIBS       ?=
export ADDITIONAL_GDS        ?=

export TNS_END_PERCENT        = 100
