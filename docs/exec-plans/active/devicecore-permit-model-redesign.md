# DeviceCore 许可模型重设计执行计划

- **对应目标**：按单一权威许可状态机、一次性许可令牌与自动化机器反例引擎（随机交错 + 线性化校验 + 变异测试 + TSan）重构 `DeviceCore` 输入许可模型，并收口双平台桥接连接与旁路。
- **开始日期**：2026-12-29
- **基线提交**：`b898638`（`t3/devicecore-permit-model`）
- **关联文档**：[架构说明](../../architecture.md)、[术语表](../../glossary.md)、[ADR 0006 并发模型与输入临界区](../../decisions/0006-concurrency-model.md)、[开发约定](../../../AGENTS.md)

## 1. 基线与目标

当前原生工程中，设备许可状态分散在 `DeviceSession` actor 字段、`AtomicInputPermitBox`、`snapshotLock` 与 `DeviceInputExecutor.stateLock` 四处，且底层控制连接可重复 `attach`/`detach`、缺少连接纪元、命令可重复提交、`VerifiedInputCommand` 可被外部构造或经回放/驱动公开属性旁路重放、锁屏停发尚未在核心层落地。

本阶段完成后，全仓须满足五条不可突破的许可不变量：

1. **唯一权威**：影响输入许可的全部状态只由 `DevicePermitStateMachine` 独占托管；非安全会话编排态与许可态零字段重叠。
2. **固定归属**：操作产生瞬间钉死不可变 `InputContext`（含 `session`、`connectionEpoch`、`authorizationSequence`、`geometryID`、`owner`、`binding`），绝不迁移到新会话、新连接或新授权。
3. **一次提交**：每条原始操作（`intentID`）同纪元最多签发一次；每枚一次性令牌（`tokenID`）采用 Burn-Before-Verify（先销毁后校验再写入），首次提交无论成功、被拒或结果未知均永久终态；写入结果明确区分 `committed` / `rejected` / `deliveryUnknown`。
4. **原子撤权与不可重绑连接**：每次底层连接建立独立、不可重绑定的 `ControlConnection` 实例，由状态机独占；撤权、连接关闭与最终写入在同一临界区内全序串行；`cleanupTouchCancel` 与常规输入共用唯一原子提交入口并按独立策略表放行。
5. **失败安全与机器反例覆盖**：只读、撤权持续禁控、锁屏（`.locked`）与锁屏状态不明（`.unknown`）均 fail-closed；全部核心逻辑由独立纯值参考模型、随机交错缩减器、短历史线性化校验器、10 项变异测试与 TSan 持续检验。

## 2. 完成定义（每个小 PR 通用准出条件）

- 一 PR 一单一边界，先验后合，不把重构、桥接迁移与文档大改塞进同一笔 PR。
- 全程离线验证（显式禁用 `FLYN_LIVE_*`），不连接物理手机、不唤起桌面窗口、不触碰真实会话账本。
- 涉及输入许可内核、连接所有权、撤权或旁路守卫的高风险 PR（**PR 2、PR 3a、PR 3b**），合并前各自另开全新上下文的 agent 完成独立反例复核，再由人审。
- 每次改动构建/检查入口时同步更新 [README.md](../../../README.md)；全部阶段完成后将本施工单移入 `docs/exec-plans/completed/`。

## 3. 拆分任务（5 个小 PR，严格串行递进）

1. [x] **PR 1：测试尺子、TSan 本地入口与本施工单（0 行生产代码改动）**
   - 范围：
     - 新增本执行计划；
     - [Makefile](../../../Makefile) 新增 `make test-flynkit-tsan`（使用独立 `.build-tsan` 缓存，先本地实测稳定性与耗时，暂不改 CI），同步更新 [README.md](../../../README.md) 与 `.gitignore`；
     - 在 `Packages/FlynKit/Tests/DeviceCoreTests/` 新增独立纯值参考模型 `ReferencePermitModel`、Delta-Debugging 反例缩减器、Wing-Gong 短历史线性化校验器、固定种子随机交错驱动框架与 10 项强制变异自检。
   - 验收命令：
     - `make test-flynkit FILTER=ReferencePermitModel`
     - `make test-flynkit-tsan FILTER=DeviceCoreTests`
     - `make check`

