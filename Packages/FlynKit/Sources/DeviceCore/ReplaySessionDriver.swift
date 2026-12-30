import Foundation
import os

/// 本地回放设备的触控回显记录，用于界面绘制实时点击反馈与坐标对照。
public struct ReplayTouchEcho: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let sequence: UInt64
    public let protocolPoint: NormalizedPoint
    public let videoPixel: VideoPixelPoint
    public let timestampNanoseconds: UInt64
    public let label: String

    public init(
        id: UUID = UUID(),
        sequence: UInt64,
        protocolPoint: NormalizedPoint,
        videoPixel: VideoPixelPoint,
        timestampNanoseconds: UInt64,
        label: String
    ) {
        self.id = id
        self.sequence = sequence
        self.protocolPoint = protocolPoint
        self.videoPixel = videoPixel
        self.timestampNanoseconds = timestampNanoseconds
        self.label = label
    }
}

/// 不可重绑定的本地回放控制连接（供离线工作区与确定性验证使用）。
///
/// 特点：
/// - 单次有效，`close()` 后永久关闭不可重开；
/// - `write(_:capability:)` 必须先通过 `capability.authorizeSingleWrite(on: self, payload: payload)` 原子核验实例归属、负载与一次性作用域，
///   彻底杜绝外部模块截留/重放写入凭据绕过状态机或锁屏门禁；
/// - 公开 `onCommittedRecord` 观察回调一律派发到专用异步串行队列执行，绝不在权威状态机持锁栈内同步调用外部回调；
/// - 对外仅暴露只读 `committedRecords: [InputDispatchRecord]` 及回显统计，不可被调用方拿来旁路重放。
public final class ReplayControlConnection: ControlConnection, @unchecked Sendable {
    private struct State {
        var open: Bool
        var nextWriteOutcome: ControlWriteOutcome = .committed
        var writeAttemptCount: Int = 0
        var committedRecords: [InputDispatchRecord] = []
        var echoes: [ReplayTouchEcho] = []
        var homePressCount: Int = 0
        var activeColorIndex: Int = 0
    }

    public let connectionID: UUID
    private let lock: OSAllocatedUnfairLock<State>
    private let clock: any MonotonicClock
    private let observerQueue: DispatchQueue
    private let onCommittedRecord: (@Sendable (InputDispatchRecord) -> Void)?

    public init(
        connectionID: UUID = UUID(),
        initiallyOpen: Bool = true,
        clock: any MonotonicClock = SystemMonotonicClock(),
        onCommittedRecord: (@Sendable (InputDispatchRecord) -> Void)? = nil
    ) {
        self.connectionID = connectionID
        self.lock = OSAllocatedUnfairLock(initialState: State(open: initiallyOpen))
        self.clock = clock
        self.observerQueue = DispatchQueue(
            label: "com.flyn.replay.observer.\(connectionID.uuidString)",
            qos: .utility
        )
        self.onCommittedRecord = onCommittedRecord
    }

    public var isOpen: Bool {
        lock.withLock { $0.open }
    }

    /// 供离线故障注入测试配置下一次写入返回 `.notSent` 或 `.deliveryUnknown`（一次性消费，自动复位为 `.committed`）。
    public func setNextWriteOutcome(_ outcome: ControlWriteOutcome) {
        lock.withLock { $0.nextWriteOutcome = outcome }
    }

    public func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome {
        // 先验证一次性作用域凭据（连接对象实例 ===、精确负载与未消耗/未过期），封死外部重放与跨连接伪造。
        guard capability.authorizeSingleWrite(on: self, payload: payload) else {
            return .notSent(reason: "写入能力凭据无效、已过期、已消费或与连接/负载不匹配")
        }

        let now = clock.nowNanoseconds()
        let result: (outcome: ControlWriteOutcome, committedRecord: InputDispatchRecord?) = lock.withLock { state in
            guard state.open else {
                return (.notSent(reason: "回放控制连接已关闭"), nil)
            }
            state.writeAttemptCount += 1
            let outcome = state.nextWriteOutcome
            state.nextWriteOutcome = .committed
            guard case .committed = outcome else {
                return (outcome, nil)
            }

            let record = InputDispatchRecord(
                commitSequence: capability.commitSequenceCandidate,
                permitTokenID: capability.permitTokenID,
                intentID: capability.intentID,
                connectionID: connectionID,
                payload: payload,
                committedAtNanoseconds: now
            )
            state.committedRecords.append(record)
            if let point = payload.protocolPoint, let pixel = payload.videoPixelPoint {
                let label: String
                switch payload.action {
                case .tap: label = "点按"
                case .touchDown: label = "按下"
                case .touchMove: label = "拖动"
                case .touchUp: label = "抬起"
                case .hold: label = "长按"
                default: label = "触控"
                }
                state.echoes.append(
                    ReplayTouchEcho(
                        sequence: payload.sequence,
                        protocolPoint: point,
                        videoPixel: pixel,
                        timestampNanoseconds: now,
                        label: label
                    )
                )
                if state.echoes.count > 12 {
                    state.echoes.removeFirst(state.echoes.count - 12)
                }
                if case .tap = payload.action {
                    state.activeColorIndex = (state.activeColorIndex + 1) % 6
                } else if case .touchDown = payload.action {
                    state.activeColorIndex = (state.activeColorIndex + 1) % 6
                }
            } else if case .home = payload.action {
                state.homePressCount += 1
                state.activeColorIndex = (state.activeColorIndex + 1) % 6
            } else if case .back = payload.action {
                state.activeColorIndex = (state.activeColorIndex + 1) % 6
            }
            return (.committed, record)
        }
        if let record = result.committedRecord, let callback = onCommittedRecord {
            // 严禁在权威锁持锁栈内同步执行外部观察者回调（防死锁/重入）。
            observerQueue.async {
                callback(record)
            }
        }
        return result.outcome
    }

    public func close() {
        lock.withLock { $0.open = false }
    }

    public var writeAttemptCount: Int {
        lock.withLock { $0.writeAttemptCount }
    }

    public var committedRecords: [InputDispatchRecord] {
        lock.withLock { $0.committedRecords }
    }

    public var recentEchoes: [ReplayTouchEcho] {
        lock.withLock { $0.echoes }
    }

    public var activeColorIndex: Int {
        lock.withLock { $0.activeColorIndex }
    }

    public var homePressCount: Int {
        lock.withLock { $0.homePressCount }
    }
}
