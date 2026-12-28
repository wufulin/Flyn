import Foundation
import os

/// 已通过临界区全部校验、准备交给传输层的最终输入命令。
public struct VerifiedInputCommand: Sendable, Equatable {
    public let session: SessionKey
    public let geometryID: UInt64
    public let gestureID: UUID?
    public let sequence: UInt64
    public let action: InputAction
    public let protocolPoint: NormalizedPoint?
    public let videoPixelPoint: VideoPixelPoint?
    public let authorizationSequence: UInt64
    public let binding: SurfaceBindingKey?

    public init(
        session: SessionKey,
        geometryID: UInt64,
        gestureID: UUID?,
        sequence: UInt64,
        action: InputAction,
        protocolPoint: NormalizedPoint?,
        videoPixelPoint: VideoPixelPoint?,
        authorizationSequence: UInt64 = 1,
        binding: SurfaceBindingKey? = nil
    ) {
        self.session = session
        self.geometryID = geometryID
        self.gestureID = gestureID
        self.sequence = sequence
        self.action = action
        self.protocolPoint = protocolPoint
        self.videoPixelPoint = videoPixelPoint
        self.authorizationSequence = authorizationSequence
        self.binding = binding
    }
}

/// 同步输入传输接口（ADR 0006：临界区内禁止 await，发送必须同步或立即非阻塞写入）。
public protocol SynchronousInputTransport: AnyObject, Sendable {
    var isConnected: Bool { get }
    func send(_ command: VerifiedInputCommand) throws
}

/// 原子输入许可容器，同时作为最终校验、回放收包写入与撤权之间的串行临界区锁（ADR 0006 / FLYN-005）。
public final class AtomicInputPermitBox: Sendable {
    private let lock: OSAllocatedUnfairLock<InputPermit>

    public init(initialPermit: InputPermit) {
        self.lock = OSAllocatedUnfairLock(initialState: initialPermit)
    }

    public func read() -> InputPermit {
        lock.withLock { $0 }
    }

    public func replace(_ permit: InputPermit) {
        lock.withLock { $0 = permit }
    }

    @discardableResult
    public func update(_ transform: @Sendable (inout InputPermit) -> Void) -> InputPermit {
        lock.withLock { permit in
            transform(&permit)
            return permit
        }
    }

    /// 在与撤权严格串行的同步临界区内执行操作（内部禁止 await 或阻塞等待撤权）。
    public func withCriticalSection<T>(_ body: (inout InputPermit) -> T) -> T {
        lock.withLockUnchecked { permit in
            body(&permit)
        }
    }
}

/// 输入执行器分发审计计数（用于在离线回归中严格区分“未到达分发层”与“已到达分发层并被拒绝”）。
public struct InputExecutorMetrics: Sendable, Equatable {
    public var dispatchedCount: UInt64 = 0
    public var rejectedCount: UInt64 = 0
    public var lastRejectionReason: InputRejectionReason? = nil

    public init(
        dispatchedCount: UInt64 = 0,
        rejectedCount: UInt64 = 0,
        lastRejectionReason: InputRejectionReason? = nil
    ) {
        self.dispatchedCount = dispatchedCount
        self.rejectedCount = rejectedCount
        self.lastRejectionReason = lastRejectionReason
    }
}

/// 每台设备独立的串行输入执行器（ADR 0006 / FLYN-005）。
///
/// 关键不变量：
/// 1. 最终许可校验、手势状态核对与 `transport.send` 同处 `permitBox` 临界区锁内，与撤权严格串行，彻底消除 TOCTOU 竞态。
/// 2. 预检（Phase 1）在锁外执行；测试屏障钩子在释放全部锁后触发，避免持锁等撤权导致死锁。
/// 3. 开始（touchDown）和结束（touchUp / touchCancel）永不丢弃；仅合并同一手势尚未发送的中间 touchMove。
/// 4. 锁序严格单向：`permitBox.lock` → `stateLock` → `transport` 内部叶锁，绝无逆序。
public final class DeviceInputExecutor: @unchecked Sendable {
    private struct PendingItem {
        let intent: InputIntent
        let completion: (@Sendable (InputDispatchResult) -> Void)?
    }

