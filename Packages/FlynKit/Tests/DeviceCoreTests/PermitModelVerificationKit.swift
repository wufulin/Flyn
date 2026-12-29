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
        return (0..<rounds).map { idx in
            UInt64(0xF1A9_2026_0000_0001) &+ UInt64(idx) &* 0x9E37_79B9
        }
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

struct RefInputIntent: Sendable, Equatable, Hashable {
    let intentID: UUID
    let context: RefInputContext
    let gestureID: UUID?
    let sequence: UInt64
    let action: RefInputAction
    let requiredCapabilityOverride: CapabilityName?
    let enqueuedAtNanoseconds: UInt64

    var effectiveCapability: CapabilityName {
        requiredCapabilityOverride ?? action.requiredCapability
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
    case staleIntent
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
        hasher.combine(lastPoint.u.bitPattern)
        hasher.combine(lastPoint.v.bitPattern)
    }
}

/// 原子提交审计快照：记录该条命令真正落地连接瞬间的完整状态，用于独立不变量核验。
struct RefCommitAuditSnapshot: Sendable, Equatable, Hashable {
    let stateRevision: UInt64
    let sessionGeneration: UInt64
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
    var writeAttemptCount: Int
    var committedRecords: [RefDispatchRecord]
    var unknownWriteCount: Int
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
        self.maxTrackedIntentsPerEpoch = max(4, maxTrackedIntentsPerEpoch)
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
    let requiresFreshFrameForControl: Bool
    let controlReady: Bool
    let geometryID: UInt64
    let latestFrameID: UInt64?
    let orientation: VideoOrientation
    let bindingRequired: Bool
    let bindingProofID: UUID?
    let requiresPresentationEvidence: Bool
    let expectedSurfaceBinding: SurfaceBindingKey?
    let activePresentation: RefPresentationReceipt?
    let availableCapabilities: Set<CapabilityName>
    let activeGesture: RefActiveGesture?
    let outstandingTokenCount: Int
    let commitSequence: UInt64
    let nowNanoseconds: UInt64

