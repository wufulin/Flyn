import Foundation
import os

// MARK: - PR 2 兼容垫片类型（仅供未迁移的双平台桥接与旧测试使用，PR 3b 彻底移除）

/// 已通过临界区校验、准备交给旧同步传输层的输入命令（PR 2 兼容垫片，PR 3b 彻底移除）。
@available(*, deprecated, message: "PR 3b 将移除；请迁移至纯值 InputCommandPayload 与不可重绑定 ControlConnection")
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

/// 旧同步输入传输接口（PR 2 兼容垫片，PR 3b 彻底移除）。
@available(*, deprecated, message: "PR 3b 将移除；请实现不可重绑定的 ControlConnection")
public protocol SynchronousInputTransport: AnyObject, Sendable {
    var isConnected: Bool { get }
    func send(_ command: VerifiedInputCommand) throws
}

/// PR 2 过渡期将旧 `SynchronousInputTransport` 包装为单次不可重绑定 `ControlConnection` 的内部适配器（PR 3b 移除）。
@available(*, deprecated, message: "PR 3b 随 SynchronousInputTransport 一并移除")
internal final class LegacyTransportControlConnectionAdapter: ControlConnection, @unchecked Sendable {
    let connectionID: UUID
    private let transport: any SynchronousInputTransport
    private let closedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    init(connectionID: UUID = UUID(), transport: any SynchronousInputTransport) {
        self.connectionID = connectionID
        self.transport = transport
    }

    var isOpen: Bool {
        if closedLock.withLock({ $0 }) {
            return false
        }
        // R3 P0-4：一旦观测到底层旧传输断开，立即永久锁闭本适配器，遵循 INV-7 单调关闭不可重开语义。
        if !transport.isConnected {
            closedLock.withLock { $0 = true }
            return false
        }
        return true
    }

    func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome {
        guard isOpen else {
            return .notSent(reason: "旧控制传输已断开或已关闭")
        }
        guard capability.authorizeSingleWrite(on: self, payload: payload) else {
            return .notSent(reason: "写入凭据归属、负载不匹配或已过期/已使用")
        }
        let legacyCommand = VerifiedInputCommand(
            session: payload.session,
            geometryID: payload.geometryID,
            gestureID: payload.gestureID,
            sequence: payload.sequence,
            action: payload.action,
            protocolPoint: payload.protocolPoint,
            videoPixelPoint: payload.videoPixelPoint,
            authorizationSequence: payload.authorizationSequence,
            binding: payload.binding
        )
        do {
            try transport.send(legacyCommand)
            return .committed
        } catch {
            return .notSent(reason: error.localizedDescription)
        }
    }

    func close() {
        closedLock.withLock { $0 = true }
    }
}

/// PR 2 过渡期未传旧传输层时的占位连接：绝不允许任何实际发送（`write` 恒返回 `.notSent` 并关闭），PR 3b 移除。
@available(*, deprecated, message: "PR 3b 随旧构造器与旧兼容垫片一并移除")
internal final class LegacyNoTransportPlaceholderConnection: ControlConnection, @unchecked Sendable {
    let connectionID: UUID = UUID()
    private let closedLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    var isOpen: Bool {
        !closedLock.withLock { $0 }
    }

    func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome {
        closedLock.withLock { $0 = true }
        return .notSent(reason: "未绑定控制连接")
    }

    func close() {
        closedLock.withLock { $0 = true }
    }
}

/// 旧版原子输入许可容器的极薄投影垫片（PR 2 不再持有权威副本，直接实时投影 `DevicePermitStateMachine`；PR 3b 彻底移除）。
@available(*, deprecated, message: "PR 3b 将移除；请改用 DevicePermitStateMachine")
public final class AtomicInputPermitBox: Sendable {
    private let stateMachine: DevicePermitStateMachine?
    private let standaloneLock: OSAllocatedUnfairLock<InputPermit>?

    public init(initialPermit: InputPermit) {
        self.stateMachine = nil
        self.standaloneLock = OSAllocatedUnfairLock(initialState: initialPermit)
    }

    internal init(stateMachine: DevicePermitStateMachine) {
        self.stateMachine = stateMachine
        self.standaloneLock = nil
    }

