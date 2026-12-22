// Verilator Library & Include Search Paths for Active W4 v3.1 RTL
// Use with `-f rtl/w4_v31_vlib.f` (and `-f rtl/w4_v31_legacy_vlib.f` when
// elaborating `mosaic_core.sv` or `-GLEGACY_PVM_FE_EN=1`).
+incdir+rtl/common
+incdir+rtl/core/sram
+incdir+rtl/core/frontend
+incdir+rtl/core/chimera
+incdir+rtl/core/mmu
+incdir+rtl/core/backend
+incdir+rtl/core/fpu_vpu
+incdir+rtl/core/lsu_cache
+incdir+rtl/soc
-y rtl/common
-y rtl/core/sram
-y rtl/core/frontend
-y rtl/core/chimera
-y rtl/core/mmu
-y rtl/core/backend
-y rtl/core/fpu_vpu
-y rtl/core/lsu_cache
-y rtl/soc