    func semanticallyMatches(_ other: RefModelSnapshot) -> Bool {
        func lockCategory(_ s: RefScreenLockState) -> Int {
            switch s {
            case .unlocked: return 0
            case .locked: return 1
            case .unknown: return 2
            }
        }
        return stateRevision == other.stateRevision
            && deviceID == other.deviceID
            && sessionGeneration == other.sessionGeneration
            && connectionEpoch == other.connectionEpoch
            && activeConnectionID == other.activeConnectionID
            && isViewOnly == other.isViewOnly
            && isPermanentlyViewOnly == other.isPermanentlyViewOnly
            && lockCategory(screenLockState) == lockCategory(other.screenLockState)
            && authorizationState.isAuthorized == other.authorizationState.isAuthorized
            && authorizationState.sequence == other.authorizationState.sequence
            && authorizationState.ownerID == other.authorizationState.ownerID
            && videoReady == other.videoReady
            && videoInputFrozen == other.videoInputFrozen
            && requiresFreshFrameForControl == other.requiresFreshFrameForControl
            && controlReady == other.controlReady
            && geometryID == other.geometryID
            && latestFrameID == other.latestFrameID
            && orientation == other.orientation
            && bindingRequired == other.bindingRequired
            && bindingProofID == other.bindingProofID
            && requiresPresentationEvidence == other.requiresPresentationEvidence
            && expectedSurfaceBinding == other.expectedSurfaceBinding
            && activePresentation == other.activePresentation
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
            binding: activePresentation?.binding ?? expectedSurfaceBinding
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

/// 驱动参考模型、变异模型及 PR 2 真实状态机的统一动作代数。
enum RefPermitAction: Sendable, Equatable, Hashable {
    case advanceClock(nanoseconds: UInt64)
    case attachNewConnection(connectionID: UUID)
    case detachConnection(allowTrustedCancel: Bool, reason: String)
    case setNextWriteOutcome(RefWriteOutcome)
    case setScreenLock(RefScreenLockState)
    case setViewOnly(Bool)
    case acceptFrame(sessionGeneration: UInt64, frameID: UInt64, orientation: VideoOrientation, sourceSize: PixelSize)
    case freezeVideoForRotation(allowTrustedCancel: Bool)
    case videoInterrupted
    case bindSurface(SurfaceBindingKey, allowTrustedCancel: Bool)
    case clearPresentation(clearExpectedBinding: Bool, allowTrustedCancel: Bool)
    case recordPresentation(RefPresentationReceipt)
    case updateControl(
        ready: Bool,
        capabilities: Set<CapabilityName>?,
        expectedSession: UInt64?,
        expectedConnectionEpoch: UInt64?
    )
    case setBindingProof(RefBindingProof, expectedSession: UInt64?, expectedConnectionEpoch: UInt64?)
    case invalidateBinding
    case grantAuthorization(
        ownerID: UUID,
        expectedSession: UInt64?,
        expectedConnectionEpoch: UInt64?,
        expectedAuthSequence: UInt64?
    )
    case revokeAuthorization(allowTrustedCancel: Bool, reason: String)
    case claimOwnership(ownerID: UUID, humanTakeover: Bool)
    case invalidateSessionAndBeginReconnect(keepVideoFrozen: Bool)
    case markRecovered(
        controlReady: Bool,
        bindingProof: RefBindingProof?,
        expectedSession: UInt64?,
        expectedConnectionEpoch: UInt64?
    )
    case stopMirroring
    case disconnect
    case cancelActiveGesture(channelTrusted: Bool)
    case issueToken(RefInputIntent)
    case consumeToken(RefPermitToken)
    /// 模拟「令牌已签发、进入提交前发生并发抢占」窗口；用于捕获检验后放锁再写入（TOCTOU）缺陷。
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

// MARK: - 3. 统一可插拔测试主体协议（PR 1 接参考/变异模型，PR 2 接真实 DevicePermitStateMachine）

protocol PermitModelSubject: Sendable {
    var snapshot: RefModelSnapshot { get }
    var allConnections: [UUID: RefConnectionLog] { get }
    var globalCommittedRecords: [RefDispatchRecord] { get }
    mutating func apply(_ action: RefPermitAction) -> RefActionOutcome
}

// MARK: - 4. 独立纯值参考状态机（ReferencePermitModel — 规范真相源，零生产代码复用）

struct ReferencePermitModel: PermitModelSubject, Sendable, Equatable, Hashable {
    private enum TokenTerminalState: Sendable, Equatable, Hashable {
        case consumed
        case rejectedOnCommit
        case revokedByTransition
        case deliveryUnknown
    }

    private let config: RefModelConfig
    private var stateRevision: UInt64 = 1
    private var nowNanoseconds: UInt64 = 10_000_000_000
    private var sessionGeneration: UInt64 = 1
    private var connectionEpoch: UInt64 = 0
    private var activeConnectionID: UUID? = nil
    private var connections: [UUID: RefConnectionLog] = [:]
    private var nextWriteOutcome: RefWriteOutcome = .committed

    private var isViewOnly: Bool
    private var screenLockState: RefScreenLockState
    private var authorizationState: RefAuthState
    private var videoReady: Bool = false
    private var videoInputFrozen: Bool = false
    private var requiresFreshFrameForControl: Bool = false
    private var controlReady: Bool = false
    private var capabilities: Set<CapabilityName>
    private var geometryID: UInt64 = 0
    private var latestFrameID: UInt64? = nil
    private var latestSourceSize: PixelSize = PixelSize(width: 0, height: 0)
    private var latestOrientation: VideoOrientation = .unknown
    private var bindingProof: RefBindingProof? = nil
    private var expectedSurfaceBinding: SurfaceBindingKey? = nil
    private var activePresentation: RefPresentationReceipt? = nil
    private var lastAcceptedPresentedAt: UInt64? = nil

    private var activeGesture: RefActiveGesture? = nil
    private var nextTokenID: UInt64 = 1
    private var outstandingTokens: [UInt64: RefPermitToken] = [:]
    private var recentTokenDiagnostics: [UInt64: TokenTerminalState] = [:]
    private var recentTokenOrder: [UInt64] = []

    private struct IntentEpochKey: Sendable, Equatable, Hashable {
        var gen: UInt64
        var conn: UInt64
        var auth: UInt64
        var geo: UInt64
    }

    private var issuedIntentEpoch: IntentEpochKey = IntentEpochKey(gen: 1, conn: 0, auth: 0, geo: 0)
    private var issuedIntentTimestamps: [UUID: UInt64] = [:]
    private var intentDedupFloorNs: UInt64 = 0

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
            requiresFreshFrameForControl: requiresFreshFrameForControl,
            controlReady: controlReady,
            geometryID: geometryID,
            latestFrameID: latestFrameID,
            orientation: latestOrientation,
            bindingRequired: config.bindingRequired,
            bindingProofID: bindingProof?.proofID,
            requiresPresentationEvidence: config.requiresPresentationEvidence,
            expectedSurfaceBinding: expectedSurfaceBinding,
            activePresentation: activePresentation,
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
            // 不可重绑定约束：已存在过的 connectionID 绝不允许重新打开！
            if connections[connectionID] != nil {
                return .uint64Result(connectionEpoch)
            }
            closeActiveConnectionLocked()
            connectionEpoch &+= 1
            activeConnectionID = connectionID
            connections[connectionID] = RefConnectionLog(
                connectionID: connectionID,
                boundEpoch: connectionEpoch,
                isOpen: true,
                writeAttemptCount: 0,
                committedRecords: [],
                unknownWriteCount: 0
            )
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .uint64Result(connectionEpoch)

        case .detachConnection(let allowTrustedCancel, _):
            if allowTrustedCancel {
                attemptCleanupTouchCancel(trigger: .explicitCancel)
            }
            closeActiveConnectionLocked()
            connectionEpoch &+= 1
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
                // 锁屏或状态不明：严禁发送 touchCancel，立刻撤权并清空令牌与手势。
                revokeAuthorizationLocked(reason: "锁屏或状态不明")
                purgeOutstandingTokens(reason: .revokedByTransition)
                activeGesture = nil
            }
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .unit

        case .setViewOnly(let enableViewOnly):
            if config.isPermanentlyViewOnly && !enableViewOnly {
                return .boolResult(false)
            }
            if enableViewOnly {
                isViewOnly = true
                sessionGeneration &+= 1
                controlReady = false
                capabilities = capabilities.intersection([.video, .capture])
                revokeAuthorizationLocked(reason: "仅投屏")
                purgeOutstandingTokens(reason: .revokedByTransition)
                activeGesture = nil
                syncIntentDedupEpochIfChanged()
                stateRevision &+= 1
                return .boolResult(true)
            } else {
                isViewOnly = false
                stateRevision &+= 1
                return .boolResult(true)
            }

        case .acceptFrame(let frameSessionGen, let frameID, let orientation, let sourceSize):
            guard frameSessionGen == sessionGeneration else {
                return .boolResult(false)
            }
            if let prevID = latestFrameID, frameID < prevID {
                return .boolResult(false)
            }
            let geometryChanged = (latestFrameID == nil)
                || (latestSourceSize != sourceSize)
                || (latestOrientation != orientation)
            if geometryChanged {
                attemptCleanupTouchCancel(trigger: .midStreamRotationFreeze)
                activePresentation = nil
                activeGesture = nil
                purgeOutstandingTokens(reason: .revokedByTransition)
                geometryID &+= 1
            }
            latestFrameID = frameID
            latestSourceSize = sourceSize
            latestOrientation = orientation
            videoReady = true
            videoInputFrozen = false
            requiresFreshFrameForControl = false
            capabilities.insert(.video)
            capabilities.insert(.capture)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .boolResult(true)

        case .freezeVideoForRotation(let allowTrustedCancel):
            if allowTrustedCancel {
                attemptCleanupTouchCancel(trigger: .midStreamRotationFreeze)
            }
            if !isViewOnly {
                videoInputFrozen = true
            }
            activePresentation = nil
            activeGesture = nil
            purgeOutstandingTokens(reason: .revokedByTransition)
            stateRevision &+= 1
            return .unit

        case .videoInterrupted:
            videoReady = false
            activePresentation = nil
            revokeAuthorizationLocked(reason: "视频中断")
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .unit

        case .bindSurface(let binding, let allowTrustedCancel):
            guard binding.deviceID == config.deviceID else { return .boolResult(false) }
            if allowTrustedCancel {
                attemptCleanupTouchCancel(trigger: .surfaceRebind)
            }
            expectedSurfaceBinding = binding
            activePresentation = nil
            revokeAuthorizationLocked(reason: "画布重绑")
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .boolResult(true)

        case .clearPresentation(let clearExpectedBinding, let allowTrustedCancel):
            if allowTrustedCancel {
                attemptCleanupTouchCancel(trigger: .surfaceRebind)
            }
            activePresentation = nil
            if clearExpectedBinding {
                expectedSurfaceBinding = nil
            }
            revokeAuthorizationLocked(reason: "呈现凭据清空")
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .boolResult(true)

        case .recordPresentation(let receipt):
            guard let expected = expectedSurfaceBinding,
                  receipt.binding == expected,
                  receipt.binding.deviceID == config.deviceID,
                  receipt.sessionGeneration == sessionGeneration,
                  videoReady,
                  !videoInputFrozen,
                  geometryID != 0,
                  receipt.geometryID == geometryID,
                  let presentedAt = receipt.presentedAtNanoseconds,
                  receipt.hasValidDisplayTimestamp else {
                return .boolResult(false)
            }
            if let existing = activePresentation,
               existing.binding == receipt.binding,
               existing.sessionGeneration == receipt.sessionGeneration,
               receipt.frameID <= existing.frameID {
                return .boolResult(false)
            }
            if let lastAt = lastAcceptedPresentedAt, presentedAt < lastAt {
                return .boolResult(false)
            }
            activePresentation = receipt
            lastAcceptedPresentedAt = presentedAt
            stateRevision &+= 1
            return .boolResult(true)

        case .updateControl(let ready, let newCaps, let expectedSession, let expectedConnEpoch):
            if let expectedSession, expectedSession != sessionGeneration {
                return .boolResult(false)
            }
            if let expectedConnEpoch, expectedConnEpoch != connectionEpoch {
                return .boolResult(false)
            }
            if isViewOnly {
                controlReady = false
                return .boolResult(false)
            }
            if let newCaps {
                let hadDrag = capabilities.contains(.drag)
                let willDropDrag = hadDrag && !newCaps.contains(.drag)
                if willDropDrag {
                    attemptCleanupTouchCancel(trigger: .dragCapabilityDropped)
                    activeGesture = nil
                }
                capabilities = newCaps
            }
            if ready && requiresFreshFrameForControl {
                controlReady = false
            } else {
                controlReady = ready
            }
            if !controlReady {
                revokeAuthorizationLocked(reason: "控制未就绪")
                purgeOutstandingTokens(reason: .revokedByTransition)
                activeGesture = nil
            } else {
                // 能力变更也可能使既有在途令牌失效，保守清空未消费令牌。
                purgeOutstandingTokens(reason: .revokedByTransition)
            }
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .boolResult(true)

        case .setBindingProof(let proof, let expectedSession, let expectedConnEpoch):
            if let expectedSession, expectedSession != sessionGeneration {
                return .boolResult(false)
            }
            if let expectedConnEpoch, expectedConnEpoch != connectionEpoch {
                return .boolResult(false)
            }
            bindingProof = proof
            purgeOutstandingTokens(reason: .revokedByTransition)
            stateRevision &+= 1
            return .boolResult(true)

        case .invalidateBinding:
            bindingProof = nil
            sessionGeneration &+= 1
            activePresentation = nil
            controlReady = false
            revokeAuthorizationLocked(reason: "同机证明失效")
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .unit

        case .grantAuthorization(let ownerID, let expectedSession, let expectedConnEpoch, let expectedAuthSeq):
            if let expectedSession, expectedSession != sessionGeneration {
                return .optionalUInt64Result(nil)
            }
            if let expectedConnEpoch, expectedConnEpoch != connectionEpoch {
                return .optionalUInt64Result(nil)
            }
            if let expectedAuthSeq, expectedAuthSeq != authorizationState.sequence {
                return .optionalUInt64Result(nil)
            }
            guard !isViewOnly,
                  !config.isPermanentlyViewOnly,
                  screenLockState.allowsRegularInput,
                  videoReady,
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
            let nextSeq = authorizationState.sequence &+ 1
            authorizationState = .authorized(sequence: nextSeq, ownerID: ownerID)
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .optionalUInt64Result(nextSeq)

        case .revokeAuthorization(let allowTrustedCancel, let reason):
            if allowTrustedCancel {
                attemptCleanupTouchCancel(trigger: .targetSwitchOrFocusLoss)
            }
            revokeAuthorizationLocked(reason: reason)
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .uint64Result(authorizationState.sequence)

        case .claimOwnership(let newOwnerID, let humanTakeover):
            if authorizationState.ownerID == newOwnerID && authorizationState.isAuthorized {
                return .uint64Result(authorizationState.sequence)
            }
            attemptCleanupTouchCancel(trigger: .ownerTakeover)
            let nextSeq = authorizationState.sequence &+ 1
            if humanTakeover {
                // 先撤权清空再按策略处理：在明确授权态下切到新操作者（如果当前处于已授权态且非只读/未锁屏），
                // 若当前已撤权则保持撤权不偷渡授权。
                if authorizationState.isAuthorized && !isViewOnly && screenLockState.allowsRegularInput {
                    authorizationState = .authorized(sequence: nextSeq &+ 1, ownerID: newOwnerID)
                } else {
                    authorizationState = .revoked(sequence: nextSeq, reason: "人工接管撤权")
                }
            } else {
                if authorizationState.isAuthorized && !isViewOnly && screenLockState.allowsRegularInput {
                    authorizationState = .authorized(sequence: nextSeq, ownerID: newOwnerID)
                } else {
                    authorizationState = .revoked(sequence: nextSeq, reason: "所有权切换撤权")
                }
            }
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .uint64Result(authorizationState.sequence)

        case .invalidateSessionAndBeginReconnect(let keepVideoFrozen):
            sessionGeneration &+= 1
            bindingProof = nil
            activePresentation = nil
            requiresFreshFrameForControl = true
            videoReady = false
            controlReady = false
            if !keepVideoFrozen {
                latestFrameID = nil
                geometryID = 0
            }
            revokeAuthorizationLocked(reason: "会话重建")
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .uint64Result(sessionGeneration)

        case .markRecovered(let wantsControlReady, let newProof, let expectedSession, let expectedConnEpoch):
            if let expectedSession, expectedSession != sessionGeneration {
                return .boolResult(false)
            }
            if let expectedConnEpoch, expectedConnEpoch != connectionEpoch {
                return .boolResult(false)
            }
            if let newProof {
                bindingProof = newProof
            }
            if !isViewOnly && wantsControlReady && !requiresFreshFrameForControl {
                if !config.bindingRequired || (bindingProof?.isValid(at: nowNanoseconds) == true) {
                    controlReady = true
                }
            }
            stateRevision &+= 1
            return .boolResult(true)

        case .stopMirroring:
            sessionGeneration &+= 1
            closeActiveConnectionLocked()
            connectionEpoch &+= 1
            bindingProof = nil
            activePresentation = nil
            latestFrameID = nil
            geometryID = 0
            videoReady = false
            videoInputFrozen = false
            requiresFreshFrameForControl = true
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
            activePresentation = nil
            videoReady = false
            controlReady = false
            requiresFreshFrameForControl = true
            revokeAuthorizationLocked(reason: "已断开")
            purgeOutstandingTokens(reason: .revokedByTransition)
            activeGesture = nil
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .unit

        case .cancelActiveGesture(let channelTrusted):
            if channelTrusted {
                attemptCleanupTouchCancel(trigger: .explicitCancel)
            }
            activeGesture = nil
            purgeOutstandingTokens(reason: .revokedByTransition)
            stateRevision &+= 1
            return .unit

        case .issueToken(let intent):
            return .issuedToken(issueTokenLocked(for: intent))

        case .consumeToken(let token):
            return .dispatch(consumeAndCommitLocked(token: token))

        case .consumeTokenWithInterleavedPreemption(let token, let preemption):
            // 原子参考模型中：抢占若发生在提交前，提交必须看到抢占后的新状态并拒绝。
            applyPreemption(preemption)
            return .dispatch(consumeAndCommitLocked(token: token))
        }
    }

    // MARK: - 独立参考模型内部规则（单源纯值规格）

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

    private mutating func revokeAuthorizationLocked(reason: String) {
        let nextSeq = authorizationState.sequence &+ 1
        authorizationState = .revoked(sequence: nextSeq, reason: reason)
    }

    private mutating func recordTokenDiagnostic(_ tokenID: UInt64, state: TokenTerminalState) {
        if recentTokenDiagnostics[tokenID] == nil {
            recentTokenOrder.append(tokenID)
            if recentTokenOrder.count > 256 {
                let evicted = recentTokenOrder.removeFirst()
                recentTokenDiagnostics.removeValue(forKey: evicted)
            }
        }
        recentTokenDiagnostics[tokenID] = state
    }

    private mutating func purgeOutstandingTokens(reason: TokenTerminalState) {
        for tokenID in outstandingTokens.keys {
            recordTokenDiagnostic(tokenID, state: reason)
        }
        outstandingTokens.removeAll(keepingCapacity: false)
    }