2. [ ] **PR 2：`DeviceCore` 单一权威许可内核（仅改 `DeviceCore` + 测试）**
   - 范围：
     - 新增 `DevicePermitStateMachine`（纳入热路径零 `await`/零 `Task` 守卫）、`InputContext`、`InputPermitToken`、`InputCommandPayload`、`InputDispatchRecord`、`ControlConnection`、`CommitWriteCapability`、`ControlWriteOutcome`、`ScreenLockState`（`.unlocked` / `.locked` / `.unknown`，核心默认 `.unknown`）、`InputAuthorizationPolicy` / `InputAuthorizationState`、`SessionOrchestrationStore`、`SnapshotBroadcaster`、`ReplayControlConnection`；
     - 重构 `DeviceSession`、`DeviceInputExecutor`、`InputRouter`、`OfflineWorkspaceController` 切到单一权威内核，删除多副本与 `reconcile` 代码；
     - 仅保留极薄 `@available(*, deprecated)` 兼容垫片承接旧 `SynchronousInputTransport` / `revokePermitAndDrain` / `VerifiedInputCommand`，让 `AndroidBridge`、`AppleBridge`、`App/Flyn` 本 PR 内 0 改动全绿编译（**全部临时垫片记入 PR 3b 必删清债**）；
     - 将 PR 1 的随机交错、核心反例、并发双消费、短历史线性化与 TSan 正式接到真实 `DevicePermitStateMachine` 与 `DeviceSession`。
   - 验收命令：
     - `make test-flynkit FILTER=DeviceCoreTests`
     - `make test-flynkit-tsan FILTER=DeviceCoreTests`
     - `make check`
   - 文档同步：按 [AGENTS.md](../../../AGENTS.md) 同步更新 [架构说明](../../architecture.md) 中受 `DeviceCore` 许可内核接口变更影响的段落。
   - 合并前要求：全新上下文独立反例复核。

3. [ ] **PR 3a：双平台桥接收口（`AndroidBridge` + `AppleBridge` 迁移）**
   - 范围：
     - `AndroidBridge`：实现不可重绑定 `ScrcpyControlConnection`（有界写入 + 三态结果 + 先 `detachControlConnection` 再关 FD），删除 `ScrcpySessionDriver` 直接改写 `permitBox` 的旋转 hack 改用 `freezeVideoInputForGeometryTransition`，隐藏可写 `inputTransport` 仅暴露只读连接状态，编码测试迁移至 `InputCommandPayload`，离线有控测试夹具显式设置 `ScreenLockState.unlocked`；
     - `AppleBridge`：实现不可重绑定 `CoreDeviceControlConnection` 并隐藏可写传输，为 `IPhoneMirroringSessionController` 的控制恢复路径补齐 `expectedSession` 护栏，离线有控测试夹具显式设置 `ScreenLockState.unlocked`（iPhone 桥接 `touch_cancel` 的 `(0.5, 0.5)` 语义差异单独标明待真机验证）。
   - 验收命令：
     - `make test-flynkit`
     - `make test-flynkit-tsan FILTER=AndroidBridgeTests` 与 `make test-flynkit-tsan FILTER=AppleBridgeTests`（实测双桥接 TSan 基线）
     - `make check`
   - 文档同步：按 [AGENTS.md](../../../AGENTS.md) 同步更新 [架构说明](../../architecture.md) 中双平台桥接连接与控制通道描述。
   - 合并前要求：全新上下文独立反例复核。

4. [ ] **PR 3b：拔除 `DeviceCore` 临时垫片与旧 API + 封死旁路守卫**
   - 范围：
     - **彻底删除** PR 2 留下的临时兼容垫片、`AtomicInputPermitBox`、`InputPermit`、旧 `SynchronousInputTransport` 与公开 `VerifiedInputCommand.init`；
     - 确认外部模块既无法构造发送凭据也无法直接取得可写连接；
     - 在 `ArchitectureBoundaryAndInvariantGuardTests` 增加热路径与防旁路静态守卫（禁止 `DeviceCore` 外引用已废弃许可类型或绕过 `ControlConnection` / 令牌提交）。
   - 验收命令：
     - `make test-flynkit`
     - `make test-flynkit-tsan`（按 PR 2/3a 实测确认的干净范围）
     - `make check` + `.agents/skills/verify-flyn/scripts/verify-flyn.sh drive arch-guardrails`
   - 合并前要求：全新上下文独立反例复核。

5. [ ] **PR 4：CI TSan 门禁 + 架构/ADR 文档同步 + 施工单归档**
   - 范围：
     - 按 PR 2 / PR 3a / PR 3b 实测的稳定性与耗时结果，将确认无系统框架噪音的 TSan 范围接入 [.github/workflows/native.yml](../../../.github/workflows/native.yml)；
     - 同步更新 [README.md](../../../README.md)、[架构说明](../../architecture.md)、[ADR 0006](../../decisions/0006-concurrency-model.md) 与 [Feature Map](../../../.agents/skills/verify-flyn/features/README.md)；
     - 将本施工单移入 `docs/exec-plans/completed/`。
   - 验收命令：
     - `make check`
     - `make test-flynkit-tsan`

## 4. 中途决定与发现的问题（仅末尾追加）

