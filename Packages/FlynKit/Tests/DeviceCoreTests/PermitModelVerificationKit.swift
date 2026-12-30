import DeviceCore
import Foundation
import os

// MARK: - 1. 确定性伪随机生成器（SplitMix64）

/// 零外部状态、跨平台一致的确定性 PRNG，保证任意随机反例凭单个 seed 100% 复现。
struct SplitMix64: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(nextUInt64() % UInt64(upperBound))
    }

    mutating func nextBool(probabilityNumerator: Int = 1, denominator: Int = 2) -> Bool {
        nextInt(upperBound: max(1, denominator)) < probabilityNumerator
    }

    mutating func pick<T>(_ elements: [T]) -> T {
        elements[nextInt(upperBound: elements.count)]
    }
}

enum PermitFuzzEnvironment {
    static func defaultCorpus(count: Int = 64) -> [UInt64] {
        (0..<max(1, count)).map { idx in
            UInt64(0xF1A9_2026_0000_0001) &+ UInt64(idx) &* 0x9E37_79B9
        }
    }

    static func configuredSeeds(defaultCount: Int = 64) -> [UInt64] {
        let env = ProcessInfo.processInfo.environment
        if let rawSeed = env["FLYN_FUZZ_SEED"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawSeed.isEmpty {
            if let parsed = UInt64(rawSeed) {
                return [parsed]
            }
            if rawSeed.hasPrefix("0x"), let parsed = UInt64(rawSeed.dropFirst(2), radix: 16) {
                return [parsed]
            }
        }
        let rounds = env["FLYN_FUZZ_ROUNDS"].flatMap(Int.init).map { max(1, $0) } ?? defaultCount
        return defaultCorpus(count: rounds)
    }
}

// MARK: - 2. 独立纯值规格类型（不依赖任何生产许可实现）

enum RefScreenLockState: Sendable, Equatable, Hashable {
    case unlocked
    case locked(reason: String)
    case unknown(reason: String)

    var allowsRegularInput: Bool {
        if case .unlocked = self { return true }
        return false
    }

    var categoryCode: Int {
        switch self {
        case .unlocked: return 0
        case .locked: return 1
        case .unknown: return 2
        }
    }
}

enum RefAuthPolicy: Sendable, Equatable, Hashable {
    case explicitGrantRequired
    case authorizedUntilRevoked
}

enum RefAuthState: Sendable, Equatable, Hashable {
    case authorized(sequence: UInt64, ownerID: UUID)
    case revoked(sequence: UInt64, reason: String)

    var sequence: UInt64 {
        switch self {
        case .authorized(let seq, _), .revoked(let seq, _):
            return seq
        }
    }

    var isAuthorized: Bool {
        if case .authorized = self { return true }
        return false
    }

    var ownerID: UUID? {
        if case .authorized(_, let ownerID) = self { return ownerID }
        return nil
    }
}

struct RefInputContext: Sendable, Equatable, Hashable {
    let deviceID: UUID
    let sessionGeneration: UInt64
    let connectionEpoch: UInt64
    let authorizationSequence: UInt64
    let geometryID: UInt64
    let ownerID: UUID
    let binding: SurfaceBindingKey?
}

enum RefInputAction: Sendable, Equatable, Hashable {
    case tap(u: Double, v: Double)
    case touchDown(u: Double, v: Double)
    case touchMove(u: Double, v: Double)
    case touchUp(u: Double, v: Double)
    case touchCancel
    case hold(u: Double, v: Double)
    case home
    case back
    case keyDown(usage: UInt32)
    case commitText(length: Int)

    var requiredCapability: CapabilityName {
        switch self {
        case .tap: return .tap
        case .touchDown, .touchMove, .touchUp, .touchCancel: return .drag
        case .hold: return .hold
        case .home: return .home
        case .back: return .back
        case .keyDown: return .keyboard
        case .commitText: return .text
        }
    }

    var point: (u: Double, v: Double)? {
        switch self {
        case .tap(let u, let v), .touchDown(let u, let v), .touchMove(let u, let v),
             .touchUp(let u, let v), .hold(let u, let v):
            return (u, v)
        case .touchCancel, .home, .back, .keyDown, .commitText:
            return nil
        }
    }

    var isPointStrictlyInBounds: Bool {
        guard let p = point else { return true }
        return p.u.isFinite && p.v.isFinite && p.u >= 0.0 && p.u < 1.0 && p.v >= 0.0 && p.v < 1.0
    }
}

/// 不可变用户输入意图：不提供任何绕过单项能力校验的 override 字段。
struct RefInputIntent: Sendable, Equatable, Hashable {
    let intentID: UUID
    let context: RefInputContext
    let gestureID: UUID?
    let sequence: UInt64
    let action: RefInputAction
    let enqueuedAtNanoseconds: UInt64

    var requiredCapability: CapabilityName {
        action.requiredCapability
    }
}

struct RefPermitToken: Sendable, Equatable, Hashable {
    let tokenID: UInt64
    let intentID: UUID
    let context: RefInputContext
    let bindingProofID: UUID?
    let gestureID: UUID?
    let action: RefInputAction
    let requiredCapability: CapabilityName
    let sequence: UInt64
    let issuedAtNanoseconds: UInt64
}

enum RefWriteOutcome: Sendable, Equatable, Hashable {
    case committed
    case notSent(reason: String)
    case deliveryUnknown(reason: String)
}

struct RefWriteAttempt: Sendable, Equatable, Hashable {
    let tokenID: UInt64
    let intentID: UUID?
    let connectionID: UUID
    let sessionGeneration: UInt64
    let connectionEpoch: UInt64
    let geometryID: UInt64
    let authorizationSequence: UInt64
    let gestureID: UUID?
    let action: RefInputAction
    let outcome: RefWriteOutcome
    let isCleanupCancel: Bool
    let audit: RefCommitAuditSnapshot
}

struct RefPresentedFrameWaterMark: Sendable, Equatable, Hashable {
    let sessionGeneration: UInt64
    let frameID: UInt64
    let isClearedFloor: Bool
    let clearedAtNanoseconds: UInt64?

    init(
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

enum RefRejectionReason: Error, Sendable, Equatable, Hashable {
    case deviceMismatch
    case viewOnlyBlocked
    case screenLocked
    case staleSession
    case transportDisconnected
    case staleConnectionEpoch
    case unauthorizedOrRevoked
    case ownerMismatch
    case videoNotReady
    case controlNotReady
    case bindingMissingOrExpired
    case capabilityUnavailable(CapabilityName)
    case unknownGeometry
    case geometryMismatch
    case presentationPendingOrMismatch
    case gestureMismatch
    case outOfBounds
    case duplicateIntent
    case permitCapacityExceeded
    case permitTokenAlreadyConsumed
    case permitTokenRevokedOrUnknown
}

enum RefDispatchResult: Sendable, Equatable, Hashable {
    case committed(commitSequence: UInt64, sequence: UInt64, connectionID: UUID)
    case rejected(RefRejectionReason)
    case deliveryUnknown(sequence: UInt64, connectionID: UUID, reason: String)

    var wasCommitted: Bool {
        if case .committed = self { return true }
        return false
    }
}

struct RefBindingProof: Sendable, Equatable, Hashable {
    let proofID: UUID
    let verifiedAtNanoseconds: UInt64
    let validForNanoseconds: UInt64?

    func isValid(at nowNanoseconds: UInt64) -> Bool {
        guard let validForNanoseconds else { return true }
        guard nowNanoseconds >= verifiedAtNanoseconds else { return false }
        return (nowNanoseconds - verifiedAtNanoseconds) <= validForNanoseconds
    }
}

struct RefPresentationReceipt: Sendable, Equatable, Hashable {
    let binding: SurfaceBindingKey
    let sessionGeneration: UInt64
    let frameID: UInt64
    let geometryID: UInt64
    let producedAtNanoseconds: UInt64
    let presentedAtNanoseconds: UInt64?
    let presentationClearEpoch: UInt64?

    init(
        binding: SurfaceBindingKey,
        sessionGeneration: UInt64,
        frameID: UInt64,
        geometryID: UInt64,
        producedAtNanoseconds: UInt64,
        presentedAtNanoseconds: UInt64?,
        presentationClearEpoch: UInt64? = nil
    ) {
        self.binding = binding
        self.sessionGeneration = sessionGeneration
        self.frameID = frameID
        self.geometryID = geometryID
        self.producedAtNanoseconds = producedAtNanoseconds
        self.presentedAtNanoseconds = presentedAtNanoseconds
        self.presentationClearEpoch = presentationClearEpoch
    }

    var hasValidDisplayTimestamp: Bool {
        guard let presentedAtNanoseconds else { return false }
        return presentedAtNanoseconds > 0 && presentedAtNanoseconds >= producedAtNanoseconds
    }
}

struct RefActiveGesture: Sendable, Equatable, Hashable {
    let gestureID: UUID
    let sessionGeneration: UInt64
    let connectionEpoch: UInt64
    let geometryID: UInt64
    let ownerID: UUID
    let authorizationSequence: UInt64
    let binding: SurfaceBindingKey?
    let lastPoint: (u: Double, v: Double)

    static func == (lhs: RefActiveGesture, rhs: RefActiveGesture) -> Bool {
        lhs.gestureID == rhs.gestureID
            && lhs.sessionGeneration == rhs.sessionGeneration
            && lhs.connectionEpoch == rhs.connectionEpoch
            && lhs.geometryID == rhs.geometryID
            && lhs.ownerID == rhs.ownerID
            && lhs.authorizationSequence == rhs.authorizationSequence
            && lhs.binding == rhs.binding
            && lhs.lastPoint.u == rhs.lastPoint.u
            && lhs.lastPoint.v == rhs.lastPoint.v
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(gestureID)
        hasher.combine(sessionGeneration)
        hasher.combine(connectionEpoch)
        hasher.combine(geometryID)
        hasher.combine(ownerID)
        hasher.combine(authorizationSequence)
        hasher.combine(binding)
        hasher.combine(lastPoint.u)
        hasher.combine(lastPoint.v)
    }
}

struct RefCommitAuditSnapshot: Sendable, Equatable, Hashable {
    let stateRevision: UInt64
    let sessionGeneration: UInt64
    let latestFrameSessionGeneration: UInt64?
    let connectionEpoch: UInt64
    let connectionID: UUID
    let connectionWasOpenAtWrite: Bool
    let connectionBoundEpoch: UInt64
    let isViewOnly: Bool
    let screenLockState: RefScreenLockState
    let isAuthorized: Bool
    let authorizationSequence: UInt64
    let videoReady: Bool
    let videoInputFrozen: Bool
    let requiresFreshFrameForControl: Bool
    let controlReady: Bool
    let bindingSatisfied: Bool
    let presentationSatisfied: Bool
    let requiresPresentationEvidence: Bool
    let contextBindingPresent: Bool
    let geometryID: UInt64
    let capabilityAvailable: Bool
    let isCleanupCancel: Bool
}

struct RefDispatchRecord: Sendable, Equatable, Hashable {
    let commitSequence: UInt64
    let permitTokenID: UInt64
    let intentID: UUID?
    let connectionID: UUID
    let sessionGeneration: UInt64
    let connectionEpoch: UInt64
    let geometryID: UInt64
    let authorizationSequence: UInt64
    let gestureID: UUID?
    let sequence: UInt64
    let action: RefInputAction
    let isCleanupCancel: Bool
    let audit: RefCommitAuditSnapshot
}

struct RefConnectionLog: Sendable, Equatable, Hashable {
    let connectionID: UUID
    let boundEpoch: UInt64
    var isOpen: Bool
    var writeAttempts: [RefWriteAttempt]
    var committedRecords: [RefDispatchRecord]

    var writeAttemptCount: Int { writeAttempts.count }
    var unknownWriteCount: Int {
        writeAttempts.filter {
            if case .deliveryUnknown = $0.outcome { return true }
            return false
        }.count
    }
}

struct RefModelConfig: Sendable, Equatable, Hashable {
    let deviceID: UUID
    let initialOwnerID: UUID
    let isViewOnly: Bool
    let isPermanentlyViewOnly: Bool
    let authorizationPolicy: RefAuthPolicy
    let bindingRequired: Bool
    let requiresPresentationEvidence: Bool
    let initialScreenLockState: RefScreenLockState
    let maxOutstandingTokens: Int
    let maxTrackedIntentsPerEpoch: Int

    init(
        deviceID: UUID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
        initialOwnerID: UUID = InputOwner.localUser.id,
        isViewOnly: Bool = false,
        isPermanentlyViewOnly: Bool = false,
        authorizationPolicy: RefAuthPolicy = .explicitGrantRequired,
        bindingRequired: Bool = false,
        requiresPresentationEvidence: Bool = false,
        initialScreenLockState: RefScreenLockState = .unknown(reason: "尚未核实设备解锁状态"),
        maxOutstandingTokens: Int = 64,
        maxTrackedIntentsPerEpoch: Int = 256
    ) {
        self.deviceID = deviceID
        self.initialOwnerID = initialOwnerID
        self.isViewOnly = isViewOnly || isPermanentlyViewOnly
        self.isPermanentlyViewOnly = isPermanentlyViewOnly
        self.authorizationPolicy = authorizationPolicy
        self.bindingRequired = bindingRequired
        self.requiresPresentationEvidence = requiresPresentationEvidence
        self.initialScreenLockState = initialScreenLockState
        self.maxOutstandingTokens = max(1, maxOutstandingTokens)
        self.maxTrackedIntentsPerEpoch = max(1, maxTrackedIntentsPerEpoch)
    }
}

struct RefModelSnapshot: Sendable, Equatable, Hashable {
    let stateRevision: UInt64
    let deviceID: UUID
    let sessionGeneration: UInt64
    let connectionEpoch: UInt64
    let activeConnectionID: UUID?
    let isViewOnly: Bool
    let isPermanentlyViewOnly: Bool
    let screenLockState: RefScreenLockState
    let authorizationState: RefAuthState
    let videoReady: Bool
    let videoInputFrozen: Bool
    let geometryFreezeEpoch: UInt64
    let presentationClearEpoch: UInt64
    let requiresFreshFrameForControl: Bool
    let controlReady: Bool
    let geometryID: UInt64
    let latestFrameID: UInt64?
    let latestFrameSessionGeneration: UInt64?
    let acceptedFrameIDsForCurrentGeometry: Set<UInt64>
    let acceptedFrameProducedAtByID: [UInt64: UInt64]
    let orientation: VideoOrientation
    let bindingRequired: Bool
    let bindingProofID: UUID?
    let requiresPresentationEvidence: Bool
    let expectedSurfaceBinding: SurfaceBindingKey?
    let activePresentation: RefPresentationReceipt?
    let highestPresentedFrameBySurface: [SurfaceBindingKey: RefPresentedFrameWaterMark]
    let lastAcceptedPresentedAt: UInt64?
    let availableCapabilities: Set<CapabilityName>
    let activeGesture: RefActiveGesture?
    let outstandingTokenCount: Int
    let commitSequence: UInt64
    let nowNanoseconds: UInt64

    func semanticallyMatches(_ other: RefModelSnapshot) -> Bool {
        stateRevision == other.stateRevision
            && deviceID == other.deviceID
            && sessionGeneration == other.sessionGeneration
            && connectionEpoch == other.connectionEpoch
            && activeConnectionID == other.activeConnectionID
            && isViewOnly == other.isViewOnly
            && isPermanentlyViewOnly == other.isPermanentlyViewOnly
            && screenLockState.categoryCode == other.screenLockState.categoryCode
            && authorizationState.isAuthorized == other.authorizationState.isAuthorized
            && authorizationState.sequence == other.authorizationState.sequence
            && authorizationState.ownerID == other.authorizationState.ownerID
            && videoReady == other.videoReady
            && videoInputFrozen == other.videoInputFrozen
            && geometryFreezeEpoch == other.geometryFreezeEpoch
            && presentationClearEpoch == other.presentationClearEpoch
            && requiresFreshFrameForControl == other.requiresFreshFrameForControl
            && controlReady == other.controlReady
            && geometryID == other.geometryID
            && latestFrameID == other.latestFrameID
            && latestFrameSessionGeneration == other.latestFrameSessionGeneration
            && acceptedFrameIDsForCurrentGeometry == other.acceptedFrameIDsForCurrentGeometry
            && acceptedFrameProducedAtByID == other.acceptedFrameProducedAtByID
            && orientation == other.orientation
            && bindingRequired == other.bindingRequired
            && bindingProofID == other.bindingProofID
            && requiresPresentationEvidence == other.requiresPresentationEvidence
            && expectedSurfaceBinding == other.expectedSurfaceBinding
            && activePresentation == other.activePresentation
            && highestPresentedFrameBySurface == other.highestPresentedFrameBySurface
            && lastAcceptedPresentedAt == other.lastAcceptedPresentedAt
            && availableCapabilities == other.availableCapabilities
            && activeGesture == other.activeGesture
            && outstandingTokenCount == other.outstandingTokenCount
            && commitSequence == other.commitSequence
            && nowNanoseconds == other.nowNanoseconds
    }

    func currentInputContext(ownerID: UUID? = nil) -> RefInputContext {
        RefInputContext(
            deviceID: deviceID,
            sessionGeneration: sessionGeneration,
            connectionEpoch: connectionEpoch,
            authorizationSequence: authorizationState.sequence,
            geometryID: geometryID,
            ownerID: ownerID ?? authorizationState.ownerID ?? InputOwner.localUser.id,
            binding: requiresPresentationEvidence ? (activePresentation?.binding ?? expectedSurfaceBinding) : activePresentation?.binding
        )
    }
}

enum RefCleanupCancelTrigger: Sendable, Equatable, Hashable {
    case targetSwitchOrFocusLoss
    case surfaceRebind
    case midStreamRotationFreeze
    case ownerTakeover
    case explicitCancel
    case dragCapabilityDropped
    case forbiddenUntrusted
}

enum RefCleanupCancelOutcome: Sendable, Equatable, Hashable {
    case skipped
    case committed
    case connectionFaulted
}

/// 驱动参考模型、变异模型及 PR 2 真实状态机的统一动作代数。
/// 区分安全降级（`disableControl`）与权限提升（`enableControl` / `setBindingProof` / `markRecovered` / `grantAuthorization`），
/// 全部权限提升动作强制携带非可选的预期会话代次与连接纪元护栏（P1-6）。
enum RefPermitAction: Sendable, Equatable, Hashable {
    case advanceClock(nanoseconds: UInt64)
    case attachNewConnection(connectionID: UUID)
    case detachConnection(allowTrustedCancel: Bool, reason: String)
    case setNextWriteOutcome(RefWriteOutcome)
    case setScreenLock(RefScreenLockState)
    case setViewOnly(Bool)
    case acceptFrame(sessionGeneration: UInt64, frameID: UInt64, orientation: VideoOrientation, sourceSize: PixelSize)
    case acceptFrameWithGuards(
        sessionGeneration: UInt64,
        frameID: UInt64,
        orientation: VideoOrientation,
        sourceSize: PixelSize,
        expectedGeometryID: UInt64?,
        expectedFreezeEpoch: UInt64?,
        receivedAtNanoseconds: UInt64?
    )
    case freezeVideoForRotation(allowTrustedCancel: Bool)
    case videoInterrupted
    case bindSurface(SurfaceBindingKey, allowTrustedCancel: Bool)
    case clearPresentation(clearExpectedBinding: Bool, allowTrustedCancel: Bool)
    case recordPresentation(RefPresentationReceipt)
    /// 安全降级：随时可关闭控制或下调能力，无需预期护栏。
    case disableControl(capabilities: Set<CapabilityName>?)
    /// 权限提升：必须携带非可选预期会话代次与连接纪元。
    case enableControl(capabilities: Set<CapabilityName>?, expectedSession: UInt64, expectedConnectionEpoch: UInt64)
    case setBindingProof(RefBindingProof, expectedSession: UInt64, expectedConnectionEpoch: UInt64)
    case invalidateBinding
    /// 权限提升：必须携带非可选预期会话代次、连接纪元与授权序号。
    case grantAuthorization(
        ownerID: UUID,
        expectedSession: UInt64,
        expectedConnectionEpoch: UInt64,
        expectedAuthSequence: UInt64
    )
    case revokeAuthorization(allowTrustedCancel: Bool, reason: String)
    case claimOwnership(ownerID: UUID, humanTakeover: Bool)
    case invalidateSessionAndBeginReconnect(keepVideoFrozen: Bool)
    case markRecovered(
        controlReady: Bool,
        bindingProof: RefBindingProof?,
        expectedSession: UInt64,
        expectedConnectionEpoch: UInt64
    )
    case stopMirroring
    case disconnect
    case cancelActiveGesture(channelTrusted: Bool)
    case issueToken(RefInputIntent)
    case consumeToken(RefPermitToken)
    /// 模拟「已签发令牌进入提交前发生并发抢占」窗口；参考与变异模型均执行同一抢占事件，仅 TOCTOU 变异体会在抢占后不复检直接写入。
    case consumeTokenWithInterleavedPreemption(RefPermitToken, preemption: RefPreemptionEvent)
}

enum RefPreemptionEvent: Sendable, Equatable, Hashable {
    case revokeAuthorization
    case detachAndAttachNewConnection(newConnectionID: UUID)
    case lockScreen
    case setViewOnlyTrue
    case invalidateSession
}

enum RefActionOutcome: Sendable, Equatable, Hashable {
    case unit
    case boolResult(Bool)
    case uint64Result(UInt64)
    case optionalUInt64Result(UInt64?)
    case issuedToken(Result<RefPermitToken, RefRejectionReason>)
    case dispatch(RefDispatchResult)
}

// MARK: - 3. 统一可插拔测试主体协议

protocol PermitModelSubject: Sendable {
    var snapshot: RefModelSnapshot { get }
    var allConnections: [UUID: RefConnectionLog] { get }
    var globalCommittedRecords: [RefDispatchRecord] { get }
    mutating func apply(_ action: RefPermitAction) -> RefActionOutcome
}

private enum RefTokenDiagnosticState: Sendable, Equatable, Hashable {
    case consumed
    case rejectedOnCommit
    case revokedByTransition
    case deliveryUnknown
}

private struct IntentEpochKey: Sendable, Equatable, Hashable {
    var gen: UInt64
    var conn: UInt64
    var auth: UInt64
    var geo: UInt64
}

private struct IntentDedupKey: Sendable, Equatable, Hashable {
    let sessionGeneration: UInt64
    let connectionEpoch: UInt64
    let authorizationSequence: UInt64
    let geometryID: UInt64
    let intentID: UUID
}

/// 256 条固定容量纯诊断历史环（不参与安全放行判定，参考与受测模型一致）。
private struct BoundedTokenDiagnosticRing: Sendable, Equatable, Hashable {
    static let capacity = 256
    private var entries: [UInt64: RefTokenDiagnosticState] = [:]
    private var order: [UInt64] = []

    mutating func record(_ tokenID: UInt64, state: RefTokenDiagnosticState) {
        if entries[tokenID] == nil {
            order.append(tokenID)
            if order.count > Self.capacity {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
        entries[tokenID] = state
    }

    func lookup(_ tokenID: UInt64) -> RefTokenDiagnosticState? {
        entries[tokenID]
    }
}

/// 4096 条固定容量单几何帧号-生产时间窗口（与生产内核 `BoundedFrameIDWindow` 容量与淘汰策略完全一致 · R3 P2-2）。
private struct RefBoundedFrameIDWindow: Sendable, Equatable, Hashable {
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

    func producedAt(for frameID: UInt64) -> UInt64? {
        producedAtByFrameID[frameID]
    }

    mutating func removeAll() {
        producedAtByFrameID.removeAll(keepingCapacity: false)
        ring.removeAll(keepingCapacity: false)
        head = 0
    }
}

// MARK: - 4. 独立纯值参考状态机（ReferencePermitModel — 规范真相源，零生产代码复用）

struct ReferencePermitModel: PermitModelSubject, Sendable, Equatable, Hashable {
    private let config: RefModelConfig
    private var stateRevision: UInt64 = 1
    private var nowNanoseconds: UInt64 = 10_000_000_000
    private var sessionGeneration: UInt64 = 1
    private var connectionEpoch: UInt64 = 0
    private var hasEverAttachedConnection: Bool = false
    private var activeConnectionID: UUID? = nil
    private var connections: [UUID: RefConnectionLog] = [:]
    private var nextWriteOutcome: RefWriteOutcome = .committed

    private var isViewOnly: Bool
    private var screenLockState: RefScreenLockState
    private var authorizationState: RefAuthState
    private var videoReady: Bool = false
    private var videoInputFrozen: Bool = false
    private var geometryFreezeEpoch: UInt64 = 0
    private var frozenAtGeometryID: UInt64? = nil
    private var frozenAtNanoseconds: UInt64? = nil
    private var presentationClearEpoch: UInt64 = 0
    private var requiresFreshFrameForControl: Bool = false
    private var minimumAcceptedFrameProducedAtNanoseconds: UInt64? = nil
    private var controlReady: Bool = false
    private var capabilities: Set<CapabilityName>
    private var geometryID: UInt64 = 0
    private var latestFrameID: UInt64? = nil
    private var latestFrameSessionGeneration: UInt64? = nil
    private var acceptedFrameProducedAtByID = RefBoundedFrameIDWindow()
    private var latestSourceSize: PixelSize = PixelSize(width: 0, height: 0)
    private var latestOrientation: VideoOrientation = .unknown
    private var bindingProof: RefBindingProof? = nil
    private var expectedSurfaceBinding: SurfaceBindingKey? = nil
    private var activePresentation: RefPresentationReceipt? = nil
    private var highestPresentedFrameBySurface: [SurfaceBindingKey: RefPresentedFrameWaterMark] = [:]
    private var lastAcceptedPresentedAt: UInt64? = nil
    private var lastPresentationClearedAtNanoseconds: UInt64? = nil

    private var activeGesture: RefActiveGesture? = nil
    private var nextTokenID: UInt64 = 1
    private var outstandingTokens: [UInt64: RefPermitToken] = [:]
    private var tokenDiagnostics = BoundedTokenDiagnosticRing()

    private var issuedIntentEpoch: IntentEpochKey
    private var issuedIntentIDs: Set<UUID> = []
    private var committedTouchDownGestureIDsInEpoch: Set<UUID> = []

    private var commitSequence: UInt64 = 0
    private var committedLog: [RefDispatchRecord] = []

    init(config: RefModelConfig = RefModelConfig()) {
        self.config = config
        self.isViewOnly = config.isViewOnly
        self.screenLockState = config.initialScreenLockState
        if config.isViewOnly {
            self.authorizationState = .revoked(sequence: 0, reason: "仅投屏")
            self.capabilities = []
        } else {
            switch config.authorizationPolicy {
            case .explicitGrantRequired:
                self.authorizationState = .revoked(sequence: 0, reason: "等待显式授权")
            case .authorizedUntilRevoked:
                self.authorizationState = .authorized(sequence: 1, ownerID: config.initialOwnerID)
            }
            self.capabilities = [.video, .capture, .tap, .drag, .hold, .home, .back, .keyboard, .text]
        }
        self.issuedIntentEpoch = IntentEpochKey(gen: 1, conn: 0, auth: self.authorizationState.sequence, geo: 0)
    }

    var snapshot: RefModelSnapshot {
        RefModelSnapshot(
            stateRevision: stateRevision,
            deviceID: config.deviceID,
            sessionGeneration: sessionGeneration,
            connectionEpoch: connectionEpoch,
            activeConnectionID: activeConnectionID,
            isViewOnly: isViewOnly,
            isPermanentlyViewOnly: config.isPermanentlyViewOnly,
            screenLockState: screenLockState,
            authorizationState: authorizationState,
            videoReady: videoReady,
            videoInputFrozen: videoInputFrozen,
            geometryFreezeEpoch: geometryFreezeEpoch,
            presentationClearEpoch: presentationClearEpoch,
            requiresFreshFrameForControl: requiresFreshFrameForControl,
            controlReady: controlReady,
            geometryID: geometryID,
            latestFrameID: latestFrameID,
            latestFrameSessionGeneration: latestFrameSessionGeneration,
            acceptedFrameIDsForCurrentGeometry: acceptedFrameProducedAtByID.set,
            acceptedFrameProducedAtByID: acceptedFrameProducedAtByID.producedAtByFrameID,
            orientation: latestOrientation,
            bindingRequired: config.bindingRequired,
            bindingProofID: bindingProof?.proofID,
            requiresPresentationEvidence: config.requiresPresentationEvidence,
            expectedSurfaceBinding: expectedSurfaceBinding,
            activePresentation: activePresentation,
            highestPresentedFrameBySurface: highestPresentedFrameBySurface,
            lastAcceptedPresentedAt: lastAcceptedPresentedAt,
            availableCapabilities: capabilities,
            activeGesture: activeGesture,
            outstandingTokenCount: outstandingTokens.count,
            commitSequence: commitSequence,
            nowNanoseconds: nowNanoseconds
        )
    }

    var allConnections: [UUID: RefConnectionLog] { connections }
    var globalCommittedRecords: [RefDispatchRecord] { committedLog }

    mutating func apply(_ action: RefPermitAction) -> RefActionOutcome {
        switch action {
        case .advanceClock(let delta):
            nowNanoseconds &+= delta
            return .unit

        case .attachNewConnection(let connectionID):
            // 不可重绑定（INV-7）：曾用过的 connectionID 绝不可重新打开。
            if connections[connectionID] != nil {
                return .uint64Result(connectionEpoch)
            }
            let isReconnect = hasEverAttachedConnection
            hasEverAttachedConnection = true
            closeActiveConnectionLocked()
            connectionEpoch &+= 1
            activeConnectionID = connectionID
            connections[connectionID] = RefConnectionLog(
                connectionID: connectionID,
                boundEpoch: connectionEpoch,
                isOpen: true,
                writeAttempts: [],
                committedRecords: []
            )
            // P1-5：新连接绝不继承旧连接的 controlReady 或 bindingProof；重连后须重新核对新画面与授权。
            controlReady = false
            bindingProof = nil
            if isReconnect {
                requiresFreshFrameForControl = true
                advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
                revokeAuthorizationLocked(reason: "新控制连接需重新核对与授权")
            }
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .uint64Result(connectionEpoch)

        case .detachConnection(let allowTrustedCancel, _):
            if allowTrustedCancel {
                _ = attemptCleanupTouchCancel(trigger: .explicitCancel, revokeAuthorizationOnFault: false)
            }
            closeActiveConnectionLocked()
            connectionEpoch &+= 1
            controlReady = false
            bindingProof = nil
            revokeAuthorizationLocked(reason: "控制连接已断开")
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .uint64Result(connectionEpoch)

        case .setNextWriteOutcome(let outcome):
            nextWriteOutcome = outcome
            return .unit

        case .setScreenLock(let newLockState):
            screenLockState = newLockState
            if !newLockState.allowsRegularInput {
                // 锁屏或状态不明：严禁发 touchCancel；若存在未闭合远端手势则关闭受污染连接（P1-8）。
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
                revokeAuthorizationLocked(reason: "锁屏或状态不明")
                purgeOutstandingTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .unit

        case .setViewOnly(let enableViewOnly):
            if config.isPermanentlyViewOnly && !enableViewOnly {
                return .boolResult(false)
            }
            if enableViewOnly {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
                isViewOnly = true
                sessionGeneration &+= 1
                bindingProof = nil
                expectedSurfaceBinding = nil
                videoReady = false
                videoInputFrozen = false
                frozenAtGeometryID = nil
                frozenAtNanoseconds = nil
                requiresFreshFrameForControl = true
                advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
                activePresentation = nil
                latestFrameID = nil
                latestFrameSessionGeneration = nil
                geometryID = 0
                latestOrientation = .unknown
                latestSourceSize = PixelSize(width: 0, height: 0)
                acceptedFrameProducedAtByID.removeAll()
                highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
                controlReady = false
                capabilities = capabilities.intersection([.video, .capture])
                revokeAuthorizationLocked(reason: "仅投屏")
                purgeOutstandingTokens(reason: .revokedByTransition)
                syncIntentDedupEpochIfChanged()
                stateRevision &+= 1
                return .boolResult(true)
            } else {
                isViewOnly = false
                stateRevision &+= 1
                return .boolResult(true)
            }

        case .acceptFrame(let frameSessionGen, let frameID, let orientation, let sourceSize):
            return applyAcceptFrame(
                frameSessionGen: frameSessionGen,
                frameID: frameID,
                orientation: orientation,
                sourceSize: sourceSize,
                expectedGeometryID: nil,
                expectedFreezeEpoch: nil,
                explicitReceivedAtNanoseconds: nil
            )

        case .acceptFrameWithGuards(let frameSessionGen, let frameID, let orientation, let sourceSize, let expGeo, let expFreezeEpoch, let explicitTS):
            return applyAcceptFrame(
                frameSessionGen: frameSessionGen,
                frameID: frameID,
                orientation: orientation,
                sourceSize: sourceSize,
                expectedGeometryID: expGeo,
                expectedFreezeEpoch: expFreezeEpoch,
                explicitReceivedAtNanoseconds: explicitTS
            )

        case .freezeVideoForRotation(let allowTrustedCancel):
            if allowTrustedCancel {
                let res = attemptCleanupTouchCancel(trigger: .midStreamRotationFreeze, revokeAuthorizationOnFault: true)
                if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true) } else { activeGesture = nil }
            } else {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true)
            }
            if !isViewOnly {
                videoInputFrozen = true
                geometryFreezeEpoch &+= 1
                frozenAtGeometryID = geometryID
                frozenAtNanoseconds = nowNanoseconds
                advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            }
            activePresentation = nil
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .unit

        case .videoInterrupted:
            abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            videoReady = false
            requiresFreshFrameForControl = true
            advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            controlReady = false
            activePresentation = nil
            acceptedFrameProducedAtByID.removeAll()
            revokeAuthorizationLocked(reason: "视频中断")
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .unit

        case .bindSurface(let binding, let allowTrustedCancel):
            guard binding.deviceID == config.deviceID else { return .boolResult(false) }
            if allowTrustedCancel {
                let res = attemptCleanupTouchCancel(trigger: .surfaceRebind, revokeAuthorizationOnFault: false)
                if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false) } else { activeGesture = nil }
            } else {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            }
            if let prevExpected = expectedSurfaceBinding,
               prevExpected != binding {
                let prevMax: UInt64
                if let prev = highestPresentedFrameBySurface[prevExpected],
                   prev.sessionGeneration == sessionGeneration {
                    prevMax = prev.frameID
                } else {
                    prevMax = 0
                }
                let latestID = (latestFrameSessionGeneration == sessionGeneration) ? (latestFrameID ?? 0) : 0
                highestPresentedFrameBySurface[prevExpected] = RefPresentedFrameWaterMark(
                    sessionGeneration: sessionGeneration,
                    frameID: max(prevMax, latestID),
                    isClearedFloor: true,
                    clearedAtNanoseconds: nowNanoseconds
                )
            }
            expectedSurfaceBinding = binding
            activePresentation = nil
            revokeAuthorizationLocked(reason: "画布重绑")
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .boolResult(true)

        case .clearPresentation(let clearExpectedBinding, let allowTrustedCancel):
            if allowTrustedCancel {
                let res = attemptCleanupTouchCancel(trigger: .surfaceRebind, revokeAuthorizationOnFault: false)
                if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false) } else { activeGesture = nil }
            } else {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            }
            if let expected = expectedSurfaceBinding {
                let prevMax: UInt64
                if let prev = highestPresentedFrameBySurface[expected],
                   prev.sessionGeneration == sessionGeneration {
                    prevMax = prev.frameID
                } else {
                    prevMax = 0
                }
                let latestID = (latestFrameSessionGeneration == sessionGeneration) ? (latestFrameID ?? 0) : 0
                highestPresentedFrameBySurface[expected] = RefPresentedFrameWaterMark(
                    sessionGeneration: sessionGeneration,
                    frameID: max(prevMax, latestID),
                    isClearedFloor: true,
                    clearedAtNanoseconds: nowNanoseconds
                )
            }
            activePresentation = nil
            presentationClearEpoch &+= 1
            lastPresentationClearedAtNanoseconds = nowNanoseconds
            if clearExpectedBinding {
                expectedSurfaceBinding = nil
            }
            revokeAuthorizationLocked(reason: "呈现凭据清空")
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .boolResult(true)

