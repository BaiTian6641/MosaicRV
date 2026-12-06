# 奇美拉可编程前端形式化审阅与交接

**交给 Gemini 4 Carbon。** 本地交接分支为 `codex/chimera-frontend-formal`，验证基线为 `b4816cfb9b14e1ae54504a04c6bcc3174bb3d88d`。本轮增加形式化资产、独立参考向量和结果归档。产品 RTL、现有 pack 及主工作树由原有开发者继续维护。

**结论。** 严格配置下的 LEB128 硬件原语、原生标量解码的若干完整编码族，以及短指令的队列推进有可复现的正面证据。标准 Wasm 配置在非法立即数和长指令上有可复现的反例。仓库内的通用 CISC 和固定长 RISC pack 均可服务各自定义的 ISA，现有模板与真实 x86-64、A64 在普通指令上已有语义冲突。使用这些 pack 对三款 Intel 处理器或 Cortex-A76 作二进制兼容性承诺，证据不足。

## 验证结果

| 检查 | 方法和覆盖范围 | 本轮结果 |
|---|---|---|
| 数学模型 | Lean 4.19.0，逐条检查全部具名定理依赖。包含字节窗口、CAM 有效前缀、严格 LEB 长度和状态、JALR 字段、pack 路由与反例 | 25 条定理成立。基础公理并集为 `propext`、`Classical.choice`、`Quot.sound` |
| RTL 安全性／功能性质 | 生产模块作为 DUT；1 个组合逻辑证明，7 个限定事务的有界断言任务 | 8 个通过。每个事务任务检查请求或预定截止状态；字节和边界参数的取值域见各 harness |
| 可达性 | 5 个 SBY cover 任务，目标包括接受、拒绝、模式不符、两种页大小、两种整数宽度及长指令停留 | 全部覆盖目标可达 |
| 开放的功能断言 | 实际 Wasm 硬件配置须拒绝非法整数；已接受 16 字节时队列须前移 16 | **2 个 FAIL**。均按明确断言位置归档；这是产品路径的待办 |
| 试验灵敏度 | 启用仓库已有的 ADDI/SRAI 解码突变、忽略模式匹配突变 | **2 个 FAIL**。对应断言均检出注入的变化 |
| 独立参考 | LLVM MC 组装 3 条 A64、2 条 x86；Node/V8 验证 8 个完整 Wasm 模块，对合法模块实际执行 | 5 个机器码一致。6 个合法模块返回预期结果，2 个非法模块在验证阶段被拒 |

SBY 共 **17 个任务**。有界深度、具体文件位置、求解结果、cover 步和输入摘要可从回执查到。Lean 模型映射了选定 RTL 方程；SBY 直接运行 SystemVerilog。两者之间尚缺整机逐步精化定理。参考引擎只承担独立观测，规范定义语义。[运行回执](receipts.json) · [全部 SBY 见证](witnesses.zip) · [Lean 源文件](ChimeraFrontend.lean)

## 四个目标的验收状态

### 原生 RISC-V 与 RVA23

生产核每个原生解码 lane 实例化 `mosaic_decoder`，长度来自取指或成组通路；A、浮点和向量等指令还有核心内的解码覆盖层。本轮对任意 32 位输入和替换的任意高半字证明：压缩指令解码对高半字不敏感。逐编码族证明 C.ADDI/C.NOP、C.LI、ADDI、JAL、JALR 的有关寄存器、写回使能和立即数；覆盖 JALR 的保留 funct3、全零半字及保留的 C.ADDIW x0。对 JALR，寄存器、12 位立即数及 8 种 funct3 均为符号输入。语义范围停在解码控制输出；JALR 目标地址清零、异常和提交需要后级验证。[解码 harness](native_decode.sv) · [生产解码器](../../rtl/core/mosaic_decoder.sv) · [核心内解码覆盖层](../../rtl/core/mosaic_core.sv)

