# 奇美拉可编程前端形式化与多 ISA 架构一致性闭环

**Track R6 闭环说明（基于 `codex/chimera-frontend-formal @ b731a583` 交接基线）。** 原始修复前交接分支 `codex/chimera-frontend-formal`（`b731a5837694ff0a3a338fbdc331f9425b38147f`）及修复前回执 [receipts_baseline_b731a583.json](receipts_baseline_b731a583.json) 原样保留；现有通用回归容器 [cisc_varlen_reg_v2.json](../../tools/chimera/packs/cisc_varlen_reg_v2.json)（`0x51251097`）与 [risc64_fixed32_v2.json](../../tools/chimera/packs/risc64_fixed32_v2.json)（`0xabbf6d2e`）逐字节保持不变；核心 RTL 全量满足 `R01 = 0`（零商业 ISA／厂商／标志／寄存器命名）及 `0 $dlatch / 0 $div / 0 $mod`。

## 1. 修复前后形式化与整机退休总览

| 维度 | 修复前基线（`b731a583`） | 闭环后当前结果 |
|---|---|---|
| 数学证明（Lean 4.19.0） | 25 条具名定理，`0 sorry` | **38 条具名定理**，`0 sorry`；公理并集仅 `propext`、`Classical.choice`、`Quot.sound` |
| RTL SBY 套件与任务 | 4 个套件、17 个任务（2 个开放一致性 FAIL + 2 个突变 FAIL） | **5 个套件、33 个任务：31 个 PASS + 2 个灵敏度突变 FAIL（检出），0 个开放一致性失败** |
| 原开放断言闭环 | `wasm_pack.strict_conformance` FAIL、`fetch_boundary.fd_advance` FAIL | **两者均转为正常 PASS 回归断言并通过**；`native_decode.mutation` 与 `wasm_pack.mode_mutation` 继续检出（FAIL） |
| 独立外部参考核对 | 8 个 Wasm 模块（Node/V8）、5 条 x86/A64 指令（LLVM MC） | **10 个 Wasm 模块（Node/V8：8 合法执行 + 2 非法拒收）+ 14 条 x86-64／A64 机器码（`clang` LLVM MC 逐字节一致）** |
| 生产顶层整机退休验证 | 尚缺顶层连接生产取指、v2.5、桥与 ROB／提交的端到端退休记录 | `Vw4_chimera_mpu_top`（`SKU=W4_STD_PROD`）**5 大套件 86/86 项断言全通过（`errors=0`）** |

证据入口：[闭环回执](receipts.json) | [基线回执](receipts_baseline_b731a583.json) | [全部 SBY 见证](witnesses.zip) | [Lean 源码](ChimeraFrontend.lean) | [顶层退休测试台](../../archive/sim_prototypes/tb_w24_chimera_frontend_conformance.cpp) | [分母化覆盖账本](../../archive/results_history/reports/w24_chimera_frontend_formal_and_isa_conformance.json)

## 2. 六项交接指令与架构补丁闭环明细

### 2.1 开放断言闭环与突变灵敏度保持
1. **`wasm_pack.strict_conformance`（PASS）：** 统一 [pack_compiler.py](../../tools/chimera/pack_compiler.py)（修复 `p_sleb64` `0x2800b -> 0x72800b` `cond_mode` 位宽编码并持久化 `leb_entries` 元数据）、[wasm_benchmarks.py](../../tools/chimera/wasm_benchmarks.py) 与 [emit_wasm_std_chimera_header.py](../../tools/chimera/emit_wasm_std_chimera_header.py)，启用硬件严格末字节未用位与继续位检查。合法冗余编码（`41 80 80 80 80 00`、`42 80 80 80 80 80 01 = 2^35`、`42` + 9×`80` + `7F = INT64_MIN`）全部通过；非法 `41 80 80 80 80 08` 与 `42` + 9×`80` + `01` 在 SBY 与顶层核均精确触发 `mcause=2` 且无寄存器／内存副作用。
2. **`fetch_boundary.fd_advance`（PASS）：** 将消费字节接口由 4 位扩展至 5 位（`0..16`，`consume_len_i` / `fetch_consumed_bytes_o`），消除 `16 -> 0` 截断停滞；16 字节窗口消费精确推进 `pc == start_pc + 16`。

