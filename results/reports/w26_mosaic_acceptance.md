# Wave 26 · 奇美拉前端、两级 L0 与 Mosaic 融核验收

> **后续验收 · 2026-12-11**　[W8 恢复修复、双 hart 回归及更正后的 PMU](w26_w8_recovery.md)已在 `66da8b19` 完成。中间空洞在整核上可达。本文保留原版与首个候选的历史结论，以下命令要重现原版故障时请使用 `--model w8_pre`。

2026-12-11 · `codex/w26-final-polish` · 输入提交 `0dd00617f6fdf5cf7bb075fb0b8ab0b369ab0b54`。本文增补 [Carbon 二审](w26_carbon_redteam_audit_and_next_plan.md)，沿用其中的集群与物理结论。W1.5 由另一条工作线推进。所有候选都在隔离目录验证，本次未修改产品 RTL。

**结论是保留 W4 融核与可编程前端，W8 默认融合暂缓放行。** 现有 W8 在一次合法的分支恢复中覆盖了未完成的 load。即使使用实验候选恢复运行，五项计时中也只有两项快于本 Pod 的单片模式。把更多工作送给另一片，能显著提高活动率，也能把 CoreMark 拖得更慢。

| 验收对象 | 判定 | 决定下一步的证据 |
|---|---|---|
| W4 独立核 Chimera-Omni + 核心 Tile-L0 | 指定用例可行 | 两种行为模型与一套厂商 SRAM 模型各 107 项通过。16 个 pack 激活。代码布局可使 DuC 由有效变成几乎完全失效。 |
| W8 可编程前端 + 两片后端 | 尚未端到端打通 | 能展开顶层。Pod 未转接外部装包口，影子 bank 参数切换不改变生成模型，8 路填充有宽度问题。 |
| W4 Pod，2×W2 ⇄ 1×W4 | 适合有选择地融合 | ILP4 单任务计时周期减少 34.46%，FP/向量反而增加 12.06%。两份独立任务同时就绪时，实测双片并行更合算。 |
| W8 Pod，2×W4 ⇄ 1×W8 | **P0，原版不通过** | 默认 steering、Pod L0 开、DMEM 延迟 18 拍，ILP4 到 150 万拍仍未完成。仅改变 LQ 恢复指针后跑完。 |
| Pod L0 | 维持可旁路，暂不扩容 | 四个可配对的 W8 用例中，两项减少周期、两项增加周期。命中、外部总线读数和计时需分别看。 |
| 频率、能耗与暗硅 | 尚无整核签核依据 | 本次计数反映执行事件。缺少同网表、同工作量下的时钟活动、漏电、动态功耗、稳态频率和温度。 |

[机器可读收据](w26_mosaic_acceptance.json)含输入摘要、每项原始计数、失败现场、候选和对照。[复跑入口](../../scripts/run_w26_mosaic_acceptance.py)只写入新建的 `build/w26_review_*`。末节给出复跑命令及各 worker 的交付标准。

## 1. P0 · W8 在哪里丢掉了一条 load

### 复现与归因

固定 W8 P2 资源，C0 跑原生 RV64 ILP4 矩阵内核，C1 为 donor。关共享 crossbar 和 peer snoop，私有 RAM 接口始终可接收请求，数据延迟固定。一次普通 profiler、一次带对齐计数器的完整重跑均到 `1,500,000` 拍退出 1，`tohost=0`，`commit_ctr=52174`，架构 PC 都是 `0x800051a6`。反汇编是 `ff87b583  ld a1,-8(a5)`。独立的短监视器和交接脚本复现了同一首错。

| 边沿或阶段 | 直接观测 | 含义 |
|---|---|---|
| 40,082 之前 | LQ32，head=4、tail=31、count=27，valid=`0x7ffffff0`。ROB 头 111，恢复点 35，保留距离 <53。槽 4 的 ROB=109，距离 126，ctrl=`0xd0`。 | 槽 4 已发射、完成且送出结果。按环形 ROB 距离落在保留窗以外。槽 5 距离 1，槽 25 距离 48，槽 26 距离 53。 |
| 40,082 分支局部清空 | 无全清、无弹出、无分配。实际保留 `0x03ffffe0`，即 **5–25**。硬件却写 head=4、tail=25、count=21。 | 从旧头数 21 个位置应为 `0x01fffff0`。此时 popcount 仍等于 count，仅检查数量会漏报。正确边界为 head=5、tail=26。 |
| 40,090 双分配 | 槽 25 仍有效，分配从 25 开始。valid 变 `0x07ffffe0`，22 个有效位，count 升到 23。 | 旧槽 25 尚未发射，保存 ROB **31 / gen 186**。停滞快照里该槽已成 **40 / gen 234**。ROB 头恰为 31 / 186，单 uop、closed=1、done=0，PC 页内偏移 `0x1a6`。 |
| 40,361 / 44,201 / 56,489 | 无提交计数 256 / 4,096 / 16,384。总线累计读 4,776、写 680，无变化。LQ 报满 32，valid=`0xffffffef`，头 4 无效。ROB 占用 104。 | Pod L0 为 IDLE，下游在途 0，两个 L1D bank 均无有效 MSHR，内存模型无待返响应。等待的 load 已失去队列条目。 |

