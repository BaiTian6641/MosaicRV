# Wave 26 双 hart 写回、W2、WCB 与 ICsprout55 交接

2026-12-09 · 分支 `codex/w26-final-polish` · 集群 RTL、回归和 SBY 规格提交 `e37d60bef5a966910cbcdd9f5eef3ab2337fa4cc`。

**第一条脏行 X 的写回失败并触发 sentinel 后，修复前 hart 1 能读到第二条脏行 Y 的整行 OLD。修复后，同一条 load 触发精确的 load access fault。** 4:4 和 4:2 都覆盖了 X/Y 同 bank 与跨 bank。两个 hart 实际执行 RV64 store/load，测试端只在 X 的 AXI 从端选择 BRESP。每种几何 12 个场景、48 项断言，旧路由各 44 过、4 败，修复版各 48 过、0 败。[逐场景 A/B、二进制和源码散列](w26_second_dirty_ab.json)

## 双 hart 集群实测

使用 Verilator 的 `w4_cluster_top`，W4_STD_PROD、两个 W4 hart、两个 L2 bank、每 bank 16 sets、4 个 tag way、4 或 2 个 data way、AXI64、缓存开启、RAS 模式 3、Pod 模式关闭。hart 0 写入并读回 X、Y 各 8 个新字，此时两条 backing line 仍是 OLD。hart 1 读 X 引起真正的私有脏行排空。X 的错误写回有 1 AW、8 W、1 B，B 延迟 9 拍。hart 0 随后驱逐 Y。只有观察到它退休至驱逐完成循环，测试端才放行 hart 1 的 Y load。主动释放和脏 probe 的测试数据输入全程关闭。[集群测试](../../sim/tb/tb_w24_moxor_l2_audit.cpp)

| 几何 | X/Y 所在 bank | 旧路由上 hart 1 的 Y 读值 | 旧路由 Y 的 peer AR 次数 | 修复后 Y 的带拒绝标记的 Put / AW / W / B | 修复后 hart 1 的 Y 结果 |
|---|---|---|---:|---|---|
| 4:4 | 0 / 0 | OLD，8/8 字符合 | 0 | 8 / 0 / 0 / 0 | 精确异常，Y 的 AR 为 0 |
| 4:4 | 0 / 1 | OLD，8/8 字符合 | 0 | 8 / 0 / 0 / 0 | 精确异常，Y 的 AR 为 0 |
| 4:2 | 0 / 0 | OLD，8/8 字符合 | 0 | 8 / 0 / 0 / 0 | 精确异常，Y 的 AR 为 0 |
| 4:2 | 0 / 1 | OLD，8/8 字符合 | 7 | 8 / 0 / 0 / 0 | 精确异常，Y 的 AR 为 0 |

每行分别实跑 SLVERR 和 DECERR。两者观测一致。4:4 的 0 次 AR 仍伴随 hart 返回 OLD，单看 DRAM 总线会漏判。hart 1 只在比较完 Y 的全部 64 B 后才能进入 OLD 或 NEW 循环。异常路径检查 `mcause=5`，X 的 `mepc=0x8000403c` 并执行 `mret`，Y 的 `mepc=0x80004090`。结果取自退休 PC，能区分精确异常、整行 OLD、整行 NEW、其他值和超时。

4:4 在第 2872 拍接收 X 的错误 B，第 2873 拍观察到钳位，第 4062 拍（跨 bank）或 4069 拍（同 bank）才接收 Y 的第一个 Put。4:2 对应为 2878、2879、4068 或 4075 拍。旧模型与重建旧路由的 24 条逐场景观测逐字节一致。通过默认入口重跑修复版的完整 C1–C8 集群回归，两种几何各为 275 过、0 败。[逐拍观测与完整回归计数](w26_second_dirty_ab.json)

**修复点。** 旧集群在本地结束被钳位的写。L1D 消耗了脏 beat，Y 的地址却没有到达 bank，后续 load 可返回旧副本。修复版沿 bridge 保留脏写回来源及钳位标记，bank 在接纳 Y 时记下物理行并返回拒绝。两种几何均观察到 8 个带标记的 Y Put，偏移掩码 `0xff`，Y backing 保持 OLD。跨 bank 用例使 X 所在 bank 的隔离无法掩盖 Y 的错误。同 bank 的第二个不同地址会把隔离范围扩大到全 bank。[集群路由](../../products/w4_chimera_mpu/cluster/w4_cluster_top.sv) · [TileLink bridge](../../products/w4_chimera_mpu/bus/w4_chimera_mpu_tilelink_bridge.sv) · [bank 隔离逻辑](../../rtl/core/mosaic_l2_bank.sv)

**正控。** X 返回 OKAY（sentinel 开或关），以及 X 返回错误但关闭 sentinel 时，Y 均完成 8 AW、64 W、8 B，backing 与 hart 1 都核对到完整 NEW。X 已失败而 sentinel 开启的 8 个场景中，修复版全部在 Y 上退休至精确异常处理循环。给定的 AXI 从端对失败写保留 OLD。系统复位后的恢复、下游部分写入和其他主设备需要单独取证。