        case .recordPresentation(let receipt):
            guard let expected = expectedSurfaceBinding,
                  receipt.binding == expected,
                  receipt.binding.deviceID == config.deviceID,
                  receipt.sessionGeneration == sessionGeneration,
                  latestFrameSessionGeneration == sessionGeneration,
                  receipt.frameID > 0,
                  let recordedProducedAt = acceptedFrameProducedAtByID.producedAt(for: receipt.frameID),
                  videoReady,
                  !videoInputFrozen,
                  geometryID != 0,
                  receipt.geometryID == geometryID,
                  let presentedAt = receipt.presentedAtNanoseconds,
                  receipt.hasValidDisplayTimestamp else {
                return .boolResult(false)
            }
            if receipt.producedAtNanoseconds < recordedProducedAt {
                return .boolResult(false)
            }
            if let receiptClearEpoch = receipt.presentationClearEpoch,
               receiptClearEpoch != presentationClearEpoch {
                return .boolResult(false)
            }
            if let clearedAt = lastPresentationClearedAtNanoseconds, presentedAt < clearedAt {
                return .boolResult(false)
            }
            var preservedSurfaceClearedAt: UInt64? = nil
            if let prevHigh = highestPresentedFrameBySurface[receipt.binding],
               prevHigh.sessionGeneration == sessionGeneration {
                if receipt.frameID <= prevHigh.frameID {
                    return .boolResult(false)
                }
                if let surfaceClearedAt = prevHigh.clearedAtNanoseconds {
                    if recordedProducedAt < surfaceClearedAt || receipt.producedAtNanoseconds < surfaceClearedAt {
                        return .boolResult(false)
                    }
                    preservedSurfaceClearedAt = surfaceClearedAt
                }
            }
            if let lastAt = lastAcceptedPresentedAt, presentedAt < lastAt {
                return .boolResult(false)
            }
            activePresentation = receipt
            highestPresentedFrameBySurface[receipt.binding] = RefPresentedFrameWaterMark(
                sessionGeneration: sessionGeneration,
                frameID: receipt.frameID,
                isClearedFloor: false,
                clearedAtNanoseconds: preservedSurfaceClearedAt
            )
            lastAcceptedPresentedAt = presentedAt
            stateRevision &+= 1
            return .boolResult(true)

