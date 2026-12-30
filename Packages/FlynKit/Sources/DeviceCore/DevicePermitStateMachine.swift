import CoreGraphics
import Foundation
import os

// MARK: - 1. 权威许可模型核心值类型与连接协议（ADR 0006 同步热路径：零 await、零 Task、零阻塞）

/// 设备锁屏状态（失败安全：核心层默认 `.unknown`，仅 `.unlocked` 允许常规输入与清理取消）。
public enum ScreenLockState: Sendable, Equatable, Hashable {
    case unlocked
    case locked(reason: String)
    case unknown(reason: String)

    public static let defaultUnknown = ScreenLockState.unknown(reason: "尚未核实设备解锁状态")

    public var allowsRegularInput: Bool {
        if case .unlocked = self { return true }
        return false
    }

    public var userMessage: String {
        switch self {
        case .unlocked:
            return "设备已解锁"
        case .locked(let reason):
            return reason
        case .unknown(let reason):
            return reason
        }
    }
}

/// 设备输入授权策略。
public enum InputAuthorizationPolicy: Sendable, Equatable, Hashable {
    /// 必须由显式受护栏保护的 `grantAuthorization` 授予授权后才可发送输入。
    case explicitGrantRequired
    /// 初始允许指定操作者控制，但一旦发生任何撤权/失效事件，撤权永久持续直至显式重新授权。
    case authorizedUntilRevoked
}

/// 单调推进的输入授权状态（撤权后旧序号永不复用，且不因恢复连接自动复活）。
public enum InputAuthorizationState: Sendable, Equatable, Hashable {
    case authorized(sequence: UInt64, owner: InputOwner)
    case revoked(sequence: UInt64, reason: String)

    public var sequence: UInt64 {
        switch self {
        case .authorized(let seq, _), .revoked(let seq, _):
            return seq
        }
    }

    public var isAuthorized: Bool {
        if case .authorized = self { return true }
        return false
    }

    public var activeOwner: InputOwner? {
        if case .authorized(_, let owner) = self { return owner }
        return nil
    }

    public var revocationReason: String? {
        if case .revoked(_, let reason) = self { return reason }
        return nil
    }
}

/// 不可变输入上下文：在操作产生瞬间钉死归属设备、会话代次、连接纪元、授权序号、画面几何、操作者与画布绑定。
/// 入队、挂起或唤醒后绝不迁移到新会话、新连接、新授权或新几何。
public struct InputContext: Sendable, Equatable, Hashable {
    public let deviceID: UUID
    public let session: SessionKey
    public let connectionEpoch: UInt64
    public let authorizationSequence: UInt64
    public let geometryID: UInt64
    public let owner: InputOwner
    public let binding: SurfaceBindingKey?

    public init(
        deviceID: UUID,
        session: SessionKey,
        connectionEpoch: UInt64,
        authorizationSequence: UInt64,
        geometryID: UInt64,
        owner: InputOwner,
        binding: SurfaceBindingKey? = nil
    ) {
        self.deviceID = deviceID
        self.session = session
        self.connectionEpoch = connectionEpoch
        self.authorizationSequence = authorizationSequence
        self.geometryID = geometryID
        self.owner = owner
        self.binding = binding
    }
}

/// 经权威许可状态机校验与坐标变换后的纯值输入命令负载（供不可重绑定控制连接编码发送及编码单测复用）。
public struct InputCommandPayload: Sendable, Equatable {
    public let session: SessionKey
    public let connectionEpoch: UInt64
    public let geometryID: UInt64
    public let authorizationSequence: UInt64
    public let gestureID: UUID?
    public let sequence: UInt64
    public let action: InputAction
    public let protocolPoint: NormalizedPoint?
    public let videoPixelPoint: VideoPixelPoint?
    public let binding: SurfaceBindingKey?
    public let isCleanupCancel: Bool

    public init(
        session: SessionKey,
        connectionEpoch: UInt64,
        geometryID: UInt64,
        authorizationSequence: UInt64,
        gestureID: UUID?,
        sequence: UInt64,
        action: InputAction,
        protocolPoint: NormalizedPoint?,
        videoPixelPoint: VideoPixelPoint?,
        binding: SurfaceBindingKey? = nil,
        isCleanupCancel: Bool = false
    ) {
        self.session = session
        self.connectionEpoch = connectionEpoch
        self.geometryID = geometryID
        self.authorizationSequence = authorizationSequence
        self.gestureID = gestureID
        self.sequence = sequence
        self.action = action
        self.protocolPoint = protocolPoint
        self.videoPixelPoint = videoPixelPoint
        self.binding = binding
        self.isCleanupCancel = isCleanupCancel
    }
}

/// 已提交写入的只读审计记录（供本地回放观测、时间线与验证读取，不可作为发送凭据回传）。
public struct InputDispatchRecord: Sendable, Equatable {
    public let commitSequence: UInt64
    public let permitTokenID: UInt64
    public let intentID: UUID?
    public let connectionID: UUID
    public let payload: InputCommandPayload
    public let committedAtNanoseconds: UInt64

    public init(
        commitSequence: UInt64,
        permitTokenID: UInt64,
        intentID: UUID?,
        connectionID: UUID,
        payload: InputCommandPayload,
        committedAtNanoseconds: UInt64
    ) {
        self.commitSequence = commitSequence
        self.permitTokenID = permitTokenID
        self.intentID = intentID
        self.connectionID = connectionID
        self.payload = payload
        self.committedAtNanoseconds = committedAtNanoseconds
    }
}

/// 底层控制连接同步写入的三态结果。
public enum ControlWriteOutcome: Sendable, Equatable, Hashable {
    /// 全部字节已同步完成写入。
    case committed
    /// 首字节前明确失败，确认远端设备未收到该操作。
    case notSent(reason: String)
    /// 写入超时、部分写入或通道状态不明，无法确认远端是否收到；状态机必须关闭连接并禁止自动重试。
    case deliveryUnknown(reason: String)
}

/// 仅可由 `DevicePermitStateMachine` 在权威临界区锁内构造的写入能力凭据。
/// 模块外部无法构造该类型，从类型系统封死绕过状态机直接写连接的旁路。
public struct CommitWriteCapability: Sendable, Equatable {
    public let deviceID: UUID
    public let session: SessionKey
    public let connectionID: UUID
    public let connectionEpoch: UInt64
    public let permitTokenID: UInt64
    public let intentID: UUID?
    public let commitSequenceCandidate: UInt64
    public let isCleanupCancel: Bool
    public let stateRevision: UInt64

    internal init(
        deviceID: UUID,
        session: SessionKey,
        connectionID: UUID,
        connectionEpoch: UInt64,
        permitTokenID: UInt64,
        intentID: UUID?,
        commitSequenceCandidate: UInt64,
        isCleanupCancel: Bool,
        stateRevision: UInt64
    ) {
        self.deviceID = deviceID
        self.session = session
        self.connectionID = connectionID
        self.connectionEpoch = connectionEpoch
        self.permitTokenID = permitTokenID
        self.intentID = intentID
        self.commitSequenceCandidate = commitSequenceCandidate
        self.isCleanupCancel = isCleanupCancel
        self.stateRevision = stateRevision
    }
}

/// 单次有效、不可重绑定的控制连接协议（由 `DevicePermitStateMachine` 独占托管）。
///
/// 硬不变量：
/// 1. 每个连接实例绑定唯一不可变 `connectionID`；调用 `close()` 后永久终态，严禁重开或重绑 FD/handle；
/// 2. `write(_:capability:)` 仅接受状态机锁内签发的 `CommitWriteCapability`，必须同步有界返回，禁止回调状态机；
/// 3. 写入结果明确返回三态 `ControlWriteOutcome`。
public protocol ControlConnection: AnyObject, Sendable {
    var connectionID: UUID { get }
    var isOpen: Bool { get }
    func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome
    func close()
}

/// 一次性输入许可令牌：仅可由 `DevicePermitStateMachine.issuePermitToken` 签发，
/// 携带完整不可变 `InputContext`（含会话代次与连接纪元），在 `consumeAndCommit` 中采用 Burn-Before-Verify 一次性消耗。
public struct InputPermitToken: Sendable, Equatable, Hashable {
    public let tokenID: UInt64
    public let intentID: UUID
    public let context: InputContext
    public let bindingProofID: UUID?
    public let gestureID: UUID?
    public let action: InputAction
    public let sequence: UInt64
    public let issuedAtNanoseconds: UInt64

    internal init(
        tokenID: UInt64,
        intentID: UUID,
        context: InputContext,
        bindingProofID: UUID?,
        gestureID: UUID?,
        action: InputAction,
        sequence: UInt64,
        issuedAtNanoseconds: UInt64
    ) {
        self.tokenID = tokenID
        self.intentID = intentID
        self.context = context
        self.bindingProofID = bindingProofID
        self.gestureID = gestureID
        self.action = action
        self.sequence = sequence
        self.issuedAtNanoseconds = issuedAtNanoseconds
    }
}

/// 权威状态机执行一次性令牌提交的返回结果。
public enum PermitCommitResult: Sendable, Equatable {
    case committed(record: InputDispatchRecord)
    case rejected(InputRejectionReason)
    case deliveryUnknown(sequence: UInt64, connectionID: UUID, reason: String)

    public var wasCommitted: Bool {
        if case .committed = self { return true }
        return false
    }

    public var asDispatchResult: InputDispatchResult {
        switch self {
        case .committed(let record):
            return .dispatched(sequence: record.payload.sequence)
        case .rejected(let reason):
            return .rejected(reason)
        case .deliveryUnknown(let sequence, let connectionID, let reason):
            return .deliveryUnknown(sequence: sequence, connectionID: connectionID, reason: reason)
        }
    }
}

/// 记录呈现回执的判定结果（供上层统计呈现指标）。
public enum PresentationRecordOutcome: Sendable, Equatable {
    case accepted(updatedFrame: FrameSnapshot?)
    case duplicate
    case missingDisplayTimestamp
    case rejected

    public var wasAccepted: Bool {
        if case .accepted = self { return true }
        return false
    }
}

/// 每画布已确认真实呈现的高水位标记（防止 `clearPresentation` 后重放旧帧回执）。
public struct PresentedFrameWaterMark: Sendable, Equatable, Hashable {
    public let sessionGeneration: UInt64
    public let frameID: UInt64

    public init(sessionGeneration: UInt64, frameID: UInt64) {
        self.sessionGeneration = sessionGeneration
        self.frameID = frameID
    }
}

/// 当前进行中手势的不可变观测快照。
public struct ActiveGestureSnapshot: Sendable, Equatable {
    public let gestureID: UUID
    public let session: SessionKey
    public let connectionEpoch: UInt64
    public let geometryID: UInt64
    public let owner: InputOwner
    public let authorizationSequence: UInt64
    public let binding: SurfaceBindingKey?
    public let lastDisplayPoint: NormalizedPoint
    public let lastProtocolPoint: NormalizedPoint?
    public let lastVideoPixelPoint: VideoPixelPoint?