## 版本和重放

| 用途 | 精确版本或构建方式 |
|---|---|
| W2、WCB 的功能基线 | `master@65bdea06` → `codex/w26-final-polish@4a8caabb`。W2 收据的后续端口和控制器版本也能在 `e37d60be` 按散列核对。 |
| 第二条脏行修复前 | 已保存的、能识别脏 Put 的旧 Verilator 模型在两种几何上重连了同一份 C8 测试。该中间模型以构建产物和输入指纹留存。可移植对照在 `e37d60be` 上只从 `ca9d654ef07d29a8103ec9591d27e701f433c2db` 提取原有的 DMEM 路由和握手逻辑，保留首条错误的来源标记、bank、测试程序和计分条件。 |
| 第二条脏行修复后 | `e37d60be` 的完整集群路由。两个版本各自按 4:4 和 4:2 独立展开。收据保留两侧输入身份、故障场景、控制组及旧模型复核。 |
| ICsprout55 完整前端 | `625abf23862b54af10906d2c7ace991330e19617` → `4a8caabb6adcf561d4984b105cf9c463281b8473`。这是两个版本间的完整前端变化。 |

从仓库根目录执行。四次运行各自生成收据。旧路由的模拟器应退出 1，runner 只有在 4 个指定用例均由 hart 逐字读出 OLD、其余断言通过时才将负控记为成功。

```sh
for w in 4 2; do
  python3 -B scripts/run_w26_moxor_cluster.py --data-ways "$w" --second-dirty-only \
    --clamp-route-from ca9d654e --report "build/before_4x${w}.json" || exit 1
  python3 -B scripts/run_w26_moxor_cluster.py --data-ways "$w" --second-dirty-only \
    --report "build/after_4x${w}.json" || exit 1
done
```

## SBY 证明范围

`l2_release_writeback.sby` 的顶层是独立 bank。两个几何各有 2 个 master、2 个 sets、16 位 PA、128 位 AXI，起始拍复位。`prove_44` 和 `prove_42` 均通过深度 5 基例及时间归纳。对任意受监视的物理行，失败的脏写回或已接纳的钳位 Put 必须留下隔离记录。拒绝的访问产生稳定的错误 D 响应，数据为零，并阻止该请求发起 refetch。它的入口是 bank 已接纳的请求。上面的集群实验验证私有 L1D 到这个入口的路径和对端 hart 的架构结果。[属性](../../formal/l2_wb_containment_props.svh) · [任务和参数](../../formal/l2_release_writeback.sby)

`clamp_cover_44/42` 在两种几何上均通过。第一种见证先重复钳位 X，再钳位 Y。第二种让后台 X 的错误 B 与 Y 的钳位同拍。两种序列都在第 15 步见证第三行 Z 被拒绝。集群表中的 Y 结果逐次来自两个 hart 的仿真。[bank 收据](w26_l2_bank_receipts.json)

```sh
sby -j 4 --prefix build/w26_c8_sby formal/l2_release_writeback.sby \
  prove_44 prove_42 clamp_cover_44 clamp_cover_42
```

## W2 和 WCB

本轮核对了两份存档收据列出的 RTL、测试和 SBY 输入散列，均与 `e37d60be` 一致。另行重跑独立 WCB 的 beat 配置，578,317 项检查、0 错，设备端再次得到 1,221 进、1,221 出。

| 项目 | RTL 仿真记录 | SBY 记录 | worker 接手边界 |
|---|---|---|---|
| W2 Pod，2×W1、共享 VLEN128、D=2 | 产品 20/20。两个同 tag 的依赖 vadd 各退休一次，主核在 56、65 拍，从核在 58、67 拍，后续外部 store 一次。从核 VRF 或比较器注错都在首拍钳位，cause `0x40`，外部写 0。 | 共享 VPU 的 BMC、归纳、cover 各 1 项，4 个变异按预期失败。三模控制器同样有 BMC、归纳、cover 各 1 项，1 个变异按预期失败。共享器证明使用符号执行管线。 | 这是 W2 产品 RTL 的退休和总线观测。扩展指令或改动 DCLS 时同时复查从核交付和外部写次数。[W2 收据与重放入口](w26_w2_lockstep_delivery.json) |
| 独立 WCB | 固定每项的 line/beat 接收者后，两路 READY 可同时拉高。beat 开启时 NC/IO 入队 1,221、设备写 1,221。line-only 为 292/292。恢复双路排空语义的变异为入队 1,248、设备写 1,354。 | 5 项正控含 2 项小几何无界证明、2 项 BMC、1 项 cover（12/12 可达）。5 个变异按预期失败。 | W4 产品尚未实例化 WCB。接入后按设备端响应检查 NC/IO 单次可见写、FENCE 完成点及出错行为。[WCB 收据、配置和命令](w26_wcb_owner_review.json) |