    private struct ActiveGestureState {
        let gestureID: UUID
        let session: SessionKey
        let geometryID: UInt64
        let owner: InputOwner
        let authorizationSequence: UInt64
        let binding: SurfaceBindingKey?
        var lastProtocolPoint: NormalizedPoint?
        var lastVideoPixelPoint: VideoPixelPoint?
    }

    private struct QueueState {
        var pending: [PendingItem] = []
        var activeGesture: ActiveGestureState?
        var transport: (any SynchronousInputTransport)?
        var lastDispatchedAtNanoseconds: UInt64?
        var isScheduled: Bool = false
    }

    public let deviceID: UUID
    public let permitBox: AtomicInputPermitBox
    private let clock: any MonotonicClock
    private let queue: DispatchQueue
    private let stateLock: OSAllocatedUnfairLock<QueueState>
    private let metricsLock: OSAllocatedUnfairLock<InputExecutorMetrics>

    /// 供测试在“预检通过后、进入临界区锁前”插入同步屏障的钩子（调用时不持有任何锁，生产代码保持 nil）。
    private let criticalSectionHookLock: OSAllocatedUnfairLock<(@Sendable (InputIntent) -> Void)?>
    /// 供测试在“临界区释放后”观测发送结果的钩子（生产代码保持 nil）。
    private let afterCriticalSectionHookLock: OSAllocatedUnfairLock<(@Sendable (InputIntent, InputDispatchResult) -> Void)?>

    public init(
        deviceID: UUID,
        permitBox: AtomicInputPermitBox,
        clock: any MonotonicClock = SystemMonotonicClock(),
        transport: (any SynchronousInputTransport)? = nil
    ) {
        self.deviceID = deviceID
        self.permitBox = permitBox
        self.clock = clock
        self.queue = DispatchQueue(
            label: "com.flyn.device.input.\(deviceID.uuidString)",
            qos: .userInteractive
        )
        self.stateLock = OSAllocatedUnfairLock(initialState: QueueState(transport: transport))
        self.metricsLock = OSAllocatedUnfairLock(initialState: InputExecutorMetrics())
        self.criticalSectionHookLock = OSAllocatedUnfairLock(initialState: nil)
        self.afterCriticalSectionHookLock = OSAllocatedUnfairLock(initialState: nil)
    }

    public func setTransport(_ transport: (any SynchronousInputTransport)?) {
        stateLock.withLock { $0.transport = transport }
    }

    public func setBeforeCriticalSectionCheckHook(_ hook: (@Sendable (InputIntent) -> Void)?) {
        criticalSectionHookLock.withLock { $0 = hook }
    }

    public func setAfterCriticalSectionHook(_ hook: (@Sendable (InputIntent, InputDispatchResult) -> Void)?) {
        afterCriticalSectionHookLock.withLock { $0 = hook }
    }

    public var hasActiveGesture: Bool {
        stateLock.withLock { $0.activeGesture != nil }
    }

    public var lastInputDispatchedAtNanoseconds: UInt64? {
        stateLock.withLock { $0.lastDispatchedAtNanoseconds }
    }

    public var pendingCount: Int {
        stateLock.withLock { $0.pending.count }
    }

    public var metrics: InputExecutorMetrics {
        metricsLock.withLock { $0 }
    }

    /// 无画面时没有可映射的坐标。只记录拒绝，不生成可能在首帧到达后获准的输入。
    func rejectUnmappedPointer() -> InputDispatchResult {
        let reason: InputRejectionReason = permitBox.read().isViewOnly
            ? .viewOnlyBlocked(reason: "仅投屏模式已阻断输入") : .videoNotReady
        metricsLock.withLock {
            $0.rejectedCount &+= 1
            $0.lastRejectionReason = reason
        }
        return .rejected(reason)
    }