    public init(
        gestureID: UUID,
        session: SessionKey,
        connectionEpoch: UInt64,
        geometryID: UInt64,
        owner: InputOwner,
        authorizationSequence: UInt64,
        binding: SurfaceBindingKey?,
        lastDisplayPoint: NormalizedPoint,
        lastProtocolPoint: NormalizedPoint?,
        lastVideoPixelPoint: VideoPixelPoint?
    ) {
        self.gestureID = gestureID
        self.session = session
        self.connectionEpoch = connectionEpoch
        self.geometryID = geometryID
        self.owner = owner
        self.authorizationSequence = authorizationSequence
        self.binding = binding
        self.lastDisplayPoint = lastDisplayPoint
        self.lastProtocolPoint = lastProtocolPoint
        self.lastVideoPixelPoint = lastVideoPixelPoint
    }
}

/// 权威许可状态机的不可变快照投影（全量字段唯一源自 `DevicePermitStateMachine`）。
public struct PermitStateSnapshot: Sendable, Equatable {
    public let stateRevision: UInt64
    public let deviceID: UUID
    public let platform: DevicePlatform
    public let session: SessionKey
    public let connectionEpoch: UInt64
    public let activeConnectionID: UUID?
    public let isViewOnly: Bool
    public let isPermanentlyViewOnly: Bool
    public let screenLockState: ScreenLockState
    public let authorizationPolicy: InputAuthorizationPolicy
    public let authorizationState: InputAuthorizationState
    public let videoState: VideoState
    public let videoInputFrozen: Bool
    public let requiresFreshFrameForControl: Bool
    public let controlState: ControlState
    public let capabilities: Capabilities
    public let geometryID: UInt64
    public let latestFrame: FrameSnapshot?
    public let latestFrameSessionGeneration: UInt64?
    public let acceptedFrameIDsForCurrentGeometry: Set<UInt64>
    public let bindingRequired: Bool
    public let bindingProof: BindingProof?
    public let requiresPresentationEvidence: Bool
    public let expectedSurfaceBinding: SurfaceBindingKey?
    public let activePresentation: PresentationReceipt?
    public let highestPresentedFrameBySurface: [SurfaceBindingKey: PresentedFrameWaterMark]
    public let lastAcceptedPresentedAt: UInt64?
    public let activeGesture: ActiveGestureSnapshot?
    public let outstandingTokenCount: Int
    public let commitSequence: UInt64
    public let lastDispatchedAtNanoseconds: UInt64?

    public var isInputAuthorized: Bool { authorizationState.isAuthorized }
    public var authorizationSequence: UInt64 { authorizationState.sequence }
    public var activeOwner: InputOwner? { authorizationState.activeOwner }
    public var videoReady: Bool { videoState.isReady && latestFrame != nil }
    public var controlReady: Bool { controlState.isReady }

    public func currentInputContext(owner: InputOwner? = nil) -> InputContext {
        InputContext(
            deviceID: deviceID,
            session: session,
            connectionEpoch: connectionEpoch,
            authorizationSequence: authorizationState.sequence,
            geometryID: geometryID,
            owner: owner ?? authorizationState.activeOwner ?? .localUser,
            binding: requiresPresentationEvidence
                ? (activePresentation?.binding ?? expectedSurfaceBinding)
                : activePresentation?.binding
        )
    }
}

// MARK: - 2. DevicePermitStateMachine（单一权威输入许可状态机）

/// 单台设备的唯一权威输入许可状态机（ADR 0006 / 许可模型重设计）。
///
/// 五条不可突破的核心不变量：
/// 1. 唯一权威：影响输入资格的全部状态仅存于本状态机单锁内，与 `SessionOrchestrationStore` 零字段重叠；
/// 2. 固定归属：全部输入携带不可变 `InputContext`（含会话代次、连接纪元、授权序号、几何、操作者、绑定）；
/// 3. 一次提交：同纪元 `intentID` 防重、同纪元 `gestureID` 唯一，令牌消费严格 Burn-Before-Verify；
/// 4. 原子撤权与不可重绑定连接：撤权、连接关闭与最终写入在同一临界区锁内全序串行；
/// 5. 失败安全：锁屏状态默认 `.unknown`（fail-closed）、撤权持久有效直至受护栏保护的显式重授权、
///    `deliveryUnknown` 永久关连接并严禁重试。
public final class DevicePermitStateMachine: @unchecked Sendable {
    public struct Configuration: Sendable, Equatable {
        public let deviceID: UUID
        public let platform: DevicePlatform
        public let initialOwner: InputOwner?
        public let isViewOnly: Bool
        public let isPermanentlyViewOnly: Bool
        public let authorizationPolicy: InputAuthorizationPolicy
        public let bindingRequired: Bool
        public let requiresPresentationEvidence: Bool
        public let initialCapabilities: Capabilities
        public let initialScreenLockState: ScreenLockState
        public let maxOutstandingTokens: Int
        public let maxTrackedIntentsPerEpoch: Int

        public init(
            deviceID: UUID,
            platform: DevicePlatform,
            initialOwner: InputOwner? = .localUser,
            isViewOnly: Bool = true,
            isPermanentlyViewOnly: Bool = false,
            authorizationPolicy: InputAuthorizationPolicy = .explicitGrantRequired,
            bindingRequired: Bool = false,
            requiresPresentationEvidence: Bool = false,
            initialCapabilities: Capabilities = Capabilities(),
            initialScreenLockState: ScreenLockState = .defaultUnknown,
            maxOutstandingTokens: Int = 64,
            maxTrackedIntentsPerEpoch: Int = 65_536
        ) {
            self.deviceID = deviceID
            self.platform = platform
            self.initialOwner = initialOwner
            self.isViewOnly = isViewOnly || isPermanentlyViewOnly
            self.isPermanentlyViewOnly = isPermanentlyViewOnly
            self.authorizationPolicy = authorizationPolicy
            self.bindingRequired = bindingRequired
            self.requiresPresentationEvidence = requiresPresentationEvidence
            self.initialCapabilities = initialCapabilities
            self.initialScreenLockState = initialScreenLockState
            self.maxOutstandingTokens = max(1, maxOutstandingTokens)
            self.maxTrackedIntentsPerEpoch = max(1, maxTrackedIntentsPerEpoch)
        }
    }

    private enum TokenDiagnosticState: Sendable, Equatable {
        case consumed
        case rejectedOnCommit
        case revokedByTransition
        case deliveryUnknown
    }

    private struct BoundedTokenDiagnosticRing {
        static let capacity = 256
        private var entries: [UInt64: TokenDiagnosticState] = [:]
        private var order: [UInt64] = []

        mutating func record(_ tokenID: UInt64, state: TokenDiagnosticState) {
            if entries[tokenID] == nil {
                order.append(tokenID)
                if order.count > Self.capacity {
                    let evicted = order.removeFirst()
                    entries.removeValue(forKey: evicted)
                }
            }
            entries[tokenID] = state
        }

        func lookup(_ tokenID: UInt64) -> TokenDiagnosticState? {
            entries[tokenID]
        }
    }

    private struct BoundedFrameIDWindow {
        static let capacity = 4096
        private(set) var set: Set<UInt64> = []
        private var ring: [UInt64] = []
        private var head: Int = 0

        mutating func insert(_ frameID: UInt64) {
            guard set.insert(frameID).inserted else { return }
            if ring.count < Self.capacity {
                ring.append(frameID)
            } else {
                let evicted = ring[head]
                set.remove(evicted)
                ring[head] = frameID
                head = (head + 1) % Self.capacity
            }
        }

        func contains(_ frameID: UInt64) -> Bool {
            set.contains(frameID)
        }

        mutating func removeAll() {
            set.removeAll(keepingCapacity: false)
            ring.removeAll(keepingCapacity: false)
            head = 0
        }
    }

    private struct IntentEpochKey: Equatable {
        var gen: UInt64
        var conn: UInt64
        var auth: UInt64
        var geo: UInt64
    }

    private struct BoundConnection {
        let connection: any ControlConnection
        let connectionID: UUID
        let boundEpoch: UInt64
    }

    private enum CleanupCancelTrigger {
        case targetSwitchOrFocusLoss
        case surfaceRebind
        case midStreamRotationFreeze
        case ownerTakeover
        case explicitCancel
        case dragCapabilityDropped
        case forbiddenUntrusted
    }

    private enum CleanupCancelOutcome {
        case skipped
        case committed
        case connectionFaulted
    }

    private struct PermitState {
        let config: Configuration
        var stateRevision: UInt64 = 1
        var session: SessionKey
        var connectionEpoch: UInt64 = 0
        var hasEverAttachedConnection: Bool = false
        var activeConnection: BoundConnection? = nil
        var everAttachedConnectionIDs: Set<UUID> = []

        var isViewOnly: Bool
        var screenLockState: ScreenLockState
        var authorizationState: InputAuthorizationState
        var videoState: VideoState = .waiting
        var videoInputFrozen: Bool = false
        var requiresFreshFrameForControl: Bool = false
        var controlState: ControlState
        var capabilities: Capabilities

        var geometryID: UInt64 = 0
        var latestFrame: FrameSnapshot? = nil
        var latestFrameSessionGeneration: UInt64? = nil
        var acceptedFrameIDsForCurrentGeometry = BoundedFrameIDWindow()

        var bindingProof: BindingProof? = nil
        var expectedSurfaceBinding: SurfaceBindingKey? = nil
        var activePresentation: PresentationReceipt? = nil
        var highestPresentedFrameBySurface: [SurfaceBindingKey: PresentedFrameWaterMark] = [:]
        var lastAcceptedPresentedAt: UInt64? = nil

        var activeGesture: ActiveGestureSnapshot? = nil
        var nextTokenID: UInt64 = 1
        var outstandingTokens: [UInt64: InputPermitToken] = [:]
        var tokenDiagnostics = BoundedTokenDiagnosticRing()

        var issuedIntentEpoch: IntentEpochKey
        var issuedIntentIDs: Set<UUID> = []
        var committedTouchDownGestureIDsInEpoch: Set<UUID> = []

        var commitSequence: UInt64 = 0
        var lastDispatchedAtNanoseconds: UInt64? = nil
    }

    public let deviceID: UUID
    public let platform: DevicePlatform
    private let clock: any MonotonicClock
    private let stateLock: OSAllocatedUnfairLock<PermitState>

    public init(
        configuration: Configuration,
        clock: any MonotonicClock = SystemMonotonicClock(),
        initialConnection: (any ControlConnection)? = nil
    ) {
        let effectiveViewOnly = configuration.isViewOnly || configuration.isPermanentlyViewOnly
        let initialSession = SessionKey(deviceID: configuration.deviceID, generation: 1)
        let initialControl: ControlState = effectiveViewOnly
            ? .disabled(reason: "仅投屏模式已关闭控制")
            : (configuration.bindingRequired
                ? .awaitingBinding(reason: "等待确认画面与控制来自同一台设备")
                : .disabled(reason: "控制通道尚未连接"))

        let initialAuth: InputAuthorizationState
        let initialCaps: Capabilities
        if effectiveViewOnly {
            initialAuth = .revoked(sequence: 0, reason: "仅投屏模式已关闭控制")
            var viewOnlyCaps = Capabilities.viewOnly(reason: "仅投屏模式已关闭控制")
            viewOnlyCaps.video = .unavailable(reason: "等待视频流")
            viewOnlyCaps.capture = .unavailable(reason: "尚未收到画面")
            initialCaps = viewOnlyCaps
        } else {
            switch configuration.authorizationPolicy {
            case .explicitGrantRequired:
                initialAuth = .revoked(sequence: 0, reason: "等待显式输入授权")
            case .authorizedUntilRevoked:
                if let owner = configuration.initialOwner {
                    initialAuth = .authorized(sequence: 1, owner: owner)
                } else {
                    initialAuth = .revoked(sequence: 0, reason: "未指定操作者")
                }
            }
            initialCaps = configuration.initialCapabilities
        }

        var initialState = PermitState(
            config: configuration,
            session: initialSession,
            isViewOnly: effectiveViewOnly,
            screenLockState: configuration.initialScreenLockState,
            authorizationState: initialAuth,
            controlState: initialControl,
            capabilities: initialCaps,
            issuedIntentEpoch: IntentEpochKey(gen: 1, conn: 0, auth: initialAuth.sequence, geo: 0)
        )

        if let initialConnection, initialConnection.isOpen {
            initialState.hasEverAttachedConnection = true
            initialState.connectionEpoch = 1
            initialState.everAttachedConnectionIDs.insert(initialConnection.connectionID)
            initialState.activeConnection = BoundConnection(
                connection: initialConnection,
                connectionID: initialConnection.connectionID,
                boundEpoch: 1
            )
            initialState.issuedIntentEpoch.conn = 1
        }

        self.deviceID = configuration.deviceID
        self.platform = configuration.platform
        self.clock = clock
        self.stateLock = OSAllocatedUnfairLock(initialState: initialState)
    }