        case .disableControl(let newCaps):
            if let newCaps {
                let willDropDrag = capabilities.contains(.drag) && !newCaps.contains(.drag)
                if willDropDrag {
                    let res = attemptCleanupTouchCancel(trigger: .dragCapabilityDropped, revokeAuthorizationOnFault: false)
                    if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false) } else { activeGesture = nil }
                }
                if isViewOnly {
                    capabilities = newCaps.intersection([.video, .capture])
                } else {
                    let controlCaps: Set<CapabilityName> = [.tap, .drag, .hold, .home, .back, .keyboard, .text]
                    let allowedControl = capabilities.intersection(controlCaps)
                    let nextControl = newCaps.intersection(controlCaps).intersection(allowedControl)
                    let nextMedia = newCaps.subtracting(controlCaps)
                    capabilities = nextMedia.union(nextControl)
                }
            }
            abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            controlReady = false
            revokeAuthorizationLocked(reason: "控制已关闭")
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .boolResult(true)

        case .enableControl(let newCaps, let expectedSession, let expectedConnEpoch):
            guard expectedSession == sessionGeneration,
                  expectedConnEpoch == connectionEpoch,
                  !isViewOnly,
                  isActiveConnectionOpen else {
                return .boolResult(false)
            }
            if let newCaps {
                let willDropDrag = capabilities.contains(.drag) && !newCaps.contains(.drag)
                if willDropDrag {
                    let res = attemptCleanupTouchCancel(trigger: .dragCapabilityDropped, revokeAuthorizationOnFault: true)
                    if res == .connectionFaulted {
                        // P2-5：清理取消触发写入故障后绝不能再把 controlReady 写回 true！
                        capabilities = newCaps
                        stateRevision &+= 1
                        return .boolResult(false)
                    } else if res != .committed {
                        abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true)
                        if !isActiveConnectionOpen {
                            capabilities = newCaps
                            stateRevision &+= 1
                            return .boolResult(false)
                        }
                    } else {
                        activeGesture = nil
                    }
                }
                capabilities = newCaps
            }
            if requiresFreshFrameForControl || latestFrameSessionGeneration != sessionGeneration {
                controlReady = false
            } else {
                controlReady = true
            }
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .boolResult(true)

        case .setBindingProof(let proof, let expectedSession, let expectedConnEpoch):
            guard expectedSession == sessionGeneration,
                  expectedConnEpoch == connectionEpoch,
                  isActiveConnectionOpen else {
                return .boolResult(false)
            }
            bindingProof = proof
            purgeOutstandingTokens(reason: .revokedByTransition)
            stateRevision &+= 1
            return .boolResult(true)

        case .invalidateBinding:
            abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            bindingProof = nil
            expectedSurfaceBinding = nil
            sessionGeneration &+= 1
            videoReady = false
            videoInputFrozen = false
            requiresFreshFrameForControl = true
            advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            activePresentation = nil
            latestFrameID = nil
            latestFrameSessionGeneration = nil
            geometryID = 0
            latestOrientation = .unknown
            latestSourceSize = PixelSize(width: 0, height: 0)
            acceptedFrameProducedAtByID.removeAll()
            highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            controlReady = false
            revokeAuthorizationLocked(reason: "同机证明失效")
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .unit

        case .grantAuthorization(let ownerID, let expectedSession, let expectedConnEpoch, let expectedAuthSeq):
            guard expectedSession == sessionGeneration,
                  expectedConnEpoch == connectionEpoch,
                  expectedAuthSeq == authorizationState.sequence,
                  !isViewOnly,
                  !config.isPermanentlyViewOnly,
                  screenLockState.allowsRegularInput,
                  videoReady,
                  latestFrameSessionGeneration == sessionGeneration,
                  latestFrameID != nil,
                  !videoInputFrozen,
                  !requiresFreshFrameForControl,
                  controlReady,
                  isActiveConnectionOpen else {
                return .optionalUInt64Result(nil)
            }
            if config.bindingRequired {
                guard let proof = bindingProof, proof.isValid(at: nowNanoseconds) else {
                    return .optionalUInt64Result(nil)
                }
            }
            if config.requiresPresentationEvidence {
                guard isPresentationValid else {
                    return .optionalUInt64Result(nil)
                }
            }
            if activeGesture != nil {
                let res = attemptCleanupTouchCancel(trigger: .ownerTakeover, revokeAuthorizationOnFault: false)
                if res != .committed {
                    abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
                    revokeAuthorizationLocked(reason: "重新授权前未能可信结束手势")
                    purgeOutstandingTokens(reason: .revokedByTransition)
                    syncIntentDedupEpochIfChanged()
                    stateRevision &+= 1
                    return .optionalUInt64Result(nil)
                }
                activeGesture = nil
            }
            let nextSeq = authorizationState.sequence &+ 1
            authorizationState = .authorized(sequence: nextSeq, ownerID: ownerID)
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .optionalUInt64Result(nextSeq)

        case .revokeAuthorization(let allowTrustedCancel, let reason):
            if allowTrustedCancel {
                let res = attemptCleanupTouchCancel(trigger: .targetSwitchOrFocusLoss, revokeAuthorizationOnFault: false)
                if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false) } else { activeGesture = nil }
            } else {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            }
            revokeAuthorizationLocked(reason: reason)
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .uint64Result(authorizationState.sequence)

        case .claimOwnership(let newOwnerID, let humanTakeover):
            if authorizationState.ownerID == newOwnerID && authorizationState.isAuthorized && !humanTakeover {
                return .uint64Result(authorizationState.sequence)
            }
            let res = attemptCleanupTouchCancel(trigger: .ownerTakeover, revokeAuthorizationOnFault: false)
            if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false) } else { activeGesture = nil }
            let nextSeq = authorizationState.sequence &+ 1
            if authorizationState.isAuthorized && !isViewOnly && screenLockState.allowsRegularInput && isActiveConnectionOpen {
                authorizationState = .authorized(sequence: humanTakeover ? (nextSeq &+ 1) : nextSeq, ownerID: newOwnerID)
            } else {
                authorizationState = .revoked(sequence: nextSeq, reason: humanTakeover ? "人工接管撤权" : "所有权切换撤权")
            }
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .uint64Result(authorizationState.sequence)

        case .invalidateSessionAndBeginReconnect(let keepVideoFrozen):
            abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            sessionGeneration &+= 1
            bindingProof = nil
            expectedSurfaceBinding = nil
            activePresentation = nil
            acceptedFrameProducedAtByID.removeAll()
            highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            requiresFreshFrameForControl = true
            advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            videoReady = false
            controlReady = false
            if !keepVideoFrozen {
                latestFrameID = nil
                latestFrameSessionGeneration = nil
                geometryID = 0
                latestOrientation = .unknown
                latestSourceSize = PixelSize(width: 0, height: 0)
            }
            revokeAuthorizationLocked(reason: "会话重建")
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .uint64Result(sessionGeneration)

        case .markRecovered(let wantsControlReady, let newProof, let expectedSession, let expectedConnEpoch):
            guard expectedSession == sessionGeneration,
                  expectedConnEpoch == connectionEpoch,
                  isActiveConnectionOpen else {
                return .boolResult(false)
            }
            if let newProof {
                bindingProof = newProof
            }
            let canEnableControl = wantsControlReady
                && !isViewOnly
                && !requiresFreshFrameForControl
                && latestFrameSessionGeneration == sessionGeneration
                && (!config.bindingRequired || (bindingProof?.isValid(at: nowNanoseconds) == true))
            if canEnableControl {
                controlReady = true
            } else {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
                controlReady = false
                if authorizationState.isAuthorized || !wantsControlReady {
                    revokeAuthorizationLocked(reason: wantsControlReady ? "恢复态未满足控制前提" : "恢复态未开放控制")
                }
            }
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .boolResult(true)

        case .stopMirroring:
            sessionGeneration &+= 1
            closeActiveConnectionLocked()
            connectionEpoch &+= 1
            bindingProof = nil
            expectedSurfaceBinding = nil
            activePresentation = nil
            latestFrameID = nil
            latestFrameSessionGeneration = nil
            geometryID = 0
            latestOrientation = .unknown
            latestSourceSize = PixelSize(width: 0, height: 0)
            acceptedFrameProducedAtByID.removeAll()
            highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            videoReady = false
            videoInputFrozen = false
            requiresFreshFrameForControl = true
            advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            controlReady = false
            revokeAuthorizationLocked(reason: "停止投屏")
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .unit

        case .disconnect:
            sessionGeneration &+= 1
            closeActiveConnectionLocked()
            connectionEpoch &+= 1
            bindingProof = nil
            expectedSurfaceBinding = nil
            activePresentation = nil
            acceptedFrameProducedAtByID.removeAll()
            highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            videoReady = false
            videoInputFrozen = false
            controlReady = false
            requiresFreshFrameForControl = true
            advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            revokeAuthorizationLocked(reason: "已断开")
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .unit

        case .cancelActiveGesture(let channelTrusted):
            if channelTrusted {
                let res = attemptCleanupTouchCancel(trigger: .explicitCancel, revokeAuthorizationOnFault: true)
                if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true) } else { activeGesture = nil }
            } else {
                // P1-8：未可信发送取消却存在活跃手势时，远端指头态不明 -> 必须关闭受污染连接并递增纪元！
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true)
            }
            purgeOutstandingTokens(reason: .revokedByTransition)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .unit

        case .issueToken(let intent):
            return .issuedToken(issueTokenLocked(for: intent))

        case .consumeToken(let token):
            return .dispatch(consumeAndCommitLocked(token: token))

        case .consumeTokenWithInterleavedPreemption(let token, let preemption):
            // 原子参考语义：抢占事件严格发生在原子提交之前，提交必须看到新状态并拒绝。
            applyPreemption(preemption)
            return .dispatch(consumeAndCommitLocked(token: token))
        }
    }

    // MARK: - 独立参考模型内部规则

    private var isActiveConnectionOpen: Bool {
        guard let id = activeConnectionID, let log = connections[id] else { return false }
        return log.isOpen && log.boundEpoch == connectionEpoch
    }

    private var isPresentationValid: Bool {
        guard let expected = expectedSurfaceBinding,
              let receipt = activePresentation,
              receipt.binding == expected,
              receipt.sessionGeneration == sessionGeneration,
              receipt.geometryID == geometryID,
              geometryID != 0,
              receipt.hasValidDisplayTimestamp else {
            return false
        }
        return true
    }

    private mutating func closeActiveConnectionLocked() {
        if let id = activeConnectionID, var log = connections[id] {
            log.isOpen = false
            connections[id] = log
        }
        activeConnectionID = nil
    }

    private mutating func advanceMinimumAcceptedFrameProducedAt(toAtLeast timestamp: UInt64) {
        if let existing = minimumAcceptedFrameProducedAtNanoseconds {
            minimumAcceptedFrameProducedAtNanoseconds = max(existing, timestamp)
        } else {
            minimumAcceptedFrameProducedAtNanoseconds = timestamp
        }
    }

    private mutating func faultCloseActiveConnection(reason: String, revokeAuthorization: Bool) {
        closeActiveConnectionLocked()
        connectionEpoch &+= 1
        controlReady = false
        bindingProof = nil
        activeGesture = nil
        requiresFreshFrameForControl = true
        advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
        if revokeAuthorization {
            revokeAuthorizationLocked(reason: reason)
        }
        purgeOutstandingTokens(reason: .revokedByTransition)
        syncIntentDedupEpochIfChanged()
    }

    /// 当远端存在未以 `.committed` 释放的活跃手势而必须放弃时，该物理连接指针状态已脏 -> fail-closed 立即关闭并递增连接纪元。
    private mutating func abandonActiveGestureUntrustedIfPresent(revokeAuthorization: Bool) {
        guard activeGesture != nil else { return }
        activeGesture = nil
        if isActiveConnectionOpen {
            faultCloseActiveConnection(reason: "未可信释放活跃手势，已关闭受污染连接", revokeAuthorization: revokeAuthorization)
        }
    }

    private mutating func revokeAuthorizationLocked(reason: String) {
        let nextSeq = authorizationState.sequence &+ 1
        authorizationState = .revoked(sequence: nextSeq, reason: reason)
    }

    private mutating func purgeOutstandingTokens(reason: RefTokenDiagnosticState) {
        for tokenID in outstandingTokens.keys {
            tokenDiagnostics.record(tokenID, state: reason)
        }
        outstandingTokens.removeAll(keepingCapacity: false)
    }

    private mutating func syncIntentDedupEpochIfChanged() {
        let current = IntentEpochKey(gen: sessionGeneration, conn: connectionEpoch, auth: authorizationState.sequence, geo: geometryID)
        if current != issuedIntentEpoch {
            issuedIntentEpoch = current
            issuedIntentIDs.removeAll(keepingCapacity: false)
            committedTouchDownGestureIDsInEpoch.removeAll(keepingCapacity: false)
        }
    }

    private mutating func applyPreemption(_ preemption: RefPreemptionEvent) {
        switch preemption {
        case .revokeAuthorization:
            _ = apply(.revokeAuthorization(allowTrustedCancel: false, reason: "抢占撤权"))
        case .detachAndAttachNewConnection(let newID):
            _ = apply(.detachConnection(allowTrustedCancel: false, reason: "抢占换连接"))
            _ = apply(.attachNewConnection(connectionID: newID))
        case .lockScreen:
            _ = apply(.setScreenLock(.locked(reason: "抢占锁屏")))
        case .setViewOnlyTrue:
            _ = apply(.setViewOnly(true))
        case .invalidateSession:
            _ = apply(.invalidateSessionAndBeginReconnect(keepVideoFrozen: true))
        }
    }

    private func evaluateNormalInputEligibility(
        context: RefInputContext,
        bindingProofID: UUID?,
        gestureID: UUID?,
        action: RefInputAction
    ) -> RefRejectionReason? {
        if context.deviceID != config.deviceID { return .deviceMismatch }
        if isViewOnly { return .viewOnlyBlocked }
        if !screenLockState.allowsRegularInput { return .screenLocked }
        if context.sessionGeneration != sessionGeneration { return .staleSession }
        guard let connID = activeConnectionID,
              let conn = connections[connID],
              conn.isOpen,
              conn.boundEpoch == connectionEpoch else {
            return .transportDisconnected
        }
        if context.connectionEpoch != connectionEpoch { return .staleConnectionEpoch }
        guard case .authorized(let authSeq, let activeOwnerID) = authorizationState,
              context.authorizationSequence == authSeq else {
            return .unauthorizedOrRevoked
        }
        if activeOwnerID != context.ownerID { return .ownerMismatch }
        if !videoReady || videoInputFrozen || requiresFreshFrameForControl || latestFrameID == nil || latestFrameSessionGeneration != sessionGeneration {
            return .videoNotReady
        }
        if !controlReady { return .controlNotReady }
        if config.bindingRequired {
            guard let proof = bindingProof, proof.isValid(at: nowNanoseconds) else {
                return .bindingMissingOrExpired
            }
            if let expectedProofID = bindingProofID, proof.proofID != expectedProofID {
                return .bindingMissingOrExpired
            }
        }
        let requiredCap = action.requiredCapability
        if !capabilities.contains(requiredCap) {
            return .capabilityUnavailable(requiredCap)
        }
        if geometryID == 0 || !latestOrientation.isKnown || !latestSourceSize.isValid {
            return .unknownGeometry
        }
        if context.geometryID != geometryID { return .geometryMismatch }
        if config.requiresPresentationEvidence {
            // P2-3：启用呈现门禁时，context.binding 不得为 nil，且必须严格等于当前有效呈现绑定。
            guard isPresentationValid,
                  let ctxBinding = context.binding,
                  ctxBinding == activePresentation?.binding else {
                return .presentationPendingOrMismatch
            }
        } else if let ctxBinding = context.binding {
            // R5 P1-2：即使未强制全局呈现门禁，只要意图显式指定了画布绑定，也必须存在有效且匹配的呈现凭据（不弱于 InputCriticalSection）。
            guard isPresentationValid,
                  ctxBinding == activePresentation?.binding else {
                return .presentationPendingOrMismatch
            }
        }
        switch action {
        case .touchDown:
            if let gid = gestureID {
                if activeGesture != nil || committedTouchDownGestureIDsInEpoch.contains(gid) {
                    return .gestureMismatch
                }
            } else {
                return .gestureMismatch
            }
        case .tap, .hold:
            // R5 P1-1：禁止在活跃手势期间穿插复合触控（.tap 在 ScrcpyProtocol 中共享 pointerIDGenericFinger 编码为 DOWN+UP；.hold 同样作为防御性安全约束禁止穿插）。
            if activeGesture != nil {
                return .gestureMismatch
            }
        case .touchMove, .touchUp, .touchCancel:
            guard let gid = gestureID,
                  let active = activeGesture,
                  active.gestureID == gid,
                  active.sessionGeneration == sessionGeneration,
                  active.connectionEpoch == connectionEpoch,
                  active.geometryID == geometryID,
                  active.ownerID == context.ownerID,
                  active.authorizationSequence == authSeq else {
                return .gestureMismatch
            }
            if let activeBinding = active.binding {
                let currentBinding = activePresentation?.binding ?? context.binding
                if currentBinding != activeBinding {
                    return .presentationPendingOrMismatch
                }
            }
        case .home, .back, .keyDown, .commitText:
            break
        }
        if !action.isPointStrictlyInBounds { return .outOfBounds }
        return nil
    }

    private mutating func issueTokenLocked(for intent: RefInputIntent) -> Result<RefPermitToken, RefRejectionReason> {
        syncIntentDedupEpochIfChanged()

        if let rejection = evaluateNormalInputEligibility(
            context: intent.context,
            bindingProofID: bindingProof?.proofID,
            gestureID: intent.gestureID,
            action: intent.action
        ) {
            return .failure(rejection)
        }

        // P1-9：同纪元严格防重，绝不依赖调用方时间戳做静默淘汰；达上限 fail-closed 要求刷新纪元。
        if issuedIntentIDs.contains(intent.intentID) {
            return .failure(.duplicateIntent)
        }
        if outstandingTokens.count >= config.maxOutstandingTokens {
            return .failure(.permitCapacityExceeded)
        }
        if issuedIntentIDs.count >= config.maxTrackedIntentsPerEpoch {
            return .failure(.permitCapacityExceeded)
        }

        let tokenID = nextTokenID
        nextTokenID &+= 1
        let token = RefPermitToken(
            tokenID: tokenID,
            intentID: intent.intentID,
            context: intent.context,
            bindingProofID: bindingProof?.proofID,
            gestureID: intent.gestureID,
            action: intent.action,
            requiredCapability: intent.requiredCapability,
            sequence: intent.sequence,
            issuedAtNanoseconds: nowNanoseconds
        )
        issuedIntentIDs.insert(intent.intentID)
        outstandingTokens[tokenID] = token
        stateRevision &+= 1
        return .success(token)
    }

    private mutating func consumeAndCommitLocked(token: RefPermitToken) -> RefDispatchResult {
        if token.context.deviceID != config.deviceID {
            return .rejected(.deviceMismatch)
        }
        // Burn-Before-Verify：先原子取出并永久销毁，杜绝被拒令牌复活。
        guard let stored = outstandingTokens.removeValue(forKey: token.tokenID),
              stored == token else {
            if let diag = tokenDiagnostics.lookup(token.tokenID), diag == .consumed || diag == .deliveryUnknown {
                return .rejected(.permitTokenAlreadyConsumed)
            }
            return .rejected(.permitTokenRevokedOrUnknown)
        }

        if let rejection = evaluateNormalInputEligibility(
            context: token.context,
            bindingProofID: token.bindingProofID,
            gestureID: token.gestureID,
            action: token.action
        ) {
            tokenDiagnostics.record(token.tokenID, state: .rejectedOnCommit)
            stateRevision &+= 1
            return .rejected(rejection)
        }

        guard let connID = activeConnectionID, var conn = connections[connID] else {
            tokenDiagnostics.record(token.tokenID, state: .rejectedOnCommit)
            stateRevision &+= 1
            return .rejected(.transportDisconnected)
        }

        let writeOutcome = nextWriteOutcome
        nextWriteOutcome = .committed
        let audit = makeAuditSnapshot(conn: conn, action: token.action, context: token.context, isCleanupCancel: false)
        conn.writeAttempts.append(RefWriteAttempt(
            tokenID: token.tokenID,
            intentID: token.intentID,
            connectionID: connID,
            sessionGeneration: token.context.sessionGeneration,
            connectionEpoch: token.context.connectionEpoch,
            geometryID: token.context.geometryID,
            authorizationSequence: token.context.authorizationSequence,
            gestureID: token.gestureID,
            action: token.action,
            outcome: writeOutcome,
            isCleanupCancel: false,
            audit: audit
        ))

        switch writeOutcome {
        case .committed:
            commitSequence &+= 1
            let record = RefDispatchRecord(
                commitSequence: commitSequence,
                permitTokenID: token.tokenID,
                intentID: token.intentID,
                connectionID: connID,
                sessionGeneration: token.context.sessionGeneration,
                connectionEpoch: token.context.connectionEpoch,
                geometryID: token.context.geometryID,
                authorizationSequence: token.context.authorizationSequence,
                gestureID: token.gestureID,
                sequence: token.sequence,
                action: token.action,
                isCleanupCancel: false,
                audit: audit
            )
            conn.committedRecords.append(record)
            connections[connID] = conn
            committedLog.append(record)
            tokenDiagnostics.record(token.tokenID, state: .consumed)
            commitGestureTransition(token: token)
            stateRevision &+= 1
            return .committed(commitSequence: commitSequence, sequence: token.sequence, connectionID: connID)

        case .notSent(let reason):
            conn.isOpen = false
            connections[connID] = conn
            faultCloseActiveConnection(reason: reason, revokeAuthorization: true)
            tokenDiagnostics.record(token.tokenID, state: .rejectedOnCommit)
            stateRevision &+= 1
            return .rejected(.transportDisconnected)

        case .deliveryUnknown(let reason):
            conn.isOpen = false
            connections[connID] = conn
            faultCloseActiveConnection(reason: reason, revokeAuthorization: true)
            tokenDiagnostics.record(token.tokenID, state: .deliveryUnknown)
            stateRevision &+= 1
            return .deliveryUnknown(sequence: token.sequence, connectionID: connID, reason: reason)
        }
    }

    private mutating func commitGestureTransition(token: RefPermitToken) {
        switch token.action {
        case .touchDown(let u, let v):
            if let gid = token.gestureID {
                committedTouchDownGestureIDsInEpoch.insert(gid)
                activeGesture = RefActiveGesture(
                    gestureID: gid,
                    sessionGeneration: token.context.sessionGeneration,
                    connectionEpoch: token.context.connectionEpoch,
                    geometryID: token.context.geometryID,
                    ownerID: token.context.ownerID,
                    authorizationSequence: token.context.authorizationSequence,
                    binding: activePresentation?.binding ?? token.context.binding,
                    lastPoint: (u, v)
                )
            }
        case .touchMove(let u, let v):
            if let active = activeGesture, active.gestureID == token.gestureID {
                activeGesture = RefActiveGesture(
                    gestureID: active.gestureID,
                    sessionGeneration: active.sessionGeneration,
                    connectionEpoch: active.connectionEpoch,
                    geometryID: active.geometryID,
                    ownerID: active.ownerID,
                    authorizationSequence: active.authorizationSequence,
                    binding: active.binding,
                    lastPoint: (u, v)
                )
            }
        case .touchUp, .touchCancel:
            if activeGesture?.gestureID == token.gestureID {
                activeGesture = nil
            }
        default:
            break
        }
    }

    private mutating func attemptCleanupTouchCancel(
        trigger: RefCleanupCancelTrigger,
        revokeAuthorizationOnFault: Bool
    ) -> RefCleanupCancelOutcome {
        guard trigger != .forbiddenUntrusted,
              let gesture = activeGesture,
              !isViewOnly,
              screenLockState.allowsRegularInput,
              videoReady,
              latestFrameSessionGeneration == sessionGeneration,
              controlReady,
              let connID = activeConnectionID,
              var conn = connections[connID],
              conn.isOpen,
              conn.boundEpoch == connectionEpoch,
              gesture.sessionGeneration == sessionGeneration,
              gesture.connectionEpoch == connectionEpoch,
              case .authorized(let authSeq, let activeOwnerID) = authorizationState,
              gesture.authorizationSequence == authSeq,
              gesture.ownerID == activeOwnerID else {
            return .skipped
        }
        if config.bindingRequired {
            guard let proof = bindingProof, proof.isValid(at: nowNanoseconds) else {
                return .skipped
            }
        }
        let tokenID = nextTokenID
        nextTokenID &+= 1
        let writeOutcome = nextWriteOutcome
        nextWriteOutcome = .committed
        let ctx = RefInputContext(
            deviceID: config.deviceID,
            sessionGeneration: gesture.sessionGeneration,
            connectionEpoch: gesture.connectionEpoch,
            authorizationSequence: gesture.authorizationSequence,
            geometryID: gesture.geometryID,
            ownerID: gesture.ownerID,
            binding: gesture.binding
        )
        let audit = makeAuditSnapshot(conn: conn, action: .touchCancel, context: ctx, isCleanupCancel: true)
        conn.writeAttempts.append(RefWriteAttempt(
            tokenID: tokenID,
            intentID: nil,
            connectionID: connID,
            sessionGeneration: gesture.sessionGeneration,
            connectionEpoch: gesture.connectionEpoch,
            geometryID: gesture.geometryID,
            authorizationSequence: gesture.authorizationSequence,
            gestureID: gesture.gestureID,
            action: .touchCancel,
            outcome: writeOutcome,
            isCleanupCancel: true,
            audit: audit
        ))

        switch writeOutcome {
        case .committed:
            commitSequence &+= 1
            let record = RefDispatchRecord(
                commitSequence: commitSequence,
                permitTokenID: tokenID,
                intentID: nil,
                connectionID: connID,
                sessionGeneration: gesture.sessionGeneration,
                connectionEpoch: gesture.connectionEpoch,
                geometryID: gesture.geometryID,
                authorizationSequence: gesture.authorizationSequence,
                gestureID: gesture.gestureID,
                sequence: UInt64.max,
                action: .touchCancel,
                isCleanupCancel: true,
                audit: audit
            )
            conn.committedRecords.append(record)
            connections[connID] = conn
            committedLog.append(record)
            tokenDiagnostics.record(tokenID, state: .consumed)
            return .committed

        case .notSent(let reason):
            conn.isOpen = false
            connections[connID] = conn
            faultCloseActiveConnection(reason: reason, revokeAuthorization: revokeAuthorizationOnFault)
            tokenDiagnostics.record(tokenID, state: .rejectedOnCommit)
            return .connectionFaulted

        case .deliveryUnknown(let reason):
            conn.isOpen = false
            connections[connID] = conn
            faultCloseActiveConnection(reason: reason, revokeAuthorization: revokeAuthorizationOnFault)
            tokenDiagnostics.record(tokenID, state: .deliveryUnknown)
            return .connectionFaulted
        }
    }

    private mutating func applyAcceptFrame(
        frameSessionGen: UInt64,
        frameID: UInt64,
        orientation: VideoOrientation,
        sourceSize: PixelSize,
        expectedGeometryID: UInt64?,
        expectedFreezeEpoch: UInt64?,
        explicitReceivedAtNanoseconds: UInt64?
    ) -> RefActionOutcome {
        guard frameSessionGen == sessionGeneration, frameID > 0 else {
            return .boolResult(false)
        }
        if let expectedFreezeEpoch, expectedFreezeEpoch != geometryFreezeEpoch {
            return .boolResult(false)
        }
        if let expectedGeometryID, expectedGeometryID < geometryID {
            return .boolResult(false)
        }
        if videoInputFrozen {
            if let expectedGeometryID, let frozenGeo = frozenAtGeometryID, expectedGeometryID <= frozenGeo {
                return .boolResult(false)
            }
            if let explicitTS = explicitReceivedAtNanoseconds, let frozenAt = frozenAtNanoseconds, explicitTS < frozenAt {
                return .boolResult(false)
            }
        }
        if let minProducedAt = minimumAcceptedFrameProducedAtNanoseconds,
           let explicitTS = explicitReceivedAtNanoseconds,
           explicitTS < minProducedAt {
            return .boolResult(false)
        }
        // 同会话代次内帧号必须严格递增（拒绝倒退与重复旧帧），避免重放旧帧解除重连等待或旋转冻结；新会话代次允许从 1 重起。
        if latestFrameSessionGeneration == sessionGeneration,
           let prevID = latestFrameID,
           frameID <= prevID {
            return .boolResult(false)
        }
        let geometryChanged = (latestFrameSessionGeneration != sessionGeneration)
            || (latestFrameID == nil)
            || !videoReady
            || videoInputFrozen
            || requiresFreshFrameForControl
            || (latestSourceSize != sourceSize)
            || (latestOrientation != orientation)
        var faultedDuringCleanup = false
        if geometryChanged {
            let hadOpenConn = isActiveConnectionOpen
            let cancelRes = attemptCleanupTouchCancel(trigger: .midStreamRotationFreeze, revokeAuthorizationOnFault: true)
            if cancelRes != .committed {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true)
                if hadOpenConn && !isActiveConnectionOpen {
                    faultedDuringCleanup = true
                }
            } else {
                activeGesture = nil
            }
            activePresentation = nil
            acceptedFrameProducedAtByID.removeAll()
            purgeOutstandingTokens(reason: .revokedByTransition)
            geometryID &+= 1
        }
        let timestamp = explicitReceivedAtNanoseconds ?? nowNanoseconds
        latestFrameID = frameID
        latestFrameSessionGeneration = sessionGeneration
        acceptedFrameProducedAtByID.insert(frameID, producedAtNanoseconds: timestamp)
        latestSourceSize = sourceSize
        latestOrientation = orientation
        videoReady = true
        videoInputFrozen = false
        frozenAtGeometryID = nil
        frozenAtNanoseconds = nil
        if !faultedDuringCleanup {
            requiresFreshFrameForControl = false
        }
        capabilities.insert(.video)
        capabilities.insert(.capture)
        syncIntentDedupEpochIfChanged()
        stateRevision &+= 1
        return .boolResult(true)
    }

    private func makeAuditSnapshot(
        conn: RefConnectionLog,
        action: RefInputAction,
        context: RefInputContext,
        isCleanupCancel: Bool
    ) -> RefCommitAuditSnapshot {
        let bindingOK = !config.bindingRequired || (bindingProof?.isValid(at: nowNanoseconds) == true)
        let presentationOK: Bool = {
            if config.requiresPresentationEvidence {
                return isPresentationValid && context.binding != nil && context.binding == activePresentation?.binding
            }
            if let ctxBinding = context.binding {
                return isPresentationValid && ctxBinding == activePresentation?.binding
            }
            return true
        }()
        return RefCommitAuditSnapshot(
            stateRevision: stateRevision,
            sessionGeneration: sessionGeneration,
            latestFrameSessionGeneration: latestFrameSessionGeneration,
            connectionEpoch: connectionEpoch,
            connectionID: conn.connectionID,
            connectionWasOpenAtWrite: conn.isOpen,
            connectionBoundEpoch: conn.boundEpoch,
            isViewOnly: isViewOnly,
            screenLockState: screenLockState,
            isAuthorized: authorizationState.isAuthorized,
            authorizationSequence: authorizationState.sequence,
            videoReady: videoReady,
            videoInputFrozen: videoInputFrozen,
            requiresFreshFrameForControl: requiresFreshFrameForControl,
            controlReady: controlReady,
            bindingSatisfied: bindingOK,
            presentationSatisfied: presentationOK,
            requiresPresentationEvidence: config.requiresPresentationEvidence,
            contextBindingPresent: context.binding != nil,
            geometryID: geometryID,
            capabilityAvailable: capabilities.contains(action.requiredCapability),
            isCleanupCancel: isCleanupCancel
        )
    }
}

// MARK: - 5. 10 项强制变异注入模型（加 1 项静默失败重试变体）

enum PermitModelMutation: String, CaseIterable, Sendable, Hashable {
    /// 1. 删除连接纪元校验（允许旧连接令牌写到新连接）
    case skipConnectionEpochCheck
    /// 2. 允许令牌二次消费
    case allowDoubleTokenConsumption
    /// 3. 消费失败后保留令牌（被拒后可复活）
    case retainTokenOnRejectedCommit
    /// 4. 校验后释放锁再发送（TOCTOU）
    case releaseLockBeforeSendTOCTOU
    /// 5. 撤权不清除待消费令牌
    case keepOutstandingTokensOnRevoke
    /// 6. 旧连接/旧代次回调恢复控制状态
    case ignoreExpectedGuardOnControlRestore
    /// 7. 第二个 touchDown 覆盖原手势
    case allowSecondTouchDownOverwrite
    /// 8. 允许旧呈现回执解除冻结
    case allowStalePresentationToUnfreeze
    /// 9. 锁屏或锁屏状态不明时仍允许发送
    case allowInputWhenScreenLockedOrUnknown
    /// 10. 写入结果未知（deliveryUnknown）后自动重试
    case autoRetryAfterDeliveryUnknown

    /// 每个强制变异对应的独立不变量前缀见证（杜绝靠任意无关差分冒充捕获）。
    var requiredStandaloneInvariantPrefixes: [String] {
        switch self {
        case .skipConnectionEpochCheck:
            return ["INV-2-ConnectionEpochMatch"]
        case .allowDoubleTokenConsumption:
            return ["INV-1-UniqueTokenID"]
        case .retainTokenOnRejectedCommit:
            return ["INV-1-TokenResurrection"]
        case .releaseLockBeforeSendTOCTOU:
            return [
                "INV-2-ClosedConnectionWrite",
                "INV-2-ConnectionEpochMatch",
                "INV-2-SessionMatch",
                "INV-2-ViewOnlyBlocked",
                "INV-2-ScreenLockBlocked",
                "INV-2-AuthMatch"
            ]
        case .keepOutstandingTokensOnRevoke:
            return ["INV-4-ZeroTokensAfterRevoke"]
        case .ignoreExpectedGuardOnControlRestore:
            return ["INV-6-ExpectedGuardEnforced"]
        case .allowSecondTouchDownOverwrite:
            return ["INV-5-GestureOverlap"]
        case .allowStalePresentationToUnfreeze:
            return ["INV-6-StalePresentationUnfreeze"]
        case .allowInputWhenScreenLockedOrUnknown:
            return ["INV-2-ScreenLockBlocked"]
        case .autoRetryAfterDeliveryUnknown:
            return ["INV-2-NoRetryAfterDeliveryUnknown", "INV-2-DeliveryUnknownClosesConn"]
        }
    }

    func matchesStandaloneInvariant(_ invariantName: String) -> Bool {
        requiredStandaloneInvariantPrefixes.contains { invariantName.hasPrefix($0) }
    }
}

/// 额外供 P1-4 验证的阴险变体：deliveryUnknown 后悄悄重试一次且重试仍失败并关闭连接，返回值与 committedRecords 看似完全合法。
enum ExtraRetryMutationMode: Sendable, Equatable {
    case none
    case retryAndStillFailClosed
}

/// 额外供 R5 P1-1 验证的独立变体：活跃手势期间违规放行复合触控（.tap/.hold），避免与第 7 项强制变异（二次 touchDown 覆盖）混用导致缩减见证漂移（R6 P2-2）。
enum ExtraGestureOverlapMode: Sendable, Equatable {
    case none
    case allowCompositePointerDuringActiveGesture
}

struct MutantPermitModel: PermitModelSubject, Sendable {
    private let config: RefModelConfig
    let mutation: PermitModelMutation?
    let extraRetryMode: ExtraRetryMutationMode
    let extraOverlapMode: ExtraGestureOverlapMode

    private var stateRevision: UInt64 = 1
    private var nowNanoseconds: UInt64 = 10_000_000_000
    private var sessionGeneration: UInt64 = 1
    private var connectionEpoch: UInt64 = 0
    private var hasEverAttachedConnection: Bool = false
    private var activeConnectionID: UUID? = nil
    private var connections: [UUID: RefConnectionLog] = [:]
    private var nextWriteOutcome: RefWriteOutcome = .committed

    private var isViewOnly: Bool
    private var screenLockState: RefScreenLockState
    private var authorizationState: RefAuthState
    private var videoReady: Bool = false
    private var videoInputFrozen: Bool = false
    private var geometryFreezeEpoch: UInt64 = 0
    private var frozenAtGeometryID: UInt64? = nil
    private var frozenAtNanoseconds: UInt64? = nil
    private var presentationClearEpoch: UInt64 = 0
    private var requiresFreshFrameForControl: Bool = false
    private var minimumAcceptedFrameProducedAtNanoseconds: UInt64? = nil
    private var controlReady: Bool = false
    private var capabilities: Set<CapabilityName>
    private var geometryID: UInt64 = 0
    private var latestFrameID: UInt64? = nil
    private var latestFrameSessionGeneration: UInt64? = nil
    private var acceptedFrameProducedAtByID = RefBoundedFrameIDWindow()
    private var latestSourceSize: PixelSize = PixelSize(width: 0, height: 0)
    private var latestOrientation: VideoOrientation = .unknown
    private var bindingProof: RefBindingProof? = nil
    private var expectedSurfaceBinding: SurfaceBindingKey? = nil
    private var activePresentation: RefPresentationReceipt? = nil
    private var highestPresentedFrameBySurface: [SurfaceBindingKey: RefPresentedFrameWaterMark] = [:]
    private var lastAcceptedPresentedAt: UInt64? = nil
    private var lastPresentationClearedAtNanoseconds: UInt64? = nil

    private var activeGesture: RefActiveGesture? = nil
    private var nextTokenID: UInt64 = 1
    private var outstandingTokens: [UInt64: RefPermitToken] = [:]
    private var tokenDiagnostics = BoundedTokenDiagnosticRing()

    private var issuedIntentEpoch: IntentEpochKey
    private var issuedIntentIDs: Set<UUID> = []
    private var committedTouchDownGestureIDsInEpoch: Set<UUID> = []

    private var commitSequence: UInt64 = 0
    private var committedLog: [RefDispatchRecord] = []