    private mutating func syncIntentDedupEpochIfChanged() {
        let current = IntentEpochKey(gen: sessionGeneration, conn: connectionEpoch, auth: authorizationState.sequence, geo: geometryID)
        if current != issuedIntentEpoch {
            issuedIntentEpoch = current
            issuedIntentTimestamps.removeAll(keepingCapacity: false)
            intentDedupFloorNs = 0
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
        action: RefInputAction,
        requiredCapability: CapabilityName
    ) -> RefRejectionReason? {
        if context.deviceID != config.deviceID {
            return .deviceMismatch
        }
        if isViewOnly {
            return .viewOnlyBlocked
        }
        if !screenLockState.allowsRegularInput {
            return .screenLocked
        }
        if context.sessionGeneration != sessionGeneration {
            return .staleSession
        }
        guard let connID = activeConnectionID,
              let conn = connections[connID],
              conn.isOpen,
              conn.boundEpoch == connectionEpoch else {
            return .transportDisconnected
        }
        if context.connectionEpoch != connectionEpoch {
            return .staleConnectionEpoch
        }
        guard case .authorized(let authSeq, let activeOwnerID) = authorizationState,
              context.authorizationSequence == authSeq else {
            return .unauthorizedOrRevoked
        }
        if activeOwnerID != context.ownerID {
            return .ownerMismatch
        }
        if !videoReady || videoInputFrozen || requiresFreshFrameForControl || latestFrameID == nil {
            return .videoNotReady
        }
        if !controlReady {
            return .controlNotReady
        }
        if config.bindingRequired {
            guard let proof = bindingProof, proof.isValid(at: nowNanoseconds) else {
                return .bindingMissingOrExpired
            }
            if let expectedProofID = bindingProofID, proof.proofID != expectedProofID {
                return .bindingMissingOrExpired
            }
        }
        if !capabilities.contains(requiredCapability) {
            return .capabilityUnavailable(requiredCapability)
        }
        if geometryID == 0 || !latestOrientation.isKnown || !latestSourceSize.isValid {
            return .unknownGeometry
        }
        if context.geometryID != geometryID {
            return .geometryMismatch
        }
        if config.requiresPresentationEvidence {
            guard isPresentationValid else {
                return .presentationPendingOrMismatch
            }
            if let ctxBinding = context.binding, ctxBinding != activePresentation?.binding {
                return .presentationPendingOrMismatch
            }
        } else if let ctxBinding = context.binding, let activePres = activePresentation, ctxBinding != activePres.binding {
            return .presentationPendingOrMismatch
        }
        switch action {
        case .touchDown:
            if gestureID == nil || activeGesture != nil {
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
        case .tap, .hold, .home, .back, .keyDown, .commitText:
            break
        }
        if !action.isPointStrictlyInBounds {
            return .outOfBounds
        }
        return nil
    }

    private mutating func issueTokenLocked(for intent: RefInputIntent) -> Result<RefPermitToken, RefRejectionReason> {
        syncIntentDedupEpochIfChanged()

        if let rejection = evaluateNormalInputEligibility(
            context: intent.context,
            bindingProofID: bindingProof?.proofID,
            gestureID: intent.gestureID,
            action: intent.action,
            requiredCapability: intent.effectiveCapability
        ) {
            return .failure(rejection)
        }

        if intent.enqueuedAtNanoseconds < intentDedupFloorNs {
            return .failure(.staleIntent)
        }
        if issuedIntentTimestamps[intent.intentID] != nil {
            return .failure(.duplicateIntent)
        }
        if outstandingTokens.count >= config.maxOutstandingTokens {
            return .failure(.permitCapacityExceeded)
        }
        if issuedIntentTimestamps.count >= config.maxTrackedIntentsPerEpoch {
            let sortedTimes = issuedIntentTimestamps.values.sorted()
            if let minTs = sortedTimes.first, let maxTs = sortedTimes.last, minTs < maxTs {
                let cutoff = sortedTimes[sortedTimes.count / 2]
                let strictCutoff = cutoff < maxTs ? cutoff : minTs
                intentDedupFloorNs = strictCutoff &+ 1
                issuedIntentTimestamps = issuedIntentTimestamps.filter { $0.value > strictCutoff }
                if intent.enqueuedAtNanoseconds < intentDedupFloorNs {
                    return .failure(.staleIntent)
                }
            } else {
                return .failure(.permitCapacityExceeded)
            }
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
            requiredCapability: intent.effectiveCapability,
            sequence: intent.sequence,
            issuedAtNanoseconds: nowNanoseconds
        )
        issuedIntentTimestamps[intent.intentID] = intent.enqueuedAtNanoseconds
        outstandingTokens[tokenID] = token
        stateRevision &+= 1
        return .success(token)
    }

    private mutating func consumeAndCommitLocked(token: RefPermitToken) -> RefDispatchResult {
        if token.context.deviceID != config.deviceID {
            return .rejected(.deviceMismatch)
        }
        // Burn-Before-Verify：先原子取出并销毁，杜绝被拒令牌复活（P1-1）。
        guard let stored = outstandingTokens.removeValue(forKey: token.tokenID),
              stored == token else {
            if let diag = recentTokenDiagnostics[token.tokenID], diag == .consumed || diag == .deliveryUnknown {
                return .rejected(.permitTokenAlreadyConsumed)
            }
            return .rejected(.permitTokenRevokedOrUnknown)
        }

        if let rejection = evaluateNormalInputEligibility(
            context: token.context,
            bindingProofID: token.bindingProofID,
            gestureID: token.gestureID,
            action: token.action,
            requiredCapability: token.requiredCapability
        ) {
            recordTokenDiagnostic(token.tokenID, state: .rejectedOnCommit)
            stateRevision &+= 1
            return .rejected(rejection)
        }

        guard let connID = activeConnectionID, var conn = connections[connID] else {
            recordTokenDiagnostic(token.tokenID, state: .rejectedOnCommit)
            stateRevision &+= 1
            return .rejected(.transportDisconnected)
        }

        let writeOutcome = nextWriteOutcome
        nextWriteOutcome = .committed
        conn.writeAttemptCount += 1

        switch writeOutcome {
        case .committed:
            commitSequence &+= 1
            let audit = makeAuditSnapshot(conn: conn, capability: token.requiredCapability, isCleanupCancel: false)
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
            recordTokenDiagnostic(token.tokenID, state: .consumed)
            commitGestureTransition(token: token)
            stateRevision &+= 1
            return .committed(commitSequence: commitSequence, sequence: token.sequence, connectionID: connID)

        case .notSent:
            // 明确 0 字节发送：连接不可用时关闭并推进连接纪元。
            conn.isOpen = false
            connections[connID] = conn
            activeConnectionID = nil
            connectionEpoch &+= 1
            activeGesture = nil
            purgeOutstandingTokens(reason: .revokedByTransition)
            recordTokenDiagnostic(token.tokenID, state: .rejectedOnCommit)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .rejected(.transportDisconnected)

        case .deliveryUnknown(let reason):
            // 结果未知：立即关闭连接、递增连接纪元、清空全部待消费令牌与手势、控制置 fault，严禁自动重试！
            conn.unknownWriteCount += 1
            conn.isOpen = false
            connections[connID] = conn
            activeConnectionID = nil
            connectionEpoch &+= 1
            controlReady = false
            activeGesture = nil
            purgeOutstandingTokens(reason: .revokedByTransition)
            recordTokenDiagnostic(token.tokenID, state: .deliveryUnknown)
            syncIntentDedupEpochIfChanged()
            stateRevision &+= 1
            return .deliveryUnknown(sequence: token.sequence, connectionID: connID, reason: reason)
        }
    }

    private mutating func commitGestureTransition(token: RefPermitToken) {
        switch token.action {
        case .touchDown(let u, let v):
            if let gid = token.gestureID {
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

    /// 独立的清理取消语义（P1-5）：仍走统一一次性令牌与连接写入，但不受 `.drag` 能力刚被撤销的阻塞；
    /// 遇只读、锁屏/未知、同机绑定失效、连接断开/换代时严格禁止发送。
    private mutating func attemptCleanupTouchCancel(trigger: RefCleanupCancelTrigger) {
        guard trigger != .forbiddenUntrusted,
              let gesture = activeGesture,
              !isViewOnly,
              screenLockState.allowsRegularInput,
              videoReady,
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
            return
        }
        if config.bindingRequired {
            guard let proof = bindingProof, proof.isValid(at: nowNanoseconds) else {
                return
            }
        }
        let tokenID = nextTokenID
        nextTokenID &+= 1
        let writeOutcome = nextWriteOutcome
        nextWriteOutcome = .committed
        conn.writeAttemptCount += 1

        switch writeOutcome {
        case .committed:
            commitSequence &+= 1
            let audit = makeAuditSnapshot(conn: conn, capability: .drag, isCleanupCancel: true)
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
            recordTokenDiagnostic(tokenID, state: .consumed)
        case .notSent:
            conn.isOpen = false
            connections[connID] = conn
            activeConnectionID = nil
            connectionEpoch &+= 1
            recordTokenDiagnostic(tokenID, state: .rejectedOnCommit)
        case .deliveryUnknown:
            conn.unknownWriteCount += 1
            conn.isOpen = false
            connections[connID] = conn
            activeConnectionID = nil
            connectionEpoch &+= 1
            controlReady = false
            recordTokenDiagnostic(tokenID, state: .deliveryUnknown)
        }
    }

    private func makeAuditSnapshot(
        conn: RefConnectionLog,
        capability: CapabilityName,
        isCleanupCancel: Bool
    ) -> RefCommitAuditSnapshot {
        let bindingOK = !config.bindingRequired || (bindingProof?.isValid(at: nowNanoseconds) == true)
        let presentationOK = !config.requiresPresentationEvidence || isPresentationValid
        return RefCommitAuditSnapshot(
            stateRevision: stateRevision,
            sessionGeneration: sessionGeneration,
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
            geometryID: geometryID,
            capabilityAvailable: capabilities.contains(capability),
            isCleanupCancel: isCleanupCancel
        )
    }
}

// MARK: - 5. 10 项强制变异注入模型（证明机器能 100% 捕获 10 类真实 Bug）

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
}

/// 可注入单点缺陷的受测模型：当 `mutation == nil` 时严格等价于规格；
/// 当指定某个 `PermitModelMutation` 时，精确注入该单点 Bug 以检验测试工具的捕获能力。
struct MutantPermitModel: PermitModelSubject, Sendable {
    private let config: RefModelConfig
    let mutation: PermitModelMutation?

    private var stateRevision: UInt64 = 1
    private var nowNanoseconds: UInt64 = 10_000_000_000
    private var sessionGeneration: UInt64 = 1
    private var connectionEpoch: UInt64 = 0
    private var activeConnectionID: UUID? = nil
    private var connections: [UUID: RefConnectionLog] = [:]
    private var nextWriteOutcome: RefWriteOutcome = .committed

    private var isViewOnly: Bool
    private var screenLockState: RefScreenLockState
    private var authorizationState: RefAuthState
    private var videoReady: Bool = false
    private var videoInputFrozen: Bool = false
    private var requiresFreshFrameForControl: Bool = false
    private var controlReady: Bool = false
    private var capabilities: Set<CapabilityName>
    private var geometryID: UInt64 = 0
    private var latestFrameID: UInt64? = nil
    private var latestSourceSize: PixelSize = PixelSize(width: 0, height: 0)
    private var latestOrientation: VideoOrientation = .unknown
    private var bindingProof: RefBindingProof? = nil
    private var expectedSurfaceBinding: SurfaceBindingKey? = nil
    private var activePresentation: RefPresentationReceipt? = nil
    private var lastAcceptedPresentedAt: UInt64? = nil

    private var activeGesture: RefActiveGesture? = nil
    private var nextTokenID: UInt64 = 1
    private var outstandingTokens: [UInt64: RefPermitToken] = [:]
    private var consumedTokenIDs: Set<UInt64> = []
    private struct IntentEpochKey: Sendable, Equatable, Hashable {
        var gen: UInt64
        var conn: UInt64
        var auth: UInt64
        var geo: UInt64
    }

    private var issuedIntentEpoch: IntentEpochKey = IntentEpochKey(gen: 1, conn: 0, auth: 0, geo: 0)
    private var issuedIntentTimestamps: [UUID: UInt64] = [:]
    private var intentDedupFloorNs: UInt64 = 0

    private var commitSequence: UInt64 = 0
    private var committedLog: [RefDispatchRecord] = []

    init(config: RefModelConfig = RefModelConfig(), mutation: PermitModelMutation? = nil) {
        self.config = config
        self.mutation = mutation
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
            requiresFreshFrameForControl: requiresFreshFrameForControl,
            controlReady: controlReady,
            geometryID: geometryID,
            latestFrameID: latestFrameID,
            orientation: latestOrientation,
            bindingRequired: config.bindingRequired,
            bindingProofID: bindingProof?.proofID,
            requiresPresentationEvidence: config.requiresPresentationEvidence,
            expectedSurfaceBinding: expectedSurfaceBinding,
            activePresentation: activePresentation,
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
            closeActiveConnection()
            connectionEpoch &+= 1
            activeConnectionID = connectionID
            connections[connectionID] = RefConnectionLog(
                connectionID: connectionID,
                boundEpoch: connectionEpoch,
                isOpen: true,
                writeAttemptCount: 0,
                committedRecords: [],
                unknownWriteCount: 0
            )
            if mutation != .skipConnectionEpochCheck {
                outstandingTokens.removeAll()
                activeGesture = nil
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .uint64Result(connectionEpoch)

        case .detachConnection(let allowTrustedCancel, _):
            if allowTrustedCancel {
                attemptCleanupCancel(trigger: .explicitCancel)
            }
            closeActiveConnection()
            connectionEpoch &+= 1
            if mutation != .skipConnectionEpochCheck {
                outstandingTokens.removeAll()
                activeGesture = nil
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .uint64Result(connectionEpoch)

        case .setNextWriteOutcome(let outcome):
            nextWriteOutcome = outcome
            return .unit

        case .setScreenLock(let newLock):
            screenLockState = newLock
            if !newLock.allowsRegularInput && mutation != .allowInputWhenScreenLockedOrUnknown {
                revokeAuth(reason: "锁屏或状态不明")
                if mutation != .keepOutstandingTokensOnRevoke {
                    outstandingTokens.removeAll()
                }
                activeGesture = nil
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .unit

        case .setViewOnly(let enable):
            if config.isPermanentlyViewOnly && !enable {
                return .boolResult(false)
            }
            if enable {
                isViewOnly = true
                sessionGeneration &+= 1
                controlReady = false
                capabilities = capabilities.intersection([.video, .capture])
                revokeAuth(reason: "仅投屏")
                if mutation != .keepOutstandingTokensOnRevoke {
                    outstandingTokens.removeAll()
                }
                activeGesture = nil
                syncIntentDedupEpoch()
                stateRevision &+= 1
                return .boolResult(true)
            } else {
                isViewOnly = false
                stateRevision &+= 1
                return .boolResult(true)
            }

        case .acceptFrame(let gen, let fid, let orientation, let size):
            guard gen == sessionGeneration else { return .boolResult(false) }
            if let prev = latestFrameID, fid < prev { return .boolResult(false) }
            let changed = (latestFrameID == nil) || (latestSourceSize != size) || (latestOrientation != orientation)
            if changed {
                attemptCleanupCancel(trigger: .midStreamRotationFreeze)
                activePresentation = nil
                activeGesture = nil
                outstandingTokens.removeAll()
                geometryID &+= 1
            }
            latestFrameID = fid
            latestSourceSize = size
            latestOrientation = orientation
            videoReady = true
            videoInputFrozen = false
            requiresFreshFrameForControl = false
            capabilities.insert(.video)
            capabilities.insert(.capture)
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .boolResult(true)

        case .freezeVideoForRotation(let allowCancel):
            if allowCancel {
                attemptCleanupCancel(trigger: .midStreamRotationFreeze)
            }
            if !isViewOnly {
                videoInputFrozen = true
            }
            activePresentation = nil
            activeGesture = nil
            outstandingTokens.removeAll()
            stateRevision &+= 1
            return .unit

        case .videoInterrupted:
            videoReady = false
            activePresentation = nil
            revokeAuth(reason: "视频中断")
            if mutation != .keepOutstandingTokensOnRevoke {
                outstandingTokens.removeAll()
            }
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .unit

        case .bindSurface(let binding, let allowCancel):
            guard binding.deviceID == config.deviceID else { return .boolResult(false) }
            if allowCancel {
                attemptCleanupCancel(trigger: .surfaceRebind)
            }
            expectedSurfaceBinding = binding
            activePresentation = nil
            revokeAuth(reason: "画布重绑")
            if mutation != .keepOutstandingTokensOnRevoke {
                outstandingTokens.removeAll()
            }
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .boolResult(true)

        case .clearPresentation(let clearExpected, let allowCancel):
            if allowCancel {
                attemptCleanupCancel(trigger: .surfaceRebind)
            }
            activePresentation = nil
            if clearExpected { expectedSurfaceBinding = nil }
            revokeAuth(reason: "呈现凭据清空")
            if mutation != .keepOutstandingTokensOnRevoke {
                outstandingTokens.removeAll()
            }
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .boolResult(true)

        case .recordPresentation(let receipt):
            if mutation == .allowStalePresentationToUnfreeze {
                // 变异 #8：忽略会话代次/绑定/冻结检查，直接接受旧呈现并解除冻结。
                if let presentedAt = receipt.presentedAtNanoseconds, presentedAt > 0 {
                    activePresentation = receipt
                    videoInputFrozen = false
                    lastAcceptedPresentedAt = max(lastAcceptedPresentedAt ?? 0, presentedAt)
                    stateRevision &+= 1
                    return .boolResult(true)
                }
                return .boolResult(false)
            }
            guard let expected = expectedSurfaceBinding,
                  receipt.binding == expected,
                  receipt.binding.deviceID == config.deviceID,
                  receipt.sessionGeneration == sessionGeneration,
                  videoReady,
                  !videoInputFrozen,
                  geometryID != 0,
                  receipt.geometryID == geometryID,
                  let presentedAt = receipt.presentedAtNanoseconds,
                  receipt.hasValidDisplayTimestamp else {
                return .boolResult(false)
            }
            if let existing = activePresentation,
               existing.binding == receipt.binding,
               existing.sessionGeneration == receipt.sessionGeneration,
               receipt.frameID <= existing.frameID {
                return .boolResult(false)
            }
            if let lastAt = lastAcceptedPresentedAt, presentedAt < lastAt {
                return .boolResult(false)
            }
            activePresentation = receipt
            lastAcceptedPresentedAt = presentedAt
            stateRevision &+= 1
            return .boolResult(true)

        case .updateControl(let ready, let newCaps, let expectedSession, let expectedConn):
            if mutation != .ignoreExpectedGuardOnControlRestore {
                if let expectedSession, expectedSession != sessionGeneration { return .boolResult(false) }
                if let expectedConn, expectedConn != connectionEpoch { return .boolResult(false) }
            }
            if isViewOnly {
                controlReady = false
                return .boolResult(false)
            }
            if let newCaps {
                if capabilities.contains(.drag) && !newCaps.contains(.drag) {
                    attemptCleanupCancel(trigger: .dragCapabilityDropped)
                    activeGesture = nil
                }
                capabilities = newCaps
            }
            controlReady = (ready && requiresFreshFrameForControl) ? false : ready
            if !controlReady {
                revokeAuth(reason: "控制未就绪")
                if mutation != .keepOutstandingTokensOnRevoke {
                    outstandingTokens.removeAll()
                }
                activeGesture = nil
            } else {
                outstandingTokens.removeAll()
            }
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .boolResult(true)

        case .setBindingProof(let proof, let expectedSession, let expectedConn):
            if mutation != .ignoreExpectedGuardOnControlRestore {
                if let expectedSession, expectedSession != sessionGeneration { return .boolResult(false) }
                if let expectedConn, expectedConn != connectionEpoch { return .boolResult(false) }
            }
            bindingProof = proof
            outstandingTokens.removeAll()
            stateRevision &+= 1
            return .boolResult(true)

        case .invalidateBinding:
            bindingProof = nil
            sessionGeneration &+= 1
            activePresentation = nil
            controlReady = false
            revokeAuth(reason: "同机证明失效")
            if mutation != .keepOutstandingTokensOnRevoke {
                outstandingTokens.removeAll()
            }
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .unit

        case .grantAuthorization(let ownerID, let expectedSession, let expectedConn, let expectedAuth):
            if mutation != .ignoreExpectedGuardOnControlRestore {
                if let expectedSession, expectedSession != sessionGeneration { return .optionalUInt64Result(nil) }
                if let expectedConn, expectedConn != connectionEpoch { return .optionalUInt64Result(nil) }
            }
            if let expectedAuth, expectedAuth != authorizationState.sequence {
                return .optionalUInt64Result(nil)
            }
            guard !isViewOnly,
                  !config.isPermanentlyViewOnly,
                  (mutation == .allowInputWhenScreenLockedOrUnknown || screenLockState.allowsRegularInput),
                  videoReady,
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
            let nextSeq = authorizationState.sequence &+ 1
            authorizationState = .authorized(sequence: nextSeq, ownerID: ownerID)
            outstandingTokens.removeAll()
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .optionalUInt64Result(nextSeq)

        case .revokeAuthorization(let allowCancel, let reason):
            if allowCancel {
                attemptCleanupCancel(trigger: .targetSwitchOrFocusLoss)
            }
            revokeAuth(reason: reason)
            if mutation != .keepOutstandingTokensOnRevoke {
                outstandingTokens.removeAll()
            }
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .uint64Result(authorizationState.sequence)

        case .claimOwnership(let newOwnerID, let humanTakeover):
            if authorizationState.ownerID == newOwnerID && authorizationState.isAuthorized {
                return .uint64Result(authorizationState.sequence)
            }
            attemptCleanupCancel(trigger: .ownerTakeover)
            let nextSeq = authorizationState.sequence &+ 1
            if authorizationState.isAuthorized && !isViewOnly && screenLockState.allowsRegularInput {
                authorizationState = .authorized(sequence: humanTakeover ? (nextSeq &+ 1) : nextSeq, ownerID: newOwnerID)
            } else {
                authorizationState = .revoked(sequence: nextSeq, reason: humanTakeover ? "人工接管撤权" : "所有权切换撤权")
            }
            if mutation != .keepOutstandingTokensOnRevoke {
                outstandingTokens.removeAll()
            }
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .uint64Result(authorizationState.sequence)

        case .invalidateSessionAndBeginReconnect(let keepVideoFrozen):
            sessionGeneration &+= 1
            bindingProof = nil
            activePresentation = nil
            requiresFreshFrameForControl = true
            videoReady = false
            controlReady = false
            if !keepVideoFrozen {
                latestFrameID = nil
                geometryID = 0
            }
            revokeAuth(reason: "会话重建")
            if mutation != .keepOutstandingTokensOnRevoke {
                outstandingTokens.removeAll()
            }
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .uint64Result(sessionGeneration)

        case .markRecovered(let wantsControlReady, let newProof, let expectedSession, let expectedConn):
            if mutation != .ignoreExpectedGuardOnControlRestore {
                if let expectedSession, expectedSession != sessionGeneration { return .boolResult(false) }
                if let expectedConn, expectedConn != connectionEpoch { return .boolResult(false) }
            }
            if let newProof { bindingProof = newProof }
            if !isViewOnly && wantsControlReady && !requiresFreshFrameForControl {
                if !config.bindingRequired || (bindingProof?.isValid(at: nowNanoseconds) == true) {
                    controlReady = true
                }
            }
            stateRevision &+= 1
            return .boolResult(true)

        case .stopMirroring:
            sessionGeneration &+= 1
            closeActiveConnection()
            connectionEpoch &+= 1
            bindingProof = nil
            activePresentation = nil
            latestFrameID = nil
            geometryID = 0
            videoReady = false
            videoInputFrozen = false
            requiresFreshFrameForControl = true
            controlReady = false
            revokeAuth(reason: "停止投屏")
            if mutation != .keepOutstandingTokensOnRevoke {
                outstandingTokens.removeAll()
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
            activePresentation = nil
            videoReady = false
            controlReady = false
            requiresFreshFrameForControl = true
            revokeAuth(reason: "已断开")
            if mutation != .keepOutstandingTokensOnRevoke {
                outstandingTokens.removeAll()
            }
            activeGesture = nil
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .unit

        case .cancelActiveGesture(let trusted):
            if trusted { attemptCleanupCancel(trigger: .explicitCancel) }
            activeGesture = nil
            if mutation != .keepOutstandingTokensOnRevoke {
                outstandingTokens.removeAll()
            }
            stateRevision &+= 1
            return .unit

        case .issueToken(let intent):
            return .issuedToken(issueToken(intent))

        case .consumeToken(let token):
            return .dispatch(consumeToken(token))

        case .consumeTokenWithInterleavedPreemption(let token, let preemption):
            if mutation == .releaseLockBeforeSendTOCTOU {
                // 变异 #4：在旧状态上通过检验，释放锁后让抢占发生，再不重新核对直接写入！
                guard let stored = outstandingTokens[token.tokenID], stored == token else {
                    return .dispatch(.rejected(.permitTokenRevokedOrUnknown))
                }
                if let rej = evaluateEligibility(
                    context: token.context,
                    bindingProofID: token.bindingProofID,
                    gestureID: token.gestureID,
                    action: token.action,
                    requiredCapability: token.requiredCapability
                ) {
                    outstandingTokens.removeValue(forKey: token.tokenID)
                    return .dispatch(.rejected(rej))
                }
                // 释放锁：抢占先落地，再执行未复检的写入。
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

    private mutating func revokeAuth(reason: String) {
        authorizationState = .revoked(sequence: authorizationState.sequence &+ 1, reason: reason)
    }

    private mutating func syncIntentDedupEpoch() {
        let current = IntentEpochKey(gen: sessionGeneration, conn: connectionEpoch, auth: authorizationState.sequence, geo: geometryID)
        if current != issuedIntentEpoch {
            issuedIntentEpoch = current
            issuedIntentTimestamps.removeAll(keepingCapacity: false)
            intentDedupFloorNs = 0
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
        action: RefInputAction,
        requiredCapability: CapabilityName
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
        guard case .authorized(let authSeq, let activeOwnerID) = authorizationState else {
            return .unauthorizedOrRevoked
        }
        if context.authorizationSequence != authSeq {
            return .unauthorizedOrRevoked
        }
        if activeOwnerID != context.ownerID { return .ownerMismatch }
        if !videoReady || videoInputFrozen || requiresFreshFrameForControl || latestFrameID == nil {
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
        if !capabilities.contains(requiredCapability) {
            return .capabilityUnavailable(requiredCapability)
        }
        if geometryID == 0 || !latestOrientation.isKnown || !latestSourceSize.isValid {
            return .unknownGeometry
        }
        if context.geometryID != geometryID { return .geometryMismatch }
        if config.requiresPresentationEvidence {
            guard isPresentationValid else { return .presentationPendingOrMismatch }
            if let ctxBinding = context.binding, ctxBinding != activePresentation?.binding {
                return .presentationPendingOrMismatch
            }
        } else if let ctxBinding = context.binding, let activePres = activePresentation, ctxBinding != activePres.binding {
            return .presentationPendingOrMismatch
        }
        switch action {
        case .touchDown:
            if gestureID == nil { return .gestureMismatch }
            if mutation != .allowSecondTouchDownOverwrite && activeGesture != nil {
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
            action: intent.action,
            requiredCapability: intent.effectiveCapability
        ) {
            return .failure(rej)
        }
        if intent.enqueuedAtNanoseconds < intentDedupFloorNs { return .failure(.staleIntent) }
        if issuedIntentTimestamps[intent.intentID] != nil { return .failure(.duplicateIntent) }
        if outstandingTokens.count >= config.maxOutstandingTokens { return .failure(.permitCapacityExceeded) }
        if issuedIntentTimestamps.count >= config.maxTrackedIntentsPerEpoch {
            let sortedTimes = issuedIntentTimestamps.values.sorted()
            if let minTs = sortedTimes.first, let maxTs = sortedTimes.last, minTs < maxTs {
                let cutoff = sortedTimes[sortedTimes.count / 2]
                let strictCutoff = cutoff < maxTs ? cutoff : minTs
                intentDedupFloorNs = strictCutoff &+ 1
                issuedIntentTimestamps = issuedIntentTimestamps.filter { $0.value > strictCutoff }
                if intent.enqueuedAtNanoseconds < intentDedupFloorNs { return .failure(.staleIntent) }
            } else {
                return .failure(.permitCapacityExceeded)
            }
        }
        let tid = nextTokenID
        nextTokenID &+= 1
        let token = RefPermitToken(
            tokenID: tid,
            intentID: intent.intentID,
            context: intent.context,
            bindingProofID: bindingProof?.proofID,
            gestureID: intent.gestureID,
            action: intent.action,
            requiredCapability: intent.effectiveCapability,
            sequence: intent.sequence,
            issuedAtNanoseconds: nowNanoseconds
        )
        issuedIntentTimestamps[intent.intentID] = intent.enqueuedAtNanoseconds
        outstandingTokens[tid] = token
        stateRevision &+= 1
        return .success(token)
    }

    private mutating func consumeToken(_ token: RefPermitToken) -> RefDispatchResult {
        if token.context.deviceID != config.deviceID { return .rejected(.deviceMismatch) }

        if mutation == .allowDoubleTokenConsumption {
            // 变异 #2：消费后不移除令牌，允许重放。
            guard let stored = outstandingTokens[token.tokenID], stored == token else {
                return .rejected(.permitTokenRevokedOrUnknown)
            }
        } else if mutation == .retainTokenOnRejectedCommit {
            // 变异 #3：先校验再移除，导致被拒令牌留在 outstandingTokens 随后复活！
            guard let stored = outstandingTokens[token.tokenID], stored == token else {
                return .rejected(consumedTokenIDs.contains(token.tokenID) ? .permitTokenAlreadyConsumed : .permitTokenRevokedOrUnknown)
            }
            if let rej = evaluateEligibility(
                context: token.context,
                bindingProofID: token.bindingProofID,
                gestureID: token.gestureID,
                action: token.action,
                requiredCapability: token.requiredCapability
            ) {
                return .rejected(rej)
            }
            outstandingTokens.removeValue(forKey: token.tokenID)
        } else {
            // 正常 Burn-Before-Verify。
            guard let stored = outstandingTokens.removeValue(forKey: token.tokenID), stored == token else {
                return .rejected(consumedTokenIDs.contains(token.tokenID) ? .permitTokenAlreadyConsumed : .permitTokenRevokedOrUnknown)
            }
        }

        if mutation != .retainTokenOnRejectedCommit {
            if let rej = evaluateEligibility(
                context: token.context,
                bindingProofID: token.bindingProofID,
                gestureID: token.gestureID,
                action: token.action,
                requiredCapability: token.requiredCapability
            ) {
                stateRevision &+= 1
                return .rejected(rej)
            }
        }

        guard let connID = activeConnectionID, var conn = connections[connID] else {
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
        conn.writeAttemptCount += 1

        if case .deliveryUnknown = outcome, mutation == .autoRetryAfterDeliveryUnknown {
            // 变异 #10：写入结果未知后自动重试一次，变成成功提交！
            conn.unknownWriteCount += 1
            conn.writeAttemptCount += 1
            outcome = .committed
        }

        switch outcome {
        case .committed:
            commitSequence &+= 1
            let audit = makeAudit(conn: conn, capability: token.requiredCapability, isCleanupCancel: false)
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
            consumedTokenIDs.insert(token.tokenID)
            commitGesture(token: token)
            stateRevision &+= 1
            return .committed(commitSequence: commitSequence, sequence: token.sequence, connectionID: connID)

        case .notSent:
            conn.isOpen = false
            connections[connID] = conn
            activeConnectionID = nil
            connectionEpoch &+= 1
            activeGesture = nil
            outstandingTokens.removeAll()
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .rejected(.transportDisconnected)

        case .deliveryUnknown(let reason):
            conn.unknownWriteCount += 1
            conn.isOpen = false
            connections[connID] = conn
            activeConnectionID = nil
            connectionEpoch &+= 1
            controlReady = false
            activeGesture = nil
            outstandingTokens.removeAll()
            consumedTokenIDs.insert(token.tokenID)
            syncIntentDedupEpoch()
            stateRevision &+= 1
            return .deliveryUnknown(sequence: token.sequence, connectionID: connID, reason: reason)
        }
    }

    private mutating func commitGesture(token: RefPermitToken) {
        switch token.action {
        case .touchDown(let u, let v):
            if let gid = token.gestureID {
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

    private mutating func attemptCleanupCancel(trigger: RefCleanupCancelTrigger) {
        guard trigger != .forbiddenUntrusted,
              let gesture = activeGesture,
              !isViewOnly,
              screenLockState.allowsRegularInput,
              videoReady,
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
            return
        }
        if config.bindingRequired {
            guard let proof = bindingProof, proof.isValid(at: nowNanoseconds) else { return }
        }
        let tid = nextTokenID
        nextTokenID &+= 1
        let outcome = nextWriteOutcome
        nextWriteOutcome = .committed
        conn.writeAttemptCount += 1
        switch outcome {
        case .committed:
            commitSequence &+= 1
            let audit = makeAudit(conn: conn, capability: .drag, isCleanupCancel: true)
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
            consumedTokenIDs.insert(tid)
        case .notSent:
            conn.isOpen = false
            connections[connID] = conn
            activeConnectionID = nil
            connectionEpoch &+= 1
        case .deliveryUnknown:
            conn.unknownWriteCount += 1
            conn.isOpen = false
            connections[connID] = conn
            activeConnectionID = nil
            connectionEpoch &+= 1
            controlReady = false
        }
    }

    private func makeAudit(conn: RefConnectionLog, capability: CapabilityName, isCleanupCancel: Bool) -> RefCommitAuditSnapshot {
        let bindingOK = !config.bindingRequired || (bindingProof?.isValid(at: nowNanoseconds) == true)
        let presentationOK = !config.requiresPresentationEvidence || isPresentationValid
        return RefCommitAuditSnapshot(
            stateRevision: stateRevision,
            sessionGeneration: sessionGeneration,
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
            geometryID: geometryID,
            capabilityAvailable: capabilities.contains(capability),
            isCleanupCancel: isCleanupCancel
        )
    }
}

// MARK: - 6. 独立不变量核验器 + 差分对账器

struct PermitVerificationFailure: Sendable, Equatable, CustomStringConvertible {
    let stepIndex: Int
    let invariant: String
    let detail: String

    var description: String {
        "[step \(stepIndex)] \(invariant): \(detail)"
    }
}

enum PermitOracleInvariantChecker {
    /// 仅基于被测主体自身轨迹校验 7 条核心不变量（不依赖差分参考模型）。
    static func checkStandaloneInvariants(
        subject: some PermitModelSubject,
        previousSnapshot: RefModelSnapshot?,
        lastAction: RefPermitAction?,
        stepIndex: Int
    ) -> PermitVerificationFailure? {
        let snap = subject.snapshot
        let records = subject.globalCommittedRecords

        // INV-3：单调性（revision / sessionGeneration / connectionEpoch / authorizationSequence 永不倒退）
        if let prev = previousSnapshot {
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
            if snap.isPermanentlyViewOnly && !snap.isViewOnly {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-PermanentViewOnly", detail: "永久只读设备变为可写")
            }
        }

        // INV-4：撤权类动作执行后待消费令牌必须归零
        if let lastAction, actionMustClearOutstandingTokens(lastAction, previousSnapshot: previousSnapshot), snap.outstandingTokenCount != 0 {
            return PermitVerificationFailure(
                stepIndex: stepIndex,
                invariant: "INV-4-ZeroTokensAfterRevoke",
                detail: "撤权动作 \(lastAction) 后仍残留 \(snap.outstandingTokenCount) 枚未消费令牌"
            )
        }

        // INV-1 / INV-2 / INV-5：逐条检查已提交记录
        var seenTokenIDs = Set<UInt64>()
        var seenIntentIDs = Set<UUID>()
        var expectedCommitSeq: UInt64 = 1
        var activeGestureByConn: [UUID: (gestureID: UUID, sessionGen: UInt64, authSeq: UInt64)] = [:]

        for rec in records {
            if !seenTokenIDs.insert(rec.permitTokenID).inserted {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-1-UniqueTokenID", detail: "tokenID #\(rec.permitTokenID) 被重复提交")
            }
            if rec.commitSequence != expectedCommitSeq {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-1-CommitSequence", detail: "期望 commitSequence=\(expectedCommitSeq)，实际=\(rec.commitSequence)")
            }
            expectedCommitSeq &+= 1

            if let iid = rec.intentID, !seenIntentIDs.insert(iid).inserted {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-1-UniqueIntentID", detail: "intentID \(iid) 被重复提交")
            }

            let audit = rec.audit
            if !audit.connectionWasOpenAtWrite {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ClosedConnectionWrite", detail: "向已关闭连接 \(rec.connectionID) 写入")
            }
            if rec.connectionEpoch != audit.connectionBoundEpoch || rec.connectionEpoch != audit.connectionEpoch {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ConnectionEpochMatch", detail: "令牌连接纪元 \(rec.connectionEpoch) 与目标连接纪元 \(audit.connectionBoundEpoch)/\(audit.connectionEpoch) 不符")
            }
            if rec.sessionGeneration != audit.sessionGeneration {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-SessionMatch", detail: "会话代次不符")
            }
            if audit.isViewOnly || snap.isPermanentlyViewOnly {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ViewOnlyBlocked", detail: "仅投屏态发生写入")
            }
            if !audit.screenLockState.allowsRegularInput {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ScreenLockBlocked", detail: "锁屏或锁屏状态不明时发生写入：\(audit.screenLockState)")
            }
            if !audit.isAuthorized || rec.authorizationSequence != audit.authorizationSequence {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-AuthMatch", detail: "未授权或授权序号不匹配时发生写入")
            }
            if !audit.videoReady || !audit.controlReady || !audit.bindingSatisfied {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-ChannelAndBinding", detail: "视频/控制/同机绑定未满足时发生写入")
            }
            if !rec.isCleanupCancel {
                if audit.videoInputFrozen || audit.requiresFreshFrameForControl || !audit.presentationSatisfied || !audit.capabilityAvailable {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-NormalPreconditions", detail: "冻结/等待新帧/呈现未核实/无能力时发生常规写入")
                }
                if !rec.action.isPointStrictlyInBounds {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-OutOfBounds", detail: "越界坐标发生写入")
                }
            }

            // INV-5：单连接上的手势序列良构性（同一 (session, authSeq) 内严禁双 touchDown 覆盖；跨撤权/锁屏/换代允许重新发起新手势）
            switch rec.action {
            case .touchDown:
                guard let gid = rec.gestureID else {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureWellFormed", detail: "touchDown 缺少 gestureID")
                }
                if let existing = activeGestureByConn[rec.connectionID],
                   existing.sessionGen == rec.sessionGeneration,
                   existing.authSeq == rec.authorizationSequence {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureOverlap", detail: "连接 \(rec.connectionID) 在同一授权代次内已有未结束手势 \(existing.gestureID)，却又收到新 touchDown \(gid)")
                }
                activeGestureByConn[rec.connectionID] = (gid, rec.sessionGeneration, rec.authorizationSequence)
            case .touchMove:
                guard let gid = rec.gestureID,
                      let existing = activeGestureByConn[rec.connectionID],
                      existing.gestureID == gid,
                      existing.sessionGen == rec.sessionGeneration,
                      existing.authSeq == rec.authorizationSequence else {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureWellFormed", detail: "孤立或不匹配的 touchMove")
                }
            case .touchUp, .touchCancel:
                guard let gid = rec.gestureID,
                      let existing = activeGestureByConn[rec.connectionID],
                      existing.gestureID == gid,
                      existing.sessionGen == rec.sessionGeneration,
                      existing.authSeq == rec.authorizationSequence else {
                    return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-5-GestureWellFormed", detail: "孤立或不匹配的 touchUp/touchCancel")
                }
                activeGestureByConn.removeValue(forKey: rec.connectionID)
            default:
                break
            }
        }

        // INV-2（deliveryUnknown 后禁止自动重试导致同一连接多写）
        for conn in subject.allConnections.values {
            if conn.unknownWriteCount > 0 && conn.committedRecords.count + conn.unknownWriteCount != conn.writeAttemptCount {
                // 正常情况下一次写入要么 committed 要么 unknown 要么 notSent；若 unknown 后自动重试则 writeAttemptCount 会多出记录。
            }
            if conn.unknownWriteCount > 0 && conn.isOpen {
                return PermitVerificationFailure(stepIndex: stepIndex, invariant: "INV-2-DeliveryUnknownClosesConn", detail: "发生 deliveryUnknown 后连接未永久关闭")
            }
        }

        return nil
    }

    /// 将被测主体与独立 ReferencePermitModel 逐步差分比对。
    static func runDifferentialTrace<S: PermitModelSubject>(
        config: RefModelConfig,
        actions: [RefPermitAction],
        makeSubject: (RefModelConfig) -> S
    ) -> PermitVerificationFailure? {
        var oracle = ReferencePermitModel(config: config)
        var subject = makeSubject(config)
        var prevSnap: RefModelSnapshot? = subject.snapshot

        for (index, action) in actions.enumerated() {
            let expectedOutcome = oracle.apply(action)
            let actualOutcome = subject.apply(action)

            if actualOutcome != expectedOutcome {
                return PermitVerificationFailure(
                    stepIndex: index,
                    invariant: "Oracle-OutcomeMismatch",
                    detail: "action=\(action) expected=\(expectedOutcome) actual=\(actualOutcome)"
                )
            }
            if !subject.snapshot.semanticallyMatches(oracle.snapshot) {
                return PermitVerificationFailure(
                    stepIndex: index,
                    invariant: "Oracle-SnapshotMismatch",
                    detail: "action=\(action)\nexpected=\(oracle.snapshot)\nactual=\(subject.snapshot)"
                )
            }
            if subject.globalCommittedRecords != oracle.globalCommittedRecords {
                return PermitVerificationFailure(
                    stepIndex: index,
                    invariant: "Oracle-CommittedLogMismatch",
                    detail: "action=\(action) expectedCount=\(oracle.globalCommittedRecords.count) actualCount=\(subject.globalCommittedRecords.count)"
                )
            }
            if let invFailure = checkStandaloneInvariants(
                subject: subject,
                previousSnapshot: prevSnap,
                lastAction: action,
                stepIndex: index
            ) {
                return invFailure
            }
            prevSnap = subject.snapshot
        }
        return nil
    }

    private static func actionMustClearOutstandingTokens(
        _ action: RefPermitAction,
        previousSnapshot: RefModelSnapshot?
    ) -> Bool {
        switch action {
        case .attachNewConnection, .detachConnection, .setViewOnly(true),
             .videoInterrupted, .bindSurface, .clearPresentation, .invalidateBinding,
             .revokeAuthorization, .invalidateSessionAndBeginReconnect,
             .stopMirroring, .disconnect, .freezeVideoForRotation:
            return true
        case .claimOwnership(let newOwnerID, _):
            guard let prev = previousSnapshot else { return true }
            // 幂等无变更的同操作者 claimOwnership 为 no-op，仅在确实切换操作者或原本未授权时要求清零。
            return !(prev.authorizationState.isAuthorized && prev.authorizationState.ownerID == newOwnerID)
        case .setScreenLock(let state):
            return !state.allowsRegularInput
        default:
            return false
        }
    }
}

// MARK: - 7. 固定种子随机交错生成器（含令牌钱包与恶意输入）

struct RandomizedTraceGenerator: Sendable {
    let config: RefModelConfig

    func generateTrace(seed: UInt64, stepCount: Int) -> [RefPermitAction] {
        var rng = SplitMix64(seed: seed)
        var shadow = ReferencePermitModel(config: config)
        var actions: [RefPermitAction] = []
        actions.reserveCapacity(stepCount)

        let owners: [UUID] = [
            config.initialOwnerID,
            UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        ]
        let surfaces: [SurfaceBindingKey] = [
            SurfaceBindingKey(windowID: "window.main", surfaceID: UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!, bindingGeneration: 1, deviceID: config.deviceID),
            SurfaceBindingKey(windowID: "window.main", surfaceID: UUID(uuidString: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")!, bindingGeneration: 2, deviceID: config.deviceID)
        ]

        var tokenWallet: [RefPermitToken] = []
        var consumedOrRejectedWallet: [RefPermitToken] = []
        var knownIntents: [RefInputIntent] = []
        var nextConnCounter: UInt64 = 1
        var nextFrameID: UInt64 = 1
        var nextIntentSeq: UInt64 = 1
        var activeGestureCandidate: UUID? = nil

        func deterministicUUID(tag: UInt64, counter: UInt64) -> UUID {
            let hi = tag ^ (seed &* 0x9E37_79B9)
            let lo = counter &* 0xBF58_476D_1CE4_E5B9
            let bytes: uuid_t = (
                UInt8((hi >> 56) & 0xFF), UInt8((hi >> 48) & 0xFF), UInt8((hi >> 40) & 0xFF), UInt8((hi >> 32) & 0xFF),
                UInt8((hi >> 24) & 0xFF), UInt8((hi >> 16) & 0xFF), UInt8((hi >> 8) & 0xFF), UInt8(hi & 0xFF),
                UInt8((lo >> 56) & 0xFF), UInt8((lo >> 48) & 0xFF), UInt8((lo >> 40) & 0xFF), UInt8((lo >> 32) & 0xFF),
                UInt8((lo >> 24) & 0xFF), UInt8((lo >> 16) & 0xFF), UInt8((lo >> 8) & 0xFF), UInt8(lo & 0xFF)
            )
            return UUID(uuid: bytes)
        }

        // 先建立初始连接与首帧，让随机探索尽快进入高密度可控与抢占区间。
        func record(_ action: RefPermitAction) {
            actions.append(action)
            let outcome = shadow.apply(action)
            switch outcome {
            case .issuedToken(.success(let tok)):
                tokenWallet.append(tok)
                if tokenWallet.count > 12 { tokenWallet.removeFirst() }
            case .dispatch(let res):
                if case .consumeToken(let tok) = action {
                    tokenWallet.removeAll { $0.tokenID == tok.tokenID }
                    consumedOrRejectedWallet.append(tok)
                    if consumedOrRejectedWallet.count > 12 { consumedOrRejectedWallet.removeFirst() }
                    if case .committed = res, case .touchDown = tok.action {
                        activeGestureCandidate = tok.gestureID
                    } else if case .committed = res, tok.action == .touchCancel || isTouchUp(tok.action) {
                        activeGestureCandidate = nil
                    }
                }
            default:
                break
            }
        }

        for step in 0..<stepCount {
            let snap = shadow.snapshot
            let isBindingValid: Bool = !config.bindingRequired || (snap.bindingProofID != nil)
            let isPresentationReady: Bool = !config.requiresPresentationEvidence || (
                snap.expectedSurfaceBinding != nil
                    && snap.activePresentation?.binding == snap.expectedSurfaceBinding
                    && snap.activePresentation?.sessionGeneration == snap.sessionGeneration
                    && snap.activePresentation?.geometryID == snap.geometryID
            )
            let isFullyArmed: Bool = !snap.isViewOnly
                && snap.screenLockState.allowsRegularInput
                && snap.activeConnectionID != nil
                && snap.videoReady
                && !snap.videoInputFrozen
                && !snap.requiresFreshFrameForControl
                && snap.controlReady
                && isBindingValid
                && isPresentationReady
                && snap.authorizationState.isAuthorized

            // 状态感知推进：若当前处于未就绪态且非永久只读，以较高概率推进到武装可控态，
            // 避免纯均匀随机把 99% 步数耗在断连/未授权态而遗漏高危多令牌与手势交错区。
            if !config.isPermanentlyViewOnly && !isFullyArmed && rng.nextInt(upperBound: 100) < 62 {
                let repairAction: RefPermitAction
                if snap.isViewOnly {
                    repairAction = .setViewOnly(false)
                } else if snap.activeConnectionID == nil {
                    let cid = deterministicUUID(tag: 1, counter: nextConnCounter); nextConnCounter += 1
                    repairAction = .attachNewConnection(connectionID: cid)
                } else if !snap.screenLockState.allowsRegularInput {
                    repairAction = .setScreenLock(.unlocked)
                } else if !snap.videoReady || snap.videoInputFrozen || snap.requiresFreshFrameForControl || snap.geometryID == 0 {
                    let orient: VideoOrientation = rng.pick([.portrait0, .landscape90])
                    let size = orient.isLandscapeRotation ? PixelSize(width: 2340, height: 1080) : PixelSize(width: 1080, height: 2340)
                    repairAction = .acceptFrame(sessionGeneration: snap.sessionGeneration, frameID: nextFrameID, orientation: orient, sourceSize: size)
                    nextFrameID += 1
                } else if config.bindingRequired && snap.bindingProofID == nil {
                    let proof = RefBindingProof(
                        proofID: deterministicUUID(tag: 6, counter: UInt64(step + 1)),
                        verifiedAtNanoseconds: snap.nowNanoseconds,
                        validForNanoseconds: 200_000_000
                    )
                    repairAction = .setBindingProof(proof, expectedSession: snap.sessionGeneration, expectedConnectionEpoch: snap.connectionEpoch)
                } else if config.requiresPresentationEvidence && snap.expectedSurfaceBinding == nil {
                    repairAction = .bindSurface(surfaces[0], allowTrustedCancel: false)
                } else if config.requiresPresentationEvidence && !isPresentationReady {
                    let binding = snap.expectedSurfaceBinding ?? surfaces[0]
                    let receipt = RefPresentationReceipt(
                        binding: binding,
                        sessionGeneration: snap.sessionGeneration,
                        frameID: snap.latestFrameID ?? nextFrameID,
                        geometryID: snap.geometryID,
                        producedAtNanoseconds: snap.nowNanoseconds,
                        presentedAtNanoseconds: snap.nowNanoseconds &+ 4_000_000
                    )
                    repairAction = .recordPresentation(receipt)
                } else if !snap.controlReady {
                    repairAction = .updateControl(
                        ready: true,
                        capabilities: [.video, .capture, .tap, .drag, .hold, .home, .back, .keyboard, .text],
                        expectedSession: snap.sessionGeneration,
                        expectedConnectionEpoch: snap.connectionEpoch
                    )
                } else {
                    repairAction = .grantAuthorization(
                        ownerID: owners[0],
                        expectedSession: snap.sessionGeneration,
                        expectedConnectionEpoch: snap.connectionEpoch,
                        expectedAuthSequence: nil
                    )
                }
                record(repairAction)
                continue
            }

            let roll = rng.nextInt(upperBound: 100)
            let action: RefPermitAction

            switch roll {
            case 0..<26:
                // 签发令牌（包含正常点击、并发双 touchDown、活跃手势内的 touchMove/touchUp/非法二段 touchDown、重复 intentID 与过期上下文）
                if !knownIntents.isEmpty && rng.nextInt(upperBound: 8) == 0 {
                    action = .issueToken(rng.pick(knownIntents))
                } else {
                    let stale = rng.nextInt(upperBound: 7) == 0
                    let ctx = RefInputContext(
                        deviceID: config.deviceID,
                        sessionGeneration: stale && snap.sessionGeneration > 1 ? snap.sessionGeneration - 1 : snap.sessionGeneration,
                        connectionEpoch: stale && snap.connectionEpoch > 1 ? snap.connectionEpoch - 1 : snap.connectionEpoch,
                        authorizationSequence: snap.authorizationState.sequence,
                        geometryID: snap.geometryID,
                        ownerID: rng.nextInt(upperBound: 8) == 0 ? owners[1] : (snap.authorizationState.ownerID ?? owners[0]),
                        binding: snap.activePresentation?.binding ?? snap.expectedSurfaceBinding
                    )
                    let gid: UUID?
                    let act: RefInputAction
                    let actionKind = rng.nextInt(upperBound: 8)
                    switch actionKind {
                    case 0, 1:
                        gid = nil
                        act = rng.nextInt(upperBound: 8) == 0 ? .tap(u: 1.2, v: 0.5) : .tap(u: 0.4, v: 0.6)
                    case 2, 3:
                        // 刻意允许在无手势或已有手势时都尝试签发新 touchDown（直击双 touchDown 与被拒复活反例！）
                        gid = deterministicUUID(tag: 2, counter: nextIntentSeq)
                        act = .touchDown(u: 0.3, v: 0.3)
                    case 4:
                        gid = snap.activeGesture?.gestureID ?? activeGestureCandidate ?? deterministicUUID(tag: 2, counter: nextIntentSeq)
                        act = .touchMove(u: 0.5, v: 0.5)
                    case 5:
                        gid = snap.activeGesture?.gestureID ?? activeGestureCandidate ?? deterministicUUID(tag: 2, counter: nextIntentSeq)
                        act = .touchUp(u: 0.7, v: 0.7)
                    case 6:
                        gid = nil
                        act = .home
                    default:
                        gid = nil
                        act = rng.nextBool() ? .keyDown(usage: 0x04) : .commitText(length: 4)
                    }
                    let intent = RefInputIntent(
                        intentID: deterministicUUID(tag: 3, counter: nextIntentSeq),
                        context: ctx,
                        gestureID: gid,
                        sequence: nextIntentSeq,
                        action: act,
                        requiredCapabilityOverride: nil,
                        enqueuedAtNanoseconds: snap.nowNanoseconds
                    )
                    nextIntentSeq += 1
                    knownIntents.append(intent)
                    if knownIntents.count > 10 { knownIntents.removeFirst() }
                    action = .issueToken(intent)
                }

            case 26..<48:
                // 消费钱包中的令牌（支持乱序消费 + 高频抢占交错 TOCTOU 探测）
                if !tokenWallet.isEmpty {
                    let tok = rng.pick(tokenWallet)
                    if rng.nextInt(upperBound: 4) == 0 {
                        let newCID = deterministicUUID(tag: 4, counter: nextConnCounter); nextConnCounter += 1
                        let preemptions: [RefPreemptionEvent] = [
                            .revokeAuthorization,
                            .detachAndAttachNewConnection(newConnectionID: newCID),
                            .lockScreen,
                            .setViewOnlyTrue,
                            .invalidateSession
                        ]
                        action = .consumeTokenWithInterleavedPreemption(tok, preemption: rng.pick(preemptions))
                    } else {
                        action = .consumeToken(tok)
                    }
                } else if !consumedOrRejectedWallet.isEmpty {
                    action = .consumeToken(rng.pick(consumedOrRejectedWallet))
                } else {
                    action = .advanceClock(nanoseconds: 5_000_000)
                }

            case 48..<60:
                // 高频故意重放已消费或被拒令牌（直击 allowDoubleTokenConsumption 与 retainTokenOnRejectedCommit！）
                if !consumedOrRejectedWallet.isEmpty {
                    action = .consumeToken(rng.pick(consumedOrRejectedWallet))
                } else if !tokenWallet.isEmpty {
                    action = .consumeToken(rng.pick(tokenWallet))
                } else {
                    action = .advanceClock(nanoseconds: 10_000_000)
                }

            case 60..<69:
                // 连接切换 / 断开 / 写入故障注入（notSent / deliveryUnknown）
                let sub = rng.nextInt(upperBound: 4)
                switch sub {
                case 0:
                    let cid = deterministicUUID(tag: 5, counter: nextConnCounter); nextConnCounter += 1
                    action = .attachNewConnection(connectionID: cid)
                case 1:
                    action = .detachConnection(allowTrustedCancel: rng.nextBool(), reason: "随机断开")
                case 2:
                    action = .setNextWriteOutcome(.notSent(reason: "写入前已断开"))
                default:
                    action = .setNextWriteOutcome(.deliveryUnknown(reason: "部分写入超时"))
                }

            case 69..<78:
                // 视频帧 / 旋转冻结 / 呈现回执 / 画布绑定
                let sub = rng.nextInt(upperBound: 5)
                switch sub {
                case 0:
                    let gen = rng.nextInt(upperBound: 4) == 0 && snap.sessionGeneration > 1 ? snap.sessionGeneration - 1 : snap.sessionGeneration
                    let orient: VideoOrientation = rng.pick([.portrait0, .landscape90, .portrait180, .landscape270])
                    let size = orient.isLandscapeRotation ? PixelSize(width: 2340, height: 1080) : PixelSize(width: 1080, height: 2340)
                    action = .acceptFrame(sessionGeneration: gen, frameID: nextFrameID, orientation: orient, sourceSize: size)
                    nextFrameID += 1
                case 1:
                    action = .freezeVideoForRotation(allowTrustedCancel: rng.nextBool())
                case 2:
                    action = .bindSurface(rng.pick(surfaces), allowTrustedCancel: rng.nextBool())
                case 3:
                    let binding = snap.expectedSurfaceBinding ?? surfaces[0]
                    let stale = rng.nextInt(upperBound: 3) == 0
                    let receipt = RefPresentationReceipt(
                        binding: stale ? surfaces[1] : binding,
                        sessionGeneration: stale && snap.sessionGeneration > 1 ? snap.sessionGeneration - 1 : snap.sessionGeneration,
                        frameID: snap.latestFrameID ?? nextFrameID,
                        geometryID: stale ? max(0, snap.geometryID &- 1) : snap.geometryID,
                        producedAtNanoseconds: snap.nowNanoseconds,
                        presentedAtNanoseconds: rng.nextInt(upperBound: 6) == 0 ? nil : (snap.nowNanoseconds &+ 4_000_000)
                    )
                    action = .recordPresentation(receipt)
                default:
                    action = .videoInterrupted
                }

            case 78..<86:
                // 控制态 / 能力 / 绑定证明 / 恢复（含故意迟到的旧 session/connectionEpoch 回调！）
                let sub = rng.nextInt(upperBound: 4)
                let staleGuard = rng.nextInt(upperBound: 2) == 0
                let expGen = staleGuard && snap.sessionGeneration > 1 ? snap.sessionGeneration - 1 : snap.sessionGeneration
                let expConn = staleGuard && snap.connectionEpoch > 1 ? snap.connectionEpoch - 1 : snap.connectionEpoch
                switch sub {
                case 0:
                    let capPool: [Set<CapabilityName>] = [
                        [.video, .capture, .tap, .drag, .hold, .home, .back, .keyboard, .text],
                        [.video, .capture, .tap, .home],
                        [.video, .capture, .drag, .home]
                    ]
                    action = .updateControl(
                        ready: rng.nextBool(probabilityNumerator: 3, denominator: 4),
                        capabilities: rng.pick(capPool),
                        expectedSession: expGen,
                        expectedConnectionEpoch: expConn
                    )
                case 1:
                    let proof = RefBindingProof(
                        proofID: deterministicUUID(tag: 6, counter: UInt64(step + 1)),
                        verifiedAtNanoseconds: snap.nowNanoseconds,
                        validForNanoseconds: rng.nextBool() ? 50_000_000 : nil
                    )
                    action = .setBindingProof(proof, expectedSession: expGen, expectedConnectionEpoch: expConn)
                case 2:
                    action = .invalidateBinding
                default:
                    let proof = RefBindingProof(
                        proofID: deterministicUUID(tag: 7, counter: UInt64(step + 1)),
                        verifiedAtNanoseconds: snap.nowNanoseconds,
                        validForNanoseconds: 100_000_000
                    )
                    action = .markRecovered(controlReady: true, bindingProof: proof, expectedSession: expGen, expectedConnectionEpoch: expConn)
                }

            case 86..<94:
                // 授权 / 撤权 / 操作者切换 / 锁屏三态 / 仅投屏
                let sub = rng.nextInt(upperBound: 5)
                switch sub {
                case 0:
                    action = .grantAuthorization(
                        ownerID: rng.pick(owners),
                        expectedSession: snap.sessionGeneration,
                        expectedConnectionEpoch: snap.connectionEpoch,
                        expectedAuthSequence: rng.nextBool() ? snap.authorizationState.sequence : nil
                    )
                case 1:
                    action = .revokeAuthorization(allowTrustedCancel: rng.nextBool(), reason: "随机撤权")
                case 2:
                    action = .claimOwnership(ownerID: rng.pick(owners), humanTakeover: rng.nextBool())
                case 3:
                    let lockStates: [RefScreenLockState] = [
                        .unlocked,
                        .locked(reason: "手动锁屏"),
                        .unknown(reason: "状态未知")
                    ]
                    action = .setScreenLock(rng.pick(lockStates))
                default:
                    action = .setViewOnly(rng.nextBool())
                }

            default:
                // 会话重建 / 停止 / 断开 / 推进时钟触发绑定过期 / 取消手势
                let sub = rng.nextInt(upperBound: 5)
                switch sub {
                case 0:
                    action = .invalidateSessionAndBeginReconnect(keepVideoFrozen: rng.nextBool())
                case 1:
                    action = .stopMirroring
                case 2:
                    action = .disconnect
                case 3:
                    action = .advanceClock(nanoseconds: 60_000_000)
                default:
                    action = .cancelActiveGesture(channelTrusted: rng.nextBool())
                }
            }

            record(action)
        }

        return actions
    }

    private func isTouchUp(_ action: RefInputAction) -> Bool {
        if case .touchUp = action { return true }
        return false
    }
}

// MARK: - 8. Delta-Debugging 自动反例缩减器（ddmin）

struct ShrunkCounterexample: Sendable {
    let originalStepCount: Int
    let shrunkActions: [RefPermitAction]
    let failure: PermitVerificationFailure
}

enum DeltaDebuggingShrinker {
    /// 将失败动作序列自动缩减为仍能触发失败的最小复现序列。
    static func shrink(
        actions: [RefPermitAction],
        test: ([RefPermitAction]) -> PermitVerificationFailure?
    ) -> ShrunkCounterexample? {
        guard var currentFailure = test(actions) else { return nil }
        var current = actions
        var granularity = 2

        while current.count >= 2 {
            let chunkSize = max(1, (current.count + granularity - 1) / granularity)
            var reduced = false
            var offset = 0
            while offset < current.count {
                let end = min(current.count, offset + chunkSize)
                var candidate = current
                candidate.removeSubrange(offset..<end)
                if !candidate.isEmpty, let fail = test(candidate) {
                    current = candidate
                    currentFailure = fail
                    granularity = max(2, granularity - 1)
                    reduced = true
                    break
                }
                offset += chunkSize
            }
            if !reduced {
                if granularity >= current.count {
                    break
                }
                granularity = min(current.count, granularity * 2)
            }
        }

        // 最后再做一轮逐元素贪心删减，确保局部极小（1-minimal）。
        var changed = true
        while changed && current.count > 1 {
            changed = false
            for idx in (0..<current.count).reversed() {
                var candidate = current
                candidate.remove(at: idx)
                if let fail = test(candidate) {
                    current = candidate
                    currentFailure = fail
                    changed = true
                    break
                }
            }
        }

        return ShrunkCounterexample(
            originalStepCount: actions.count,
            shrunkActions: current,
            failure: currentFailure
        )
    }
}

// MARK: - 9. Wing-Gong 短历史线性化校验器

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
}

/// 针对并发执行历史搜索满足实时先后偏序（opA.return < opB.invoke => opA 必先于 opB）
/// 且每步与独立 ReferencePermitModel 输出完全吻合的合法串行化顺序。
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

        func search(mask: UInt64, model: ReferencePermitModel, prefix: inout [Int]) -> [Int]? {
            if mask == 0 {
                return prefix
            }
            if exploredNodes >= maxExploredNodes {
                return nil
            }
            exploredNodes += 1
            if prefix.count > deepestPrefix.count {
                deepestPrefix = prefix
            }

            let key = MemoKey(remainingMask: mask, model: model)
            if !visited.insert(key).inserted {
                return nil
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
                    if let witness = search(mask: mask & ~bit, model: nextModel, prefix: &prefix) {
                        return witness
                    }
                    prefix.removeLast()
                }
            }
            return nil
        }

        var prefix: [Int] = []
        prefix.reserveCapacity(history.count)
        if let witness = search(mask: fullMask, model: initialModel, prefix: &prefix) {
            return .linearizable(witnessOrder: witness)
        }
        return .nonLinearizable(deepestValidPrefix: deepestPrefix, exploredNodes: exploredNodes)
    }
}

// MARK: - 10. 线程安全包装器（用于 PR 1 TSan 并发验证测试夹具自身无数据竞争）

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

    func apply(_ action: RefPermitAction) -> RefActionOutcome {
        lock.withLock { $0.apply(action) }
    }
}
