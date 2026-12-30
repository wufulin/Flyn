import Foundation
import os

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

    private let clock: any MonotonicClock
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
        self.clock = clock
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
        onPermitStateFaultOrTransition: (@Sendable () -> Void)? = nil
    ) {
        self.deviceID = deviceID
        self.permitStateMachine = permitStateMachine
        self.clock = clock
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
        let (replacedItem, shouldSchedule): (PendingItem?, Bool) = queueLock.withLock { state in
            var replaced: PendingItem?
            var schedule = false
            if intent.action.isCoalesceableMove,
               let gestureID = intent.gestureID,
               let last = state.pending.last,
               last.intent.action.isCoalesceableMove,
               last.intent.gestureID == gestureID,
               last.intent.context == intent.context {
                replaced = last
                state.pending[state.pending.count - 1] = PendingItem(intent: intent, completion: completion)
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

    /// 同步直接执行一次输入（Phase 1 签发令牌 → 锁外钩子 → Phase 2 Burn-Before-Verify 原子提交）。
    @discardableResult
    public func dispatchSynchronously(_ intent: InputIntent) -> InputDispatchResult {
        executeSingleIntent(intent)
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