- `2026-12-29`：完成 v1 设计评审并收口为 v2 方案，采纳全部 P0/P1 意见：改为不可重绑定 `ControlConnection` 消除连接纪元 TOCTOU、操作产生瞬间钉死全必填 `InputContext`、Burn-Before-Verify 消除被拒令牌复活、收紧连接独占与只读 `InputDispatchRecord` 封死发送旁路、撤权持续生效且提升控制须带预期护栏、`ScreenLockState` 增加 `.unknown` 且核心 fail-closed、写入结果区分 `committed`/`rejected`/`deliveryUnknown`、先写独立纯值参考模型与 10 项变异测试再重构生产代码。
- `2026-12-29`：决定将整体落地拆为 5 个严格递进的小 PR（PR 1 → PR 2 → PR 3a → PR 3b → PR 4），将双平台桥接迁移（PR 3a）与旧 API/垫片清理加旁路守卫（PR 3b）进一步拆开，降低单笔 diff 体积并让每次独立反例复核更聚焦。
- `2026-12-29`：完成 PR 1 离线验证基线（0 行生产代码改动）：`ReferencePermitModel` 5/5 通过（含 9 类核心反例、64 种子随机交错差分、10 项强制变异 100% 捕获并缩减、短历史线性化正反例、8 线程并发双消费）；`make test-flynkit-tsan FILTER=DeviceCoreTests` 实测 90 项 / 14 套件全部通过（3.582s，0 条 TSan 警告）。
- `2026-12-29`：在 Apple Swift 6.4.4（默认 `--build-system swiftbuild`）上发现既有 `AppleBridgeTests` 符号链接 `WorkspaceViewModel.swift` 间接 `import AndroidBridge` 导致独立 `.xctest` 链接失败；在 [Makefile](../../../Makefile) 中通过按工具链默认构建系统自动探测追加 `--build-system native`（仅在 Swift 测试目标按需延迟求值，且不在 PR 1 宣称覆盖未实测版本，CI `macos-15` 已实跑通过）兼容处理。
- `2026-12-29`（PR #32 独立复核修复）：根据 Codex 对抗性审阅结果全面加固测试尺子与参考规格——① 10 项强制变异改为由独立不变量检查器（INV-1~INV-7，零差分依赖）在固定 64 种子随机符号语料（与 `FLYN_FUZZ_SEED` 解耦）中直接捕获真实目标安全违规并完成谓词保持型逻辑槽位缩减，并将 `seed=1310` 纳入无缺陷差分永久回归集合；② 新连接（`attachNewConnection`）强制清空 `controlReady`/`bindingProof`、重连置 `requiresFreshFrameForControl` 并撤权；③ 权限提升动作改为非可选预期护栏、删除 `requiredCapabilityOverride`；④ 未可信结束活跃手势直接污染关闭连接（根除 seed 1310 手势重叠）；⑤ `intentID` 去重改无静默淘汰 fail-closed、新代次帧号不继承旧代次、呈现门禁拒虚构帧号/空绑定/冻结前旧几何、清理取消 `deliveryUnknown` 不被 `enableControl` 覆盖，并增加阴险失败重试变体验证 `INV-2-NoRetryAfterDeliveryUnknown`；⑥ `LinearizabilityChecker` 区分 `.inconclusive` 与 `.nonLinearizable`；⑦ 修复 `Makefile` 延迟求值与去 `eval`，并同步更新 [arch-and-safety-guards.md](../../../.agents/skills/verify-flyn/features/arch-and-safety-guards.md)。复测基线：`FLYN_FUZZ_ROUNDS=2000` 全 3 组配置（6,000+ 轨迹）0 违规，`FLYN_FUZZ_SEED=1310` / `FLYN_FUZZ_SEED=1` 均 5/5 通过，`make test-flynkit-tsan FILTER=DeviceCoreTests` 90 项 / 14 套件通过（2.181s，0 TSan 警告），`make check` 185 项 / 24 套件与原生无签名构建全绿。
- `2026-12-30`（PR #32 第二轮复审修复）：根据 Codex 第二轮对抗性探针补齐全部 4 项 P1 与 3 项 P2——① 同会话代次 `acceptFrame` 要求帧号严格递增（`frameID > prevID`），杜绝重连与旋转冻结期间靠重复旧帧恢复控制，并在独立追踪器核验 `INV-6-FreshFrameIntegrity` / `INV-6-StaleUnfreeze`；② 所有会话换代路径（含 `invalidateBinding`、`setViewOnly(true)`）撤销旧代次画面资格，授权/签发/消费/清理取消与提交审计统一核验 `latestFrameSessionGeneration == sessionGeneration`（`INV-2-FrameSessionMatch`）；③ `markRecovered` 凡未能启用控制或显式降级均无条件放弃活跃手势并撤销已有授权（`INV-6-DowngradeRevokesAuth`）；④ 手术刀级收紧第 8 项变异 `allowStalePresentationToUnfreeze` 仅在冻结期解除冻结并由专属 `INV-6-StalePresentationUnfreeze` 捕获（缩减轨迹强断言含冻结+呈现），同时 `StandaloneInvariantTracker(initialSnapshot:)` 根除第 0 步盲区；⑤ 呈现门禁按当前几何真实接收帧集合与每画布高水位拒绝虚构历史帧及 `clearPresentation` 后重放；⑥ 独立追踪器 `intentID` 去重统一按 `(sessionGeneration, connectionEpoch, authSeq, geometryID, intentID)` 并在签发时直检；⑦ 同步更新验证功能地图索引 [features/README.md](../../../.agents/skills/verify-flyn/features/README.md)。
- `2026-12-30`（PR #32 第三轮复审修复）：闭环 Codex 第三轮独立探针发现的全部 3 项 P1 与 1 项 P2——① 全部 5 条会话换代路径（`setViewOnly(true)`、`invalidateBinding`、`invalidateSessionAndBeginReconnect`、`stopMirroring`、`disconnect`）统一清空 `bindingProof` 与 `expectedSurfaceBinding`，由独立追踪器 `INV-6-GenerationResetIntegrity` 守卫（对齐 [架构说明](../../architecture.md) 换代丢弃旧证明、移除旧画布规则）；② `videoInterrupted` 置 `requiresFreshFrameForControl = true`、`controlReady = false` 并清空当前几何真实接收帧集合，`acceptFrame` 在 `!videoReady` 恢复时推进 `geometryID`，杜绝视频中断前迟到呈现回执恢复输入（`INV-6-VideoInterruptionBoundary`）；③ `RefWriteAttempt` 携带完整 `audit` 快照，`StandaloneInvariantTracker` 对 `.committed` / `.notSent` / `.deliveryUnknown` 全三种写入尝试统一审计许可安全条件，消除锁屏后返回 `deliveryUnknown` 时的追踪漏报；④ `RefModelSnapshot` 暴露当前几何接收帧集合与每画布高水位供中段快照无损初始化追踪器（后续步骤仍由追踪器独立维护），并将并发测试队列 QoS 由 `.userInteractive` 调为 `.default` 避免在低配 CI runner 上抢占并行套件调度。
- `2026-12-30`（PR #32 第四轮复审修复）：闭环 Codex 第四轮发现的全部 2 项 P1 与 1 项 P2（且 `f0f7c4a` 远端 GitHub Actions `verify` + `build-and-test` 已双绿通过）——① `StandaloneInvariantTracker` 将 `INV-5` 手势良构与防重叠核验下沉至 `writeAttempts` 逐次写入尝试（仅在 `.committed` 推进活跃手势），覆盖 `.committed`/`.deliveryUnknown`/`.notSent` 全三种写入结果；② `actionEffectivelyRevokedTokens` 补齐 `consumeTokenWithInterleavedPreemption` 全部抢占事件以即时捕获 `INV-4-ZeroTokensAfterRevoke`；③ `SymbolicTraceRunner.resolveStep` 严格保留 `touchMove`/`touchUp` 指定 `gestureSlot` 身份不再静默改写为活跃手势，生成器显式跟踪 `gestureSlotByUUID` 匹配真实活跃槽位。
- `2026-12-30`（PR #32 第五轮复审修复）：闭环 Codex 第五轮发现的全部 2 项 P1 与 1 项 P2——① 签发、消费及独立写入审计统一禁止在活跃手势期间穿插复合触控 `.tap`/`.hold`（`.tap` 在 `ScrcpyProtocol` 中共享 `pointerIDGenericFinger` 编码为 `DOWN+UP`，`.hold` 当前返回空数组亦作防御性安全约束禁止穿插，覆盖预签发与三种写入结果）；② 即使 `requiresPresentationEvidence == false`，只要意图显式携带画布绑定也必须存在有效且匹配的呈现凭据（不弱于现行 `InputCriticalSection`），同步收紧审计快照与 `currentInputContext()` 默认绑定口径；③ `SymbolicTraceRunner.resolveStep` 保证全部错误/过期标志（`staleSession`/`staleConn`/`staleAuth`/`staleGeo`/`useOtherOwner`）在初始代次与任意当前操作者下均严格解析为失配值。
- `2026-12-30`（PR #32 第六轮复审修复）：闭环 Codex 第六轮发现的 2 项 P2 与手势 ID 唯一性边界，并解决低核 CI 协作线程池饥饿——① `StandaloneInvariantTracker` 排除外设备令牌（`.deviceMismatch`）的拒绝登记，杜绝跨设备同编号令牌误报 `INV-1-TokenResurrection`；② 拆分 `ExtraGestureOverlapMode.allowCompositePointerDuringActiveGesture` 使第 7 项强制变异 `allowSecondTouchDownOverwrite` 严格仅放行二次 `touchDown` 且强断言最小缩减见证含 ≥2 次 `touchDown`；③ 参考模型与追踪器新增同纪元 `gestureID` 唯一性契约（`INV-5-UniqueGestureID`），杜绝旧手势遗留 `touchUp` 借复用 ID 结束新手势；④ `ReferencePermitModelTests` 标记 `.serialized` 并在压测/变异/并发用例中改为 `async` + `Task.yield()` + 非阻塞 `withCheckedContinuation`，消除 3 vCPU GitHub `macos-15` runner 上并发抢占 Swift Concurrency 协作线程池导致的兄弟套件调度超时。
- `2026-12-30`（PR #32 合并与 PR 2 落地）：PR #32 经 Codex 第七轮独立复核 `APPROVE` 及 GitHub Actions `verify` + `build-and-test` 双绿后 squash 合并至 `main`（`47247b9`），顺带收口第 7 项变异的 1 项非阻塞 P2（`committedTouchDownGestureIDsInEpoch` 独立判定），并在新分支 `t3/devicecore-permit-kernel` 落地 PR 2 单一权威许可内核（`AndroidBridge`、`AppleBridge`、`Media`、`App/Flyn` 全程 0 行改动）：
  - 新增 [DevicePermitStateMachine.swift](../../../Packages/FlynKit/Sources/DeviceCore/DevicePermitStateMachine.swift)（纳入 `hotPathFilesContainZeroAwaitSuspension` 零 `await`/零 `Task` 守卫），落地 `DevicePermitStateMachine`、`ScreenLockState`（默认 `.unknown` fail-closed）、`InputAuthorizationPolicy`/`InputAuthorizationState`、`InputContext`、`InputCommandPayload`、`InputDispatchRecord`、`ControlWriteOutcome`、`CommitWriteCapability`（`internal init` 防外部伪造）、`ControlConnection`、`InputPermitToken`（Burn-Before-Verify）、`SessionOrchestrationStore`（与许可态零字段重叠）与 `SnapshotBroadcaster`（锁外按每订阅方高水位单调推送）；
  - 重构 `DeviceSession`、`DeviceInputExecutor`（真实执行 Phase 1 签发令牌 → 锁外测试屏障 → Phase 2 Burn-Before-Verify 提交）、`InputRouter`（固定 `InputContext` 含 `connectionEpoch`）、`ReplayControlConnection` 与 `OfflineWorkspaceController`（切至规范构造器、显式 `.unlocked`、`ReplayControlConnection` 与受护栏 API），彻底删除 `DeviceSession` 多副本许可字段、`snapshotLock`、`reconcile` 与 `DeviceInputExecutor` 重复手势/传输状态；
  - 新增 [DevicePermitStateMachineVerificationTests.swift](../../../Packages/FlynKit/Tests/DeviceCoreTests/DevicePermitStateMachineVerificationTests.swift)，将 PR 1 的 64 默认种子 + `seed=1310` + `FLYN_FUZZ_ROUNDS=2000`（6,003 条随机轨迹 / 360,000+ 步，0 违规）随机交错差分预言机、独立不变量（INV-1~INV-7）、定向安全反例、端到端集成与 8 线程并发 Wing-Gong 短历史线性化校验接入真实 `DevicePermitStateMachine`（TSan 94 项 / 15 套件全部通过，0 条 TSan 警告）；
  - **PR 2 临时兼容垫片清单（记入 PR 3b 必删清债，仅承接 PR 3a 前零改动的双桥接、`App/Flyn` 与旧测试）**：
    1. `DeviceContracts.swift`：`InputPermit`、`InputIntent` 旧无 `InputContext` 构造器与 `withResolvedLegacyContext`；
    2. `InputCriticalSection.swift`：`VerifiedInputCommand`、`SynchronousInputTransport`、`LegacyTransportControlConnectionAdapter`、`LegacyNoTransportPlaceholderConnection`、`AtomicInputPermitBox`、`DeviceInputExecutor.init(permitBox:transport:)`、`setTransport`、`revokePermitAndDrain`；
    3. `ReplaySessionDriver.swift`：`ReplayInputTransport`（及供 `OfflineDemoDevice.transport` 只读观察镜像使用的 `mirrorCommittedRecord`）；
    4. `DevicePermitStateMachine.swift`：`acceptLegacyZeroHeaderFrameMetadataIfEmpty`、`attachLegacyCompatibilityConnection`、`applyLegacyViewOnlyRestoreIfNeeded`、`restoreLegacyAuthorizedUntilRevokedIfEligible`、`bumpGenerationForLegacyPermitBoxShim`；
    5. `DeviceSession.swift`：旧 `init(..., requiresExplicitAuthorization:, transport:)`、`LegacyCompatShimState`、`permitBox`、`setTransport`、`grantInputAuthorization(owner:expectedPermitSequence:)`、`updateControl(state:capabilities:)`、`setBindingProof(_:)`、`markRecovered(verifiedIdentity:bindingProof:controlReady:capabilities:)`；
    6. `OfflineWorkspaceController.swift`：`OfflineDemoDevice.transport` 只读镜像属性（待 PR 3a/3b 迁移 `App/Flyn/WorkspaceViewModel.swift` 至 `controlConnection` 后删除）。