### 2.2 四路前端合同、15..18 字节流式续传与跨页精确异常
- **四路显式结果合同：** `accept(total_length)` | `need_more` | `illegal (mcause=2)` | `precise_fetch_fault (mcause=12|20)`。
- **真实需求驱动跨页故障（`need_more_bytes`）：** `mosaic_core.sv` 将 `u_cvm_fe.need_more_bytes_o` 实接至 `u_cvm_fetch.need_more_bytes_i`，满足 `win_fault = first_beat_fault || (tail_fault && need_more_bytes)`。前页可完整容纳的 18 字节 `v128.const` 紧邻未映射后页边界时抑制伪缺页异常并正常退休。
- **`R01`-clean 跨窗多块流式续传（上限 `MAX_STREAM_BYTES = 64`）：** `mosaic_chimera_parsevm.sv`、`mosaic_chimera_v2_fe.sv` 与 `mosaic_chimera_v25_fe.sv` 实现块间状态保持与精确 `in_progress_pc` 跟踪：
  - 同前 16 字节前缀的两个 18 字节 `v128.const` 模块（仅第 17 字节为 `00` vs `01`）抽取 `lane 3` 分别精确退休 `0` 与 `65536`；
  - `16B` 与 `17B` 标量 `br_table` 均精确退休 `7`；
  - 覆盖 `4 KiB` 与 `16 KiB` 两种 Sv48 页粒度、偶／奇任意字节对齐（含 `0xFFD`／`0x3FFD` 奇地址跨页）、后页未映射首拍精确 `mcause=12`（零部分写回）→ M 态按需建页 `sfence.vma` 重试 → 总线背压下一次发射与精确 PC 前移。

### 2.3 原生 RISC-V RVA23 顶层精化与 `P0-7` 前端一致性闭环
- **`>32b` 指令长度前缀（`bits[4:0] == 5'b11111`）：** Lean 定理、SBY 全符号证明与顶层 `4 KiB`/`16 KiB` 实测（`0x0000001F`、`0x1234567F`、`0xFFFFFFFF`）一致确认精确触发 `mcause=2`、`mepc` 精确等于故障指令地址、零 GPR／内存副作用；奇数目标地址 `JALR` 精确清零最低位（`(rs1 + imm) & ~1`）并写回 `pc + 4`。RVA23 `M01..M60` 强制条款逐项追溯至 `results/reference/rva23_host_oracle_p3/result.json`（`60/60 MATCH`）。
- **`P0-7` 外部监听与同 ASID `sfence.vma` 重映射失效：** `mosaic_core.sv`（`g_chimera_vm_fetch`）将外部物理写监听（`ext_write_valid`、`loc_snoop_all_i`）及页表／地址空间变更（`tlb_sfence_valid`、`tlb_hfence_vvma_valid`、`tlb_hfence_gvma_valid`、`tlb_satp_write`、`csr_v`/`vsatp`/`hgatp` 切换、`csr_pmp_or_sec_we_c`、`icache_flush`）接入 `u_cvm_fetch` 与 `u_cvm_fe`（含 `Chimera-DuC` 与 `i_uop_cache`）。Suite 5 实测通过：
  - **`P0-7a`（外部监听，零 `fence.i`／零 `sfence.vma`）：** 覆盖按物理页定向监听、全局广播监听及 U 态热循环零陷入在线改写，Pass 1 退休 `101` 后改写同址机器码立即退休 `199`；
  - **`P0-7b`（同 `ASID=1`、`mode_key=0x0B` 物理页重映射 + `sfence.vma`，零 `fence.i`）：** `4 KiB` 与 `16 KiB` 页粒度下将 `VA=0x40000` 由 `PA0` 重映射至 `PA1`，退休值由 `101` 精确切换至 `177`。

