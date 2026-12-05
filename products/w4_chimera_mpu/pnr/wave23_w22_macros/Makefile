# SPDX-License-Identifier: Apache-2.0
# ============================================================================
# MosaicRV Wave 23 Showcase (Wave 22 Flagship Macros) -- Open-Source PnR Makefile
# GNU Make 3.81 compatible (no .ONESHELL, no !=).
# ============================================================================

PYTHON  ?= python3
THREADS ?= 4
PDK     ?= all
MACRO   ?= all

.PHONY: help precheck synth-ihp synth-n45 pnr-ihp pnr-n45 pnr-all test-neg-controls footprint

help:
	@echo "MosaicRV Wave 23 Showcase PnR for Wave 22 Flagship Macros (IHP SG13G2 & Nangate45):"
	@echo "  make precheck          Host-only Yosys read_slang (workers=1, 0 dlatch/mod/div, 0 unmatched pins) across 4 macros x 2 PDKs"
	@echo "  make synth-ihp         Host-only Yosys pre-PnR check on ihp_sg13g2"
	@echo "  make synth-n45         Host-only Yosys pre-PnR check on nangate45"
	@echo "  make pnr-ihp           Full sequential OpenROAD + OpenRCX SPEF PnR on ihp_sg13g2 (THREADS=$(THREADS))"
	@echo "  make pnr-n45           Full sequential OpenROAD + OpenRCX SPEF PnR on nangate45 (THREADS=$(THREADS))"
	@echo "  make pnr-all           Full sequential OpenROAD + OpenRCX SPEF PnR on both PDKs (THREADS=$(THREADS))"
	@echo "  make test-neg-controls Verify fail-closed Astra §5 gate (DRC>0, setup<0, hold<0, openrcx=0) & sync-reset SDC audit"
	@echo "  make footprint         Check total binary artifact footprint (must stay < 10 MiB)"

precheck:
	$(PYTHON) run_wave23_pnr.py --stage synth-only --pdk $(PDK) --macro $(MACRO)

synth-ihp:
	$(PYTHON) run_wave23_pnr.py --stage synth-only --pdk ihp_sg13g2 --macro $(MACRO)

synth-n45:
	$(PYTHON) run_wave23_pnr.py --stage synth-only --pdk nangate45 --macro $(MACRO)

pnr-ihp:
	$(PYTHON) run_wave23_pnr.py --stage full --pdk ihp_sg13g2 --macro $(MACRO) --threads $(THREADS)

pnr-n45:
	$(PYTHON) run_wave23_pnr.py --stage full --pdk nangate45 --macro $(MACRO) --threads $(THREADS)

pnr-all: pnr-ihp pnr-n45

test-neg-controls:
	$(PYTHON) run_wave23_pnr.py --test-neg-controls

footprint:
	@du -sh .