    // MARK: - 只读快照投影

    public func snapshot() -> PermitStateSnapshot {
        stateLock.withLock { Self.makeSnapshotLocked($0) }
    }

    public var currentSession: SessionKey {
        stateLock.withLock { $0.session }
    }

    public var currentConnectionEpoch: UInt64 {
        stateLock.withLock { $0.connectionEpoch }
    }

    public var currentAuthorizationSequence: UInt64 {
        stateLock.withLock { $0.authorizationState.sequence }
    }

    public var currentGeometryID: UInt64 {
        stateLock.withLock { $0.geometryID }
    }

    public var hasActiveGesture: Bool {
        stateLock.withLock { $0.activeGesture != nil }
    }

    public var lastDispatchedAtNanoseconds: UInt64? {
        stateLock.withLock { $0.lastDispatchedAtNanoseconds }
    }

    public var activeConnectionID: UUID? {
        stateLock.withLock { $0.activeConnection?.connectionID }
    }

    public func currentInputContext(owner: InputOwner? = nil) -> InputContext {
        snapshot().currentInputContext(owner: owner)
    }

    // MARK: - 连接生命周期（不可重绑定 ControlConnection）

    /// 绑定一条全新的不可重绑定控制连接。曾出现过的 `connectionID` 或已关闭连接一律拒绝。
    @discardableResult
    public func attachControlConnection(_ connection: any ControlConnection) -> UInt64? {
        stateLock.withLock { state in
            guard !state.everAttachedConnectionIDs.contains(connection.connectionID),
                  connection.isOpen else {
                return nil
            }
            let isReconnect = state.hasEverAttachedConnection
            state.hasEverAttachedConnection = true
            Self.closeActiveConnectionLocked(&state)
            state.connectionEpoch &+= 1
            state.everAttachedConnectionIDs.insert(connection.connectionID)
            state.activeConnection = BoundConnection(
                connection: connection,
                connectionID: connection.connectionID,
                boundEpoch: state.connectionEpoch
            )
            // 新连接绝不继承旧连接的 controlReady 或 bindingProof；重连须重新核对新画面与授权。
            state.controlState = state.isViewOnly
                ? .disabled(reason: "仅投屏模式已关闭控制")
                : (state.config.bindingRequired
                    ? .awaitingBinding(reason: "新控制连接等待同机核对")
                    : .disabled(reason: "新控制连接等待启用"))
            state.bindingProof = nil
            if isReconnect {
                state.requiresFreshFrameForControl = true
                Self.revokeAuthorizationLocked(&state, reason: "新控制连接需重新核对与授权")
            }
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            state.activeGesture = nil
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return state.connectionEpoch
        }
    }

    /// 断开并永久关闭当前控制连接，递增连接纪元并撤销授权与待消费令牌。
    @discardableResult
    public func detachControlConnection(
        allowTrustedCancel: Bool,
        reason: String = "控制连接已断开"
    ) -> UInt64 {
        let now = clock.nowNanoseconds()
        return stateLock.withLock { state in
            if allowTrustedCancel {
                _ = Self.attemptCleanupTouchCancelLocked(&state, trigger: .explicitCancel, sequence: UInt64.max, now: now)
            }
            Self.closeActiveConnectionLocked(&state)
            state.connectionEpoch &+= 1
            state.controlState = state.isViewOnly
                ? .disabled(reason: "仅投屏模式已关闭控制")
                : .disabled(reason: reason)
            state.bindingProof = nil
            Self.revokeAuthorizationLocked(&state, reason: reason)
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            state.activeGesture = nil
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return state.connectionEpoch
        }
    }

    // MARK: - 锁屏状态与仅投屏切换

