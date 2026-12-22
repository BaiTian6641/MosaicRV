# MosaicRV W1.5 Lake Wingra v5.6 Architecture & Silicon Summary

**W1.5 (`Lake Wingra` v5.6)** is MosaicRV's frozen, independent compact IoT/edge MCU-class processor track maintained on branch **`origin/feat/w15-v5.6-uoc-snoop` (`df505c11`)**. It is kept strictly decoupled from W4 `Chimera-Omni` core RTL while sharing the reusable Xilinx VCU1525 PCIe Gen3 x4 verification platform (`tools/vcu1525_pcie_bench/`).

---

## 1. Architectural Highlights

- **ISA Profile:** `RV64IMACBF + Zba/Zbb/Zbc/Zbs + Zicond` (**no FP64 `D` extension**; bare-metal firmware compiles strictly with `-mabi=lp64` and `FP64_INSNS == 0`).
- **Compact 1.5-Issue Core:** Dual-issue Pipe-0 (ALU/Branch/LSU/CSR) + Pipe-1 (ALU/FP32/Compact SIMD) with shared Native + Guest 9-BSRAM BPU, Sv39 Micro-MMU (`4`-entry uITLB + `4`-entry uDTLB + `Svade` + `Svpbmt` + PMP), `16 KiB` pipelined write-through L1 D-Cache, and hybrid `2+2 KiB` `Tile-L0` / deterministic Hard-RT DTCM.
- **Chimera-Nano `24 KiB` `1024-UOC` (`R01 == 0`):** Hardware multi-ISA translator backed by `6` SRAM macros (`1024` entries, `0` extra SRAM macros added in v5.6) featuring two-sided XOR-folded set indexing, full-width PLRU, FF victim cache, pass-1 cold-code folding, and Conflict Retention Filter (CRF) achieving `98.1%-98.6%` UOC hit rates on CoreMark/Dhrystone.
- **Hardware External Write-DMA (`M3`) Snoop Coherence:** Structural DAG hub snooping external AXI4 write-DMA bursts directly into both `L1D` and `Tile-L0` with in-flight fill-buffer squash and zero software cache-flush overhead.

```mermaid
flowchart LR
    subgraph W15["W1.5 Lake Wingra v5.6 Core (origin/feat/w15-v5.6-uoc-snoop @ df505c11)"]
        XIP["Dual-CS XIP Flash/PSRAM\n+ 32 KiB XIP Cache & Prefetch"]
        L1I["32 KiB L1I + 9-BSRAM BPU"]
        CN["Chimera-Nano FE (R01==0)\n24 KiB 1024-UOC (6 Macros) + CRF"]
        PIPE["1.5-Issue RV64IMACBF+B+Zicond\nPipe-0 + Pipe-1 + Sv39 uMMU/PMP"]
        MEM["16 KiB WT L1D + 4 KiB Tile-L0/DTCM"]
    end
    M3["External Write-DMA (M3)\nHardware Snoop Bus"] -->|"Exact Line Invalidate\n+ Fill-Race Squash"| MEM
    XIP --> L1I
    L1I --> CN
    L1I --> PIPE
    CN --> PIPE
    PIPE --> MEM
```

---

## 2. Verified Silicon, Physical Design & Benchmark Receipts

All metrics below are verbatim measurements from frozen commits on the W1.5 track (never extrapolated or mixed with W4):

### A. W1.5 v5.6 Functional, Formal & Coherence Verification (`df505c11` / `1055c517`)

| Gate | Scope | Measured Result |
| :--- | :--- | :--- |
| **R01 Compliance** | `14` canonical + `60` local/ASIC RTL files | **`0` violations** (`0` hardcoded guest opcodes/ISA names) |
| **Lint & FPGA Fit** | `5` SoC configs + `3` Gowin FPGA fit configs + 55 nm ASIC overrides | **`0` warnings, `0` latches, `0` `UNOPTFLAT` waivers** |
| **SymbiYosys Formal** | `formal_v55_mmu` (`12/12` + `6/6` mutants) + `formal_v56_snoop` (`11/11` + `6/6` mutants) | **`23/23` formal tasks PASS, `12/12` mutants KILLED** |
| **Live `M3` Write-DMA Coherence** | `V56_DMA_L1D1` & `V56_DMA_L1D0` (`300` rounds, `2,115` bursts, `14,757` beats, `4,991` snoops each) | **`0` stale reads, `0` B-order violations** (`13/13 PASS` each, including live same-line fill races) |
| **Bare-Metal CoreMark 1.0** | Native RV64 / Chimera Thumb-2 HW / Chimera Wasm HW (`1024-UOC`) | **`4.196`** (`476,648c`) / **`2.393`** (`417,977c`, `98.08%` UOC) / **`1.910`** (`523,709c`, `98.23%` UOC) `CM/MHz` |
| **Bare-Metal Dhrystone 2.2** | Native RV64 / Chimera Thumb-2 HW / Chimera Wasm HW (`1024-UOC`) | **`1.156`** (`98,450c`) / **`0.542`** (`210,135c`, `99.40%` UOC) / **`0.752`** (`151,319c`, `98.61%` UOC) `DMIPS/MHz` |

### B. Physical Implementation & Live FPGA Silicon

| Target | Branch / Commit | Measured Physical Result |
| :--- | :--- | :--- |
| **55 nm ICsprout55 ASIC PnR (v5.5 Full-MMU)** | `feat/w15-v5.5-gate4-ics55-pnr` (`83fed6e1`) | **`0` DRC violations**, `100%` Pure-SVT (`706,547` post-route cells, `63/63` ECOS hard SRAM macros FIRM, `9.27 mm^2` die, `45.0%` utilization, `0` hold violations across all 4 corners TT/SS/FF/FF_HOT in Mission & 63-Macro MBIST modes, `86.84 MHz` TT reg2reg with `0` `set_false_path` waivers; estimated LEF R/C parasitics disclosed). |
| **55 nm ICsprout55 ASIC PnR (v5.1 Core-Only)** | `feat/w15-v5.1-unified` (`b05402e5` / `6506c3b0`) | Pure-SVT **`6.11 mm^2`** Post-CTS 4-corner STA baseline (`45` MBIST-verified SRAM macros in v5.6 hardware invariants). |
| **Sipeed Tang Console 138K (`GW5AST-LV138B`)** | `feat/w15-v5.5-gate3-fpga` (`1d128d6d`) | Live physical FPGA silicon: `0` unrouted nets, `0.000 ns` Setup & Hold TNS across all clocks, `1 GiB` DDR3 + Winbond W25Q64 XIP Flash + `7/7` console commands & `mmubench` verified live on board. |
| **Xilinx VCU1525 (`xcvu9p-fsgd2104-2L-e`)** | `tools/vcu1525_pcie_bench/` (`638c53ea`, integrated into `release/w4-v3.1-unified`) | Reusable PCIe Gen3 x4 XDMA + JTAG-AXI + `SYSMONE4` dual-layer thermal guard + DDR4-free `4 MiB` URAM RAM + `M3` coherence injector harness hosting W1.5 v5.6 (`vcu_dut_w15_adapter.sv`). |

---

## 3. Checking Out W1.5 Lake Wingra v5.6

To inspect or build W1.5 v5.6 without affecting W4 v3.1, create an isolated Git worktree at its frozen commit:

```bash
git worktree add ../wt_w15_v56 origin/feat/w15-v5.6-uoc-snoop
```
