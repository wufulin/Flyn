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

/// 单台设备的独立会话状态机（ADR 0006 / FLYN-005）。
///
/// 职责边界：
/// - 在独立的 Swift actor 中管理连接状态、能力位、代次、绑定状态、真实呈现凭据与操作者归属；
/// - 每次状态变化与撤权通过 `permitBox` 临界区锁原子同步，确保输入热路径的最终校验、写入与撤权严格串行；
/// - 向上层 MainActor 仅发布不可变的 `SessionSnapshot` 值类型。
public actor DeviceSession {
    public nonisolated let deviceID: UUID
    public nonisolated let inputExecutor: DeviceInputExecutor

    /// 仅供 P2-R2-4 确定性单调性回归在 `publishSnapshotOnly` 写 `snapshotLock` 前注入同步撤权；生产环境保持 nil。
    private let beforePublishSnapshotHookLock: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    public nonisolated func setBeforePublishSnapshotHook(_ hook: (@Sendable () -> Void)?) {
        beforePublishSnapshotHookLock.withLock { $0 = hook }
    }
    public nonisolated let permitBox: AtomicInputPermitBox

    private var record: DeviceRecord
    private var session: SessionKey
    private var isViewOnly: Bool
    private let isPermanentlyViewOnly: Bool
    private var videoState: VideoState
    private var controlState: ControlState
    private var capabilities: Capabilities
    private var latestFrame: FrameSnapshot?
    private var geometryID: UInt64
    private var bindingRequired: Bool
    private var bindingProof: BindingProof?
    private var qualityTier: QualityTier
    private var activeOwner: InputOwner?
    private var reconnectStatus: ReconnectStatus
    private var consecutiveFailureCount: Int
    private var isOnline: Bool
    private var requiresFreshFrameForControl: Bool

    // FLYN-005：显式授权序号与真实呈现凭据。
    private let requiresExplicitAuthorization: Bool
    private var isInputAuthorized: Bool
    private var authorizationSequence: UInt64
    private let requiresPresentationEvidence: Bool
    private var expectedSurfaceBinding: SurfaceBindingKey?
    private var activePresentation: PresentationReceipt?
    private var timingMetrics: FrameTimingMetrics

    private let clock: any MonotonicClock
    private let reconnectPolicy: ReconnectPolicy
    private let snapshotLock: OSAllocatedUnfairLock<SessionSnapshot>
    private var continuations: [UUID: AsyncStream<SessionSnapshot>.Continuation] = [:]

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
        let effectiveViewOnly = isViewOnly || isPermanentlyViewOnly
        let initialSession = SessionKey(deviceID: record.id, generation: 1)
        let initialControl: ControlState = effectiveViewOnly
            ? .disabled(reason: "仅投屏模式已关闭控制")
            : (bindingRequired ? .awaitingBinding(reason: "等待确认画面与控制来自同一台设备") : .disabled(reason: "控制通道尚未连接"))
        let effectiveCaps = effectiveViewOnly ? Capabilities.viewOnly() : initialCapabilities
        let initialAuthorized = !requiresExplicitAuthorization && !effectiveViewOnly
        let initialAuthSequence: UInt64 = initialAuthorized ? 1 : 0

        let initialPermit = InputPermit(
            session: initialSession,
            platform: record.platform,
            isViewOnly: effectiveViewOnly,
            videoReady: false,
            controlState: initialControl,
            geometryID: 0,
            sourceSize: PixelSize(width: 0, height: 0),
            orientation: .unknown,
            activeCrop: .full,
            capabilities: effectiveCaps,
            bindingRequired: bindingRequired,
            bindingProof: nil,
            activeOwner: activeOwner,
            requiresExplicitAuthorization: requiresExplicitAuthorization,
            isInputAuthorized: initialAuthorized,
            authorizationSequence: initialAuthSequence,
            requiresPresentationEvidence: requiresPresentationEvidence,
            expectedSurfaceBinding: nil,
            activePresentation: nil
        )

        let permitBox = AtomicInputPermitBox(initialPermit: initialPermit)
        let executor = DeviceInputExecutor(
            deviceID: record.id,
            permitBox: permitBox,
            clock: clock,
            transport: transport
        )

        let initialSnapshot = SessionSnapshot(
            record: record,
            session: initialSession,
            isViewOnly: effectiveViewOnly,
            isPermanentlyViewOnly: isPermanentlyViewOnly,
            videoState: .waiting,
            controlState: initialControl,
            capabilities: effectiveCaps,
            latestFrame: nil,
            bindingProof: nil,
            bindingRequired: bindingRequired,
            qualityTier: initialTier,
            activeOwner: activeOwner,
            reconnectStatus: .idle,
            isOnline: true,
            isInputAuthorized: initialAuthorized,
            authorizationSequence: initialAuthSequence,
            requiresPresentationEvidence: requiresPresentationEvidence,
            expectedSurfaceBinding: nil,
            activePresentation: nil,
            timingMetrics: FrameTimingMetrics()
        )

        self.deviceID = record.id
        self.permitBox = permitBox
        self.inputExecutor = executor
        self.beforePublishSnapshotHookLock = OSAllocatedUnfairLock(initialState: nil)
        self.record = record
        self.session = initialSession
        self.isViewOnly = effectiveViewOnly
        self.isPermanentlyViewOnly = isPermanentlyViewOnly
        self.videoState = .waiting
        self.controlState = initialControl
        self.capabilities = effectiveCaps
        self.latestFrame = nil
        self.geometryID = 0
        self.bindingRequired = bindingRequired
        self.bindingProof = nil
        self.qualityTier = initialTier
        self.activeOwner = activeOwner
        self.reconnectStatus = .idle
        self.consecutiveFailureCount = 0
        self.isOnline = true
        self.requiresFreshFrameForControl = false
        self.requiresExplicitAuthorization = requiresExplicitAuthorization
        self.isInputAuthorized = initialAuthorized
        self.authorizationSequence = initialAuthSequence
        self.requiresPresentationEvidence = requiresPresentationEvidence
        self.expectedSurfaceBinding = nil
        self.activePresentation = nil
        self.timingMetrics = FrameTimingMetrics()
        self.clock = clock
        self.reconnectPolicy = reconnectPolicy
        self.snapshotLock = OSAllocatedUnfairLock(initialState: initialSnapshot)
    }

    /// 线程安全地即时读取最新快照（MainActor 界面层可直接同步读取初始态）。
    public nonisolated var currentSnapshot: SessionSnapshot {
        snapshotLock.withLock { $0 }
    }

    /// 订阅不可变状态快照流。
    public func snapshots() -> AsyncStream<SessionSnapshot> {
        let token = UUID()
        let current = buildSnapshot()
        return AsyncStream { continuation in
            continuation.yield(current)
            self.continuations[token] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(token) }
            }
        }
    }

    private func removeContinuation(_ token: UUID) {
        continuations.removeValue(forKey: token)
    }

    public func currentSessionKey() -> SessionKey {
        session
    }

    public func currentGeometryID() -> UInt64 {
        geometryID
    }

    public func currentAuthorizationSequence() -> UInt64 {
        let livePermit = permitBox.read()
        return max(authorizationSequence, livePermit.authorizationSequence)
    }

    public func setTransport(_ transport: (any SynchronousInputTransport)?) {
        inputExecutor.setTransport(transport)
    }

    public func updateRecord(_ transform: @Sendable (inout DeviceRecord) -> Void) {
        transform(&record)
        syncPermitAndPublish()
    }

    public func setDisplayGroup(_ displayGroupID: String) {
        record.displayGroupID = displayGroupID
        syncPermitAndPublish()
    }

    // MARK: - FLYN-005：画布绑定、真实呈现回执与单调输入授权

    /// 同步原子绑定或重绑画布（P0-3）：在 `MetalVideoRenderer.rebind` 切换渲染器之前同步调用，
    /// 立即在 `permitBox` 临界区锁内写入新 `expectedSurfaceBinding`、清空旧 `activePresentation`、
    /// 撤销旧授权并清空旧手势/队列，消除重绑异步空窗。
    public nonisolated func bindSurfaceSynchronously(_ binding: SurfaceBindingKey) {
        guard binding.deviceID == deviceID else { return }
        let updatedPermit = inputExecutor.revokePermitAndDrain(endActiveGestureIfTrusted: true) { permit in
            let nextSeq = permit.authorizationSequence &+ 1
            permit = InputPermit(
                session: permit.session,
                platform: permit.platform,
                isViewOnly: permit.isViewOnly,
                videoReady: permit.videoReady,
                controlState: permit.controlState,
                geometryID: permit.geometryID,
                sourceSize: permit.sourceSize,
                orientation: permit.orientation,
                activeCrop: permit.activeCrop,
                capabilities: permit.capabilities,
                bindingRequired: permit.bindingRequired,
                bindingProof: permit.bindingProof,
                activeOwner: permit.activeOwner,
                requiresExplicitAuthorization: permit.requiresExplicitAuthorization,
                isInputAuthorized: false,
                authorizationSequence: nextSeq,
                requiresPresentationEvidence: permit.requiresPresentationEvidence,
                expectedSurfaceBinding: binding,
                activePresentation: nil
            )
        }
        mirrorPermitToSnapshotLock(updatedPermit)
    }

    /// 同步原子清空呈现凭据并撤销授权（用于单机切目标、缩放/映射变化、窗口迁移前立即可见失效）。
    public nonisolated func clearPresentationCredentialSynchronously(
        clearExpectedBinding: Bool = false,
        cancelGesture: Bool = true
    ) {
        let updatedPermit = inputExecutor.revokePermitAndDrain(endActiveGestureIfTrusted: cancelGesture) { permit in
            let nextSeq = permit.authorizationSequence &+ 1
            permit = InputPermit(
                session: permit.session,
                platform: permit.platform,
                isViewOnly: permit.isViewOnly,
                videoReady: permit.videoReady,
                controlState: permit.controlState,
                geometryID: permit.geometryID,
                sourceSize: permit.sourceSize,
                orientation: permit.orientation,
                activeCrop: permit.activeCrop,
                capabilities: permit.capabilities,
                bindingRequired: permit.bindingRequired,
                bindingProof: permit.bindingProof,
                activeOwner: permit.activeOwner,
                requiresExplicitAuthorization: permit.requiresExplicitAuthorization,
                isInputAuthorized: false,
                authorizationSequence: nextSeq,
                requiresPresentationEvidence: permit.requiresPresentationEvidence,
                expectedSurfaceBinding: clearExpectedBinding ? nil : permit.expectedSurfaceBinding,
                activePresentation: nil
            )
        }
        mirrorPermitToSnapshotLock(updatedPermit)
    }

    /// 绑定或重绑画布。重绑必须清空旧呈现凭据并取消旧手势，等待本窗本画布本次绑定实际呈现新帧。
    public func bindSurface(_ binding: SurfaceBindingKey) {
        guard binding.deviceID == deviceID else { return }
        reconcileStateFromPermitBox()
        if expectedSurfaceBinding == binding && activePresentation == nil {
            publishSnapshotOnly()
            return
        }
        expectedSurfaceBinding = binding
        activePresentation = nil
        if requiresExplicitAuthorization {
            authorizationSequence &+= 1
            isInputAuthorized = false
        }
        syncPermitAndDrain(endActiveGestureIfTrusted: true)
    }

    /// 清空当前呈现凭据（例如映射/视口或窗口迁移变化，重新等待真实呈现）。
    public func clearPresentationCredential(clearExpectedBinding: Bool = false, cancelGesture: Bool = true) {
        reconcileStateFromPermitBox()
        activePresentation = nil
        if clearExpectedBinding {
            expectedSurfaceBinding = nil
        }
        if requiresExplicitAuthorization {
            authorizationSequence &+= 1
            isInputAuthorized = false
        }
        if cancelGesture {
            syncPermitAndDrain(endActiveGestureIfTrusted: true)
        } else {
            syncPermitAndPublish()
        }
    }

    /// 记录来自真实绘制/上屏路径的呈现回执（P1-1）。
    /// - 严格要求 `presentedAtNanoseconds` 非 nil 且有效（严格源自 `MTLDrawable.presentedTime > 0`），绝不接受伪造或缺失上屏时间的回执；
    /// - 按 `(session.generation, binding, frameID)` 唯一帧去重：重复重绘不虚增 `presentedFrameCount` 且不刷屏快照；
    /// - 拒绝异窗、旧绑定、旧代次、倒退帧号与倒退时间回执。
    @discardableResult
    public func recordPresentation(_ receipt: PresentationReceipt) -> Bool {
        reconcileStateFromPermitBox()

        guard let expectedBinding = expectedSurfaceBinding,
              receipt.binding == expectedBinding,
              receipt.binding.deviceID == deviceID,
              receipt.session == session,
              videoState.isReady,
              let frame = latestFrame,
              frame.geometryID != 0,
              receipt.geometryID == frame.geometryID else {
            timingMetrics.rejectedPresentationReceiptCount &+= 1
            publishSnapshotOnly()
            return false
        }

        // 真实显示呈现时间缺失（例如 drawable.presentedTime <= 0）：严禁用回调时间冒充，门禁拒绝。
        guard let presentedAt = receipt.presentedAtNanoseconds,
              presentedAt > 0,
              presentedAt >= receipt.producedAtNanoseconds else {
            timingMetrics.missingDisplayTimestampReceiptCount &+= 1
            timingMetrics.rejectedPresentationReceiptCount &+= 1
            publishSnapshotOnly()
            return false
        }

        if let submittedAt = receipt.submittedAtNanoseconds {
            guard submittedAt >= receipt.producedAtNanoseconds, presentedAt >= submittedAt else {
                timingMetrics.rejectedPresentationReceiptCount &+= 1
                publishSnapshotOnly()
                return false
            }
        }

        // 唯一帧去重与倒退帧拒绝。
        if let existing = activePresentation,
           existing.binding == receipt.binding,
           existing.session == receipt.session {
            if receipt.frameID == existing.frameID {
                timingMetrics.duplicatePresentationReceiptCount &+= 1
                return false
            }
            if receipt.frameID < existing.frameID {
                timingMetrics.rejectedPresentationReceiptCount &+= 1
                publishSnapshotOnly()
                return false
            }
        }

        // 拒绝回执时间倒退。
        if let lastPresented = timingMetrics.lastPresentedAtNanoseconds,
           presentedAt < lastPresented {
            timingMetrics.rejectedPresentationReceiptCount &+= 1
            publishSnapshotOnly()
            return false
        }

        activePresentation = receipt
        if frame.frameID == receipt.frameID {
            latestFrame = frame.withPresentationTimestamps(
                submittedAtNanoseconds: receipt.submittedAtNanoseconds,
                presentedAtNanoseconds: presentedAt
            )
        }
        if let submittedAt = receipt.submittedAtNanoseconds {
            timingMetrics.submittedFrameCount &+= 1
            timingMetrics.lastSubmittedAtNanoseconds = submittedAt
            timingMetrics.lastSubmitLatencyNanoseconds = receipt.submitLatencyNanoseconds
        }
        timingMetrics.presentedFrameCount &+= 1
        timingMetrics.lastPresentedAtNanoseconds = presentedAt
        timingMetrics.lastPresentLatencyNanoseconds = receipt.presentationLatencyNanoseconds
        syncPermitAndPublish()
        return true
    }

    /// 原子授予新的单调递增输入授权序号（P1-2）。
    /// 全部前提核验与序号递增都在 `permitBox` 临界区锁内原子完成，
    /// 绝不复用刚被并发撤权的序号，也绝不复活已撤权或过期许可。
    @discardableResult
    public func grantInputAuthorization(
        owner: InputOwner = .localUser,
        expectedPermitSequence: UInt64? = nil
    ) -> UInt64? {
        reconcileStateFromPermitBox()
        guard !isViewOnly && !isPermanentlyViewOnly && videoState.isReady && controlState.isReady else {
            return nil
        }

        let actorAuthSeq = authorizationSequence
        let grantedPermit: InputPermit? = permitBox.withCriticalSection { current -> InputPermit? in
            if let expectedPermitSequence, current.authorizationSequence != expectedPermitSequence {
                // 在请求授权的并发窗口内发生过撤权或重绑，拒绝复活授权。
                return nil
            }
            guard !current.isViewOnly && current.videoReady && current.controlState.isReady else {
                return nil
            }
            if current.requiresPresentationEvidence {
                guard let expectedBinding = current.expectedSurfaceBinding,
                      let presentation = current.activePresentation,
                      presentation.binding == expectedBinding,
                      presentation.session == current.session,
                      presentation.geometryID == current.geometryID,
                      presentation.hasValidDisplayPresentationTimestamp,
                      current.geometryID != 0 else {
                    return nil
                }
            }
            let nextSeq = max(actorAuthSeq, current.authorizationSequence) &+ 1
            let next = InputPermit(
                session: current.session,
                platform: current.platform,
                isViewOnly: current.isViewOnly,
                videoReady: current.videoReady,
                controlState: current.controlState,
                geometryID: current.geometryID,
                sourceSize: current.sourceSize,
                orientation: current.orientation,
                activeCrop: current.activeCrop,
                capabilities: current.capabilities,
                bindingRequired: current.bindingRequired,
                bindingProof: current.bindingProof,
                activeOwner: owner,
                requiresExplicitAuthorization: current.requiresExplicitAuthorization,
                isInputAuthorized: true,
                authorizationSequence: nextSeq,
                requiresPresentationEvidence: current.requiresPresentationEvidence,
                expectedSurfaceBinding: current.expectedSurfaceBinding,
                activePresentation: current.activePresentation
            )
            current = next
            return next
        }

        guard let grantedPermit else { return nil }
        activeOwner = owner
        authorizationSequence = grantedPermit.authorizationSequence
        isInputAuthorized = true
        expectedSurfaceBinding = grantedPermit.expectedSurfaceBinding
        activePresentation = grantedPermit.activePresentation
        publishSnapshotOnly()
        return grantedPermit.authorizationSequence
    }

    /// 撤销当前设备的输入授权，递增单调授权序号（旧序号永不复用）并原子清空队列/结束手势。
    @discardableResult
    public func revokeInputAuthorization(endActiveGestureIfTrusted: Bool = true) -> UInt64 {
        reconcileAuthFromPermitBox()
        authorizationSequence &+= 1
        isInputAuthorized = false
        syncPermitAndDrain(endActiveGestureIfTrusted: endActiveGestureIfTrusted, forceAuthOverride: true)
        return authorizationSequence
    }

    /// 同步立即撤权（用于预检屏障后、窗口失焦、应用失焦等需要无等待立即生效且与临界区严格串行的路径）。
    @discardableResult
    public nonisolated func revokeAuthorizationSynchronously(endActiveGestureIfTrusted: Bool = true) -> UInt64 {
        let updatedPermit = inputExecutor.revokePermitAndDrain(endActiveGestureIfTrusted: endActiveGestureIfTrusted) { permit in
            let nextSeq = permit.authorizationSequence &+ 1
            permit = InputPermit(
                session: permit.session,
                platform: permit.platform,
                isViewOnly: permit.isViewOnly,
                videoReady: permit.videoReady,
                controlState: permit.controlState,
                geometryID: permit.geometryID,
                sourceSize: permit.sourceSize,
                orientation: permit.orientation,
                activeCrop: permit.activeCrop,
                capabilities: permit.capabilities,
                bindingRequired: permit.bindingRequired,
                bindingProof: permit.bindingProof,
                activeOwner: permit.activeOwner,
                requiresExplicitAuthorization: permit.requiresExplicitAuthorization,
                isInputAuthorized: false,
                authorizationSequence: nextSeq,
                requiresPresentationEvidence: permit.requiresPresentationEvidence,
                expectedSurfaceBinding: permit.expectedSurfaceBinding,
                activePresentation: permit.activePresentation
            )
        }
        let appliedSeq = updatedPermit.authorizationSequence
        snapshotLock.withLock { snap in
            snap = SessionSnapshot(
                record: snap.record,
                session: snap.session,
                isViewOnly: snap.isViewOnly,
                isPermanentlyViewOnly: snap.isPermanentlyViewOnly,
                videoState: snap.videoState,
                controlState: snap.controlState,
                capabilities: snap.capabilities,
                latestFrame: snap.latestFrame,
                bindingProof: snap.bindingProof,
                bindingRequired: snap.bindingRequired,
                qualityTier: snap.qualityTier,
                activeOwner: snap.activeOwner,
                reconnectStatus: snap.reconnectStatus,
                isOnline: snap.isOnline,
                isInputAuthorized: false,
                authorizationSequence: appliedSeq,
                requiresPresentationEvidence: snap.requiresPresentationEvidence,
                expectedSurfaceBinding: snap.expectedSurfaceBinding,
                activePresentation: snap.activePresentation,
                timingMetrics: snap.timingMetrics
            )
        }
        return appliedSeq
    }

    // MARK: - 会话生命周期与状态更新

    /// 切换仅投屏模式。切为仅投屏时立即撤销输入许可、递增代次与授权序号并原子清空队列。
    /// 永久只读设备（如演示 C）禁止切为可控。
    public func setViewOnly(
        _ viewOnly: Bool,
        reason: String = "仅投屏模式已关闭控制",
        newCapabilities: Capabilities? = nil
    ) {
        reconcileAuthFromPermitBox()
        if isPermanentlyViewOnly && !viewOnly {
            return
        }
        if viewOnly {
            isViewOnly = true
            session = session.nextGeneration()
            authorizationSequence &+= 1
            isInputAuthorized = false
            controlState = .disabled(reason: reason)
            capabilities = Capabilities.viewOnly(reason: reason)
            if videoState.isReady && latestFrame != nil {
                capabilities.video = .available
                capabilities.capture = .available
            } else {
                capabilities.video = .unavailable(reason: "等待视频流")
                capabilities.capture = .unavailable(reason: "尚未收到画面")
            }
            // 在同一临界区锁内原子完成撤权与队列清空，消除 TOCTOU。
            syncPermitAndDrain(endActiveGestureIfTrusted: false, forceAuthOverride: true)
        } else {
            isViewOnly = false
            if let newCapabilities {
                capabilities = newCapabilities
            }
            if bindingRequired && bindingProof == nil {
                controlState = .awaitingBinding(reason: "等待确认画面与控制来自同一台设备")
            }
            syncPermitAndPublish()
        }
    }

    /// 发布新的视频帧元数据（仅记录生成/解码时间，严禁在此伪造 presentedAt）。
    /// - 旧会话代次、落后帧号（`frameID < previous.frameID`）或落后几何代次（`expectedGeometryID < self.geometryID`）的在途旧帧直接拒收（P1-R2-3）；
    /// - 几何或代次变化时清空旧呈现凭据并递增 geometryID；
    /// - 正常同几何进帧不取消进行中手势。
    @discardableResult
    public func acceptFrameMetadata(
        session frameSession: SessionKey,
        frameID: UInt64,
        sourceSize: PixelSize,
        orientation: VideoOrientation,
        activeCrop: NormalizedRect = .full,
        frameTag: String? = nil,
        expectedGeometryID: UInt64? = nil,
        receivedAtNanoseconds: UInt64? = nil
    ) -> FrameSnapshot? {
        reconcileAuthFromPermitBox()
        guard frameSession == session else {
            return nil
        }
        // P1-R2-3：拒绝旋转前发出的落后几何代次在途帧，防止旧方向回调把方向翻回或虚增 geometryID。
        if let expectedGeometryID, expectedGeometryID < geometryID {
            return nil
        }
        // 拒绝同会话代次下乱序到达的落后帧号。
        if let previous = latestFrame,
           previous.session == session,
           frameID < previous.frameID {
            return nil
        }

        let timestamp = receivedAtNanoseconds ?? clock.nowNanoseconds()
        let geometryChanged: Bool
        if let previous = latestFrame {
            geometryChanged =
                previous.sourceSize != sourceSize ||
                previous.orientation != orientation ||
                previous.activeCrop != activeCrop ||
                previous.session != session
        } else {
            geometryChanged = true
        }

        if geometryChanged {
            // 旋转、裁剪或分辨率变化：清空旧呈现凭据，递增几何代次，若原通道可信则先安全结束旧手势。
            activePresentation = nil
            if inputExecutor.hasActiveGesture {
                inputExecutor.cancelAndDrain(endActiveGestureIfTrusted: true)
            }
            geometryID &+= 1
        }

        let snapshot = FrameSnapshot(
            session: session,
            frameID: frameID,
            geometryID: geometryID,
            sourceSize: sourceSize,
            orientation: orientation,
            activeCrop: activeCrop,
            frameTag: frameTag,
            receivedAtNanoseconds: timestamp,
            presentedAtNanoseconds: nil
        )

        latestFrame = snapshot
        videoState = .ready
        isOnline = true
        capabilities.video = .available
        capabilities.capture = .available
        timingMetrics.generatedFrameCount &+= 1
        timingMetrics.lastGeneratedAtNanoseconds = timestamp

        if requiresFreshFrameForControl {
            requiresFreshFrameForControl = false
        }

        syncPermitAndPublish()
        return snapshot
    }

    /// 标记视频中断：保留末帧与时间戳用于界面冻结展示，同时立即撤销呈现凭据与输入授权并清空队列。
    public func handleVideoInterrupted(reason: String) {
        reconcileAuthFromPermitBox()
        let lastTime = latestFrame?.receivedAtNanoseconds
        videoState = .interrupted(reason: reason, lastFrameAtNanoseconds: lastTime)
        capabilities.video = .unavailable(reason: reason)
        activePresentation = nil
        authorizationSequence &+= 1
        if requiresExplicitAuthorization {
            isInputAuthorized = false
        }
        syncPermitAndDrain(endActiveGestureIfTrusted: false, forceAuthOverride: true)
    }

    /// 更新控制通道状态与单项能力。控制故障时保留可用视频和截图能力。
    public func updateControl(
        state: ControlState,
        capabilities updatedCapabilities: Capabilities? = nil
    ) {
        reconcileAuthFromPermitBox()
        if isViewOnly {
            controlState = .disabled(reason: "仅投屏模式已关闭控制")
            syncPermitAndPublish()
            return
        }

        if var updatedCapabilities {
            updatedCapabilities.video = videoState.isReady ? .available : .unavailable(reason: "等待视频流")
            updatedCapabilities.capture = (videoState.isReady && latestFrame != nil)
                ? .available
                : .unavailable(reason: "尚未收到画面")
            capabilities = updatedCapabilities
        }

        // 若要求先核对新画面，控制通道暂不直接开放输入。
        if case .ready = state, requiresFreshFrameForControl {
            controlState = .awaitingBinding(reason: "重连后需先核对新画面，暂未开放输入")
        } else {
            controlState = state
        }

        if !controlState.isReady {
            authorizationSequence &+= 1
            if requiresExplicitAuthorization {
                isInputAuthorized = false
            }
            syncPermitAndDrain(endActiveGestureIfTrusted: false, forceAuthOverride: true)
        } else {
            syncPermitAndPublish()
        }
    }

    /// 核对并写入同机绑定证明。
    public func setBindingProof(_ proof: BindingProof) {
        reconcileAuthFromPermitBox()
        bindingProof = proof
        if !isViewOnly && !requiresFreshFrameForControl && !controlState.isReady {
            if case .awaitingBinding = controlState {
                controlState = .ready
            }
        }
        syncPermitAndPublish()
    }

    /// 绑定失效（换源、RTSP 重连、感知比对失败或超时）：立即递增会话代次、撤权并清空输入队列。
    public func invalidateBinding(reason: String) {
        reconcileAuthFromPermitBox()
        bindingProof = nil
        session = session.nextGeneration()
        activePresentation = nil
        authorizationSequence &+= 1
        if requiresExplicitAuthorization {
            isInputAuthorized = false
        }
        if !isViewOnly {
            controlState = .awaitingBinding(reason: reason)
        }
        syncPermitAndDrain(endActiveGestureIfTrusted: false, forceAuthOverride: true)
    }

    /// 切换操作者归属。人工接管时先撤销旧持有者并等待其排队输入清空，再开放给新操作者。
    public func claimOwnership(_ newOwner: InputOwner, humanTakeover: Bool = false) {
        reconcileAuthFromPermitBox()
        if activeOwner?.id == newOwner.id {
            return
        }
        let previousTrusted = controlState.isReady && videoState.isReady && !isViewOnly
        if humanTakeover {
            // 先在同一临界区内撤销旧持有者并清空其排队输入。
            activeOwner = nil
            authorizationSequence &+= 1
            syncPermitAndDrain(endActiveGestureIfTrusted: previousTrusted, forceAuthOverride: true)
            // 确认旧队列已完全清空后再授予新操作者控制权。
            activeOwner = newOwner
            authorizationSequence &+= 1
            syncPermitAndPublish(forceAuthOverride: true)
        } else {
            authorizationSequence &+= 1
            syncPermitAndDrain(endActiveGestureIfTrusted: previousTrusted, forceAuthOverride: true)
            activeOwner = newOwner
            syncPermitAndPublish(forceAuthOverride: true)
        }
    }

    /// 主动换源、切换传输（USB <-> Wi-Fi）、全局 ADB server 重启或重连：
    /// 递增会话代次与授权序号、清空旧呈现凭据与旧绑定、要求重连后核对新画面，并丢弃全部旧输入。
    @discardableResult
    public func invalidateSessionAndBeginReconnect(
        reason: String,
        recoverable: Bool,
        newTransport: TransportKind? = nil,
        keepVideoFrozen: Bool = true
    ) -> ReconnectStatus {
        reconcileAuthFromPermitBox()
        session = session.nextGeneration()
        bindingProof = nil
        activePresentation = nil
        requiresFreshFrameForControl = true
        authorizationSequence &+= 1
        if requiresExplicitAuthorization {
            isInputAuthorized = false
        }
        if let newTransport {
            record.transport = newTransport
        }

        let previousLastFrameTime = latestFrame?.receivedAtNanoseconds
        if keepVideoFrozen {
            videoState = .interrupted(reason: reason, lastFrameAtNanoseconds: previousLastFrameTime)
        } else {
            videoState = .interrupted(reason: reason, lastFrameAtNanoseconds: previousLastFrameTime)
            latestFrame = nil
            geometryID = 0
            capabilities.video = .unavailable(reason: reason)
            capabilities.capture = .unavailable(reason: "会话已中断，画面已清空")
        }

        if !isViewOnly {
            controlState = recoverable
                ? .fault(reason: reason, recoverable: true)
                : .fault(reason: reason, recoverable: false)
        }

        if recoverable {
            consecutiveFailureCount += 1
        } else {
            consecutiveFailureCount = reconnectPolicy.retryDelaysSeconds.count + 1
        }

        reconnectStatus = reconnectPolicy.nextStatus(
            afterFailureCount: consecutiveFailureCount,
            recoverable: recoverable,
            reason: reason
        )

        if case .manualRecoveryRequired = reconnectStatus {
            isOnline = false
        }

        syncPermitAndDrain(endActiveGestureIfTrusted: false, forceAuthOverride: true)
        return reconnectStatus
    }

    /// 传输恢复成功并重新核对身份与画面后调用。
    /// 注意：若启用 `requiresExplicitAuthorization`，恢复后仍保持未授权，需用户重新选中。
    public func markRecovered(
        verifiedIdentity: DeviceIdentityToken? = nil,
        bindingProof: BindingProof? = nil,
        controlReady: Bool,
        capabilities updatedCapabilities: Capabilities? = nil
    ) {
        reconcileAuthFromPermitBox()
        if let verifiedIdentity {
            record.verifiedIdentity = verifiedIdentity
        }
        consecutiveFailureCount = 0
        reconnectStatus = .idle
        isOnline = true
        if let bindingProof {
            self.bindingProof = bindingProof
        }
        if let updatedCapabilities {
            self.capabilities = isViewOnly ? Capabilities.viewOnly() : updatedCapabilities
        }
        if !isViewOnly {
            if requiresFreshFrameForControl {
                controlState = .awaitingBinding(reason: "已恢复连接，等待核对新画面")
            } else if bindingRequired && self.bindingProof == nil {
                controlState = .awaitingBinding(reason: "已恢复连接，等待同机核对")
            } else if controlReady {
                controlState = .ready
            }
        }
        syncPermitAndPublish()
    }

    /// 中断后建立新恢复代次并从空画面等待首帧：
    /// - 确保会话代次单调推进至新代次（不复用已中断的旧代次），清空旧画面与旧呈现凭据；
    /// - 画面与控制独立判断：未提供有效同机证明或控制未核实时保持禁控/待绑定，绝不在恢复连接时误启用控制。
    @discardableResult
    public func beginRecoveredSessionAwaitingFirstFrame(
        minimumGeneration: UInt64? = nil,
        verifiedIdentity: DeviceIdentityToken? = nil,
        bindingProof newBindingProof: BindingProof? = nil,
        controlReady: Bool = false,
        capabilities updatedCapabilities: Capabilities? = nil
    ) -> SessionKey {
        reconcileAuthFromPermitBox()
        if let minimumGeneration, session.generation < minimumGeneration {
            session = SessionKey(deviceID: deviceID, generation: minimumGeneration)
        } else if videoState.isReady || videoState.isStopped || latestFrame != nil {
            session = session.nextGeneration()
        }
        if let verifiedIdentity {
            record.verifiedIdentity = verifiedIdentity
        }

        consecutiveFailureCount = 0
        reconnectStatus = .idle
        isOnline = true
        latestFrame = nil
        geometryID = 0
        activePresentation = nil
        videoState = .waiting
        requiresFreshFrameForControl = true
        bindingProof = newBindingProof
        authorizationSequence &+= 1
        if requiresExplicitAuthorization {
            isInputAuthorized = false
        }

        var nextCaps = isViewOnly
            ? Capabilities.viewOnly()
            : (updatedCapabilities ?? capabilities)
        nextCaps.video = .unavailable(reason: "等待新会话首帧")
        nextCaps.capture = .unavailable(reason: "尚未收到新会话首帧")
        capabilities = nextCaps

        if isViewOnly {
            controlState = .disabled(reason: "仅投屏模式已关闭控制")
        } else if bindingRequired && newBindingProof == nil {
            controlState = .awaitingBinding(reason: "已恢复投屏会话，控制通道尚未核实")
        } else if controlReady && newBindingProof != nil {
            controlState = .awaitingBinding(reason: "已恢复连接，等待核对新画面")
        } else {
            controlState = .awaitingBinding(reason: "已恢复投屏会话，等待核对新画面与控制通道")
        }

        syncPermitAndDrain(endActiveGestureIfTrusted: false, forceAuthOverride: true)
        return session
    }

    /// 主动停止投屏会话：先使当前代次失效、撤销输入许可并清空排队输入，再清除已显示画面并进入明确 `.stopped` 状态（区别于 `.interrupted`）。
    public func stopMirroring(reason: String = "已停止投屏") {
        reconcileAuthFromPermitBox()
        session = session.nextGeneration()
        isOnline = false
        bindingProof = nil
        activePresentation = nil
        latestFrame = nil
        geometryID = 0
        requiresFreshFrameForControl = true
        authorizationSequence &+= 1
        if requiresExplicitAuthorization {
            isInputAuthorized = false
        }
        reconnectStatus = .idle
        videoState = .stopped(reason: reason)
        capabilities.video = .unavailable(reason: reason)
        capabilities.capture = .unavailable(reason: "投屏已停止")
        if !isViewOnly {
            controlState = .disabled(reason: reason)
        }
        syncPermitAndDrain(endActiveGestureIfTrusted: false, forceAuthOverride: true)
    }

    /// 手动断开设备。
    public func disconnect(reason: String = "已手动断开") {
        reconcileAuthFromPermitBox()
        session = session.nextGeneration()
        isOnline = false
        bindingProof = nil
        activePresentation = nil
        authorizationSequence &+= 1
        if requiresExplicitAuthorization {
            isInputAuthorized = false
        }
        reconnectStatus = .idle
        videoState = .interrupted(reason: reason, lastFrameAtNanoseconds: latestFrame?.receivedAtNanoseconds)
        if !isViewOnly {
            controlState = .disabled(reason: reason)
        }
        syncPermitAndDrain(endActiveGestureIfTrusted: false, forceAuthOverride: true)
    }

    /// ADR 0007：仅在设备空闲（无进行中手势且距上次输入超过阈值）时允许降档。
    public func canSwitchQualityTier(
        to targetTier: QualityTier,
        idleThresholdNanoseconds: UInt64 = 3_000_000_000
    ) -> Bool {
        if targetTier == qualityTier { return true }
        let isDowngrade = tierPriority(targetTier) < tierPriority(qualityTier)
        guard isDowngrade else { return true }

        if inputExecutor.hasActiveGesture {
            return false
        }
        if let lastInput = inputExecutor.lastInputDispatchedAtNanoseconds {
            let now = clock.nowNanoseconds()
            if now >= lastInput && (now - lastInput) < idleThresholdNanoseconds {
                return false
            }
        }
        return true
    }

    /// 请求切换画质档位。若需重建会话（如 scrcpy 不支持热改分辨率），递增代次并清空旧输入。
    @discardableResult
    public func requestQualityTier(
        _ targetTier: QualityTier,
        requiresSessionRebuild: Bool = false,
        idleThresholdNanoseconds: UInt64 = 3_000_000_000
    ) -> Bool {
        reconcileAuthFromPermitBox()
        guard canSwitchQualityTier(to: targetTier, idleThresholdNanoseconds: idleThresholdNanoseconds) else {
            return false
        }
        qualityTier = targetTier
        if requiresSessionRebuild {
            session = session.nextGeneration()
            activePresentation = nil
            requiresFreshFrameForControl = true
            authorizationSequence &+= 1
            if requiresExplicitAuthorization {
                isInputAuthorized = false
            }
            syncPermitAndDrain(endActiveGestureIfTrusted: false, forceAuthOverride: true)
        } else {
            syncPermitAndPublish()
        }
        return true
    }

    private func tierPriority(_ tier: QualityTier) -> Int {
        switch tier {
        case .overview: return 0
        case .preview: return 1
        case .control: return 2
        }
    }

    /// 与 `permitBox` 中可能由同步撤权或同步重绑推进的状态对齐，绝不复活已被同步撤权的授权或旧呈现凭据。
    private func reconcileAuthFromPermitBox() {
        reconcileStateFromPermitBox()
    }

    private func reconcileStateFromPermitBox() {
        let live = permitBox.read()
        if live.authorizationSequence > authorizationSequence {
            authorizationSequence = live.authorizationSequence
            isInputAuthorized = live.isInputAuthorized
            if live.expectedSurfaceBinding != expectedSurfaceBinding {
                expectedSurfaceBinding = live.expectedSurfaceBinding
            }
            if live.activePresentation == nil && activePresentation != nil {
                activePresentation = nil
            }
        }
    }

    private nonisolated func mirrorPermitToSnapshotLock(_ permit: InputPermit) {
        snapshotLock.withLock { snap in
            if permit.session.generation < snap.session.generation {
                return
            }
            if permit.session.generation == snap.session.generation &&
                permit.authorizationSequence < snap.authorizationSequence {
                return
            }
            snap = SessionSnapshot(
                record: snap.record,
                session: permit.session,
                isViewOnly: permit.isViewOnly,
                isPermanentlyViewOnly: snap.isPermanentlyViewOnly,
                videoState: snap.videoState,
                controlState: permit.controlState,
                capabilities: permit.capabilities,
                latestFrame: snap.latestFrame,
                bindingProof: permit.bindingProof,
                bindingRequired: permit.bindingRequired,
                qualityTier: snap.qualityTier,
                activeOwner: permit.activeOwner,
                reconnectStatus: snap.reconnectStatus,
                isOnline: snap.isOnline,
                isInputAuthorized: permit.isInputAuthorized,
                authorizationSequence: permit.authorizationSequence,
                requiresPresentationEvidence: permit.requiresPresentationEvidence,
                expectedSurfaceBinding: permit.expectedSurfaceBinding,
                activePresentation: permit.activePresentation,
                timingMetrics: snap.timingMetrics
            )
        }
    }

    private func makePermit(reconciling existing: InputPermit, forceAuthOverride: Bool) -> InputPermit {
        let effectiveAuthSeq: UInt64
        let effectiveAuthorized: Bool
        let effectiveExpectedBinding: SurfaceBindingKey?
        let effectiveActivePresentation: PresentationReceipt?

        if existing.authorizationSequence > authorizationSequence {
            // 严禁任何异步 actor 更新覆盖更新的同步撤权或同步重绑！
            effectiveAuthSeq = existing.authorizationSequence
            effectiveAuthorized = forceAuthOverride ? (isInputAuthorized && existing.isInputAuthorized) : existing.isInputAuthorized
            effectiveExpectedBinding = existing.expectedSurfaceBinding
            effectiveActivePresentation = existing.activePresentation == nil ? nil : activePresentation
        } else {
            effectiveAuthSeq = authorizationSequence
            effectiveAuthorized = isInputAuthorized
            effectiveExpectedBinding = expectedSurfaceBinding
            effectiveActivePresentation = activePresentation
        }

        return InputPermit(
            session: session,
            platform: record.platform,
            isViewOnly: isViewOnly,
            videoReady: videoState.isReady && latestFrame != nil,
            controlState: controlState,
            geometryID: geometryID,
            sourceSize: latestFrame?.sourceSize ?? PixelSize(width: 0, height: 0),
            orientation: latestFrame?.orientation ?? .unknown,
            activeCrop: latestFrame?.activeCrop ?? .full,
            capabilities: capabilities,
            bindingRequired: bindingRequired,
            bindingProof: bindingProof,
            activeOwner: activeOwner,
            requiresExplicitAuthorization: requiresExplicitAuthorization,
            isInputAuthorized: effectiveAuthorized,
            authorizationSequence: effectiveAuthSeq,
            requiresPresentationEvidence: requiresPresentationEvidence,
            expectedSurfaceBinding: effectiveExpectedBinding,
            activePresentation: effectiveActivePresentation
        )
    }

    private func syncPermitAndPublish(forceAuthOverride: Bool = false) {
        let appliedPermit = permitBox.withCriticalSection { current -> InputPermit in
            let next = makePermit(reconciling: current, forceAuthOverride: forceAuthOverride)
            current = next
            return next
        }
        authorizationSequence = appliedPermit.authorizationSequence
        isInputAuthorized = appliedPermit.isInputAuthorized
        expectedSurfaceBinding = appliedPermit.expectedSurfaceBinding
        activePresentation = appliedPermit.activePresentation
        publishSnapshotOnly()
    }

    private func syncPermitAndDrain(endActiveGestureIfTrusted: Bool, forceAuthOverride: Bool = false) {
        let appliedPermit = inputExecutor.revokePermitAndDrain(endActiveGestureIfTrusted: endActiveGestureIfTrusted) { current in
            let next = makePermit(reconciling: current, forceAuthOverride: forceAuthOverride)
            current = next
        }
        authorizationSequence = appliedPermit.authorizationSequence
        isInputAuthorized = appliedPermit.isInputAuthorized
        expectedSurfaceBinding = appliedPermit.expectedSurfaceBinding
        activePresentation = appliedPermit.activePresentation
        publishSnapshotOnly()
    }

    private func publishSnapshotOnly() {
        let candidate = buildSnapshot()
        if let hook = beforePublishSnapshotHookLock.withLock({ $0 }) {
            hook()
        }
        // P2-R2-4：单调性保护 — 绝不允许较旧会话代次或同代次较旧 authorizationSequence 覆盖更新的同步撤权/重绑快照。
        let published = snapshotLock.withLock { current -> SessionSnapshot in
            let merged: SessionSnapshot
            if candidate.session.generation < current.session.generation {
                merged = current
            } else if candidate.session.generation == current.session.generation &&
                candidate.authorizationSequence < current.authorizationSequence {
                merged = SessionSnapshot(
                    record: candidate.record,
                    session: candidate.session,
                    isViewOnly: candidate.isViewOnly,
                    isPermanentlyViewOnly: candidate.isPermanentlyViewOnly,
                    videoState: candidate.videoState,
                    controlState: candidate.controlState,
                    capabilities: candidate.capabilities,
                    latestFrame: candidate.latestFrame,
                    bindingProof: candidate.bindingProof,
                    bindingRequired: candidate.bindingRequired,
                    qualityTier: candidate.qualityTier,
                    activeOwner: candidate.activeOwner,
                    reconnectStatus: candidate.reconnectStatus,
                    isOnline: candidate.isOnline,
                    isInputAuthorized: current.isInputAuthorized,
                    authorizationSequence: current.authorizationSequence,
                    requiresPresentationEvidence: candidate.requiresPresentationEvidence,
                    expectedSurfaceBinding: current.expectedSurfaceBinding,
                    activePresentation: current.activePresentation,
                    timingMetrics: candidate.timingMetrics
                )
            } else {
                merged = candidate
            }
            current = merged
            return merged
        }
        for continuation in continuations.values {
            continuation.yield(published)
        }
    }

    private func buildSnapshot() -> SessionSnapshot {
        SessionSnapshot(
            record: record,
            session: session,
            isViewOnly: isViewOnly,
            isPermanentlyViewOnly: isPermanentlyViewOnly,
            videoState: videoState,
            controlState: controlState,
            capabilities: capabilities,
            latestFrame: latestFrame,
            bindingProof: bindingProof,
            bindingRequired: bindingRequired,
            qualityTier: qualityTier,
            activeOwner: activeOwner,
            reconnectStatus: reconnectStatus,
            isOnline: isOnline,
            isInputAuthorized: isInputAuthorized,
            authorizationSequence: authorizationSequence,
            requiresPresentationEvidence: requiresPresentationEvidence,
            expectedSurfaceBinding: expectedSurfaceBinding,
            activePresentation: activePresentation,
            timingMetrics: timingMetrics
        )
    }
}