    /// 异步入队发送输入，同一拖动尚未发送的中间 touchMove 会被合并。
    public func enqueue(
        _ intent: InputIntent,
        completion: (@Sendable (InputDispatchResult) -> Void)? = nil
    ) {
        let (replacedItem, shouldSchedule): (PendingItem?, Bool) = stateLock.withLock { state in
            var replaced: PendingItem?
            var schedule = false
            if intent.action.isCoalesceableMove,
               let gestureID = intent.gestureID,
               let existingIndex = state.pending.lastIndex(where: {
                   $0.intent.gestureID == gestureID &&
                   $0.intent.session == intent.session &&
                   $0.intent.action.isCoalesceableMove
               }) {
                replaced = state.pending[existingIndex]
                state.pending[existingIndex] = PendingItem(intent: intent, completion: completion)
            } else {
                state.pending.append(PendingItem(intent: intent, completion: completion))
            }

            if !state.isScheduled {
                state.isScheduled = true
                schedule = true
            }
            return (replaced, schedule)
        }

        if let replacedItem {
            replacedItem.completion?(.coalesced(sequence: replacedItem.intent.sequence))
        }

        if shouldSchedule {
            queue.async { [weak self] in
                self?.drainPendingLoop()
            }
        }
    }

    /// 同步直接执行一次输入（不经由 queue.sync，避免预检屏障与撤权之间相互阻塞），
    /// 最终校验与发送严格运行在 `permitBox` 临界区内。
    @discardableResult
    public func dispatchSynchronously(_ intent: InputIntent) -> InputDispatchResult {
        executeSingleIntent(intent)
    }

    /// 在同一串行临界区内原子完成“更新许可 + 可选结束原手势 + 清空队列”（FLYN-005）。
    /// 非逃逸闭包保证与调用方隔离域一致，不阻塞等待异步队列。
    @discardableResult
    public func revokePermitAndDrain(
        endActiveGestureIfTrusted: Bool,
        sequence: UInt64 = UInt64.max,
        updatingPermit permitTransform: (inout InputPermit) -> Void
    ) -> InputPermit {
        let (updatedPermit, dropped): (InputPermit, [PendingItem]) = permitBox.withCriticalSection { permit in
            let permitBeforeRevoke = permit
            permitTransform(&permit)
            let afterPermit = permit

            let droppedItems = stateLock.withLock { state -> [PendingItem] in
                let items = state.pending
                state.pending.removeAll(keepingCapacity: false)
                let gesture = state.activeGesture
                state.activeGesture = nil

                if endActiveGestureIfTrusted,
                   let gesture,
                   let transport = state.transport,
                   transport.isConnected,
                   permitBeforeRevoke.session == gesture.session,
                   !permitBeforeRevoke.isViewOnly,
                   permitBeforeRevoke.controlState.isReady,
                   (!permitBeforeRevoke.requiresExplicitAuthorization ||
                    (permitBeforeRevoke.isInputAuthorized && permitBeforeRevoke.authorizationSequence == gesture.authorizationSequence)) {
                    let fallbackPixel: VideoPixelPoint? = gesture.lastVideoPixelPoint ?? (
                        permitBeforeRevoke.sourceSize.isValid
                            ? VideoPixelPoint(
                                x: 0,
                                y: 0,
                                videoWidth: permitBeforeRevoke.sourceSize.width,
                                videoHeight: permitBeforeRevoke.sourceSize.height
                            )
                            : nil
                    )
                    let cancelCommand = VerifiedInputCommand(
                        session: gesture.session,
                        geometryID: gesture.geometryID,
                        gestureID: gesture.gestureID,
                        sequence: sequence,
                        action: .touchCancel,
                        protocolPoint: gesture.lastProtocolPoint,
                        videoPixelPoint: fallbackPixel,
                        authorizationSequence: gesture.authorizationSequence,
                        binding: gesture.binding
                    )
                    try? transport.send(cancelCommand)
                }

                return items
            }
            return (afterPermit, droppedItems)
        }

        for item in dropped {
            item.completion?(.rejected(.queueDrained))
        }
        return updatedPermit
    }

    /// 撤销输入并清空队列（与临界区严格串行）。
    public func cancelAndDrain(
        endActiveGestureIfTrusted: Bool,
        sequence: UInt64 = UInt64.max
    ) {
        _ = revokePermitAndDrain(
            endActiveGestureIfTrusted: endActiveGestureIfTrusted,
            sequence: sequence,
            updatingPermit: { _ in }
        )
    }

    /// 等待当前异步队列上已经排队的任务全部完成（供测试与人工接管确认）。
    public func flush() {
        queue.sync {
            drainPendingLoop()
        }
    }

