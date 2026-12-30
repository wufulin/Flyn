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

/// 不可变输入上下文：在操作产生瞬间钉死归属设备、权威状态机实例、会话代次、连接纪元、授权序号、画面几何、操作者与画布绑定。
/// 入队、挂起、重建同设备状态机或唤醒后绝不迁移到新实例、新会话、新连接、新授权或新几何。
public struct InputContext: Sendable, Equatable, Hashable {
    public let deviceID: UUID
    public let stateMachineInstanceID: UUID
    public let session: SessionKey
    public let connectionEpoch: UInt64
    public let authorizationSequence: UInt64
    public let geometryID: UInt64
    public let owner: InputOwner
    public let binding: SurfaceBindingKey?

    public init(
        deviceID: UUID,
        stateMachineInstanceID: UUID = UUID(),
        session: SessionKey,
        connectionEpoch: UInt64,
        authorizationSequence: UInt64,
        geometryID: UInt64,
        owner: InputOwner,
        binding: SurfaceBindingKey? = nil
    ) {
        self.deviceID = deviceID
        self.stateMachineInstanceID = stateMachineInstanceID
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

/// 在权威临界区锁内、紧邻底层写入瞬间捕获的只读许可状态审计快照（零二次加锁、零回放重入）。
public struct PermitWriteAuditSnapshot: Sendable, Equatable {
    public let stateRevision: UInt64
    public let sessionGeneration: UInt64
    public let latestFrameSessionGeneration: UInt64?
    public let connectionEpoch: UInt64
    public let connectionID: UUID
    public let connectionBoundEpoch: UInt64
    public let isViewOnly: Bool
    public let screenLockState: ScreenLockState
    public let isAuthorized: Bool
    public let authorizationSequence: UInt64
    public let videoReady: Bool
    public let videoInputFrozen: Bool
    public let requiresFreshFrameForControl: Bool
    public let controlReady: Bool
    public let bindingSatisfied: Bool
    public let presentationSatisfied: Bool
    public let requiresPresentationEvidence: Bool
    public let contextBindingPresent: Bool
    public let geometryID: UInt64
    public let capabilityAvailable: Bool
    public let isCleanupCancel: Bool
}

/// 仅可由 `DevicePermitStateMachine` 在权威临界区锁内构造的一次性作用域写入能力凭据。
///
/// 安全约束（防重放、防跨实例伪造、防负载篡改）：
/// 1. 构造器为 `internal`，模块外部不可伪造；
/// 2. 引用语义一次性生命周期：绑定具体 `ControlConnection` 对象身份（`===`）与精确 `InputCommandPayload`，
///    `authorizeSingleWrite(on:payload:)` 原子将状态从 `.active` 消费为 `.consumed`；
/// 3. 状态机在 `write` 返回后、`stateLock` 释放前 `defer` 立即调用 `invalidateAfterWriteScope()`，
///    即使外部恶意连接保存该对象也绝不可在锁外或其他连接上重放。
public final class CommitWriteCapability: @unchecked Sendable {
    private enum GrantLifecycle {
        case active
        case consumed
        case expired
    }

    public let deviceID: UUID
    public let stateMachineInstanceID: UUID
    public let session: SessionKey
    public let connectionID: UUID
    public let connectionEpoch: UInt64
    public let permitTokenID: UInt64
    public let intentID: UUID?
    public let commitSequenceCandidate: UInt64
    public let isCleanupCancel: Bool
    public let stateRevision: UInt64
    public let auditSnapshot: PermitWriteAuditSnapshot

    private weak var boundConnection: (any ControlConnection)?
    private let expectedPayload: InputCommandPayload
    private let lifecycleLock = OSAllocatedUnfairLock<GrantLifecycle>(initialState: .active)

    internal init(
        deviceID: UUID,
        stateMachineInstanceID: UUID,
        session: SessionKey,
        connection: any ControlConnection,
        connectionID: UUID,
        connectionEpoch: UInt64,
        permitTokenID: UInt64,
        intentID: UUID?,
        commitSequenceCandidate: UInt64,
        isCleanupCancel: Bool,
        stateRevision: UInt64,
        expectedPayload: InputCommandPayload,
        auditSnapshot: PermitWriteAuditSnapshot
    ) {
        self.deviceID = deviceID
        self.stateMachineInstanceID = stateMachineInstanceID
        self.session = session
        self.boundConnection = connection
        self.connectionID = connectionID
        self.connectionEpoch = connectionEpoch
        self.permitTokenID = permitTokenID
        self.intentID = intentID
        self.commitSequenceCandidate = commitSequenceCandidate
        self.isCleanupCancel = isCleanupCancel
        self.stateRevision = stateRevision
        self.expectedPayload = expectedPayload
        self.auditSnapshot = auditSnapshot
    }

    /// 由 `ControlConnection.write(_:capability:)` 调用：原子核验具体连接对象身份、精确负载与一次性激活状态。
    public func authorizeSingleWrite(on connection: any ControlConnection, payload: InputCommandPayload) -> Bool {
        guard let bound = boundConnection, bound === connection else {
            return false
        }
        guard connection.connectionID == connectionID else {
            return false
        }
        guard payload == expectedPayload else {
            return false
        }
        return lifecycleLock.withLock { lifecycle in
            guard lifecycle == .active else { return false }
            lifecycle = .consumed
            return true
        }
    }

    internal func invalidateAfterWriteScope() {
        lifecycleLock.withLock { lifecycle in
            if lifecycle == .active {
                lifecycle = .expired
            }
        }
    }
}

/// 进程级控制连接独占登记表：确保任意单个 `ControlConnection` 对象实例在全进程生命周期内至多被一台状态机挂载一次，
/// 杜绝同一连接被多台状态机共享或重复挂载（使用弱引用避免内存泄漏）。
private final class ControlConnectionOwnershipRegistry: @unchecked Sendable {
    private struct WeakClaimEntry {
        weak var connection: (any ControlConnection)?
        let ownerMachineInstanceID: UUID
    }

    static let shared = ControlConnectionOwnershipRegistry()
    private let lock = OSAllocatedUnfairLock<[ObjectIdentifier: WeakClaimEntry]>(initialState: [:])

    func claimExclusiveOwnership(of connection: any ControlConnection, for machineInstanceID: UUID) -> Bool {
        let objID = ObjectIdentifier(connection)
        return lock.withLock { table in
            // 懒清理已释放对象的弱引用，避免长期运行堆积。
            if table.count >= 64 {
                table = table.filter { $0.value.connection != nil }
            }
            if let existing = table[objID], existing.connection === connection {
                return false
            }
            table[objID] = WeakClaimEntry(connection: connection, ownerMachineInstanceID: machineInstanceID)
            return true
        }
    }
}

/// 单次有效、不可重绑定的控制连接协议（由 `DevicePermitStateMachine` 独占托管）。
///
/// 硬不变量：
/// 1. 每个连接实例绑定唯一不可变 `connectionID`；全进程至多被一台状态机挂载一次，调用 `close()` 后永久终态；
/// 2. `write(_:capability:)` 必须先调用 `capability.authorizeSingleWrite(on: self, payload: payload)` 核验实例归属、负载与一次性作用域；
/// 3. 写入必须同步有界返回三态 `ControlWriteOutcome`，严禁在 `write` 同步栈内回调状态机或执行任意外部观察者闭包。
public protocol ControlConnection: AnyObject, Sendable {
    var connectionID: UUID { get }
    var isOpen: Bool { get }
    func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome
    func close()
}

/// 一次性输入许可令牌：仅可由 `DevicePermitStateMachine.issuePermitToken` 签发，
/// 绑定签发状态机实例身份（`stateMachineInstanceID`）与不可变 `InputContext`（含会话代次与连接纪元），
/// 在 `consumeAndCommit` 中先校验实例归属再采用 Burn-Before-Verify 一次性消耗。
public struct InputPermitToken: Sendable, Equatable, Hashable {
    public let stateMachineInstanceID: UUID
    public let tokenID: UInt64
    public let intentID: UUID
    public let context: InputContext
    public let bindingProofID: UUID?
    public let gestureID: UUID?
    public let action: InputAction
    public let sequence: UInt64
    public let issuedAtNanoseconds: UInt64

    internal init(
        stateMachineInstanceID: UUID,
        tokenID: UInt64,
        intentID: UUID,
        context: InputContext,
        bindingProofID: UUID?,
        gestureID: UUID?,
        action: InputAction,
        sequence: UInt64,
        issuedAtNanoseconds: UInt64
    ) {
        self.stateMachineInstanceID = stateMachineInstanceID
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

/// 每画布已确认真实呈现（或清理边界）的高水位标记（防止 `clearPresentation` 后重放旧帧、ABA 重绑回放及清空前生产的迟到帧回执）。
public struct PresentedFrameWaterMark: Sendable, Equatable, Hashable {
    public let sessionGeneration: UInt64
    public let frameID: UInt64
    public let isClearedFloor: Bool
    public let clearedAtNanoseconds: UInt64?

    public init(
        sessionGeneration: UInt64,
        frameID: UInt64,
        isClearedFloor: Bool = false,
        clearedAtNanoseconds: UInt64? = nil
    ) {
        self.sessionGeneration = sessionGeneration
        self.frameID = frameID
        self.isClearedFloor = isClearedFloor
        self.clearedAtNanoseconds = clearedAtNanoseconds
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
    public let stateMachineInstanceID: UUID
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
    public let geometryFreezeEpoch: UInt64
    public let presentationClearEpoch: UInt64
    public let requiresFreshFrameForControl: Bool
    public let controlState: ControlState
    public let capabilities: Capabilities
    public let geometryID: UInt64
    public let latestFrame: FrameSnapshot?
    public let latestFrameSessionGeneration: UInt64?
    public let acceptedFrameIDsForCurrentGeometry: Set<UInt64>
    public let acceptedFrameProducedAtByID: [UInt64: UInt64]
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
            stateMachineInstanceID: stateMachineInstanceID,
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
/// 3. 一次提交：同纪元 `intentID` 防重、同纪元 `gestureID` 唯一；令牌绑定状态机实例身份并采用 Burn-Before-Verify；
/// 4. 原子撤权与不可重绑定连接：撤权、连接关闭与最终写入在同一临界区锁内全序串行；`CommitWriteCapability` 严格绑定连接实例、负载与一次性作用域；
/// 5. 失败安全：锁屏状态默认 `.unknown`（fail-closed）、单调时间严格在锁内采样、撤权持久有效直至受护栏保护的显式重授权、`deliveryUnknown` 永久关连接并严禁重试。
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
        private(set) var producedAtByFrameID: [UInt64: UInt64] = [:]
        private var ring: [UInt64] = []
        private var head: Int = 0

        var set: Set<UInt64> {
            Set(producedAtByFrameID.keys)
        }

        mutating func insert(_ frameID: UInt64, producedAtNanoseconds: UInt64) {
            if producedAtByFrameID[frameID] != nil {
                producedAtByFrameID[frameID] = producedAtNanoseconds
                return
            }
            producedAtByFrameID[frameID] = producedAtNanoseconds
            if ring.count < Self.capacity {
                ring.append(frameID)
            } else {
                let evicted = ring[head]
                producedAtByFrameID.removeValue(forKey: evicted)
                ring[head] = frameID
                head = (head + 1) % Self.capacity
            }
        }

        func contains(_ frameID: UInt64) -> Bool {
            producedAtByFrameID[frameID] != nil
        }

        func producedAt(for frameID: UInt64) -> UInt64? {
            producedAtByFrameID[frameID]
        }

        mutating func removeAll() {
            producedAtByFrameID.removeAll(keepingCapacity: false)
            ring.removeAll(keepingCapacity: false)
            head = 0
        }
    }

    private struct LegacyPendingControlReady {
        let session: SessionKey
        let connectionEpoch: UInt64
        let capabilities: Capabilities
        let restoreLegacyAuthOnFirstFrame: Bool
    }

    private struct LegacyRestoreGeometry {
        let sourceSize: PixelSize
        let orientation: VideoOrientation
        let activeCrop: NormalizedRect
    }

    private enum ActiveConnectionProbeResult {
        case none
        case open
        case faultedNow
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
        let instanceID: UUID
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
        var geometryFreezeEpoch: UInt64 = 0
        var frozenAtGeometryID: UInt64? = nil
        var frozenAtNanoseconds: UInt64? = nil
        var presentationClearEpoch: UInt64 = 0
        var lastPresentationClearedAtNanoseconds: UInt64? = nil
        var requiresFreshFrameForControl: Bool = false
        /// R3 P1-4 / R4 P1-3：当前连接/冻结/重连/换代周期允许接收的视频帧生产时间单调下界，首个新帧到达后持久保留绝不清零。
        var minimumAcceptedFrameProducedAtNanoseconds: UInt64? = nil
        /// 是否曾接收过任何视频帧（用于限制旧 `frameID == 0` 流头仅在初始空启动时生效，R4 P1-5）。
        var hasEverAcceptedFrame: Bool = false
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
        /// R4 P1-1 / R5 P1-2：同纪元内已被显式按 `gestureID` 取消的手势墓碑集合（永不环形淘汰；达上限 fail-closed 拒绝新按下直至换纪元）。
        var cancelledGestureIDsInEpoch: Set<UUID> = []
        var cancelledGestureTombstoneOverflowedInEpoch: Bool = false

        var commitSequence: UInt64 = 0
        var lastDispatchedAtNanoseconds: UInt64? = nil
        /// 最近一次经权威状态机确立的有效输入操作者（保持可选，严禁在初始 `initialOwner == nil` 时捏造 `.localUser`，R6 P1-2 / R7 P0-5）。
        var lastKnownOwner: InputOwner?
        /// 一旦挂载过规范 `ControlConnection`（`attachControlConnection` 或规范构造器 `initialConnection`），
        /// 永久阻断一切无护栏废弃旧提权/换传输入口，防止旧路径把 A 的证明、能力或授权装到规范连接 B（R7 P0-3）。
        var canonicalConnectionEverAttached: Bool = false
        /// PR 2 过渡期单向永久锁存器（R6 P0-1 / P0-2 / P0-3）：一旦发生规范换连、显式断开、停投、显式禁控、故障收口或跨连接替换，
        /// 永久禁止旧兼容重挂、伪帧合成、待启控自动提升与自动续权，即使后续显式 `grantAuthorization` 亦绝不清零。
        var legacyCompatibilityPermanentlyRevoked: Bool = false
        /// PR 2 过渡期旧兼容标记：一旦发生显式撤权、锁屏撤权、画布重绑/清呈现、所有权撤权或断连，禁止普通 `updateControl(.ready)` 自动复活授权，直至显式 `grantAuthorization`。
        var legacyAutoAuthorizeBlockedByRevocation: Bool = false
        /// PR 2 过渡期旧兼容标记：会话重建/中断/停投/断开/绑定失效/冻结后，在真实新帧到达前禁止借旧几何合成伪帧恢复。
        var legacyViewOnlyRestoreBlockedUntilFreshFrame: Bool = false
        /// PR 2 过渡期仅投屏期间累计尚未被对应新几何帧抵消的流中旋转失效次数（支持连续旋转与多帧排队，归零前严禁恢复输入，R6 P0-5 / R7 P0-1）。
        var legacyPendingViewOnlyRotationFrames: UInt64 = 0
        /// PR 2 过渡期托管于权威单锁内的最近有效真实画面几何（供同源健康会话退出仅投屏时使用，避免与垫片影子副本漂移，R6 P0-5）。
        var legacyViewOnlyRestoreGeometry: LegacyRestoreGeometry? = nil
        /// PR 2 过渡期旧兼容待启控缓存（R5 P0-1 / P1-5 / R6 P0-4 / R7 P1-1）：严格托管于权威单锁内并绑定 `(session, connectionEpoch)`，换连、禁控或受护栏启控/恢复即原子清空。
        var legacyPendingControlReady: LegacyPendingControlReady? = nil
    }

    public let instanceID: UUID
    public let deviceID: UUID
    public let platform: DevicePlatform
    private let clock: any MonotonicClock
    private let stateLock: OSAllocatedUnfairLock<PermitState>

    public init(
        configuration: Configuration,
        clock: any MonotonicClock = SystemMonotonicClock(),
        initialConnection: (any ControlConnection)? = nil
    ) {
        let machineInstanceID = UUID()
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
            instanceID: machineInstanceID,
            session: initialSession,
            isViewOnly: effectiveViewOnly,
            screenLockState: configuration.initialScreenLockState,
            authorizationState: initialAuth,
            controlState: initialControl,
            capabilities: initialCaps,
            issuedIntentEpoch: IntentEpochKey(gen: 1, conn: 0, auth: initialAuth.sequence, geo: 0),
            lastKnownOwner: configuration.initialOwner
        )

        if let initialConnection,
           initialConnection.isOpen,
           ControlConnectionOwnershipRegistry.shared.claimExclusiveOwnership(of: initialConnection, for: machineInstanceID) {
            initialState.hasEverAttachedConnection = true
            initialState.connectionEpoch = 1
            initialState.everAttachedConnectionIDs.insert(initialConnection.connectionID)
            initialState.activeConnection = BoundConnection(
                connection: initialConnection,
                connectionID: initialConnection.connectionID,
                boundEpoch: 1
            )
            initialState.issuedIntentEpoch.conn = 1
            if !(initialConnection is LegacyTransportControlConnectionAdapter)
                && !(initialConnection is LegacyNoTransportPlaceholderConnection) {
                initialState.canonicalConnectionEverAttached = true
            }
        }

        self.instanceID = machineInstanceID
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

    internal var hasEverAttachedCanonicalConnection: Bool {
        stateLock.withLock { $0.canonicalConnectionEverAttached }
    }

    internal var hasPendingLegacyViewOnlyRotationFrames: Bool {
        stateLock.withLock { $0.legacyPendingViewOnlyRotationFrames > 0 }
    }

    public func currentInputContext(owner: InputOwner? = nil) -> InputContext {
        snapshot().currentInputContext(owner: owner)
    }

    // MARK: - 连接生命周期（全进程独占、不可重绑定 ControlConnection）

    /// 绑定一条全新的不可重绑定控制连接。曾出现过的 `connectionID`、已被他机占用的连接实例或已关闭连接一律拒绝。
    @discardableResult
    public func attachControlConnection(_ connection: any ControlConnection) -> UInt64? {
        stateLock.withLock { state in
            guard !state.everAttachedConnectionIDs.contains(connection.connectionID),
                  connection.isOpen,
                  ControlConnectionOwnershipRegistry.shared.claimExclusiveOwnership(of: connection, for: state.instanceID) else {
                return nil
            }
            let now = clock.nowNanoseconds()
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
            state.legacyPendingControlReady = nil
            state.canonicalConnectionEverAttached = true
            state.legacyCompatibilityPermanentlyRevoked = true
            state.legacyAutoAuthorizeBlockedByRevocation = true
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreGeometry = nil
            if isReconnect {
                state.requiresFreshFrameForControl = true
                Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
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
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            if allowTrustedCancel {
                _ = Self.attemptCleanupTouchCancelLocked(&state, trigger: .explicitCancel, sequence: UInt64.max, now: now, revokeAuthorizationOnFault: false)
            }
            Self.closeActiveConnectionLocked(&state)
            state.connectionEpoch &+= 1
            state.controlState = state.isViewOnly
                ? .disabled(reason: "仅投屏模式已关闭控制")
                : .disabled(reason: reason)
            state.bindingProof = nil
            state.legacyPendingControlReady = nil
            state.legacyCompatibilityPermanentlyRevoked = true
            state.legacyAutoAuthorizeBlockedByRevocation = true
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreGeometry = nil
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
            let now = clock.nowNanoseconds()
            state.screenLockState = newLockState
            if !newLockState.allowsRegularInput {
                // 锁屏或状态不明：严禁发 touchCancel；若存在未闭合远端手势则关闭受污染连接。
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
                state.legacyPendingControlReady = nil
                state.legacyPendingViewOnlyRotationFrames = 0
                state.legacyAutoAuthorizeBlockedByRevocation = true
                Self.revokeAuthorizationLocked(&state, reason: newLockState.userMessage)
                Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            }
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 切换仅投屏状态。关闭仅投屏时绝不绕过预期护栏提升能力或控制就绪，后续须显式调用受护栏的 `enableControl`。
    @discardableResult
    public func setViewOnly(
        _ enableViewOnly: Bool,
        reason: String = "仅投屏模式已关闭控制"
    ) -> Bool {
        stateLock.withLock { state in
            if state.config.isPermanentlyViewOnly && !enableViewOnly {
                return false
            }
            if enableViewOnly {
                let now = clock.nowNanoseconds()
                // PR 2 兼容：仅投屏切换期间放弃活跃手势仍强制关闭受污染连接并递增纪元，但不额外阻断未迁移 `ScrcpySessionDriver`
                // 在健康会话上 `setViewOnly(true) -> setViewOnly(false)` 的同源恢复（若此前已有撤权/故障/断连标记则保持阻断）。
                Self.abandonActiveGestureUntrustedIfPresentLocked(
                    &state,
                    now: now,
                    revokeAuthorization: false,
                    blockLegacyViewOnlyRestore: false
                )
                // 若外部旧传输（如 ScrcpySessionDriver.setViewOnly(true) 的 inputTransport.detach）已在切仅投屏前断开底层连接，
                // 在此收口释放已关闭适配器并推进连接纪元，避免僵尸关闭连接长期滞留于 activeConnection。
                if state.activeConnection != nil && !Self.isActiveConnectionOpenLocked(state) {
                    Self.closeActiveConnectionLocked(&state)
                    state.connectionEpoch &+= 1
                }
                state.isViewOnly = true
                state.legacyPendingControlReady = nil
                state.legacyPendingViewOnlyRotationFrames = 0
                state.session = state.session.nextGeneration()
                state.bindingProof = nil
                state.expectedSurfaceBinding = nil
                state.videoState = .waiting
                state.videoInputFrozen = false
                state.frozenAtGeometryID = nil
                state.frozenAtNanoseconds = nil
                state.requiresFreshFrameForControl = true
                Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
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
        expectedFreezeEpoch: UInt64? = nil,
        receivedAtNanoseconds: UInt64? = nil
    ) -> FrameSnapshot? {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            return Self.acceptFrameMetadataLocked(
                &state,
                frameSession: frameSession,
                frameID: frameID,
                allowZeroInitialFrameID: false,
                sourceSize: sourceSize,
                orientation: orientation,
                activeCrop: activeCrop,
                frameTag: frameTag,
                expectedGeometryID: expectedGeometryID,
                expectedFreezeEpoch: expectedFreezeEpoch,
                explicitReceivedAtNanoseconds: receivedAtNanoseconds,
                now: now
            )
        }
    }

    /// 仅供 PR 2 过渡期未迁移桥接驱动（`ScrcpySessionDriver`）在初始空会话首帧前写入 `frameID == 0` 流头元数据；
    /// 严禁在重连、冻结或已收过真实帧的会话上借 `frameID == 0` 绕过新帧要求（R4 P1-5，PR 3b 移除）。
    @available(*, deprecated, message: "PR 3b 将移除；PR 3a 迁移 ScrcpySessionDriver 首帧号为 >= 1 后删除")
    internal func acceptLegacyZeroHeaderFrameMetadataIfEmpty(
        session frameSession: SessionKey,
        sourceSize: PixelSize,
        orientation: VideoOrientation,
        activeCrop: NormalizedRect = .full,
        frameTag: String? = nil,
        receivedAtNanoseconds: UInt64? = nil
    ) -> FrameSnapshot? {
        stateLock.withLock { state in
            guard state.latestFrame == nil,
                  !state.hasEverAcceptedFrame,
                  !state.canonicalConnectionEverAttached,
                  !state.requiresFreshFrameForControl,
                  !state.videoInputFrozen,
                  !state.legacyViewOnlyRestoreBlockedUntilFreshFrame else { return nil }
            let now = clock.nowNanoseconds()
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
                expectedFreezeEpoch: nil,
                explicitReceivedAtNanoseconds: receivedAtNanoseconds,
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
        expectedFreezeEpoch: UInt64?,
        explicitReceivedAtNanoseconds: UInt64?,
        now: UInt64
    ) -> FrameSnapshot? {
        guard frameSession == state.session else { return nil }
        guard frameID > 0 || allowZeroInitialFrameID else { return nil }
        if let expectedFreezeEpoch, expectedFreezeEpoch != state.geometryFreezeEpoch {
            return nil
        }
        if let expectedGeometryID, expectedGeometryID < state.geometryID {
            return nil
        }
        // 旋转冻结期在途旧帧边界：携带冻结前几何或冻结前生产时间戳的在途旧帧严禁解除冻结！
        if state.videoInputFrozen {
            if let expectedGeometryID, let frozenGeo = state.frozenAtGeometryID, expectedGeometryID <= frozenGeo {
                return nil
            }
            if let explicitTS = explicitReceivedAtNanoseconds, let frozenAt = state.frozenAtNanoseconds, explicitTS < frozenAt {
                return nil
            }
        }
        // R3 P1-4 / R4 P1-3：当前连接/冻结/重连/换代周期的生产时间下界持久生效，首个新帧到达后也不得接收更早生产的迟到旧帧！
        if let minProducedAt = state.minimumAcceptedFrameProducedAtNanoseconds,
           let explicitTS = explicitReceivedAtNanoseconds,
           explicitTS < minProducedAt {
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

        let connProbe = Self.probeActiveConnectionOrFaultLocked(
            &state,
            now: now,
            reason: "控制连接已断开",
            revokeAuthorization: true
        )
        var faultedDuringGeometryCleanup = (connProbe == .faultedNow)
        if geometryChanged {
            if connProbe == .open && state.activeGesture != nil {
                let cancelRes = attemptCleanupTouchCancelLocked(&state, trigger: .midStreamRotationFreeze, sequence: UInt64.max, now: now, revokeAuthorizationOnFault: true)
                if cancelRes == .connectionFaulted {
                    faultedDuringGeometryCleanup = true
                } else if cancelRes != .committed {
                    abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: true)
                    faultedDuringGeometryCleanup = true
                } else {
                    state.activeGesture = nil
                }
            }
            state.activePresentation = nil
            state.acceptedFrameIDsForCurrentGeometry.removeAll()
            purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            state.geometryID &+= 1
        }

        let timestamp = explicitReceivedAtNanoseconds ?? now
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

        state.hasEverAcceptedFrame = true
        state.latestFrame = snapshot
        state.latestFrameSessionGeneration = state.session.generation
        if frameID > 0 {
            state.acceptedFrameIDsForCurrentGeometry.insert(frameID, producedAtNanoseconds: timestamp)
        }
        state.videoState = .ready
        state.videoInputFrozen = false
        state.frozenAtGeometryID = nil
        state.frozenAtNanoseconds = nil
        if !faultedDuringGeometryCleanup {
            if state.legacyPendingViewOnlyRotationFrames > 0 {
                state.legacyPendingViewOnlyRotationFrames -= 1
            }
            if state.legacyPendingViewOnlyRotationFrames == 0 {
                state.requiresFreshFrameForControl = false
                state.legacyViewOnlyRestoreBlockedUntilFreshFrame = false
                if !state.legacyCompatibilityPermanentlyRevoked {
                    state.legacyViewOnlyRestoreGeometry = LegacyRestoreGeometry(
                        sourceSize: sourceSize,
                        orientation: orientation,
                        activeCrop: activeCrop
                    )
                }
            }
        }
        state.capabilities.video = .available
        state.capabilities.capture = .available

        // R5 P0-1 / P1-5 / R6 P0-4 / P0-5 / R7 P0-1 / P0-4 / P0-5：
        // 若旧兼容会话在首帧前或仅投屏延迟旋转期间登记了待启控请求：
        // - 仍有未抵消的排队旋转帧（legacyPendingViewOnlyRotationFrames > 0）时保持待启控继续等待，绝不在中间帧提前放行错坐标输入；
        // - 仅当全部待旋转帧均已到达且归属 `(session, connectionEpoch)`、连接存活、未永久锁闭/未撤权/仍处 `.awaitingBinding` 时原子启控，
        //   且恢复授权必须存在明确的 `lastKnownOwner`（绝不捏造 `.localUser`）。
        if !faultedDuringGeometryCleanup && state.legacyPendingViewOnlyRotationFrames == 0,
           let pending = state.legacyPendingControlReady {
            state.legacyPendingControlReady = nil
            if !state.isViewOnly,
               !state.requiresFreshFrameForControl,
               !state.videoInputFrozen,
               !state.canonicalConnectionEverAttached,
               !state.legacyCompatibilityPermanentlyRevoked,
               !state.legacyAutoAuthorizeBlockedByRevocation,
               !state.legacyViewOnlyRestoreBlockedUntilFreshFrame,
               pending.session == state.session,
               pending.connectionEpoch == state.connectionEpoch,
               connProbe == .open,
               state.activeConnection != nil,
               case .awaitingBinding = state.controlState {
                var nextCaps = pending.capabilities
                nextCaps.video = .available
                nextCaps.capture = .available
                state.capabilities = nextCaps
                state.controlState = .ready
                if pending.restoreLegacyAuthOnFirstFrame,
                   state.config.authorizationPolicy == .authorizedUntilRevoked,
                   !state.authorizationState.isAuthorized,
                   !state.config.isPermanentlyViewOnly,
                   state.screenLockState.allowsRegularInput,
                   let restoreOwner = state.lastKnownOwner,
                   (!state.config.bindingRequired || state.bindingProof?.isValid(at: now) == true) {
                    let nextSeq = state.authorizationState.sequence &+ 1
                    state.authorizationState = .authorized(sequence: nextSeq, owner: restoreOwner)
                }
            }
        } else if faultedDuringGeometryCleanup {
            state.legacyPendingControlReady = nil
        }

        syncIntentDedupEpochIfChangedLocked(&state)
        state.stateRevision &+= 1
        return snapshot
    }

    /// 流中旋转/分辨率变化过渡期同步冻结输入，并建立新的冻结代次边界，按可信策略安全结束在途旧方向手势。
    public func freezeVideoInputForGeometryTransition(allowTrustedCancel: Bool = true) {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            if allowTrustedCancel {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .midStreamRotationFreeze, sequence: UInt64.max, now: now, revokeAuthorizationOnFault: true)
                if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: true)
                } else {
                    state.activeGesture = nil
                }
            } else {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: true)
            }
            state.legacyPendingControlReady = nil
            state.legacyViewOnlyRestoreGeometry = nil
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
            // R7 P0-2：无论是否处于仅投屏模式，流中旋转冻结都必须立即确立权威冻结状态、推进冻结代次与生产时间下界，
            // 防止规范会话在仅投屏期间冻结后退出仅投屏直接借旧方向帧完成授权并写入错误坐标。
            state.videoInputFrozen = true
            state.geometryFreezeEpoch &+= 1
            state.frozenAtGeometryID = state.geometryID
            state.frozenAtNanoseconds = now
            Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
            state.activePresentation = nil
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 视频中断：保留末帧用于界面冻结展示（输入资格彻底失效），建立新的画面资格边界，撤销控制就绪、呈现凭据与输入授权。
    public func handleVideoInterrupted(reason: String) {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
            let lastTime = state.latestFrame?.receivedAtNanoseconds
            state.videoState = .interrupted(reason: reason, lastFrameAtNanoseconds: lastTime)
            state.requiresFreshFrameForControl = true
            Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
            state.legacyPendingControlReady = nil
            state.legacyViewOnlyRestoreGeometry = nil
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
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
        stateLock.withLock { state in
            guard binding.deviceID == state.config.deviceID else { return false }
            let now = clock.nowNanoseconds()
            if allowTrustedCancel {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .surfaceRebind, sequence: UInt64.max, now: now, revokeAuthorizationOnFault: false)
                if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
                } else {
                    state.activeGesture = nil
                }
            } else {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
            }
            // 离开旧画布时无论是否已到达首帧，均须记录清理时间戳与高水位，封死空画面 ABA 重绑迟到旧帧（R3 P1-3）。
            if let previousExpected = state.expectedSurfaceBinding,
               previousExpected != binding {
                let prevMax: UInt64
                if let prev = state.highestPresentedFrameBySurface[previousExpected],
                   prev.sessionGeneration == state.session.generation {
                    prevMax = prev.frameID
                } else {
                    prevMax = 0
                }
                let latestID = (state.latestFrameSessionGeneration == state.session.generation)
                    ? (state.latestFrame?.frameID ?? 0)
                    : 0
                state.highestPresentedFrameBySurface[previousExpected] = PresentedFrameWaterMark(
                    sessionGeneration: state.session.generation,
                    frameID: max(prevMax, latestID),
                    isClearedFloor: true,
                    clearedAtNanoseconds: now
                )
            }
            state.expectedSurfaceBinding = binding
            state.activePresentation = nil
            state.legacyPendingControlReady = nil
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyAutoAuthorizeBlockedByRevocation = true
            Self.revokeAuthorizationLocked(&state, reason: "画布重绑")
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return true
        }
    }

    /// 同步原子清空呈现凭据并建立新的呈现失效边界：废止清空前全部在途帧的呈现资格并撤销授权。
    @discardableResult
    public func clearPresentation(clearExpectedBinding: Bool = false, allowTrustedCancel: Bool = true) -> Bool {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            if allowTrustedCancel {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .surfaceRebind, sequence: UInt64.max, now: now, revokeAuthorizationOnFault: false)
                if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
                } else {
                    state.activeGesture = nil
                }
            } else {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
            }
            // 建立呈现清理边界：清空前已到达或此前生产但晚到的旧帧严禁在同画布借迟到回执恢复控制。
            if let expected = state.expectedSurfaceBinding {
                let prevMax: UInt64
                if let prev = state.highestPresentedFrameBySurface[expected],
                   prev.sessionGeneration == state.session.generation {
                    prevMax = prev.frameID
                } else {
                    prevMax = 0
                }
                let latestID = (state.latestFrameSessionGeneration == state.session.generation)
                    ? (state.latestFrame?.frameID ?? 0)
                    : 0
                state.highestPresentedFrameBySurface[expected] = PresentedFrameWaterMark(
                    sessionGeneration: state.session.generation,
                    frameID: max(prevMax, latestID),
                    isClearedFloor: true,
                    clearedAtNanoseconds: now
                )
            }
            state.activePresentation = nil
            state.presentationClearEpoch &+= 1
            state.lastPresentationClearedAtNanoseconds = now
            if clearExpectedBinding {
                state.expectedSurfaceBinding = nil
            }
            state.legacyPendingControlReady = nil
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyAutoAuthorizeBlockedByRevocation = true
            Self.revokeAuthorizationLocked(&state, reason: "呈现凭据清空")
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return true
        }
    }

    /// 记录真实上屏呈现回执（逐帧核验真实生产时间、清理时间戳边界、呈现清理代次、每画布高水位与展示时间单调性）。
    @discardableResult
    public func recordPresentation(_ receipt: PresentationReceipt) -> PresentationRecordOutcome {
        stateLock.withLock { state in
            guard let expected = state.expectedSurfaceBinding,
                  receipt.binding == expected,
                  receipt.binding.deviceID == state.config.deviceID,
                  receipt.session == state.session,
                  state.latestFrameSessionGeneration == state.session.generation,
                  receipt.frameID > 0,
                  let recordedProducedAt = state.acceptedFrameIDsForCurrentGeometry.producedAt(for: receipt.frameID),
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

            // 对当前几何内所有已接收帧（含非最新历史帧）统一校验回执生产时间不得早于真实接收/生产时间（P1-4）。
            if receipt.producedAtNanoseconds < recordedProducedAt {
                return .rejected
            }

            if let receiptClearEpoch = receipt.presentationClearEpoch,
               receiptClearEpoch != state.presentationClearEpoch {
                return .rejected
            }

            if let clearedAt = state.lastPresentationClearedAtNanoseconds,
               presentedAt < clearedAt {
                return .rejected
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

            var preservedSurfaceClearedAt: UInt64? = nil
            if let prevHigh = state.highestPresentedFrameBySurface[receipt.binding],
               prevHigh.sessionGeneration == state.session.generation {
                if receipt.frameID < prevHigh.frameID {
                    return .rejected
                }
                if receipt.frameID == prevHigh.frameID {
                    return prevHigh.isClearedFloor ? .rejected : .duplicate
                }
                if let surfaceClearedAt = prevHigh.clearedAtNanoseconds {
                    if recordedProducedAt < surfaceClearedAt || receipt.producedAtNanoseconds < surfaceClearedAt {
                        return .rejected
                    }
                    preservedSurfaceClearedAt = surfaceClearedAt
                }
            }

            if let lastAt = state.lastAcceptedPresentedAt, presentedAt < lastAt {
                return .rejected
            }

            state.activePresentation = receipt
            state.highestPresentedFrameBySurface[receipt.binding] = PresentedFrameWaterMark(
                sessionGeneration: state.session.generation,
                frameID: receipt.frameID,
                isClearedFloor: false,
                clearedAtNanoseconds: preservedSurfaceClearedAt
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
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            if var newCapabilities {
                let willDropDrag = state.capabilities.drag.isAvailable && !newCapabilities.drag.isAvailable
                if willDropDrag {
                    let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .dragCapabilityDropped, sequence: UInt64.max, now: now, revokeAuthorizationOnFault: false)
                    if res != .committed {
                        Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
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
                } else {
                    // 安全降级入口严禁借传入能力集将原不可用控制能力反升为可用（P1-2）。
                    for cap: CapabilityName in [.tap, .drag, .hold, .home, .back, .keyboard, .text] {
                        if !state.capabilities[cap].isAvailable && newCapabilities[cap].isAvailable {
                            newCapabilities[cap] = state.capabilities[cap]
                        }
                    }
                }
                state.capabilities = newCapabilities
            }
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
            state.legacyPendingControlReady = nil
            state.legacyViewOnlyRestoreGeometry = nil
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
            let isAwaitingBindingOverride: Bool
            if let overrideState, case .awaitingBinding = overrideState {
                isAwaitingBindingOverride = true
            } else {
                isAwaitingBindingOverride = false
            }
            // R6 P0-2：无论是否处于仅投屏态，显式禁控或故障降级均必须永久锁闭旧兼容自动复活，
            // 仅对等待同机核对的 `.awaitingBinding` 过渡覆写保留后续核验证明后的正常启控路径。
            if !isAwaitingBindingOverride {
                state.legacyCompatibilityPermanentlyRevoked = true
                state.legacyAutoAuthorizeBlockedByRevocation = true
            }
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

    /// 权限提升：开启控制或更新能力，强制携带非可选 `expectedSession` 与 `expectedConnectionEpoch`，并支持锁内原子核对预期状态版本与等待态（R4 P1-2）。
    @discardableResult
    public func enableControl(
        capabilities newCapabilities: Capabilities? = nil,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        expectedStateRevision: UInt64? = nil,
        requireAwaitingBinding: Bool = false
    ) -> Bool {
        stateLock.withLock { state in
            Self.enableControlLocked(
                &state,
                now: clock.nowNanoseconds(),
                capabilities: newCapabilities,
                expectedSession: expectedSession,
                expectedConnectionEpoch: expectedConnectionEpoch,
                expectedStateRevision: expectedStateRevision,
                requireAwaitingBinding: requireAwaitingBinding,
                registerLegacyPendingIfAwaitingFirstFrame: false,
                restoreLegacyAuthOnPendingFirstFrame: false
            )
        }
    }

    private static func enableControlLocked(
        _ state: inout PermitState,
        now: UInt64,
        capabilities newCapabilities: Capabilities?,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        expectedStateRevision: UInt64?,
        requireAwaitingBinding: Bool,
        registerLegacyPendingIfAwaitingFirstFrame: Bool,
        restoreLegacyAuthOnPendingFirstFrame: Bool
    ) -> Bool {
        guard expectedSession == state.session,
              expectedConnectionEpoch == state.connectionEpoch,
              !state.isViewOnly else {
            return false
        }
        if let expectedStateRevision, state.stateRevision != expectedStateRevision {
            return false
        }
        if requireAwaitingBinding {
            guard case .awaitingBinding = state.controlState else {
                return false
            }
        }
        // R5 P0-3 / R6 P0-3：若已挂载连接底层已断开，必须在同一权威锁内执行完整故障收口，绝不让后续只读开关误将其当作健康连接复活。
        switch Self.probeActiveConnectionOrFaultLocked(&state, now: now, reason: "控制连接已断开", revokeAuthorization: true) {
        case .none:
            return false
        case .faultedNow:
            state.stateRevision &+= 1
            return false
        case .open:
            break
        }
        // R6 P0-4 / R7 P1-1 / R8 P1-1：
        // - 规范受护栏 enableControl（registerLegacyPendingIfAwaitingFirstFrame == false）无条件清空旧待启控缓存，防止覆盖后续窄化能力集；
        // - 废弃旧 updateControl(.ready)（registerLegacyPendingIfAwaitingFirstFrame == true）在等待仅投屏延迟旋转帧或无历史几何等待首帧期间重复触发时保持幂等。
        let preservedExistingPending: LegacyPendingControlReady?
        if registerLegacyPendingIfAwaitingFirstFrame,
           let existing = state.legacyPendingControlReady,
           existing.session == state.session,
           existing.connectionEpoch == state.connectionEpoch,
           (state.legacyPendingViewOnlyRotationFrames > 0
               || state.latestFrame == nil
               || state.latestFrameSessionGeneration != state.session.generation),
           !state.canonicalConnectionEverAttached,
           !state.legacyCompatibilityPermanentlyRevoked,
           !state.legacyAutoAuthorizeBlockedByRevocation,
           !state.legacyViewOnlyRestoreBlockedUntilFreshFrame,
           case .awaitingBinding = state.controlState {
            preservedExistingPending = existing
        } else {
            preservedExistingPending = nil
        }
        state.legacyPendingControlReady = nil

        if let newCapabilities {
            let willDropDrag = state.capabilities.drag.isAvailable && !newCapabilities.drag.isAvailable
            if willDropDrag && state.activeGesture != nil {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .dragCapabilityDropped, sequence: UInt64.max, now: now, revokeAuthorizationOnFault: true)
                if res == .connectionFaulted {
                    state.capabilities = newCapabilities
                    state.stateRevision &+= 1
                    return false
                } else if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: true)
                    state.capabilities = newCapabilities
                    state.stateRevision &+= 1
                    return false
                } else {
                    state.activeGesture = nil
                }
            }
            state.capabilities = newCapabilities
        }

        if state.requiresFreshFrameForControl
            || state.latestFrameSessionGeneration != state.session.generation
            || state.legacyPendingViewOnlyRotationFrames > 0 {
            state.controlState = .awaitingBinding(reason: "需先核对当前会话新画面，暂未开放输入")
            let awaitingInitialFirstFrame = (state.latestFrame == nil && !state.requiresFreshFrameForControl && state.legacyPendingViewOnlyRotationFrames == 0)
            if registerLegacyPendingIfAwaitingFirstFrame,
               (awaitingInitialFirstFrame || preservedExistingPending != nil),
               !state.videoInputFrozen,
               !state.canonicalConnectionEverAttached,
               !state.legacyCompatibilityPermanentlyRevoked,
               !state.legacyAutoAuthorizeBlockedByRevocation,
               !state.legacyViewOnlyRestoreBlockedUntilFreshFrame {
                state.legacyPendingControlReady = LegacyPendingControlReady(
                    session: state.session,
                    connectionEpoch: state.connectionEpoch,
                    capabilities: state.capabilities,
                    restoreLegacyAuthOnFirstFrame: preservedExistingPending?.restoreLegacyAuthOnFirstFrame ?? restoreLegacyAuthOnPendingFirstFrame
                )
            }
        } else {
            state.controlState = .ready
        }
        Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
        Self.syncIntentDedupEpochIfChangedLocked(&state)
        state.stateRevision &+= 1
        return true
    }

    /// 权限提升：写入同机绑定证明，强制携带非可选 `expectedSession` 与 `expectedConnectionEpoch`。
    @discardableResult
    public func setBindingProof(
        _ proof: BindingProof,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64
    ) -> Bool {
        stateLock.withLock { state in
            Self.setBindingProofLocked(
                &state,
                now: clock.nowNanoseconds(),
                proof: proof,
                expectedSession: expectedSession,
                expectedConnectionEpoch: expectedConnectionEpoch,
                rejectIfCanonicalConnectionAttached: false
            )
        }
    }

    private static func setBindingProofLocked(
        _ state: inout PermitState,
        now: UInt64,
        proof: BindingProof,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        rejectIfCanonicalConnectionAttached: Bool
    ) -> Bool {
        if rejectIfCanonicalConnectionAttached && state.canonicalConnectionEverAttached {
            return false
        }
        guard expectedSession == state.session,
              expectedConnectionEpoch == state.connectionEpoch else {
            return false
        }
        switch Self.probeActiveConnectionOrFaultLocked(&state, now: now, reason: "控制连接已断开", revokeAuthorization: true) {
        case .none:
            return false
        case .faultedNow:
            state.stateRevision &+= 1
            return false
        case .open:
            break
        }
        state.bindingProof = proof
        Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
        state.stateRevision &+= 1
        return true
    }

    /// 同机证明失效：递增会话代次、丢弃旧证明与旧画布绑定、撤权并清空待消费令牌。
    public func invalidateBinding(reason: String) {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
            state.bindingProof = nil
            state.legacyPendingControlReady = nil
            state.legacyViewOnlyRestoreGeometry = nil
            state.legacyPendingViewOnlyRotationFrames = 0
            state.expectedSurfaceBinding = nil
            state.session = state.session.nextGeneration()
            state.videoState = .waiting
            state.videoInputFrozen = false
            state.frozenAtGeometryID = nil
            state.frozenAtNanoseconds = nil
            state.requiresFreshFrameForControl = true
            Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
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
        stateLock.withLock { state in
            Self.grantAuthorizationLocked(
                &state,
                now: clock.nowNanoseconds(),
                owner: owner,
                expectedSession: expectedSession,
                expectedConnectionEpoch: expectedConnectionEpoch,
                expectedAuthorizationSequence: expectedAuthorizationSequence,
                rejectIfCanonicalConnectionAttached: false
            )
        }
    }

    private static func grantAuthorizationLocked(
        _ state: inout PermitState,
        now: UInt64,
        owner: InputOwner,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        expectedAuthorizationSequence: UInt64,
        rejectIfCanonicalConnectionAttached: Bool
    ) -> UInt64? {
        if rejectIfCanonicalConnectionAttached && state.canonicalConnectionEverAttached {
            return nil
        }
        guard expectedSession == state.session,
              expectedConnectionEpoch == state.connectionEpoch,
              expectedAuthorizationSequence == state.authorizationState.sequence,
              !state.isViewOnly,
              !state.config.isPermanentlyViewOnly else {
            return nil
        }
        switch Self.probeActiveConnectionOrFaultLocked(&state, now: now, reason: "控制连接已断开", revokeAuthorization: true) {
        case .none:
            return nil
        case .faultedNow:
            state.stateRevision &+= 1
            return nil
        case .open:
            break
        }
        guard state.screenLockState.allowsRegularInput,
              state.videoState.isReady,
              state.latestFrameSessionGeneration == state.session.generation,
              state.latestFrame != nil,
              !state.videoInputFrozen,
              !state.requiresFreshFrameForControl,
              state.legacyPendingViewOnlyRotationFrames == 0,
              state.controlState.isReady else {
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
            let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .ownerTakeover, sequence: UInt64.max, now: now, revokeAuthorizationOnFault: false)
            if res != .committed {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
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
        state.lastKnownOwner = owner
        state.legacyAutoAuthorizeBlockedByRevocation = false
        Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
        Self.syncIntentDedupEpochIfChangedLocked(&state)
        state.stateRevision &+= 1
        return nextSeq
    }

    /// 原子撤权：推进单调授权序号、按策略清理或污染关闭活跃手势、销毁全部待消费令牌。
    @discardableResult
    public func revokeAuthorization(
        allowTrustedCancel: Bool = true,
        reason: String = "输入授权已撤销"
    ) -> UInt64 {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            if allowTrustedCancel {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .targetSwitchOrFocusLoss, sequence: UInt64.max, now: now, revokeAuthorizationOnFault: false)
                if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
                } else {
                    state.activeGesture = nil
                }
            } else {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
            }
            state.legacyPendingControlReady = nil
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyAutoAuthorizeBlockedByRevocation = true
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
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            if state.authorizationState.activeOwner?.id == newOwner.id,
               state.authorizationState.isAuthorized,
               !humanTakeover {
                return state.authorizationState.sequence
            }
            let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .ownerTakeover, sequence: UInt64.max, now: now, revokeAuthorizationOnFault: false)
            if res != .committed {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
            } else {
                state.activeGesture = nil
            }
            let connProbe = Self.probeActiveConnectionOrFaultLocked(
                &state,
                now: now,
                reason: "控制连接已断开",
                revokeAuthorization: false
            )
            // R7 P0-4：无论当前是否已授权，所有权切换/人工接管都必须覆盖 lastKnownOwner 并清空待启控缓存；
            // 若进入撤权分支，同时阻断旧兼容自动续权，严禁旧自动化操作者在延迟首帧到达后借待恢复缓存重新夺回控制。
            state.lastKnownOwner = newOwner
            state.legacyPendingControlReady = nil
            let nextSeq = state.authorizationState.sequence &+ 1
            if state.authorizationState.isAuthorized
                && !state.isViewOnly
                && state.screenLockState.allowsRegularInput
                && connProbe == .open {
                state.authorizationState = .authorized(
                    sequence: humanTakeover ? (nextSeq &+ 1) : nextSeq,
                    owner: newOwner
                )
            } else {
                state.legacyAutoAuthorizeBlockedByRevocation = true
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
    /// 当 `keepVideoFrozen == true` 时仅保留旧 `latestFrame` 作界面冻结显示，其输入与呈现资格已被彻底吊销（`videoState = .interrupted`、`requiresFreshFrameForControl = true`、`latestFrameSessionGeneration` 落后）。
    @discardableResult
    public func invalidateSessionAndBeginReconnect(
        reason: String,
        recoverable: Bool,
        keepVideoFrozen: Bool = true
    ) -> SessionKey {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
            state.session = state.session.nextGeneration()
            state.bindingProof = nil
            state.legacyPendingControlReady = nil
            state.expectedSurfaceBinding = nil
            state.activePresentation = nil
            state.acceptedFrameIDsForCurrentGeometry.removeAll()
            state.highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            state.requiresFreshFrameForControl = true
            Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
            state.legacyViewOnlyRestoreGeometry = nil
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
            switch Self.probeActiveConnectionOrFaultLocked(&state, now: now, reason: reason, revokeAuthorization: false) {
            case .open:
                break
            case .none:
                state.legacyAutoAuthorizeBlockedByRevocation = true
            case .faultedNow:
                break
            }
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

    /// 传输恢复：受非可选预期护栏保护；支持锁内原子核对预期状态版本与等待态（R4 P1-2）；若移除 drag 能力须先按策略清理活跃手势，凡未能满足控制前提或显式降级均无条件放弃手势并撤权。
    @discardableResult
    public func markRecovered(
        controlReady wantsControlReady: Bool,
        bindingProof newProof: BindingProof? = nil,
        capabilities updatedCapabilities: Capabilities? = nil,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        expectedStateRevision: UInt64? = nil,
        requireAwaitingBinding: Bool = false
    ) -> Bool {
        stateLock.withLock { state in
            Self.markRecoveredLocked(
                &state,
                now: clock.nowNanoseconds(),
                controlReady: wantsControlReady,
                bindingProof: newProof,
                capabilities: updatedCapabilities,
                expectedSession: expectedSession,
                expectedConnectionEpoch: expectedConnectionEpoch,
                expectedStateRevision: expectedStateRevision,
                requireAwaitingBinding: requireAwaitingBinding,
                rejectIfCanonicalConnectionAttached: false
            )
        }
    }

    private static func markRecoveredLocked(
        _ state: inout PermitState,
        now: UInt64,
        controlReady wantsControlReady: Bool,
        bindingProof newProof: BindingProof?,
        capabilities updatedCapabilities: Capabilities?,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        expectedStateRevision: UInt64?,
        requireAwaitingBinding: Bool,
        rejectIfCanonicalConnectionAttached: Bool
    ) -> Bool {
        if rejectIfCanonicalConnectionAttached && state.canonicalConnectionEverAttached {
            return false
        }
        guard expectedSession == state.session,
              expectedConnectionEpoch == state.connectionEpoch else {
            return false
        }
        if let expectedStateRevision, state.stateRevision != expectedStateRevision {
            return false
        }
        if requireAwaitingBinding {
            guard case .awaitingBinding = state.controlState else {
                return false
            }
        }
        switch Self.probeActiveConnectionOrFaultLocked(&state, now: now, reason: "控制连接已断开", revokeAuthorization: true) {
        case .none:
            return false
        case .faultedNow:
            state.stateRevision &+= 1
            return false
        case .open:
            break
        }
        // R6 P0-4：任何受护栏的 markRecovered 均先清除旧待启控缓存，避免随后首帧覆盖本次窄化后的能力集或 `controlReady: false`。
        state.legacyPendingControlReady = nil
        if let newProof {
            state.bindingProof = newProof
        }
        if var updatedCapabilities {
            let willDropDrag = state.capabilities.drag.isAvailable && !updatedCapabilities.drag.isAvailable
            if state.isViewOnly {
                let preservedVideo = updatedCapabilities.video
                let preservedCapture = updatedCapabilities.capture
                updatedCapabilities = Capabilities.viewOnly()
                updatedCapabilities.video = preservedVideo
                updatedCapabilities.capture = preservedCapture
            }
            if willDropDrag && state.activeGesture != nil {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .dragCapabilityDropped, sequence: UInt64.max, now: now, revokeAuthorizationOnFault: true)
                if res == .connectionFaulted {
                    state.capabilities = updatedCapabilities
                    state.stateRevision &+= 1
                    return false
                } else if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: true)
                    state.capabilities = updatedCapabilities
                    state.stateRevision &+= 1
                    return false
                } else {
                    state.activeGesture = nil
                }
            }
            state.capabilities = updatedCapabilities
        }

        let canEnableControl = wantsControlReady
            && !state.isViewOnly
            && state.activeConnection != nil
            && !state.requiresFreshFrameForControl
            && state.legacyPendingViewOnlyRotationFrames == 0
            && state.latestFrameSessionGeneration == state.session.generation
            && (!state.config.bindingRequired || (state.bindingProof?.isValid(at: now) == true))

        if canEnableControl {
            state.controlState = .ready
        } else {
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
            if state.isViewOnly {
                state.controlState = .disabled(reason: "仅投屏模式已关闭控制")
            } else if state.activeConnection == nil {
                state.controlState = .fault(reason: "控制连接已关闭", recoverable: true)
            } else if state.requiresFreshFrameForControl
                || state.legacyPendingViewOnlyRotationFrames > 0
                || state.latestFrameSessionGeneration != state.session.generation {
                state.controlState = .awaitingBinding(reason: "已恢复连接，等待核对新画面")
            } else if state.config.bindingRequired && state.bindingProof?.isValid(at: now) != true {
                state.controlState = .awaitingBinding(reason: "已恢复连接，等待同机核对")
            } else {
                state.controlState = .disabled(reason: "恢复态未开放控制")
            }
            if !wantsControlReady {
                // R6 P0-2 / P0-4：显式以 `controlReady: false` 降级，永久锁闭旧兼容自动续权与伪帧复活。
                state.legacyCompatibilityPermanentlyRevoked = true
                state.legacyAutoAuthorizeBlockedByRevocation = true
                state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
                state.legacyPendingViewOnlyRotationFrames = 0
                state.legacyViewOnlyRestoreGeometry = nil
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

    /// 中断后开启新恢复代次并从空画面等待首帧：严格清除旧同机证明、旧画布与旧画面，不绕过护栏提升控制或安装证明。
    @discardableResult
    public func beginRecoveredSessionAwaitingFirstFrame(
        minimumGeneration: UInt64? = nil,
        capabilities updatedCapabilities: Capabilities? = nil
    ) -> SessionKey {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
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
            state.frozenAtGeometryID = nil
            state.frozenAtNanoseconds = nil
            state.requiresFreshFrameForControl = true
            Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
            state.legacyViewOnlyRestoreGeometry = nil
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
            // 换代必须丢弃旧同机证明；新证明须经受护栏保护的 `setBindingProof` 安装。
            state.bindingProof = nil
            state.legacyPendingControlReady = nil

            var nextCaps = state.isViewOnly
                ? Capabilities.viewOnly()
                : (updatedCapabilities ?? state.capabilities)
            nextCaps.video = .unavailable(reason: "等待新会话首帧")
            nextCaps.capture = .unavailable(reason: "尚未收到新会话首帧")
            // 若新会话尚未经受护栏 `enableControl` 授权，绝不通过本方法凭空提升此前不可用的控制能力。
            if !state.isViewOnly, updatedCapabilities != nil {
                for cap: CapabilityName in [.tap, .drag, .hold, .home, .back, .keyboard, .text] {
                    if !state.capabilities[cap].isAvailable && nextCaps[cap].isAvailable {
                        nextCaps[cap] = state.capabilities[cap]
                    }
                }
            }
            state.capabilities = nextCaps

            if state.isViewOnly {
                state.controlState = .disabled(reason: "仅投屏模式已关闭控制")
            } else if state.config.bindingRequired {
                state.controlState = .awaitingBinding(reason: "已恢复投屏会话，控制通道与同机证明尚未核实")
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
            let now = clock.nowNanoseconds()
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
            state.frozenAtGeometryID = nil
            state.frozenAtNanoseconds = nil
            state.requiresFreshFrameForControl = true
            Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
            state.legacyPendingControlReady = nil
            state.legacyCompatibilityPermanentlyRevoked = true
            state.legacyAutoAuthorizeBlockedByRevocation = true
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreGeometry = nil
            state.controlState = .disabled(reason: reason)
            Self.revokeAuthorizationLocked(&state, reason: reason)
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            state.activeGesture = nil
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 手动断开设备。旧 `latestFrame` 仅保留作冻结展示参考，其输入与呈现资格随换代、`videoState = .interrupted` 与 `requiresFreshFrameForControl = true` 彻底吊销。
    public func disconnect(reason: String = "已手动断开") {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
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
            state.frozenAtGeometryID = nil
            state.frozenAtNanoseconds = nil
            state.requiresFreshFrameForControl = true
            Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
            state.legacyPendingControlReady = nil
            state.legacyCompatibilityPermanentlyRevoked = true
            state.legacyAutoAuthorizeBlockedByRevocation = true
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreGeometry = nil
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
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            if channelTrusted {
                let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .explicitCancel, sequence: sequence, now: now, revokeAuthorizationOnFault: true)
                if res != .committed {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: true)
                } else {
                    state.activeGesture = nil
                }
            } else {
                Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: true)
            }
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 仅当当前活跃手势或未消费待提交令牌严格匹配指定 `gestureID` 时执行安全收尾：
    /// - R4 P1-1：无论该 `gestureID` 处于尚未进入 Phase 1、已签发未提交，还是已激活态，均立即登记同纪元墓碑并撤销匹配令牌，彻底消除在途取消后误写窗口；
    /// - R4 P2-1：在健康连接上按 `gestureID` 精确取消时，仅淘汰归属该 `gestureID` 的待消费令牌，绝不误删无关非手势令牌（如独立 Home）；仅当连接故障关闭时清空全池。
    public func cancelActiveGestureIfMatches(
        gestureID: UUID,
        channelTrusted: Bool,
        sequence: UInt64 = UInt64.max
    ) {
        stateLock.withLock { state in
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            // R5 P1-2：同纪元手势墓碑永不环形淘汰；若达到每纪元跟踪上限则 fail-closed 阻断本纪元内一切新按下直至刷新纪元。
            if !state.cancelledGestureIDsInEpoch.contains(gestureID) {
                if state.cancelledGestureIDsInEpoch.count < state.config.maxTrackedIntentsPerEpoch {
                    state.cancelledGestureIDsInEpoch.insert(gestureID)
                } else {
                    state.cancelledGestureTombstoneOverflowedInEpoch = true
                }
            }
            let matchesActive = (state.activeGesture?.gestureID == gestureID)
            let hasMatchingTokens = state.outstandingTokens.values.contains { $0.gestureID == gestureID }
            guard matchesActive || hasMatchingTokens else { return }
            let now = clock.nowNanoseconds()
            var connectionFaulted = false
            if matchesActive {
                if channelTrusted {
                    let res = Self.attemptCleanupTouchCancelLocked(&state, trigger: .explicitCancel, sequence: sequence, now: now, revokeAuthorizationOnFault: true)
                    if res != .committed {
                        Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: true)
                        connectionFaulted = true
                    } else {
                        state.activeGesture = nil
                    }
                } else {
                    Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: true)
                    connectionFaulted = true
                }
            }
            let stillOpen = !connectionFaulted
                && Self.probeActiveConnectionOrFaultLocked(&state, now: now, reason: "控制连接已断开", revokeAuthorization: true) == .open
            if !stillOpen {
                Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            } else {
                Self.purgeOutstandingTokensLocked(&state, matchingGestureID: gestureID, reason: .revokedByTransition)
            }
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    // MARK: - 一次性许可令牌签发与原子消费提交（Burn-Before-Verify）

    /// 签发一次性许可令牌：在单锁内采样时间、完整校验上下文资格、同纪元 `intentID` 去重与容量上限。
    public func issuePermitToken(for intent: InputIntent) -> Result<InputPermitToken, InputRejectionReason> {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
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
                // R3 P0-4 / R6 P0-3：若已观测到活跃连接断开（`.transportDisconnected`），无须二次探针即在同一锁内强制故障收口，杜绝抖动连接绕过。
                if rejection == .transportDisconnected && state.activeConnection != nil {
                    Self.faultCloseActiveConnectionLocked(&state, now: now, reason: "控制连接已断开", revokeAuthorization: true)
                    state.stateRevision &+= 1
                } else {
                    Self.handleObservedClosedActiveConnectionLocked(&state, now: now, reason: "控制连接已断开")
                }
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
                stateMachineInstanceID: state.instanceID,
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

    /// 原子消费一次性令牌并同步写入控制连接（先校验设备与状态机实例归属，再执行 Burn-Before-Verify 与锁内时钟复检）。
    public func consumeAndCommit(_ token: InputPermitToken) -> PermitCommitResult {
        stateLock.withLock { state in
            // 1. 跨设备令牌绝不污染本机令牌池与诊断表。
            if token.context.deviceID != state.config.deviceID {
                return .rejected(.deviceMismatch(expected: state.config.deviceID, actual: token.context.deviceID))
            }
            // 2. 同设备不同状态机实例的旧令牌绝不可借相同数字 tokenID 删除本机合法令牌！
            if token.stateMachineInstanceID != state.instanceID {
                return .rejected(.permitTokenRevokedOrUnknown(tokenID: token.tokenID))
            }

            // 3. Burn-Before-Verify：先从待消费池原子移除并永久作废，杜绝被拒令牌后续复活。
            guard let stored = state.outstandingTokens.removeValue(forKey: token.tokenID),
                  stored == token else {
                if let diag = state.tokenDiagnostics.lookup(token.tokenID),
                   diag == .consumed || diag == .deliveryUnknown {
                    return .rejected(.permitTokenAlreadyConsumed(tokenID: token.tokenID))
                }
                return .rejected(.permitTokenRevokedOrUnknown(tokenID: token.tokenID))
            }

            // 4. 在持有权威锁期间采样单调时间并执行终检，杜绝等锁期间证明过期漏检（P1-1）。
            let now = clock.nowNanoseconds()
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
                // R3 P0-4 / R6 P0-3：写入前若已观测到活跃连接底层断开，无须二次探针即在同一锁内强制故障收口，绝不让抖动连接绕过。
                let closedLink: Bool
                if rejection == .transportDisconnected && state.activeConnection != nil {
                    Self.faultCloseActiveConnectionLocked(&state, now: now, reason: "控制连接已断开", revokeAuthorization: true)
                    state.stateRevision &+= 1
                    closedLink = true
                } else {
                    closedLink = Self.handleObservedClosedActiveConnectionLocked(&state, now: now, reason: "控制连接已断开")
                }
                state.tokenDiagnostics.record(token.tokenID, state: .rejectedOnCommit)
                if !closedLink {
                    state.stateRevision &+= 1
                }
                return .rejected(rejection)
            case .success(let coords):
                mapped = coords
            }

            guard let bound = state.activeConnection,
                  bound.boundEpoch == state.connectionEpoch else {
                if state.activeConnection != nil {
                    Self.faultCloseActiveConnectionLocked(&state, now: now, reason: "控制连接已断开", revokeAuthorization: true)
                }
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
            let audit = Self.makeWriteAuditSnapshotLocked(
                state: state,
                bound: bound,
                action: token.action,
                context: token.context,
                isCleanupCancel: false,
                now: now
            )
            let capability = CommitWriteCapability(
                deviceID: state.config.deviceID,
                stateMachineInstanceID: state.instanceID,
                session: token.context.session,
                connection: bound.connection,
                connectionID: bound.connectionID,
                connectionEpoch: bound.boundEpoch,
                permitTokenID: token.tokenID,
                intentID: token.intentID,
                commitSequenceCandidate: state.commitSequence &+ 1,
                isCleanupCancel: false,
                stateRevision: state.stateRevision,
                expectedPayload: payload,
                auditSnapshot: audit
            )
            defer { capability.invalidateAfterWriteScope() }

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
                Self.faultCloseActiveConnectionLocked(&state, now: now, reason: reason, revokeAuthorization: true)
                state.tokenDiagnostics.record(token.tokenID, state: .rejectedOnCommit)
                state.stateRevision &+= 1
                return .rejected(.transportDisconnected)

            case .deliveryUnknown(let reason):
                Self.faultCloseActiveConnectionLocked(&state, now: now, reason: reason, revokeAuthorization: true)
                state.tokenDiagnostics.record(token.tokenID, state: .deliveryUnknown)
                state.stateRevision &+= 1
                return .deliveryUnknown(sequence: token.sequence, connectionID: bound.connectionID, reason: reason)
            }
        }
    }

    // MARK: - PR 2 内部过渡辅助（仅供尚未迁移的旧桥接/旧测试垫片使用，PR 3b 随垫片一并彻底移除）

    /// 仅供 PR 2 过渡期旧兼容 `DeviceSession` 在首次连接或重连时挂载旧传输适配器；
    /// 替换已有连接时强制清空旧 `bindingProof`、`controlState` 并撤权，绝不把 E1 证明/授权迁移至 E2（PR 3b 移除）。
    @available(*, deprecated, message: "PR 3b 将移除；请改用 attachControlConnection")
    internal func attachLegacyCompatibilityConnection(
        _ connection: any ControlConnection,
        preserveFreshFrame: Bool,
        markAsReplacedTransport: Bool = true,
        expectedSession: SessionKey? = nil,
        expectedConnectionEpoch: UInt64? = nil,
        requireEmptyActiveConnection: Bool = false
    ) -> UInt64? {
        stateLock.withLock { state in
            // R3 P0-2 / R4 P0-2：原子校验会话代次、连接槽位与预期纪元，杜绝并发 attachControlConnection 期间旧延迟探测覆盖新规范连接。
            if let expectedSession {
                guard state.session == expectedSession else { return nil }
            }
            if requireEmptyActiveConnection {
                guard state.activeConnection == nil,
                      !state.canonicalConnectionEverAttached,
                      !state.legacyCompatibilityPermanentlyRevoked else { return nil }
                if !markAsReplacedTransport {
                    guard !state.legacyAutoAuthorizeBlockedByRevocation,
                          !state.legacyViewOnlyRestoreBlockedUntilFreshFrame else {
                        return nil
                    }
                }
            } else {
                guard !state.canonicalConnectionEverAttached else { return nil }
            }
            if let expectedConnectionEpoch {
                guard state.connectionEpoch == expectedConnectionEpoch else { return nil }
            }
            guard !state.everAttachedConnectionIDs.contains(connection.connectionID),
                  connection.isOpen,
                  ControlConnectionOwnershipRegistry.shared.claimExclusiveOwnership(of: connection, for: state.instanceID) else {
                return nil
            }
            let now = clock.nowNanoseconds()
            let isReconnect = state.hasEverAttachedConnection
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
            // 严禁跨连接继承旧控制就绪、旧同机证明或旧授权（仅首次启动首帧前保留 `preserveFreshFrame`）。
            state.controlState = state.isViewOnly
                ? .disabled(reason: "仅投屏模式已关闭控制")
                : (state.config.bindingRequired
                    ? .awaitingBinding(reason: "新控制连接等待同机核对")
                    : .disabled(reason: "新控制连接等待启用"))
            state.bindingProof = nil
            state.legacyPendingControlReady = nil
            if isReconnect {
                state.requiresFreshFrameForControl = true
                if markAsReplacedTransport {
                    Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
                    state.legacyCompatibilityPermanentlyRevoked = true
                    state.legacyAutoAuthorizeBlockedByRevocation = true
                    state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
                    state.legacyPendingViewOnlyRotationFrames = 0
                    state.legacyViewOnlyRestoreGeometry = nil
                }
                Self.revokeAuthorizationLocked(&state, reason: "旧兼容连接替换必须重新核对与授权")
            } else if preserveFreshFrame && wasFresh {
                state.requiresFreshFrameForControl = false
            }
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            state.activeGesture = nil
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return state.connectionEpoch
        }
    }

    /// 仅供 PR 2 过渡期 `DeviceSession.setTransport` / `DeviceInputExecutor.setTransport` 使用的原子替换/断开入口（R5 P0-2 / P1-4 / R6 P1-1 / R7 P0-3，PR 3b 删除）：
    /// 在同一权威锁内严格校验 `(expectedSession, expectedConnectionEpoch)` 且严禁触碰已挂载规范连接的会话——
    /// - 若探测期间已换代（G1→G2）、并发挂载规范连接（E1→E2）或本会话已升格规范连接域，立即返回 `false` 不触碰新状态；
    /// - 首次空槽挂载（`!hasEverAttachedConnection`）保留首帧前待启控兼容路径（R6 P1-1）；
    /// - 替换已有连接或目标连接为 `nil`/探测失败时，在同一锁内立即关闭、撤权并永久锁闭旧兼容复活。
    @available(*, deprecated, message: "PR 3b 将移除；请改用 attachControlConnection / detachControlConnection")
    internal func replaceLegacyCompatibilityConnection(
        with connection: (any ControlConnection)?,
        preserveFreshFrame: Bool,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64
    ) -> Bool {
        stateLock.withLock { state in
            guard !state.canonicalConnectionEverAttached,
                  state.session == expectedSession,
                  state.connectionEpoch == expectedConnectionEpoch else {
                return false
            }
            let now = clock.nowNanoseconds()
            state.legacyPendingControlReady = nil

            if let connection,
               !state.everAttachedConnectionIDs.contains(connection.connectionID),
               connection.isOpen,
               ControlConnectionOwnershipRegistry.shared.claimExclusiveOwnership(of: connection, for: state.instanceID) {
                let isReconnect = state.hasEverAttachedConnection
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
                state.controlState = state.isViewOnly
                    ? .disabled(reason: "仅投屏模式已关闭控制")
                    : (state.config.bindingRequired
                        ? .awaitingBinding(reason: "新控制连接等待同机核对")
                        : .disabled(reason: "新控制连接等待启用"))
                state.bindingProof = nil
                if isReconnect {
                    state.requiresFreshFrameForControl = true
                    Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
                    state.legacyCompatibilityPermanentlyRevoked = true
                    state.legacyAutoAuthorizeBlockedByRevocation = true
                    state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
                    state.legacyPendingViewOnlyRotationFrames = 0
                    state.legacyViewOnlyRestoreGeometry = nil
                    Self.revokeAuthorizationLocked(&state, reason: "旧兼容连接替换必须重新核对与授权")
                } else if preserveFreshFrame && wasFresh {
                    state.requiresFreshFrameForControl = false
                }
                Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
                state.activeGesture = nil
                Self.syncIntentDedupEpochIfChangedLocked(&state)
                state.stateRevision &+= 1
                return true
            }

            // 目标连接为空、已断开或不可挂载：在同一权威锁内强制收口并关闭原旧连接，绝不让旧连接继续发送输入（R5 P0-2）。
            Self.closeActiveConnectionLocked(&state)
            state.connectionEpoch &+= 1
            state.controlState = state.isViewOnly
                ? .disabled(reason: "仅投屏模式已关闭控制")
                : .disabled(reason: "旧控制传输已断开或替换失败")
            state.bindingProof = nil
            state.activeGesture = nil
            state.requiresFreshFrameForControl = true
            Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
            state.legacyCompatibilityPermanentlyRevoked = true
            state.legacyAutoAuthorizeBlockedByRevocation = true
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreGeometry = nil
            Self.revokeAuthorizationLocked(&state, reason: "旧控制传输已断开或替换失败")
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
            return true
        }
    }

    /// 仅供 PR 2 过渡期 `DeviceSession.updateControl(.ready)` 在权威单锁内原子执行 `enableControl` 并在空首帧/延迟旋转等待期登记待启控（R5 P0-1 / R6 P0-4 / R7 P0-3 / P1-1，PR 3b 删除）。
    @available(*, deprecated, message: "PR 3b 将移除；PR 3a 迁移 CoreDeviceDriver 后删除")
    internal func enableControlForLegacyUpdateReady(
        capabilities newCapabilities: Capabilities?,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64
    ) -> Bool {
        stateLock.withLock { state in
            guard !state.canonicalConnectionEverAttached else { return false }
            return Self.enableControlLocked(
                &state,
                now: clock.nowNanoseconds(),
                capabilities: newCapabilities,
                expectedSession: expectedSession,
                expectedConnectionEpoch: expectedConnectionEpoch,
                expectedStateRevision: nil,
                requireAwaitingBinding: false,
                registerLegacyPendingIfAwaitingFirstFrame: true,
                restoreLegacyAuthOnPendingFirstFrame: false
            )
        }
    }

    /// 仅供 PR 2 过渡期废弃无护栏 `DeviceSession.setBindingProof(_:)` 使用；一旦挂载过规范连接 B 即在权威单锁内无条件拒绝（R7 P0-3，PR 3b 删除）。
    @available(*, deprecated, message: "PR 3b 将移除；请改用受护栏 setBindingProof(_:expectedSession:expectedConnectionEpoch:)")
    internal func setBindingProofForLegacyCompat(
        _ proof: BindingProof,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64
    ) -> Bool {
        stateLock.withLock { state in
            Self.setBindingProofLocked(
                &state,
                now: clock.nowNanoseconds(),
                proof: proof,
                expectedSession: expectedSession,
                expectedConnectionEpoch: expectedConnectionEpoch,
                rejectIfCanonicalConnectionAttached: true
            )
        }
    }

    /// 仅供 PR 2 过渡期废弃无护栏 `DeviceSession.markRecovered(...)` 使用；一旦挂载过规范连接 B 即在权威单锁内无条件拒绝（R7 P0-3，PR 3b 删除）。
    @available(*, deprecated, message: "PR 3b 将移除；请改用受护栏 markRecovered(...expectedSession:expectedConnectionEpoch:)")
    internal func markRecoveredForLegacyCompat(
        controlReady wantsControlReady: Bool,
        bindingProof newProof: BindingProof? = nil,
        capabilities updatedCapabilities: Capabilities? = nil,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64
    ) -> Bool {
        stateLock.withLock { state in
            Self.markRecoveredLocked(
                &state,
                now: clock.nowNanoseconds(),
                controlReady: wantsControlReady,
                bindingProof: newProof,
                capabilities: updatedCapabilities,
                expectedSession: expectedSession,
                expectedConnectionEpoch: expectedConnectionEpoch,
                expectedStateRevision: nil,
                requireAwaitingBinding: false,
                rejectIfCanonicalConnectionAttached: true
            )
        }
    }

    /// 仅供 PR 2 过渡期废弃无护栏 `DeviceSession.grantInputAuthorization(owner:expectedPermitSequence:)` 使用；一旦挂载过规范连接 B 即在权威单锁内无条件拒绝（R7 P0-3，PR 3b 删除）。
    @available(*, deprecated, message: "PR 3b 将移除；请改用受护栏 grantAuthorization(owner:expectedSession:expectedConnectionEpoch:expectedAuthorizationSequence:)")
    internal func grantAuthorizationForLegacyCompat(
        owner: InputOwner,
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        expectedAuthorizationSequence: UInt64
    ) -> UInt64? {
        stateLock.withLock { state in
            Self.grantAuthorizationLocked(
                &state,
                now: clock.nowNanoseconds(),
                owner: owner,
                expectedSession: expectedSession,
                expectedConnectionEpoch: expectedConnectionEpoch,
                expectedAuthorizationSequence: expectedAuthorizationSequence,
                rejectIfCanonicalConnectionAttached: true
            )
        }
    }

    /// 仅供 PR 2 过渡期 `DeviceInputExecutor.resolveIntentAtEntry` 使用（R8 P0-4，PR 3b 删除）：
    /// 在权威单锁内原子核对 `!canonicalConnectionEverAttached` 并采样旧意图首次归属三元组；
    /// 一旦会话挂载过规范连接 B（经 `DeviceSession` 或内核 `attachControlConnection`），立即返回 `nil` 永久关闭旧意图自动补齐。
    @available(*, deprecated, message: "PR 3b 将移除；请改用携带完整 InputContext 的规范 InputIntent")
    internal func legacyIntentResolutionBindingIfAllowed() -> LegacyIntentOwnershipPin.Binding? {
        stateLock.withLock { state in
            guard !state.canonicalConnectionEverAttached else { return nil }
            let fallbackAuth: UInt64 = (state.config.authorizationPolicy == .authorizedUntilRevoked)
                ? state.authorizationState.sequence
                : 0
            return LegacyIntentOwnershipPin.Binding(
                stateMachineInstanceID: state.instanceID,
                connectionEpoch: state.connectionEpoch,
                authorizationSequence: fallbackAuth
            )
        }
    }

    /// 仅供 PR 2 过渡期 `DeviceInputExecutor.revokePermitAndDrain` 在仅投屏期间收到流中旋转失效信号时累计待到达旋转帧数、
    /// 同步置位权威新帧门禁 `requiresFreshFrameForControl = true` 并推进生产时间下界（R6 P0-5 / R7 P0-1 / R8 P0-2 / P0-3，PR 3b 删除）：
    /// 既阻断旋转通知前生产的过期元数据抵消计数，也阻断 `markRecovered` / `grantAuthorization` 绕过待旋转门禁。
    @available(*, deprecated, message: "PR 3b 将移除；PR 3a 迁移 ScrcpySessionDriver 后删除")
    internal func markLegacyViewOnlyGeometryInvalidated() {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            state.legacyPendingControlReady = nil
            state.legacyViewOnlyRestoreGeometry = nil
            state.legacyPendingViewOnlyRotationFrames &+= 1
            state.requiresFreshFrameForControl = true
            Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
            state.stateRevision &+= 1
        }
    }

    /// 仅供 PR 2 过渡期 `ScrcpySessionDriver` 在同一未替换连接上执行 `setViewOnly(true) -> setViewOnly(false)` 时同步恢复旧代次元数据帧（或保留仅投屏期间到达的真实旋转帧）；
    /// - R5 P0-4：健康同源恢复合成 `frameID = 0`（不记入呈现窗口），绝不抢占后续真实旋转元数据 `frameID = 1`；
    /// - R6 P0-1 / P0-2 / P0-5 / P1-2 / R7 P0-1 / P0-3 / P0-5：全程仅读取权威单锁内的 `canonicalConnectionEverAttached`、`legacyCompatibilityPermanentlyRevoked`、
    ///   `legacyPendingViewOnlyRotationFrames`、`legacyViewOnlyRestoreGeometry` 与可选 `lastKnownOwner`；
    ///   只要仍有未抵消的仅投屏旋转帧（哪怕中间帧已到达），绝不提前启控或合成伪帧，转入 `.awaitingBinding` 等待最新一次旋转帧到达后再原子启控。
    @available(*, deprecated, message: "PR 3b 将移除；PR 3a 迁移 ScrcpySessionDriver 后删除")
    internal func applyLegacyViewOnlyRestoreIfNeeded(
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64,
        capabilities: Capabilities?,
        restoreAuthorization: Bool = true
    ) {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            guard !state.isViewOnly,
                  !state.videoInputFrozen,
                  !state.canonicalConnectionEverAttached,
                  !state.legacyCompatibilityPermanentlyRevoked,
                  !state.legacyAutoAuthorizeBlockedByRevocation,
                  !state.legacyViewOnlyRestoreBlockedUntilFreshFrame,
                  state.session == expectedSession,
                  state.connectionEpoch == expectedConnectionEpoch else { return }
            switch Self.probeActiveConnectionOrFaultLocked(&state, now: now, reason: "控制连接已断开", revokeAuthorization: true) {
            case .none:
                return
            case .faultedNow:
                state.stateRevision &+= 1
                return
            case .open:
                break
            }
            state.legacyPendingControlReady = nil

            // R7 P0-1：优先检查是否存在尚未被对应新几何帧抵消的仅投屏流中旋转（包括连续旋转 `second` 与多帧排队 `twoQueued`），
            // 即使当前会话代次已有前一次旋转的中间帧，也绝不得借中间旧方向帧恢复控制！
            if state.legacyPendingViewOnlyRotationFrames > 0 {
                if let caps = capabilities {
                    state.capabilities = caps
                }
                state.requiresFreshFrameForControl = true
                state.controlState = .awaitingBinding(reason: "需先核对当前会话新画面，暂未开放输入")
                state.legacyPendingControlReady = LegacyPendingControlReady(
                    session: state.session,
                    connectionEpoch: state.connectionEpoch,
                    capabilities: capabilities ?? state.capabilities,
                    restoreLegacyAuthOnFirstFrame: restoreAuthorization
                )
                Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
                Self.syncIntentDedupEpochIfChangedLocked(&state)
                state.stateRevision &+= 1
                return
            }

            if state.latestFrameSessionGeneration != state.session.generation || state.latestFrame == nil {
                // R6 P0-5：无有效权威几何时严禁合成旧伪帧，转入 `.awaitingBinding` 登记待启控，待真实旋转帧到达时原子启控并恢复授权。
                guard let restoreGeometry = state.legacyViewOnlyRestoreGeometry else {
                    if let caps = capabilities {
                        state.capabilities = caps
                    }
                    state.requiresFreshFrameForControl = true
                    state.controlState = .awaitingBinding(reason: "需先核对当前会话新画面，暂未开放输入")
                    state.legacyPendingControlReady = LegacyPendingControlReady(
                        session: state.session,
                        connectionEpoch: state.connectionEpoch,
                        capabilities: capabilities ?? state.capabilities,
                        restoreLegacyAuthOnFirstFrame: restoreAuthorization
                    )
                    Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
                    Self.syncIntentDedupEpochIfChangedLocked(&state)
                    state.stateRevision &+= 1
                    return
                }
                state.geometryID &+= 1
                let syntheticFrame = FrameSnapshot(
                    session: state.session,
                    frameID: 0,
                    geometryID: state.geometryID,
                    sourceSize: restoreGeometry.sourceSize,
                    orientation: restoreGeometry.orientation,
                    activeCrop: restoreGeometry.activeCrop,
                    receivedAtNanoseconds: now,
                    presentedAtNanoseconds: nil
                )
                state.hasEverAcceptedFrame = true
                state.latestFrame = syntheticFrame
                state.latestFrameSessionGeneration = state.session.generation
                state.acceptedFrameIDsForCurrentGeometry.removeAll()
                state.videoState = .ready
                state.videoInputFrozen = false
                state.frozenAtGeometryID = nil
                state.frozenAtNanoseconds = nil
                state.requiresFreshFrameForControl = false
            } else {
                // R4 P1-4：仅投屏期间或退出后重连前已收到当前代次全部最新真实旋转帧，原样保留该真实帧几何并解除同源重连等待标记。
                state.requiresFreshFrameForControl = false
            }
            if var caps = capabilities {
                caps.video = .available
                caps.capture = .available
                state.capabilities = caps
            }
            state.controlState = .ready
            if restoreAuthorization,
               !state.canonicalConnectionEverAttached,
               !state.legacyCompatibilityPermanentlyRevoked,
               !state.legacyAutoAuthorizeBlockedByRevocation,
               state.config.authorizationPolicy == .authorizedUntilRevoked,
               !state.authorizationState.isAuthorized,
               let restoreOwner = state.lastKnownOwner {
                let nextSeq = state.authorizationState.sequence &+ 1
                state.authorizationState = .authorized(sequence: nextSeq, owner: restoreOwner)
            }
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 仅供 PR 2 过渡期未迁移旧测试在 `markRecovered` / `updateControl(.ready)`（且未被显式撤权/换连接、且具备明确历史操作者）下承接 `.authorizedUntilRevoked`（R4 P0-2 / R6 P1-2 / R7 P0-5，PR 3b 删除）。
    @available(*, deprecated, message: "PR 3b 将移除；显式撤权后须调用受护栏 grantAuthorization")
    internal func restoreLegacyAuthorizedUntilRevokedIfEligible(
        expectedSession: SessionKey,
        expectedConnectionEpoch: UInt64
    ) {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            guard state.session == expectedSession,
                  state.connectionEpoch == expectedConnectionEpoch,
                  !state.canonicalConnectionEverAttached,
                  !state.legacyCompatibilityPermanentlyRevoked,
                  !state.legacyAutoAuthorizeBlockedByRevocation,
                  state.config.authorizationPolicy == .authorizedUntilRevoked,
                  !state.authorizationState.isAuthorized,
                  !state.isViewOnly,
                  !state.config.isPermanentlyViewOnly,
                  state.screenLockState.allowsRegularInput,
                  state.videoState.isReady,
                  state.latestFrameSessionGeneration == state.session.generation,
                  !state.videoInputFrozen,
                  !state.requiresFreshFrameForControl,
                  state.legacyPendingViewOnlyRotationFrames == 0,
                  state.controlState.isReady,
                  let restoreOwner = state.lastKnownOwner else {
                return
            }
            switch Self.probeActiveConnectionOrFaultLocked(&state, now: now, reason: "控制连接已断开", revokeAuthorization: true) {
            case .none:
                return
            case .faultedNow:
                state.stateRevision &+= 1
                return
            case .open:
                break
            }
            if state.config.bindingRequired, state.bindingProof?.isValid(at: now) != true {
                return
            }
            let nextSeq = state.authorizationState.sequence &+ 1
            state.authorizationState = .authorized(sequence: nextSeq, owner: restoreOwner)
            state.legacyAutoAuthorizeBlockedByRevocation = false
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    /// 仅供 PR 2 过渡期旧 `permitBox.update` / `revokePermitAndDrain` 垫片同步单锁内换代：
    /// 必须执行完整换代重置（清证明/画布/末帧/几何、要求新帧、推进生产时间下界、撤权并禁止借旧只读开关绕过新帧要求，R4 P1-5，PR 3b 删除）。
    @available(*, deprecated, message: "PR 3b 将移除；请改用 invalidateSessionAndBeginReconnect")
    internal func bumpGenerationForLegacyPermitBoxShim() {
        stateLock.withLock { state in
            let now = clock.nowNanoseconds()
            Self.abandonActiveGestureUntrustedIfPresentLocked(&state, now: now, revokeAuthorization: false)
            state.session = state.session.nextGeneration()
            state.bindingProof = nil
            state.legacyPendingControlReady = nil
            state.expectedSurfaceBinding = nil
            state.activePresentation = nil
            state.latestFrame = nil
            state.latestFrameSessionGeneration = nil
            state.geometryID = 0
            state.acceptedFrameIDsForCurrentGeometry.removeAll()
            state.highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            state.videoState = .waiting
            state.videoInputFrozen = false
            state.frozenAtGeometryID = nil
            state.frozenAtNanoseconds = nil
            state.requiresFreshFrameForControl = true
            Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
            state.legacyCompatibilityPermanentlyRevoked = true
            state.legacyAutoAuthorizeBlockedByRevocation = true
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreGeometry = nil
            state.controlState = state.isViewOnly
                ? .disabled(reason: "仅投屏模式已关闭控制")
                : .awaitingBinding(reason: "会话已换代，等待核对新画面")
            Self.revokeAuthorizationLocked(&state, reason: "旧 permitBox 兼容换代")
            Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
            Self.syncIntentDedupEpochIfChangedLocked(&state)
            state.stateRevision &+= 1
        }
    }

    // MARK: - 内部原子不变量实现（仅在 stateLock 内调用）

    private static func advanceMinimumAcceptedFrameProducedAtLocked(
        _ state: inout PermitState,
        toAtLeast timestamp: UInt64
    ) {
        if let existing = state.minimumAcceptedFrameProducedAtNanoseconds {
            state.minimumAcceptedFrameProducedAtNanoseconds = max(existing, timestamp)
        } else {
            state.minimumAcceptedFrameProducedAtNanoseconds = timestamp
        }
    }

    private static func isActiveConnectionOpenLocked(_ state: PermitState) -> Bool {
        guard let bound = state.activeConnection else { return false }
        return bound.connection.isOpen && bound.boundEpoch == state.connectionEpoch
    }

    /// 统一活跃连接存活探针（R5 P0-3 / R6 P0-3）：
    /// 任何可变入口一旦观测到已挂载连接 `!isOpen` 或纪元失配，必须立即在同一权威锁内执行完整故障收口，
    /// 绝不留活僵尸连接、绝不漏清证明/授权/待启控，亦绝不允许后续只读开关复活旧传输。
    private static func probeActiveConnectionOrFaultLocked(
        _ state: inout PermitState,
        now: UInt64,
        reason: String,
        revokeAuthorization: Bool
    ) -> ActiveConnectionProbeResult {
        guard let bound = state.activeConnection else { return .none }
        if bound.connection.isOpen && bound.boundEpoch == state.connectionEpoch {
            return .open
        }
        Self.faultCloseActiveConnectionLocked(
            &state,
            now: now,
            reason: reason,
            revokeAuthorization: revokeAuthorization
        )
        return .faultedNow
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

    /// 统一连接故障/污染关闭收口（R3 P0-4 / R4 P0-3 / R6 P0-3）：
    /// 写入 `.notSent`/`.deliveryUnknown`、清理失败、未可信放弃活跃手势及一切已观测断连全部汇入同一收口，
    /// 强制关连接、递增纪元、置故障态、清证明与手势、要求新帧、推进生产时间下界、撤权、清令牌并永久锁闭旧垫片复活。
    private static func faultCloseActiveConnectionLocked(
        _ state: inout PermitState,
        now: UInt64,
        reason: String,
        revokeAuthorization: Bool,
        blockLegacyViewOnlyRestore: Bool = true
    ) {
        Self.closeActiveConnectionLocked(&state)
        state.connectionEpoch &+= 1
        state.controlState = state.isViewOnly
            ? .disabled(reason: "仅投屏模式已关闭控制")
            : .fault(reason: reason, recoverable: true)
        state.bindingProof = nil
        state.legacyPendingControlReady = nil
        state.activeGesture = nil
        state.requiresFreshFrameForControl = true
        Self.advanceMinimumAcceptedFrameProducedAtLocked(&state, toAtLeast: now)
        if blockLegacyViewOnlyRestore {
            state.legacyCompatibilityPermanentlyRevoked = true
            state.legacyAutoAuthorizeBlockedByRevocation = true
            state.legacyViewOnlyRestoreBlockedUntilFreshFrame = true
            state.legacyPendingViewOnlyRotationFrames = 0
            state.legacyViewOnlyRestoreGeometry = nil
        }
        if revokeAuthorization {
            Self.revokeAuthorizationLocked(&state, reason: reason)
        }
        Self.purgeOutstandingTokensLocked(&state, reason: .revokedByTransition)
        Self.syncIntentDedupEpochIfChangedLocked(&state)
    }

    /// R3 P0-4：当已挂载控制连接的底层链路已不可逆断开（`!bound.connection.isOpen`）时，
    /// 在同一权威锁内执行完整故障收口，彻底避免后续旧链路“重新变真”直接免帧免授权恢复输入。
    @discardableResult
    private static func handleObservedClosedActiveConnectionLocked(
        _ state: inout PermitState,
        now: UInt64,
        reason: String
    ) -> Bool {
        guard let bound = state.activeConnection else { return false }
        guard !bound.connection.isOpen || bound.boundEpoch != state.connectionEpoch else { return false }
        Self.faultCloseActiveConnectionLocked(&state, now: now, reason: reason, revokeAuthorization: true)
        state.stateRevision &+= 1
        return true
    }

    private static func abandonActiveGestureUntrustedIfPresentLocked(
        _ state: inout PermitState,
        now: UInt64,
        revokeAuthorization: Bool,
        blockLegacyViewOnlyRestore: Bool = true
    ) {
        guard state.activeGesture != nil else { return }
        state.activeGesture = nil
        if state.activeConnection != nil {
            Self.faultCloseActiveConnectionLocked(
                &state,
                now: now,
                reason: "未可信释放活跃手势，已关闭受污染连接",
                revokeAuthorization: revokeAuthorization,
                blockLegacyViewOnlyRestore: blockLegacyViewOnlyRestore
            )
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

    private static func purgeOutstandingTokensLocked(
        _ state: inout PermitState,
        matchingGestureID gestureID: UUID,
        reason: TokenDiagnosticState
    ) {
        let matchingIDs = state.outstandingTokens.compactMap { (tokenID, token) in
            token.gestureID == gestureID ? tokenID : nil
        }
        for tokenID in matchingIDs {
            state.outstandingTokens.removeValue(forKey: tokenID)
            state.tokenDiagnostics.record(tokenID, state: reason)
        }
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
            state.cancelledGestureIDsInEpoch.removeAll(keepingCapacity: false)
            state.cancelledGestureTombstoneOverflowedInEpoch = false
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
        if context.stateMachineInstanceID != state.instanceID || context.session != state.session {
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
            || state.legacyPendingViewOnlyRotationFrames > 0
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
            if state.cancelledGestureTombstoneOverflowedInEpoch {
                return .failure(.permitCapacityExceeded)
            }
            guard let gid = gestureID,
                  state.activeGesture == nil,
                  !state.committedTouchDownGestureIDsInEpoch.contains(gid),
                  !state.cancelledGestureIDsInEpoch.contains(gid) else {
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
        now: UInt64,
        revokeAuthorizationOnFault: Bool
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
        let cleanupCtx = InputContext(
            deviceID: state.config.deviceID,
            stateMachineInstanceID: state.instanceID,
            session: gesture.session,
            connectionEpoch: gesture.connectionEpoch,
            authorizationSequence: gesture.authorizationSequence,
            geometryID: gesture.geometryID,
            owner: gesture.owner,
            binding: gesture.binding
        )
        let audit = makeWriteAuditSnapshotLocked(
            state: state,
            bound: bound,
            action: .touchCancel,
            context: cleanupCtx,
            isCleanupCancel: true,
            now: now
        )
        let capability = CommitWriteCapability(
            deviceID: state.config.deviceID,
            stateMachineInstanceID: state.instanceID,
            session: gesture.session,
            connection: bound.connection,
            connectionID: bound.connectionID,
            connectionEpoch: bound.boundEpoch,
            permitTokenID: tokenID,
            intentID: nil,
            commitSequenceCandidate: state.commitSequence &+ 1,
            isCleanupCancel: true,
            stateRevision: state.stateRevision,
            expectedPayload: payload,
            auditSnapshot: audit
        )
        defer { capability.invalidateAfterWriteScope() }

        let writeOutcome = bound.connection.write(payload, capability: capability)
        switch writeOutcome {
        case .committed:
            state.commitSequence &+= 1
            state.lastDispatchedAtNanoseconds = now
            state.tokenDiagnostics.record(tokenID, state: .consumed)
            return .committed

        case .notSent(let reason):
            Self.faultCloseActiveConnectionLocked(&state, now: now, reason: reason, revokeAuthorization: revokeAuthorizationOnFault)
            state.tokenDiagnostics.record(tokenID, state: .rejectedOnCommit)
            return .connectionFaulted

        case .deliveryUnknown(let reason):
            Self.faultCloseActiveConnectionLocked(&state, now: now, reason: reason, revokeAuthorization: revokeAuthorizationOnFault)
            state.tokenDiagnostics.record(tokenID, state: .deliveryUnknown)
            return .connectionFaulted
        }
    }

    private static func makeWriteAuditSnapshotLocked(
        state: PermitState,
        bound: BoundConnection,
        action: InputAction,
        context: InputContext,
        isCleanupCancel: Bool,
        now: UInt64
    ) -> PermitWriteAuditSnapshot {
        let bindingOK = !state.config.bindingRequired || (state.bindingProof?.isValid(at: now) == true)
        let presentationOK: Bool = {
            if state.config.requiresPresentationEvidence {
                return isPresentationValidLocked(state) && context.binding != nil && context.binding == state.activePresentation?.binding
            }
            if let ctxBinding = context.binding {
                return isPresentationValidLocked(state) && ctxBinding == state.activePresentation?.binding
            }
            return true
        }()
        return PermitWriteAuditSnapshot(
            stateRevision: state.stateRevision,
            sessionGeneration: state.session.generation,
            latestFrameSessionGeneration: state.latestFrameSessionGeneration,
            connectionEpoch: state.connectionEpoch,
            connectionID: bound.connectionID,
            connectionBoundEpoch: bound.boundEpoch,
            isViewOnly: state.isViewOnly,
            screenLockState: state.screenLockState,
            isAuthorized: state.authorizationState.isAuthorized,
            authorizationSequence: state.authorizationState.sequence,
            videoReady: state.videoState.isReady && state.latestFrame != nil,
            videoInputFrozen: state.videoInputFrozen,
            requiresFreshFrameForControl: state.requiresFreshFrameForControl,
            controlReady: state.controlState.isReady,
            bindingSatisfied: bindingOK,
            presentationSatisfied: presentationOK,
            requiresPresentationEvidence: state.config.requiresPresentationEvidence,
            contextBindingPresent: context.binding != nil,
            geometryID: state.geometryID,
            capabilityAvailable: state.capabilities[action.requiredCapability].isAvailable,
            isCleanupCancel: isCleanupCancel
        )
    }

    private static func fallbackPixelPoint(for size: PixelSize?) -> VideoPixelPoint? {
        guard let size, size.isValid else { return nil }
        return VideoPixelPoint(x: 0, y: 0, videoWidth: size.width, videoHeight: size.height)
    }

    private static func makeSnapshotLocked(_ state: PermitState) -> PermitStateSnapshot {
        PermitStateSnapshot(
            stateRevision: state.stateRevision,
            stateMachineInstanceID: state.instanceID,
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
            geometryFreezeEpoch: state.geometryFreezeEpoch,
            presentationClearEpoch: state.presentationClearEpoch,
            requiresFreshFrameForControl: state.requiresFreshFrameForControl,
            controlState: state.controlState,
            capabilities: state.capabilities,
            geometryID: state.geometryID,
            latestFrame: state.latestFrame,
            latestFrameSessionGeneration: state.latestFrameSessionGeneration,
            acceptedFrameIDsForCurrentGeometry: state.acceptedFrameIDsForCurrentGeometry.set,
            acceptedFrameProducedAtByID: state.acceptedFrameIDsForCurrentGeometry.producedAtByFrameID,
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
    /// 串行化修改 `record` 的读-改-写操作，但绝不把外部 `transform` 闭包放在 `lock` 内执行，
    /// 保持严格锁序 `recordUpdateLock -> lock`，使 `snapshot()` 在外部闭包运行期间永不阻塞或重入死锁。
    private let recordUpdateLock = OSAllocatedUnfairLock<Void>(initialState: ())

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
        recordUpdateLock.withLock { _ in
            var copy = lock.withLock { $0.record }
            transform(&copy)
            let updated = copy
            lock.withLock { storage in
                storage.record = updated
                storage.revision &+= 1
            }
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
        recordUpdateLock.withLock { _ in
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
    }

    public func markRecovered(verifiedIdentity: DeviceIdentityToken?) {
        recordUpdateLock.withLock { _ in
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
    }

    public func markOfflineAndIdle() {
        lock.withLock { storage in
            storage.isOnline = false
            storage.reconnectStatus = .idle
            storage.revision &+= 1
        }
    }
}

// MARK: - 4. SnapshotBroadcaster（锁外全序双版本单调快照扇出）

/// 锁外异步单调广播会话快照：
/// - 订阅初始化与后续发布统一经专用串行 `broadcastQueue` 排序，消除初始投递与注册之间的漏收窗口；
/// - 每个订阅方同时维护 `(permitRevision, orchestrationRevision)` 双高水位，绝不倒退投递旧快照。
public final class SnapshotBroadcaster: @unchecked Sendable {
    private struct SubscriberEntry {
        let continuation: AsyncStream<SessionSnapshot>.Continuation
        var lastPermitRevision: UInt64
        var lastOrchestrationRevision: UInt64
    }

    private struct State {
        var subscribers: [UUID: SubscriberEntry] = [:]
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

    /// 兼容入口：直接提供初始快照并按双高水位单调接收后续发布。
    public func subscribe(initialSnapshot: SessionSnapshot) -> AsyncStream<SessionSnapshot> {
        subscribe {
            (
                snapshot: initialSnapshot,
                permitRevision: initialSnapshot.permitStateRevision,
                orchestrationRevision: initialSnapshot.orchestrationRevision
            )
        }
    }

    /// 在广播器内部锁内原子完成首帧快照采样、初始入队与订阅注册，消除“初始投递与注册之间漏收发布”窗口；
    /// 同时独立于可能被外部 provider 阻塞的 `broadcastQueue`，绝不与测试或观察者死锁，且按双版本水位严格防止倒退。
    public func subscribe(
        snapshotProvider: @escaping @Sendable () -> (snapshot: SessionSnapshot, permitRevision: UInt64, orchestrationRevision: UInt64)
    ) -> AsyncStream<SessionSnapshot> {
        let token = UUID()
        return AsyncStream { continuation in
            self.stateLock.withLock { state in
                let initial = snapshotProvider()
                continuation.yield(initial.snapshot)
                state.subscribers[token] = SubscriberEntry(
                    continuation: continuation,
                    lastPermitRevision: initial.permitRevision,
                    lastOrchestrationRevision: initial.orchestrationRevision
                )
            }
            continuation.onTermination = { [weak self] _ in
                _ = self?.stateLock.withLock { state in
                    state.subscribers.removeValue(forKey: token)
                }
            }
        }
    }

    /// 按双版本 `(permitRevision, orchestrationRevision)` 单调性在专用串行队列上锁外投递快照。
    public func publish(
        _ snapshotProvider: @escaping @Sendable () -> (snapshot: SessionSnapshot, permitRevision: UInt64, orchestrationRevision: UInt64)
    ) {
        broadcastQueue.async { [weak self] in
            guard let self else { return }
            let produced = snapshotProvider()
            self.stateLock.withLock { state in
                guard Self.isMonotonicallyAdvancingOrEqual(
                    permit: produced.permitRevision,
                    orchestration: produced.orchestrationRevision,
                    previousPermit: state.lastPublishedPermitRevision,
                    previousOrchestration: state.lastPublishedOrchestrationRevision
                ) else {
                    return
                }
                state.lastPublishedPermitRevision = produced.permitRevision
                state.lastPublishedOrchestrationRevision = produced.orchestrationRevision

                for (id, var entry) in state.subscribers {
                    guard Self.isMonotonicallyAdvancingOrEqual(
                        permit: produced.permitRevision,
                        orchestration: produced.orchestrationRevision,
                        previousPermit: entry.lastPermitRevision,
                        previousOrchestration: entry.lastOrchestrationRevision
                    ) else {
                        continue
                    }
                    entry.lastPermitRevision = produced.permitRevision
                    entry.lastOrchestrationRevision = produced.orchestrationRevision
                    state.subscribers[id] = entry
                    entry.continuation.yield(produced.snapshot)
                }
            }
        }
    }

    private static func isMonotonicallyAdvancingOrEqual(
        permit: UInt64,
        orchestration: UInt64,
        previousPermit: UInt64,
        previousOrchestration: UInt64
    ) -> Bool {
        permit >= previousPermit && orchestration >= previousOrchestration
    }
}