    public func read() -> InputPermit {
        if let stateMachine {
            return Self.projectPermit(from: stateMachine.snapshot())
        }
        return standaloneLock!.withLock { $0 }
    }

    public func replace(_ permit: InputPermit) {
        if let stateMachine {
            applyLegacyDelta(to: stateMachine, target: permit)
            return
        }
        standaloneLock?.withLock { $0 = permit }
    }

    @discardableResult
    public func update(_ transform: @Sendable (inout InputPermit) -> Void) -> InputPermit {
        if let stateMachine {
            let before = Self.projectPermit(from: stateMachine.snapshot())
            var next = before
            transform(&next)
            applyLegacyDelta(to: stateMachine, target: next)
            return Self.projectPermit(from: stateMachine.snapshot())
        }
        return standaloneLock!.withLock { permit in
            transform(&permit)
            return permit
        }
    }

    public func withCriticalSection<T>(_ body: (inout InputPermit) -> T) -> T {
        if let stateMachine {
            let before = Self.projectPermit(from: stateMachine.snapshot())
            var next = before
            let result = body(&next)
            if next != before {
                applyLegacyDelta(to: stateMachine, target: next)
            }
            return result
        }
        return standaloneLock!.withLockUnchecked { permit in
            body(&permit)
        }
    }

    internal static func projectPermit(from snap: PermitStateSnapshot) -> InputPermit {
        InputPermit(
            session: snap.session,
            platform: snap.platform,
            isViewOnly: snap.isViewOnly,
            videoReady: snap.videoReady && !snap.videoInputFrozen && !snap.requiresFreshFrameForControl,
            controlState: snap.controlState,
            geometryID: snap.geometryID,
            sourceSize: snap.latestFrame?.sourceSize ?? PixelSize(width: 0, height: 0),
            orientation: snap.latestFrame?.orientation ?? .unknown,
            activeCrop: snap.latestFrame?.activeCrop ?? .full,
            capabilities: snap.capabilities,
            bindingRequired: snap.bindingRequired,
            bindingProof: snap.bindingProof,
            activeOwner: snap.activeOwner,
            requiresExplicitAuthorization: snap.authorizationPolicy == .explicitGrantRequired,
            isInputAuthorized: snap.isInputAuthorized,
            authorizationSequence: snap.authorizationSequence,
            requiresPresentationEvidence: snap.requiresPresentationEvidence,
            expectedSurfaceBinding: snap.expectedSurfaceBinding,
            activePresentation: snap.activePresentation
        )
    }

    private func applyLegacyDelta(to stateMachine: DevicePermitStateMachine, target: InputPermit) {
        let before = Self.projectPermit(from: stateMachine.snapshot())
        if target.session.generation > before.session.generation {
            stateMachine.bumpGenerationForLegacyPermitBoxShim()
        } else if before.videoReady && !target.videoReady && !before.isViewOnly {
            stateMachine.freezeVideoInputForGeometryTransition(allowTrustedCancel: false)
        } else if before.isInputAuthorized && !target.isInputAuthorized {
            _ = stateMachine.revokeAuthorization(allowTrustedCancel: false, reason: "旧 permitBox 兼容撤权")
        }
    }
}

// MARK: - 串行输入执行器（基于单一权威 DevicePermitStateMachine + 一次性许可令牌）

/// 输入执行器分发审计计数（用于在离线回归中严格区分“未到达分发层”、“已提交”、“结果未知”与“被拒绝”）。
public struct InputExecutorMetrics: Sendable, Equatable {
    public var dispatchedCount: UInt64 = 0
    public var rejectedCount: UInt64 = 0
    public var deliveryUnknownCount: UInt64 = 0
    public var lastRejectionReason: InputRejectionReason? = nil

    public init(
        dispatchedCount: UInt64 = 0,
        rejectedCount: UInt64 = 0,
        deliveryUnknownCount: UInt64 = 0,
        lastRejectionReason: InputRejectionReason? = nil
    ) {
        self.dispatchedCount = dispatchedCount
        self.rejectedCount = rejectedCount
        self.deliveryUnknownCount = deliveryUnknownCount
        self.lastRejectionReason = lastRejectionReason
    }
}