    private func drainPendingLoop() {
        while true {
            let next: PendingItem? = stateLock.withLock { state in
                if state.pending.isEmpty {
                    state.isScheduled = false
                    return nil
                }
                return state.pending.removeFirst()
            }
            guard let item = next else { return }
            let result = executeSingleIntent(item.intent)
            item.completion?(result)
        }
    }

    /// 两阶段执行：
    /// - Phase 1（锁外预检）：校验当前快照并触发可选测试屏障（不持有任何锁，严禁持锁等撤权）。
    /// - Phase 2（`permitBox` 临界区内）：最终校验 + 手势校验 + 同步写入传输层 + 提交手势状态。
    private func executeSingleIntent(_ intent: InputIntent) -> InputDispatchResult {
        // Phase 1: 锁外预检（若明显不满足前提直接快速失败；否则进入测试屏障前已释放锁）。
        let prePermit = permitBox.read()
        let preNow = clock.nowNanoseconds()
        if case .failure(let preFailure) = validatePermitAndCoordinates(intent: intent, permit: prePermit, now: preNow) {
            metricsLock.withLock {
                $0.rejectedCount &+= 1
                $0.lastRejectionReason = preFailure
            }
            if let hook = afterCriticalSectionHookLock.withLock({ $0 }) {
                hook(intent, .rejected(preFailure))
            }
            return .rejected(preFailure)
        }

        // 测试屏障点：已通过预检、尚未进入临界区，且不持有任何锁。
        if let hook = criticalSectionHookLock.withLock({ $0 }) {
            hook(intent)
        }

        // Phase 2: 最终校验与写入同处于 `permitBox` 同步临界区内，与撤权严格串行。
        let result: InputDispatchResult = permitBox.withCriticalSection { permit in
            let currentPermit = permit
            let now = clock.nowNanoseconds()
            let mapped: (protocolPoint: NormalizedPoint?, videoPixel: VideoPixelPoint?)
            switch validatePermitAndCoordinates(intent: intent, permit: currentPermit, now: now) {
            case .failure(let reason):
                clearActiveGestureIfMatchesLocked(intent.gestureID)
                return .rejected(reason)
            case .success(let coords):
                mapped = coords
            }

            return stateLock.withLock { state -> InputDispatchResult in
                // 手势生命周期校验（touchDown 固定目标、绑定、代次、几何、操作者及授权序号）。
                switch validateGestureTransitionLocked(intent: intent, permit: currentPermit, state: state) {
                case .failure(let reason):
                    return .rejected(reason)
                case .success:
                    break
                }

                guard let transport = state.transport, transport.isConnected else {
                    if intent.gestureID == nil || state.activeGesture?.gestureID == intent.gestureID {
                        state.activeGesture = nil
                    }
                    return .rejected(.transportDisconnected)
                }

                let resolvedProtocolPoint: NormalizedPoint?
                let resolvedVideoPixelPoint: VideoPixelPoint?
                if intent.action == .touchCancel {
                    resolvedProtocolPoint = mapped.protocolPoint ?? state.activeGesture?.lastProtocolPoint
                    resolvedVideoPixelPoint = mapped.videoPixel
                        ?? state.activeGesture?.lastVideoPixelPoint
                        ?? (currentPermit.sourceSize.isValid
                            ? VideoPixelPoint(
                                x: 0,
                                y: 0,
                                videoWidth: currentPermit.sourceSize.width,
                                videoHeight: currentPermit.sourceSize.height
                            )
                            : nil)
                } else {
                    resolvedProtocolPoint = mapped.protocolPoint
                    resolvedVideoPixelPoint = mapped.videoPixel
                }

                let command = VerifiedInputCommand(
                    session: intent.session,
                    geometryID: intent.geometryID,
                    gestureID: intent.gestureID,
                    sequence: intent.sequence,
                    action: intent.action,
                    protocolPoint: resolvedProtocolPoint,
                    videoPixelPoint: resolvedVideoPixelPoint,
                    authorizationSequence: currentPermit.authorizationSequence,
                    binding: currentPermit.activePresentation?.binding ?? intent.expectedBinding
                )

                do {
                    // 在同一临界区锁内同步写入传输层：发送完成后才释放锁，绝不出现校验后撤权仍写入的 TOCTOU。
                    try transport.send(command)
                    commitGestureTransitionLocked(
                        intent: intent,
                        permit: currentPermit,
                        protocolPoint: mapped.protocolPoint,
                        videoPixelPoint: mapped.videoPixel,
                        dispatchedAt: now,
                        state: &state
                    )
                    return .dispatched(sequence: intent.sequence)
                } catch {
                    if intent.gestureID == nil || state.activeGesture?.gestureID == intent.gestureID {
                        state.activeGesture = nil
                    }
                    return .rejected(.transportDisconnected)
                }
            }
        }

        switch result {
        case .dispatched:
            metricsLock.withLock { $0.dispatchedCount &+= 1 }
        case .rejected(let reason):
            metricsLock.withLock {
                $0.rejectedCount &+= 1
                $0.lastRejectionReason = reason
            }
        case .coalesced:
            break
        }

        if let hook = afterCriticalSectionHookLock.withLock({ $0 }) {
            hook(intent, result)
        }
        return result
    }