[队列分配和恢复](../../rtl/core/mosaic_load_queue.sv#L2119)按 ROB 年龄逐槽保留，却用旧头和保留数量重建尾指针。它隐含了“幸存者从旧头开始”的条件。[分支恢复接入](../../rtl/core/mosaic_core.sv#L25087)传入当前 ROB 头与应保留数量。[乱序写回和顺序弹出](../../rtl/core/mosaic_load_queue.sv#L1983)使 LQ 与 ROB 的前进可以错开。此次直接观察到旧头被删除、其后仍有幸存者。Pod L0 和 steering 改变了到达该状态的时序，现场没有证据把根因归给 L0 数据错误。

这条故障单独登记为 **LQ 恢复丢项**。Carbon 的 P0-CORE-02 追踪跨退休的 store 转发来源。这里没有观察到错误值退休。此前 C8 验证的是 MoXOR-L2 写回失败后的第二条脏行，路径也不同。

### 隔离候选及边界

[候选差异](w26_mosaic_lq_candidate.patch)复用 `lq_pick_first_circ`，从旧头沿环找首个幸存槽，非空时以它为新头，尾为新头加保留数取模。空队列保留旧头。候选和原版各有 100 个编译 RTL/头文件输入，仅 `mosaic_load_queue.sv` 的摘要改变。原版 `b79db8ca3027…`，候选 `d4ff9fe8dd0e…`。

| DMEM 延迟 | W8 原版 FUSED | 仅调整 LQ 指针 | 两者是否观察到队列空洞 |
|---:|---:|---:|---|
| 17 | 15,334 | 15,334 | 均无 |
| 18 | **超时** | **15,467** | 仅原版，第 40,082 拍 |
| 19 | 15,413 | 15,413 | 均无 |
| 24 | 15,370 | 15,370 | 均无 |

同为 18 拍，原版切 SPLIT、FUSED 关闭 donor、FUSED 关闭 Pod L0、FUSED 改 steering=0 均完成，依次为 16,144、16,144、15,383、14,919 拍。各通过项计时指令数 46,706，Spike 四字签名一致。候选其余四项与原来各自独立跑出的周期、事件直方图和采集的 PMU 字段相同。超时样本不参与平均或者加速比计算。

**候选只解决了已观察到的连续幸存区间。** 从 RTL 抽取优先编码器、计数和环形加法，用 Verilator 遍历 LQ32 的旧头、旧长度、跳过前缀长度及保留长度，共 209,440 个参数组合，空集合可重复。旧公式有 174,592 组重建不符，候选为 0。这个数字不代表实际故障概率。若保留位图是 `0b0101`，候选将重建为 `0b0011`。这是构造的数学反例，可达性待证。此处未做 LQ 的 SBY 归纳。

合入要求如下。

1. 每拍断言 `count == popcount(valid)`、`tail == (head + count) mod N`、`valid == circular_span(head,count)`。分配只可写入空槽或同拍合法释放的槽。两个分配槽互异。满环、空环需区分。
2. 按 `hart / ROB index / generation / uop` 维护独立身份，在分支恢复前后核对保留、清除、迟到响应、双发双回、双弹出和回绕。每个未完成的保留请求必须有唯一归宿。分别覆盖取模距离与代次变化。
3. 证明保留集始终是旧顺序中的一个连续段。若不成立，必须支持空洞或按序重建并同步在途索引。禁止用清空所有幸存项、延长 watchdog 或关 L0 掩盖丢项。
4. 在明确的内存响应公平性条件下验证最终提交或精确异常。重复 DMEM 扫描，加入返回抖动、背压及共享路径，检查新增优先编码器到 head/tail 的静态时序。保留本次原版失败输入作为负控。

## 2. 奇美拉前端验收

### W4 跑通的部分

`w4_chimera_mpu_top`、W4_STD_PROD、VLEN128、`TB_MAINLINE_MODE`。同一套 [Omni 主线用例](../../sim/tb/tb_w25_chimera_omni_real_workloads.cpp#L2180)运行三份独立构建。生成 15 个硬件 pack 头及 Wasm 头，复用已有的 5 个工作负载头并记录 SHA-256。原生 ELF 重建并用 Spike 校验。收据 `chimera` 保留各用例名称、执行路径和两档周期。

| 模型 | 核心 Tile-L0 | 检查 | 原生 ELF 周期 / minstret | 结论 |
|---|---|---:|---:|---|
| 行为 SRAM | 关 | 107 / 107 | 11,431 / 27,538 | 基线 |
| 行为 SRAM | 开 | 107 / 107 | 11,431 / 27,538 | Lua 循环 1,733 → 1,712，JS 循环 1,692 → 1,671 |
| ICsprout55 厂商 SRAM，`--timing` | 开 | 107 / 107 | 11,431 / 27,538 | 逐字段比较整个结果 JSON 与行为版开 L0 相同 |

- 16 组装载检查核对了激活状态和 hash。17 条主记录对应 2 个原生、4 个 canonical hardware pack、10 个操作数齐备的 live pack 及 1 个预加和的合成 P4 循环。另有 12 个 ILP4 对照、10 个 P4 报文、3 个 deopt 和 7 个 DuC 消融组。它们是同一套检查内的不同记录，不能叠加为独立套件数。未认证完整 ISA、操作系统、整套 JVM、Python、Node 或商用 ABI。
- 三个 deopt 用例都观察到预期 `scause=22`、对应 stval 和 sepc，较老指令完成，受测的年轻 store 未可见。AVX 的 `VEX.L=0` 是向量长度编码，不能据此判断数据 L0。已有装包、取指和异常恢复的待验收项仍见 [Carbon 第四节](w26_carbon_redteam_audit_and_next_plan.md)。
- [厂商实现选择](../../rtl/core/mosaic_core.sv#L33460)还改变模板压缩参数。相同输出提高了这批激励的可信度。厂商模型使用独立的事件推进适配器，经每次求值后推进 300 个仿真时间单位，覆盖模型中的延时事件。尚缺布局后全时序仿真、跨工艺角和真实时钟频率证据。

### DuC 的确定收益和布局风险

固定 AArch64 点积，N=128，结果均为 129,856。`guest_cycles` 只覆盖 guest 片段，不能当作程序装载、pack 写入、切换、故障恢复及退出在内的端到端时间。普通组的 `warm_cycles` 表示较长循环，B 仍从冷 DuC 开始，C 才在同一 DUT 上先执行 N=4 预热。[计数来源](../../sim/tb/tb_w25_chimera_omni_real_workloads.cpp#L1043)分别为 hit fire、未命中探测以及 fill commit。

| A64 单循环 | Guest 拍 | hit / miss / fill | 解释 |
|---|---:|---:|---|
| A · DuC 关 | 64,833 | 0 / 128 / 0 | 每轮走冷翻译路径 |
| B · DuC 开，冷启动 | 1,588 | 396 / 2 / 3 | 相对 A 为 40.83×，同期原生循环 1,103 拍，B 比原生多 44.0% |
| C · N=4 预热后 | 1,051 | 399 / 1 / 0 | 预热成本未计入，仍有 1 次 miss。原注释的“100%”不宜作为命中率 |
| E1 / E2 / E3 | 1,051 / 1,549 / 1,576 | fill 为 0 / 3 / 2 | 分别为 bank 切换、全失效、ASID 1→2→1 后的片段 |

**补做了五块跳转循环的同布局开关对照。** 原 D 组增加了跳转，不能直接拿大循环 A/B 的拍数做它的基线。以下四次均退休 1,920 个 uop。保持五段运算、顺序、分支目标关系和每段所在页不变，第二种布局让第 i 段的页内代码偏移增加 `0x24 × i`，同步改分支位移。每个组合重建相同初始 RAM。

| 五段代码布局 | 关闭 DuC | 开启 DuC | 开启时 hit / miss / fill |
|---|---:|---:|---:|
| 原始相隔 1 MiB，相同低 20 位 | 98,421 | 98,425 | 0 / 641 / 895 |
| 页内位置错开 | 98,421 | 20,018 | 889 / 9 / 7 |

只改变布局，DuC 开启时相差 **4.92×**。两个关闭组完全相同。这个对照支持 [组索引冲突](../../rtl/core/mosaic_chimera_uop_cache.sv#L302)会使这个循环反复重译。错开后仍有多段跳转的供给成本。优先让代码生成器统计热点入口的组分布，用填充、重排和分支直连试验降低冲突。再比较混入高 PC 位、少量 victim 条目、按重复命中准入三种做法。记录每千条 guest 指令的翻译拍、重复填充、有效 uop、重定向、代码尺寸和每任务能耗，防止以更长的命中路径换局部数字。

### W8 接入阻断项

1. **装包链路不完整。** [独立 W4 顶层](../../products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv#L870)连接外部 `chimera_cfg_*`。Pod 的 [C0](../../rtl/core/mosaic_fused_dualcore.sv#L2848) 和 [C1](../../rtl/core/mosaic_fused_dualcore.sv#L3310)传入功能使能，未转接这组输入。[核端默认 valid 为 0](../../rtl/core/mosaic_core.sv#L1037)，[FE 直接取它](../../rtl/core/mosaic_core.sv#L33494)。因此只把 `ENABLE_CHIMERA_VM_FETCH` 改成 1 尚不能复用这次 W4 外部装包流程。需要明确 SPLIT 每 hart 的装载归属、FUSED 单一生效点、切换前排空和 DCLS 同步完成条件。
2. **参数未落地。** 打开 VM fetch、核心 Tile-L0 与默认 Omni，以 W8 P2 资源分别对 `COLD_SHADOW_BANK_EN=0/1` 执行 `verilator --cc`。两个变体各生成 485 个 C++ 和头文件，逐文件差异 0。[双核包装](../../rtl/core/mosaic_fused_dualcore.sv#L2826)只把参数接到 unused 汇总，[FE 默认值](../../rtl/core/mosaic_chimera_v25_fe.sv#L71)另取 `!CHIMERA_NANO_EN`。应端到端贯通该参数，或者明确拒绝不支持的组合。用实际双包切换和宏数量差异验收。本项仅为展开和生成代码对照。
3. **8 路 DuC 填充存在确定的位宽错误。** [核心将译码宽度送入 CVM](../../rtl/core/mosaic_core.sv#L32358)。[自动填充计数](../../rtl/core/mosaic_chimera_v25_fe.sv#L1637)为 3 位，`3'(EMIT_W)` 在 8 路时截为 0。[小于比较](../../rtl/core/mosaic_chimera_v25_fe.sv#L1842)恒假，[两个大于等于比较](../../rtl/core/mosaic_chimera_v25_fe.sv#L1960)恒真，若干槽号只取低两位。每份展开均报 FE 的 15 个 WIDTHEXPAND 和 3 个 UNSIGNED。需要先决定按 4 路分拍填充还是全链路支持 8 路，联动修改存储格式、首末标记、计数、跨拍宏与反压。尚未在 W8 Pod 上完成真实装包执行。
4. **桥接模块的可选元数据端口实测失败。** 使用 `MOSAIC_CHIMERA_V25_EXT_PORTS`，每条 ALU uop 自成一条宏，枚举所有 valid 掩码。W4 16/16 正确。W8 的 count 和压紧后 PC 顺序 256/256 正确，但 **93/256** 个掩码丢失宏首尾标记。8 个有效时 first/last 应为 `ff`，实得 `0f`。将 [桥接中的 12 处](../../rtl/core/mosaic_chimera_uop_bridge.sv#L865) `cnt_v[1:0]` 在隔离副本改成完整整数索引后，W4 16/16、W8 256/256。[当前整核实例](../../rtl/core/mosaic_core.sv#L33893)未消费这组可选输出。该负例仅判定桥接接口，不能据此宣称整核发生错误退休，也没有覆盖上一项的自动填充逻辑。

**推荐的第一条集成路径**是先固定已经验证过的 4 路 guest 输出和独立 native 宽度，在有明确握手的队列里保存 guest 宏身份、长度及异常边界。只有同一上下文、完整的宏才可合并供给宽后端。先验证每拍供给不足是否真的限制退休，再决定加宽冷翻译或 DuC。当前实现没有证明这种分拍接入已可用。

## 3. 两级 L0 分开验收

| 类别 | 实际位置和配置 | 实测与未决问题 |
|---|---|---|
| 核心 Tile-L0 | [独立 W4 的快速 load 路径](../../rtl/core/mosaic_core.sv#L30914)，64 组 × 4 路 × 64 B，16 KiB，4 bank、16 个 128 位切片宏。接收 L1D 填充及提交 store 更新。 | 单独开关对前述原生 ELF 无周期差，两个 VM 小循环略有收益。还需跨工作集、失效频率、读写比和快路径资格统计。 |
| Pod Tile-L0 | [核的外发 D 口适配器](../../rtl/core/mosaic_fused_dualcore.sv#L3983)，在这次启用 L1D 的路径上位于其下游。W4 两 bank 合计 8 KiB，W8 合计 16 KiB。 | 需可缓存读、适配器空闲、无下游在途、无冲突失效等。写入及 snoop 可以取消填充。命中率只描述被接纳的探测，不能当作全部 load 的命中率。 |
| Chimera DuC | guest 翻译后的微操作缓存 | 计数对象为 guest 供给。不能与前两类数据命中数相加。 |

原 [16 宏回归脚本](../../products/w4_chimera_mpu/pnr/icsprout55_w4_prod/run_prod_tile_l0_16macro_sim.sh#L65)在当前顶层遇到 4 个 `MODMISSING`。emit、ParseVM、CAM 和 uop cache 包装共用 [一份源文件](../../products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv)，按模块名搜索未找到。补入这份依赖后，五族厂商模型与行为模型的三组结果逐字段一致。

| 独立核回归 | 周期 | 提交 | L0 命中 / 失效 |
|---|---:|---:|---:|
| 读写、更新、驱逐、AMO、snoop 内核 | 1,766 | 2,874 | 630 / 4 |
| 同内核 `cache_en=0` | 2,042 | 2,890 | 0 / 0 |
| 固定 CoreMark ELF 到结束 | 166,714 | 380,578 | 4,218 / 1 |

旁路组同时改变缓存使能和程序路径，不能将两行之差归给 Tile-L0。CoreMark 这里是独立核的整段运行，后面的 Pod 表是计时区。原脚本所写 116 只覆盖 16+20+80 个缓存宏，不能作为带当前前端的全芯片清单。厂商模型功能对照不等于芯片实测或 STA。

## 4. 同一 Pod 切换模式，实际得到了什么

### 测量合同

- 固定输入来自 [现有 profiler](../../sim/tb/tb_w25_5_perf_profiler.cpp#L867)。W4 Pod 是两个有效宽度 2 的片，W8 Pod 是两个有效宽度 4 的片。两者的 `SPLIT` 单任务只在 C0 上运行。`fused_off` 进入融合状态但关闭 donor 执行，实测有效宽度分别回到 2、4。[分配处](../../rtl/core/mosaic_core.sv#L18050)同时将 ROB 可用额度限制到一半。[PMU 宽度](../../rtl/core/mosaic_core.sv#L25726)随之变化。打开 donor 测到的收益包含窗口、分配和跨片执行多项变化。
- W4 的生成包为 W4_STD_PROD，ROB128、PRF160、2×16 IQ、LQ32/SQ24，L1I/D 各 64 KiB、MSHR 配置 4。W8 为旧报告 P2 资源，ROB128、PRF192、4×16 IQ、LQ32/SQ24，L1I/D 各 32 KiB、MSHR 配置 8。两个顶层均开 RVV 和 TMA，关闭 VM fetch 与核心 Tile-L0。`POD_STEER_MODE=1`，bias 默认 2。不同 Pod 列之间不构成纯宽度消融。
- W8 使用 `W8_POD_F2` 生成几何，`cl_hw_hash=0x22cf8f4187ffe2d3`。本次直接仿真 [W8 顶层](../../products/w4_chimera_mpu/rtl/w8_pod_top.sv#L55)，保留 `ENABLE_W22_CSRS / ENABLE_AUX6_RENAME` 默认 1，而清单在 VM=0 时两项为 0。W4 的独立核 SKU 身份也未编码所有 Pod 覆盖参数。**不得将表内数字标作 AWS F2 卡、CL、集群或硅片实测。**
- DMEM 固定 18 拍，五项分别退休 307,435、109,820、46,706、23,122、299,328 条计时指令。前两项和最后两项对照仓内固定四字签名。ILP4 每次重建并调用 Spike。额外核对 46 份 ILP4 文件，原始 ELF 摘要不同，但按 [FlatRam 装载规则](../../sim/tb/tb_w25_5_perf_profiler.cpp#L185)构造后，2 MiB RAM 的 SHA-256 只有一种，签名也相同。
- 以下均为程序计时区周期，越低越好。加速比是同列硬件 `SPLIT 单任务周期 / FUSED 单任务周期`。单次确定性仿真给出该输入的确切差值，不能由此估计其他输入的收益分布。

### 性能表

| Pod / 负载 | SPLIT 单任务 | FUSED 关 donor | FUSED 默认 | FUSED 关 Pod L0 | FUSED steering=0 | FUSED 仅改 LQ | 默认加速比 |
|---|---:|---:|---:|---:|---:|---:|---:|
| W4 CoreMark | 167,558 | 167,558 | 144,579 | 144,354 | 未测 | 未测 | 1.159× |
| W4 Dhrystone | 61,503 | 61,503 | 49,859 | 49,859 | 未测 | 未测 | 1.234× |
| W4 ILP4 | 23,909 | 23,909 | 15,671 | 15,715 | 未测 | 未测 | 1.526× |
| W4 FP / 向量 | 25,248 | 25,248 | 28,292 | 28,260 | 未测 | 未测 | 0.892× |
| W4 stress | 297,944 | 297,976 | 293,977 | 293,554 | 未测 | 未测 | 1.013× |
| W8 CoreMark | 138,867 | 138,867 | 144,337 | 144,357 | 151,169 | 144,337 | 0.962× |
| W8 Dhrystone | 49,298 | 49,298 | 49,187 | 49,186 | 49,908 | 49,187 | 1.002× |
| W8 ILP4 | 16,144 | 16,144 | **超时** | 15,383 | 14,919 | 15,467 | 不计算 |
| W8 FP / 向量 | 24,689 | 24,689 | 26,301 | 26,592 | 28,459 | 26,301 | 0.939× |
| W8 stress | 286,507 | 286,507 | 291,949 | 291,304 | 303,162 | 291,949 | 0.981× |

**如何修正旧报告的解读。** [Wave 25.5 收据](w25_5_w4_w8_perf_profiling_and_pareto.json)的 `ppa_pareto_55nm_icsprout55_v2.w8_pod_pareto` 中，`W8P_P2_PARETO_ROB128_IQ16_32K_M8` 当时已有 CoreMark 137,772 → 142,726 的回退。Dhrystone 为 49,572 → 49,329，ILP4 为 24,766 → 16,993。其余 BASE、M2/M8、小型标量 F2 的结论不能直接套用到 P2。旧 P2 和本次同名工作负载的输入身份及实现也不能假定完全一致。先前 [Track C 的 52,828 → 44,771](w26_carbon_redteam_audit_and_next_plan.md) 属于独立 W4 的另一份 LQ 候选。这里没有叠加那个候选。

**Pod L0 的价值取决于相位。** 以下为默认 FUSED 相对关闭 Pod L0 的变化，负数表示减少。探测按 C0 适配器的 `pod_tma` 计。旧 profiler 控制台的 `L0=a/b` 是两个 bank 的命中数，不能把 b 当作 miss。总线读为整个采样区的事务数，计时变化只取程序计时区。

| 负载 | W4 命中 / 未命中 | W4 Δ读 / Δ拍 | W8 命中 / 未命中 | W8 Δ读 / Δ拍 |
|---|---:|---:|---:|---:|
| CoreMark | 0 / 74 | −2 / +225 | 0 / 75 | +14 / −20 |
| Dhrystone | 0 / 178 | 0 / 0 | 0 / 179 | 0 / +1 |
| ILP4 | 0 / 584 | +16 / −44 | 原版超时 | 不配对 |
| FP / 向量 | 32 / 111 | −32 / +32 | 32 / 111 | −40 / −291 |
| stress | 16 / 1,449 | −16 / +423 | 16 / 1,051 | −16 / +645 |

W4 共 48/2,444 次探测命中，W8 四个完成项共 48/1,464。零命中时也有周期变化，说明探测会改变请求、回压和其他事件的交错。不能将读事务差额直接当作消除的 miss。先补 `eligible / skipped-outstanding / probe / served / cancelled-fill / overwritten-before-reuse` 等分类，再比较常开、旁路、仅对高复用 PC 准入。旁路必须保持已发请求、失效、DMA 和 drain 合同。

## 5. 利用率、计数错误与第二个 hart 的代价

### P1 · 本地执行数出现四位下溢

[IQ 累计授权](../../rtl/core/mosaic_iq.sv#L1445)是寄存计数。[乘除法转交](../../rtl/core/mosaic_cluster.sv#L796)来自当前 grant。[本地计数器](../../rtl/core/mosaic_core.sv#L15143)用上一拍授权增量减本拍转交，`0−1` 在 4 位无符号数中变为 15。逐拍影子检查用上拍转交量，校验 `grant ≥ prev_md`，以及当前转交被下一次授权覆盖。窗口两端无待扣 transfer 的样本满足 `raw = aligned + 16 × underflows`。

W4 ILP4 的 C0 授权 27,696，转交 3,153，原计数 39,007，904 次下溢多算 14,464。对齐后 C0 为 24,543，C1 执行 29,602，donor 事件占比从 43.15% 改为 54.67%。**这是观测修正，计时结果未被改写。** RTL 应同拍归属并在 reset、切换、flush 和计数回绕下断言守恒，简单饱和为零仍会漏扣。

计时表与活动表的采样窗口不同。活动区覆盖初始化到 tohost，FUSED 先等待进入并让核心稳定 4 拍。C1 活跃指其执行计数增加，双片活跃指 C1 执行且对齐后的 C0 执行非零。末列是 `popcount(c0_ev_valid_o)` 超过单片宽度的采样周期比例。这些都未区分最终退休与被冲刷的工作。

| 负载与模式 | donor 事件占比，原 → 对齐 | C1 活跃 | 双片同时活跃 | 提交事件超过单片宽度 |
|---|---:|---:|---:|---:|
| W4 CoreMark | 47.79 → 48.62% | 47.98% | 30.73% | 40.15% |
| W4 Dhrystone | 47.16 → 47.65% | 41.17% | 26.25% | 40.17% |
| W4 ILP4 | 43.15 → 54.67% | 40.84% | 29.28% | 36.06% |
| W4 FP / 向量 | 41.49 → 63.65% | 28.84% | 8.77% | 15.13% |
| W4 stress | 45.09 → 53.78% | 27.96% | 16.19% | 18.20% |
| W8 CoreMark | 9.35 → 9.40% | 10.90% | 7.07% | 15.16% |
| W8 Dhrystone | 7.71 → 7.75% | 6.23% | 5.60% | 15.24% |
| W8 ILP4，仅改 LQ | 9.33 → 10.58% | 10.53% | 8.34% | 15.20% |
| W8 FP / 向量 | 12.22 → 12.88% | 6.45% | 2.70% | 4.92% |
| W8 stress | 17.67 → 18.02% | 9.07% | 5.14% | 5.39% |
| W8 CoreMark，steering=0 | 51.65 → 54.15% | 49.10% | 28.05% | 17.03% |
| W8 ILP4，steering=0 | 39.06 → 55.19% | 38.25% | 28.01% | 15.65% |

[局部优先的路由](../../rtl/core/mosaic_core.sv#L14413)和[分派占用偏置](../../rtl/core/mosaic_core.sv#L14991)会一起随 steering 模式变化。W8 CoreMark 关闭该策略后 C1 更忙，周期比默认融合多 **6,832**，且比单片多 12,302。W8 FP 同样变慢。在仅改 LQ 的候选上重做 ILP4，SPLIT 16,144、默认融合 15,467、关 Pod L0 15,383、steering=0 为 14,919 拍。最后一种比单片节省 1,225 拍。同一候选的 CoreMark 改用 steering=0 仍为 151,169 拍。不要把模式 0 的差异全部归给其中一个阈值。

其他计数口径也影响决策。[IQ 与 MSHR 计数](../../rtl/core/mosaic_core.sv#L25779)分别用某个插入口不 ready 和访问受阻做代理。[Pod credit、跨片唤醒和分支重定向](../../rtl/core/mosaic_fused_dualcore.sv#L4488)分别统计部分 credit 不足、任一 valid、当拍有确认。它们不等于因真实需求阻塞的周期、成功交接的 uop 数和完整的分支条数。TMA 槽数守恒也不能证明事件归属正确。优先补“有需求且被拒”“重试后接收”“唯一退休”“错误路径取消”四种独立计数。

### 同时有两份工作时

额外开启两个真实 Pod hart，分别加载相同的程序到两份独立 RAM。两个 hart 各自校验 tohost、四字签名和计时遥测。数值是 reset 例程返回后到 tohost 的全程，FUSED 包含 21 拍进入开销。双任务 SPLIT 取两者的较晚完成时间。吞吐代理 `2 × T_fused / max(T0,T1)` 假设两份 FUSED 工作各自冷启动，未实际串跑两份，也未加入共享缓存争用。

| 程序 | SPLIT 两个 hart 各自完成 | FUSED 一份完成 | SPLIT 双任务吞吐代理 / FUSED |
|---|---:|---:|---:|
| W4 Dhrystone | 76,526 / 76,526 | 64,772 | 1.693× |
| W4 ILP4 | 66,425 / 66,425 | 55,068 | 1.658× |
| W8 Dhrystone | 63,896 / 63,896 | 63,835 | 1.998× |
| W8 ILP4 | 55,273 / 55,273 | 原版失败，候选 54,609 | 同一候选 1.976× |

同一 LQ 候选的双 hart SPLIT 也为 55,273 / 55,273 拍。空 Pod 的进入和退出为 21 / 26 拍。完成任务并写 tohost 后再退出的成功样本为 51 拍。该试验固定软件应答、无额外外部义务，未测任意带脏行或中断负载的动态切换。W8 Dhrystone 计时区只省 111 拍。按双任务实验的完成时间，FUSED 已包含进入，单份领先仅 61 拍，扣除退出后只余 10 拍，尚未计重热、调度和第二个任务的等待。在此条件下应优先 SPLIT。

## 6. 对标 Sapphire Rapids 与 Emerald Rapids

选择同属双路平台的 Platinum 8480+ 和 8592+。下表的处理器规格来自各自的 Intel 产品页。[第四代架构说明](https://www.intel.com/content/www/us/en/developer/articles/technical/fourth-generation-xeon-scalable-family-overview.html)还列出每核 2 MB 私有中级缓存。[第五代产品说明](https://www.intel.com/content/www/us/en/products/docs/processors/xeon/5th-gen-xeon-product-brief.html)强调 LLC、内存和每核矩阵扩展。未在这两台服务器上跑程序。

| 单插槽指标 | [第四代 8480+](https://www.intel.com/content/www/us/en/products/sku/231746/intel-xeon-platinum-8480-processor-105m-cache-2-00-ghz/specifications.html) | [第五代 8592+](https://www.intel.com/content/www/us/en/products/sku/237261/intel-xeon-platinum-8592-processor-320m-cache-1-90-ghz/specifications.html) |
|---|---:|---:|
| 核 / 硬件线程 | 56 / 112 | 64 / 128 |
| 基频 / 最大睿频，GHz | 2.00 / 3.80 | 1.90 / 3.90 |
| 共享末级缓存，MB | 105 | 320 |
| 按物理核均分的算术口径，MB/核 | 1.875 | 5.000 |
| 内存，1 DIMM/通道 | 8 通道 DDR5-4800 | 8 通道 DDR5-5600 |
| 理论数据带宽，GB/s | 307.2 | 358.4 |
| 按物理核均分，GB/s/核 | 5.486 | 5.600 |
| 插槽上限 / UPI | 2S，最多 4 × 16 GT/s | 2S，最多 4 × 20 GT/s |
| PCIe / TDP | Gen5 × 80 lanes，350 W | Gen5 × 80 lanes，350 W |
| 每核计算与额外设备 | AVX-512、2 个 AVX-512 FMA 单元、AMX | 同左 |

两颗 SKU 的规格页均列 DSA、IAA、DLB、QAT 各 1 个默认设备。实际使用取决于系统配置、驱动和软件路径。TDP 不给出任务能耗。内存公式为通道数 × 8 数据字节 × MT/s ÷ 1,000，不计协议开销、冲突、NUMA 和刷新。共享 LLC 按核均分只用于归一化，单线程没有这份固定配额。

**对 Mosaic 最有用的量化差别**是插槽峰值带宽增长 16.7%，同时核数增长 14.3%，理论每核带宽仅多 **2.08%**。按核均分的 LLC 却增至 **2.67×**。这组规格支持优先验证数据局部性和可用内存并行度，不能单凭容量推算 IPC。第五代 XCC 的双 tile 与 SNC2 / Hemisphere 也提示实测时记录 BIOS 模式、线程位置与首次触页位置。[平台拓扑资料](https://hothardware.com/reviews/intel-5th-gen-xeon-processor-launch-emerald-rapids)

### 需要补的架构能力与可执行实验

| 优先级 / 能力 | 当前实现或证据缺口 | 下一轮验收 |
|---|---|---|
| P0 · 一致性、恢复与可靠性 | 既有 C8 双 hart 结果可继承。T9 两种几何仍各 7/9。新的 LQ 恢复故障独立存在。DCLS、ECC 与 sentinel 只覆盖各自测试契约。 | 同时启用错误完成、背压、写回、恢复和 DMA 时，每笔既有义务只完成一次。先固定错值、错宽、丢项、无进展四类负控。保留正确性基线再谈扩核。 |
| P1 · 缓存层级和容量 | [集群默认参数](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L79)若以 4 bank × 32 组 × 4 data ways × 64 B 计，原始数据位为 32 KiB，2 data ways 则 16 KiB。目录路数、压缩有效容量和物理字节必须拆开。本次 Pod 基准根本未经过这层。 | 依次扫 4 KiB 到超出共享缓存的工作集，分别做随机依赖链、独立流、同组冲突、写共享和只读共享。固定核、总 SRAM 位数和端口，比较私有受害缓存、分组 L2、共享 bank。给出 MPKI、命中时延、目录占用、压缩率和写回放大。 |
| P1 · 持续带宽与并发 | [集群外部 AXI](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L255)每个读写 beat 各 64 位。单方向每拍一次握手的上限是 `8 × 总线 GHz` GB/s。真实利用率、控制器与 DDR 通道映射待测。 | 分开扫 1/2/4/8 条独立 miss 链、2/4/8/16 MSHR、返回队列和背压。记录真正的槽位占满、平均在途、字节/拍、P95/P99、读写切换损失。若瓶颈在下游，扩大 ROB 或 donor 只会增加排队。 |
| P1 · 核间局部性与服务质量 | [Intel RDT](https://www.intel.com/content/www/us/en/architecture-and-technology/resource-director-technology.html)把占用与带宽观测、缓存分配和带宽分配分开。当前拿到的 Pod PMU 缺少按任务和请求来源的归属。 | 同一延迟敏感线程旁放顺序流、随机流和 DMA。记录本 bank、跨 bank、跨 Pod 的 p50/p99、带宽、水位和饥饿最长等待。先加按来源记账和最低服务保证，再试权重、配额及隔离。 |
| P1 · 指令供给和跨片延迟 | W8 P2 生成几何是 8 路译码、ROB128、PRF192、4×16 IQ、LQ32/SQ24、远端链路参数 2 拍。前端尚未验证 guest 可持续供给 8 路，融合也没有第二条独立退休流。 | 固定窗口，分别扫分支密度、依赖链长、跨片生产者距离和内存延迟。分母用正确路径退休宏与实际有效字节。先确认缺口在供给、调度、执行还是回传，再决定加宽。 |
| P2 · 向量、矩阵与专用设备 | W8 当前生成包 VLEN128、单向量 lane，现有 FP/向量混合项在两个 Pod 上均回退。guest AVX2 片段和 RVV 功能检查不能代替 AMX、AVX-512 或加速器吞吐。 | 先测 FP32、BF16/INT8 适用内核的标量和已有向量路径、搬运、归约、数据重排。新增矩阵块前计入打包与排队，在固定精度和误差下交付端到端收益、面积、闲置功耗及 CPU 回退路径。 |
| P2 · 平台可交付性 | PCIe/CXL、双路一致性、ECC 错误上报、页迁移、IOMMU、OS 对 Pod 状态的认知与客户负载证据尚不齐备。 | 单插槽、双插槽本地与远端分表。记录绑核、SMT、NUMA 首触、页大小、编译器、ISA 路径、频率与功率限制。统一任务结果校验，再比较任务/秒、p99 和焦耳/任务。 |

[上一轮四平台表](w26_platform_gap_review.md)仍可作为定位说明。N100 先看单线程、四线程及整机能耗，昆明湖 V2 看等任务下的宽核和存储瓶颈，Xeon 看系统扩展及高负载服务质量。跨 ISA 使用同算法、数据和正确性标准，避免用不同指令计数的 IPC 宣称等效性能。

## 7. 提高利用率并避免闲置面积和能耗

[Core Fusion](https://www.csl.cornell.edu/~martinez/doc/isca07.pdf)讨论把窄核协作与独立执行用于不同并行度。[MorphCore](https://hps.ece.utexas.edu/people/miladh/pub/morphcore_micro2012.pdf)从另一种微架构探索单线程与多线程资源分配。这两项研究只提供设计思路，不能将论文中的收益直接套给当前 RTL。

### 调度顺序

1. **先保留必须履行的职责。** DCLS、正在排空的请求、未完成的外部写、故障恢复和需要响应的中断具有优先权。未经合作停机与完成确认，不将 C1 重新分配。故障与切换失败回到设计规定的安全状态。
2. **有第二份可运行工作时优先 SPLIT。** 只有单任务截止时间确实需要，并且第二个任务的等待预算允许时，才让融合抢占。先用上面的双 RAM 实验估算机会成本，再用共享内存、不同负载混跑验证。
3. **无第二份工作时先预测净节省。** 先做软件离线回放，分支密集、连续独立乘加、访存排队、向量饱和分别建样本。以相同的有效工作量为单位，计算 `净时间收益 = C_split/f_split − C_fused/f_fused − 进入 − 退出 − 重热 − 被推迟任务的代价`。已在计时区包含的项只扣一次。净收益下界大于测量误差和切换预算才进入，保留最短驻留与退出滞回。新相位或数据不足时回到 SPLIT。
4. **融合内先保证数据就近。** 短依赖链、分支及本地生产者的消费者先留在本片。多条独立链优先整链放到 C1，衡量节省的本地等待能否抵销远程唤醒、写回、错误路径和重放。对 FP/向量或 SQ 已堵塞的阶段限制额外发射。先用离线结果选几组离散策略，避免给已有的分派关键路径再串一个预测器。
5. **将利用率和能耗分开验收。** 在相同任务下，能耗下降必须满足 `P_fused / P_split < T_split / T_fused`，功率取同一电源边界的平均值。等频且不算切换时，W4 ILP4 可容许功率上升不到 52.6%，W8 ILP4 候选不到 4.38%，W8 Dhrystone 不到 0.23%。W8 CoreMark 反而要降低约 3.79% 以上。以上是数学上限，没有测得这些功率。

### 物理验证与取舍

- [核中已有 MDU 时钟门控](../../rtl/core/mosaic_core.sv#L15181)，[Tile-L0 有 bank 与切片级使能](../../products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv#L141)。计数为零只能说明没有观察到对应事件。用时钟叶节点翻转、宏 CEB、读写和有效事务对照，确认空闲 C1 的前端、预测器、向量、翻译表与回传网络真正停止了多少切换。门控必须保留 snoop、唤醒、复位及排空所需的逻辑。
- 推荐先做三组同网表活动采集。第一组为 SPLIT 单任务与双任务，第二组为 FUSED 默认、关闭 donor 和 steering=0，第三组为原生旁路、guest 冷翻译、DuC 热命中与冲突。每组同时记录有效退休、动态能耗、漏电、峰值电流和稳态热预算。保留插桩关闭的时序与面积基线。
- 若片段长期空闲，再评估电源域和保持寄存器。只有 `空闲时长 × (待机功率 − 断电保持功率) > 下电与唤醒能量` 且尾延迟允许时才值得使用。若负载经常并存，优先利用第二 hart 执行独立线程。要减少长期占用面积的冷翻译硬件，可先试每片保留热 DuC、跨片共享低占空比的冷翻译引擎，独立记录双 miss 排队、上下文切换及最坏延迟，再决定是否共享。
- [Wave 25.5 的 P2 估算](w25_5_w4_w8_perf_profiling_and_pareto.json)列 170 个宏、28 个 ICG、35.9572 mm² active silicon、按 60% 利用率估算 59.9287 mm²，且该行 `synth_seconds=0.0`。不能当作本轮重综合或可用功率预算。[完整 20 宏前端物理 A/B](w26_ics55_full_fe_physical_ab.json)在 16.6 ns 首次 GRT 后，SS WNS −0.411875 → −0.323626 ns，TNS −12.361263 → −18.196066 ns，负端点 123 → 166。收据明确 `dynamic_power_measured=false`。独立 [WCB 180.41 → 189.11 MHz](w26_second_dirty_worker_handoff.md)也不代表 W8 融核频率。

**是否值得保留硬件的判据**是同一面积、频率和功率预算下完成更多正确任务，同时满足单任务期限与 p99。低占空比且能明显缩短关键路径、保障可靠性的单元值得保留。当前最有根据的投入顺序是修复 LQ 和计数，控制冲突及跨片搬运，随后实测共享层和时钟门控。暂缓按平均活动率扩 donor、加倍 Pod L0 或添加常驻矩阵阵列。

## 8. 证明范围、复跑与任务分配

### 证据分层

| 本轮任务 | 结果 | 能覆盖的边界 |
|---|---|---|
| [pod_true_fusion_safety.sby](../../formal/pod_true_fusion_safety.sby) | BMC 14、prove 8、cover 16 通过，3 个变异按预期失败 | 组合控制器及缩小后的 L0，每个 bank 4 行、每行一个 64 位字、PA13。检测跳过写回排空、DCLS 旁路、融合 snoop 缺失。没有展开两个完整 CPU。 |
| [pod_tile_l0_coherency.sby](../../formal/pod_tile_l0_coherency.sby) | BMC 14、prove 6、cover 16 通过，去掉 snoop 的负控失败 | 每个 bank 4 行、每行一个 64 位字、PA11 的一致性约束。未覆盖真实多拍适配器的所有交错。 |
| [chimera_emit_policy.sby](../../formal/chimera_emit_policy.sby) | ABC PDR 1/2/4/8 路均通过 | `emit_policy` 与参考的组合等价。不能推出完整翻译、DuC 填充、宏边界桥或动态切换正确。 |
| 本轮 Verilator | 主矩阵 45 个配置与负载组合中 44 个完成，W8 ILP4 超时。候选五项另计。桥接 W8 负例与四份五段布局对照单列 | 完整 RTL 软件执行或明确指名的单元。包含两份独立 RAM 的双 hart 测试。没有本轮 Xeon 实机、共享集群性能或板级证据。 |
| 历史双 hart 集群 | [C8 原路由 44/48，修复后 48/48，各几何回归 275/275](w26_second_dirty_worker_handoff.md) | 4:4 和 4:2 各自覆盖同 bank、跨 bank 的真实 store/load。失败时第二条由读 OLD 转成精确异常。这是沿用的集群 RTL 数据，不能替代 Pod 活性证明。 |

SBY 的 prove 深度是任务配置，BMC 和 cover 各有不同含义。`formal` 字段保留 10 个 PASS 与 4 个预设 FAIL，不能把负控写成 14 个正向证明。当前未宣称 RVA23 认证、整机 RAS 或全部配置正确。

### 复跑

在包含本文的仓库根目录执行，使用 Verilator 5.052、riscv64-elf-gcc 16.2.0、Spike 1.1.1-dev。原 profiler 内置 `/opt/homebrew/bin/riscv64-elf-gcc` 与 `/Users/flare/mosaic-ref/install/bin/spike`。移机先核对路径及版本。脚本把 [监视器补丁](w26_mosaic_probes.patch)应用到新的 `build/w26_review_*` 临时副本。只有带 `rebase` 的模型会编译候选 LQ，`rebase` 在此指重定位队头，与 Git 操作无关。

```bash
# 负控预计退出 1。脚本仍会接着跑其余模式，每项独立保留结果。
python3 -B scripts/run_w26_mosaic_acceptance.py --model w8 \
  --modes fused split fused_off fused_no_l0 --benches ilp4
# 完整负控不用短监视器提前结束
python3 -B scripts/run_w26_mosaic_acceptance.py --model w8 --full-timeout
# 候选与时序敏感性
python3 -B scripts/run_w26_mosaic_acceptance.py --model w8_rebase --latencies 17 18 19 24
python3 -B scripts/run_w26_mosaic_acceptance.py --model w8_rebase_flat --benches ilp4 coremark
# 基线性能矩阵。依次选 w4、w8，后者预计返回非零
python3 -B scripts/run_w26_mosaic_acceptance.py --model w4 \
  --modes split fused_off fused fused_no_l0 \
  --benches coremark dhrystone ilp4 fp_vec general_stress
python3 -B scripts/run_w26_mosaic_acceptance.py --model w8_flat \
  --benches coremark dhrystone ilp4 fp_vec general_stress
```

读取首行打印的目录。`build.json` 保存实际源文件、生成参数和二进制摘要。每项检查 `exit_code`、`stdout.log`、`metrics.json` 及签名，失败时可能没有 metrics。短监视器在连续 16,384 拍无提交时停下，只有完整复跑才给出 150 万拍结论。正常的最后写回也可能几千拍无提交，应同时看外部事务。`PRE` 保存首个环形错误，`RING` 是窗口内违例周期数，`OBS` 是采样拍、C1 执行与写回活跃拍、未对齐的双片活跃拍和 0–8 路提交事件直方图。`ALIGN` 是授权、转交、原数、对齐数、下溢次数、首次下溢边沿、对齐本地与双片活跃拍。环形监视器针对 W8 P2 的 32 槽和 Verilator 层次名。

```bash
# 将 D 设为上面 w8_rebase 打印的目录，包含该模型的 sku 和 obj
python3 -B "$D/sweep.py"
bash "$D/bridge.sh" 4
bash "$D/bridge.sh" 8                 # 原版预计失败
bash "$D/bridge.sh" 8 candidate
bash "$D/run_macro.sh"               # 另需本机 ICsprout55 五族模型，可用 SRAM 指定根目录

# 用同一 Pod 二进制的模型对象跑双任务，下面是 W8 的例子
V=$(verilator --getenv VERILATOR_ROOT)
c++ -O1 -std=c++17 -pthread -DPROF_TARGET_W8_POD -I"$D/obj" \
  -I"$V/include" -I"$V/include/vltstd" "$D/paired.cpp" \
  "$D/obj/Vw8_pod_top__ALL.a" "$D"/obj/verilated*.o -o "$D/paired"
"$D/paired" ilp4 dual "$D/fused_ilp4_18"
"$D/paired" ilp4 fused "$D/fused_ilp4_18"

F=$(mktemp -d build/w26_formal_XXXXXX)
for n in pod_true_fusion_safety pod_tile_l0_coherency chimera_emit_policy
do
  sby --prefix "$F/$n" -j 3 "formal/$n.sby" || exit 1
done
```

`contrast.cpp` 是五块同布局对照，`hard_omni.cpp` 是厂商模型事件适配版。它们需配套的工作负载头、pack 头、原生 ELF 及相应 W4 模型，不随 Pod 脚本自动运行。收据 `builds.omni_l0_1` 记下行为版构建参数，`chimera.inputs` 记下输入摘要。`$REVIEW` 代表本轮隔离构建根，`$ROOT` 代表仓库根。探针不包含厂商 IP。

### Worker 验收单

| 顺序 | 主责和产出 | 放行条件 |
|---|---|---|
| 1 | LSU · LQ 恢复、身份跟踪与不变量 | 复现 40,082 / 40,090，验证中间孔是否可达，候选过共享背压、各种 LQ 深度和回绕，保留原版失败，含时序比较。 |
| 2 | FE · 明确 4 路与 8 路契约，连通配置和影子 bank | 256 个桥接掩码通过，再补跨拍宏及 AUX6。两个完整 Pod hart 从外部装载不同包，在同一条程序里切换、融合、退出。核对 hash、宏边界、PC、异常、重放和内存副作用。 |
| 3 | PMU / 调度 · 对齐事件，按退休归因 | 逐拍无下溢、每个转交只有一个身份、每项可分已接收/冲刷/退休。固定频率和面积预算，报告单任务、双任务与共享竞争下的分位数和回退项。 |
| 4 | 缓存 / 物理 · T9 与 C8、Pod L0 准入、门控 | T9 两几何均 9/9，C8 保持 48/48。将 SRAM 依赖写回正式运行器。补动态活动、静态时序、切换长尾及无收益时的默认旁路策略。 |
| 5 | 平台 · N100 / 昆明湖 V2 / Xeon 可比负载 | 同数据、同任务、同误差门槛，交付运行记录和平台配置。单线程、固定并发、饱和并发三表分开，注明 NUMA、驱动、板功率与测量边界。 |

**当前发布建议**保留 SPLIT 为 W8 的调度基线，FUSED 用于定向验证。调整模式可绕开此条已知触发序列，不能证明共享 LQ 已经正确。W4 融核先在持续时间长、独立指令多、第二个 hart 空闲的阶段试用。在当前故障和前端接入完成前，暂停将 W8 默认融合、全宽可编程前端或整机能效写成已达成指标。