- `2026-12-30`（PR #33 第一轮独立对抗性复核修复）：全量闭环 Codex 发现的 **2 项 P0、7 项 P1、3 项 P2**（同时保持 `AndroidBridge`/`AppleBridge`/`Media`/`App/Flyn` 及对应测试 0 行改动）：
  - **P0-1（规范/兼容模式不可变隔离）**：`DeviceSession` 新增构造期不可变 `isCanonicalSession`，规范会话彻底拒绝 `setTransport`（含 `DeviceInputExecutor.setTransport`）、无护栏 `grantInputAuthorization` / `updateControl` / `setBindingProof` / `markRecovered` 以及旧 `InputIntent` 上下文自动补齐；旧兼容会话替换传输强制清空证明、控制态、要求新帧并撤权，且记录 `wasExplicitlyRevoked` 禁止普通 `updateControl(.ready)` 复活显式撤权；
  - **P0-2（写入凭据防重放与连接进程级独占）**：新增进程级弱引用注册表 `ControlConnectionOwnershipRegistry` 禁止同连接实例跨状态机挂载；`CommitWriteCapability` 升级为引用语义一次性作用域凭据，绑定精确 `ControlConnection` 实例身份（`===`）与精确 `InputCommandPayload`，经 `authorizeSingleWrite(on:payload:)` 原子消费并在权威锁释放前 `defer` 立即失效，杜绝外部伪造同 UUID 连接截获重放；
  - **P1-1（锁内时间采样）**：所有 `clock.nowNanoseconds()` 统一移入 `DevicePermitStateMachine.stateLock` 内部，根除等锁期间同机证明过期的窗口；
  - **P1-2（移除规范 API 提权旁路）**：删除 `setViewOnly` 的 `newCapabilities:` 与 `beginRecoveredSessionAwaitingFirstFrame` 的 `bindingProof:`/`controlReady:` 参数，统一收口权限提升至受非可选护栏保护的 `enableControl`/`setBindingProof`/`grantAuthorization`/`markRecovered`；
  - **P1-3（手势生命周期无悬空按下）**：`InputRouter.beginGesture` 在 Phase 1 前先登记可撤销在途手势并在 Phase 2 返回后对被抢占/切换目标的按下按 `gestureID` 精确回滚；`endGesture` 任意失败自动经 `cancelActiveGestureIfMatches` 清理；`markRecovered` 移除 `.drag` 能力时先执行清理取消；
  - **P1-4（重建状态机令牌隔离）**：新增 `DevicePermitStateMachine.instanceID` 与 `InputPermitToken.stateMachineInstanceID`，Burn-Before-Verify 前先核对实例归属，杜绝同 `deviceID` 旧机令牌销毁新机同号令牌；
  - **P1-5（旋转冻结与呈现清理边界）**：新增 `geometryFreezeEpoch` / `frozenAtGeometryID` / `frozenAtNanoseconds` 与 `presentationClearEpoch` / `lastPresentationClearedAtNanoseconds` / `PresentedFrameWaterMark.isClearedFloor`，阻断冻结期携带旧几何/旧时间戳/旧冻结代次的在途同方向旧帧，以及 `clearPresentation` 前已生成但迟到的同画布未呈现帧回执（并同步至 PR 1 参考模型与独立追踪器）；
  - **P1-6（权威锁外执行观察者回调）**：`ReplayControlConnection` 公开 `onCommittedRecord` 改为经专用串行 `observerQueue` 锁外异步派发，内部只读镜像改走无外部回调的 `mirrorTarget`；
  - **P1-7（拖动合并防跨 `touchUp` 重排与确定性屏障）**：`DeviceInputExecutor.enqueue` 仅合并紧邻队尾同上下文连续 `touchMove`；`coalescesIntermediateDragMovesPreservingStartAndEnd` 移除 30ms 睡眠改为确定性非阻塞双向屏障；
  - **P2-1 / P2-2 / P2-3**：`SnapshotBroadcaster` 改为锁内原子采样注册 + 双版本 `(permitRevision, orchestrationRevision)` 单调过滤、`SessionSnapshot` 暴露 `orchestrationRevision`、过期 `markRecovered` 拒绝时禁止改写 `orchestrationStore`；补全全部 PR 2 兼容垫片 `@available(*, deprecated)` 标记并明确 `disconnect`/`keepVideoFrozen` 旧帧仅作冻结展示、输入资格随换代彻底吊销；`RealDevicePermitStateMachineSubject` 改读权威锁内瞬时 `capability.auditSnapshot`、连接自身开闭与绑定纪元、真实 `realToken` 字段，并新增覆盖全部 12 项发现的零参考模型回归测试。
