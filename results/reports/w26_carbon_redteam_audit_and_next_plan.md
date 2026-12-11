# MosaicRV Wave 26 · Carbon 硅前审计复核与 worker 交接

2026-12-09，审查分支 `codex/w26-final-polish`，代码与文档基线 `55454a57ea351b8a3b1b615c65a93c4a39f1cfca`。**两条脏行的问题在双 hart 集群上有明确答案。第一条写回失败、sentinel 钳位后，旧路由能读回第二条的整行旧值。修复版在同一条 load 上精确报错。另一个仍可实测的错误是 NC/IO 窄读在集群出口变宽。** 这两个结论在 4:4、4:2 一致。[两条脏行逐例收据](w26_second_dirty_ab.json) · [窄读观测与重放](w26_platform_gap_review.md)

原稿有 22 个审查项。下文保留各 ID 供领取任务。ID 中的 P0–P3 是原稿的排查顺序。每项结论另列证据和可关闭它的条件。原稿 SHA-256 为 `b802f27c2235f9e14b7fedceb4805ad657121d50f2e65a8965cbe37a9e0fa43b`。本轮的独立测量、构建参数和身份收在同一份记录中。[复核收据](w26_carbon_review_replay.json)

> **2026-12-11 增补**　[奇美拉、两级 L0 与 Mosaic 融核验收](w26_mosaic_acceptance.md)新增一条独立的 W8 加载队列恢复故障。P2 默认融合的 ILP4 在 150 万拍超时，隔离候选通过。该项优先于融合提频与扩容。下文保留原 22 项的历史证据和版本。

## 一、版本与现场

| 对象 | 冻结身份 | 用途 |
|---|---|---|
| 收尾分支 | `55454a57` 审查快照，功能提交 `e37d60bef5a966910cbcdd9f5eef3ab2337fa4cc` | 前者记录平台审查与窄读测试差异。后者修复钳位时脏写回的来源及路由，并加入 C8。 |
| W2、WCB 和 ICsprout55 | W2 的 10 个收据输入均匹配 `e37d60be`。WCB 局部 A/B 源码分别匹配 `65bdea06` 与 `4a8caabb`。完整前端物理 A/B 为 `625abf23` 与 `4a8caabb`。 | W2 在本轮重建。WCB 和完整前端采用已有物理收据，完整前端另有在收尾提交上核对有效输入的记录。 |
| 同源修复前对照 | `ca9d654ef07d29a8103ec9591d27e701f433c2db` | 仅取旧集群的三段 DMEM 路由，在同一 bank、bridge 和 hart 程序上 A/B。原先留存的中间模型另有独立指纹。 |
| 主干与性能分支 | 本地 `master@65bdea06`，`w26-track-c-wip@26d4a98c4a553bdb1f5fd817d25e8361e105eb32` | 性能冻结标签 `w25.5-freeze-a401b040` 指向 `a401b040887df9bfe03e76f63bc40bd5fe6d4c21`，也是 Track C 提交的直接父提交。 |
| 其他工作区材料 | W4/W8 Pod、F2 本地验证和旧 RVA23 重建另有工作区记录 | 各记录绑定的顶层、模型输入和提交不同。历史 p3 的 60/60 绑定 `ca9d654e` 的设计身份。 |

## 二、MoXOR-L2 与 AXI

### 第一条写回失败后，第二条实际读到了什么

hart 0 对 X、Y 各退休八条 64 位 store，再从私有缓存核对两条完整 NEW。此时 backing 仍为 OLD。hart 1 先处理 X，再对 Y 执行真实 load。测试从端只对 X 选择 BRESP，并对失败写保留原数据。每种几何有 12 个组合，覆盖 OKAY、SLVERR、DECERR，sentinel 开关及 X/Y 同 bank、跨 bank。4:4 和 4:2 表示 tag ways 与 data ways。两份模型均为两个 W4 hart、2 bank、每 bank 16 sets、AXI64，Pod 关闭。[程序与计分条件](../../sim/tb/tb_w24_moxor_l2_audit.cpp) · [模型与日志指纹](w26_second_dirty_ab.json)

