-- SPDX-License-Identifier: Apache-2.0
import Lake
open Lake DSL

package lake_wingra_v58_lean where
  moreLeanArgs := #["-DwarningAsError=true"]

@[default_target]
lean_lib LakeWingraV58 where
  roots := #[`LakeWingraV58]