/// PR 2 过渡期废弃旧版 `InputIntent(session:...)` 一次性入口归属表（PR 3b 随旧兼容垫片一并移除）：
/// 同一旧版 `intentID` 首次进入任意旧兼容执行器时即永久钉死 `(stateMachineInstanceID, connectionEpoch, authorizationSequence)`，
/// 彻底禁止在重建同设备旧实例间或撤权重新授权后重放同一旧意图（R3 P0-3）。
private final class LegacyIntentEntryRegistry: @unchecked Sendable {
    struct Binding: Sendable, Equatable {
        let stateMachineInstanceID: UUID
        let connectionEpoch: UInt64
        let authorizationSequence: UInt64
    }

    private struct Storage {
        static let capacity = 65_536
        var bindings: [UUID: Binding] = [:]
        var ring: [UUID] = []
        var head: Int = 0
    }

    static let shared = LegacyIntentEntryRegistry()
    private let lock = OSAllocatedUnfairLock(initialState: Storage())

    func bindOrLookup(intentID: UUID, firstBinding: Binding) -> Binding {
        lock.withLock { storage in
            if let existing = storage.bindings[intentID] {
                return existing
            }
            storage.bindings[intentID] = firstBinding
            if storage.ring.count < Storage.capacity {
                storage.ring.append(intentID)
            } else {
                let evicted = storage.ring[storage.head]
                storage.bindings.removeValue(forKey: evicted)
                storage.ring[storage.head] = intentID
                storage.head = (storage.head + 1) % Storage.capacity
            }
            return firstBinding
        }
    }
}

/// 每台设备独立的串行输入执行器（ADR 0006 / 单一权威许可内核）。
///
/// 关键不变量：
/// 1. 本执行器不持有任何输入许可副本、连接实例或活跃手势副本，全部委托至唯一权威 `permitStateMachine`；
/// 2. 每次执行严格经历「Phase 1 签发一次性许可令牌 → 锁外可选测试屏障 → Phase 2 Burn-Before-Verify 原子消费写入」；
/// 3. 开始（`touchDown`）与结束（`touchUp` / `touchCancel`）永不丢弃；仅合并同一手势尚未出队的中间 `touchMove`；
/// 4. `queueLock` 仅保护待处理队列，绝不嵌套在 `permitStateMachine` 锁内，也绝不在持锁期间调用完成回调。
public final class DeviceInputExecutor: @unchecked Sendable {
    private struct PendingItem {
        let intent: InputIntent
        let completion: (@Sendable (InputDispatchResult) -> Void)?
    }

    private struct QueueState {
        var pending: [PendingItem] = []
        var isScheduled: Bool = false
    }

    public let deviceID: UUID
    public let permitStateMachine: DevicePermitStateMachine

    @available(*, deprecated, message: "PR 3b 将移除；请改用 permitStateMachine")
    public let permitBox: AtomicInputPermitBox

    private let clock: any MonotonicClock
    private let allowsLegacyIntentResolution: Bool
    private let onLegacyTransportReplaced: (@Sendable () -> Void)?
    private let onPermitStateFaultOrTransition: (@Sendable () -> Void)?
    private let queue: DispatchQueue
    private let queueLock: OSAllocatedUnfairLock<QueueState>
    private let metricsLock: OSAllocatedUnfairLock<InputExecutorMetrics>

    /// 供测试在「一次性令牌签发后、进入原子消费临界区前」插入同步屏障的钩子（调用时不持有任何锁，生产保持 nil）。
    private let criticalSectionHookLock: OSAllocatedUnfairLock<(@Sendable (InputIntent) -> Void)?>
    /// 供测试在「原子消费临界区释放后」观测分发结果的钩子（生产保持 nil）。
    private let afterCriticalSectionHookLock: OSAllocatedUnfairLock<(@Sendable (InputIntent, InputDispatchResult) -> Void)?>