| 本轮重放 | 同 bank，错误 B 且钳位 | 跨 bank，错误 B 且钳位 | C8 断言 |
|---|---|---|---|
| 4:4 旧路由 | hart 1 读回 Y 的 OLD，8/8 个字 | OLD，8/8 个字 | 44 过、4 败 |
| 4:4 修复后 | Y 触发 load access fault | 同一条 Y load 报错 | 48 过、0 败 |
| 4:2 旧路由 | OLD，8/8 个字 | OLD，8/8 个字 | 44 过、4 败 |
| 4:2 修复后 | Y 触发 load access fault | 同一条 Y load 报错 | 48 过、0 败 |

修复后 8 个钳位错误用例均看到 Y 的 8 个脏 Put 被拒，Y 的外部 AW、W、B 及 X 错误后的 Y AR 均为 0。hart 1 的异常处理程序核对 `mcause=5`、`mepc=0x80004090`。旧 4:4 即使没有 Y 的外部 AR，hart 仍能读到 OLD，必须看退休结果。错误 B 且关闭 sentinel 的对照中，Y 正常写出，hart 1 读到整行 NEW。本轮通过默认入口重跑完整 C1–C8，每种几何均为 275/275。[逐例数据及完整回归](w26_second_dirty_ab.json)

**SBY 的对象是单 bank。** `prove_44/42` 使用 2 masters、2 sets、PA16、AXI128，检查基例和时间归纳。`clamp_cover_44/42` 检查连续两行及同拍两种失败源的可达性。本轮四个 SBY 任务均通过。集群的两个 hart、AXI64 仲裁和软件异常来自上表的 Verilator 仿真。4/6/8 hart、Pod、旁路主设备及复位过程中外部已接收的事务需另取证。[SBY 任务](../../formal/l2_release_writeback.sby) · [证明与 cover 收据](w26_second_dirty_ab.json)

### 集群中仍需处理的边界

