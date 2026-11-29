# ============================================================================
# OpenROAD Flow Scripts (ORFS) Configuration -- SkyWater 130nm HD (sky130hd)
# Product: MosaicRV W4-Chimera-MPU (Wishbone B4 or AXI4 Top)
# ============================================================================

export PLATFORM               = sky130hd
export DESIGN_NAME            = w4_chimera_mpu_wishbone_top
export DESIGN_NICKNAME        = w4_chimera_mpu_sky130hd

export SDC_FILE               = $(DESIGN_HOME)/products/w4_chimera_mpu/nodes/sky130hd/constraints.sdc

# Floorplan & density tuning for 130nm open-silicon macro-heavy MPU
export CORE_UTILIZATION       = 42
export PLACE_DENSITY_LB_ADDON = 0.15
export CORE_ASPECT_RATIO      = 1.0
export CORE_MARGIN            = 10

# Synthesis & tie-cell hygiene (prevents TritonRoute DRT-0305 on constant nets)
export SYNTH_HIERARCHICAL     = 1
export SYNTH_MINIMUM_KEEP_SIZE = 5000
export ABC_AREA               = 0
export TIEHI_CELL_AND_PORT    = sky130_fd_sc_hd__conb_1 HI
export TIELO_CELL_AND_PORT    = sky130_fd_sc_hd__conb_1 LO

# Macro definitions when OpenRAM sky130 macros are provided
# export VERILOG_DEFINES += -DUSE_SKY130_SRAM_MACROS -DUSE_SKY130_ICG_CELL
export ADDITIONAL_LEFS       ?=
export ADDITIONAL_LIBS       ?=
export ADDITIONAL_GDS        ?=

# Routing & timing closure
export TNS_END_PERCENT        = 100
export DETAILED_ROUTE_ARGS    = -droute_end_iter 32