    public func setScreenLockState(_ newLockState: ScreenLockState) {
        stateLock.withLock { state in
            state.screenLockState = newLockState
            if !newLockState.allowsRegularInput {
                // 锁屏或状态不明：严禁发 touchCancel；若存在未闭合远端手势则关闭受污染连接。
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
                Self.revokeAuthorizationLocked(&state, reason: newLockState.userMessage)
                Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            }
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    @discardableResult
    public func setViewOnly(
        _ enableViewOnly: Bool,
        reason: String = "仅投屏模式已关闭控制",
        newCapabilities: Capabilities? = nil
    ) -> Bool {
        stateLock.withLock { state in
            if state.config.isPermanentlyViewOnly && !enableViewOnly {
                return false
            }
            if enableViewOnly {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
                state.isViewOnly = true
                state.session = state.session.nextGeneration()
                state.bindingProof = nil
                state.expectedSurfaceBinding = nil
                state.videoState = .waiting
                state.videoInputFrozen = false
                state.requiresFreshFrameForControl = true
                state.activePresentation = nil
                state.latestFrame = nil
                state.latestFrameSessionGeneration = nil
                state.geometryID = 0
                state.acceptedFrameIDsForCurrentGeometry.removeAll()
                state.highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
                state.controlState = .disabled(reason: reason)
                var viewOnlyCaps = Capabilities.viewOnly(reason: reason)
                viewOnlyCaps.video = state.capabilities.video
                viewOnlyCaps.capture = state.capabilities.capture
                state.capabilities = viewOnlyCaps
                Self.revokeAuthorizationLocked(&state, reason: reason)
                Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
                Self.syncIntentDedupEpochIfChangedLocked(&state)
                state.stateRevision &+= 1
                return true
            } else {
                state.isViewOnly = false
                if let newCapabilities {
                    state.capabilities = newCapabilities
                }
                if state.config.bindingRequired && state.bindingProof == nil {
                    state.controlState = .awaitingBinding(reason: "等待确认画面与控制来自同一台设备")
                }
                state.stateRevision &+= 1
                return true
            }
        }
    }

    // MARK: - 视频帧元数据、旋转冻结、视频中断与呈现凭据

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
        let now = clock.nowNanoseconds()
        let timestamp = receivedAtNanoseconds ?? now
        return stateLock.withLock { state in
            Self.acceptFrameMetadataLocked(
                &state,
                frameSession: frameSession,
                frameID: frameID,
                allowZeroInitialFrameID: false,
                sourceSize: sourceSize,
                orientation: orientation,
                activeCrop: activeCrop,
                frameTag: frameTag,
                expectedGeometryID: expectedGeometryID,
                timestamp: timestamp,
                now: now
            )
        }
    }

    /// 仅供 PR 2 过渡期未迁移桥接驱动（`ScrcpySessionDriver`）在首帧前写入 `frameID == 0` 流头元数据；PR 3b 移除。
    internal func acceptLegacyZeroHeaderFrameMetadataIfEmpty(
        session frameSession: SessionKey,
        sourceSize: PixelSize,
        orientation: VideoOrientation,
        activeCrop: NormalizedRect = .full,
        frameTag: String? = nil,
        receivedAtNanoseconds: UInt64? = nil
    ) -> FrameSnapshot? {
        let now = clock.nowNanoseconds()
        let timestamp = receivedAtNanoseconds ?? now
        return stateLock.withLock { state in
            guard state.latestFrame == nil else { return nil }
            return Self.acceptFrameMetadataLocked(
                &state,
                frameSession: frameSession,
                frameID: 0,
                allowZeroInitialFrameID: true,
                sourceSize: sourceSize,
                orientation: orientation,
                activeCrop: activeCrop,
                frameTag: frameTag,
                expectedGeometryID: nil,
                timestamp: timestamp,
                now: now
            )
        }
    }

    private static func acceptFrameMetadataLocked(
        _ state: inout PermitState,
        frameSession: SessionKey,
        frameID: UInt64,
        allowZeroInitialFrameID: Bool,
        sourceSize: PixelSize,
        orientation: VideoOrientation,
        activeCrop: NormalizedRect,
        frameTag: String?,
        expectedGeometryID: UInt64?,
        timestamp: UInt64,
        now: UInt64
    ) -> FrameSnapshot? {
        guard frameSession == state.session else { return nil }
        guard frameID > 0 || allowZeroInitialFrameID else { return nil }
        if let expectedGeometryID, expectedGeometryID < state.geometryID {
            return nil
        }
        // 同会话代次内帧号必须严格递增（拒绝倒退与重复旧帧），避免重放旧帧解除重连等待或旋转冻结；新会话代次允许从 1 重起。
        if state.latestFrameSessionGeneration == state.session.generation,
           let prevFrame = state.latestFrame,
           frameID <= prevFrame.frameID {
            return nil
        }

        let geometryChanged: Bool
        if let previous = state.latestFrame, state.latestFrameSessionGeneration == state.session.generation {
            geometryChanged = !state.videoState.isReady
                || state.videoInputFrozen
                || state.requiresFreshFrameForControl
                || previous.sourceSize != sourceSize
                || previous.orientation != orientation
                || previous.activeCrop != activeCrop
        } else {
            geometryChanged = true
        }

        if geometryChanged {
            let cancelRes = attemptCleanupTouchCancelLocked(&state, trigger: .midStreamRotationFreeze, sequence: UInt64.max, now: now)
            if cancelRes != .committed {
                abandonActiveGestureUntrustedIfPresentLocked(&state)
            } else {
                state.activeGesture = nil
            }
            state.activePresentation = nil
            state.acceptedFrameIDsForCurrentGeometry.removeAll()
            purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            state.geometryID &+= 1
        }

        let snapshot = FrameSnapshot(
            session: state.session,
            frameID: frameID,
            geometryID: state.geometryID,
            sourceSize: sourceSize,
            orientation: orientation,
            activeCrop: activeCrop,
            frameTag: frameTag,
            receivedAtNanoseconds: timestamp,
            presentedAtNanoseconds: nil
        )

        state.latestFrame = snapshot
        state.latestFrameSessionGeneration = state.session.generation
        if frameID > 0 {
            state.acceptedFrameIDsForCurrentGeometry.insert(frameID)
        }
        state.videoState = .ready
        state.videoInputFrozen = false
        state.requiresFreshFrameForControl = false
        state.capabilities.video = .available
        state.capabilities.capture = .available
        syncIntentDedupEpochIfChangedLocked(&state)
        state.stateRevision &+= 1
        return snapshot
    }

    /// 流中旋转/分辨率变化过渡期同步冻结输入，并按可信策略安全结束在途旧方向手势。
    public func freezeVideoInputForGeometryTransition(allowTrustedCancel: Bool = true) {
        let now = clock.nowNanoseconds()
        stateLock.withLock { state in
            if allowTrustedCancel {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .midStreamRotationFreeze, sequence: UInt64.max, now: now)
                if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
                } else {
                    state.activeGesture = nil
                }
            } else {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            }
            if !state.isViewOnly {
                state.videoInputFrozen = true
            }
            state.activePresentation = nil
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 视频中断：保留末帧时间戳用于界面冻结展示，建立新的画面资格边界，撤销控制就绪、呈现凭据与输入授权。
    public func handleVideoInterrupted(reason: String) {
        stateLock.withLock { state in
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            let lastTime = state.latestFrame?.receivedAtNanoseconds
            state.videoState = .interrupted(reason: reason, lastFrameAtNanoseconds: lastTime)
            state.requiresFreshFrameForControl = true
            if !state.isViewOnly {
                state.controlState = .awaitingBinding(reason: "视频中断，等待核对新画面")
            }
            state.activePresentation = nil
            state.acceptedFrameIDsForCurrentGeometry.removeAll()
            Self.revokeAuthorizationLocked(&state, reason: reason)
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 同步原子绑定或重绑画布。
    @discardableResult
    public func bindSurface(_ binding: SurfaceBindingKey, allowTrustedCancel: Bool = true) -> Bool {
        let now = clock.nowNanoseconds()
        return stateLock.withLock { state in
            guard binding.deviceID == state.config.deviceID else { return false }
            if allowTrustedCancel {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .surfaceRebind, sequence: UInt64.max, now: now)
                if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
                } else {
                    state.activeGesture = nil
                }
            } else {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            }
            state.expectedSurfaceBinding = binding
            state.activePresentation = nil
            Self.revokeAuthorizationLocked(&state, reason: "画布重绑")
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return true
        }
    }

    /// 同步原子清空呈现凭据并撤销授权。
    @discardableResult
    public func clearPresentation(clearExpectedBinding: Bool = false, allowTrustedCancel: Bool = true) -> Bool {
        let now = clock.nowNanoseconds()
        return stateLock.withLock { state in
            if allowTrustedCancel {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .surfaceRebind, sequence: UInt64.max, now: now)
                if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
                } else {
                    state.activeGesture = nil
                }
            } else {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            }
            state.activePresentation = nil
            if clearExpectedBinding {
                state.expectedSurfaceBinding = nil
            }
            Self.revokeAuthorizationLocked(&state, reason: "呈现凭据清空")
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return true
        }
    }

    /// 记录真实上屏呈现回执（拒绝虚构历史帧、重复帧、`clearPresentation` 后重放、缺失 `presentedAt` 及时间倒退）。
    @discardableResult
    public func recordPresentation(_ receipt: PresentationReceipt) -> PresentationRecordOutcome {
        stateLock.withLock { state in
            guard let expected = state.expectedSurfaceBinding,
                  receipt.binding == expected,
                  receipt.binding.deviceID == state.config.deviceID,
                  receipt.session == state.session,
                  state.latestFrameSessionGeneration == state.session.generation,
                  receipt.frameID > 0,
                  state.acceptedFrameIDsForCurrentGeometry.contains(receipt.frameID),
                  state.videoState.isReady,
                  !state.videoInputFrozen,
                  let frame = state.latestFrame,
                  state.geometryID != 0,
                  receipt.geometryID == state.geometryID else {
                return .rejected
            }

            guard let presentedAt = receipt.presentedAtNanoseconds,
                  presentedAt > 0,
                  presentedAt >= receipt.producedAtNanoseconds else {
                return .missingDisplayTimestamp
            }

            if let submittedAt = receipt.submittedAtNanoseconds {
                guard submittedAt >= receipt.producedAtNanoseconds, presentedAt >= submittedAt else {
                    return .rejected
                }
            }

            if let existing = state.activePresentation,
               existing.binding == receipt.binding,
               existing.session == receipt.session,
               receipt.frameID == existing.frameID {
                return .duplicate
            }

            if let prevHigh = state.highestPresentedFrameBySurface[receipt.binding],
               prevHigh.sessionGeneration == state.session.generation {
                if receipt.frameID == prevHigh.frameID {
                    return .duplicate
                }
                if receipt.frameID < prevHigh.frameID {
                    return .rejected
                }
            }

            if let lastAt = state.lastAcceptedPresentedAt, presentedAt < lastAt {
                return .rejected
            }

            state.activePresentation = receipt
            state.highestPresentedFrameBySurface[receipt.binding] = PresentedFrameWaterMark(
                sessionGeneration: state.session.generation,
                frameID: receipt.frameID
            )
            state.lastAcceptedPresentedAt = presentedAt

            var updatedFrame: FrameSnapshot?
            if frame.frameID == receipt.frameID {
                let updated = frame.withPresentationTimestamps(
                    submittedAtNanoseconds: receipt.submittedAtNanoseconds,
                    presentedAtNanoseconds: presentedAt
                )
                state.latestFrame = updated
                updatedFrame = updated
            }
            state.stateRevision &+= 1
            return .accepted(updatedFrame: updatedFrame)
        }
    }

    // MARK: - 控制状态、同机证明、授权与恢复（权限提升强制非可选预期护栏）

    /// 安全降级：随时可关闭控制或下调能力，无需预期护栏。
    @discardableResult
    public func disableControl(
        reason: String,
        capabilities newCapabilities: Capabilities? = nil,
        controlState overrideState: ControlState? = nil
    ) -> Bool {
        let now = clock.nowNanoseconds()
        return stateLock.withLock { state in
            if var newCapabilities {
                let willDropDrag = state.capabilities.drag.isAvailable && !newCapabilities.drag.isAvailable
                if willDropDrag {
                    let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .dragCapabilityDropped, sequence: UInt64.max, now: now)
                    if res != .committed {
                        Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
                    } else {
                        state.activeGesture = nil
                    }
                }
                if state.isViewOnly {
                    let preservedVideo = newCapabilities.video
                    let preservedCapture = newCapabilities.capture
                    newCapabilities = Capabilities.viewOnly(reason: reason)
                    newCapabilities.video = preservedVideo
                    newCapabilities.capture = preservedCapture
                }
                state.capabilities = newCapabilities
            }
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            if state.isViewOnly {
                state.controlState = .disabled(reason: "仅投屏模式已关闭控制")
            } else if let overrideState, !overrideState.isReady {
                state.controlState = overrideState
            } else {
                state.controlState = .disabled(reason: reason)
            }
            Self.revokeAuthorizationLocked(&state, reason: reason)
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return true
        }
    }

    /// 权限提升：开启控制或更新能力，强制携带非可选 `expectedSession` 与 `expectedConnectionEpoch`。
    @discardableResult
    public func enableControl(
        capabilities newCapabilities: Capabilities? = nil,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64
    ) -> Bool {
        let now = clock.nowNanoseconds()
        return stateLock.withLock { state in
            guard expectedSession == state.session,
                  expectedConnectionEpoch == state.connectionEpoch,
                  !state.isViewOnly,
                  Self.isActiveConnectionOpenLocked(state) else {
                return false
            }

            if let newCapabilities {
                let willDropDrag = state.capabilities.drag.isAvailable && !newCapabilities.drag.isAvailable
                if willDropDrag {
                    let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .dragCapabilityDropped, sequence: UInt64.max, now: now)
                    if res == .connectionFaulted {
                        state.capabilities = newCapabilities
                        state.controlState = .fault(reason: "清理手势写入故障", recoverable: true)
                        state.activeGesture = nil
                        Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
                        Self.syncIntentDedupEpochIfChangedLocked(&state)
                        state.stateRevision &+= 1
                        return false
                    } else if res != .committed {
                        Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
                        if !Self.isActiveConnectionOpenLocked(state) {
                            state.capabilities = newCapabilities
                            state.controlState = .fault(reason: "放弃手势关闭受污染连接", recoverable: true)
                            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
                            Self.syncIntentDedupEpochIfChangedLocked(&state)
                            state.stateRevision &+= 1
                            return false
                        }
                    } else {
                        state.activeGesture = nil
                    }
                }
                state.capabilities = newCapabilities
            }

            if state.requiresFreshFrameForControl || state.latestFrameSessionGeneration != state.session.generation {
                state.controlState = .awaitingBinding(reason: "需先核对当前会话新画面，暂未开放输入")
            } else {
                state.controlState = .ready
            }
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return true
        }
    }

    /// 权限提升：写入同机绑定证明，强制携带非可选 `expectedSession` 与 `expectedConnectionEpoch`。
    @discardableResult
    public func setBindingProof(
        _ proof: BindingProof,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64
    ) -> Bool {
        stateLock.withLock { state in
            guard expectedSession == state.session,
                  expectedConnectionEpoch == state.connectionEpoch,
                  Self.isActiveConnectionOpenLocked(state) else {
                return false
            }
            state.bindingProof = proof
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            state.stateRevision &+= 1
            return true
        }
    }

    /// 同机证明失效：递增会话代次、丢弃旧证明与旧画布绑定、撤权并清空待消费令牌。
    public func invalidateBinding(reason: String) {
        stateLock.withLock { state in
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            state.bindingProof = nil
            state.expectedSurfaceBinding = nil
            state.session = state.session.nextGeneration()
            state.videoState = .waiting
            state.videoInputFrozen = false
            state.requiresFreshFrameForControl = true
            state.activePresentation = nil
            state.latestFrame = nil
            state.latestFrameSessionGeneration = nil
            state.geometryID = 0
            state.acceptedFrameIDsForCurrentGeometry.removeAll()
            state.highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            state.controlState = state.isViewOnly
                ? .disabled(reason: "仅投屏模式已关闭控制")
                : .awaitingBinding(reason: reason)
            Self.revokeAuthorizationLocked(&state, reason: reason)
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 权限提升：原子授予新的单调输入授权序号，强制携带非可选 `expectedSession`、`expectedConnectionEpoch` 与 `expectedAuthorizationSequence`。
    @discardableResult
    public func grantAuthorization(
        owner: InputOwner,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        expectedAuthorizationSequence: UInt64
    ) -> UInt64? {
        let now = clock.nowNanoseconds()
        return stateLock.withLock { state in
            guard expectedSession == state.session,
                  expectedConnectionEpoch == state.connectionEpoch,
                  expectedAuthorizationSequence == state.authorizationState.sequence,
                  !state.isViewOnly,
                  !state.config.isPermanentlyViewOnly,
                  state.screenLockState.allowsRegularInput,
                  state.videoState.isReady,
                  state.latestFrameSessionGeneration == state.session.generation,
                  state.latestFrame != nil,
                  !state.videoInputFrozen,
                  !state.requiresFreshFrameForControl,
                  state.controlState.isReady,
                  Self.isActiveConnectionOpenLocked(state) else {
                return nil
            }
            if state.config.bindingRequired {
                guard let proof = state.bindingProof, proof.isValid(at: now) else {
                    return nil
                }
            }
            if state.config.requiresPresentationEvidence {
                guard Self.isPresentationValidLocked(state) else {
                    return nil
                }
            }
            if state.activeGesture != nil {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .ownerTakeover, sequence: UInt64.max, now: now)
                if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
                    Self.revokeAuthorizationLocked(&state, reason: "重新授权前未能可信结束手势")
                    Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
                    Self.syncIntentDedupEpochIfChangedLocked(&state)
                    state.stateRevision &+= 1
                    return nil
                }
                state.activeGesture = nil
            }

            let nextSeq = state.authorizationState.sequence &+ 1
            state.authorizationState = .authorized(sequence: nextSeq, owner: owner)
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return nextSeq
        }
    }

    /// 原子撤权：推进单调授权序号、按策略清理或污染关闭活跃手势、销毁全部待消费令牌。
    @discardableResult
    public func revokeAuthorization(
        allowTrustedCancel: Bool = true,
        reason: String = "输入授权已撤销"
    ) -> UInt64 {
        let now = clock.nowNanoseconds()
        return stateLock.withLock { state in
            if allowTrustedCancel {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .targetSwitchOrFocusLoss, sequence: UInt64.max, now: now)
                if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
                } else {
                    state.activeGesture = nil
                }
            } else {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            }
            Self.revokeAuthorizationLocked(&state, reason: reason)
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return state.authorizationState.sequence
        }
    }

    /// 切换操作者所有权（人工接管先撤销旧持有者并清理其手势）。
    @discardableResult
    public func claimOwnership(_ newOwner: InputOwner, humanTakeover: Bool = false) -> UInt64 {
        let now = clock.nowNanoseconds()
        return stateLock.withLock { state in
            if state.authorizationState.activeOwner?.id == newOwner.id,
               state.authorizationState.isAuthorized,
               !humanTakeover {
                return state.authorizationState.sequence
            }
            let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .ownerTakeover, sequence: UInt64.max, now: now)
            if res != .committed {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            } else {
                state.activeGesture = nil
            }
            let nextSeq = state.authorizationState.sequence &+ 1
            if state.authorizationState.isAuthorized
                && !state.isViewOnly
                && state.screenLockState.allowsRegularInput
                && Self.isActiveConnectionOpenLocked(state) {
                state.authorizationState = .authorized(
                    sequence: humanTakeover ? (nextSeq &+ 1) : nextSeq,
                    owner: newOwner
                )
            } else {
                state.authorizationState = .revoked(
                    sequence: nextSeq,
                    reason: humanTakeover ? "人工接管撤权" : "所有权切换撤权"
                )
            }
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return state.authorizationState.sequence
        }
    }

    /// 会话失效并进入重连：递增会话代次、丢弃旧绑定证明与旧画布绑定、撤权并销毁全部待消费令牌。
    @discardableResult
    public func invalidateSessionAndBeginReconnect(
        reason: String,
        recoverable: Bool,
        keepVideoFrozen: Bool = true
    ) -> SessionKey {
        stateLock.withLock { state in
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            state.session = state.session.nextGeneration()
            state.bindingProof = nil
            state.expectedSurfaceBinding = nil
            state.activePresentation = nil
            state.acceptedFrameIDsForCurrentGeometry.removeAll()
            state.highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            state.requiresFreshFrameForControl = true
            let lastTime = state.latestFrame?.receivedAtNanoseconds
            if keepVideoFrozen {
                state.videoState = .interrupted(reason: reason, lastFrameAtNanoseconds: lastTime)
            } else {
                state.videoState = .interrupted(reason: reason, lastFrameAtNanoseconds: lastTime)
                state.latestFrame = nil
                state.latestFrameSessionGeneration = nil
                state.geometryID = 0
            }
            if !state.isViewOnly {
                state.controlState = .fault(reason: reason, recoverable: recoverable)
            }
            Self.revokeAuthorizationLocked(&state, reason: reason)
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return state.session
        }
    }

    /// 传输恢复：受非可选预期护栏保护；凡未能满足控制前提或显式降级均无条件放弃手势并撤权。
    @discardableResult
    public func markRecovered(
        controlReady wantsControlReady: Bool,
        bindingProof newProof: BindingProof? = nil,
        capabilities updatedCapabilities: Capabilities? = nil,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64
    ) -> Bool {
        let now = clock.nowNanoseconds()
        return stateLock.withLock { state in
            guard expectedSession == state.session,
                  expectedConnectionEpoch == state.connectionEpoch,
                  Self.isActiveConnectionOpenLocked(state) else {
                return false
            }
            if let newProof {
                state.bindingProof = newProof
            }
            if var updatedCapabilities {
                if state.isViewOnly {
                    let preservedVideo = updatedCapabilities.video
                    let preservedCapture = updatedCapabilities.capture
                    updatedCapabilities = Capabilities.viewOnly()
                    updatedCapabilities.video = preservedVideo
                    updatedCapabilities.capture = preservedCapture
                }
                state.capabilities = updatedCapabilities
            }
            let canEnableControl = wantsControlReady
                && !state.isViewOnly
                && !state.requiresFreshFrameForControl
                && state.latestFrameSessionGeneration == state.session.generation
                && (!state.config.bindingRequired || (state.bindingProof?.isValid(at: now) == true))

            if canEnableControl {
                state.controlState = .ready
            } else {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
                if state.isViewOnly {
                    state.controlState = .disabled(reason: "仅投屏模式已关闭控制")
                } else if state.requiresFreshFrameForControl || state.latestFrameSessionGeneration != state.session.generation {
                    state.controlState = .awaitingBinding(reason: "已恢复连接，等待核对新画面")
                } else if state.config.bindingRequired && state.bindingProof?.isValid(at: now) != true {
                    state.controlState = .awaitingBinding(reason: "已恢复连接，等待同机核对")
                } else {
                    state.controlState = .disabled(reason: "恢复态未开放控制")
                }
                if state.authorizationState.isAuthorized || !wantsControlReady {
                    Self.revokeAuthorizationLocked(
                        &state,
                        reason: wantsControlReady ? "恢复态未满足控制前提" : "恢复态未开放控制"
                    )
                }
            }
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return true
        }
    }

    /// 中断后开启新恢复代次并从空画面等待首帧。
    @discardableResult
    public func beginRecoveredSessionAwaitingFirstFrame(
        minimumGeneration: UInt64? = nil,
        bindingProof newBindingProof: BindingProof? = nil,
        controlReady: Bool = false,
        capabilities updatedCapabilities: Capabilities? = nil
    ) -> SessionKey {
        stateLock.withLock { state in
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            if let minimumGeneration, state.session.generation < minimumGeneration {
                state.session = SessionKey(deviceID: state.config.deviceID, generation: minimumGeneration)
            } else if state.videoState.isReady || state.videoState.isStopped || state.latestFrame != nil {
                state.session = state.session.nextGeneration()
            }
            state.latestFrame = nil
            state.latestFrameSessionGeneration = nil
            state.geometryID = 0
            state.expectedSurfaceBinding = nil
            state.activePresentation = nil
            state.acceptedFrameIDsForCurrentGeometry.removeAll()
            state.highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            state.videoState = .waiting
            state.videoInputFrozen = false
            state.requiresFreshFrameForControl = true
            state.bindingProof = newBindingProof

            var nextCaps = state.isViewOnly
                ? Capabilities.viewOnly()
                : (updatedCapabilities ?? state.capabilities)
            nextCaps.video = .unavailable(reason: "等待新会话首帧")
            nextCaps.capture = .unavailable(reason: "尚未收到新会话首帧")
            state.capabilities = nextCaps

            if state.isViewOnly {
                state.controlState = .disabled(reason: "仅投屏模式已关闭控制")
            } else if state.config.bindingRequired && newBindingProof == nil {
                state.controlState = .awaitingBinding(reason: "已恢复投屏会话，控制通道尚未核实")
            } else if controlReady && newBindingProof != nil {
                state.controlState = .awaitingBinding(reason: "已恢复连接，等待核对新画面")
            } else {
                state.controlState = .awaitingBinding(reason: "已恢复投屏会话，等待核对新画面与控制通道")
            }

            Self.revokeAuthorizationLocked(&state, reason: "进入新恢复会话等待首帧")
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return state.session
        }
    }

    /// 主动停止投屏：推进会话代次与连接纪元、关闭连接、清画面与绑定、进入 `.stopped`。
    public func stopMirroring(reason: String = "已停止投屏") {
        stateLock.withLock { state in
            state.session = state.session.nextGeneration()
            Self.closeActiveConnectionLocked(&state)
            state.connectionEpoch &+= 1
            state.bindingProof = nil
            state.expectedSurfaceBinding = nil
            state.activePresentation = nil
            state.latestFrame = nil
            state.latestFrameSessionGeneration = nil
            state.geometryID = 0
            state.acceptedFrameIDsForCurrentGeometry.removeAll()
            state.highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            state.videoState = .stopped(reason: reason)
            state.videoInputFrozen = false
            state.requiresFreshFrameForControl = true
            state.controlState = .disabled(reason: reason)
            Self.revokeAuthorizationLocked(&state, reason: reason)
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            state.activeGesture = nil
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 手动断开设备。
    public func disconnect(reason: String = "已手动断开") {
        stateLock.withLock { state in
            state.session = state.session.nextGeneration()
            Self.closeActiveConnectionLocked(&state)
            state.connectionEpoch &+= 1
            state.bindingProof = nil
            state.expectedSurfaceBinding = nil
            state.activePresentation = nil
            state.acceptedFrameIDsForCurrentGeometry.removeAll()
            state.highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            state.videoState = .interrupted(reason: reason, lastFrameAtNanoseconds: state.latestFrame?.receivedAtNanoseconds)
            state.videoInputFrozen = false
            state.requiresFreshFrameForControl = true
            state.controlState = .disabled(reason: reason)
            Self.revokeAuthorizationLocked(&state, reason: reason)
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            state.activeGesture = nil
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 显式取消活跃手势：通道可信时经唯一原子提交入口发送 `.touchCancel`，未可信或写入失败则关闭受污染连接。
    public func cancelActiveGesture(channelTrusted: Bool, sequence: UInt64 = UInt64.max) {
        let now = clock.nowNanoseconds()
        stateLock.withLock { state in
            if channelTrusted {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .explicitCancel, sequence: sequence, now: now)
                if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
                } else {
                    state.activeGesture = nil
                }
            } else {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            }
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    // MARK: - 一次性许可令牌签发与原子消费提交（Burn-Before-Verify）

    /// 签发一次性许可令牌：在单锁内完整校验上下文资格、同纪元 `intentID` 去重与容量上限。
    public func issuePermitToken(for intent: InputIntent) -> Result<InputPermitToken, InputRejectionReason> {
        let now = clock.nowNanoseconds()
        return stateLock.withLock { state in
            Self.syncIntentDedupEpochIfChangedLocked(&state)

            let context = intent.context
            if case .failure(let rejection) = Self.evaluateNormalInputEligibilityLocked(
                state: state,
                context: context,
                bindingProofID: state.bindingProof?.proofID,
                gestureID: intent.gestureID,
                action: intent.action,
                now: now
            ) {
                return .failure(rejection)
            }

            if state.issuedIntentIDs.contains(intent.intentID) {
                return .failure(.duplicateIntent(intentID: intent.intentID))
            }
            if state.outstandingTokens.count >= state.config.maxOutstandingTokens {
                return .failure(.permitCapacityExceeded)
            }
            if state.issuedIntentIDs.count >= state.config.maxTrackedIntentsPerEpoch {
                return .failure(.permitCapacityExceeded)
            }

            let tokenID = state.nextTokenID
            state.nextTokenID &+= 1
            let token = InputPermitToken(
                tokenID: tokenID,
                intentID: intent.intentID,
                context: context,
                bindingProofID: state.bindingProof?.proofID,
                gestureID: intent.gestureID,
                action: intent.action,
                sequence: intent.sequence,
                issuedAtNanoseconds: now
            )
            state.issuedIntentIDs.insert(intent.intentID)
            state.outstandingTokens[tokenID] = token
            state.stateRevision &+= 1
            return .success(token)
        }
    }

    /// 原子消费一次性令牌并同步写入控制连接（Burn-Before-Verify：先销毁、后校验、再写入）。
    public func consumeAndCommit(_ token: InputPermitToken) -> PermitCommitResult {
        let now = clock.nowNanoseconds()
        return stateLock.withLock { state in
            // 跨设备令牌绝不污染本机诊断表。
            if token.context.deviceID != state.config.deviceID {
                return .rejected(.deviceMismatch(expected: state.config.deviceID, actual: token.context.deviceID))
            }

            // Burn-Before-Verify：先从待消费池原子移除并永久作废，杜绝被拒令牌后续复活。
            guard let stored = state.outstandingTokens.removeValue(forKey: token.tokenID),
                  stored == token else {
                if let diag = state.tokenDiagnostics.lookup(token.tokenID),
                   diag == .consumed || diag == .deliveryUnknown {
                    return .rejected(.permitTokenAlreadyConsumed(tokenID: token.tokenID))
                }
                return .rejected(.permitTokenRevokedOrUnknown(tokenID: token.tokenID))
            }

            let mapped: (protocolPoint: NormalizedPoint?, videoPixel: VideoPixelPoint?)
            switch Self.evaluateNormalInputEligibilityLocked(
                state: state,
                context: token.context,
                bindingProofID: token.bindingProofID,
                gestureID: token.gestureID,
                action: token.action,
                now: now
            ) {
            case .failure(let rejection):
                state.tokenDiagnostics.record(token.tokenID, state: .rejectedOnCommit)
                state.stateRevision &+= 1
                return .rejected(rejection)
            case .success(let coords):
                mapped = coords
            }

            guard let bound = state.activeConnection,
                  bound.connection.isOpen,
                  bound.boundEpoch == state.connectionEpoch else {
                state.tokenDiagnostics.record(token.tokenID, state: .rejectedOnCommit)
                state.stateRevision &+= 1
                return .rejected(.transportDisconnected)
            }

            let resolvedProtocolPoint: NormalizedPoint?
            let resolvedVideoPixelPoint: VideoPixelPoint?
            if token.action == .touchCancel {
                resolvedProtocolPoint = mapped.protocolPoint ?? state.activeGesture?.lastProtocolPoint
                resolvedVideoPixelPoint = mapped.videoPixel
                    ?? state.activeGesture?.lastVideoPixelPoint
                    ?? Self.fallbackPixelPoint(for: state.latestFrame?.sourceSize)
            } else {
                resolvedProtocolPoint = mapped.protocolPoint
                resolvedVideoPixelPoint = mapped.videoPixel
            }

            let payload = InputCommandPayload(
                session: token.context.session,
                connectionEpoch: token.context.connectionEpoch,
                geometryID: token.context.geometryID,
                authorizationSequence: token.context.authorizationSequence,
                gestureID: token.gestureID,
                sequence: token.sequence,
                action: token.action,
                protocolPoint: resolvedProtocolPoint,
                videoPixelPoint: resolvedVideoPixelPoint,
                binding: state.activePresentation?.binding ?? token.context.binding,
                isCleanupCancel: false
            )
            let capability = CommitWriteCapability(
                deviceID: state.config.deviceID,
                session: token.context.session,
                connectionID: bound.connectionID,
                connectionEpoch: bound.boundEpoch,
                permitTokenID: token.tokenID,
                intentID: token.intentID,
                commitSequenceCandidate: state.commitSequence &+ 1,
                isCleanupCancel: false,
                stateRevision: state.stateRevision
            )

            let writeOutcome = bound.connection.write(payload, capability: capability)
            switch writeOutcome {
            case .committed:
                state.commitSequence &+= 1
                state.lastDispatchedAtNanoseconds = now
                let record = InputDispatchRecord(
                    commitSequence: state.commitSequence,
                    permitTokenID: token.tokenID,
                    intentID: token.intentID,
                    connectionID: bound.connectionID,
                    payload: payload,
                    committedAtNanoseconds: now
                )
                state.tokenDiagnostics.record(token.tokenID, state: .consumed)
                Self.commitGestureTransitionLocked(
                    &state,
                    token: token,
                    protocolPoint: resolvedProtocolPoint,
                    videoPixelPoint: resolvedVideoPixelPoint
                )
                state.stateRevision &+= 1
                return .committed(record: record)

            case .notSent(let reason):
                bound.connection.close()
                state.activeConnection = nil
                state.connectionEpoch &+= 1
                state.controlState = state.isViewOnly
                    ? .disabled(reason: "仅投屏模式已关闭控制")
                    : .fault(reason: reason, recoverable: true)
                state.bindingProof = nil
                state.activeGesture = nil
                Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
                state.tokenDiagnostics.record(token.tokenID, state: .rejectedOnCommit)
                Self.syncIntentDedupEpochIfChangedLocked(&state)
                state.stateRevision &+= 1
                return .rejected(.transportDisconnected)

            case .deliveryUnknown(let reason):
                bound.connection.close()
                state.activeConnection = nil
                state.connectionEpoch &+= 1
                state.controlState = state.isViewOnly
                    ? .disabled(reason: "仅投屏模式已关闭控制")
                    : .fault(reason: reason, recoverable: true)
                state.bindingProof = nil
                state.activeGesture = nil
                Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
                state.tokenDiagnostics.record(token.tokenID, state: .deliveryUnknown)
                Self.syncIntentDedupEpochIfChangedLocked(&state)
                state.stateRevision &+= 1
                return .deliveryUnknown(sequence: token.sequence, connectionID: bound.connectionID, reason: reason)
            }
        }
    }

    // MARK: - PR 2 内部过渡辅助（仅供尚未迁移的旧桥接/测试垫片使用，PR 3b 随垫片一并移除）

    /// 仅供 PR 2 过渡期 `DeviceSession` 旧垫片使用：在无新连接时替换连接并保留首帧标记。
    internal func attachLegacyCompatibilityConnection(_ connection: any ControlConnection, preserveFreshFrame: Bool) -> UInt64? {
        stateLock.withLock { state in
            guard !state.everAttachedConnectionIDs.contains(connection.connectionID),
                  connection.isOpen else {
                return nil
            }
            let wasFresh = !state.requiresFreshFrameForControl
            state.hasEverAttachedConnection = true
            Self.closeActiveConnectionLocked(&state)
            state.connectionEpoch &+= 1
            state.everAttachedConnectionIDs.insert(connection.connectionID)
            state.activeConnection = BoundConnection(
                connection: connection,
                connectionID: connection.connectionID,
                boundEpoch: state.connectionEpoch
            )
            if preserveFreshFrame && wasFresh {
                state.requiresFreshFrameForControl = false
            }
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            state.activeGesture = nil
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return state.connectionEpoch
        }
    }

    /// 仅供 PR 2 过渡期 `ScrcpySessionDriver` 在 `setViewOnly(true) -> setViewOnly(false)` 期间同步恢复旧代次元数据帧（PR 3a 迁移后 PR 3b 删除）。
    internal func applyLegacyViewOnlyRestoreIfNeeded(
        fallbackSize: PixelSize,
        fallbackOrientation: VideoOrientation,
        fallbackCrop: NormalizedRect,
        capabilities: Capabilities?,
        owner: InputOwner
    ) {
        let now = clock.nowNanoseconds()
        stateLock.withLock { state in
            guard !state.isViewOnly, Self.isActiveConnectionOpenLocked(state) else { return }
            if state.latestFrameSessionGeneration != state.session.generation || state.latestFrame == nil {
                state.geometryID &+= 1
                let syntheticFrame = FrameSnapshot(
                    session: state.session,
                    frameID: 1,
                    geometryID: state.geometryID,
                    sourceSize: fallbackSize,
                    orientation: fallbackOrientation,
                    activeCrop: fallbackCrop,
                    receivedAtNanoseconds: now,
                    presentedAtNanoseconds: nil
                )
                state.latestFrame = syntheticFrame
                state.latestFrameSessionGeneration = state.session.generation
                state.acceptedFrameIDsForCurrentGeometry.removeAll()
                state.acceptedFrameIDsForCurrentGeometry.insert(1)
                state.videoState = .ready
                state.videoInputFrozen = false
                state.requiresFreshFrameForControl = false
            }
            if var caps = capabilities {
                caps.video = .available
                caps.capture = .available
                state.capabilities = caps
            }
            state.controlState = .ready
            if state.config.authorizationPolicy == .authorizedUntilRevoked,
               !state.authorizationState.isAuthorized {
                let nextSeq = state.authorizationState.sequence &+ 1
                state.authorizationState = .authorized(sequence: nextSeq, owner: owner)
            }
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 仅供 PR 2 过渡期 `DeviceSession` 旧 `updateControl` / `markRecovered` 垫片在 `.authorizedUntilRevoked` 下承接未改写的旧桥接/旧测试（PR 3b 删除）。
    internal func restoreLegacyAuthorizedUntilRevokedIfEligible(owner: InputOwner) {
        let now = clock.nowNanoseconds()
        stateLock.withLock { state in
            guard state.config.authorizationPolicy == .authorizedUntilRevoked,
                  !state.authorizationState.isAuthorized,
                  !state.isViewOnly,
                  !state.config.isPermanentlyViewOnly,
                  state.screenLockState.allowsRegularInput,
                  state.videoState.isReady,
                  state.latestFrameSessionGeneration == state.session.generation,
                  !state.videoInputFrozen,
                  !state.requiresFreshFrameForControl,
                  state.controlState.isReady,
                  Self.isActiveConnectionOpenLocked(state) else {
                return
            }
            if state.config.bindingRequired, state.bindingProof?.isValid(at: now) != true {
                return
            }
            let nextSeq = state.authorizationState.sequence &+ 1
            state.authorizationState = .authorized(sequence: nextSeq, owner: owner)
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 仅供 PR 2 过渡期旧 `permitBox.update` / `revokePermitAndDrain` 垫片同步单锁内代次/冻结（PR 3b 删除）。
    internal func bumpGenerationForLegacyPermitBoxShim() {
        stateLock.withLock { state in
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state)
            state.session = state.session.nextGeneration()
            state.bindingProof = nil
            state.expectedSurfaceBinding = nil
            state.activePresentation = nil
            state.requiresFreshFrameForControl = true
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    // MARK: - 内部原子不变量实现（仅在 stateLock 内调用）

    private static func isActiveConnectionOpenLocked(_ state: PermitState) -> Bool {
        guard let bound = state.activeConnection else { return false }
        return bound.connection.isOpen && bound.boundEpoch == state.connectionEpoch
    }

    private static func isPresentationValidLocked(_ state: PermitState) -> Bool {
        guard let expected = state.expectedSurfaceBinding,
              let receipt = state.activePresentation,
              receipt.binding == expected,
              receipt.session == state.session,
              receipt.geometryID == state.geometryID,
              state.geometryID != 0,
              receipt.hasValidDisplayPresentationTimestamp else {
            return false
        }
        return true
    }

    private static func closeActiveConnectionLocked(_ state: inout PermitState) {
        if let bound = state.activeConnection {
            bound.connection.close()
        }
        state.activeConnection = nil
    }

    private static func abandonActiveGestureUntrustedIfPresentLocked(_ state: inout PermitState) {
        guard state.activeGesture != nil else { return }
        state.activeGesture = nil
        if isActiveConnectionOpenLocked(state) {
            closeActiveConnectionLocked(&state)
            state.connectionEpoch &+= 1
            if !state.isViewOnly {
                state.controlState = .fault(reason: "未可信释放活跃手势，已关闭受污染连接", recoverable: true)
            }
            state.bindingProof = nil
        }
    }

    private static func revokeAuthorizationLocked(_ state: inout PermitState, reason: String) {
        let nextSeq = state.authorizationState.sequence &+ 1
        state.authorizationState = .revoked(sequence: nextSeq, reason: reason)
    }

    private static func purgeOutstandingTokensLocked(_ state: inout PermitState, reason: TokenDiagnosticState) {
        for tokenID in state.outstandingTokens.keys {
            state.tokenDiagnostics.record(tokenID, state: reason)
        }
        state.outstandingTokens.removeAll(keepingCapacity: false)
    }

    private static func syncIntentDedupEpochIfChangedLocked(_ state: inout PermitState) {
        let current = IntentEpochKey(
            gen: state.session.generation,
            conn: state.connectionEpoch,
            auth: state.authorizationState.sequence,
            geo: state.geometryID
        )
        if current != state.issuedIntentEpoch {
            state.issuedIntentEpoch = current
            state.issuedIntentIDs.removeAll(keepingCapacity: false)
            state.committedTouchDownGestureIDsInEpoch.removeAll(keepingCapacity: false)
        }
    }

    private static func evaluateNormalInputEligibilityLocked(
        state: PermitState,
        context: InputContext,
        bindingProofID: UUID?,
        gestureID: UUID?,
        action: InputAction,
        now: UInt64
    ) -> Result<(protocolPoint: NormalizedPoint?, videoPixel: VideoPixelPoint?), InputRejectionReason> {
        if context.deviceID != state.config.deviceID {
            return .failure(.deviceMismatch(expected: state.config.deviceID, actual: context.deviceID))
        }
        if state.isViewOnly {
            let reason = state.capabilities[action.requiredCapability].reason ?? "仅投屏模式已阻断输入"
            return .failure(.viewOnlyBlocked(reason: reason))
        }
        if !state.screenLockState.allowsRegularInput {
            return .failure(.screenLocked(state: state.screenLockState))
        }
        if context.session != state.session {
            return .failure(.staleSession(expected: state.session.generation, actual: context.session.generation))
        }
        guard isActiveConnectionOpenLocked(state) else {
            return .failure(.transportDisconnected)
        }
        if context.connectionEpoch != state.connectionEpoch {
            return .failure(.staleConnectionEpoch(expected: state.connectionEpoch, actual: context.connectionEpoch))
        }
        guard case .authorized(let authSeq, let activeOwner) = state.authorizationState,
              context.authorizationSequence == authSeq else {
            return .failure(.unauthorizedOrRevoked(expected: state.authorizationState.sequence, actual: context.authorizationSequence))
        }
        if activeOwner.id != context.owner.id {
            return .failure(.ownerMismatch)
        }
        if !state.videoState.isReady
            || state.videoInputFrozen
            || state.requiresFreshFrameForControl
            || state.latestFrame == nil
            || state.latestFrameSessionGeneration != state.session.generation {
            return .failure(.videoNotReady)
        }
        if !state.controlState.isReady {
            let reason: String
            switch state.controlState {
            case .disabled(let msg), .awaitingAuthorization(let msg), .awaitingBinding(let msg), .fault(let msg, _):
                reason = msg
            case .ready:
                reason = "控制不可用"
            }
            return .failure(.controlNotReady(reason: reason))
        }
        if state.config.bindingRequired {
            guard let proof = state.bindingProof, proof.isValid(at: now) else {
                return .failure(.bindingMissingOrExpired)
            }
            if let expectedProofID = bindingProofID, proof.proofID != expectedProofID {
                return .failure(.bindingMissingOrExpired)
            }
        }
        let requiredCap = action.requiredCapability
        let capState = state.capabilities[requiredCap]
        if !capState.isAvailable {
            return .failure(.capabilityUnavailable(capability: requiredCap, reason: capState.reason ?? "当前能力不可用"))
        }
        guard let frame = state.latestFrame,
              state.geometryID != 0,
              frame.orientation.isKnown,
              frame.sourceSize.isValid,
              frame.activeCrop.isValid else {
            return .failure(.unknownGeometry)
        }
        if context.geometryID != state.geometryID {
            return .failure(.geometryMismatch(expected: state.geometryID, actual: context.geometryID))
        }
        if state.config.requiresPresentationEvidence {
            guard isPresentationValidLocked(state),
                  let ctxBinding = context.binding,
                  ctxBinding == state.activePresentation?.binding else {
                return .failure(.presentationPendingOrMismatch)
            }
        } else if let ctxBinding = context.binding {
            guard isPresentationValidLocked(state),
                  ctxBinding == state.activePresentation?.binding else {
                return .failure(.presentationPendingOrMismatch)
            }
        }

        switch action {
        case .touchDown:
            guard let gid = gestureID,
                  state.activeGesture == nil,
                  !state.committedTouchDownGestureIDsInEpoch.contains(gid) else {
                return .failure(.gestureMismatch)
            }
        case .tap, .hold:
            // 禁止在活跃手势期间穿插复合触控动作（防止单指针 DOWN/UP 撕裂进行中手势）。
            if state.activeGesture != nil {
                return .failure(.gestureMismatch)
            }
        case .touchMove, .touchUp, .touchCancel:
            guard let gid = gestureID,
                  let active = state.activeGesture,
                  active.gestureID == gid,
                  active.session == state.session,
                  active.connectionEpoch == state.connectionEpoch,
                  active.geometryID == state.geometryID,
                  active.owner.id == context.owner.id,
                  active.authorizationSequence == authSeq else {
                return .failure(.gestureMismatch)
            }
            if let activeBinding = active.binding {
                let currentBinding = state.activePresentation?.binding ?? context.binding
                if currentBinding != activeBinding {
                    return .failure(.presentationPendingOrMismatch)
                }
            }
        case .home, .back, .keyDown, .keyUp, .commitText:
            break
        }

        var mappedProtocol: NormalizedPoint?
        var mappedPixel: VideoPixelPoint?
        if let displayPoint = action.normalizedPoint {
            guard displayPoint.isStrictlyInBounds else {
                return .failure(.outOfBounds)
            }
            guard let protocolPoint = CoordinateMapper.mapDisplayToProtocol(
                displayPoint: displayPoint,
                orientation: frame.orientation,
                activeCrop: frame.activeCrop
            ) else {
                return .failure(.unknownGeometry)
            }
            mappedProtocol = protocolPoint
            mappedPixel = CoordinateMapper.toVideoPixel(
                protocolPoint: protocolPoint,
                sourceSize: frame.sourceSize
            )
        }
        return .success((mappedProtocol, mappedPixel))
    }

    private static func commitGestureTransitionLocked(
        _ state: inout PermitState,
        token: InputPermitToken,
        protocolPoint: NormalizedPoint?,
        videoPixelPoint: VideoPixelPoint?
    ) {
        switch token.action {
        case .touchDown(let displayPoint):
            if let gid = token.gestureID {
                state.committedTouchDownGestureIDsInEpoch.insert(gid)
                state.activeGesture = ActiveGestureSnapshot(
                    gestureID: gid,
                    session: token.context.session,
                    connectionEpoch: token.context.connectionEpoch,
                    geometryID: token.context.geometryID,
                    owner: token.context.owner,
                    authorizationSequence: token.context.authorizationSequence,
                    binding: state.activePresentation?.binding ?? token.context.binding,
                    lastDisplayPoint: displayPoint,
                    lastProtocolPoint: protocolPoint,
                    lastVideoPixelPoint: videoPixelPoint
                )
            }
        case .touchMove(let displayPoint):
            if let active = state.activeGesture, active.gestureID == token.gestureID {
                state.activeGesture = ActiveGestureSnapshot(
                    gestureID: active.gestureID,
                    session: active.session,
                    connectionEpoch: active.connectionEpoch,
                    geometryID: active.geometryID,
                    owner: active.owner,
                    authorizationSequence: active.authorizationSequence,
                    binding: active.binding,
                    lastDisplayPoint: displayPoint,
                    lastProtocolPoint: protocolPoint ?? active.lastProtocolPoint,
                    lastVideoPixelPoint: videoPixelPoint ?? active.lastVideoPixelPoint
                )
            }
        case .touchUp, .touchCancel:
            if state.activeGesture?.gestureID == token.gestureID {
                state.activeGesture = nil
            }
        default:
            break
        }
    }

    private static func attemptCleanupTouchCancelLocked(
        _ state: inout PermitState,
        trigger: CleanupCancelTrigger,
        sequence: UInt64,
        now: UInt64
    ) -> CleanupCancelOutcome {
        guard trigger != .forbiddenUntrusted,
              let gesture = state.activeGesture,
              !state.isViewOnly,
              state.screenLockState.allowsRegularInput,
              state.videoState.isReady,
              state.latestFrame != nil,
              state.latestFrameSessionGeneration == state.session.generation,
              state.controlState.isReady,
              let bound = state.activeConnection,
              bound.connection.isOpen,
              bound.boundEpoch == state.connectionEpoch,
              gesture.session == state.session,
              gesture.connectionEpoch == state.connectionEpoch,
              case .authorized(let authSeq, let activeOwner) = state.authorizationState,
              gesture.authorizationSequence == authSeq,
              gesture.owner.id == activeOwner.id else {
            return .skipped
        }
        if state.config.bindingRequired {
            guard let proof = state.bindingProof, proof.isValid(at: now) else {
                return .skipped
            }
        }

        let tokenID = state.nextTokenID
        state.nextTokenID &+= 1

        let payload = InputCommandPayload(
            session: gesture.session,
            connectionEpoch: gesture.connectionEpoch,
            geometryID: gesture.geometryID,
            authorizationSequence: gesture.authorizationSequence,
            gestureID: gesture.gestureID,
            sequence: sequence,
            action: .touchCancel,
            protocolPoint: gesture.lastProtocolPoint,
            videoPixelPoint: gesture.lastVideoPixelPoint ?? fallbackPixelPoint(for: state.latestFrame?.sourceSize),
            binding: gesture.binding,
            isCleanupCancel: true
        )
        let capability = CommitWriteCapability(
            deviceID: state.config.deviceID,
            session: gesture.session,
            connectionID: bound.connectionID,
            connectionEpoch: bound.boundEpoch,
            permitTokenID: tokenID,
            intentID: nil,
            commitSequenceCandidate: state.commitSequence &+ 1,
            isCleanupCancel: true,
            stateRevision: state.stateRevision
        )

        let writeOutcome = bound.connection.write(payload, capability: capability)
        switch writeOutcome {
        case .committed:
            state.commitSequence &+= 1
            state.lastDispatchedAtNanoseconds = now
            state.tokenDiagnostics.record(tokenID, state: .consumed)
            return .committed

        case .notSent(let reason):
            bound.connection.close()
            state.activeConnection = nil
            state.connectionEpoch &+= 1
            state.controlState = .fault(reason: reason, recoverable: true)
            state.bindingProof = nil
            state.tokenDiagnostics.record(tokenID, state: .rejectedOnCommit)
            return .connectionFaulted

        case .deliveryUnknown(let reason):
            bound.connection.close()
            state.activeConnection = nil
            state.connectionEpoch &+= 1
            state.controlState = .fault(reason: reason, recoverable: true)
            state.bindingProof = nil
            state.tokenDiagnostics.record(tokenID, state: .deliveryUnknown)
            return .connectionFaulted
        }
    }

    private static func fallbackPixelPoint(for size: PixelSize?) -> VideoPixelPoint? {
        guard let size, size.isValid else { return nil }
        return VideoPixelPoint(x: 0, y: 0, videoWidth: size.width, videoHeight: size.height)
    }

    private static func makeSnapshotLocked(_ state: PermitState) -> PermitStateSnapshot {
        PermitStateSnapshot(
            stateRevision: state.stateRevision,
            deviceID: state.config.deviceID,
            platform: state.config.platform,
            session: state.session,
            connectionEpoch: state.connectionEpoch,
            activeConnectionID: state.activeConnection?.connectionID,
            isViewOnly: state.isViewOnly,
            isPermanentlyViewOnly: state.config.isPermanentlyViewOnly,
            screenLockState: state.screenLockState,
            authorizationPolicy: state.config.authorizationPolicy,
            authorizationState: state.authorizationState,
            videoState: state.videoState,
            videoInputFrozen: state.videoInputFrozen,
            requiresFreshFrameForControl: state.requiresFreshFrameForControl,
            controlState: state.controlState,
            capabilities: state.capabilities,
            geometryID: state.geometryID,
            latestFrame: state.latestFrame,
            latestFrameSessionGeneration: state.latestFrameSessionGeneration,
            acceptedFrameIDsForCurrentGeometry: state.acceptedFrameIDsForCurrentGeometry.set,
            bindingRequired: state.config.bindingRequired,
            bindingProof: state.bindingProof,
            requiresPresentationEvidence: state.config.requiresPresentationEvidence,
            expectedSurfaceBinding: state.expectedSurfaceBinding,
            activePresentation: state.activePresentation,
            highestPresentedFrameBySurface: state.highestPresentedFrameBySurface,
            lastAcceptedPresentedAt: state.lastAcceptedPresentedAt,
            activeGesture: state.activeGesture,
            outstandingTokenCount: state.outstandingTokens.count,
            commitSequence: state.commitSequence,
            lastDispatchedAtNanoseconds: state.lastDispatchedAtNanoseconds
        )
    }
}

// MARK: - 3. SessionOrchestrationStore（非安全会话编排态：与许可状态机零字段重叠）

/// 非安全会话编排态快照（与 `PermitStateSnapshot` 严格零字段重叠）。
public struct SessionOrchestrationSnapshot: Sendable, Equatable {
    public let revision: UInt64
    public let record: DeviceRecord
    public let qualityTier: QualityTier
    public let reconnectStatus: ReconnectStatus
    public let consecutiveFailureCount: Int
    public let isOnline: Bool
    public let timingMetrics: FrameTimingMetrics

    public init(
        revision: UInt64,
        record: DeviceRecord,
        qualityTier: QualityTier,
        reconnectStatus: ReconnectStatus,
        consecutiveFailureCount: Int,
        isOnline: Bool,
        timingMetrics: FrameTimingMetrics
    ) {
        self.revision = revision
        self.record = record
        self.qualityTier = qualityTier
        self.reconnectStatus = reconnectStatus
        self.consecutiveFailureCount = consecutiveFailureCount
        self.isOnline = isOnline
        self.timingMetrics = timingMetrics
    }
}

/// 仅托管与输入安全无关的编排与诊断状态（设备元数据、画质档位、重连退避状态、在线标记与帧延迟统计）。
/// 绝不存储或缓存任何输入许可、代次、连接纪元、授权或呈现门禁字段。
public final class SessionOrchestrationStore: @unchecked Sendable {
    private struct Storage {
        var revision: UInt64 = 1
        var record: DeviceRecord
        var qualityTier: QualityTier
        var reconnectStatus: ReconnectStatus = .idle
        var consecutiveFailureCount: Int = 0
        var isOnline: Bool = true
        var timingMetrics = FrameTimingMetrics()
    }

    private let lock: OSAllocatedUnfairLock<Storage>

    public init(record: DeviceRecord, initialTier: QualityTier = .preview) {
        self.lock = OSAllocatedUnfairLock(
            initialState: Storage(record: record, qualityTier: initialTier)
        )
    }

    public func snapshot() -> SessionOrchestrationSnapshot {
        lock.withLock { storage in
            SessionOrchestrationSnapshot(
                revision: storage.revision,
                record: storage.record,
                qualityTier: storage.qualityTier,
                reconnectStatus: storage.reconnectStatus,
                consecutiveFailureCount: storage.consecutiveFailureCount,
                isOnline: storage.isOnline,
                timingMetrics: storage.timingMetrics
            )
        }
    }

    public func updateRecord(_ transform: @Sendable (inout DeviceRecord) -> Void) {
        lock.withLock { storage in
            transform(&storage.record)
            storage.revision &+= 1
        }
    }

    public func setQualityTier(_ tier: QualityTier) {
        lock.withLock { storage in
            storage.qualityTier = tier
            storage.revision &+= 1
        }
    }

    public func recordFrameGenerated(at timestamp: UInt64) {
        lock.withLock { storage in
            storage.isOnline = true
            storage.timingMetrics.generatedFrameCount &+= 1
            storage.timingMetrics.lastGeneratedAtNanoseconds = timestamp
            storage.revision &+= 1
        }
    }

    public func recordPresentationOutcome(_ outcome: PresentationRecordOutcome, receipt: PresentationReceipt) {
        lock.withLock { storage in
            switch outcome {
            case .accepted:
                if let submittedAt = receipt.submittedAtNanoseconds {
                    storage.timingMetrics.submittedFrameCount &+= 1
                    storage.timingMetrics.lastSubmittedAtNanoseconds = submittedAt
                    storage.timingMetrics.lastSubmitLatencyNanoseconds = receipt.submitLatencyNanoseconds
                }
                if let presentedAt = receipt.presentedAtNanoseconds {
                    storage.timingMetrics.presentedFrameCount &+= 1
                    storage.timingMetrics.lastPresentedAtNanoseconds = presentedAt
                    storage.timingMetrics.lastPresentLatencyNanoseconds = receipt.presentationLatencyNanoseconds
                }
            case .duplicate:
                storage.timingMetrics.duplicatePresentationReceiptCount &+= 1
            case .missingDisplayTimestamp:
                storage.timingMetrics.missingDisplayTimestampReceiptCount &+= 1
                storage.timingMetrics.rejectedPresentationReceiptCount &+= 1
            case .rejected:
                storage.timingMetrics.rejectedPresentationReceiptCount &+= 1
            }
            storage.revision &+= 1
        }
    }

    @discardableResult
    public func recordReconnectFailure(
        reason: String,
        recoverable: Bool,
        newTransport: TransportKind?,
        policy: ReconnectPolicy
    ) -> ReconnectStatus {
        lock.withLock { storage in
            if let newTransport {
                storage.record.transport = newTransport
            }
            if recoverable {
                storage.consecutiveFailureCount += 1
            } else {
                storage.consecutiveFailureCount = policy.retryDelaysSeconds.count + 1
            }
            let status = policy.nextStatus(
                afterFailureCount: storage.consecutiveFailureCount,
                recoverable: recoverable,
                reason: reason
            )
            storage.reconnectStatus = status
            if case .manualRecoveryRequired = status {
                storage.isOnline = false
            }
            storage.revision &+= 1
            return status
        }
    }

    public func markRecovered(verifiedIdentity: DeviceIdentityToken?) {
        lock.withLock { storage in
            if let verifiedIdentity {
                storage.record.verifiedIdentity = verifiedIdentity
            }
            storage.consecutiveFailureCount = 0
            storage.reconnectStatus = .idle
            storage.isOnline = true
            storage.revision &+= 1
        }
    }

    public func markOfflineAndIdle() {
        lock.withLock { storage in
            storage.isOnline = false
            storage.reconnectStatus = .idle
            storage.revision &+= 1
        }
    }
}

// MARK: - 4. SnapshotBroadcaster（锁外单调快照扇出）

/// 锁外异步单调广播会话快照（绝不在 `DevicePermitStateMachine` 锁内回调订阅方，且保证订阅方观测到的状态版本单调不倒退）。
public final class SnapshotBroadcaster: @unchecked Sendable {
    private struct SubscriberEntry {
        let continuation: AsyncStream<SessionSnapshot>.Continuation
        let minPermitRevision: UInt64
    }

    private struct State {
        var continuations: [UUID: SubscriberEntry] = [:]
        var lastPublishedPermitRevision: UInt64 = 0
        var lastPublishedOrchestrationRevision: UInt64 = 0
    }

    private let stateLock: OSAllocatedUnfairLock<State>
    private let broadcastQueue: DispatchQueue

    public init(deviceID: UUID) {
        self.stateLock = OSAllocatedUnfairLock(initialState: State())
        self.broadcastQueue = DispatchQueue(
            label: "com.flyn.device.snapshots.\(deviceID.uuidString)",
            qos: .utility
        )
    }

    public func subscribe(initialSnapshot: SessionSnapshot) -> AsyncStream<SessionSnapshot> {
        let token = UUID()
        return AsyncStream { continuation in
            continuation.yield(initialSnapshot)
            self.stateLock.withLock { state in
                state.continuations[token] = SubscriberEntry(
                    continuation: continuation,
                    minPermitRevision: initialSnapshot.permitStateRevision
                )
            }
            continuation.onTermination = { [weak self] _ in
                _ = self?.stateLock.withLock { state in
                    state.continuations.removeValue(forKey: token)
                }
            }
        }
    }

    /// 按状态版本单调性在专用串行队列上锁外投递快照。
    public func publish(
        _ snapshotProvider: @escaping @Sendable () -> (snapshot: SessionSnapshot, permitRevision: UInt64, orchestrationRevision: UInt64)
    ) {
        broadcastQueue.async { [weak self] in
            guard let self else { return }
            let produced = snapshotProvider()
            let targets: [AsyncStream<SessionSnapshot>.Continuation] = self.stateLock.withLock { state in
                if produced.permitRevision < state.lastPublishedPermitRevision {
                    return []
                }
                if produced.permitRevision == state.lastPublishedPermitRevision
                    && produced.orchestrationRevision < state.lastPublishedOrchestrationRevision {
                    return []
                }
                state.lastPublishedPermitRevision = produced.permitRevision
                state.lastPublishedOrchestrationRevision = produced.orchestrationRevision
                return state.continuations.values.compactMap { entry in
                    produced.permitRevision >= entry.minPermitRevision ? entry.continuation : nil
                }
            }
            for continuation in targets {
                continuation.yield(produced.snapshot)
            }
        }
    }
}
