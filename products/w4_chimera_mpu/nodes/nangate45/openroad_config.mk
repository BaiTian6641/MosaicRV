# ============================================================================
# OpenROAD Flow Scripts (ORFS) Configuration -- Nangate45 (FreePDK45 45nm)
# Product: MosaicRV W4-Chimera-MPU (AXI4 or TileLink Top)
# ============================================================================

export PLATFORM               = nangate45
export DESIGN_NAME            = w4_chimera_mpu_axi4_top
export DESIGN_NICKNAME        = w4_chimera_mpu_nangate45

export SDC_FILE               = $(DESIGN_HOME)/products/w4_chimera_mpu/nodes/nangate45/constraints.sdc

export CORE_UTILIZATION       = 45
export PLACE_DENSITY_LB_ADDON = 0.12
export CORE_ASPECT_RATIO      = 1.0
export CORE_MARGIN            = 8

export SYNTH_HIERARCHICAL     = 1
export SYNTH_MINIMUM_KEEP_SIZE = 10000
export TIEHI_CELL_AND_PORT    = LOGIC1_X1 Z
export TIELO_CELL_AND_PORT    = LOGIC0_X1 Z
export DONT_USE_CELLS         = TAPCELL_X1 FILLCELL_X1 AOI211_X1 OAI211_X1

# Enable when fakeram45_* SRAM macros and CLKGATETST_X1 are linked
# export VERILOG_DEFINES += -DUSE_NANGATE45_SRAM_MACROS -DUSE_NANGATE45_ICG_CELL
export ADDITIONAL_LEFS       ?=
export ADDITIONAL_LIBS       ?=

export TNS_END_PERCENT        = 100
export DETAILED_ROUTE_ARGS    = -droute_end_iter 32