    public init(
        deviceID: UUID,
        permitStateMachine: DevicePermitStateMachine,
        clock: any MonotonicClock = SystemMonotonicClock()
    ) {
        self.deviceID = deviceID
        self.permitStateMachine = permitStateMachine
        self.permitBox = AtomicInputPermitBox(stateMachine: permitStateMachine)
        self.clock = clock
        self.allowsLegacyIntentResolution = false
        self.onLegacyTransportReplaced = nil
        self.onPermitStateFaultOrTransition = nil
        self.queue = DispatchQueue(
            label: "com.flyn.device.input.\(deviceID.uuidString)",
            qos: .userInteractive
        )
        self.queueLock = OSAllocatedUnfairLock(initialState: QueueState())
        self.metricsLock = OSAllocatedUnfairLock(initialState: InputExecutorMetrics())
        self.criticalSectionHookLock = OSAllocatedUnfairLock(initialState: nil)
        self.afterCriticalSectionHookLock = OSAllocatedUnfairLock(initialState: nil)
    }

    internal init(
        deviceID: UUID,
        permitStateMachine: DevicePermitStateMachine,
        clock: any MonotonicClock = SystemMonotonicClock(),
        allowsLegacyIntentResolution: Bool,
        onLegacyTransportReplaced: (@Sendable () -> Void)? = nil,
        onPermitStateFaultOrTransition: (@Sendable () -> Void)? = nil
    ) {
        self.deviceID = deviceID
        self.permitStateMachine = permitStateMachine
        self.permitBox = AtomicInputPermitBox(stateMachine: permitStateMachine)
        self.clock = clock
        self.allowsLegacyIntentResolution = allowsLegacyIntentResolution
        self.onLegacyTransportReplaced = onLegacyTransportReplaced
        self.onPermitStateFaultOrTransition = onPermitStateFaultOrTransition
        self.queue = DispatchQueue(
            label: "com.flyn.device.input.\(deviceID.uuidString)",
            qos: .userInteractive
        )
        self.queueLock = OSAllocatedUnfairLock(initialState: QueueState())
        self.metricsLock = OSAllocatedUnfairLock(initialState: InputExecutorMetrics())
        self.criticalSectionHookLock = OSAllocatedUnfairLock(initialState: nil)
        self.afterCriticalSectionHookLock = OSAllocatedUnfairLock(initialState: nil)
    }

    @available(*, deprecated, message: "PR 3b 将移除；请使用 init(deviceID:permitStateMachine:clock:)")
    public convenience init(
        deviceID: UUID,
        permitBox: AtomicInputPermitBox,
        clock: any MonotonicClock = SystemMonotonicClock(),
        transport: (any SynchronousInputTransport)? = nil
    ) {
        let initial = permitBox.read()
        let config = DevicePermitStateMachine.Configuration(
            deviceID: deviceID,
            platform: initial.platform,
            initialOwner: initial.activeOwner,
            isViewOnly: initial.isViewOnly,
            authorizationPolicy: initial.requiresExplicitAuthorization ? .explicitGrantRequired : .authorizedUntilRevoked,
            bindingRequired: initial.bindingRequired,
            requiresPresentationEvidence: initial.requiresPresentationEvidence,
            initialCapabilities: initial.capabilities,
            initialScreenLockState: .unlocked
        )
        let connection: (any ControlConnection)? = transport.map { LegacyTransportControlConnectionAdapter(transport: $0) }
        let machine = DevicePermitStateMachine(configuration: config, clock: clock, initialConnection: connection)
        self.init(
            deviceID: deviceID,
            permitStateMachine: machine,
            clock: clock,
            allowsLegacyIntentResolution: true
        )
    }

    @available(*, deprecated, message: "PR 3b 将移除；请通过 DeviceSession.attachControlConnection / detachControlConnection 切换不可重绑定连接")
    public func setTransport(_ transport: (any SynchronousInputTransport)?) {
        // 规范模式严禁借废弃旧入口切换传输或创建兼容连接（P0-1 模式隔离）。
        guard allowsLegacyIntentResolution else { return }
        onLegacyTransportReplaced?()
        if let transport, transport.isConnected {
            _ = permitStateMachine.attachLegacyCompatibilityConnection(
                LegacyTransportControlConnectionAdapter(transport: transport),
                preserveFreshFrame: true
            )
        } else {
            _ = permitStateMachine.detachControlConnection(allowTrustedCancel: false, reason: "旧传输已置空或断开")
        }
        onPermitStateFaultOrTransition?()
    }