```sh
python3 -B scripts/run_w26_w2_lockstep.py --out build/w26_worker_w2 --report build/w26_worker_w2/result.json
verilator --cc --exe --build --top-module mosaic_wcb --Mdir build/w26_worker_wcb \
  rtl/core/mosaic_wcb.sv "$PWD/sim/tb/tb_w26_wcb_unit.cpp"
build/w26_worker_wcb/Vmosaic_wcb
sby -j 4 --prefix build/w26_worker_wcb_sby formal/wcb_coherence_ordering.sby
```

## ICsprout55 v2 提频结果

| 对象与阶段 | 基线 → 候选 | 可交付结论 |
|---|---|---|
| 4-lane emit/store 授权逻辑，9T SVT，global route、估算 RC | 最慢 I/O 延迟 TT 2.8318 → 1.6906 ns，SS 5.7226 → 3.4827 ns，FF 1.7941 → 1.0149 ns。映射面积 1,005.84 → 935.28 µm²。 | 局部组合路径三个角均缩短。1/2/4/8 lane 的组合等价另有 ABC PDR 证明。[物理 A/B](w26_ics55_emit_policy_ab.json) · [等价规格](../../formal/chimera_emit_policy.sby) |
| 4-entry WCB，2.5 ns 目标，global route、理想时钟 | R2R STA 折算为 TT 342.49 → 357.22 MHz，SS 180.41 → 189.11 MHz，FF 529.77 → 550.51 MHz。映射面积 51,333.84 → 50,604.48 µm²。 | 候选在 400 MHz 约束下的 R2R setup slack 分别为 −0.2994、−2.7880、+0.6835 ns。两次独立流程的网表和指标一致。[时序、布局与 PDK 身份](w26_wcb_owner_review.json) |
| 完整前端，20 个 SRAM，同宏配置，16.6 ns，CTS 后、数据路径修复前 | SS 全路径 setup WNS −1.8144 → −1.4298 ns，R2R setup slack +0.2525 → −0.1376 ns，setup TNS −530.83 → −997.53 ns。SS hold WNS −0.1963 → −0.0972 ns。 | 最差 setup 路径变短，但 SS 的负 setup 端点由 996 增到 1,328。全前端映射面积增加 0.356%。当前数据支持局部优化及完整前端的阶段比较，整核可运行频率仍待详细布线、提取和时序收敛。[完整前端物理收据](w26_ics55_full_fe_physical_ab.json) · [宏和综合收据](w26_ics55_full_fe_synth_ab.json) |

完整前端也已完成 CTS 后数据路径修复及首轮 global route。两版的全局布线 overflow 都是 0。下表使用同一 16.6 ns 目标、各自 global-route SPEF 和三个 Liberty 角。MHz 按 `1000 / (16.6 − setup slack)` 在原 I/O 预算上折算。芯片运行频率尚待详细布线、提取与签核。[三角 STA、网表与布局身份](w26_ics55_full_fe_physical_ab.json)

| 全前端 GRT | 全路径 setup WNS，ns | 全路径折算，MHz | R2R 折算，MHz | hold 最差裕量，ns |
|---|---:|---:|---:|---:|
| TT | +5.9193 → +4.7719 | 93.63 → 84.54 | 113.54 → 114.20 | +0.2143 → +0.1763 |
| SS | −0.4119 → −0.3236 | 58.78 → 59.09 | 60.71 → 60.21 | +0.3768 → +0.2737 |
| FF | +7.2180 → +6.5313 | 106.59 → 99.32 | 175.60 → 178.48 | +0.1260 → +0.1071 |

慢角的最差全路径改善 0.0882 ns，负 setup 端点从 123 增到 166，TNS 从 −12.36 变为 −18.20 ns。候选最差 SS 路径终止于 `native_out_pc_o[131]`。16.6 ns 目标仍有 setup 违例，计入 I/O 的 TT、FF 时序也有回退。[完整前端首轮 GRT 收据](w26_ics55_full_fe_physical_ab.json)

前端物理复跑从 `run_full_fe_synth_ab.py` 生成两份映射网表，再按物理收据的 `replay.stage_order` 执行布局、CTS、GRT 及各角 STA。该收据固定了 PDK、SRAM、工具镜像和两版 SDC 的身份。[综合入口](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/run_full_fe_synth_ab.py) · [物理入口](../../products/w4_chimera_mpu/pnr/icsprout55_chimera_omni/run_full_fe_physical_ab.py)

**交接验收。** 内存 worker 先重放四份 C8 并核对 Y 的退休结果和总线握手。W2/WCB worker 可按各自收据重建 RTL 与 SBY。物理 worker 从相同网表和约束继续处理 SS 的 166 个负端点，并在详细布线后复查三个角的 setup、hold 和 TNS。
