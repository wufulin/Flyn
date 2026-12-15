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

/// 供本地回放与离线测试使用的同步输入传输层：记录收到的全部已校验命令并触发回显。
public final class ReplayInputTransport: SynchronousInputTransport, @unchecked Sendable {
    private struct State {
        var connected: Bool
        var receivedCommands: [VerifiedInputCommand] = []
        var echoes: [ReplayTouchEcho] = []
        var homePressCount: Int = 0
        var activeColorIndex: Int = 0
    }

    private let lock: OSAllocatedUnfairLock<State>
    private let clock: any MonotonicClock
    private let onCommand: (@Sendable (VerifiedInputCommand) -> Void)?

    public init(
        connected: Bool = true,
        clock: any MonotonicClock = SystemMonotonicClock(),
        onCommand: (@Sendable (VerifiedInputCommand) -> Void)? = nil
    ) {
        self.lock = OSAllocatedUnfairLock(initialState: State(connected: connected))
        self.clock = clock
        self.onCommand = onCommand
    }

    public var isConnected: Bool {
        lock.withLock { $0.connected }
    }

    public func setConnected(_ connected: Bool) {
        lock.withLock { $0.connected = connected }
    }

    public func send(_ command: VerifiedInputCommand) throws {
        let now = clock.nowNanoseconds()
        let accepted = lock.withLock { state -> Bool in
            guard state.connected else { return false }
            state.receivedCommands.append(command)
            if let point = command.protocolPoint, let pixel = command.videoPixelPoint {
                let label: String
                switch command.action {
                case .tap: label = "点按"
                case .touchDown: label = "按下"
                case .touchMove: label = "拖动"
                case .touchUp: label = "抬起"
                case .hold: label = "长按"
                default: label = "触控"
                }
                state.echoes.append(
                    ReplayTouchEcho(
                        sequence: command.sequence,
                        protocolPoint: point,
                        videoPixel: pixel,
                        timestampNanoseconds: now,
                        label: label
                    )
                )
                if state.echoes.count > 12 {
                    state.echoes.removeFirst(state.echoes.count - 12)
                }
                if case .tap = command.action {
                    state.activeColorIndex = (state.activeColorIndex + 1) % 6
                } else if case .touchDown = command.action {
                    state.activeColorIndex = (state.activeColorIndex + 1) % 6
                }
            } else if case .home = command.action {
                state.homePressCount += 1
                state.activeColorIndex = (state.activeColorIndex + 1) % 6
            } else if case .back = command.action {
                state.activeColorIndex = (state.activeColorIndex + 1) % 6
            }
            return true
        }
        guard accepted else {
            throw NSError(domain: "Flyn.ReplayTransport", code: 1, userInfo: [NSLocalizedDescriptionKey: "回放传输已断开"])
        }
        onCommand?(command)
    }

    public var receivedCommands: [VerifiedInputCommand] {
        lock.withLock { $0.receivedCommands }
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

    public func resetHistory() {
        lock.withLock { state in
            state.receivedCommands.removeAll()
            state.echoes.removeAll()
        }
    }
}