    public func setBeforeCriticalSectionCheckHook(_ hook: (@Sendable (InputIntent) -> Void)?) {
        criticalSectionHookLock.withLock { $0 = hook }
    }

    public func setAfterCriticalSectionHook(_ hook: (@Sendable (InputIntent, InputDispatchResult) -> Void)?) {
        afterCriticalSectionHookLock.withLock { $0 = hook }
    }

    public var hasActiveGesture: Bool {
        permitStateMachine.hasActiveGesture
    }

    public var lastInputDispatchedAtNanoseconds: UInt64? {
        permitStateMachine.lastDispatchedAtNanoseconds
    }

    public var pendingCount: Int {
        queueLock.withLock { $0.pending.count }
    }

    public var metrics: InputExecutorMetrics {
        metricsLock.withLock { $0 }
    }

    /// 无画面时没有可映射的坐标：只记录拒绝，不签发可能在首帧到达后获准的令牌。
    func rejectUnmappedPointer() -> InputDispatchResult {
        let snap = permitStateMachine.snapshot()
        let reason: InputRejectionReason
        if snap.isViewOnly {
            reason = .viewOnlyBlocked(reason: "仅投屏模式已阻断输入")
        } else if !snap.screenLockState.allowsRegularInput {
            reason = .screenLocked(state: snap.screenLockState)
        } else {
            reason = .videoNotReady
        }
        metricsLock.withLock {
            $0.rejectedCount &+= 1
            $0.lastRejectionReason = reason
        }
        return .rejected(reason)
    }