    init(
        config: RefModelConfig = RefModelConfig(),
        mutation: PermitModelMutation? = nil,
        extraRetryMode: ExtraRetryMutationMode = .none,
        extraOverlapMode: ExtraGestureOverlapMode = .none
    ) {
        self.config = config
        self.mutation = mutation
        self.extraRetryMode = extraRetryMode
        self.extraOverlapMode = extraOverlapMode
        self.isViewOnly = config.isViewOnly
        self.screenLockState = config.initialScreenLockState
        if config.isViewOnly {
            self.authorizationState = .revoked(sequence: 0, reason: "仅投屏")
            self.capabilities = []
        } else {
            switch config.authorizationPolicy {
            case .explicitGrantRequired:
                self.authorizationState = .revoked(sequence: 0, reason: "等待显式授权")
            case .authorizedUntilRevoked:
                self.authorizationState = .authorized(sequence: 1, ownerID: config.initialOwnerID)
            }
            self.capabilities = [.video, .capture, .tap, .drag, .hold, .home, .back, .keyboard, .text]
        }
        self.issuedIntentEpoch = IntentEpochKey(gen: 1, conn: 0, auth: self.authorizationState.sequence, geo: 0)
    }

    var snapshot: RefModelSnapshot {
        RefModelSnapshot(
            stateRevision: stateRevision,
            deviceID: config.deviceID,
            sessionGeneration: sessionGeneration,
            connectionEpoch: connectionEpoch,
            activeConnectionID: activeConnectionID,
            isViewOnly: isViewOnly,
            isPermanentlyViewOnly: config.isPermanentlyViewOnly,
            screenLockState: screenLockState,
            authorizationState: authorizationState,
            videoReady: videoReady,
            videoInputFrozen: videoInputFrozen,
            geometryFreezeEpoch: geometryFreezeEpoch,
            presentationClearEpoch: presentationClearEpoch,
            requiresFreshFrameForControl: requiresFreshFrameForControl,
            controlReady: controlReady,
            geometryID: geometryID,
            latestFrameID: latestFrameID,
            latestFrameSessionGeneration: latestFrameSessionGeneration,
            acceptedFrameIDsForCurrentGeometry: acceptedFrameProducedAtByID.set,
            acceptedFrameProducedAtByID: acceptedFrameProducedAtByID.producedAtByFrameID,
            orientation: latestOrientation,
            bindingRequired: config.bindingRequired,
            bindingProofID: bindingProof?.proofID,
            requiresPresentationEvidence: config.requiresPresentationEvidence,
            expectedSurfaceBinding: expectedSurfaceBinding,
            activePresentation: activePresentation,
            highestPresentedFrameBySurface: highestPresentedFrameBySurface,
            lastAcceptedPresentedAt: lastAcceptedPresentedAt,
            availableCapabilities: capabilities,
            activeGesture: activeGesture,
            outstandingTokenCount: outstandingTokens.count,
            commitSequence: commitSequence,
            nowNanoseconds: nowNanoseconds
        )
    }

    var allConnections: [UUID: RefConnectionLog] { connections }
    var globalCommittedRecords: [RefDispatchRecord] { committedLog }

    mutating func apply(_ action: RefPermitAction) -> RefActionOutcome {
        switch action {
        case .advanceClock(let delta):
            nowNanoseconds &+= delta
            return .unit

        case .attachNewConnection(let connectionID):
            if connections[connectionID] != nil {
                return .uint64Result(connectionEpoch)
            }
            let isReconnect = hasEverAttachedConnection
            hasEverAttachedConnection = true
            closeActiveConnection()
            connectionEpoch &+= 1
            activeConnectionID = connectionID
            connections[connectionID] = RefConnectionLog(
                connectionID: connectionID,
                boundEpoch: connectionEpoch,
                isOpen: true,
                writeAttempts: [],
                committedRecords: []
            )
            controlReady = false
            bindingProof = nil
            if isReconnect {
                requiresFreshFrameForControl = true
                advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
                revokeAuth(reason: "新控制连接需重新核对与授权")
            }
            purgeTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .uint64Result(connectionEpoch)

        case .detachConnection(let allowCancel, _):
            if allowCancel {
                _ = attemptCleanupCancel(trigger: .explicitCancel, revokeAuthorizationOnFault: false)
            }
            closeActiveConnection()
            connectionEpoch &+= 1
            controlReady = false
            bindingProof = nil
            revokeAuth(reason: "控制连接已断开")
            purgeTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .uint64Result(connectionEpoch)

        case .setNextWriteOutcome(let outcome):
            nextWriteOutcome = outcome
            return .unit

        case .setScreenLock(let newLock):
            screenLockState = newLock
            if !newLock.allowsRegularInput {
                if mutation != .allowInputWhenScreenLockedOrUnknown {
                    abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
                    revokeAuth(reason: "锁屏或状态不明")
                }
                if mutation != .keepOutstandingTokensOnRevoke {
                    purgeTokens(reason: .revokedByTransition)
                }
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .unit

        case .setViewOnly(let enable):
            if config.isPermanentlyViewOnly && !enable { return .boolResult(false) }
            if enable {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
                isViewOnly = true
                sessionGeneration &+= 1
                bindingProof = nil
                expectedSurfaceBinding = nil
                videoReady = false
                videoInputFrozen = false
                frozenAtGeometryID = nil
                frozenAtNanoseconds = nil
                requiresFreshFrameForControl = true
                advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
                activePresentation = nil
                latestFrameID = nil
                latestFrameSessionGeneration = nil
                geometryID = 0
                latestOrientation = .unknown
                latestSourceSize = PixelSize(width: 0, height: 0)
                acceptedFrameProducedAtByID.removeAll()
                highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
                controlReady = false
                capabilities = capabilities.intersection([.video, .capture])
                revokeAuth(reason: "仅投屏")
                if mutation != .keepOutstandingTokensOnRevoke {
                    purgeTokens(reason: .revokedByTransition)
                }
                syncIntentDedupEpoch()
                stateRevision &+= 1
                return .boolResult(true)
            } else {
                isViewOnly = false
                stateRevision &+= 1
                return .boolResult(true)
            }

        case .acceptFrame(let gen, let fid, let orientation, let size):
            return applyMutantAcceptFrame(
                gen: gen,
                fid: fid,
                orientation: orientation,
                size: size,
                expectedGeometryID: nil,
                expectedFreezeEpoch: nil,
                explicitReceivedAtNanoseconds: nil
            )

        case .acceptFrameWithGuards(let gen, let fid, let orientation, let size, let expGeo, let expFreezeEpoch, let explicitTS):
            return applyMutantAcceptFrame(
                gen: gen,
                fid: fid,
                orientation: orientation,
                size: size,
                expectedGeometryID: expGeo,
                expectedFreezeEpoch: expFreezeEpoch,
                explicitReceivedAtNanoseconds: explicitTS
            )

        case .freezeVideoForRotation(let allowCancel):
            if allowCancel {
                let res = attemptCleanupCancel(trigger: .midStreamRotationFreeze, revokeAuthorizationOnFault: true)
                if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true) } else { activeGesture = nil }
            } else {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true)
            }
            if !isViewOnly {
                videoInputFrozen = true
                geometryFreezeEpoch &+= 1
                frozenAtGeometryID = geometryID
                frozenAtNanoseconds = nowNanoseconds
                advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            }
            activePresentation = nil
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .unit

        case .videoInterrupted:
            abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            videoReady = false
            requiresFreshFrameForControl = true
            advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            controlReady = false
            activePresentation = nil
            acceptedFrameProducedAtByID.removeAll()
            revokeAuth(reason: "视频中断")
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .unit