- `2026-12-30`（PR #33 复审深度探针边角收口）：根据 Codex Round 2 离线脚本执行结果进一步收紧 5 处边界——① `disableControl` 严禁将原不可用控制能力反升为可用；② 将 `legacyAutoAuthorizeBlockedByRevocation` 下沉至 `DevicePermitStateMachine` 权威态（覆盖直接内核撤权、`inputExecutor.setTransport`、锁屏→解锁与切仅投屏组合），杜绝任何旧路径在撤权后借 `updateControl(.ready)` 自动复活授权；③ `DeviceSession.enableControl`/`markRecovered`/`grantInputAuthorization` 在清理手势故障推进 `stateRevision` 且返回失败时仍广播最新故障快照（同时不改动 `orchestrationStore`）；④ `InputRouter.register` 替换同 `deviceID` 会话时先清理旧实例活跃手势，`beginGesture` 在登记在途手势前原子核验会话实例与 `selectionRevision` 消除 `prePin` 竞态窗口；⑤ `acceptFrameMetadata` 拒绝未来 `expectedFreezeEpoch`、`bindSurface` 切离旧画布时记录旧画布呈现高水位阻断 ABA 重绑重放、`recordPresentation` 拒绝 `producedAtNanoseconds` 早于帧生产时间的回执。
- `2026-12-30`（PR #33 Round 2 独立复审 12 项全闭环修复）：逐项收口 Codex Round 2 复审指出的 **3 项 P0、6 项 P1、3 项 P2**——① **P0-1**：`attachControlConnection` 重连分支同步置 `legacyAutoAuthorizeBlockedByRevocation = true`，与 `attachLegacyCompatibilityConnection` 口径完全统一；② **P0-2**：`DeviceInputExecutor.setTransport` / `DeviceSession.attachControlConnection` / `detachControlConnection` 同步清空 `LegacyCompatShimState.transport` 与旧几何，`ensureLegacyTransportAttachedIfConnected` 严格限定仅首次 `connectionEpoch == 0` 延迟挂载，彻底杜绝重连写回旧传输 A；③ **P0-3**：`InputContext` 新增 `stateMachineInstanceID` 并在 `evaluateNormalInputEligibilityLocked` 前置校验，杜绝同 `deviceID` 重建状态机后重新签发或重放 `deliveryUnknown` 旧意图；④ **P1-1**：`LegacyCompatShimState` 记录 `lastKnownGeometryConnectionEpoch`，连接替换后禁止 `setViewOnly(true -> false)` 借旧来源几何合成新连接首帧；⑤ **P1-2**：`InputRouter` 引入单调 `gestureEpoch`（覆盖 `register`/`unregister`/`selectDevice`/`cancelActiveGesture`），消除 `beginGesture` 登记前 `A->nil->A`、取消及注销重注册竞态；⑥ **P1-3**：`InputRouter.endGesture`/`updateGesture` 在会话或几何失配时按 `gestureID` 精确调用 `cancelActiveGestureIfMatches`，不再误伤其他路由在同会话发起的新活跃手势；⑦ **P1-4**：`BoundedFrameIDWindow` 改为逐帧记录 `[frameID: producedAtNanoseconds]`、`PresentedFrameWaterMark` 记录 `clearedAtNanoseconds`，同时阻断非最新历史帧时间倒退与清空前生产但清空后到达的迟到帧；⑧ **P1-5**：旧 `ReplayInputTransport.onCommand` 迁至专用串行 `observerQueue` 异步派发，不再占用权威锁；⑨ **P1-6 / P2-2**：`OfflineWorkspaceController` 仅在初始化/恢复等待首帧标记为 `true` 时按 `capabilities: nil` 推进控制就绪，普通新帧不再覆盖显式 `disableControl` 或禁用的能力，且 `simulateRecover(produceMetadataFrame: false)` 在首帧呈现完成即进入可授权就绪态；⑩ **P2-1 / P2-3**：`DeviceInputExecutor` 在普通写入发生 `deliveryUnknown` 或断连故障时立即排空队列并触发快照广播；`RecordingControlConnection` 在关闭分支亦记录 `writeAttempts`，`PermitModelVerificationKit` 与适配器完整对齐 `geometryFreezeEpoch`、`presentationClearEpoch`、`acceptedFrameProducedAtByID`、`isClearedFloor` 与 `clearedAtNanoseconds`。
- `2026-12-30`（PR #33 Round 3 独立复审 12 项全闭环修复）：逐项收口 Codex Round 3 复审指出的 **4 项 P0、5 项 P1、2 项 P2 及 1 项锁观测**——① **P0-1**：`disconnect` / `stopMirroring` 置 `wasTransportReplacedOrDetached = true`、`legacyAutoAuthorizeBlockedByRevocation = true` 并清空旧传输与几何，`invalidateSessionAndBeginReconnect` / `handleVideoInterrupted` / `invalidateBinding` / `beginRecoveredSessionAwaitingFirstFrame` 同步清空旧几何并置 `legacyViewOnlyRestoreBlockedUntilFreshFrame = true`，彻底阻断 `setViewOnly(true/false) + updateControl(.ready)` 复活旧传输或合成伪帧；② **P0-2**：`ensureLegacyTransportAttachedIfConnected` 采样 `expectedConnectionEpoch` 并在 `attachLegacyCompatibilityConnection` 权威单锁内原子校验 `activeConnection == nil && connectionEpoch == expectedConnectionEpoch`，消除与并发 `attachControlConnection` 的 TOCTOU 覆盖窗口；③ **P0-3**：新增受控 `LegacyIntentEntryRegistry`，废弃 `InputIntent(session:...)` 首次进入旧执行器即永久钉死 `(stateMachineInstanceID, connectionEpoch, authorizationSequence)`，杜绝跨重建旧实例（含 `deliveryUnknown`）及撤权重授权后重放；④ **P0-4**：`LegacyTransportControlConnectionAdapter.isOpen` 观测到断连后永久锁闭，且 `issuePermitToken` / `consumeAndCommit` 观测到已挂载连接断开时在同一权威锁内立即执行完整断连故障收口（关闭、推进纪元、置故障、撤权、要求新帧、禁旧垫片复活授权）；⑤ **P1-1**：`InputRouter.beginGesture` 在锁外清理旧手势之前先原子弹出旧手势并锁定 `startGestureEpoch`，封死清理阻塞期间 `selectDevice(nil)` 漏检；⑥ **P1-2 & P2-1**：`DeviceInputExecutor` 新增 `cancelGestureIfMatchesAndDrain(gestureID:...)` 并在状态版本变化时排空并广播快照，`InputRouter` 全部清理路径统一经此入口按精确 `gestureID` 执行，既不误伤其他路由器的新活跃手势，又确保清理故障立即推送至 `SnapshotBroadcaster`；⑦ **P1-3 & P1-4**：`bindSurface` 离开空画布亦无条件写入 `clearedAtNanoseconds` 高水位阻断空画布 ABA 迟到旧帧，全状态机引入 `freshFrameRequiredSinceNanoseconds` 阻断重连/断流/换代前生产的在途旧帧；⑧ **P1-5**：`OfflineWorkspaceController.ingestGeneratedFrame` 仅在 `controlState` 仍为 `.awaitingBinding` 时自动首帧启控，绝不覆盖等待期间的显式 `disableControl`；⑨ **P2-2**：`ReferencePermitModel` / `MutantPermitModel` / `StandaloneInvariantTracker` 统一使用 4096 固定容量 `RefBoundedFrameIDWindow`、同步空画布 ABA 与 `freshFrameRequiredSinceNanoseconds`，并在 `SymbolicTraceRunner` 随机压测中直接覆盖 `acceptFrameWithGuards`；⑩ **锁观测**：`SessionOrchestrationStore.updateRecord` 改为 `recordUpdateLock` 串行读写拷贝并在 `lock` 外执行外部 `transform` 闭包，并发读取 `currentSnapshot` 永不阻塞。
- `2026-12-30`（PR #33 Round 4 独立复审 11 项全闭环修复）：逐项收口 Codex Round 4 复审指出的 **4 项 P0、5 项 P1、2 项 P2**——① **P0-1**：彻底移除有界全局 `LegacyIntentEntryRegistry`，将废弃 `InputIntent(session:...)` 首次归属绑定到原始意图共享的不可重置 `LegacyIntentOwnershipPin` 引用盒上，即使插入 66,000+ 条其他旧意图永不淘汰，彻底封死 `deliveryUnknown` 跨重建旧实例重放；② **P0-2**：`DeviceSession` 新增 `resolveLegacyElevationGuard`，旧版 `setBindingProof` / `updateControl(.ready)` / `markRecovered` 与 `setTransport` 全程沿用探测前采样的 `(session, connectionEpoch)`，探测期间并发换连接立即中止，绝不把旧证明或控制权安装到新规范连接 B；③ **P0-3**：`DevicePermitStateMachine`（及参考模型/独立追踪器 `INV-6-FaultRevokesAuth`）抽出统一 `faultCloseActiveConnectionLocked`，将写入 `.notSent`/`.deliveryUnknown`、清理失败、未可信放弃活跃手势与提交前断连全部汇入同一故障收口（关连接、递增纪元、置故障、撤权、要求新帧、推进生产时间下界并封堵旧垫片复活）；④ **P0-4**：`InputRouter.beginGesture` 在清理前序手势前即固定目标会话与不可变 `InputContext` 及坐标映射，清理完成后严格复检 `(instanceID, session, connectionEpoch, authorizationSequence, geometryID)`，绝不迁移至新连接、新授权或新几何；⑤ **P1-1 & P2-1**：`DevicePermitStateMachine.cancelActiveGestureIfMatches` 登记同纪元手势墓碑 `cancelledGestureIDsInEpoch` 并覆盖尚未提交的在途手势令牌，同时在健康连接上仅淘汰归属该 `gestureID` 的待消费令牌（绝不误杀无关独立 Home 令牌）；`InputRouter` 移除 `selectDevice` 的 `oldSelected != deviceID` 漏判并将 `endGesture` 置为 `.endingInFlight` 覆盖在途 `touchUp` 取消；⑥ **P1-2**：`DevicePermitStateMachine` 与 `DeviceSession` 的 `enableControl`/`markRecovered` 新增锁内原子核对参数 `expectedStateRevision` 与 `requireAwaitingBinding`，`OfflineWorkspaceController.ingestGeneratedFrame` 借此彻底消除首帧自动启控覆盖并发 `disableControl` 的窗口；⑦ **P1-3**：全状态机与参考模型/独立追踪器将 `freshFrameRequiredSinceNanoseconds` 升级为持久保留的单调下界 `minimumAcceptedFrameProducedAtNanoseconds`，首个新帧到达后仍持续拒绝早于重连/冻结下界的迟到旧帧；⑧ **P1-4**：`DeviceSession.acceptFrameMetadata` 在仅投屏态下不清除 `didToggleViewOnly`，且 `applyLegacyViewOnlyRestoreIfNeeded` 在已收到仅投屏旋转新帧时原样保留真实帧几何并恢复同源控制；⑨ **P1-5**：收紧 `acceptLegacyZeroHeaderFrameMetadataIfEmpty`（仅允许初始空会话首帧前使用，重连/冻结/收帧后一律拒收）、`freezeVideoInputForGeometryTransition` 同步清旧几何并置 `legacyViewOnlyRestoreBlockedUntilFreshFrame = true`、`bumpGenerationForLegacyPermitBoxShim` 执行完整换代撤权与新帧重置；⑩ **P2-2**：在 `DevicePermitStateMachineVerificationTests` 4097 帧专项回归中逐帧喂入 `StandaloneInvariantTracker.observeStep`，补齐被淘汰帧 1 拒绝与窗口内帧 2/4097 接受的三方同构断言。
