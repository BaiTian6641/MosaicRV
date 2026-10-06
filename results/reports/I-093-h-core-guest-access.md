# I-093 — actual Core guest-memory instruction evidence

Parent clean p3 `hypervisor.v1_translation` PASS: **8 consumer checks**.
`tools/run_v1_xlate_controls.py` independently rebuilt shipping and **10 controls**
from empty directories; all controls have different binaries, real `-D` build
commands, exit **1**, and a named first mismatch. Exact evidence is retained in
`results/controls/h_core_guest_access/summary.json`.

## Exercised paths

- Ordinary VS instruction fetch, stores and loads translate through VS and G
  roots to the host physical code/data pages; load/store G-stage faults report
  causes 21/23, the original VA and GPA>>2.
- An implicit VS PTE read that fails G translation reports that PTE's GPA.
- HS executes HFENCE.VVMA/GVMA, HSV.D, HLV.D and HLVX.WU. HSV writes the actual
  rs2 value; HLV returns it; HLVX reads execute-only pages with read permission
  absent in both translation stages.
- HS guest VU access with HU=0 uses vsatp and guest U-page permissions. The
  U/HU inactivity rule is not a VU inactivity rule: H instructions explicitly
  access as VS/VU at V=1. False leaf output/default assertions and the old
  inverted-HU control were deleted, not repinned. The actual VU byte consumer
  catches the VS-root-bypass and forced-VS-privilege controls.
- HLV attempted in VS raises virtual-instruction cause 22 with zero tval and
  no younger store visible.
- MPRV/MPP/MPV translate M-mode data as VS while M instruction fetch remains
  physical. Fetch and data translation now use separate privilege/V contexts.

The pinned normative source is
[Priv-v1.12 hypervisor.tex](https://raw.githubusercontent.com/riscv/riscv-isa-manual/98964261c931d51884f733664b22efe43de93033/src/hypervisor.tex),
including the vsatp activity and explicit HLV/HLVX/HSV VS/VU access rules.

## Runtime defects found and corrected

1. After VS entry, the instruction translation controller was stranded in
   S_VS_REQ while its inner VS walker already owned ST_READ. A cancelled inner
   request had been accepted on the same edge that the controller abandoned
   its servicing state. TLB and two-stage request valid now exclude cancellation;
   accepted memory responses retain their existing drain/ownership rules.
2. HSV's guest VA was subjected to dispatch-time physical PMA classification
   because nominal V remained zero in HS. That produced cause 7 at VA0x3000
   before a legal guest translation. H stores now resolve legality and physical
   PMP/PMA at the precise translated head, before authorization.

The first and second failed runs and focused actual-model diagnostics remain in
`results/replays/h_core_guest_fetch/`. The successful third original rebuild is
not described as a failure or used to bypass a stop.

## Scope remaining

This is instruction-path evidence, **not full H/Sha/RVA23 acceptance**. Core
virtual-interrupt boundary proof, complete guest context/forwarding/masking/CMO
matrix, full same-build discovery and independent reference remain open.
The user lifted the separate I-026/I-050/I-055/I-093 retry stops; their failure
evidence is preserved and active repair is authorized, not full-profile delivery.

## Subsequent two-stage fault and HLVX privilege correction

The parent found a normative error shared by the old walker and its C++ oracle:
VS-stage failures were called guest-page faults. Only G-stage translation
failures use causes20/21/23; VS failures retain12/13/15, including HLVX load
page-fault13. Actual oldDUT failure13-versus21 is preserved in
`results/replays/vs_fault_classification/before.json`.

After that correction, actual HLVX from an executable U page still failed
with SUM=1 because the permission selector also applied instruction-fetch
privilege rules. The shared leaf helper now keeps original access kind
separate from R/W/X permission kind: HLVX remains a load for SUM and causes
while requiring X in both translation stages. A true supervisor fetch of
a U page remains forbidden. That failure is separately preserved.

Parent `hypervisor.two_stage` PASSes26scenarios/245checked comparisons;
all8 independently rebuilt controls differ, exit1 and name their first
consumer failure. Normal `mmu.rva23_extensions` also PASSes.
Evidence: `results/controls/vs_fault_classification/summary.json`.
Pinned normative source:
https://docs.riscv.org/reference/isa/v20260120/priv/hypervisor.html
§14.1.3.1/§14.1.5.1. Full Core guest matrix remains open.