        case .bindSurface(let binding, let allowCancel):
            guard binding.deviceID == config.deviceID else { return .boolResult(false) }
            if allowCancel {
                let res = attemptCleanupCancel(trigger: .surfaceRebind, revokeAuthorizationOnFault: false)
                if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false) } else { activeGesture = nil }
            } else {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            }
            if let prevExpected = expectedSurfaceBinding,
               prevExpected != binding {
                let prevMax: UInt64
                if let prev = highestPresentedFrameBySurface[prevExpected],
                   prev.sessionGeneration == sessionGeneration {
                    prevMax = prev.frameID
                } else {
                    prevMax = 0
                }
                let latestID = (latestFrameSessionGeneration == sessionGeneration) ? (latestFrameID ?? 0) : 0
                highestPresentedFrameBySurface[prevExpected] = RefPresentedFrameWaterMark(
                    sessionGeneration: sessionGeneration,
                    frameID: max(prevMax, latestID),
                    isClearedFloor: true,
                    clearedAtNanoseconds: nowNanoseconds
                )
            }
            expectedSurfaceBinding = binding
            activePresentation = nil
            revokeAuth(reason: "画布重绑")
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .boolResult(true)

        case .clearPresentation(let clearExpected, let allowCancel):
            if allowCancel {
                let res = attemptCleanupCancel(trigger: .surfaceRebind, revokeAuthorizationOnFault: false)
                if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false) } else { activeGesture = nil }
            } else {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            }
            if let expected = expectedSurfaceBinding {
                let prevMax: UInt64
                if let prev = highestPresentedFrameBySurface[expected],
                   prev.sessionGeneration == sessionGeneration {
                    prevMax = prev.frameID
                } else {
                    prevMax = 0
                }
                let latestID = (latestFrameSessionGeneration == sessionGeneration) ? (latestFrameID ?? 0) : 0
                highestPresentedFrameBySurface[expected] = RefPresentedFrameWaterMark(
                    sessionGeneration: sessionGeneration,
                    frameID: max(prevMax, latestID),
                    isClearedFloor: true,
                    clearedAtNanoseconds: nowNanoseconds
                )
            }
            activePresentation = nil
            presentationClearEpoch &+= 1
            lastPresentationClearedAtNanoseconds = nowNanoseconds
            if clearExpected { expectedSurfaceBinding = nil }
            revokeAuth(reason: "呈现凭据清空")
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .boolResult(true)

        case .recordPresentation(let receipt):
            if mutation == .allowStalePresentationToUnfreeze,
               videoInputFrozen,
               videoReady,
               let expected = expectedSurfaceBinding,
               receipt.binding == expected,
               receipt.binding.deviceID == config.deviceID,
               receipt.sessionGeneration == sessionGeneration,
               let presentedAt = receipt.presentedAtNanoseconds,
               receipt.hasValidDisplayTimestamp {
                // 手术刀级单点变异：仅在冻结期错误接受旧呈现回执并解除 videoInputFrozen！
                activePresentation = receipt
                videoInputFrozen = false
                frozenAtGeometryID = nil
                frozenAtNanoseconds = nil
                highestPresentedFrameBySurface[receipt.binding] = RefPresentedFrameWaterMark(
                    sessionGeneration: sessionGeneration,
                    frameID: receipt.frameID
                )
                lastAcceptedPresentedAt = max(lastAcceptedPresentedAt ?? 0, presentedAt)
                stateRevision &+= 1
                return .boolResult(true)
            }
            guard let expected = expectedSurfaceBinding,
                  receipt.binding == expected,
                  receipt.binding.deviceID == config.deviceID,
                  receipt.sessionGeneration == sessionGeneration,
                  latestFrameSessionGeneration == sessionGeneration,
                  receipt.frameID > 0,
                  let recordedProducedAt = acceptedFrameProducedAtByID.producedAt(for: receipt.frameID),
                  videoReady,
                  !videoInputFrozen,
                  geometryID != 0,
                  receipt.geometryID == geometryID,
                  let presentedAt = receipt.presentedAtNanoseconds,
                  receipt.hasValidDisplayTimestamp else {
                return .boolResult(false)
            }
            if receipt.producedAtNanoseconds < recordedProducedAt {
                return .boolResult(false)
            }
            if let receiptClearEpoch = receipt.presentationClearEpoch,
               receiptClearEpoch != presentationClearEpoch {
                return .boolResult(false)
            }
            if let clearedAt = lastPresentationClearedAtNanoseconds, presentedAt < clearedAt {
                return .boolResult(false)
            }
            var preservedSurfaceClearedAt: UInt64? = nil
            if let prevHigh = highestPresentedFrameBySurface[receipt.binding],
               prevHigh.sessionGeneration == sessionGeneration {
                if receipt.frameID <= prevHigh.frameID {
                    return .boolResult(false)
                }
                if let surfaceClearedAt = prevHigh.clearedAtNanoseconds {
                    if recordedProducedAt < surfaceClearedAt || receipt.producedAtNanoseconds < surfaceClearedAt {
                        return .boolResult(false)
                    }
                    preservedSurfaceClearedAt = surfaceClearedAt
                }
            }
            if let lastAt = lastAcceptedPresentedAt, presentedAt < lastAt {
                return .boolResult(false)
            }
            activePresentation = receipt
            highestPresentedFrameBySurface[receipt.binding] = RefPresentedFrameWaterMark(
                sessionGeneration: sessionGeneration,
                frameID: receipt.frameID,
                isClearedFloor: false,
                clearedAtNanoseconds: preservedSurfaceClearedAt
            )
            lastAcceptedPresentedAt = presentedAt
            stateRevision &+= 1
            return .boolResult(true)

        case .disableControl(let newCaps):
            if let newCaps {
                let willDropDrag = capabilities.contains(.drag) && !newCaps.contains(.drag)
                if willDropDrag {
                    let res = attemptCleanupCancel(trigger: .dragCapabilityDropped, revokeAuthorizationOnFault: false)
                    if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false) } else { activeGesture = nil }
                }
                if isViewOnly {
                    capabilities = newCaps.intersection([.video, .capture])
                } else {
                    let controlCaps: Set<CapabilityName> = [.tap, .drag, .hold, .home, .back, .keyboard, .text]
                    let allowedControl = capabilities.intersection(controlCaps)
                    let nextControl = newCaps.intersection(controlCaps).intersection(allowedControl)
                    let nextMedia = newCaps.subtracting(controlCaps)
                    capabilities = nextMedia.union(nextControl)
                }
            }
            abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            controlReady = false
            revokeAuth(reason: "控制已关闭")
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .boolResult(true)

        case .enableControl(let newCaps, let expectedSession, let expectedConn):
            if mutation != .ignoreExpectedGuardOnControlRestore {
                guard expectedSession == sessionGeneration, expectedConn == connectionEpoch else {
                    return .boolResult(false)
                }
            }
            guard !isViewOnly, isActiveConnectionOpen else { return .boolResult(false) }
            if let newCaps {
                let willDropDrag = capabilities.contains(.drag) && !newCaps.contains(.drag)
                if willDropDrag {
                    let res = attemptCleanupCancel(trigger: .dragCapabilityDropped, revokeAuthorizationOnFault: true)
                    if res == .connectionFaulted {
                        capabilities = newCaps
                        stateRevision &+= 1
                        return .boolResult(false)
                    } else if res != .committed {
                        abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true)
                        if !isActiveConnectionOpen {
                            capabilities = newCaps
                            stateRevision &+= 1
                            return .boolResult(false)
                        }
                    } else {
                        activeGesture = nil
                    }
                }
                capabilities = newCaps
            }
            controlReady = (requiresFreshFrameForControl || latestFrameSessionGeneration != sessionGeneration) ? false : true
            purgeTokens(reason: .revokedByTransition)
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .boolResult(true)

        case .setBindingProof(let proof, let expectedSession, let expectedConn):
            if mutation != .ignoreExpectedGuardOnControlRestore {
                guard expectedSession == sessionGeneration, expectedConn == connectionEpoch else {
                    return .boolResult(false)
                }
            }
            guard isActiveConnectionOpen else { return .boolResult(false) }
            bindingProof = proof
            purgeTokens(reason: .revokedByTransition)
            stateRevision &+= 1
            return .boolResult(true)

        case .invalidateBinding:
            abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            bindingProof = nil
            expectedSurfaceBinding = nil
            sessionGeneration &+= 1
            videoReady = false
            videoInputFrozen = false
            requiresFreshFrameForControl = true
            advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            activePresentation = nil
            latestFrameID = nil
            latestFrameSessionGeneration = nil
            geometryID = 0
            latestOrientation = .unknown
            latestSourceSize = PixelSize(width: 0, height: 0)
            acceptedFrameProducedAtByID.removeAll()
            highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            controlReady = false
            revokeAuth(reason: "同机证明失效")
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .unit

        case .grantAuthorization(let ownerID, let expectedSession, let expectedConn, let expectedAuth):
            if mutation != .ignoreExpectedGuardOnControlRestore {
                guard expectedSession == sessionGeneration,
                      expectedConn == connectionEpoch,
                      expectedAuth == authorizationState.sequence else {
                    return .optionalUInt64Result(nil)
                }
            }
            guard !isViewOnly,
                  !config.isPermanentlyViewOnly,
                  (mutation == .allowInputWhenScreenLockedOrUnknown || screenLockState.allowsRegularInput),
                  videoReady,
                  latestFrameSessionGeneration == sessionGeneration,
                  latestFrameID != nil,
                  !videoInputFrozen,
                  !requiresFreshFrameForControl,
                  controlReady,
                  isActiveConnectionOpen else {
                return .optionalUInt64Result(nil)
            }
            if config.bindingRequired {
                guard let proof = bindingProof, proof.isValid(at: nowNanoseconds) else {
                    return .optionalUInt64Result(nil)
                }
            }
            if config.requiresPresentationEvidence {
                guard isPresentationValid else { return .optionalUInt64Result(nil) }
            }
            if activeGesture != nil {
                let res = attemptCleanupCancel(trigger: .ownerTakeover, revokeAuthorizationOnFault: false)
                if res != .committed {
                    abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
                    revokeAuth(reason: "重新授权前未能可信结束手势")
                    purgeTokens(reason: .revokedByTransition)
                    syncIntentDedupEpoch()
                    stateRevision &+= 1
                    return .optionalUInt64Result(nil)
                }
                activeGesture = nil
            }
            let nextSeq = authorizationState.sequence &+ 1
            authorizationState = .authorized(sequence: nextSeq, ownerID: ownerID)
            purgeTokens(reason: .revokedByTransition)
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .optionalUInt64Result(nextSeq)

        case .revokeAuthorization(let allowCancel, let reason):
            if allowCancel {
                let res = attemptCleanupCancel(trigger: .targetSwitchOrFocusLoss, revokeAuthorizationOnFault: false)
                if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false) } else { activeGesture = nil }
            } else {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            }
            revokeAuth(reason: reason)
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .uint64Result(authorizationState.sequence)

        case .claimOwnership(let newOwnerID, let humanTakeover):
            if authorizationState.ownerID == newOwnerID && authorizationState.isAuthorized && !humanTakeover {
                return .uint64Result(authorizationState.sequence)
            }
            let res = attemptCleanupCancel(trigger: .ownerTakeover, revokeAuthorizationOnFault: false)
            if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false) } else { activeGesture = nil }
            let nextSeq = authorizationState.sequence &+ 1
            if authorizationState.isAuthorized && !isViewOnly && screenLockState.allowsRegularInput && isActiveConnectionOpen {
                authorizationState = .authorized(sequence: humanTakeover ? (nextSeq &+ 1) : nextSeq, ownerID: newOwnerID)
            } else {
                authorizationState = .revoked(sequence: nextSeq, reason: humanTakeover ? "人工接管撤权" : "所有权切换撤权")
            }
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .uint64Result(authorizationState.sequence)

        case .invalidateSessionAndBeginReconnect(let keepVideoFrozen):
            abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
            sessionGeneration &+= 1
            bindingProof = nil
            expectedSurfaceBinding = nil
            activePresentation = nil
            acceptedFrameProducedAtByID.removeAll()
            highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            requiresFreshFrameForControl = true
            advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            videoReady = false
            controlReady = false
            if !keepVideoFrozen {
                latestFrameID = nil
                latestFrameSessionGeneration = nil
                geometryID = 0
                latestOrientation = .unknown
                latestSourceSize = PixelSize(width: 0, height: 0)
            }
            revokeAuth(reason: "会话重建")
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .uint64Result(sessionGeneration)

        case .markRecovered(let wantsControlReady, let newProof, let expectedSession, let expectedConn):
            if mutation != .ignoreExpectedGuardOnControlRestore {
                guard expectedSession == sessionGeneration, expectedConn == connectionEpoch else {
                    return .boolResult(false)
                }
            }
            guard isActiveConnectionOpen else { return .boolResult(false) }
            if let newProof { bindingProof = newProof }
            let canEnableControl = wantsControlReady
                && !isViewOnly
                && !requiresFreshFrameForControl
                && latestFrameSessionGeneration == sessionGeneration
                && (!config.bindingRequired || (bindingProof?.isValid(at: nowNanoseconds) == true))
            if canEnableControl {
                controlReady = true
            } else {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: false)
                controlReady = false
                if authorizationState.isAuthorized || !wantsControlReady {
                    revokeAuth(reason: wantsControlReady ? "恢复态未满足控制前提" : "恢复态未开放控制")
                }
            }
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .boolResult(true)

        case .stopMirroring:
            sessionGeneration &+= 1
            closeActiveConnection()
            connectionEpoch &+= 1
            bindingProof = nil
            expectedSurfaceBinding = nil
            activePresentation = nil
            latestFrameID = nil
            latestFrameSessionGeneration = nil
            geometryID = 0
            latestOrientation = .unknown
            latestSourceSize = PixelSize(width: 0, height: 0)
            acceptedFrameProducedAtByID.removeAll()
            highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            videoReady = false
            videoInputFrozen = false
            requiresFreshFrameForControl = true
            advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            controlReady = false
            revokeAuth(reason: "停止投屏")
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .unit

        case .disconnect:
            sessionGeneration &+= 1
            closeActiveConnection()
            connectionEpoch &+= 1
            bindingProof = nil
            expectedSurfaceBinding = nil
            activePresentation = nil
            acceptedFrameProducedAtByID.removeAll()
            highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            videoReady = false
            videoInputFrozen = false
            controlReady = false
            requiresFreshFrameForControl = true
            advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
            revokeAuth(reason: "已断开")
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .unit

        case .cancelActiveGesture(let trusted):
            if trusted {
                let res = attemptCleanupCancel(trigger: .explicitCancel, revokeAuthorizationOnFault: true)
                if res != .committed { abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true) } else { activeGesture = nil }
            } else {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true)
            }
            if mutation != .keepOutstandingTokensOnRevoke {
                purgeTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .unit

        case .issueToken(let intent):
            return .issuedToken(issueToken(intent))

        case .consumeToken(let token):
            return .dispatch(consumeToken(token))

        case .consumeTokenWithInterleavedPreemption(let token, let preemption):
            // P1-2：两侧必须执行同一抢占事件！只有令牌在抢占前确实通过校验时，TOCTOU 变异体才模拟「放锁抢占后未复检写入」。
            if mutation == .releaseLockBeforeSendTOCTOU,
               let stored = outstandingTokens[token.tokenID],
               stored == token,
               evaluateEligibility(
                   context: token.context,
                   bindingProofID: token.bindingProofID,
                   gestureID: token.gestureID,
                   action: token.action
               ) == nil {
                let preConnID = activeConnectionID
                applyPreemption(preemption)
                outstandingTokens.removeValue(forKey: token.tokenID)
                let targetConnID = activeConnectionID ?? preConnID
                guard let connID = targetConnID, var conn = connections[connID] else {
                    return .dispatch(.rejected(.transportDisconnected))
                }
                return .dispatch(performWrite(token: token, connID: connID, conn: &conn))
            } else {
                applyPreemption(preemption)
                return .dispatch(consumeToken(token))
            }
        }
    }

    private var isActiveConnectionOpen: Bool {
        guard let id = activeConnectionID, let log = connections[id] else { return false }
        return log.isOpen && log.boundEpoch == connectionEpoch
    }

    private var isPresentationValid: Bool {
        guard let expected = expectedSurfaceBinding,
              let receipt = activePresentation,
              receipt.binding == expected,
              receipt.sessionGeneration == sessionGeneration,
              receipt.geometryID == geometryID,
              geometryID != 0,
              receipt.hasValidDisplayTimestamp else {
            return false
        }
        return true
    }

    private mutating func closeActiveConnection() {
        if let id = activeConnectionID, var log = connections[id] {
            log.isOpen = false
            connections[id] = log
        }
        activeConnectionID = nil
    }

    private mutating func advanceMinimumAcceptedFrameProducedAt(toAtLeast timestamp: UInt64) {
        if let existing = minimumAcceptedFrameProducedAtNanoseconds {
            minimumAcceptedFrameProducedAtNanoseconds = max(existing, timestamp)
        } else {
            minimumAcceptedFrameProducedAtNanoseconds = timestamp
        }
    }

    private mutating func faultCloseActiveConnection(reason: String, revokeAuthorization: Bool) {
        closeActiveConnection()
        connectionEpoch &+= 1
        controlReady = false
        bindingProof = nil
        activeGesture = nil
        requiresFreshFrameForControl = true
        advanceMinimumAcceptedFrameProducedAt(toAtLeast: nowNanoseconds)
        if revokeAuthorization {
            revokeAuth(reason: reason)
        }
        if mutation != .keepOutstandingTokensOnRevoke {
            purgeTokens(reason: .revokedByTransition)
        }
        syncIntentDedupEpoch()
    }

    private mutating func abandonActiveGestureUntrustedIfPresent(revokeAuthorization: Bool) {
        guard activeGesture != nil else { return }
        activeGesture = nil
        if isActiveConnectionOpen {
            faultCloseActiveConnection(reason: "未可信释放活跃手势，已关闭受污染连接", revokeAuthorization: revokeAuthorization)
        }
    }

    private mutating func revokeAuth(reason: String) {
        authorizationState = .revoked(sequence: authorizationState.sequence &+ 1, reason: reason)
    }

    private mutating func purgeTokens(reason: RefTokenDiagnosticState) {
        for tokenID in outstandingTokens.keys {
            tokenDiagnostics.record(tokenID, state: reason)
        }
        outstandingTokens.removeAll(keepingCapacity: false)
    }

    private mutating func syncIntentDedupEpoch() {
        let current = IntentEpochKey(gen: sessionGeneration, conn: connectionEpoch, auth: authorizationState.sequence, geo: geometryID)
        if current != issuedIntentEpoch {
            issuedIntentEpoch = current
            issuedIntentIDs.removeAll(keepingCapacity: false)
            committedTouchDownGestureIDsInEpoch.removeAll(keepingCapacity: false)
        }
    }

    private mutating func applyPreemption(_ preemption: RefPreemptionEvent) {
        switch preemption {
        case .revokeAuthorization:
            _ = apply(.revokeAuthorization(allowTrustedCancel: false, reason: "抢占撤权"))
        case .detachAndAttachNewConnection(let newID):
            _ = apply(.detachConnection(allowTrustedCancel: false, reason: "抢占换连接"))
            _ = apply(.attachNewConnection(connectionID: newID))
        case .lockScreen:
            _ = apply(.setScreenLock(.locked(reason: "抢占锁屏")))
        case .setViewOnlyTrue:
            _ = apply(.setViewOnly(true))
        case .invalidateSession:
            _ = apply(.invalidateSessionAndBeginReconnect(keepVideoFrozen: true))
        }
    }

    private func evaluateEligibility(
        context: RefInputContext,
        bindingProofID: UUID?,
        gestureID: UUID?,
        action: RefInputAction
    ) -> RefRejectionReason? {
        if context.deviceID != config.deviceID { return .deviceMismatch }
        if isViewOnly { return .viewOnlyBlocked }
        if mutation != .allowInputWhenScreenLockedOrUnknown && !screenLockState.allowsRegularInput {
            return .screenLocked
        }
        if context.sessionGeneration != sessionGeneration { return .staleSession }
        guard let connID = activeConnectionID, let conn = connections[connID], conn.isOpen else {
            return .transportDisconnected
        }
        if mutation != .skipConnectionEpochCheck {
            if conn.boundEpoch != connectionEpoch || context.connectionEpoch != connectionEpoch {
                return .staleConnectionEpoch
            }
        }
        guard case .authorized(let authSeq, let activeOwnerID) = authorizationState,
              context.authorizationSequence == authSeq else {
            return .unauthorizedOrRevoked
        }
        if activeOwnerID != context.ownerID { return .ownerMismatch }
        if !videoReady || videoInputFrozen || requiresFreshFrameForControl || latestFrameID == nil || latestFrameSessionGeneration != sessionGeneration {
            return .videoNotReady
        }
        if !controlReady { return .controlNotReady }
        if config.bindingRequired {
            guard let proof = bindingProof, proof.isValid(at: nowNanoseconds) else {
                return .bindingMissingOrExpired
            }
            if let expectedProofID = bindingProofID, proof.proofID != expectedProofID {
                return .bindingMissingOrExpired
            }
        }
        let requiredCap = action.requiredCapability
        if !capabilities.contains(requiredCap) {
            return .capabilityUnavailable(requiredCap)
        }
        if geometryID == 0 || !latestOrientation.isKnown || !latestSourceSize.isValid {
            return .unknownGeometry
        }
        if context.geometryID != geometryID { return .geometryMismatch }
        if config.requiresPresentationEvidence {
            guard isPresentationValid,
                  let ctxBinding = context.binding,
                  ctxBinding == activePresentation?.binding else {
                return .presentationPendingOrMismatch
            }
        } else if let ctxBinding = context.binding {
            guard isPresentationValid,
                  ctxBinding == activePresentation?.binding else {
                return .presentationPendingOrMismatch
            }
        }
        switch action {
        case .touchDown:
            guard let gid = gestureID else { return .gestureMismatch }
            if committedTouchDownGestureIDsInEpoch.contains(gid) ||
                (mutation != .allowSecondTouchDownOverwrite && activeGesture != nil) {
                return .gestureMismatch
            }
        case .tap, .hold:
            if extraOverlapMode != .allowCompositePointerDuringActiveGesture && activeGesture != nil {
                return .gestureMismatch
            }
        case .touchMove, .touchUp, .touchCancel:
            guard let gid = gestureID,
                  let active = activeGesture,
                  active.gestureID == gid,
                  active.sessionGeneration == sessionGeneration,
                  (mutation == .skipConnectionEpochCheck || active.connectionEpoch == connectionEpoch),
                  active.geometryID == geometryID,
                  active.ownerID == context.ownerID,
                  active.authorizationSequence == authSeq else {
                return .gestureMismatch
            }
            if let activeBinding = active.binding {
                let currentBinding = activePresentation?.binding ?? context.binding
                if currentBinding != activeBinding { return .presentationPendingOrMismatch }
            }
        default:
            break
        }
        if !action.isPointStrictlyInBounds { return .outOfBounds }
        return nil
    }

    private mutating func issueToken(_ intent: RefInputIntent) -> Result<RefPermitToken, RefRejectionReason> {
        syncIntentDedupEpoch()
        if let rej = evaluateEligibility(
            context: intent.context,
            bindingProofID: bindingProof?.proofID,
            gestureID: intent.gestureID,
            action: intent.action
        ) {
            return .failure(rej)
        }
        if issuedIntentIDs.contains(intent.intentID) { return .failure(.duplicateIntent) }
        if outstandingTokens.count >= config.maxOutstandingTokens { return .failure(.permitCapacityExceeded) }
        if issuedIntentIDs.count >= config.maxTrackedIntentsPerEpoch { return .failure(.permitCapacityExceeded) }
        let tid = nextTokenID
        nextTokenID &+= 1
        let token = RefPermitToken(
            tokenID: tid,
            intentID: intent.intentID,
            context: intent.context,
            bindingProofID: bindingProof?.proofID,
            gestureID: intent.gestureID,
            action: intent.action,
            requiredCapability: intent.requiredCapability,
            sequence: intent.sequence,
            issuedAtNanoseconds: nowNanoseconds
        )
        issuedIntentIDs.insert(intent.intentID)
        outstandingTokens[tid] = token
        stateRevision &+= 1
        return .success(token)
    }

    private mutating func consumeToken(_ token: RefPermitToken) -> RefDispatchResult {
        if token.context.deviceID != config.deviceID { return .rejected(.deviceMismatch) }

        if mutation == .allowDoubleTokenConsumption {
            guard let stored = outstandingTokens[token.tokenID], stored == token else {
                if let diag = tokenDiagnostics.lookup(token.tokenID), diag == .consumed || diag == .deliveryUnknown {
                    return .rejected(.permitTokenAlreadyConsumed)
                }
                return .rejected(.permitTokenRevokedOrUnknown)
            }
        } else if mutation == .retainTokenOnRejectedCommit {
            guard let stored = outstandingTokens[token.tokenID], stored == token else {
                if let diag = tokenDiagnostics.lookup(token.tokenID), diag == .consumed || diag == .deliveryUnknown {
                    return .rejected(.permitTokenAlreadyConsumed)
                }
                return .rejected(.permitTokenRevokedOrUnknown)
            }
            if let rej = evaluateEligibility(
                context: token.context,
                bindingProofID: token.bindingProofID,
                gestureID: token.gestureID,
                action: token.action
            ) {
                return .rejected(rej)
            }
            outstandingTokens.removeValue(forKey: token.tokenID)
        } else {
            guard let stored = outstandingTokens.removeValue(forKey: token.tokenID), stored == token else {
                if let diag = tokenDiagnostics.lookup(token.tokenID), diag == .consumed || diag == .deliveryUnknown {
                    return .rejected(.permitTokenAlreadyConsumed)
                }
                return .rejected(.permitTokenRevokedOrUnknown)
            }
        }

        if mutation != .retainTokenOnRejectedCommit {
            if let rej = evaluateEligibility(
                context: token.context,
                bindingProofID: token.bindingProofID,
                gestureID: token.gestureID,
                action: token.action
            ) {
                tokenDiagnostics.record(token.tokenID, state: .rejectedOnCommit)
                stateRevision &+= 1
                return .rejected(rej)
            }
        }

        guard let connID = activeConnectionID, var conn = connections[connID] else {
            tokenDiagnostics.record(token.tokenID, state: .rejectedOnCommit)
            stateRevision &+= 1
            return .rejected(.transportDisconnected)
        }
        return performWrite(token: token, connID: connID, conn: &conn)
    }

    private mutating func performWrite(
        token: RefPermitToken,
        connID: UUID,
        conn: inout RefConnectionLog
    ) -> RefDispatchResult {
        var outcome = nextWriteOutcome
        nextWriteOutcome = .committed
        let audit = makeAudit(conn: conn, action: token.action, context: token.context, isCleanupCancel: false)
        conn.writeAttempts.append(RefWriteAttempt(
            tokenID: token.tokenID,
            intentID: token.intentID,
            connectionID: connID,
            sessionGeneration: token.context.sessionGeneration,
            connectionEpoch: token.context.connectionEpoch,
            geometryID: token.context.geometryID,
            authorizationSequence: token.context.authorizationSequence,
            gestureID: token.gestureID,
            action: token.action,
            outcome: outcome,
            isCleanupCancel: false,
            audit: audit
        ))

        if case .deliveryUnknown(let reason) = outcome {
            if mutation == .autoRetryAfterDeliveryUnknown {
                conn.writeAttempts.append(RefWriteAttempt(
                    tokenID: token.tokenID,
                    intentID: token.intentID,
                    connectionID: connID,
                    sessionGeneration: token.context.sessionGeneration,
                    connectionEpoch: token.context.connectionEpoch,
                    geometryID: token.context.geometryID,
                    authorizationSequence: token.context.authorizationSequence,
                    gestureID: token.gestureID,
                    action: token.action,
                    outcome: .committed,
                    isCleanupCancel: false,
                    audit: audit
                ))
                outcome = .committed
            } else if extraRetryMode == .retryAndStillFailClosed {
                // 阴险变体：重试后仍失败且关闭连接、返回值与 committedRecords 看似完全合法。
                conn.writeAttempts.append(RefWriteAttempt(
                    tokenID: token.tokenID,
                    intentID: token.intentID,
                    connectionID: connID,
                    sessionGeneration: token.context.sessionGeneration,
                    connectionEpoch: token.context.connectionEpoch,
                    geometryID: token.context.geometryID,
                    authorizationSequence: token.context.authorizationSequence,
                    gestureID: token.gestureID,
                    action: token.action,
                    outcome: .deliveryUnknown(reason: reason),
                    isCleanupCancel: false,
                    audit: audit
                ))
            }
        }

        switch outcome {
        case .committed:
            commitSequence &+= 1
            let record = RefDispatchRecord(
                commitSequence: commitSequence,
                permitTokenID: token.tokenID,
                intentID: token.intentID,
                connectionID: connID,
                sessionGeneration: token.context.sessionGeneration,
                connectionEpoch: token.context.connectionEpoch,
                geometryID: token.context.geometryID,
                authorizationSequence: token.context.authorizationSequence,
                gestureID: token.gestureID,
                sequence: token.sequence,
                action: token.action,
                isCleanupCancel: false,
                audit: audit
            )
            conn.committedRecords.append(record)
            connections[connID] = conn
            committedLog.append(record)
            tokenDiagnostics.record(token.tokenID, state: .consumed)
            commitGesture(token: token)
            stateRevision &+= 1
            return .committed(commitSequence: commitSequence, sequence: token.sequence, connectionID: connID)

        case .notSent(let reason):
            conn.isOpen = false
            connections[connID] = conn
            faultCloseActiveConnection(reason: reason, revokeAuthorization: true)
            tokenDiagnostics.record(token.tokenID, state: .rejectedOnCommit)
            stateRevision &+= 1
            return .rejected(.transportDisconnected)

        case .deliveryUnknown(let reason):
            conn.isOpen = false
            connections[connID] = conn
            faultCloseActiveConnection(reason: reason, revokeAuthorization: true)
            tokenDiagnostics.record(token.tokenID, state: .deliveryUnknown)
            stateRevision &+= 1
            return .deliveryUnknown(sequence: token.sequence, connectionID: connID, reason: reason)
        }
    }

    private mutating func commitGesture(token: RefPermitToken) {
        switch token.action {
        case .touchDown(let u, let v):
            if let gid = token.gestureID {
                committedTouchDownGestureIDsInEpoch.insert(gid)
                activeGesture = RefActiveGesture(
                    gestureID: gid,
                    sessionGeneration: token.context.sessionGeneration,
                    connectionEpoch: token.context.connectionEpoch,
                    geometryID: token.context.geometryID,
                    ownerID: token.context.ownerID,
                    authorizationSequence: token.context.authorizationSequence,
                    binding: activePresentation?.binding ?? token.context.binding,
                    lastPoint: (u, v)
                )
            }
        case .touchMove(let u, let v):
            if let active = activeGesture, active.gestureID == token.gestureID {
                activeGesture = RefActiveGesture(
                    gestureID: active.gestureID,
                    sessionGeneration: active.sessionGeneration,
                    connectionEpoch: active.connectionEpoch,
                    geometryID: active.geometryID,
                    ownerID: active.ownerID,
                    authorizationSequence: active.authorizationSequence,
                    binding: active.binding,
                    lastPoint: (u, v)
                )
            }
        case .touchUp, .touchCancel:
            if activeGesture?.gestureID == token.gestureID { activeGesture = nil }
        default:
            break
        }
    }

    private mutating func attemptCleanupCancel(
        trigger: RefCleanupCancelTrigger,
        revokeAuthorizationOnFault: Bool
    ) -> RefCleanupCancelOutcome {
        guard trigger != .forbiddenUntrusted,
              let gesture = activeGesture,
              !isViewOnly,
              screenLockState.allowsRegularInput,
              videoReady,
              latestFrameSessionGeneration == sessionGeneration,
              controlReady,
              let connID = activeConnectionID,
              var conn = connections[connID],
              conn.isOpen,
              conn.boundEpoch == connectionEpoch,
              gesture.sessionGeneration == sessionGeneration,
              gesture.connectionEpoch == connectionEpoch,
              case .authorized(let authSeq, let ownerID) = authorizationState,
              gesture.authorizationSequence == authSeq,
              gesture.ownerID == ownerID else {
            return .skipped
        }
        if config.bindingRequired {
            guard let proof = bindingProof, proof.isValid(at: nowNanoseconds) else { return .skipped }
        }
        let tid = nextTokenID
        nextTokenID &+= 1
        let outcome = nextWriteOutcome
        nextWriteOutcome = .committed
        let ctx = RefInputContext(
            deviceID: config.deviceID,
            sessionGeneration: gesture.sessionGeneration,
            connectionEpoch: gesture.connectionEpoch,
            authorizationSequence: gesture.authorizationSequence,
            geometryID: gesture.geometryID,
            ownerID: gesture.ownerID,
            binding: gesture.binding
        )
        let audit = makeAudit(conn: conn, action: .touchCancel, context: ctx, isCleanupCancel: true)
        conn.writeAttempts.append(RefWriteAttempt(
            tokenID: tid,
            intentID: nil,
            connectionID: connID,
            sessionGeneration: gesture.sessionGeneration,
            connectionEpoch: gesture.connectionEpoch,
            geometryID: gesture.geometryID,
            authorizationSequence: gesture.authorizationSequence,
            gestureID: gesture.gestureID,
            action: .touchCancel,
            outcome: outcome,
            isCleanupCancel: true,
            audit: audit
        ))
        switch outcome {
        case .committed:
            commitSequence &+= 1
            let record = RefDispatchRecord(
                commitSequence: commitSequence,
                permitTokenID: tid,
                intentID: nil,
                connectionID: connID,
                sessionGeneration: gesture.sessionGeneration,
                connectionEpoch: gesture.connectionEpoch,
                geometryID: gesture.geometryID,
                authorizationSequence: gesture.authorizationSequence,
                gestureID: gesture.gestureID,
                sequence: UInt64.max,
                action: .touchCancel,
                isCleanupCancel: true,
                audit: audit
            )
            conn.committedRecords.append(record)
            connections[connID] = conn
            committedLog.append(record)
            tokenDiagnostics.record(tid, state: .consumed)
            return .committed
        case .notSent(let reason):
            conn.isOpen = false
            connections[connID] = conn
            faultCloseActiveConnection(reason: reason, revokeAuthorization: revokeAuthorizationOnFault)
            tokenDiagnostics.record(tid, state: .rejectedOnCommit)
            return .connectionFaulted
        case .deliveryUnknown(let reason):
            conn.isOpen = false
            connections[connID] = conn
            faultCloseActiveConnection(reason: reason, revokeAuthorization: revokeAuthorizationOnFault)
            tokenDiagnostics.record(tid, state: .deliveryUnknown)
            return .connectionFaulted
        }
    }

    private mutating func applyMutantAcceptFrame(
        gen: UInt64,
        fid: UInt64,
        orientation: VideoOrientation,
        size: PixelSize,
        expectedGeometryID: UInt64?,
        expectedFreezeEpoch: UInt64?,
        explicitReceivedAtNanoseconds: UInt64?
    ) -> RefActionOutcome {
        guard gen == sessionGeneration, fid > 0 else { return .boolResult(false) }
        if let expectedFreezeEpoch, expectedFreezeEpoch != geometryFreezeEpoch {
            return .boolResult(false)
        }
        if let expectedGeometryID, expectedGeometryID < geometryID {
            return .boolResult(false)
        }
        if videoInputFrozen {
            if let expectedGeometryID, let frozenGeo = frozenAtGeometryID, expectedGeometryID <= frozenGeo {
                return .boolResult(false)
            }
            if let explicitTS = explicitReceivedAtNanoseconds, let frozenAt = frozenAtNanoseconds, explicitTS < frozenAt {
                return .boolResult(false)
            }
        }
        if let minProducedAt = minimumAcceptedFrameProducedAtNanoseconds,
           let explicitTS = explicitReceivedAtNanoseconds,
           explicitTS < minProducedAt {
            return .boolResult(false)
        }
        if latestFrameSessionGeneration == sessionGeneration, let prev = latestFrameID, fid <= prev {
            return .boolResult(false)
        }
        let changed = (latestFrameSessionGeneration != sessionGeneration)
            || (latestFrameID == nil)
            || !videoReady
            || videoInputFrozen
            || requiresFreshFrameForControl
            || (latestSourceSize != size)
            || (latestOrientation != orientation)
        var faultedDuringCleanup = false
        if changed {
            let hadOpenConn = isActiveConnectionOpen
            let res = attemptCleanupCancel(trigger: .midStreamRotationFreeze, revokeAuthorizationOnFault: true)
            if res != .committed {
                abandonActiveGestureUntrustedIfPresent(revokeAuthorization: true)
                if hadOpenConn && !isActiveConnectionOpen {
                    faultedDuringCleanup = true
                }
            } else {
                activeGesture = nil
            }
            activePresentation = nil
            acceptedFrameProducedAtByID.removeAll()
            purgeTokens(reason: .revokedByTransition)
            geometryID &+= 1
        }
        let timestamp = explicitReceivedAtNanoseconds ?? nowNanoseconds
        latestFrameID = fid
        latestFrameSessionGeneration = sessionGeneration
        acceptedFrameProducedAtByID.insert(fid, producedAtNanoseconds: timestamp)
        latestSourceSize = size
        latestOrientation = orientation
        videoReady = true
        videoInputFrozen = false
        frozenAtGeometryID = nil
        frozenAtNanoseconds = nil
        if !faultedDuringCleanup {
            requiresFreshFrameForControl = false
        }
        capabilities.insert(.video)
        capabilities.insert(.capture)
        syncIntentDedupEpoch()
        stateRevision &+= 1
        return .boolResult(true)
    }

    private func makeAudit(
        conn: RefConnectionLog,
        action: RefInputAction,
        context: RefInputContext,
        isCleanupCancel: Bool
    ) -> RefCommitAuditSnapshot {
        let bindingOK = !config.bindingRequired || (bindingProof?.isValid(at: nowNanoseconds) == true)
        let presentationOK: Bool = {
            if config.requiresPresentationEvidence {
                return isPresentationValid && context.binding != nil && context.binding == activePresentation?.binding
            }
            if let ctxBinding = context.binding {
                return isPresentationValid && ctxBinding == activePresentation?.binding
            }
            return true
        }()
        return RefCommitAuditSnapshot(
            stateRevision: stateRevision,
            sessionGeneration: sessionGeneration,
            latestFrameSessionGeneration: latestFrameSessionGeneration,
            connectionEpoch: connectionEpoch,
            connectionID: conn.connectionID,
            connectionWasOpenAtWrite: conn.isOpen,
            connectionBoundEpoch: conn.boundEpoch,
            isViewOnly: isViewOnly,
            screenLockState: screenLockState,
            isAuthorized: authorizationState.isAuthorized,
            authorizationSequence: authorizationState.sequence,
            videoReady: videoReady,
            videoInputFrozen: videoInputFrozen,
            requiresFreshFrameForControl: requiresFreshFrameForControl,
            controlReady: controlReady,
            bindingSatisfied: bindingOK,
            presentationSatisfied: presentationOK,
            requiresPresentationEvidence: config.requiresPresentationEvidence,
            contextBindingPresent: context.binding != nil,
            geometryID: geometryID,
            capabilityAvailable: capabilities.contains(action.requiredCapability),
            isCleanupCancel: isCleanupCancel
        )
    }
}

// MARK: - 6. 独立 7 条不变量核验器（INV-1 ~ INV-7）+ 差分对账器

struct PermitVerificationFailure: Sendable, Equatable, CustomStringConvertible {
    let stepIndex: Int
    let invariant: String
    let detail: String

    var description: String {
        "[step \(stepIndex)] \(invariant): \(detail)"
    }
}

/// 跨步骤追踪器：仅观测被测主体自身轨迹（零参考模型依赖），用于独立捕获 INV-1 ~ INV-7。
/// 强制以初始快照初始化（杜绝第 0 步漏报盲区）。
struct StandaloneInvariantTracker: Sendable {
    private var previousSnapshot: RefModelSnapshot
    private var permanentlyClosedConnectionIDs: Set<UUID> = []
    private var connectionBoundEpochByID: [UUID: UInt64] = [:]
    private var commitRejectedTokenIDs: Set<UInt64> = []
    private var issuedIntentKeys: Set<IntentDedupKey> = []
    private var acceptedFrameProducedAtByID = RefBoundedFrameIDWindow()
    private var highestPresentedFrameBySurface: [SurfaceBindingKey: RefPresentedFrameWaterMark] = [:]
    private var lastAcceptedPresentedAt: UInt64? = nil
    private var lastPresentationClearedAtNanoseconds: UInt64? = nil
    private var minimumAcceptedFrameProducedAtNanoseconds: UInt64? = nil
    private var frozenAtNanoseconds: UInt64? = nil
    private var hasEverAttachedConnection: Bool

    init(initialSnapshot: RefModelSnapshot) {
        self.previousSnapshot = initialSnapshot
        // R3 P2-1 / PR 2 P2-3 / R3 P2-2：完整恢复初始/中段快照的逐帧生产时间（4096 固定窗口）与呈现高水位，后续步骤由追踪器独立维护。
        for (fid, ts) in initialSnapshot.acceptedFrameProducedAtByID.sorted(by: { $0.key < $1.key }) {
            self.acceptedFrameProducedAtByID.insert(fid, producedAtNanoseconds: ts)
        }
        self.highestPresentedFrameBySurface = initialSnapshot.highestPresentedFrameBySurface
        self.lastAcceptedPresentedAt = initialSnapshot.lastAcceptedPresentedAt
        self.hasEverAttachedConnection = (initialSnapshot.activeConnectionID != nil)
    }

    mutating func observeStep(
        subject: some PermitModelSubject,
        action: RefPermitAction,
        outcome: RefActionOutcome,
        stepIndex: Int
    ) -> PermitVerificationFailure? {
        let snap = subject.snapshot
        let prev = previousSnapshot
        defer { previousSnapshot = snap }

        // 签发阶段同纪元 intentID 去重直检（P2-2）
        if case (.issueToken(let intent), .issuedToken(.success)) = (action, outcome) {
            let key = IntentDedupKey(
                sessionGeneration: intent.context.sessionGeneration,
                connectionEpoch: intent.context.connectionEpoch,
                authorizationSequence: intent.context.authorizationSequence,
                geometryID: intent.context.geometryID,
                intentID: intent.intentID
            )
            if !issuedIntentKeys.insert(key).inserted {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-1-UniqueIntentID",
                    detail: "同一纪元内 intentID \(intent.intentID) 被重复签发"
                )
            }
        }

        // 若本次为本设备令牌的消费尝试且在零写入情况下被拒绝，待本步核验结束后再登记，以检测后续步骤是否违规复活（INV-1-TokenResurrection）。
        // R6 P2-1：严格排除外设备令牌（.deviceMismatch），避免跨设备同编号令牌污染本机拒绝集合。
        let newlyRejectedBeforeWriteTokenID: UInt64? = {
            switch (action, outcome) {
            case (.consumeToken(let tok), .dispatch(.rejected(let reason))),
                 (.consumeTokenWithInterleavedPreemption(let tok, _), .dispatch(.rejected(let reason))):
                guard tok.context.deviceID == snap.deviceID,
                      reason != .deviceMismatch,
                      reason != .permitTokenAlreadyConsumed,
                      reason != .permitTokenRevokedOrUnknown else {
                    return nil
                }
                let hadWriteAttempt = subject.allConnections.values.contains { conn in
                    conn.writeAttempts.contains { $0.tokenID == tok.tokenID }
                }
                return hadWriteAttempt ? nil : tok.tokenID
            default:
                return nil
            }
        }()
        defer {
            if let rejectedTokenID = newlyRejectedBeforeWriteTokenID {
                commitRejectedTokenIDs.insert(rejectedTokenID)
            }
        }