    private func validatePermitAndCoordinates(
        intent: InputIntent,
        permit: InputPermit,
        now: UInt64
    ) -> Result<(protocolPoint: NormalizedPoint?, videoPixel: VideoPixelPoint?), InputRejectionReason> {
        // 1. 仅投屏必须在操作分发层最先阻断，绝不泄漏任何输入。
        if permit.isViewOnly {
            let reason = permit.capabilities[intent.action.requiredCapability].reason ?? "仅投屏模式已阻断输入"
            return .failure(.viewOnlyBlocked(reason: reason))
        }

        // 2. 输入授权与单调授权序号校验（撤权后旧序号永不复用）。
        if permit.requiresExplicitAuthorization {
            guard permit.isInputAuthorized else {
                return .failure(.unauthorizedOrRevoked(expected: permit.authorizationSequence, actual: intent.authorizationSequence))
            }
            guard let intentAuth = intent.authorizationSequence, intentAuth == permit.authorizationSequence else {
                return .failure(.unauthorizedOrRevoked(expected: permit.authorizationSequence, actual: intent.authorizationSequence))
            }
        } else if let intentAuth = intent.authorizationSequence, intentAuth != permit.authorizationSequence {
            return .failure(.unauthorizedOrRevoked(expected: permit.authorizationSequence, actual: intentAuth))
        }

        // 3. 会话代次校验（核心防串控与过期输入丢弃）。
        guard intent.session == permit.session else {
            return .failure(.staleSession(expected: permit.session.generation, actual: intent.session.generation))
        }

        // 4. 视频就绪校验（视频丢失时暂停输入）。
        guard permit.videoReady else {
            return .failure(.videoNotReady)
        }

        // 5. 控制通道状态校验。
        guard permit.controlState.isReady else {
            let reason: String
            switch permit.controlState {
            case .disabled(let msg), .awaitingAuthorization(let msg), .awaitingBinding(let msg), .fault(let msg, _):
                reason = msg
            case .ready:
                reason = "控制不可用"
            }
            return .failure(.controlNotReady(reason: reason))
        }

        // 6. 同机绑定校验（含有效期复核）。
        if permit.bindingRequired {
            guard let proof = permit.bindingProof, proof.isValid(at: now) else {
                return .failure(.bindingMissingOrExpired)
            }
        }

        // 7. 操作者控制权校验。
        guard let activeOwner = permit.activeOwner, activeOwner.id == intent.owner.id else {
            return .failure(.ownerMismatch)
        }

        // 8. 单项能力独立校验。
        let capability = intent.action.requiredCapability
        let capabilityState = permit.capabilities[capability]
        guard capabilityState.isAvailable else {
            return .failure(.capabilityUnavailable(capability: capability, reason: capabilityState.reason ?? "当前能力不可用"))
        }

        // 9. 画面几何代次与方向校验。
        guard permit.geometryID != 0,
              permit.orientation.isKnown,
              permit.sourceSize.isValid,
              permit.activeCrop.isValid else {
            return .failure(.unknownGeometry)
        }
        guard intent.geometryID == permit.geometryID else {
            return .failure(.geometryMismatch(expected: permit.geometryID, actual: intent.geometryID))
        }

        // 10. 真实呈现凭据校验（限本窗本画布本次绑定，重绑/旋转/映射变化前冻结）。
        if permit.requiresPresentationEvidence {
            guard let expectedBinding = permit.expectedSurfaceBinding,
                  let presentation = permit.activePresentation,
                  presentation.binding == expectedBinding,
                  presentation.session == permit.session,
                  presentation.geometryID == permit.geometryID else {
                return .failure(.presentationPendingOrMismatch)
            }
            if let intentBinding = intent.expectedBinding, intentBinding != presentation.binding {
                return .failure(.presentationPendingOrMismatch)
            }
        } else if let intentBinding = intent.expectedBinding {
            guard let presentation = permit.activePresentation, presentation.binding == intentBinding else {
                return .failure(.presentationPendingOrMismatch)
            }
        }

        // 11. 坐标越界与方向变换校验。
        var mappedProtocolPoint: NormalizedPoint?
        var mappedVideoPixel: VideoPixelPoint?
        if let displayPoint = intent.action.normalizedPoint {
            guard displayPoint.isStrictlyInBounds else {
                return .failure(.outOfBounds)
            }
            guard let protocolPoint = CoordinateMapper.mapDisplayToProtocol(
                displayPoint: displayPoint,
                orientation: permit.orientation,
                activeCrop: permit.activeCrop
            ) else {
                return .failure(.unknownGeometry)
            }
            mappedProtocolPoint = protocolPoint
            mappedVideoPixel = CoordinateMapper.toVideoPixel(
                protocolPoint: protocolPoint,
                sourceSize: permit.sourceSize
            )
        }

        return .success((mappedProtocolPoint, mappedVideoPixel))
    }

