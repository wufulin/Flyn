import Foundation
import os

/// 指数退避策略：临时传输故障按 1、2、4 秒尝试重连，3 次失败转为手动恢复。
public struct ReconnectPolicy: Sendable, Equatable {
    public let retryDelaysSeconds: [Double]

    public static let `default` = ReconnectPolicy(retryDelaysSeconds: [1.0, 2.0, 4.0])

    public init(retryDelaysSeconds: [Double]) {
        self.retryDelaysSeconds = retryDelaysSeconds
    }

    public func nextStatus(afterFailureCount failureCount: Int, recoverable: Bool, reason: String) -> ReconnectStatus {
        guard recoverable else {
            return .manualRecoveryRequired(reason: reason)
        }
        guard failureCount >= 1, failureCount <= retryDelaysSeconds.count else {
            return .manualRecoveryRequired(reason: "\(reason)（已重试 \(retryDelaysSeconds.count) 次，请手动恢复）")
        }
        return .scheduled(
            attempt: failureCount,
            delaySeconds: retryDelaysSeconds[failureCount - 1],
            reason: reason
        )
    }
}

/// 单台设备的独立会话协调器（ADR 0006 / 单一权威许可内核）。
///
/// 职责边界：
/// - 全部输入许可、会话代次、连接纪元、锁屏态、授权态、真实呈现凭据与活跃手势由 `permitStateMachine` 单锁独占托管，零副本、零 reconcile；
/// - 非安全会话编排态（设备元数据、画质档位、重连退避、帧延迟指标）由 `orchestrationStore` 独立托管，与许可态零字段重叠；
/// - `currentSnapshot` 实时组合两处唯一真相源，`snapshotBroadcaster` 负责锁外单调推送不可变快照。
public actor DeviceSession {
    /// PR 2 过渡期兼容垫片态：仅当经旧 `@available(*, deprecated)` 构造器传入 `SynchronousInputTransport` 时启用；
    /// 规范构造器下恒为 `nil` 且 `isCanonicalSession == true` 不可变隔离，PR 3b 随全部旧垫片一并彻底删除。
    @available(*, deprecated, message: "PR 3b 随旧构造器与旧兼容垫片一并移除")
    private struct LegacyCompatShimState {
        var transport: (any SynchronousInputTransport)?
        let initialOwner: InputOwner
        var pendingControlReadySession: SessionKey?
        var pendingControlReadyCapabilities: Capabilities?
        var didToggleViewOnly: Bool = false
        var wasTransportReplacedOrDetached: Bool = false
        var lastKnownGeometry: (size: PixelSize, orientation: VideoOrientation, crop: NormalizedRect)?
        var lastKnownGeometryConnectionEpoch: UInt64?
    }

    public nonisolated let deviceID: UUID
    public nonisolated let permitStateMachine: DevicePermitStateMachine
    public nonisolated let orchestrationStore: SessionOrchestrationStore
    public nonisolated let snapshotBroadcaster: SnapshotBroadcaster
    public nonisolated let inputExecutor: DeviceInputExecutor

    @available(*, deprecated, message: "PR 3b 将移除；请改用 permitStateMachine")
    public nonisolated var permitBox: AtomicInputPermitBox { inputExecutor.permitBox }

    private let clock: any MonotonicClock
    private let reconnectPolicy: ReconnectPolicy
    /// 构造时确定且不可变的模式隔离标识：`true` 表示规范构造器创建的会话，彻底拒绝一切废弃旧提权/换传输/补齐上下文入口。
    private nonisolated let isCanonicalSession: Bool
    private nonisolated let legacyShimLock: OSAllocatedUnfairLock<LegacyCompatShimState?>

    /// 仅供 P2-R2-4 确定性单调性回归在广播快照前注入并发同步撤权；生产环境保持 nil。
    private let beforePublishSnapshotHookLock: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    public nonisolated func setBeforePublishSnapshotHook(_ hook: (@Sendable () -> Void)?) {
        beforePublishSnapshotHookLock.withLock { $0 = hook }
    }

    // MARK: - 规范构造器（唯一权威内核，默认锁屏态 `.unknown` fail-closed）

    public init(
        record: DeviceRecord,
        isViewOnly: Bool = true,
        isPermanentlyViewOnly: Bool = false,
        bindingRequired: Bool = false,
        authorizationPolicy: InputAuthorizationPolicy,
        requiresPresentationEvidence: Bool = false,
        initialCapabilities: Capabilities = Capabilities(),
        initialTier: QualityTier = .preview,
        activeOwner: InputOwner? = .localUser,
        initialScreenLockState: ScreenLockState = .defaultUnknown,
        clock: any MonotonicClock = SystemMonotonicClock(),
        reconnectPolicy: ReconnectPolicy = .default,
        initialConnection: (any ControlConnection)? = nil,
        maxOutstandingTokens: Int = 64,
        maxTrackedIntentsPerEpoch: Int = 65_536
    ) {
        let config = DevicePermitStateMachine.Configuration(
            deviceID: record.id,
            platform: record.platform,
            initialOwner: activeOwner,
            isViewOnly: isViewOnly,
            isPermanentlyViewOnly: isPermanentlyViewOnly,
            authorizationPolicy: authorizationPolicy,
            bindingRequired: bindingRequired,
            requiresPresentationEvidence: requiresPresentationEvidence,
            initialCapabilities: initialCapabilities,
            initialScreenLockState: initialScreenLockState,
            maxOutstandingTokens: maxOutstandingTokens,
            maxTrackedIntentsPerEpoch: maxTrackedIntentsPerEpoch
        )
        let machine = DevicePermitStateMachine(
            configuration: config,
            clock: clock,
            initialConnection: initialConnection
        )
        let store = SessionOrchestrationStore(record: record, initialTier: initialTier)
        let broadcaster = SnapshotBroadcaster(deviceID: record.id)
        let hookLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let executor = DeviceInputExecutor(
            deviceID: record.id,
            permitStateMachine: machine,
            clock: clock,
            allowsLegacyIntentResolution: false,
            onLegacyTransportReplaced: nil,
            onPermitStateFaultOrTransition: Self.makeSnapshotPublisher(
                machine: machine,
                store: store,
                broadcaster: broadcaster,
                beforePublishHookLock: hookLock
            )
        )

        self.deviceID = record.id
        self.permitStateMachine = machine
        self.orchestrationStore = store
        self.snapshotBroadcaster = broadcaster
        self.inputExecutor = executor
        self.clock = clock
        self.reconnectPolicy = reconnectPolicy
        self.isCanonicalSession = true
        self.legacyShimLock = OSAllocatedUnfairLock(initialState: nil)
        self.beforePublishSnapshotHookLock = hookLock
    }

    // MARK: - PR 2 临时兼容构造器（供未迁移的 AndroidBridge / AppleBridge / 旧测试 0 改动编译，PR 3b 必删）

    @available(*, deprecated, message: "PR 3b 将移除；请迁移至携带 ControlConnection、InputAuthorizationPolicy 与显式 ScreenLockState 的规范构造器")
    public init(
        record: DeviceRecord,
        isViewOnly: Bool = true,
        isPermanentlyViewOnly: Bool = false,
        bindingRequired: Bool = false,
        initialCapabilities: Capabilities = Capabilities(),
        initialTier: QualityTier = .preview,
        activeOwner: InputOwner? = .localUser,
        requiresExplicitAuthorization: Bool = false,
        requiresPresentationEvidence: Bool = false,
        clock: any MonotonicClock = SystemMonotonicClock(),
        reconnectPolicy: ReconnectPolicy = .default,
        transport: (any SynchronousInputTransport)? = nil
    ) {
        let policy: InputAuthorizationPolicy = requiresExplicitAuthorization
            ? .explicitGrantRequired
            : .authorizedUntilRevoked
        let config = DevicePermitStateMachine.Configuration(
            deviceID: record.id,
            platform: record.platform,
            initialOwner: activeOwner,
            isViewOnly: isViewOnly,
            isPermanentlyViewOnly: isPermanentlyViewOnly,
            authorizationPolicy: policy,
            bindingRequired: bindingRequired,
            requiresPresentationEvidence: requiresPresentationEvidence,
            initialCapabilities: initialCapabilities,
            // 仅在此废弃过渡垫片内默认 `.unlocked` 以兼容 PR 2 零改动的双桥接离线测试；
            // PR 3a 桥接测试迁移为显式 `.unlocked` 后，PR 3b 彻底删除本构造器。
            initialScreenLockState: .unlocked
        )
        let initialConn: (any ControlConnection)?
        if let transport {
            initialConn = transport.isConnected ? LegacyTransportControlConnectionAdapter(transport: transport) : nil
        } else {
            initialConn = nil
        }
        let machine = DevicePermitStateMachine(
            configuration: config,
            clock: clock,
            initialConnection: initialConn
        )
        let store = SessionOrchestrationStore(record: record, initialTier: initialTier)
        let broadcaster = SnapshotBroadcaster(deviceID: record.id)
        let hookLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let shimLock = OSAllocatedUnfairLock<LegacyCompatShimState?>(
            initialState: LegacyCompatShimState(
                transport: transport,
                initialOwner: activeOwner ?? .localUser
            )
        )
        let executor = DeviceInputExecutor(
            deviceID: record.id,
            permitStateMachine: machine,
            clock: clock,
            allowsLegacyIntentResolution: true,
            onLegacyTransportReplaced: {
                shimLock.withLock { shim in
                    shim?.transport = nil
                    shim?.wasTransportReplacedOrDetached = true
                    shim?.pendingControlReadySession = nil
                    shim?.pendingControlReadyCapabilities = nil
                    shim?.lastKnownGeometry = nil
                    shim?.lastKnownGeometryConnectionEpoch = nil
                }
            },
            onPermitStateFaultOrTransition: Self.makeSnapshotPublisher(
                machine: machine,
                store: store,
                broadcaster: broadcaster,
                beforePublishHookLock: hookLock
            )
        )

        self.deviceID = record.id
        self.permitStateMachine = machine
        self.orchestrationStore = store
        self.snapshotBroadcaster = broadcaster
        self.inputExecutor = executor
        self.clock = clock
        self.reconnectPolicy = reconnectPolicy
        self.isCanonicalSession = false
        self.legacyShimLock = shimLock
        self.beforePublishSnapshotHookLock = hookLock
    }

    // MARK: - 实时快照与订阅（唯一真相源投影，零副本覆写风险）

    public nonisolated var currentPermitSnapshot: PermitStateSnapshot {
        permitStateMachine.snapshot()
    }

    /// 线程安全实时组合唯一权威许可快照与非安全编排快照。
    public nonisolated var currentSnapshot: SessionSnapshot {
        Self.composeSnapshot(
            permit: permitStateMachine.snapshot(),
            orchestration: orchestrationStore.snapshot()
        )
    }

    /// 订阅不可变状态快照流（原子注册 + 锁外双版本单调推送）。
    public func snapshots() -> AsyncStream<SessionSnapshot> {
        let machine = permitStateMachine
        let store = orchestrationStore
        return snapshotBroadcaster.subscribe {
            let permit = machine.snapshot()
            let orch = store.snapshot()
            return (
                snapshot: Self.composeSnapshot(permit: permit, orchestration: orch),
                permitRevision: permit.stateRevision,
                orchestrationRevision: orch.revision
            )
        }
    }

    public func currentSessionKey() -> SessionKey {
        permitStateMachine.currentSession
    }

    public func currentConnectionEpoch() -> UInt64 {
        permitStateMachine.currentConnectionEpoch
    }

    public func currentGeometryID() -> UInt64 {
        permitStateMachine.currentGeometryID
    }

    public func currentAuthorizationSequence() -> UInt64 {
        permitStateMachine.currentAuthorizationSequence
    }

    public func updateRecord(_ transform: @Sendable (inout DeviceRecord) -> Void) {
        orchestrationStore.updateRecord(transform)
        publishSnapshot()
    }

    public func setDisplayGroup(_ displayGroupID: String) {
        orchestrationStore.updateRecord { $0.displayGroupID = displayGroupID }
        publishSnapshot()
    }

    // MARK: - 不可重绑定控制连接、锁屏状态与旋转冻结（权威内核规范入口）

    @discardableResult
    public nonisolated func attachControlConnection(_ connection: any ControlConnection) -> UInt64? {
        let epoch = permitStateMachine.attachControlConnection(connection)
        if epoch != nil {
            if !isCanonicalSession {
                legacyShimLock.withLock { shim in
                    shim?.transport = nil
                    shim?.wasTransportReplacedOrDetached = true
                    shim?.pendingControlReadySession = nil
                    shim?.pendingControlReadyCapabilities = nil
                    shim?.lastKnownGeometry = nil
                    shim?.lastKnownGeometryConnectionEpoch = nil
                }
            }
            inputExecutor.drainPendingQueue()
            publishSnapshotNonisolated()
        }
        return epoch
    }

    @discardableResult
    public nonisolated func detachControlConnection(
        allowTrustedCancel: Bool,
        reason: String = "控制连接已断开"
    ) -> UInt64 {
        if !isCanonicalSession {
            legacyShimLock.withLock { shim in
                shim?.transport = nil
                shim?.wasTransportReplacedOrDetached = true
                shim?.pendingControlReadySession = nil
                shim?.pendingControlReadyCapabilities = nil
                shim?.lastKnownGeometry = nil
                shim?.lastKnownGeometryConnectionEpoch = nil
            }
        }
        let epoch = permitStateMachine.detachControlConnection(allowTrustedCancel: allowTrustedCancel, reason: reason)
        inputExecutor.drainPendingQueue()
        publishSnapshotNonisolated()
        return epoch
    }

    public nonisolated func setScreenLockState(_ lockState: ScreenLockState) {
        permitStateMachine.setScreenLockState(lockState)
        if !lockState.allowsRegularInput {
            inputExecutor.drainPendingQueue()
        }
        publishSnapshotNonisolated()
    }

    public nonisolated func freezeVideoInputForGeometryTransition(allowTrustedCancel: Bool = true) {
        if !isCanonicalSession {
            legacyShimLock.withLock { shim in
                shim?.didToggleViewOnly = false
                shim?.lastKnownGeometry = nil
                shim?.lastKnownGeometryConnectionEpoch = nil
            }
        }
        permitStateMachine.freezeVideoInputForGeometryTransition(allowTrustedCancel: allowTrustedCancel)
        inputExecutor.drainPendingQueue()
        publishSnapshotNonisolated()
    }

    @available(*, deprecated, message: "PR 3b 将移除；请改用 attachControlConnection / detachControlConnection")
    public func setTransport(_ transport: (any SynchronousInputTransport)?) {
        // 规范模式严格拒绝废弃旧传输替换入口，绝不创建兼容垫片或迁移旧证明/授权（P0-1）。
        guard !isCanonicalSession else { return }
        let entrySnap = permitStateMachine.snapshot()
        legacyShimLock.withLock { shim in
            shim?.transport = nil
            shim?.wasTransportReplacedOrDetached = true
            shim?.pendingControlReadySession = nil
            shim?.pendingControlReadyCapabilities = nil
            shim?.lastKnownGeometry = nil
            shim?.lastKnownGeometryConnectionEpoch = nil
        }
        if let transport, transport.isConnected {
            _ = permitStateMachine.attachLegacyCompatibilityConnection(
                LegacyTransportControlConnectionAdapter(transport: transport),
                preserveFreshFrame: true,
                expectedSession: entrySnap.session,
                expectedConnectionEpoch: entrySnap.connectionEpoch
            )
        } else if permitStateMachine.currentConnectionEpoch == entrySnap.connectionEpoch {
            _ = permitStateMachine.detachControlConnection(allowTrustedCancel: false, reason: "旧控制传输已断开")
        }
        inputExecutor.drainPendingQueue()
        publishSnapshot()
    }

    // MARK: - 画布绑定、真实呈现回执与单调输入授权

    /// 同步原子绑定或重绑画布（在 `MetalVideoRenderer.rebind` 切换渲染器之前同步调用）。
    public nonisolated func bindSurfaceSynchronously(_ binding: SurfaceBindingKey) {
        guard permitStateMachine.bindSurface(binding, allowTrustedCancel: true) else { return }
        inputExecutor.drainPendingQueue()
        publishSnapshotNonisolated()
    }

    /// 同步原子清空呈现凭据并撤销授权。
    public nonisolated func clearPresentationCredentialSynchronously(
        clearExpectedBinding: Bool = false,
        cancelGesture: Bool = true
    ) {
        _ = permitStateMachine.clearPresentation(
            clearExpectedBinding: clearExpectedBinding,
            allowTrustedCancel: cancelGesture
        )
        inputExecutor.drainPendingQueue()
        publishSnapshotNonisolated()
    }

    public func bindSurface(_ binding: SurfaceBindingKey) {
        bindSurfaceSynchronously(binding)
    }

    public func clearPresentationCredential(clearExpectedBinding: Bool = false, cancelGesture: Bool = true) {
        clearPresentationCredentialSynchronously(
            clearExpectedBinding: clearExpectedBinding,
            cancelGesture: cancelGesture
        )
    }

    /// 记录真实上屏呈现回执并同步更新帧延迟统计。
    @discardableResult
    public func recordPresentation(_ receipt: PresentationReceipt) -> Bool {
        let outcome = permitStateMachine.recordPresentation(receipt)
        orchestrationStore.recordPresentationOutcome(outcome, receipt: receipt)
        if outcome != .duplicate {
            publishSnapshot()
        }
        return outcome.wasAccepted
    }

    /// 规范入口：受非可选预期护栏保护的原子授权授予；若清理手势期间触发故障状态变更，同样必须广播最新故障快照。
    @discardableResult
    public func grantInputAuthorization(
        owner: InputOwner = .localUser,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        expectedAuthorizationSequence: UInt64
    ) -> UInt64? {
        let revBefore = permitStateMachine.snapshot().stateRevision
        let granted = permitStateMachine.grantAuthorization(
            owner: owner,
            expectedSession: expectedSession,
            expectedConnectionEpoch: expectedConnectionEpoch,
            expectedAuthorizationSequence: expectedAuthorizationSequence
        )
        let mutated = permitStateMachine.snapshot().stateRevision != revBefore
        if granted == nil && mutated {
            inputExecutor.drainPendingQueue()
        }
        if granted != nil || mutated {
            publishSnapshot()
        }
        return granted
    }

    /// PR 2 过渡期兼容入口（仅限废弃旧兼容构造器会话使用，规范会话恒拒绝；PR 3b 移除）。
    @available(*, deprecated, message: "PR 3b 将移除；请使用携带非可选 expectedSession / expectedConnectionEpoch / expectedAuthorizationSequence 的规范入口")
    @discardableResult
    public func grantInputAuthorization(
        owner: InputOwner = .localUser,
        expectedPermitSequence: UInt64? = nil
    ) -> UInt64? {
        guard !isCanonicalSession else { return nil }
        let snap = permitStateMachine.snapshot()
        let expectedAuth = expectedPermitSequence ?? snap.authorizationSequence
        return grantInputAuthorization(
            owner: owner,
            expectedSession: snap.session,
            expectedConnectionEpoch: snap.connectionEpoch,
            expectedAuthorizationSequence: expectedAuth
        )
    }

    @discardableResult
    public func revokeInputAuthorization(endActiveGestureIfTrusted: Bool = true) -> UInt64 {
        revokeAuthorizationSynchronously(endActiveGestureIfTrusted: endActiveGestureIfTrusted)
    }

    /// 同步立即撤权（无 await，与一次性令牌提交同处权威锁全序串行）。
    @discardableResult
    public nonisolated func revokeAuthorizationSynchronously(
        endActiveGestureIfTrusted: Bool = true,
        reason: String = "同步撤权"
    ) -> UInt64 {
        let seq = permitStateMachine.revokeAuthorization(
            allowTrustedCancel: endActiveGestureIfTrusted,
            reason: reason
        )
        inputExecutor.drainPendingQueue()
        publishSnapshotNonisolated()
        return seq
    }

    // MARK: - 会话生命周期与受护栏控制状态切换

    public func setViewOnly(
        _ viewOnly: Bool,
        reason: String = "仅投屏模式已关闭控制"
    ) {
        if !isCanonicalSession {
            legacyShimLock.withLock { shim in
                if viewOnly {
                    shim?.didToggleViewOnly = true
                    shim?.pendingControlReadySession = nil
                    shim?.pendingControlReadyCapabilities = nil
                }
            }
        }
        let changed = permitStateMachine.setViewOnly(viewOnly, reason: reason)
        if changed && viewOnly {
            inputExecutor.drainPendingQueue()
        }
        if changed {
            publishSnapshot()
        }
    }

    @discardableResult
    public func acceptFrameMetadata(
        session frameSession: SessionKey,
        frameID: UInt64,
        sourceSize: PixelSize,
        orientation: VideoOrientation,
        activeCrop: NormalizedRect = .full,
        frameTag: String? = nil,
        expectedGeometryID: UInt64? = nil,
        expectedFreezeEpoch: UInt64? = nil,
        receivedAtNanoseconds: UInt64? = nil
    ) -> FrameSnapshot? {
        let isLegacy = !isCanonicalSession
        let accepted: FrameSnapshot?
        if frameID == 0 && isLegacy {
            accepted = permitStateMachine.acceptLegacyZeroHeaderFrameMetadataIfEmpty(
                session: frameSession,
                sourceSize: sourceSize,
                orientation: orientation,
                activeCrop: activeCrop,
                frameTag: frameTag,
                receivedAtNanoseconds: receivedAtNanoseconds
            )
        } else {
            accepted = permitStateMachine.acceptFrameMetadata(
                session: frameSession,
                frameID: frameID,
                sourceSize: sourceSize,
                orientation: orientation,
                activeCrop: activeCrop,
                frameTag: frameTag,
                expectedGeometryID: expectedGeometryID,
                expectedFreezeEpoch: expectedFreezeEpoch,
                receivedAtNanoseconds: receivedAtNanoseconds
            )
        }

        guard let accepted else { return nil }
        orchestrationStore.recordFrameGenerated(at: accepted.receivedAtNanoseconds)

        if isLegacy {
            let currentSnap = permitStateMachine.snapshot()
            let pendingCaps: Capabilities? = legacyShimLock.withLock { shim in
                shim?.lastKnownGeometry = (sourceSize, orientation, activeCrop)
                shim?.lastKnownGeometryConnectionEpoch = currentSnap.connectionEpoch
                // R4 P1-4：仅在非仅投屏态收到正常帧后才清除 didToggleViewOnly；
                // 仅投屏期间因旋转收到的元数据帧绝不能抹掉同源重连标记，否则退出仅投屏后无法恢复正常控制。
                if !currentSnap.isViewOnly {
                    shim?.didToggleViewOnly = false
                }
                if shim?.pendingControlReadySession == accepted.session {
                    let caps = shim?.pendingControlReadyCapabilities
                    shim?.pendingControlReadySession = nil
                    shim?.pendingControlReadyCapabilities = nil
                    return caps
                }
                return nil
            }
            if let pendingCaps {
                if let guardTarget = resolveLegacyElevationGuard(preserveFreshFrame: true),
                   guardTarget.session == accepted.session {
                    _ = permitStateMachine.enableControl(
                        capabilities: pendingCaps,
                        expectedSession: guardTarget.session,
                        expectedConnectionEpoch: guardTarget.connectionEpoch
                    )
                }
            }
        }

        publishSnapshot()
        return accepted
    }

    public func handleVideoInterrupted(reason: String) {
        legacyShimLock.withLock { shim in
            shim?.pendingControlReadySession = nil
            shim?.pendingControlReadyCapabilities = nil
            shim?.didToggleViewOnly = false
            shim?.lastKnownGeometry = nil
            shim?.lastKnownGeometryConnectionEpoch = nil
        }
        permitStateMachine.handleVideoInterrupted(reason: reason)
        if !isCanonicalSession && permitStateMachine.activeConnectionID == nil {
            legacyShimLock.withLock { shim in
                shim?.transport = nil
                shim?.wasTransportReplacedOrDetached = true
            }
        }
        inputExecutor.drainPendingQueue()
        publishSnapshot()
    }

    /// 规范入口：受非可选护栏保护的权限提升（启用控制或更新能力）；支持锁内原子核对预期状态版本与等待态（R4 P1-2）；若能力下调清理手势故障推进了状态版本，同样必须清空队列并广播最新故障快照。
    @discardableResult
    public func enableControl(
        capabilities updatedCapabilities: Capabilities? = nil,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        expectedStateRevision: UInt64? = nil,
        requireAwaitingBinding: Bool = false
    ) -> Bool {
        let revBefore = permitStateMachine.snapshot().stateRevision
        let applied = permitStateMachine.enableControl(
            capabilities: updatedCapabilities,
            expectedSession: expectedSession,
            expectedConnectionEpoch: expectedConnectionEpoch,
            expectedStateRevision: expectedStateRevision,
            requireAwaitingBinding: requireAwaitingBinding
        )
        let mutated = permitStateMachine.snapshot().stateRevision != revBefore
        if !applied && mutated {
            inputExecutor.drainPendingQueue()
        }
        if applied || mutated {
            publishSnapshot()
        }
        return applied
    }

    /// 规范入口：安全降级（关闭控制通道或下调能力，无需预期护栏）。
    @discardableResult
    public func disableControl(
        reason: String,
        capabilities updatedCapabilities: Capabilities? = nil,
        controlState overrideState: ControlState? = nil
    ) -> Bool {
        let applied = permitStateMachine.disableControl(
            reason: reason,
            capabilities: updatedCapabilities,
            controlState: overrideState
        )
        inputExecutor.drainPendingQueue()
        if applied {
            publishSnapshot()
        }
        return applied
    }

    /// PR 2 过渡期兼容入口（仅限废弃旧兼容构造器会话使用，规范会话恒拒绝；PR 3a 迁完后 PR 3b 移除）。
    @available(*, deprecated, message: "PR 3b 将移除；请改用受护栏保护的 enableControl(capabilities:expectedSession:expectedConnectionEpoch:) 或 disableControl")
    public func updateControl(
        state: ControlState,
        capabilities updatedCapabilities: Capabilities? = nil
    ) {
        guard !isCanonicalSession else { return }
        let snapBefore = permitStateMachine.snapshot()
        if snapBefore.isViewOnly {
            _ = permitStateMachine.disableControl(reason: "仅投屏模式已关闭控制", capabilities: nil)
            publishSnapshot()
            return
        }

        switch state {
        case .ready:
            // R4 P0-2：整个旧调用全程沿用首次采样的归属护栏；若探测期间并发切换/挂载了新规范连接则立即中止，绝不将旧证明/启控装到新连接！
            guard let guardTarget = resolveLegacyElevationGuard(preserveFreshFrame: true) else {
                return
            }
            let snap = permitStateMachine.snapshot()
            if let shim = legacyShimLock.withLock({ $0 }),
               shim.didToggleViewOnly,
               !shim.wasTransportReplacedOrDetached,
               let lastGeo = shim.lastKnownGeometry {
                // PR 2 过渡：仅在从未替换/断开/故障过传输的同一视频源（!wasTransportReplacedOrDetached）上兼容未迁移的
                // `ScrcpySessionDriver.setViewOnly(true) -> setViewOnly(false)` 快速恢复（含仅投屏期间收到真实旋转帧的场景，R4 P1-4）；
                // 更换连接/故障/冻结/换代后内核严禁复用旧来源几何（P1-1 / R3 P0-1 / R4 P0-3 / R4 P1-5）。
                permitStateMachine.applyLegacyViewOnlyRestoreIfNeeded(
                    expectedSession: guardTarget.session,
                    expectedConnectionEpoch: guardTarget.connectionEpoch,
                    fallbackSize: lastGeo.size,
                    fallbackOrientation: lastGeo.orientation,
                    fallbackCrop: lastGeo.crop,
                    capabilities: updatedCapabilities,
                    owner: shim.initialOwner
                )
                legacyShimLock.withLock { $0?.didToggleViewOnly = false }
                publishSnapshot()
                return
            }

            if snap.session == guardTarget.session,
               snap.connectionEpoch == guardTarget.connectionEpoch,
               snap.latestFrame == nil,
               !snap.requiresFreshFrameForControl {
                // PR 2 过渡：兼容 `CoreDeviceDriver.start()` 在首帧解码到达前先调用 `updateControl(.ready)`。
                legacyShimLock.withLock { shim in
                    shim?.pendingControlReadySession = guardTarget.session
                    shim?.pendingControlReadyCapabilities = updatedCapabilities ?? snap.capabilities
                }
            }

            let enabled = permitStateMachine.enableControl(
                capabilities: updatedCapabilities,
                expectedSession: guardTarget.session,
                expectedConnectionEpoch: guardTarget.connectionEpoch
            )
            // 严禁普通控制状态更新复活显式撤权/锁屏/换传输撤权（由内核 legacyAutoAuthorizeBlockedByRevocation 统一守卫）。
            if enabled, let shim = legacyShimLock.withLock({ $0 }) {
                permitStateMachine.restoreLegacyAuthorizedUntilRevokedIfEligible(
                    owner: shim.initialOwner,
                    expectedSession: guardTarget.session,
                    expectedConnectionEpoch: guardTarget.connectionEpoch
                )
            }
            publishSnapshot()

        case .disabled(let msg), .awaitingAuthorization(let msg), .awaitingBinding(let msg), .fault(let msg, _):
            legacyShimLock.withLock { shim in
                shim?.pendingControlReadySession = nil
                shim?.pendingControlReadyCapabilities = nil
            }
            _ = permitStateMachine.disableControl(
                reason: msg,
                capabilities: updatedCapabilities,
                controlState: state
            )
            inputExecutor.drainPendingQueue()
            publishSnapshot()
        }
    }

    /// 规范入口：受非可选护栏保护写入同机绑定证明。
    @discardableResult
    public func setBindingProof(
        _ proof: BindingProof,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64
    ) -> Bool {
        let applied = permitStateMachine.setBindingProof(
            proof,
            expectedSession: expectedSession,
            expectedConnectionEpoch: expectedConnectionEpoch
        )
        if applied {
            publishSnapshot()
        }
        return applied
    }

    @available(*, deprecated, message: "PR 3b 将移除；请改用受护栏保护的 setBindingProof(_:expectedSession:expectedConnectionEpoch:)")
    public func setBindingProof(_ proof: BindingProof) {
        guard !isCanonicalSession else { return }
        guard let guardTarget = resolveLegacyElevationGuard(preserveFreshFrame: true) else {
            return
        }
        let applied = permitStateMachine.setBindingProof(
            proof,
            expectedSession: guardTarget.session,
            expectedConnectionEpoch: guardTarget.connectionEpoch
        )
        if applied {
            publishSnapshot()
        }
    }

    public func invalidateBinding(reason: String) {
        legacyShimLock.withLock { shim in
            shim?.pendingControlReadySession = nil
            shim?.pendingControlReadyCapabilities = nil
            shim?.didToggleViewOnly = false
            shim?.lastKnownGeometry = nil
            shim?.lastKnownGeometryConnectionEpoch = nil
        }
        permitStateMachine.invalidateBinding(reason: reason)
        if !isCanonicalSession && permitStateMachine.activeConnectionID == nil {
            legacyShimLock.withLock { shim in
                shim?.transport = nil
                shim?.wasTransportReplacedOrDetached = true
            }
        }
        inputExecutor.drainPendingQueue()
        publishSnapshot()
    }

    public func claimOwnership(_ newOwner: InputOwner, humanTakeover: Bool = false) {
        _ = permitStateMachine.claimOwnership(newOwner, humanTakeover: humanTakeover)
        inputExecutor.drainPendingQueue()
        publishSnapshot()
    }

    @discardableResult
    public func invalidateSessionAndBeginReconnect(
        reason: String,
        recoverable: Bool,
        newTransport: TransportKind? = nil,
        keepVideoFrozen: Bool = true
    ) -> ReconnectStatus {
        legacyShimLock.withLock { shim in
            shim?.pendingControlReadySession = nil
            shim?.pendingControlReadyCapabilities = nil
            shim?.didToggleViewOnly = false
            shim?.lastKnownGeometry = nil
            shim?.lastKnownGeometryConnectionEpoch = nil
        }
        _ = permitStateMachine.invalidateSessionAndBeginReconnect(
            reason: reason,
            recoverable: recoverable,
            keepVideoFrozen: keepVideoFrozen
        )
        if !isCanonicalSession && permitStateMachine.activeConnectionID == nil {
            legacyShimLock.withLock { shim in
                shim?.transport = nil
                shim?.wasTransportReplacedOrDetached = true
            }
        }
        let status = orchestrationStore.recordReconnectFailure(
            reason: reason,
            recoverable: recoverable,
            newTransport: newTransport,
            policy: reconnectPolicy
        )
        inputExecutor.drainPendingQueue()
        publishSnapshot()
        return status
    }

    /// 规范入口：受非可选护栏保护的传输恢复；支持锁内原子核对预期状态版本与等待态（R4 P1-2）；当权威内核返回 `false` 时绝不修改编排态，但若清理手势故障推进了状态版本须广播故障快照。
    @discardableResult
    public func markRecovered(
        verifiedIdentity: DeviceIdentityToken? = nil,
        bindingProof: BindingProof? = nil,
        controlReady: Bool,
        capabilities updatedCapabilities: Capabilities? = nil,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        expectedStateRevision: UInt64? = nil,
        requireAwaitingBinding: Bool = false
    ) -> Bool {
        let revBefore = permitStateMachine.snapshot().stateRevision
        let applied = permitStateMachine.markRecovered(
            controlReady: controlReady,
            bindingProof: bindingProof,
            capabilities: updatedCapabilities,
            expectedSession: expectedSession,
            expectedConnectionEpoch: expectedConnectionEpoch,
            expectedStateRevision: expectedStateRevision,
            requireAwaitingBinding: requireAwaitingBinding
        )
        let mutated = permitStateMachine.snapshot().stateRevision != revBefore
        guard applied else {
            if mutated {
                inputExecutor.drainPendingQueue()
                publishSnapshot()
            }
            return false
        }
        orchestrationStore.markRecovered(verifiedIdentity: verifiedIdentity)
        if !controlReady || !permitStateMachine.snapshot().controlState.isReady {
            inputExecutor.drainPendingQueue()
        }
        publishSnapshot()
        return true
    }

    @available(*, deprecated, message: "PR 3b 将移除；请改用受护栏保护的 markRecovered(...expectedSession:expectedConnectionEpoch:)")
    public func markRecovered(
        verifiedIdentity: DeviceIdentityToken? = nil,
        bindingProof: BindingProof? = nil,
        controlReady: Bool,
        capabilities updatedCapabilities: Capabilities? = nil
    ) {
        guard !isCanonicalSession else { return }
        let guardTarget: (session: SessionKey, connectionEpoch: UInt64)
        if controlReady {
            guard let resolved = resolveLegacyElevationGuard(preserveFreshFrame: true) else {
                return
            }
            guardTarget = resolved
        } else {
            let entrySnap = permitStateMachine.snapshot()
            guardTarget = (entrySnap.session, entrySnap.connectionEpoch)
        }
        let applied = markRecovered(
            verifiedIdentity: verifiedIdentity,
            bindingProof: bindingProof,
            controlReady: controlReady,
            capabilities: updatedCapabilities,
            expectedSession: guardTarget.session,
            expectedConnectionEpoch: guardTarget.connectionEpoch
        )
        if applied && controlReady,
           let shim = legacyShimLock.withLock({ $0 }) {
            permitStateMachine.restoreLegacyAuthorizedUntilRevokedIfEligible(
                owner: shim.initialOwner,
                expectedSession: guardTarget.session,
                expectedConnectionEpoch: guardTarget.connectionEpoch
            )
            publishSnapshot()
        }
    }

    @discardableResult
    public func beginRecoveredSessionAwaitingFirstFrame(
        minimumGeneration: UInt64? = nil,
        verifiedIdentity: DeviceIdentityToken? = nil,
        capabilities updatedCapabilities: Capabilities? = nil
    ) -> SessionKey {
        legacyShimLock.withLock { shim in
            shim?.pendingControlReadySession = nil
            shim?.pendingControlReadyCapabilities = nil
            shim?.didToggleViewOnly = false
            shim?.lastKnownGeometry = nil
            shim?.lastKnownGeometryConnectionEpoch = nil
        }
        let newSession = permitStateMachine.beginRecoveredSessionAwaitingFirstFrame(
            minimumGeneration: minimumGeneration,
            capabilities: updatedCapabilities
        )
        if !isCanonicalSession && permitStateMachine.activeConnectionID == nil {
            legacyShimLock.withLock { shim in
                shim?.transport = nil
                shim?.wasTransportReplacedOrDetached = true
            }
        }
        orchestrationStore.markRecovered(verifiedIdentity: verifiedIdentity)
        inputExecutor.drainPendingQueue()
        publishSnapshot()
        return newSession
    }

    public func stopMirroring(reason: String = "已停止投屏") {
        legacyShimLock.withLock { shim in
            shim?.transport = nil
            shim?.wasTransportReplacedOrDetached = true
            shim?.pendingControlReadySession = nil
            shim?.pendingControlReadyCapabilities = nil
            shim?.didToggleViewOnly = false
            shim?.lastKnownGeometry = nil
            shim?.lastKnownGeometryConnectionEpoch = nil
        }
        permitStateMachine.stopMirroring(reason: reason)
        orchestrationStore.markOfflineAndIdle()
        inputExecutor.drainPendingQueue()
        publishSnapshot()
    }

    public func disconnect(reason: String = "已手动断开") {
        legacyShimLock.withLock { shim in
            shim?.transport = nil
            shim?.wasTransportReplacedOrDetached = true
            shim?.pendingControlReadySession = nil
            shim?.pendingControlReadyCapabilities = nil
            shim?.didToggleViewOnly = false
            shim?.lastKnownGeometry = nil
            shim?.lastKnownGeometryConnectionEpoch = nil
        }
        permitStateMachine.disconnect(reason: reason)
        orchestrationStore.markOfflineAndIdle()
        inputExecutor.drainPendingQueue()
        publishSnapshot()
    }

    /// ADR 0007：仅在设备空闲（无进行中手势且距上次输入超过阈值）时允许降档。
    public func canSwitchQualityTier(
        to targetTier: QualityTier,
        idleThresholdNanoseconds: UInt64 = 3_000_000_000
    ) -> Bool {
        let currentTier = orchestrationStore.snapshot().qualityTier
        if targetTier == currentTier { return true }
        let isDowngrade = tierPriority(targetTier) < tierPriority(currentTier)
        guard isDowngrade else { return true }

        if permitStateMachine.hasActiveGesture {
            return false
        }
        if let lastInput = permitStateMachine.lastDispatchedAtNanoseconds {
            let now = clock.nowNanoseconds()
            if now >= lastInput && (now - lastInput) < idleThresholdNanoseconds {
                return false
            }
        }
        return true
    }

    @discardableResult
    public func requestQualityTier(
        _ targetTier: QualityTier,
        requiresSessionRebuild: Bool = false,
        idleThresholdNanoseconds: UInt64 = 3_000_000_000
    ) -> Bool {
        guard canSwitchQualityTier(to: targetTier, idleThresholdNanoseconds: idleThresholdNanoseconds) else {
            return false
        }
        orchestrationStore.setQualityTier(targetTier)
        if requiresSessionRebuild {
            _ = permitStateMachine.invalidateSessionAndBeginReconnect(
                reason: "画质切档重建会话",
                recoverable: true,
                keepVideoFrozen: true
            )
            inputExecutor.drainPendingQueue()
        }
        publishSnapshot()
        return true
    }

    // MARK: - 内部组合与快照广播

    private func tierPriority(_ tier: QualityTier) -> Int {
        switch tier {
        case .overview: return 0
        case .preview: return 1
        case .control: return 2
        }
    }

    /// 为旧版提权入口在探测前一次性固定归属 `(session, connectionEpoch)`，绝不在阻塞探测后重新采样新连接的纪元（R4 P0-2）。
    /// 若探测期间发生并发换连接、显式替换/断开或会话换代，返回 `nil` 立即中止整个旧调用。
    private func resolveLegacyElevationGuard(
        preserveFreshFrame: Bool
    ) -> (session: SessionKey, connectionEpoch: UInt64)? {
        let entrySnap = permitStateMachine.snapshot()
        if entrySnap.activeConnectionID != nil {
            return (entrySnap.session, entrySnap.connectionEpoch)
        }
        let observedEpoch = entrySnap.connectionEpoch
        let observedSession = entrySnap.session
        let shim: LegacyCompatShimState? = legacyShimLock.withLock { $0 }
        guard let shim, !shim.wasTransportReplacedOrDetached else {
            return (observedSession, observedEpoch)
        }
        let isSameSourceViewOnlyRestore = shim.didToggleViewOnly && observedEpoch > 0
        guard observedEpoch == 0 || isSameSourceViewOnlyRestore else {
            return (observedSession, observedEpoch)
        }
        if let transport = shim.transport {
            guard transport.isConnected else {
                // 探测返回未连接，若探测阻塞期间已有新连接挂载则中止；否则仍固定原空槽纪元，绝不重采新纪元。
                let postSnap = permitStateMachine.snapshot()
                guard postSnap.activeConnectionID == nil,
                      postSnap.connectionEpoch == observedEpoch,
                      postSnap.session == observedSession,
                      legacyShimLock.withLock({ $0?.wasTransportReplacedOrDetached == false }) else {
                    return nil
                }
                return (observedSession, observedEpoch)
            }
            guard legacyShimLock.withLock({ $0?.wasTransportReplacedOrDetached == false }) else {
                return nil
            }
            if let attachedEpoch = permitStateMachine.attachLegacyCompatibilityConnection(
                LegacyTransportControlConnectionAdapter(transport: transport),
                preserveFreshFrame: preserveFreshFrame,
                markAsReplacedTransport: !isSameSourceViewOnlyRestore,
                expectedSession: observedSession,
                expectedConnectionEpoch: observedEpoch,
                requireEmptyActiveConnection: true
            ) {
                return (observedSession, attachedEpoch)
            }
            // 挂载失败（例如探测期间已有规范连接 B 抢先挂载或会话已换代/撤权）：立即中止旧调用！
            return nil
        } else {
            // 仅承接 PR 2 未迁移旧测试中 `DeviceSession(record:isViewOnly:false)`（未传 transport 且不发输入）的 `updateControl(.ready)`；
            // 若发生实际发送，该占位连接恒返回 `.notSent` 并立即关闭，PR 3b 彻底删除。
            if let attachedEpoch = permitStateMachine.attachLegacyCompatibilityConnection(
                LegacyNoTransportPlaceholderConnection(),
                preserveFreshFrame: preserveFreshFrame,
                markAsReplacedTransport: !isSameSourceViewOnlyRestore,
                expectedSession: observedSession,
                expectedConnectionEpoch: observedEpoch,
                requireEmptyActiveConnection: true
            ) {
                return (observedSession, attachedEpoch)
            }
            return nil
        }
    }

    private nonisolated static func makeSnapshotPublisher(
        machine: DevicePermitStateMachine,
        store: SessionOrchestrationStore,
        broadcaster: SnapshotBroadcaster,
        beforePublishHookLock: OSAllocatedUnfairLock<(@Sendable () -> Void)?>
    ) -> @Sendable () -> Void {
        {
            if let hook = beforePublishHookLock.withLock({ $0 }) {
                hook()
            }
            broadcaster.publish {
                let permit = machine.snapshot()
                let orch = store.snapshot()
                return (
                    snapshot: Self.composeSnapshot(permit: permit, orchestration: orch),
                    permitRevision: permit.stateRevision,
                    orchestrationRevision: orch.revision
                )
            }
        }
    }

    private func publishSnapshot() {
        publishSnapshotNonisolated()
    }

    private nonisolated func publishSnapshotNonisolated() {
        Self.makeSnapshotPublisher(
            machine: permitStateMachine,
            store: orchestrationStore,
            broadcaster: snapshotBroadcaster,
            beforePublishHookLock: beforePublishSnapshotHookLock
        )()
    }

    private nonisolated static func composeSnapshot(
        permit: PermitStateSnapshot,
        orchestration: SessionOrchestrationSnapshot
    ) -> SessionSnapshot {
        SessionSnapshot(
            record: orchestration.record,
            session: permit.session,
            connectionEpoch: permit.connectionEpoch,
            activeConnectionID: permit.activeConnectionID,
            isViewOnly: permit.isViewOnly,
            isPermanentlyViewOnly: permit.isPermanentlyViewOnly,
            screenLockState: permit.screenLockState,
            videoState: permit.videoState,
            videoInputFrozen: permit.videoInputFrozen,
            requiresFreshFrameForControl: permit.requiresFreshFrameForControl,
            controlState: permit.controlState,
            capabilities: permit.capabilities,
            latestFrame: permit.latestFrame,
            bindingProof: permit.bindingProof,
            bindingRequired: permit.bindingRequired,
            qualityTier: orchestration.qualityTier,
            activeOwner: permit.activeOwner,
            reconnectStatus: orchestration.reconnectStatus,
            isOnline: orchestration.isOnline,
            authorizationPolicy: permit.authorizationPolicy,
            authorizationState: permit.authorizationState,
            isInputAuthorized: permit.isInputAuthorized,
            authorizationSequence: permit.authorizationSequence,
            requiresPresentationEvidence: permit.requiresPresentationEvidence,
            expectedSurfaceBinding: permit.expectedSurfaceBinding,
            activePresentation: permit.activePresentation,
            timingMetrics: orchestration.timingMetrics,
            permitStateRevision: permit.stateRevision,
            orchestrationRevision: orchestration.revision
        )
    }
}