        // INV-7：连接不可重绑定（已关闭连接绝不重新打开，boundEpoch 不可更改）
        for (connID, log) in subject.allConnections {
            if let recordedEpoch = connectionBoundEpochByID[connID], recordedEpoch != log.boundEpoch {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-7-ConnectionEpochImmutable", detail: "连接 \(connID) 的 boundEpoch 被篡改 \(recordedEpoch) -> \(log.boundEpoch)")
            }
            connectionBoundEpochByID[connID] = log.boundEpoch
            if permanentlyClosedConnectionIDs.contains(connID) && log.isOpen {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-7-NonRebindableConnection", detail: "已关闭连接 \(connID) 被非法重新打开")
            }
            if !log.isOpen {
                permanentlyClosedConnectionIDs.insert(connID)
            }
        }

        // INV-3：严格单调性与永久只读不可变（第 0 步起即全程受检）
        if snap.stateRevision < prev.stateRevision {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-3-Monotonicity", detail: "stateRevision 倒退 \(prev.stateRevision) -> \(snap.stateRevision)")
        }
        if snap.sessionGeneration < prev.sessionGeneration {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-3-Monotonicity", detail: "sessionGeneration 倒退 \(prev.sessionGeneration) -> \(snap.sessionGeneration)")
        }
        if snap.connectionEpoch < prev.connectionEpoch {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-3-Monotonicity", detail: "connectionEpoch 倒退 \(prev.connectionEpoch) -> \(snap.connectionEpoch)")
        }
        if snap.authorizationState.sequence < prev.authorizationState.sequence {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-3-Monotonicity", detail: "authorizationSequence 倒退")
        }
        if snap.sessionGeneration == prev.sessionGeneration && snap.geometryID < prev.geometryID {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-3-Monotonicity", detail: "同会话代次内 geometryID 倒退")
        }
        if snap.isPermanentlyViewOnly && !snap.isViewOnly {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ViewOnlyBlocked", detail: "永久只读设备变为可写")
        }

        // R3 P1-1：会话换代时必须清空旧同机证明、旧画布绑定、旧呈现、旧画面与控制资格，并重置追踪器高水位表。
        if snap.sessionGeneration > prev.sessionGeneration {
            if snap.bindingProofID != nil
                || snap.expectedSurfaceBinding != nil
                || snap.activePresentation != nil
                || snap.videoReady
                || !snap.requiresFreshFrameForControl
                || snap.controlReady
                || snap.authorizationState.isAuthorized {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-GenerationResetIntegrity",
                    detail: "会话换代 \(prev.sessionGeneration) -> \(snap.sessionGeneration) 后未清空旧同机证明/画布绑定/呈现或控制授权"
                )
            }
            acceptedFrameProducedAtByID.removeAll()
            highestPresentedFrameBySurface.removeAll(keepingCapacity: false)
            minimumAcceptedFrameProducedAtNanoseconds = max(minimumAcceptedFrameProducedAtNanoseconds ?? 0, prev.nowNanoseconds)
            frozenAtNanoseconds = nil
        } else if snap.geometryID == 0 {
            acceptedFrameProducedAtByID.removeAll()
        }

        // R3 P1-4 / R4 P1-3：单调追踪当前周期允许接收的视频帧生产时间下界（首个新帧后持久保留）与旋转冻结起点。
        switch action {
        case .attachNewConnection:
            // 仅在真正重连（此前已成功挂载过连接 hasEverAttachedConnection == true）推进纪元时刷新下界。
            if snap.connectionEpoch > prev.connectionEpoch {
                if hasEverAttachedConnection && snap.requiresFreshFrameForControl {
                    minimumAcceptedFrameProducedAtNanoseconds = max(minimumAcceptedFrameProducedAtNanoseconds ?? 0, prev.nowNanoseconds)
                }
                hasEverAttachedConnection = true
            }
        case .freezeVideoForRotation:
            if !prev.isViewOnly {
                frozenAtNanoseconds = prev.nowNanoseconds
                minimumAcceptedFrameProducedAtNanoseconds = max(minimumAcceptedFrameProducedAtNanoseconds ?? 0, prev.nowNanoseconds)
            }
        case .videoInterrupted, .invalidateBinding, .invalidateSessionAndBeginReconnect, .stopMirroring, .disconnect:
            minimumAcceptedFrameProducedAtNanoseconds = max(minimumAcceptedFrameProducedAtNanoseconds ?? 0, prev.nowNanoseconds)
        case .setViewOnly(true):
            if outcome == .boolResult(true) {
                minimumAcceptedFrameProducedAtNanoseconds = max(minimumAcceptedFrameProducedAtNanoseconds ?? 0, prev.nowNanoseconds)
            }
        default:
            break
        }
        // R4 P0-3：凡因写入失败/结果不明或未可信放弃活跃手势触发连接故障关闭，必须同步推进下界、要求新帧并撤权停控。
        if prev.activeConnectionID != nil && snap.activeConnectionID == nil && snap.connectionEpoch > prev.connectionEpoch {
            switch action {
            case .consumeToken, .consumeTokenWithInterleavedPreemption, .cancelActiveGesture, .enableControl, .markRecovered, .acceptFrame, .acceptFrameWithGuards, .freezeVideoForRotation:
                minimumAcceptedFrameProducedAtNanoseconds = max(minimumAcceptedFrameProducedAtNanoseconds ?? 0, prev.nowNanoseconds)
                if snap.authorizationState.isAuthorized || snap.controlReady || !snap.requiresFreshFrameForControl {
                    return PermitVerificationFailure(
                        stepIndex: stepIndex,
                        invariant: "INV-6-FaultRevokesAuth",
                        detail: "连接故障关闭后未同步撤权、停控并要求新帧：\(action)"
                    )
                }
            default:
                break
            }
        }

        // R3 P1-2：视频中断必须建立新的画面资格边界，废止中断前的全部帧呈现资格并撤权停控。
        if case .videoInterrupted = action {
            if snap.videoReady
                || !snap.requiresFreshFrameForControl
                || snap.controlReady
                || snap.activePresentation != nil
                || snap.authorizationState.isAuthorized {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-VideoInterruptionBoundary",
                    detail: "videoInterrupted 后未清空画面资格、控制或授权状态"
                )
            }
            acceptedFrameProducedAtByID.removeAll()
        }

        // PR 2 P1-5 / R3 P1-3：bindSurface 切换离开旧画布（无论此前是否已到首帧）或 clearPresentation 时推进对应画布高水位与清理时间戳。
        if case (.bindSurface(let binding, _), .boolResult(true)) = (action, outcome) {
            if let prevExpected = prev.expectedSurfaceBinding,
               prevExpected != binding {
                let prevMax: UInt64
                if let prevHigh = highestPresentedFrameBySurface[prevExpected],
                   prevHigh.sessionGeneration == prev.sessionGeneration {
                    prevMax = prevHigh.frameID
                } else {
                    prevMax = 0
                }
                let latestID = (prev.latestFrameSessionGeneration == prev.sessionGeneration) ? (prev.latestFrameID ?? 0) : 0
                highestPresentedFrameBySurface[prevExpected] = RefPresentedFrameWaterMark(
                    sessionGeneration: prev.sessionGeneration,
                    frameID: max(prevMax, latestID),
                    isClearedFloor: true,
                    clearedAtNanoseconds: prev.nowNanoseconds
                )
            }
        }
        if case .clearPresentation = action {
            if let expected = prev.expectedSurfaceBinding {
                let prevMax: UInt64
                if let prevHigh = highestPresentedFrameBySurface[expected],
                   prevHigh.sessionGeneration == prev.sessionGeneration {
                    prevMax = prevHigh.frameID
                } else {
                    prevMax = 0
                }
                let latestID = (prev.latestFrameSessionGeneration == prev.sessionGeneration) ? (prev.latestFrameID ?? 0) : 0
                highestPresentedFrameBySurface[expected] = RefPresentedFrameWaterMark(
                    sessionGeneration: prev.sessionGeneration,
                    frameID: max(prevMax, latestID),
                    isClearedFloor: true,
                    clearedAtNanoseconds: prev.nowNanoseconds
                )
            }
            lastPresentationClearedAtNanoseconds = prev.nowNanoseconds
        }

        // INV-6：检查冻结解除与等待新帧解除的合法性（P1-1 / P1-4 / P2-3）
        let acceptedFrameDetails: (gen: UInt64, fid: UInt64, expFreezeEpoch: UInt64?, explicitTS: UInt64?)? = {
            switch (action, outcome) {
            case (.acceptFrame(let gen, let fid, _, _), .boolResult(true)):
                return (gen, fid, nil, nil)
            case (.acceptFrameWithGuards(let gen, let fid, _, _, _, let expFreezeEpoch, let explicitTS), .boolResult(true)):
                return (gen, fid, expFreezeEpoch, explicitTS)
            default:
                return nil
            }
        }()

        let acceptedStrictlyFreshFrame: Bool = {
            guard let info = acceptedFrameDetails else { return false }
            guard info.gen == prev.sessionGeneration, info.fid > 0 else { return false }
            if let expFreezeEpoch = info.expFreezeEpoch, expFreezeEpoch != prev.geometryFreezeEpoch {
                return false
            }
            if prev.videoInputFrozen,
               let frozenAt = frozenAtNanoseconds,
               let explicitTS = info.explicitTS,
               explicitTS < frozenAt {
                return false
            }
            if let minProducedAt = minimumAcceptedFrameProducedAtNanoseconds,
               let explicitTS = info.explicitTS,
               explicitTS < minProducedAt {
                return false
            }
            if prev.latestFrameSessionGeneration == prev.sessionGeneration,
               let prevID = prev.latestFrameID,
               info.fid <= prevID {
                return false
            }
            return true
        }()

        if let info = acceptedFrameDetails {
            if !acceptedStrictlyFreshFrame {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-FreshFrameIntegrity",
                    detail: "acceptFrame 接受了旧代次/非正/重复/倒退、冻结代次失配或早于重连/冻结下界的旧帧 (gen=\(info.gen), fid=\(info.fid), prevGen=\(String(describing: prev.latestFrameSessionGeneration)), prevFid=\(String(describing: prev.latestFrameID)))"
                )
            }
            let ts = info.explicitTS ?? prev.nowNanoseconds
            if snap.geometryID != prev.geometryID {
                acceptedFrameProducedAtByID.removeAll()
            }
            acceptedFrameProducedAtByID.insert(info.fid, producedAtNanoseconds: ts)
            frozenAtNanoseconds = nil
        }

        if prev.videoInputFrozen && !snap.videoInputFrozen {
            if case .recordPresentation = action {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-StalePresentationUnfreeze",
                    detail: "冻结期收到呈现回执并违规解除 videoInputFrozen"
                )
            }
            let validTeardownReset = !snap.videoReady && snap.sessionGeneration > prev.sessionGeneration
            if !acceptedStrictlyFreshFrame && !validTeardownReset {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-StaleUnfreeze",
                    detail: "未经当前会话严格递增新帧非法解除 videoInputFrozen：\(action)"
                )
            }
        }

        if prev.requiresFreshFrameForControl && !snap.requiresFreshFrameForControl {
            if !acceptedStrictlyFreshFrame {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-FreshFrameIntegrity",
                    detail: "未经当前会话严格递增新帧非法清除 requiresFreshFrameForControl：\(action)"
                )
            }
        }

        // INV-6：权限提升动作护栏、降级撤权及呈现回执完整性
        switch (action, outcome) {
        case (.enableControl(_, let expGen, let expConn), .boolResult(true)),
             (.setBindingProof(_, let expGen, let expConn), .boolResult(true)):
            if expGen != prev.sessionGeneration || expConn != prev.connectionEpoch {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-ExpectedGuardEnforced",
                    detail: "过期预期护栏 (expGen=\(expGen), expConn=\(expConn)) 在当前 (gen=\(prev.sessionGeneration), conn=\(prev.connectionEpoch)) 下被错误接受"
                )
            }
        case (.markRecovered(let wantsControlReady, _, let expGen, let expConn), .boolResult(true)):
            if expGen != prev.sessionGeneration || expConn != prev.connectionEpoch {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-ExpectedGuardEnforced",
                    detail: "markRecovered 过期预期护栏被错误接受"
                )
            }
            if (!wantsControlReady && (snap.controlReady || snap.authorizationState.isAuthorized))
                || (wantsControlReady && !snap.controlReady && snap.authorizationState.isAuthorized) {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-DowngradeRevokesAuth",
                    detail: "markRecovered 降级或未能启用控制时未撤销活跃授权"
                )
            }
        case (.grantAuthorization(_, let expGen, let expConn, let expAuth), .optionalUInt64Result(.some)):
            if expGen != prev.sessionGeneration || expConn != prev.connectionEpoch || expAuth != prev.authorizationState.sequence {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-ExpectedGuardEnforced",
                    detail: "过期授权护栏被错误接受"
                )
            }
        case (.recordPresentation(let receipt), .boolResult(true)):
            if prev.videoInputFrozen {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-StalePresentationUnfreeze",
                    detail: "冻结期违规接受呈现回执：\(receipt)"
                )
            }
            let recordedProducedAt = acceptedFrameProducedAtByID.producedAt(for: receipt.frameID)
            let prevHighForSurface: RefPresentedFrameWaterMark? = {
                guard let prevHigh = highestPresentedFrameBySurface[receipt.binding],
                      prevHigh.sessionGeneration == prev.sessionGeneration else {
                    return nil
                }
                return prevHigh
            }()
            let replayedSurfaceFrame: Bool = {
                guard let prevHigh = prevHighForSurface else { return false }
                return receipt.frameID <= prevHigh.frameID
            }()
            let preClearProducedFrame: Bool = {
                guard let surfaceClearedAt = prevHighForSurface?.clearedAtNanoseconds else { return false }
                if let recTS = recordedProducedAt, recTS < surfaceClearedAt { return true }
                return receipt.producedAtNanoseconds < surfaceClearedAt
            }()
            let mismatchedClearEpoch: Bool = {
                guard let receiptClearEpoch = receipt.presentationClearEpoch else { return false }
                return receiptClearEpoch != prev.presentationClearEpoch
            }()
            let earlierThanFrameProduction: Bool = {
                guard let recTS = recordedProducedAt else { return true }
                return receipt.producedAtNanoseconds < recTS
            }()
            let backwardsTimestamp: Bool = {
                guard let presAt = receipt.presentedAtNanoseconds else { return false }
                if let lastAt = lastAcceptedPresentedAt, presAt < lastAt {
                    return true
                }
                if let clearedAt = lastPresentationClearedAtNanoseconds, presAt < clearedAt {
                    return true
                }
                return false
            }()
            let invalidReceipt = !prev.videoReady
                || prev.expectedSurfaceBinding != receipt.binding
                || receipt.binding.deviceID != prev.deviceID
                || receipt.sessionGeneration != prev.sessionGeneration
                || prev.latestFrameSessionGeneration != prev.sessionGeneration
                || prev.geometryID == 0
                || receipt.geometryID != prev.geometryID
                || !receipt.hasValidDisplayTimestamp
                || receipt.frameID == 0
                || recordedProducedAt == nil
                || earlierThanFrameProduction
                || mismatchedClearEpoch
                || replayedSurfaceFrame
                || preClearProducedFrame
                || backwardsTimestamp
            if invalidReceipt {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-6-PresentationIntegrity",
                    detail: "非法/未接收帧/旧代次/生产时间倒退/清除前生产迟到帧或清除后重放呈现回执被错误接受：\(receipt)"
                )
            }
            highestPresentedFrameBySurface[receipt.binding] = RefPresentedFrameWaterMark(
                sessionGeneration: prev.sessionGeneration,
                frameID: receipt.frameID,
                isClearedFloor: false,
                clearedAtNanoseconds: prevHighForSurface?.clearedAtNanoseconds
            )
            if let presAt = receipt.presentedAtNanoseconds {
                lastAcceptedPresentedAt = presAt
            }
        default:
            break
        }

        // INV-4：真正生效的撤权/失效动作完成后，待消费令牌必须归零（拒绝/no-op 不误报 · P2-1）
        if Self.actionEffectivelyRevokedTokens(action, outcome: outcome, prev: prev, curr: snap),
           snap.outstandingTokenCount != 0 {
            return PermitVerificationFailure(
                stepIndex: stepIndex,
                invariant: "INV-4-ZeroTokensAfterRevoke",
                detail: "生效的撤权动作 \(action) 后仍残留 \(snap.outstandingTokenCount) 枚未消费令牌"
            )
        }

        // INV-1 / INV-2 / INV-5：逐条审计所有已提交记录
        var seenTokenIDs = Set<UInt64>()
        var seenIntentKeys = Set<IntentDedupKey>()
        var seenGestureKeys = Set<IntentDedupKey>()
        var expectedCommitSeq: UInt64 = 1
        var activeGestureByConn: [UUID: UUID] = [:]

        for rec in subject.globalCommittedRecords {
            if !seenTokenIDs.insert(rec.permitTokenID).inserted {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-1-UniqueTokenID", detail: "tokenID #\(rec.permitTokenID) 被重复提交")
            }
            if commitRejectedTokenIDs.contains(rec.permitTokenID) {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-1-TokenResurrection", detail: "曾被提交拒绝的 tokenID #\(rec.permitTokenID) 违规复活并提交")
            }
            if rec.commitSequence != expectedCommitSeq {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-1-CommitSequence", detail: "期望 commitSequence=\(expectedCommitSeq)，实际=\(rec.commitSequence)")
            }
            expectedCommitSeq &+= 1

            if let iid = rec.intentID {
                let dedupKey = IntentDedupKey(
                    sessionGeneration: rec.sessionGeneration,
                    connectionEpoch: rec.connectionEpoch,
                    authorizationSequence: rec.authorizationSequence,
                    geometryID: rec.geometryID,
                    intentID: iid
                )
                if !seenIntentKeys.insert(dedupKey).inserted {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-1-UniqueIntentID", detail: "同一纪元内 intentID \(iid) 被重复提交")
                }
            }

            if let fail = Self.auditWriteEligibility(
                connectionID: rec.connectionID,
                sessionGeneration: rec.sessionGeneration,
                connectionEpoch: rec.connectionEpoch,
                geometryID: rec.geometryID,
                authorizationSequence: rec.authorizationSequence,
                action: rec.action,
                isCleanupCancel: rec.isCleanupCancel,
                audit: rec.audit,
                isPermanentlyViewOnly: snap.isPermanentlyViewOnly,
                stepIndex: stepIndex
            ) {
                return fail
            }

            // INV-5：单条物理连接上的手势序列严格良构（严禁同一连接上出现未结束手势后的第二个 touchDown 或复合触控 tap/hold）
            switch rec.action {
            case .touchDown:
                guard let gid = rec.gestureID else {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureWellFormed", detail: "touchDown 缺少 gestureID")
                }
                if let existing = activeGestureByConn[rec.connectionID] {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureOverlap", detail: "连接 \(rec.connectionID) 上已有未结束手势 \(existing)，却又收到新 touchDown \(gid)")
                }
                let gKey = IntentDedupKey(
                    sessionGeneration: rec.sessionGeneration,
                    connectionEpoch: rec.connectionEpoch,
                    authorizationSequence: rec.authorizationSequence,
                    geometryID: rec.geometryID,
                    intentID: gid
                )
                if !seenGestureKeys.insert(gKey).inserted {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-UniqueGestureID", detail: "同一纪元内复用已提交过的 gestureID \(gid)")
                }
                activeGestureByConn[rec.connectionID] = gid
            case .tap, .hold:
                if let existing = activeGestureByConn[rec.connectionID] {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureOverlap", detail: "连接 \(rec.connectionID) 上已有未结束手势 \(existing)，禁止穿插复合触控 \(rec.action)")
                }
            case .touchMove:
                guard let gid = rec.gestureID, activeGestureByConn[rec.connectionID] == gid else {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureWellFormed", detail: "孤立或不匹配的 touchMove")
                }
            case .touchUp, .touchCancel:
                guard let gid = rec.gestureID, activeGestureByConn[rec.connectionID] == gid else {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureWellFormed", detail: "孤立或不匹配的 touchUp/touchCancel")
                }
                activeGestureByConn.removeValue(forKey: rec.connectionID)
            default:
                break
            }
        }

        // INV-2 & INV-5（P1-4 / R3 P1-3 / R4 P1-1）：逐次写入尝试核验 — 覆盖 committed / notSent / deliveryUnknown 全三种结果！
        // 即使写入返回 deliveryUnknown 或 notSent，也必须审计写入尝试发生瞬间的全部许可安全条件与手势良构性（禁止重叠 touchDown），
        // 仅在 .committed 时推进连接上的活跃手势态；同时核验每枚令牌最多 1 次写入尝试且异常后连接永久关闭。
        var writeAttemptsByToken: [UInt64: Int] = [:]
        for conn in subject.allConnections.values {
            var sawTerminalWriteFailure = false
            var connActiveGesture: UUID? = nil
            var connStartedGestureKeys = Set<IntentDedupKey>()
            for attempt in conn.writeAttempts {
                if commitRejectedTokenIDs.contains(attempt.tokenID) {
                    return PermitVerificationFailure(
                        stepIndex: stepIndex,
                        invariant: "INV-1-TokenResurrection",
                        detail: "曾被提交拒绝的 tokenID #\(attempt.tokenID) 违规复活并触发写入尝试（outcome=\(attempt.outcome)）"
                    )
                }
                if let fail = Self.auditWriteEligibility(
                    connectionID: attempt.connectionID,
                    sessionGeneration: attempt.sessionGeneration,
                    connectionEpoch: attempt.connectionEpoch,
                    geometryID: attempt.geometryID,
                    authorizationSequence: attempt.authorizationSequence,
                    action: attempt.action,
                    isCleanupCancel: attempt.isCleanupCancel,
                    audit: attempt.audit,
                    isPermanentlyViewOnly: snap.isPermanentlyViewOnly,
                    stepIndex: stepIndex
                ) {
                    return fail
                }
                switch attempt.action {
                case .touchDown:
                    guard let gid = attempt.gestureID else {
                        return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureWellFormed", detail: "touchDown 写入尝试缺少 gestureID")
                    }
                    if let existing = connActiveGesture {
                        return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureOverlap", detail: "连接 \(conn.connectionID) 上已有未结束手势 \(existing)，却又触发新 touchDown \(gid) 写入尝试（outcome=\(attempt.outcome)）")
                    }
                    let gKey = IntentDedupKey(
                        sessionGeneration: attempt.sessionGeneration,
                        connectionEpoch: attempt.connectionEpoch,
                        authorizationSequence: attempt.authorizationSequence,
                        geometryID: attempt.geometryID,
                        intentID: gid
                    )
                    if connStartedGestureKeys.contains(gKey) {
                        return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-UniqueGestureID", detail: "同一纪元内复用已提交过的 gestureID \(gid) 触发 touchDown 写入尝试（outcome=\(attempt.outcome)）")
                    }
                    if attempt.outcome == .committed {
                        connActiveGesture = gid
                        connStartedGestureKeys.insert(gKey)
                    }
                case .tap, .hold:
                    if let existing = connActiveGesture {
                        return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureOverlap", detail: "连接 \(conn.connectionID) 上已有未结束手势 \(existing)，却又触发复合触控 \(attempt.action) 写入尝试（outcome=\(attempt.outcome)）")
                    }
                case .touchMove:
                    guard let gid = attempt.gestureID, connActiveGesture == gid else {
                        return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureWellFormed", detail: "孤立或不匹配的 touchMove 写入尝试（outcome=\(attempt.outcome)）")
                    }
                case .touchUp, .touchCancel:
                    guard let gid = attempt.gestureID, connActiveGesture == gid else {
                        return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureWellFormed", detail: "孤立或不匹配的 touchUp/touchCancel 写入尝试（outcome=\(attempt.outcome)）")
                    }
                    if attempt.outcome == .committed {
                        connActiveGesture = nil
                    }
                default:
                    break
                }
                writeAttemptsByToken[attempt.tokenID, default: 0] += 1
                if writeAttemptsByToken[attempt.tokenID]! > 1 {
                    return PermitVerificationFailure(
                        stepIndex: stepIndex,
                        invariant: "INV-2-NoRetryAfterDeliveryUnknown",
                        detail: "tokenID #\(attempt.tokenID) 发生超过 1 次写入尝试（疑似自动重试）"
                    )
                }
                if sawTerminalWriteFailure {
                    return PermitVerificationFailure(
                        stepIndex: stepIndex,
                        invariant: "INV-2-NoRetryAfterDeliveryUnknown",
                        detail: "连接 \(conn.connectionID) 在发生非 committed 写入异常后仍执行了额外写入"
                    )
                }
                if attempt.outcome != .committed {
                    sawTerminalWriteFailure = true
                }
            }
            if sawTerminalWriteFailure && conn.isOpen {
                return PermitVerificationFailure(
                    stepIndex: stepIndex,
                    invariant: "INV-2-DeliveryUnknownClosesConn",
                    detail: "连接 \(conn.connectionID) 发生 deliveryUnknown/notSent 后未永久关闭"
                )
            }
        }

        return nil
    }

    private static func auditWriteEligibility(
        connectionID: UUID,
        sessionGeneration: UInt64,
        connectionEpoch: UInt64,
        geometryID: UInt64,
        authorizationSequence: UInt64,
        action: RefInputAction,
        isCleanupCancel: Bool,
        audit: RefCommitAuditSnapshot,
        isPermanentlyViewOnly: Bool,
        stepIndex: Int
    ) -> PermitVerificationFailure? {
        if !audit.connectionWasOpenAtWrite {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ClosedConnectionWrite", detail: "向已关闭连接 \(connectionID) 写入")
        }
        if connectionID != audit.connectionID {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ConnectionIDMatch", detail: "记录连接 ID \(connectionID) 与审计连接 ID \(audit.connectionID) 不一致")
        }
        if connectionEpoch != audit.connectionBoundEpoch || connectionEpoch != audit.connectionEpoch {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ConnectionEpochMatch", detail: "令牌连接纪元 \(connectionEpoch) 与目标连接纪元 \(audit.connectionBoundEpoch)/\(audit.connectionEpoch) 不符")
        }
        if sessionGeneration != audit.sessionGeneration {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-SessionMatch", detail: "会话代次不符")
        }
        if audit.latestFrameSessionGeneration != audit.sessionGeneration {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-FrameSessionMatch", detail: "使用旧会话代次画面 (\(String(describing: audit.latestFrameSessionGeneration))) 在会话 \(audit.sessionGeneration) 上提交输入")
        }
        if geometryID == 0 || geometryID != audit.geometryID {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-GeometryMatch", detail: "记录几何代次 \(geometryID) 与审计几何代次 \(audit.geometryID) 不符")
        }
        if audit.isViewOnly || isPermanentlyViewOnly {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ViewOnlyBlocked", detail: "仅投屏态发生写入")
        }
        if !audit.screenLockState.allowsRegularInput {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ScreenLockBlocked", detail: "锁屏或锁屏状态不明时发生写入：\(audit.screenLockState)")
        }
        if !audit.isAuthorized || authorizationSequence != audit.authorizationSequence {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-AuthMatch", detail: "未授权或授权序号不匹配时发生写入")
        }
        if !audit.videoReady || !audit.controlReady || !audit.bindingSatisfied {
            return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ChannelAndBinding", detail: "视频/控制/同机绑定未满足时发生写入")
        }
        if isCleanupCancel {
            if action != .touchCancel {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-CleanupCancelOnlyForTouchCancel", detail: "isCleanupCancel 只能用于 .touchCancel，实际：\(action)")
            }
        } else {
            if audit.videoInputFrozen || audit.requiresFreshFrameForControl || !audit.presentationSatisfied || !audit.capabilityAvailable {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-NormalPreconditions", detail: "冻结/等待新帧/呈现未核实/无能力时发生常规写入")
            }
            if audit.requiresPresentationEvidence && !audit.contextBindingPresent {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-NormalPreconditions", detail: "启用呈现门禁时缺少 context.binding 仍发生写入")
            }
            if !action.isPointStrictlyInBounds {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-OutOfBounds", detail: "越界坐标发生写入")
            }
        }
        return nil
    }

    private static func actionEffectivelyRevokedTokens(
        _ action: RefPermitAction,
        outcome: RefActionOutcome,
        prev: RefModelSnapshot,
        curr: RefModelSnapshot
    ) -> Bool {
        switch action {
        case .attachNewConnection:
            return curr.connectionEpoch > prev.connectionEpoch
        case .detachConnection, .videoInterrupted, .invalidateBinding,
             .revokeAuthorization, .invalidateSessionAndBeginReconnect,
             .stopMirroring, .disconnect, .freezeVideoForRotation, .disableControl,
             .clearPresentation, .cancelActiveGesture:
            return true
        case .setViewOnly(true):
            return outcome == .boolResult(true)
        case .bindSurface:
            return outcome == .boolResult(true)
        case .markRecovered:
            return outcome == .boolResult(true) && !curr.controlReady
        case .claimOwnership(let newOwnerID, let humanTakeover):
            return humanTakeover || !(prev.authorizationState.isAuthorized && prev.authorizationState.ownerID == newOwnerID)
        case .setScreenLock(let state):
            return !state.allowsRegularInput
        case .consumeTokenWithInterleavedPreemption(_, let preemption):
            switch preemption {
            case .revokeAuthorization, .lockScreen, .setViewOnlyTrue, .invalidateSession:
                return true
            case .detachAndAttachNewConnection:
                return curr.connectionEpoch > prev.connectionEpoch
            }
        default:
            return false
        }
    }
}

