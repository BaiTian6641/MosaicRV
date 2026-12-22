// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w8_pod_elf.cpp -- End-to-End Real RVA23 ELF, 6-Transition Tri-Mode,
//                      D=2 MR-S-DCLS Safety & 5-Way Core-Fusion / Tile-L0
//                      Ablation Suite for MosaicRV W8 Pod
//                      (`products/w4_chimera_mpu/rtl/w8_pod_top.sv`, BASE_WIDTH=4:
//                       2xW4 Split <-> 1xW8 Fused <-> D=2 MR-S-DCLS Lockstep)
//
// Shares 100% of the parameterized Tri-Mode & Core-Fusion ablation harness in
// `sim/tb/w4_v31/tb_w4_pod_elf.cpp` bound directly to `Vw8_pod_top` (`PRODUCT_ID =
// "W8PD"`, `kBaseWidth = 4`, `kFusedWidth = 8`).
// ============================================================================

#define MOSAIC_POD_TB_W8 1
#include "Vw8_pod_top.h"
#include "tb_w4_pod_elf.cpp"