| 原 ID | 当前实现与证据 | worker 验收 |
|---|---|---|
| P0-L2-01 | **已纠正探测目标的判断。** 集群把 `TL_C_ACQUIRE_EN` 置 0，普通读走 Get。SLO 未命中时，`PRCT_RO_SHARED` 的写请求会探测 sharers 位图，`PRCT_PRIV_CORE`、`PRCT_RW_SHARED_UNC` 才按状态选 owner。集群还有脏行目录、peer 写广播与排空。当前证据没有确认多核读到旧共享副本。 | 在扩核几何中检查 SLO 替换、PRCT 状态变化和目录溢出后各 hart 的架构读值，同时记录失效接收方。[bank 探测选择](../../rtl/core/mosaic_l2_bank.sv#L1254) · [集群广播与目录](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L1480) |
| P0-L2-02 | **保留两个独立的静态问题。** AW/W 的 VALID 受钳位组合门控，可在已呈现、尚未握手时撤回。NC/SBA 写可先被接收，再卡在等待发出 AXI 的状态。前者的门控可追溯至 `98128180`，后者的请求门控至 `5607ee16`。外部写 FSM 只有一个 owner，收到 B 才回 IDLE，原稿所举“两 bank 同时占外部写口”的时序不成立。C8 的钳位发生在 X 的 B 后、Y 的首个 Put 前。 | 对合法钳位源验证稳定 VALID 和 payload，跟踪每笔已接收请求的完成或故障。活性结论写明下游最终给 READY/B 的假设。保留 C8 作为回归。[请求发出条件](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L1934) · [写状态机及外部握手](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L4919) |
| P1-L2-03 | **隔离有两个作用域。** 同一 bank 的两个不同失败行可置 `wb_poison_all_q`。集群钳位还取决于 sentinel、XVER 或 Pod 的实际输出。NC/SBA 直接读绕开 bank 的 TL-A 隔离判定，尚缺旁路读值或故障观测。L2 CLEAN 接受前会等写回排空，集群另有清理流程。现有证据不足以判定 CLEAN 无效、AMOCAS.Q 撕裂或八核全部停摆。 | 分别记录本 bank、其他 bank、直通读和恢复的结果。对所支持的原子宽度及维护操作，在操作完成点核对内存与对端观察。[隔离升级](../../rtl/core/mosaic_l2_bank.sv#L3140) · [CLEAN 接收条件](../../rtl/core/mosaic_l2_bank.sv#L1088) · [钳位来源](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L3699) |
| P1-L2-04 | **两种几何都实测失败。** NC 的 `LWU` 在核口为 `0x8002100c/size2`，外部为 `0x80021008/size3`。IO 的 `LBU` 在核口为 `0x8002200b/size0`，外部为 `0x80022008/size3`。两次 T9 都是 7 过、2 败、退出 1，邮箱却都精确匹配 `0xddddeeeeeeee2255`。存储后端为普通 RAM。 | 修后每种几何 9/9，并独立核对 ARADDR、ARSIZE、ARLEN 和次数。有读副作用的设备需在设备端另设观测。NC 的合法变换依平台内存契约判断。[T9 测试差异](w26_pbmt_width_review.patch) · [核口与 AXI 数据](w26_platform_gap_review.md) |
| P1-L2-05 | **形式范围和排序是两件事。** 小 bank 证明不含 AXI64 仲裁。`l2_ztso_snoop_busy_c` 在本核 DMEM stall 时有掩蔽条件。单看这一拍的 busy 无法确定指令已经违反内存序。 | 在 bridge 和 hart 退休边界检查 snoop、背压及 barrier 的完成关系，说明公平性假设与覆盖到的事件。[掩蔽和 bridge 连线](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L2888) |

## 三、W2 / W4 / W8 Pod 与 WCB

| 原 ID | 当前实现与证据 | worker 验收 |
|---|---|---|
| P0-POD-01 | 共享 VPU 比较器的推进受 ready 影响。W2 的 W1 在 `CORE_EXEC` 发起向量指令，握手后进入 `CORE_WAIT_VPU`，得到响应才继续。原稿假设的“上一条尚未返回，同一 W1 又送来下一条”不符合这条产品路径。 | 用 W1 合法请求和独立响应背压观察两侧握手及退休。有其他生产者时明确其 outstanding 契约。[W1 请求](../../products/w4_chimera_mpu/rtl/w1_chimera_mcu_top.sv#L863) · [等待响应](../../products/w4_chimera_mpu/rtl/w1_chimera_mcu_top.sv#L1577) |
| P0-POD-02 | **原始 DMEM 与校验后发布是两个端口。** W1 先发 DMEM、等响应再退休。W2 的共享 VPU 故障通过 `ecc_dbe_i || vpu_dcls_fault_o` 送总控制器。测试 RAM 接收原始 DMEM，`verified_ext_stores` 只数校验后发布。局部 escaped 计数依赖本地准入逻辑。关闭比较的变异被 `p_lockstep_inj_detected` 检出。 | 明确产品哪个端口有权产生设备副作用。在该接收端对正常、故障、背压逐次核对效果，再与退休和发布数比对。[W2 故障接线](../../products/w4_chimera_mpu/rtl/w2_pod_top.sv#L309) · [测试端的两个计数点](../../sim/tb/tb_w25_5_mcu_family.cpp#L849) |
| P0-POD-03 | W2 FUSED 将共享 VPU 的 slice-1 ready 置零。控制器有两个真实的 inflight 输入，而 `pending_obligations_i` 固定为零。活跃 slice-1 能否在该模式到达等待状态，取决于停车与准入契约。W4/W8 donor 路径是另一个顶层。 | 核对进入、驻留、退出 FUSED 时 slice-1 的可发请求、inflight 和排空责任，给出模式切换后继续退休的证据。[W2 控制边界](../../products/w4_chimera_mpu/rtl/w2_pod_top.sv#L249) · [FUSED 仲裁](../../rtl/core/mosaic_pod_shared_vpu.sv#L401) |
| P1-WCB-01 | 独立 WCB 的 load snoop 接口表达一个 64 位字和 8 位 byte-enable。跨字或跨行访问需要上游拆分。W4 核当前没有实例化该缓冲。 | 接入时两半分别查询并按字节合并。覆盖一半命中、跨行、刷新和故障，以最终 load 值计分。[接口与字选择](../../rtl/core/mosaic_wcb.sv#L210) |
| P1-WCB-02 | 独立 WCB 已经验证 line/beat 同时 ready 时每笔写只有一个排空出口。退休 store 的错误归属、FENCE、MMIO、snoop、AMO 与 warm reset 仍待产品接线定义。 | 对已接收的设备写核对一次且仅一次的效果及响应。FENCE 观察待处理响应，warm reset 说明在途写的归属。[WCB 独立验证与接入条件](w26_wcb_owner_review.json) |

**本轮 W2** 从 RTL 重建，产品测试 20/20。两个依赖 vadd 的各 lane 结果、退休与发布得到核对。从核 VRF 或比较器故障用例均钳位，受校验的外部 store 计数为 0。共享 VPU 和三模控制器各自的 BMC、归纳、cover 均通过，4+1 个变异按预期失败。共享 VPU 的 SBY 用符号执行管线，真实向量运算与 W2 层次由 Verilator 运行。[产品及独立 SBY 收据](w26_w2_lockstep_delivery.json)

**已有 WCB 收据** 分别记录两项小几何无界证明、两项 BMC、一项 cover 和五个预期失败变异。beat 启用时 1,221 笔设备写入队、1,221 次设备写，line-only 为 292/292。恢复双出口错误的变异出现 1,248 次入队、1,354 次设备写。上述计数属于独立模块。[WCB 测量与几何](w26_wcb_owner_review.json)

**W4/W8 Pod 的独立记录** 包含三个标量 Pod 模型、48 个写来源用例、384 次目标写传输、24 个共享 DMA 对照及 18 次模式切换。该工作区收据逐模型记录输入指纹，使用直接 RTL 仿真，未连接 cluster L2。不能用这些数字扩大 W2 DCLS 或双 hart C8 的覆盖范围。[收据身份与范围](w26_carbon_review_replay.json)

## 四、核心、虚拟化与 Chimera

| 原 ID | 当前实现与证据 | worker 验收 |
|---|---|---|
| P0-CORE-01 | Chimera-VM 的取指路径可将 ITLB 结果送入本地 I-cache 请求。常规取指有 PMP/PMA 逻辑，当前材料没有覆盖所有模式的最终物理地址执行授权证明。路径还受模式、翻译和权限状态约束。 | 给每个启用的取指来源建立“请求获准或产生对应精确异常”的端到端属性，并覆盖切换与异常恢复。[取指状态机](../../rtl/core/mosaic_core.sv#L32480) |
| P0-CORE-02 | 在 ROB 年龄模式下，SQ 候选选择区分已授权但尚未排空的 store。逐字节转发快照保存 ROB index 和 uop，后续检查用当时 ROB 头重算相对距离。需要厘清索引重用前后来源的寿命。尚缺错误退休值。 | 对逐字节来源保存可跨退休与回绕的参考身份，将回放决定和最终 load 与该模型逐笔比较。初次快照之后发生的退休也须纳入。[初选](../../rtl/core/mosaic_load_queue.sv#L450) · [快照](../../rtl/core/mosaic_load_queue.sv#L924) · [后续比较](../../rtl/core/mosaic_load_queue.sv#L1348) |
| P0-CHIM-01 | Omni 的 CRC 检查由使能控制。Nano 检查分段 manifest、magic、能力和申报的写数与 CRC。申报内容与可执行表项是否完整对应，仍取决于装载契约。CRC32C 是传输完整性校验，签名授权与配置锁另有职责。 | 按产品的可信装载模型验证完整镜像、表项初始化、写锁、切换原子性和中断装载的恢复。R01 只检查 RTL 命名规则。[Omni 校验](../../rtl/core/mosaic_chimera_ctrl.sv#L304) · [Nano 校验](../../rtl/core/mosaic_chimera_nano_mcu_fe.sv#L970) |
| P1-CORE-03 | 启用可选 Svadu 后，PTW 修改先前读出的叶 PTE 并走普通写回，缺少跨 hart 原子比较的证据。独立 AXI 产品桥另有 exclusive 完成状态缺口，支持 exclusive 的从端可以用 OKAY 表示条件写失败。集群 C8 不经过这个独立桥。 | 分开验收并发 PTE 修改的保留及重走页表，以及独占成功、条件失败、总线错误的架构结果。另计 PTW 为一致性所做的排空成本。[PTW](../../rtl/core/mosaic_ptw.sv#L599) · [独立 AXI 桥](../../products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv#L1165) |
| P1-CORE-04 | Zkt 约束指定指令对操作数值的执行时延。共享 MDU、预测器和 Tile-L0 值得做跨上下文隔离审查。原稿没有给出可判定 Zkt 失配的测量。 | 固定指令及资源占用，改变数据，观察对应指令的执行时延。跨上下文状态残留使用独立的威胁模型与验收标准。[RISC-V Zkt 规范](https://docs.riscv.org/reference/isa/v20240411/unpriv/scalar-crypto.html) |
| P2-CORE-05 | 当前 TLB 命中路径对 V=1 有旁路条件。实际代价取决于翻译是否启用、缓存与 workload。W4_STD_PROD 的 RVV 审计在其标注基线记录 `PARTIAL_WITH_FAIL_CLOSED_GAPS_DOCUMENTED`。 | 给当前提交采集 guest 的 walk 次数、周期和工作集，核对 RVV 指令组、精确 trap 和实际软件栈。KVM 可用性和每条指令的固定访存次数均缺实测。[TLB](../../rtl/core/mosaic_tlb.sv#L809) · [RVV 逐组审计及基线](rvv10_completeness_audit.json) |

## 五、Track C 性能与预测器

**P1-PERF-01 · Dhrystone 的退化和候选收益可重现。** 这次从 Git 分别提取四份输入，生成 W4_STD_PROD 配置，用单个有效宽度 4 的 W4、DMEM 延迟 18 拍运行原生 profiler。donor、Pod L0 均关闭。候选只改变两条 load 通道对 SQ 头前移的重试判定，修改后的 LQ 源文件与原稿实验文件逐字节匹配。原临时探针即使超时也返回 0，只打印 tohost。此次由正式 profiler 检查退出条件、tohost 及四个 64 位签名字，并用同一 ELF 独立运行 Spike 核对四字。[正式计分路径](../../sim/tb/tb_w25_5_perf_profiler.cpp#L932) · [构建身份与计数](w26_carbon_review_replay.json)

| Dhrystone 构建 | 计时区周期 | 退休指令 | IPC | profiler 报告的 BadSpec |
|---|---:|---:|---:|---:|
| 冻结基线 `a401b040` | 45,997 | 109,820 | 2.3875 | 9.48% |
| Track C `26d4a98c`，early 开 | 52,828 | 109,820 | 2.0788 | 6.55% |
| 同提交，early 关 | 46,089 | 109,820 | 2.3828 | 6.37% |
| 同提交，early 开，两通道候选 | 44,771 | 109,820 | 2.4529 | 6.08% |

与原版 Track C 相比，候选少用 8,057 拍，周期下降 15.25%，IPC 提升约 18.00%。与冻结基线相比，IPC 提升约 2.74%。早期交接稿另记 52,796 拍及基线 BadSpec 1.3%。本轮 Track C 原版为 52,828 拍，冻结基线的 BadSpec 为 9.48%。IPC 使用程序计时区，profiler 的 TMA 使用运行前后 PMU 差值。原稿所述约 20 拍最终解除的停顿与重复重试相容，但单项 A/B 不足以分解全部丢失周期，或证明放宽重试在任何内存顺序下都正确。[先前测量](w26_midwave_handoff_and_audit.md) · [复核数据](w26_carbon_review_replay.json)

在相同四份构建上继续跑完整五项。每格为计时区周期，越小越好。四份各 5/5，共 20 组运行通过签名与退休计数交叉核对。ILP4 由 profiler 现场编译。四份生成 ELF 的文件哈希不同，入口、五个实际加载段的地址、长度、内容及 Spike 四字签名均相同。

| 工作负载 | 冻结基线 | Track C 原版 | early 关 | 两通道候选 | 候选相对原版的周期变化 |
|---|---:|---:|---:|---:|---:|
| CoreMark | 131,102 | 125,567 | 133,694 | 125,108 | −0.37% |
| Dhrystone | 45,997 | 52,828 | 46,089 | 44,771 | −15.25% |
| ILP4 matvec | 23,216 | 23,618 | 23,588 | 23,618 | 0.00% |
| FP/vector | 28,789 | 28,758 | 28,758 | 28,758 | 0.00% |
| General stress | 283,464 | 284,220 | 284,105 | 279,981 | −1.49% |

候选在 Dhrystone、CoreMark、General stress 上比 Track C 原版省周期。ILP4 和 FP/vector 两项与原版持平，其中 ILP4 比冻结基线多 402 拍（+1.73%）。这五项结果还没有覆盖 Pod、集群、分支恢复中的访存次序和长时间运行。[四份构建、ELF 与签名](w26_carbon_review_replay.json)

**P2-PERF-02 · 产品几何与单元配置。** W4 产品配置生成器使用 BTB 128、RAS 16，核内另有 16 项推测及退休返回栈，SKU 的 BR_CKPTS 为 8。同步 SRAM BTB 在 512/1024 的单元配置中，连续训练 16 个不同 set 后命中 9 个，间隔两拍训练后命中 16 个。缺少产品几何下的分支代价、面积与应用收益。流水乘法 `II=1` 已有独立与执行通路证据，WCB 仍为独立模块，Track C 仍在单独分支。原稿的“25% 生效度”没有硬件计量定义。[配置生成器](../../products/w4_chimera_mpu/scripts/gen_product_manifest.py#L209) · [预测器及乘法计分](w26_platform_gap_review.md)

## 六、ICsprout55 与 AWS F2

| 原 ID / 对象 | 有据可查的结果 | 尚欠的交付 |
|---|---|---|
| 独立 4-entry WCB | 2.5 ns 目标，理想时钟、global route，寄存器到寄存器 STA 折算的 TT 为 342.49 → 357.22 MHz，SS 为 **180.41 → 189.11 MHz**，FF 为 529.77 → 550.51 MHz。候选 SS setup slack 仍为 −2.7880 ns。 | 在产品接入后以实际时钟树、完整约束、布线寄生重测。[WCB 面积、时序和重跑](w26_wcb_owner_review.json) |
| P2-CHIM-02 · 完整 Chimera 前端 | `625abf23` 对 `4a8caabb`，20 颗 SRAM，16.6 ns 约束。首次 GRT 后，SS 的 WNS −0.411875 → −0.323626 ns，TNS −12.361263 → −18.196066 ns，负 setup 端点 **123 → 166**。TT setup WNS +5.919342 → +4.771942 ns。候选的 SS 最坏端点为 `native_out_pc_o[131]`。 | 最坏点略有改善，负端点与总负裕量均增加。GRT 导出 SPEF，三个角共用名义线模型。需核对 PC 在 valid、flush、rollback 下的接口语义，再在同约束下比较改动。详细布线、提取与整核 STA 仍待完成。[逐阶段物理收据](w26_ics55_full_fe_physical_ab.json) · [端口逻辑](../../rtl/core/mosaic_chimera_v25_fe.sv#L759) |
| P1-F2-01 · XCVU47P | Wave 25.5 在 W4_POD_F2 的历史估计为 844,077 CL LUT6，约 64.75%，项目目标 ≤65%。ASIC 乘法器的 kGE 和 FPGA 的 LUT6 无直接换算。W4 Pod F2 的 TLB 为 2 sets × 2 ways，该配置 manifest 给出 0 PMP entries。两个对应 CL 接线的 SEIP 固定为 0。 | 缺当前 CL 同配置的资源报告、shell 后时序、DCP、AFI、上板和 OS 启动收据。记录启动环境的中断、时钟、内存和设备树，再给出 Linux 启动结论。已有 Verilator CL 身份验证和本地 HDK dry-run。[历史资源口径](w25_5_w4_w8_perf_profiling_and_pareto.json) · [CL 参数](../../products/w4_chimera_mpu/fpga/aws_f2/cl_mosaicrv.sv#L75) · [F2 manifest](../../products/w4_chimera_mpu/fpga/aws_f2/scripts/gen_f2_pod_manifest.py#L55) |

局部 `emit_policy` 的 1/2/4/8 lane 组合等价以及 R01 的 14 个 RTL 文件命名检查各有独立范围。从空目录复跑物理 A/B 时，先生成两份综合网表，再按收据的 `replay.stage_order` 完成 place、CTS、GRT 及对应 STA。直接运行 GRT 依赖已有的前序产物。[局部与完整前端口径](w26_second_dirty_worker_handoff.md) · [完整流程](w26_ics55_full_fe_physical_ab.json)

## 七、发布证据与防御性检查

| 原 ID / 检查 | 审查结果 | worker 验收 |
|---|---|---|
| P2-VER-01 · RVA23 | 本轮 p3 的 `--require-claim` 返回 `CLAIM_INCOMPLETE`、0/60、退出 1。设计 ID 为 `79188ccb3e12be376da2701c6f1432fd4df210507c32f9511f0b7456229d33c2`。门槛负控另跑为 39/39、退出 0。0/60 统计同设计身份下可接受的必选条款证据。 | 在冻结输入上重建条款绑定、独立参考及收据后复查。集群 runner 在编译后才哈希部分源文件，并发改动可造成错配。产品的 `ELAB_CFG_HASH` 也没有覆盖预测 SRAM、BTB/RAS 等全部实现参数。记录实际编译输入、产物及证据身份。[收据生成位置](../../scripts/run_w26_moxor_cluster.py#L176) · [产品配置哈希](../../products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv#L285) |
| P3-HYG-01 · 可观测性 | 集群的单在途 AXI 返回缺 RID/BID 诊断，NC/SBA 单拍读缺 RLAST 核对。独立 AXI 桥形式观测与有限 `CACHEABLE_END` 的综合判定存在差别。Track C 有四处实验宏，三处在 dispatch、一处在 core。 | 对错误来源和合法从端错误分别计数，有限地址上界下对齐实现与形式观测，性能配置保留可追溯的开关值。[返回路由](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L4994) · [独立桥形式观测](../../products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv#L685) |
| 本轮新增 · 文档门槛的错误处理 | 隔离构建在 `build/` 留下 16 份历史 Markdown 副本时，`make check-docs` 把它们计入规划文档。底层抛出含元组的库存断言，包装器又把元组传给单个 `%r`，以 TypeError 遮住原始诊断。移走本次生成的 16 份副本后，同一门槛通过。`check-records` 和 `check-isolation` 分别通过。 | 限定规划文件的扫描范围，并验证包含多个字段的断言也能打印完整原因，以预期状态退出。文档门槛另外需要针对本报告的链接和数据校验。[库存规则](../../tools/check_docs.py#L62) · [异常处理](../../tools/check_docs.py#L119) |

## 八、目标平台与 worker 接手顺序

| 对标对象 | 对标基准 | MosaicRV 仍缺的证据 |
|---|---|---|
| Intel Processor N100 | 4 核/4 线程、最高 3.4 GHz、6 MB 缓存。[Intel 产品规格](https://www.intel.com/content/www/us/en/products/sku/231803/intel-processor-n100-6m-cache-up-to-3-40-ghz/specifications.html) | 同源工作负载的原生耗时、持续频率、整机功耗和每任务能耗。W4 的 RTL 周期须配合可持续的整核时钟换算。 |
| 香山昆明湖 V2 典型核 | 6 译码、6 重命名、8 提交，ROB160、LQ72/SQ56，L2 512 KiB–1 MiB。[香山典型配置](https://docs.xiangshan.cc/projects/user-guide/zh-cn/kunminghu-v2/typical-configuration/) | W4 为 4/4/4、ROB128、LQ32/SQ24。当前集群顶层默认物理 L2 数据槽为 32 KiB。需在相同 RISC-V 工作负载下比较有效窗口、缓存命中、内存并行度与速率。[MosaicRV 配置及几何](w26_platform_gap_review.md) |
| Intel Xeon Sapphire Rapids，8480+ | 56 核/112 线程、105 MB 缓存、8 通道内存。[Intel 产品规格](https://www.intel.com/content/www/us/en/products/sku/231746/intel-xeon-platinum-8480-processor-105m-cache-2-00-ghz/specifications.html) | 从双 hart 扩展到多核时的一致性、持续带宽、NUMA、错误恢复与 OS 压力测量。分开报告单线程和多核吞吐。 |
| Intel Xeon Emerald Rapids，8592+ | 64 核/128 线程、320 MB 缓存、8 通道内存。[Intel 产品规格](https://www.intel.com/content/www/us/en/products/sku/237261/intel-xeon-platinum-8592-processor-320m-cache-1-90-ghz/specifications.html) | 增加大于末级缓存的工作集、跨核共享写及尾延迟，对齐平台配置和线程放置。两款 Xeon 分别给出实机结果。 |

1. **Phase A，正确性与证据。** 先处理已有双几何失败的 PBMT 窄读，并保留 C8 修复前后的对照。并行可验收的两项是 AXI 的在途握手/本地已接收写归宿，以及 W2 最终设备端的副作用契约。取指保护与 LSQ 年龄按对应 ID 建立属性。冻结 RTL 后重建 p3 发布证据。[C8 重放命令](w26_second_dirty_worker_handoff.md) · [T9 重放命令](w26_platform_gap_review.md)
2. **Phase B，性能与集成。** Track C 候选先补转发、回绕、晚解析、flush 的正确性，再按工作负载保留前后周期和签名。WCB 接入与 BTB/RAS 扩容各自保留开关和面积/时序对照。对目标平台采用同算法、同输入及同结果校验。[性能基线](w26_carbon_review_replay.json)
3. **Phase C，物理与系统。** ICsprout55 继续跟踪全部负端点与 TNS，闭合详细布线后的 setup/hold。F2 先取得当前 CL 的资源和时序，再补 AFI、板上运行及 OS 收据。原稿为这些阶段列出的新 SBY 名称和验收目标仍是待建工作。[物理阶段](w26_ics55_full_fe_physical_ab.json) · [F2 工程入口](../../products/w4_chimera_mpu/fpga/aws_f2/README.md)