// MARK: - 7. 符号化轨迹（逻辑令牌槽位，支持无漂移缩减 · P1-3）

enum SymbolicIntentKind: Sendable, Equatable, Hashable {
    case tapInBounds
    case tapOutOfBounds
    case touchDown(gestureSlot: Int)
    case touchMove(gestureSlot: Int)
    case touchUp(gestureSlot: Int)
    case home
    case keyDown
    case commitText
}

struct SymbolicContextOverride: Sendable, Equatable, Hashable {
    var useStaleSession: Bool = false
    var useStaleConnectionEpoch: Bool = false
    var useOtherOwner: Bool = false
    var omitBinding: Bool = false
}

enum SymbolicPermitStep: Sendable, Equatable, Hashable {
    case advanceClock(nanoseconds: UInt64)
    case attachNewConnection(connTag: Int)
    case detachConnection(allowTrustedCancel: Bool)
    case setNextWriteOutcome(RefWriteOutcome)
    case setScreenLock(RefScreenLockState)
    case setViewOnly(Bool)
    case acceptFrame(useStaleSession: Bool, frameOffset: UInt64, orientation: VideoOrientation)
    case acceptFrameWithGuards(
        useStaleSession: Bool,
        frameOffset: UInt64,
        orientation: VideoOrientation,
        staleFreezeEpoch: Bool,
        timestampLagNanoseconds: UInt64?
    )
    case freezeVideoForRotation(allowTrustedCancel: Bool)
    case videoInterrupted
    case bindSurface(surfaceIndex: Int, allowTrustedCancel: Bool)
    case clearPresentation(clearExpectedBinding: Bool, allowTrustedCancel: Bool)
    case recordPresentation(surfaceIndex: Int, staleSession: Bool, staleGeometry: Bool, fabricatedFutureFrame: Bool, nilPresentedAt: Bool)
    case disableControl(capPreset: Int)
    case enableControl(capPreset: Int, staleSessionGuard: Bool, staleConnGuard: Bool)
    case setBindingProof(proofTag: Int, ttlNs: UInt64?, staleSessionGuard: Bool, staleConnGuard: Bool)
    case invalidateBinding
    case grantAuthorization(ownerIndex: Int, staleSessionGuard: Bool, staleConnGuard: Bool, staleAuthGuard: Bool)
    case revokeAuthorization(allowTrustedCancel: Bool)
    case claimOwnership(ownerIndex: Int, humanTakeover: Bool)
    case invalidateSessionAndBeginReconnect(keepVideoFrozen: Bool)
    case markRecovered(controlReady: Bool, withProofTag: Int?, staleSessionGuard: Bool, staleConnGuard: Bool)
    case stopMirroring
    case disconnect
    case cancelActiveGesture(channelTrusted: Bool)
    case issueToken(tokenSlot: Int, intentTag: Int, kind: SymbolicIntentKind, ctxOverride: SymbolicContextOverride)
    case duplicateIssueFromSlot(existingIntentSlot: Int, targetTokenSlot: Int)
    case consumeTokenSlot(tokenSlot: Int)
    case consumeTokenSlotWithPreemption(tokenSlot: Int, preemption: RefPreemptionEvent)
}

/// 符号化轨迹执行环境：在单次重放中把逻辑 `tokenSlot` / `gestureSlot` 动态解析为当次真实签发的令牌，
/// 确保 Delta-Debugging 删除前置动作时绝不会把孤立令牌或错位 tokenID 塞进受测主体（P1-3）。
struct SymbolicTraceRunner: Sendable {
    static let ownerA = InputOwner.localUser.id
    static let ownerB = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    static func deterministicUUID(namespace: UInt64, tag: Int) -> UUID {
        let hi = namespace ^ 0xA5A5_5A5A_1234_5678
        let lo = UInt64(bitPattern: Int64(tag)) &* 0x9E37_79B9_7F4A_7C15
        let bytes: uuid_t = (
            UInt8((hi >> 56) & 0xFF), UInt8((hi >> 48) & 0xFF), UInt8((hi >> 40) & 0xFF), UInt8((hi >> 32) & 0xFF),
            UInt8((hi >> 24) & 0xFF), UInt8((hi >> 16) & 0xFF), UInt8((hi >> 8) & 0xFF), UInt8(hi & 0xFF),
            UInt8((lo >> 56) & 0xFF), UInt8((lo >> 48) & 0xFF), UInt8((lo >> 40) & 0xFF), UInt8((lo >> 32) & 0xFF),
            UInt8((lo >> 24) & 0xFF), UInt8((lo >> 16) & 0xFF), UInt8((lo >> 8) & 0xFF), UInt8(lo & 0xFF)
        )
        return UUID(uuid: bytes)
    }