    /// 异步入队发送输入，仅合并紧邻队尾、同一完整上下文且同一手势的连续 `touchMove`，绝不跨越 `touchUp`/`touchCancel`/`touchDown` 重排。
    public func enqueue(
        _ intent: InputIntent,
        completion: (@Sendable (InputDispatchResult) -> Void)? = nil
    ) {
        let resolvedIntent = resolveIntentAtEntry(intent)
        let (replacedItem, shouldSchedule): (PendingItem?, Bool) = queueLock.withLock { state in
            var replaced: PendingItem?
            var schedule = false
            if resolvedIntent.action.isCoalesceableMove,
               let gestureID = resolvedIntent.gestureID,
               let last = state.pending.last,
               last.intent.action.isCoalesceableMove,
               last.intent.gestureID == gestureID,
               last.intent.context == resolvedIntent.context {
                replaced = last
                state.pending[state.pending.count - 1] = PendingItem(intent: resolvedIntent, completion: completion)
            } else {
                state.pending.append(PendingItem(intent: resolvedIntent, completion: completion))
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

    /// 同步直接执行一次输入（Phase 1 签发令牌 → 锁外钩子 → Phase 2 Burn-Before-Verify 原子提交）。
    @discardableResult
    public func dispatchSynchronously(_ intent: InputIntent) -> InputDispatchResult {
        executeSingleIntent(resolveIntentAtEntry(intent))
    }

    /// 同步清空待执行队列，并在锁外向全部被丢弃项回调 `.rejected(.queueDrained)`。
    public func drainPendingQueue() {
        let dropped: [PendingItem] = queueLock.withLock { state in
            let items = state.pending
            state.pending.removeAll(keepingCapacity: false)
            return items
        }
        for item in dropped {
            item.completion?(.rejected(.queueDrained))
        }
    }

    /// 仅清空待执行队列中属于指定 `gestureID` 的未发送项（不误伤同设备其他手势或非手势操作）。
    public func drainPendingQueue(matchingGestureID gestureID: UUID) {
        let dropped: [PendingItem] = queueLock.withLock { state in
            var removed: [PendingItem] = []
            state.pending.removeAll { item in
                if item.intent.gestureID == gestureID {
                    removed.append(item)
                    return true
                }
                return false
            }
            return removed
        }
        for item in dropped {
            item.completion?(.rejected(.queueDrained))
        }
    }

    /// 仅供 PR 2 过渡期 `ScrcpySessionDriver` 流中旋转冻结兼容调用（PR 3a 改为 `freezeVideoInputForGeometryTransition`，PR 3b 删除本方法）。
    @available(*, deprecated, message: "PR 3b 将移除；请改用 DeviceSession.freezeVideoInputForGeometryTransition 或权威状态机方法")
    @discardableResult
    public func revokePermitAndDrain(
        endActiveGestureIfTrusted: Bool,
        sequence: UInt64 = UInt64.max,
        updatingPermit permitTransform: (inout InputPermit) -> Void
    ) -> InputPermit {
        let revBefore = permitStateMachine.snapshot().stateRevision
        let before = AtomicInputPermitBox.projectPermit(from: permitStateMachine.snapshot())
        var next = before
        permitTransform(&next)

        if !before.isViewOnly && before.videoReady && !next.videoReady && next.session == before.session {
            permitStateMachine.freezeVideoInputForGeometryTransition(allowTrustedCancel: endActiveGestureIfTrusted)
        } else if next.session.generation > before.session.generation {
            permitStateMachine.cancelActiveGesture(channelTrusted: endActiveGestureIfTrusted, sequence: sequence)
            permitStateMachine.bumpGenerationForLegacyPermitBoxShim()
        } else if before.isInputAuthorized && !next.isInputAuthorized {
            _ = permitStateMachine.revokeAuthorization(
                allowTrustedCancel: endActiveGestureIfTrusted,
                reason: "旧 revokePermitAndDrain 兼容撤权"
            )
        } else {
            permitStateMachine.cancelActiveGesture(channelTrusted: endActiveGestureIfTrusted, sequence: sequence)
        }

        drainPendingQueue()
        let after = permitStateMachine.snapshot()
        if after.stateRevision != revBefore {
            onPermitStateFaultOrTransition?()
        }
        return AtomicInputPermitBox.projectPermit(from: after)
    }

    /// 取消当前活跃手势并清空队列（与权威许可状态机严格串行）；若取消过程触发状态变更或连接故障则同步广播快照。
    public func cancelAndDrain(
        endActiveGestureIfTrusted: Bool,
        sequence: UInt64 = UInt64.max
    ) {
        let revBefore = permitStateMachine.snapshot().stateRevision
        permitStateMachine.cancelActiveGesture(
            channelTrusted: endActiveGestureIfTrusted,
            sequence: sequence
        )
        drainPendingQueue()
        if permitStateMachine.snapshot().stateRevision != revBefore {
            onPermitStateFaultOrTransition?()
        }
    }

    /// 仅当权威状态机当前活跃手势严格匹配指定 `gestureID` 时安全取消该手势，避免误伤其他路由器的新活跃手势（R3 P1-2）；
    /// 若取消期间触发写入故障或状态变更，同步清队并通知快照广播器（R3 P2-1）。
    public func cancelGestureIfMatchesAndDrain(
        gestureID: UUID,
        endActiveGestureIfTrusted: Bool,
        sequence: UInt64 = UInt64.max
    ) {
        let revBefore = permitStateMachine.snapshot().stateRevision
        permitStateMachine.cancelActiveGestureIfMatches(
            gestureID: gestureID,
            channelTrusted: endActiveGestureIfTrusted,
            sequence: sequence
        )
        drainPendingQueue(matchingGestureID: gestureID)
        let after = permitStateMachine.snapshot()
        if after.stateRevision != revBefore {
            if !after.controlReady || after.activeConnectionID == nil {
                drainPendingQueue()
            }
            onPermitStateFaultOrTransition?()
        }
    }

    /// 等待当前异步队列上已经排队的任务全部完成（供测试与人工接管确认）。
    public func flush() {
        queue.sync {
            drainPendingLoop()
        }
    }

    private func drainPendingLoop() {
        while true {
            let next: PendingItem? = queueLock.withLock { state in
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

    /// 仅对通过旧兼容 `DeviceSession`（`allowsLegacyIntentResolution == true`）且经旧 `InputIntent.init` 构造的意图
    /// 在首次进入时一次性钉死 `(stateMachineInstanceID, connectionEpoch, authorizationSequence)`；
    /// 同一旧 `intentID` 再次进入任意旧实例或在撤权重授权后重放时沿用首次钉死归属，绝不重签放行（R3 P0-3）。
    private func resolveIntentAtEntry(_ intent: InputIntent) -> InputIntent {
        guard allowsLegacyIntentResolution,
              !intent.hasExplicitConnectionEpoch || !intent.hasExplicitAuthorizationSequence else {
            return intent
        }
        let snap = permitStateMachine.snapshot()
        let fallbackAuth: UInt64 = (snap.authorizationPolicy == .authorizedUntilRevoked)
            ? snap.authorizationSequence
            : 0
        let pinned = LegacyIntentEntryRegistry.shared.bindOrLookup(
            intentID: intent.intentID,
            firstBinding: LegacyIntentEntryRegistry.Binding(
                stateMachineInstanceID: snap.stateMachineInstanceID,
                connectionEpoch: snap.connectionEpoch,
                authorizationSequence: fallbackAuth
            )
        )
        return intent.withResolvedLegacyContext(
            stateMachineInstanceID: pinned.stateMachineInstanceID,
            connectionEpoch: pinned.connectionEpoch,
            authorizationSequence: pinned.authorizationSequence
        )
    }

    /// 两阶段执行：
    /// - Phase 1：`permitStateMachine.issuePermitToken` 在权威单锁内校验资格并签发一次性令牌，随后释放锁；
    /// - 钩子点：在零持锁状态下触发测试屏障（并发撤权/换连接/锁屏可在此精确竞态）；
    /// - Phase 2：`permitStateMachine.consumeAndCommit` 在权威单锁内执行 Burn-Before-Verify 终检并同步写入连接。
    private func executeSingleIntent(_ intent: InputIntent) -> InputDispatchResult {
        // Phase 1：签发一次性许可令牌（权威锁内校验与去重，失败直接快返；若检测到死链故障则立即清队并广播）。
        let preIssueSnap = permitStateMachine.snapshot()
        let token: InputPermitToken
        switch permitStateMachine.issuePermitToken(for: intent) {
        case .failure(let rejection):
            metricsLock.withLock {
                $0.rejectedCount &+= 1
                $0.lastRejectionReason = rejection
            }
            let postIssueSnap = permitStateMachine.snapshot()
            if postIssueSnap.stateRevision != preIssueSnap.stateRevision
                && (!postIssueSnap.controlReady || postIssueSnap.activeConnectionID == nil) {
                drainPendingQueue()
                onPermitStateFaultOrTransition?()
            }
            let result = InputDispatchResult.rejected(rejection)
            if let hook = afterCriticalSectionHookLock.withLock({ $0 }) {
                hook(intent, result)
            }
            return result
        case .success(let issued):
            token = issued
        }

        // 测试屏障点：令牌已签发、尚未进入消费临界区，且当前不持有任何锁。
        if let hook = criticalSectionHookLock.withLock({ $0 }) {
            hook(intent)
        }

        // Phase 2：Burn-Before-Verify 一次性消费并同步写入不可重绑定控制连接。
        let wasControlReady = permitStateMachine.snapshot().controlReady
        let commitResult = permitStateMachine.consumeAndCommit(token)
        let result = commitResult.asDispatchResult

        var shouldNotifyFaultTransition = false
        switch result {
        case .dispatched:
            metricsLock.withLock { $0.dispatchedCount &+= 1 }
        case .rejected(let reason):
            metricsLock.withLock {
                $0.rejectedCount &+= 1
                $0.lastRejectionReason = reason
            }
            if case .transportDisconnected = reason {
                shouldNotifyFaultTransition = true
            } else if wasControlReady && !permitStateMachine.snapshot().controlReady {
                shouldNotifyFaultTransition = true
            }
        case .deliveryUnknown:
            metricsLock.withLock { $0.deliveryUnknownCount &+= 1 }
            shouldNotifyFaultTransition = true
        case .coalesced:
            break
        }

        if shouldNotifyFaultTransition {
            drainPendingQueue()
            onPermitStateFaultOrTransition?()
        }

        if let hook = afterCriticalSectionHookLock.withLock({ $0 }) {
            hook(intent, result)
        }
        return result
    }
}
