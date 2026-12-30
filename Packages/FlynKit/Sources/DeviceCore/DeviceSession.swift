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
    public nonisolated let deviceID: UUID
    public nonisolated let permitStateMachine: DevicePermitStateMachine
    public nonisolated let orchestrationStore: SessionOrchestrationStore
    public nonisolated let snapshotBroadcaster: SnapshotBroadcaster
    public nonisolated let inputExecutor: DeviceInputExecutor

    private let clock: any MonotonicClock
    private let reconnectPolicy: ReconnectPolicy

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
            inputExecutor.drainPendingQueue()
            publishSnapshotNonisolated()
        }
        return epoch
    }

    @discardableResult
    public nonisolated func detachControlConnectionWithReceipt(
        allowTrustedCancel: Bool,
        reason: String = "控制连接已断开"
    ) -> ControlDetachReceipt {
        let receipt = permitStateMachine.detachControlConnectionWithReceipt(
            allowTrustedCancel: allowTrustedCancel,
            reason: reason
        )
        inputExecutor.drainPendingQueue()
        publishSnapshotNonisolated()
        return receipt
    }

    @discardableResult
    public nonisolated func detachControlConnection(
        allowTrustedCancel: Bool,
        reason: String = "控制连接已断开"
    ) -> UInt64 {
        detachControlConnectionWithReceipt(
            allowTrustedCancel: allowTrustedCancel,
            reason: reason
        ).newConnectionEpoch
    }

    public nonisolated func setScreenLockState(_ lockState: ScreenLockState) {
        permitStateMachine.setScreenLockState(lockState)
        if !lockState.allowsRegularInput {
            inputExecutor.drainPendingQueue()
        }
        publishSnapshotNonisolated()
    }

    public nonisolated func freezeVideoInputForGeometryTransition(allowTrustedCancel: Bool = true) {
        permitStateMachine.freezeVideoInputForGeometryTransition(allowTrustedCancel: allowTrustedCancel)
        inputExecutor.drainPendingQueue()
        publishSnapshotNonisolated()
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
        let hadConnectionBefore = permitStateMachine.activeConnectionID != nil
        let accepted = permitStateMachine.acceptFrameMetadata(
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

        guard let accepted else { return nil }
        orchestrationStore.recordFrameGenerated(at: accepted.receivedAtNanoseconds)

        let currentSnap = permitStateMachine.snapshot()
        if hadConnectionBefore && currentSnap.activeConnectionID == nil {
            inputExecutor.drainPendingQueue()
        }

        publishSnapshot()
        return accepted
    }

    public func handleVideoInterrupted(reason: String) {
        permitStateMachine.handleVideoInterrupted(reason: reason)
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

    /// 规范入口：受非可选护栏保护写入同机绑定证明；若观测到已挂载连接断开触发故障收口，同样清空队列并广播最新故障快照。
    @discardableResult
    public func setBindingProof(
        _ proof: BindingProof,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64
    ) -> Bool {
        let revBefore = permitStateMachine.snapshot().stateRevision
        let applied = permitStateMachine.setBindingProof(
            proof,
            expectedSession: expectedSession,
            expectedConnectionEpoch: expectedConnectionEpoch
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

    public func invalidateBinding(reason: String) {
        permitStateMachine.invalidateBinding(reason: reason)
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
        _ = permitStateMachine.invalidateSessionAndBeginReconnect(
            reason: reason,
            recoverable: recoverable,
            keepVideoFrozen: keepVideoFrozen
        )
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

    @discardableResult
    public func beginRecoveredSessionAwaitingFirstFrame(
        minimumGeneration: UInt64? = nil,
        verifiedIdentity: DeviceIdentityToken? = nil,
        capabilities updatedCapabilities: Capabilities? = nil
    ) -> SessionKey {
        let newSession = permitStateMachine.beginRecoveredSessionAwaitingFirstFrame(
            minimumGeneration: minimumGeneration,
            capabilities: updatedCapabilities
        )
        orchestrationStore.markRecovered(verifiedIdentity: verifiedIdentity)
        inputExecutor.drainPendingQueue()
        publishSnapshot()
        return newSession
    }

    public func stopMirroring(reason: String = "已停止投屏") {
        permitStateMachine.stopMirroring(reason: reason)
        orchestrationStore.markOfflineAndIdle()
        inputExecutor.drainPendingQueue()
        publishSnapshot()
    }

    public func disconnect(reason: String = "已手动断开") {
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