Lean 枚举首半字低五位的 32 种分类。低五位全 1 属于长于 32 位的编码前缀，当前受审取指方程仍输出 4。对只实现 16/32 位指令的配置，应在取指、译码、退休链上验证适用的非法指令异常、EPC 和异常前无架构副作用；长度方程自身不能决定最终结果。独立的 Chimera v2.5 原生旁路在生产核心中接常量，原生指令走核心自己的路径。现有 P3 参考索引记录 60/60 条目与项目 host oracle 对齐，本轮未重新执行该套件。RVA23U64 和 RVA23S64 有各自的强制要求，后续应对照产品声明逐项验收。[取指实现](../../rtl/core/mosaic_fetch.sv) · [项目 P3 参考索引](../../results/reference/rva23_host_oracle_p3/result.json) · [RVA23 v1.0](https://docs.riscv.org/reference/rva23/v1.0/index.html)

### WebAssembly

| 对象 | 实测和含义 |
|---|---|
| 严格 LEB128 原语 | 通过实际配置口加载两字 ParseVM 程序，给出符号化的 128 位窗口、5 位有效字节数与 signed/unsigned、32/64 位选择。20 步有界检查包括决定、错误码、符号扩展、完整 64 位值、消费长度与单次完成。包含输入耗尽、最大字节继续位、末字节未用位和合法的非最短编码。单独的 Lean 定理涵盖任意有限字节列表的状态与长度 |
| 标准 benchmark 的实际 lowering | 读取仓库自己的 `lower_pack_with_std_fixes()`。硬件镜像有 178 行主 LUT，其中 135 行直接派发、43 行进 ParseVM，另有 32 行 CAM。对全部 135 个直接派发主键、任意模式键和有效长度，证明在单独配置选中行、其余表关闭的条件下，返回的长度和 6 位本地模板号符合该行；该测量不含发射、栈语义或退休 |
| 正常立即数与非法立即数 | 专用 lowering 的合法 padded i32 零和 i64 最小值通过真实 RTL。非法 `41 80 80 80 80 08` 被其 ParseVM 接受；`42` 后九个 `80` 再接 `01` 也有接受见证。独立引擎拒绝两个对应模块。专用硬件字选择了正确位宽，但关闭了严格末字节检查。若约定只执行预验证模块，必须给出可复核的装载前置条件 |
| 通用编译路径的另一处偏差 | 对同一 manifest，通用编译的 `p_sleb64` 字为 `0x2800b`。该指令的 width 字段为 10，而 RTL 的 LEB 宽度取自 `cond_mode[1]`。若将该字原样下发，合法立即数 `80 80 80 80 80 01`（值为 2³⁵）按五字节上限拒绝。此项证据来自编译器实际输出和 Lean 字段模型；专用 benchmark lowering 已另行生成 64 位模式 |
| 16 字节接口 | W4 的 8 字节 beat、32 字节队列及生产参数 ParseVM，装入真实 `fd_v128_const` CAM 行。两次按序返回数据后，`FD 0C` 被报告为 16 字节。实际核心连接取消费长度低 4 位，16 变成 0。SBY 在组合模型中复现队列 PC 原地、窗口仍有 16 字节。对独立取值 0–15 的消费接口，0 保持 PC，1–15 正确前移。完整 v2.5 状态机、ROB、退休不在这个组合模型内 |
| 长指令的语义后果 | 规范中的最短 `v128.const` 长 18 字节。两个有效模块的该指令前 16 字节完全相同；仅改变一个不可见的立即数字节，抽取 lane 3 分别得到 0 和 65536。标量 `br_table` 也可超过窗口：本轮构造的 16 和 17 字节版本都返回 7。加宽消费端口只能解决恰好 16 的推进，还需要跨窗状态或经过验证的辅助路径 |
| 跨页故障优先级 | 在 4 KiB 或 16 KiB 页的最后一个字节放入 `41`，下一页取指产生故障。真实队列保留一个字节、第二页 VA 和原因（12 或 20）。与生产接线相同的 `need_more_bytes=0` 下，`win_fault=0`；单独置需求信号时 `win_fault=1`。这是局部接口结果，访存、重试、最终 guest PC/EPC 和所取异常的优先级仍需顶层证明 |

仓库中的标准 CoreMark/Dhrystone Wasm 是有价值的回归样本；其驱动另行预解析函数、结构化控制流和分支表。把性能数据写入论文时应区分 benchmark 预处理、前端 RTL、后端模型及生产核的整机路径。[Wasm 硬件镜像生成](../../tools/chimera/emit_wasm_std_chimera_header.py) · [历史 benchmark 报告](../../results/reports/wave18b-chimera-v25-sub10-xor-inline-and-trimode-roadmap.md) · [SBY 严格 LEB](leb_window.sv) · [SBY pack](wasm_pack.sv) · [SBY 窗口](fetch_boundary.sv) · [独立参考向量](reference_vectors.py)

### x86-64

目标基线取 **Intel Processor N100、Core Ultra 3 105UL、Core Ultra 5 125H**。后两项是为消除产品族歧义而选的具体 SKU。三者的 ARK 均列 SSE4.1、SSE4.2、AVX2。Intel 64 长模式编码还取决于前缀、opcode map、ModR/M、SIB、位宽、立即数和位移。可见的软件功能集需结合 CPUID、OSXSAVE/XCR0 和选定执行环境确认。[N100](https://www.intel.com/content/www/us/en/products/sku/231803/intel-processor-n100-6m-cache-up-to-3-40-ghz/specifications.html) · [Ultra 3 105UL](https://www.intel.com/content/www/us/en/products/sku/239781/intel-core-ultra-3-processor-105ul-10m-cache-up-to-4-20-ghz/specifications.html) · [Ultra 5 125H](https://www.intel.com/content/www/us/en/products/sku/236848/intel-core-ultra-5-processor-125h-18m-cache-up-to-4-50-ghz/specifications.html)

编译后的通用变长 pack 含 23 项主派发、11 行 CAM、59 字 ParseVM、29 个模板。`90` 路由到 NOP 模板。LLVM 确认 `0F BD C1` 为 `BSR EAX,ECX`。在 ECX=1 时，BSR 写入 0；该 pack 的 CAM 选择 `T_CISC_CLZ`，声明的 64 位 `ALU_CLZ` 对同一个 1 得 63。该输入避开了 BSR 源为零时目的值未定义的问题。Lean 证明运算结果有别，脚本核对模板及 CAM；此处尚无生产核运行这段 x86 二进制的退休记录。一个主键可覆盖许多互异指令形式，主表条目数无法给出 Intel ISA 覆盖率。[CISC pack](../../tools/chimera/packs/cisc_varlen_reg_v2.json) · [Intel 指令手册](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sdm.html) · [Intel XED](https://intelxed.github.io/)

### AArch64

参照 **Cortex-A76 的 A64 执行状态、Armv8.2-A**。记录具体目标的 FP/Advanced SIMD、可选密码扩展及 ID 寄存器；A32/T32 属于另外的执行状态。当前通用固定长 pack 有 126 项主派发、0 行 CAM、73 字 ParseVM、126 个模板；`(word >> 24) & 255` 让低 24 位对初次主键选择没有影响。[固定长 pack](../../tools/chimera/packs/risc64_fixed32_v2.json) · [Cortex-A76 TRM](https://documentation-service.arm.com/static/5e81c5e8c07f701203ad0a9d#page=27)

| LLVM 核对的 A64 字 | 当前 manifest 路由 |
|---|---|
| `D503201F`，NOP | 主键 `D5` 直接选 `T_R64_BRK`，首操作是 `SYS_INTERCEPT` |
| `8B020020`，ADD X0,X1,X2 | 主键 `8B` 委派 ParseVM，声明模板 `T_R64_VFMACC`，首操作是向量浮点乘加 |
| `91000420`，ADD X0,X1,#1 | 主键 `91` 缺项，CAM 为空，根程序为 REJECT |

这里能确立三处真实编码与 manifest 的对应关系。要提出 A64 翻译覆盖率，需要在稳定的 A64 指令形式清单上测量，包括相同高字节但操作不同、保留编码、XZR/SP 的上下文、W 寄存器写回、NZCV 及访存次序。在任何完整性主张中，模板声明和实际退休均应分别提供证据。[Lean 路由与值证明](ChimeraFrontend.lean) · [核对编译输入](check_pack_fixtures.py)

## 配置可编程性与证明边界

Lean 对任意位宽证明：只要 CAM 的 mask 局限在已声明有效的前缀内，则改变不可见后缀不会改变该 CAM 比较。缺少这个条件时有数学反例。三份受审 manifest 的 CAM mask 超出声明长度的规则数均为零。RTL 直接对窗口位做遮罩比较，加载新 pack 应明确 mask 和取字段描述符可读取的范围。此项为配置协议的前置条件，未发现这三份 pack 已触发该 mask 反例。[ParseVM CAM](../../rtl/core/mosaic_chimera_parsevm.sv) · [随 pack 校验的 Lean 投影](check_pack_fixtures.py)

SBY 对严格 LEB 的事务使用裸 ParseVM 默认参数，两个入口直接由配置端口写入。另两套客体 harness 使用 W4 的 256 项程序、256 项 LUT、32 行 CAM 及紧凑 LUT 配置；按具体事务装入原始 lowering 的相关行，不执行整个签章装载、热切换、缓存和提交协议。默认程序预算、固定完成界、流控、模式、单 outstanding 请求与队列响应的约束须与各 harness 一起阅读。通用编译器清单的嵌入式 SHA/CRC 一致性校验与独立来源的软件签名认证是两个不同的保证。[产生硬件测试镜像](pack_image.py) · [可复现运行器](run.py)

## Gemini 4 Carbon 接手指令

1. **先复现两个开放断言。** 从交接分支创建实施分支，运行下方命令。检查完整见证，保留当前回执作修复前基线。修复后将相应 `expect fail` 改为正常断言，同步修改运行器期望；两个注入突变应继续被检出。
2. **优先闭合长指令和跨页合同。** 明确 `accept(length)`、`need_more`、`illegal` 和精确取指故障四种结果。验收须连起生产取指、v2.5、桥、ROB/提交，证明发射和 PC 只推进一次，异常前无部分寄存器或内存更新。覆盖 15/16/17/18 字节、任意对齐、两种页粒度、后页可执行/缺页、背压、重定向和热路径；可扩展的 `br_table` 还须给出总长度与资源上限协议。用两个同前缀异结果的 SIMD 例子防止丢掉末尾字节。
3. **统一 Wasm 编译与装载合同。** 对每个 LEB 入口保存可比对的硬件字、位宽、符号和严格属性。让两个 lowering 对 32/64 位、终止高位、截断、合法冗余编码给出一致的对外结果。若依赖模块预验证，把验证器、配置版本和可达性纳入产品路径及测试。再对控制栈、线性内存越界、trap 等接到架构状态。
4. **为 x86 和 A64 建立独立的标准 pack 或有明确边界的转译层。** 保留通用 pack 的原语义。先打通 NOP、整数 ALU、分支、载存的一条完整退休链。x86 逐步覆盖 REX/VEX、寻址、32 位零扩展、部分寄存器、RFLAGS、原子性及 TSO；A64 覆盖 SP/XZR、W/X、NZCV、异常、独占和 acquire/release，再扩展到 FP/Advanced SIMD。每条结果写明硬件直译、软件辅助、规范规定的陷阱或待实现。独立解码器可给长度/操作数；数值、内存和异常使用独立架构语义或已记录配置的目标平台。
5. **把原生 RVA23 接到真正的顶层精化检查。** 将 U64 和 S64 的强制项、可选项、产品开关、已有 P3 证据逐项对照，补上长前缀非法路径、扩展解码和异常提交。现有 host oracle 条目、SBY 性质、实机/仿真和未验证项应各自可追溯。
6. **按可复查的分母报告覆盖。** 冻结 Wasm Core 版本、Intel SKU/CPUID 清单、A76 的 ISA 配置、RVA23 版本；按指令形式（含位宽、寻址、前缀、特性）统计总数。分别报告能识别、能正确转译、能正确提交的数量，以及非法与不支持行为。另列应用动态加权覆盖、独立参考版本、随机种子与工作负载。只有模板数量、单条 NOP 或 benchmark 通过时，覆盖百分比留空。

## 复跑与证据

从本分支仓库根目录运行以下命令。需要 Python 3、Lean 4.19.0、SBY、Yosys、yosys-slang、Z3、带相应后端的 clang 和支持 Wasm SIMD 的 Node。运行器在系统临时目录新建结果目录，保存求解器日志、VCD、Yosys witness 和汇总。可用 `--out-root` 指定已存在的外部目录；本机自定义插件路径可通过 `YOSYS_SLANG_SO` 设置，Elan 缓存位于非默认位置时可传 `ELAN_HOME`。

```sh
python3 -B formal/chimera_frontend/run.py
```

单独检查数学模型与快照时，可运行：

```sh
python3 -B formal/chimera_frontend/check_pack_fixtures.py .
(cd formal/chimera_frontend && lean ChimeraFrontend.lean)
python3 -B formal/chimera_frontend/reference_vectors.py
```

[全套复跑脚本](run.py) · [工具版本、输入 SHA-256 与逐任务回执](receipts.json) · [归档的求解器见证](witnesses.zip)

## 规范与参考资料

[1] RISC-V International, *RVA23 Profiles*, v1.0, 2024. [规范](https://docs.riscv.org/reference/rva23/v1.0/index.html)

[2] RISC-V International, *The RISC-V Instruction Set Manual, Volume I*, RV32I/RV64I 与 C 章节. [整数指令](https://docs.riscv.org/reference/isa/unpriv/rv32.html) · [压缩指令](https://docs.riscv.org/reference/isa/unpriv/c-st-ext.html)

[3] A. Rossberg, ed., *WebAssembly Specification*, Release 2.0, WebAssembly Community Group, 2025. 参考二进制整数、向量立即数与控制指令文法。独立兼容性工作可对照官方测试套件。[固定版本规范](https://webassembly.github.io/spec/versions/core/WebAssembly-2.0.pdf) · [官方测试套件](https://github.com/WebAssembly/testsuite)

[4] Intel Corporation, *Intel 64 and IA-32 Architectures Software Developer’s Manual*, vol. 2, “BSR”; Intel, *X86 Encoder Decoder*. [SDM](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sdm.html) · [XED](https://intelxed.github.io/)

[5] Intel Corporation, *Processor N100, Core Ultra 3 Processor 105UL, and Core Ultra 5 Processor 125H*, product specifications. [N100](https://www.intel.com/content/www/us/en/products/sku/231803/intel-processor-n100-6m-cache-up-to-3-40-ghz/specifications.html) · [105UL](https://www.intel.com/content/www/us/en/products/sku/239781/intel-core-ultra-3-processor-105ul-10m-cache-up-to-4-20-ghz/specifications.html) · [125H](https://www.intel.com/content/www/us/en/products/sku/236848/intel-core-ultra-5-processor-125h-18m-cache-up-to-4-50-ghz/specifications.html)

[6] Arm Ltd., *Arm Cortex-A76 Core Technical Reference Manual*, r3p1, §A1.2. [技术手册](https://documentation-service.arm.com/static/5e81c5e8c07f701203ad0a9d#page=27)