### 2.4 标准对齐专用 Pack（现代 x86-64 与 ARMv8.2-A A64）及 `VLEN ∈ {128, 256, 512}` 矩阵
- **现代 x86-64（[x86_64_modern_v1.json](../../tools/chimera/packs/x86_64_modern_v1.json)，锚定 AMD Zen 3+ 及 Intel N100 / Core Ultra 3 105UL / Core Ultra 5 125H）：**
  - 修复交接审计冲突：`90 -> NOP`；`0F BD C1`（`BSR EAX, ECX`，`ECX=1`）硬件直译 `31 ^ clz32(1) == 0`（绝非 64 位 `63`），Lean、SBY `abc bmc3` 与顶层退休三重验证一致；
  - 顶层端到端退休验证：32 位写回高 32 位清零（`ADD EAX, ECX`）、部分寄存器 `MOV AL, imm8`（`SW_ASSIST` 保留 `RAX[63:8]`）、REX 64 位 ALU、ModR/M+SIB+disp8 访存、`LEA`、`RFLAGS`（`aux6`）+ `Jcc`/`CMOVE`、`LOCK XADD` 与隐式加锁 `XCHG`（`Ztso=1`）、VEX `VMOVDQU`/`VPADDD`/`VPSUBD`/`VPMULLD`、`SYSCALL`、以及目标微架构不具备的 AVX-512 `EVEX (0x62)` 与 `VAES` 精确触发 `mcause=2`。
- **ARMv8.2-A A64（[aarch64_v82a_v1.json](../../tools/chimera/packs/aarch64_v82a_v1.json)，锚定 Cortex-A76 A64 执行态）：**
  - 修复全部三处交接审计冲突：`D503201F`（`NOP`，零异常）、`8B020020`（`ADD X0, X1, X2` 64 位整数加）、`91000420`（`ADD X0, X1, #1` 立即数加）；
  - 顶层端到端退休验证（`16 KiB` 页粒度 + `PMLEN=16` TBI）：编码 `31` 按指令上下文严格区分 `SP`（`ADD SP`、`STR/LDR [SP]`、`CMP SP`）与 `XZR`（`STR XZR`、`ADD Rd, XZR, Rm`），`W` 寄存器 32 位零扩展，`NZCV`（`aux6`）+ `B.cond`/`CBZ`/`CBNZ`/`CSEL`，`STLR`/`LDAR` 与 LSE `CAS`（`Zacas`），`STLXR` `SW_ASSIST`，AdvSIMD 128 位 `LDR Q`/`ADD.4S`/`STR Q`，`SVC #0`，及未实现 `UDOT` 精确 `mcause=2`。
- **`VLEN ∈ {128, 256, 512}` 向量分层声明：**
  - `VLEN=128`（当前 `W4_STD_PROD` 硬件实测）：Wasm `simd128`、A64 `AdvSIMD 128b`、x86 `SSE 128b` 1:1 直映 RVV `v0..v15 (LMUL=1)`；`AVX2 256b` 采用 `LMUL=2` 偶寄存器对或 2×128b 拆分；
  - `VLEN=256`（55nm 目标选配层）：`AVX2 256b` `YMM0..YMM15 -> v0..v15 (LMUL=1)` 单拍 1:1 直映（依赖 `CORE_VLEN=256` 与 55nm 物理宏单元闭环）；`AVX-512 EVEX` 在所选 Zen 3+／N100／105UL／125H 目标上均不存在，统一精确陷阱 `mcause=2`；
  - `VLEN=512`：仅作为原生 RVV 1.0 RTL／形式化参数化档位，不对上述 x86／A64 目标声明 AVX-512。

## 3. 诚实边界与分母化覆盖原则
- **严禁以模板数充当完整商业 ISA 覆盖百分比：** 对 RVA23 报告 `60/60 (100.0%)` 强制 profile 条款；对 Wasm Core 2.0（452 条二进制指令基准）分别报告识别数与整机退休验证数，`full_spec_retired_coverage_pct` 置 `null`；对 x86-64 与 ARMv8.2-A A64 因完整 XED／Arm XML 指令形式全集未穷举，精确报告已实现模板数、硬件直译数、`SW_ASSIST` 数、`SPEC_TRAP` 数与整机退休验证数，`coverage_pct` 严格置 `null`。
- **容器 ABI 边界：** `aarch64_v82a_v1` 硬件直映 `X0..X27` 及上下文相关的 `31`（`SP -> x31` / `XZR -> x0`），`X28..X30` 供容器运行时与条件选择暂存保留；Wasm 预解析驱动与原始字节流硬件严格译码边界已在账本中单列披露。

## 4. 一键复跑命令

```sh
source scripts/fast_verify_env.sh multi
YOSYS_SLANG_SO="$HOME/mosaic-ref/eda/yosys-slang/build/slang.so" python3 -B formal/chimera_frontend/run.py --jobs 3
python3 -B tools/chimera/multi_isa_packs.py --self-test
python3 -B tools/chimera/isa_oracles.py --check-r01
```