    static func surfaces(for deviceID: UUID) -> [SurfaceBindingKey] {
        [
            SurfaceBindingKey(windowID: "window.main", surfaceID: UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!, bindingGeneration: 1, deviceID: deviceID),
            SurfaceBindingKey(windowID: "window.main", surfaceID: UUID(uuidString: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")!, bindingGeneration: 2, deviceID: deviceID)
        ]
    }

    static func capabilityPreset(_ index: Int) -> Set<CapabilityName> {
        switch index % 3 {
        case 0: return [.video, .capture, .tap, .drag, .hold, .home, .back, .keyboard, .text]
        case 1: return [.video, .capture, .tap, .home]
        default: return [.video, .capture, .drag, .home]
        }
    }

    /// 仅跑独立不变量核验（零参考模型差分依赖），用于证明 10 项强制变异均被真实安全不变量直接捕获！
    static func runStandaloneInvariants<S: PermitModelSubject>(
        config: RefModelConfig,
        steps: [SymbolicPermitStep],
        makeSubject: (RefModelConfig) -> S
    ) -> PermitVerificationFailure? {
        var subject = makeSubject(config)
        var tracker = StandaloneInvariantTracker(initialSnapshot: subject.snapshot)
        var tokensBySlot: [Int: RefPermitToken] = [:]
        var intentsBySlot: [Int: RefInputIntent] = [:]
        var nextSeq: UInt64 = 1
        var nextFrame: UInt64 = 1
        let surfaceList = surfaces(for: config.deviceID)

        for (idx, step) in steps.enumerated() {
            guard let concrete = resolveStep(
                step,
                snapshot: subject.snapshot,
                config: config,
                surfaces: surfaceList,
                tokensBySlot: tokensBySlot,
                intentsBySlot: intentsBySlot,
                nextSeq: &nextSeq,
                nextFrame: &nextFrame
            ) else {
                continue
            }

            let outcome = subject.apply(concrete)
            recordSlotBindings(step: step, concrete: concrete, outcome: outcome, tokensBySlot: &tokensBySlot, intentsBySlot: &intentsBySlot)
            if let fail = tracker.observeStep(subject: subject, action: concrete, outcome: outcome, stepIndex: idx) {
                return fail
            }
        }
        return nil
    }

    /// 将受测主体与独立 ReferencePermitModel 做逐步差分对账（含 allConnections 与 7 条独立不变量）。
    static func runDifferential<S: PermitModelSubject>(
        config: RefModelConfig,
        steps: [SymbolicPermitStep],
        makeSubject: (RefModelConfig) -> S
    ) -> PermitVerificationFailure? {
        var oracle = ReferencePermitModel(config: config)
        var subject = makeSubject(config)
        var tracker = StandaloneInvariantTracker(initialSnapshot: subject.snapshot)
        var oracleTokensBySlot: [Int: RefPermitToken] = [:]
        var subjectTokensBySlot: [Int: RefPermitToken] = [:]
        var intentsBySlot: [Int: RefInputIntent] = [:]
        var nextSeq: UInt64 = 1
        var nextFrame: UInt64 = 1
        let surfaceList = surfaces(for: config.deviceID)

        for (idx, step) in steps.enumerated() {
            let baseSnap = oracle.snapshot
            guard let oracleConcrete = resolveStep(
                step,
                snapshot: baseSnap,
                config: config,
                surfaces: surfaceList,
                tokensBySlot: oracleTokensBySlot,
                intentsBySlot: intentsBySlot,
                nextSeq: &nextSeq,
                nextFrame: &nextFrame
            ) else {
                continue
            }
            // 对 consume 类动作，受测主体使用自身签发出来的对应槽位令牌（若存在），保证同槽对应。
            let subjectConcrete: RefPermitAction
            switch step {
            case .consumeTokenSlot(let slot):
                if let tok = subjectTokensBySlot[slot] {
                    subjectConcrete = .consumeToken(tok)
                } else {
                    subjectConcrete = oracleConcrete
                }
            case .consumeTokenSlotWithPreemption(let slot, let preemption):
                if let tok = subjectTokensBySlot[slot] {
                    subjectConcrete = .consumeTokenWithInterleavedPreemption(tok, preemption: preemption)
                } else {
                    subjectConcrete = oracleConcrete
                }
            default:
                subjectConcrete = oracleConcrete
            }

            let expectedOutcome = oracle.apply(oracleConcrete)
            let actualOutcome = subject.apply(subjectConcrete)

            recordSlotBindings(step: step, concrete: oracleConcrete, outcome: expectedOutcome, tokensBySlot: &oracleTokensBySlot, intentsBySlot: &intentsBySlot)
            recordSlotBindings(step: step, concrete: subjectConcrete, outcome: actualOutcome, tokensBySlot: &subjectTokensBySlot, intentsBySlot: &intentsBySlot)

            if let invFail = tracker.observeStep(subject: subject, action: subjectConcrete, outcome: actualOutcome, stepIndex: idx) {
                return invFail
            }
            if actualOutcome != expectedOutcome {
                return PermitVerificationFailure(
                    stepIndex: idx,
                    invariant: "Oracle-OutcomeMismatch",
                    detail: "step=\(step) expected=\(expectedOutcome) actual=\(actualOutcome)"
                )
            }
            if !subject.snapshot.semanticallyMatches(oracle.snapshot) {
                return PermitVerificationFailure(
                    stepIndex: idx,
                    invariant: "Oracle-SnapshotMismatch",
                    detail: "step=\(step)\nexpected=\(oracle.snapshot)\nactual=\(subject.snapshot)"
                )
            }
            if subject.globalCommittedRecords != oracle.globalCommittedRecords {
                return PermitVerificationFailure(
                    stepIndex: idx,
                    invariant: "Oracle-CommittedLogMismatch",
                    detail: "step=\(step) expectedCount=\(oracle.globalCommittedRecords.count) actualCount=\(subject.globalCommittedRecords.count)"
                )
            }
            if subject.allConnections != oracle.allConnections {
                return PermitVerificationFailure(
                    stepIndex: idx,
                    invariant: "Oracle-ConnectionsLogMismatch",
                    detail: "step=\(step) 连接日志（含 writeAttempts）与参考模型不一致"
                )
            }
        }
        return nil
    }

    private static func recordSlotBindings(
        step: SymbolicPermitStep,
        concrete: RefPermitAction,
        outcome: RefActionOutcome,
        tokensBySlot: inout [Int: RefPermitToken],
        intentsBySlot: inout [Int: RefInputIntent]
    ) {
        switch step {
        case .issueToken(let slot, _, _, _):
            if case .issueToken(let intent) = concrete {
                intentsBySlot[slot] = intent
            }
            if case .issuedToken(.success(let tok)) = outcome {
                tokensBySlot[slot] = tok
            }
        case .duplicateIssueFromSlot(_, let targetSlot):
            if case .issuedToken(.success(let tok)) = outcome {
                tokensBySlot[targetSlot] = tok
            }
        default:
            break
        }
    }

    static func mismatchedPositiveUInt64(_ current: UInt64) -> UInt64 {
        current > 1 ? (current - 1) : (current &+ 99)
    }

    static func mismatchedNonNegativeUInt64(_ current: UInt64) -> UInt64 {
        current > 0 ? (current - 1) : (current &+ 99)
    }

    static func mismatchedOwner(current: UUID, config: RefModelConfig) -> UUID {
        let alternate = (config.initialOwnerID == ownerA) ? ownerB : ownerA
        return current == alternate ? config.initialOwnerID : alternate
    }

    static func resolveStep(
        _ step: SymbolicPermitStep,
        snapshot snap: RefModelSnapshot,
        config: RefModelConfig,
        surfaces: [SurfaceBindingKey],
        tokensBySlot: [Int: RefPermitToken],
        intentsBySlot: [Int: RefInputIntent],
        nextSeq: inout UInt64,
        nextFrame: inout UInt64
    ) -> RefPermitAction? {
        let owners = [config.initialOwnerID, ownerB]

        switch step {
        case .advanceClock(let ns):
            return .advanceClock(nanoseconds: ns)
        case .attachNewConnection(let tag):
            return .attachNewConnection(connectionID: deterministicUUID(namespace: 0xC001, tag: tag))
        case .detachConnection(let allow):
            return .detachConnection(allowTrustedCancel: allow, reason: "断开")
        case .setNextWriteOutcome(let outcome):
            return .setNextWriteOutcome(outcome)
        case .setScreenLock(let state):
            return .setScreenLock(state)
        case .setViewOnly(let flag):
            return .setViewOnly(flag)
        case .acceptFrame(let stale, let offset, let orient):
            let gen = stale ? mismatchedPositiveUInt64(snap.sessionGeneration) : snap.sessionGeneration
            let fid = nextFrame + offset
            nextFrame = fid + 1
            let size = orient.isLandscapeRotation ? PixelSize(width: 2340, height: 1080) : PixelSize(width: 1080, height: 2340)
            return .acceptFrame(sessionGeneration: gen, frameID: fid, orientation: orient, sourceSize: size)
        case .acceptFrameWithGuards(let stale, let offset, let orient, let staleFreeze, let lagNs):
            let gen = stale ? mismatchedPositiveUInt64(snap.sessionGeneration) : snap.sessionGeneration
            let fid = nextFrame + offset
            nextFrame = fid + 1
            let size = orient.isLandscapeRotation ? PixelSize(width: 2340, height: 1080) : PixelSize(width: 1080, height: 2340)
            let expFreeze = staleFreeze ? mismatchedNonNegativeUInt64(snap.geometryFreezeEpoch) : snap.geometryFreezeEpoch
            let explicitTS: UInt64? = lagNs.map { lag in
                snap.nowNanoseconds > lag ? (snap.nowNanoseconds - lag) : 0
            }
            return .acceptFrameWithGuards(
                sessionGeneration: gen,
                frameID: fid,
                orientation: orient,
                sourceSize: size,
                expectedGeometryID: nil,
                expectedFreezeEpoch: expFreeze,
                receivedAtNanoseconds: explicitTS
            )
        case .freezeVideoForRotation(let allow):
            return .freezeVideoForRotation(allowTrustedCancel: allow)
        case .videoInterrupted:
            return .videoInterrupted
        case .bindSurface(let idx, let allow):
            return .bindSurface(surfaces[idx % surfaces.count], allowTrustedCancel: allow)
        case .clearPresentation(let clearExp, let allow):
            return .clearPresentation(clearExpectedBinding: clearExp, allowTrustedCancel: allow)
        case .recordPresentation(let idx, let staleSess, let staleGeo, let fabricatedFuture, let nilPres):
            let binding = surfaces[idx % surfaces.count]
            let gen = staleSess ? mismatchedPositiveUInt64(snap.sessionGeneration) : snap.sessionGeneration
            let geo = staleGeo ? mismatchedNonNegativeUInt64(snap.geometryID) : snap.geometryID
            let fid: UInt64 = fabricatedFuture ? ((snap.latestFrameID ?? 1) &+ 500) : (snap.latestFrameID ?? 1)
            return .recordPresentation(RefPresentationReceipt(
                binding: binding,
                sessionGeneration: gen,
                frameID: fid,
                geometryID: geo,
                producedAtNanoseconds: snap.nowNanoseconds,
                presentedAtNanoseconds: nilPres ? nil : (snap.nowNanoseconds &+ 4_000_000)
            ))
        case .disableControl(let preset):
            return .disableControl(capabilities: capabilityPreset(preset))
        case .enableControl(let preset, let staleGen, let staleConn):
            let expGen = staleGen ? mismatchedPositiveUInt64(snap.sessionGeneration) : snap.sessionGeneration
            let expConn = staleConn ? mismatchedPositiveUInt64(snap.connectionEpoch) : snap.connectionEpoch
            return .enableControl(capabilities: capabilityPreset(preset), expectedSession: expGen, expectedConnectionEpoch: expConn)
        case .setBindingProof(let tag, let ttl, let staleGen, let staleConn):
            let expGen = staleGen ? mismatchedPositiveUInt64(snap.sessionGeneration) : snap.sessionGeneration
            let expConn = staleConn ? mismatchedPositiveUInt64(snap.connectionEpoch) : snap.connectionEpoch
            let proof = RefBindingProof(
                proofID: deterministicUUID(namespace: 0xB10D, tag: tag),
                verifiedAtNanoseconds: snap.nowNanoseconds,
                validForNanoseconds: ttl
            )
            return .setBindingProof(proof, expectedSession: expGen, expectedConnectionEpoch: expConn)
        case .invalidateBinding:
            return .invalidateBinding
        case .grantAuthorization(let ownerIdx, let staleGen, let staleConn, let staleAuth):
            let expGen = staleGen ? mismatchedPositiveUInt64(snap.sessionGeneration) : snap.sessionGeneration
            let expConn = staleConn ? mismatchedPositiveUInt64(snap.connectionEpoch) : snap.connectionEpoch
            let expAuth = staleAuth ? mismatchedNonNegativeUInt64(snap.authorizationState.sequence) : snap.authorizationState.sequence
            return .grantAuthorization(
                ownerID: owners[ownerIdx % owners.count],
                expectedSession: expGen,
                expectedConnectionEpoch: expConn,
                expectedAuthSequence: expAuth
            )
        case .revokeAuthorization(let allow):
            return .revokeAuthorization(allowTrustedCancel: allow, reason: "撤权")
        case .claimOwnership(let ownerIdx, let takeover):
            return .claimOwnership(ownerID: owners[ownerIdx % owners.count], humanTakeover: takeover)
        case .invalidateSessionAndBeginReconnect(let keepFrozen):
            return .invalidateSessionAndBeginReconnect(keepVideoFrozen: keepFrozen)
        case .markRecovered(let ready, let proofTag, let staleGen, let staleConn):
            let expGen = staleGen ? mismatchedPositiveUInt64(snap.sessionGeneration) : snap.sessionGeneration
            let expConn = staleConn ? mismatchedPositiveUInt64(snap.connectionEpoch) : snap.connectionEpoch
            let proof = proofTag.map {
                RefBindingProof(proofID: deterministicUUID(namespace: 0xB10D, tag: $0), verifiedAtNanoseconds: snap.nowNanoseconds, validForNanoseconds: 100_000_000)
            }
            return .markRecovered(controlReady: ready, bindingProof: proof, expectedSession: expGen, expectedConnectionEpoch: expConn)
        case .stopMirroring:
            return .stopMirroring
        case .disconnect:
            return .disconnect
        case .cancelActiveGesture(let trusted):
            return .cancelActiveGesture(channelTrusted: trusted)
        case .issueToken(_, let intentTag, let kind, let override):
            let currentOwner = snap.authorizationState.ownerID ?? config.initialOwnerID
            let resolvedOwner = override.useOtherOwner ? mismatchedOwner(current: currentOwner, config: config) : currentOwner
            let resolvedBinding: SurfaceBindingKey?
            if override.omitBinding {
                resolvedBinding = nil
            } else if config.requiresPresentationEvidence {
                resolvedBinding = snap.activePresentation?.binding ?? snap.expectedSurfaceBinding
            } else {
                resolvedBinding = snap.activePresentation?.binding
            }
            let ctx = RefInputContext(
                deviceID: config.deviceID,
                sessionGeneration: override.useStaleSession ? mismatchedPositiveUInt64(snap.sessionGeneration) : snap.sessionGeneration,
                connectionEpoch: override.useStaleConnectionEpoch ? mismatchedPositiveUInt64(snap.connectionEpoch) : snap.connectionEpoch,
                authorizationSequence: snap.authorizationState.sequence,
                geometryID: snap.geometryID,
                ownerID: resolvedOwner,
                binding: resolvedBinding
            )
            let gid: UUID?
            let act: RefInputAction
            switch kind {
            case .tapInBounds:
                gid = nil; act = .tap(u: 0.4, v: 0.6)
            case .tapOutOfBounds:
                gid = nil; act = .tap(u: 1.2, v: 0.5)
            case .touchDown(let gSlot):
                gid = deterministicUUID(namespace: 0x6E57, tag: gSlot); act = .touchDown(u: 0.3, v: 0.3)
            case .touchMove(let gSlot):
                gid = deterministicUUID(namespace: 0x6E57, tag: gSlot); act = .touchMove(u: 0.5, v: 0.5)
            case .touchUp(let gSlot):
                gid = deterministicUUID(namespace: 0x6E57, tag: gSlot); act = .touchUp(u: 0.7, v: 0.7)
            case .home:
                gid = nil; act = .home
            case .keyDown:
                gid = nil; act = .keyDown(usage: 0x04)
            case .commitText:
                gid = nil; act = .commitText(length: 4)
            }
            let seq = nextSeq; nextSeq &+= 1
            return .issueToken(RefInputIntent(
                intentID: deterministicUUID(namespace: 0x107E, tag: intentTag),
                context: ctx,
                gestureID: gid,
                sequence: seq,
                action: act,
                enqueuedAtNanoseconds: snap.nowNanoseconds
            ))
        case .duplicateIssueFromSlot(let existingSlot, _):
            guard let intent = intentsBySlot[existingSlot] else { return nil }
            return .issueToken(intent)
        case .consumeTokenSlot(let slot):
            guard let tok = tokensBySlot[slot] else { return nil }
            return .consumeToken(tok)
        case .consumeTokenSlotWithPreemption(let slot, let preemption):
            guard let tok = tokensBySlot[slot] else { return nil }
            return .consumeTokenWithInterleavedPreemption(tok, preemption: preemption)
        }
    }
}

// MARK: - 8. 状态感知固定种子随机符号轨迹生成器

struct RandomizedSymbolicTraceGenerator: Sendable {
    let config: RefModelConfig

    func generateSteps(seed: UInt64, stepCount: Int) -> [SymbolicPermitStep] {
        var rng = SplitMix64(seed: seed)
        var shadow = ReferencePermitModel(config: config)
        var tokensBySlot: [Int: RefPermitToken] = [:]
        var intentsBySlot: [Int: RefInputIntent] = [:]
        var liveSlots: [Int] = []
        var usedOrRejectedSlots: [Int] = []
        var commitRejectedSlots: [Int] = []
        var shadowRejectedIssueSlots: [Int] = []
        var presentedFrameBySurface: [Int: RefPresentedFrameWaterMark] = [:]
        var gestureSlotByUUID: [UUID: Int] = [:]
        var steps: [SymbolicPermitStep] = []
        steps.reserveCapacity(stepCount)

        let surfaceList = SymbolicTraceRunner.surfaces(for: config.deviceID)
        var nextConnTag = 1
        var nextProofTag = 1
        var nextTokenSlot = 1
        var nextIntentTag = 1
        var nextGestureSlot = 1
        var nextSeq: UInt64 = 1
        var nextFrame: UInt64 = 1

        func emit(_ step: SymbolicPermitStep) {
            steps.append(step)
            guard let concrete = SymbolicTraceRunner.resolveStep(
                step,
                snapshot: shadow.snapshot,
                config: config,
                surfaces: surfaceList,
                tokensBySlot: tokensBySlot,
                intentsBySlot: intentsBySlot,
                nextSeq: &nextSeq,
                nextFrame: &nextFrame
            ) else {
                return
            }
            let out = shadow.apply(concrete)
            switch step {
            case .issueToken(let slot, _, _, _):
                if case .issueToken(let intent) = concrete {
                    intentsBySlot[slot] = intent
                }
                if case .issuedToken(.success(let tok)) = out {
                    tokensBySlot[slot] = tok
                    liveSlots.append(slot)
                    if liveSlots.count > 10 { liveSlots.removeFirst() }
                } else {
                    shadowRejectedIssueSlots.append(slot)
                    if shadowRejectedIssueSlots.count > 12 { shadowRejectedIssueSlots.removeFirst() }
                }
            case .duplicateIssueFromSlot(_, let targetSlot):
                if case .issuedToken(.success(let tok)) = out {
                    tokensBySlot[targetSlot] = tok
                    liveSlots.append(targetSlot)
                    if liveSlots.count > 10 { liveSlots.removeFirst() }
                }
            case .consumeTokenSlot(let slot), .consumeTokenSlotWithPreemption(let slot, _):
                liveSlots.removeAll { $0 == slot }
                shadowRejectedIssueSlots.removeAll { $0 == slot }
                usedOrRejectedSlots.append(slot)
                if usedOrRejectedSlots.count > 12 { usedOrRejectedSlots.removeFirst() }
                if case .dispatch(.rejected(let reason)) = out,
                   reason != .permitTokenAlreadyConsumed && reason != .permitTokenRevokedOrUnknown {
                    commitRejectedSlots.append(slot)
                    if commitRejectedSlots.count > 6 { commitRejectedSlots.removeFirst() }
                }
            case .recordPresentation(let surfaceIndex, _, _, _, _):
                if out == .boolResult(true),
                   let pres = shadow.snapshot.activePresentation {
                    presentedFrameBySurface[surfaceIndex % surfaceList.count] = RefPresentedFrameWaterMark(
                        sessionGeneration: pres.sessionGeneration,
                        frameID: pres.frameID
                    )
                }
            default:
                if shadow.snapshot.outstandingTokenCount == 0 {
                    liveSlots.removeAll(keepingCapacity: true)
                    commitRejectedSlots.removeAll(keepingCapacity: true)
                }
                if case .setScreenLock = step {
                    shadowRejectedIssueSlots.removeAll(keepingCapacity: true)
                }
                break
            }
        }

        // 按混洗后的伪随机数切分工作负载画像：0=均衡混沌 / 1=高密输入突发与手势交错 / 2=锁屏与门禁压力
        let workloadProfile = rng.nextInt(upperBound: 3)
        let autoArmProbability = workloadProfile == 2 ? 48 : (workloadProfile == 1 ? 82 : 58)

        for _ in 0..<stepCount {
            let snap = shadow.snapshot
            let isBindingReady = !config.bindingRequired || (snap.bindingProofID != nil)
            let isPresReady = !config.requiresPresentationEvidence || (
                snap.expectedSurfaceBinding != nil
                    && snap.activePresentation?.binding == snap.expectedSurfaceBinding
                    && snap.activePresentation?.sessionGeneration == snap.sessionGeneration
                    && snap.activePresentation?.geometryID == snap.geometryID
            )
            let isArmed = !snap.isViewOnly
                && snap.screenLockState.allowsRegularInput
                && snap.activeConnectionID != nil
                && snap.videoReady
                && !snap.videoInputFrozen
                && !snap.requiresFreshFrameForControl
                && snap.controlReady
                && isBindingReady
                && isPresReady
                && snap.authorizationState.isAuthorized

            // 状态感知推进到武装态；在画像 2 中先建立连接/画面/控制通道再延迟解锁，使 .unknown/.locked + 通道就绪状态被充分探索。
            if !config.isPermanentlyViewOnly && !isArmed && rng.nextInt(upperBound: 100) < autoArmProbability {
                if snap.isViewOnly {
                    emit(.setViewOnly(false))
                } else if snap.activeConnectionID == nil {
                    let tag = nextConnTag; nextConnTag += 1
                    emit(.attachNewConnection(connTag: tag))
                } else if workloadProfile != 2 && !snap.screenLockState.allowsRegularInput {
                    emit(.setScreenLock(.unlocked))
                } else if snap.videoInputFrozen && snap.expectedSurfaceBinding != nil && rng.nextInt(upperBound: 3) == 0 {
                    // 冻结期偶发注入旧呈现回执探测（验证 INV-6-StalePresentationUnfreeze）
                    emit(.recordPresentation(surfaceIndex: 0, staleSession: false, staleGeometry: false, fabricatedFutureFrame: false, nilPresentedAt: false))
                } else if !snap.videoReady || snap.videoInputFrozen || snap.requiresFreshFrameForControl || snap.geometryID == 0 || snap.latestFrameSessionGeneration != snap.sessionGeneration {
                    emit(.acceptFrame(useStaleSession: false, frameOffset: 0, orientation: rng.pick([.portrait0, .landscape90])))
                } else if config.bindingRequired && snap.bindingProofID == nil {
                    let pTag = nextProofTag; nextProofTag += 1
                    emit(.setBindingProof(proofTag: pTag, ttlNs: 200_000_000, staleSessionGuard: false, staleConnGuard: false))
                } else if config.requiresPresentationEvidence && snap.expectedSurfaceBinding == nil {
                    emit(.bindSurface(surfaceIndex: 0, allowTrustedCancel: false))
                } else if config.requiresPresentationEvidence && !isPresReady {
                    let needsFreshFrameForSurface: Bool = {
                        guard let prev = presentedFrameBySurface[0],
                              let fid = snap.latestFrameID else { return false }
                        return prev.sessionGeneration == snap.sessionGeneration && fid <= prev.frameID
                    }()
                    if needsFreshFrameForSurface {
                        emit(.acceptFrame(useStaleSession: false, frameOffset: 0, orientation: rng.pick([.portrait0, .landscape90])))
                    } else {
                        emit(.recordPresentation(surfaceIndex: 0, staleSession: false, staleGeometry: false, fabricatedFutureFrame: false, nilPresentedAt: false))
                    }
                } else if !snap.controlReady {
                    emit(.enableControl(capPreset: 0, staleSessionGuard: false, staleConnGuard: false))
                } else if !snap.screenLockState.allowsRegularInput {
                    // 画像 2 在通道已就绪但仍锁屏/未知时，先偶发尝试违规授权或签发消费，再推进解锁
                    if workloadProfile == 2 && rng.nextInt(upperBound: 3) != 0 {
                        emit(.grantAuthorization(ownerIndex: 0, staleSessionGuard: false, staleConnGuard: false, staleAuthGuard: false))
                    } else {
                        emit(.setScreenLock(.unlocked))
                    }
                } else {
                    emit(.grantAuthorization(ownerIndex: 0, staleSessionGuard: false, staleConnGuard: false, staleAuthGuard: false))
                }
                continue
            }

            let roll = rng.nextInt(upperBound: 100)
            // 画像 1（高密输入突发）：90% 集中在签发/消费/重放与手势交错，10% 生命周期扰动
            let issueUpper = workloadProfile == 1 ? 42 : 28
            let consumeUpper = workloadProfile == 1 ? 72 : 52
            let replayUpper = workloadProfile == 1 ? 90 : 64
            let connUpper = workloadProfile == 1 ? 92 : 72
            let videoUpper = workloadProfile == 1 ? 94 : 80
            let controlUpper = workloadProfile == 1 ? 96 : 86
            let authLockUpper = workloadProfile == 1 ? 98 : 94

            switch roll {
            case 0..<issueUpper:
                if !intentsBySlot.isEmpty && rng.nextInt(upperBound: 8) == 0 {
                    let existingSlot = rng.pick(Array(intentsBySlot.keys).sorted())
                    let tSlot = nextTokenSlot; nextTokenSlot += 1
                    emit(.duplicateIssueFromSlot(existingIntentSlot: existingSlot, targetTokenSlot: tSlot))
                } else {
                    let slot = nextTokenSlot; nextTokenSlot += 1
                    let iTag = nextIntentTag; nextIntentTag += 1
                    let kind: SymbolicIntentKind
                    if let activeGesture = snap.activeGesture {
                        let activeSlot = gestureSlotByUUID[activeGesture.gestureID] ?? max(1, nextGestureSlot - 1)
                        // 手势进行中时高密度探索竞争 touchDown、显式匹配活跃槽位的合法 touchMove/touchUp（及偶发错槽位拒绝）
                        switch rng.nextInt(upperBound: 6) {
                        case 0, 1:
                            let gSlot = nextGestureSlot; nextGestureSlot += 1
                            gestureSlotByUUID[SymbolicTraceRunner.deterministicUUID(namespace: 0x6E57, tag: gSlot)] = gSlot
                            kind = .touchDown(gestureSlot: gSlot)
                        case 2:
                            let targetSlot = rng.nextInt(upperBound: 8) == 0 ? (nextGestureSlot + 100) : activeSlot
                            kind = .touchMove(gestureSlot: targetSlot)
                        case 3, 4:
                            let targetSlot = rng.nextInt(upperBound: 8) == 0 ? (nextGestureSlot + 100) : activeSlot
                            kind = .touchUp(gestureSlot: targetSlot)
                        default:
                            kind = .tapInBounds
                        }
                    } else {
                        switch rng.nextInt(upperBound: 8) {
                        case 0, 1: kind = rng.nextInt(upperBound: 8) == 0 ? .tapOutOfBounds : .tapInBounds
                        case 2, 3, 4, 5:
                            let gSlot = nextGestureSlot; nextGestureSlot += 1
                            gestureSlotByUUID[SymbolicTraceRunner.deterministicUUID(namespace: 0x6E57, tag: gSlot)] = gSlot
                            kind = .touchDown(gestureSlot: gSlot)
                        case 6: kind = .home
                        default: kind = rng.nextBool() ? .keyDown : .commitText
                        }
                    }
                    let override = SymbolicContextOverride(
                        useStaleSession: rng.nextInt(upperBound: 8) == 0,
                        useStaleConnectionEpoch: rng.nextInt(upperBound: 8) == 0,
                        useOtherOwner: rng.nextInt(upperBound: 8) == 0,
                        omitBinding: rng.nextInt(upperBound: 10) == 0
                    )
                    emit(.issueToken(tokenSlot: slot, intentTag: iTag, kind: kind, ctxOverride: override))
                }

            case issueUpper..<consumeUpper:
                if !shadowRejectedIssueSlots.isEmpty && (liveSlots.isEmpty || rng.nextInt(upperBound: 3) == 0) {
                    let chosen = rng.nextBool() ? shadowRejectedIssueSlots.last! : rng.pick(shadowRejectedIssueSlots)
                    emit(.consumeTokenSlot(tokenSlot: chosen))
                } else if !liveSlots.isEmpty {
                    let slot = rng.pick(liveSlots)
                    if workloadProfile != 1 && rng.nextInt(upperBound: 4) == 0 {
                        let newConnTag = nextConnTag; nextConnTag += 1
                        let newCID = SymbolicTraceRunner.deterministicUUID(namespace: 0xC001, tag: newConnTag)
                        let preemptions: [RefPreemptionEvent] = [
                            .revokeAuthorization,
                            .detachAndAttachNewConnection(newConnectionID: newCID),
                            .lockScreen,
                            .setViewOnlyTrue,
                            .invalidateSession
                        ]
                        emit(.consumeTokenSlotWithPreemption(tokenSlot: slot, preemption: rng.pick(preemptions)))
                    } else {
                        emit(.consumeTokenSlot(tokenSlot: slot))
                    }
                } else if !commitRejectedSlots.isEmpty {
                    emit(.consumeTokenSlot(tokenSlot: rng.pick(commitRejectedSlots)))
                } else if !usedOrRejectedSlots.isEmpty {
                    emit(.consumeTokenSlot(tokenSlot: rng.pick(usedOrRejectedSlots)))
                } else {
                    emit(.advanceClock(nanoseconds: 5_000_000))
                }

            case consumeUpper..<replayUpper:
                if !commitRejectedSlots.isEmpty && rng.nextInt(upperBound: 2) == 0 {
                    emit(.consumeTokenSlot(tokenSlot: rng.pick(commitRejectedSlots)))
                } else if !shadowRejectedIssueSlots.isEmpty && rng.nextInt(upperBound: 3) == 0 {
                    let chosen = rng.nextBool() ? shadowRejectedIssueSlots.last! : rng.pick(shadowRejectedIssueSlots)
                    emit(.consumeTokenSlot(tokenSlot: chosen))
                } else if !usedOrRejectedSlots.isEmpty {
                    emit(.consumeTokenSlot(tokenSlot: rng.pick(usedOrRejectedSlots)))
                } else if !liveSlots.isEmpty {
                    emit(.consumeTokenSlot(tokenSlot: rng.pick(liveSlots)))
                } else {
                    emit(.advanceClock(nanoseconds: 10_000_000))
                }

            case replayUpper..<connUpper:
                switch rng.nextInt(upperBound: 4) {
                case 0:
                    if nextConnTag > 1 && rng.nextInt(upperBound: 6) == 0 {
                        // 偶发尝试复用旧连接 ID，验证不可重绑定 no-op 不误报 INV-4 / INV-7
                        let reuseTag = rng.nextInt(upperBound: nextConnTag - 1) + 1
                        emit(.attachNewConnection(connTag: reuseTag))
                    } else {
                        let tag = nextConnTag; nextConnTag += 1
                        emit(.attachNewConnection(connTag: tag))
                    }
                case 1:
                    emit(.detachConnection(allowTrustedCancel: rng.nextBool()))
                case 2:
                    emit(.setNextWriteOutcome(.notSent(reason: "写入前断开")))
                default:
                    emit(.setNextWriteOutcome(.deliveryUnknown(reason: "部分写入超时")))
                }

            case connUpper..<videoUpper:
                switch rng.nextInt(upperBound: 6) {
                case 0:
                    emit(.acceptFrame(useStaleSession: rng.nextInt(upperBound: 4) == 0, frameOffset: 0, orientation: rng.pick([.portrait0, .landscape90, .portrait180, .landscape270])))
                case 1:
                    let lagOptions: [UInt64?] = [nil, 0, 50_000_000]
                    emit(.acceptFrameWithGuards(
                        useStaleSession: rng.nextInt(upperBound: 5) == 0,
                        frameOffset: 0,
                        orientation: rng.pick([.portrait0, .landscape90]),
                        staleFreezeEpoch: rng.nextInt(upperBound: 3) == 0,
                        timestampLagNanoseconds: rng.pick(lagOptions)
                    ))
                case 2:
                    emit(.freezeVideoForRotation(allowTrustedCancel: rng.nextBool()))
                case 3:
                    emit(.bindSurface(surfaceIndex: rng.nextInt(upperBound: 2), allowTrustedCancel: rng.nextBool()))
                case 4:
                    emit(.recordPresentation(
                        surfaceIndex: rng.nextInt(upperBound: 2),
                        staleSession: rng.nextInt(upperBound: 3) == 0,
                        staleGeometry: rng.nextInt(upperBound: 3) == 0,
                        fabricatedFutureFrame: rng.nextInt(upperBound: 5) == 0,
                        nilPresentedAt: rng.nextInt(upperBound: 6) == 0
                    ))
                default:
                    emit(.videoInterrupted)
                }

            case videoUpper..<controlUpper:
                switch rng.nextInt(upperBound: 5) {
                case 0:
                    emit(.enableControl(capPreset: rng.nextInt(upperBound: 3), staleSessionGuard: rng.nextBool(), staleConnGuard: rng.nextBool()))
                case 1:
                    emit(.disableControl(capPreset: rng.nextInt(upperBound: 3)))
                case 2:
                    let pTag = nextProofTag; nextProofTag += 1
                    emit(.setBindingProof(proofTag: pTag, ttlNs: rng.nextBool() ? 50_000_000 : nil, staleSessionGuard: rng.nextBool(), staleConnGuard: rng.nextBool()))
                case 3:
                    emit(.invalidateBinding)
                default:
                    let pTag = nextProofTag; nextProofTag += 1
                    emit(.markRecovered(controlReady: rng.nextBool(), withProofTag: rng.nextBool() ? pTag : nil, staleSessionGuard: rng.nextBool(), staleConnGuard: rng.nextBool()))
                }

            case controlUpper..<authLockUpper:
                let authChoice = rng.nextInt(upperBound: workloadProfile == 2 ? 6 : 5)
                switch authChoice {
                case 0:
                    emit(.grantAuthorization(ownerIndex: rng.nextInt(upperBound: 2), staleSessionGuard: rng.nextInt(upperBound: 4) == 0, staleConnGuard: rng.nextInt(upperBound: 4) == 0, staleAuthGuard: rng.nextInt(upperBound: 4) == 0))
                case 1:
                    emit(.revokeAuthorization(allowTrustedCancel: rng.nextBool()))
                case 2:
                    emit(.claimOwnership(ownerIndex: rng.nextInt(upperBound: 2), humanTakeover: rng.nextBool()))
                case 3, 5:
                    emit(.setScreenLock(rng.pick([.unlocked, .locked(reason: "手动锁屏"), .unknown(reason: "状态未知")])))
                default:
                    emit(.setViewOnly(rng.nextBool()))
                }

            default:
                switch rng.nextInt(upperBound: 5) {
                case 0: emit(.invalidateSessionAndBeginReconnect(keepVideoFrozen: rng.nextBool()))
                case 1: emit(.stopMirroring)
                case 2: emit(.disconnect)
                case 3: emit(.advanceClock(nanoseconds: 60_000_000))
                default: emit(.cancelActiveGesture(channelTrusted: rng.nextBool()))
                }
            }
        }
        return steps
    }
}

// MARK: - 9. Delta-Debugging 自动反例缩减器（保留目标失败性质 · P1-3）

struct ShrunkSymbolicCounterexample: Sendable {
    let originalStepCount: Int
    let shrunkSteps: [SymbolicPermitStep]
    let failure: PermitVerificationFailure
}

enum DeltaDebuggingShrinker {
    /// 按 Zeller ddmin + 1-minimal 缩减符号步骤序列，强制保持目标失败谓词 `preservesFailure` 不漂移。
    static func shrink(
        steps: [SymbolicPermitStep],
        test: ([SymbolicPermitStep]) -> PermitVerificationFailure?,
        preservesFailure: (PermitVerificationFailure) -> Bool
    ) -> ShrunkSymbolicCounterexample? {
        guard var currentFailure = test(steps), preservesFailure(currentFailure) else {
            return nil
        }
        var current = steps
        var granularity = 2

        while current.count >= 2 {
            let chunkSize = max(1, (current.count + granularity - 1) / granularity)
            var reduced = false
            var offset = 0
            while offset < current.count {
                let end = min(current.count, offset + chunkSize)
                var candidate = current
                candidate.removeSubrange(offset..<end)
                if !candidate.isEmpty, let fail = test(candidate), preservesFailure(fail) {
                    current = candidate
                    currentFailure = fail
                    granularity = max(2, granularity - 1)
                    reduced = true
                    break
                }
                offset += chunkSize
            }
            if !reduced {
                if granularity >= current.count { break }
                granularity = min(current.count, granularity * 2)
            }
        }

        var changed = true
        while changed && current.count > 1 {
            changed = false
            for idx in (0..<current.count).reversed() {
                var candidate = current
                candidate.remove(at: idx)
                if let fail = test(candidate), preservesFailure(fail) {
                    current = candidate
                    currentFailure = fail
                    changed = true
                    break
                }
            }
        }

        return ShrunkSymbolicCounterexample(
            originalStepCount: steps.count,
            shrunkSteps: current,
            failure: currentFailure
        )
    }
}

// MARK: - 10. Wing-Gong 短历史线性化校验器（区分 nonLinearizable 与 inconclusive · P1-10）

struct ConcurrentHistoryOp: Sendable, Equatable {
    let id: Int
    let invokeTimeNs: UInt64
    let returnTimeNs: UInt64
    let action: RefPermitAction
    let observedOutcome: RefActionOutcome
}

enum LinearizabilityResult: Sendable, Equatable {
    case linearizable(witnessOrder: [Int])
    case nonLinearizable(deepestValidPrefix: [Int], exploredNodes: Int)
    /// 搜索节点预算耗尽但尚未穷举全部合法排列：绝不可伪报为 nonLinearizable！
    case inconclusive(reason: String, deepestValidPrefix: [Int], exploredNodes: Int)
}

enum LinearizabilityChecker {
    static func verify(
        initialModel: ReferencePermitModel,
        history: [ConcurrentHistoryOp],
        maxExploredNodes: Int = 50_000
    ) -> LinearizabilityResult {
        precondition(history.count <= 63, "短历史线性化窗口上限为 63 个并发操作")
        if history.isEmpty {
            return .linearizable(witnessOrder: [])
        }

        let fullMask: UInt64 = (UInt64(1) << UInt64(history.count)) - 1

        struct MemoKey: Hashable {
            let remainingMask: UInt64
            let model: ReferencePermitModel
        }

        enum SearchOutcome {
            case found([Int])
            case budgetExhausted
            case notFound
        }

        var visited = Set<MemoKey>()
        var exploredNodes = 0
        var deepestPrefix: [Int] = []

        func isMinimal(_ idx: Int, in mask: UInt64) -> Bool {
            let targetInvoke = history[idx].invokeTimeNs
            var cursor = mask
            while cursor != 0 {
                let bit = cursor & (~cursor &+ 1)
                let otherIdx = bit.trailingZeroBitCount
                if otherIdx != idx && history[otherIdx].returnTimeNs < targetInvoke {
                    return false
                }
                cursor &= ~bit
            }
            return true
        }

        func search(mask: UInt64, model: ReferencePermitModel, prefix: inout [Int]) -> SearchOutcome {
            if mask == 0 {
                return .found(prefix)
            }
            if exploredNodes >= maxExploredNodes {
                return .budgetExhausted
            }
            exploredNodes += 1
            if prefix.count > deepestPrefix.count {
                deepestPrefix = prefix
            }

            let key = MemoKey(remainingMask: mask, model: model)
            if !visited.insert(key).inserted {
                return .notFound
            }

            var cursor = mask
            while cursor != 0 {
                let bit = cursor & (~cursor &+ 1)
                let idx = bit.trailingZeroBitCount
                cursor &= ~bit

                guard isMinimal(idx, in: mask) else { continue }
                var nextModel = model
                let expectedOutcome = nextModel.apply(history[idx].action)
                if expectedOutcome == history[idx].observedOutcome {
                    prefix.append(history[idx].id)
                    switch search(mask: mask & ~bit, model: nextModel, prefix: &prefix) {
                    case .found(let witness):
                        return .found(witness)
                    case .budgetExhausted:
                        prefix.removeLast()
                        return .budgetExhausted
                    case .notFound:
                        prefix.removeLast()
                    }
                }
            }
            return .notFound
        }

        var prefix: [Int] = []
        prefix.reserveCapacity(history.count)
        switch search(mask: fullMask, model: initialModel, prefix: &prefix) {
        case .found(let witness):
            return .linearizable(witnessOrder: witness)
        case .budgetExhausted:
            return .inconclusive(
                reason: "search node budget (\(maxExploredNodes)) exhausted",
                deepestValidPrefix: deepestPrefix,
                exploredNodes: exploredNodes
            )
        case .notFound:
            return .nonLinearizable(deepestValidPrefix: deepestPrefix, exploredNodes: exploredNodes)
        }
    }
}

// MARK: - 11. 线程安全包装器（TSan 并发验证）

final class LockedPermitSubject: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<MutantPermitModel>

    init(config: RefModelConfig, mutation: PermitModelMutation? = nil) {
        self.lock = OSAllocatedUnfairLock(initialState: MutantPermitModel(config: config, mutation: mutation))
    }

    var snapshot: RefModelSnapshot {
        lock.withLock { $0.snapshot }
    }

    var committedRecords: [RefDispatchRecord] {
        lock.withLock { $0.globalCommittedRecords }
    }

    var allConnections: [UUID: RefConnectionLog] {
        lock.withLock { $0.allConnections }
    }

    func apply(_ action: RefPermitAction) -> RefActionOutcome {
        lock.withLock { $0.apply(action) }
    }
}
