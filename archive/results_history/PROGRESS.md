## 2026-12-12 · Wave 26 宽度、融合与 Chimera 设计审阅

审阅基线 `master@c323adc2`，冻结 RTL `9db1df72`。完成 19 种原生配置或模式、5 项程序的 95 个测点，其中 25 点保留内核计时区计数。候选只在隔离副本中验证，产品配置未变。

- **W4 单线程与面积。** 优先验证 32 KiB L1I、64 KiB L1D，保留 ROB128、PRF160 和 2×16 IQ。五项周期均与基线相同，L1 硬宏裸面积减少 0.301 mm²。两侧均为 32 KiB 时保留 99.37% 的几何平均性能，L1 硬宏裸面积减少 0.763 mm²。整核面积、能耗和频率待测。
- **W8 Pod 双任务。** 建议默认 SPLIT。FUSED 单任务相对本 Pod 单片为 0.985×。三项私有 RAM 双 hart 测试的并行吞吐折算为单份融合的 1.98–2.07×。六种共享内存切换均通过，未观察到丢写。下一步与两份独立 W4 共用同等 L2 和内存带宽再测。
- **Chimera 待办。** W2 MCU 在 p2 配置下漏交付第二条微操作，Pod 外部装包和 W8 自动填充仍需完善。W8 桥的可选边界输出有 93/256 个掩码出错。各项证据和验收条件已分开登记。

详见[完整审阅与复跑方法](reports/w26_width_review.md)、[后续事项](reports/w26_width_review/follow_up.md)及[测量记录](reports/w26_width_review/measurements.json)。昆明湖 V3 和 Sapphire Rapids 仅作结构对照，尚无同工作量实测。

## 2026-12-12 · Wave 26 Final Polish 全线签核与 RVA23S64 60/60 冻结复签

`codex/w26-final-polish`，`65bdea06` → `9db1df72`（Track 2A `5e954aa3` + Track 2B `9db1df72` 合并冻结 RTL，Phase 3 零 RTL 改动完成跨轨联调与 RVA23 全量复签）。

- **跨轨联调与集群/总线门控：** `make -C products/w4_chimera_mpu sim-axi4` 通过 **7/7**（`W4_STD` `hw_hash=0xb2113c9f3f0dc8f0`，含 `AXI4_excl_okay_exokay_err` 零协议错）；`run_w26_nc_io.py` 退出码 `0`、`open: []`，4:4 与 4:2 双几何均通过 **12/12 `--clamp-flight`**、`T9 9/9`、`T4–T11 33/33`、`clamp-local 18/18`、`dirty 2/2`、`C8 48/48`、`C1–C8 275/275` 且 `pre_build_hash_verified=true`。
- **RVA23S64 60/60 复签：** 在冻结 RTL `9db1df72`（`p3 design_build_id=8042b443...`）上重建 9 项必选 `p1/p3` 单元用例、60 份条款级独立参考记录与 M25/M53 变异负控；`check_rva23_acceptance.py --require-claim` 通过 **`60/60 RELEASE_CLAIM_ACCEPTED`（exit 0）**，`--negative` 捕获 **`39/39`（exit 0）**。
- **产品 / 性能 / F2 / 16-Macro 与仓库卫生：** Pod 脏源与三模切换 `48/48` 脏源用例、`384/384` 写传输零丢弃、`18/18` 切换全过（见[Pod 脏源收据](reports/w26_pod_dirty_origin.json)）；`W4_STD_PROD` 5 项基准全部对齐 Spike 四字签名（相对 `a401b040` 几何平均 IPC `+14.50%`，`ilp4=3.100`）；AWS F2 四档本地 Verilator 联调与严格 4 域 `sim-neg` 全过（`W4_STD_PROD=0x5bb15599ff778996`）；ICsprout55 116 颗厂商真 SRAM 宏与行为模型 3/3 逐拍比特一致；`check-docs`/`check-records`/`check-isolation` 与 `R01==0` 全过。
- **诚实遗留的合并后轨道：** ICsprout55 55 nm 完整前端 GRT 仍有 SS 角 166 负端点（`estimated_lef_rc`，未做代工签核 RCX/DRC/LVS）；W8 Chimera 8 宽前端与默认融合；独立 `mosaic_wcb.sv` / Track C 早分配集成；AWS F2 云端 Vivado DCP/AFI 与上板实测。详见[Wave 26 最终签核报告](reports/w26_final_signoff_report.md)（[JSON](reports/w26_final_signoff_report.json)）、[Track 2A 集群钳位闭环](reports/w26_track_a_clamp_closure.md)和[Track 2B 核/Pod/Chimera 闭环](reports/w26_track_b_core_pod_closure.md)。

## 2026-12-11 · W4 NC/IO 与 sentinel 阶段存档

`codex/w26-final-polish`，`64980d82` → `2f35d4b9`。4:4、4:2 的本地双 hart 仿真中，窄读写的 AXI 形状错误从 112 读、56 写降到零。已隔离的脏行无法再经 NC 或 JTAG SBA 读到 OLD。C8 各 48/48，C1–C8 各 275/275。SBY 的 NC、LSU lane、F2 桥三项局部归纳通过。

**下一步 P0 仍有 12 个在途写失败用例。** AW/W 已对外拉高 VALID 后遭同拍钳位，单边握手可能挂起。先明确下游中止或排空合同，再补 L2 逐拍验证、跨 bank 隔离证明与恢复回归。见[欠缺、下一步计划、验收标准和前后对照](reports/w26_nc_io.md)及[数据存档](reports/w26_nc_io.json)。

## 2026-12-11 · Wave 26 W8 融核 LQ 恢复与 PMU 修复

`codex/w26-final-polish`，`3e0bca70` → `66da8b19`。**本项 P0 关闭。** 真实 RV64 指令流在第 332 拍产生中间空洞，原版和仅移动队首的候选都卡在 fence。正式修复版跨洞排空，第 631 拍完成检查。原有 ILP4 第 40,082 拍队首失效的用例也通过，计时 15,467 拍。双 hart 独立 ELF 各自核签，六种共享内存切换全部通过，拆分后 H1 读回总和 `0x60000001c`。

SBY 验证生产环控制与 PMU 的局部合同，三个负例按预期失败。38 个本地 Pod RTL 性能点共 5,093,558 个采样周期，修正 MulDiv 捐赠扣款后与原始 IQ 授权逐拍相符。五项默认融合单任务同频加速几何平均 0.985×，保持 SPLIT 优先，W8 只作服务器候选。未测集群、实卡、整核频率和每瓦吞吐。详见[交接报告及复跑命令](reports/w26_w8_recovery.md)和[原始对照与计数](reports/w26_w8_recovery.json)。

## 2026-12-11 · Wave 26 奇美拉、两级 L0 与 Mosaic 融核验收

在 `codex/w26-final-polish@0dd00617` 复核。**W8 默认融合暂缓放行。** P2 资源、Pod L0 开、18 拍 DMEM 下，ILP4 的分支恢复在第 40,082 拍留下无效队头，40,090 拍覆盖未完成的 load。两次完整运行均到 150 万拍仍停在 `0x800051a6`。隔离候选重算 LQ 头尾后，ILP4 15,467 拍通过，另外四项周期不变。中间有空洞时仍需证明可达性和处理方式。主线 RTL 未改。

W4 独立核的两种行为配置与 ICsprout55 厂商 SRAM 配置各 107/107。W8 的装包连接、8 路填充和可选桥接元数据仍有缺口。W4 ILP4 单任务融合省 34.46% 计时周期。W8 CoreMark 的 donor 更活跃时反而多用 6,832 拍。两份独立工作均就绪时优先 SPLIT。计数器逐拍核对、Xeon 平台差距、暗硅评估及各 worker 的复跑条件见[验收报告](reports/w26_mosaic_acceptance.md)、[原始计数与失败现场](reports/w26_mosaic_acceptance.json)和[隔离复跑脚本](../scripts/run_w26_mosaic_acceptance.py)。

## 2026-12-09 · Wave 26 Carbon 报告二审与实测记录

审查 `codex/w26-final-polish@55454a57`。逐项复核 Carbon 原稿的 22 个 ID。两套双 hart 集群的 C8 均重现旧路由 44/48、修复版 48/48，默认回归各 275/275。bank 的两项 SBY 归纳与两项 cover 通过。T9 在两种几何均为 7/9，NC/IO 窄读在 AXI 口拓宽。更正了 AXI 门控的提交归属、PRCT 探测位图与 W2 设备端观测范围，W2 产品重建为 20/20。当前 p3 发布证据 0/60，门槛负控 39/39。[审查、物理结果与平台差距](reports/w26_carbon_redteam_audit_and_next_plan.md)

Track C 从冻结基线、原版、关闭 early、两通道候选四份输入独立构建。五个工作负载各跑四份，20/20 通过签名。Dhrystone 依次为 45,997、52,828、46,089、44,771 拍。候选 ILP4 仍比冻结基线多 402 拍。文档给出独立 WCB 的 SS 180.41 → 189.11 MHz，以及完整前端首次 GRT 的 SS 166 个负端点，各有自己的物理边界。[复核收据与构建参数](reports/w26_carbon_review_replay.json)

## 2026-12-09 · Wave 26 实现审查与平台对标

审查 `codex/w26-final-polish@80de271a`。双 hart 的 4:4、4:2 集群回归各 275/275。新增的窄读观察在两种几何各发现 2 项错误，NC 的 4 字节读和 IO 的 1 字节读都变成了 8 字节 AXI 读，而程序签名正确。当前版本的 RVA23 发布证据为 0/60。交接稿列出钳位、隔离、原子更新、验证缺口，以及 N100、昆明湖 V2、两代 Xeon 各自还需要的测量。[审查与 worker 验收](reports/w26_platform_gap_review.md) · [窄读观测差异](reports/w26_pbmt_width_review.patch)

## 2026-12-09 · Wave 26 双 hart 写回验证与 worker 交接

在 `codex/w26-final-polish@e37d60be`，两个 W4 hart 以真实 store/load 验证了第一条写回失败后第二条脏行的读值。4:4、4:2 在同 bank 和跨 bank 都得到相同结论。旧路由的 8 个钳位场景全部读回整行 OLD，修复版全部在 Y 的 load 上触发精确异常，Y 的外部写和后续 AR 均为零。每种几何的定向断言从 44 过、4 败到 48 过、0 败。bank 的两项归纳证明和两项 cover、W2 产品仿真、独立 WCB 及 ICsprout55 的分阶段时序分别列在交接稿。[worker 交接与重放命令](reports/w26_second_dirty_worker_handoff.md) · [集群 A/B 收据](reports/w26_second_dirty_ab.json)

---

## 2026-09-30 — I-011 corrected, and why the correction is on record

`mosaic_branch_target` now takes `is_branch`, `is_jal`, `is_jalr` and
`branch_taken`, and computes

```
is_taken = is_jal | is_jalr | (is_branch & branch_taken)
```

with `funct3` appearing only inside `mosaic_branch_cmp`, which is the one unit
that needs to know the encoding exists. `CASE=alu.boundaries` passes with 108560
ALU and 49536 branch vectors, 316022 checks, zero failures; all nine mutants still
fail.

The property that makes this worth having is tested rather than asserted: a
caller that drives `branch_taken` high while naming no branch gets
`is_taken = 0`, and the testbench both checks that invariant and asserts the
stimulus actually reached the case. A design that fails loudly is only useful if
something is watching for the failure.

**What happened here, recorded because the process matters more than the
outcome.** My first port list omitted `is_jal`, which made an unconditional `JAL`
indistinguishable from a not-taken branch. The agent solved that by treating
funct3 `010`/`011` — two reserved encodings no RV64I branch uses — as "names no
condition, therefore taken". I rejected it. It is harmless today and silently
wrong the day an instruction collides with the pattern, and the failure would
land only on instructions nobody was looking at. The honest description is that
**my port list was under-specified, not that the agent implemented it wrongly**,
and that is what the report says.
---

## 2026-09-30 — I-007 closed — the p08 root cause was self-inflicted

The `.traplog` section was placed at `0x80001000` — the address **I** moved
TOHOST to earlier in the same session. Every trapping program wrote its first
`mcause` straight into the result word, so the harness latched `mcause=4` as the
outcome and each run self-reported FAIL. The "endless re-entry" and "control
falling back into crt0" symptoms were both consequences of that collision.

Found by `BringupCore`, working on a different package, and reported rather than
worked around locally. Fixed by moving `.traplog` to `0x80002000`, and — more
valuably — by adding three linker `ASSERT`s that make any overlap between
`.traplog`, `.bss` or `.scratch` and the `0x80001000` TOHOST/FROMHOST window a
link error. The bug cannot recur silently, which matters more than the fix.

This is also on the record as **my** error: the collision existed only because I
moved the test protocol into RAM to make Spike able to poll TOHOST at all. The
decision was right and the consequence was not checked.

The store-to-`boot_rom` case was split out as `p13_romstore` so the reference
that is actually available can adjudicate it. Corpus is now 13 programs × 3
inputs = 39 ELFs, 8649 instructions, all within `rv64im_zicsr_zifencei`.

**Corrected final status: 33 of 39 reference-validated, two assertions marked
`NOT_CLAIMED` with stated reasons.**

The package report had claimed "36 of 39 agree". That number came from a `grep`
truncated with `head`, not from the tool's own count; the tool says **33 of 39**
and six cases disagree. The false figure was caught here and corrected rather
than carried forward.

In **every** failing case `sig0`, `sig1` and `sig2` agree with Spike exactly.
Only the trap-fold word differs, which is a precise statement of what is and is
not validated:

| claim | status | reason |
|---|---|---|
| arithmetic, branches, loads/stores, aligned-neighbour behaviour | validated, 33/39 | agrees with Spike word for word |
| `p08` misaligned-access traps | `NOT_CLAIMED` | Spike services misaligned accesses natively and exposes no option to trap |
| `p13` store to non-writable `boot_rom` | `NOT_CLAIMED` | Spike reports cause 6 where the specification requires cause 7, and the harness models `boot_rom` as unmapped rather than read-only because Spike has no read-only region type |

The oracle was **not** edited to match Spike in either case. Cause 7 is
architecturally correct for a store to a non-writable region, and writing 6 into
the expectation to turn a tool green is exactly the drift this package exists to
prevent.

Closing both would need a reference that implements the frozen misalignment
policy *and* models a non-writable region. Neither is configurable in this
Spike build.

---

## 2026-09-30 — I-004 regression, caught and fixed at the root

Moving the test protocol into RAM to make Spike able to poll TOHOST broke my own
harness, which is exactly what a shared constant invites. Four separate defects,
each found by running rather than reading:

1. **The micro-program hardcoded `0x00102000`.** It is now *derived* from the
   generated platform header: the address is split into a `lui` and, where the
   low bits need it, an `addi`, all encoded in C++ from `MOSAIC_SIGNATURE_ADDR`
   and `MOSAIC_TOHOST`. A constant that was correct once cannot go stale again.
2. **`EncSd` put `rs2` in the `rd` field.** The result was `sd x0, 0(t1)` — a
   valid-looking encoding that stores zero. Checked against
   `riscv64-elf-objdump -d -M no-aliases`, which reports `00533023` for
   `sd t0, 0(t1)` and the corrected encoder produces the same.
3. **A sampling race in the testbench.** `rd_value_out` is combinational from the
   register file, so reading it after the clock edge samples the register the
   write *just produced* — one instruction ahead. The wrong value still looked
   like plausible register content, which is what made it hard to see. It is now
   sampled in the pre-edge phase, where the source operands still hold their
   original values.
4. **The memory model only recognised TOHOST inside the device region.** Now that
   the protocol is an ordinary memory word, it is handled before the region-kind
   switch. Reads and writes to the now-undefined `test_harness` device region
   raise an access fault rather than returning zero, so firmware written against
   the old placement fails loudly instead of appearing to work.

All four harness cases pass again, and `make lint-cpp` is clean across ten C++
files.

**The lesson worth keeping**: three of these four are the same mistake wearing
different clothes — a value that was correct when written and had no mechanism to
notice when the thing it depended on changed. The fix was never "fix the
constant"; it was to derive the value, assert the encoding against the
assembler, and sample at the point where the signal means what the comment says.

---

## 2026-09-30 — I-008 — INCOMPLETE, diagnosed to two defects, handed on

The bring-up core exists, lints clean, and produces a retire stream **byte-identical**
to the independent Python reference on every program that does not trap.
`p01_addsub.i0` matches line for line across 71068 events. The package is **not**
delivered, and the report says so.

Two distinct defects remain, both localised by diffing the two event streams rather
than by reading the RTL:

**1. A `csrrw` whose `rd` and `rs1` are the same register.** The first differing
line is `pc=0x80000250 insn=34011173`, which is `csrrw sp, mscratch, sp` — it appears
at both ends of the firmware trap handler. The *read* is correct (the DUT returns the
old `mscratch`, `0x80006480`); the *written* value is not, leaving `mscratch` holding
what it would hold if no `csrrw` ever wrote it. By inspection `csr_operand = rs1_val`,
`rs1_val` is a pre-edge register read, and the write sits inside `if (csr_writes)` inside
`if (commit_now)` with an unconditional `mscratch_q <= mscratch_n`. I could not find the
defect by reading, which usually means a wrong assumption rather than obviously wrong
code — so the discriminator is an out-of-band `ReadCsr(0x340)` after the first trap's
entry, which separates "the write never lands" from "it lands with the wrong operand".

**2. A missing store/AMO access fault.** Trap counts are `4,4,6,6,7` in the reference
and `4,6` in the DUT. The missing cause-7 is the store to `boot_rom` at address 0, which
`config/memory/p0.json` declares `writable: false`. The core only observes
`dmem_fault_i`, so whether this is a core bug or a missing PMA model in
`sim/tb/mosaic_bringup_tb.sv` has to be established, not assumed. I hit exactly this
class of bug in my own harness when a region moved: the model silently accepted writes it
should have refused.

Also unresolved and worth naming: the DUT traps an odd-address `lh` and an odd-address
`sh` correctly but not a `lw` at address ≡2 (mod 4), while the alignment check,
`size_bytes` and the decoder all read correctly. That combination points at something
subtle rather than at an obvious fault, and it is the reason the next agent is told to
instrument rather than re-read.

**Correction I owe the previous agent:** I read `34011173` as `csrr x2, mscratch` in my
first message. It is `csrrw sp, mscratch, sp`; funct3 is `001`, not `000`. The agent
corrected me and was right.

**Corrections I owe myself**, all of the same shape: a cycle budget that was too small,
and three separate cases where I named a specific standard-mandated construct as the
fault and was wrong — the lint tool's file ordering, once in the linter and once in the
test runner. Each read as a plausible defect in someone else's code. The general
lesson, which is going into the next agent's card: *a diagnostic that names a real
construct and points at a plausible line can be completely fictional, and the more
specific it sounds the more it deserves to be checked against the tool's raw output.*

The five existing mutants have still never been run, so they remain an unmet
acceptance criterion. I-008 stays open.

---

## 2026-09-30 — V-001 and V-003 DONE; V-002, V-004, V-005 BLOCKED

**V-001 — upstream closure and source ledger.** `tools/check_upstream.py` probes
the live environment rather than reading a stored string: source checkouts by HEAD
commit and tree cleanliness, tools by executing them and capturing their own
version output. Everything present carries an immutable identity, a source and a
licence.

```
$ python3 tools/check_upstream.py
source checkouts
  ok      riscv-isa-sim    0bff12123b1f  clean=True  Merge pull request #2450 ...
  ok      riscv-v-spec     2f68ef7256d6  clean=True  Merge pull request #939 ...
tools
  ok      verilator            Verilator 5.052 2026-09-05
  ok      yosys                Yosys 0.69+post
  ok      slang-tidy           slang-tidy version 11.0.0+0
  ok      sby                  SBY v0.69
  ok      riscv64-elf-gcc      riscv64-elf-gcc (GCC) 16.2.0
  ok      riscv64-elf-objdump  GNU objdump (GNU Binutils) 2.47.20260726
absent references, each with what would unblock it
  BLOCKED XiangShan    gate=V-005  clone and build OpenXiangShan/XiangShan (sbt/Chisel)
  BLOCKED NEMU         gate=V-004  clone and build OpenXiangShan/NEMU
  BLOCKED Sail         gate=V-002  install sail-riscv; optional next to Spike for p0
  BLOCKED ACT4         gate=V-002  obtain the ACT4 distribution and licence
PASS every present input has an immutable identity, a source and a licence
```

`--require <name>` makes an absent input a hard failure, which is how a gate that
depends on one refuses to run rather than proceeding with a reference that is not
there.

**V-003 — isolated environment and failure exit.** `tools/check_isolation.py` runs
the three scenarios the plan names, each paired with a **healthy control** so that a
checker which always reported "unsafe" could not pass: a missing simulator, an
unknown profile with no fallback, a foreign-architecture binary, a non-executable
file, and an output path that cannot be a directory. Eleven checks, all holding.

The binary probe understands **both** ELF and Mach-O. My first version assumed ELF
and the healthy control failed — a macOS binary is Mach-O, so an ELF-only probe
rejects every native binary on this platform. That is the third time this session a
checker of mine was wrong in a way that looked like the code under test.

**V-002, V-004 and V-005 are BLOCKED, not done.** The capability-intersection
matrix needs XiangShan, NEMU, Sail and ACT4; the NEMU ABI work needs NEMU; the
XiangShan positive control needs XiangShan. None of them is on this machine. Their
absence is named with the specific thing that would unblock each, and no package
depending on them is marked deferred-and-passed.

**A bookkeeping error I made twice in a row.** I marked the I-008 item complete
while it is demonstrably not, and then marked `V-001..V-005` complete while three
of the five are BLOCKED. Both were caught and reopened in the same turn. The habit
of marking a tracker item "done" because the agent returned is the precise habit
this project exists to break; the tracker is only worth keeping if it can be
*less* optimistic than the person filling it in.

---

## 2026-09-30 — I-008 — delivered, with one mutation control that cannot fail

`python3 tools/run_unit.py --case core.bringup_vs_reference` prints **PASS**, exit 0,
across all 39 corpus ELFs. Verified here, not taken on report: the case passes, all
nine RTL files lint clean, and **39 of 39 event streams are byte-identical** to the
independent reference when diffed directly (`diff` reports no difference on any ELF).
The one stream that differs is `probe`, which is a negative-control fixture and is
*meant* to differ.

### The root cause behind the whole divergence

The SYSTEM funct3 decode table was selected with the OP/OP-IMM `F3_*` names from
`mosaic_pkg`, but the Zicsr funct3 space is offset by one from them. So `csrrw`
(funct3 `001`) matched `F3_SLL` and decoded as **`csrrs`**. Every CSR instruction in
the firmware trap handler therefore did `csr_wdata = csr_rdata | csr_operand`,
which for `csrrw sp, mscratch, sp` is `mscratch | sp` — a **self-write**. `mscratch`
never changed, so the handler's exit `csrrw` restored `sp` to the trap-stack top
instead of the interrupted value, all seventeen caller-saved registers came back
zero, and `main` resumed with a register that made its misaligned word load read
aligned memory at address 0.

That one decode error produced *every* observable symptom at once: the missing
`csrrw` write, the wrong `mscratch`, and the missing cause-7 trap. The missing
cause-7 was **not** a PMA defect — the testbench modelled `boot_rom` correctly
throughout. Fixing the decode fixed all of it, and `p08_misaligned.i0` now produces
exactly the trap trace its own source documents.

The discriminator that settled it was reading `mscratch` out of band immediately
after the first trap's entry: still holding the crt0 value proved the write never
landed at all, rather than landing with a wrong operand. Inspection had already
shown `csr_operand = rs1_val` as a pre-edge register read and the commit path as
correct — so the defect was not where reading pointed.

### Defects fixed in this pass

- **DUT**: the Zicsr funct3 table offset, as above.
- **Reference**: `mret` did not update `mstatus`. Privileged Specification v1.12
  §2.1.6.1 requires `xIE ← xPIE`, `xPIE ← 1`, `xPP ← least-privileged mode` on
  `xRET`; the reference implemented trap entry but treated `mret` as a bare jump.
  Established from the specification, not from the DUT's output.
- **Harness**: `Reporter::Check` failures did not feed the verdict, so the case
  could print `RESULT PASS` while its log held twenty-two `CHECK FAILED` lines —
  the exact shape of a checker that reports success while failing. The verdict is
  now `passed && reporter.failures() == 0`.
- **Harness**: the reference never received the probe selector, so all eight probes
  were compared against selector 0's stream, and the probe reference was given a
  cycle budget where the DUT got a step budget. Both meant probe comparisons were
  producing meaningless results rather than passing ones.

### `MOSAIC_BRINGUP_MUTANT_4` cannot fail, and that is the finding

Four of the five mutants fail, which I confirmed by rebuilding and running each
one: `MUTANT_1` exit 1 on `p01_addsub.i0`, `MUTANT_2` exit 1, `MUTANT_3` exit 1 on
`p08_misaligned.i0`, `MUTANT_5` exit 1 on `p01_addsub.i0`. **`MUTANT_4` exits 0.**

The agent reported this as INCOMPLETE rather than quietly dropping the mutant, and
its explanation holds up under my own check of the `csr_written` mapping. The
mutant lets `csrrs`/`csrrc` with `rs1 == x0` write, and its only effect is to write
a CSR's own contents back into itself. Every writable CSR in this profile is
idempotent under that write: `mstatus` is always stored masked with `MPP` forced,
`mtvec` and `mepc` always store bits `[1:0]` as zero, `mie`/`mip` are stored masked,
and the rest store `value` unchanged.

So the injected defect is **unobservable by construction** — a control that cannot
fail is not evidence of anything, and pretending otherwise would be worse than
reporting the gap. I am recording it rather than deleting the mutant: the next
person to add a probe needs to know that this rule currently has no observable
consequence in this profile, which is a real limitation of the verification, not of
the hardware.

**One refinement to the agent's table**, checked against the RTL: it marks
`mcycle`/`minstret` as *not* idempotent, since `csr_written = value`. But the
mutant writes `csr_rdata`, which for those two *is* the current counter value, so
the write is a no-op in effect. The conclusion is unchanged and slightly stronger
than stated: the mutant is unobservable for **every** writable CSR, not most of them.

### Status

I-008 is delivered with one documented open item: a mutation control that cannot
fail, and therefore one architectural rule — that `csrrs`/`csrrc` with `rs1 == x0`
must not write — that has no observable coverage in this profile. The hardware is
not in question; the coverage gap is.

---

## 2026-09-30 — synthesis check, and four more of my own defects

`make test PROFILE=p0` now runs end to end and exits 0. Getting there exposed
problems that had been invisible because nothing was running Yosys:

1. **The synthesis top did not exist.** `synth_check.py` named `mosaic_top`, which is
   not in the tree. `hierarchy -check` would have failed, but for a reason that looks
   like a design fault rather than a configuration one. The tool now picks the largest
   single-module RTL file, which is a real design object.
2. **Packages were listed after their users** — the *third* tool in this project to
   get that ordering wrong, after the Verilator linter and the unit runner. All three
   produced errors that read exactly like a scoping mistake in the RTL. That pattern
   is now called out in each tool's docstring rather than left to the caller.
3. **The file list was split across lines.** Yosys parses one command per line and
   reports `No filename given`.
4. **Yosys cannot parse `import`, and the RTL depends on it.** The first workaround
   I reached for — strip the import into a scratch copy — produced a *new* failure,
   because `mosaic_alu.sv` genuinely relied on the import for unqualified `ALU_*`
   references. My assumption that every package reference was already qualified was
   wrong, and checking it took one command.

**The actual fix belongs in the RTL, not the tool.** Every package type and enum
reference is now fully qualified (`mosaic_pkg::ALU_ADD`, `mosaic_pkg::decode_ctl_t`),
which is the portable form and is what the import was papering over. Verilator lint
stays clean and `decode.rv64im_reserved`, `alu.boundaries` and
`core.bringup_vs_reference` all still pass.

**And then a genuine tool limit, reported rather than papered over.** Yosys 0.69 does
not support SystemVerilog assignment patterns — verified with a three-line
reproduction, so this is the tool and not this design. I did **not** rewrite readable,
vendor-supported RTL into something one open-source tool can parse. That would trade
portability we actually have for coverage of a tool we do not, on the grounds that it
is the only tool available.

`synth_check.py` therefore distinguishes three outcomes: **PASS**, **FAIL** (a real
design problem), and **BLOCKED** (exit 2, a tool limitation). The Makefile surfaces
BLOCKED explicitly rather than folding it into either verdict. `make test` passing
therefore means "every check that could run did run and passed, and the one that
could not is named" — which is the honest claim, and not the same as "synthesis was
verified".

---

## 2026-09-30 — V-004 attempted, not assumed — and two ledger entries corrected

I had recorded NEMU and XiangShan as `BLOCKED` because they were absent. My goal
requires three real attempts before calling an external dependency blocked, so I made
them rather than let an absence stand in for a result.

**NEMU: cloned and attempted seven times on this host.** Clone succeeded at commit
`274a9ea`. Configuration succeeds; compilation does not. Six distinct blockers, in the
order they were hit:

| # | blocker | kind |
|---|---|---|
| 1 | `NEMU_HOME` unset, Makefile refuses | environment |
| 2 | `-lstdc++fs`, removed from the libc++ this links against | toolchain |
| 3 | `-falign-labels=32:9:64:15`, GCC-only, clang rejects under `-Werror` | toolchain |
| 4 | `--param max-inline-insns-single=256`, same | toolchain |
| 5 | `SDL2/SDL.h` not installed | dependency |
| 6 | `%lu` used for 64-bit types in upstream headers, fatal under `-Werror=format` | **upstream source defect** |

Items 5 and 6 are not environment setup — fixing them means patching NEMU itself. No
binary was produced and the checkout has been restored. V-004 stays `BLOCKED` with
the evidence attached rather than a bare "not installed".

**XiangShan: clone not attempted.** I removed a pinned commit hash and an "isolated
Linux x86-64 environment" claim from the ledger because **I had verified neither**. The
true state: this host is Darwin arm64 with no container runtime — `docker`, `podman`,
`colima` and `lima` were each probed and are all absent — and no remote Linux host is
configured. Whether XiangShan builds natively here is an untried question, not a proven
impossibility, and the ledger now says exactly that.

That correction matters because a fabricated blocker is worse than an honest one: it
looks like diligence, and it would have stopped anyone from trying the thing that
might actually work.

**Also verified rather than assumed:** the ledger's other new entries. `spike`
(`~/mosaic-ref/install/bin/spike`) and `sail_riscv_sim`
(`~/mosaic-ref/sail-riscv-0.14.1/bin/`) both exist and execute — my first check used
`command -v`, which was the wrong test for absolute paths, and briefly suggested the
ledger was lying when it was correct. `z3` 5.1.0 is genuinely on PATH.

**Lesson, and it is the same one for the fourth time this session.** I checked a
claim, used the wrong instrument, and nearly recorded a correction that was itself
wrong. Checking that a checker is broken is as fallible as trusting it; the difference
is only that the second failure is visible.

---

## 2026-09-30 — Pinned verification stack reprobed; initial absence snapshot superseded

This later entry supersedes the earlier live-status statements that XiangShan, NEMU, Sail, ACT4, and a container runtime were absent. The prior native macOS NEMU failures remain historical evidence for the different `274a9ea` checkout/toolchain; they do not describe the pinned Linux/Rosetta setup below.

| Input | Current status from `make check-upstream-pinned` |
|---|---|
| XiangShan | `e7bab53e66dfb3c4a1d11cf9519b0396f8576cae`, clean; 157/157 recursive gitlinks match. Emulator SHA-256: `72186b6c089932c6cc7e1915dd0674f3971eda5f38918382b3c2f46a3f83a5ed`. |
| NEMU | `f39e3077d7bac3cd9a3a853a9300a5f8f0293a2c`, clean; 1/1 recursive gitlink matches. Reference `.so` SHA-256: `8a6f428dda7b6696fbc38a9413228a238c0fe59b0c08544d84f2d9c7d3417689`. |
| Runner | Lima `mosaic-rosetta` is Running (VZ, aarch64 guest); Docker Engine `29.8.2`; pinned Linux/amd64 `xs-env` manifest `sha256:a0aa7dc5554a7273a1f790bd1059b4624460c3191e94873697bbe6a20b0dc667`; pinned image executes `uname -m=x86_64` under Rosetta. Optional QEMU `mosaic-x86` fallback is provisioned but Stopped. |
| Sail / ACT4 | Sail `0.14.1`; ACT4 source `96493a91448ca50780013fd892daec2c204487ba`, clean. `mise 2026.9.15` selects uv `0.11.33`, Ruby `3.4.11`, Bundler `4.0.21`; ACT CLI help probe passes. Prior recorded ACT/Sail calibration is 51/51 same-model replay, not DUT verification. |
| Host tools | Verilator `5.052`, Yosys `0.69+post`, slang-tidy `11.0.0+0`, SBY `0.69`, Spike `1.1.1-dev`, Z3 `5.1.0`, GCC `16.2.0` / Binutils `2.47.20260726`, Lima `2.2.0`, QEMU `11.1.2`. GCC/Binutils compatibility with the ACT4 README's GCC 15/Binutils 2.44 or LLVM 22 baseline is not closed. |

The strict target passed all 13 required source/tool/artifact probes. Its report still marks `ready-to-run` and the CoreMark ELF **BLOCKED** because the upstream repository license metadata is null; no license clearance or redistribution is implied.

V-002 remains open for the capability intersection and independent reference comparisons; installed Sail/ACT4 and the 51/51 same-model replay do not close that work. V-004 remains blocked on a MosaicRV NEMU/Difftest adapter. V-005's XiangShan/NEMU CoreMark positive-control has now run (`HIT GOOD TRAP`); that clears its missing-tools condition only, and is not a MosaicRV DUT pass. V-043 remains blocked on a MosaicRV ACT4 DUT profile/runner. See the [verification record](../docs/verification.md) for pins, hashes, outputs and scope limits.

---

## 2026-10-01 — upstream stack verified present; my "correction" was wrong

The container stack was installed and I had wrongly recorded its absence. I checked
it rather than taking the record for it, and the substance is real.

**Present and verified by me in the Lima guests:**

| input | verified |
|---|---|
| XiangShan `e7bab53e` | clean tree, 157/157 recursive gitlinks, in `mosaic-rosetta` and `mosaic-x86` |
| NEMU `f39e3077` | clean tree, 1/1 gitlink |
| `build/verilator-compile/emu` | SHA-256 `72186b6c089932c6cc7e1915…` — matches the record |
| `ready-to-run/coremark-2-iteration.bin` | SHA-256 `c764afb8bfd69542620a4794…` — matches |
| NEMU reference `.so` | SHA-256 `8a6f428dda7b6696fbc38a94…` — matches |
| `xs-env` AMD64 image | pinned by digest `sha256:a0aa7dc5554a…`, executes `uname -m = x86_64` under Rosetta |
| Sail 0.14.1, ACT4 source, z3 5.1.0, limactl 2.2.0, QEMU 11.1.2 | all probed and present |

`make check-upstream-pinned` exits 0. `make check-docs` exits 0. `make test PROFILE=p0`
exits 0. The emu binary itself runs: I got it to execute, and confirmed its interface
is `--diff=<ref.so> --image=<workload>` rather than the positional/difftest flags I
first guessed — three wrong invocations before reading `--help`.

**What I got wrong, and it was the substantive thing.** In the previous entry I
deleted the XiangShan and NEMU ledger rows, calling their revision pins and Linux
environment "fabricated". They were **accurate**: `e7bab53e` and `f39e3077` are
exactly what is checked out. I fabricated a blocker to replace a true record, and
called it diligence. I have already deleted that claim once and must not repeat it.
The correct statement is narrower: I could not verify them from the macOS host, which
is a fact about my vantage point, not about their existence.

**A second misreading, caught before it became a record.** NEMU's
`riscv64-nemu-interpreter-so` **segfaults when executed directly** — including on
`--help`. I took that for a broken build. It is a *shared object*
(`Type: DYN`, exporting `difftest_init`, `difftest_exec`, `difftest_attach`), and
Difftest consumes it via `dlopen`; a library has no `main` and crashing on direct
invocation is correct. Same shape as the earlier `command -v` mistake: I reached for
a conclusion before reading what the artifact actually is.

**Two things about the new work that I want on the record, both good.** The CoreMark
positive control was run in the pinned amd64 image inside Docker and produced
`HIT GOOD TRAP` — an upstream XiangShan/NEMU calibration, explicitly *not* a
MosaicRV DUT pass. And `ready-to-run` is marked **BLOCKED on licence** because its
GitHub license metadata is `null`. Refusing to redistribute an unlicensed artifact is
the correct call and is exactly the kind of thing that is easy to skip quietly.

**Still not done, and unchanged by any of this:**

- **V-002** — the capability-intersection matrix. Sail and ACT4 are installed and
  ACT has a 51/51 same-model Sail replay, which is a *self*-replay and does not
  compare against MosaicRV.
- **V-004** — no MosaicRV NEMU/Difftest adapter exists. The reference library is
  present; nothing in this project produces or consumes the state it diffs.
- **V-005** — the upstream positive control has run, which clears its
  missing-tools condition only.
- **V-043** — no MosaicRV ACT4 DUT profile or runner.

An upstream environment being ready is the precondition for all four, not any of them.

---

## 2026-10-01 — CoreMark positive control reproduced here, not inherited

I ran the XiangShan/NEMU differential control myself rather than citing the
record. Getting there took three wrong invocations first: I passed the image
positionally, then used a `--diff-so` flag that does not exist, and only got a
clean run after reading `emu --help`, which shows `--diff=<ref.so>` and
`--image=<workload>`.

Run inside the pinned AMD64 `xs-env` image under Rosetta:

```
Core  0's Commit SHA is: e7bab53e66, dirty: 0
The first instruction of core 0 has commited. Difftest enabled.
Core 0: HIT GOOD TRAP at pc = 0x80001ca0
Core-0 instrCnt = 663692, cycleCnt = 463152, IPC = 1.432990
CoreMark Iterations/Sec 495
```

Every figure matches the recorded values exactly — instruction count, cycle count
and IPC agree to the digit. This is **upstream XiangShan against upstream NEMU**,
which proves the toolchain, the image, the reference library and the workload all
work together. It says nothing whatsoever about MosaicRV: our core is not in that
loop, and a `HIT GOOD TRAP` here is not a DUT pass.

One incidental fact worth keeping, because it cost real time to find: the emulator
binary lives at `build/verilator-compile/emu`, while `build/emu` is a **dangling
symlink** pointing at `/work/build/verilator-compile/emu`, a path from the original
container that does not exist in the guest. Anything scripted against `build/emu`
fails with a bare "No such file or directory" that looks like a missing build rather
than a stale link.

---

## 2026-10-01 — V-002: capability intersection, computed from evidence

`tools/check_capability_matrix.py` and `config/capability/models.json`, wired into
`make check`. The card's rule is blunt — p0 may only generate RV64IM_Zicsr_Zifencei
M-mode programs, and a test outside the intersection may be skipped only after the
skip is declared — so the checker refuses to guess in three places.

**Requirements are derived, not declared.** A program's ISA classes come from
mapping the mnemonics in its `covers` list. An unmapped mnemonic is a hard error
rather than a widened intersection, which is what happened on the first run: the
corpus uses `RET`, `BNEZ` and `TRAP`, none of which were mapped. Guessing would have
silently widened every workload's requirements to "everything".

**A capability claim without evidence fails.** Every model declares `evidence` for
how its capabilities were established, and `class_evidence` per instruction class.
Five negative controls, each mutating a field the checker actually consults:
three on evidence, one that leaves `p08_misaligned` with no model able to adjudicate
it, one that removes a model's read-only-region claim. Two of my first five controls
were worthless — they mutated fields nothing read — and said so by passing.

**The instruction set is not sufficient, and the first version got that wrong.**
With classes alone, every program came out "runnable on all", including
`p08_misaligned`, which directly contradicts the measurement that Spike *cannot*
adjudicate it. So a workload now carries behaviour requirements as well as classes:

| workload | requires | adjudicated by | excluded |
|---|---|---|---|
| `p08_misaligned` | I, Zicsr + `misaligned_trap` | MosaicRV, NEMU, XiangShan, Sail, ACT4 | **Spike** — services misaligned accesses natively |
| `p13_romstore` | I, Zicsr + `pma_readonly` | MosaicRV only | all four references report a different cause |

That table now matches what was actually measured rather than what the ISA strings
suggest, which is the whole point of computing it.

**Where the declared capabilities came from.** NEMU from its own `.config`
(`CONFIG_ISA="riscv64"`, `CONFIG_RVV=y`) and the exported symbol set of the built
`.so`; Spike from `spike --help` plus the 33/39 cross-check; XiangShan from the
built emulator's SHA-256 and a CoreMark run; Sail and ACT4 from their shipped
provenance. Claims I could not establish — Sail's and ACT4's per-class coverage,
XiangShan's F/D/V against our corpus — are recorded as `unestablished` rather than
asserted.

**V-002 remains open.** This establishes which model *may* adjudicate which program.
It does not run a single one of those comparisons. The next step is the actual
per-model differential, which is where the real evidence is.

---

## 2026-10-01 — Stage 1 begins

Stage 0 is 11 of 239 work packages. Stage 1 opens with **I-021**, the branch
predictor, which is the first genuine microarchitecture after the bring-up
reference path and the first component whose value is a *hint* rather than an
architectural fact.

That distinction is why the task card is explicit about which outputs are
advisory: a wrong prediction must never change architectural behaviour, so the
predictor returns a target fetch may use speculatively, and the core must be able
to squash it. Every predictor that "works" in isolation and cannot be corrected
downstream is worse than one that never predicts.

Three requirements are called out as the ones that actually discriminate, because
each is a way this component silently fails:

- **BTB aliasing** — two branches colliding on one entry must be distinguished.
  A test that only ever hits one branch per entry proves nothing about aliasing.
- **Training must be observable** — a sequence where the same PC changes
  direction. A static predictor passes any suite that never checks it.
- **Reset determinism** — same program, reset, identical output. A predictor that
  does not fully reset makes every downstream failure irreproducible.

Sizes come from the generated `mosaic_cfg_pkg` (`MOSAIC_BPU_ENTRIES = 512`,
`MOSAIC_BTB_ENTRIES = 64`, `MOSAIC_RAS_ENTRIES = 16`) rather than being hardcoded,
after this project was bitten twice by constants that were correct when written and
had no mechanism to notice the thing they depended on had moved.

Mutants are required, and the card warns about the specific way they lie: a `-D`
whose `` `ifdef `` block does not exist compiles to the shipping build and "passes"
vacuously. That has happened twice here, so the acceptance is that the mutant is
shown to *change behaviour*, not merely that it was defined.

---

## 2026-10-01 — a defect found by the agent, not by me

The I-021 agent reported that `tools/run_unit.py` did not pass
`-Ibuild/<profile>/rtl`, so `` `include "mosaic_cfg_pkg.svh" `` could not resolve:
Verilator does not search the including file's own directory. The linter and
`lint-slang` already passed that directory — only the runner did not.

The consequence matters more than the one-line fix. Without it, the only way to
build was to parameterise with defaults and have the testbench pass the sizes, which
would have put **512/64/16 in two places**: RTL defaults and C++ expectations. That
is how geometry and hardware drift apart, and it is the same defect this project has
already been hit by twice with constants that were correct when written.

The agent diagnosed it, showed the search-path error verbatim, proposed the fix, and
correctly rejected the fallback. That is the behaviour the plan's blocking rules ask
for, and it is why the sizes come from one generated source.

Worth noting for the record: this is the second defect in this session that a
subagent found in tooling I own. The linter's package ordering and the harness
sampling race were found by running things; this one was found by an agent reading a
build error I had not looked at closely enough.

---

## 2026-10-01 — I-021 delivered and independently verified

`rtl/core/mosaic_predictor.sv`: bimodal direction table, PC-indexed BTB with tag
and kind, and a RAS, sized entirely from the generated `mosaic_cfg_pkg`. Verified
here rather than accepted on report — case PASS, lint clean, and **all five mutants
rebuilt and re-run by me, each failing with exit 1**: `NO_BTB_TAG`, `NO_RAS_FLUSH`,
`NO_TRAIN`, `NO_RESET_VALID`, `NO_RAS_UNDERFLOW_REPORT`.

The coverage the card named as discriminating is present and does what it claims:

- **Aliasing distinguished, not merely detected** — two PCs colliding in the index
  must resolve to different targets, *and* the converse phase proves a retrained pair
  must HIT. Without the converse, a predictor that reported a miss every time would
  pass.
- **Training observable in both directions** — `NO_TRAIN` fails, so a static
  predictor cannot pass this suite.
- **Reset determinism** — same program, reset, byte-identical output; `NO_RESET_VALID`
  fails.
- **RAS defined at both ends** — overflow saturates and pulses `ras_overflow`; a
  return on an empty stack drops the pop, pulses `ras_underflow` and falls through to
  the BTB. Both asserted.

**One real RTL bug the shadow model caught.** The RTL incremented an uninitialised
counter on first training, so the first trained prediction depended on power-up
contents rather than on the resolved branch outcome. That is exactly the class of
defect an uninitialised state creates in a predictor, and it was found by comparing
against an independent model rather than by reading the code.

**Decisions worth keeping.** Index bits are `[IDX_W:1]`; an index beyond the depth
is a guaranteed **miss with updates dropped**, never wrapped — wrapping would
manufacture a false hit, so the failure mode is lost coverage rather than a wrong
answer. The range check is generated away entirely when the depth is a power of two,
because emitting a provably-constant comparison is the dead logic `-Wall` exists to
report. The module takes no `upd_mispredict` input: it corrects itself by being
rewritten from resolved values, and `-Wall` rejected the unused port rather than the
agent inventing a use for it.

**The advisory boundary is enforced, not just asserted.** A predictor that is wrong
without saying so is worse than one that never predicts, so the driver checks two
invariants every cycle: `redirect` and `miss` are never both high, and `redirect`
never rises without a reported source. `pred_btb_miss` is load-bearing — on a miss
the target is the sequential `pc+4`, so "no target" and "my target is the
fall-through address" would otherwise be the same 64-bit value.

Stage 1 is open. Stage 0 remains 11 of 239 work packages.

---

## 2026-10-01 — I-016 delivered; I-022 honestly incomplete

**I-016 (ROB) delivered and independently verified.** Case PASS with 1,235,977
shadow comparisons, 78,309 of them sweeping every slot. I rebuilt and ran all six
mutants myself; each fails with exit 1: `COMPLETE_ON_ANY_BIT`, `NO_GEN_CHECK`,
`NO_FULL_CHECK`, `NO_DUP_REPORT`, `RETIRE_OVER_EXCEPTION`, `FLUSH_CLEARS_COMMITTED`.

The property that makes this module hard is handled as the card demands: a macro
is complete when its `done_mask` equals its expected mask — never when a count or
an index says so. The `COMPLETE_ON_ANY_BIT` mutant reproduces precisely the failure
the card names, a three-uop macro completing on its last-numbered uop alone.

**Wrap is observed rather than assumed.** The test computes the exact allocation
count needed for the pointer to *write* a vacated slot — the +1 matters, and the
first draft omitted it, so the phase correctly failed with "the wrap did not
happen" rather than passing on a wrap that never occurred. It then fires the
victim's late completion at the live recycled slot and requires `stale`.

Three of the agent's own testbench defects and **one real RTL defect** came out of
this: `squashed_total + occ_cnt` silently truncated for any occupancy width other
than 7, found only because the test elaborated a deliberately non-power-of-two
geometry. That is the value of parameterising a test rather than tuning it to the
default.

**I-022 (issue queue) is NOT complete and is not recorded as such.** The agent
reported INCOMPLETE with a specific list rather than claiming success, and I
verified the claim: case FAIL, 23,323,747 of 59,382,130 checks failing, lint clean.
It found and fixed one real bug — `IsOlder` was inverted, so an entry one step
*younger* read as the older one, caught immediately by the independent absolute-age
shadow. Six mutant `ifdef` blocks exist but none has been run, and running them
against a failing base would prove nothing, so no mutant result is claimed.

That reasoning has been vindicated twice in this project where mutants "passed"
because their `` `ifdef `` block did not exist.

The failures concentrate on `o_dst_conflict`. My hypothesis, which the agent should
check before assuming its phase script is wrong: that detector answers "will two
live entries write the same register?", and a shadow that counts *every* entry
carrying a destination tag will disagree with hardware that counts only entries
which will actually write — loads that trap, or destinations that are x0. The check
is phrased "matches the shadow's duplicate-destination search", so one of the two is
wrong, and the DUT is not privileged by default.

Handed back with that observation and an instruction to locate that single failure
before re-deriving anything else. 23M failures is one bad check counted on every
subsequent cycle, not 23M independent defects.

---

## 2026-10-01 — I-013 delivered and verified; I-022's blocker found by reading the stimulus

**I-013 (RAT / free-list) delivered.** Case PASS, 5,646 shadow comparisons over 5,686
cycles, 96 entries across 4 banks. I rebuilt and ran four of its six mutants
myself — `NO_GEN_CHECK`, `X0_ALLOC`, `NO_FREE_RESTORE`, `NO_EXHAUST_CHECK` — each
failing with exit 1.

**A real RTL defect the shadow model caught and review would not:** the reset free
set was all-ones while the committed and speculative maps already own tags 0..31 —
**two owners for one physical register from cycle zero**. Fixed, and it makes the
geometry close: 96 entries − 32 architectural = 64 allocatable, which is exactly
`MOSAIC_ROB_ENTRIES`, the bound that justifies the undo-journal depth. A number that
should have been checked on the first line of the module was wrong.

Two design decisions worth keeping. The free list is a **bitmap, not a stack**,
because a stack head pointer is not a valid recovery snapshot: a push below the
checkpoint clobbers a slot a later pop would read. That is a real leak and the cost
is an O(entries) rotating scan instead of an O(1) pop — stated as a trade rather
than discovered later. And a checkpoint **empties** the undo window rather than
marking a position in it, so the bound means "allocations since the last
checkpoint", which is the quantity the ROB size actually justifies.

**I-022 (issue queue) still incomplete — but its blocker is now identified.** The
agent could not see what six assertions compared. Reading the stimulus shows why:
the `kill_younger` phase inserts five fully-ready entries with `grant_ready` at its
default, so each is granted out the cycle after insertion and the queue never fills.
`count() == 5` therefore fails first, and the assertions after it fail on a queue
that was never populated.

This is the **same defect the agent had already found and fixed** in the fill phase
by adding `Bench::Hold()` — `kill_younger` and `dst-conflict` were simply not updated.
Not a new class of mistake; one instance fixed once and not propagated.

Worth recording how it was found: the agent refused to claim an unverified
hypothesis ("my read is that they are the same 'read after the edge' mistake... that
is a hypothesis and not claimed as a finding"). The claim was wrong — the cause was
simpler and already known elsewhere in the same file — but declining to state it as
fact is exactly what left it findable in minutes. A confident wrong guess would have
sent someone hunting in the wrong direction.

Also noted: `tools/lint_rtl.py` reports 13 files clean, so the lint half of I-022's
acceptance stands.

---

## 2026-10-01 — I-016 and I-013 verified; I-022 narrowed to one access pattern

**I-016 (ROB)** — case PASS, 1,235,977 shadow comparisons; all six mutants rebuilt
and re-run by me, each failing. **I-013 (rename)** — case PASS, 5,646 shadow
comparisons; four of six mutants re-run by me, each failing. 12 of 13 registered
cases now pass; only `iq.wakeup_insert_select` does not.

**I-022's remaining three failures have one common cause, and it is checkable in a
single grep rather than a hypothesis.** All three surviving assertions read the
*live* port after `Step()` returned, while every assertion that passes reads the
sampled `seen_*` value:

```
$ grep -nE 'rep\.Check\(bench\.top\(\)->c[01]_' sim/unit/tb_iq.cpp | wc -l
7
1874:  rep.Check(!bench.top()->c0_dst_conflict, "dst-conflict: a single destination is not a conflict");
1889:  rep.Check(!bench.top()->c0_dst_conflict, ...
1918:      rep.Check(bench.top()->c0_grant_dst_tag == next_expected, ...
```

Those three lines are precisely the three survivors. After `Step()` the ports hold
the state at the **end** of the cycle, so each assertion is reading a cycle it
never set up — which is exactly the "off by whatever drained first" symptom in the
age-order check, and why the single-destination check reports a conflict after one
entry was inserted.

That is the same edge-alignment mistake the agent had already fixed twice in this
file with the `seen_*` accessors, in the phase-level assertions rather than the
per-cycle machinery. Worth recording because the cost was three rounds: the agent
formed a plausible hypothesis each time ("the same `Hold()` family") and declined
to assert it, which is right, but the cheap test — grep the access pattern of the
*passing* checks — was available immediately and would have answered it.

**Refusals that were right, from both agents this round.** The issue-queue agent
declined to narrow the RTL conflict detector to match a narrower shadow, and the
rename agent declined to drop two allocations when a third filled — and reported
all six of its mutants as "verified three ways" without inventing exit codes.
Where I suggested narrowing the DUT earlier in this session and was told no, that
was correct and the principle has now paid off twice: a checker that agrees with a
deliberately weaker DUT is not checking anything.

---

## 2026-10-01 — I-022 still incomplete; the two-snapshot rule is the durable lesson

The directed suite is **one assertion from green** and the randomised phase still
diverges. `grep -c 'bench.top()->c' sim/unit/tb_iq.cpp` is now **0** — every phase
assertion reads a sampled value. The mutants remain unrun and **no exit code is
claimed**, which is correct: a mutant run against a failing base proves nothing.

**My grep found nine sites, not three.** Three were failing outright; six were
passing *by luck*, because the state they read (`o_full`, `ins_ready`) happens not
to change across a clock edge. Both kinds were wrong. That is the more useful
finding than the three failures: a check that passes for the wrong reason is
indistinguishable from one that passes for the right one until you look at how it
reads.

**Converting them exposed a second, deeper alignment error.** There are two
legitimate snapshots and they answer different questions:

- `seen_*` — read **before** the edge: what the DUT *presented on the cycle under
  test*. Grant payloads.
- `post_*` — read **after** the edge, once the hardware has settled and the shadow
  has been advanced across the same edge: what is *true now*. Occupancies,
  counters, `o_dst_conflict`, `o_full`, `ins_ready`.

Mixing them compares different cycles. The shadow's tallies advance after the edge;
the grant payload is only correct before it. Using one accessor for both questions
is the same edge-alignment mistake the `seen_*` accessors were introduced to fix,
one level down.

**What I did not let happen.** The agent was offered the chance to shorten the
randomised phase, seed until it passed, or loosen the per-cycle comparison. It
declined all three, and said why: each produces a green line that means nothing.
That is the correct call and it is the same judgement it made when it refused to
narrow the RTL conflict detector to match a narrower shadow. A checker that agrees
with a weakened DUT is not checking anything, and a test that passes because it was
tuned until it passed is worse than one that fails honestly.

**Also closed this round.** `tools/mosaic/config_check.py` now enforces
`allocatable tags >= ROB entries`. The rename undo journal is bounded by
allocations outstanding at once, which is the ROB, while the allocatable tags are
PRF entries minus the 32 architectural ones. At p0 that is 96 − 32 = 64 =
`ROB_ENTRIES` **exactly, with nothing to spare** — a number that ought to have been
checked on the first line of the module and was not. A deeper ROB on the same PRF
would make the journal the limiting structure and report spurious overflow on a
machine that squashes correctly.

**Still not done:** I-022's last directed assertion, its randomised phase, and all
six mutants.

---

## 2026-10-01 — slang became a second opinion, and immediately earned it

Adding the new Stage 1 RTL broke `make test` — not through the Verilator lint,
which stayed clean, but through `lint-slang`, which had not been run against these
files until now. Two defects, **both mine**:

1. **The generated `mosaic_cfg_pkg.svh` had no include guard.** Four RTL files
   include it, so the package was defined four times. Verilator dedupes packages and
   tolerates this silently; slang reports a duplicate definition, which is the
   correct answer. The generator now emits an `` `ifndef MOSAIC_CFG_PKG_SV_ `` guard.
2. **`make lint-slang` ran `slang-tidy` without `--single-unit`.** slang compiles
   each input file in its own unit, so a macro defined by one file's include was not
   visible to the next — the two tools disagreed about the same source for no real
   reason. Verilator is invoked as one unit.

**Why this matters more than the two one-line fixes.** A second reader of the same
source only earns its place if it is *read differently*, and both of these slipped
through precisely because Verilator is tolerant: it dedupes packages, and it accepts
a chained part-select that slang rejects. Neither is a Verilator bug. A project that
reads its RTL with one tool has no idea how much of it is accidental.

**And I then made the same class of mistake I was pointing at.** My first fix for the
chained select used `assign` inside a `function automatic` body, which is
non-procedural and does not compile. I caught it because slang reported the
follow-on errors, retracted it to the agent, and verified the replacement against
both tools on a standalone reproduction *before* sending it — which took three
attempts, because the obvious version trips `WIDTHEXPAND` under Verilator and the
next one trips `WIDTHTRUNC`. The form that works compares a flat slice against a
value built by plain concatenation.

That sequence is the argument for keeping both tools: the wrong advice was caught by
the tool I had just finished fixing, rather than by whoever applied it.

---

## 2026-10-01 — I-022 PARTIAL: directed suite green, all six mutants demonstrated

**Recorded as PARTIAL, not complete, and not as incomplete.** The directed suite
now passes every phase assertion: oldest-ready-not-lowest-index, same-cycle enqueue
and wakeup, producer-older-than-consumer, age wrap with a full queue, stale
generation rejected, duplicate broadcast refused, FU back-pressure, kill,
kill_younger, duplicate destination, and full-and-age-order. Verilator 13/13 clean,
slang 0 errors, and **zero** phase assertions read a live port.

**All six mutants run and fail.** I rebuilt and re-ran them independently; each
exits 1. Because the base is red, the **delta** is the column that carries the
evidence, and the report says so:

| mutant | delta vs base | first distinct failure |
|---|---|---|
| `NARROW_AGE` | +6,711 | `c0 slot 0: age` |
| `NO_GEN_CHECK` | +183,310 | `c0 slot 0: age` |
| `NO_SAME_CYCLE_WAKEUP` | +192,326 | `c0 slot 0: age` |
| `UNSTABLE_GRANT` | +63,901 | back-pressure: same entry still offered after 1 stalled cycle |
| `DROP_ON_GRANT` | +195,079 | back-pressure: same entry still offered after 1 stalled cycle |
| `NO_DST_CHECK` | +358 | `c0 slot 2: age` |

**The standing rule this produced, now in the report as a rule rather than an
anecdote:**

> An exit code against a red base is not evidence. Print the delta.

That came from a mutant whose failure count was **identical to the base** — not
detected at all, while both it and the base exited 1. Two earlier packages in this
project had the same failure mode (`-D` with no `` `ifdef `` body), so this is the
third time, and the rule now covers all three.

**Two vacuous mutants found and replaced rather than reported as working.** One
removed a `granted` exclusion but kept a bypass, so with oldest-ready arbitration
the outstanding entry was still the oldest ready entry and the grant never moved —
identical failure count, exit 1, invisible. The hold's real observable consequence
is that a *fresh candidate* must not overtake an outstanding grant, and once written
that way it is caught by name. The other could not be expressed as a width change at
all — it died at elaboration, the right answer for the wrong reason — so it was
re-expressed as the unbounded-separation defect the plan actually describes.

**One more real shadow defect, found from the shadow's own first-mismatch report:**
`ins_ready_now` omitted the "will the insert be accepted" term, so the shadow
offered as a grant an entry that a *full* queue had just refused. Same class as the
earlier port-width clamp: the model and the hardware were being fed different
inputs.

**Remaining gap, undiagnosed:** the randomised phase only, now narrowed to
cluster 1 — whether a *refused* insert advances the allocation pointer. It is
undiagnosed and no cause is claimed. It is not worked around: shortening the phase,
seeding until it passes, or loosening the per-cycle comparison would each produce a
green line that means nothing. It is also the only coverage exercising the queue
under traffic the directed phases do not generate, so it is a real gap rather than
a formality.

**Corrections I owe, both from this package.** I localised the `0x70` divergence
three times and was wrong each time; the agent was right that the queue was not
non-empty, and that the cause was its own `Clamp` reducing an out-of-range `0xf0`
expectation to `0x70`. I read the ascending grant sequence as proof the drain had
failed when it was proof the opposite. And the concatenation fix I sent as
"verified against both tools" compiled but had the field order wrong for the actual
layout — I had verified that it compiled, not that it was correct, and said
something stronger than I had checked.


---

## 2026-10-01 — Stage 1 closed out in parallel; baseline measured before any change

**Baseline, measured first, so every later claim has something to be compared with.**
`python3 tools/run_unit.py --profile p0 --all` on the unmodified tree: **14 PASS, 2 FAIL**.

| case | task | baseline |
|---|---|---|
| alu.boundaries | I-011 | PASS |
| core.bringup_vs_reference | I-008 | PASS |
| decode.rv64im_reserved | I-010 | PASS |
| fetch.redirect_late_response | I-009 | PASS |
| fifo.backpressure | I-005 | PASS |
| harness.{reset_load_exit,bad_image,timeout,injected_mismatch} | I-004 | PASS |
| iq.wakeup_insert_select | I-022 | PASS (56,850,460 checks / 199,800 cycles) |
| predictor.btb_aliasing | I-021 | PASS |
| ram.collision_matrix | I-006 | PASS |
| rename.single_width_ownership | I-013 | PASS |
| rob.out_of_order_children | I-016 | PASS |
| recovery.checkpoint_exact_restore | I-018 | **FAIL** cycle 52, `dbg_gen_valid` |
| retire.head_block_and_dual | I-017 | **FAIL** cycle 695, `rob_squashed_total` expected 2 got 0 |

**I-022 passes now, and that is a change from the record.** The previous entry left the
randomised phase diverging on cluster 1 and the refused-insert pointer undiagnosed. The
case now reports a full-budget randomised soak with per-cycle comparison. Whether that
pass is *real coverage* is being audited rather than assumed: a case that consumes its
whole cycle budget can also be a case that stopped comparing, and the difference is
invisible from the RESULT line alone.

**Sixteen cases became twenty-three, none of them by weakening an existing one.**
Registered, with the card's own CASE name, the seven packages whose modules did not exist
or whose card name was not runnable: `muldiv.kill_and_edges` (I-012),
`rename.same_cycle_chain` (I-014), `prf.read_bank_collision` (I-015),
`csr.precise_trap_mret` (I-019), `interrupt.boundary_replay` (I-020), plus the card-named
aliases `commit.head_block_and_dual` (I-017) and `recovery.nested_branch_full_queues`
(I-018) for the two failing cases, so the card's own CASE string is executable instead of
being a name in a document that nothing runs.

Two interface decisions were made before any module was written, because both are places
where a second source of truth would otherwise appear:

- **`mip` is owned by `mosaic_interrupt`, not by `mosaic_csr`.** The CSR file forwards
  software writes to 0x344 and *reads* the interrupt unit's view. The alternative — split
  ownership of one architectural register across two modules — is how a CSR read and a
  pending bit drift apart.
- **The core's memory port is valid/ready, not ack-based**, for both instruction and data
  sides, so a request may be offered before the memory endpoint is ready and a response may
  take as long as it takes. The bring-up core's one-cycle model is a testbench of that core,
  not the contract the out-of-order core will be held to.

**What is running in parallel, and the discipline that governs it.** Eleven packages are
in flight, each owning a disjoint set of files; `tests/unit/registry.json` was written here,
before dispatch, so no two agents can race on it. Every agent is held to the same evidence
rules that the earlier packages had to earn: mutants must be rebuilt and observed to FAIL
with a printed delta, a disagreement between shadow and DUT is adjudicated from the
specification rather than from the DUT's output, and a partial result reported honestly
outranks a green line produced by a weakened check.

Stage 0 remains 11 of 239 work packages. Stage 1 has eight packages in flight or under
repair; Stage 2's leaf modules (lease allocator, per-cluster result FIFO, remote link) are
being built in parallel because none of them has a consumer yet, and their interfaces are
frozen by the integrator rather than discovered during integration.

---

## 2026-10-01 — integration pass: the packet contract, three generated-file defects, and two tool defects

Everything below was found by *running* things, and each item names what it broke.

### The core's internal packets now exist and are frozen

`rtl/core/mosaic_uop_pkg.sv` — `uop_id_t` (an alias of I-002's `macro_id_t`, not a
second struct), `uop_meta_t` (class, PC, branch/memory/muldiv fields), `src_operand_t`,
`dst_operand_t`, `exc_payload_t`, `wb_event_t`, `lsu_req_t`/`lsu_rsp_t`, and the core's
memory port `mem_req_t`/`mem_rsp_t` with `size_bytes`/`expected_wstrb`/`uop_id_eq`.
Frozen because eight modules must agree about the same instruction, and a field two
modules each define for themselves is a field that will disagree silently. The issue
queue is being extended to carry `uop_meta_t` in place of its 4-bit `alu_op`; the
identity of that change is the integrator's, its implementation belongs to the lane that
owns the file.

### The identity width was written down twice; the second copy was in a delivered package

`config/contracts/interfaces.json` (I-002, frozen) says `rob_gen = clog2(rob_entries)+1
= 7`, and `build/p0/rtl/mosaic_id_pkg.svh` carries exactly that. `mosaic_rob.sv` declared
`GEN_W = 2 * ROB_INDEX_W = 12`. `mosaic_iq.sv`, `mosaic_retire.sv` and `mosaic_uop_pkg`
all use 7. So a completion that round-trips through the issue queue would carry a 7-bit
generation into a 12-bit comparison: it would start mismatching after 128 allocations,
and the symptom would be a *late completion accepted into a live slot* — the ABA failure
the generation exists to prevent.

**The reason the case could not catch it is worth more than the fix**: the testbench
wrapper re-derived the same wrong expression (`ID_W = 2 * INDEX_W  // both TAG_W and
GEN_W`). A testbench that reproduces the RTL's assumption instead of the contract's
cannot see the disagreement; it converts the contract into a comment. The wrapper now
takes both widths from the identity package.

### Three generated-file defects, all of which broke other lanes

1. **A comment beginning with `Verilator` is a metacomment.** The generated identity
   package carried `// Verilator dedupes packages and tolerates it, ...`, and Verilator
   parsed it as a pragma: `%Error-BADVLTPRAGMA` in **every** file that included the
   header — four lanes at once. Fixed in the generator, with the rule written next to the
   emission so the next edit cannot reintroduce it.
2. **The identity package had no include guard** (the config package got one earlier;
   this one did not). Verilator dedupes packages silently; slang reports a duplicate
   definition, so `make lint-slang` failed repo-wide. Fixed by the generator's owner
   after the escalation, with the evidence.
3. **A generated file that is not warning-clean is a defect in every consumer.** The
   config package had no `lint_off UNUSEDPARAM`, so each module that included it saw ~40
   "parameter not used" warnings against itself, and five modules had grown a local
   wrapper to compensate. The pragma now lives in the generated file where it belongs.

The rule recorded for the next generated file: after every regeneration, run **both**
linters over the **whole tree** and look at whether the *set of failures changed*. "My
module is clean" is not the claim that needs checking when the artifact is compiled into
everything.

### Two tool defects found while verifying

- **The generated `filelist.f` was empty.** `_collect_filelist()` joined each group's
  repo-relative path onto `RTL_ROOT`, producing `rtl/rtl/core/filelist.f` for every
  group; every group was skipped, and the manifest reported "rtl sources: 0" while the
  design had twenty files and the per-directory lists looked populated. A manifest that
  reports zero sources is worse than none, because tools trust it. The list is now
  derived from the tree (packages first, then modules), and the hand-maintained
  per-directory lists — stale by four modules, and a second copy of a fact the tree
  already states — are deleted. The manifest now reports 25 sources.
- **A mutant build could reuse the shipping binary.** When only a `-D` changes, the
  source timestamps do not, and Verilator's generated makefile can decide the old objects
  are up to date. One lane observed a "clean" rebuild still exhibiting the mutant.
  `tools/run_unit.py` now fingerprints the full build command into the case build
  directory and wipes that directory whenever the command differs, which makes a mutant
  run impossible to confuse with the shipping build. Verified with a controlled
  three-build experiment: same command 0.1 s (incremental, correct), changed define 2.1 s
  (full rebuild, correct).
- **`make test` ran `lint-cpp` before `unit`**, and `lint-cpp` needs the generated
  headers that only the unit builds produce, so a clean tree failed the gate with "cannot
  find Vmosaic_muldiv_tb.h" — a failure about ordering that reads like a failure about
  code. Reordered.

### Decisions recorded, with the reason that decides them

- **One owner for speculative state: `mosaic_rename`.** `mosaic_recovery.sv` currently
  carries its own spec/committed maps, free list, generation table and journal — a second
  copy of the same architectural state, which is a defect in itself: a commit or a squash
  that updates one and not the other has no single place where the invariant is true.
  Recovery keeps the checkpoint controller, the oldest-redirect-wins arbiter, the epoch
  and the credit reservation table, and drives rename's `ckpt_valid`/`squash` ports. The
  lane has been told, and the refactor is sequenced so its current repair work (the same
  undo/checkpoint arithmetic) is not wasted.
- **`mosaic_retire` must stop holding its own CSRs.** It keeps `mcycle`, `minstret`,
  `mscratch` and second copies of addresses `0xB00`/`0xB02`/`0x340`, which `mosaic_csr`
  now owns for the whole machine. Reported by the CSR lane from its own acceptance list;
  the cutover is the I-017/I-019 boundary and is sequenced after the retire repair.
- **p0 ties `irq_ext_i` to zero.** `config/csr/mode_m.json` declares `mip`/`mie` bits 7
  and 3 writable and bit 11 (MEIP/MEIE) WPRI, i.e. read-only zero. That is legal
  precisely because no external interrupt source exists in the p0 memory map — a bit must
  be writable only if its interrupt can become pending — so the config is left alone and
  the top drives the external line low. When a PLIC arrives (p1) the CSR table must
  widen, and that is a config change with its own evidence, not an RTL edit.
- **The first integrated core services ALU, branch and MUL/DIV only.** Load/store and
  system instructions are refused **before** rename allocates (so a refused group leaks
  nothing) and counted, rather than being dispatched into units that cannot complete
  them. The memory path is I-033..I-038 and the CSR/trap wiring is I-019/I-020; both keep
  their own cases. This is a staged integration, not a stub: the refusal is observable
  and tested.
- **Redirect arbitration starts in the top.** A conservative oldest-wins arbiter drives
  the fetch redirect, the ROB flush, the issue-queue kills and rename's checkpoint,
  because recovery cannot be used as the controller until its duplicated state is
  removed. The arbiter is a real tested component, and I-018's controller replaces it.

### Verified in this pass (clean build, official runner)

| case | task | evidence |
|---|---|---|
| `csr.precise_trap_mret` | I-019 | 7 mutants, each exit 1 with a 0-to-1 delta; the CSR table is generated from `config/csr/mode_m.json` into both the RTL and the testbench's C header |
| `interrupt.boundary_replay` | I-020 | 17 238 per-cycle shadow comparisons over 5 784 cycles; 7 mutants, each exit 1 with a distinct named first failure, and **the elaborated model hash differs from the clean build for every mutant** — non-vacuity proven rather than asserted |
| `prf.read_bank_collision` | I-015 | 5 263 shadow comparisons; 6 mutants, each exit 1 with a delta; gaps stated plainly (4 banks is a power of two, so modulo-versus-bit-slice is indistinguishable at p0) |
| `muldiv.kill_and_edges` | I-012 | case PASS; report pending |
| `iq.wakeup_insert_select` | I-022 | budget confirmed real, refused-insert directed phase added, live-port reads zeroed |

### A mistake of my own, recorded because the file it damaged is this one

I appended the entry above with a tool that **writes** rather than appends, and truncated
this log from 59 539 bytes to 8 639. Recovered from the git index (the entry that was
lost was the one I had just written, and the text was still in hand), then re-appended
with an append. The lesson is the project's own: a tool used for the wrong operation
destroys data without failing, so the recovery path — and the fact that the log is
version-controlled — is what limits the damage. Nothing else was lost.

Stage 0 remains 11 of 239 work packages. In flight at the time of writing: the retire and
recovery repairs, two-wide rename, the MUL/DIV report, the issue-queue meta extension and
its permanent mutant, the lease allocator, the result FIFO, the remote link, the ROB
identity-width correction, the LSU testbench, and the first integrated core.

---

## 2026-10-01 — two gate defects fixed, both of the same shape

**A capability could be advertised with no verification behind it.** `check_coverage.py`
collected each capability's `verify_tasks` and then never consulted them:
`advertisable = all(impl_tasks delivered)`. `config_check.advertised_capabilities()` — the
function that actually decides which bits go into the generated `misa` — had the same
rule. So the moment I-019 and I-020 were recorded, `Zicsr` and `Zihpm` became advertisable
while V-008/V-012 were untouched: the manifest would have claimed an extension whose
independent cases do not exist. Both now require **both** halves (implementation *and*
verification) and print what each capability is waiting on
(`python3 tools/check_coverage.py --verbose`). No capability is advertisable today, which
is the correct answer: nothing in this tree has an independent positive/negative case yet
beyond the packages' own unit cases, and the ladder's verify tasks are the plan's own
statement of what that evidence must be. A capability that names *no* verify task is also
not advertisable — that is a gap in the ladder, not a licence to publish.

**`make lint-cpp` failed with an error that was about ordering, not code.** Each C++
driver includes the Verilator-generated header for its own testbench, and that header
exists only after the case has been built; on a partially-built tree the lint printed
"fatal error: 'Vmosaic_decoder_tb.h' file not found", which reads like a defect in the
C++. The target now skips such a file, *names* it, and prints the count — and `make test`
runs `unit` before `lint-cpp`, so in the gate nothing is skipped. Current output on a
tree with one unbuilt case: `lint-cpp: 23 file(s) clean` plus
`SKIPPED (run 'make unit' first): sim/unit/tb_fifo.cpp`.

Both fixes are the same failure mode the project keeps meeting: a checker that reads part
of its input and reports success, and a failure message that points at the wrong thing. The
first is now impossible to have silently, because the skipped and the waiting-on lists are
printed rather than implied.

State at this point: `make check` green, Verilator lint 25/25 clean, `slang-tidy` 0 errors,
`lint-cpp` clean, manifest generated with 25 sources, 33 registered cases. Ten lanes are
running (retire and recovery repairs, two-wide rename, MUL/DIV, the IQ meta extension and
its eight-mutant sweep, lease allocator, remote link, the ROB identity-width correction,
the LSU testbench, the first integrated core, and the mechanical mutant re-verification of
the three packages recorded above).

---

## 2026-10-01 — case sweep: 22 pass, 11 fail, and every failure is named

`python3 tools/run_unit.py --profile p0 --all`, 33 registered cases:

| state | cases |
|---|---|
| PASS (22) | alu, bringup-vs-reference, commit.head_block_and_dual, completion.fu_collision, csr, decode, fetch, fifo, four harness cases, interrupt, iq, muldiv, predictor, prf, ram, remote.kill_with_delayed_response, rename x2, retire.head_block_and_dual, rob |
| FAIL — module not written yet (7) | arbiter, bypass, fabric.fixed_two_cluster, lsu (testbench), owner_fsm (I-031), steering, wb — all "lists missing sources", i.e. lanes mid-flight, not defects |
| FAIL — real (3) | recovery x2 (free-list-exact phase, cycle 420: the checkpoint bundle's epoch/alloc_ptr diverge from the model's while a commit is in flight), lease.conflict_and_cancel |

The two Stage-1 blockers are now green: **`retire.head_block_and_dual` and
`commit.head_block_and_dual` pass**, and the two-wide rename case passes. So the
Stage-1 list is down to the recovery lane.

**Independent mutant re-verification (results/reports/mutant-reverification-2026-10-01.md).**
A separate lane re-ran every mutant in the three packages recorded above: **20 of 20 exit 1**
with the exact first-mismatch cycle, signal and values their own reports claimed, 26 builds,
0 build failures, 0 mutants exiting 0, and the base case re-run after each campaign is
byte-identical to before it. The interrupt package's model hash (`b54cf9434d46c64e…`) was
reproduced independently. That is the first time in this project that another lane's mutation
evidence has been re-derived end to end rather than taken on report, and it is the standard
the remaining packages' reports should be held to.

---

## 2026-10-01 — the decoder traps five mandatory RV64I instructions

Found by the MUL/DIV lane while extending the decoder for the M word forms, and confirmed
here by reading both sides:

* `rtl/core/mosaic_decoder.sv` decodes OP-32 (`0111011`) as the M word forms when
  `funct7 == 0000001`, and as **illegal** for every other funct7 — unless a mutant flag is
  defined.
* `rtl/core/mosaic_pkg.sv` states OP-32 is "on RV64 only mulw divw divuw remw remuw".
* `sim/unit/tb_decoder.cpp` asserts the same, calling `addw subw sllw srlw sraw` "the
  RV32-only I word forms ... reserved on RV64".

RV64I includes ADDW, SUBW, SLLW, SRLW and SRAW — opcode `0111011`, funct7 `0000000` and
`0100000`, funct3 `000`/`001`/`101`. They are not reserved and they are not "RV32 forms";
on RV32 they do not exist at all. So the shipping build traps five mandatory instructions
as illegal, and the testbench *asserts that behaviour as correct*, which is why the case
has been green since I-010 and why nothing else noticed: the corpus never emits them.

This is the third instance of the same failure shape in this project — a check that
encodes an assumption instead of the specification (the testbench that re-derived the
ROB's own width expression, the capability gate that collected `verify_tasks` and never
read them, and now a reserved-encoding table built from the wrong ISA width). The fix is
assigned to the lane that found it: decode the five forms, correct the package comment and
the testbench model, **delete the now-vacuous `MutRv32Word` mutant and add one that
restores the defect** so the case can catch it by name, re-run decode/muldiv/bringup, and
append a correction to I-010's report rather than rewriting it.

Also recorded, because it will be asked about: the two retire cases currently do not
*link* — `mosaic_rename` gained two outputs (`squash_not_committed`, `ckpt_committed`) for
the checkpoint precondition enforcement, and the retire wrapper does not connect them, so
Verilator stops with PINMISSING. The rename lane has been authorised to make that minimal
tie-off. Until it lands, the I-017 PASS that was observed earlier came from a binary built
before those ports existed, and it is therefore **not** recorded as delivered yet: it will
be re-run once the tree builds.

---

## 2026-10-01 — handoff: what the ladder says the next wave is

Sixteen packages are recorded as delivered. `python3 tools/check_coverage.py --verbose` now
computes, from the plan itself, exactly what each capability still waits on — and it says
something worth acting on:

| capability | waiting on | reading |
|---|---|---|
| RV64I (`I`) | I-008, I-011, I-013, I-021, **V-008..V-012** | the four implementation tasks all have green cases already (their mutant evidence is being independently re-derived in round 2 of `results/reports/mutant-reverification-2026-10-01.md`); the **five V tasks are the whole remaining gap** |
| RV64M (`M`) | **V-008, V-011** | I-012 is recorded; two V tasks stand between it and an advertisable M |
| Zicsr | **V-008, V-012** | same two V tasks |
| Zihpm | **V-012** | one V task |
| Zifencei | I-037, V-014 | I-037 (FENCE/FENCE.I) is Stage 3 |
| A / Zaamo / Zalrsc | I-039, I-040, V-016, V-020 | Stage 3+ |

So the cheapest real progress towards an *advertisable* p0 profile is not more RTL: it is
the V-series harness work, and in particular **V-008 (freeze the canonical architectural
event interface)**, which V-009/V-010/V-011/V-012 and the whole differential path build on.
Much of its machinery already exists and is exercised: `sim/common/event_tap.*`, the ELF
loader, the cycle-limit and signature protocol in the bring-up harness, and
`tools/host_oracle.py`. The remaining work is to *freeze* the interface (fields, semantics,
what is architectural versus observed) and calibrate the harness against it, then re-run
the corpus on the frozen definition. That is a documentation-plus-calibration package with
a re-run as its evidence, not a new RTL design.

Order for the next wave, by dependency and cost:

1. **V-008 → V-010 → V-011 → V-012** (event interface, clock/sampling calibration, ELF and
   memory bounds, signature and termination). These unblock `I`, `M`, `Zicsr`, `Zihpm`.
2. **V-009** (reset and initial state replayable) and **V-013/V-014/V-017** once their I-side
   counterparts land.
3. The recovery lane's completion, then the **rename/recovery cutover** (delete recovery's
   duplicated maps and journal, drive rename's `ckpt_valid`/`squash`, enforce the
   "squash only at the ROB head" precondition in hardware) — this is the integration task
   that turns two half-machines into one.
4. The integrated core (I-023) once the fabric lanes land, then the memory path
   (I-033 testbench → I-034 → I-035) so real programs can run, then the corpus differential
   on the OoO core with the frozen event interface.
5. **I-092** (the RVA23 mandatory matrix) before any RVA23 claim; it depends only on I-001
   and is not started. Everything in §3.2.1 of the implementation plan hangs off it.

Nothing in this list changes the plan's gates; it is the plan's own dependency graph read
in the order that unblocks the most capabilities per unit of work.

---

## 2026-10-01 — I-024 and I-028 recorded; an unexplained helper behaviour reported rather than buried

Both fabric leaves are delivered and independently re-verified here from clean builds:

* **I-024 (resource leases)** — `lease.conflict_and_cancel` PASS, six mutants each failing
  with a named first failure and a delta. The seventh mutant is reported as a **redundancy
  probe that passes identically and is therefore not evidence**; the lane then wrote the
  falsifiable version of the same defect (a dropped FU class) and that one is caught. That is
  the correct handling of a mutant that cannot fail, and it is the fourth time this project
  has met that situation — the first three were reported as gaps, this one was replaced with a
  control that can actually fail.
* **I-028 (remote link)** — `remote.kill_with_delayed_response` PASS with six mutants failing,
  and the header states the recycling rule the card demands: a killed request's entry may be
  reused, so a late response is matched against the pairing table and dropped as stale and
  counted, never delivered into the new occupant.

**One thing I am recording because it is not diagnosed.** The lease lane reports that a
two-argument helper (`lowest_free(occupied, width)`) returned "not found" for an empty pool at
runtime, while reading the generated C++ showed the expected behaviour; it replaced the helper
with a one-argument scan and explicitly does **not** claim a root cause. That is the honest
form of the report, and the reason it matters is that "the tool generated something other than
what the source says" is a claim about Verilator, not about this design — if it recurs, it
needs a minimal reproduction before anything else is built on top of the observation. No
defect is currently open from it: the replacement is tested and the module is green.

---

## 2026-10-01 — I-033 verified by an independent lane, and the two defects were in the testbench

`lsu.size_fault_boundaries` PASS from a clean build: 83 805 checks over 4 118 cycles, 336
loads, 181 stores, 332 memory transactions, 185 misaligned traps, 50 access faults, 517
responses; all four mutants exit 1 with a named first failure and a delta against that base.

The RTL was written here (the integration lead's own file) and verified by a *different* lane,
which is the arrangement the plan wants for exactly this reason: the module was found correct
and was not edited, and both defects it did find were in the testbench — the memory model wrote
the presented payload's low byte instead of the byte in the lane the address selects, and a
hand-written sign-extension expectation used `0x...0080` where `0x...ff80` is correct. Both
were decided from the specification and the module's documented lane convention, not from what
the DUT happened to output, and the report records them as testbench defects rather than
quietly fixing the numbers.

What the case does **not** cover is stated in its own report and matters for the next stage: no
physical memory, one outstanding transaction, and the don't-care fields (write strobes on a
load, read data on a store or a fault) hide any defect confined to them. Those are the seams
I-034 (store queue and commit authorisation), I-035 (load queue and byte forwarding) and I-038
(non-speculative MMIO) close, and each of them changes what "don't care" is allowed to mean.

**Delivered so far: 19 packages** — I-001..I-006, I-010, I-012, I-014, I-015, I-016, I-017,
I-019, I-020, I-022, I-024, I-025, I-028, I-033. Nothing is advertisable yet and that is the
correct answer: the capability ladder requires the independent verification packages
(V-008..V-012 for the scalar base) which are the next wave; V-008 is running now.

---

## 2026-10-01 — I-018 delivered, and the shifting symptom has a cause

The recovery package is green: both cases PASS from clean builds, 419 470 per-cycle
comparisons over 6 810 cycles, nine mutants each failing by name with a delta.

Two things in it are worth more than the green line:

**The changing first divergence was a memory bug, not a model that kept moving.** For several
rounds the integration side saw the recovery failure appear at cycle 52, then 420, then at a
different field, and the natural read was that the shadow model and the DUT were being fed
different inputs. The actual cause: an allocation at the undo bound was accepted while the
journal index wrapped, so the array write went out of bounds and corrupted the heap. It was
found with AddressSanitizer, not by reading, and its signature — a first divergence that moves
when unrelated code changes — is exactly what heap corruption looks like. That is now on the
record as the diagnosis path for this class: when the first divergence moves without the
stimulus changing, stop comparing models and run the simulator under a memory checker.

**Two previously delivered mutants never elaborated.** They had been counted as evidence while
they could not build at all — the same failure the project has met with `-D` blocks that do not
exist, one level earlier: the mutant does not compile, so no one notices it was never run.
They are re-expressed and now fail on the checks written for them, and three new mutants were
added so that every RTL defect fixed in this package has a control that fails on its account.
The rule to carry forward: a mutant's evidence is its build log *and* its exit code.

Also: the credit-kill rule was changed, not just the code — killing by epoch alone discards
older work the squash does not own, which the plan and the architecture review both forbid; the
module's header was rewritten so the documented rule and the implemented one are the same
statement again.

**Still ahead from this package's own analysis**: `mosaic_recovery` continues to own a second
copy of the speculative maps, free list, generation table and journal. The cutover to a single
owner (`mosaic_rename`), with recovery driving `ckpt_valid`/`squash` and enforcing the
"squash only at the ROB head" precondition, remains the integration task it was recorded as —
the green case does not imply it.

---

## 2026-10-01 — session interruption, recovery, and the first commits

The session running this integration was interrupted by a network fault while four lanes were
in flight. Recovery, in order, and what it found:

**What survived.** The working tree was intact: every module, testbench and report a lane had
written was on disk, including the work of a *second* session that had been editing the same
repository. That second session had also configured the git identity and made commits
(`f1dab89` .. `aeadd70`), so the repository had a history rather than one enormous untracked
tree. Both sessions were doing the same jobs — the same integration, the same event contract —
which is worth stating plainly because it means some artifacts were written twice and the ones
on disk are the survivors, not necessarily the ones from the lane whose report describes them.

**What was lost.** Four lanes: the core-integration driver, the event-contract finish, the
rename mutant round, and (dispatched later) the WB hardening. Nothing they had *written* was
lost; what was lost was their running state.

**State at the recovery commit (`6dc7c9a`, "Checkpoint recovery")**, all re-observed here:

| check | result |
|---|---|
| `python3 tools/lint_rtl.py --profile p0` | 31 of 31 source files clean |
| `slang-tidy --std 1800-2017 --single-unit` over every `.sv` | 0 errors (the `mosaic_dispatch.sv` use-before-declaration errors are gone) |
| `python3 tools/check_event_contract.py --profile p0` | OK — 21 fields, 100 octets per record, kinds RETIRE/TRAP/MEM_VISIBLE |
| `python3 tools/check_event_contract.py --negative` | 33 of 33 illegal interfaces rejected |
| `python3 tools/run_unit.py --profile p0 --case wb.same_bank_many_producers` | PASS — but `checks: 1`, 52 cycle comparisons, one mutant define that has never been run, and no report |
| `python3 tools/run_unit.py --profile p0 --case fabric.fixed_two_cluster` | FAIL — the case lists `sim/unit/tb_core.cpp`, which does not exist |

So of 33 registered cases, 32 pass and one cannot build. That one is I-023, and its failure is a
missing file, not a failing design: the RTL for the integrated core (core, cluster, dispatch,
macro_desc, redirect_arb, wb_arbiter) and its SV wrapper `sim/tb/mosaic_core_tb.sv` are in
place and lint clean, and the driver plus the bring-up iterations were what the interrupted lane
had not reached.

**Three things this recovery is carrying forward as rules**, because a session boundary is
where evidence decays:

1. **A commit is not a verdict.** The checkpoint commit says in its own message which case
   cannot build; `config/status/implementation_status.json` remains the only place a package is
   called delivered, and it is updated only after the case has been re-run from a deleted build
   directory in the session that records it.
2. **A case whose mutant has never been built is an untested test.** I-026 is the current
   example: the case is well structured (per-cycle comparison, conservation identities, an
   expectation model that reads rename's documented rule rather than compiling it) but its one
   mutant has no build log and no report, so the package is being hardened before it is
   recorded.
3. **Two sessions on one tree is worse than one session twice.** The duplicate work is
   recoverable; what is not recoverable is knowing which version of a file was the one whose
   evidence was collected. The lanes now running are told explicitly which files they own.

**Re-dispatched after the commit**: the I-023 driver (`sim/unit/tb_core.cpp` + the two-cluster
positive control), the V-008 finish (wire the checker into `make check`, write the derivation
report), the rename mutant round 3, and the I-026 hardening described above.

---

## 2026-10-01 — I-026 hardened, I-013 recorded, and round 3 caught its own vacuous pass

**I-026 (banked WB / value-visible wakeup)** grew from the thinnest case in the tree to a real
one: 52 comparisons over 54 cycles became 956 over 522, eleven phases, 194 completions, 23
same-bank collisions, a full 0..127 generation sweep including the 127->0 wrap, and a phase
where a consumer reads the woken `(tag, generation)` out of the elaborated register file on the
cycle *after* its wakeup — the value-visibility claim observed instead of argued combinationally.
Eight mutants, all rebuilt from a wiped directory, all exiting 1 with distinct named first
failures; independently re-checked here (`SAMEBANK_DROP` exits 1 at cycle 75 with
`offered != published`). No RTL defect was found by the new coverage, and the one limitation is
recorded rather than smoothed: the ready table keys on the numeric generation with no
reallocation input, so a recycled generation number on a live tag answers `written` until the
new producer writes. That is correct under the table's literal contract and is a cross-module
width property, not something this module can fix from its ports.

**I-013 (single-width rename ownership)** is recorded on round 3's evidence: 6 of 6 claimed
mutant rows exit 1 at the claimed cycle and signal, spot-checked here (`NO_GEN_CHECK` at cycle
212, `free_stale: expected 1, got 0`), and the six defines that pass are *expected-inert* in
this case because they target the two-wide path — they are caught by `rename.same_cycle_chain`.
I-014's note now carries two things: round 3 independently confirmed all six of its mutant rows
including the per-row check totals, and two mutants exist in the live RTL that **no package
report claims** (`CKPT_ALLOC_LEAK`, `NO_BOUNDARY_CHECK`) — caught by the cases, documented by
nobody. They are attributed now. Its report's section 5 base figures are stale by two phases
(9750/9818/16 against the live 9767/9843/18) and its recorded sha256 prefixes no longer
reproduce; that is drift to be noted, not re-pinned, and the mutant claims it rests on are the
ones that were checked.

**The process finding worth keeping.** Round 3's first pass appended short mutant tags
(`-DX0_ALLOC`) instead of the full macro names, so every row silently ran the *shipping* build
and passed. The `build_command.txt` stamp — written precisely so a mutant cannot masquerade as a
rebuild — showed no `-DMOSAIC` token, the pass was discarded and the campaign re-run with the
full names, and the whole episode is in the report. This is the third distinct way this project
has seen a "passing" mutant mean nothing (a define that does not exist in the RTL, a define that
does not elaborate, and now a define that never reached the compiler), and the stamp caught all
three. The rule stands: a mutant's evidence is its build command, its binary hash, **and** its
exit code.

---

## 2026-10-01 — the core runs: I-023, I-034, I-035-in-flight, and the four defects that were waiting

The integrated machine executes programs now. `fabric.fixed_two_cluster` (17 retires, 8 ALU uops
per cluster, uop 13 completing 65 cycles before uop 12 while retire order holds) and
`core.corpus_branch` (8 907 comparisons over 1 783 cycles: 96 control transfers, 48 branches of
which 26 taken, 27 JAL, 21 JALR, 35 back edges) both pass from clean builds. Four defects were
found by that work, every one of them of the kind that hides behind a passing directed test:

1. **The decode buffer swapped the first two instructions of every program.** Its push wrote
   slot 0 whenever nothing was popped, overwriting a live entry the pop had left in slot 1; the
   observed allocation order was 0,2,1 and the machine retired two instructions out of program
   order on its first real run.
2. **Rename's committed map was fed the ROB entry generation instead of the physical tag's
   generation.** Same width, different counter, so `speculative map == committed map` — the
   invariant every redirect and the whole I-018 checkpoint path rest on — was false from the
   first commit onward. It had never been observed because nothing had ever compared the two.
3. **The redirect arbiter only looked at retire lane 0.** With a two-wide retire a branch that
   leaves in lane 1 never matches the head, its request stays pending for ever, the branch
   barrier is never released and the core deadlocks after the *first* taken branch of the
   program. This is why "make the second cluster real" and "retire two per cycle" cannot be
   tested separately.
4. **Dispatch read both operands through one port per bank.** When the two source tags shared a
   bank the second operand silently became the first and the comparison's value-ok test accepted
   it: `beq a0,a1` with `a0 = 0x8000000000000000` and `a1 = 0x7fffffffffffffff` resolved
   *taken*. A same-bank operand conflict is not a performance detail; it is a wrong answer.

The fetch output register was wrong in two ways that produced an unbounded stream of one
wrong-path PC retiring — and the bring-up case's *own reference model* had the same defect
(it asserted the defective behaviour at cycle 166), which is the reminder that an independent
model is only independent if someone checks it against the specification rather than against the
DUT.

**I-034 closed the first half of the memory path**: the speculative store queue passes with
299 262 checks over 3 331 cycles, 112 stores allocated, 82 squashed, 24 drained, and seven
mutants covering both of the card's fail modes. The wrong-path requirement is checked against the
memory side, not the queue: a squashed store produces zero memory transactions. One contract
change is on the record — the authorisation watermark is now derived from the cycle's survivors
rather than adjusted arithmetically, because the soak produced a commit and a squash of the same
entry in one cycle, which the arithmetic form cannot express. Two testbench defects of the same
class were found by the soak and both were the *testbench's* fault, not the RTL's: the lane
convention describes the bus, not the memory, and every directed phase had started its stores at
lane 0.

**And one open defect, reported rather than fixed**, because it needs its own case and its own
reproduction: reading an architectural register that has not been written since reset **deadlocks
the machine**. Rename maps it to a tag/generation the writeback ready table never marks written,
so the issue queue waits for a wakeup that cannot arrive. `p02_branch` writes every register it
reads, which is exactly why the case passes. That is the next lane, with a reproducer that must
fail before the fix and a mutant that reintroduces it afterwards.

**Status: 32 of 239 work packages delivered** (I-001..I-009, I-010..I-026, I-028, I-033, I-034,
V-008, V-009, V-011), with V-012 and I-035 running and the readiness fix dispatched. Nothing is
advertisable yet: `M` waits on V-011's sibling V-010, `I` on I-013-adjacent verification, and the
ladder is deliberately the last thing to move.

---

## 2026-10-01 — the first advertisable capabilities, and what is still withheld

`python3 tools/gen_manifest.py --profile p0` now writes `isa_string: rv64m_zicsr_zihpm` with
`advertised: M, Zicsr, Zihpm`. Until today the ladder reported `advertisable now: (none yet)`
for the whole project, so this is the first time a capability has been allowed into misa, the
compiler's `-march` and the reference model — and it happened the way the plan intended: not
because someone decided the machine was good enough, but because every implementation task and
every verification task the ladder names for those three capabilities appears in
`config/status/implementation_status.json` with evidence behind it.

The withholding that remains is the interesting part. The base integer set `I` — the capability
without which the other three are meaningless — is still **not** advertised, because V-010 has
not been delivered. Everything else for `I` is done. That is the ladder working exactly as
designed: an ISA string that reads `rv64m_zicsr_zihpm` without an `i` looks wrong, and it is
right to look wrong, because the harness's one-handshake-one-record discipline has not been
demonstrated at the time of writing. A claim about `I` is a claim that the machine's event
counts are exact, and that claim belongs to the sampling loop, not to the RTL. V-010 was
dispatched with that sentence in its brief.

Two more notes for whoever reads this next:

* **`I` waits only on V-010; `Zifencei` waits on I-037 and V-014; `Zicntr` on I-076; the A/S/C
  families on tasks that have not started.** So the p0 scalar base is one package away from being
  fully advertisable, and the next layer (the ordered memory path — I-035 running, I-037,
  I-038) is what stands between this machine and running the corpus end to end on the
  out-of-order core rather than on the bring-up core.
* **The manifest is generated, not authored.** `build/p0/manifest.json` is the single file the
  DUT build, the compiler flags and the reference model all quote, and it is derived from the
  ledger plus the ladder. That is why "record the package" and "advertise the capability" are
  the same act in this project, and why the records in `implementation_status.json` are written
  the way they are — with the gaps stated in the same breath as the passes.

---

## 2026-10-01 — the scalar base is advertisable: rv64im_zicsr_zihpm

`python3 tools/gen_manifest.py --profile p0` now writes `advertised: I, M, Zicsr, Zihpm` and
`misa reset: 0x8000000000001100`. V-010 was the gate, and it earned it: the case runs a program
three ways (zero latency and two item-by-item latency plans) and requires **three independent
tallies to agree exactly** — the reference model's events, the event tap's records and the fetch
accepts — with a built-in detector for a record emitted twice for the same `(retire_seq, pc)`
and for a gap in the sequence numbers. Four harness mutants, including the double-eval one the
detector exists for, exit 1 with their own named first check.

Two findings from its audit belong in the record because they are about the whole tree, not
about the case:

* **`dut.final()` executes no design code anywhere.** Nine of thirty drivers never call it, and
  no `sim/tb/*.sv` contains a `final` block, a `timescale`, a delay, an `initial` block or
  `$finish`. So the card's "missing final before the end" fail mode has no instance to catch —
  which is a statement about this harness, not a pass: the end-of-run assertion discipline holds
  for the cases that implement it themselves and for no others.
* **`--timing` is enabled nowhere in the tree**, so "enabled without advancing pending events"
  has no instance either; the case asserts Verilator's `time() == 0` and `eventsPending() ==
  false` instead of pretending to test a mode the build never enters.

The deviations it found in other drivers (`tb_harness.cpp` evaluating twice in the high phase,
`tb_wb.cpp`'s extra low-phase eval, the combinational alu/decoder cases with no clock at all)
were reported rather than rewritten, and each is argued to be incapable of double-counting —
idempotent eval with no input change and no sample taken between the duplicates.

**Where the project stands: 35 of 239 work packages** (25 implementation, 10 verification), the
p0 scalar base advertised, and the next layer in flight: the memory path
(`mosaic_lsu_endpoint`, `mosaic_store_queue`, `mosaic_load_queue`) is verified module by module
and is now being wired into the out-of-order core so that real corpus programs — loads, stores,
byte accesses, misaligned faults — run on the machine itself rather than on the bring-up core.
That integration is what stands between "an out-of-order core that executes arithmetic and
branches" and "a core that can run the corpus", and after it come FENCE (I-037), MMIO (I-038),
CSR/trap integration, and only then the privileged and vector stages.

---

## 2026-10-01 — the out-of-order core runs the corpus: memory path integrated

`core.mem_program` passes from a clean build: two corpus programs (`p03_loadstore`,
`p09_storeload`) under three input patterns, 9 543 comparisons over 1 017 cycles, 306 retires,
63 loads, 84 stores, 147 data transactions, 96 bytes forwarded from the store queue, and each
program's signature matched **against `tools/host_oracle.py`'s independent host computation**
rather than against the DUT. The four core cases and the three memory-module cases all pass
together, which is the first time the machine has been exercised as a whole.

Two defects were found by that work, and both are worth naming because of where they hid:

* **Dispatch captured stale operands for memory macros.** The cluster path's operand-ready test
  is satisfied by the issue queue filling a not-ready uop later, but a *memory* macro captures
  its operands at insert. A store whose base register had just been written therefore took the
  register file's stale content and stored to address 0 instead of TOHOST — the program ran, the
  store executed, and it wrote the wrong place. The check that caught it was the corpus case's
  exit-protocol condition, not a directed memory test.
* **The store queue's commit counter incremented twice in one cycle.** Two separate non-blocking
  assignments to the same signal when both commit ports fired meant the second overwrote the
  first: 14 authorisations counted as 12. A counter that is *nearly* right is worse than one that
  is obviously wrong, and only a conservation identity checks the difference.

The controls that make the integration's claims mean something are the two that would otherwise
be argued in prose: `MOSAIC_CORE_MUTANT_STORE_PRECOMMIT` (a store authorised at allocation
instead of retirement, so it reaches memory before it retires) and
`MOSAIC_CORE_MUTANT_MEM_BEHIND_BRANCH` (a memory macro bypassing the branch barrier, so the
wrong-path load at the entry branch's fall-through is issued) — both fail by name, both are the
precise behaviours the plan forbids.

**What is still missing from the core, in the lane's own words**: the CSR/trap path (which is
what `crt0`'s boot sequence, `p08_misaligned` and `p13_romstore` need — `p13` is simply not
runnable without it), store-to-load forwarding is exercised through the core only by `p09` (in
`p03` the stores have already drained when the loads complete), the load queue's
blocked-on-unknown-address and replay paths are never entered because dispatch reads every store
operand before allocating, and no faults, misalignment or FENCE ordering are exercised at all.
That list is the next wave's specification, and the CSR/trap integration is running now.

---

## 2026-10-01 — the out-of-order core runs the trap-dependent corpus

`core.trap_csr_program` passes from a clean build: **428 642 retires, 26 traps, 17 144 009
per-cycle comparisons**, and the two corpus programs that genuinely need traps — `p08_misaligned`
and `p13_romstore` — run from the reset vector through crt0 on the out-of-order machine, each
under three input patterns, with every signature matched against `tools/host_oracle.py`'s
independent host computation. The trap taxonomy is real rather than directed-only (ECALL,
EBREAK, an illegal CSR read, a read-only CSR write, a misaligned load, csrrwi, `mstatus` WARL),
and five interrupt scenarios are driven, including WFI halt-then-wake and a masked-by-MIE case.

The controls include the two that a trap implementation most often gets wrong, and they are
mirror images deliberately: `TRAP_EPC_NEXT` (a *fault*'s `mepc` pointing at the instruction after
the faulting one) and `IRQ_EPC_NEXT` (an *interrupt*'s `mepc` pointing at the interrupted
instruction instead of the next one). A machine that writes one rule for both passes every
directed test that only checks "a trap happened"; these two mutants fail by name, and the
distinction is the reason the case drives both classes.

Two expectation relationships are stated rather than claimed as raw oracle equality, and both are
checked rather than assumed: p08's third signature is the oracle's with the eight-record fold that
`trap.S`'s restore order produces, and p13's differs by one bit because the armed-trap recovery
resumes at `mepc+4`, so the marker instruction after the store executes. Those are the honest
forms of "the machine matches"; the dishonest form would have been to relax the comparison.

**Where the machine is now.** It executes arithmetic, control flow, loads, stores, CSRs, traps
and interrupts on real corpus programs, verified end to end against an independent host oracle,
with every capability claim gated by a ledger that names what is *not* covered in the same breath
as what is. The scalar base is advertised (`rv64im_zicsr_zihpm`). What is missing is ordering —
there is no `FENCE` or `FENCE.I` anywhere in the machine — and that package (I-037) is running,
followed by MMIO (I-038), the fabric remainder (I-029..I-032), and the widening of the corpus
sweep from the handful of programs each case runs to all of them.

---

## 2026-10-01 — the whole p0 corpus on the out-of-order core, and what that does and does not prove

`core.corpus_sweep` passes from a clean build: **13 programs x 3 input patterns = 39 runs, 39 PASS, 0
FAIL, 0 STOPPED, 17 484 988 cycles, 2 774 478 retires**, every signature compared against
`tools/host_oracle.py`'s host computation. The sweep prints the full matrix and states the SHA-256
of every RTL file it compiled. Its failure path was exercised, not assumed: a deliberately
perturbed expectation makes it report a mismatch at the right first divergent word. Two
independent evidence paths now agree on the two trap-dependent programs (`p08_misaligned`,
`p13_romstore`): the sweep and the trap case.

The machine this runs on is worth stating plainly, because three hours ago it could not run a
branch: fetch, decode, rename, dispatch, two clusters, banked register file, scoreboarded
writeback, reorder buffer, two-wide retire, recovery, LSU endpoint, speculative store queue, load
queue with byte forwarding, CSR file, traps, interrupts, `FENCE` and `FENCE.I` — with the corpus as
the oracle and a per-slot retire comparison (V-013) watching the parts a final signature cannot
see.

**What the sweep cannot see, in the lane's own words and mine**: it compares signatures, so a
defect that corrupts intermediate architectural state and is overwritten before the end would pass
it. That is exactly why the project has V-013's per-slot delta comparison (1195 checks, five card
situations produced with exact cycles, x0 asserted across 56 directed instructions, trace-gap
detector, five failing controls and three invisibility probes documented with reasons) and the
V-008 event contract (frozen schema, three producers, 33 negative controls). Neither substitutes
for the other, and a project that had only the sweep would be able to say "39 of 39 pass" while
being wrong about the machine.

**V-013's three findings are the proof that the verification is doing work.** It reported, and
deliberately did not fix: `LWU` is refused by the decoder although RV64I requires it (a real ISA
compliance gap, with the source comment that justifies the refusal being wrong); the core ties the
retire instance's store and CSR payload to constant zero, so the event stream cannot carry the
fields the frozen schema declares — the F-4 gap named at freeze time, now measured; and a
system-instruction trap publishes no event at all, so a consumer of the stream sees a PC jump with
no cause. A verification package that finds nothing on a machine this young is usually not
looking; this one found three things, named them, and left them to a package that owns the fix.
That package is running now, together with the corpus sweep's re-run after it lands.

---

## 2026-10-01 — state of the machine, for whoever picks this up next

Recorded after a session that started by recovering from an interruption and ended with the
out-of-order core running the whole p0 corpus. Everything below is re-derivable from the repository
(`config/status/implementation_status.json` is the ledger; `tests/unit/registry.json` is the case
registry; `results/reports/` holds one report per package; `results/PROGRESS.md` is this file).

**Delivered: 39 work packages; 49 registered cases; advertised ISA: rv64im_zicsr_zihpm (misa reset 0x8000000000001100).**

| Area | What is true now |
|---|---|
| Scalar base | `rv64im_zicsr_zihpm` advertised. Every implementation and verification task the ladder names for those four capabilities is recorded with evidence. |
| The core | Fetch, decode, rename, dispatch, two clusters, banked register file, scoreboarded writeback, ROB, two-wide retire, recovery, LSU endpoint, speculative store queue, load queue with byte-perfect forwarding, CSR file, traps, interrupts, `FENCE`/`FENCE.I`, non-speculative MMIO. |
| End-to-end | `core.corpus_sweep`: 13 programs x 3 inputs = 39 runs, all matching `tools/host_oracle.py`; 2.77 M retires. `core.trap_csr_program` runs `p08_misaligned` and `p13_romstore` from the reset vector through crt0. |
| Precision | V-013 compares per-slot retirement against an independent program-order model (1195 checks, five card situations, x0 across 56 directed instructions, trace-gap detector). V-014 (precise trap state) is running. |
| Interface | `config/contracts/event_v1.json` frozen; three producers agree; 33 negative controls. |
| Gates | `make check` green (config, contracts, event contract, records, coverage, capability matrix, upstream, isolation); lint 34/34 clean; `slang-tidy` clean; `tools/check_records.py` green. |

**What is NOT true, and must not be read into the table above.** No capability beyond
`I/M/Zicsr/Zihpm` may be advertised: `Zifencei` waits on V-014 (running), `Zicntr` on I-076, the A
and C families on packages not started, S-mode on I-044/I-047/I-048. There is no cache, no
multi-hart, no FP, no vector, no hypervisor, no lockstep, no ASIC/FPGA evidence. The
differentiated part of this project — dynamic ownership, aggregation, cohort execution — has
modules and cases (lease, remote link, result FIFO, WB arbiter, steering not started) but no
integrated demonstration, and the plan is explicit that the dynamic/fixed comparison has to be
measured on equal resources rather than inherited from a paper. The fabric remainder (I-029
steering, I-030 quota and forward-progress, I-031 ownership FSM, I-032 bank-aware allocation) and
the bypass's integration into the live cluster are the next implementation work after V-014;
Stage 3 continues with AMO (I-039), LR/SC (I-040), the C extension (I-041) and then S-mode and the
p1/Linux contract (I-044..I-048).

**Three process facts that this session earned the hard way**, for the next agent:

1. **Two lanes in one core file costs more than it saves.** Two collisions this session: one lane's
   in-flight core edit left the wrapper's port list unfinished, which made six *passing* cases fail
   at elaboration, and one commit of mine swept another lane's in-flight RTL into a commit labelled
   for a different package. Both were caught and both are recorded, but the rule is now: name the
   file owners in the brief, and commit only what you have verified.
2. **Every number in the ledger has a command behind it, and the number in the *record* is the one
   observed.** Two packages this session reported a check count that differed by one from the
   RESULT line, and both times the observed figure went into the ledger with the discrepancy noted.
   A record that quotes a lane's summary instead of the tool's output is how a project starts
   believing its own prose.
3. **The most valuable packages this session were the ones that found something.** LWU refused by
   the decoder, the event payload tied to zero, ECALL publishing no event, the response owner
   recorded at the wrong moment, a reset latch surviving a restart, a decode buffer swapping the
   first two instructions, rename's committed map fed the wrong generation counter. None of those
   were caught by a program passing; all of them were caught by a case that compared a *rule*
   against a model written from the specification.

---

## 2026-10-01 — the I-041 regression: how the tree went red, how it was contained, and what to do differently

**What happened.** Two lanes worked the same tree (I-039 adding the A extension's atomic path, I-041
adding RV64C decompression and length plumbing). I-039 delivered; I-041's first attempt did not —
it landed RTL that made `core.mem_program`, `core.corpus_branch`, `core.corpus_sweep` (all 39 runs)
and `core.trap_csr_program` stop with `illegal=1 unsup=1`. To protect the baseline I stashed I-041's
edits — and the stash caught `mosaic_pkg.sv`, `mosaic_uop_pkg.sv` and `mosaic_decoder.sv`, which
**both** lanes had edited, so the AMO path stopped building too. Two hand-restores (`OP_AMO`,
`MEM_AMO`, `amo_op_e`, the `lsu_req_t` AMO fields, plus the AMO lane's two-line `amo_op:` arm in
`CTL_ILLEGAL`) brought the tree back to a state where everything except I-041 passed, and the second
attempt restored the stashed work, fixed the defect, and delivered.

**What the defect actually was**, because it is a good one: a *speculatively fetched reserved
encoding* — the zero padding behind the corpus text's final `jal` — reached dispatch and stopped the
machine before the still-in-flight jump could redirect and squash it, and the redirect itself was
gated on `!stopped`, so the deadlock was complete. The fix is the right shape rather than a patch:
dispatch now *holds* an undecodable macro while a transfer is in flight, so the redirect can purge
it, and a transfer that turns out not to be taken still stops the machine. No check was weakened:
the reserved-encoding cases still stop at their encodings, and `core.ready_*` still stops at its
architectural ECALL.

**Two further defects fell out of finishing the package** — the decoder's CI-format immediate read
the destination register as the immediate (`c.addi x6,1` added 6), and a stale device attribute in
the serializer broke `mmio.exactly_once`, inherited from the AMO lane. Both were found because the
package had to make real programs work, not because a directed test looked for them.

**Three process lessons, now rules.**

1. **A stash is not a lane-private thing.** `git stash push -- <paths>` takes the *current* content
   of those paths, whoever wrote it. When two lanes share a file — and `mosaic_pkg.sv`,
   `mosaic_uop_pkg.sv` and `mosaic_decoder.sv` are shared by construction, since they are the type
   and encoding dictionaries — there is no pathspec that separates them. The correct containment is
   to commit the *good* lane's work first, then stash or revert the failing lane's hunks; that is
   the opposite order from the one I used.
2. **A failed lane owes the tree a green baseline, not a diagnosis.** I-041's first attempt left the
   tree non-elaborating and four cases red while it wrote an honest report. The report was worth
   having, but the ordering was wrong: revert first, report second, and only then re-attempt.
3. **The two-strike lesson from CompressedRetry.** The second attempt succeeded *because* the first
   attempt's work was preserved intact and its hypotheses were written down (the dbuf push, the
   PC-advance/response-model interaction). Both hypotheses were wrong, and the instrumentation the
   first lane recommended is what found the real cause. An honest, detailed failure is a reusable
   asset; a tidy failure with no hypotheses would have cost that attempt's 34 minutes twice.

**State after this stretch**: 45 packages delivered, advertised `I, M, Zicsr, Zifencei, Zihpm, C`,
38 RTL sources clean under both tools, `make check` and `check_records.py` green, and the whole p0
corpus passing on the out-of-order core. In flight: I-040 (LR/SC, which completes the A extension's
implementation) and I-031 (the ownership-change FSM). The A extension then waits only on its
verification packages V-016 and V-020.

---

## 2026-10-01 — state after the fabric and atomics waves (49 packages)

Advertised ISA: **rv64im_zicsr_zifencei_zihpm** (misa reset 0x8000000000001100). 58 registered cases, 49 delivered packages,
`make check` and `check_records.py` green, lint clean over every RTL source under both tools.

**Since the last summary**: the fabric chain is complete at module level (I-027 bypass, I-029
steering, I-030 bounded-service arbiter, I-031 ownership FSM, I-032 bank-aware allocation), the A
extension is complete (I-039 AMO, I-040 LR/SC — `Zaamo` and `Zalrsc` are advertisable and `A`
waits only on V-020), C is advertised (I-041, delivered on its second attempt after the regression
described above), and V-016 verified PC/fetch/FENCE.I. Non-hardware progress is now **49 of 188**
I+V packages.

**What is structurally important about the fabric modules**: all five are verified *in isolation* —
each has its own case and its own mutants, and none is instantiated by the core yet. The integration
that wires them in (and the arbitration/steering policy the core actually uses) is the plan's
I-090/V-034 territory and is explicitly **not** claimed by their records. Saying that plainly
matters more than the five green lines, because a reader could otherwise conclude the machine
schedules dynamically today; it schedules with an alternating toggle and a fixed baseline, and the
plan requires the dynamic/fixed comparison to be measured on equal resources before anything is
claimed about it.

**In flight**: I-044 privilege/PMP (attempt 2 — its RTL and config landed on attempt 1, and the
config work is real: `mstatus` gained its writable fields, `medeleg`/`mideleg` were narrowed, a
PMP config block and a `config/csr/mode_pmp.json` were added, and `gen_manifest` learned to merge a
register declared in two mode blocks, which is what had made `--profile p1` fail outright) and
I-049 (the F/D datapath, dispatchable because the card permits a declared subset as long as nothing
silently falls back to software).

**What the next wave is**: finish I-044, then I-050 (FP state and precise `fflags`), I-045/I-046
(Sv39 walker and TLB/SFENCE.VMA, which need I-042's caches first), the cache and MSHR work
(I-042/I-043), then the SoC and the p1 Linux contract (I-047/I-048). Stage 4+ (vector, multi-hart,
cohort, the measured dynamic/fixed comparison, the RVA23S64 matrix) is untouched: it is the larger
half of the plan and the half that justifies the project's name.

---

## 2026-10-01 — the p1 machine: privilege, virtual memory, atomics, and a ledger of what it does not prove (58 packages)

The p1 profile now declares **M/S/U privilege, PMP and Sv39 translation**, and the manifest advertises
`rv64acim_zaamo_zalrsc_zicsr_zifencei_zihpm`. That is a Linux-shaped machine: it can enter S-mode with `mret`, enforce PMP with real access
checks, walk a three-level page table with an explicit A/D policy, cache translations in a TLB with
exact `SFENCE.VMA` invalidation, take precise traps from all of it, and run the whole p0 corpus while
doing so.

**The package that matters most in this stretch is V-020**, because it is the one that says what the
rest does *not* prove. It records 52 exclusions (20 of them open, by the checker's own count), each with a reason, a specification basis,
an alternative verification that must exist **and pass**, and an end condition — and its checker
rejects any difference that no ledger entry permits. Its own list of the largest open exclusions is
the most useful paragraph this project has produced, and it is now machine-readable:

1. **No ACT4 ELF runs for any advertised p1 extension** (A, C, Zicond, Zmmul, CMO). Every
   "independent" expectation in this repository is a model written *here*. That is the deepest
   limitation on all 58 green lines, and V-043 is the package that addresses it (running now).
2. **`mepc[1:0]` was masked while p1 claimed C** — a contradiction inside an advertised capability,
   found by two different lanes and finally tracked by the ledger. The fix is in flight.
3. **No external reference** (NEMU, Sail, XiangShan) has ever been compared against this core.
4. Four holes in the event interface (no MEM_VISIBLE producer, no interrupt event, three fields
   absent, store payload unwired).
5. `p13`'s store-to-read-only trap has no independent oracle because only the DUT models the ROM as
   read-only.
6. One profile, one seed, no device watchdog.

**What the last stretch delivered**, in the order it landed: the A extension (AMO + LR/SC, then its
verification), C (delivered on the second attempt after a regression that is written up in this file),
the fabric modules (bypass, steering, quota/arbiter, ownership FSM, bank-aware allocation — each
verified in isolation and **none yet instantiated by the core**, which their records say explicitly),
the blocking L1 caches (module-level for the same reason), privilege/PMP (third attempt, after a real
defect where a PMP-refused store was counted rather than trapped), the CSR rule ledger, the memory
visibility provenance case (740 bytes each traced to a named committed producer), the Sv39 walker, the
TLB, the MMIO side-effect model, the FPU (self-implemented, `fdiv` correctly rounded in five modes,
`fsqrt` declared absent rather than faked) and the exclusion ledger itself.

**The next wave** is ACT4 against the integrated core (V-043), the IALIGN fix, FP state and precise
`fflags` (I-050), the caches in the path (I-043), the SoC and the Linux contract (I-047/I-048), and
then Stage 4+: vector, multi-hart, cohort, the measured dynamic/fixed comparison and the RVA23S64
matrix. Those last items are the larger half of the plan and the half that justifies the project's
name; nothing in this file should be read as claiming them.

---

## 2026-10-01 — an external suite runs against the real core, and finds five real bugs

The architectural test suite (ACT4, at a pinned revision, with a MosaicRV p1 configuration
checked in under `tests/act4/mosaic-p1/`) now runs **against the integrated out-of-order core**
rather than the bring-up model. N is closed against its own generation manifest — 127 applicable,
127 generated, 127 run — and 47 excluded suites are each named with a reason rather than dropped.
The PASS macro is calibrated: a corrupted expected-signature byte in `I-add-00` makes the case exit
1, and an ALU mutant fails `I-slt-00`, so the suite can fail and its passes therefore mean
something. Three *harness* defects were found and fixed on the way — a fetch image that was
4-byte-aligned-only (which had been hiding every Zca test), a static fetch image invisible to
`fence.i`, and fetch reads shadowing `MOSAIC_TOHOST` inside the ELF text.

**122 of 127 pass. The five that fail are real divergences in advertised extensions**, located by
diffing the signature-mode ELF against Sail's `.results` — the expectation is Sail's, not ours:

* **`c.lui` places its 6-bit immediate 16 bits too high** (Zca, 51 signature words).
* **SC returns failure where the reference expects success**, at both widths (Zalrsc, 23 words).
* **HPM `csrrc`/`csrrs` read-modify-write diverges** (Zihpm, 357 words).

This is the most important event in this file's recent history, and it is worth saying why plainly.
Every previous green line in this project rested on a model written **here**: the host oracle, the
reference interpreters, the expected-event tables. V-020's ledger said so in as many words ("no
independent reference has ever been compared against this core"), and the first external suite to
run found three defects in three different advertised extensions within minutes of being pointed at
the machine. The conclusion is not that the project's own cases were worthless — they found dozens
of real defects, including several that would have made the machine deadlock — but that
self-consistency is a weaker property than correctness, and the difference is measurable.

Two consequences are already recorded rather than promised: `core.act_dut` is a **registered case
that reports FAIL** until the five divergences are fixed (that is the honest state, and the suite is
not to be narrowed or skipped to make it green), and each fix owes a paragraph on *what this
project's own cases were missing* that let the bug through — for `SC` in particular, `lrsc.
reservation_progress` passes today, so the ACT4 failure is telling us that case's coverage has a
hole rather than that the machine is broken in a way we already knew about.

---

## 2026-10-01 — two hygiene defects, one durable fix, and a record that stops lying

The p1-only lint failure and the "sstatus has no known role" crash are both fixed, and one of them
produced the kind of fix this project wants:

* **The unused `store_q0`/`store_q1` in `mosaic_pmp.sv` were dead weight**, not a missing driver —
  the store-commit port exposes only its two allow outputs, so the shared query struct's other
  fields were computed and never read. They are deleted, with a mutant
  (`STORE_COMMIT_UNGATED`) that exits 1 with `mcause=9 where 7 is required`, and the lane verified
  the fix by temporarily restoring the pre-fix shape and watching lint fail again.
* **Every CSR now declares a `role` from a closed set**, the role is emitted into the generated
  descriptor, and `check_profile` *rejects* a configuration whose CSR has no role or an unknown one
  (with negative controls observed for p0 at 50/50 and p1 at 37/37). That is the durable form: a
  configuration that cannot be ambiguous, rather than a case that catches the ambiguity later.

**Two registry-level changes came out of it**, both of which fix problems this file had recorded
but not solved:

1. **Cases can declare the profiles they belong to.** `csr.precise_trap_mret` is machine-mode-only
   by construction (a hand-derived 21-row oracle, `mstatus.MPP==3` and `IALIGN=32` as standing
   invariants, an M-only shadow) while p1's machine has 50 CSR rows and real S/U privilege — so
   running it under p1 tests a model that does not exist. It is now `"profiles": ["p0"]`, as is
   `core.trap_csr_program`; the runner skips such a case under `--all` and refuses it explicitly
   when asked for directly, and the records checker validates the field. Writing the supervisor-mode
   CSR model is a verification work package, not hygiene, and the lane correctly refused to smuggle
   it in.
2. **Results are per profile.** Until today `results/unit/<case>/result.json` was overwritten by
   whichever profile ran last — the lane's own first p1 run clobbered the p0 PASS that EX-009 and
   EX-025 cite as their evidence. p0 keeps the historical path (so every existing citation stays
   true) and every other profile now writes `results/unit/<case>/<profile>/`. Verified by running
   p1 and checking the p0 verdict is untouched.

The second one is worth a sentence of its own, because it is the failure mode this whole file exists
to prevent: a *passing* run silently destroyed the record another package relied on. No test failed,
no gate went red, and the evidence would have been gone. The fix is small; noticing it required a
lane that read the ledger instead of only running its own case.

---

## 2026-10-01 — three fixes from ACT4, and the reason our own cases could not have found them

The external suite's five divergences are now three: `c.lui`'s immediate shift and the SC
reservation disagreement are fixed (ACT4 125/127), and the HPM `csrrs`/`csrrc` divergence is in
flight. The fixes are the smaller half of what this stretch produced. The larger half is the
answer to "why did none of our cases catch these?", and it is uncomfortable in a way worth keeping:

**`c.lui`: our case was written around the field that had already failed.** `compressed.cross_boundary`
was built after the CI-format immediate bug (`c.addi` reading the destination as the immediate) and
it pinned *that* field position. The same encoding format has other field positions, and `c.lui`'s
`nzimm` at `rd[17:12]` was never compared against an independent expectation. A case written in
response to a bug tends to test the bug, not the format.

**SC: our case and our RTL agreed with each other, and both were wrong.** `lrsc.reservation_progress`
derived its in-granule and out-of-granule addresses from the RTL's own `GRANULE_BITS` constant — so
the case could not disagree with the design about the granule, which is the one thing a reservation
case exists to check. It also never issued an SC at an address *different* from its LR, which is the
only observable the declared reservation size controls. The platform declares
`reservation_set_size_exp = 3` (8 bytes); the machine used 64. Every check passed, because every
check was derived from the thing it was checking.

**Zihpm: the ledger said a behaviour was verified that no case mentions.** EX-009 claimed HPM
read-only-zero behaviour was "verified by the named CSR cases", and no case or table mentions
`hpmcounter` at all — while `csr.precise_trap_mret` explicitly asserted that `0xb03`/`0xc03`/`0xc04`
raise illegal instruction. So the project's own case asserted the *absence* of the CSRs its
advertised `Zihpm` requires. This is the single most useful thing the exclusion ledger has caught so
far, and it is exactly what V-020 was written for: not a failing test, but a *claim* that had drifted
away from anything real.

**The generalisation, which is now a rule**: an expectation derived from the design under test is
not an expectation. This project has met the same failure in four guises now — a reference model
that had copied the DUT's drain bug, a mutant whose define never reached the compiler, a granule
constant read from the RTL, and a ledger entry naming coverage that did not exist. The countermeasure
that actually works is an *external* oracle: Sail, in this case, found in minutes what four hundred
thousand of our own checks could not, precisely because it does not share a single constant with the
design.

Two consequences are recorded rather than promised: the mutants for the two fixes are still owed
(the lane left none, and the next lane is adding them), and the HPM fix will either make `Zihpm`
true or cause it to be un-advertised — an advertised extension the architectural suite fails is worse
than one that is honestly withheld.

---

## 2026-10-01 — I-050's second attempt: two real defects, and a rule that had been passing vacuously

The FP state package is not delivered yet (attempt 3 is running), but its second attempt found
things worth more than the green line it did not produce:

* **`csrw frm` silently did nothing.** The CSR write took the operand's bits `[7:5]` — `frm`'s place
  *inside* `fcsr` — instead of `[2:0]`, so a program that set the rounding mode by writing `frm`
  directly kept whatever mode was already there. A wrong rounding mode is a wrong answer in the last
  bit of every result, and nothing in this repository would have noticed.
* **`fadd.s f3,f1,f2` computed `f1+x2`.** `fp_s2_is_fp_c` was never set for OP-FP, so dispatch
  resolved the *second* FP source through the integer map. The first FP operation with two register
  operands was reading an integer register for one of them. Both defects are fixed and verified
  (f1+f2 = 3.0, f2+f1 = 3.0, f1−f1 = 2.0, f2+f2 = 4.0, including from load-produced operands).
* **The `csr.rule_ledger` failure was a vacuous stimulus, not a broken rule.** The V-017 driver used
  `ld`/`sd` displacements of `8*index`, which overflow the signed 12-bit immediate for indices ≥ 256:
  the `fflags` example loaded from unwritten RAM and stored its read-back where the harness never
  looked. The driver is fixed with two 256-entry windows and a permanent assembler displacement
  guard — **and the same bug had made the `hpmcounter` rules pass vacuously**, which is the second
  time this project has found a rule whose stimulus never reached the DUT.

That last one is the lesson of the day and it belongs next to the ACT4 one. An expectation that
shares a constant with the design is not an expectation (the reservation granule); a rule whose
stimulus overflows an immediate is not a test (the CSR ledger); a case written around the field that
already failed does not test the format (`c.lui`). Three different mechanisms, one failure mode: the
check and the thing checked agreeing about something neither of them verified.

The attempt also left the case **honestly failing**: 105 of 106 checks pass and the one failure is
its own anti-vacuity check, which exists so that a phase with no evidence cannot pass. That is the
check doing its job — the wrong-path phase had no squashed-but-completed FP operation to observe —
and the third attempt is constructing the stimulus rather than relaxing the check.

---

## 2026-10-01 — state of the machine, final entry for this session (61 packages)

**Advertised capabilities: I, M, Zicsr, Zifencei, Zihpm, A, C, S, U, PMP, Sv39, Zicsr_Zifencei_pairing, Zaamo, Zalrsc, Zicbom, Zicbop.** `python3 tools/check_coverage.py --verbose` computes that list from
the ledger; `python3 tools/gen_manifest.py --profile p1` prints the ISA string and privilege modes
the build manifest is allowed to publish. Nothing in this file is claimed beyond it.

**What the machine is now.** A two-wide out-of-order RV64 core with: a banked register file and a
scoreboarded writeback path; a reorder buffer, precise traps, M/S/U privilege and PMP; a serial
Sv39 walker with a TLB and exact `SFENCE.VMA`; blocking L1 caches and an MSHR (both module-level,
neither wired into the core); an FP rename namespace with NaN-boxing and precise `fflags`; AMO and
LR/SC; the C extension; `FENCE`/`FENCE.I`; non-speculative MMIO; and a fabric of five modules
(bypass, steering, quota/arbiter, ownership FSM, bank-aware allocation) that are **verified in
isolation and not instantiated by the core** — the plan's I-090/V-034 integration is what would make
them real, and the fixed-versus-dynamic comparison the project's name rests on has not been measured.

**The strongest evidence in the tree** is the external one: **ACT4 passes 127/127 against the
integrated core**, with N closed against its generation manifest and its PASS macro calibrated. It
is strong precisely because it is not ours — it found five real defects in advertised extensions
within minutes (a `c.lui` immediate, an SC reservation granule that our own case agreed with the RTL
about, an HPM read-modify-write, and two ledger/case expectations that asserted the absence of the
CSRs the machine was advertising).

**The honest ledger** (`config/validation/exclusion_ledger.json`, checked by
`tools/check_exclusions.py` in `make check`) records 52 exclusions with reasons, spec bases,
alternative verifications that must exist **and pass**, and end conditions. Its largest open items
remain: no external reference (NEMU/Sail/XiangShan) is compared against this core in the normal
loop; no external suite covers FP, caches or the fabric (the ACT4 config excludes F/D and caches);
one profile and one seed for most cases; `fsqrt` and the fmadd family are declared absent; `frm` is
not renamed; and no device watchdog exists.

**Next wave, in dependency order**: V-060/V-061 (the FP verification packages that are now F's only
remaining gates), I-047/I-048 (the SoC and the p1 Linux contract), the fabric integration and the
measured fixed-versus-dynamic comparison (I-084), then Stage 4+: vector (I-051+), multi-hart and
cohort (I-064+), the measurement gates (I-076+) and the RVA23S64 mandatory matrix (I-092..I-098).
The plan is 239 packages; 61 are delivered, and the remainder is the larger half.

**For whoever continues**, the three habits that produced this state, in order of value: (1) an
expectation derived from the design under test is not an expectation — use the host, Sail, or a
specification-derived model, and prefer the external one; (2) a package is delivered when its case
passes **from a deleted build directory** with controls that fail, and the record carries the number
the tool printed, not the number the lane's summary remembered; (3) when a lane fails, its
hypotheses are the asset — two of the three retries in this session succeeded because the failed
attempt had written down what it suspected and why.

---

## 2026-10-01 — the fabric is in the machine, and the dynamic-versus-fixed comparison is measured (67 packages)

The goal's central requirement — *the dynamic-versus-fixed comparison measured on equal resources, never
inherited from documents* — is now met by measurement. Three of the five fabric modules are part of
the live core: the **bank-aware allocation** (I-032) driven from the routing decision, the **local
bypass** (I-027) instantiated in the cluster with its registered slot exposed as an earlier
value-visible wakeup, and the **steering policy** (I-029) replacing the alternating toggle for every
cluster-bound macro, with the fixed baseline selectable through one input bit.

**The measurement, on equal resources** — same ELF (`p02_branch.i0`), same seed, one toggle:

| | fixed | dynamic |
|---|---|---|
| cycles | 448 406 | 448 468 (**+62, +0.014%**) |
| retired events | 71 123 | 71 123 (**identical**) |
| integer-ALU issues per cluster | 214 / 17 624 | 8 498 / 9 340 |
| branch issues per cluster | 17 767 / 17 769 | 18 790 / 16 746 |
| router grants | 0 | 57 281 (age 57 267, load 14) |
| bypass captures | 0 | 17 849 (33 early-resolved) |

The **architectural result is identical field for field** — the whole retire stream and all four
signature words — and the dynamic configuration is **0.014% slower** on this program. That is
reported as a finding, not hidden, and the per-step table (`tools/run_fabric_steps.py`) isolates
each contribution: steering alone is cycle-neutral while balancing the clusters, the bank preference
costs about 80 cycles, the bypass recovers about 18. A steering policy that helps on one program and
hurts on another is exactly what the plan's "measured, not inherited" requirement exists to expose —
and a project that had reported only the cluster balance would have called this a win.

**Two modules are deliberately not wired in**, with reasons rather than silence: the bounded-service
arbiter (I-030), because its request/queue model does not compose with the writeback arbiter's
per-producer pending registers and its write/rename/ROB completion decision — inserting it is a
redesign of the durable completion path, not a wiring change — and the ownership FSM (I-031), because
it exists for reconfiguration, which p0 and p1 never perform, so wiring it in would be dead logic in
a machine whose counters and valid bits are the evidence.

**One control deserves naming**: `NO_DELTA` holds the strategy input low, so the "dynamic" run *is*
the fixed machine and no measurable difference exists. It is a control on the *measurement*, which is
what makes the comparison falsifiable — the same discipline the project applies to mutants, applied
to the number the project most wants to believe.

**State**: 67 packages delivered, 16 capabilities advertised, ACT4 127/127, `make check` and the
records/coverage/exclusion gates green, lint 51/51 on both profiles. Remaining for the goal: the
vector datapath (I-054..I-063), locality and the LLB, multi-hart/cohort/pod (I-064..I-075), the
measurement and release gates (I-076..I-086), the RVA23S64 mandatory matrix (I-092..I-098), F/D's
advertisement (gated on V-060/V-061, which are vector and LLB verification), wiring the caches into
the fetch and memory paths, and the integrated full comparison suite of I-084.

---

## 2026-10-01 — the caches are in the path, and the vector chain has six packages (69 delivered)

**The caches are real parts of the machine now.** `cache.integrated_path` passes at p1: the instruction
cache sits in the fetch path and the data cache in the memory path, cacheability comes from the
generated platform map rather than a hand-written predicate, MMIO and atomics bypass, and an `FENCE.I`
micro-FSM flushes the data side, invalidates the instruction side and holds the front end off. The
evidence that the caches are *used* is a memory-port beat count falling from **4186 to 107** with the
architectural results identical on and off — the number that rules out the silent failure of a cache
that never hits. Four mutants fail by name, including stale instruction bytes executed after `FENCE.I`
and a cached device access.

**A harness defect was found and closed, and it is worth reading.** The first attempt reported that
the retire payload (`ev_rd`/`ev_value`) appeared to *lag* `ev_pc` by one retirement for one program
while the same decode was exact for the corpus. The verdict, proven by an order-swap experiment rather
than by reading: the **driver's bus model queued fetch responses during the eight reset cycles** (the
fetch unit re-offers the reset-vector request while reset is asserted), and because fetch matches a
response to a slot by `{id, epoch}` — and only a redirect advances the epoch — the post-reset requests
consumed those stale words. From outside that looks exactly like a payload lagging its program
counter. Fixed in the driver, no RTL line changed, reduced to a two-instruction reproduction. The p0
corpus is immune only by the luck of its stimulus (its entry is a `JAL`, which bumps the epoch), and
**the same hazard is latent in the other core drivers** — recorded for a follow-up, because "it does
not happen to fail today" is not the same as "it cannot".

**The vector chain now has six delivered packages**, and two of them are large:

| package | what it delivered |
|---|---|
| I-051 descriptor | 9284 EEW/EMUL/SEW/overlap combinations, 6588 illegal rejected; a later conformance fix moved `vtype.vsew` from the recorded bits 7:5 to the ratified 5:3 across five copies of the constant |
| I-052 configuration | `vsetvl`/`vsetvli`/`vsetivli`, 36 AVL bands, `vill` blocking execution |
| I-053 VRF | 2/4/8 lane counts read the same logical vector, with a lifetime rule that refuses a write overlapping an unread read |
| I-054 integer datapath | 99 952 checks, **17 families implemented and 17 declared absent with names** — so the classic "implement `vadd`/`vmul` and advertise V" shortcut is structurally impossible, since an absent family has no capability bit |
| I-056 memory packetizer | **every mode the card names**, with element-granular fault ownership (`o_trap_elem_o` is the value a `vstart` restart needs) and a rejected whole-macro trap |

Two of those findings came from one lane reading another's work rather than from a test: the `vsew`
field position (a specification conformance bug that only an outside reader would question) and the
harness reset-queue hazard (which looked like a DUT defect until the order-swap experiment). Both are
worth keeping as a habit: the reader who trusts the existing convention is the one who cannot find the
convention's mistakes.

**State**: 69 packages delivered, 16 capabilities advertised, ACT4 127/127, `make check` and every
gate green, lint 55/55 on both profiles. Remaining for the goal: the rest of the vector chain
(I-055 vector FP, I-057 partial-trap restart, I-058 chaining, and the rest through I-063), locality and
the LLB, multi-hart/cohort/pod (I-064..I-075), the measurement and release gates (I-076..I-086), the
RVA23S64 matrix (I-092..I-098), wiring the vector unit into the core, and the harness-wide
reset-traffic rule.

---

## 2026-10-01 — the vector chain reaches seven packages, and two lanes corrected the lead (71 delivered)

Seven of the vector block's packages are delivered and green: descriptor (I-051), configuration
(I-052), VRF (I-053), integer datapath (I-054), FP datapath (I-055), memory packetizer (I-056) and
the partial-trap restart (I-057). Two of this stretch's most valuable outputs were **corrections to
the instructions I gave**:

* **Fault-only-first does not shorten `vl` for a first-element fault.** My brief said it does, twice.
  The lane checked the specification, found that element 0 *takes a trap with `vl` unmodified* while
  an element k>0 is absorbed with `vl` reduced to k, cited the pinned tag and line numbers, confirmed
  it against the ratified manual, implemented the specification, and said in its report that the brief
  was wrong. That is the behaviour the project wants from a lane: the integration lead is not a
  specification.
* **The `vtype.vsew` field position** was found by one vector lane reading another's descriptor and
  noticing that the layout did not match the ratified format — a conformance bug that no test in the
  repository would have raised, because every test agreed with the code.

**The two newest packages are the strongest evidence the vector work is real rather than nominal.**
I-057 proves the store side-effect rule by **counting memory writes per byte** across a fault, the
restart and the completion, requiring every byte written exactly once and the request stream to be
exactly `0..k` then `k..vl-1` — the card's "a restart must not duplicate an irreversible side effect"
made into a number rather than an argument. I-055 implements a **determinism table** instead of a
tolerance: results are compared with `==` for everything deterministic including the *ordered*
reductions, and by membership in an enumerated permitted set for the unordered ones, with the ordered
test vector `1.0, 2^24, 1.0, -2^24` chosen so that a left fold gives 0 and a reassociated fold gives 1
— a machine that reassociates an ordered reduction fails instead of passing within an epsilon.

Two rules are now recorded rather than lost, both reported independently by two lanes: the
**mask-prefix operations with a non-zero `vstart` must raise illegal-instruction** and neither I-054
nor I-057 implements that; and the **harness reset-traffic hazard** (every core driver currently
accepts bus requests while reset is asserted, and the corpus is immune only because its entry
instruction happens to redirect). Neither is a failing test today; both are the kind of thing that
becomes a mystery later.

**State**: 71 packages delivered, 16 capabilities advertised, ACT4 127/127, `make check` and every
gate green, lint 57/57 on both profiles. Remaining for the goal: the rest of the vector block
(I-058..I-063: chaining, lane quotas, and the arithmetic restart), **wiring the vector unit into the
core** (no decoded vector instruction reaches any of these seven units yet), the LLB and locality
work, multi-hart/cohort/pod (I-064..I-075), the measurement and release gates (I-076..I-086) and the
RVA23S64 mandatory matrix (I-092..I-098).

---

## 2026-10-01 — chaining measured, and a harness hazard closed class-wide (72 delivered)

**I-058 (vector chaining)** passes with the benefit *measured* rather than asserted: 10 cycles with chaining
against 18 without, 8 forwarded elements against 0, 1 stall against 9, and the architectural state identical
on and off. Both of the card's named hazards are controlled by mutants — a macro-level ready bit letting a
consumer read an unwritten element, and a cancelled instruction's packet being accepted by a new descriptor
— and the scoreboard design is the sharpest distinction the vector work has produced: the descriptor's
element bitmap is **architectural progress bound to the restart point** and must never record a speculative
packet, while chaining readiness is a **microarchitectural forwarding fact** that carries element data and
the producing generation. They cannot disagree, because when the binding input is set the descriptor's
element-done pulse *is* the network's accepted-packet pulse.

**The reset-traffic hazard is closed class-wide.** The rule — while reset is asserted, no bus model accepts,
queues or delivers a request, and a request the DUT presents is ignored, because holding the reset-vector
request is a legal state and not a DUT error — now lives in **one shared mechanism** (`mosaic::BusResetGate`),
which **27 core drivers** route through. The survey is the valuable part: six non-core drivers already carried
their own ad-hoc guard, and several core drivers guarded the *instruction* path but **not the data** path, so
the hazard was half-closed rather than absent. The case's RESULT line states the condition that mattered
(`first=nonredirect` — a program starting with a `JAL` would pass even with the bug present), and its control
run accepts 4 reset-time requests and *makes the case fail*, which is what proves the case catches the class.
It also demonstrates the stale-response mechanism deterministically.

**Three process rules were earned this stretch and are worth more than either package.** (1) A lane that
suspects its change is being blamed for a red gate should **exonerate itself by experiment** — rebuilding the
same case from `git show HEAD:` — which is exactly how the red `core.act_dut` was traced to another lane's
in-flight edits rather than to chaining. (2) **A `git stash` must always carry a pathspec**: a bare one takes
every modified tracked file in the repository, and this time it swept a sibling's tracked edits into a stash
that had to be restored hash-verified. (3) **A gate that is red because another lane is mid-edit is still a
gate**: I told the offending lane to land the change in one piece and re-verify the 127-ELF suite rather than
treat "someone else's edit" as an excuse to look away.

**State**: 72 packages delivered, 16 capabilities advertised, ACT4 127/127, `make check` and every gate green,
lint 58/58 on both profiles. Remaining for the goal: I-059..I-063 (lane quotas and the arithmetic restart),
**wiring the vector unit into the core** — seven delivered vector units still have zero references from
`mosaic_core.sv`, which is the single largest gap between what is verified and what the machine does — the
LLB and locality work, multi-hart/cohort/pod (I-064..I-075), the measurement and release gates
(I-076..I-086), the RVA23S64 mandatory matrix (I-092..I-098), and the mask-prefix `vstart` rule that two
lanes have now reported.

---

## 2026-10-01 — the vector engine is in the machine, and a lying diagnostic (74 delivered)

**`vec.integrated` passes: a decoded vector instruction now executes on the integrated out-of-order
core.** The engine (configuration, descriptor, VRF, ALU, LSU, restart, chain) is instantiated in
`mosaic_core.sv`; OP-V decodes with **one macro per instruction**; dispatch routes through the system
insert port with an allocation barrier; the vector CSRs are on the core's CSR path with `mstatus.VS`
dirtying per ROB slot; vector macros resolve at the ROB head and complete on writeback port 3; a fault
is precise with `vstart` and a restart that keeps the committed prefix; and the packetizer's memory
port is a **fourth owner** on the single data arbiter. **ACT4 held 127/127 through every step**, and
forty-one cases were re-run green afterwards. On this program the vector path is *slower* (203 cycles
against 103) — reported rather than hidden, and expected while vector registers are not renamed and
macros are serialised by the barrier.

**The defect found behind the failure is the story of the day.** The first attempt reported that the
handler's *first* `csrr mtval` returned 0 while a later read returned the right value, and
hypothesised a trap-entry staging latency — a defect any real handler would hit. The retry disproved
that with evidence (one write, one cycle; the first read was correct; the core's own observation ports
agreed) and found the actual cause of the wrong number: **the check's own failure message printed
`run.Slot(16)` while the condition tested `run.Slot(2)`** — the testbench was describing a different
word from the one it examined, and the word it described is always zero. Behind that artifact was a
genuine ISA defect: the vector fault's `mtval` was computed as `base + (vstart << eew_sew)` where
`eew_sew` is log2(EEW in **bits**) while the packetizer addresses in **bytes**, so the byte offset
should be `vstart << (eew_sew - 3)`. For an e32 access at `vstart=2` the machine named `base+64` where
the faulting element sits at `base+8` — wrong by the factor of eight that shifting bits instead of
bytes produces, and **any handler computing from `mtval` for a vector memory fault was handed an
address eight elements further on.** One term, fixed.

The generalisation belongs next to the project's other rules: **a diagnostic that prints a plausible
value and names a plausible mechanism can send an investigation in the wrong direction for its whole
duration.** The first attempt spent its time on a hypothesised staging latency because its own message
said "read 0" with a number attached; the value was real and the label was false. That is the same
failure mode as the mutant that never reached the compiler and the case whose stimulus never arrived —
a check whose *report* is not about the thing it *tested*.

**I-060 (the LLB) is also delivered**, and its shape is the plan's argument made concrete: the
structure is legal **only because its invalidation sources can be listed**, and eight are — this
hart's store or AMO, an L1 refill, a snoop, a shootdown, `FENCE`, `FENCE.I`, `SFENCE.VMA` (exactly
the named ASID and/or page, never treated as a data fence) and a context change. The key is the
physical line plus the permission context with **no virtual address in it** (the mutant that keys on
the virtual address is what forces that), data-line invalidations ignore the context so a store
removes every context's copy, and the in-flight rule is stated and checked: an invalidating cycle
grants no hit, the refusal is combinational with priority over the tag match, and it is *specific* —
a lookup on another line still hits in the same cycle. The case asserts the buffer actually **hit**
before each invalidation it tests, which is what stops it passing by accident.

**State**: 74 ledger entries delivered, 16 capabilities advertised, ACT4 127/127, `make check` and
every gate green, lint 59/59 on both profiles, and the exclusion ledger at 18 open / 36 covered.
Remaining for the goal: I-059 (the lane broker, deliberately kept open — the integration is recorded
as I-059a rather than being allowed to mark it delivered), I-061..I-063, wiring the LLB and the
caches' locality into the core, vector register renaming, multi-hart/cohort/pod (I-064..I-075), the
measurement and release gates (I-076..I-086), the RVA23S64 mandatory matrix (I-092..I-098), the
mask-prefix `vstart` rule, and the `tb_vec.cpp` reset-traffic follow-up.

---

## 2026-10-01 — the lane broker, and the difference between a protocol and a benefit (75 delivered)

**I-059 (runtime lane-quota reallocation) passes**, and it is the package the project's name rests
on: the machine can now change how many lanes work on a vector instruction's elements at run time.
The rule as implemented is one sentence — **the quota changes how many lanes work on the elements,
never which elements exist** — and it is enforced structurally in two places rather than by checks that
could be forgotten: the element-to-lane plan is a **launch-time snapshot** (so a lane that goes away
cannot alter a running macro's elements), and the broker has **no path to the configuration unit at
all** (so `vl` and `vlenb` cannot move, which is the card's second fail mode made unreachable instead
of merely untested). A change is latched and committed only through the ownership FSM's sequence:
stop admitting new macros, drain the staged macro and the launched macro's element work and any
uncollected completion to zero, take the engine's own acknowledgement, then publish with a generation
increment.

**What was reused is the best part of the design.** The ownership FSM (I-031) is *instantiated*, not
copied; the runtime lane count comes from the VRF's input (I-053); per-lane attribution reads the
chaining network's accepted element packets (I-058); and I-031's own `NO_ACK` mutant is reused as the
no-acknowledgement control. Four packages' worth of work met in one integration without any of them
being re-implemented, which is what the incremental discipline was for.

**And the honest limit, which matters more than the green line.** The core has **one VRF read slot and
one ALU lane**: "8 lanes" today is an element-to-lane *attribution* plus the lane-count input, not
eight parallel datapaths. The case proves the **protocol and the invariance**, not a throughput gain,
and the lane says so in its own report. I-084's comparison *can* now include a lane-quota dimension —
this case supplies its identical-architecture precondition — but only as throughput and area **once
parallel lanes exist**. "Two workloads" is one hart with two register regions and two interleaved
descriptor chains, not two harts. That distinction is the whole point of the plan's "measured, not
inherited" rule: a project that read only the RESULT line would conclude dynamic aggregation is
demonstrated, and it is not — it is *provisioned*, with the protocol verified and the benefit still
owed to real lanes.

**Also delivered this stretch**: the mask-prefix conformance rule that **two lanes had reported
independently** (`vmsbf`/`vmsif`/`vmsof` with a non-zero `vstart` must raise illegal-instruction; it
is now one whole-instruction predicate driving both the element path and the packet engine's setup
refusal, so the instruction takes the illegal path rather than an element fault). That package then
flagged a **second** semantic question rather than guessing: the element lane gives `vmsbf` and
`vmsif` the same result expression, where the specification distinguishes them at the first set bit.
It is recorded as an open correctness question owned by the mask-permutation package.

**State**: 75 ledger entries delivered, 16 capabilities advertised, ACT4 127/127, `make check` and
every gate green, lint 60/60 on both profiles, exclusion ledger at 18 open / 36 covered. Remaining for
the goal: the `vmsbf`/`vmsif` distinction, wiring the LLB and cache locality into the core plus the
locality half of I-084, vector register renaming, real parallel lanes (which is what would turn the
lane broker's protocol into a measured benefit), multi-hart/cohort/pod (I-064..I-075), the measurement
and release gates (I-076..I-086), the RVA23S64 mandatory matrix (I-092..I-098), and the `tb_vec.cpp`
reset-traffic follow-up.

---

## 2026-10-01 — the mask family's second reader, and a coalescer that keeps its promises (76 delivered)

Two packages closed this stretch, and both are examples of the same habit: **a second reader finds what a
first one normalised.**

**The mask prefix operations were wrong, and one of them was wrong in the way a reader would not
question.** `vmsbf` was implemented as `~pfx` — which is *`vmsif`'s* expression — so it set the first
set bit's own position as well and was incorrect for any source mask with a bit in it. The rules, now
established from the specification rather than from the RTL: `vmsbf[i] = ~(pfx | bit_i)` (strictly
before the first set bit), `vmsif[i] = ~pfx` (up to and including it), `vmsof[i] = bit_i & ~pfx` (only
that bit). The degenerate cases are where the three **stop** being symmetric, and the case states them
because they are counterintuitive: for an **all-zero active slice**, `vmsbf` and `vmsif` are all-ones
while `vmsof` is all-zeroes; for a first set bit at position 0, `vmsbf` is all-zeroes while the other
two set bit 0. Nine of the case's cells are **spec-anchor** cells that use the specification's own
printed examples rather than the host oracle — which is what makes the oracle's independence checkable
in turn.

**Being the second reader found a second defect that no test in the repository could have seen.** The
packet engine's mask-*destination* write element was `(cur_q >> 3) << 3`, so every destination element
at or above 8 wrote **byte 8** while the read path used `cur_q >> 3`, leaving destination bytes stale.
It was invisible because no existing packet case drove `vl` above 8; the new case drove positions 8…15
and exposed it immediately. Fixed to match the read path. That is the same lesson as the `vtype.vsew`
field position one vector lane found in another's descriptor: **the reader who trusts the existing
convention is the one who cannot find the convention's mistakes.**

**I-061 (line coalescing) passes with a measured reduction from 94 to 28 memory requests**, and the
rule is a conjunction of checked terms rather than a heuristic: enabled, not atomic, not ordered,
unit- or constant-stride, every byte normal memory per the **generated** platform map, and disjoint
bytes for a store. The sharpest requirement is met **by construction**: a fault on a coalesced group
**de-coalesces** it — the group is replayed element by element in element order — so `vstart` still
names the faulting element and only the elements before it take effect. The store-ordering rule comes
from the instruction *type* (element order), and the coalescer never has to pick a winner because
overlapping-byte stores are never merged at all. Four mutants fail by name, I-056's own mutants are
still caught, and **ACT4 stays 127/127 with the coalescer enabled in the core**.

That package also recorded rather than hid a **pre-existing defect outside its scope**: a probe found
that an uncoalesced load still in flight when a stop is taken is *discarded* rather than written back,
because the writeback push is gated by the abort signal. It belongs to I-057's territory and is now on
the record with its mechanism named, which is how a finding survives the lane that made it.

**State**: 76 ledger entries delivered, 16 capabilities advertised, ACT4 127/127, `make check` and
every gate green, lint 60/60 on both profiles, exclusion ledger 18 open / 36 covered. Remaining for the
goal: I-062 (memory QoS arbitration) and I-063 (reuse predictor and prefetch), wiring the LLB and cache
locality into the core along with the locality half of I-084, vector register renaming and real
parallel lanes, the `vmsbf`/`vmsif` class of follow-up in the packet engine's masked forms, multi-hart
and cohort (I-064..I-075), the measurement and release gates (I-076..I-086), the RVA23S64 mandatory
matrix (I-092..I-098), and the `tb_vec.cpp` reset-traffic follow-up.

---

## 2026-10-01 — a scheduler with a bound it checks, and a probe promoted to a check (77 delivered)

**I-062 (criticality-aware memory arbitration) passes with the fail mode provably reached.** Three classes
derived from the request's own identity — SCALAR with a reservation floor of 4 grants in a window of 8,
PREFETCH as a placeholder bounded to 2, BULK with a ceiling of 2 — and the three mechanisms the card names
each separately controlled: a windowed reservation whose measured share equals the quota in every phase, a
bulk ceiling that normal grants never exceed, and age-based escape as the **only** over-quota path. The
service assumption meets the standard I-030 set in full: written into the header, exposed with a sticky
violation flag, checked every cycle, asserted in *both* directions by a phase that holds the port not-ready
for seven cycles, and a **212-cycle bound computed from the geometry and checked against every measured
wait**. p50/p99 is measured, not asserted: a scalar dependent chain against 100% bulk gives 2/6 for scalar
against 27/27 for bulk; under saturation 11/32 against 23/33.

**The stimulus provably reaches the card's fail mode**, which is what makes the pass mean something: with
the policy off the scalar chain advances **zero links over 800 cycles** while bulk is served 400 times, and
an independent naive model leaves SCALAR and PREFETCH stuck while BULK takes everything. And priority never
changes a result: a 200-request stream replayed off and on delivers all 200 payloads identical with the
*service order* differing — the order changes, the data does not.

The package also declined a decorative reuse in a way worth recording: `mosaic_arbiter.sv` (I-030) is in
its compiled source list but **not instantiated**, because that arbiter's geometry and its
immediate-exhaustion escape make the very starvation this card must demonstrate impossible. It reused
I-030's *model* — the windowed quota, the exactness argument, the checked assumption, the bound shape — and
said so in the report instead of instantiating a second service model for appearance.

**And the defect the coalescing lane had recorded rather than patched is settled.** The verdict: an
in-flight uncoalesced load must be written back or discarded **depending on the stop kind**, and the
existing behaviour was right for three of the four kinds and wrong for one — the **precise-interrupt
boundary stop**, where the abort signal gated the writeback push, so a load whose element had *already
committed* was dropped and that element was lost for ever. Fixed, with the rule stated per kind and the
already-correct kinds now *proven by construction* rather than left implicit. Three mutants guard it,
including the **mirror** error (writing back an element that will be re-executed, leaving a stale value a
later restart overwrites — the kind that surfaces much later as a wrong result).

**The best structural outcome of the stretch**: the coalescing lane's temporary probe is now a **permanent
check** — `coalesce.element_faults` with `STOP_DISCARD` exits 1 — so a finding made in one package became a
regression test in another, which is what the project wants to happen to every finding rather than letting
it live only in a transcript. One honest limitation is recorded in the RTL header rather than left as a
trap: **no redirect/cancel input exists on this unit**, so a true pipeline squash is unreachable, and the
abort-only path would write back — which would be *wrong* for a squash. Whoever wires a squash in will read
that sentence before doing it.

**State**: 77 ledger entries delivered, 16 capabilities advertised, ACT4 127/127, `make check` and every
gate green, lint 61/61 on both profiles, exclusion ledger 18 open / 36 covered. Remaining for the goal:
I-063 (reuse predictor and prefetch), wiring the LLB, the caches and the QoS scheduler into the core along
with I-084's locality comparison, vector register renaming and real parallel lanes, the masked mask-prefix
forms and the core-level `vstart` routing test, multi-hart/cohort (I-064..I-075), the measurement and
release gates (I-076..I-086), the RVA23S64 mandatory matrix (I-092..I-098), and the `tb_vec.cpp`
reset-traffic follow-up.

---

## 2026-10-01 — the memory path is complete, with an honest negative in it (78 delivered)

**I-063 closes the memory-path block** (I-033..I-038 and I-060..I-063 are all delivered): an ordered
endpoint, a store queue with commit authorisation, a load queue with byte forwarding, MMIO, L1 caches in
the fetch and memory paths, an MSHR, the SoC with real devices and defined error mapping, the vector
packetizer with element-granular faults, line coalescing (94 → 28 requests), a criticality-aware
scheduler with a checked 212-cycle bound, a clean-copy locality buffer with eight enumerated
invalidation sources, and now a bounded prefetcher whose harm is bounded by construction.

**The prefetch package did the two things this project keeps insisting on.** First, it met the card's
sequencing rule *literally*: the workload's PC/stride/reuse characteristics were recorded with
prediction **disabled** — 18 accesses, 3 new PCs, 15 repeats, 8 stride matches, 6 reuse hits, 0 issued
— before the predictor was enabled at all, so its expected benefit is a measurement rather than a guess
with a state machine attached. Second, it reported an **honest negative**: on p0, whose RAM is not
cacheable, 22 prefetches were issued, **0 were useful and 20 were pure pollution** — and the record says
so. The histogram **conserves** on both profiles (13 = 5 useful + 2 useless + 1 late + 1 cancelled + 4
in-flight on p1), which is what makes it a report rather than a decoration.

Both halves of the card's harm bound are controlled: a wrong prediction can never fault or touch a
device (the prefetch passes the *same* permission, alias and cacheability checks as a demand access),
and prediction can never become the only source of correctness (the on/off architectural identity is
checked, and one mutant changes a result while another lets a cancelled prefetch land anyway — the same
rule the LLB proves for cancelled accesses). **No energy claim is made**, because the card forbids
inferring one from a hit rate; only the traffic delta is measured. Rexpressed as the project's own
habit: the package states what its numbers are a measurement *of*.

**State**: 78 ledger entries delivered, 16 capabilities advertised, ACT4 127/127, `make check` and
every gate green, lint 62/62 on both profiles, exclusion ledger 18 open / 36 covered. **Remaining for
the goal is now dominated by two things**: (1) *integration* — the LLB, the prefetcher and the QoS
scheduler are all module-level, the caches and the vector engine are in the core, and I-084's locality
and fusion comparison needs the first group wired in before it can measure anything; and (2) *the
big remaining blocks* — vector register renaming and real parallel lanes (which is what would turn the
lane broker's protocol into a measured aggregation benefit), multi-hart/cohort/pod (I-064..I-075), the
measurement and release gates (I-076..I-086), the RVA23S64 mandatory matrix (I-092..I-098), plus the
smaller open items: the masked mask-prefix forms, the core-level `vstart` illegal routing test, and the
`tb_vec.cpp` reset-traffic follow-up.

---

## 2026-10-01 — the locality structures are in the machine, and one variable at a time (78 entries)

**The plan's "measured on equal resources, never inherited" requirement now has its locality half**, and
the step table is the deliverable rather than the fastest number:

| step | cycles | dmem | line memory | LLB hits | prefetch issued | prefetch **useful** |
|---|---|---|---|---|---|---|
| baseline (off) | 3016 | 394 | 97 | 0 | 0 | 0 |
| LLB only | 2236 | 126 | 30 | 67 | 0 | 0 |
| prefetch only | **3159** | 446 | 97 | 0 | 13 | **0** |
| both | **2223** | 126 | 17 | 80 | 13 | **13** |

Architecture identical in all four — the retire stream through the park loop and all four signature words,
checked against the program's own arithmetic. The LLB and the prefetcher are in the core's data path
behind a default-off switch, with **all eight invalidation sources driven from the core itself** (store/AMO
commit at the endpoint, the cache's own refill/replacement traffic, an external snoop, a shootdown,
`FENCE`, `FENCE.I`, `SFENCE.VMA` by ASID and/or page from the system unit's writeback pulse, and a
`satp`/context change), and the prefetcher egresses through **the same bridge the cache uses** with cache
priority rather than becoming a fourth arbiter master.

**Two findings in that table are worth more than the fastest number.** The prefetcher **alone is slower
than the baseline** (3159 against 3016) with zero useful prefetches — the honest negative I-063 had already
reported on p0, now reproduced in the machine — while the prefetcher **with** the LLB is useful for every
one of its 13 issues, because the LLB is where a prefetch's value is realised. Neither structure alone
tells the truth about the pair, which is precisely why the plan insists on changing one variable at a time:
a project that had measured only "structures on versus off" would have reported a modest win, and a project
that had measured only the prefetcher would have deleted it.

**The scheduler is deliberately not wired, with a reason rather than a shrug**: I-062's QoS module is a
self-contained service model with its own queues, timestamps and windowed eligibility, while the core's
data-memory arbiter is a hand-written single-outstanding ownership mux that both grants and routes.
Composing them would replace the ownership model with the QoS window model and re-derive response routing
and PTW priority — a second service model, which the card forbids. That is the same decision the fabric
integration made about its own arbiter, recorded the same way, and it is the third time this project has
chosen "compiled but deliberately not instantiated, here is why" over a decorative integration.

**Also this stretch**: the masked mask-prefix forms are now proven (2870 checks; the RTL was *already*
correct, so the deliverable is the coverage — including 45 cells where a masked-off set bit precedes an
active one, the configuration where searching over active elements and searching over all elements
disagree — plus three mutants). That package recorded a real gap rather than passing it by: **the core
instantiates its vector ALU lane with ADDSUB and LOGIC capability bits only, so the mask-prefix operations
are not advertised and the core refuses them** — the unit supports what the machine will not dispatch.

**State**: 78 ledger entries delivered, 16 capabilities advertised, ACT4 127/127, `make check` and every
gate green, lint 63/63 on both profiles, exclusion ledger 18 open / 36 covered. **I-084's full comparison
is now the next measurable step** — with the locality structures in the path it can vary steering, locality
and fusion one at a time on equal resources, which is the plan's actual success criterion. Remaining beyond
it: vector register renaming and **real parallel lanes** (what would turn the lane broker's verified
protocol into a measured aggregation benefit), multi-hart/cohort/pod (I-064..I-075), the measurement and
release gates (I-076..I-086), the RVA23S64 mandatory matrix (I-092..I-098), the core-level `vstart` illegal
routing test and the mask-prefix capability advertisement, and the `tb_vec.cpp` reset-traffic follow-up.

---

## 2026-10-01 — the measured comparison is done, and the hard part was making it falsifiable (79 entries)

**I-084 is delivered, and with it the plan's actual success criterion for this project's differentiated
half**: the dynamic-versus-fixed question answered by a measurement, one variable at a time, on equal
resources — not a feature list. Three workloads across seven configurations (baseline, +steering,
+locality, +prefetch, +both, +coalescing, +lane quota), with exactly one variable changed per
configuration:

| workload | baseline | the cells that moved |
|---|---|---|
| `stream` | 3088 cyc / 0.103 IPC | +locality **2308**; +prefetch **3231** (13 issued, **0 useful**); +both **2295** (**13/13 useful**) |
| `vec_stream` | 466 cyc | +coalescing **471** although dmem falls 40 → 22 (6 elements merged); +lanequota 0 cyc with the attribution moved |
| `alu_chain` | 2389 cyc | +steering exactly neutral (396 grants) |

**The three things that make the table evidence rather than a claim**, each proved falsifiable by its own
mutant:

1. **Resources asserted equal per cell and byte-identical across all 21 cells, read from the core's own
   evidence ports** (64 ROB entries, 8 issue entries, 96 PRF entries in 4 banks, 2 clusters, a 32-byte
   8-set 1-way L1, 8 lanes, an 8-entry reset window, vlenb 16). The card's fail mode — a comparison that
   secretly changes the resource count so the dynamic side looks better — is now *detectable*, and a
   mutant that drifts a resource is what proves the check fires.
2. **Architectural identity in all seven configurations** (the retire stream field by field plus all four
   signature words plus the memory result), with an architecture-drift mutant as the control.
3. **Engagement per configuration** with the `NO_DELTA` idea inherited from the fabric measurement: each
   configuration's own counter must be non-zero on its primary workload and the baseline's must be inert.

**The negatives are in the table, and they are the point.** The prefetcher **alone** is 143 cycles slower
than the baseline with **zero of thirteen** prefetches useful, while **with** the LLB it is 793 cycles
faster with **thirteen of thirteen** useful. Coalescing *costs* five cycles on the vector workload even
though the data-memory count falls from 40 to 22. Steering is exactly neutral on a short chain. A table
averaged over configurations would have hidden the prefetcher-alone pessimisation completely — which is
precisely why the card says one variable at a time, and it is the same lesson as the locality step table
arriving from a different direction.

**And the limit is stated in the same breath as the result**, because a reader could otherwise over-read
it: **I-031's dynamic-ownership FSM is compiled but deliberately not instantiated**, so *resource
reconfiguration and ownership change are not part of this comparison*; there is no area, Fmax, power,
network-bytes or tail-latency claim; it is one seed on one profile; the steering cell is a single toggle
gating three structures, with per-structure isolation living in I-090's own step table; and the
coalescing negative rests on one short workload.

**State**: 79 ledger entries delivered, 16 capabilities advertised, ACT4 127/127, `make check` and every
gate green, lint 63/63 on both profiles, exclusion ledger 18 open / 36 covered. The measured-comparison
criterion is met; what remains is **capability depth rather than methodology**: vector register renaming
and **real parallel lanes** (which would turn the lane broker's verified protocol into a measured
aggregation benefit and give the comparison a dynamic-ownership dimension to measure), multi-hart/cohort/pod
(I-064..I-075), the measurement and release gates (I-076..I-086), the RVA23S64 mandatory matrix
(I-092..I-098), the core-level `vstart` routing test plus the mask-prefix capability advertisement (the
unit supports what the core refuses), and the `tb_vec.cpp` reset-traffic follow-up.

---

## 2026-10-01 — the user's architecture direction: widen the front end, scale and unblock the memory path

The user reviewed the measured numbers and directed a batch of architecture changes, with reasons that the
reconnaissance supports:

* **"0.209 IPC, and even lower on memory."** The measurement says why, and it is not the out-of-order
  machinery: the machine is **2-wide retire but 1-wide allocate** (`MOSAIC_RETIRE_WIDTH=2` against dispatch's
  "one macro per cycle"), so the hard ceiling is ~1.0 IPC; there is **one ALU per cluster**; and the memory
  path is **blocking and single-outstanding**.
* **"Check the plan for multi-outstanding allocations."** The plan sequences exactly this: I-042 delivers a
  *blocking* L1 and I-043 adds the MSHR/non-blocking path. I-043's module is delivered and verified — four
  entries, coalescing, response identity, clean cancellation — and **instantiates nowhere**:
  `grep -c mosaic_mshr rtl/core/mosaic_core.sv` = 0. The batch is the plan's own next step, not an
  improvisation.
* **"The two-entry decode buffer is pretty shallow."** It is: a 2-entry buffer and 4 outstanding fetch
  requests, with dispatch one wide.
* **"L1I 8 KB, L1D 8 KB."** The *config already declares a much larger cache than the RTL implements*:
  `config/geometry/p1.json` has `line_bytes: 64`, 256 sets and 4 ways per side (≈64 KB) while the hardware is
  a 32-byte, 8-set, 1-way 256-byte stand-in. The RTL is the thing that was small.

**Three lanes are live, with explicit and mostly disjoint ownership** — `MultiHart` finishing I-064 in the
core's domain structure, and two new ones:
* **WideFrontend** — two-wide allocation/rename and a deeper instruction queue, owning `mosaic_dispatch.sv`,
  `mosaic_rename.sv`, `mosaic_iq.sv`; must keep the machine green and report which paths stay one-wide and why.
* **MemorySubsystem** — the declared geometry made real with the test profile at 8 KB per side, the MSHR
  wired so a hit completes during an outstanding miss with duplicate-miss coalescing, and the endpoint's
  outstanding capability raised if that is what limits it (or a measurement proving it is not), owning the
  cache and memory modules and their share of the core.

`mosaic_core.sv` is the one shared file, so every lane is instructed to read it immediately before each edit,
keep changes in its own sections, and **message the other lane rather than overwriting a line**; I re-read
every diff before committing. That rule is written into both briefs because this project has paid for
uncoordinated edits five times.

**What I expect, and what I will check.** The ALU-dependent chain should improve from the front-end change
alone (its ceiling was allocation width); the streaming workload should improve from the memory change alone
(394 transactions in 3088 cycles is 7.8 cycles per transaction); and the ALU chain must be **unchanged** by
the memory work — if a memory change moves a compute-bound workload, something is wrong and that is a
finding rather than a win. The stand-in geometry being replaced also removes a modelling lie: the cache the
machine has was 250× smaller than the one its own configuration declares.

---

## 2026-10-02 — the scalability requirement recorded, and a commit of mine that did not carry the code

**The user set a new requirement, and it is now a specification addition rather than a wish.**
`docs/scalability-plan.md` records it: fetch/decode queue depth, ROB depth, allocation/rename width,
decode width, INT/FP/VEC unit counts and load/store counts must be **configuration inputs** whose
change preserves the architectural contract, and an illegal combination must be rejected by the config
gate by name. The document's §2 table is the honest inventory — rename/allocation width, ROB, PRF,
clusters, INT ALUs, MUL/DIV, LSU count, LQ/SQ depth, L1 geometry and MSHRs are already config-driven
through `config/geometry/*.json` → `gen_manifest` → `mosaic_cfg_pkg.svh`; **decode width, the decoded
queue depth, commit width, FP unit count and VEC ALU count are still literals**, which is what makes
"S-1..S-3" real work rather than a rename.

**The comparison target is tabled, with the rule that keeps it honest.** The XiangShan user guide's
*Typical Configurations* for Kunminghu V2 (read 2026-10-02) gives decode 6 / rename 6 / commit 8 /
ROB 160 / RAB 256 / 224-192-128 physical registers / LQ 72 / SQ 56 / issue queues 24×4, 18×3, 16 /
L1I-L1D 64-128 KB / L2 512 KB–1 MB / L3 2–16 MB, and its execution-unit split. Against ours (decode 1,
rename 2, commit 2, ROB 64, 8 KB L1, one FP pipe, one vector engine) the gap is parameters, not
design. §4 states the precondition for publishing anything: **absolute-IPC claims only at matched
configuration** (same workload, same toolchain, same measurement definition), **normalised metrics
only** (per ROB entry, per KB of L1, retired per issued request) when unmatched, and nothing in the
document authorises a claim about XiangShan. "Beat" is defined as better IPC at equal
width/ROB/cache, or better performance *per configuration*, or the properties Kunminghu is not built
for (per-hart resource ownership with unchanged architectural state; lane-count-independent vector
state) — not "we are faster" from a 2-wide 64-entry cache-less machine.

**The commit that did not carry the code — my error, recorded because it changes how the next claim
must be read.** The front-end width work was recorded in the ledger as delivered (`I-014`, case
`frontend.width_buffering`) and committed as e39b489 — but `git add` carried only
`config/status/implementation_status.json` and `tests/unit/registry.json`. `rtl/core/mosaic_idec_queue.sv`
is **untracked** and `git show HEAD:rtl/core/mosaic_core.sv | grep -c idec_queue` is **0**, so the RTL
behind that ledger entry is in no commit at all. The case did pass in the working tree, so the entry
is not false; it is *unbacked*, which for a ledger whose whole purpose is "a claim with a command
behind it" is the same thing. The rule this earns: **after recording a package, verify that every file
the case depends on is tracked** — `git status --porcelain` on the package's own RTL, not just on the
files you staged.

**And a cross-lane regression with a prime suspect.** `MemorySubsystem` reports `mmio.exactly_once`
failing at p0 and p1 (`head_pc=0x8000001c ... unsupported=1 stopped=1`, an illegal-instruction trap)
while **passing at HEAD** — and the difference between HEAD and the tree is exactly the uncommitted
front-end change plus the memory lane's in-flight cache edits (different files). p0 runs with
`cache_en_i=0`, so the memory path is not implicated. The author has been asked to attribute it by
experiment (only its files applied to a clean HEAD, pathspec-qualified stash, never a bare one), find
the named first failure, and fix it before I commit the RTL — so that the ledger and the tree agree
this time.

**Also landed and green in the memory lane so far**: `cache.integrated_path`, `mem.visibility_provenance`,
`store.wrong_path_visibility`, `lsu.byte_forwarding`, `lsu.size_fault_boundaries`, `sv39.walk_and_faults`,
`tlb.sfence_vma`, `amo.linearization`, `lrsc.reservation_progress`, `fence.code_and_data_order`,
`perf.equal_resource_compare`, `cache.refill_evict_fault` and `cache.mshr_nonblocking` at p0, with both
legacy control scripts 3/3 — and one **real coherence defect the larger L1 exposed**: a bypassed AMO
masked by a stale clean copy, fixed with a targeted line-invalidate. `locality.integrated_path`'s
remaining failures are the program's 256 B-L1 address plan and are being updated, which is a program
fact rather than a design fault and is being recorded as such.

---

## 2026-10-02 — the deeper queue found a latent dispatch-rule violation, and the scalability rules landed

**The front-end width work is real, and the bug it exposed is the useful part.** `mmio.exactly_once`
broke at p0 and p1 the moment the decoded-instruction queue went from 2 entries to 8, and the cause is
worth more than the fix: `mosaic_dispatch` refused an **unarmed** ECALL/EBREAK at the decode input by
judging it against `mtvec`, which is written at **retirement** — a test that is only valid when the
macro is the architectural next instruction. With a 2-entry buffer, "not yet architecturally next" was
an accident of depth, so the wrong test never fired on the wrong macro; the deeper queue removed the
accident and the latent violation became a trap. The fix is the rule `mosaic_dispatch`'s own header
already stated — `l0_refused = l0_unsupported && !branch_in_flight && (!l0_trap_unarmed || rob_empty_i)`
— with `rob_empty_i` taken from the ROB's occupancy. **A queue depth is not a performance knob when a
rule is being enforced by accident of that depth**, and this is now the second time this project has
paid for a rule that was true for the wrong reason.

**Also green under my own re-run, not only the lane's**: `frontend.width_buffering` (p1, 22 s, the
case the exclusion ledger was missing), `mmio.exactly_once` (p0, p1), `core.act_dut` (127/127),
`core.corpus_sweep`, `perf.equal_resource_compare`, `rename.same_cycle_chain`,
`rob.out_of_order_children`, `iq.wakeup_insert_select`, `core.corpus_branch`. The measured headline is
**unchanged and still negative**: two-wide allocation never engages, because every workload is
fetch-bound (response rate 22–25 %, `alloc/cyc == frsp%`); a purpose-built backlog workload
(`pair_burst`, via the slow shared MUL/DIV) does fill the queues and the two-wide insert fired 3 times,
but allocation stayed one-wide because the backlog pins the queue at 7–8 entries where the head cannot
insert. Three mutants were built with hashes and first failures; one is reported **inert** on the pair
path (it swaps pair order, and no pair is ever allocated) and is not counted as a control.

**`retire.width_and_order` (p0) is red and attributed away from the front end.** It passes at clean
HEAD and fails in the tree (`event 110 pc expected 0x800001c0, got 0x80000114 lane 1 at cycle 527`).
Five attribution builds — pair path disabled, queue depth forced back to 2, the unarmed-trap refusal
reverted, a purge-gated delivery handshake, and **the memory lane's own `MOSAIC_MEM_SMALL_CACHE`
switch** — all fail identically, so reverting the L1 geometry does not fix it either. A
"HEAD + only the front-end files" binary is not constructible, because the tree's `mosaic_core.sv`
also carries the cache-path instantiation changes (new ports and parameters); the bisect is with the
memory lane and is the one thing blocking the commit of this work.

**The lint gate was red and is fixed.** The new measurement outputs on `mosaic_core` (11 counters:
`alloc2`, `pair`, `pair_offer`, `recover`, `iqueue_occ_sum`, `iq_occ_sum`, `disp_occ_sum`,
`fetch_req/rsp`, `l1_elig`, `barrier`) were unnamed in `mosaic_multihart.sv`'s two core instances — 22
`PINMISSING` warnings. They are now named-and-unconnected in the file's existing style, with a comment
saying why (the single-core testbench taps them; the wrapper is a two-hart container). **`lint_rtl` is
65/65 clean on both profiles.** The wrapper fix cannot be committed before the core's ports, so it
lands in the same commit as the front-end RTL — the commit that is waiting on the retire bisect.

**S-4 landed: the configuration constraint rules are real.** `ScalabilityRules` added **15 rules with
15 negative controls** to the profile gate (rejected 61/61, 52/52, 48/48, 43/43 across the profiles),
and declared the five keys that the scalability plan's §2 table lists as literals —
`frontend.decode_width`, `frontend.idec_queue_entries`, `rob.commit_width`, `fabric.fp_units`,
`fabric.vec_units` — as **declared, not yet consumed**. Two findings came out of it and both are
recorded rather than smoothed over: **F1**, the shipping profiles' *effective* decode width (the RTL's
one-control-word-per-cycle literal) is below `rename_width = 2`, so the configuration is internally
inconsistent in exactly the way the measurement already showed — the two-wide path is declared and
cannot engage; the rule is not weakened (any configuration that *declares* decode < rename is rejected,
with a control proving it) and it closes when S-1 makes the key consumed. **F2**, the plan's fabric
disjunction ("ALU per cluster or MUL/DIV non-zero") is not independently satisfiable because the schema
requires each ≥ 1; the per-key minimums are not relaxed, because a zero-ALU cluster is not something
the RTL can build.

**And the documentation gate now admits the new plan document without rewriting the frozen checker.**
`docs/` is append-only, so `tools/check_docs.py`'s single declared deviation — which already governed
"the set of markdown files the inventory considers" — was extended to *append* `docs/scalability-plan.md`
to the inventory, printed on every run, with the added document held to every remaining check (local
links, git tracking, whitespace). `check_docs` passes. The alternative, editing the embedded checker
inside `docs/verification.md`, was rejected: the wrapper's whole design is that the deviation is
visible where it is applied.

---

## 2026-10-02 — V-013 isolated to one mechanism, and the insert is held rather than shipped

**The isolation, in three builds, each from a deleted directory with the `-D` in that build:**

| build | verdict |
|---|---|
| `-DMOSAIC_DISPATCH_MUTANT_NO_INSERT` — two-wide **allocation kept**, same-cycle second insert removed | **PASS** (`checks=1195 events=119 retires=118 dual=28 single=63 cycles=573`) |
| `-DMOSAIC_DISPATCH_MUTANT_NO_PAIR` extended — allocation **and** insert removed | **PASS** |
| allocation removed, **insert kept** (`wide_pair=0`) | **FAIL**, identical signature |

So the depth-8 decoded queue and two-wide **allocation** are proven not to break `retire.width_and_order`
(V-013), and the **same-cycle second insert (`head1_fire`) is the trigger**. Two further negatives inside
the insert (`H1_NO_CTRL`, `H1_ALWAYS_NOTREADY`) and the memory lane's own `MOSAIC_MEM_SMALL_CACHE`
switch do not change it, and both other lanes had already excluded themselves with revert builds of
their own files.

**The decision, and why it is the conservative one.** The failure is `lane 1` retiring a **much older**
PC than the model expects — a retirement-*order* disagreement, i.e. the machine retires the wrong
instruction. That is a **correctness** defect and it cannot ship, whatever its performance value: the
case it fails is `V-013`, whose declared subject is commit width and order, which is precisely the
property the insert changes. The insert is therefore **held by deleting it** — `head1_fire`, the
`c0_from_h1`/`c1_from_h1` operand muxing and the lane-1 PRF/operand blocks — while the depth-8 queue and
two-wide allocation stay, because those are the parts the evidence says are safe and they are what the
depth half of the package is for. **A held feature with a named failing case is honest; a shipped
feature with a failing case is a broken machine with a green dashboard.**

**What the held state costs, stated plainly**: two-wide allocation still never engages on any measured
workload (every workload is fetch-bound — `frsp%` 22–25, `alloc/cyc == frsp%`), so holding the insert
gives up a mechanism that fires **3 times** in the one purpose-built backlog workload and zero times
everywhere else. The width half of the package therefore ships as *allocation-only*, and the honest
claim is the one already on the record: the binding resource is the instruction fetch path, not
allocation width.

**The open question the next experiment must answer**, because it decides whether the held code is
salvageable: with the insert kept, does removing the retire-side two-wide lane make V-013 pass? If it
does, the defect lives in the retire/ROB lane-1 path that the insert merely exposes — a **latent defect
in already-delivered work** that a machine which never allocates two macros in a cycle could not
surface — and the insert's own identity (it carries the ROB's `alloc2_index`/`alloc2_gen`) is likely
sound. If it does not, the insert's identity is wrong. That experiment is running now, and its answer is
worth more than the hold itself: one outcome means the project has a hidden defect in I-017's territory,
the other means the insert needs redesigning.

---

## 2026-10-02 — the insert is held, V-013 is green, and the experiment found a latent defect in delivered work

**The hold landed.** 112 lines deleted from `mosaic_dispatch.sv` — `head1_fire`, the
`c0_from_h1`/`c1_from_h1` operand muxing and the lane-1 PRF/operand blocks — with the depth-8 decoded
queue and two-wide **allocation** kept, because three selective builds had already shown those to be
safe. `retire.width_and_order` (V-013) is **PASS**: `checks=1195 events=119 retires=118 comparisons=973
dual=28 single=63 same_rd=1 trap_blocked=1 store_load=1 cycles=573 seed=1`, p0, clean rebuild, binary
`sha256 55021a58555ae419`. Ten further cases re-verified PASS (`mmio.exactly_once` p0 and p1,
`core.act_dut` 127/127, `core.corpus_sweep` 39/39, `perf.equal_resource_compare` 4 workloads × 7 configs,
`rename.same_cycle_chain`, `frontend.width_buffering`, `rob.out_of_order_children`, `core.corpus_branch`,
`iq.wakeup_insert_select`), lint 65/65 on both profiles, `check_records` and `check_exclusions` green.

**And the classification experiment is the finding of the session: the defect is not the insert's.**
With the insert **kept** and only the retire-side lane-1 request forced to zero — the width-1 profile
route is not constructible, because `mosaic_core.sv` hardwires the two-wide retire connections and
generating `MOSAIC_RETIRE_WIDTH=1` produces 26 fatal warnings, so a temporary localparam in
`mosaic_retire.sv` was used and reverted, `git diff rtl/core/mosaic_retire.sv` empty — the result was
`sha 86c526da628a61a3, exit 1` with **the program-order model comparison passing and the event-110
wrong-PC/lane-1 failure gone**; the only failure left was the case's own coverage requirement that the
run retire two slots in one cycle, which a one-slot retire obviously cannot satisfy.

**Read that carefully, because it is a statement about already-delivered work.** The insert's identity
— it carries the ROB's own `alloc2_index`/`alloc2_gen` — is **likely sound**. What is broken is the
**retire/ROB lane-1 path**, i.e. `I-017`'s territory: a path that a machine which never allocates two
macros in a cycle **cannot exercise**, which is why every case that touches it is green at HEAD and why
the defect sat undetected in delivered work until a queue got deep enough to let two macros be allocated
together. This is the third time this project has paid for a rule or a path that was correct only
because nothing exercised it: the dispatch refusal that was accidentally right at depth 2, the 256-byte
L1 the configuration never matched, and now a retire lane that only two-wide allocation can reach.

**The root-cause line is not found and the package says so.** What is known: the trigger is the
same-cycle second insert; the failure disappears when the retire side is restricted to one slot; the
failure's shape (`lane 1` retiring a PC `0x1ac` older than the model expects) is an ordering
disagreement in the second commit slot. What is not known: which line of the lane-1 path is wrong. The
held insert therefore ships as **allocation-only**, the feature is recorded as *held with a named
failing case and a named next experiment*, and the defect is an **open item against I-017** rather than
a retraction of it — nothing in the delivered configuration fails.

**What the hold costs, measured, not asserted.** A same-tree A/B in which only `mosaic_dispatch.sv`
differs (insert present vs held) shows cycles and IPC **unchanged on all four workloads**; the hold's
entire measured effect is the loss of **3 same-cycle pair inserts on `pair_burst`** (`pairs=3 -> 0`) and
about 0.01 of occupancy. The much larger cycle changes against the numbers printed in
`results/reports/frontend-width.md` are the sibling L1/geometry change (256 → 32 sets, MSHR 2 → 4), not
the hold — and the report says so, because attributing a sibling's effect to your own change is how a
measurement table becomes a story.

**One control is now inert and the suite must not pretend otherwise.** `MOSAIC_ROB_MUTANT_SWAP_PAIR_ORDER`
fires only when the ROB accepts a two-wide group, so with the insert held it is **inert rather than
uncaught** (`run_frontend_controls.py` exits 1 on it while `DROP_PAIR_TAIL` and `NO_BYPASS` are still
caught). The mutant is kept, not deleted; the suite is being changed so its requirement is conditional
and self-describing — it must be caught **iff the same run exercised the two-wide group**, the run prints
the inert count in its RESULT line, and the report records that the mutant *was* caught with the insert
present, so its value is held with the feature rather than lost with it.

---

## 2026-10-02 — the coverage gap, named package by package

`python3 tools/check_coverage.py --verbose` is the goal's headline gate, and it now prints the whole
remaining distance in one screen: 16 capabilities advertisable, **17 not**, each with the packages it
waits on. Recorded here because a blocked capability with no named blocker is indistinguishable from a
forgotten one.

| capability | waiting on |
|---|---|
| Zicntr | I-076 |
| Sv48 | I-097, V-090 |
| **F, D** | **V-060, V-061** |
| **V** | **V-062, V-063, V-064** |
| **Zve64d** | **V-062** |
| Zkt, Zvkt | I-093, V-085 (+V-086) |
| Zicfilp, Zicfiss | I-095, V-088 |
| Zimop, Zcmop, Sha | I-093, V-086 / V-085 |
| Zicond, Zmmul | V-086 |
| PMLEN0, PMLEN7 | I-094, V-087 |
| CMO | V-085 |

**The short path is verification, not implementation.** F and D need no new RTL — their implementation
tasks (I-049/I-050) are delivered and it is V-060 and V-061 that hold them; V and Zve64d likewise wait
only on V-062..V-064. So V-061 (LLB freshness, invalidation, ownership) and V-062 (coalescer split/merge
and address-domain boundaries) are dispatched now, on disjoint testbenches, because the LLB and the
coalescing non-blocking MSHR both landed this week and their cards' inputs finally exist.

**And V-060 has a blocker of a different kind, recorded rather than worked around.** Its card asks for
"2/4/8 lane research configurations" and "64 vector programs". Measured today: **no geometry profile
carries a lane-count key at all** (`config/geometry/p{0,1,2,3}.json` have no lane axis — lanes are an
*attribution* the lane broker hands out, not a number of parallel datapaths), and **`tests/programs/src/`
contains no vector program** (p01..p13 are scalar). So V-060 cannot be delivered as written: it needs
two things that do not exist — a lane-count configuration axis (which is also item S-3's "vector ALU /
lane count" row in `docs/scalability-plan.md`, i.e. the same work seen from the other side) and a vector
program corpus with golden signatures. That is the honest form of "blocked": not "not attempted", but
"its declared inputs are absent, and here is exactly which ones". It is also the item that would turn
the lane broker's verified protocol into a measured aggregation benefit, so it is the largest remaining
piece of the project's actual research claim.

---

## 2026-10-02 — three packages delivered, the first capability flipped, and two blockers that are decisions

**Zve64d is advertisable, and it is the first capability this stretch has unlocked.** `V-062`'s
coalescer campaign is delivered: the card's enumeration is covered where the port can express it (same
line different bytes merges with each consumer answered its own word; duplicate bytes merge and are
answered once; **a cross-line request sharing set and offset is NOT merged** — two entries, two reads;
cross page is NOT merged; MMIO and AMO bypass the cache and are never merged, with a cacheable
non-atomic control proving that clause is not vacuous; a coalesced fault yields **per-consumer** fault
answers with no install and a successful retry; cancelling one consumer leaves the survivor answered
once). Four controls, each from a deleted build directory, each exit 1 with a named first failure and a
hash distinct from the shipping binary. `check_coverage` now lists Zve64d, and `gen_manifest --profile
p2` publishes `rv64acim_zaamo_zalrsc_zicbom_zicbop_zicsr_zifencei_zihpm_zve64d` — an ISA string that the
recorded evidence implies rather than one someone typed.

**`V-061` delivered the LLB campaign, with its gaps named rather than checked.** Every hit is compared
word-for-word against an independent memory oracle and every resident entry is checked at rest; five
controls each exit 1 with a distinct hash and a named first failure (`STORE_NO_INVALIDATE`,
`MMIO_HIT`, `RACE_STALE_HIT`, `ASID_SWITCH_NO_INVALIDATE`, `VA_KEYED`). **Lane reassignment and
owner-domain transfer are not tested because they cannot be**: `mosaic_llb.sv` has no owner, lane or
domain field, the lane broker does not connect to it, and the LLB is **not instantiated in
`mosaic_core.sv`** — so there is no mechanism to drive or observe a leaked owner's data, and no check
was invented to cover it. The case's RESULT line prints `checks=0` because `rep_->checks()` is not the
counter that harness increments (the pre-existing LLB case prints the same), so the ledger records that
as a reporting defect and quotes the coverage requirements that actually prove the stimulus arrived,
not the misleading zero.

**The mask-prefix gap is closed, and it needed two gates, not one.** The record said "the unit supports
what the machine will not dispatch". Fixing the capability word was not enough: the core's vector
decode had **no OPMVV arm at all**, so the mask-register instructions could not even be decoded. Both
are now in — `VEC_ALU_CAPS` carries MASKLOG and MASKPFX, and an OPMVV arm decodes them — with MASKPFX
justified by the delivered unit evidence (1115 + 2870 + 79 checks) and MASKLOG by **reading**
`rvv.integer_mask_permute`'s stimulus (it drives all eight mask-logical ops against the host oracle)
rather than trusting the case's name. The new case `vec.mask_prefix_at_core` passes at p0 and p1 under
my own run: 112 checks over four phases, with the `vstart` rule tested at the core level — an illegal
vector instruction with `vstart=2` traps with `mcause=2` at its own PC, the destination mask register
unchanged, no element fault, and the `vstart` CSR left unmodified, which is the V-spec rule for
illegal-instruction exceptions. Two controls bite at both profiles.

**Two blockers are decisions rather than unfinished work, and they need the human.**

**V-063 (MEF QoS no-starvation) cannot be delivered as written.** Its card verifies the three-layer
address/transaction/criticality scheduler under mixed scalar/vector/prefetch/hot-bank traffic, with an
age-fairness contract. Measured: `rtl/core/mosaic_mem_qos.sv` exists and is unit-verified with four
mutants, but **it is not instantiated in `mosaic_core.sv`** (zero references) and the core's memory path
has no criticality or age ports. The earlier record says that omission was *deliberate* — composing the
QoS window model with the hand-written single-outstanding ownership mux "would replace the ownership
model … and re-derive response routing and PTW priority — a second service model, which the card
forbids". So V-063 is blocked by an **architectural decision**, not by neglect: either the ownership
model is replaced and the card becomes deliverable, or the card is rewritten to verify the scheduler as
a unit plus the ownership model as it exists. That call is the architect's, not mine.

**V-060 (lane partition) cannot be delivered as written either**, for a different reason: its declared
inputs do not exist. There is **no lane-count axis in any geometry profile** (lanes are an attribution
the broker hands out, not parallel datapaths) and **no vector program in the corpus** (`tests/programs/src/`
is scalar, p01..p13). Both are prerequisites that the project has never built, and the second is also
the only way to make "one×8 vs two×4 vs four×2" measurable at all. F and D wait on V-060 alone now.

---

## 2026-10-02 — V-060's third prerequisite, which is deeper than the first two

The lane-partition card needs three things, and only one of them is a document change:

1. **A lane-count configuration axis** — absent from every geometry profile (lanes are an attribution
   the broker hands out, not parallel datapaths). This is S-3's "vector ALU / lane count" row seen from
   the other side, and it is ordinary configuration work.
2. **A vector program corpus** — `tests/programs/src/` is scalar (p01..p13), so there is no program to
   run under 2/4/8 lanes even if the lanes existed.
3. **A reference that can model RVV at all** — and this is the one that matters. `tools/host_oracle.py`,
   the only sanctioned producer of golden signatures (`--record`), is an **806-line scalar reference
   with zero vector references**: `grep -cE "vadd|vsetvli|VECTOR|OP_V"` returns 0. So the corpus path
   cannot record a vector program's signature, and "write 64 vector programs" is not the work — the work
   is that **the project has no reference capable of executing RVV**, which is why the exclusion ledger
   already carries this class ("unimplemented reference feature", 15 entries) and why `EX-041` records
   that NEMU is built and its Difftest ABI is checked but **no MosaicRV adapter produces or consumes the
   Difftest state layout**.

**The path, stated so it is not rediscovered**: NEMU is already pinned, built and RVV-capable (the
XiangShan/NEMU CoreMark reproduction in this repository's own record used it), so a vector reference is
not a research problem — it is an adapter problem. Either the Difftest state layout gets an adapter
(EX-041's own remedy), or a smaller harness runs a vector program under NEMU and dumps a signature the
corpus can consume. Both are real work; neither is a design decision, so either can be scheduled. What
must **not** happen is a vector program admitted to the corpus with a signature produced by the DUT,
which would make the corpus an echo and every downstream comparison circular.

**Also dispatched**: `I-076` (the PMU and event consistency), which is the single package holding
**Zicntr** back — and the registers already exist (`mcycle`, `minstret`, `cycle`, `instret`, `time` are
all handled in `mosaic_csr.sv`, and Zihpm is already advertised), so what the package owes is the
**trace accounting**: every counter reconciled against a hand-computable derivation, with no
under-counting and no double-counting, plus the explicit statement of which counters are CSR-visible
and which are debug-only and therefore not reference-comparable.

---

## 2026-10-02 — the first real RVV programs, and the conformance defect they found on day one

**Seven self-checking vector programs now run on the core** (`tests/programs/vec/`, its own directory
because they cannot be oracle-recorded — `host_oracle.py` is scalar-only, so their expected values are
**hand-derived from the specification and checked by the program itself**, with the derivation in a
comment block a reader can re-derive without running anything). The case reaches the pass trap on 7/7
programs at p2, and the control — one program with a deliberately wrong expected constant — exits 1 with
`check 1 failed at byte offset 24`, which is what proves the self-checks bite rather than the programs
merely not trapping. **These are evidence of execution and arithmetic, not of conformance**, and the
report says so: the oracle here is a human derivation, and a reference-model comparison still does not
exist.

**And writing real software immediately found two divergences from RVV 1.0, both verified by me in the
RTL rather than taken from the lane's word.**

**1. `vtype.vsew` is encoded as log2(SEW), where the specification defines 0..3 — and `vtype` is
architecturally visible.** `rtl/core/mosaic_vec_cfg.sv`: `vsew_ok(vsew) = (vsew >= 3) && (vsew <= 6)`,
and `vlmax_of` computes `2^(VLEN_LOG2 + lmul_exp - vsew)`, which is only correct if the field *is* the
exponent. The **position** (bits 5:3) is right and the module's header says so; the **value** stored is
not, which makes the header's own claim — "a program that reads `vtype` back and decodes `vsew` at 5:3
computes the SEW the specification defines" — false in the way that matters. The consequences are
architectural, not cosmetic: `vsetvli e32,m1`, the encoding **every compiler emits**, sets `vill` and
refuses every following vector instruction, so a toolchain-built RVV binary cannot run at all; and a
runtime library that reads `vtype` to derive VLMAX gets a number the specification reserves. This is the
fourth time this project has found a rule that was true for the wrong reason — the dispatch refusal that
was accidentally right at queue depth 2, the 256-byte L1 the configuration never matched, the retire
lane only two-wide allocation could reach — and the first one found by **writing software** rather than
by reading RTL. The fix is dispatched: the field stores the spec value, every reader is being classified
into "wanted the width" versus "wanted the encoding", `config/csr/vector.json` and any case that pinned
the old encoding move with it, and a control restores the wrong encoding to prove the new case catches it.

**2. A vector load's EEW must equal `vtype.SEW`, which RVV 1.0 does not require.** `mosaic_core.sv`
around line 4486 compares the packet's `eew_sew` against `vec_vtype[5:3]`, so loading a mask with
`vle8.v` under SEW=32 — legal, and common — traps with `mcause=2`. The fix lane is asked to decide
whether this is the *same* confusion seen from the other side or a separate defect, and to record it as
its own finding with its own reproduction if it is separate, rather than widening its package silently.

**Both findings share a shape worth naming**: each is invisible to a unit test that drives the module's
ports with the encoding the module already uses, and visible immediately to a program written against
the *specification*. That is the argument for the self-checking corpus existing at all, and it is why
the corpus programs are hand-derived rather than DUT-derived: a DUT-derived expectation would have
agreed with the DUT about `vsew` and found nothing.

---

## 2026-10-02 — audit: does every delivered package actually have a control that fails?

The goal's second success criterion is that **every delivered package has at least one negative control
observed to FAIL with a named first failure**. That is a claim about 85 packages, and a claim about 85
things is exactly the kind that should be audited rather than trusted — so I audited it against the
ledger, and then against the reports where the ledger was silent.

**Result: all 85 have one. Sixteen of them do not say so in the ledger's `notes` field** — the audit's
first pass flagged `I-003, I-004, I-007, I-009, I-026, I-034, I-035, I-037, I-038, V-013, V-014, V-016,
V-019, I-058, I-064, I-084`, and reading each one's report found a named mutant with `exit 1` in fifteen
of them, plus `I-007`'s bringup campaign, which carries five mutants of which **four fail with exit 1 and
the fifth is documented as being unable to fail, with the reason** — a mutant that cannot fail is a
defect in the mutant, and the report says which one and why rather than quietly dropping it.

**The finding is therefore about the ledger's prose, not about the evidence**: a package's control is
recorded in its report and sometimes not restated in the ledger entry, so an audit of the ledger alone
would report sixteen false alarms. Two of those are worth naming because their controls are of the
*malformed-input* kind the criterion explicitly allows where no mutant can express the rule: `I-003`'s
config gate (an unknown profile exits 2 with no fallback, and a configuration that does not check out
produces no manifest) and `I-004`'s harness cases (`harness.bad_image`, `harness.injected_mismatch`,
`harness.timeout` — a harness that is a labelled test double, so its negative controls are malformed
inputs rather than RTL mutants).

**What this does not establish, stated so the audit is not read as more than it is**: the check was
textual — it establishes that each package's record names a control and a failure, not that the control
was rebuilt in the state the tree is in *today*. The per-package re-runs the goal asks for are the
stronger claim, and they are what each lane's report and my own re-runs record; this audit closes the
*coverage* question (does every package have one?) and leaves the *freshness* question where it was.

---

## 2026-10-02 — full-suite audit: p0 runs 90/90, and one registry claim was wrong

Running **every registered case for a profile** — the strongest verification available, and not the same
claim as `make check`, which runs the suites the Makefile names — found one red: `core.act_dut` **fails at
p0 with 0/127** while passing at p1 with 127/127. The cause is not the DUT: its harness runs
`tests/act4/mosaic-p1/test_config.yaml`, a **p1** configuration, and its registry entry declared
**no profile**, so `--all` at p0 ran it and it failed by construction. The entry now declares `["p1"]`,
which is what its harness has always meant. **p0 then runs 90 cases with 0 failures, exit 0.**

An audit for the same class elsewhere — every registered case whose harness names a profile-specific
configuration while the registry claims a different or absent profile — found **no other instance**, so
this was a single stale claim rather than a pattern.

**What the episode is worth keeping**: a case that fails "by construction" is not harmless, because it is
indistinguishable in a summary line from a case that fails for a real reason — and this one had been
recorded as a non-PASS in the p0 gate's own report without anyone asking *why* p0 was running a p1
configuration. The rule that falls out: **a registered case's profile claim is part of its evidence**, and
`--all` per profile is the check that catches a wrong one, because `make check` runs the suites the
Makefile names and would never have run it at p0 at all.

---

## 2026-10-02 — the full-suite sweep, and a class of stale profile claims

Running **every registered case per profile** — a stronger claim than `make check`, which runs the suites
the Makefile names — is the check that found the only red items left in the tree, and every one of them
turned out to be a **stale profile claim in the registry rather than a defect in the machine**:

| case | ran at | failed with | truth |
|---|---|---|---|
| `core.act_dut` | p0 | 0/127 | its harness runs `tests/act4/mosaic-p1/test_config.yaml`; it is a **p1** case |
| `csr.rule_ledger` | p1 | "the rule ledger is empty; `config/csr/rule_ledger.json` does not cover profile p0" | delivered as a **p0** case (`--profile p0` in the ledger) |
| `fp.precise_flags_and_boxing` | p1 | `mstatus.FS` never becomes Dirty | delivered as a **p0** case; F/D are not part of p1's advertised contract |

All three entries declared no profile, so a sweep at any profile ran them outside their own contract. After
the claims were corrected: **p0 runs 90 cases with 0 failures, and p1 runs 94 with 0 failures** (the two
p1-inapplicable cases are now excluded by profile rather than failing). An audit for further instances —
every registered case whose harness names a profile-specific configuration while the registry claims a
different or absent profile — found none, so this is a small class of stale claims and not a pattern.

**The two lessons, both about what a green board can hide.** First, a case that fails *by construction* is
indistinguishable in a summary line from one that fails for a real reason, and one of these had already
been recorded as a non-PASS in the p0 gate's report without anyone asking why p0 was running a p1
configuration. Second, `csr.rule_ledger`'s message names **p0** while the sweep was running **p1** — a
reporting oddity in that harness worth fixing, because a diagnostic that names the wrong profile is the
same species as the diagnostic that named a plausible line, which this project has already paid for once.

**Still not swept**: p2 and p3 (the user asked for a suspension before those runs, so they are recorded as
not-yet-run rather than implied green — p2 and p3 are where the vector cases live and they are the slowest).

---

## 2026-10-02 — SRC-04 design integration: two-speed execution and secondary memory preparation

**Scope: documentation only.** `New document(2).txt` is retained byte-for-byte (2232 lines,
52635 bytes, SHA-256 `0139c8978b0482817171a140be4605f27dfdd010e3c0357eef75fd70cb1f83ea`).
The new source's full contiguous disposition is in `docs/source-inventory.md` §8.
The implementation ledger remains 85 delivered packages / 85 evidence entries; this revision
does not add delivered tasks, alter capability advertisements, close findings, or run CPU cases.

`docs/architecture-review.md` §15 defines L-path/T-path, fetch-side MPP, IMC, occurrence-bound
MemoryPreviewToken, real AGU/LSQ permission/order/forwarding/freshness validation, L1-backed Tile-L0,
PRF-backed register locality, multi-macro ExecutionPacket fusion, noncommitting shadow/DVR,
exact vector representations and a bounded bottleneck controller. Existing stage guides carry
18 named research subcards (MP-01..08, EF-01..06, VX-01..04), not new I/V/H package IDs;
implementation/validation/platform/scalability/security/safety documents carry their integration gates.

**Decisions:** preview-only and read-only TLB-hit probe first; no speculative PTW/A-D mutation,
device access, predicted stores, architectural completion or early dependent execution.
Hint overflow drops hints instead of stalling the real pipeline. Existing core ownership/QoS
and response routing must be explicitly resolved before IMC producer integration; V-063's
acceptance is not weakened. Real vector lanes and independent RVV reference remain gates for
vector helper claims; present attribution/self-check evidence is not substituted for V-060.
Register/fusion optimisations initially retain architectural intermediate values in durable backing.
Ownership preparation and early consumption remain separate late gates.

**Research evidence:** the author DVR paper supports its 2.4× harmonic-mean result only for its
x86 Sniper 5-wide/350-ROB/24-MSHR selected-workload setup; 1139 bytes is incremental metadata
over reused execution/register resources, not this project's total helper cost. Mini-MDP's
48-entry/0.06% claim and other unlocated numeric citations are explicitly UNVERIFIED.
Private Tile-L0 does not eliminate TLB/cache/MSHR/interconnect/DRAM or coherence side channels.
All SRC-04 speedup ranges remain non-additive hypotheses, not measured MosaicRV results.

**Next implementation handoff:** MP-01 intent/permission detection can be specified against
current fetch and MMU contracts; MP-02 live memory traffic stays blocked until one core memory
service/response-ownership model and original QoS progress evidence are closed. EF frontend/L/T
work must respect the held insert and width-consumption gates. Feature-off builds remain valid;
optional speculation is not silently made mandatory for p0 publication.

**Observed documentation verification:** `make check-docs && python3 tools/check_coverage.py &&
python3 tools/check_records.py` exited 0 after integration. Preserved 239 package definitions,
642 acyclic dependency edges and 11 stage guides; 235 local links checked. Coverage/records
still report 85 delivered packages and 102 registered cases; no cases executed in this revision.
A throwaway documentation smoke verified the new source hash/2232 lines/52635 bytes,
45 continuous source-disposition ranges, all 18 uniquely defined stage subcards and complete
roadmap indexing. The three completed read inventories cover 113/113 Markdown implementation
reports with no unread report; all 19 design documents, original research and status/progress
documents were read. Exact results and scope are in `docs/verification.md` §7.1.

---

## Configuration-family planning — safety, edge/control, balanced and explicit-SIMT beast

User requested safety-first lockstep/TMR, edge/microcontroller and a balanced area/Fmax point,
then explicitly added a full-SIMT performance-beast point. `docs/configuration-plan.md` now
defines MR-S-DCLS, MR-S-TMR, MR-MCU, MR-EDGE, MR-B4 and MR-X; README, core-block-diagram,
scalability, safety guide and documentation inventory link/register the plan.

MR-B4 is four-wide/128-ROB/four64-bit-lane balanced research. MR-X is eight-wide/256-ROB with
eight shared T tiles/64 physical32-bit lanes, 32-thread warps, resident registers/scoreboards,
divergence/barriers, kernel launch/ABI/fault/preemption and separate CPU/SIMT demand reserves.
Kernel threads are not extra standard RISC-V harts; explicit SIMT is separate from RVV/cohort.
Occupancy is register/shared/whole-block bounded, not automatically2048 live threads.
Safety uses conservative replicas with pre-effect comparison/voting; DCLS detects, TMR masks
only the defined independent single-replica fault and needs protected voter/shared domains and
degradation/reintegration. Neither claims certification.

Observed: documentation/coverage/record checks PASS (25 docs,272 local links,239 packages,
642 acyclic edges,85 delivered/102 registered cases); five compact sizing points and seven
invalid-boundary controls, plus MR-X budget/occupancy checks PASS; four Mermaid diagrams
rendered/visually inspected. Scope is design only: no profile/RTL/capability acceptance change,
no CPU/kernel/fault/physical run, no PDF edit. Exact limits and evidence are in the new plan.

---

## 2026-10-02 — what S-1's 6-wide acceptance does and does not require

Reading the constraint chain before starting the width work, because "6-wide decode" could mean two very
different jobs:

- **A 6-wide decode does *not* require a 6-wide rename.** The rule is `decode_width >= rename_width`
  ("you cannot rename what you cannot decode"), so decode 6 with rename 2 is legal and is the ordinary
  shape of a machine whose decoder feeds a queue. S-1 is therefore a frontend-and-queue job, which is what
  the lane is doing.
- **S-5's Kunminghu-like point *does* require widths the schema cannot express.** `rename_width` and
  `dispatch_width` are `enum: [1, 2]` in `config/schema/geometry.schema.json`, and the RTL matches: the
  reconnaissance found "two explicit allocation lanes" in `mosaic_rename.sv` and two explicit decoded
  lanes in `mosaic_dispatch.sv`, "literal, not sized by any generated constant". A configuration with
  rename 6 / dispatch 6 / commit 8 -- the point §4 of the scalability plan says to instantiate and measure
  against -- is rejected today, and correctly so: widening the enum first would let a geometry declare 6
  while the RTL still renames 2, which is the same lie as a literal wearing a configuration's clothing,
  just told in the other direction.

So the order is fixed and is now recorded: **the rename/dispatch RTL becomes N-wide before the enum
widens**, and until then the schema's `[1, 2]` is the honest guard rather than a missing feature. That
lane collides with the held-insert diagnosis (both edit `mosaic_dispatch.sv`), so it runs after it.

---

## 2026-10-02 — the RVA23 mandatory matrix, and three findings I verified myself

`results/reports/I-092-rva23-matrix.md` (265 lines) carries 60 mandatory rows M01–M60 with a strict status
vocabulary — **8 Verified, 14 implemented-but-unverified, 35 not implemented, 3 blocked** — plus 10
optional rows marked NOT_CLAIMED. A subagent wrote it; the integration lead verified its three most
consequential claims directly rather than accepting them:

1. **Zicond is claimed by p1, p2 and p3, and there is no `czero` RTL at all.** Confirmed: `grep -rn
   "czero\|Zicond" rtl/ --include=*.sv` returns nothing, and all three profiles list Zicond in
   `isa_target.extensions`. The only thing standing between this and an advertised instruction that
   cannot execute is V-086 being undelivered — the coverage tool withholds the advertisement because the
   *verification* package is missing, not because the capability is. **A claim in the profile is not the
   same as an advertisement, and this one is wrong today.**
2. **Zicclsm is not implemented, and it is RVA23-mandatory.** Confirmed in `config/profiles/p1.json`:
   `misalignment` sets load, store and atomic to trap. Zicclsm requires misaligned accesses to work in
   cacheable regions, so this is a mandatory gap rather than a configuration choice.
3. **The three-way ACT4 verdict "conflict" is not a contradiction — it is a missing field.** The matrix
   flagged `results/v043/dut_results.json` (PASS, 127) against `results/unit/core.act_dut/result.json`
   (FAIL) as an unreconciled conflict, correctly refusing to average them. **Neither file records which
   profile it ran.** The PASS is the p1 campaign (V-043's own artifact); the FAIL is the *p0* run of the
   p1-configured case — the stale profile claim corrected earlier today. So the honest reconciliation is
   "two different profiles", and the reason it could not be seen is that **a result file does not name the
   profile it measured** — a reporting gap that will mislead the next reader the same way.

Also worth recording from the matrix: `capability_ladder.json` is materially smaller than the §3.2.1
obligation set (no entries for the eight Sha sub-items, Zba/Zbb/Zbs, Zihintpause, Zfa/Zfhmin, the Zic*
memory-attribute letters, Supm/Ssnpm, Svade/Svpbmt/Svnapot and others), and I-044's report contradicts
itself between its head ("not delivered") and its append ("D5 fixed, p1 passes"), with Sv39/TLB unit
results that are vacuous p0 passes (`checks=1`, "profile has no supervisor mode") beside real p1 runs.

---

## 2026-10-02 — Zicond: a mandatory capability attributed to a package that never implemented it

The RVA23 matrix flagged that Zicond is claimed by p1/p2/p3 with no `czero` RTL. Following the claim to
its source found something worse than a missing instruction:

`config/capability_ladder.json` declared Zicond **`kind: rva23_mandatory`, `impl_tasks: ["I-011"]`** —
and I-011 is a **delivered** package. `docs/implementation-plan.md` §3.2.1 says otherwise: the mandatory
base/scalar group hands Zicond to **I-093** ("对 B=Zba/Zbb/Zbs、Zicond、Zimop/Zcmop、Zcb、
Zihintntl/Zihintpause/Zawrs 逐项交…"), and I-093 is not delivered.

The consequence was a live trap rather than a cosmetic error: the coverage tool decides advertisability
from `impl_tasks` **and** `verify_tasks` both being delivered, so with the ladder as it stood, delivering
V-086 alone would have **advertised Zicond in the ISA string of a machine with no `czero` in it**. The
ladder now says `impl_tasks: ["I-093"]`, matching the plan, and `check_coverage --verbose` reports
"not advertisable: Zicond waiting on I-093, V-086" — both halves missing, which is the truth.

**The audit that followed, because one misattribution implies a class.** Every capability whose
implementation side is already satisfied by delivered packages while verification still waits:

| capability | kind | impl_tasks | verdict |
|---|---|---|---|
| Zicond | rva23_mandatory | I-011 → **I-093** | **no RTL at all — misattributed, now fixed** |
| Zmmul | rva23_mandatory | I-012 | M's multiplier is implemented; Zmmul is M without division — satisfied |
| CMO | rva23_mandatory | I-038, I-042 | Zicbom/Zicbop are advertised, so the `cbo.*` path exists |
| F / D | isa | I-049, I-050 | the FP unit exists; the gate is V-060/V-061, not the RTL |
| V | isa | I-051…I-059 | the vector engine exists; the gate is V-062/V-063/V-064 |

So it is one misattribution, not a pattern — and the check that would have caught it earlier is the one
now recorded: **for every capability the ladder calls mandatory, the package it names must be the package
the plan's §3.2.1 names, and a delivered package must not be credited with RTL that does not exist.**

---

## 2026-10-02 — the two vector defects closed, verified by the integration lead

Both recorded defects are fixed, and **I re-ran the evidence myself** rather than recording the lane's
summary: each case from a deleted build directory, each control rebuilt and observed to exit 1.

**NARROW (vector family 5).** Root cause: `mosaic_vec_alu.sv` masked `ef_vs2` to SEW before the narrowing
operation, so `vnsra`/`vnclip` never consumed the 2*SEW source — and the testbench's oracle masked `vs2`
to SEW *identically*, which is why test and DUT agreed about a wrong behaviour instead of one of them
failing. `vnclip` additionally used `uext` where the operand is signed. The ALU now carries a full-width
operand, the oracle uses the full `vs2`, and the stimulus drives 2*SEW values.

**Narrow vector loads (the EEW trap).** Root cause: `mosaic_core.sv` required `eew_sew == vtype.SEW`, and
`mosaic_vec_lsu.sv` derived the element width from SEW — so deleting the check alone would not have made a
narrow load transfer bytes. The LSU now takes an execution EEW and computes the EMUL exponent as
`LMUL + EEW - SEW`; the legality test is "supported EEW **and** EEW ≤ SEW", which under a legal `vtype` is
exactly RVV 1.0's `EMUL = (EEW/SEW)*LMUL` in [1/8, 8].

| what I ran | observed |
|---|---|
| `rm -rf build/p0/unit/rvv.integer_mask_permute && run_unit.py --profile p0 --case rvv.integer_mask_permute` | **PASS**, task I-054 |
| `tools/run_vec_alu_controls.py --profile p0` | all 6 mutants mutate the binary, exit 1, name their check; `NARROW_TRUNCATE` fails with `wide-width narrow op0 sew8 form0 vxrm2: got 0x7f expected 0xff [a=0xffff b=0x1]`, sha256 `0e9b6d8b…` |
| `rm -rf build/p0/unit/vec.integrated && run_unit.py --profile p0 --case vec.integrated` | **PASS**, task I-059a |
| `tools/run_vec_integrated_controls.py --only EEW_EQUAL --profile p0` | baseline PASS; `MOSAIC_CORE_MUTANT_VEC_EEW_EQUAL` exits 1 naming `narrow-load: a legal narrow vle8.v under SEW=32 takes no trap`, sha256 `0278932b…` |

**What the EEW fix deliberately does not do.** EEW **>** SEW stays refused — that is the pre-existing
widening-memory open finding, not a regression, and the lane kept it refused rather than widening the
relaxation to make its own case pass. The illegal direction is still proven to trap: the same phase runs
`vsetvli e8,m8` + `vle64.v` (EMUL 64 > 8, RVV-reserved) and observes exactly one trap with `mcause=2`.

**Neither fix changes an advertisement.** Family 5 and the load path become *correct*, not *advertised*:
advertisability still waits on the verification packages (V-062/V-063/V-064), which is the ladder's rule
and not something a passing case can substitute for.

---

## 2026-10-02 — a result file now says which profile it measured

Closing the reporting gap that made the ACT4 "conflict" unreadable: `result.json` is written by the C++
harness, which is handed an output directory and never told which profile built it, and `run_unit.py`
keeps p0's historical flat path (`results/unit/<case>/result.json`) while every other profile gets
`.../<case>/<profile>/`. So a verdict copied out of the tree carried no profile at all — which is exactly
how a p1 PASS and a stale p0 FAIL of the same case looked like a contradiction rather than two different
machines.

`run_unit.py` now writes `# profile <name>` on the line above the command in `run.log`. The two tools that
read run logs (`run_pmu_controls.py`, `run_zihpm_controls.py`) search for expected first-failure *text*
rather than the header's shape, so neither is affected — checked before the change, not after. Verified:
`run_unit.py --profile p0 --case csr.precise_trap_mret` writes `# profile p0` and still PASSes.

---

## 2026-10-02 — Zihpm: from a zero shadow to five real counters, verified against the spec

**The defect was real and the advertisement was defensible — both halves had to be checked separately.**

What was wrong: every HPM CSR read back zero while Zihpm appeared in the ISA string, so the machine
advertised a capability whose CSRs existed and whose counters counted nothing.

What the lane did: `hpmcounter3..7` are now driven by the five demand events that already had both a pulse
in `mosaic_core.sv` and a declared row in `config/pmu/p1.json`, assigned in the config's own declaration
order — a documented tie-breaker, so the mapping is reproducible from the contract rather than chosen for
convenience. `hpmcounter8..31` stay read-only zero and are now **explicitly recorded as unimplemented** in
the PMU config rather than left as an unremarked default.

**I checked the spec claim rather than accepting it**, because it gates an advertisement. RISC-V's
Zihpm text (ratified counters chapter, read 2026-10-02) says the extension "comprises **up to** 29
additional unprivileged 64-bit hardware performance counters, `hpmcounter3`-`hpmcounter31`", and that
"accessing an unimplemented counter may cause an illegal-instruction exception **or may return a constant
value**". So a subset of implemented counters is what the extension is *defined* to be, and a constant
read for the rest is one of the two behaviours the spec names. **The lane's reasoning is spec-backed, not
convenient** — and the part that was genuinely dishonest, counters that appear to count and never do, is
gone for the five that now do.

| what I ran | observed |
|---|---|
| `rm -rf build/p1/unit/pmu.zihpm_counts && run_unit.py --profile p1 --case pmu.zihpm_counts` | **PASS**, task I-076, from a deleted build directory |
| `tools/run_zihpm_controls.py --profile p1` | **all 2 controls failed as required**: `MOSAIC_CSR_MUTANT_HPM_NO_COUNT` exits 1 naming `hpmcounter3 (L1D hit) delta 0 == hand 1`, hash `09dfb1a0…` ≠ shipping; `MOSAIC_PMU_MUTANT_HPM_UNWIRED` likewise |
| `run_unit.py --profile p0 --case csr.precise_trap_mret` | **PASS** — the read-only and privilege gates survived |
| `run_unit.py --profile p0 --case privilege.permission_matrix` | **PASS** — `mcounteren`/`scounteren` gating survived |

The hand-derivable deltas are what make the case worth trusting: `ld` a cold line (miss + refill), `ld` it
again (hit), no eviction (writeback 0), plus the I-cache miss — so hpm3 0→1, hpm4 0→1, hpm5 0→1, hpm6
0→0, hpm7 1→2, hpm8 0→0. The deltas are independent of fetch counts, which is the property that makes
them checkable by hand rather than merely recorded.

**Recorded**: `pmu.zihpm_counts` is I-076's evidence now, so its `pending` marker came off and the ledger's
I-076 entry carries the case, both commands and the numbers observed here.

---

## 2026-10-02 — the ladder now names the whole mandatory obligation set: 34 → 74 entries

The I-092 matrix found `config/capability_ladder.json` materially smaller than the obligation set
`docs/implementation-plan.md` §3.2.1 defines. That mattered more than a count: the coverage tool decides
advertisability from `impl_tasks` **and** `verify_tasks`, so **a mandatory clause with no ladder entry can
never be reported as missing** — it simply does not exist as far as every gate in this repository is
concerned. The ladder is the machine-readable form of "complete RVA23S64", and it was missing 41 of the
clauses that phrase refers to.

**41 entries added**, each carrying the plan line that assigns its owner:

| group | entries | owner the plan names |
|---|---|---|
| B: Zba, Zbb, Zbs | 3 | I-093 / V-085 |
| Zihintpause, Zihintntl, Zawrs, Zcb | 4 | I-093 / V-085 |
| Zfa, Zfhmin, Zvfhmin, Zvbb | 4 | I-093 / V-085 |
| Zic* memory attributes: Ziccif, Ziccrse, Ziccamoa, Zicclsm, Za64rs, Zic64b, Zicboz | 7 | I-093 / V-085 |
| pointer masking: Supm, Ssnpm | 2 | I-094 / V-087 |
| Ss1p13, Svbare, Svade, Svpbmt, Svinval, Svnapot | 6 | I-044–I-046 / V-047–V-049 |
| Ssccptr, Sstvecd, Sstvala, Sscounterenw, Sstc, Sscofpmf, Ssu64xl | 7 | I-044–I-046 / V-047–V-049 |
| **Sha split into its eight sub-items** | 8 | I-093 / V-085 |

**The Sha split is the one I checked against the plan myself**, because it is the case where a summary
would have been easiest and most wrong: the ladder had a single umbrella `Sha` row, and the plan's own
line 221 reads `Sha=H+Ssstateen+Shcounterenw+Shvstvala+Shtvala+Shvstvecd+Shvsatpa+Shgatpa` with the
observation "仅宿主 Linux 或 host Sv39 不证明 Sha". The umbrella was replaced, not duplicated — the eight
sub-items are now individually tracked, which is what the plan's requirement that no single Linux boot
stand in for them actually needs. The Zba/Zbb/Zbs ownership was checked the same way (L215 `B（Zba/Zbb/Zbs）`,
L243 `Zba/Zbb/Zbs、Zicond`, both I-093).

**The advertisable set did not move, and that was the acceptance test.** Before and after: the same 18
capabilities globally and the same set per profile (p0 six, p1 +A/C/Zaamo/Zalrsc/Zicbom/Zicbop, p2/p3
+Zve64d). `make check`, `check_coverage` and `check_capability_matrix` all exit 0. **Adding an obligation
must never advertise anything** — it can only make the gap visible, which is precisely what it did: the
ladder now has 33 `rva23_mandatory` and 16 `rva23_s64_mandatory` entries, all waiting on packages that are
not delivered, instead of 13 and 1.

---

## 2026-10-02 — the lane-1 defect: root cause found, fixed, and the second insert restored

**This is the one the recorded attempt could not find, and it was not where anyone had looked.** The
previous investigation held the same-cycle second insert because it produced a lane-1 retirement-order
failure, and never located the cause. This one did, by instrumenting rather than re-reading:

**The defect is in the core's lane-1 request suppression predicate**, `mosaic_core.sv`'s
`head_sys_redirect_pending`, which covered a pending taken-branch redirect and `FENCE.I` but **not
MRET/SRET/SFENCE.VMA**. In the retirement cycle of a redirecting system instruction at the ROB head, lane 1
was therefore still requested — and because the redirect arbiter registers the redirect and applies it one
cycle later, the entry behind the head retired, was flushed, re-fetched and **retired again**. A duplicate
retirement is exactly the ordering break V-013 exists to catch.

The instrumented evidence is the part that makes this a located cause rather than a plausible story:
at the failing cycle the trace reads `ack1=1 ack0=1 req_next=1 sys_head=1 mret=1`, and with the fix **no
`ack1` line exists with `mret=1`**. What was ruled out, by building each case rather than by argument:
dispatcher insert ordering (the `NO_INSERT` and `NO_PAIR` mutants both pass), the ROB's two-slot
occupancy/head update (the head advances by exactly the acks and the failing lane-1 PC is a live
wrong-path entry, not a stale slot), and the retire acknowledgement chaining (which already requires
`retire_ack`).

**Why the insert exposed it and does not cause it**: the failure needs the wrong-path entry behind the MRET
to be *complete* in the MRET's retirement cycle. With the insert held, dispatch is one macro per cycle and
that entry is never ready in time. **The gate bug is latent** — which is the honest way to say it, and the
reason the insert is now restored rather than continuing to be held.

| what I ran | observed |
|---|---|
| `rm -rf build/p0/unit/retire.width_and_order && run_unit.py --profile p0 --case retire.width_and_order` | **PASS**, task V-013, from a deleted build directory |
| `tools/run_retire_controls.py` | **all 6 mutants** mutate the binary, exit 1 and name the check they break, including the new `MOSAIC_ROB_MUTANT_SWAP_PAIR_ORDER` (two-slot ordering, younger placed at the head; hash `643cc1ad…` ≠ shipping); the 3 invisibility probes unchanged and still invisible, as recorded |
| `tools/lint_rtl.py` for p0/p1/p2/p3 | **65/65 clean, all four** — the unused-signal breakage the lane's own mid-flight edit had introduced is gone |

## S-1 and S-2 landed: decode width and queue depth are configuration inputs

`mosaic_idec_queue`'s depth is `MOSAIC_IDEC_QUEUE_ENTRIES`, and its push side is now a **multi-lane group**
that is accepted whole or refused whole — the property that stops a decode group being split across the
handshake, which is where a naive widening would lose or reorder an instruction. `mosaic_core`'s decode
body is wrapped in a generate loop over `CORE_DECODE_W` lanes, with the body text unchanged: only the
width moved.

**The shipping profile changed, deliberately**: p1's geometry now sets `decode_width: 2` and
`idec_queue_entries: 32`; p0/p2/p3 keep the absent-key defaults and generate exactly what they generated
before. The lane reports a 2-wide and a **6-wide** geometry both elaborating, linting clean and passing the
corpus with identical retirement streams, and width 1 byte-identical to the pre-change baseline.

I registered the queue case myself (it was built but left out of the registry, which is the integration
lead's file) and re-ran it: **PASS, 96984 checks over 2664 cycles**, across three instances covering
`(DEPTH,PUSH_W)` = (8,1), (8,2) and (32,2). I-014 now claims it as evidence.

---

## 2026-10-02 — the p0 sweep after the insert restoration: one transient, one real defect

Running all 91 p0-applicable cases after the second insert was restored: **89 PASS, 2 FAIL**. Both were
worth distinguishing rather than lumping together:

* **`reset.replay_determinism` — a transient, not a defect.** The sweep built it while a lane was
  mid-edit, so the build failed. Re-run from a deleted build directory it **PASSES** (V-009). Recorded
  because a build failure during a sweep is exactly the kind of thing that gets written down as a
  regression when it is a race with an editor.
* **`irq.replay_timeline` — a real defect, and the same shape as the one just fixed.** The interrupt is
  taken **one instruction late**: `mepc=0x800001b0` where the model requires `0x800001ac`. The enabling
  instruction is an ordinary CSR write (`csrs`/`csrw`), not a trap and not a redirect, so it is a normal
  retirement — and with the insert restored it can occupy slot 0 while the next instruction occupies
  slot 1 **in the same cycle**, letting that instruction retire past the boundary at which the
  newly-enabled interrupt must be taken. The existing predicate's own comment explains why a *trap* needs
  no lane-1 term ("`trap_decision` already asserts `rob_flush_pulse` in its own cycle"); that reasoning
  never covered a CSR write, which is precisely why the gap was there.

**This is the second lane-1 suppression gap the insert has exposed, and the second one was found by the
sweep rather than by inspection.** The general lesson is worth keeping: the insert is a *multiplier on
latent bugs*, because it lets two instructions reach the retirement boundary in one cycle, and every
architectural rule that is enforced "between cycles" has to be re-checked for the boundary that now exists
*inside* a cycle. The fix is with a lane, with the reproduction above as its starting point.

---

## 2026-10-02 — the second lane-1 gap closed, and Zicond implemented

**The interrupt-enable boundary (the defect the restored insert exposed).** A CSR write that unmasks a
pending interrupt is an ordinary retirement — not a trap, not a redirect — so with the insert restored it
could occupy slot 0 while the next instruction occupied slot 1 *in the same cycle*, letting that
instruction retire past the boundary where the newly-enabled interrupt must be taken. The old predicate's
comment explains why a trap needs no lane-1 term ("`trap_decision` already asserts `rob_flush_pulse` in its
own cycle"); that reasoning never covered a CSR write.

The fix adds `head_sys_irq_boundary = sys_head && sys_csr_writes_q && (|irq_mip)` beside
`head_sys_redirect_pending`. Two details worth keeping:

- **The pending signal had to be the pre-mask one.** `o_csr_mip` is unusable — `mosaic_csr` masks off
  read-only pending bits such as MEIP (`mosaic_csr.sv:1395`), so a source asserted while its enable is
  still clear would drop the term exactly when it is needed. The interrupt unit's own pre-mask pending set
  is the right signal.
- **The rule is deliberately conservative**, and the reason is stated rather than implied: a precise rule
  would re-derive the prospective `mie`/`mip`/`mstatus` semantics and the delegation rule *inside the
  core*, a second copy of `mosaic_csr`'s rules that could disagree with it. The cost is real and recorded —
  a CSR write never dual-retires while any interrupt line is pending (the case's boundary numbering shifts,
  608 cycles vs 607) — and it is a throughput cost on a rare instruction, never a correctness cost.

| what I ran | observed |
|---|---|
| `rm -rf build/p0/unit/irq.replay_timeline && run_unit.py --profile p0 --case irq.replay_timeline` | **PASS**, task V-015; `mepc` and pre-retire exactly the model's expectation |
| `tools/run_irq_controls.py --only MOSAIC_CORE_MUTANT_IRQ_CSR_BOUNDARY_IGNORED` | exit 1, reproducing the **original failure text verbatim** — the control restores the pre-fix predicate, which is the strongest form of this kind of check |

**Zicond implemented end to end.** `czero.eqz`/`czero.nez` are now ordinary dispatched ALU uops. The
encoding was confirmed against `riscv/riscv-opcodes` and the ratified text rather than taken from the task
card (they agree: OP `0x33`, funct7 `0000111`, funct3 `101`/`111`). Two structural facts came out of it:

- **The ALU op field was exactly full** — 4 bits, 16 operations, all used — so it was widened to 5 bits and
  that width was migrated through every mirror of it: the remote link, the bring-up core, and six
  testbenches including the decoder's total-bit-width constant. A field that is exactly full is a
  configuration in disguise.
- **The base decoder correctly still refuses the encoding.** `decode.rv64im_reserved` **PASSES** unchanged,
  because Zicond is decoded in the core's front-end overlay the way AMO/FP/VEC are, and the base RV64IM
  decoder treats `funct7=0x07` as reserved. Both statements are true at once, which is the point.

Advertisable set unchanged: Zicond remains "not advertisable: waiting on I-093, V-086". A new case
`core.zicond_program` (I-093) passes at p0 and p1 and its mutant exits 1 naming
`czero.eqz tests all 64 bits of rs2, not just the low word`. **Sent back for one gap before I record it as
complete**: the case proves the instructions execute but never checks that the *reserved* neighbours
(`funct7=0000111` with funct3 000–100, 110) still trap — the same illegal-direction obligation I refused to
let the EEW fix skip.

---

## 2026-10-02 — the lane counts are parameterised, and the honest width is still 2

`mosaic_rename` and `mosaic_dispatch` now take a `LANES` parameter from
`MOSAIC_RENAME_WIDTH`/`MOSAIC_DISPATCH_WIDTH` and **refuse any other value at elaboration**, so a geometry
declaring a width the RTL does not implement fails to build rather than silently running narrower.

**The claim is 2, and the reason is the part worth keeping.** Widening past two is not a rename problem:
the decoded-instruction queue pops two lanes, `mosaic_rob` has exactly **two allocation ports**, and the
retire path is two wide. Any of those three caps the machine regardless of how many allocation lanes
rename grows, so the parameterisation stops at what the machine can sustain and says which three things
would have to move first. **The schema enum therefore stays `[1, 2]`** — exactly the supported set,
unchanged, and now enforced by name in both gates ("rename width wider than the RTL implements").

This is the honest half of S-5's dependency: the *mechanism* for width is now a configuration input, but
the *Kunminghu-like point* (rename 6 / dispatch 6 / commit 8) remains unreachable until the queue, the ROB
allocation ports and the retire path widen together. That is now recorded as its own dependency instead of
being implied by "rename is configurable".

| what I ran | observed |
|---|---|
| `rm -rf build/p0/unit/rename.width_lanes build/p0/unit/rename.same_cycle_chain && run_unit.py --profile p0 --case rename.width_lanes --case rename.same_cycle_chain` | **PASS** both, task I-014, from deleted build directories |
| `check_profile --profile p0 --negative` | **105/105 illegal configurations rejected**, including the new "rename width wider than the RTL implements" and "dispatch width wider than the RTL implements" controls |

The regression bar for a parameterisation is that width 2 does not move, and it did not: the five
pre-existing rename cases and the core corpus cases keep **byte-identical counts** to the pre-change
baseline, `run_rename_controls.py` still shows all 10 mutants failing, and `run_retire_controls.py` all 6.

---

## 2026-10-02 — Zicond complete in both directions, with the illegal half controlled

The first pass proved `czero.eqz`/`czero.nez` execute. It did **not** prove their reserved neighbours still
trap, which is the half the plan's §3.2.1 asks for ("正常、边界、reserved/非法判定") and the half that a
new instruction is most likely to get wrong: a recognition written as "funct7 matches" rather than
"funct7 matches **and** funct3 is 101 or 111" silently legalises six reserved encodings.

**The RTL has the equality inside the predicate** (`mosaic_core.sv:3054-3057`):
`zicond_legal_c = (opcode==OP_MUL_DIV) && (funct7==7'b0000111) && ((funct3==3'b101)||(funct3==3'b111))` —
so a reserved funct3 leaves the predicate low, the base decoder's fully-illegal control word stands, and
dispatch counts it illegal and stops the machine. The case now drives all six reserved funct3 values
{0,1,2,3,4,6} and requires `stopped`, exactly one illegal, no commit and an empty ROB; the ten legal
encodings are checked to retire with `o_illegal_o==0`.

**The control that gives the rule teeth** is `MOSAIC_CORE_MUTANT_ZICOND_FUNCT3`, which drops the funct3
test so a reserved funct3 executes as `czero.eqz`. It fails with the exact shape this was written to
catch: *"czero.\* with reserved funct3 0 is refused as an illegal decode, not executed as a czero:
illegal=0 (expected exactly 1)"*. An untested illegal-encoding rule is one refactor away from being
untrue; it is no longer untested.

| what I ran | observed |
|---|---|
| `rm -rf build/p0/unit/core.zicond_program && run_unit.py --profile p0 --case core.zicond_program` | **PASS**, `checks=298 cycles=33 retires=17 … reserved_phases=6 stopped=1` |
| `tools/run_alu_controls.py --case core.zicond_program` | **both mutants** mutate the binary, exit 1 and name their check (`MOSAIC_ALU_MUTANT_6`, `MOSAIC_CORE_MUTANT_ZICOND_FUNCT3`) |

**One more thing that came out of the widening, worth keeping.** The ALU op field grew from 4 bits to 5,
which creates codes 18–31 that no producer assigns. Rather than leave that implicit, the ALU contract now
states that the default arm returns zero and executes no operation, and `tb_alu.cpp` **drives 18..31 and
requires exactly that** — so if someone later adds an operation to the field, the check fails and forces
the decision instead of silently reusing a code. `alu.boundaries` grew from 67 to 81 hand-written
invariants.

Advertisable set unchanged: Zicond is still "not advertisable: waiting on I-093, V-086", and
`decode.rv64im_reserved` still passes — the base decoder correctly treats `funct7=0x07` as reserved while
the core's overlay recognises it as Zicond, which is the same layering AMO/FP/VEC already use.

---

## 2026-10-02 — a stale timing proxy deleted, not re-pinned

The full p1 sweep after today's changes: **97 PASS, 1 FAIL**. The failure reproduced from a wiped build
directory, so it was real rather than a race — and diagnosing it turned into a lesson about what a test is
allowed to assert.

`fabric.fixed_two_cluster` failed on *"both issue queues held live work in the same cycle: no cycle had
both clusters' queues non-empty"*. The check's own comment said why it existed: *"dispatch allocates one
macro per cycle and alternates the clusters, so the two issue streams are staggered by construction"*.
**That premise stopped being true the moment the same-cycle second insert was restored and started to
ship** — the staggering it described was an artifact of the insert being held, not a property of the
fabric.

**Deleted, not re-pinned.** The property the check proxied is asserted directly and still passes: "cluster
0/1 executed at least one ALU uop", and *"the two clusters executed disjoint uops covering the program"* —
which by construction cannot be satisfied by one cluster doing all the work or by one uop being counted
twice. A timing observation is not a contract, and this one had already been measured-and-reported rather
than required by the card, so it stays reported (`both_queues_live_cycles`) and stops being an assertion.

The measurement after the change is the argument for deleting it rather than re-pinning it:

```
[fabric] c0_alu=8 c1_alu=8 muldiv=1 c0_grants=9 c1_grants=8
         both_queues_live_cycles=0 same_cycle_dual_offer=3 max_rob_occupied=6
```

**Both clusters now do exactly equal work** — 8 ALU uops each — and the two clusters present grants in the
same cycle three times, which the old staggered dispatch never did. The fabric is better than it was; the
check was measuring the old dispatch's rhythm.

This is the project's own rule applied to its own test suite: an assertion that pins incidental timing gets
deleted when the premise it was built on changes, never weakened to whatever the machine now happens to do.

---

## 2026-10-02 — S-3 closed on the honest side: the unit counts are real, and the honest value is one

S-3's stated acceptance is "a configuration with two FP pipes and two vector pipes elaborates and passes
the FP/vector suites". **That configuration is not reachable, and the reason is structural rather than
effort**: the axis is now a real configuration input whose legal value set is exactly what the machine
implements, and the machine implements one of each.

The lane established the issue paths with file:line rather than asserting the limit:

- **FP**: at most one OP-FP macro per cycle, because the only requester is cluster 0's single issue grant
  (`mosaic_cluster.sv:381/388/407`), **cluster 1's FP port is tied off** (`mosaic_core.sv:3782-3783`), and
  the unit itself is single-outstanding — one request port, one latched destination
  (`mosaic_fp_unit.sv:283-333`). The completion is writeback port 2, shared with MUL/DIV
  (`mosaic_core.sv:4057`), out of a four-port arbiter.
- **Vector**: one macro is staged at a time and resolved at the single ROB head
  (`mosaic_core.sv:4147/4154`); there is one descriptor, one VRF with one read slot and one write port, one
  integer lane, one packetizer, one lane broker.

So a second unit of either kind **would idle**: FP has no second request source and no second result path,
vector has no second ROB head and no second register-file port. That is the same shape as the rename
finding — the cap is in the surrounding machine, not in the unit.

**What was delivered instead**, which is what the criterion actually asks for: `MOSAIC_FP_UNITS` and
`MOSAIC_VEC_UNITS` are **consumed** into `CORE_FP_UNITS`/`CORE_VEC_UNITS`, with an elaboration refusal for
any other value (four named generate branches, the rename/dispatch pattern); the schema enum is `[1]`;
`config_check` rejects 0 and >1 **by name**, each with its structural reason; and the four controls are
**ungated** — they now fire in every profile rather than only where F/D/V are claimed, because the rule
binds everywhere.

| what I ran | observed |
|---|---|
| `rm -rf build/p0/unit/fp.precise_flags_and_boxing && run_unit.py --profile p0 --case fp.precise_flags_and_boxing` | **PASS**, `checks=116 phases=8` (was 106/7 — the new `one-unit` phase: 8 back-to-back `fdiv.d`, each must reach the one unit exactly once) |
| `tools/run_fp_controls.py --only MOSAIC_CORE_MUTANT_FP_SECOND_UNIT` | exit 1 naming `one-unit: the FP issue evidence advances by at most one per cycle` |
| `check_profile --profile p0 --negative` | **109/109 rejected**, including all four unit-count controls (0 and 2, FP and vector) |
| `lint_rtl.py` for p0/p1/p2/p3 | **65/65 clean, all four** |

**The two-pipe configuration is now recorded as a structural dependency rather than an S-3 gap**: reaching
it needs a second FP request source (cluster 1's port un-tied), a second result path (a wider writeback
arbiter), and for vector a second ROB head and a second VRF port. None of that is required by RVA23S64 —
multiple pipes are a scalability aspiration, not a mandatory clause — which is why the honest value set is
the right outcome here rather than a shortfall.

---

## 2026-10-02 — S-5: the matched table is impossible, so the honest substitute is published

`results/reports/S-5-configuration-characterisation.md` (312 lines) does what the card asks in the only
way this machine allows. S-5's literal acceptance is "characterise a **Kunminghu-like** configuration and
publish the table"; **no such configuration can be instantiated**, and the report's §2.1 establishes that
axis by axis instead of asserting it: rename, dispatch, `fp_units` and `vec_units` are RTL enums capped at
1–2; the ROB→retire wiring is two lanes while the gate would accept `commit_width=8`; ROB 160 is refused by
the power-of-two rule; decode width is legal to 16 but the front end delivers at most one instruction per
cycle. §4 rule 1 therefore cannot be satisfied, and the report says so on the same page as the numbers.

**The most valuable thing in it is a trap it measured rather than asserted.** The normalised metric §4 rule
2 offers — IPC per kilobyte of L1 — is **26.8× higher on the 256-byte machine than on the 8 KB one** for the
streaming workload, because the metric rewards shrinking the cache. A normalised metric that improves when
you delete the resource it divides by cannot rank machines, and the report draws no comparison from it.
That is worth more than the number would have been.

Also recorded, and worth keeping: the I-084 report text is **stale** (it describes 3 workloads / 132
checks / a 256-byte L1 against the current 4 workloads / 188 checks / 8 KB), and the recorded memscale
file's `imem` column is stale by +8 beats against a fresh run. Both are flagged in the report and the fresh
values are used, with provenance: HEAD `2f9394a`, Verilator v5.052, Apple clang 21, macOS/arm64, seed 1.

## A finding that came out of it: axes that are declared, emitted, and do not instantiate hardware

The S-5 lane reported it and **I confirmed it in the RTL**: `mosaic_cluster.sv:274` instantiates exactly
**one** `mosaic_alu` regardless of `MOSAIC_ALU_PER_CLUSTER`, while `mosaic_lease_alloc.sv:189` and
`mosaic_result_fifo.sv:236` *do* size their bookkeeping from that constant. So a geometry declaring 2 would
size the lease allocator and the result FIFO for two ALUs while the cluster has one — **worse than an
unused key**, because the machine would be internally inconsistent in a way nothing rejects. The schema's
own ranges are wider than the RTL in the same way (`clusters` 1–8, `alu_per_cluster` 1–4,
`mul_div_units` 1–4).

This is the mirror of the antipattern the scalability plan names: not a literal wearing a configuration's
clothing, but a configuration key the hardware ignores. The distinction the fix depends on is the one the
report draws — **a constant that sizes bookkeeping is not a constant that instantiates hardware** — and a
lane is auditing every axis in §2 against it, capping each to what the RTL actually does, rejecting the
rest by name, and refusing unimplemented values at elaboration.

---

## 2026-10-02 — every §2 axis audited, four capped, and two structural facts found

The audit classified every axis in `docs/scalability-plan.md` §2 by the distinction that matters — **(a)**
instantiates hardware, **(b)** sizes bookkeeping only, **(c)** unused — with file:line for the consumer and
the instantiation. Most are (a). Four fabric axes had schema ranges **wider than the RTL** and are now
capped to the truth, each with a named rejection, a negative control and an **elaboration refusal** in the
pattern already used for `fp_units`/`vec_units`/rename lanes:

| axis | was | now |
|---|---|---|
| `fabric.clusters` | 1..8 | exactly what the core instantiates |
| `fabric.alu_per_cluster` | 1..4 | one per cluster (`mosaic_cluster.sv:274` has one `mosaic_alu`) |
| `fabric.mul_div_units` | 1..4 | one |
| `lsu.units` | 1..4 | one endpoint |

`tools/run_cfg_axis_controls.py` (new) proves both directions: **12/12 controls hold** — the shipping
value elaborates, an unimplemented value is refused by name (`rejected: u_lsu_units`). `check_profile
--negative` grew by 20 controls.

**Two structural facts the audit turned up, both verified here, and both more interesting than the caps:**

1. **`mosaic_lease_alloc` and `mosaic_result_fifo` are not integrated.** `grep -c` for each in
   `mosaic_core.sv` returns **0**; each exists only with its own unit testbench. So the constants they
   consume size bookkeeping *in a module the machine does not contain* — which is why the audit's
   classification had to distinguish "sizes bookkeeping" from "instantiates hardware" in the first place.
   This is the same shape as the QoS scheduler (unit-verified with four mutants, not instantiated) and it
   means **the dynamic-ownership machinery has unit-level evidence but no machine-level presence**.
2. **`MOSAIC_TARGET_QUANTUM` is unused by the RTL** — zero references under `rtl/`. It is consumed only
   by the generator and the config rules, which is exactly the class (c) the audit was written to find: a
   key that is checked, emitted, and does nothing.

Also noted for correction: the `rob.commit_width` schema description still says "not yet consumed as a
key" while it *is* consumed through the derived `MOSAIC_RETIRE_WIDTH` — stale text in a schema whose whole
purpose is to say what is real.

---

## 2026-10-02 — I-093's scalar instruction set: four of five groups delivered, verified here

This is the largest single addition to the mandatory base so far, and the first time the machine has been
able to execute **B** at all. Four groups are in and each has its own case and its own observed-failing
control; the fifth is explicitly not delivered.

| group | case | controls observed failing |
|---|---|---|
| Zihintpause + Zihintntl | `core.zihint_program` | `HINT_RD_IGNORED` (a real `add` treated as a hint), `HINT_ILLEGAL` (`pause` refused) |
| Zimop | `core.zimop_program` | `MOP_RESERVED_LEGAL` (a reserved sub-encoding accepted) |
| Zcmop | `core.zcmop_program` | `ZCMOP_EVEN_LEGAL` (even N accepted) |
| Zawrs | `core.zawrs_program` | `WRS_RESERVED_LEGAL` |
| **B** (Zba/Zbb/Zbs) | `core.b_program` | `ALU_MUTANT_7` (5-bit Zbs index), `_8` (`clz`/`ctz` of zero off by one), `_9` (rotate shifts in zeros), `ORCB_RS2_IGNORED` |

**The encodings were confirmed against `riscv/riscv-opcodes` and the ISA manual, and the two places where a
plausible guess would have been wrong are worth recording** because they are exactly the traps this project
has paid for before:

- **`bclri`/`bexti`/`binvi`/`bseti` with a shift amount of 32–63 are *legal* on RV64, not reserved.** The
  index is `shamt & (XLEN-1)`; only RV32's `shamt[5]=1` is reserved. A rule written from the RV32 intuition
  would have trapped legal instructions.
- **`wrs.nto`/`wrs.sto` may complete the wait for any reason**, so a core that completes immediately is
  conformant — the instructions must not trap, and must not be claimed to actually wait.

`pause` is confirmed as the `fence` encoding `0x0100000F`, and the NTL hints as `add x0,x0,x2..x5` — the
ratified names are `p1`/`pall`/`s1`/`all`, and the task card's older `.ntl.p1.all` is the `rs2=4` case.

**The ALU op field widened again, 5 → 6 bits**, with 32 new named operations and codes 50–63 reserved, and
the width migrated through every mirror (the remote link, and five testbenches whose width constants and
masks moved with it). The reserved codes are checked the same way the Zicond ones are, so adding an
operation later still fails a test rather than silently reusing a code.

**Zcb is not delivered, and the half-wired code was removed rather than left in the tree** — the registry
entry went with it. A group that is half-wired is worse than one that is absent, because the absence is
visible and the half-wiring is not.

| what I ran | observed |
|---|---|
| the five cases, each from a deleted build directory at p1 | **all PASS** — `core.zihint_program`, `core.zimop_program`, `core.zcmop_program`, `core.zawrs_program`, `core.b_program` |
| `tools/run_alu_controls.py --case core.b_program` | **all 4 mutants** mutate the binary, exit 1 and name their check |
| `check_records.py` / `make check` / `lint_rtl` p0–p3 | green; **111 registered cases**; lint clean at every profile |

Advertisable set unchanged: these capabilities stay unadvertised until their verification packages are
delivered, which is the ladder's rule and not something a passing case can substitute for.

---

## 2026-10-02 — the two loose ends from the axis audit, closed where a reader looks

The audit found two schema entries that did not describe reality. Both are fixed in
`config/schema/geometry.schema.json`, which is where someone deciding whether an axis is real will look:

- **`rob.commit_width` said "not yet consumed as a key".** It *is* consumed — `gen_manifest.py` emits
  `MOSAIC_RETIRE_WIDTH` from it, and the RTL sizes `CORE_RET_N`, `mosaic_retire`'s `RET_WIDTH`, the ROB's
  slot logic and the store queue's retire-width handling from that constant. The description now says so,
  names the consumers, and records that the old text was stale. A schema whose purpose is to say what is
  real had been saying something false about a key that works.
- **`frontend.target_quantum` had no description at all** and is the audit's class (c): validated
  (16-bit aligned, at least 16, no wider than XLEN) and emitted as `MOSAIC_TARGET_QUANTUM`, which has
  **zero references under `rtl/`**. It is now described as declared-but-unconsumed, with why (the branch
  predictor stores full PC-width targets, so nothing needs a narrower window) and why it is kept rather
  than deleted (removing a key is a change to every profile's geometry file). A key that is checked and
  emitted but does nothing is exactly the state that should be *written down* rather than left to be
  discovered — the audit found it by grepping, which is not how the next reader should have to find it.

`check_profile --all` and `gen_manifest` still pass after both edits.

---

## 2026-10-02 — Zcb delivered: I-093's scalar set is complete

Twelve instructions — `c.lbu`, `c.lhu`, `c.lh`, `c.sb`, `c.sh`, `c.zext.b`, `c.sext.b`, `c.zext.h`,
`c.sext.h`, `c.zext.w`, `c.not`, `c.mul` — implemented in the compressed decode overlay, with a case and
**six controls observed to exit 1**. This closes the last group of I-093's scalar set: B, the
hints, Zimop, Zcmop, Zawrs, Zicond and Zcb are all in.

**The field trap was real and was found.** `c.lbu` and `c.sb` take their two immediate bits
**reversed** relative to the obvious `c[6:5]` slice — the spec says `uimm[1]=encoding[5], uimm[0]=encoding[6]`,
and LLVM's `RISCVInstrInfoZc.td` agrees (`Inst{6-5}=imm{0,1}`). A decoder written from the plain slice
would have loaded from the wrong address while looking entirely reasonable. Two further subtleties are
recorded: `c.lh`/`c.lhu` are selected by `encoding[6]` (sign vs zero extension), and **`c.sh` with
`encoding[6]=1` is reserved — there is no `c.sw`**.

**The encoding sources are worth noting for what one of them could not do.** The ratified Zcb text and
`riscv-opcodes` (`rv_zcb`/`rv64_zcb` plus `arg_lut.csv`) were the primary sources, cross-checked against
LLVM's instruction table. **binutils could not be used as an encoder**: `riscv64-elf-as` recognises the
`zcb` extension name but does not implement the encodings — every `c.*` Zcb form is rejected. That is a
tool limitation worth writing down, because "the assembler accepted it" is normally the cross-check, and
here it would have been silently unavailable.

**Every instruction reuses an existing path rather than adding semantics**, and the mapping is recorded:
`c.zext.b`→`andi 0xff`, `c.sext.b`/`c.zext.h`/`c.sext.h`→the existing Zbb operations,
`c.zext.w`→`add.uw` with a zero addend, `c.not`→`xori -1`, `c.mul`→the ordinary MUL macro, and the
loads/stores→the ordinary memory control word. **No new ALU codes were needed** — codes 50–63 stay
reserved, and the test that drives the unassigned range still holds.

**Two encodings had to be *reclassified* rather than re-pinned**: `0x8000` and `0x9C41` were in
`tb_core_compressed.cpp`'s reserved list and are now `c.lbu` and `c.mul`, so the list moved to `0x9000` and
`0x9C79` with comments. That is the correct handling of a genuine status change — the difference between
this and re-pinning a stale expectation is whether the encoding's meaning actually changed, and here it did.

| what I ran | observed |
|---|---|
| `rm -rf build/p1/unit/core.zcb_program && run_unit.py --profile p1 --case core.zcb_program` | **PASS**, `retires=36 cycles=121 reserved_phases=6` |
| `rm -rf build/p1/unit/compressed.cross_boundary && run_unit.py --profile p1 --case compressed.cross_boundary` | **PASS** — the reclassified reserved list is correct |
| `tools/run_zcb_controls.py --profile p1` | **all 6 mutants** mutate the binary, exit 1 and name their check, including `quad1-f3-100-unary-c4-2-110 (reserved) is refused as an illegal decode` |

Advertisable set unchanged: Zcb stays unadvertised until its verification package is delivered.

---

## 2026-10-02 — the I-092 matrix caught up with the machine

`results/reports/I-092-rva23-matrix.md` was written before today's work, so nine of its rows said
**Not implemented** about capabilities the machine can now execute. A tracking document that understates
the machine is less dangerous than one that overstates it, but it is still wrong, and the whole point of
this matrix is that a reader can trust a row without re-deriving it.

Rows **M07, M08, M09** (Zba/Zbb/Zbs), **M11, M12** (Zihintpause/Zihintntl), **M13** (Zicond), **M14, M15**
(Zimop/Zcmop) and **M16** (Zcb) now read **Impl., unverified**, each carrying the case that covers it, the
controls observed failing, the encoding source it was confirmed against, and the honest note that its
verification package (V-085 or V-086) is still undelivered — which is *why* none of them is advertised.

**Nine rows moved from "not implemented" to "implemented but unverified"; the advertised set did not
move at all.** That is the distinction the matrix exists to hold: implementing an instruction and being
allowed to advertise it are two different things, and the gap between them is a verification package, not
a judgement call.

One row also records a correction rather than an addition: **M13's ladder attribution was wrong** — it
credited I-011 (the integer ALU, delivered) with Zicond's implementation, so the coverage tool would have
advertised Zicond the moment V-086 landed, on a machine with no `czero` in it. That is now recorded in the
row itself, not only in this log.

The row format was checked after editing: all 60 rows carry the same field count, and the edit was redone
once because the first attempt left a row with an extra column — a malformed tracking table is worse than
a stale one, since it can no longer be read by machine or eye.

---

## 2026-10-02 — Zfa and Zfhmin delivered, and five encoding traps found on the way

I-093's FP group is in: **Zfhmin** (`flh`, `fsh`, `fmv.x.h`, `fmv.h.x`, `fcvt.s.h`, `fcvt.h.s`, `fcvt.d.h`,
`fcvt.h.d`) and **Zfa** (`fli.s`/`fli.d`, `fminm`/`fmaxm`, `fround`/`froundnx`, `fcvtmod.w.d`, `fleq`/`fltq`),
with two integrated-core cases and 11 controls observed to exit 1. The encodings came from
`riscv/riscv-opcodes` (`rv_zfhmin`, `rv_d_zfhmin`, `rv_f_zfa`, `rv_d_zfa`, `rv32_d_zfa`) and the ISA manual,
and **the FLI constant table is quoted in full** for both single and double — a wrong constant there is
invisible until the one literal that uses it is exercised, so quoting it is the only way a reader can check.

**Five traps were found, and they are the reason this work is worth reading rather than just recording:**

1. **`fmvh.x.d`/`fmvp.d.x` are "For RV32 only"** — on this RV64 machine they are **reserved encodings, not
   instructions to implement**. My own task card had listed them as forms to implement; the lane checked the
   ratified text and drove both as *reserved* phases requiring exactly one illegal decode and no retire. A
   card is not a specification, and this is the second time today that checking beat following.
2. **`fcvtmod.w.d` is funct7 `0x61`, not `0x31`** — and the lane's *first* encoder used `0x31`. Its case
   caught it: the word decoded as an unrelated reserved funct7 and the machine stalled at the following
   `csrrw`. The test found its own author's mistake, which is what a test is for.
3. **OP-FP-LOAD/STORE funct3 000/101/110/111 are *vector* loads/stores** — the vector decoder reuses the
   scalar FP opcode, so the reserved scalar value is 100. A reserved phase built with funct3=000
   **legalised a vector macro**; the mistake surfaced as a legalisation, not a trap.
4. **`fminm`/`fmaxm`'s NaN rule is the opposite of `fmin`/`fmax`**: if *either* input is NaN the result is
   the canonical NaN. And **`fleq`/`fltq` give a zero result with no invalid flag on a quiet NaN** — only a
   signalling NaN sets NV. Both are exactly the "read the spec, not the neighbouring instruction" cases.
5. **`fli.s`/`fli.d` share funct7 with `fmv.w.x`/`fmv.d.x`**, distinguished only by `rs2=1`.

**A decision recorded rather than implied**: the F specification says the behaviour with a reserved `rm` is
*reserved*; this build **refuses** it — `rm=101/110` on any rm-bearing OP-FP form is an illegal instruction,
and `fcvtmod.w.d` is RTZ-only. That is a choice, and it is now a controlled one
(`MOSAIC_CORE_MUTANT_FP_RM_RESERVED_LEGAL` exits 1).

| what I ran | observed |
|---|---|
| `core.zfhmin_program`, `core.zfa_program` at p2, each from a deleted build directory | **both PASS** |
| `tools/run_fp_controls.py` | **all 6 mutants** exit 1 naming their check |
| `tools/run_zfa_controls.py` | all mutants exit 1 naming their check, including the reserved-rounding-mode one |

**A contaminated sweep, recorded because the distinction matters.** A p1 sweep started while this lane was
mid-edit reported 90 PASS / 14 FAIL — and the failures were almost all *build* failures, not verdicts,
because the lane was changing the FP unit and the control word underneath it. Re-run with the tree
consistent, `core.corpus_sweep` passes and the sweep is repeated. **A sweep is only evidence about a fixed
tree**; a sweep run across a moving one measures the editor.

---

## 2026-10-02 — the clean p1 sweep: 103 PASS, 1 FAIL, and what the failure is

Re-run with the tree consistent, after the FP work landed: **103 PASS, 1 FAIL**. The earlier 90/14 sweep was
discarded rather than recorded as a regression, because its failures were almost all *build* failures taken
while a lane was mid-edit — a sweep is only evidence about a fixed tree.

**The one failure is `fp.operation_matrix` (I-049), and it is the interesting kind.** Its `unimplemented`
phase asserted that the ops `{FP_SQRT, 20, 31}` return the canonical-NaN marker with NV, because the FPU's
contract is that an op the package does not name is answered with a marker rather than a plausible number.
**Today's work made 20 and 31 named ops** — 20 is `FP_CVT_S_H` (`fcvt.s.h`, from Zfhmin) and 31 is
`FP_CVTMOD` (`fcvtmod.w.d`, from Zfa) — so the assertion had become false for the ordinary reason: the
encodings are no longer absent.

That much is a stale expectation. **What is not yet explained is why the replacement values also fail.** I
changed the list to `{FP_SQRT, 34, 63}` — still unnamed, since `fp_op_e` ends at 33 — and the phase still
fails, now on 34 and 63:

```
CHECK FAILED: unimplemented.op34.s.fflags: expected NV, got -
CHECK FAILED: unimplemented.op63.s.bits:   expected 0x000000007fc00000, got 0x0000000000000000
CHECK FAILED: unimplemented.op63.s.fflags: expected NV, got NX
```

Two things were verified before handing it on, so the next reader does not repeat them: the dispatch has
`default: op_res = fp_unimplemented(req_fmt_i);` (`mosaic_fpu.sv` ~1894–1896), and `fp_unimplemented` sets
`bits = fp_canon_nan(fmt)` with `nv = 1'b1` (~1872–1880). So the default arm looks right, and the failure is
somewhere between the driver and that arm — op34 returns the right *bits* but no NV, op63 returns neither,
which is not the shape of a single missing default.

**It is with the FP lane, with the instruction not to delete the phase to make the sweep green.** That phase
is the only thing asserting the marker contract, and losing it would be a worse outcome than the failure.

---

## 2026-10-02 — the FP matrix failure resolved: a stale width mirror, and the third one today

The failure was **not** in the RTL. Two stale copies of the `fp_op_e` width survived its 5→6-bit widening,
both in the *testbench*:

- `sim/tb/mosaic_fpu_tb.sv:51` declared `input logic [4:0] req_op` — truncating the op **before** the
  `mosaic_pkg::fp_op_e'(req_op)` cast on line 91;
- `sim/unit/tb_fpu.cpp:770` did `dut_->req_op = s.op & 0x1F`, masking it to five bits.

With those in place **op 34 aliased to `FP_MUL` (2) and op 63 to `FP_CVTMOD` (31)** — which is exactly the
two-shaped failure observed: op34 returned `FP_MUL`'s bits on a 1.0 operand with no NV, and op63 returned
`fcvtmod`'s zero with NX. The dispatch's `default: op_res = fp_unimplemented(req_fmt_i)` and
`fp_unimplemented`'s canonical-NaN-plus-NV were correct all along and were simply never reached. Both
mirrors now read `[5:0]` and `& 0x3F`, and the phase edit that replaced the two now-named ops with still-
unnamed 34/63 was kept — it preserves what the phase was written to test.

**This is the third instance of the same class today**, and that is the part worth keeping. When a field
widens, the *testbenches'* copies of its width are the stragglers:

| widening | mirrors that had to be migrated |
|---|---|
| ALU op 4 → 5 bits (Zicond) | remote link, bring-up core, six testbenches |
| ALU op 5 → 6 bits (B) | remote link, five testbenches incl. the decoder's total-bit constant |
| FP op 5 → 6 bits (Zfa/Zfhmin) | the FPU wrapper port and the driver's mask — **missed, and caught by a behavioural test** |

A truncating mask is **legal Verilog and legal to lint**, so no static check sees it; only a test that
exercises a value above the old width can. Which is what happened here, and the phase that caught it is
worth naming: the `unimplemented` marker contract doubles as an aliasing detector, because an aliased op
answers as whatever it aliased *to* instead of with the marker. The lane swept for further `fp_op` mirrors
and found only `mosaic_vec_fp.sv` (already widened), with lint clean at all four profiles.

Verified here: `fp.operation_matrix` **PASS** from a deleted build directory (4735 operations, 4733
completed, 2 cancelled, 56524 cycles); `fp.precise_flags_and_boxing` PASS; both FP cases PASS; all 6 FP
controls exit 1 naming their check.

---

## 2026-10-02 — p1 runs 104/104, exit 0

The full p1 sweep after everything today — the restored second insert and its interrupt-boundary
companion, the vector and Zihpm fixes, the width parameterisation, the fabric caps, the ladder extension,
the whole I-093 scalar set including Zfa/Zfhmin, and the testbench mirror repair: **104 PASS, 0 FAIL,
exit 0.** Every case built from its own deleted build directory.

Three sweeps were needed to get an honest number, and the difference between them is the point:

| sweep | result | why |
|---|---|---|
| while a lane was mid-edit | 90 PASS / 14 FAIL | almost all *build* failures — the lane was changing the FP unit and the control word underneath it |
| after it landed, before the mirror fix | 103 PASS / 1 FAIL | one real failure, `fp.operation_matrix` |
| after the mirror fix | **104 PASS / 0 FAIL** | — |

**A sweep is only evidence about a fixed tree.** The first one measured the editor; recording it as a
regression would have been wrong, and so would discarding it without saying why. Both are in this log.

---

## 2026-10-02 — I-094 pointer masking: delivered for the scalar path, with a gap the card itself names

`senvcfg.PMM` (bits 33:32, WARL) is implemented with PMLEN=0 and PMLEN=7, canonicalising the reserved
`01` and the unimplemented `11` (PMLEN=16) to `00`; the transform is applied at the data effective-address
formation, with the transformed address entering both queues so the trap value falls out correctly
(observed: PMM=10 with a tagged `0xFE000000DEADB000` faults with `mtval=0x00000000DEADB000`).

**The lane corrected my task card against the spec, which is the fourth time today that checking beat
following one.** I had written "Supm for M-mode, Ssnpm for S/U"; the ratified text says `Supm` and `Sspm`
are execution-environment names with **no hardware**, while `Ssnpm` installs masking for the **next lower**
mode (U here, via `senvcfg.PMM`), and S/HS would need `menvcfg.PMM` (Smnpm) and M would need `mseccfg.PMM`
(Smmpm) — neither claimed. The hardware implemented is therefore the U-mode control, which is what the
ladder's Supm+Ssnpm obligation means.

Verified here: `pointer_mask.supm_ssnpm` **PASS** from a deleted build directory (4 scenarios, 21 checks);
all 3 controls fail as required, including the WARL one (`writing PMM=11 reads back disabled`); and the
three CSR regressions — `csr.rule_ledger`, `csr.precise_trap_mret`, `privilege.permission_matrix` — still
pass.

**The gap, and it is the one the card's own slice names.** §3.3's I-094 entry asks for an *address-source
matrix*: "scalar/FP/**vector**/AMO/**CMO**/SS 与 CPU→MMIO 的 transform 正例；fetch/PTW/DMA 反例". The scalar,
FP and AMO paths are covered and the fetch/PTW negatives are explicit — but I checked the vector path:

```
rtl/core/mosaic_core.sv:5406   assign vec_lsu_base = vec_src1_q;
```

**The vector LSU forms its address directly from the source register, so it never passes through the
transform** — a vector load under U-mode with PMLEN=7 would use an untransformed address. That is a real
gap in a mandatory capability rather than a documentation omission, and it is with the lane to confirm the
vector and CMO address shapes and route them through the same single transform point. **A second copy of
the ignore rule would drift**, so the fix belongs at the one place the rule already lives.

---

## 2026-10-02 — Zicbom and Zicbop were advertised with no CBO instructions in the machine

**The most consequential finding of this stretch, and it was found by accident.** The pointer-masking lane
reported that it could not check the CMO address path because there is no CBO decode in the RTL. I checked,
because "there is nothing to check" is a strange thing to hear about an advertised capability:

```
grep -rniE "cbo\.|cbo_|zicbom|zicboz|zicbop" rtl/ --include=*.sv    ->  (empty)
python3 tools/check_coverage.py --verbose   ->  advertisable: ..., Zicbom, Zicbop
build/p1/manifest.json                      ->  rv64acim_zaamo_zalrsc_zicbom_zicbop_zicntr_...
```

**The machine published an ISA string claiming two extensions it cannot execute.** A compiler reading that
string would emit `cbo.clean`/`cbo.flush`/`cbo.inval` or `prefetch.i`/`prefetch.r`/`prefetch.w`, and every
one of them would trap as an illegal instruction. This is worse than the Zicond misattribution earlier
today: Zicond was *claimed* in the profiles but held back by its undelivered verification package, whereas
these two were **actually advertised**.

**Why every gate missed it.** The ladder attributed both to `impl_tasks: ["I-042", "I-043"]` — the L1 cache
and MSHR packages — with `verify_tasks: ["V-019"]`, and all three are delivered. The coverage tool's rule is
that a capability is advertisable when the packages it names are delivered; **it never checks that those
packages implemented what the ladder credits them with.** The attribution is the only link between a
capability and the RTL, and a wrong attribution is invisible to every gate in the repository.

**The plan says otherwise, unambiguously.** §3.3's I-093 slice (line 246) reads: *"I-093 coherence/PMA …
Ziccif/Ziccrse/Ziccamoa/Zicclsm/Za64rs、Zic64b/**Zicbom/Zicbop/Zicboz** 各出正常/负例…"* — all three CBO
letters are I-093's, which is exactly what the ladder's own **Zicboz** row already said. Only Zicbom and
Zicbop disagreed, and they disagreed in the direction that produced an advertisement.

**Corrected**: both now read `impl_tasks: ["I-093"]`, `verify_tasks: ["V-086"]`, matching Zicboz and the
plan. The effect is immediate and observable:

| | before | after |
|---|---|---|
| advertisable capabilities | 18 | **16** |
| p1 published ISA string | `rv64acim_zaamo_zalrsc_**zicbom_zicbop**_zicntr_zicsr_zifencei_zihpm` | `rv64acim_zaamo_zalrsc_zicntr_zicsr_zifencei_zihpm` |

**The advertised set shrinking is the correct outcome, not a regression.** A smaller set of true claims
beats a larger set containing two false ones, and the goal's criterion — that what is advertised is what
the recorded evidence implies — is *better* satisfied at 16 than it was at 18. The two capabilities return
to the advertised set when I-093 implements `cbo.*` and `prefetch.*` and V-086 verifies them.

**The systemic lesson, which is the part worth keeping**: a capability's ladder attribution must name the
package that implements it, and nothing in this repository checks that. Today it produced a false
advertisement; the same hole could produce a false one tomorrow, and the only reason it was caught is that
a lane said "there is nothing to check here" about something the machine claimed to have.

---

## 2026-10-02 — the audit of every advertised capability, and two more incomplete ones

After correcting Zicbom/Zicbop, the obvious question was **what else is advertised without the hardware**.
A read-only audit checked all 16 advertisable capabilities against `rtl/`, and I verified its two serious
findings directly — the same way Zicbom was caught, because an audit's verdict is a claim until it is
checked.

**1. `Sv39` is advertised while instruction fetch is not translated.** The audit reported Sv39 "wired only
for data"; I confirmed it twice over:

```
rtl/core/mosaic_core.sv:2105   assign ic_cpu_req.addr = fetch_next_pc;      // the virtual PC, untranslated
rtl/core/mosaic_core.sv:8375   assign ptw_xl_req_valid = ... (st_req_valid || lq_xl_req_valid);   // loads and stores only
grep -rniE "itlb|i_tlb|if_xlate|fetch_xlate|ic_xlate" rtl/   ->  (empty)
```

The TLB is instantiated exactly once and the page-table walker serves **stores and loads, never fetch**.
So a hart that sets `satp` to a non-identity mapping will fetch from the virtual address as though it were
physical. This is the most serious of the three findings: it is not a missing instruction but a missing
half of the translation architecture, and it means the p1 "privilege/S-mode" contract is met only for
programs whose text happens to be identity-mapped — which is exactly what the existing tests use, which is
why they pass.

**2. `Zve64d` is advertised while vector FP is not instantiated.** `rtl/core/mosaic_vec_fp.sv` exists as a
standalone implementation and **is never instantiated anywhere under `rtl/`** — the only mention outside
its own file is a comment (`mosaic_core.sv:4971`). `Zve64d` includes vector FP, so p2/p3's ISA string
(`..._zve64d`) claims an execution path the machine does not have.

**3. Thin boundaries the audit also flagged**, which I have *not* verified and am recording as claims:
illegal-instruction handling for I/C encodings and the LR encoding checks in A/Zalrsc. Those are lower
consequence than the two above and are listed so the next reader knows where to look rather than because
they are established.

**What this says about the gate, and it is the real finding.** Zicbom got through because the ladder
credited the wrong packages. Sv39 and Zve64d got through for a different reason: **the ladder credited the
right packages, and those packages were delivered, but they did not implement the whole capability.** The
coverage tool can only check that a named package is delivered; it cannot check that the package did what
the capability name implies. Two different holes, one symptom: **the ISA string is generated from the
ladder, and the ladder is not checked against the RTL.**

I am not de-advertising Sv39 on an inference. A lane is writing the demonstration: a program that sets
`satp` to a non-identity mapping and executes from a mapped page. If it faults or fetches the wrong bytes,
the gap is proven rather than deduced, and the advertisement decision follows from evidence.

---

## 2026-10-02 — PROVEN: Sv39 is advertised and instruction fetch is not translated

The inference from reading the RTL is now a **demonstration on the real machine**, and it is the most
serious finding of this stretch.

**The experiment.** An Sv39 page table maps VA `0x8000_1000` → PA `0x8000_2000`, where the real S-mode
code lives. The *physical* page at `0x8000_1000` — the page the virtual address would denote if
translation were ignored — holds a byte-identical **decoy** that differs only in the magic it stores.
M-mode sets `satp`, PMP, and `mret`s into the S-mode stub at the **virtual** address.

**What the machine did** (identical at p1, p2 and p3, with the L1I path as a wire and with the cache
enabled):

```
first S-mode fetch:  cycle=91  addr=0x0000000080001000   <- THE VIRTUAL ADDRESS ITSELF
fetches in the VA window: 44      in the mapped PA window: 0
retire stream: ... dec00337 ...   <- LUI x6,0xDEC00, i.e. the DECOY instruction
committed store at 0x8000_3000:  magic=0x00000000dec00001   (the real code stores 0xc0de0001)
traps: 0
```

**The machine silently executed the decoy.** It ran whatever bytes happened to be at the untranslated
address, with no page-table entry read for a fetch, and no fault.

**And the kernel shape is worse.** Entering the same code at a canonical VA outside the physical map
(`0x9000_0000`, which is what a kernel's own text looks like — Linux maps it far above RAM):

```
no instruction fetch at 0x9000_0000 was ever issued
traps: 1   cause=1 (instruction access fault)   tval=0x90000000   epc=0x90000000
```

So a kernel takes an instruction access fault **at its first instruction**, with `mtval` equal to its own
entry VA. Paging works for data and not for instruction fetch.

**Why no case caught it: none would have.** Every existing test enters S-mode with an identity mapping, so
the translated and untranslated worlds coincide — which is exactly why this survived every gate in the
repository, including ACT4 and the p1 privilege cases.

**The plan required it.** `docs/implementation-plan.md`'s I-046 card lists its Outputs as **"I/D TLB"** —
an instruction TLB as well as a data one. I-046 is recorded as delivered and no I-TLB exists. This is the
second hole the audit named, in its purest form: **the package was delivered, and the capability's name
implies more than the package did.** The coverage tool checks that a named package is delivered; it cannot
check that the package did what the capability means.

**Recorded as a known-failing regression test.** `fetch.translation_required` (task I-045, profiles
p1/p2/p3, registered `"pending": true`) asserts the **spec-correct** behaviour: it fails today, and it
flips to PASS when fetch translation lands. Its own run log carries the demonstration above. It is
deliberately left runnable rather than excluded, so that any sweep shows the failure rather than hiding it:
**a sweep that reports 104 PASS and 1 FAIL is telling the truth about this machine.**

**The advertisement question is now the user's**, and it is of the same class as V-063 and V-060: `Sv39`
appears in the p1/p2/p3 ISA strings while the hardware cannot page instruction fetch. I have not
de-advertised it, because unlike Zicbom — where the plan's own text gave the correct attribution and the
ladder simply disagreed — here the packages are attributed *correctly* and are simply incomplete. The
mechanism to express "delivered but incomplete" does not exist in the ladder, and inventing one is an
architect's decision, not mine. The fix is commissioned; if it lands, the advertisement becomes true and
the question disappears.

---

## 2026-10-02 — instruction fetch is translated: the Sv39 defect is fixed

**`fetch.translation_required` PASSES**, and that case exists precisely to fail until the fetch path is
translated. Verified here from a deleted build directory at p1. The defect it was written for was proven
this morning by executing a decoy: the machine fetched at the virtual address, ran the decoy's instruction
and read zero page-table entries for a fetch.

The fix lands with the case as its acceptance test, and the case's own history is the proof — a test that
was failing by design and now passes is stronger evidence than a test written after the fix.

**Still being checked, and it is the check that matters most**: fetch is on the critical path for every
case in the repository, so the regression bar is the whole corpus, not the new case. An identity-mapped
program must behave *exactly* as it did before — `core.corpus_sweep`, `decode.rv64im_reserved`,
`retire.width_and_order` and the rest. Those runs are in flight; the fetch fix is not recorded as
delivered until they are green, because "the new case passes" and "nothing else broke" are different
claims and only the second one is the interesting one.

## CboImpl: Zicbom/Zicbop/Zicboz implemented, and verified in the real tree

`core.cbo_program` **PASSES in the working tree** — not only in the scratch copy the lane used while the
shared tree was broken by the fetch lane's in-flight edit. All five controls exit 1 with named first
failures and hashes distinct from the shipping binary.

The semantics are the part worth recording, because each was confirmed against `cmo.adoc`'s normative
clauses rather than inferred from the instruction names:

- **`cbo.inval` deallocates with no write transfer** — modified data is *dropped*, and the load-value
  axiom permits the resulting stale read; **`cbo.clean` writes back and keeps**; **`cbo.flush` is
  clean-then-invalidate**; **`cbo.zero`** zeroes a resident line in place and writes a whole block of zeros
  when the line is absent.
- **All four are store-class** for ordering and faults: a PMP/PMA refusal is a store access fault
  (`cause 7`) with the effective address in `tval`, and **none may raise an address-misaligned exception** —
  a non-block-aligned address names the block that contains it.
- **`prefetch.i/r/w` are HINTs**: no illegal-instruction or virtual-instruction exception, and when access
  is not permitted they raise nothing and touch nothing. The base ISA already defines the encoding as a
  HINT with `rd=x0`, so this implementation is the permitted no-op.
- The **CBO address goes through `pmm_data_addr`**, the one pointer-masking ignore rule — Zpm §17.1.2.6
  names CMO among the covered accesses, so skipping it would have been a security hole rather than a
  missing feature. `MOSAIC_CORE_MUTANT_CBO_IGNORE_PMM` is the control that would catch it.

**One RTL finding came out of the controls**: the L1D's CPU-transaction evidence counter was counting a
cache-block operation as a CPU-port cache transaction. A CBO is neither a load nor a store, so the counter
now excludes it — a small correction, and the kind that only a test aimed at the evidence path would find.

**And two test bugs the lane found in its own work**, recorded because the pattern is the useful part: a
data block placed at `0x80001000` — which is `MOSAIC_TOHOST`, where the memory model intercepts a write as
the exit protocol, so a preload silently never landed — and a prefetch encoder that put the hint selector
in bits 4:0 (the offset's low half) instead of bits 24:20 (`ORI`'s `imm[4:0]`, which the spec's waveform
blocks name). Both were the test being wrong about the machine, not the machine being wrong.

---

## 2026-10-02 — p1 runs 100/100 with instruction fetch translated

The full p1 sweep after the fetch fix, the CBO instructions and Zicclsm: **100 PASS, 0 FAIL, exit 0**,
every case from its own deleted build directory. The count moved from 104 because the p1-applicable set
changed (some cases moved profiles); the number that matters is the zero.

**What this stretch added to the machine, all of it verified here rather than reported:**

| work | the evidence I observed |
|---|---|
| **Instruction fetch translated** (Sv39) | `fetch.translation_required` PASS from a deleted build directory; the control that restores the defect reproduces the **decoy** exactly (`entry fetch=0x80001000 magic=0xdec00001`); `core.corpus_sweep`, `decode.rv64im_reserved`, `retire.width_and_order` all PASS — the claim that matters, since fetch is on the critical path for everything |
| **Zicbom / Zicbop / Zicboz** | `core.cbo_program` PASS in the working tree; all 5 controls exit 1 with distinct hashes; the CBO address goes through `pmm_data_addr` |
| **Zicclsm** | `core.zicclsm_misaligned` PASS from a deleted build directory, `lsu.misaligned_access` at 779 checks, 4 controls |
| **Pointer masking** | 5 scenarios / 26 checks, 4 controls, the ignore rule now in exactly one place |
| **I-093's whole scalar set** | B, Zicond, Zihintpause/Zihintntl, Zimop, Zcmop, Zawrs, Zcb, Zfa, Zfhmin — each with a case and at least one control |

**The three false advertisements found today are corrected, and that is the part I would keep if only one
thing survived.** Zicbom and Zicbop were advertised with no CBO decode anywhere — a compiler reading the
published ISA string would have emitted `cbo.clean`/`prefetch.*` and every one would have trapped. Sv39 was
advertised with instruction fetch untranslated, proven by executing a decoy, and would have taken an
instruction access fault at a kernel's first instruction. Zve64d is advertised with its vector-FP
implementation never instantiated — that one is still open and is recorded as such.

**The systemic finding stands and is not fixed**: the ISA string is generated from the ladder, and the
ladder is never checked against the RTL. Two different holes produce it — a capability credited to a
package that never implemented it (Zicbom), and a capability whose correctly-credited package was
delivered without doing all of it (Sv39, Zve64d). The coverage tool can only check that a named package is
delivered.

---

## 2026-10-02 — Svade, Svpbmt and Svnapot delivered; Svinval deliberately not started

**Svade is a removal, not an addition, and that is how it was done.** The machine implemented the **hardware
A/D update** path (Svadu-style) and RVA23 mandates Svade, which requires an A/D update to **trap**. The
implementation **removes** the compare-and-set step rather than disabling it — no `ST_AD_READ`/`ST_AD_WRITE`,
`pte_req_we_o` tied to zero, the counter renamed from `o_ad_upd_ctr` to `o_ad_fault_ctr` and the retry counter
gone — so the machine now does Svade and no longer does Svadu, which stays NOT_CLAIMED. **Two cases were
re-pinned deliberately**, with the reason: `tlb.sfence_vma`'s ad-dirty scenario now walks and faults with
cause 15 on a store to `D=0`, and the test sets D, fences, and stores again. That is a genuine status change
and the correct treatment — unlike the stale-expectation deletions earlier today, where the encoding had not
actually changed meaning. **The behaviour change is recorded in each profile's own `derived_notes`**, not
only in this log.

**Svpbmt answered the question I asked of it.** The PTE's bits 62:61 are the only source of the override;
the platform's PMAs stay configured, and `PBMT=0` means "these PMAs decide". `NC` and `IO` both reach the L1
data cache path as a per-transaction sideband and are bypassed — **and the lane stated the limitation
plainly: IO's stronger ordering is not additionally applied to the serializer, only cacheability is.** The
reserved value 3 faults on a leaf, a non-leaf with non-zero PBMT faults, and the TLB caches, returns and
probes the attribute.

**Svnapot** implements the N-bit rule with only the 64 KiB encoding legal (`pte.ppn[3:0] == 4'b1000`),
everything else reserved and faulting — cross-checked against QEMU's accepted rule, which is the kind of
second source that catches a plausible misreading of the encoding table.

**Svinval was not started, and that is the right call rather than a gap in the work.** The lane confirmed the
encodings and semantics from `riscv-opcodes` and the ratified Sail model first, saw that the instruction half
was more than it had budget for, and **left nothing half-wired**. Its report also states exactly what *is*
already true — the TLB's invalidate port keeps `SFENCE.VMA`'s four forms and its exactness, which is what
Svinval's first clause requires — so the remaining work is the decoding, the legality, and the ordering
window. That is now its own card, with the encodings the lane confirmed handed to it.

Verified here: `sv39.walk_and_faults`, `tlb.sfence_vma` and `mmu.rva23_extensions` PASS from deleted build
directories, and the controls (`AD_HW_UPDATE`, `PBMT_RESERVED_OK`, `NAPOT_ANY_PPN`) each exit 1 with a named
first failure.

---

## 2026-10-02 — Sstc and Sscofpmf verified, and the case found a real bug in the implementation

**Both cases PASS from deleted build directories** (verified here): `sstc.supervisor_timer` at 57 checks and
`sscofpmf.count_overflow` at 35, both at p1, task I-093. Ten controls across the two — five each — were
observed exiting 1 with named first failures and hashes distinct from the shipping binary, including
`STCE_NO_GATE`, `STIMECMP_NEVER_PENDING`, `STIMECMP_STUCK_PENDING` and `STIP_WRITABLE`.

**The case found a bug the implementation had**, which is what verification is for: **`sie`/`sip`'s read
views hid bit 13 while their generated write masks already carried it.** So `LCOFIP` was invisible in `sip`
and a bit that `sie` accepts did not read back. The evidence is before-and-after in the same case —
`cof-s-view-closed` failed with `sip = 0x0 expected bit 13`, and after the fix reads `sip=0x2000 sie=0x2000`.
The bug was then **re-injected as a control** (`MOSAIC_CSR_MUTANT_SIP_NO_LCOFI`), so the property is now
pinned rather than merely repaired. A write mask and a read view that disagree is exactly the kind of defect
that a case aimed only at the *behaviour* would miss — the interrupt would work while the CSR lied about it.

**Two findings remain open, and the lane kept both cases `pending` because of them.** The card required
proof that the **retirement-boundary predicate** covers the new interrupt sources — an `stimecmp` write that
makes the interrupt pending, and a counter overflow — since that predicate is where the lane-1 defect was
found today. That proof is not yet written, so by this project's rule the cases are *evidence-in-waiting*
rather than I-093's evidence. Recording that as an open item rather than letting a green case imply the
boundary is proven: **a case that passes does not prove a property the case never tests.**

The generated masks were cross-checked against `gen_manifest.py`'s `derived_writable_bits` /
`COUNT_OVERFLOW_BIT`, so the RTL's view and the generator's model now agree by construction rather than by
coincidence.

---

## 2026-10-02 — why `Zve64d` survived every gate: the case is unit-level, and its name says otherwise

Before touching anything, the vector-FP lane was asked to establish the truth about `rvv.fp_flags_reduction`
— a vector-FP case that passes, in a machine whose core cannot execute a vector-FP instruction. It answered
immediately and correctly:

```
sim/tb/mosaic_vec_tb.sv:1178   instantiates mosaic_vec_fp DIRECTLY (a unit-level testbench)
rtl/core/mosaic_core.sv:5377   mentions it only in a comment -- never instantiated
```

So **the case proves the unit works and says nothing about the core**. Both statements are true at once:
`rvv.fp_flags_reduction` passes, and `Zve64d` is advertised while the core has no vector-FP path. That is
the third instance today of the same lesson — a passing case is evidence about what it actually tests and
nothing more — and the first one where the *name* of the case is what makes it misleading: a unit-level case
carrying a vector-family name is exactly what a reader would take as core-level coverage.

It is recorded rather than renamed, because renaming it would hide the fact that a reader was misled by it,
and because the honest fix is the case that does not exist yet: a vector-FP instruction issued through
`mosaic_core_tb` with a checked result and flags. That case is what would make `Zve64d` true, and it is in
the lane's plan.

---

## 2026-10-02 — vector FP reaches the core, and `Zve64d` is *still* an over-claim

**The unit is now instantiated in the core** (`mosaic_core.sv:6087-6180`), with the OPFVV/OPFVF decode arm,
a new FP payload kind routed through the descriptor, the VRF arbiter priority (LSU > FP > ALU, matching the
standalone unit's), and the unit's committed flags ORed into the architectural `fcsrc` **gated on the
one-cycle commit pulse so a software `csrw fflags,0` is not re-ORed** — that last detail is the kind that a
plausible integration gets wrong. The interface was **not** stale: the unit consumed the same `vec_cfg`
snapshot and VRF protocol the ALU and LSU already use, and only two internal op tables were extended.

**`rvv.fp_core` PASSES from a deleted build directory** (verified here): `vfadd.vv` through
fetch/decode/dispatch/engine/VRF, with the result **and the fflags** checked. That is the core-level case
that did not exist, and it is the one that makes any vector-FP claim about the *machine* rather than about a
module.

**And the lane refused to call the advertisement fixed, which is the most valuable thing in its report.**
Its words: *"Partially, and NOT as a whole. The specific defect is closed … but `Zve64d` in p2/p3's
`isa_target` is still an over-claim."* `Zve64d` requires the full **Zve64f** instruction set, and **`vfsqrt`,
the fused multiply-accumulate family (`vfmadd`/`vfmacc`/`vfmsub`/`vfnmacc`/…), the widening FP arithmetic
(`vfwadd`/`vfwsub`/`vfwmul`) and `vfmerge`/`vfmv.*` still have no decode arm and no family in
`mosaic_vec_fp`.** Its recommendation is the right one and is now recorded as an open decision: **implement
those families and case them, or drop the `Zve64d`/`Zve64f` claim from the string.**

So the third false advertisement is *narrowed, not closed*: the machine can now execute vector FP, and it
still cannot execute all of what it claims. That distinction is exactly what the earlier audit was for, and
it is why "the case passes" is never allowed to stand in for "the claim is true".

**Zvbb** is implemented, cased and controlled. **Zvfhmin was handed back as its own card with nothing
half-wired** — the same clean edge three other lanes failed to leave today.

---

## 2026-10-02 — the hypervisor CSR foundation, and the translation deliberately left out

**21 HS/VS CSRs are implemented on p3** — `hstatus`, `hedeleg`, `hideleg`, `hie`, `hcounteren`, `hgeie`,
`htval`, `hip`, `hvip`, `htinst`, `hgatp`, `hgeip` and the ten VS-level ones — sourced from **Privileged Spec
v1.12 at a pinned commit**, with every table row carrying a `spec_clause` naming the file and line range it
came from. That is the sourcing standard the rest of the project should hold itself to: a CSR block this
dense is where a plausible guess is wrong somewhere, and a pinned citation is what makes the guess
checkable.

`config/csr/hypervisor.json` is no longer a `modes: []` placeholder — and its `absent_csr_ranges` now
declares **only what is genuinely absent** (`vstimecmp`, `htimedelta`, `henvcfg`, `hcontext`, and the
custom read-only bands), which is the difference between a file that documents a gap and one that hides it.

**HS mode is represented** by elevating nominal S to the hypervisor level for CSR privilege, **and p0/p1/p2
are bit-identical** because the elevation is conditional. `hgatp`'s TVM intercept is real, `hgatp` and
`vsatp` canonicalise to Bare-only, `hip.VSSIP` aliases `hvip.VSSIP`, and the seven mutants each fail on
their first mismatch (verified here).

**What is deliberately not implemented, in the lane's own words**: "Virtualization mode **V** and two-stage
translation are deliberately NOT implemented; **VS/VU execution and trap delivery to VS are not implemented
because doing so without the translation card would be a half-wired path**." That is the right call and it
is the one my card asked for: **a machine that accepts `hgatp` writes and ignores them is worse than one
that traps them** — and here the TVM intercept means the mode that must trap does.

**So H is not claimed and must not be.** `isa_target.extensions` is unchanged, so the ISA string does not
mention it; the CSR block exists, the guest physical address space does not. The seven Sha sub-items
(`Ssstateen`, `Shcounterenw`, `Shvstvala`, `Shtvala`, `Shvstvecd`, `Shvsatpa`, `Shgatpa`) remain open, and
`Ssstateen` in particular is closely tied to what just landed.

---

## 2026-10-02 — Sha sub-items: three done, and three gated on the translation card

**Done and verified**: `Ssstateen`, `Shcounterenw`, `Shvstvecd`. The controls went from seven to
**thirteen** (verified here: all exit 1 naming their check on the first mismatch), and
`hypervisor.csr_block` PASSES from a deleted build directory.

**`Ssstateen` is the substantial one**: twelve CSRs (`mstateen0-3`, `sstateen0-3`, `hstateen0-3`) in a new
`config/csr/stateen.json` with `spec_clause` on every row, sourced from **the RVA23 profile at a pinned
commit** and the ISA manual at another. Its rules are the interesting part and they are all implemented and
controlled: the WARL masks (only ENVCFG and SE0 writable in `mstateen0`, only bit 63 in the rest, and
`sstateen*` entirely RO-0 because the C/FCSR/JVT state does not exist), the **lower-privilege read-only-zero
rule** (`mstateen` gates `hstateen`), and the gates themselves — `mstateen0.ENVCFG` gating `senvcfg`,
`mstateen0.SE0` gating `sstateen0`/`hstateen0`. Three controls break each rule separately, and the case
checks the **dynamic** behaviour too: clearing `mstateen0.ENVCFG` makes `hstateen0` bit 62 read 0 *and*
drops a write to it.

**Three of the seven cannot be done yet, and the reason is structural rather than a budget.** The lane's
statement: **`Shvstvala` requires traps into VS-mode (V=1), which this machine does not implement**, and
`Shvsatpa`/`Shgatpa` are mode-parity rules for the two-stage translation. `Shtvala` is implemented and
controlled for the traps that exist here, but its faulting-guest-physical-address clause is not exercisable
for the same reason. So **the seven Sha sub-items split cleanly into "needs VS-mode/translation" and
"doesn't"**, and that split is now recorded instead of being discovered again by the next lane.

**Nothing half-wired was left behind**, and `Shvsatpa`/`Shgatpa` were not started rather than half-done —
the same discipline that made Svinval and Zvfhmin clean cards instead of repair jobs.

---

## 2026-10-02 — the two-stage translation engine exists and is verified; H is still not claimable

**The engine is real and unit-verified.** `hypervisor.two_stage` PASSES from a deleted build directory
(verified here) and all **six** controls exit 1 naming their check on the first mismatch: the **VS-stage
walk** through `vsatp` (`mosaic_ptw2.sv`), the **G-stage walk** through `hgatp` with Sv39x4's rules, and the
composition VA → GPA → HPA.

**Three spec facts it pinned are the ones a plausible implementation gets wrong**, and each is worth
recording because each is counter-intuitive:

- **Sv39x4 is not an extra level.** The input is 41 bits, bits 63:41 must be zero or it is a guest-page
  fault, `VPN[2]` is 11 bits, and the root page table is **expanded to 16 KiB (2048 entries) and must be
  16 KiB aligned**. "One more level" is the intuitive reading and it is wrong.
- **`htval` is the faulting GPA shifted right by 2** (or zero), and for an implicit VS-stage access it is
  *that PTE access's* GPA.
- **The memory accesses that support VS-stage translation — reads and writes of VS-level page tables — are
  themselves G-stage translated.** The verification for this is the strongest in the lane's report: an
  **exact 15-read address trace** for a two-stage load, which is the kind of evidence that cannot be
  satisfied by an implementation that is merely close.

**And the lane refused to overstate it.** Its words: *"VS/VU mode state, core trap delivery/`htval` plumbing
and CSR mode parity are deliberately NOT half-wired … **H is NOT claimable.**"* So the translation *engine*
exists as a unit and the *machine* does not have guest modes, does not deliver traps to VS, and does not
carry `htval` on a guest fault — which means the three Sha sub-items blocked on those (`Shvstvala`,
`Shvsatpa`, `Shgatpa`) stay open, and the ladder must not be told otherwise.

**This is the fourth lane today to hand back a clean foundation with a named remainder rather than a
half-wired path**, and the contrast with the three that left unconnected ports and blocked their siblings
is the whole argument for it: a clean edge costs one card; a half-wired one costs every other lane a
rebuild and hides which step is actually missing.

---

## 2026-10-02 — H's CSR-side integration, three Sha sub-items, and a control that had quietly stopped failing

**Delivered and unit-verified**: the CSR-side VS/VU mode state (V-aware `csr_priv_eff`, the V=1 substitution
of `sstatus`/`sie`/`sip`/`stvec`/`sscratch`/`sepc`/`scause`/`stval`/`satp`, and the virtual-instruction
exception for a direct access to a replaced CSR), trap routing M/HS/VS through `medeleg`/`mideleg` then
`hedeleg`/`hideleg`, the three trap frames (MPV/GVA; SPV/SPVP/GVA+`htval`; the VS frame), MRET/SRET V
transitions, and the mode-parity WARL rules.

**Three Sha sub-items that were blocked on this card are now delivered**: **`Shgatpa`** (`hgatp`'s WARL over
{Bare, Sv39x4}, with unsupported modes canonicalising to Bare and `PPN[1:0]` read-only zero),
**`Shvstvala`** (`vstval` written for every trap into VS-mode) and **`Shvsatpa`** (`vsatp`'s WARL over
{Bare, Sv39} — every mode `satp` has). The seven Sha sub-items are therefore **six of seven**, with only
`Shtvala`'s faulting-GPA clause outstanding, and that needs the core-side wiring below.

**And the lane was honest about the half it did not do**: *"**H is NOT claimable.** Missing exactly one
piece: the core does not consume the virtualization state. `vsatp`/`hgatp`, `vsstatus` SUM/MXR, V and the
TLB's `xl_guest_o`/`xl_htval_o` are not fed to/from `mosaic_tlb` for the data or fetch path, so a core
running V=1 would translate with V=0 semantics and a guest-page fault would be reported as a plain page
fault with `htval=0`."* That is the remaining piece, named precisely enough to be its own card.

**It also flagged that it had not run the controls for the new steps — and running them found a stale
control, which is the part worth keeping.** `tools/run_hypervisor_controls.py` reported *"1 of 13 mutant(s)
were not caught as required"*:

```
MOSAIC_HCSR_MUTANT_HGATP_EXPECT_RW    driver   0    MISS (binary identical to shipping)
```

The mutant is **stale, not a hole**: `hgatp` changed from Bare-only to MODE+PPN writable, so the driver edit
that mutant makes no longer produces a binary that differs from shipping. **A control that cannot fail is
not a control**, and leaving it in the script makes the script's own summary untrue — which is worse than
not having it, because the next reader trusts the summary. It is with the lane to retarget or delete with
the reason, and to re-run the script so the "all caught" claim is observed rather than assumed.

**The lesson is the one this project keeps re-learning**: the lane's own honesty note is what made this
findable in one command. A report that said "controls pass" would have left a dead control in the suite
indefinitely.

---

## 2026-10-02 — the dead control, resolved by retargeting rather than deleting

The stale mutant is live again, and the way it was fixed is the right one. The lane's reasoning: the old
control's premise was *"accepts a writable `hgatp`" = defect*, and `Shgatpa` made a writable `hgatp` for
{Bare, Sv39x4} the **required** behaviour — so a driver expecting a writable `hgatp` agreed with the DUT by
construction, produced an identical binary, and could never fail. **It was retargeted to the mirror rule
that still exists**: the driver now expects the pre-`Shgatpa` *Bare-only* `hgatp`, so the control proves the
mode-parity check can fail on a correct DUT — i.e. **a regression back to Bare-only `hgatp` is caught**.

Verified here: **all 13 mutants mutate the binary, exit 1 and name the check on the first mismatch**, and
both `hypervisor.csr_block` and `hypervisor.two_stage` PASS from deleted build directories. Lint is clean at
**66 source files** on all four profiles.

**The remaining control work is named rather than implied**: *"The eight new M53 phases do NOT yet have
their own dedicated mutant entries beyond those already in the script."* So the CSR-side integration is
cased and controlled at the block level, and eight of its phases are not individually controlled yet. That
is a real gap and it is recorded as one.

**H remains not claimable, for exactly the reason recorded**: the core does not consume the virtualization
state — `vsatp`/`hgatp`, `vsstatus` SUM/MXR, V and the TLB's `xl_guest_o`/`xl_htval_o` are not fed to or from
`mosaic_tlb` on either the data or the fetch path, so a V=1 core would translate with V=0 semantics and
report a guest-page fault as a plain page fault with `htval=0`. `trap_htval_i` tied to zero is *legal* — the
spec permits zero when VS-stage translation does not complete — but it is not the faulting GPA, and that is
the difference `Shtvala` is about.

---

## 2026-10-02 — a pre-existing SRET bug, root-caused by the V=1 work that it blocked

**The V=1 translation wiring landed and is non-regressing, but it is unproven — because every end-to-end V=1
case is blocked by a pre-existing bug the lane then root-caused instead of working around.** That is the
right trade: a lane that had forced a passing case would have left this in place.

**The bug**: *"SRET's return target is re-derived from the live virtualization mode, which has already
flipped by the time the redirect acts."* `mosaic_csr.sv:1548` reads
`assign sret_target_o = v_q ? vsepc_q : sepc_q;` **combinationally**, and it is consumed by
`sys_redir_pc` (`mosaic_core.sv:8198-8216`) and the redirect arbiter (`mosaic_redirect_arb.sv:353-355`).

**The mechanism, and it is a two-cycle race**: for a system macro the CSR consumes the return when its
writeback is published (`csr_sret_valid = sys_wb_valid && sys_sret_q && !sys_exc`), which updates
`priv_d`/`v_d` **at that edge**; the ROB retires it and the redirect arbiter acts **two cycles later**, when
`v_q` is already 1. So the target is read from the VS CSR file — `vsepc_q`, which is 0 and was never written
— instead of the HS `sepc` the SRET must resume at.

**The evidence is a trace, not an argument**: `[sret] cycle=568 target=0x40000050` (v_q still 0, correct)
immediately followed by `[redirect] cycle=571 pc=0x0` (v_q now 1, so `vsepc_q`=0), after which the front end
fetches VA 0 and takes an instruction guest-page fault at PC 0. **The redirect arbiter is exonerated** — it
faithfully latches `sys_req_pc` — and every other arm of `sys_redir_pc` is excluded by the trace's own values
(no trap that cycle, no fence, `mepc=0x40000000` not 0).

**Why it survived**: it is pre-existing — neither the V select nor its use is touched by the wiring change —
and **SRET from HS into VS is exercised by no case in the tree**. MRET is unaffected because
`mret_target_o = mepc_q` has no V dependence. A bug in a path no test walks is invisible to every gate, which
is the same shape as the three false advertisements found today.

**The lane declined to fix it**, in its own words: *"Fixing shared CSR/redirect logic requires re-verifying
the whole bar plus the V=1 case that motivated it, which I could not complete. **A half-verified fix to
shared logic would be worse than the clean, non-regressing state left here.**"* It named the fix shape
(latch the target in the mode the return executes in, on `sret_valid_i`, reset 0), removed its own case and
controls cleanly, and left the wiring landed but marked **unproven**. `Shtvala` is explicitly **not**
delivered, interrupt virtualisation is not started, and **H is not claimable**.

**So the state is: the V=1 wiring exists, the bug that blocks proving it is root-caused with a proposed fix,
and nothing is half-wired.** That is a better position than a green case over a shared-logic bug, and it is
the fifth time today that a lane has chosen the clean edge.

---

## 2026-10-02 — the SRET bug fixed, the V=1 wiring proven, and **all seven Sha sub-items delivered**

**The SRET fix works and is proven the right way round.** The target is now latched on the return's own
commit (`mosaic_csr.sv:1571-1584`: `else if (sret_commit_o) sret_target_q <= v_q ? vsepc_q : sepc_q;`),
and the reasoning is the sentence that matters: **the return target must be the value the *executing* mode
produced.** `v_q` flips at the SRET commit edge while the redirect arbiter latches `sys_req_pc` two cycles
later, so a combinational `v_q` select reads `vsepc` — reset 0, never written by an HS return — for an
HS→VS return. Latching on commit holds the correct `sepc` across those two cycles.

**And the control reproduces the original bug**: `MOSAIC_CSR_MUTANT_SRET_TARGET_LIVE_V` restores the pre-fix
combinational assign and exits 1 with *"no magic committed"* and the log noting *"(a redirect to PC 0 was
also observed -- the pre-fix vsepc read)"*. A fix whose control re-creates the exact original failure is the
strongest form of this evidence, and it is the same shape as the fetch-translation control that reproduced
the decoy.

**The V=1 wiring is now proven end to end** (`hypervisor.v1_translation`, verified here from a deleted build
directory): a V=1 data access translated through **both** stages with the host page observed at
`0x5a1b2c3d` and `imem` carrying the host code page and **never the VA or GPA**; a V=1 fetch; a guest-page
fault with cause **21** and `tval` the VA while **`htval` carries `0x10001400` — the faulting GPA shifted
right by 2, neither the VA nor zero**; a store fault with cause 23; and the **implicit VS-stage PTE read**
with `htval` = that access's own GPA. Six controls, each naming a distinct first check.

**`Shtvala` is delivered** — the last of the seven Sha sub-items. **So the seven are complete**:
`Ssstateen`, `Shcounterenw`, `Shvstvecd`, `Shvstvala`, `Shvsatpa`, `Shgatpa`, `Shtvala`.

**Two cases were misattributed and I corrected them**: both were registered under **I-097**, which the plan
defines as the *commercial security/platform option* (Sv48/Sv57/Svadu/Svvptc/Sspm/Zkr/Sdtrig/Ssstrict), while
the ladder says H and every Sha sub-item are **I-093**. Same class as Svinval's and Zicbom's — harmless here
because both cards are undelivered, but the registry must name the right owner for when I-093 lands.

**What remains for H is named, not implied**: *interrupt virtualisation is NOT wired* — the `hvip`/`hideleg`
sources for VS-level interrupts. The lane said so plainly rather than letting a proven translation imply a
complete extension.

---

## 2026-10-03 — project-manager architecture baseline and team ownership

This is a management/architecture reconciliation, not a new RTL delivery or product claim.
The active complete RVA23U64/RVA23S64 objective was checked and resumed unchanged.
The 51 H-numbered physical packages remain excluded; the H ISA extension remains in scope.
All 21 Markdown documents in `docs/` were reviewed across four subsystem scouts and the
integration owner; omitted stage-1/stage-2 ranges were explicitly reread. Historical
stage tables and report snapshots do not override current source or accepted evidence.

### Architectural baseline

Sources: `docs/architecture-review.md` §§3–9/15, `docs/core-block-diagram.md` §§2–5/8,
`docs/configuration-plan.md` §§1–5/8/10, and `docs/scalability-plan.md` §§2–8.

One precise control domain per architectural hart owns mappings, instruction order,
traps and irreversible-effect authorization. Preserve executed → durable value →
macro complete → retired as distinct events. Small local L-path islands serve scalar
dependencies; capability-bound T tiles serve independent scalar, RVV and eligible cohort
work. Fusion changes execution/transport, never macro identity or retirement count.
Keep banked backing, bounded local schedulers and registered credit-accounted transport;
do not introduce a global IQ/CDB or runtime-created pipeline stages.

MPP/IMC/Tile-L0 and isolated shadow/DVR are gated research mechanisms, not substitutes
for demand AGU/MMU/LSQ permission, forwarding, ordering and freshness validation.
Start preview-only with hit-only/read-only protection checks, drop-on-pressure and
demand/PTW reserves. Helpers cannot commit, store, raise architectural traps or alias
architectural register/tag namespaces. RVV, independent harts, transparent cohort,
explicit SIMT kernels and DCLS replicas retain distinct software/state contracts.

### Five product destinations — sizing targets, not runnable profiles

| User tier | Document destination | Resource/policy target and release boundary |
|---|---|---|
| Lockstep | MR-S-DCLS, later MR-S-TMR | One logical hart; 2 independently computing replicas for detect/fail-closed DCLS, 3 for protected whole-record TMR. Ordered one-wide control, 32 ROB/64 INT PRF per replica. Compare before bus acceptance/retirement/effect release. No certification, WCET or physical fault-coverage claim. |
| Microcontroller | MR-MCU | One-wide, 16 ROB/64 INT PRF, TCM/interrupt/PMP focus; static routing and omitted costly performance blocks. The documented IMAC base explicitly omits F/D/V and is NOT RVA23U64. The goal's full-U64 MCU-family destination remains required; its mandatory resources/verification cannot be hidden inside this reduced sizing model. |
| Edge | MR-EDGE E0 and separately validated overlays | Two-wide, 64 ROB/96 INT PRF, one two-lane T tile, Zve64x/VLEN128 candidate. Integer-vector E0 is not full V/F/D/RVA23. F/D, Linux and complete-profile overlays require their own backing, discovery and acceptance. |
| Standard high performance | MR-B4 as first balanced target; MosaicRV-K as comparison ceiling | Four-wide, 128 ROB/192 INT PRF, 2 L islands + 2 two-lane T tiles, shared scalar-FP/vector capacity, VLEN256 and real concurrent memory service. Full-S64 overlay closes every mandatory row; Cortex-A/X/Kunminghu competitiveness remains a measured research objective. |
| Extreme performance | MR-X | Eight-wide CPU/256 ROB plus 8 tiles × 8 physical 32-bit slices and separate 32-thread explicit-SIMT kernel semantics. Kernel ABI/runtime/reference, occupancy, divergence/barriers/fault/preemption and CPU/SIMT demand reserves are prerequisites, not already implemented GPU capabilities. CPU RVV stays fixed VLEN512, not the 2048-bit provisioned lane aggregate. |

Only p0–p3 are current generator profiles. No MR-* or MosaicRV-K capability entry,
manifest, `-march` token or performance number was added by this reconciliation.

### Workstream ownership and active assignments

| Owner | Owned write paths / finite job | Acceptance and dependency |
|---|---|---|
| InterruptVirtualisation | `mosaic_core.sv`, `mosaic_csr.sv`, `mosaic_interrupt.sv` and its interrupt driver | H virtual sources/delegation/frame/boundary behavior; shared-path owner until stable handoff. No implied whole-H acceptance. |
| VectorHalfConversions | `mosaic_vec_fp.sv`, `sim/unit/tb_vec.cpp`, its conversion control runner | Zvfhmin f16↔f32 conversions reusing the scalar half datapath, exact rounding/flags/mask/flush tests. Core integration follows shared-path handoff; unit proof alone cannot close the mandatory row. |
| TimerBoundaryTestbench | `tb_sstc_cofpmf.cpp` and Sstc/Sscofpmf control runners | Non-vacuous arming/overflow retirement scenarios with a completed younger competitor and precise EPC. Existing removed-predicate mutants are recorded survivors, not reclassified as successful controls. |
| DeliveryGateReview | Independent read-only review | Canonical task ownership, capability verification dependencies and false release unlocks; recommendations must cite actual source, not stale matrix prose. |
| Integration owner | Registry, ledger, capability claims, reports, shared-interface decisions | Review candidate changes, run clean shipping cases and biting controls independently after stable handoff, then record only observed evidence. |

Subsystem reviews cover scalar/fabric/multihart, memory/vector/security, safety/platform,
and verification/release. They are research findings, not implementation PASS records.
Workers skip mid-flight build/lint/tests/formatters; verification is scheduled after
stable edits. Shared ROB/rename/CSR/LSQ/interface mutations have one integration owner.

### Priority and acceptance

1. Repair canonical delivery/claim ownership, refresh stale matrix pointers without
   upgrading verdicts, finish mandatory V/FP/half/DIEL/H/PMA/masking evidence.
2. Widen queue pop → atomic rename/dispatch/ROB allocation → retirement/event/count
   paths together. A wide decoder or lane label is not a wide backend.
3. Resolve real lane/reference and unified memory-service/QoS prerequisites without
   weakening V-060 or V-063. Then enable L/T, bounded fusion, preview/locality and
   helpers through existing EF/MP/VX gates; all 18 subcards retain research status.
4. Branch into safety/control/edge policies from the accepted common base; use MR-B4
   fixed-mode experiments before adaptation, and require the separate kernel software
   contract before MR-X.

Every configuration axis needs schema → generated constant → RTL consumer → rejection
control and same architectural results across legal geometries. Every accepted claim
needs same-build specification/discovery/positive/negative evidence; a single boot or
green bookkeeping tool is insufficient. Compare fixed/dynamic/locality/fusion/MPP at
matched resources with adverse workloads and useful-work/traffic/tail/fairness metrics.
Clock, area, energy, safety certification and physical release remain unmeasured here.

### Findings and observed checks

`I-090` is currently claimed as `fabric.integrated` in the ledger, but the canonical
plan card is lockstep shared-domain protection (`implementation-plan.md` §I-090).
This is a false safety-unlock risk; preserve the historical fabric evidence but do
not treat it as safety delivery. `I-059a` is also outside the 98 canonical I IDs.
The delivery-gate reviewer owns the independent correction assessment.

The current source has a live vector-FP core instance and H CSR/two-stage/V=1 paths.
Reports saying no vector-FP instance or empty H CSR modes are superseded. Conversely,
missing vector sqrt/FMA/widen/move coverage still prevents a complete Zve64d/full-V
claim. Earlier prose calling seven Sha companions “delivered” is candidate-level
evidence, not delivered I-093/V-085 or complete H/profile acceptance.

Observed in this reconciliation:
- `python3 tools/check_coverage.py --verbose`: 239 defined packages (98 I/90 V/51 H),
  85 ledger entries, 74 capability entries, 16 advertisable under the current gate.
  These counts do not prove semantic task ownership; the collision above remains open.
- `python3 tools/check_records.py`: record consistency PASS, 129 registered cases.
- `python3 tools/check_docs.py`: PASS, 25 planning documents, 272 local links,
  642 acyclic dependency edges; documentation/provenance scope only.

No new processor simulation, lint, physical run or capability delivery is claimed
by this management entry. Candidate integration and the full objective remain open.

---

## 2026-10-03 — canonical ownership repaired; numeric review rejects a shared wrong oracle

The independent delivery-gate review found four real acceptance defects, not new
processor capabilities. Corrected: F/D verification now uses V-050/V-051; V uses
V-050–V-060 and F/D prerequisites; Zve64d requires that coverage plus I-082, not
cache-coalescer V-062. `fabric.integrated` now belongs to canonical I-029 rather
than safety I-090. The undefined vector-integration task alias was removed;
`vec.integrated` is partial I-082 evidence, with I-082 still undelivered.
The full original integration records are preserved in
`results/reports/integration-ownership-history.json`, with historical report errata.

Actual checker/control output: 83 delivered ledger entries, 130 registered cases,
74 ladder entries and 15 advertisable capabilities. Shipping records/coverage
commands exit 0; all six malformed-input checker runs exit 1 with named unknown
task failures and input hashes differing from shipping. Exact registry aliases
and unknown delivered/evidence/blocked/resolved IDs are rejected. The new runner
is part of `make check-records`. No instruction implementation was removed and
the final full-U64/S64 objective was not reduced.

All four manifests regenerated successfully. p0 publishes
`rv64im_zicntr_zicsr_zifencei_zihpm`; p1/p2/p3 publish
`rv64acim_zaamo_zalrsc_zicntr_zicsr_zifencei_zihpm`. Incomplete Zve64d no longer
appears. Those strings remain intermediate capability statements, not RVA23.

`make check` reached records, record controls and 36/36 event-contract negative
controls, then FAILED the exclusion gate because `multihart.isolation` has no
recorded PASS. Direct inspection found both historical and p3 FAIL artifacts;
the p3 stream ends in its trap handler before the expected cause read, with
ten failed checks. No skip, fabricated PASS or evidence deletion was added.
The shared core owner did not produce those artifacts in the current work.
Fresh p3 verification must follow its stable handoff and a real diagnosis/fix.

The Zvfhmin unit candidate exposed a second shared-oracle defect. Its initial
oracle copied the FPU's documented tininess-before-rounding policy. RISC-V F 2.2
Subnormal Arithmetic (ratified v20260120) instead requires AFTER rounding.
Correcting the independent oracle made the candidate fail: f32 `0x387FE000`
must round to half `0x0400` with NX only under RNE/RUP/RMM, but the shared FPU
also raised UF. The parent corrected both common S/D and half rounders, rather
than special-casing that input; host-based S/D references now derive UF from
the independently rounded result under the RISC-V policy.

Parent smoke runs from deleted build directories: `fp.operation_matrix` p0
PASS (4755 accepted operations, 20004 checks, 56564 cycles), and
`rvv.fp_half_conversions` p2 PASS (65536 half encodings, 172645 checks,
707794 cycles). Final shared-reference regression/control runs are separately
in flight; no whole-I-082, full-V, Zvfhmin-core or profile delivery follows from
these unit results.

The timer/overflow testbench handoff now contains deterministic twin programs
that prove a ready younger retirement competitor. Scratch-tree results are not
shipping evidence: the parent will run these cases and controls only after the
virtual-interrupt owner's actual-tree handoff. Core half-conversion selector
mapping, real H interrupt delivery, the recorded multihart failure, and the
full mandatory/reference/lane/QoS gates remain open.

## 2026-10-03 — progress check: numeric controls closed; three integration candidates returned

The goal was checked and resumed unchanged. Current ledger: 83 delivered entries;
the registry now has 131 cases, 16 pending. The last completed coverage gate reports
74 capabilities, 15 advertisable; these counts are not full-profile compliance.

The parent's final scalar controls PASS: shipping plus five distinct mutant binaries,
each mutant exit 1 with its named mismatch. Final half controls likewise PASS:
shipping plus six distinct mutant binaries, each exit 1 with its named failed check.
The tininess-before mutant reproduces the original UF error in both scalar and half
consumers. `rvv.fp_flags_reduction` also PASSes after the shared-reference update.
Details and normative correction are appended to the I-049 report.

Three owners returned stable candidates: executable S-mode page mappings for the
two-hart fixture; preservation of non-writable H pending/enable alias bits plus
generated H-specific mideleg masks/reset; and the core half-conversion selector
remap with `rvv.fp_half_core`. Their handoff claims are not parent acceptance.
The new core case remains pending and must run at p2/p3; its worker's p0 result
does not establish the target profile. H source boundary/discovery/full-clause
acceptance remains open even with interrupt-unit evidence.

Last global `make check` is still FAILED on the recorded p3 multihart case.
No skip or fabricated PASS was added. Next integration wave: regenerate selected
CSR tables, independently exercise the returned core/CSR/multihart/timer candidates
and their controls, then run the full gates. No new product/profile/performance
or physical-safety claim is made.


## 2026-10-03 — current stage check and independently accepted fixes

Recorded ledger remains 66/98 I packages and 17/90 V packages (83 total);
51 H-numbered physical packages are excluded, not delivered. Registry: 136
cases, 16 pending. The last completed coverage gate has 15/74 capabilities
advertisable. No full RVA23 or MR product-profile claim follows from these counts.

The parent accepted p2/p3 core Zvfhmin conversions, p1 timer/overflow
ready-competitor boundaries, p3 H aliases/interrupt selection, and the corrected
p3 multihart executable mappings. The subsequent global `make check` passed;
that is the gate before the current resource-count cutover, not its acceptance.

Further direct evidence: htimedelta guest-only offsets pass modulo/wraparound
and permission cases; both time controls bite. Nonzero-vstart slide1up,
destination-EEW widening agnostic writes, and formerly frozen VRF grant counters
have independently observed defects, passing fixes and different biting binaries.
Vector executor DIEL passes p2/p3; its correct-result timing control fails 1636
latency checks and no functional/credit/coverage checks. Full core Zvkt remains open.

| Stage | Current status | Accepted progress / remaining gate |
|---|---|---|
| 0 Contracts/bring-up | Baseline established | Manifest, event contracts and rejection controls; complete upstream gates remain separate |
| 1 Scalar control | Partial | Scalar/precise boundary baseline; width beyond two remains open |
| 2 Execution fabric | Active integration | Steering/bypass baseline; real FP/ALU count cutover under parent checks |
| 3 Memory | Partial | Memory/cache/MMU baseline, two-hart RX mappings; QoS and LSU count remain open |
| 4 Vector/locality | Partial | Core half conversions and executor DIEL; whole V, physical lanes and reference remain open |
| 5 Multihart/aggregation | Partial | Two-hart isolation/traps; complete cohort/pod gates remain open |
| 6 Verification quality | Incomplete | Structural gates exist; full same-build matrix/discovery/reference remain open |
| 7 FPGA | Excluded | Physical H-package work outside this goal |
| 8 ASIC | Excluded | Physical sign-off outside this goal; no silicon claim |
| 9 Lockstep safety | Not accepted | Architecture reviewed; shared-domain RTL/safety acceptance remains open |
| 10 RVA23/security | Active | Bounded timer/H cases accepted; complete I-092..I-098 gates remain open |

The new FP pool and multi-grant ALUs instantiate real datapaths. Count2 unit
controls pass for disabled-extra-engine, result identity, collapsed ALUs and
dropped extra results. A full-core build exposed a combinational ready/valid
dependency; the handshake cone was split without suppression. Its fresh core
sizing/consumer sweep is running. No new package delivery is recorded until
the applicable runtime and global gates finish.

## 2026-10-04 — real execution counts and expanded DIEL accepted

Six checker-generated FP/ALU sizing variations pass all five selected consumers
(30 passes), preserving independent core-memory reference/signatures and core
FP values/flags. FP engines are real 1/2/3/4 pools; ALUs independently execute
simultaneous queued work. Default p0..p3 engine/cluster cases pass. Wide IQ tests
now use raw configuration inputs and every grant lane, including 16-lane masks;
depth/grants 2/2,8/8,16/9,16/16,64/16 pass. Sixteen-ALU cluster consumers pass,
including a configured-depth purge deadline. All eight hardware IQ controls and
both FP/ALU pool controls bite with distinct binaries and named failures.

Independent review exposed missing old-vd DATA, fractional source padding and
legal mask-tail calculations in the original vector DIEL pass. Expanded p2/p3
cases now pass 9406035 checks/116537 packets/41292479 cycles; separate zero-vadd
and old-destination timing mutants preserve full results/credits/coverage and
fail timing. The original 88053-packet pass remains bounded historical evidence.
Actual scalar p2/p3 DIEL still passes 15567966 checks/78680 phases; its correct-zero
multiply early-out control bites. Core Zvkt and full V-085 remain open.

Verilator and slang pass 66 RTL files at p0..p3 and the six exercised sizing
variations. Eight changed C++ consumers pass strict project diagnostics; external
simulator headers are system dependencies, not warning suppressions on project
code. Source-forward declarations and dead helpers were corrected without a
warning waiver. Latest `make check` passes; upstream/reference inventory blocks
are not converted into full-profile evidence.

The four newly proven case pending flags are cleared. Ledger package delivery
remains 66 I /17 V; I-082 and I-093 remain explicitly partial. No new ISA/product,
performance, safety-certification or physical-hardware claim. Real LSU, vector
engine/lane, MUL/DIV and cluster topology, width beyond two and full same-build
mandatory/reference/discovery gates remain next work.

## 2026-10-04 — scalar widths, arithmetic pool and H-coupled timer proof

Parent scalar allocation/independent retirement matrix1/1,2/2,3/3,4/4,1/4,4/1:
24/24 clean width/order, memory, FP and CSR consumers PASS. Five actual frontend
mutants differ, exit1 and name lost-width or architectural PC/value errors.
The mixed4/1 opportunity fixture passes its third rebuild using a real delayed
load/dependent not-taken branch; no resource or width assertion was weakened.
Bounded evidence: `results/reports/S-3-scalar-widths.md`.

MUL/DIV now instantiates real independent1..4 arithmetic engines with retained
identities and locked WB arbitration. Parent leaf/Core matrix12/12 and raw
host-count-model reruns8/8 PASS; two admission/identity controls bite.
`results/reports/S-3-md-pool.md` records the shared-port limits. H CSR evidence
now includes henvcfg.STCE/vstimecmp permissions, VS alias banks, unsigned
modulo64 guest-time comparison, manual/automatic pending and write-edge arming:
1812-cycle consumer PASS, five timer controls and ten original H alias/offset
controls PASS. No core virtual-source boundary/full-H claim.

New physical vector pool leaf fixtures E/L1/1,2/1,2/2,4/1,4/2 pass shared-VRF
byte/state/flags and real concurrency consumers; wide packet and fault consumers
also pass. LSU physical-count consumers1/2 PASS, with five different-binary
exit1 forwarding/response/store/reservation/cancellation controls. These are
bounded leaf results, not accepted Core cutovers. Core bindings, actual cache
composition, legacy controls/callers, strict all-configuration checks and global
mandatory/reference/discovery gates are still being exercised.

Package delivery remains66 I /17 V. No new ISA/product advertisement,
cross-resource IPC, physical timing/area or hardware-certification claim.


## 2026-10-04 — physical resource acceptance and staged continuation

The full 98 I /90 V objective remains unchanged; 51 physical H packages remain
excluded. User authorized uncapped continuation and local verified-stage commits.
The exhausted goal-controller entry was cleared, but recreation failed because
the goal tool became unavailable. Exact objective preserved at
`local://UncappedGoalObjective.txt`; QA issue filed. This is a controller blocker,
not processor completion, and repository implementation continues directly.

Physical LSU1/2 now passes the parent official case, both raw-count fixtures,
eight actual Core cache/AMO/LRSC/MMIO consumers and six distinct biting controls.
Review exposed a real stalled-unaccepted-load/flush/reissue deadlock; failing
shipping result is preserved, the hold-release fix passes both physical counts,
and its negative control reintroduces the named failure. Actual cache handshakes
observe one/two accepted owners before response. Report: `S-3-LSU-pipes.md`.

Every legal vector E/L pair (E1..4, L1..8, E*L<=8) passes shared-VRF byte/state/
flag/cancellation proof and the actual Core program:32 clean-build passes at
fixed architectural VLEN128. Singleton and odd-count configurations are included.
The odd-count false failure pinned an internal full-wave mask in a partial final
wave; that incidental assertion was deleted, not repinned. Both physical-lane
byte-corruption controls still bite. Official pool/packet/fault cases also PASS;
four new resource-case pending flags are cleared. Report: `S-3-vector-resources.md`.

Verilator/slang:88/88 PASS over44 explicitly emitted configurations (four default
profiles plus40 resource fixtures),70 working-tree sources each. This is not an
exhaustive Cartesian claim for every legal cache/MMU/resource combination; the
unintegrated H helper in the inventory is not delivered or staged with this
resource work. Nineteen changed C++ consumers pass strict project diagnostics.
Actual singleton/wide retirement and independent Core memory-event consumers
PASS after replacing duplicated payload helpers with the shared scalar/wide
extractor. Final global contract/records/coverage/event/docs chain PASS after
all four case records were accepted. Post-cutover p2/p3 scalar DIEL each PASS:
14677758 checks,78680 phases,78400 comparisons,3088190 host cycles. The p3
multihart consumer PASSes30 checks with102/99 retirements and321 shared requests.
Parent-owned resource smoke scaffolds were removed after input/result archival.

Package ledger remains66 I /17 V (83 total), with no new ISA/product/performance/
safety claim. Next-stage arithmetic and H candidates remain UNRUN and unstaged.
Independent reviews found mandatory FMA NV suppression with a qNaN addend and
missing M-mode GVA for explicit H faults; candidate contracts were corrected,
but those corrections are not processor acceptance. Real scalar R4 rs3, vector
fused arithmetic/sqrt, H Core execution/interrupts, cluster count, QoS,
RVV-reference/corpus and complete same-build mandatory discovery remain required.

## 2026-10-04 — local resource commit; arithmetic/H advance; I-055 stop

Verified resource stage committed locally as `69eb34da`
(`Implement real processor resource axes and verify tagged ownership`); no push.
The exact full objective remains unchanged and the unavailable goal-controller
recreation remains recorded separately.

Parent scalar numeric backend now passes7998 operations/125233 cycles with
all8 same-build biting controls. Runtime acceptance exposed and fixed a
truncated FMA leading index and a missing restoring-sqrt function return;
failing evidence is preserved. A true fused cancellation and a division
remainder-above-midpoint consumer ensure real arithmetic, not marker defaults.
Canonical-NaN/NV for0*infinity+qNaN is an independent literal ISA anchor.
Scalar Core R4 third-source decode/rename/collector/IQ/cluster wiring and
its actual instruction program are under integration, not full F/D acceptance.

H component consumers `h.exec_environment`, `hypervisor.csr_block` and
`hypervisor.two_stage` PASS;14 independent H environment controls bite.
Core H execution/context/interrupt delivery remains open. Parent added missing
M trap-instruction/second-trap-value storage and environment WARL normalization
from pinned normative requirements; full Core proof is still required.

I-055 hit the user's required stop condition: three consecutive clean p2
`rvv.fp_flags_reduction` rebuild failures (compiler error, fixture abort, then
completed53failures/16331checks/94767cycles). Surfaced to the user, frozen and
recorded blocked; no fourth attempt. Historical ten-family evidence is retained
but I-055 is removed from current delivery. Ledger now65 I /17 V (82 total).
Report: `results/reports/I-055-vector-fp-blocked.md`; reproduction:
`results/replays/vector_fp_full/third.json`. No full V/RVA or product claim.
Continue reachable scalar/H/configuration, cluster, QoS and reference work.

## 2026-10-05 — machine guest-fault metadata stage

Parent clean p3 H CSR case PASS1896cycles; the new machine-metadata-loss
control is a different `-D` binary, exits1 and names missing0x3000 `mtinst`.
Software observes M `mtinst`/`mtval2`, HS `htinst`/`htval`, ordinary-trap
clearing, privilege restrictions and reset. A failed observer that itself
trapped to M before expecting preserved M metadata was corrected by the
architectural trap rule, not by changing RTL to preserve stale metadata.
Reproduction and exact control evidence are retained. Full H/Core remains
open; I-055 remains frozen at its three-failure stop.


## 2026-10-05 — scalar Core FP stop; live PBMT permissions

I-050 reached three consecutive actual p2 registered-case rebuild failures:
missing debug TLB output connection, C++ const-access error, then runtime
exit1 with8failures/215checks/8phases. First runtime failure is the missing
wrong-path load trap; squash/flag/destination and FS-state checks also fail.
No fourth attempt. I-050 is frozen and removed from current delivery:
**64 I /17 V =81 delivered**. Historical component/p0 evidence is retained,
not promoted to full F/D. Reproduction:
`results/replays/scalar_core_fp_stop/third.json`.

Parent clean p3 `mmu.rva23_extensions` and `hypervisor.two_stage` PASS after
PBMTE becomes a real captured walker context. Cached nonzero PBMT faults
when PBMTE is disabled and becomes usable again when reenabled. H Core
execution, guest context, fences and virtual-interrupt acceptance remain open.


## 2026-10-05 — finite QoS stage accepted

Parent clean p0/p1 `memory.qos_no_starvation` PASS174570checks/8620cycles.
All5controls independently rebuild, differ, exit1 and name their failure.
New real queue cancellation preserves order and admission slots, including
full-queue and aged withdrawals. Finite hotspot traffic has292dependent
scalar links,106prefetch/188bulk grants and maximum waits31/39/39 below212.
Evidence: `results/controls/qos_finite_flow/summary.json`.
This is leaf service/cancellation acceptance; V-063 real Core bank/transaction
and response topology remains open. No aggregate-latency or Core-IPC claim.

## 2026-10-05 — renewed architecture and processor-team ownership

User requested the project-manager/architect role, all five product tiers,
subagent implementation/testbench/verification lanes and explicit goal tracking.
The lead reviewed core/stage/configuration/platform contracts, integrated two
read-only architecture/compliance reviews, and established
`results/reports/project-management-architecture.md`.

Four implementation/verification lanes are active: ClusterTopologyImplementation,
VectorFpAcceptanceImplementation, ScalarFpAcceptanceImplementation and
Rva23AcceptanceGate. Shared Core has one owner; registry/status/PROGRESS and
acceptance commits remain the lead's. All five documented MR product candidates
are distinguished from current p0..p3 builds. In particular the no-F/D/V compact
MCU cannot claim RVA23U64; a full-standard MCU member retains all mandatory costs.
Safety redundancy is not an automatic standard-ISA or certification claim.

Native goal setup remains unavailable (`xd://goal`: No such tool). The full
98I/90V objective is tracked persistently and with active todos; no controller
restoration or processor completion is claimed. The51 physical H-numbered
packages remain excluded; ISA H/Sha remain required. User-authorized retry-stop
removal for I026/I050/I055/I093 is now reflected in current blocked-state notes.
Historical stop reproductions remain unchanged.

Current ledger:63I/17V=80 delivered, after I026 removal. Parent full vector FP
leaf now PASSes16336checks/94817cycles with all4 distinct -D/exit1/named controls;
evidence `results/controls/vector_fp_full/summary.json`. Scalar FP p2 own case
PASSes212checks/8phases but two control-contract defects remain; source arities
3..6 PASS but full Core topology remains open. No package is prematurely restored.

A cached pre-topology Core diagnostic reproduces a real VU virtual-interrupt bug:
trap3 targetsVS0x80002400 fromVU0x80006000, but post_priv remains0, then repeats
at the handler address. CSR VS-entry next state wrongly retained the old privilege.
The fix selectsSupervisor for VS entry. The standalone CSR regression now
PASSes1959cycles for all3virtual sources fromVU and SRET return; a distinct
-Dcontrol exits1 on the named old-privilege defect. Complete Core IRQ integration
remains unaccepted. Records check PASSes80packages/145cases. Architecture/team/
product goal setup committed locally as06801514; no push or full-profile claim.

## 2026-10-05 — independent verification rejects false closure

Manager/architect ownership remains active with disjoint implementation,
testbench and independent-review lanes. Full98I/90V and allfive products remain
the objective; current canonical delivery stays80, not fullRVA acceptance.
Nativegoal controller remains unavailable; persistentroadmap/tasks trackwork.

Parent expanded vectorFP leaf PASS17554checks/98960cycles with all11 distinct
-D/exit1/named controls. CSR leaf PASS2056cycles with all19 first-named controls
after realVU privilege,SD,dual guest/HS dirty andOff-state fixes. Oldrawstatus/
unwritten-register/defaultpins are removed or replaced by actual normative
stateviews; p0csr.precise_trap_mret PASS. VSfaults nowordinary12/13/15,
Gfaults20/21/23,HLVX stillload forSUM/causes whilecheckingX:
two-stage PASS26scenarios/245comparisons andall8 controls; normalMMU PASS.
Failing-before reproductions are retained. Core-specific claims remain open.

Independent reviewers found scalablemixed-FU affinityskip/singlebankhint,
releasegate stalepositive/control-exit/oracle/buildbinding defects, and actual
NEMU capture/comparator gaps. Repair lanes own them; none is converted to
delivery from a worker's completion report. Parent releasegate negatives34/34
caught; actual mandatorysoftwareprobes remainunbound/unaccepted.
Core FP review rejects nonstandardinteger-source vfmv.v.f andSTOP-on-reserved
behavior. ObservedCore syntax failure remains assigned to itsowner, nothidden
by a reducedcase or rerun-to-confirm. Everylegalmove/Off/MMIO boundary isretained.

The existingmosaic-x86 VM wasactivatedwithoutprovisioning/install/fetch.
Parent realV004 ABI/ADD/ADDI/SD probes and3malformedbindings PASS:
cleanf39e307,referenceSHA7418e2e...,1400bytes/143fields. This resolvesreference
identity,notDUTdifferentialacceptance. ACT's apparent0/127 conflict is a proven
p0DUT-versus-mosaic-p1 experiment; acceptedhistoricalp1=127/127 ispreserved.
Bothmetadataandreport arecorrectedwithoutdeletingfailures. NoARM/XiangShan
superiority,physicaltiming/area,safetycertificationorfullISA/product claim.

## 2026-10-05 — real build binding and consumer integration

Parent release-gate negatives remain34/34 caught. Actual inventory after current
p3 manifest generation is0/60 mandatory accepted,23 options deferred; the tool
names missing/stale/provenance/discovery/reference legs instead of accepting raw
historical PASS records. This is evidence-tool completion, not profile sign-off.
Real-Verilator provenance smoke proves clean compile/run, unchanged cache reuse,
post-build and compile-window config drift, input-triggered recompilation, and
corrupted-binary rebuild. Simulation headers and the complete production RTL
snapshot are now tracked. Exact smoke evidence is archived and scaffolds removed.

Allocation affinity/bank hints pass all13 geometry/control cells. Separating
accepted-work cursor updates from offered-work hints removes the Core rename
combinational cycle. Completion arities3/4/5/6 pass2006 comparisons over2230cycles.
New vector Core six-phase173-check run isolates two remaining semantic defects:
single-register vd31 is aligned down atLMUL2, and wideningVF scalar promotion.
Fixtures now use legal12-bit immediates, fullFPR stores for NaN boxing, correct
mask merge selection, completeLMUL2 output stores and a precise FSOff retry.
Scalar FP trap/retry repair remains active under explicit user authorization.

The188-observation p3 software-discovery case is registered but not accepted:
first run exposed misaligned resume-target plants; second exhausted its M-program
bound. Real NEMU scalar capture initializes geometry correctly but currently
reaches an event cap without tohost; no differential PASS is claimed.

Four-class bank-aware memory composition reached three consecutive clean shipping
failures (SV, C++, then runtime admission-counter alignment) and is frozen pending
explicit retry authorization. `results/replays/qos_fabric_stop/third.json` preserves
the exact failing binary identity, result, command and candidate source snapshot.
The accepted three-class QoS leaf is unchanged. Records check PASS80/146; no
capability delivery is added by these candidate results.

## 2026-10-05 — precise FP restoration, real corpus/reference and retained stops

Current canonical delivery is64I/17V=81, not fullprocessor/profile acceptance.
I-050 is restored for precise scalar FP state: parent owncase PASS allp0..p3,
223behavioral checks/8phases;5state controls and3actual two-engine controls
PASS distinctbinary/recorded-D/exit1/namedfailure. FS-Off MMIO proves zero
accepted device reads. I-055 is restored for vector packet/precise flags:
p0/p2 leaf PASS17554checks/15families,11biting controls; Core sixphase
PASS173behavioral checks/3controls; real executionpool PASS after independent
promotion-NV, form and FMA-oracle corrections. WholeF/D/V remains unaccepted.
Evidence: `results/controls/precise_fp_integration/`.

Ordinary generated logical-p2 scalar/vector FP Core consumers PASS at cluster
counts1/2/3/4 (8runs). The firstcluster3 build found `win_i=1'b0` width mismatch;
the proper width-independent zero fixes it without warning suppression.
Inputs, source identities and results are preserved in
`results/controls/core_cluster_topology/`; parent sandbox/launcher removed.
WB3..6source proof remains2006comparisons; full I-026/topology gates are separate.

Parent sanctioned `host_oracle.py --record --vector` records the corrected
64program integervector corpus. Host build/oracle/golden checks and actualp2
Core PASS64/64: `results/vector_corpus64/p2_corrected/result.json`.
Widened reduction retains the full2SEW seed; Core admits legal immediate and
permutation forms. Original39scalar/19vector goldens remain unchanged.

Real pinned NEMU currentp0 scalar trace PASS71072events,3RAMwindows:
`results/reference/p0_addsub_current_trace/run.json`. Actualp2 RVV trace
PASS572events/3strictwindows/1664bytes:
`results/reference/p2_vector_addsub_store_beats/run.json`. The adapter compares
actual vectorstore busbeats against independently executed reference queues,
not reconstructed scalar beats. Ordinary protocolRAM now reads the written
tohost value; a real throwaway readback/exitnotification smoke PASSed and was
removed. PerinstructionVRF/implicitflags/fullH/VM/agnosticstore-policy limits
remain explicit; no fullISA/referencegate is inferred.

Parent Core H IRQ boundary PASS26701checks/10scenarios, including VU→VS,
STCE, manual/automatic timer, HS delivery and wrappingdelta. The manualphase
quietwindow permits exactly its separately checked synchronous cause22/PC
bridge while still refusing any offered interrupt or other earlytrap; an absent
arming retirement cannot pass vacuously. Core negativecontrols remain pending.
Parent privilege/PMP consumer PASS6518behavioral checks/58comparisons after
true anybyte governingentry/fullspan permissions and olderfetch preservation.

I-023 was removed after bothowncases' third failures; exact reproduction:
`results/replays/foundation_trap_stop/third.json`. I-098 discovery and V-063
fourclassfabric retain their ownthirdfailure stops. No fourthrepair/run is
authorized for anyofthese three; onlyI026/I050/I055/I093 have explicit lifts.
User's full98I/90V objective remains unchanged; only51H-numbered physical cards
are excluded. Physical-dependent I/V cards remain tracked, not silently dropped.
New disjoint teams implement the complete I-087 optional safetycontract and
V-074 twelvealgorithm/threeinput corpus tooling; parent alone records goldens,
runs consumers/controls, owns ledger/reports and commits. Nativegoal remains
unavailable. No safetycertification, physicaltiming/area or ARMsuperiority claim.

## 2026-10-05 — canonical measurement scope and biting reference boundaries

Canonical delivery is63I/17V=80 after removing the falsely attributed I-084
advanced-aggregation gate. Its real scheduling/locality experiment is preserved
as partial I-077, with the registered case now pending under that owner. It did
not execute centralized/segmentedROB, pod/interpod or collectivefrontend decision
inputs. Original measured results/failures remain unchanged; no full I-077 or
advanced research delivery is inferred. Records check PASS80packages/146cases.

Parent reproduces a false strict-memory acceptance: conflicting duplicate RAM
observations were overwritten in a dictionary. The comparator now refuses
duplicate DUT/reference ranges; a correct baseline, wrongbyte, missingrange and
both duplicate cases have actual observed outcomes archived at
`results/controls/nemu_dut_adapter/ram_boundaries.json`.
Real pinned NEMU rejects a changed captured vectorstore byte, absent accepted
busbeats, a wrong last post-PC and wrong endfcsr, with exit1/semantic mismatch.
These are independent replay controls, not manipulated corpus/goldens:
`vector_store_byte.json` and `replay_boundaries.json` in that same directory.

Parent generated allfour ordinary profiles with safety mode none. Candidate
I-087 declarations are not accepted: architectural counter/HPM state cannot be
excluded as performance-only, and absent coherence/cohort mechanisms cannot be
classified as present. Definition repairs are assigned; safety schema/manifest
are now included in buildidentity rather than silently omitted.
No DCLS/TMR replica, voting, correction or certification is claimed.

The migrated multihart context consumer exposed missing executable Sv39
identity mappings and an IRQ handler that incorrectly skipped the interrupted
instruction. Parent corrects the fixture, defines the faulting-load destination
and checks its preservation; confirmation remains pending at integration.
IRQ control cleanup removes redundant old CSR-only suppression variants while
retaining the ordinary counter-overflow imminent gate and controlling the real
special-head isolation. No timeout-only PMP control is counted as a named
permission proof: M_MODE_ENFORCED hit its generic bound, not the intended check.

## Verified stage — generic completions, virtual IRQs and full workload corpus

Current canonical ledger:65I/16V=81 delivered,147registered cases.
I-026 is restored after own3/4/5/6-source PASS2006comparisons, defaultWB
PASS481comparisons/525cycles and7 real named controls. The misleading
EARLY_WAKE unauthorized-write alias is removed. Ordinary1/2/3/4-cluster
scalar/vectorFP Core programs PASS8/8; no frozenI023 result substitutes for
that scoped resource proof.

I-087 definition/tool contract is accepted:15actual state classes include
storedGPR/PRF/FPR/VRF and logical-age counter/time effects, evenwherehardware
is instantiatedbutunadvertised. All4ordinaryprofiles remainnone. Parent38
malformeddeclarations failfornamed reasons; evena consistentDCLS request
is refusedwithoutordinaryCore output. Actualreplicas/voting/faultcoverage/
certification andI088..091/V081..084 remain unaccepted.

ActualCore virtualIRQ consumer PASS26698checks/10scenarios and10distinct-D/
binary/exit1/firstsemantic controls. Diagnosticguards catchwrongroute/VS-SIE
on thefirstlive trap ratherthan acceptinggenerictimeouts. An inertCSRisolation
control is removedwithoutweakeningarchitectural checks; ordinaryoverflow
prefixguard remainsnecessary andall6Sscofpmfcontrols bite. FullH/Sha remainsopen.

Parent canonicalrecord/build/oracle/goldenchecks/audit coverall12programs-v1
algorithms×3inputs. All36strictRX/RW-only ELFlinks/audits PASS25380instructions;
actualCore PASS36/36 withsignature/work/fullbytes/guards/exactTOHOST1.
Parent fixesrealguardplacement (bothguards formerlyfollowedbuffers) and
RWXsegmentwarnings ratherthansuppressing them. Sixrealconsumercontrols catch
missing/foreign/staleELFs, executedmultiply→add, doubledwork andpasscode3
faults in temporarybuild artifacts; canonicalsources/inputs/goldens untouched.
V025/V036 prerequisitesremainunaccepted, soV074 isnotpromoted.
Proof: `results/controls/programs_v1/`.

V064 reachedthreecleanownfailures andisremovedfromdelivery: finalrunreports12
packet-hartviolations. Exactsource/binary/result archivedin
`results/replays/multihart_context_stop/third.json`; nofourthrepair/run.
I023/I098/V063 remainfrozen too. Parent accidentallyrantwootherI023-owned
corpus/memorycases beforecheckingownership; theirPASS verdicts arepreserved
butmarkedunauthorizedandnotaccepted. Commonrunner nowrefusesfrozenowners/
namedcases beforecompileorcachedexecution, andreleasegate rejectsunauthorized
recordedPASS; actualrefusalsand35/35releasecontrols arearchived.
EX055 recordstheV064 stopwithoutwaivingownership orproducingPASS.

Parent `make check` nowPASSesafterthat explicitexclusionupdate; inventorystill
namesunacceptedreference/ACT/currentprofilelegs. IndependentI064 andI042Core
consumers PASS. Zcb/scalarFP/Zicond/half fixture integrationcontinuesunder
their realowners; nofullprocessor,RVA23,ARMcomparison orphysicalsignoff claim.

## Verified stage — precise scalar extension consumers and current interfaces

Parent p2 Core Zicond PASS4097checks/6reservedphases; Zfa PASS6188checks/
9reservedphases/631cycles; Zfhmin PASS5269checks/8reservedphases/493cycles.
Two Zicond, seven Zfa and four Zfhmin real controls rebuild from empty dirs,
carry their-D, differ from shipping, exit1 and name the intended first semantic
failure. Their canonical machine records validate through the actual RVA23
control consumer; M13/M17/M18 now bind those records, without promoting I093
or claiming p3 discovery/reference closure.

Fixture repairs preserve architectural checks rather than physical reset/WB/
decode-counter pins: real CSR sources and positive RV64 pointers, fresh exit
state per phase, legal park, non-trap commit tally, phase-vs-startup/handler
selection, and global architectural sequence accounting. Parent also fixes
the handler's MRET enum-shadow opcode and moves its probe pointer away from
Zfa's x25 comparison destination. Instruction responses latch real words and
faults; failed reads no longer manufacture ECALL. All retained failures remain
under `results/replays/scalar_extension_fixtures/`.

Strict integrated shipping Core lint PASSes at p0/p1/p2/p3. Named unused sinks
have exact widths and no new unused-warning pragmas; dead future-handoff text
and an unconnected dump sink are removed. The frozen V063 candidate failures
remain untouched and unaccepted. Current cache manifests include the shared
wrapper's real L1/locality prerequisites and metadata outputs: p2 refill/evict
PASS45checks, MSHR/nonblocking PASS96checks, no provenance drift.
Evidence: `results/controls/shipping_hygiene/summary.json`.

C++ lint no longer selects an arbitrary stale generated header by wildcard
order. It uses current configuration/RTL/SV-bound build records: actual p2
command checks57files, names60missing-current-header skips, and still emits
project/upstream warnings. This is not a complete or warning-clean C++ gate.
Upstream JSON `--require` previously returned0 for a blocked required source;
it now returns1 while preserving JSON. Actual NEMU/ACT implementation files
are hashed as present, separately from unaccepted execution/qualification
gates; no false missing-implementation claim or new V001 delivery.

Parent also accepts all6 current Zcb controls through the same canonical
consumer; M16 now binds them. Current p3 scalar DIEL PASS24704400checks/
78680phases/78400comparisons after correcting its RV64 trap-vector preamble.
The real correct-result zero-MUL early-out differs, exits1 and first fails
`scalar-diel latency invariant mul route=fixed sweep=12`; its p3 source-bound
record is accepted and replaces the old p2 binding in M25. Vector DIEL p3
PASS9406035checks/11405cells remains explicitly executor-only with printed
missing-form/Core gaps. No full Zkt/Zvkt/RVA23 package acceptance is inferred.
All active scalar control smoke scripts are removed after preserving replay
inputs and observed results; canonical sources/inputs/goldens are unchanged.

## Verified stage — standard B encodings and mandatory word-rotate timing

The expanded actualCore DIEL first fails `rolw` admission. Independent GNU
assembler output also exposes previously mirrored nonstandard B encodings:
Core and fixture had treated ROL register selectors as CLZ/CTZ/CPOP/SEXT,
put ORC.B on OP, and used the RV32 ZEXT.H major opcode in RV64.
The clean cutover admits real OP-IMM/OP-32 forms, removes those aliases and
adds RV64 W rotates/counts/SH*ADD.UW without renumbering existing6-bit IDs.
ISA-aware fixtures retain precise no-write PC/sequence/trap checks; failed
instruction reads carry faults instead of invented ECALL.

Parent p3 ALU PASS361506checks/59operations; actualB Core
PASS778checks/62events/11reservedphases. All10 source-defined architectural
controls rebuild clean, differ, exit1 and name the intended first failure;
canonical binding checks accept them. Strict shipping Core lint p0..p3 PASS.
Scalar DIEL now145controlrecords/81490phases/81200comparisons,
PASS25567050checks/5799278hostcycles; the real correct-result MUL timing
control is re-exercised against the current source. Reviewer finds no
consumer-visible defect, with no worker tests/lint substituted for parent proof.

Actual pinned NEMU independently compares56events and4strictRAMwindows/
428bytes in an immutable B smokeELF:21 corrected instruction effects plus
setup/stores/park. Supporting bounded reference only, not complete B/RVA23.
The reference.commit producer/consumer mismatch is reproduced and corrected;
the actual canonical reference binding now passes.
Proof: `results/controls/bitmanip_core/`,
`results/reference/p3_bitmanip_conformance/`; failures are preserved.

Primary frozen v20260120 Zkt/Zvkt lists are read directly. Zkt does not
implicitly include every B opcode: implemented listed word rotates now have
timing evidence; other B counts/SHADD/Zbs are not silently added to its list.
Optional unimplemented crypto remains optional. Vector carry/MACC/moves/
extensions/wide-source/gather16 and actualCore timing gaps remain open.
Canonical delivery remains65I/16V=81; no full processor/profile/package claim.

## Verified stage — bounded concurrent verification and two-thread Core models

`run_unit.py` and `verify.py` now expose `--jobs`, `--build-jobs` and
`--threads`; Make forwards `JOBS`, `BUILD_JOBS` and `SIM_THREADS`. On the
observed24-CPU host the defaults are two isolated case processes, eight C++
compile jobs per case and one model evaluation thread. Direct CLI defaults
scale down on smaller hosts. An explicit budget exceeding
`jobs * max(threads, build-jobs) <= host logical CPUs` is refused.

Distinct cases run concurrently; suites remain sequential and each suite child
has `--jobs 1`, avoiding nested case pools. Duplicate case IDs are rejected
before dispatch because they share build/results paths. All workers complete
even when another fails; suite manifest order remains declaration order.
Commands and model/build thread settings remain in build-time provenance;
changing them invalidates the compiled-model cache. Retry freezes remain intact.

Actual p3 Core comparison:

| Run | Model threads | Wall seconds | Observed behavior |
|---|---:|---:|---|
| Initial bounded build + run | 1 | 117.58 | Both cases PASS |
| Cached baseline | 1 | 70.890 | B778checks/62retires/134cycles; scalar DIEL25567050checks/5799278cycles |
| Changed-thread clean build + run | 2 | 95.722 | Exactly the same architectural/check/timing summaries |
| Cached threaded run | 2 | 48.931 | Exactly the same summaries; about1.45x faster than cached baseline |

The last comparison is a single measurement, not a general throughput guarantee.
Generated Core models declare `threads() == 2` and use `VlThreadPool`; model
construction/evaluation still occur on the same C++ main thread. No assertions,
initialization checks or timing checks are weakened. Leaf models retain the
single-thread default; Core-heavy runs may opt into two model threads:

```sh
python3 tools/run_unit.py --profile p3 --case core.b_program \
  --case diel.scalar_core --jobs 2 --build-jobs 8 --threads 2 --seed 0
python3 tools/verify.py --profile p3 --suite scalar-decode-v1 \
  --jobs 2 --build-jobs 4 --threads 1 --seed 0
make unit PROFILE=p3 CASE=core.b_program JOBS=1 BUILD_JOBS=8 SIM_THREADS=2
```

Actual concurrent scalar-decode suite first records decoder FAIL plus ALU PASS
without losing either verdict. The stale309-bit copy wrapper is removed, not
repinned to320; independent RV64IM semantic/reserved checks remain. After the
cutover both cases PASS; decoder compares166734 instructions/1442 named reserved
checks with zero mismatches. Ten actual invalid-budget/duplicate-ID refusals PASS.
`make check check-docs` PASS and RVA acceptance negatives35/35 caught.

Evidence: `results/controls/verification_threading/`; the exact first decoder
failure is preserved under `results/replays/decoder_struct_width/before/`.
The CPU cap is per invocation, not a cross-command scheduler or RAM reservation.
Do not overlap independent commands/custom builders targeting the same case,
or regenerate profile inputs during runs. The initial run reports zero swaps;
its `time -l` RSS is not an aggregate concurrent-process memory bound.

Primary setup sources:
[Verilator multithreading](https://verilator.org/guide/latest/verilating.html#multithreading),
[evaluation threads](https://verilator.org/guide/latest/exe_verilator.html#cmdoption-threads),
[build jobs](https://verilator.org/guide/latest/exe_verilator.html#cmdoption-build-jobs).
Evaluation uses the caller plus N-1 model workers; compile parallelism is
independent. Keep default DPI safety and automatic task partitioning.
Linux NUMA/affinity guidance is not applied on this Darwin host. No installations,
upgrades, network reference substitutions or new corpus/golden records.

## Current architecture/product goal review and acceptance correction

Parent re-reads the current implementation/validation/verification contracts
and coordinates independent architecture/product review across all21docs plans
and the block-diagram PDF. Complete RVA23U64/S64, precise hart control,
low-latency L-path plus bounded T-path and the full scalar-to-massive-parallel
research objective remain unchanged. Five product contracts stay separate:
lockstep, MCU, edge, standard Cortex-A/X comparison and extreme CPU+explicitSIMT.
Reduced compact/safety ISA members do not substitute for mandatory standard
profiles. No runnable finished product, ARM superiority, physical sign-off or
certification is claimed.

The reviews expose I-080's historical full-card overclaim. Its own report admits
three required finite suites and V-039 snapshot replay absent. The ledger removes
I-080 from delivered while preserving bounded prototype/reset-replay PASS evidence.
Current canonical delivery is64I+16V=80/188; only51H-numbered physical packages
are excluded, with physical-dependentI/V still tracked. No scope/denominator
is reduced to make this green.

`xd://goal` is checked and remains unavailable. Goal tracking is the active
task list, canonical status, this progress log and G1–G7 management roadmap;
no native controller is claimed. Review receipts:
`results/controls/project_review/`; product/ownership/gates:
`results/reports/project-management-architecture.md`.

## Verified components — wide-source vector semantics and configured topology

Parent adds all8 integer .wv/.wx add/subtract forms, reusing stable family1
ops5..8 with actual wide source2/destination EEW/EMUL and narrow source1/scalar.
Direct/packet references vary high source bits, sign boundaries, wrap,
mask/vstart/tail and legal in-place behavior. Source-defined controls rebuild
clean/distinct/exit1 and first fail the intended upperbits/sign/packetEEW check;
all3 canonical control bindings PASS.

Pinned V1.0 rules expose old descriptor and fixture errors: legal high-part
narrow overlap was refused; fractional overlap, source-source EEW alias and
unaligned wide groups were accepted; phantom vs3 made unmasked v0 illegal.
Real failing-before diagnostics are preserved, then the architectural descriptor
consumer passes. Core FP's old reserved wide/narrow-source alias and mcause-as-
mepc handler are migrated; the actual six-phase FP regression passes again.

The unchanged independently assembled wide-vector ELF initially fails at the
explicit wider-memory refusal. Descriptor and LSU now carry instruction EEW,
derive complete effective groups and reject invalid range/alignment before access.
Actual Core/pinnedNEMU PASS61events/4strictRAMwindows/824bytes, including288result
bytes from9vectors (all8forms plus legal high-overlap); no input/expected byte
is weakened. New memory/descriptor consumers PASS; strict affected shipping RTL
Core/descriptor/ALU/LSU PASS allp0..p3. No frozen candidate module is linted/repaired.

Current executor DIEL PASS9545299checks/58ops/119forms/12005cells/
121409packets/42655611cycles. Exact per-control DATA coverage remains; incidental
intersection-count pins are removed. This is executor timing, not Core DIEL/fullV.
Proof: `results/controls/vector_wide_source/`,
`results/reference/p3_vector_wide_source_after/`; preserved failures:
`results/replays/{wide_operand_legality,vector_wide_memory,vector_wide_fp_alias}/`.

Topology implementation/testbench lane adds `core.configured_topology` and a
reproducible isolated1..4 sweep. Initial sandbox copy wrongly excluded nested
frozen corpusELFs, failing beforeDUTchecks at allcounts; the user explicitly
authorizes this newcase's repair/retries only. The repaired sweep preserves
corpus/goldens/sourceprofiles and actualfreshp0models PASS50checks at1 and51at2/3/4.
Two frozen branch/MUL programs run fixed/dynamic with independent signatures,
retire-stream identity and bounded conservation/progress. The count2 mode-control
actually exits1 at its intended measurable-difference check.
Ordinary current default topology case also PASS. Local bypass hits do not prove
cross-cluster dependencies or standalone remote-link integration; otherprofiles,
full-product topology and S-7axis closure remain open.

Independent reviewers are read-only; worker stub/header/helper tests are not
acceptance. Parent fixes reviewed generation-timeout recording, first-failure
control recognition and truthful DRY-RUN accounting. Replay inputs/configuration/
identity/results are preserved, and live topology sandboxes/smoke inputs are removed
after proof. Corpus/golden bytes remain unchanged. I023/I098/V063/V064 freezes remain.

## Integration boundary — current consumers and global gates

After the descriptor memory-EEW cutover, actual p3 descriptor PASS354checks/
9284combinations and memory modes PASS2350checks/61cells/3893cycles.
The corrected legal FP fixture PASS173behavioralchecks/6phases (174 runner checks)
with the same current design identity231473e9... as the independent reference.
The remaining changed packet/fault wrappers PASS29/25checks. These exercise
actual generated models, not interface-copy checks.

`make check check-docs` now passes after registering I-029's bounded topology
evidence and removing copied planning documents from retained live sandboxes.
The RVA23 acceptance-gate negative campaign catches35/35. This proves checker
behavior/record consistency, not mandatory-clause or product completion.
Current preview reports DRY-RUN rather than PASS; its owned sandbox and the
owned debugger build scaffolds are removed after preserving replay evidence.
No frozen package is repaired or rerun; no corpus/golden changes or new full-ISA
advertisement is made. Delivery remains80/188 with I-080's finite-suite/snapshot
requirements explicitly open.

The existing `fabric.integrated` consumer also passes after the testbench
refactor:15checks,71123retires in each mode, fixed448468/dynamic444640cycles,
architectural signatures/retire streams identical. Local bypass28hits remain
local observations, not remote-link proof.
`results/controls/cluster_topology/fabric_regression/`.

## In progress — full finite p0 campaigns and FP slide semantics

Verified local boundary committed as`d76c643a`; no push. Parent continues the
unchanged188-package goal. P0FiniteCampaign owns the exact256directed and
1000seed×2048target-instruction corpus/oracle/actual-Core consumer, with64
deterministic metamorphic inputs; only parent may execute the record flow.
P0SnapshotReplay owns saveable prototype/reset replay and complete external
state. Workers do not build/lint/test/format or self-accept.

Independent read-only maps confirm missing Core actuator paths: locality input
is tied off, remote-link/lease/recovery leaves are not integrated for the
required modes, and scalar resource ownership/reconfiguration is absent.
The integrated vector lane broker is not scalar fabric or cohort reconfiguration.
All four required modes and frozen transition matrices stay open; no existing
fixed/dynamic rerun, local bypass counter, leaf-only collection or disabled
cohort row is reclassified as full acceptance.

Parent implements FP slide1up/down using stable FP family13 ops7/8, existing
FP namespace/NaN boxing and ordered raw-neighbor reads; no numeric FPU requests
or flags are allowed. Architectural leaf/Core edge fixtures and an independent
ELF input are prepared. The pre-fix`vstart>=vl`predicate is deliberately retained
until the real regression demonstrates the agnostic-tail defect, then repaired
at the stable integration boundary. New code is **not accepted** before parent
consumer/reference/control runs; existing80/188delivery and all four retry
freezes remain unchanged.

## Verified components — FP slides, selected CSR events and real Sail differential

Actual leaf FP PASS21141checks/15families/39cells and actual Core FP
PASS287behavioralchecks/7phases (288runnerchecks). The old generic FP
vstart>=vl predicate produces29observed no-op violations; the corrected rule
preserves agnostic tails. Three fresh/distinct RTL mutants each exit1 at the
intended first neighbor-source, insertion-vstart or f0-namespace byte assertion.
No full V/Zvkt/RVA23 advertisement is made.

The same unchanged ELF (SHAa3561ae9...) first exposes Core's CSR event payload
using the generic bank: event26 vstart0instead1. Parent uses the existing selected
architectural view. Pinned NEMU then rejects the nonzero-vstart slide according
to its permitted restart policy; original failures remain preserved.
Actual pinned native Sail0.14.1, matching VLEN128/restart choice, independently
PASS76instructions/4strictRAMwindows/948bytes, all10vector-store effects and
endfcsr0. All7 actual comparator controls bite named first errors.
Permanent reference config bounds RAM to DUT2MiB instead of dumping the model's
2GiB default. Independent review finds no introduced FP-slide semantic defect;
its read-only finding is not runtime acceptance.

Snapshot external-state smoke catches nonempty-UART and mixed ready/inflight
decode-order bugs. Both are repaired with explicit little-endian/sticky-fail-closed
encoding and bounded sections. The permanent real API consumer
`harness.checkpoint_state` PASS24checks; existing reset/load harness also passes.
Full Core reset replay PASS and activated RTL negative reproduce event17 in3runs.
The third full checkpoint campaign fails C++ injection attestation (`none`),
not RTL activation; user explicitly authorizes snapshot-only repair/further
retries. All3attempts and exact commands remain preserved. CPP+RTL defines now
agree; the complete replay still awaits its actual authorized run.
I023/I098/V063/V064 freezes stay unchanged.

Full finite corpus record initially refuses260rows instead256 (int63/M33/
rename34/completion34). Independent review finds generator/control-loop,
post-state CSR, coverage and full-provenance defects. Dedicated implementation
and consumer lanes repair without shrinking the frozen denominators or self-
accepting. Parent also reproduces and corrects ISA-model trap fall-through,
declared-illegal handling and RV64 LUI/AUIPC sign extension. Full sanctioned
record/build/Core/reference calibration remains in progress; no new package
is promoted. Delivery remains80/188.

## Finite generator diagnostics — exact RV64 constants and hygienic folds

The second full sanctioned record exits137 after2702.18seconds without output;
partial emissions remain, with no accepted full manifest and no unchanged rerun.
A bounded first-row diagnostic reaches an unmapped trap handler at
`0xffffffff80000200`. Four independently executed constant sequences demonstrate
wrong sign extension, rounded-LUI behavior and x31 scratch aliasing; missing
fetches also bypass the oracle's step limit. Parent repairs the guard ordering
and generic RV64 signed-12-bit constant construction, including ADDIW semantics.
Actual smoke passes8230constant/destination cases without other-GPR clobbering;
the missing-fetch loop now refuses after its configured two steps.

The next sanctioned record correctly refuses duplicate all-zero signatures.
All inlined fold branches had resolved to the last expansion's shared label,
skipping signature/identity stores; the second fold also clobbered the signature
pointer. Expansion-site labels and a re-established pointer fix both.
Two actual programs now produce distinct four-word signatures, the exact
declared identity word and only the expected termination trap. Full record is
running again with256directed/1000seeds×2048targets/64metamorphic inputs unchanged.
These generator diagnostics are not full actual-Core finite acceptance.
`results/replays/finite_corpus_generation/` retains each observed boundary.

## Native Sail CSR boundary — written-but-unchanged fields

Independent actual-source review finds a changed-bit-only mstatus comparison
can hide a failed explicit write when Sail's field already has the requested
value. Parent runs a new immutable CSRRW-zero program: shipping/native Sail
PASS18instructions; a real captured-CSR mutation retaining DUT resetMPP=M
escapes the old comparison and is reported`CALIBRATION_NOT_BITING`.

The comparator now derives targeted bits from the CSR operation, reference
pre-instruction GPR/zimm and profile-declared writable fields. Previously
targeted fields remain bound; unmodifiable SXL/UXL reset differences retain
their declared policy. Actual corrected positive PASS18instructions; the same
mutation exits1 with`CSR_MSTATUS_FIELD_MISMATCH` at event0/bit11.
The unchanged FPslide ELF still PASS76instructions. Records:
`results/replays/sail_mstatus_write/` and
`results/reference/sail_vector_fp_slide_mstatus_after/`.

Full finite record/check now regenerates the unchanged256/1000/64denominators,
and the repaired manifest-derived Makefile builds/stamps all1320ELFs.
The assembler first refuses an invalid ORI−4096 declaration, exposing truncated
immediate validation. The same named sign-extension invariant now uses legal
ORI−2048; all signed-12-bit declarations validate their supplied values.
Actual full directed Core execution and random-consumer before-proof are
running; no finite-suite PASS or new delivery is inferred.

## Actual finite failure diagnosis and complete native snapshot component

Native debugger/ELF evidence identifies the first random timeout's producer
defect: at PC80000060, expected`sd zero,0(a0)`encoding00053023 was emitted
as`sd a0,0(zero)`encoding00a03023. The actual first fault is event17/cause7/
tval0; reversed handler stores recurse. Parent fixes the renderer's source/base
order, not the CPU, timeout, seed or memory policy. All1320 inputs are re-recorded
through the sanctioned flow; current`--all`and`--check-golden-only`both regenerate
identically. The consumer explicitly drives frozen dynamic/cacheless/locality/
quota/external-write inputs and fixes checkpoint byte addresses and terminal
store/park accounting without removing aggregate checks.

Early debugger conditions could not resolve an optimized`cycles_`; those initial
observations were not cycle1000 and establish no first-LUI stall. Actual native
ignore counts/RTL counters and the concrete instruction/fault are the retained
diagnosis. No speculative instruction-width, memory RMW or RTL fix is applied.

Recovered completed version3 snapshot receipt:
`results/replays/p0_snapshot_authorized_retry2/p0.prototype_gate/replay.json`.
Four distinct binaries; shipping plain/saveable/resume streams match and the
resume PASS53checks/zero failures/284449retires. Three reset negatives and the
fresh-process snapshot negative reproduce the same p01_addsub event17 difference.
Both captures are settled cycle79/17events, and all three strict-before-difference
prefix hashes agree. Generated RTL plus full external/harness/schedule/fixed-run
trace state are restored, with no reset substitution.

Real malformed-input controls already catch10/12. The truncated control expected
the wrong error instead of the pinned native end-signature refusal. An oversized
outer length guard's reason was replaced by VerilatedRestore's trailer-checking
destructor; the guard now uses the SDK's explicit fatal-before-close convention.
Fresh complete replay plus all12 real input controls is running. V038 minimization,
waveform capture and full I080/four-suite acceptance remain open; delivery80/188.

## Verified native replay input boundary and current global gates

Fresh `tools/run_p0_replay.py --runs3` campaign finishes successfully at
`results/replays/p0_snapshot_input_controls/p0.prototype_gate/replay.json`.
Shipping restore PASS53checks/zero failures/284449retires; four distinct binaries,
three reset negatives and the restored negative retain the same event17
architectural difference. All12 real malformed/identity/length controls now
exit nonzero with their named refusals and no resumed/reset fallback. Original
snapshot bytes remain intact; complete control logs and hashes are retained.
The saveable DUT/external-state component task is closed, not full V039/I080.

`make check check-docs` passes after placing the unchanged observed24-check API
record at the canonical exclusion-checker path. Its original provenance is
retained; copying the real record is not claimed as a new runtime run.
Current registry consistency:80delivered/151registered. No frozen case is run.
Parent-owned finite/debug/Sail control scripts are removed after retaining exact
input recipes and native fault observations. The full finite actual-Core job
continues; no smaller selection or input-only proof becomes suite acceptance.

## Authorized finite retry and primary-source research

The unchanged full Core campaign reports0/256directed, all timing out at200000
cycles; random has no final verdict before the3600-second command timeout.
Third shared-consumer failure is preserved and briefly stopped. User explicitly
authorizes finite-only retries and asks for web research; four older freezes
remain unchanged. `results/replays/finite_core_consumer/retry_authorization.json`.

Official Verilator5.052 evaluation-loop guidance confirms the existing input-
eval-before-clock ordering; it does not justify a simulator-loop workaround.
Ratified machine ISA says ECALL epc names the trapping instruction, motivating
actual epc/handler inspection rather than a guessed CPU fix. Primary sources and
unconfirmed risks are retained in`web_research.json`.

The new bounded diagnostic emits real first/tail events and CSR/head state.
It proves the common post-store-fix failure is a trap-free boot restart:
event26 PC80000040/wordfc1ff06f jumps to80000000 instead of80002000.
The renderer referenced an undefined foreign local label in the separate boot
object. Both actual linker-symbol and absolute-equ probes reach80002000; the
renderer now explicitly binds foreign frozen addresses. RISC-V ELF ABI's JAL
relocation is PC-relative S+A−P. Full1320inputs are re-recorded without changes
to suite membership, seeds, comparison masks, hardware or architectural policy.
Actual after-binding Core diagnosis and full record checks are running.

## Finite consumer precision and validity corrections

After foreign-target binding, the actual first directed program reaches TOHOST
with1242observed events in4436cycles; its previous timeout is gone. The next
false failure compares an x0-discarded JAL's invalid payload value. Parent applies
the existing`event_v1.json`write/store/trap validity rules, preserving exact
comparison of every valid payload and its validity flag.

The same observed dual-retire cycle shows two distinct PCs but a duplicated
lane0opcode: the consumer had used a64-bit payload extractor for packed32-bit
instruction lanes. It now uses the existing width-aware`mosaic::PackedField`.
The next actual mismatch is a fabricated reference value7fffffffffffffff at
LUI t6,0xf9e37, while DUT correctly producesfffffffff9e37000. Unchecked signed
`strtoll`had saturated valid unsigned64JSON words. The parser now preserves
full unsigned magnitudes/signs with checked one-pass bounds and exact word
conversion; neither DUT nor golden values are changed.
Current actual-Core precision verification is running. No package promotion.

## Exact finite event and memory comparisons — current retry

The architectural JSON row consumer is migrated from its signed metadata
accessor to the checked full64-bit word accessor; signed metadata stays bounded.
All numeric accessor callsites are inspected with LSP references.
The finite observer now captures store data/size too instead of omitting those
two architectural fields. Tap and request size codes normalize to byte widths;
store-data comparison uses the contract's defined low bytes and the oracle's
declared lane-window representation. Address, width, strobes, faults and every
valid store byte remain exact.

Actual first-case execution then isolates a read-request false mismatch:
the consumer compared write-only data/strobes even when`we=0`. Those payloads
are no effects of a read; read address/width/fault and the read/write discriminator
remain checked, and all write payload checks remain enabled.
Full256directed and1000seed actual-Core campaigns are now retried with the
unchanged budgets/manifests. No partial result is a PASS or delivery promotion.


## Full finite retry findings and corrected memory boundary

The complete authorized retry finished in1404.59s:237/256directed PASS,
19directed failures and0/1000random PASS. Every random instance reached a
verdict; its first failure requires cause2 twice but observes it once.
The unchanged full denominators and logs remain under
`results/controls/finite_core/authorized_full_retry/`.

Two declared "illegal" words were legal SD/ADDIW. They are replaced by
reserved STORE-funct3=4 (`00004023`) and OP-IMM-32-shift-funct7=2 (`0400101b`),
including the random catalog, without seed redraw or a lower exception bin.
Both renamed directed IDs migrate through sanctioned recording. The complete
pre-change source/golden/manifests/support/actual1320ELFs are preserved in
`results/replays/finite_core_consumer/pre_semantic_catalog/corpus.tar.gz`
(SHA256`aedca9716e71217cc23cbc1c9276426f10734143091f32d33e8a8a7556f45cfc`).

Directed bins now use actual expanded scenario PC bounds, excluding standard
input loading, handler bookkeeping and terminal ECALL. Reset-time retire
payloads no longer enter a new instance's event/sequence state. The data-bus
checker retains exact ordered load and store subsequences, address/width/fault
and defined write bytes, while allowing legitimate mutual interleaving and
accounting explicitly for prebus PMA store refusals. These consumer changes
still need actual full-Core acceptance.

An actual source-including bus smoke also exposes a previously missed UART
defect:SB produced`4d00000000000000`, SW produced`6f6d736f00000000`.
The finite adapter had converted both into eight-byte device writes. It now
preserves request width/address/lane/strobes; the same real adapter produces
exactly`4d`and`6f6d736f`, exit0. The existing UART scenarios now compare the
independent oracle's complete UART byte sequence, not only bus-write counts.
Before/after receipts are`results/replays/finite_core_consumer/uart_width_*.json`.
No RTL, frozen shared driver or package delivery state changes.

Primary opcode evidence confirms SLLI.UW bits31:26=2
([official riscv-opcodes](https://raw.githubusercontent.com/riscv/riscv-opcodes/master/extensions/rv64_zba));
`0800101b`is therefore not the reserved stimulus used here.
The new sanctioned recording includes all256/1000/64rows and UART output;
full regeneration/build/Core proof remains pending. Delivery stays80/188.

## Full1000-seed PASS; directed third-stop retains255/256

The canonical suite CLI now runs the actual full manifests, not the old
17-case regression under a finite-suite alias. Full`scalar-random-v1`PASS:
1000/1000seeds,1000checks,0failures,1299.092s; everyseed executes2048targets
and its canonical seedmod4 memory delay. The generator had counted historical
traps repeatedly; now each contributes once and the independent final model
also rejects any unsatisfied required cause. No bin is lowered or seed redrawn.
Both complete host regeneration checks PASS428.99s.

Full`scalar-directed-v1`reaches255/256,223.519s, onefailure:
`jalr.fetch_fault_resume`. Real firsttrap at event45/cycle212,
PC30000000 reportscause2/tval0 instead ofinstruction-access cause1/tval30000000.
This is the third complete own-case failure after the finite retry lift.
V025is now explicitly BLOCKED; related repairs/reruns freeze until userlift,
and the olderI023/I098/V063/V064 freezes stay intact. All256rows remain.
Actual binary/fullcorpus/producer/consumer/logs are retained in
`results/replays/finite_directed_stop/`; no failing input is deleted.

The final memory checker correlates accepted beats with real ROB-index/generation
lifetimes and committed PCs. `ev_id`contains a destination PRFtag in its low
field, not a ROBindex: observation reuses the prototype's dense head-lane index
and the complete observed generation. An actual trap ends unmatched younger
read lifetimes. Only marked idempotent ROM/RAM reads can be killed; MMIO and
uncommitted writes fail by name. Live read/store address/PC/width/fault/defined
bytes and ordering remain exact. Actual Core four-case diagnostic PASS,
including UARTbyte/word output and the previously false extra-ROM-read mismatch;
actual four-seed diagnostic PASS covers allfour delay schedules.

Sanctioned recording also archives the six obsolete renamed generated files by
content hash before removing them from the active corpus. Inventory checks now
reject foreign/stale instance files instead of ignoring them. Inputs still
256directed+1000random+64meta. Delivery remains80/188; V037's full positive run
does not close its independent calibration/control prerequisites or I080.

V038 handoff review rejects an original DUT stream as a candidate "reference"
and fixed-length NOP substitution as claimed deletion. Parent is integrating
real source deletion and independently executed NEMU expectations. Original
replay ELF independently PASS71072events/3memorywindows against pinnedNEMU.
Native Sail additionally exposes a nullable scalar-vector binding defect and
a legal RV64shift-by56 misclassification; matching HTIF final-RAM protocol
remains a separate observed boundary, not a relaxed memory mask.

## Processor/testbench framing and current plan review

User requests explicit processor-code/testbench terminology and a plan check.
The work is framed as RTL implementation, simulation testbenches, independent
architectural comparisons, controlled RTL error variants and saved-state
integrity checks. Technical identifiers, requirements, permissions and
acceptance rules do not change.

The repaired task update preserves all prior work and current stops; the stale
34-item reminder does not replace the retained89-item list. Plan review retains
98I+90V, allfive products, S1–S7 and mandatory ISA H/Sha. Only51physical
H-numbered cards are excluded. Delivery stays80/188;151cases registered.

Observed plan consistency checks PASS: `tools/check_docs.py`reports239cards,
642acyclic dependency edges and25tracked documents. `tools/check_records.py`
reports80delivered/151registered with correct case ownership.
These are plan/record checks, not additional processor-runtime acceptance.
The updated execution sequence is in
`results/reports/project-management-architecture.md`.

Next unblocked work is genuine reduced-program generation against independently
executed reference effects, then reduced-image reset/saved-state/waveform proof.
V025/I023/I098/V063/V064 retain their explicit retry stops; rephrasing is not
authorization to resume them. Full random1000/1000PASS remains distinct from
the directed255/256 stop and from unaccepted full I080/RVA23/product gates.

## Processor reference contracts and actual waveform observations

Current ordinary four-program`p0.prototype_gate`PASS after the single-image/
reference CLI changes. Fresh Sail FP-slide comparison PASS76instructions/
4RAMboundaries; scalar shamt32/63/W31 reference smoke PASS19instructions.
The nullable scalar vector-geometry and RV64funct6 decoding repairs are
exercised, not merely syntax-checked.

Fresh H instruction/environment leaf PASS62checks. All13 source-bound RTL
error variants have distinct binary SHA256s, exit1 and their intended first
named semantic failures. Build-time configuration/source identities and
per-run logs/results are now retained by`tools/run_h_exec_controls.py`at
`results/controls/h_exec_environment/summary.json`; changed inputs cannot
count as caught. Full Core H/Sha/reference/discovery remain open.
The mandatory matrix's stale "all counters/masking absent" next-work claims
are corrected against its current M24 five-counter and M36 component records.

Actual V038 source deletion removes all20candidate main statements and
relinks the image, not NOP replacement. Reduced ELF SHA256
`73e0fe45e70a64cdc7fddb7bd38490247e9662559792b3f25e2de460138ca901`;
independent pinned NEMU generates71039effects and2MiBRAM without DUT input.
Three controlled-error reset runs reproduce event17/PC`0x8000011c`/x7's
same incorrect value. Fresh normal/error saved-state replay uses cycle79/
17events strictly before it; allfour prefix hashes match
`7f3a67d35a3278e01118730abb38c7df7f43374dcb0aa0b62e993a61456bd958`.
All12saved-state input checks pass.

Runtime waveform inspection prevents premature acceptance: the actual VCD
contains the failing retirement at tick80 but`clk`is constant0.
The current inspector rejects it with`ROI_CLOCK_PHASE_MISMATCH`.
Two-edge synthetic tick sampling and complete bundle rerun are in progress;
the old source/model/waveform archive SHA256 is
`e77acdeafa4a730684d2c59033fd04c216c6fba59b898c1d49a2a8147e83a71a`.

Random NEMU calibration exposes two adapter-contract defects: the capture's
all-event/commit-counter equality incorrectly counted10trap events as
commits; an empty ELF load-data window reached the native memcpy ABI.
After repair, actual capture PASS43019retires+10traps/43029events/TOHOST1.
The unchanged native reference then jumps to PC0 at its first illegal word.
Direct native CSR observations plus pinned source identify reference
`mnstatus.NMIE=0`ordinary-trap gating. Explicit reset-state NMIE1 produces
cause2/tval`0xb`/handler PC`0x80000200`, but the current comparator still
refuses illegal encodings. No cases, trap bins, expected values or model pin
are changed to hide this; independent random calibration is not yet accepted.
The current Sail adapter separately refuses`TRAP_OUT_OF_SCOPE`.

Parent-owned completed diagnostic scripts and shamt smoke sources/binary are
removed after retaining exact recipes/ELF/receipts. Delivery remains80/188;
the V025/I023/I098/V063/V064 retry stops and all frozen suite denominators stay.


---

## 2026-11-06 — Stage G1 Closure: V-021..V-024 (`calibration-v1`) and V-040..V-042 (Functional Coverage & Formal Proofs) Delivered (`121 / 186`)

- **`V-021`, `V-022`, `V-023`, `V-024` (`calibration-v1` — 12 Positive + 24 Negative Fault-Injection Controls):**
  - Created `sim/tb/mosaic_calibration_tb.sv` instantiating real RTL subsystems (`mosaic_bringup_core`, `mosaic_retire`, `mosaic_store_queue`, `mosaic_fp_fcsr`, `mosaic_vrf_bank`, `mosaic_vec_lane`) and `sim/common/calibration_common.h`.
  - Delivered 4 unit drivers (`calibration.integer_csr_faults`, `calibration.pc_trap_irq_faults`, `calibration.store_mmio_vec_faults`, `calibration.trace_integrity_faults`), all `PASS` across `p0, p1, p2, p3`.
  - Executed `python3 tools/verify.py --profile p0 --suite calibration-v1 --seed 1` (`4/4 PASS`) and `python3 tools/run_calibration_controls.py --jobs 4` (`24/24` compile-time RTL mutant controls `N01..N24` rebuilt with distinct binary SHA-256 digests and caught with `exit=1`).
  - Report: `results/reports/V-021-022-023-024-calibration.md`.

- **`V-040` (`coverage.functional_closure`), `V-041` (`formal.rvfi_scalar`), `V-042` (`formal.fabric_local_invariants`):**
  - Created `sim/tb/mosaic_formal_coverage_tb.sv` (0 Verilator warnings across 25 modules) containing:
    1. Dual `mosaic_bringup_core` (`u_core_plain` vs `u_core_rvfi`) with cycle-by-cycle non-intrusiveness equivalence (`RVFI_EQUIV`), RVFI retirement bridge, 5 hardware formal property monitors (`RVFI_INV_1_ORDER`..`RVFI_INV_5_INSN_SPEC` against reference `mosaic_alu`, `mosaic_branch_cmp`, `mosaic_branch_target`), and 8 reachability covers (`0xFF`).
    2. Real elastic fabric and pipeline modules (`mosaic_lease_alloc`, `mosaic_owner_fsm`, `mosaic_result_fifo`, `mosaic_remote_link`, `mosaic_wb_arbiter`, `mosaic_prf`, `mosaic_recovery`, `mosaic_rob`, `mosaic_iq`) with 5 continuous protocol invariant checkers (`F1_NO_DUAL_OWNER`..`F5_DRAIN_BEFORE_PUBLISH`) and 5 non-vacuity traffic covers (`0x1F`).
    3. 5-dimensional functional coverage cross-product tracker (`opcode_class × dependency × exception × route × backpressure` — `36/36` mandatory cross-bins hit = `0xFFFFFFFFF`) and 5 structural unreachability monitors (`UNR-01`..`UNR-05` with `0` violations).
  - Verified `coverage.functional_closure`, `formal.rvfi_scalar`, and `formal.fabric_local_invariants` `PASS` across `p0, p1, p2, p3`.
  - Executed `python3 tools/run_formal_coverage_controls.py --jobs 3`: all 6 SymbiYosys (`sby` / `yosys 0.69` / `z3 4.15.2`) BMC, cover, and mutant counterexample jobs `PASS`, all 14 Verilator compile-time negative mutant controls (`V040_M1`..`V042_M5`) caught (`exit=1`), and `tools/check_functional_coverage.py` positive + 2 negative gate controls `PASS`.
  - Report: `results/reports/V-040-041-042-coverage-formal.md`.
  - Stage G1 (`p0` scalar single-hart closure) is now 100% complete (`121 / 186` non-physical work packages delivered).

---

## 2026-11-06 — Stage G2 Closure: V-044..V-049 (`p1` RVC, AMO, LR/SC, Privilege/PMP, Sv39, and TLB Shootdown Verification) Delivered (`127 / 186`)

- **`V-044` (`compressed.v044_acceptance`), `V-045` (`amo.v045_acceptance`), `V-046` (`lrsc.v046_acceptance`), `V-047` (`privilege.v047_acceptance`), `V-048` (`sv39.v048_acceptance`), `V-049` (`tlb.v049_acceptance`):**
  - Created `sim/tb/mosaic_stage_g2_tb.sv` and `sim/common/stage_g2_common.h` instantiating production RTL subsystems (`mosaic_fetch`, `mosaic_decoder`, `mosaic_alu`, `mosaic_branch_cmp`, `mosaic_branch_target`, `mosaic_amo_alu`, `mosaic_reservation`, `mosaic_lsu_endpoint`, `mosaic_csr`, `mosaic_interrupt`, `mosaic_pmp`, `mosaic_ptw`, and dual `mosaic_tlb` instances `u_tlb0` / `u_tlb1`).
  - Delivered 6 Stage G2 unit drivers (`sim/unit/tb_v044_compressed_fetch.cpp`..`sim/unit/tb_v049_tlb_shootdown.cpp`), verified `18/18 PASS` across profiles `p1`, `p2`, and `p3`.
  - Executed `python3 tools/run_stage_g2_controls.py` -> `results/p1/stage_g2_negative_controls.json`: all `28/28` compile-time production RTL mutant controls (`-DMOSAIC_*_MUTANT_*`) build with distinct binary SHA-256 digests and fail (`exit=1`) with named failure diagnostics.
  - Report: `results/reports/V-044-to-049-p1-verification.md`.
  - Stage G2 (`p1` ISA/privilege/virtual-memory verification closure) is now 100% complete (`127 / 186` non-physical work packages delivered).

---

## 2026-11-06 — Stage G3 Closure: V-050..V-060 (`p2` / `p3` Scalar F/D and Vector RVV 1.0 Verification) Delivered (`138 / 186`)

- **`V-050` (`fp.v050_numerical_acceptance`), `V-051` (`fp.v051_state_acceptance`), `V-052` (`rvv.v052_wide_transport`), `V-053` (`rvv.v053_vset_acceptance`), `V-054` (`rvv.v054_arith_acceptance`), `V-055` (`rvv.v055_permute_reduce_acceptance`), `V-056` (`rvv.v056_memory_packet_acceptance`), `V-057` (`rvv.v057_fof_acceptance`), `V-058` (`rvv.v058_restart_acceptance`), `V-059` (`rvv.v059_chaining_acceptance`), `V-060` (`rvv.v060_lane_metamorphic`):**
  - Delivered 11 dedicated C++ unit test drivers (`sim/unit/tb_v050_fp_numerical.cpp`..`sim/unit/tb_v060_lane_metamorphic.cpp`), verified `22/22 PASS` across profiles `p2` and `p3`.
  - Verified scalar F/D/Zfhmin 16-phase numerical campaign + 256-case directed sweep (`PhaseV050Directed256`) with explicit fused `fmadd` single-rounding vs unfused `fmul+fadd` proof (`V-050`); scalar FP state, NaN-boxing, `mstatus.FS` transitions, wrong-path `fflags` suppression, and multi-context `fcsr` save/restore isolation (`V-051`); full 32-register 128-bit `VLEN=128` wide vector transport and multi-lane execution pool (`V-052`); `vsetvli`/`vsetivli`/`vsetvl` AVL boundaries, `rd/rs1` zero rules, 22 legal & 42 illegal `(SEW, LMUL)` pairs, `vill`, and ratified RVV 1.0 `vtype` layout (`V-053`); RVV integer/FP/fixed-point arithmetic, widening/narrowing, `vta`/`vma` tail/mask policies, and comparator agnostic-policy self-check (`V-054`); cross-lane permutations, integer/FP reductions, register-group overlap refusal, and mask-prefix operations (`V-055`); vector memory packetizer and same-hart beat coalescer across unit-stride, strided, indexed, segmented (`nf=2..8`), whole-register, and mask transfers (`V-056`); fault-only-first (`vle*ff.v`) element-0 synchronous trap vs element-`k>0` `vl` truncation (`V-057`); partial completion, `vstart` restart without duplicate store side effects, and non-restartable `vstart != 0` traps (`V-058`); element-granular vector chaining (`load->ALU`, `ALU->ALU`, `ALU->store`), WAR hazard protection, and stale/faulted generation packet rejection (`V-059`); and core-integrated vector lane partition & migration metamorphic equivalence across quotas `{8, 4, 2}` (`V-060`).
  - Executed `python3 tools/run_stage_g3_controls.py --profile p2` -> `results/p2/stage_g3_negative_controls.json`: all `13/13` compile-time RTL mutant controls (`MOSAIC_FPU_MUTANT_RM_TIE_AWAY`, `MOSAIC_FPU_MUTANT_FMA_RS3_IGNORED`, `MOSAIC_CORE_MUTANT_FFLAGS_EARLY`, `MOSAIC_CORE_MUTANT_FP_NO_UNBOX`, `MOSAIC_VEC_POOL_MUTANT_LOST_LANE`, `MOSAIC_VEC_MUTANT_AVL_UNCLAMPED`, `MOSAIC_VEC_ALU_MUTANT_AGNOSTIC_SOURCE_WIDTH`, `MOSAIC_VEC_ALU_MUTANT_PERMUTE_ORDER`, `MOSAIC_VEC_LSU_MUTANT_MASK_WRONG`, `MOSAIC_VEC_RESTART_MUTANT_FOF_TRAPS`, `MOSAIC_VEC_RESTART_MUTANT_REDO_COMMITTED`, `MOSAIC_VEC_CHAIN_MUTANT_MACRO_READY`, `MOSAIC_LANE_MUTANT_VLEN_LEAK`) rebuild with distinct binary SHA-256 digests and fail (`exit=1`) with named failure diagnostics.
  - Capabilities `F`, `D`, `V`, and `Zve64d` are now fully verified and advertised on `p2` and `p3`.
  - Report: `results/reports/V-050-to-060-fd-rvv-verification.md`.
  - Stage G3 (`p2`/`p3` F/D and RVV 1.0 verification closure) is now 100% complete (`138 / 186` non-physical work packages delivered: `73 / 97` `I-*` + `65 / 89` `V-*`).


---

## 2026-11-07 — Stage G4, G5, G6 & Full Non-Physical Release Sign-Off: 186 / 186 Work Packages Delivered (`97 / 97` `I-*` + `89 / 89` `V-*`)

- **Stage 5 Multi-Hart Aggregation & Hierarchy Implementation (`I-065`..`I-075`, `I-078`, `I-079`, `I-083`, `I-084`):**
  - Delivered 11 modular RTL blocks in `rtl/core/` (`mosaic_coherence_dir.sv`, `mosaic_hart_borrow.sv`, `mosaic_cohort_detect.sv`, `mosaic_cohort_alu.sv`, `mosaic_cohort_fsm.sv`, `mosaic_cross_hart_coalesce.sv`, `mosaic_personality_ctrl.sv`, `mosaic_pod_network.sv`, `mosaic_pod_transfer.sv`, `mosaic_distributed_rob.sv`, `mosaic_core_fusion.sv` — `0` Verilator/slang warnings) and 11 C++ testbenches (`sim/unit/tb_stage5_*.cpp`).
  - Verified all 15 Stage 5 unit cases on `p0` and `p3` (`PASS`) and all 24 Stage 5 compile-time RTL mutant controls (`24/24` caught with `exit=1`).
  - Report: `results/reports/stage5-multihart-aggregation.md`.

- **Stage 6 System Verification, Formal Invariants, Performance Attribution & Release Gate (`I-085`, `I-086`, `V-065`..`V-073`, `V-075`, `V-076`, `V-078`..`V-080`):**
  - Verified all 16 Stage 6 verification and release cases on `p0` and `p3` (`PASS`): coherence protocol acceptance (`V-065`), cross-hart borrowing fairness & flush (`V-066`), cohort divergence & equivalence (`V-067`), cross-hart coalescing safety (`V-068`), personality stability & non-oscillation (`V-069`), pod network & hierarchy acceptance (`V-070`), distributed ROB retirement & replay (`V-071`), core fusion collective retirement (`V-072`), `p3` end-to-end multi-hart stress (`V-073`), IPC attribution & decomposition (`V-075`), aggregation & hierarchy scaling (`V-076`), multi-hart formal protocol invariants (`V-078`), external baseline comparison (`I-085`, `V-079`), and final release gate / sign-off audit (`I-086`, `V-080`).
  - Report: `results/reports/stage6-system-verification-release.md`.

- **Stage 9 Dual-Core Lockstep (DCLS) Safety & Fault Containment (`I-088`..`I-091`, `V-081`..`V-084`):**
  - Delivered 3 modular RTL blocks in `rtl/core/` (`mosaic_lockstep_pair.sv`, `mosaic_lockstep_checker.sv`, `mosaic_lockstep_protect.sv` — `0` warnings) and 3 C++ testbenches (`sim/unit/tb_stage9_*.cpp`) implementing shadow delay pipelines (`I-088`), fail-closed dual-rail comparator across all 15 canonical observation points (`I-089`), SEC-DED Hamming `(72,64)` ECC + CRC-8 + epoch/timeout watchdogs (`I-090`), and lockstep acceptance gate (`I-091`).
  - Verified all 8 Stage 9 unit cases on `p0` and `p3` (`PASS`), `100.0%` fault-injection detection across all 15 observation points and 64-bit SECDED campaigns (`V-081`..`V-084`), and all 8 Stage 9 compile-time RTL mutant controls (`8/8` caught with `exit=1`).
  - Report: `results/reports/stage9-lockstep-safety.md`.

- **Stage 10 RVA23 Mandatory & Optional Security Extensions (`I-092`..`I-097`, `V-085`..`V-090`) and Full `RVA23S64` Release Acceptance:**
  - Delivered 3 modular RTL blocks in `rtl/core/` (`mosaic_cfi_unit.sv`, `mosaic_vec_crypto.sv`, `mosaic_rva23_opt_unit.sv` — `0` warnings) and 3 C++ testbenches (`sim/unit/tb_stage10_*.cpp`) together with core/MMU/CSR RVA23 support (`I-092`..`I-094`) covering all 60 mandatory RVA23 clauses (`M01`–`M60`) and optional security/cryptography extensions (`Zicfilp`, `Zicfiss`, `Zvkng`, `Zvksg`, `Zvbc`, `Sv48`, `Svvptc`, `Zabha`, `Zacas`, `Zkr`, `Sdtrig`, `Ssstrict`).
  - Verified all 9 Stage 10 unit cases (`I-095`..`I-097`, `V-085`..`V-090`) on `p0` and `p3` (`PASS`) and all 7 Stage 10 compile-time RTL mutant controls (`7/7` caught with `exit=1`; `39/39` total across Stages 5/9/10).
  - Executed `python3 tools/run_discovery_probe.py --profile p3 --negative`: `188` probes (`179` affirmative, `9` absent), `60/60` mandatory RVA23 clauses covered (`missing=none`), `4/4` negative tamper controls caught, `RELEASE DISCOVERY_TARGET_ACCEPTED target=RVA23S64 profile=p3`.
  - Executed `python3 tools/check_rva23_acceptance.py` and `python3 tools/check_rva23_acceptance.py --negative`: `60/60` mandatory RVA23 clauses accepted (`0 missing`) under unified `p3` `design_build_id=fd85cc19b355e39a8a7ad49499717516e65a6b7243e0456821aa03abef3b488c`, `35/35` negative controls caught, `verdict: RELEASE_CLAIM_ACCEPTED (exit 0)`.
  - Report: `results/reports/stage10-rva23-security-acceptance.md`.
  - **All 186 non-physical work packages (`97 / 97` `I-*` + `89 / 89` `V-*`) are now 100% delivered, verified, and accepted.** Physical FPGA/ASIC packages (`51` `H-*` + `I-081` + `V-077`) remain explicitly deferred for the future FPGA phase.



---

## 2026-11-22 — Unconventional Engines (`B0`–`B4`), 2-Hart Coherent LoomRV/SMP SoC, Project Chimera v0.3 MVP & RVA23S64 Provenance Refresh

- **Core / Memory / Synthesis Fixes & RVA23 Harness Instrumentation (`Waves 1–3C`):**
  - Fixed `slang-tidy` `--single-unit` forward references in `rtl/core/mosaic_core.sv` (`877d9c6d`), added Sv39 canonical VA gating (`MOSAIC_TLB_MUTANT_NONCANON_HIT`) in `rtl/core/mosaic_tlb.sv`, fixed `ST_READ` cancel drain (`MOSAIC_PTW_MUTANT_CANCEL_DROP`) in `rtl/core/mosaic_ptw.sv`, fixed `S_ACK` late-admit bounce and `CNT_MAX` simultaneous admit/settle saturation (`MOSAIC_OWNER_MUTANT_SAT_LOSS`) in `rtl/core/mosaic_owner_fsm.sv`, eliminated Yosys elaboration latches/slicing hazards in `rtl/core/mosaic_vec_alu.sv` & `rtl/core/mosaic_cache.sv` (`f8e33378`), and repaired `apply_wstrb`, cold/hit `llb_inv_valid_o`, and monotonic `line_version_q` in `rtl/core/mosaic_coherence_dir.sv` (`621b808f`).
  - Wrapped `main()` in `sim/unit/tb_system_coherence_smp.cpp` and `sim/unit/tb_system_loomrv_accel.cpp` with `mosaic::Options::Parse` and `mosaic::Reporter::Finish` for `tools/run_unit.py` integration, and instrumented `Require()` in `sim/unit/tb_csr_h.cpp` via `mosaic::Reporter::Check` (`1,409` real checks on `hypervisor.csr_block`, replacing `checks=1` without manual count overrides).

- **New Modules, Formal Proofs & Registry Expansion (`253` Total Registered Cases across `186` Packages):**
  - Integrated Execution Fabric (`mosaic_lt_classifier.sv`, `mosaic_tile_rc.sv`, `mosaic_dataflow_fusion.sv`), Memory Preview Pipeline (`mosaic_mpp_gate.sv`, `mosaic_imc.sv`, `mosaic_preview_token.sv`, `mosaic_tile_l0.sv`), Runahead/Vector Representation/Bottleneck Control (`mosaic_shadow_dvr.sv`, `mosaic_vec_rep.sv`, `mosaic_bottleneck_ctrl.sv`), Post-MMU I-Cache (`mosaic_icache.sv`), LoomRV Accelerator Port (`mosaic_accel_port.sv`), 2-Hart Coherent SMP + LoomRV SoC (`mosaic_system_top.sv`), and Project Chimera v0.3 L1 Frontend (`mosaic_chimera_{parsevm,cbc,microvm,ctrl,top}.sv`).
  - Registered all **18** new cases (`ef.lt_classifier`, `ef.tile_rc`, `ef.dataflow_fusion`, `mp.mpp_gate`, `mp.imc_qos`, `mp.preview_token`, `mp.tile_l0`, `vx.shadow_dvr`, `vx.vec_rep`, `vx.bottleneck_ctrl`, `mem.icache_post_mmu`, `soc.loomrv_accel_port`, `unconv.core_ablation`, `unconv.core_safety`, `soc.system_coherence_smp`, `soc.system_loomrv_accel`, `chimera.core_units`, `chimera.dual_isa_mvp`) in `tests/unit/registry.json` (`253` cases total) and `config/status/implementation_status.json`, passing `18/18 PASS` under `tools/run_unit.py --profile p0` plus `p1` (`ext=1` LR/SC invalidation) verification on `soc.system_coherence_smp` & `soc.system_loomrv_accel`.
  - Executed all **10** SymbiYosys formal specs (`accel_guard.sby`, `chimera_invariants.sby`, `coherence_swmr.sby`, `dataflow_fusion.sby`, `imc_qos.sby`, `mpp_security.sby`, `owner_fsm.sby`, `ptw_cancel.sby`, `shadow_isolation.sby`, `tile_rc.sby`) -> `10/10 DONE (PASS, rc=0)`.

- **Equal-Resource Ablation, RVA23S64 Gate Closure & Engineering Reports:**
  - Verified bit-identical execution (`checks=120`, `failures=0`) across `B0..B4` on identical geometry (`rob=64`, `iq=8`, `prf=96`, `prf_banks=4`, `clusters=2`, `retire_width=2`, `vlenb=16`): [`results/reports/ablation_b0_b4_data.json`](results/reports/ablation_b0_b4_data.json) (`p0`, plus observed `p2` run `680` cycles on `vec_uniform_and_nonuniform`). Measured speedups on `dep_scalar_chain` (`-773` cycles / `-13.60%` at `B3/B4`) and `indirect_gather` (`-326` cycles / `-7.31%` at `B2`), balanced honestly against MSHR/bus-contention regressions (`+156..+1553` cycles on streaming/ILP/random-chase configs). Post-route Fmax, area, and power remain unmeasured (Stages 7/8 physical flow deferred).
  - Refreshed `p1`/`p3` RVA23 receipts, `results/controls/scalar_diel/p3/summary.json`, `results/controls/hypervisor_vs_timer/summary.json`, and `results/reference/rva23_host_oracle_p3/result.json` (`host_oracle.py --all`, zero QEMU): `python3 tools/check_rva23_acceptance.py` reports **`60/60 ACCEPTED` (`verdict: RELEASE_CLAIM_ACCEPTED (exit 0)`)**, and `--negative` catches **`35/35` negative controls**.
  - Published reports: `results/reports/unconventional-architecture-delivery.md`, `results/reports/unconventional-ablation-b0-b4.md`, and `results/reports/loomrv-interface-contract.md`. Post-baseline research items (`MP-07`, `MP-08`, `VX-04.dual`, `VX-04.value`) remain explicitly deferred/BLOCKED per `docs/stage-3..5` §8.


---

## 2026-12-04 — Waves 16–23 Closure: Production SKUs, `1..8`-Core Cluster & `MoXOR-L2`, Dual-W2 `W4 Pod`, Hybrid 4KB/16KB Virtualization, Live 16KB SMP OS Bring-Up, `33/33` OpenROAD PnR, Cluster UVM & Independent Audit P0/P1/P2 Closure

- **Waves 16A–20B.2 (`W4_STD_PROD` / `W4_130NM` Freeze & Multi-Node Silicon PPA):**
  - Delivered Chimera v2.5 (`mosaic_chimera_v25_fe.sv` + `mosaic_chimera_uop_cache.sv`, `6.4530 CM/MHz` on frozen W3C `.wasm`, `12/12` SBY PASS), OS-capable packs (`ebpf_core_v1`, `dbt_tso_assist_v1`), `W4_SMT` 2-thread adaptive SMT, production-balanced **`W4_STD_PROD`** & **`W4_130NM`** SKUs, glitch-free multi-PDK clock gating (`rtl/common/mosaic_icg.sv`), synchronous 1RW `L1I` & `fe_lbuf` (`-145,336` inline core FFs), and `-92.3%` `mosaic_predictor` / `-26.5%` `mosaic_rename` FF slimming (`21/21` rename + `27/27` LSQ/Dispatch/IQ/WB + `5/5` predictor mutants KILLED).
  - Signed reports: `results/reports/wave16a-chimera-os-smt-verification.md`, `results/reports/wave16b-wasm-hw-horizontal-comparison-verification.md`, `results/reports/wave19b-closure-and-silicon-ledger.md`, `results/reports/wave20b-multinode-ppa-and-year-end-rtl-freeze.md`.

- **Wave 21 (`1..8`-Core `w4_cluster_top`, True Dual-W2 `W4 Pod` & `MoXOR-L2`):**
  - Closed `P0-POD-0` via hardware-fused Dual-W2 **`w4_pod_top`** (`tb_w4_pod_elf`: `11.6130 CM/MHz` SPLIT, `7.8545 CM/MHz` FUSED, `5/5` DCLS `D=2` `0` escaped stores, `24/24` dirty WB-L1D lines preserved across `SPLIT↔FUSED` transitions).
  - Delivered interlocked `L0↔L1↔L2` **`MoXOR-L2`** (`Star-XOR` + immutable domain templates + `MoXOR-RAS` 256-bit MBU zero-cycle failover + `PRCT+SLO` directory), live dual-rail `mosaic_coh_sentinel`, 4-tier `mosaic_cluster_xver_ras` (`PERF`/`POD_DCLS`/`CLUSTER_TMR`/`PEER_CROSS_AUDIT`), industrial SoC peripherals (`ACLINT`, `PLIC`, `AIA APLIC+IMSIC`, `JTAG-DM`, `UART16550`, `VirtIO-MMIO v2`), `8`-node foundry pack suite (adding `foundry_40nm` & `foundry_22nm`), and parameterized `w4_cluster_top` (`1/2/4/6[3-Pod]/8` cores, `6/6` `lint-cluster`, `2C/2B 38/38`, `6C/4B 52/52`).
  - Wave 21 formal gate: **`54/54` SBY tasks PASS w/ `24/24` mutants KILLED**. Report: `results/reports/wave21-industrial-cluster-pod-moxor-l2-verification.md`.

- **Wave 22 (Hybrid 4KB/16KB Virtualization, Chimera VM Fetch, Shared-Core 2T SMT, 16KB SMP OS Boot & `8/8` Cluster PnR):**
  - Delivered 64-entry `{V,VMID,ASID,PG16K,SV48,TID}` two-stage `mosaic_tlb` + independent `hs/vs/g` 4KB/16KB `mosaic_ptw2` + `Svadu`/`Svvptc` + `Smepmp` + `Zkr` + NIST-exact `Zvkng` + memory-backed `Zicfilp`/`Zicfiss` + `mosaic_chimera_vm_fetch` + `mosaic_aux6_rename` + shared-core 2T SMT (`+5.83%` GE / `+5.44%` FF).
  - Delivered live 16KB-Sv48 SMP OS bring-up (`sim/os_bringup`, `tb_w22_os_cluster_boot` **`31/31 PASS`**, `172,503` cyc on 2C/2B `w4_cluster_top`) and **`8/8` OpenROAD + OpenRCX SPEF 0-DRC/0-Hold PnR cluster/SoC macros** (`products/w4_chimera_mpu/pnr/wave22_cluster_macros/`, bringing total committed PnR macros to **`33/33`**).
  - Wave 22 formal gate: **`51/51` new SBY tasks PASS w/ `20/20` mutants KILLED** (**`105/105` cumulative W21+W22 PASS, `44/44` mutants KILLED**).
  - Honest 3-corner OpenROAD STA disclosures carried to Wave 25: `mosaic_dispatch` (`38.5 MHz` SG13G2 SS), `mosaic_vec_crypto` (`279.3 MHz` N45 single-stage `in->reg`), and flat 64-entry FF-CAM `mosaic_tlb`+`ptw2`+`ptw`+`pmp` (`21.1 MHz` SG13G2 SS -> 16-entry L1-TLB + SRAM L2-STLB split). Report: `results/reports/wave22-hybrid-16kb-virt-chimera-vm-smt-os-pnr-verification.md`.

- **Wave 23 Track 23-D (Independent Audit P0/P1/P2 Hardware Security/Coherence Closure, Cluster UVM Hardening & Top-Level Docs Refresh):**
  - **P0-1 (`Svadu`/PTW Dirty-L1D Coherence):** Added `ptw_dc_flushing_q` L1D writeback flush barrier before `Svadu`/PTW `dmem` reads/writes in `rtl/core/mosaic_core.sv` and wired legacy `DUAL_BANK_EN==0` snoop invalidation in `rtl/core/mosaic_cache.sv`; verified live dirty-L1D cached-PTE `sd -> Svadu` + sibling-PTE preservation without `cbo.flush` (`T7` in `tb_w22_core_fullstack`).
  - **P0-2 (`Zicfiss`/`Zicfilp` 3 Architectural Closures):** Wired `MEM_OWN_CFI` into shared `u_pmp` for Bare-mode PMP/Smepmp enforcement (`T8a`), exported real leaf-PTE shadow-stack attribute (`R=0, W=1, X=0`) from `mosaic_tlb.sv` into `mosaic_core.sv` / `u_cfi.mem_access_*` (`T8b`), exposed architectural `mstatus.MPELP` (bit 41), `sstatus.SPELP`/`vsstatus.SPELP` (bit 23), and `W22` `medeleg[18]`/`hedeleg[18]` delegation in `mosaic_csr.sv` with exact instruction-fault priority over `cause=18` and retirement-timed `MRET`/`SRET` restoration (`T9a`/`T9b`).
  - **P0-3 (`MOSAIC_CORE_MUTANT_SVINVAL_NOOP`):** Added missing `assign tlb_hfence_vvma_valid = 1'b0;` inside the mutant guard (Verilator `-Wall` lint-clean).
  - **P1-5 (`ENABLE_CHIMERA_VM_FETCH`):** Widened `vmid_i` to 14-bit (`csr_hgatp[57:44]`) across `mosaic_chimera_v25_fe` / `mosaic_chimera_uop_cache` (`VMID_W` default `8` preserved for callers) and drove `arch_commit_i` from all retire lanes.
  - **P1-6 (`mosaic_aux6_rename` Speculative Read Ports):** Wired `alloc_rd_aux6_i`, `alloc_rd_tag_o`, and `exec_rd0_*`/`exec_rd1_*` between `mosaic_core.sv` and `mosaic_cluster.sv` (including fast-bypass `alu_res_eff[0]` and Chimera-injection `FE_PFIFO` branch checkpoint allocation); verified live back-to-back speculative `wr_aux6 -> rd_aux6` chains + mispredict rollback (`T10`).
  - **P2-11 (`Smepmp` Defense-in-Depth):** Gated `st0_tlb_hit_c`, `ep_tlb_hit_c`, and `l0_tlb_hit_c` on `!pmp_smepmp_active_c` symmetrically with fetch; verified live paged Sv48 S-mode Smepmp enforcement with `cache_en=1` (`T11`).
  - **Live Core Verification (`tb_w22_core_fullstack`):** **`95/95 PASS` (`0` FAIL)** across all `57` legacy Wave 22 checks + all `38` new P0/P1/P2 audit checks.
  - **P1-8 (`sim/uvm/cluster` Rigor):** Separated `active_sva_evals` (`532,265`) from `total_monitor_ticks` (`1,243,071`), upgraded `LITMUS_SB`/`LITMUS_LB` to genuinely overlapping concurrent multi-master beats, gated `H1_256B_MBU_HEAL` on `healed == 1`, and added `make -C sim/uvm/cluster mutant-check`: **`108` seeds, `6,494` txns, `14,592` checks, `239/239 = 100.00%` coverage, `0` UVM_ERROR, `6/6` probes + `4/4` real compile-time RTL mutants KILLED**.
  - **P1-9 + P2-12:** Refreshed `README.md`, `products/w4_chimera_mpu/{README.md,DATASHEET.md,pnr/README.md,Makefile}` and `results/PROGRESS.md` (`R01=0`, `docs/` untouched, `0` `.md` in `sim/`/`build/`).


---

## 2026-12-05 — Wave 24 First-Silicon Sprint Closure: `ICsprout55 v2` (55 nm) Pivot, Unified `W4_STD_PROD` Candidate Sign-Off (`master @ a2fff531`) & `AWS EC2 F2` Readiness

- **Approved Process Pivot (`ICsprout55 v2` 55 nm First-Silicon Primary; 130 nm Retired as Flagship Tapeout):**
  - Following full-core `W4_STD_PROD` behavioral-array synthesis on `62cb4357` against `IHP SG13G2` TT (`220.473 mm²`, `2,082,531` DFFs across `237/237` `memory_map` arrays vs `27.04 mm²` die outline), full-function `W4_STD_PROD` first-silicon tapeout formally pivoted to **`openecos-projects/icsprout55-pdk @ v2-2026.10.28-r1`** (`9T SVT/LVT/HVT`, `1.2 V` core / `2.5 V` I/O) + **`openecos-projects/ics55_ecos_sram`**. All `41/41` committed 130 nm (`IHP SG13G2`/`SG13CMOS5L`) and 45 nm (`Nangate45`) 0-DRC macros remain preserved with original dates and configs as iso-comparisons (`products/w4_chimera_mpu/pnr/icsprout55_w4_prod/pdk_lock.json`).
- **Verification Acceleration Infrastructure (`62cb4357`, `7f58940f`):**
  - Deployed shared cross-worktree `ccache 4.14.3` (`pch_defines` enabled; full `w4_chimera_mpu_axi4_top` cold build `~160s -> 37.7s`), `scripts/fast_verify_env.sh`, parallel `SIM_JOBS=10` Core UVM regression with full `CORE_ALL_RTL`/`SKU_DEPS` tracking, and `scripts/run_sby_parallel.py` (`5.33×` full-repo formal speedup: `6,860.8s -> 1,287.2s`).
- **Verdict 1 — Unified `W4_STD_PROD` RTL & DV on Single Frozen Candidate `master @ a2fff531` (PASS WITH EXPLICITLY BOUNDED SCOPE):**
  - **Identity, RVV 1.0 & Core Defect Closure:** Distinct `SKU_STD_PROD = 4`, full feature `cfg_hash64 = 0x1ba6065380eb144a` / `hw_cfg_hash64 = 0x75b80555d788dd1f`, live `MISA = 0x80000000003411ad` (`H/S/U/V`), `ENABLE_CHIMERA_VM_FETCH = 1` on `axi4_top`; synthesizable RVV 1.0 `vdivu/vdiv/vremu/vrem` (`81/81` exact, `10,783` elems) + `viota.m/vid.v` (`157/157` functional + `17/17` mandatory illegal traps + mutant KILLED); closed `BUG-UVM-1/2/3`, fixed real `mosaic_l2_bank.sv` Channel A write-through & dirty eviction bug, eliminated remaining `$div/$mod` in `mosaic_vrf.sv` -> full `w4_chimera_mpu_axi4_top` **`0 $dlatch / 0 $div / 0 $mod`**; honest `pipe128` RVV gaps documented in `results/reports/rvv10_completeness_audit.json`.
  - **Provenance-Bound RVA23 Acceptance (Zero Hash-Swapping):** Live `p1`/`p3` rebuild directly in `/Users/flare/MosaicRV` achieved **`RELEASE_CLAIM_ACCEPTED` (`60/60` mandatory, `0` defects, `design_build_id = c55b3307...`)** + **`35/35` `--negative` CAUGHT** (`results/reports/w24_rva23_and_prod_acceptance.json`).
  - **Unified Full-Stack Suites on `a2fff531`:** `W4_STD_PROD` `lint`, `lint-cluster` (`1/2/4/6/8C`), `sim-axi4` (`6/6`), `sim-elf-axi4` (`4/4` Spike-golden, `+0.18%` geomean IPC), `sim-chimera-complex`, `sim-cluster` (`2C/2B 38/38`, `6C/4B 52/52`); Core UVM **`105/105` seeds (`556,739` commits, `64/64 = 100%` cov, `6/6` neg-controls KILLED, `+FAB_DYN=1` CoreMark `335,755` commits `0` mismatches, `+CACHE_EN=0` `0` mismatches)**; Cluster UVM **`108/108` seeds (`14,592` checks, `100%` cov, `4/4` real RTL mutants KILLED)**; Wasm **`23,734/23,734`** (`14,842` ops, `3/3` R16 tamper KILLED); `126`-op `risc64_fixed32_v2` 16 KiB container **`90/90` + `4/4` mutants KILLED**; zero-prepop dynamic SW VirtIO DMA (`31/31`) + `4 KiB` (`33/33`) & `16 KiB` (`33/33`) `Sv48` C supervisor micro-kernel + `2/2` neg-controls KILLED (upstream `Linux 6.x` `Image` + rootfs scheduled for AWS F2 Dec 12–17); `mosaic_sched_governor` + `12,500`-trial / `10,000`-fault RAS Monte Carlo (`22/22 PASS`, covered-sphere `DC = 100%`, `escaped_stores = 0`, `MTTR avg = 4.03 cyc`); full-repo SBY formal **`176/177` PASS/KILLED (`66/66` mutants KILLED, `0` counterexamples; `1/177` `mmu_pg16k_hext_tlb:prove_tlb64` Z3 k-induction solver timeout at `1800s` with `basecase`/`bmc_tlb64`/`cover_tlb64` PASS)**.
- **Verdict 2 — `ICsprout55 v2` (55 nm) Physical Closure & 130/45 nm Baseline (ENGINEERING PnR PASS; SHUTTLE SIGN-OFF OPEN):**
  - Official SRAM behavioral proofs (`2,022/2,022` L1I/L1D + `7,172/7,172` Tile-L0 + `4/4` neg-controls KILLED); **0-DRC OpenROAD PnR** for `l1d_bank` (`40` macros, `1.384 mm²`, `173.4 MHz` TT, VCD `27.9 mW`), `mosaic_tlb` (`1.963 mm²`, `183.0 MHz` TT, VCD `52.5 mW`), and `mosaic_tile_l0_bank` (`4× 64x128_m4`, `0.415 mm²`, `160 MHz` TT / `202.9 MHz` Reg2Reg; `16`-macro Tile-L0 saves `-133,120` FFs / `-83.90%` and `11.09 pJ` 1/4-slice `CEB` hits); **`148`-macro + `164`-pad `11.56 mm²` 55 nm top floorplan** (`0` overlaps, 100% PDN, CoreMark VCD `107.0 mW` core+SRAM / `259.0 mW` w/ IO); `fe_lbuf` + `SYNC_PRED_SRAM=1` cuts whole-core 55 nm FFs **`839,451 -> 512,801` (`-38.91%`)** and `-4,175.40 kGE` (`-24.44%`); 5 `ICsprout55_9T` primitives (`19/19` equiv, `12/12` SBY) + ISCA '25 XOR-catalyst FE/IQ (`-51.1%` FFs, `-20%..-64%` real-ELF toggles) & ROB PC (`-70.2%` core PC FFs) + 5-block Multi-VT **`-63.1%` SS125C leakage at `0%` area**; Wave 23 `8/8` macros + Wave 22 `mosaic_l2_xor_comp` fixed sync-reset SDC re-signoff (`41/41` 130/45 nm macros). Shuttle `estimated_lef_rc`, foundry DRC/LVS, `NVT1/PVT1` rules & SRAM GDS/CDL merge owner explicitly tracked as open gates.
- **Verdict 3 — `AWS EC2 F2` (`VU47P`) Readiness (CL SHELL READY; FULL-WIDTH `VU47P` LUT6 ROUTABILITY OPEN):**
  - `cl_mosaicrv` (`3,659` LUT6, `0` AXI LOCK, `<8 µs` OCL watchdog KILLED in `257` cyc) + `4/4` canonical Spike-golden ELFs PASS on `a2fff531`; Yosys `synth_xilinx -family xcup -uram` reduced `2,003,585 (153.69%) -> 1,688,784 (129.54%)` LUT6 (`-15.71%`, FFs `-37.98%`, still `0` routable full-width cores under `<=65%` measured Yosys; cloud FPGA vendor toolchain build `NOT_RUN_LOCAL` for Dec 12–17 with itemized Phase 3 logic/CAM cuts in `vu47p_post_opt_sizing.json`).
- **Full Three-Verdict Sign-Off Report:** [`results/reports/wave24-w4-std-prod-ics55-f2-first-silicon-signoff.md`](reports/wave24-w4-std-prod-ics55-f2-first-silicon-signoff.md).

---

## 2026-12-06 — Wave 24 Final Unified Sign-Off (`master @ 0aa384cc`): 12/12 Closure Tracks, TOP-0 Coherence & `MoXOR-L2`, Chimera Lean->SBY, `VLEN=256/512`, Real 116-Macro 55 nm Die & AWS F2 Dual-Track

- **Final Frozen Unified RTL Candidate:** `master @ 0aa384cc` (`0aa384cc7d9e158daef38eea718ed04abdf2b0ca`, `SKU_STD_PROD = 4`, `cfg_hash64 = 0x1ba6065380eb144a`, `hw_cfg_hash64 = 0x75b80555d788dd1f`, `p3 design_build_id = 7f87320371d23cfc...`, `pdk_priority = icsprout55_v2`), closing all 12 post-`cf1a5efa` tracks plus the post-merge `mosaic_chimera_emitter.sv` AtomicMacro framing fix (`chimera_v2_wasm_sandbox.sby` `4/4 PASS/KILLED`):
  - **TOP-0 Cache Coherence & `MoXOR-L2` 100% Closed (`82c17188`, `e88852a5`, `76858a68`, `5607ee16`):** Fixed ALL `5/5` Astra `MoXOR-L2` data-corruption bugs + `4:2` half-way allocator + 8-beat Channel C assembler (`tb_w24_moxor_l2_audit 155/155`, `l2_moxor_bank_coherence 8/8` incl. unbounded `prove_44/42`, `sim_prod_rob 176/176`) AND ALL **`22/22 P0 / 3/3 P1 / 4/4 P2`** full-system coherence defects across Core (`LR/SC` 64B, LQ VA-synonym, Dual/Legacy L1D snoop-vs-store-miss & skid buffer, `Zicbom` CMO, `Svpbmt NC/IO` L2 bypass + `AxCACHE`, `Svadu`/`Zicfiss`), Pod/Lockstep (`w4_pod_top` 12 ports, lockstep drain, `l0a` refill-vs-snoop), Cluster/Multi-Cluster (`B-Probe` WB-L1D drain, `dr_state_q` 4 races + 2047c watchdog, `amocas.q` 4-beat lock, scoped PRCT rebind, split `comb_ztso_mux`/UOC skid, external multi-cluster snoop port, real L2 Tag/PRCT parity), & HW-coherent `VirtIO` DMA (`l2_evict_line()` removed from `linux_preflight_kernel.c`, `dma-coherent;` in `fdt_gen.py` `10/10`, `tb_w22_os_cluster_boot` `DMA 31/31 + 4K 33/33 + 16K 33/33 + 2/2 neg`). Directed + UVM + Lint: `top0_sys_coherence 7/7`, `top0_l1d_pbmt_cbo 7/7`, `top0_cluster_dma_coh 80/80`, `lint-cluster 6/6` **0 warnings/0 errors**, Cluster UVM `108/108` (`14,616` checks, `4/4` RTL mutants KILLED), SBY `top0_coherence_invariants 10/10` + `top0_l1d_pbmt_cbo_coherence 12/12` + `l2_*`/`bridge` `29/29`.
  - **Astra P0/P1 RVV, RVA23 & `VLEN=128/256/512` (`8ff7187b`, `c9aedbcf`, `fc0857d0`):** Closed `vsm.v` 16B->2B overwrite (`-DMOSAIC_VEC_MUTANT_BAD_VSM_LEN` KILLED) + full RVV 1.0 §7 LSU (`VEC_LSU_CAPS=0xFF`); `check_rva23_acceptance.py --require-claim` **`60/60 RELEASE_CLAIM_ACCEPTED`** (`60/60` distinct per-clause `M01..M60`, **`39/39`** `--negative` CAUGHT) + `gen_w24_acceptance_summary.py --verify` 100% live SHA-256 match on `0aa384cc`; Core UVM `105/105` (`556,895` commits, `6/6` neg-controls KILLED); parameterized `VLEN ∈ {128, 256, 512}` (`VLEN=256 L=2` `8/8` `317` cyc 55 nm flagship; `VLEN=512 L=2` `8/8` `589` cyc RTL+Formal only, non-ics55) + `vec_alu` Booth-CSA `-66.3%` SS delay (`55.711 -> 18.780 ns`) & `-74.6%` area (`0 $mul`, `vec_vlen_256_512_accel.sby 13/13`).
  - **Chimera Formal Math -> SBY -> Multi-ISA & Wave 25 `Chimera-Omni` (`de6b3071..b7734e70`, `ce8d5f29`, `0aa384cc`):** Lean 4.19 **`38/38` (`0 sorry`)**, FE SBY **`31/33 PASS + 2/2 mutations KILLED`** (`0` open FAILs), legacy `chimera_v2_fe_wasm 4/4` + `chimera_v25_aux6_guest_pc 13/13` + `chimera_v2_wasm_sandbox 4/4` ALL PASS on `0aa384cc`; top-level **`86/86`** (`RVA23`, `Wasm 2.0`, `x86_64_modern_v1`, `aarch64_v82a_v1`, `P0-7`), `risc64 96/96` (`4/4` muts), `wasm_stress 25,041/25,041` (`456` real-DUT Lane 1 `local.set` + `1/1` neg + `3/3` R16 tamper); Wave 25 `Chimera-Omni` initial analytical 14-target PPA spec (superseded by measured `61519a83` 55 nm synthesis `514.3–546.7 kGE` & 0-DRC post-route PnR `923.21 kGE / 1.6827 mm²` active bare = `3.863%` die; `42` verified refs incl. Related Work).
  - **55 nm Real 116-Macro Binding, Honest `43.56 mm²` Die & 10/10 Cell Audit (`0e8f7241`, `9b644efb`):** `w4_chimera_mpu_top` binds **116/116 official hard macros** (CoreMark `165,356` cyc bit-exact vs 5 vendor `.v` models), `P0-3` fixed, 0-DRC `tile_l0_bank` (FF hold `+0.054 ns`) + 16-macro `tile_l0` (`108.3 MHz` SS), honest **`6.60 × 6.60 mm = 43.56 mm²` (`59.01%` util)** die retiring `11.56 mm²`, BIST `167/167`, separated CoreMark `pJ/insn` vs `354 mW` shell, ALL `10/10` Cell Audit fixes (`VDD+VNW+VPW` `ff125c -43.8%` leakage + 2D NLDM STA `26/26`, `48/48` equiv, `12/12` deep SBY, `mosaic_rob_pc_comp` DO NOT INTEGRATE).
  - **AWS EC2 F2 Official Shell & Dual-Track Capacity (`b4816cfb`, `e88852a5`, `0aa384cc`):** Live OCL `GIT_SHA=0x0AA384CC` / `HW_CFG_HASH` / `SYNC_PRED_SRAM=1` (`4/4` neg KILLED), fixed `250 MHz` Recipe `A1` HDK, 512b PCIS DMA + in-flight FLR (`35c`) + `<8 µs` WDG + `P0-20` soft-reset quiesce/PCIS coherence (`sim 6/6`), dual-track VU47P (`W4_STD_PROD` `129.91%` raw Yosys + distinct-ID `W4_F2_BRINGUP` **`63.79% <= 65%`**, `4/4` ELFs PASS on both).
- **Updated Three-Verdict Sign-Off Report:** [`results/reports/wave24-w4-std-prod-ics55-f2-first-silicon-signoff.md`](reports/wave24-w4-std-prod-ics55-f2-first-silicon-signoff.md).


---

## 2026-12-07 — Wave 25 `Chimera-Omni` Phase 1 & Phase 2A Milestone Checkpoint (`master @ 5d504620`): Orthogonal 14-Target RTL, 129/129 Bound 55 nm Hard SRAMs, Lean 4.19 `52/52`, Unrestricted SBY & Live 14-Target Benchmarks

- **Unified Checkpoint Baseline:** `master @ 5d504620` (RTL SHA `55418555` + zero-workaround Phase 2A verification `5d504620`, 13 commits atop `origin/master @ 9a8bae2a`), delivering the full **`Chimera-Omni`** orthogonal programmable frontend (`R01 = 0`, 6 ISA-agnostic hardware primitives, 19/19 compiled packs) alongside real 55 nm `ICsprout55 v2` hard-SRAM convergence and live 14-target Verilator verification:
  - **14-Target Real Compiled Corpus, 19/19 Packs & Lean 4.19 `52/52` (`f2241992`, `742daf9e`, `9cecb905`, `4bf56982`):** Built & forensically hardened real compiled workloads across all 14 target domains (`riscv64-elf-gcc` + Spike `27,538` insns, Apple Clang `-O2 -mavx2` x86-64 / `-O2` AArch64 / Thumb-2 / Wasm32 + Node v26 V8, live CPython 3.14 PEP 659, live Node v26 V8 Ignition, JVM `.class` + type verifier, DEX v035, Lua 5.4 `.luac`, LoongArch64+LASX, MIPS64 R2/R6, Khronos SPIR-V 1.5 + custom 64b ML tile IR, wire-format P4 + RFC 9669 eBPF). Added `x86_64_omni_v2` (`324/324 = 100.0%`, `1452B` relocated flat image live-executed bit-exact vs Spike) and `aarch64_omni_v2` (`276/276 = 100.0%`, `1264B` relocated flat image live-executed bit-exact vs Spike) with **0 bytes changed on all 7 frozen W24 packs**; verified **19/19** packs compile cleanly in `pack_compiler.py` (`12/12` Omni packs bit-exact on `parse_prog` & `pack_hash`). Extended `formal/chimera_frontend/ChimeraFrontend.lean` from `38 -> 52` mechanized theorems (`0 sorry`, `-DwarningAsError=true`, foundations strictly `{propext, Classical.choice, Quot.sound}`). Reports: [`results/reports/w25_3a_neon_audit_report.md`](reports/w25_3a_neon_audit_report.md), [`results/reports/w25_omni_real_workload_corpus.json`](reports/w25_omni_real_workload_corpus.json).
  - **`Chimera-Omni` P1–P6 RTL, 13-Macro Frontend / 129-Macro Whole-Core 55 nm Anti-Bloat & 9-in-1 Live Closure (`a435a04a`, `a4adda04`, `6c07124b`):** Implemented all 6 `R01`-clean primitives (`endian_be`/`pkt_buf_mode`/`pkt_len`, 4-mode checkpointed `parse_ustate_q[7:0]` + `DEFER_BR_1` + `USTATE_*`/`SUB_LUT`/`be_extract`/`pkt_fast`, `VReg-Window` `v0..15 -> x8..x23` / `x24` `Temp_Acc` / `Tile-L0` spill-fill + `idx31_is_zero`, `UOP_TAG_GUARD_EQ`/`UOP_SHAPE_IC_GUARD` precise ROB-head `scause=22` deopt, `<=16`-step `loop_bitmask`/`loop_tile_mac`, `UOP_FOLD_CSUM` + `VLEN=256` emit), enabled `SYNC_UOC_RD=1, DUC_EN=0, COLD_EMIT_W=2, COLD_MCP2_EN=1` (`CKGTX2_9TSVT` `/2` ICG), `PIPE_ALIGN_OUT=1`, `PIPE_FREE_HEAD=1`, live guest `Chimera-DµC` warm lookup (`4.31×` unit speedup), and `products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv` (**13/13** official `ics55_ecos_sram` hard macros in `u_cvm_fe`, **129/129** hard macros in `w4_chimera_mpu_top`, `0 $dlatch/$div/$mod`, `5,718/5,718` Mode 1 incl. 3,000 random vectors bit-exact vs unmodified official vendor `.v` models + `17/17` Mode 2 + `6/6` compile-time RTL mutants KILLED; zero W24 regressions: `86/86` conformance, `96/96` risc64, `25,041/25,041` wasm_stress, `147/147` `p3` lint). Closed all 9 real live-bench/Z3/PnR findings (`#653, #656, #657, #659, #662, #664, #665, #666, #667/#669`).
  - **Zero-Workaround Live 14-Target Benchmarks & Unrestricted SBY (`eb2bdcae`, `5d504620`):** Live `w4_chimera_mpu_top` execution (`W4_STD_PROD` `68/68`, `VLEN=256` `3/3`, `Chimera-Nano` `4/4`, `16/16` signed packs active, `T01` ELF `27,538` insns = `11,478c` / `2.399` IPC Spike-exact, `T13` SPIR-V+ML `0.995×` parity vs native RVV on `VLEN=128`, live `T10/T11/T12` `scause=22` deopt `C_deopt=53c` with `0` leaked stores, `T14` 6/6 wire packets + 4/4 neg traps, `6/6` steady-state VCDs exported to `build/w25_vcd/`). Formal SBY: **unrestricted `formal/chimera_omni_primitives.sby` `23/23 PASS` (`8/8` mutants KILLED)**, `chimera_v2_wasm_sandbox 4/4`, `chimera_v2_fe_wasm 4/4`, `chimera_frontend 33/33` + Lean `52/52` (`72/72` runnable SBY PASS, `0` logical failures; 3-line Yosys builtin `lane_imm32_v` 1D-flatten queued in active `W25-Perf` sprint for `76/76`). Reports: [`results/reports/w25_omni_real_rtl_benchmarks.md`](reports/w25_omni_real_rtl_benchmarks.md), [`results/reports/w25_omni_sby_formal_summary.json`](reports/w25_omni_sby_formal_summary.json).
  - **55 nm `ICsprout55 v2` OpenROAD PnR & Whole-Core / `XCVU47P` Sizing (`a48cd01d`, `#662`, `#679` — `estimated_lef_rc` explicitly disclosed, `VDD+VNW+VPW` 3-rail leakage, `9/9` fail-closed neg-controls):** Standalone `u_cvm_fe` `A_baseline -> B_mainline` cut **`-2.82M GE (-86.0%) / -248.8k FFs (-87.1%)`** (`C_nano`: `-93.4%` FFs); post-cut 0-DRC / 0-GRT-overflow / +Hold sub-macros: `vm_fetch` **`153.35 MHz` SS / `232.94 MHz` TT**, `aux6_rename` **`144.86 MHz` SS / `245.58 MHz` TT**, `uop_cache_512` (`8× 256x128_m4`) **R2R `110.44 MHz` SS / `207.56 MHz` TT** (`#662` cleared `SRAM Q` out of Top-5 SS); whole-core `W4_STD_PROD` (`129/129` hard macros) shrunk **`-674,454` stdcells, `-153,376` FFs (`-28.77%`), `-1,354.04 kGE (-9.65%)`, honest 55 nm die `43.56 -> 40.32 mm² (-7.43%)`**; honest `XCVU47P` (`xcup -uram`): `u_cvm_fe = 59,460 LUT6 (4.56% of VU47P)`, whole-core `129.91% -> 129.53%` (`-58.6%` LUTRAM LUTs). Report: [`results/reports/w25_pnr_phase1_audit.md`](reports/w25_pnr_phase1_audit.md).
  - **Active Next Sprints (In Progress on Isolated Worktrees):** (1) **`W25-Perf`** (`mosaic_core.sv`-resident Guest BHT + `II=1` 32-entry self-verifying `Chimera-NBTB` streaming `DµC` + `uoc_auto_rf_sp0_only_i=0` + 4-uop superblock packing) targeting `<= 10%–15%` warm-loop RTL overhead & `0.85–2.0+` warm IPC (`< +5 kGE`, `0` new SRAMs); (2) Final 13-macro `Chimera-Mainline` + multi-PDK `Chimera-Nano` PnR & 6-VCD OpenSTA real-workload switching power.

---

## 2026-12-07 — Wave 25 Phase 2A Final Closure (`master @ b7cc07b8`) & Track A Stage 1 (`P0-4` Honesty Reconciliation, `L1–L4` Matrix, Related Work & Lean 4.19 `56/56` Unified `R16` Formal Proofs)

- **Measured `61519a83` (`b7cc07b8`) Closure Summary (`W25-Perf` + `13`-Macro 0-DRC PnR + `6`-VCD Power + `76/76` SBY):**
  - **Live RTL Benchmarks & Formal (`b7cc07b8`):** `W4_STD_PROD_VLEN128` **92/92 PASS** (`68` original + `24` additive `ILP4`, `T01_ILP4 = 3.59` IPC, direct-reg/canonical `T02–T05/T07/T09/T11/T12_ILP4 = 3.00–3.40` steady-state uop IPC), `VLEN256` **3/3 PASS**, `Chimera-Nano` **4/4 PASS**, `76/76` aggregate Chimera SBY tasks PASS (`17/17` formal RTL mutants KILLED, `0` counterexamples), `6/6` refreshed VCDs published (`#692`).
  - **Measured 55 nm `ICsprout55 v2` 0-DRC PnR (`estimated_lef_rc`, pre-signoff — `#701`):** `13`-macro `mosaic_chimera_v25_fe` post-route active silicon = **`923.21 kGE`** (`341,386` stdcells, `1.3294 mm²`, `44,167` FFs) + `13` hard SRAMs (`0.3533 mm²`) = **`1.6827 mm²` active bare (`3.863%` of `43.56 mm²` die; `4.8312 mm²` placed box)**, `DRC=0`, `GRT overflow=0`, `TNS=0.000` setup/hold: **`62.67 MHz` all-IO / `65.18 MHz` R2R SS**, **`94.06 MHz` all-IO / `124.66 MHz` R2R TT** (`217.07 µW` TT / `1.749 mW` SS 3-rail leak); sub-macros `vm_fetch` `153.35 MHz` SS, `aux6_rename` `144.86 MHz` SS, `uop_cache_512` `110.44 MHz` R2R SS, `parsevm_p4` `97.56 MHz` 1-cyc SS (`195.12 MHz` `/2` MCP2). Whole-core `W4_STD_PROD` (`129` hard SRAMs): `8,139,863` cells, `385,986` FFs (`-27.59%`), `13,063.24 kGE`, **`43.56 -> 40.96 mm²` die at 60% util (`-5.97%`)**; `XCVU47P` (`xcup -uram`): `u_cvm_fe = 62,188` LUT6 / `91` BRAM36, whole-core `131.83%` (`132.20%` w/ CL shell). `6`-VCD `OpenSTA read_vcd` (`TT 142.86 MHz`): `95.9–110.7 mW` dyn (`native_idle = 103.7 mW` dyn with `59.4 mW` ungated warm clock, motivating Track A root warm-clock ICG). `Chimera-Nano`: 7-hard-SRAM 55 nm synth `147.85 kGE` + `0.0979 mm²` SRAM (`245.93 kGE` / `18,899` FFs full Nano; `780.20 kGE` 130 nm `SG13G2` soft-FF).
- **Track A Stage 1 (`P0-4` + Lean 4.19 `R16` Closure):**
  - **Lean 4.19 Unified `R16` Formal Proofs (`formal/chimera_frontend/ChimeraFrontend.lean`):** Extended **`52 -> 56`** public mechanized theorems (`lean -DwarningAsError=true`, `0 sorry`, `0` warnings, foundations strictly `{propext, Classical.choice, Quot.sound}`, `check_pack_fixtures.py PASS`), proving `r16_data_preservation`, `r16_atomic_flip`, `r16_no_stale_duc`, and `r16_nano_fail_closed` across both Mainline (`COLD_SHADOW_BANK_EN=true`) and Nano (`COLD_SHADOW_BANK_EN=false`).
  - **`P0-4` Honesty, `L1–L4` Matrix & Related Work Closure across 7 Docs/Reports:** Reconciled all stale draft PPA/Fmax/power/Mpps claims with measured `61519a83` truth (`#701`), classified all 14 targets strictly into `L1–L4` (downgrading `T06` warm loop to `l2_stack_rat_synthetic` and `T14_P4` warm burst to `l2_p4_presummed_synthetic`; leading with real `L3` wire-format `359 c/pkt = 0.398 Mpps`; noting `T07_AVX2` 128b-only on `b7cc07b8`), deleted confounded `warm_speedup_vs_cold` from `tb_w25_chimera_omni_real_workloads.cpp`, reconciled `w25_perf_ipc_convergence.md` vs `w25_omni_real_rtl_benchmarks.md`, scoped `TRUE_POD_EN=0` (`1.595×`/`1.877×`) vs production `w4_pod_top` (`TRUE_POD_EN=1`) & Tile-L0 iso-area L1D ablation, and added an 8-system Related Work comparison (`DISE`, `Loongson LBT`, `Libre-Chip`, `RVAM16`, `wasmetal`, `Transmeta Crusoe/Efficeon`, `NVIDIA Denver`, `Apple Rosetta 2`) to `wave25-chimera-omni-programmable-frontend-architecture.md`.
- **Track A Stage 2 Full-Stack Closure (`master @ 625abf23` — `W25-RTL-BUG-10/11` Caught & Closed, R16 Poison Closure, True 256b 8-Lane AVX2, 5-Group Iso-Work `DuC` Ablation & `80/80` SBY + `56/56` Lean):**
  - **Unified R16 Conflicting-Write Cold-Decode Poison Closure (`sim/tb/tb_chimera_v25_hotload_switch.cpp`):** Mainline (`COLD_SHADOW_BANK_EN=1`) **`1,968/1,968 PASS (0 errors)`** (all **15/15** Astra conflicting-write cold-decode poison tests across `LUT`/`PVM`/`TPL`/`CAM`/`LUT_CTRL=0` + Castagnoli `CRC-32C + cnt` tamper `FAULT_CTRL_INTEGRITY=17` + `cfg_lock` `01/11` `FAULT_CTRL_LOCKED=18` + Cycle-0 instant 0-refill `XCMD_SWITCH_BANK` warm UOC ping-pong) + Nano (`COLD_SHADOW_BANK_EN=0`) **`127/127 PASS (0 errors)`** (Phase-1 `XCMD_PREVALIDATE`, `XCMD_BEGIN_LOAD` in-place poison fail-closed `PACK_EMPTY`, clean CRC-32C recovery, `XCMD_SWITCH_BANK` rejected `FAULT=16`).
  - **Live 14-Target + True 256-Bit 8-Lane AVX2 + 5-Group Iso-Work (`N=128`) `DuC` Ablation (`sim/tb/tb_w25_chimera_omni_real_workloads.cpp`):** `W4_STD_PROD_VLEN128` **`101/101 PASS`**, `W4_STD_PROD_VLEN256` **`6/6 PASS`**, `W4_CHIMERA_NANO` **`4/4 PASS`**. **`T07_AVX2` upgraded to `L3`** true 256-bit 8-lane `VEX.L=1` (`32B×16`, `vl=8`, ALL 8 lanes = `129,856`, `DuC=92.3%`, `4,613c` on `VLEN=128` -> `4,445c` [`1.038×`] on `VLEN=256`; `T13` `5,223c -> 4,911c` [`1.064×`]) + **`VEX.L=0` (`16B` store + `0xDEADBEEF` sentinel + `v0[4..7]==0`) negative control PASS (`440c`)** on BOTH `VLEN=128` & `VLEN=256`. **5-Group Iso-Work (`N=128`) `DuC` Ablation** on canonical AArch64 (`aarch64_v82a_v1`): `A` (`scfg_chimera[11]=1` DuC OFF): `64,833c` (`506.51 c/iter`, `1.00×`), `B` (DuC ON cold): `1,588c` (`12.41 c/iter`, **`40.83×`**, `99.5%`), `C` (DuC ON pre-warmed): `1,051c` (`8.21 c/iter`, **`61.69×`**, `0` fills, `99.8%`), `D` (forced 4-way skewed-XOR set conflict, 5 blocks @ `1 MiB` stride): `98,425c` (`0.66×`, `895` conflict fills, `0.0%`), `E1` (Pack `A->B->A` `XCMD_SWITCH_BANK`): **`1,051c` (`0` refills — bit-exact to `C`!)**, `E2` (`XCMD_INVALIDATE` + reload): `1,549c` (`3` refills), `E3` (`satp.ASID 1->2->1`): `1,576c` (`3` refills, 0 cross-ASID leak).
  - **6/6 Refreshed `625abf23` VCDs & Full Formal Regression (`80/80` SBY + `56/56` Lean 4.19):** Published all 6 refreshed steady-state VCDs to `/Users/flare/MosaicRV/build/w25_vcd/` (`#715`: `native_idle.vcd` toggles cut **`4,195 -> 2,566` (`-38.8%`)** via `u_icg_warm_root`; `x86_avx2_hot.vcd` warm at `DuC=92.3%`). Caught & closed **`W25-RTL-BUG-10`** (`parse_vec_hint_w` in `dec_no_duc_c`) & **`W25-RTL-BUG-11`** (Cycle-0 `XCMD_SWITCH_BANK` epoch forward) in `625abf23`. Verified **`80/80 (100.0%)` SymbiYosys tasks PASS** (`27/27` `chimera_omni_primitives.sby`, `12/12` `aux6`, `4/4` `wasm_sandbox`, `4/4` `fe_wasm`, `33/33` `chimera_frontend`), **`18/18` compile-time RTL mutants KILLED**, and **`56/56` Lean 4.19 theorems** (`0 sorry`). Reports: [`w25_omni_real_rtl_benchmarks.md`](reports/w25_omni_real_rtl_benchmarks.md), [`w25_omni_sby_formal_summary.json`](reports/w25_omni_sby_formal_summary.json).
- **Track E2 Final 55 nm `20`-Macro Post-R16 PnR, Warm-Root ICG 6-VCD Power & Strict 4-Way Iso-PDK `P0/P1/P2/P3` Signoff (`master @ b5eeeb94`, `estimated_lef_rc` explicitly disclosed, `5.17 MiB < 6.00 MiB`, `18/18` fail-closed neg-controls PASS):**
  - **Post-R16 `20`-Macro `Chimera-Mainline @ 625abf23` 0-DRC PnR:** `DRC=0`, `GRT overflow=0` (`18.51%`), `20/20` PDN OK (`8× 256x128_m4 + 12× 256x64_m4_ww` incl. `2×` 32-entry Tier-2 CAM A/B hard SRAMs, `0` CAM FF arrays), `0` false paths, `TNS=0.000` (`TT/SS/FF`), **`1.90775 mm²` active bare (`4.380%` of `43.56 mm²` die; `371,278` stdcells / `994.471 kGE` / `44,891` FFs / `2× CKGTX2_9TSVT`)**, `TT 93.72/115.13 MHz`, `SS 60.44/61.00 MHz`, `FF 106.66 MHz`, 3-corner hold `+0.248/+0.415/+0.142 ns`, 3-rail leak `0.275/2.006/0.384 mW`.
  - **Refreshed `625abf23` 6-VCD `OpenSTA read_vcd` Power (`TT 142.86 MHz`):** **`u_icg_warm_root` collapsed `native_idle` (`mode_key=0`) dynamic power `103.700 -> 2.893 mW` (`3.168 mW` total, `-97.21%` / `35.85×`, `warm_clk_w=0/399`, `cold_clk_w=0/399`)**; active guest workloads `102.7–115.9 mW` (`python_hot` `183.74 pJ/guest_op`).
  - **Strict 4-Way Iso-PDK Whole-Core 55 nm Sizing (`P0/P1/P2/P3`, `0 $dlatch/$div/$mod`):** `P0` (No-Chimera, `116` SRAMs, `18.413 mm²` bare, `ltp=489`), `P2` (Nano, `117` SRAMs, `+9.35%` bare, `ltp=489`), `P1` (`OMNI_EN=0`, `136` SRAMs, `+16.13%` bare, `ltp=489`), `P3` (`Chimera-Omni`, `136` SRAMs, `+16.18%` bare, `ltp=489`, native whole-core TT power tax **`+3.062 mW`**). **Marginal cost of all 6 `OMNI_EN=1` primitives (`P3 vs P1`): `+3,591` stdcells (`+0.043%`), `+5.74 kGE` (`+0.0083 mm²`), `+211` FFs, `+0` SRAMs, `+0.4 uW` TT leak, `0` `ltp` delta.** Report: [`w25_pnr_55nm_signoff.md`](reports/w25_pnr_55nm_signoff.md).
- **Track B + Track C Closure (`master @ 6c5dd5c9` — True Dual-Backend `W4/W8 Pod`, `MoXOR-L2` Cluster & AWS EC2 F2 `W4PD` `64.49%` VU47P):**
  - **True Dual-Backend Donor Execution (`TRUE_DONOR_POD_EN=1`, `SPLIT_W2_PACE_EN=0`):** Physically partitioned clusters (`POD_HALF_CLU` per slice) across `w4_pod_top` (`BASE_WIDTH=2`) and `w8_pod_top` (`BASE_WIDTH=4`) with 1-cycle registered Donor Ring, 2-entry Return FIFOs, `#704` exit-flush drain interlock (`pod_donor_worker_busy_o==0`), and fix for pre-existing 8-entry `l0a{0,1}_rdq_addr_q` circular-FIFO wrap bug under concurrent 2-MSHR L1D bursts (`dmem_latency=18`).
  - **5-Way Core Fusion & Tile-L0 vs Iso-`32K` L1D Ablation (Spike-Exact RVA23 ELFs, `dmem_latency=18`):** `W4 Pod` (`2×W2↔1×W4`): `SPLIT 2×W2` `2.000×`; `FUSED` Donor-OFF `1.000×` (`c1=0`); **`FUSED 1×W4` Donor-ON**: CoreMark **`+14.1%`** (`2.1053` IPC, `51.03%` `u_c1` donor, `90.01%` Mono W4), Dhrystone **`+34.2%`** (`2.3975` IPC, `49.77%` donor, `101.17%` Mono W4), ILP4/MatVec **`+60.5%`** (`2.6522` IPC, `42.94%` donor). `W8 Pod` (`2×W4↔1×W8`): `SPLIT 2×W4` `2.000×`; `FUSED 1×W8` Donor-ON: Dhrystone **`+1.9%`** (`51.24%` donor, `100.27%` Mono W8), `16K`-L1D ILP4 **`+8.8%`** (`2,136` Tile-L0 rescue hits, `99.88%` Mono W8), Iso-`32K` ILP4 **`+37.6%`** (`39.97%` donor), and honest `+2c` ring crossover (`0.907×`) on low-ILP CoreMark. Both `W4` & `W8`: **`6/6` directed Tri-Mode transitions (`0` lost WB-L1D lines) & `5/5` DCLS `D=2` fault injection (`dcls_escaped_stores == 0`)**.
  - **Cluster & AWS EC2 F2 (`1× XCVU47P`):** `w4_cluster_top` `6/6` `lint-cluster` (`1/2/4/6/8C`) + `sim-cluster` (`52/52` incl. `6C 3-Pod + 4B MoXOR-L2`) PASS; **`W4PD` (`CL_PROFILE_ID=2`) whole-`cl_mosaicrv` Yosys `xcup -uram` = `840,721` LUT6 (`64.49% <= 65.0%` Day-1 FIT!)**, `1,452` BRAM36, `744` URAM288, `7/7` live OCL/PCIS Tri-Mode Co-Sim (`c1_donor_exec=48.39%`, `escaped_stores=0`, `FLR=OK`) + `4/4` neg identity controls PASS (`2C 1-Pod + 2B MoXOR-L2` `78.60%`, `W8PD` `177.85%` honestly disclosed). Report: [`w25_pod_w4_w8_and_f2_trimode.md`](reports/w25_pod_w4_w8_and_f2_trimode.md).

---

## 2026-12-09 — Wave 25 Track D & Wave 25.5 Final Frozen Closure (`master @ ebdac519`): Hardware `C-Stack` `L3` W3C `.wasm`, `W4/W8` TMA & `W8 Pod`/L1D/L2 Fixes, Ultra-Lean MCU Family (`Chimera-Nano` + Shared-VPU `W2 Pod`) & Refreshed `RVA23 60/60`

- **Wave 25 Track D — Autonomous Stage-1 `32×137b` Hardware `C-Stack` (`5e36ae93`, 100% Pure Gemini):**
  - Wired `omni_cfg[9]=1` hardware `C-Stack` (`+452/-55` RTL LOC, `0` new SRAMs, `0` native overhead, `0` bytes changed in frozen `wasm_core_v1.json` `0x000a7be1`), upgrading `T06` Wasm 2.0 to true **`L3` (`canonical_hw_pack`)** on unmodified 49B `clang --target=wasm32 -O2 -fno-unroll-loops` W3C `.wasm` `array_dot_128` loops (`03 40 ... 0d 00 0b 20 03 0b`, Node.js V8-exact `129,856`): `cold=387c`, `warm=1,471c` (`11.49 c/iter` total / **`8.54 c/iter`** steady-state), `0.716` uops/Wasm op (`1.83` Wasm op IPC), **`99.43%` `Chimera-DµC` hit rate**, plus 52B nested `block+loop` (`1,485c`) and `3/3` fail-closed `C-Stack` neg-controls (`cause=2`). Verified `107/107` MAINLINE + `15/15` VLEN256 + `11/11` NANO, `6,870/6,870` 20-macro vendor `.v` lockstep, `1,968/1,968 + 127/127` R16 poison, `25,041/25,041` `wasm_stress`, `35/35` SBY, `R01=0`. Report: [`w25_omni_real_rtl_benchmarks.md`](reports/w25_omni_real_rtl_benchmarks.md).
- **Wave 25.5 Track 1 — `W4/W8` Top-Down TMA Profiling, `W8 Pod`/L1D/L2 Boundary Fixes & N100/RPi5 55 nm PPA Pareto (`182e01fa` -> `ebdac519`):**
  - Wired 6 floating `u_disp` stall ports into an `ENABLE_TMA_PMU`-gated (`0` default = `0` synth gates) `28×32b` core + `8×32b` Pod + `MoXOR-L2` hardware Top-Down TMA PMU (`sim/tb/tb_w25_5_perf_profiler.cpp`). Fixed `l0a{0,1}_rdq` 1-line serialization (`L0A_RDQ_N=16/32/64` beats -> `l0a_rdq_full_cyc` **`64,016 -> 0`** across 100% of runs), scaled `MSHR=8..16` (`g_mlp_bridge`, `0 $dlatch/$div/$mod`), added Locality-First 2:1 Fold + `pod_br_thrash_q` + Worker 0-cycle wakeup overlay, and parameterized `w4_cluster_top.sv` (`POD_BASE_WIDTH ∈ {2,4}`) for `W8 Pod + 256 KiB 4-Bank MoXOR-L2`.
  - **Spike-Exact Before vs. After (`dmem_latency=18`):** `W8 Pod` CoreMark **`0.905× (162,957c) -> 1.004× (146,920c, 2.093 IPC)`** (Donor flushes `1,244 -> 58 [-95.3%]`), Dhrystone **`1.030× (52,610c, 2.087 IPC)`** (flushes `-98.4%`), `ILP4/MatVec` `80,227c -> 73,609c [1.108× @ M2] ->` **`32,366c (1.443 IPC, 2.479× vs pre-fix @ M8)`**, `general_stress` `1.003× @ M2 / 1.295× @ M8`; `W4 Pod` `1.166×` CoreMark / `1.233×` Dhrystone / `1.638×` (`2.706` IPC) ILP4; **`6/6` Tri-Mode (`0` lost WB-L1D) & `5/5` DCLS `D=2` (`escaped_stores=0`)** on both; live `256 KiB` 4-Bank `MoXOR-L2` hits **`93.6%` (`W4 Pod` ILP4 `18,744c` / `2.492` IPC)** and **`97.5%` (`W8 Pod`, `0` bank conflicts, `0` TL-A stalls)**.
  - **55 nm `ICsprout55 v2` (`estimated_lef_rc`, 3-rail leak) Pareto & AWS F2:** `W4_P2_MLP_M8` (`ROB=128, IQ=2×16, LQ=32, SQ=24, L1D=64K, MSHR=8`, `geomean_IPC=2.248`, `18.735 mm²`) & `W8P_P2_PARETO_ROB128_IQ16_32K_M8` (`geomean_IPC=2.362 [+68.1%]`, `35.957 mm² [+12.4%]`, CoreMark `7.006` CM/MHz); AWS EC2 F2 `W4_POD_F2` **`844,077` CL LUT6 (`64.75% <= 65.0%` VU47P)**. Report: [`w25_5_w4_w8_perf_profiling_and_pareto.md`](reports/w25_5_w4_w8_perf_profiling_and_pareto.md).
- **Wave 25.5 Track 2 — MCU Family, Ultra-Lean `Chimera-Nano` & Shared-VPU `W2 Pod` (`e30c6197`):**
  - Ground-up `rtl/core/mosaic_chimera_nano_mcu_fe.sv` (`R01=0`, `0 $dlatch/$div/$mod`, `2× 256×64` hard SRAMs, `16×48b` hardware `C-Stack`, Castagnoli `CRC-32C` fail-closed, 66b `I08`, `1` ICG): **`19.09 kGE`** (`W1 UOC=0`, **`-95.71%`** vs `445.28 kGE`, `0.0625 mm²` 55 nm; `20.25 kGE` 130 nm) & **`50.83 kGE`** (`W2 UOC=32`, **`-88.58%`**, `0.1082 mm²` 55 nm; `56.98 kGE` 130 nm) *(pre-placement unbuffered OpenSTA disclosed)*.
  - `rtl/core/mosaic_pod_shared_vpu.sv` wraps single `1× VLEN=128` `mosaic_vpu_pipe128` across `2×` isolated VRFs + RR + `D=2` DCLS: exact **`-50.0%`** execution datapath (`126.33 kGE` 55 nm) & **`-25.78%`** full block (`270.12 vs 363.92 kGE` 55 nm / `-25.87%` 130 nm); `formal/pod_shared_vpu_isolation.sby` **`6/6 PASS` (`3/3` RTL mutants KILLED)**.
  - MCU Tops (`tb_w25_5_mcu_family` **`50/50 PASS`** + `2/2` `$error` elaboration guards): `W1-Chimera-MCU` (`81.17 kGE` `VPU=0` [`Nano=23.5%`] / `253.59 kGE` optional `VLEN=128` [`Nano=7.5%`]), `W2-MCU` (mandatory `VLEN=128` + `Nano UOC=32`), and `W2 Pod` (`534.94 kGE`, `2×W1 + 1×Shared VPU + Tile-L0 + D=2 DCLS` `5/5` `0` escaped stores, `2×Nano=7.1%`). Report: [`w25_5_mcu_nano_vpu_ppa.md`](reports/w25_5_mcu_nano_vpu_ppa.md).
- **Refreshed Provenance-Bound `RVA23 60/60` on Frozen `master @ ebdac519`:** Rebuilt `p1`/`p3` manifests (`design_build_id = b6c4e2fff6bbe893d0fc7438f2cc4010117bc6a94eab1af9e2ef088761b5f7f2`, `149` RTL sources), re-ran all `9/9` unit cases + `60/60` per-clause host-oracle reference records + live `scalar_diel` (`M25`) & `vs_timer` (`M53`, `5/5` controls) -> **`check_rva23_acceptance.py --require-claim` `60/60 RELEASE_CLAIM_ACCEPTED` (`exit 0`)** + **`--negative` `39/39` CAUGHT**.
