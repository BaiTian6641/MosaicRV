# Wave 26 实现审查与目标平台差距

2026-12-09。审查分支 `codex/w26-final-polish`，快照 `80de271ab64610fffbf2da8ef638aa771dc5e958`，其中集群功能提交为 `e37d60bef5a966910cbcdd9f5eef3ab2337fa4cc`。

**现有双 hart 脏行修复保住了缓存读路径。新的总线宽度检查在两种几何都失败。** 普通 RAM 上的程序签名完全正确，实际发出的 NC 字读、IO 字节读却都扩大成了 8 字节。独立重放当前源码的 RVA23 发布门槛得到 0/60。本轮还定位了钳位、故障地址隔离和两类原子更新的实现缺口。前三节给出 worker 的修复位置、观测点和验收条件。[上轮两条脏行修复前后对照](w26_second_dirty_worker_handoff.md)

## 1. 六项高优先级实现发现

| 优先级与证据 | 触发条件、影响与对应实现 | worker 验收 |
|---|---|---|
| P1 · 集群 RTL 实测 · Svpbmt 窄读 | NC 接收时保存地址、掩码和数据，漏存请求宽度。读地址低三位清零，仲裁器固定 `ARSIZE=3`。两个几何的真实 `LWU`、`LBU` 均命中此路径。内存中数值正确仍可能多读设备寄存器的其他字节。内置低地址 MMIO 有独立路径。本行的测量针对 RAM 物理窗口上的 NC/IO 属性。 | 保留原地址、宽度和 AXI lane 位置。用 8/16/32/64 位事务记录总线地址、SIZE、LEN、写掩码与各字节设备访问次数。先使下节两个红项转绿。代码在[NC 地址](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L1958)、[请求锁存](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L2442)、[读仲裁](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L4764)与[写仲裁](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L4892)。 |
| P1 · RTL 静态 · AXI 写握手被钳位截断 | `AXW_SEND` 已向外呈现 VALID，READY 尚低时，clamp 可直接拉低 AWVALID 或 WVALID。若 AW 已握手而 W 尚未全部送完，从端仍有待完成的写事务。持续钳位使发送状态无法等到两个完成标志。C8 的钳位发生在错误 B 已被接收之后。 | 把停止接收新写和已对外承担的事务分开。若安全目标要求立即停止，应定义与下游协同复位或隔离的契约。对 AW、W 分别断言 stall 下 VALID 和载荷保持，核对剩余拍、唯一的 B 和恢复。位置在[发送状态](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L4919)与[写通道](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L4959)。[Arm AXI 握手规则](https://developer.arm.com/-/media/Arm%20Developer%20Community/PDF/IHI0022H_amba_axi_protocol_spec.pdf?hash=6325311012DDADF238C35A6C0FD734E520754F82&la=en&revision=71bd7c57-2ed7-487b-bc3e-68c4ab56fa5f#page=41) |
| P1 · RTL 静态 · 已接收的 NC/SBA 写缺少错误完成 | NC 或调试 SBA 已接收一笔写，尚在做维护或等待外部写仲裁时，持续钳位把写请求资格清零。`NC_AXI_REQ` 和 `CM_SBA_AXI_REQ` 都只等 ACK。即使下游空闲，它们也无法向 hart 或调试模块返回结果。这个窗口甚至可以发生在外部没有举起任何 VALID 的时候。 | 对已接收、尚未向 AXI 交付的写返回一次明确错误，释放发起端和共享维护资源。分别检查 CPU 响应、SBA 错误和后续请求进展。位置在[NC 写请求](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L1959)、[NC 等待](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L2461)、[SBA 写请求](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L1934)与[SBA 等待](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L2395)。 |
| P1 · RTL 静态 · 直读路径没有消费 bank 的写回隔离状态 | bank 在 TL A 接收时检查行隔离和整 bank 隔离。CMO 的 READY 只表明 bank 可接受维护请求，接口未返回该地址的故障状态。NC 读随后直接向 AXI 发请求，SBA RAM 读也经维护后走直读。在写回已失败且 backing 仍旧的情况下，这两条路径缺少拒收该值的条件。本轮未取得这两条路径的端到端旧值轨迹。 | 先明确可继续运行时物理地址的隔离范围。为允许的 NC 别名、SBA 和 DMA 读建立同一故障查询或等价的全局停止契约，分别覆盖行级、bank 级和健康地址。CPU 与外部发起端各自核对数据或错误。位置在[bank CMO 与 TL A](../../rtl/core/mosaic_l2_bank.sv#L1088)、[维护端口](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L1890)与[直读响应](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L4791)。 |
| P1 · RTL 静态 · Svadu 的 A/D 更新缺少对原 PTE 的原子比较 | 启用 ADUE 后，walker 将先前读出的整条 PTE 与 A/D 位做 OR，随后以全字节使能写回。指令、数据两个 walker 走的核外接口都标为普通读写。读和写之间另一 hart 对该 PTE 的有效修改可能被先前值覆盖。Svade 的缺位异常走另一分支。 | 在一致性域原子比较原叶 PTE 并更新，比较失败后重新遍历，或提供覆盖读、检查、写的等价序列化。验证并发更新被保留、访问错误及取消行为，并使功能声明与可启用的模式一致。位置在[walker 写数据](../../rtl/core/mosaic_ptw.sv#L599)、[完成状态](../../rtl/core/mosaic_ptw.sv#L959)、[核外端口](../../rtl/core/mosaic_core.sv#L21586)与[强制 Svade 条款](../../config/validation/rva23_acceptance.json#L2030)。[RISC-V 特权规范](https://docs.riscv.org/reference/isa/_attachments/riscv-privileged.pdf#page=142) |
| P1 · RTL 静态 · 独立 AXI4 产品桥丢失 exclusive write 失败状态 | 对支持独占监视器的从端，独占写返回 OKAY 可以表示本次写没有生效。桥输出 AWLOCK，但在 B 通道仅将 SLVERR、DECERR 和 BID 错配判为错误。独占失败与成功交给核的结果相同。现有产品测试从端对有效的带锁写固定返回 EXOKAY。此问题属于独立 AXI4 产品桥，双 hart C8 使用的是 TileLink 集群。 | 传递独占成功状态，按指令语义处理失败。读改写需要在失败后重新执行原子操作或由互连提供等价原语。分别核对竞争成功、竞争失败、总线错误下的架构结果与内存。位置在[产品桥 B 响应](../../products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv#L1165)和[测试从端](../../products/w4_chimera_mpu/verify/tb_w4_axi4.cpp#L372)。[Arm 独占访问语义](https://documentation-service.arm.com/static/68b03beb01ae952d9559f9eb#page=112) |

### 窄读实测与重放

以同一版本的两核 W4_STD_PROD、2 bank、16 sets、AXI64 模型运行 T9。保留原 VirtIO DMA、PMA/NC/IO 的 64 位读写和邮箱检查，只在测试程序加入两个正常的窄读，并在 AXI 握手处采集 SIZE。窄读的 backing 是普通测试 RAM。每个几何各执行一次，两个窄读涉及的 8 字节窗口各只观察到一笔 AR。[审查用测试差异](w26_pbmt_width_review.patch)

| 真实指令 | 应有的 ARADDR / ARSIZE | 4:4 观测 | 4:2 观测 |
|---|---|---|---|
| NC `LWU` | `0x8002100c / 2` | `0x80021008 / 3`，LEN 0，CACHE 2 | 相同 |
| IO `LBU` | `0x8002200b / 0` | `0x80022008 / 3`，LEN 0，CACHE 0 | 相同 |
| 邮箱、回归 | `0xddddeeeeeeee2255` | 精确匹配，7 过、2 败，退出 1 | 精确匹配，7 过、2 败，退出 1 |

在两份模型的 NC 入口另外采样 VALID/READY 握手，hart 0 交付的两笔读分别是 `0x8002100c, size=2, PBMT=1` 和 `0x8002200b, size=0, PBMT=2`，WE 都为零。宽度在核与集群的交界处仍然正确。IO 的设备语义要求保留访问范围。NC 用例检验本项目旁路保留原事务的约定，普通可修改内存允许哪些拓宽另取决于平台契约。测试用 RAM 无读副作用，本轮观察到的错误是总线访问范围。[L1 旁路约定](../../rtl/core/mosaic_l1_cache_path.sv#L23) · [Arm 内存属性](https://documentation-service.arm.com/static/68b03beb01ae952d9559f9eb#page=69)

以下命令从仓库根目录执行，`patch -o` 把测试写到 build 目录。修复后 T9 的验收为每种几何 9 过、0 败，退出 0。当前版本会分别报告两个宽度检查失败。

```sh
(
set -eu
review=build/w26_platform_review
mkdir -p "$review"
patch -s -o "$review/t9.cpp" sim/tb/tb_w24_top0_cluster_dma_coh.cpp < results/reports/w26_pbmt_width_review.patch
inc="$(verilator --getenv VERILATOR_ROOT)/include"
status=0
for ways in 4 2; do
  python3 -B scripts/run_w26_moxor_cluster.py --data-ways "$ways" --out "$review/cluster"
  obj="$review/cluster/4x$ways/obj"
  c++ -O1 -std=c++17 -DTB_MODE_CLUSTER_2C -I"$obj" -I"$inc" -I"$inc/vltstd" \
    "$review/t9.cpp" "$obj/Vw4_cluster_top__ALL.a" "$obj/verilated.o" \
    "$obj/verilated_dpi.o" "$obj/verilated_threads.o" -pthread -o "$review/t9_4x$ways"
  "$review/t9_4x$ways" --pbmt-width || status=1
done
exit "$status"
)
```

测试底稿 SHA-256 为 `06e0aba940cb576994bdcfd6a70465efb3d5dd9c842a1425199916a90df2cfd7`，应用差异后的 C++ 为 `8da7686dace5ec703f4dbe98a579551a90798814784203666e72a4739e1efd22`。本轮重用与 C8 配套的 Verilator 5.052 RTL 模型归档，4:4 为 `6eecd3ba51592d4e0b5607f7c5cc69cb3ca531e13f8874a40d92fd1338730ad2`，4:2 为 `104161ea3e441ff53cfeff0c2298b5df261ef0aba073d42f417c986fd00db4d5`。重新链接了审查用测试程序。[原 T9](../../sim/tb/tb_w24_top0_cluster_dma_coh.cpp#L1517) · [对应集群模型和输入身份](w26_second_dirty_ab.json)

## 2. 发布门槛、形式证明与防御性检查

| 对象 | 本轮结果或静态发现 | worker 交付 |
|---|---|---|
| RVA23S64 发布门槛 | 工作区和独立提取的提交快照均为 `CLAIM_INCOMPLETE`，0/60，退出 1。独立目录用该提交的 RTL、sim、配置、工具及门槛所读的已提交证据，新生 p1/p3 manifest，无原工作区的二进制。p3 重新计算的设计 ID 为 `79188ccb3e12be376da2701c6f1432fd4df210507c32f9511f0b7456229d33c2`。提交内 discovery 记录始于 `b6c4e2ff`，工作区旧记录为 `f56801c5`。后者的 60/60 绑定 `ca9d654e`。 | 按最终 RTL 重新编译所需的 p1/p3 单元、discovery、独立参考和对照，核验原始记录，在干净目录通过正负门槛后再发布。0/60 计的是缺少相符证据的强制条款。[验收门槛](../../tools/check_rva23_acceptance.py) · [正控记录](../unit/core.discovery/p3/result.json) |
| C1–C8 双 hart 回归 | 本轮重放两个已核对 SHA-256 的集群二进制，4:4、4:2 各 275 过、0 败。上轮 C8 是每种 12 个场景，修前每种 44/48、修后每种 48/48。修后 Y 在 hart 1 上触发 `mcause=5`。 | 保留原签名，另行验收第 1 节的不同路径和时序窗口。[集群 A/B 收据](w26_second_dirty_ab.json) |
| SBY、W2 与 WCB | 归档的 4:4、4:2 bank 各有一项归纳证明和一项钳位 cover。证明配置为 2 masters、2 sets、PA16、AXI128。W2 产品仿真 20/20，共享 VPU 与三模控制器有独立证明。WCB 单模块设备写 1,221 进、1,221 出，另有小几何归纳、BMC 和 cover。 | 集群 RTL 和外设需要各自的握手、错误和进展性质。WCB 尚未实例化在 W4 产品数据路径，集成后要检查 MMIO 写、FENCE 完成点和下游错误。[bank/W2/WCB 证据范围](w26_second_dirty_worker_handoff.md#sby-证明范围) · [WCB 计数](w26_wcb_owner_review.json) |
| P2 · cluster 收据身份 | Verilator 建模后运行仿真，结束才重读源码、生成包和 HEAD 计算身份。若共享工作树在建模与写收据之间变化，收据可把新源码与旧二进制配对。历史 C8 的两份模型另有逐文件核对。 | 从冻结输入建模或做前后散列比对，变动即拒发收据。记录实际编译进的清单和二进制身份。[建模和采样顺序](../../scripts/run_w26_moxor_cluster.py#L112) · [后读源码](../../scripts/run_w26_moxor_cluster.py#L176) |
| P2 · 集群 AXI 返回身份 | cluster 顶层把 RID/BID 仅归入 unused。正常合规的单在途从端可工作，返回错 ID 时缺少归属诊断。NC/SBA 单拍读也未核对 RLAST。 | 在已经使用的单在途状态中核对期望 ID 和最后一拍，记录协议错误并完成隔离。区分从端协议故障与合法 SLVERR/DECERR。[返回路由](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L4790) · [ID 处理](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L5007) |
| P2 · 产品配置与前端 | 产品生成器固定 BTB 128、RAS 16。512/1024 的单元测量属于另一种几何。核内取指还有独立的 16 项推测/提交返回栈。`ELAB_CFG_HASH` 的参数也未覆盖 SYNC_PRED_SRAM、Tile-L0 或 BTB/RAS 深度。只校验此 hash 无法区别这些实现，F2 部分特性有另行检查。 | 把实际配置和独立前端栈带进溯源。需要扩大时先检查持续训练吞吐、重定向恢复和按 workload 的 miss 代价。[生成器](../../products/w4_chimera_mpu/scripts/gen_product_manifest.py#L209) · [核内返回栈](../../rtl/core/mosaic_core.sv#L3611) · [硬件身份参数](../../products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv#L285) |
| P3 · 独立 AXI 桥的形式观测 | 有限 `CACHEABLE_END` 的综合逻辑检查上下界，形式观测的读写 cache-match 只检查下界。默认上界为全 1，掩盖了非默认配置的不一致。 | 观测与实现共用上下界判定，增加一个有限上界的证明任务，覆盖边界内外。[综合判定](../../products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv#L321) · [形式观测](../../products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv#L685) · [断言](../../products/w4_chimera_mpu/verify/axi4_bridge_harness.sv#L355) |
| F2 负控的提交状态 | 审查提交的 Makefile 将任何非零退出视为预期拒绝，进程启动失败也可误报。当前工作区已有一份修改，核对退出码 1 和对应字段诊断。 | 交付时带上经验证的负控规则，记录本地 CL 仿真、实际 DCP/AFI 和板上运行各自的身份与结果。[Makefile](../../products/w4_chimera_mpu/fpga/aws_f2/Makefile#L279) · [F2 验证范围](../../products/w4_chimera_mpu/fpga/aws_f2/README.md) |

## 3. 四个对标平台

W4_STD_PROD 配置为 4 译码、4 重命名、4 提交，ROB128、整数 PRF160、LQ32/SQ24、64 KiB L1I 与 64 KiB L1D、VLEN128。集群顶层默认 4 bank × 32 sets × 4 data ways × 64 B，即 **32 KiB 物理 L2 数据槽**。本次双核用 2 bank × 16 sets，4:4 为 8 KiB，4:2 为 4 KiB。这些是物理数据槽容量，MoXOR 的逻辑 tag 容量和压缩收益另计。此前 Pareto 表的 256 KiB–2 MiB 属于选型范围。W8 的 SPLIT 有两个独立 hart，FUSED 为单 hart 借用另一片后端，DCLS 的另一份执行承担校验。[W4 SKU](../../products/w4_chimera_mpu/sku/w4_chimera_mpu_std_prod.json) · [集群默认值](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv#L78) · [Pod 和资源消融](w25_5_w4_w8_perf_profiling_and_pareto.md)

| 平台和公开规格 | MosaicRV 目前最欠缺的能力或证据 | 可比较的验收输出 |
|---|---|---|
| **Intel Processor N100**。Intel 官方品名为 Processor N100。4 核/4 线程，最高睿频 3.4 GHz，6 MB Smart Cache，单内存通道，6 W TDP，支持 AVX2。[Intel 规格](https://www.intel.com/content/www/us/en/products/sku/231803/intel-processor-n100-6m-cache-up-to-3-40-ghz/specifications.html) | W4 已有短 ELF 的 RTL 周期和 PMU，尚缺同工作量的 N100 原生实机对照、W4 提交版本的可持续整核时钟、整机内存延迟和每任务能量。跨 ISA 的退休条数也不相等。 | 同源码、输入、输出校验，分别生成 x86-64 与 RV64 程序。报告单线程延迟、四线程稳态吞吐、缓存内外的工作集、同供电边界的焦耳/任务，附编译参数、频率策略和重复测量。TDP 单列。 |
| **香山昆明湖 V2 典型核**。6 译码/重命名、8 提交、ROB160、整数物理寄存器 224、LQ72/SQ56，L1I/D 各可配 64/128 KiB，L2 512 KiB–1 MiB、8 路，L3 2–16 MiB。[香山 V2 典型配置](https://docs.xiangshan.cc/projects/user-guide/zh-cn/kunminghu-v2/typical-configuration/) | W4 的窗口、访存队列、每拍提交和当前集群 L2 几何均有可量化差距。W8 的单拍峰值还缺同一工作负载下的持续退休、分支恢复和内存并行度对照。历史 ILP4 的 2.479× 包含 MSHR 升级。同为 MSHR8 时，单 W4 对 FUSED 是 39,025 对 32,366 周期，约 1.206×。[原始周期](w25_5_w4_w8_perf_profiling_and_pareto.json) | 在共同 ISA 子集上用同一二进制和输出，披露双方版本、核心数、缓存及内存模型。分别测单 hart、分支重定向、MPKI、在途 miss、内存延迟与有效带宽。 |
| **第四代 Xeon Sapphire Rapids**，代表 SKU 为 Platinum 8480+。56 核/112 线程，105 MB 缓存，8 通道 ECC DDR5-4800（1 DPC），2S，最多 4 条 16 GT/s UPI，支持 AVX-512/AMX。[Intel 8480+](https://www.intel.com/content/www/us/en/products/sku/231746/intel-xeon-platinum-8480-processor-105m-cache-2-00-ghz/specifications.html) | 两 hart 的 RAS 回归只覆盖小规模一致性。当前证据未交付相当规模的多核一致性、双插槽 NUMA、端到端内存 ECC、系统错误报告与恢复。向量或矩阵工作负载也缺双方同精度吞吐。 | 从单插槽共享写压力、CPU/DMA 一致性、带宽饱和点、可纠正与不可纠正错误恢复开始。跨插槽本地/远端延迟和设备吞吐须用相应硬件单独测量。 |
| **第五代 Xeon Emerald Rapids**，代表 SKU 为 Platinum 8592+。64 核/128 线程，320 MB 缓存，8 通道 ECC DDR5-5600（1 DPC），2S，最多 4 条 20 GT/s UPI。两代所选 SKU 均为 80 条 PCIe 5.0 lanes。[Intel 8592+](https://www.intel.com/content/www/us/en/products/sku/237261/intel-xeon-platinum-8592-processor-320m-cache-1-90-ghz/specifications.html) · [Intel 8480+](https://www.intel.com/content/www/us/en/products/sku/231746/intel-xeon-platinum-8480-processor-105m-cache-2-00-ghz/specifications.html) | 大共享缓存、持续带宽、多设备 I/O 和跨插槽扩展差距进一步拉大。目前的 AXI64 RTL、VirtIO 测试和单 bank 纠错记录无法给出对应吞吐、隔离范围及尾延迟。 | 用跨越各级缓存的工作集给出带宽/延迟曲线，报告独立 hart 扩展效率、共享写入压力和高分位延迟。设备并发、链路出错及恢复给出系统级证据。 |

### ICsprout55 与执行顺序

4-entry WCB 在 SS 的局部寄存器到寄存器 STA 折算为 180.41 → 189.11 MHz。20 个 SRAM 的完整 Chimera 前端在 16.6 ns 目标、首次全局布线后，SS 全路径 WNS 为 −0.3236 ns，TNS 为 −18.1961 ns，166 个负端点。这里尚无 W4 整核或 W8 Pod 的硅上持续频率和功耗。跨机速度或能耗比需要等到同工作量、同计量边界的结果才能填写。[WCB 时序](w26_wcb_owner_review.json) · [完整前端物理收据](w26_ics55_full_fe_physical_ab.json)

1. 内存和互连 worker 先将窄读两项变绿，保留双几何 C1–C8 基线，再关闭已接收事务的完成、隔离状态传播和总线握手问题。
2. MMU 与独立 AXI 桥分别补齐条件更新语义，保留成功、竞争和总线错误三类独立判据。发布 worker 在最终源码冻结后刷新 p1/p3 收据和两类门槛。
3. 性能 worker 先交 N100 单线程/四线程和昆明湖 V2 的同任务结果，列出测试平台、编译选项、时钟和内存边界。物理 worker 独立交整核全角时序。Xeon 的 NUMA、I/O 和 RAS 按系统能力逐项验收。