    private func validateGestureTransitionLocked(
        intent: InputIntent,
        permit: InputPermit,
        state: QueueState
    ) -> Result<Void, InputRejectionReason> {
        switch intent.action {
        case .touchDown:
            guard intent.gestureID != nil else {
                return .failure(.gestureMismatch)
            }
            return .success(())
        case .touchMove, .touchUp, .touchCancel:
            guard let gestureID = intent.gestureID,
                  let active = state.activeGesture,
                  active.gestureID == gestureID,
                  active.session == permit.session,
                  active.geometryID == permit.geometryID,
                  active.owner.id == intent.owner.id,
                  active.authorizationSequence == permit.authorizationSequence else {
                return .failure(.gestureMismatch)
            }
            if let activeBinding = active.binding {
                let currentBinding = permit.activePresentation?.binding ?? intent.expectedBinding
                guard currentBinding == activeBinding else {
                    return .failure(.presentationPendingOrMismatch)
                }
            }
            return .success(())
        case .tap, .hold, .home, .back, .keyDown, .keyUp, .commitText:
            return .success(())
        }
    }

    private func commitGestureTransitionLocked(
        intent: InputIntent,
        permit: InputPermit,
        protocolPoint: NormalizedPoint?,
        videoPixelPoint: VideoPixelPoint?,
        dispatchedAt: UInt64,
        state: inout QueueState
    ) {
        state.lastDispatchedAtNanoseconds = dispatchedAt
        switch intent.action {
        case .touchDown:
            if let gestureID = intent.gestureID {
                state.activeGesture = ActiveGestureState(
                    gestureID: gestureID,
                    session: intent.session,
                    geometryID: intent.geometryID,
                    owner: intent.owner,
                    authorizationSequence: permit.authorizationSequence,
                    binding: permit.activePresentation?.binding ?? intent.expectedBinding,
                    lastProtocolPoint: protocolPoint,
                    lastVideoPixelPoint: videoPixelPoint
                )
            }
        case .touchMove:
            if var active = state.activeGesture, active.gestureID == intent.gestureID {
                if let protocolPoint { active.lastProtocolPoint = protocolPoint }
                if let videoPixelPoint { active.lastVideoPixelPoint = videoPixelPoint }
                state.activeGesture = active
            }
        case .touchUp, .touchCancel:
            if state.activeGesture?.gestureID == intent.gestureID {
                state.activeGesture = nil
            }
        default:
            break
        }
    }

    private func clearActiveGestureIfMatchesLocked(_ gestureID: UUID?) {
        stateLock.withLock { state in
            if gestureID == nil || state.activeGesture?.gestureID == gestureID {
                state.activeGesture = nil
            }
        }
    }
}
