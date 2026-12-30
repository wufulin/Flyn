import CoreGraphics
import DeviceCore
import Foundation
import Testing
import os

// MARK: - 1. 真实 DevicePermitStateMachine 的 PermitModelSubject 适配器（零特判、零绕过）

/// 不可重绑定的测试记录控制连接：完整记录每次真实 `write(_:capability:)` 尝试与权威临界区瞬时审计快照，
/// 供 PR 1 的独立不变量检查器（INV-1 ~ INV-7）与差分预言机直接检验真实生产内核。
private final class RecordingControlConnection: ControlConnection, @unchecked Sendable {
    struct State {
        var open: Bool = true
        var writeAttempts: [RefWriteAttempt] = []
        var committedRecords: [RefDispatchRecord] = []
    }

    let connectionID: UUID
    let boundEpochBox: OSAllocatedUnfairLock<UInt64>
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let sharedNextWriteOutcome: OSAllocatedUnfairLock<ControlWriteOutcome>
    private let onCommitted: @Sendable (RefDispatchRecord) -> Void

    init(
        connectionID: UUID,
        sharedNextWriteOutcome: OSAllocatedUnfairLock<ControlWriteOutcome>,
        onCommitted: @escaping @Sendable (RefDispatchRecord) -> Void
    ) {
        self.connectionID = connectionID
        self.boundEpochBox = OSAllocatedUnfairLock(initialState: 0)
        self.sharedNextWriteOutcome = sharedNextWriteOutcome
        self.onCommitted = onCommitted
    }

    var isOpen: Bool {
        lock.withLock { $0.open }
    }

    func setBoundEpoch(_ epoch: UInt64) {
        boundEpochBox.withLock { $0 = epoch }
    }

    func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome {
        guard capability.authorizeSingleWrite(on: self, payload: payload) else {
            return .notSent(reason: "写入凭据归属、负载不匹配或已过期/已使用")
        }
        let connBoundEpoch = boundEpochBox.withLock { $0 }
        let prodAudit = capability.auditSnapshot
        let refAction = Self.toRefAction(payload.action)
        let result: (ControlWriteOutcome, RefDispatchRecord?) = lock.withLock { state in
            let wasOpen = state.open
            let audit = RefCommitAuditSnapshot(
                stateRevision: prodAudit.stateRevision,
                sessionGeneration: prodAudit.sessionGeneration,
                latestFrameSessionGeneration: prodAudit.latestFrameSessionGeneration,
                connectionEpoch: prodAudit.connectionEpoch,
                connectionID: connectionID,
                connectionWasOpenAtWrite: wasOpen,
                connectionBoundEpoch: connBoundEpoch,
                isViewOnly: prodAudit.isViewOnly,
                screenLockState: Self.toRefLockState(prodAudit.screenLockState),
                isAuthorized: prodAudit.isAuthorized,
                authorizationSequence: prodAudit.authorizationSequence,
                videoReady: prodAudit.videoReady,
                videoInputFrozen: prodAudit.videoInputFrozen,
                requiresFreshFrameForControl: prodAudit.requiresFreshFrameForControl,
                controlReady: prodAudit.controlReady,
                bindingSatisfied: prodAudit.bindingSatisfied,
                presentationSatisfied: prodAudit.presentationSatisfied,
                requiresPresentationEvidence: prodAudit.requiresPresentationEvidence,
                contextBindingPresent: prodAudit.contextBindingPresent,
                geometryID: prodAudit.geometryID,
                capabilityAvailable: prodAudit.capabilityAvailable,
                isCleanupCancel: prodAudit.isCleanupCancel
            )
            guard wasOpen else {
                let outcome = ControlWriteOutcome.notSent(reason: "连接已关闭")
                let attempt = RefWriteAttempt(
                    tokenID: capability.permitTokenID,
                    intentID: capability.intentID,
                    connectionID: connectionID,
                    sessionGeneration: payload.session.generation,
                    connectionEpoch: payload.connectionEpoch,
                    geometryID: payload.geometryID,
                    authorizationSequence: payload.authorizationSequence,
                    gestureID: payload.gestureID,
                    action: refAction,
                    outcome: .notSent(reason: "连接已关闭"),
                    isCleanupCancel: payload.isCleanupCancel,
                    audit: audit
                )
                state.writeAttempts.append(attempt)
                return (outcome, nil)
            }
            let outcome = sharedNextWriteOutcome.withLock { pending -> ControlWriteOutcome in
                let current = pending
                pending = .committed
                return current
            }
            let refOutcome = Self.toRefWriteOutcome(outcome)
            let attempt = RefWriteAttempt(
                tokenID: capability.permitTokenID,
                intentID: capability.intentID,
                connectionID: connectionID,
                sessionGeneration: payload.session.generation,
                connectionEpoch: payload.connectionEpoch,
                geometryID: payload.geometryID,
                authorizationSequence: payload.authorizationSequence,
                gestureID: payload.gestureID,
                action: refAction,
                outcome: refOutcome,
                isCleanupCancel: payload.isCleanupCancel,
                audit: audit
            )
            state.writeAttempts.append(attempt)

            if case .committed = outcome {
                let record = RefDispatchRecord(
                    commitSequence: capability.commitSequenceCandidate,
                    permitTokenID: capability.permitTokenID,
                    intentID: capability.intentID,
                    connectionID: connectionID,
                    sessionGeneration: payload.session.generation,
                    connectionEpoch: payload.connectionEpoch,
                    geometryID: payload.geometryID,
                    authorizationSequence: payload.authorizationSequence,
                    gestureID: payload.gestureID,
                    sequence: payload.sequence,
                    action: refAction,
                    isCleanupCancel: payload.isCleanupCancel,
                    audit: audit
                )
                state.committedRecords.append(record)
                return (.committed, record)
            }
            return (outcome, nil)
        }
        if let committed = result.1 {
            onCommitted(committed)
        }
        return result.0
    }

    func close() {
        lock.withLock { $0.open = false }
    }

    func snapshotLog() -> RefConnectionLog {
        let epoch = boundEpochBox.withLock { $0 }
        return lock.withLock { state in
            RefConnectionLog(
                connectionID: connectionID,
                boundEpoch: epoch,
                isOpen: state.open,
                writeAttempts: state.writeAttempts,
                committedRecords: state.committedRecords
            )
        }
    }

    private static func toRefLockState(_ state: ScreenLockState) -> RefScreenLockState {
        switch state {
        case .unknown(let reason): return .unknown(reason: reason)
        case .unlocked: return .unlocked
        case .locked(let reason): return .locked(reason: reason)
        }
    }

    private static func toRefWriteOutcome(_ outcome: ControlWriteOutcome) -> RefWriteOutcome {
        switch outcome {
        case .committed: return .committed
        case .notSent(let reason): return .notSent(reason: reason)
        case .deliveryUnknown(let reason): return .deliveryUnknown(reason: reason)
        }
    }

    static func toRefAction(_ action: InputAction) -> RefInputAction {
        switch action {
        case .tap(let p): return .tap(u: p.u, v: p.v)
        case .touchDown(let p): return .touchDown(u: p.u, v: p.v)
        case .touchMove(let p): return .touchMove(u: p.u, v: p.v)
        case .touchUp(let p): return .touchUp(u: p.u, v: p.v)
        case .touchCancel: return .touchCancel
        case .hold(let p, _): return .hold(u: p.u, v: p.v)
        case .home: return .home
        case .back: return .back
        case .keyDown(let usage), .keyUp(let usage): return .keyDown(usage: usage)
        case .commitText(let payload): return .commitText(length: payload.characterCount)
        }
    }
}

/// 将生产 `DevicePermitStateMachine` 接入 PR 1 的 `PermitModelSubject` 契约，
/// 直接接受 `SymbolicTraceRunner.runDifferential`（差分预言机）与 `StandaloneInvariantTracker`（INV-1~INV-7）检验。
private struct RealDevicePermitStateMachineSubject: PermitModelSubject {
    private struct TokenLookupKey: Hashable {
        let deviceID: UUID
        let tokenID: UInt64
    }

    private let config: RefModelConfig
    private let clock: ManualClock
    private let machine: DevicePermitStateMachine
    private let globalLogLock = OSAllocatedUnfairLock<[RefDispatchRecord]>(initialState: [])
    private let sharedNextWriteOutcome = OSAllocatedUnfairLock<ControlWriteOutcome>(initialState: .committed)
    private var connections: [UUID: RecordingControlConnection] = [:]
    private var issuedRealTokens: [TokenLookupKey: InputPermitToken] = [:]

    init(config: RefModelConfig = RefModelConfig()) {
        self.config = config
        self.clock = ManualClock(initialNanoseconds: 10_000_000_000)
        let machineConfig = DevicePermitStateMachine.Configuration(
            deviceID: config.deviceID,
            platform: .iOS,
            initialOwner: InputOwner(id: config.initialOwnerID, label: "owner"),
            isViewOnly: config.isViewOnly,
            isPermanentlyViewOnly: config.isPermanentlyViewOnly,
            authorizationPolicy: Self.toProdPolicy(config.authorizationPolicy),
            bindingRequired: config.bindingRequired,
            requiresPresentationEvidence: config.requiresPresentationEvidence,
            initialCapabilities: config.isViewOnly
                ? Self.toProdCapabilities([])
                : Self.toProdCapabilities(Set(CapabilityName.allCases)),
            initialScreenLockState: Self.toProdLockState(config.initialScreenLockState),
            maxOutstandingTokens: config.maxOutstandingTokens,
            maxTrackedIntentsPerEpoch: config.maxTrackedIntentsPerEpoch
        )
        self.machine = DevicePermitStateMachine(configuration: machineConfig, clock: clock)
    }

    var snapshot: RefModelSnapshot {
        Self.toRefSnapshot(machine.snapshot(), nowNanoseconds: clock.nowNanoseconds())
    }

    var allConnections: [UUID: RefConnectionLog] {
        var result: [UUID: RefConnectionLog] = [:]
        for (id, conn) in connections {
            result[id] = conn.snapshotLog()
        }
        return result
    }

    var globalCommittedRecords: [RefDispatchRecord] {
        globalLogLock.withLock { $0 }
    }

    mutating func apply(_ action: RefPermitAction) -> RefActionOutcome {
        switch action {
        case .advanceClock(let delta):
            clock.advance(nanoseconds: delta)
            return .unit

        case .attachNewConnection(let connectionID):
            if let existing = connections[connectionID] {
                _ = machine.attachControlConnection(existing)
                return .uint64Result(machine.currentConnectionEpoch)
            }
            let logLock = globalLogLock
            let conn = RecordingControlConnection(
                connectionID: connectionID,
                sharedNextWriteOutcome: sharedNextWriteOutcome,
                onCommitted: { record in
                    logLock.withLock { $0.append(record) }
                }
            )
            if let assignedEpoch = machine.attachControlConnection(conn) {
                conn.setBoundEpoch(assignedEpoch)
                connections[connectionID] = conn
            }
            return .uint64Result(machine.currentConnectionEpoch)

        case .detachConnection(let allowTrustedCancel, let reason):
            let epoch = machine.detachControlConnection(allowTrustedCancel: allowTrustedCancel, reason: reason)
            return .uint64Result(epoch)

        case .setNextWriteOutcome(let outcome):
            let prodOutcome = Self.toProdWriteOutcome(outcome)
            sharedNextWriteOutcome.withLock { $0 = prodOutcome }
            return .unit

        case .setScreenLock(let lockState):
            machine.setScreenLockState(Self.toProdLockState(lockState))
            return .unit

        case .setViewOnly(let enable):
            let ok = machine.setViewOnly(enable)
            return .boolResult(ok)

        case .acceptFrame(let gen, let frameID, let orientation, let sourceSize):
            let accepted = machine.acceptFrameMetadata(
                session: SessionKey(deviceID: config.deviceID, generation: gen),
                frameID: frameID,
                sourceSize: sourceSize,
                orientation: orientation
            )
            return .boolResult(accepted != nil)

        case .acceptFrameWithGuards(let gen, let frameID, let orientation, let sourceSize, let expGeo, let expFreezeEpoch, let explicitTS):
            let accepted = machine.acceptFrameMetadata(
                session: SessionKey(deviceID: config.deviceID, generation: gen),
                frameID: frameID,
                sourceSize: sourceSize,
                orientation: orientation,
                expectedGeometryID: expGeo,
                expectedFreezeEpoch: expFreezeEpoch,
                receivedAtNanoseconds: explicitTS
            )
            return .boolResult(accepted != nil)

        case .freezeVideoForRotation(let allowTrustedCancel):
            machine.freezeVideoInputForGeometryTransition(allowTrustedCancel: allowTrustedCancel)
            return .unit

        case .videoInterrupted:
            machine.handleVideoInterrupted(reason: "视频中断")
            return .unit

        case .bindSurface(let binding, let allowTrustedCancel):
            let ok = machine.bindSurface(binding, allowTrustedCancel: allowTrustedCancel)
            return .boolResult(ok)

        case .clearPresentation(let clearExpected, let allowTrustedCancel):
            let ok = machine.clearPresentation(
                clearExpectedBinding: clearExpected,
                allowTrustedCancel: allowTrustedCancel
            )
            return .boolResult(ok)

        case .recordPresentation(let refReceipt):
            let receipt = PresentationReceipt(
                binding: refReceipt.binding,
                session: SessionKey(deviceID: config.deviceID, generation: refReceipt.sessionGeneration),
                frameID: refReceipt.frameID,
                geometryID: refReceipt.geometryID,
                producedAtNanoseconds: refReceipt.producedAtNanoseconds,
                submittedAtNanoseconds: nil,
                presentedAtNanoseconds: refReceipt.presentedAtNanoseconds,
                presentationClearEpoch: refReceipt.presentationClearEpoch
            )
            let outcome = machine.recordPresentation(receipt)
            return .boolResult(outcome.wasAccepted)

        case .disableControl(let caps):
            let prodCaps = caps.map(Self.toProdCapabilities)
            let ok = machine.disableControl(reason: "控制已关闭", capabilities: prodCaps)
            return .boolResult(ok)

        case .enableControl(let caps, let expectedSession, let expectedConnEpoch):
            let prodCaps = caps.map(Self.toProdCapabilities)
            let ok = machine.enableControl(
                capabilities: prodCaps,
                expectedSession: SessionKey(deviceID: config.deviceID, generation: expectedSession),
                expectedConnectionEpoch: expectedConnEpoch
            )
            return .boolResult(ok)

        case .setBindingProof(let refProof, let expectedSession, let expectedConnEpoch):
            let proof = BindingProof(
                proofID: refProof.proofID,
                connectionToken: "token-\(refProof.proofID.uuidString.prefix(8))",
                verifiedAtNanoseconds: refProof.verifiedAtNanoseconds,
                validForNanoseconds: refProof.validForNanoseconds
            )
            let ok = machine.setBindingProof(
                proof,
                expectedSession: SessionKey(deviceID: config.deviceID, generation: expectedSession),
                expectedConnectionEpoch: expectedConnEpoch
            )
            return .boolResult(ok)

        case .invalidateBinding:
            machine.invalidateBinding(reason: "同机证明失效")
            return .unit

        case .grantAuthorization(let ownerID, let expectedSession, let expectedConnEpoch, let expectedAuthSeq):
            let seq = machine.grantAuthorization(
                owner: InputOwner(id: ownerID, label: "owner-\(ownerID.uuidString.prefix(6))"),
                expectedSession: SessionKey(deviceID: config.deviceID, generation: expectedSession),
                expectedConnectionEpoch: expectedConnEpoch,
                expectedAuthorizationSequence: expectedAuthSeq
            )
            return .optionalUInt64Result(seq)

        case .revokeAuthorization(let allowTrustedCancel, let reason):
            let seq = machine.revokeAuthorization(allowTrustedCancel: allowTrustedCancel, reason: reason)
            return .uint64Result(seq)

        case .claimOwnership(let ownerID, let humanTakeover):
            let seq = machine.claimOwnership(
                InputOwner(id: ownerID, label: "owner-\(ownerID.uuidString.prefix(6))"),
                humanTakeover: humanTakeover
            )
            return .uint64Result(seq)

        case .invalidateSessionAndBeginReconnect(let keepVideoFrozen):
            let newKey = machine.invalidateSessionAndBeginReconnect(
                reason: "会话重建",
                recoverable: true,
                keepVideoFrozen: keepVideoFrozen
            )
            return .uint64Result(newKey.generation)

        case .markRecovered(let controlReady, let refProof, let expectedSession, let expectedConnEpoch):
            let proof = refProof.map {
                BindingProof(
                    proofID: $0.proofID,
                    connectionToken: "token-\($0.proofID.uuidString.prefix(8))",
                    verifiedAtNanoseconds: $0.verifiedAtNanoseconds,
                    validForNanoseconds: $0.validForNanoseconds
                )
            }
            let ok = machine.markRecovered(
                controlReady: controlReady,
                bindingProof: proof,
                expectedSession: SessionKey(deviceID: config.deviceID, generation: expectedSession),
                expectedConnectionEpoch: expectedConnEpoch
            )
            return .boolResult(ok)

        case .stopMirroring:
            machine.stopMirroring(reason: "停止投屏")
            return .unit

        case .disconnect:
            machine.disconnect(reason: "已断开")
            return .unit

        case .cancelActiveGesture(let channelTrusted):
            machine.cancelActiveGesture(channelTrusted: channelTrusted)
            return .unit

        case .issueToken(let refIntent):
            let context = InputContext(
                deviceID: refIntent.context.deviceID,
                stateMachineInstanceID: machine.instanceID,
                session: SessionKey(deviceID: refIntent.context.deviceID, generation: refIntent.context.sessionGeneration),
                connectionEpoch: refIntent.context.connectionEpoch,
                authorizationSequence: refIntent.context.authorizationSequence,
                geometryID: refIntent.context.geometryID,
                owner: InputOwner(id: refIntent.context.ownerID, label: "owner"),
                binding: refIntent.context.binding
            )
            let intent = InputIntent(
                intentID: refIntent.intentID,
                context: context,
                gestureID: refIntent.gestureID,
                sequence: refIntent.sequence,
                action: Self.toProdAction(refIntent.action),
                enqueuedAtNanoseconds: refIntent.enqueuedAtNanoseconds
            )
            switch machine.issuePermitToken(for: intent) {
            case .success(let realToken):
                let lookupKey = TokenLookupKey(deviceID: realToken.context.deviceID, tokenID: realToken.tokenID)
                issuedRealTokens[lookupKey] = realToken
                // P2-3：完全从真实生产令牌字段投影 RefPermitToken，禁止复用 refIntent 字段掩盖漂移。
                let realRefContext = RefInputContext(
                    deviceID: realToken.context.deviceID,
                    sessionGeneration: realToken.context.session.generation,
                    connectionEpoch: realToken.context.connectionEpoch,
                    authorizationSequence: realToken.context.authorizationSequence,
                    geometryID: realToken.context.geometryID,
                    ownerID: realToken.context.owner.id,
                    binding: realToken.context.binding
                )
                let refToken = RefPermitToken(
                    tokenID: realToken.tokenID,
                    intentID: realToken.intentID,
                    context: realRefContext,
                    bindingProofID: realToken.bindingProofID,
                    gestureID: realToken.gestureID,
                    action: RecordingControlConnection.toRefAction(realToken.action),
                    requiredCapability: realToken.action.requiredCapability,
                    sequence: realToken.sequence,
                    issuedAtNanoseconds: realToken.issuedAtNanoseconds
                )
                return .issuedToken(.success(refToken))
            case .failure(let rejection):
                return .issuedToken(.failure(Self.toRefRejection(rejection)))
            }

        case .consumeToken(let refToken):
            return consumeRealToken(refToken)

        case .consumeTokenWithInterleavedPreemption(let refToken, let preemption):
            applyPreemption(preemption)
            return consumeRealToken(refToken)
        }
    }

    private mutating func consumeRealToken(_ refToken: RefPermitToken) -> RefActionOutcome {
        let lookupKey = TokenLookupKey(deviceID: refToken.context.deviceID, tokenID: refToken.tokenID)
        guard let realToken = issuedRealTokens[lookupKey] else {
            return .dispatch(.rejected(.permitTokenRevokedOrUnknown))
        }
        switch machine.consumeAndCommit(realToken) {
        case .committed(let record):
            return .dispatch(.committed(
                commitSequence: record.commitSequence,
                sequence: record.payload.sequence,
                connectionID: record.connectionID
            ))
        case .rejected(let rejection):
            return .dispatch(.rejected(Self.toRefRejection(rejection)))
        case .deliveryUnknown(let seq, let connID, let reason):
            return .dispatch(.deliveryUnknown(sequence: seq, connectionID: connID, reason: reason))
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

    // MARK: - 纯值映射辅助

    private static func toProdPolicy(_ policy: RefAuthPolicy) -> InputAuthorizationPolicy {
        switch policy {
        case .explicitGrantRequired: return .explicitGrantRequired
        case .authorizedUntilRevoked: return .authorizedUntilRevoked
        }
    }

    private static func toProdLockState(_ state: RefScreenLockState) -> ScreenLockState {
        switch state {
        case .unlocked: return .unlocked
        case .locked(let reason): return .locked(reason: reason)
        case .unknown(let reason): return .unknown(reason: reason)
        }
    }

    private static func toRefLockState(_ state: ScreenLockState) -> RefScreenLockState {
        switch state {
        case .unlocked: return .unlocked
        case .locked(let reason): return .locked(reason: reason)
        case .unknown(let reason): return .unknown(reason: reason)
        }
    }

    private static func toProdWriteOutcome(_ outcome: RefWriteOutcome) -> ControlWriteOutcome {
        switch outcome {
        case .committed: return .committed
        case .notSent(let reason): return .notSent(reason: reason)
        case .deliveryUnknown(let reason): return .deliveryUnknown(reason: reason)
        }
    }

    private static func toProdCapabilities(_ set: Set<CapabilityName>) -> Capabilities {
        var caps = Capabilities()
        for name in CapabilityName.allCases {
            caps[name] = set.contains(name) ? .available : .unavailable(reason: "\(name.rawValue) 不可用")
        }
        return caps
    }

    private static func toProdAction(_ action: RefInputAction) -> InputAction {
        switch action {
        case .tap(let u, let v): return .tap(NormalizedPoint(u: u, v: v))
        case .touchDown(let u, let v): return .touchDown(NormalizedPoint(u: u, v: v))
        case .touchMove(let u, let v): return .touchMove(NormalizedPoint(u: u, v: v))
        case .touchUp(let u, let v): return .touchUp(NormalizedPoint(u: u, v: v))
        case .touchCancel: return .touchCancel
        case .hold(let u, let v): return .hold(NormalizedPoint(u: u, v: v), durationMilliseconds: 500)
        case .home: return .home
        case .back: return .back
        case .keyDown(let usage): return .keyDown(usage: usage)
        case .commitText(let length): return .commitText(RedactedTextPayload(String(repeating: "a", count: max(1, length))))
        }
    }

    private static func toRefRejection(_ reason: InputRejectionReason) -> RefRejectionReason {
        switch reason {
        case .deviceMismatch: return .deviceMismatch
        case .viewOnlyBlocked: return .viewOnlyBlocked
        case .screenLocked: return .screenLocked
        case .staleSession: return .staleSession
        case .transportDisconnected: return .transportDisconnected
        case .staleConnectionEpoch: return .staleConnectionEpoch
        case .unauthorizedOrRevoked: return .unauthorizedOrRevoked
        case .ownerMismatch: return .ownerMismatch
        case .videoNotReady: return .videoNotReady
        case .controlNotReady: return .controlNotReady
        case .bindingMissingOrExpired: return .bindingMissingOrExpired
        case .capabilityUnavailable(let cap, _): return .capabilityUnavailable(cap)
        case .unknownGeometry: return .unknownGeometry
        case .geometryMismatch: return .geometryMismatch
        case .presentationPendingOrMismatch: return .presentationPendingOrMismatch
        case .gestureMismatch: return .gestureMismatch
        case .outOfBounds: return .outOfBounds
        case .duplicateIntent: return .duplicateIntent
        case .permitCapacityExceeded: return .permitCapacityExceeded
        case .permitTokenAlreadyConsumed: return .permitTokenAlreadyConsumed
        case .permitTokenRevokedOrUnknown: return .permitTokenRevokedOrUnknown
        case .queueDrained: return .permitTokenRevokedOrUnknown
        }
    }

    private static func toRefSnapshot(_ snap: PermitStateSnapshot, nowNanoseconds: UInt64) -> RefModelSnapshot {
        let refAuth: RefAuthState
        switch snap.authorizationState {
        case .authorized(let seq, let owner):
            refAuth = .authorized(sequence: seq, ownerID: owner.id)
        case .revoked(let seq, let reason):
            refAuth = .revoked(sequence: seq, reason: reason)
        }
        let refPres: RefPresentationReceipt? = snap.activePresentation.map {
            RefPresentationReceipt(
                binding: $0.binding,
                sessionGeneration: $0.session.generation,
                frameID: $0.frameID,
                geometryID: $0.geometryID,
                producedAtNanoseconds: $0.producedAtNanoseconds,
                presentedAtNanoseconds: $0.presentedAtNanoseconds,
                presentationClearEpoch: $0.presentationClearEpoch
            )
        }
        var refWatermarks: [SurfaceBindingKey: RefPresentedFrameWaterMark] = [:]
        for (key, mark) in snap.highestPresentedFrameBySurface {
            refWatermarks[key] = RefPresentedFrameWaterMark(
                sessionGeneration: mark.sessionGeneration,
                frameID: mark.frameID,
                isClearedFloor: mark.isClearedFloor,
                clearedAtNanoseconds: mark.clearedAtNanoseconds
            )
        }
        let refCaps = Set(CapabilityName.allCases.filter { snap.capabilities[$0].isAvailable })
        let refGesture: RefActiveGesture? = snap.activeGesture.map {
            RefActiveGesture(
                gestureID: $0.gestureID,
                sessionGeneration: $0.session.generation,
                connectionEpoch: $0.connectionEpoch,
                geometryID: $0.geometryID,
                ownerID: $0.owner.id,
                authorizationSequence: $0.authorizationSequence,
                binding: $0.binding,
                lastPoint: ($0.lastDisplayPoint.u, $0.lastDisplayPoint.v)
            )
        }
        return RefModelSnapshot(
            stateRevision: snap.stateRevision,
            deviceID: snap.deviceID,
            sessionGeneration: snap.session.generation,
            connectionEpoch: snap.connectionEpoch,
            activeConnectionID: snap.activeConnectionID,
            isViewOnly: snap.isViewOnly,
            isPermanentlyViewOnly: snap.isPermanentlyViewOnly,
            screenLockState: toRefLockState(snap.screenLockState),
            authorizationState: refAuth,
            videoReady: snap.videoReady,
            videoInputFrozen: snap.videoInputFrozen,
            geometryFreezeEpoch: snap.geometryFreezeEpoch,
            presentationClearEpoch: snap.presentationClearEpoch,
            requiresFreshFrameForControl: snap.requiresFreshFrameForControl,
            controlReady: snap.controlReady,
            geometryID: snap.geometryID,
            latestFrameID: snap.latestFrame?.frameID,
            latestFrameSessionGeneration: snap.latestFrameSessionGeneration,
            acceptedFrameIDsForCurrentGeometry: snap.acceptedFrameIDsForCurrentGeometry,
            acceptedFrameProducedAtByID: snap.acceptedFrameProducedAtByID,
            orientation: snap.latestFrame?.orientation ?? .unknown,
            bindingRequired: snap.bindingRequired,
            bindingProofID: snap.bindingProof?.proofID,
            requiresPresentationEvidence: snap.requiresPresentationEvidence,
            expectedSurfaceBinding: snap.expectedSurfaceBinding,
            activePresentation: refPres,
            highestPresentedFrameBySurface: refWatermarks,
            lastAcceptedPresentedAt: snap.lastAcceptedPresentedAt,
            availableCapabilities: refCaps,
            activeGesture: refGesture,
            outstandingTokenCount: snap.outstandingTokenCount,
            commitSequence: snap.commitSequence,
            nowNanoseconds: nowNanoseconds
        )
    }
}

// MARK: - 2. 真实生产许可内核验证套件（随机交错差分 + 反例 + DeviceSession 集成 + TSan 线性化）

@Suite("DevicePermitStateMachine 真实单一权威许可内核独立验证与 TSan 套件", .serialized)
struct DevicePermitStateMachineVerificationTests {

    @Test("真实内核差分与独立不变量压测：64 种子 + seed=1310 随机交错与 ReferencePermitModel 零偏差、INV-1~INV-7 零违规")
    func realKernelDifferentialFuzzingMatchesReferenceModelWithZeroViolations() async {
        let baseSeeds = PermitFuzzEnvironment.configuredSeeds(defaultCount: 64)
        let seeds: [UInt64] = baseSeeds.contains(1310) ? baseSeeds : (baseSeeds + [1310])
        let configs: [(label: String, config: RefModelConfig)] = [
            (
                "显式授权+同机绑定+呈现门禁",
                RefModelConfig(
                    authorizationPolicy: .explicitGrantRequired,
                    bindingRequired: true,
                    requiresPresentationEvidence: true,
                    initialScreenLockState: .unknown(reason: "初始锁屏未知")
                )
            ),
            (
                "隐式授权直至撤权+非绑定",
                RefModelConfig(
                    authorizationPolicy: .authorizedUntilRevoked,
                    bindingRequired: false,
                    requiresPresentationEvidence: false,
                    initialScreenLockState: .unlocked
                )
            ),
            (
                "永久只读设备",
                RefModelConfig(
                    isViewOnly: true,
                    isPermanentlyViewOnly: true,
                    authorizationPolicy: .explicitGrantRequired,
                    bindingRequired: false,
                    requiresPresentationEvidence: false,
                    initialScreenLockState: .unlocked
                )
            )
        ]

        for entry in configs {
            let generator = RandomizedSymbolicTraceGenerator(config: entry.config)
            for seed in seeds {
                let steps = generator.generateSteps(seed: seed, stepCount: 60)
                let violation = SymbolicTraceRunner.runDifferential(
                    config: entry.config,
                    steps: steps,
                    makeSubject: { RealDevicePermitStateMachineSubject(config: $0) }
                )
                if let violation {
                    let shrunk = DeltaDebuggingShrinker.shrink(
                        steps: steps,
                        test: { candidate in
                            SymbolicTraceRunner.runDifferential(
                                config: entry.config,
                                steps: candidate,
                                makeSubject: { RealDevicePermitStateMachineSubject(config: $0) }
                            )
                        },
                        preservesFailure: { $0.invariant == violation.invariant }
                    )
                    let minimalDesc = shrunk.map { "缩减至 \($0.shrunkSteps.count) 步：\($0.shrunkSteps)" } ?? "未缩减（\(steps.count) 步）"
                    Issue.record(
                        "真实 DevicePermitStateMachine 差分违例 [\(entry.label) seed=\(seed)] \(violation.invariant): \(violation.detail)（\(minimalDesc)）"
                    )
                    return
                }
                await Task.yield()
            }
        }
    }

    @Test("真实内核定向安全反例：Burn-Before-Verify、不可重绑定 E1→E2、锁屏默认 .unknown、deliveryUnknown 无重试、跨设备令牌隔离与手势唯一性")
    func realKernelTargetedSecurityCounterexamples() throws {
        let clock = ManualClock(initialNanoseconds: 20_000_000_000)
        let devAID = UUID()
        let devBID = UUID()

        // 1. 默认锁屏状态必须为 .unknown（fail-closed），未解锁拒绝授权与签发。
        let machine = DevicePermitStateMachine(
            configuration: DevicePermitStateMachine.Configuration(
                deviceID: devAID,
                platform: .iOS,
                isViewOnly: false,
                authorizationPolicy: .explicitGrantRequired,
                bindingRequired: true,
                requiresPresentationEvidence: true,
                initialCapabilities: .fullReplay
            ),
            clock: clock
        )
        #expect(machine.snapshot().screenLockState == .defaultUnknown)

        let connE1 = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let epoch1 = machine.attachControlConnection(connE1)
        #expect(epoch1 == 1)

        let gen1 = machine.currentSession
        #expect(machine.acceptFrameMetadata(session: gen1, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0) != nil)
        // 同代重复帧必须被拒绝
        #expect(machine.acceptFrameMetadata(session: gen1, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0) == nil)

        let surface1 = SurfaceBindingKey(windowID: "main", surfaceID: UUID(), bindingGeneration: 1, deviceID: devAID)
        #expect(machine.bindSurface(surface1) == true)
        clock.advance(nanoseconds: 5_000_000)
        let pres1 = PresentationReceipt(
            binding: surface1,
            session: gen1,
            frameID: 1,
            geometryID: machine.currentGeometryID,
            producedAtNanoseconds: 20_000_000_000,
            presentedAtNanoseconds: clock.nowNanoseconds()
        )
        #expect(machine.recordPresentation(pres1).wasAccepted == true)

        let proof1 = BindingProof(connectionToken: "conn-1", verifiedAtNanoseconds: clock.nowNanoseconds(), validForNanoseconds: 30_000_000_000)
        // 过期预期护栏必须拒绝
        #expect(machine.setBindingProof(proof1, expectedSession: SessionKey(deviceID: devAID, generation: 99), expectedConnectionEpoch: 1) == false)
        #expect(machine.setBindingProof(proof1, expectedSession: gen1, expectedConnectionEpoch: 99) == false)
        #expect(machine.setBindingProof(proof1, expectedSession: gen1, expectedConnectionEpoch: 1) == true)
        #expect(machine.enableControl(capabilities: .fullReplay, expectedSession: gen1, expectedConnectionEpoch: 1) == true)

        // 锁屏状态仍为 .unknown -> 授权失败
        #expect(machine.grantAuthorization(owner: .localUser, expectedSession: gen1, expectedConnectionEpoch: 1, expectedAuthorizationSequence: machine.currentAuthorizationSequence) == nil)

        // 显式解锁 -> 授权成功
        machine.setScreenLockState(.unlocked)
        let auth1 = machine.grantAuthorization(owner: .localUser, expectedSession: gen1, expectedConnectionEpoch: 1, expectedAuthorizationSequence: machine.currentAuthorizationSequence)
        #expect(auth1 != nil)

        // 2. Burn-Before-Verify 6 步 Down-1 / Down-2 永不复活 + 活跃手势禁止穿插 tap/hold + 同纪元 gestureID 唯一。
        let ctx = machine.currentInputContext(owner: .localUser)
        let g1 = UUID()
        let g2 = UUID()
        let down1Res = machine.issuePermitToken(for: InputIntent(context: ctx, gestureID: g1, sequence: 1, action: .touchDown(NormalizedPoint(u: 0.3, v: 0.4)), enqueuedAtNanoseconds: clock.nowNanoseconds()))
        let down2Res = machine.issuePermitToken(for: InputIntent(context: ctx, gestureID: g2, sequence: 2, action: .touchDown(NormalizedPoint(u: 0.5, v: 0.5)), enqueuedAtNanoseconds: clock.nowNanoseconds()))
        let tapPreRes = machine.issuePermitToken(for: InputIntent(context: ctx, gestureID: nil, sequence: 3, action: .tap(NormalizedPoint(u: 0.2, v: 0.2)), enqueuedAtNanoseconds: clock.nowNanoseconds()))
        guard case .success(let down1Tok) = down1Res,
              case .success(let down2Tok) = down2Res,
              case .success(let tapPreTok) = tapPreRes else {
            Issue.record("预期预签发成功")
            return
        }

        // 提交 Down-1 -> 成功
        #expect(machine.consumeAndCommit(down1Tok).wasCommitted == true)
        // 二次消费 Down-1 -> 必须报已消耗
        if case .rejected(.permitTokenAlreadyConsumed) = machine.consumeAndCommit(down1Tok) {} else {
            Issue.record("预期重复消费被拒绝")
        }
        // 活跃手势期间提交 Down-2 与预签发 tap -> 均被拒绝且永久销毁（Burn-Before-Verify）
        #expect(machine.consumeAndCommit(down2Tok) == .rejected(.gestureMismatch))
        #expect(machine.consumeAndCommit(tapPreTok) == .rejected(.gestureMismatch))

        // 结束手势 g1
        let up1Res = machine.issuePermitToken(for: InputIntent(context: ctx, gestureID: g1, sequence: 4, action: .touchUp(NormalizedPoint(u: 0.4, v: 0.5)), enqueuedAtNanoseconds: clock.nowNanoseconds()))
        guard case .success(let up1Tok) = up1Res else { Issue.record("预期 touchUp 签发成功"); return }
        #expect(machine.consumeAndCommit(up1Tok).wasCommitted == true)

        // 手势结束后尝试复活已被拒的 Down-2 与 tapPre -> 必须永久拒绝！
        if case .rejected(.permitTokenRevokedOrUnknown) = machine.consumeAndCommit(down2Tok) {} else {
            Issue.record("被拒的 Down-2 令牌绝不可复活")
        }
        if case .rejected(.permitTokenRevokedOrUnknown) = machine.consumeAndCommit(tapPreTok) {} else {
            Issue.record("被拒的 tap 令牌绝不可复活")
        }
        // 同纪元禁止复用已提交过的 gestureID g1
        if case .failure(.gestureMismatch) = machine.issuePermitToken(for: InputIntent(context: ctx, gestureID: g1, sequence: 5, action: .touchDown(NormalizedPoint(u: 0.3, v: 0.4)), enqueuedAtNanoseconds: clock.nowNanoseconds())) {} else {
            Issue.record("同纪元应禁止复用已提交过的 gestureID")
        }

        // 3. 跨设备令牌隔离：设备 B 签发的令牌喂给设备 A 返回 .deviceMismatch，且不污染设备 A 同号令牌。
        let machineB = DevicePermitStateMachine(
            configuration: DevicePermitStateMachine.Configuration(
                deviceID: devBID,
                platform: .android,
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked
            ),
            clock: clock,
            initialConnection: ReplayControlConnection(initiallyOpen: true, clock: clock)
        )
        let genB = machineB.currentSession
        #expect(machineB.acceptFrameMetadata(session: genB, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0) != nil)
        #expect(machineB.enableControl(capabilities: .fullReplay, expectedSession: genB, expectedConnectionEpoch: 1) == true)
        guard case .success(let foreignTok) = machineB.issuePermitToken(
            for: InputIntent(context: machineB.currentInputContext(owner: .localUser), sequence: 1, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())
        ) else {
            Issue.record("预期设备 B 签发成功")
            return
        }
        if case .rejected(.deviceMismatch) = machine.consumeAndCommit(foreignTok) {} else {
            Issue.record("预期跨设备令牌被 .deviceMismatch 拦截")
        }

        // 4. 锁屏立即阻断且不发 touchCancel，若存在活跃手势则污染关闭连接；已关闭连接不可重新挂载（INV-7）。
        let g3 = UUID()
        guard case .success(let down3Tok) = machine.issuePermitToken(for: InputIntent(context: ctx, gestureID: g3, sequence: 6, action: .touchDown(NormalizedPoint(u: 0.5, v: 0.5)), enqueuedAtNanoseconds: clock.nowNanoseconds())) else {
            Issue.record("预期 g3 touchDown 签发成功")
            return
        }
        #expect(machine.consumeAndCommit(down3Tok).wasCommitted == true)
        let countBeforeLock = connE1.committedRecords.count
        machine.setScreenLockState(.locked(reason: "用户手动锁屏"))
        #expect(connE1.committedRecords.count == countBeforeLock, "锁屏绝不能发送 touchCancel")
        #expect(connE1.isOpen == false, "锁屏放弃活跃手势必须关闭受污染连接 E1")
        #expect(machine.attachControlConnection(connE1) == nil, "已关闭连接 E1 绝不可重绑")

        // 5. deliveryUnknown 永久关闭连接 E2、递增连接纪元、清空待消费令牌且严禁自动重试。
        let connE2 = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let epoch2 = machine.attachControlConnection(connE2)
        #expect(epoch2 != nil && epoch2! > 1)
        machine.setScreenLockState(.unlocked)
        let frame2 = try #require(machine.acceptFrameMetadata(session: gen1, frameID: 2, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0))
        clock.advance(nanoseconds: 5_000_000)
        #expect(machine.recordPresentation(PresentationReceipt(
            binding: surface1,
            session: gen1,
            frameID: frame2.frameID,
            geometryID: frame2.geometryID,
            producedAtNanoseconds: frame2.producedAtNanoseconds,
            presentedAtNanoseconds: clock.nowNanoseconds()
        )).wasAccepted == true)
        let proof2 = BindingProof(connectionToken: "conn-2", verifiedAtNanoseconds: clock.nowNanoseconds(), validForNanoseconds: 30_000_000_000)
        #expect(machine.setBindingProof(proof2, expectedSession: gen1, expectedConnectionEpoch: epoch2!) == true)
        #expect(machine.enableControl(capabilities: .fullReplay, expectedSession: gen1, expectedConnectionEpoch: epoch2!) == true)
        #expect(machine.grantAuthorization(owner: .localUser, expectedSession: gen1, expectedConnectionEpoch: epoch2!, expectedAuthorizationSequence: machine.currentAuthorizationSequence) != nil)

        let ctxE2 = machine.currentInputContext(owner: .localUser)
        guard case .success(let homeTok1) = machine.issuePermitToken(for: InputIntent(context: ctxE2, sequence: 10, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())),
              case .success(let homeTok2) = machine.issuePermitToken(for: InputIntent(context: ctxE2, sequence: 11, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())) else {
            Issue.record("预期 E2 签发成功")
            return
        }
        connE2.setNextWriteOutcome(.deliveryUnknown(reason: "写入超时，远端状态未知"))
        let unknownRes = machine.consumeAndCommit(homeTok1)
        if case .deliveryUnknown(let seq, let cid, _) = unknownRes {
            #expect(seq == 10)
            #expect(cid == connE2.connectionID)
        } else {
            Issue.record("预期返回 .deliveryUnknown，实际：\(unknownRes)")
        }
        #expect(connE2.writeAttemptCount == 1, "deliveryUnknown 后严禁任何自动重试")
        #expect(connE2.isOpen == false, "deliveryUnknown 后必须永久关闭连接 E2")
        #expect(machine.snapshot().outstandingTokenCount == 0, "deliveryUnknown 后必须清空其余待消费令牌")
        if case .rejected(.permitTokenRevokedOrUnknown) = machine.consumeAndCommit(homeTok2) {} else {
            Issue.record("E2 故障后残留令牌必须失效")
        }
    }

    @Test("真实 DeviceSession + DeviceInputExecutor + InputRouter + ReplayControlConnection 端到端集成：默认锁屏阻断、撤权持久生效与 deliveryUnknown 透传")
    func realDeviceSessionIntegrationWithCanonicalAPI() async throws {
        let clock = ManualClock(initialNanoseconds: 30_000_000_000)
        let record = DeviceRecord(
            platform: .iOS,
            verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "CANONICAL-DEV-1"),
            displayName: "规范内核样机",
            transport: .replay
        )
        let conn1 = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let session = DeviceSession(
            record: record,
            isViewOnly: false,
            bindingRequired: false,
            authorizationPolicy: .authorizedUntilRevoked,
            requiresPresentationEvidence: false,
            initialCapabilities: .fullReplay,
            clock: clock,
            initialConnection: conn1
        )

        // 1. 规范构造器默认锁屏态为 .unknown（fail-closed）
        #expect(session.currentSnapshot.screenLockState == .defaultUnknown)
        let key1 = await session.currentSessionKey()
        _ = await session.acceptFrameMetadata(session: key1, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0)
        #expect(await session.enableControl(capabilities: .fullReplay, expectedSession: key1, expectedConnectionEpoch: 1) == true)

        let router = InputRouter(clock: clock)
        router.register(session: session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 650))

        // 锁屏未知 -> 分发层严格阻断
        if case .rejected(.screenLocked(.unknown)) = router.sendTap(to: record.id, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport) {} else {
            Issue.record("核心默认 .unknown 锁屏状态必须阻断输入")
        }
        #expect(conn1.committedRecords.isEmpty)

        // 解锁后在 .authorizedUntilRevoked 下首次点按成功
        session.setScreenLockState(.unlocked)
        let firstTap = router.sendTap(to: record.id, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport)
        #expect(firstTap.wasDispatched)
        #expect(conn1.committedRecords.count == 1)

        // 2. 即使在 .authorizedUntilRevoked 下，一旦撤权则持久生效直至受护栏显式重授权
        let revokedSeq = session.revokeAuthorizationSynchronously(endActiveGestureIfTrusted: true)
        #expect(session.currentSnapshot.isInputAuthorized == false)
        if case .rejected(.unauthorizedOrRevoked) = router.sendTap(to: record.id, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport) {} else {
            Issue.record("撤权后必须持续阻断，绝不因策略为 authorizedUntilRevoked 自动放行")
        }
        // 使用错误预期序号重授权必须被拒绝
        #expect(await session.grantInputAuthorization(
            owner: .localUser,
            expectedSession: key1,
            expectedConnectionEpoch: 1,
            expectedAuthorizationSequence: revokedSeq - 1
        ) == nil)
        // 使用正确三元组护栏重授权成功
        let regrantedSeq = try #require(await session.grantInputAuthorization(
            owner: .localUser,
            expectedSession: key1,
            expectedConnectionEpoch: 1,
            expectedAuthorizationSequence: revokedSeq
        ))
        #expect(regrantedSeq > revokedSeq)
        #expect(router.sendTap(to: record.id, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport).wasDispatched)
        #expect(conn1.committedRecords.count == 2)

        // 3. deliveryUnknown 经 DeviceInputExecutor 与 InputRouter 准确透传且关闭连接、计数 +1、绝不重试
        conn1.setNextWriteOutcome(.deliveryUnknown(reason: "套接字部分写入"))
        let unknownTap = router.sendTap(to: record.id, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport)
        if case .deliveryUnknown(_, let cid, _) = unknownTap {
            #expect(cid == conn1.connectionID)
        } else {
            Issue.record("预期透传 .deliveryUnknown，实际：\(unknownTap)")
        }
        #expect(conn1.isOpen == false)
        #expect(conn1.writeAttemptCount == 3) // 2 次成功 + 1 次 deliveryUnknown，0 自动重试
        #expect(session.inputExecutor.metrics.deliveryUnknownCount == 1)

        // 4. SnapshotBroadcaster 与 SessionOrchestrationStore 单调性：订阅流观测到的 permitStateRevision 永不倒退。
        let stream = await session.snapshots()
        let observedRevisionsLock = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let observerTask = Task {
            for await snap in stream {
                let count = observedRevisionsLock.withLock { list -> Int in
                    list.append(snap.permitStateRevision)
                    return list.count
                }
                if count >= 4 { break }
            }
        }
        let conn2 = ReplayControlConnection(initiallyOpen: true, clock: clock)
        _ = session.attachControlConnection(conn2)
        session.setScreenLockState(.locked(reason: "测试锁屏"))
        session.setScreenLockState(.unlocked)
        _ = await session.acceptFrameMetadata(session: key1, frameID: 2, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0)
        await observerTask.value
        let observedRevs = observedRevisionsLock.withLock { $0 }
        #expect(observedRevs.count >= 4)
        for i in 1..<observedRevs.count {
            #expect(observedRevs[i] >= observedRevs[i - 1], "SnapshotBroadcaster 推送版本不得倒退：\(observedRevs)")
        }
    }

    @Test("真实内核 8 线程并发双消费与交错抢占（TSan 零数据竞争 + Wing-Gong 短历史线性化校验）")
    func realKernelConcurrentMultiThreadRaceAndLinearizabilityUnderTSan() async {
        // Part A：8 线程并发抢同一枚真实 InputPermitToken，每轮至多 1 次真实写入，连跑 40 轮。
        let clock = ManualClock(initialNanoseconds: 50_000_000_000)
        let deviceID = UUID()
        let conn = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let machine = DevicePermitStateMachine(
            configuration: DevicePermitStateMachine.Configuration(
                deviceID: deviceID,
                platform: .iOS,
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked
            ),
            clock: clock,
            initialConnection: conn
        )
        let gen = machine.currentSession
        #expect(machine.acceptFrameMetadata(session: gen, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0) != nil)
        #expect(machine.enableControl(capabilities: .fullReplay, expectedSession: gen, expectedConnectionEpoch: 1) == true)

        for round in 1...40 {
            let ctx = machine.currentInputContext(owner: .localUser)
            guard case .success(let token) = machine.issuePermitToken(
                for: InputIntent(context: ctx, sequence: UInt64(round), action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())
            ) else {
                Issue.record("第 \(round) 轮签发令牌失败")
                return
            }

            let committedCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)
            let workerCount = 8
            let readyGroup = DispatchGroup()
            let doneGroup = DispatchGroup()
            let startGate = DispatchSemaphore(value: 0)

            for i in 0..<workerCount {
                readyGroup.enter()
                doneGroup.enter()
                DispatchQueue.global(qos: .default).async {
                    readyGroup.leave()
                    _ = startGate.wait(timeout: .now() + 2)
                    let outcome = machine.consumeAndCommit(token)
                    if outcome.wasCommitted {
                        committedCountLock.withLock { $0 += 1 }
                    }
                    _ = i
                    doneGroup.leave()
                }
            }

            await withCheckedContinuation { continuation in
                readyGroup.notify(queue: DispatchQueue.global(qos: .default)) {
                    continuation.resume()
                }
            }
            for _ in 0..<workerCount { startGate.signal() }
            await withCheckedContinuation { continuation in
                doneGroup.notify(queue: DispatchQueue.global(qos: .default)) {
                    continuation.resume()
                }
            }

            #expect(committedCountLock.withLock { $0 } == 1, "第 \(round) 轮 8 线程并发抢同一令牌必须恰好成功 1 次")
            await Task.yield()
        }
        #expect(conn.committedRecords.count == 40)

        // Part B：短历史并发线性化（4 线程并发执行 consumeToken / revokeAuthorization / setScreenLock / acceptFrame），
        // 记录真实调用/返回区间并通过 Wing-Gong 线性化校验器验证存在等价合法串行全序！
        for trial in 0..<12 {
            let trialClock = ManualClock(initialNanoseconds: 10_000_000_000)
            let trialConfig = RefModelConfig(
                deviceID: UUID(),
                authorizationPolicy: .authorizedUntilRevoked,
                bindingRequired: false,
                requiresPresentationEvidence: false,
                initialScreenLockState: .unlocked
            )
            let trialConnID = UUID()
            let trialConn = ReplayControlConnection(connectionID: trialConnID, initiallyOpen: true, clock: trialClock)
            let trialMachine = DevicePermitStateMachine(
                configuration: DevicePermitStateMachine.Configuration(
                    deviceID: trialConfig.deviceID,
                    platform: .iOS,
                    initialOwner: InputOwner(id: trialConfig.initialOwnerID, label: "owner"),
                    isViewOnly: false,
                    authorizationPolicy: .authorizedUntilRevoked,
                    initialCapabilities: Capabilities(
                        video: .available,
                        capture: .available,
                        tap: .available,
                        drag: .available,
                        hold: .available,
                        home: .available,
                        back: .available,
                        keyboard: .available,
                        text: .available
                    ),
                    initialScreenLockState: .unlocked
                ),
                clock: trialClock,
                initialConnection: trialConn
            )
            let trialSession = trialMachine.currentSession
            #expect(trialMachine.acceptFrameMetadata(session: trialSession, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0) != nil)
            #expect(trialMachine.enableControl(capabilities: nil, expectedSession: trialSession, expectedConnectionEpoch: 1) == true)

            // 预置参考模型到完全一致的初始状态（供 Wing-Gong 线性化器搜索串行顺序）
            var refBase = ReferencePermitModel(config: trialConfig)
            _ = refBase.apply(.attachNewConnection(connectionID: trialConnID))
            _ = refBase.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = refBase.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))

            let baseCtx = trialMachine.currentInputContext(owner: .localUser)
            let intent1 = InputIntent(intentID: UUID(), context: baseCtx, sequence: 1, action: .home, enqueuedAtNanoseconds: 10_000_000_000)
            let intent2 = InputIntent(intentID: UUID(), context: baseCtx, sequence: 2, action: .home, enqueuedAtNanoseconds: 10_000_000_000)
            guard case .success(let realTok1) = trialMachine.issuePermitToken(for: intent1),
                  case .success(let realTok2) = trialMachine.issuePermitToken(for: intent2) else {
                Issue.record("线性化轮次 \(trial) 预签发失败")
                return
            }

            let refCtx = refBase.snapshot.currentInputContext()
            let refIntent1 = RefInputIntent(intentID: intent1.intentID, context: refCtx, gestureID: nil, sequence: 1, action: .home, enqueuedAtNanoseconds: 10_000_000_000)
            let refIntent2 = RefInputIntent(intentID: intent2.intentID, context: refCtx, gestureID: nil, sequence: 2, action: .home, enqueuedAtNanoseconds: 10_000_000_000)
            guard case .issuedToken(.success(let refTok1)) = refBase.apply(.issueToken(refIntent1)),
                  case .issuedToken(.success(let refTok2)) = refBase.apply(.issueToken(refIntent2)) else {
                Issue.record("参考模型线性化轮次 \(trial) 预签发失败")
                return
            }

            let logicalClockLock = OSAllocatedUnfairLock<UInt64>(initialState: 1)
            let nextTick: @Sendable () -> UInt64 = {
                logicalClockLock.withLock { t in
                    let v = t
                    t &+= 1
                    return v
                }
            }
            let historyLock = OSAllocatedUnfairLock<[ConcurrentHistoryOp]>(initialState: [])
            let ready = DispatchGroup()
            let done = DispatchGroup()
            let gate = DispatchSemaphore(value: 0)

            let ops: [(id: Int, refAction: RefPermitAction, run: @Sendable () -> RefActionOutcome)] = [
                (0, .consumeToken(refTok1), {
                    Self.toRefCommitOutcome(trialMachine.consumeAndCommit(realTok1))
                }),
                (1, .consumeToken(refTok1), {
                    Self.toRefCommitOutcome(trialMachine.consumeAndCommit(realTok1))
                }),
                (2, .consumeToken(refTok2), {
                    Self.toRefCommitOutcome(trialMachine.consumeAndCommit(realTok2))
                }),
                (3, trial % 2 == 0
                    ? .revokeAuthorization(allowTrustedCancel: false, reason: "并发撤权")
                    : .setScreenLock(.locked(reason: "并发锁屏")),
                 {
                     if trial % 2 == 0 {
                         return .uint64Result(trialMachine.revokeAuthorization(allowTrustedCancel: false, reason: "并发撤权"))
                     } else {
                         trialMachine.setScreenLockState(.locked(reason: "并发锁屏"))
                         return .unit
                     }
                 })
            ]

            for op in ops {
                ready.enter()
                done.enter()
                DispatchQueue.global(qos: .default).async {
                    ready.leave()
                    _ = gate.wait(timeout: .now() + 2)
                    let inv = nextTick()
                    let outcome = op.run()
                    let resp = nextTick()
                    historyLock.withLock {
                        $0.append(ConcurrentHistoryOp(
                            id: op.id,
                            invokeTimeNs: inv,
                            returnTimeNs: resp,
                            action: op.refAction,
                            observedOutcome: outcome
                        ))
                    }
                    done.leave()
                }
            }

            await withCheckedContinuation { continuation in
                ready.notify(queue: DispatchQueue.global(qos: .default)) {
                    continuation.resume()
                }
            }
            for _ in ops { gate.signal() }
            await withCheckedContinuation { continuation in
                done.notify(queue: DispatchQueue.global(qos: .default)) {
                    continuation.resume()
                }
            }

            let recorded = historyLock.withLock { $0 }
            let linResult = LinearizabilityChecker.verify(initialModel: refBase, history: recorded)
            switch linResult {
            case .linearizable:
                break
            case .nonLinearizable(let prefix, let nodes):
                Issue.record("真实 DevicePermitStateMachine 并发短历史不可线性化（trial=\(trial) prefix=\(prefix) nodes=\(nodes)）")
            case .inconclusive(let reason, let prefix, let nodes):
                Issue.record("4 步短历史不应预算耗尽（trial=\(trial) reason=\(reason) prefix=\(prefix) nodes=\(nodes)）")
            }
            await Task.yield()
        }
    }

    private static func toRefCommitOutcome(_ res: PermitCommitResult) -> RefActionOutcome {
        switch res {
        case .committed(let record):
            return .dispatch(.committed(
                commitSequence: record.commitSequence,
                sequence: record.payload.sequence,
                connectionID: record.connectionID
            ))
        case .rejected(let reason):
            let mapped: RefRejectionReason
            switch reason {
            case .deviceMismatch: mapped = .deviceMismatch
            case .viewOnlyBlocked: mapped = .viewOnlyBlocked
            case .screenLocked: mapped = .screenLocked
            case .staleSession: mapped = .staleSession
            case .transportDisconnected: mapped = .transportDisconnected
            case .staleConnectionEpoch: mapped = .staleConnectionEpoch
            case .unauthorizedOrRevoked: mapped = .unauthorizedOrRevoked
            case .ownerMismatch: mapped = .ownerMismatch
            case .videoNotReady: mapped = .videoNotReady
            case .controlNotReady: mapped = .controlNotReady
            case .bindingMissingOrExpired: mapped = .bindingMissingOrExpired
            case .capabilityUnavailable(let cap, _): mapped = .capabilityUnavailable(cap)
            case .unknownGeometry: mapped = .unknownGeometry
            case .geometryMismatch: mapped = .geometryMismatch
            case .presentationPendingOrMismatch: mapped = .presentationPendingOrMismatch
            case .gestureMismatch: mapped = .gestureMismatch
            case .outOfBounds: mapped = .outOfBounds
            case .duplicateIntent: mapped = .duplicateIntent
            case .permitCapacityExceeded: mapped = .permitCapacityExceeded
            case .permitTokenAlreadyConsumed: mapped = .permitTokenAlreadyConsumed
            case .permitTokenRevokedOrUnknown, .queueDrained: mapped = .permitTokenRevokedOrUnknown
            }
            return .dispatch(.rejected(mapped))
        case .deliveryUnknown(let seq, let cid, let reason):
            return .dispatch(.deliveryUnknown(sequence: seq, connectionID: cid, reason: reason))
        }
    }

    // MARK: - 5. PR #33 独立对抗性复核全部 12 项发现的零参考模型定向回归（P0-1~P2-3）

    private final class DuplicateIDConnection: ControlConnection, @unchecked Sendable {
        let connectionID: UUID
        let capturedCapabilityLock = OSAllocatedUnfairLock<CommitWriteCapability?>(initialState: nil)
        let openLock = OSAllocatedUnfairLock<Bool>(initialState: true)

        init(sharedID: UUID) {
            self.connectionID = sharedID
        }

        var isOpen: Bool { openLock.withLock { $0 } }

        func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome {
            capturedCapabilityLock.withLock { $0 = capability }
            return .committed
        }

        func close() {
            openLock.withLock { $0 = false }
        }
    }

    private final class BlockingWriteConnection: ControlConnection, @unchecked Sendable {
        let connectionID: UUID = UUID()
        let openLock = OSAllocatedUnfairLock<Bool>(initialState: true)
        let writesLock = OSAllocatedUnfairLock<[InputCommandPayload]>(initialState: [])
        let enteredFirstWrite = DispatchSemaphore(value: 0)
        let releaseFirstWrite = DispatchSemaphore(value: 0)
        private let blockFirstOnly = OSAllocatedUnfairLock<Bool>(initialState: true)

        var isOpen: Bool { openLock.withLock { $0 } }

        func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome {
            guard openLock.withLock({ $0 }) else { return .notSent(reason: "closed") }
            guard capability.authorizeSingleWrite(on: self, payload: payload) else {
                return .notSent(reason: "invalid capability")
            }
            let shouldBlock = blockFirstOnly.withLock { flag -> Bool in
                if flag { flag = false; return true }
                return false
            }
            if shouldBlock {
                enteredFirstWrite.signal()
                _ = releaseFirstWrite.wait(timeout: .now() + 5.0)
            }
            writesLock.withLock { $0.append(payload) }
            return .committed
        }

        func close() { openLock.withLock { $0 = false } }
    }

    @Test("Round 1 P0-1 回归：规范会话彻底隔离废弃兼容入口，旧会话换传输清证明撤权且不复活显式撤权")
    @available(*, deprecated, message: "专门覆盖 PR 2 废弃兼容垫片隔离边界")
    func round1P0_1_canonicalModeIsolationAndLegacyRevocationSafety() async throws {
        let clock = ManualClock(initialNanoseconds: 60_000_000_000)

        // 1. 规范构造器创建 bindingRequired=true + explicitGrantRequired 会话
        let record = DeviceRecord(platform: .iOS, displayName: "规范会话机", transport: .replay)
        let conn1 = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let canonical = DeviceSession(
            record: record,
            isViewOnly: false,
            bindingRequired: true,
            authorizationPolicy: .explicitGrantRequired,
            requiresPresentationEvidence: false,
            initialCapabilities: .fullReplay,
            initialScreenLockState: .unlocked,
            clock: clock,
            initialConnection: conn1
        )
        let key1 = await canonical.currentSessionKey()
        _ = await canonical.acceptFrameMetadata(session: key1, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0)
        let proofE1 = BindingProof(connectionToken: "only-e1", verifiedAtNanoseconds: clock.nowNanoseconds(), validForNanoseconds: 60_000_000_000)
        #expect(await canonical.setBindingProof(proofE1, expectedSession: key1, expectedConnectionEpoch: 1) == true)
        #expect(await canonical.enableControl(capabilities: .fullReplay, expectedSession: key1, expectedConnectionEpoch: 1) == true)

        // 向量 A：规范会话拒绝无参数废弃 grantInputAuthorization
        #expect(await canonical.grantInputAuthorization() == nil)
        #expect(canonical.currentPermitSnapshot.isInputAuthorized == false)

        // 正常经受护栏入口授权后，调用废弃 setTransport(E2) 与 inputExecutor.setTransport(E2) 必须全部被规范会话拒绝
        let authSeq = try #require(await canonical.grantInputAuthorization(
            owner: .localUser,
            expectedSession: key1,
            expectedConnectionEpoch: 1,
            expectedAuthorizationSequence: 0
        ))
        let unattachedTransportE2 = ReplayInputTransport(connected: true, clock: clock)
        await canonical.setTransport(unattachedTransportE2)
        canonical.inputExecutor.setTransport(unattachedTransportE2)
        #expect(canonical.currentPermitSnapshot.connectionEpoch == 1)
        #expect(canonical.currentPermitSnapshot.activeConnectionID == conn1.connectionID)

        // 废弃旧 InputIntent 在规范会话上绝不被 resolveIntentAtEntry 改写为当前连接纪元
        let legacyIntent = InputIntent(
            session: key1,
            geometryID: 1,
            owner: .localUser,
            sequence: 1,
            action: .home,
            enqueuedAtNanoseconds: clock.nowNanoseconds(),
            authorizationSequence: authSeq
        )
        let legacyRes = canonical.inputExecutor.dispatchSynchronously(legacyIntent)
        #expect(legacyRes == .rejected(.staleSession(expected: 1, actual: 1)))
        #expect(unattachedTransportE2.receivedCommands.isEmpty)
        #expect(conn1.committedRecords.isEmpty)

        // 向量 B：规范会话同样拒绝废弃无护栏 updateControl(.ready) / setBindingProof / markRecovered(controlReady: true)
        _ = await canonical.disableControl(reason: "测试停控")
        await canonical.updateControl(state: .ready, capabilities: .fullReplay)
        #expect(canonical.currentPermitSnapshot.controlReady == false)
        await canonical.markRecovered(controlReady: true, capabilities: .fullReplay)
        #expect(canonical.currentPermitSnapshot.controlReady == false)
        await canonical.invalidateBinding(reason: "清空证明")
        await canonical.setBindingProof(proofE1)
        #expect(canonical.currentPermitSnapshot.bindingProof == nil)

        // 向量 C：废弃旧会话显式撤权后，updateControl(.ready) 绝不复活授权；setTransport(E2) 必须清空证明并撤权
        let legacyT1 = ReplayInputTransport(connected: true, clock: clock)
        let legacySession = DeviceSession(
            record: DeviceRecord(platform: .iOS, displayName: "旧兼容机", transport: .replay),
            isViewOnly: false,
            bindingRequired: true,
            initialCapabilities: .fullReplay,
            requiresExplicitAuthorization: false,
            clock: clock,
            transport: legacyT1
        )
        let legacyKey = await legacySession.currentSessionKey()
        _ = await legacySession.acceptFrameMetadata(session: legacyKey, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0)
        await legacySession.setBindingProof(proofE1)
        await legacySession.updateControl(state: .ready, capabilities: .fullReplay)
        #expect(legacySession.currentPermitSnapshot.isInputAuthorized == true)

        _ = await legacySession.revokeInputAuthorization(endActiveGestureIfTrusted: false)
        #expect(legacySession.currentPermitSnapshot.isInputAuthorized == false)
        await legacySession.updateControl(state: .ready, capabilities: .fullReplay)
        #expect(legacySession.currentPermitSnapshot.isInputAuthorized == false, "普通 updateControl(.ready) 绝不能复活显式撤权")

        let blockedAfterRevoke = legacySession.inputExecutor.dispatchSynchronously(
            InputIntent(session: legacyKey, geometryID: 1, owner: .localUser, sequence: 10, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())
        )
        #expect(!blockedAfterRevoke.wasDispatched)
        #expect(legacyT1.receivedCommands.isEmpty)

        // 旧会话经由 inputExecutor.setTransport / permitStateMachine.revokeAuthorization / lock->unlock 撤权后，同样不得由 updateControl(.ready) 复活
        for mode in ["executorSwap", "revokeKernel", "lockThenUnlock", "executorToggle"] {
            let tA = ReplayInputTransport(connected: true, clock: clock)
            let tB = ReplayInputTransport(connected: true, clock: clock)
            let ls = DeviceSession(
                record: DeviceRecord(platform: .iOS, displayName: "旧兼容-\(mode)", transport: .replay),
                isViewOnly: false,
                initialCapabilities: .fullReplay,
                requiresExplicitAuthorization: false,
                clock: clock,
                transport: tA
            )
            let lk = await ls.currentSessionKey()
            _ = await ls.acceptFrameMetadata(session: lk, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0)
            await ls.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(ls.currentPermitSnapshot.isInputAuthorized == true)

            switch mode {
            case "executorSwap", "executorToggle":
                ls.inputExecutor.setTransport(tB)
            case "revokeKernel":
                _ = ls.permitStateMachine.revokeAuthorization(allowTrustedCancel: false, reason: "内核直接撤权")
            case "lockThenUnlock":
                ls.setScreenLockState(.locked(reason: "锁屏"))
                ls.setScreenLockState(.unlocked)
            default:
                break
            }
            if mode == "executorToggle" {
                await ls.setViewOnly(true)
                await ls.setViewOnly(false)
            } else if mode == "executorSwap" {
                _ = await ls.acceptFrameMetadata(session: lk, frameID: 2, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0)
            }
            await ls.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(ls.currentPermitSnapshot.isInputAuthorized == false, "模式 \(mode) 下 updateControl(.ready) 不得自动复活已撤权会话")
        }
    }

    @Test("Round 1 P0-2 回归：相同 UUID 另一连接复用 CommitWriteCapability 与双机挂载同一连接实例均被阻断")
    func round1P0_2_commitWriteCapabilityAntiReplayAndExclusiveOwnership() throws {
        let clock = ManualClock(initialNanoseconds: 70_000_000_000)

        // 目标连接挂在已锁屏的目标状态机上
        let targetConn = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let targetMachine = DevicePermitStateMachine(
            configuration: DevicePermitStateMachine.Configuration(
                deviceID: UUID(),
                platform: .iOS,
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .locked(reason: "目标设备已锁屏")
            ),
            clock: clock,
            initialConnection: targetConn
        )

        // 1. 同一连接实例严禁同时挂载到第二台状态机（跨状态机独占归属）
        let secondMachineForSameInstance = DevicePermitStateMachine(
            configuration: DevicePermitStateMachine.Configuration(
                deviceID: UUID(),
                platform: .iOS,
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked
            ),
            clock: clock
        )
        #expect(secondMachineForSameInstance.attachControlConnection(targetConn) == nil)
        #expect(secondMachineForSameInstance.currentConnectionEpoch == 0)

        // 2. 另一台状态机上使用相同 connectionID 的自定义连接保存单次能力对象，跨连接实例或二次调用均必须返回 .notSent
        let duplicateIDConn = DuplicateIDConnection(sharedID: targetConn.connectionID)
        let secondaryMachine = DevicePermitStateMachine(
            configuration: DevicePermitStateMachine.Configuration(
                deviceID: UUID(),
                platform: .iOS,
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked
            ),
            clock: clock,
            initialConnection: duplicateIDConn
        )
        let secondarySession = secondaryMachine.currentSession
        #expect(secondaryMachine.acceptFrameMetadata(session: secondarySession, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0) != nil)
        #expect(secondaryMachine.enableControl(capabilities: .fullReplay, expectedSession: secondarySession, expectedConnectionEpoch: 1) == true)
        let secondaryCtx = secondaryMachine.currentInputContext(owner: .localUser)
        guard case .success(let tok) = secondaryMachine.issuePermitToken(
            for: InputIntent(context: secondaryCtx, sequence: 1, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())
        ) else {
            Issue.record("第二状态机自身签发应成功")
            return
        }
        guard case .committed = secondaryMachine.consumeAndCommit(tok) else {
            Issue.record("第二状态机自身提交应成功")
            return
        }

        let capturedCapability = try #require(duplicateIDConn.capturedCapabilityLock.withLock { $0 })
        let alternatePayload = InputCommandPayload(
            session: targetMachine.currentSession,
            connectionEpoch: targetMachine.currentConnectionEpoch,
            geometryID: 1,
            authorizationSequence: 1,
            gestureID: nil,
            sequence: 999,
            action: .home,
            protocolPoint: nil,
            videoPixelPoint: nil,
            binding: nil
        )
        // 即使 UUID 相同，跨实例或作用域外复用能力对象必须全部返回 .notSent 且目标收包为 0
        let replayOnTarget1 = targetConn.write(alternatePayload, capability: capturedCapability)
        let replayOnTarget2 = targetConn.write(alternatePayload, capability: capturedCapability)
        if case .notSent = replayOnTarget1 {} else { Issue.record("跨实例复用能力对象必须返回 .notSent，实际 \(replayOnTarget1)") }
        if case .notSent = replayOnTarget2 {} else { Issue.record("二次复用能力对象必须返回 .notSent，实际 \(replayOnTarget2)") }
        #expect(targetConn.committedRecords.isEmpty)
        #expect(targetConn.writeAttemptCount == 0)
        #expect(targetMachine.snapshot().commitSequence == 0)
    }

    @Test("Round 1 P1-1 回归：等锁期间时钟推进使同机证明过期后，排队写入与授权在锁内重新采样并拒绝")
    func round1P1_1_proofExpirySampledInsideAuthorityLock() async {
        let clock = ManualClock(initialNanoseconds: 80_000_000_000)
        let blockingConn = BlockingWriteConnection()
        let machine = DevicePermitStateMachine(
            configuration: DevicePermitStateMachine.Configuration(
                deviceID: UUID(),
                platform: .iOS,
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                bindingRequired: true,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked
            ),
            clock: clock,
            initialConnection: blockingConn
        )
        let session = machine.currentSession
        #expect(machine.acceptFrameMetadata(session: session, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0) != nil)
        let proof = BindingProof(connectionToken: "ttl-1s", verifiedAtNanoseconds: clock.nowNanoseconds(), validForNanoseconds: 1_000_000_000)
        #expect(machine.setBindingProof(proof, expectedSession: session, expectedConnectionEpoch: 1) == true)
        #expect(machine.enableControl(capabilities: .fullReplay, expectedSession: session, expectedConnectionEpoch: 1) == true)

        let ctx = machine.currentInputContext(owner: .localUser)
        guard case .success(let tok1) = machine.issuePermitToken(for: InputIntent(context: ctx, sequence: 1, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())),
              case .success(let tok2) = machine.issuePermitToken(for: InputIntent(context: ctx, sequence: 2, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())) else {
            Issue.record("两枚令牌均应签发成功")
            return
        }

        let t1 = Task.detached { machine.consumeAndCommit(tok1) }
        let entered: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: blockingConn.enteredFirstWrite.wait(timeout: .now() + 5.0) == .success)
            }
        }
        #expect(entered)

        // 第二条提交在证明仍有效时就发起，并阻塞等待 stateLock
        let t2Started = DispatchSemaphore(value: 0)
        let t2 = Task.detached {
            t2Started.signal()
            return machine.consumeAndCommit(tok2)
        }
        _ = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: t2Started.wait(timeout: .now() + 5.0) == .success)
            }
        }
        // 给第二线程进入锁等待队列的机会，然后推进时钟超过证明 TTL 并释放首笔写入
        try? await Task.sleep(for: .milliseconds(20))
        clock.advance(nanoseconds: 2_000_000_000)
        blockingConn.releaseFirstWrite.signal()

        let r1 = await t1.value
        let r2 = await t2.value
        if case .committed = r1 {} else { Issue.record("首笔在有效期内应提交成功：\(r1)") }
        #expect(r2 == .rejected(.bindingMissingOrExpired), "锁内重采时间必须发现证明已过期并拒绝第二笔，实际 \(r2)")
        #expect(blockingConn.writesLock.withLock { $0.count } == 1)
    }

    @Test("Round 1 P1-2 / P1-4 / P1-5 / P1-6 / P2-1 回归：无提权旁路、重建状态机令牌隔离、冻结与呈现边界、锁外回调及双版本广播")
    func round1P1_2_4_5_6_andP2_1_regressions() async throws {
        let clock = ManualClock(initialNanoseconds: 90_000_000_000)

        // 1. P1-2：beginRecoveredSessionAwaitingFirstFrame 清除旧证明且绝不凭空提升未开启能力
        let devID = UUID()
        let connA = ReplayControlConnection(initiallyOpen: true, clock: clock)
        var noHomeCaps = Capabilities.fullReplay
        noHomeCaps.home = .unavailable(reason: "禁用 Home")
        let machineA = DevicePermitStateMachine(
            configuration: DevicePermitStateMachine.Configuration(
                deviceID: devID,
                platform: .iOS,
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                bindingRequired: true,
                initialCapabilities: noHomeCaps,
                initialScreenLockState: .unlocked
            ),
            clock: clock,
            initialConnection: connA
        )
        let s1 = machineA.currentSession
        #expect(machineA.acceptFrameMetadata(session: s1, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0) != nil)
        let oldProof = BindingProof(connectionToken: "old-proof", verifiedAtNanoseconds: clock.nowNanoseconds(), validForNanoseconds: 60_000_000_000)
        #expect(machineA.setBindingProof(oldProof, expectedSession: s1, expectedConnectionEpoch: 1) == true)
        #expect(machineA.enableControl(capabilities: noHomeCaps, expectedSession: s1, expectedConnectionEpoch: 1) == true)

        // setViewOnly(false) 无 newCapabilities 参数，disableControl 同样不得将不可用控制能力反升为可用
        #expect(machineA.setViewOnly(false) == true)
        #expect(machineA.snapshot().capabilities.home.isAvailable == false)
        #expect(machineA.disableControl(reason: "测试降级", capabilities: .fullReplay) == true)
        #expect(machineA.snapshot().capabilities.home.isAvailable == false, "disableControl 绝不能提升原不可用能力")

        // beginRecoveredSessionAwaitingFirstFrame 尝试传 .fullReplay 绝不能提升 home 能力，且必清空旧 proof
        let s2 = machineA.beginRecoveredSessionAwaitingFirstFrame(capabilities: .fullReplay)
        #expect(s2.generation == 2)
        #expect(machineA.snapshot().bindingProof == nil)
        #expect(machineA.snapshot().controlReady == false)
        #expect(machineA.snapshot().capabilities.home.isAvailable == false)

        // 2. P1-4：同 deviceID 重建两台状态机，旧机 tokenID=1 严禁销毁新机自己的 tokenID=1
        let sameDevID = UUID()
        let cM1 = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let cM2 = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let cfgSame = DevicePermitStateMachine.Configuration(
            deviceID: sameDevID,
            platform: .iOS,
            isViewOnly: false,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: .fullReplay,
            initialScreenLockState: .unlocked
        )
        let m1 = DevicePermitStateMachine(configuration: cfgSame, clock: clock, initialConnection: cM1)
        let m2 = DevicePermitStateMachine(configuration: cfgSame, clock: clock, initialConnection: cM2)
        #expect(m1.instanceID != m2.instanceID)
        for m in [m1, m2] {
            let s = m.currentSession
            #expect(m.acceptFrameMetadata(session: s, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0) != nil)
            #expect(m.enableControl(capabilities: .fullReplay, expectedSession: s, expectedConnectionEpoch: 1) == true)
        }
        let intentM1 = InputIntent(context: m1.currentInputContext(owner: .localUser), sequence: 1, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())
        let intentM2 = InputIntent(context: m2.currentInputContext(owner: .localUser), sequence: 1, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())
        #expect(intentM1.context != intentM2.context, "同 deviceID 不同状态机实例的 InputContext 绝不能相等（P0-3）")
        if case .failure(.staleSession) = m2.issuePermitToken(for: intentM1) {} else {
            Issue.record("旧状态机实例创建的 InputIntent 严禁在新重建同设备状态机上重新签发")
        }
        guard case .success(let tokM1) = m1.issuePermitToken(for: intentM1),
              case .success(let tokM2) = m2.issuePermitToken(for: intentM2) else {
            Issue.record("两台同 deviceID 状态机均应各自签出 tokenID=1")
            return
        }
        #expect(tokM1.tokenID == 1 && tokM2.tokenID == 1)
        #expect(tokM1 != tokM2, "不同状态机实例签出的令牌绝不能相等")
        // 把 m1 的令牌投喂给 m2：必拒，且绝不烧毁 m2 自己的 tokenID=1！
        #expect(m2.consumeAndCommit(tokM1) == .rejected(.permitTokenRevokedOrUnknown(tokenID: tokM1.tokenID)))
        guard case .committed = m2.consumeAndCommit(tokM2) else {
            Issue.record("外来同编号令牌不得污染本机令牌池，m2 自己的 tokM2 必须提交成功")
            return
        }
        #expect(cM2.committedRecords.count == 1)

        // 3. P1-5：旋转冻结后携带冻结前几何/时间戳/冻结代次的在途同方向旧帧不得解除冻结；clearPresentation 前迟到帧 2 回执被拒
        let cP15 = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let mP15 = DevicePermitStateMachine(
            configuration: DevicePermitStateMachine.Configuration(
                deviceID: UUID(),
                platform: .iOS,
                isViewOnly: false,
                authorizationPolicy: .explicitGrantRequired,
                requiresPresentationEvidence: true,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked
            ),
            clock: clock,
            initialConnection: cP15
        )
        let p15Sess = mP15.currentSession
        let p15Surf = SurfaceBindingKey(windowID: "win-p15", surfaceID: UUID(), bindingGeneration: 1, deviceID: mP15.deviceID)
        #expect(mP15.bindSurface(p15Surf, allowTrustedCancel: false) == true)
        let preFreezeTS = clock.nowNanoseconds()
        let f1 = try #require(mP15.acceptFrameMetadata(session: p15Sess, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0, receivedAtNanoseconds: preFreezeTS))
        clock.advance(nanoseconds: 1_000_000)
        let f2 = try #require(mP15.acceptFrameMetadata(session: p15Sess, frameID: 2, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0, receivedAtNanoseconds: clock.nowNanoseconds()))
        clock.advance(nanoseconds: 1_000_000)
        #expect(mP15.recordPresentation(PresentationReceipt(binding: p15Surf, session: p15Sess, frameID: f1.frameID, geometryID: f1.geometryID, producedAtNanoseconds: f1.producedAtNanoseconds, presentedAtNanoseconds: clock.nowNanoseconds())).wasAccepted)
        let preClearFrame2Receipt = PresentationReceipt(
            binding: p15Surf,
            session: p15Sess,
            frameID: f2.frameID,
            geometryID: f2.geometryID,
            producedAtNanoseconds: f2.producedAtNanoseconds,
            presentedAtNanoseconds: clock.nowNanoseconds() + 500_000,
            presentationClearEpoch: mP15.snapshot().presentationClearEpoch
        )
        clock.advance(nanoseconds: 5_000_000)
        #expect(mP15.clearPresentation(clearExpectedBinding: false, allowTrustedCancel: false) == true)
        // 清空前已生成但迟到的帧 2 回执（即使换用更大时间戳或省略 epoch）必须被拒！
        #expect(mP15.recordPresentation(preClearFrame2Receipt).wasAccepted == false)
        let bumpedTimestampFrame2 = PresentationReceipt(
            binding: p15Surf,
            session: p15Sess,
            frameID: f2.frameID,
            geometryID: f2.geometryID,
            producedAtNanoseconds: f2.producedAtNanoseconds,
            presentedAtNanoseconds: clock.nowNanoseconds() + 9_000_000
        )
        #expect(mP15.recordPresentation(bumpedTimestampFrame2).wasAccepted == false)
        #expect(mP15.grantAuthorization(owner: .localUser, expectedSession: p15Sess, expectedConnectionEpoch: 1, expectedAuthorizationSequence: mP15.currentAuthorizationSequence) == nil)

        // 旋转冻结在途旧帧边界
        let preFreezeGeo = mP15.currentGeometryID
        let preFreezeEpoch = mP15.snapshot().geometryFreezeEpoch
        clock.advance(nanoseconds: 5_000_000)
        mP15.freezeVideoInputForGeometryTransition(allowTrustedCancel: false)
        #expect(mP15.snapshot().videoInputFrozen == true)
        // 携带冻结前几何 / 冻结前时间戳 / 冻结前或未来 freezeEpoch 的更高帧号在途帧均不得解除冻结！
        #expect(mP15.acceptFrameMetadata(session: p15Sess, frameID: 3, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0, expectedGeometryID: preFreezeGeo) == nil)
        #expect(mP15.acceptFrameMetadata(session: p15Sess, frameID: 3, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0, expectedFreezeEpoch: preFreezeEpoch) == nil)
        #expect(mP15.acceptFrameMetadata(session: p15Sess, frameID: 3, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0, expectedFreezeEpoch: preFreezeEpoch + 99) == nil)
        #expect(mP15.acceptFrameMetadata(session: p15Sess, frameID: 3, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0, receivedAtNanoseconds: preFreezeTS) == nil)
        #expect(mP15.snapshot().videoInputFrozen == true)
        // 携带冻结后时间与新 freezeEpoch 的帧 3 才正常解除冻结；但 producedAt 早于帧生产时间的异常回执仍被拒
        clock.advance(nanoseconds: 5_000_000)
        let f3 = try #require(mP15.acceptFrameMetadata(session: p15Sess, frameID: 3, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0, expectedFreezeEpoch: mP15.snapshot().geometryFreezeEpoch, receivedAtNanoseconds: clock.nowNanoseconds()))
        #expect(mP15.snapshot().videoInputFrozen == false)
        #expect(mP15.recordPresentation(PresentationReceipt(binding: p15Surf, session: p15Sess, frameID: f3.frameID, geometryID: f3.geometryID, producedAtNanoseconds: f3.producedAtNanoseconds - 1, presentedAtNanoseconds: clock.nowNanoseconds())).wasAccepted == false)
        #expect(mP15.recordPresentation(PresentationReceipt(binding: p15Surf, session: p15Sess, frameID: f3.frameID, geometryID: f3.geometryID, producedAtNanoseconds: f3.producedAtNanoseconds, presentedAtNanoseconds: clock.nowNanoseconds(), presentationClearEpoch: mP15.snapshot().presentationClearEpoch)).wasAccepted)
        // ABA 重绑（A -> B -> clear -> A）：切离 A 时已记录 A 的高水位，回到 A 严禁重放旧帧 3
        let p15SurfB = SurfaceBindingKey(windowID: "win-p15-b", surfaceID: UUID(), bindingGeneration: 2, deviceID: mP15.deviceID)
        #expect(mP15.bindSurface(p15SurfB, allowTrustedCancel: false) == true)
        #expect(mP15.clearPresentation(clearExpectedBinding: true, allowTrustedCancel: false) == true)
        #expect(mP15.bindSurface(p15Surf, allowTrustedCancel: false) == true)
        clock.advance(nanoseconds: 5_000_000)
        #expect(mP15.recordPresentation(PresentationReceipt(binding: p15Surf, session: p15Sess, frameID: f3.frameID, geometryID: f3.geometryID, producedAtNanoseconds: f3.producedAtNanoseconds, presentedAtNanoseconds: clock.nowNanoseconds())).wasAccepted == false)

        // 4. P1-6：ReplayControlConnection 公开回调 onCommittedRecord 严格在权威锁外执行，阻塞期间并发读状态机快照绝不阻塞
        let enteredCallback = DispatchSemaphore(value: 0)
        let releaseCallback = DispatchSemaphore(value: 0)
        let cbConn = ReplayControlConnection(initiallyOpen: true, clock: clock) { _ in
            enteredCallback.signal()
            _ = releaseCallback.wait(timeout: .now() + 5.0)
        }
        let cbMachine = DevicePermitStateMachine(
            configuration: DevicePermitStateMachine.Configuration(
                deviceID: UUID(),
                platform: .iOS,
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked
            ),
            clock: clock,
            initialConnection: cbConn
        )
        let cbSess = cbMachine.currentSession
        #expect(cbMachine.acceptFrameMetadata(session: cbSess, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0) != nil)
        #expect(cbMachine.enableControl(capabilities: .fullReplay, expectedSession: cbSess, expectedConnectionEpoch: 1) == true)
        guard case .success(let cbTok) = cbMachine.issuePermitToken(
            for: InputIntent(context: cbMachine.currentInputContext(owner: .localUser), sequence: 1, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())
        ) else {
            Issue.record("签发失败")
            return
        }
        guard case .committed = cbMachine.consumeAndCommit(cbTok) else {
            Issue.record("提交应立即完成而不等待外部观察者回调")
            return
        }
        let reachedCallback: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: enteredCallback.wait(timeout: .now() + 5.0) == .success)
            }
        }
        #expect(reachedCallback)
        // 在回调仍阻塞期间，另一线程读取权威状态机快照必须立即返回（0 阻塞、0 死锁）！
        let snapDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = cbMachine.snapshot()
            snapDone.signal()
        }
        let readerFinishedWhileCallbackBlocked: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: snapDone.wait(timeout: .now() + 2.0) == .success)
            }
        }
        releaseCallback.signal()
        #expect(readerFinishedWhileCallbackBlocked == true)

        // 5. P2-1：SnapshotBroadcaster 双版本单调（编排版本倒退被拦截）且过期 markRecovered 绝不改写编排态
        let p21Rec = DeviceRecord(platform: .iOS, verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "ORIG-ID"), displayName: "Before", transport: .replay)
        let p21Conn = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let p21Session = DeviceSession(
            record: p21Rec,
            isViewOnly: false,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: .fullReplay,
            initialScreenLockState: .unlocked,
            clock: clock,
            initialConnection: p21Conn
        )
        let beforeSnap = p21Session.currentSnapshot
        let blockOldPublish = DispatchSemaphore(value: 0)
        let oldPublishEntered = DispatchSemaphore(value: 0)
        p21Session.snapshotBroadcaster.publish {
            oldPublishEntered.signal()
            _ = blockOldPublish.wait(timeout: .now() + 5.0)
            return (beforeSnap, beforeSnap.permitStateRevision, beforeSnap.orchestrationRevision)
        }
        _ = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: oldPublishEntered.wait(timeout: .now() + 5.0) == .success)
            }
        }
        await p21Session.updateRecord { $0.displayName = "After" }
        let stream = await p21Session.snapshots()
        var iterator = stream.makeAsyncIterator()
        let firstSnap = try #require(await iterator.next())
        #expect(firstSnap.record.displayName == "After")
        blockOldPublish.signal()
        // 触发一次新的推进，核对订阅者绝不收到倒退的 "Before"
        await p21Session.updateRecord { $0.displayName = "Final" }
        var seenNames: [String] = [firstSnap.record.displayName]
        while let nextSnap = await iterator.next() {
            seenNames.append(nextSnap.record.displayName)
            if nextSnap.record.displayName == "Final" { break }
        }
        #expect(!seenNames.contains("Before"), "订阅者绝不能收到编排版本倒退的旧快照 Before：\(seenNames)")

        // 断开后携过期护栏调用 markRecovered -> 返回 false 且编排态保持离线、身份不被覆盖
        let staleSession = await p21Session.currentSessionKey()
        await p21Session.disconnect(reason: "测试断线")
        let recovered = await p21Session.markRecovered(
            verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "UNEXPECTED-ID"),
            controlReady: true,
            expectedSession: staleSession,
            expectedConnectionEpoch: 1
        )
        #expect(recovered == false)
        #expect(p21Session.currentSnapshot.isOnline == false)
        #expect(p21Session.currentSnapshot.record.verifiedIdentity?.unsafeRawValue == "ORIG-ID")

        // 当 markRecovered / enableControl 在清理手势时遇到 deliveryUnknown 返回 false，状态版本已推进，订阅者仍必须收到故障快照
        for mode in ["recover", "enable"] {
            let fConn = ReplayControlConnection(initiallyOpen: true, clock: clock)
            let fRec = DeviceRecord(platform: .iOS, displayName: "故障广播-\(mode)", transport: .replay)
            let fSess = DeviceSession(record: fRec, isViewOnly: false, authorizationPolicy: .authorizedUntilRevoked, initialCapabilities: .fullReplay, initialScreenLockState: .unlocked, clock: clock, initialConnection: fConn)
            let fk = await fSess.currentSessionKey()
            _ = await fSess.acceptFrameMetadata(session: fk, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0)
            #expect(await fSess.enableControl(capabilities: .fullReplay, expectedSession: fk, expectedConnectionEpoch: 1) == true)
            let fRouter = InputRouter(clock: clock)
            fRouter.register(session: fSess)
            #expect(fRouter.beginGesture(on: fRec.id, viewPoint: CGPoint(x: 150, y: 300), viewport: SurfaceViewport(boundsSize: CGSize(width: 300, height: 650))).gestureID != nil)
            var fIter = (await fSess.snapshots()).makeAsyncIterator()
            let initialSnap = try #require(await fIter.next())
            var noDrag = Capabilities.fullReplay
            noDrag.drag = .unavailable(reason: "下调 drag")
            fConn.setNextWriteOutcome(.deliveryUnknown(reason: "清理写入结果不明"))
            let applied: Bool
            if mode == "recover" {
                applied = await fSess.markRecovered(controlReady: true, capabilities: noDrag, expectedSession: fk, expectedConnectionEpoch: 1)
            } else {
                applied = await fSess.enableControl(capabilities: noDrag, expectedSession: fk, expectedConnectionEpoch: 1)
            }
            #expect(applied == false)
            #expect(fConn.isOpen == false)
            var faultSnap: SessionSnapshot? = nil
            for _ in 0..<8 {
                let candidate = try #require(await fIter.next())
                #expect(candidate.permitStateRevision >= initialSnap.permitStateRevision)
                if candidate.permitStateRevision > initialSnap.permitStateRevision {
                    faultSnap = candidate
                    break
                }
            }
            let resolvedFault = try #require(faultSnap)
            #expect(resolvedFault.permitStateRevision > initialSnap.permitStateRevision)
            #expect(resolvedFault.controlState.isReady == false)
        }
    }

    @Test("Round 1 P1-3 回归：Phase 1/2 切设备竞态、配额耗尽 endGesture 失败及 markRecovered 下调 drag 均不留远端按下态")
    func round1P1_3_gestureRaceAndFailureNeverStrandsRemoteFinger() async throws {
        let clock = ManualClock(initialNanoseconds: 95_000_000_000)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 650))

        // 场景 A：beginGesture 停在 Phase 1 与 Phase 2 之间时另一线程切换目标 -> 原设备不得残留按下态且后续 move 被拒
        let recA = DeviceRecord(platform: .iOS, displayName: "A", transport: .replay)
        let recB = DeviceRecord(platform: .android, displayName: "B", transport: .replay)
        let connA = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let connB = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let sessA = DeviceSession(record: recA, isViewOnly: false, authorizationPolicy: .authorizedUntilRevoked, initialCapabilities: .fullReplay, initialScreenLockState: .unlocked, clock: clock, initialConnection: connA)
        let sessB = DeviceSession(record: recB, isViewOnly: false, authorizationPolicy: .authorizedUntilRevoked, initialCapabilities: .fullReplay, initialScreenLockState: .unlocked, clock: clock, initialConnection: connB)
        for s in [sessA, sessB] {
            let k = await s.currentSessionKey()
            _ = await s.acceptFrameMetadata(session: k, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0)
            #expect(await s.enableControl(capabilities: .fullReplay, expectedSession: k, expectedConnectionEpoch: 1) == true)
        }
        let router = InputRouter(clock: clock)
        router.register(session: sessA)
        router.register(session: sessB)
        router.selectDevice(recA.id)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        sessA.inputExecutor.setBeforeCriticalSectionCheckHook { intent in
            if case .touchDown = intent.action {
                entered.signal()
                _ = release.wait(timeout: .now() + 5.0)
            }
        }
        let beginTask = Task.detached {
            router.beginGesture(on: recA.id, viewPoint: CGPoint(x: 150, y: 300), viewport: viewport)
        }
        let reached: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: entered.wait(timeout: .now() + 5.0) == .success)
            }
        }
        #expect(reached)
        // 在 Phase 1 与 Phase 2 之间切换选中设备至 B
        router.selectDevice(recB.id)
        release.signal()
        let (gid, beginResult) = await beginTask.value
        sessA.inputExecutor.setBeforeCriticalSectionCheckHook(nil)
        #expect(gid == nil)
        #expect(!beginResult.wasDispatched)
        #expect(sessA.permitStateMachine.hasActiveGesture == false, "切目标后原设备绝不能残留按下态")

        // 场景 B：maxTrackedIntentsPerEpoch = 1 导致 endGesture 因配额耗尽被拒 -> 自动经权威内核发 touchCancel 清理，不留悬空按下态
        let recQuota = DeviceRecord(platform: .iOS, displayName: "配额机", transport: .replay)
        let connQuota = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let sessQuota = DeviceSession(
            record: recQuota,
            isViewOnly: false,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: .fullReplay,
            initialScreenLockState: .unlocked,
            clock: clock,
            initialConnection: connQuota,
            maxTrackedIntentsPerEpoch: 1
        )
        let kQ = await sessQuota.currentSessionKey()
        _ = await sessQuota.acceptFrameMetadata(session: kQ, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0)
        #expect(await sessQuota.enableControl(capabilities: .fullReplay, expectedSession: kQ, expectedConnectionEpoch: 1) == true)
        let qRouter = InputRouter(clock: clock)
        qRouter.register(session: sessQuota)
        qRouter.selectDevice(recQuota.id)

        let (qGID, qDownRes) = qRouter.beginGesture(on: recQuota.id, viewPoint: CGPoint(x: 150, y: 300), viewport: viewport)
        #expect(qDownRes.wasDispatched)
        let unwrappedQGID = try #require(qGID)
        #expect(sessQuota.permitStateMachine.hasActiveGesture == true)

        let qEndRes = qRouter.endGesture(gestureID: unwrappedQGID, viewPoint: CGPoint(x: 180, y: 350), viewport: viewport)
        #expect(qEndRes == .rejected(.permitCapacityExceeded))
        #expect(sessQuota.permitStateMachine.hasActiveGesture == false, "endGesture 失败后必须立即经权威内核收尾，绝不残留按下态")
        #expect(connQuota.committedRecords.last?.payload.action == .touchCancel)

        // 场景 C：markRecovered 下调 drag 能力时清理活跃手势，绝不留远端按下态
        let recDrag = DeviceRecord(platform: .iOS, displayName: "降级机", transport: .replay)
        let connDrag = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let sessDrag = DeviceSession(record: recDrag, isViewOnly: false, authorizationPolicy: .authorizedUntilRevoked, initialCapabilities: .fullReplay, initialScreenLockState: .unlocked, clock: clock, initialConnection: connDrag)
        let kD = await sessDrag.currentSessionKey()
        _ = await sessDrag.acceptFrameMetadata(session: kD, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0)
        #expect(await sessDrag.enableControl(capabilities: .fullReplay, expectedSession: kD, expectedConnectionEpoch: 1) == true)
        let dRouter = InputRouter(clock: clock)
        dRouter.register(session: sessDrag)
        let (dGID, dDownRes) = dRouter.beginGesture(on: recDrag.id, viewPoint: CGPoint(x: 150, y: 300), viewport: viewport)
        #expect(dDownRes.wasDispatched && dGID != nil)
        #expect(sessDrag.permitStateMachine.hasActiveGesture == true)

        var noDragCaps = Capabilities.fullReplay
        noDragCaps.drag = .unavailable(reason: "恢复期下调 drag")
        #expect(await sessDrag.markRecovered(controlReady: true, capabilities: noDragCaps, expectedSession: kD, expectedConnectionEpoch: 1) == true)
        #expect(sessDrag.permitStateMachine.hasActiveGesture == false, "markRecovered 移除 drag 能力时必须清理活跃手势")
        #expect(connDrag.committedRecords.last?.payload.action == .touchCancel)

        // 场景 D：同 deviceID 重注册新 DeviceSession 实例时，先清理旧会话的活跃手势，绝不留悬空按下态
        let sharedDevID = UUID()
        let rRec1 = DeviceRecord(id: sharedDevID, platform: .iOS, displayName: "旧实例", transport: .replay)
        let rRec2 = DeviceRecord(id: sharedDevID, platform: .iOS, displayName: "新实例", transport: .replay)
        let rConn1 = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let rConn2 = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let rSess1 = DeviceSession(record: rRec1, isViewOnly: false, authorizationPolicy: .authorizedUntilRevoked, initialCapabilities: .fullReplay, initialScreenLockState: .unlocked, clock: clock, initialConnection: rConn1)
        let rSess2 = DeviceSession(record: rRec2, isViewOnly: false, authorizationPolicy: .authorizedUntilRevoked, initialCapabilities: .fullReplay, initialScreenLockState: .unlocked, clock: clock, initialConnection: rConn2)
        for s in [rSess1, rSess2] {
            let k = await s.currentSessionKey()
            _ = await s.acceptFrameMetadata(session: k, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0)
            #expect(await s.enableControl(capabilities: .fullReplay, expectedSession: k, expectedConnectionEpoch: 1) == true)
        }
        let rRouter = InputRouter(clock: clock)
        rRouter.register(session: rSess1)
        #expect(rRouter.beginGesture(on: sharedDevID, viewPoint: CGPoint(x: 150, y: 300), viewport: viewport).gestureID != nil)
        #expect(rSess1.permitStateMachine.hasActiveGesture == true)
        rRouter.register(session: rSess2)
        #expect(rSess1.permitStateMachine.hasActiveGesture == false, "重注册新会话实例必须先清理旧实例活跃手势")
        #expect(rConn1.isOpen == false)
    }

    // MARK: - 6. PR #33 Round 2 全部 12 项独立复审发现专项回归（3 P0 + 6 P1 + 3 P2）

    private final class PrePinInterleavingClock: MonotonicClock, @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        func setNextHook(_ hook: (@Sendable () -> Void)?) {
            lock.withLock { $0 = hook }
        }
        func nowNanoseconds() -> UInt64 {
            let hook = lock.withLock { h -> (@Sendable () -> Void)? in
                let cur = h
                h = nil
                return cur
            }
            hook?()
            return 100
        }
    }

    @Test("Round 2 P0-1/P0-2/P0-3 与 P1-1 回归：直挂连接禁自动授权、断连不回写旧 A、重建实例拒旧意图、换连接禁合成旧几何")
    @available(*, deprecated, message: "专门覆盖 PR 2 废弃兼容垫片的替换连接与撤权隔离边界")
    func round2P0_andLegacySyntheticFrameRegressions() async throws {
        let clock = ManualClock(initialNanoseconds: 120_000_000_000)
        let size = PixelSize(width: 300, height: 600)

        // 1. P0-1：旧会话直接 attachControlConnection(C) 后接新帧并 updateControl(.ready)，绝不自动复活授权
        let recP01 = DeviceRecord(platform: .iOS, displayName: "P0-1机", transport: .replay)
        let tA = ReplayInputTransport(connected: true, clock: clock)
        let cNew = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let legacyAttach = DeviceSession(record: recP01, isViewOnly: false, initialCapabilities: .fullReplay, clock: clock, transport: tA)
        let k01 = legacyAttach.permitStateMachine
        _ = await legacyAttach.acceptFrameMetadata(session: k01.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0)
        await legacyAttach.updateControl(state: .ready)
        #expect(k01.snapshot().isInputAuthorized == true)
        #expect(legacyAttach.attachControlConnection(cNew) != nil)
        _ = await legacyAttach.acceptFrameMetadata(session: k01.currentSession, frameID: 2, sourceSize: size, orientation: .portrait0)
        await legacyAttach.updateControl(state: .ready, capabilities: .fullReplay)
        #expect(k01.snapshot().isInputAuthorized == false, "直接 attachControlConnection 替换连接后 updateControl(.ready) 严禁自动复活授权")
        #expect(legacyAttach.inputExecutor.dispatchSynchronously(
            InputIntent(context: k01.currentInputContext(), sequence: 1, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())
        ).wasDispatched == false)
        #expect(cNew.committedRecords.isEmpty)

        // 2. P0-2：A 启动 -> inputExecutor.setTransport(B) -> detach -> updateControl(.ready) 绝不可从过期副本回写到 A
        let origA = ReplayInputTransport(connected: true, clock: clock)
        let replB = ReplayInputTransport(connected: true, clock: clock)
        let sP02 = DeviceSession(record: DeviceRecord(platform: .iOS, displayName: "P0-2机", transport: .replay), isViewOnly: false, initialCapabilities: .fullReplay, clock: clock, transport: origA)
        let k02 = sP02.permitStateMachine
        _ = await sP02.acceptFrameMetadata(session: k02.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0)
        await sP02.updateControl(state: .ready)
        #expect(sP02.inputExecutor.dispatchSynchronously(InputIntent(context: k02.currentInputContext(), sequence: 1, action: .home, enqueuedAtNanoseconds: 1)).wasDispatched == true)
        #expect(origA.receivedCommands.count == 1 && replB.receivedCommands.isEmpty)

        sP02.inputExecutor.setTransport(replB)
        _ = await sP02.acceptFrameMetadata(session: k02.currentSession, frameID: 2, sourceSize: size, orientation: .portrait0)
        await sP02.updateControl(state: .ready)
        let gB = k02.grantAuthorization(owner: .localUser, expectedSession: k02.currentSession, expectedConnectionEpoch: k02.currentConnectionEpoch, expectedAuthorizationSequence: k02.currentAuthorizationSequence)
        #expect(gB != nil)
        #expect(sP02.inputExecutor.dispatchSynchronously(InputIntent(context: k02.currentInputContext(), sequence: 2, action: .home, enqueuedAtNanoseconds: 2)).wasDispatched == true)
        #expect(origA.receivedCommands.count == 1 && replB.receivedCommands.count == 1)

        _ = sP02.detachControlConnection(allowTrustedCancel: false)
        _ = await sP02.acceptFrameMetadata(session: k02.currentSession, frameID: 3, sourceSize: size, orientation: .portrait0)
        await sP02.updateControl(state: .ready)
        #expect(k02.activeConnectionID == nil, "detach 后绝不能借过期旧副本把已替换的传输 A 重新挂回")
        #expect(k02.grantAuthorization(owner: .localUser, expectedSession: k02.currentSession, expectedConnectionEpoch: k02.currentConnectionEpoch, expectedAuthorizationSequence: k02.currentAuthorizationSequence) == nil)
        #expect(origA.receivedCommands.count == 1 && replB.receivedCommands.count == 1)

        // 3. P0-3：deliveryUnknown 后同 deviceID 重建新状态机实例，原 InputIntent 在新实例签发阶段即被拒绝
        let rebuildID = UUID()
        let recRebuild = DeviceRecord(id: rebuildID, platform: .iOS, displayName: "重建机", transport: .replay)
        let connOld = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let connNew = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let sessOld = DeviceSession(record: recRebuild, isViewOnly: false, authorizationPolicy: .authorizedUntilRevoked, initialCapabilities: .fullReplay, initialScreenLockState: .unlocked, clock: clock, initialConnection: connOld)
        let sessNew = DeviceSession(record: recRebuild, isViewOnly: false, authorizationPolicy: .authorizedUntilRevoked, initialCapabilities: .fullReplay, initialScreenLockState: .unlocked, clock: clock, initialConnection: connNew)
        for s in [sessOld, sessNew] {
            let k = await s.currentSessionKey()
            _ = await s.acceptFrameMetadata(session: k, frameID: 1, sourceSize: size, orientation: .portrait0)
            #expect(await s.enableControl(capabilities: .fullReplay, expectedSession: k, expectedConnectionEpoch: 1) == true)
        }
        let originalIntent = InputIntent(context: sessOld.permitStateMachine.currentInputContext(), sequence: 10, action: .home, enqueuedAtNanoseconds: clock.nowNanoseconds())
        #expect(originalIntent.context != sessNew.permitStateMachine.currentInputContext())
        connOld.setNextWriteOutcome(.deliveryUnknown(reason: "写入结果不明"))
        if case .deliveryUnknown = sessOld.inputExecutor.dispatchSynchronously(originalIntent) {} else {
            Issue.record("旧实例应返回 .deliveryUnknown")
        }
        let replayOnNew = sessNew.inputExecutor.dispatchSynchronously(originalIntent)
        #expect(!replayOnNew.wasDispatched, "同 deviceID 重建新状态机严禁重新签发或执行旧实例的 InputIntent")
        #expect(connNew.committedRecords.isEmpty)

        // 4. P1-1：换到 B 后切仅投屏再恢复（未收到 B 的任何新帧），严禁借 A 的旧几何合成新代次帧解锁授权
        let swapA = ReplayInputTransport(connected: true, clock: clock)
        let swapB = ReplayInputTransport(connected: true, clock: clock)
        let sSwap = DeviceSession(record: DeviceRecord(platform: .iOS, displayName: "换源机", transport: .replay), isViewOnly: false, initialCapabilities: .fullReplay, clock: clock, transport: swapA)
        let kSwap = sSwap.permitStateMachine
        _ = await sSwap.acceptFrameMetadata(session: kSwap.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0)
        await sSwap.updateControl(state: .ready)
        await sSwap.setTransport(swapB)
        await sSwap.setViewOnly(true)
        await sSwap.setViewOnly(false)
        await sSwap.updateControl(state: .ready, capabilities: .fullReplay)
        #expect(kSwap.snapshot().requiresFreshFrameForControl == true, "更换传输后未收到 B 的真实新帧，严禁合成帧清除 fresh-frame 要求")
        #expect(kSwap.snapshot().controlReady == false)
        #expect(kSwap.grantAuthorization(owner: .localUser, expectedSession: kSwap.currentSession, expectedConnectionEpoch: kSwap.currentConnectionEpoch, expectedAuthorizationSequence: kSwap.currentAuthorizationSequence) == nil)
        #expect(swapB.receivedCommands.isEmpty)
    }

    @Test("Round 2 P1-2/P1-3/P1-4/P1-5/P1-6 与 P2-1/P2-2/P2-3 回归：登记前取消、多路由迟到结束、历史帧时间边界、旧回调异步、工作台与普通故障广播")
    @available(*, deprecated, message: "包含旧 ReplayInputTransport 异步观察者边界回归")
    @MainActor
    func round2P1_andP2_regressions() async throws {
        let size = PixelSize(width: 300, height: 600)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 600))

        // 1. P1-2：beginGesture 登记前窗口内执行 A->nil->A、cancelActiveGesture、unregister->register 均必须阻断且 0 写入
        for mode in ["ABA", "cancel", "unregister-register"] {
            let pClock = PrePinInterleavingClock()
            let devRec = DeviceRecord(platform: .iOS, displayName: "P1-2-\(mode)", transport: .replay)
            let conn = ReplayControlConnection(initiallyOpen: true)
            let sess = DeviceSession(record: devRec, isViewOnly: false, authorizationPolicy: .authorizedUntilRevoked, initialCapabilities: .fullReplay, initialScreenLockState: .unlocked, initialConnection: conn)
            let k = await sess.currentSessionKey()
            _ = await sess.acceptFrameMetadata(session: k, frameID: 1, sourceSize: size, orientation: .portrait0)
            #expect(await sess.enableControl(capabilities: .fullReplay, expectedSession: k, expectedConnectionEpoch: 1) == true)
            let router = InputRouter(clock: pClock)
            router.register(session: sess)
            router.selectDevice(devRec.id)
            pClock.setNextHook {
                switch mode {
                case "ABA":
                    router.selectDevice(nil)
                    router.selectDevice(devRec.id)
                case "cancel":
                    router.cancelActiveGesture()
                case "unregister-register":
                    router.unregister(deviceID: devRec.id)
                    router.register(session: sess)
                    router.selectDevice(devRec.id)
                default:
                    break
                }
            }
            let (gid, res) = router.beginGesture(on: devRec.id, viewPoint: CGPoint(x: 150, y: 300), viewport: viewport)
            #expect(gid == nil && !res.wasDispatched, "模式 \(mode) 登记前取消必须中止按下")
            #expect(sess.permitStateMachine.hasActiveGesture == false)
            #expect(conn.committedRecords.isEmpty)
        }

        // 2. P1-3：旋转后路由二发起新按下，路由一迟到 endGesture 返回 geometryMismatch 但绝不误杀路由二的新手势或关闭连接
        let conn13 = ReplayControlConnection(initiallyOpen: true)
        let rec13 = DeviceRecord(platform: .iOS, displayName: "P1-3双路由机", transport: .replay)
        let sess13 = DeviceSession(record: rec13, isViewOnly: false, authorizationPolicy: .authorizedUntilRevoked, initialCapabilities: .fullReplay, initialScreenLockState: .unlocked, initialConnection: conn13)
        let k13 = sess13.permitStateMachine
        _ = k13.acceptFrameMetadata(session: k13.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0)
        #expect(k13.enableControl(capabilities: .fullReplay, expectedSession: k13.currentSession, expectedConnectionEpoch: 1) == true)
        let router1 = InputRouter()
        let router2 = InputRouter()
        router1.register(session: sess13)
        router2.register(session: sess13)
        let (oldGID, oldDown) = router1.beginGesture(on: rec13.id, viewPoint: CGPoint(x: 150, y: 300), viewport: viewport)
        #expect(oldDown.wasDispatched && oldGID != nil)
        _ = k13.acceptFrameMetadata(session: k13.currentSession, frameID: 2, sourceSize: size, orientation: .landscape90)
        let (newGID, newDown) = router2.beginGesture(on: rec13.id, viewPoint: CGPoint(x: 150, y: 300), viewport: viewport)
        #expect(newDown.wasDispatched && newGID != nil)
        let staleEnd = router1.endGesture(gestureID: try #require(oldGID), viewPoint: CGPoint(x: 150, y: 300), viewport: viewport)
        if case .rejected(.geometryMismatch) = staleEnd {} else { Issue.record("旧路由迟到结束应返回 geometryMismatch，实际 \(staleEnd)") }
        #expect(conn13.isOpen == true, "旧路由迟到结束绝不能关闭健康连接")
        #expect(k13.hasActiveGesture == true, "旧路由迟到结束绝不能清掉路由二的新活跃手势")

        // 3. P1-4 + P2-3：历史非最新帧早于生产时间的回执、及 clearPresentation 后到达的清空前生产迟到帧，均在真实内核与 ReferencePermitModel 差分下同步拒绝
        let p14DevID = UUID()
        let surfA = SurfaceBindingKey(windowID: "A", surfaceID: UUID(), bindingGeneration: 1, deviceID: p14DevID)
        for caseName in ["earlierFrame", "lateFrame"] {
            let cfg = RefModelConfig(
                deviceID: p14DevID,
                authorizationPolicy: .explicitGrantRequired,
                requiresPresentationEvidence: true,
                initialScreenLockState: .unlocked
            )
            var ref = ReferencePermitModel(config: cfg)
            var real = RealDevicePermitStateMachineSubject(config: cfg)
            var tracker = StandaloneInvariantTracker(initialSnapshot: real.snapshot)
            let connID = UUID()
            let t0 = ref.snapshot.nowNanoseconds
            let setup: [RefPermitAction] = [
                .attachNewConnection(connectionID: connID),
                .bindSurface(surfA, allowTrustedCancel: false),
                .acceptFrameWithGuards(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: size, expectedGeometryID: nil, expectedFreezeEpoch: nil, receivedAtNanoseconds: t0),
                .enableControl(capabilities: Set(CapabilityName.allCases), expectedSession: 1, expectedConnectionEpoch: 1),
                .advanceClock(nanoseconds: 50)
            ]
            let tail: [RefPermitAction]
            if caseName == "earlierFrame" {
                tail = [
                    .acceptFrameWithGuards(sessionGeneration: 1, frameID: 2, orientation: .portrait0, sourceSize: size, expectedGeometryID: nil, expectedFreezeEpoch: nil, receivedAtNanoseconds: t0 + 40),
                    .recordPresentation(RefPresentationReceipt(binding: surfA, sessionGeneration: 1, frameID: 1, geometryID: 1, producedAtNanoseconds: t0 - 1, presentedAtNanoseconds: t0 + 120))
                ]
            } else {
                tail = [
                    .clearPresentation(clearExpectedBinding: false, allowTrustedCancel: false),
                    .acceptFrameWithGuards(sessionGeneration: 1, frameID: 2, orientation: .portrait0, sourceSize: size, expectedGeometryID: nil, expectedFreezeEpoch: nil, receivedAtNanoseconds: t0 + 30),
                    .recordPresentation(RefPresentationReceipt(binding: surfA, sessionGeneration: 1, frameID: 2, geometryID: 1, producedAtNanoseconds: t0 + 30, presentedAtNanoseconds: t0 + 120))
                ]
            }
            for (idx, act) in (setup + tail).enumerated() {
                let rOut = ref.apply(act)
                let pOut = real.apply(act)
                #expect(rOut == pOut, "[\(caseName) step \(idx)] 真实内核与参考模型返回值必须一致：ref=\(rOut) real=\(pOut)")
                #expect(ref.snapshot.semanticallyMatches(real.snapshot), "[\(caseName) step \(idx)] 真实内核与参考模型快照必须完全一致")
                #expect(tracker.observeStep(subject: real, action: act, outcome: pOut, stepIndex: idx) == nil)
            }
            #expect(real.snapshot.activePresentation == nil, "[\(caseName)] 异常历史/清空前生产迟到帧回执绝不可被接受")
        }

        // 4. P1-5：旧 ReplayInputTransport.onCommand 回调在权威锁外异步执行，阻塞期间并发读 currentPermitSnapshot 立即返回
        let legacyCbEntered = DispatchSemaphore(value: 0)
        let legacyCbRelease = DispatchSemaphore(value: 0)
        let legacyTr = ReplayInputTransport(connected: true) { _ in
            legacyCbEntered.signal()
            _ = legacyCbRelease.wait(timeout: .now() + 5.0)
        }
        let legacyObsSess = DeviceSession(record: DeviceRecord(platform: .iOS, displayName: "旧观察者机", transport: .replay), isViewOnly: false, initialCapabilities: .fullReplay, transport: legacyTr)
        _ = await legacyObsSess.acceptFrameMetadata(session: legacyObsSess.permitStateMachine.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0)
        await legacyObsSess.updateControl(state: .ready)
        #expect(legacyObsSess.inputExecutor.dispatchSynchronously(
            InputIntent(context: legacyObsSess.permitStateMachine.currentInputContext(), sequence: 1, action: .home, enqueuedAtNanoseconds: 1)
        ).wasDispatched == true)
        let legacyEntered: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: legacyCbEntered.wait(timeout: .now() + 5.0) == .success)
            }
        }
        #expect(legacyEntered)
        let snapReadDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = legacyObsSess.currentPermitSnapshot
            snapReadDone.signal()
        }
        let readNonBlocking: Bool = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: snapReadDone.wait(timeout: .now() + 2.0) == .success)
            }
        }
        legacyCbRelease.signal()
        #expect(readNonBlocking == true, "旧 ReplayInputTransport 回调阻塞期间绝不能阻塞 currentPermitSnapshot 读取")

        // 5. P2-1：普通写入触发 deliveryUnknown 时，DeviceInputExecutor 立即广播故障快照给订阅方
        let ordConn = ReplayControlConnection(initiallyOpen: true)
        let ordSess = DeviceSession(record: DeviceRecord(platform: .iOS, displayName: "普通故障广播机", transport: .replay), isViewOnly: false, authorizationPolicy: .authorizedUntilRevoked, initialCapabilities: .fullReplay, initialScreenLockState: .unlocked, initialConnection: ordConn)
        let ordK = ordSess.permitStateMachine
        _ = ordK.acceptFrameMetadata(session: ordK.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0)
        #expect(ordK.enableControl(capabilities: .fullReplay, expectedSession: ordK.currentSession, expectedConnectionEpoch: 1) == true)
        var ordIter = (await ordSess.snapshots()).makeAsyncIterator()
        let ordInit = try #require(await ordIter.next())
        ordConn.setNextWriteOutcome(.deliveryUnknown(reason: "普通写入超时"))
        if case .deliveryUnknown = ordSess.inputExecutor.dispatchSynchronously(
            InputIntent(context: ordK.currentInputContext(), sequence: 1, action: .home, enqueuedAtNanoseconds: 1)
        ) {} else {
            Issue.record("预期返回 .deliveryUnknown")
        }
        var ordFault: SessionSnapshot? = nil
        for _ in 0..<8 {
            let snap = try #require(await ordIter.next())
            if snap.permitStateRevision > ordInit.permitStateRevision {
                ordFault = snap
                break
            }
        }
        let unwrappedOrdFault = try #require(ordFault)
        #expect(unwrappedOrdFault.controlState.isReady == false, "普通写入 deliveryUnknown 故障必须立即广播给订阅方")

        // 6. P1-6 & P2-2：OfflineWorkspaceController 普通新帧不覆盖显式 disableControl，且 simulateRecover(produceMetadataFrame:false) 首帧即就绪可授权
        let wsClock = ManualClock(initialNanoseconds: 100)
        let ws = OfflineWorkspaceController(clock: wsClock)
        await ws.bootstrapSessions()
        let wsDev = ws.devices[0]
        let wsBinding = await ws.bindSurface(windowID: .main, surfaceID: UUID(), bindingGeneration: 1, deviceID: wsDev.id)
        var restrictedCaps = Capabilities.fullReplay
        restrictedCaps.home = .unavailable(reason: "策略禁用 Home")
        _ = await wsDev.session.disableControl(reason: "手动暂停控制", capabilities: restrictedCaps)
        let disabledFrame = try #require(await ws.ingestGeneratedFrame(for: wsDev.id))
        let afterNormalFrame = wsDev.session.currentPermitSnapshot
        #expect(afterNormalFrame.controlReady == false, "普通新帧严禁覆盖显式 disableControl")
        #expect(afterNormalFrame.capabilities.home.isAvailable == false, "普通新帧严禁恢复已禁用的 Home 能力")
        _ = await ws.receivePresentationReceipt(PresentationReceipt(binding: wsBinding, session: disabledFrame.session, frameID: disabledFrame.frameID, geometryID: disabledFrame.geometryID, producedAtNanoseconds: disabledFrame.producedAtNanoseconds, presentedAtNanoseconds: wsClock.nowNanoseconds() + 1))
        #expect(wsDev.session.currentPermitSnapshot.controlReady == false)

        await ws.simulateDisconnect(deviceID: wsDev.id)
        _ = await ws.simulateRecover(deviceID: wsDev.id, produceMetadataFrame: false)
        wsClock.set(nanoseconds: 200)
        let firstRecFrame = try #require(await ws.ingestGeneratedFrame(for: wsDev.id))
        let firstPresented = await ws.receivePresentationReceipt(PresentationReceipt(binding: wsBinding, session: firstRecFrame.session, frameID: firstRecFrame.frameID, geometryID: firstRecFrame.geometryID, producedAtNanoseconds: firstRecFrame.producedAtNanoseconds, presentedAtNanoseconds: 201))
        #expect(firstPresented == true)
        #expect(ws.devices[0].recoveryPhase == .live)
        let snapAfterFirstRecovered = wsDev.session.currentPermitSnapshot
        #expect(snapAfterFirstRecovered.controlReady == true, "恢复首帧呈现完成后应立即控制就绪，无需额外第二帧")
        #expect(snapAfterFirstRecovered.capabilities.home.isAvailable == false, "恢复流程亦应保留既有已批准能力集，不偷偷恢复被禁用的 Home")
        let recGrant = wsDev.session.permitStateMachine.grantAuthorization(
            owner: .localUser,
            expectedSession: snapAfterFirstRecovered.session,
            expectedConnectionEpoch: snapAfterFirstRecovered.connectionEpoch,
            expectedAuthorizationSequence: snapAfterFirstRecovered.authorizationSequence
        )
        #expect(recGrant != nil, "恢复首帧呈现完成后应可立即获权")
    }

    // MARK: - 7. PR #33 Round 3 全部 12 项独立复审发现专项回归（4 P0 + 5 P1 + 2 P2 + 1 锁非重入观测）

    private final class BlockingLegacyTransport: SynchronousInputTransport, @unchecked Sendable {
        let enteredCheck = DispatchSemaphore(value: 0)
        let releaseCheck = DispatchSemaphore(value: 0)
        let shouldBlockOnce = OSAllocatedUnfairLock<Bool>(initialState: false)
        let sentCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        var isConnected: Bool {
            let blockNow = shouldBlockOnce.withLock { flag -> Bool in
                let cur = flag
                flag = false
                return cur
            }
            if blockNow {
                enteredCheck.signal()
                _ = releaseCheck.wait(timeout: .now() + 5.0)
            }
            return true
        }

        func send(_ command: VerifiedInputCommand) throws {
            sentCount.withLock { $0 += 1 }
        }
    }

    @Test("PR #33 Round 3 专项回归（P0-1 ~ P0-4 / P1-1 ~ P1-5 / P2-1 ~ P2-2 / updateRecord 非阻塞读取）")
    @MainActor
    func round3RegressionSuite() async throws {
        let size = PixelSize(width: 300, height: 600)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 600))
        let center = CGPoint(x: 150, y: 300)

        func makeRec(_ name: String = "R3") -> DeviceRecord {
            DeviceRecord(platform: .iOS, displayName: name, transport: .replay)
        }
        func pushFrame(_ s: DeviceSession, id: UInt64 = 1, orientation: VideoOrientation = .portrait0, ts: UInt64? = nil) async -> FrameSnapshot? {
            await s.acceptFrameMetadata(
                session: s.permitStateMachine.currentSession,
                frameID: id,
                sourceSize: size,
                orientation: orientation,
                receivedAtNanoseconds: ts
            )
        }
        func makeLegacySession(_ t: any SynchronousInputTransport, rec: DeviceRecord = makeRec()) async -> DeviceSession {
            let s = DeviceSession(record: rec, isViewOnly: false, initialCapabilities: .fullReplay, transport: t)
            #expect(await pushFrame(s) != nil)
            await s.updateControl(state: .ready)
            return s
        }
        func makeCanonicalSession(_ c: ReplayControlConnection, rec: DeviceRecord = makeRec(), clock: ManualClock = ManualClock()) async -> DeviceSession {
            let s = DeviceSession(
                record: rec,
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked,
                clock: clock,
                initialConnection: c
            )
            #expect(await pushFrame(s) != nil)
            let k = s.permitStateMachine
            #expect(k.enableControl(expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == true)
            return s
        }
        func fireHome(_ s: DeviceSession) -> Bool {
            s.inputExecutor.dispatchSynchronously(
                InputIntent(context: s.permitStateMachine.currentInputContext(), sequence: 1, action: .home, enqueuedAtNanoseconds: 1)
            ).wasDispatched
        }
        func grantNow(_ s: DeviceSession) -> Bool {
            let k = s.permitStateMachine
            return k.grantAuthorization(
                owner: .localUser,
                expectedSession: k.currentSession,
                expectedConnectionEpoch: k.currentConnectionEpoch,
                expectedAuthorizationSequence: k.currentAuthorizationSequence
            ) != nil
        }

        // 1. R3 P0-1：disconnect / stopMirroring / invalidateSessionAndBeginReconnect 后切仅投屏再切回，严禁复活旧传输、伪造首帧或恢复授权
        for mode in ["disconnect", "stop", "invalidate"] {
            let tr = ReplayInputTransport(connected: true)
            let s = await makeLegacySession(tr)
            if mode == "disconnect" {
                await s.disconnect()
            } else if mode == "stop" {
                await s.stopMirroring()
            } else {
                _ = await s.invalidateSessionAndBeginReconnect(reason: "link loss", recoverable: true)
            }
            await s.setViewOnly(true)
            await s.setViewOnly(false)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(s.currentPermitSnapshot.isInputAuthorized == false, "[\(mode)] 严禁借仅投屏切换自动恢复授权")
            #expect(s.currentPermitSnapshot.latestFrame == nil, "[\(mode)] 严禁借旧几何合成伪造首帧")
            #expect(fireHome(s) == false, "[\(mode)] 严禁发送输入到旧传输")
            #expect(tr.receivedCommands.isEmpty, "[\(mode)] 旧传输收到命令数必须为 0")
        }

        // 2. R3 P0-2：ensureLegacyTransportAttachedIfConnected 在 isConnected 阻塞期间并发 attachControlConnection(c)，严禁关闭或覆盖 c
        do {
            let blocking = BlockingLegacyTransport()
            let s = await makeLegacySession(blocking)
            let c = ReplayControlConnection()
            let router = InputRouter()
            router.register(session: s)
            #expect(router.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport).gestureID != nil)
            await s.setViewOnly(true)
            await s.setViewOnly(false)
            blocking.shouldBlockOnce.withLock { $0 = true }
            let updateJob = Task.detached { await s.updateControl(state: .ready, capabilities: .fullReplay) }
            let paused: Bool = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: blocking.enteredCheck.wait(timeout: .now() + 5.0) == .success)
                }
            }
            #expect(paused)
            #expect(s.attachControlConnection(c) != nil)
            blocking.releaseCheck.signal()
            await updateJob.value
            #expect(c.isOpen == true, "并发旧探测恢复后严禁关闭已挂载的新规范连接")
            #expect(s.currentPermitSnapshot.activeConnectionID == c.connectionID)
            #expect(await pushFrame(s, id: 3) != nil)
            let snapC = s.currentPermitSnapshot
            #expect(await s.enableControl(capabilities: .fullReplay, expectedSession: snapC.session, expectedConnectionEpoch: snapC.connectionEpoch) == true)
            #expect(grantNow(s) == true)
            #expect(fireHome(s) == true)
            #expect(blocking.sentCount.withLock { $0 } == 1, "旧传输不应收到任何切换后的新写入")
            #expect(c.committedRecords.count == 1, "新规范连接应收到真实写入")
        }

        // 3. R3 P0-3：废弃 InputIntent(session:...) 在首次进入时一次性钉死归属，禁止跨重建旧实例（含 deliveryUnknown）或撤权重授权后重放
        do {
            let sharedRec = makeRec("同机重建")
            let trU = ReplayInputTransport(connected: true)
            let trV = ReplayInputTransport(connected: true)
            let u = await makeLegacySession(trU, rec: sharedRec)
            let v = await makeLegacySession(trV, rec: sharedRec)
            let legacyIntent = InputIntent(
                session: u.currentPermitSnapshot.session,
                geometryID: 1,
                owner: .localUser,
                sequence: 7,
                action: .home,
                enqueuedAtNanoseconds: 1
            )
            #expect(u.inputExecutor.dispatchSynchronously(legacyIntent).wasDispatched == true)
            #expect(v.inputExecutor.dispatchSynchronously(legacyIntent).wasDispatched == false, "同一旧意图严禁在重建同设备实例上重放")
            #expect(trU.receivedCommands.count == 1)
            #expect(trV.receivedCommands.isEmpty)
            _ = u.revokeAuthorizationSynchronously()
            #expect(grantNow(u) == true)
            #expect(u.inputExecutor.dispatchSynchronously(legacyIntent).wasDispatched == false, "同一旧意图严禁在撤权重授权后重放")
            #expect(trU.receivedCommands.count == 1)

            // deliveryUnknown 后也不得在重建规范实例上重放（且规范连接挂载后废弃旧式 InputIntent 不再自动补齐上下文）
            let connS = ReplayControlConnection()
            let connT = ReplayControlConnection()
            let s = DeviceSession(record: sharedRec, isViewOnly: false, initialCapabilities: .fullReplay, transport: nil)
            let t = DeviceSession(record: sharedRec, isViewOnly: false, initialCapabilities: .fullReplay, transport: nil)
            #expect(s.attachControlConnection(connS) != nil)
            #expect(t.attachControlConnection(connT) != nil)
            for w in [s, t] {
                #expect(await pushFrame(w) != nil)
                let ws = w.currentPermitSnapshot
                #expect(await w.enableControl(expectedSession: ws.session, expectedConnectionEpoch: ws.connectionEpoch) == true)
            }
            let unknownIntent = InputIntent(
                context: s.permitStateMachine.currentInputContext(),
                sequence: 8,
                action: .home,
                enqueuedAtNanoseconds: 1
            )
            connS.setNextWriteOutcome(.deliveryUnknown(reason: "uncertain"))
            #expect(s.inputExecutor.dispatchSynchronously(unknownIntent).isDeliveryUnknown == true)
            #expect(t.inputExecutor.dispatchSynchronously(unknownIntent).wasDispatched == false)
            #expect(connT.committedRecords.isEmpty)
        }

        // 4. R3 P0-4：提交前旧链路断开（setConnected(false)）必须立即推进纪元、置故障、撤权并永久锁闭适配器，setConnected(true) 不得免帧免授权恢复
        do {
            let tr = ReplayInputTransport(connected: true)
            let s = await makeLegacySession(tr)
            let k = s.permitStateMachine
            let epochBefore = k.currentConnectionEpoch
            s.inputExecutor.setBeforeCriticalSectionCheckHook { _ in tr.setConnected(false) }
            let res = s.inputExecutor.dispatchSynchronously(
                InputIntent(context: k.currentInputContext(), sequence: 1, action: .home, enqueuedAtNanoseconds: 1)
            )
            s.inputExecutor.setBeforeCriticalSectionCheckHook(nil)
            #expect(res == .rejected(.transportDisconnected))
            let afterLoss = k.snapshot()
            #expect(afterLoss.controlReady == false)
            #expect(afterLoss.activeConnectionID == nil)
            #expect(afterLoss.isInputAuthorized == false)
            #expect(afterLoss.connectionEpoch > epochBefore)
            tr.setConnected(true)
            #expect(fireHome(s) == false, "旧传输重新置 true 后绝不可免新连接/免新帧/免授权恢复写入")
        }

        // 5. R3 P1-1：beginGesture 清理旧手势阻塞期间触发 selectDevice(nil)，新按下必须中止
        do {
            let blocking = BlockingLegacyTransport()
            let s = await makeLegacySession(blocking)
            let r = InputRouter()
            r.register(session: s)
            r.selectDevice(s.deviceID)
            #expect(r.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport).gestureID != nil)
            blocking.shouldBlockOnce.withLock { $0 = true }
            let secondJob = Task.detached { r.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport).gestureID }
            let paused: Bool = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: blocking.enteredCheck.wait(timeout: .now() + 5.0) == .success)
                }
            }
            #expect(paused)
            r.selectDevice(nil)
            blocking.releaseCheck.signal()
            let secondGID = await secondJob.value
            #expect(r.selectedDeviceID == nil)
            #expect(secondGID == nil, "清理期间已取消选中，第二次按下必须被中止")
            #expect(s.permitStateMachine.hasActiveGesture == false)
            #expect(blocking.sentCount.withLock { $0 } == 2, "仅应有第一次按下与对应取消，绝不发第二次按下")
        }

        // 6. R3 P1-2：多路由器共用同一会话，旧路由器的 end/move/cancel/select/unregister 绝不误伤新路由器活跃手势或关闭健康连接
        for mode in ["end", "move", "cancel", "select", "unregister"] {
            let c = ReplayControlConnection()
            let s = await makeCanonicalSession(c)
            let r = InputRouter()
            let q = InputRouter()
            r.register(session: s)
            q.register(session: s)
            r.selectDevice(s.deviceID)
            let oldGID = try #require(r.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport).gestureID)
            #expect(await pushFrame(s, id: 2, orientation: .landscape90) != nil)
            let newGID = try #require(q.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport).gestureID)
            switch mode {
            case "end": _ = r.endGesture(gestureID: oldGID, viewPoint: center, viewport: viewport)
            case "move": _ = r.updateGesture(gestureID: oldGID, viewPoint: center, viewport: viewport)
            case "cancel": r.cancelActiveGesture(channelTrusted: false)
            case "select": r.selectDevice(nil)
            default: r.unregister(deviceID: s.deviceID)
            }
            #expect(s.currentPermitSnapshot.activeGesture?.gestureID == newGID, "[\(mode)] 不应破坏新路由器的活跃手势")
            #expect(c.isOpen == true, "[\(mode)] 不应关闭健康控制连接")
            #expect(q.endGesture(gestureID: newGID, viewPoint: center, viewport: viewport).wasDispatched == true, "[\(mode)] 新路由器应能正常结束手势")
        }

        // 7. R3 P1-3 & P1-4：空画布 ABA 重绑迟到旧帧 与 重连前生产旧帧 均须被内核、参考模型与独立追踪器一致拒绝
        for mode in ["emptyABA", "reconnect"] {
            let clock = ManualClock(initialNanoseconds: 100)
            let c = ReplayControlConnection()
            let s = DeviceSession(
                record: makeRec(),
                isViewOnly: false,
                authorizationPolicy: .explicitGrantRequired,
                requiresPresentationEvidence: true,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked,
                clock: clock,
                initialConnection: c
            )
            let k = s.permitStateMachine
            let bA = SurfaceBindingKey(windowID: "w", surfaceID: UUID(), bindingGeneration: 1, deviceID: s.deviceID)
            let bB = SurfaceBindingKey(windowID: "w", surfaceID: UUID(), bindingGeneration: 2, deviceID: s.deviceID)
            #expect(k.bindSurface(bA) == true)
            if mode == "reconnect" {
                #expect(await pushFrame(s, id: 1) != nil)
            }
            clock.set(nanoseconds: 200)
            if mode == "emptyABA" {
                #expect(k.bindSurface(bB) == true)
                #expect(k.bindSurface(bA) == true)
            } else {
                #expect(s.attachControlConnection(ReplayControlConnection()) != nil)
            }
            clock.set(nanoseconds: 300)
            let lateFrame = await pushFrame(s, id: 2, orientation: .portrait0, ts: 150)
            if mode == "reconnect" {
                #expect(lateFrame == nil, "重连前生产（150 < 200）的在途旧帧必须在入口拒收")
            }
            _ = k.enableControl(expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch)
            let recOut = k.recordPresentation(PresentationReceipt(
                binding: bA,
                session: k.currentSession,
                frameID: 2,
                geometryID: k.currentGeometryID,
                producedAtNanoseconds: 150,
                presentedAtNanoseconds: 300
            ))
            #expect(recOut.wasAccepted == false, "[\(mode)] 旧生产时间回执绝不可获准")
            #expect(grantNow(s) == false, "[\(mode)] 绝不可获权")
            #expect(fireHome(s) == false, "[\(mode)] 绝不可写入")
        }

        // 8. R3 P1-5：OfflineWorkspaceController 在 simulateRecover(produceMetadataFrame:false) 等待首帧期间显式 disableControl，首帧到达绝不覆盖禁控
        do {
            let wsClock = ManualClock(initialNanoseconds: 100)
            let ws = OfflineWorkspaceController(clock: wsClock)
            await ws.bootstrapSessions()
            let dev = ws.devices[0]
            let b = await ws.bindSurface(windowID: .main, surfaceID: UUID(), bindingGeneration: 1, deviceID: dev.id)
            await ws.simulateDisconnect(deviceID: dev.id)
            _ = await ws.simulateRecover(deviceID: dev.id, produceMetadataFrame: false)
            #expect(await dev.session.disableControl(reason: "paused while awaiting first frame") == true)
            wsClock.set(nanoseconds: 200)
            let f = try #require(await ws.ingestGeneratedFrame(for: dev.id))
            let presented = await ws.receivePresentationReceipt(PresentationReceipt(
                binding: b,
                session: f.session,
                frameID: f.frameID,
                geometryID: f.geometryID,
                producedAtNanoseconds: 200,
                presentedAtNanoseconds: 201
            ))
            #expect(presented == true)
            #expect(dev.session.currentPermitSnapshot.controlReady == false, "等待首帧期间被显式 disableControl 后，首帧到达不得自动覆盖为 ready")
            #expect(grantNow(dev.session) == false)
        }

        // 9. R3 P2-1：InputRouter.cancelActiveGesture 清理取消触发 deliveryUnknown 时立即广播故障快照
        do {
            let c = ReplayControlConnection()
            let s = await makeCanonicalSession(c)
            let r = InputRouter()
            r.register(session: s)
            #expect(r.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport).gestureID != nil)
            let stream = await s.snapshots()
            let notified = DispatchSemaphore(value: 0)
            let listener = Task.detached {
                for await snap in stream {
                    if !snap.controlState.isReady && snap.activeConnectionID == nil {
                        notified.signal()
                        break
                    }
                }
            }
            c.setNextWriteOutcome(.deliveryUnknown(reason: "cancel failed"))
            r.cancelActiveGesture(channelTrusted: true)
            let gotNotification: Bool = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: notified.wait(timeout: .now() + 2.0) == .success)
                }
            }
            listener.cancel()
            #expect(s.currentPermitSnapshot.controlReady == false)
            #expect(gotNotification == true, "清理手势触发连接故障必须立即通过 SnapshotBroadcaster 通知订阅方")
        }

        // 10. R3 P2-2 / R4 P2-2：ReferencePermitModel、RealDevicePermitStateMachineSubject 与 StandaloneInvariantTracker 在空画布 ABA 与第 4097 帧窗口淘汰上完全同构
        do {
            let cfg = RefModelConfig(
                deviceID: UUID(),
                authorizationPolicy: .explicitGrantRequired,
                requiresPresentationEvidence: true,
                initialScreenLockState: .unlocked
            )
            let surfA = SurfaceBindingKey(windowID: "a", surfaceID: UUID(), bindingGeneration: 1, deviceID: cfg.deviceID)
            let surfB = SurfaceBindingKey(windowID: "b", surfaceID: UUID(), bindingGeneration: 1, deviceID: cfg.deviceID)
            let surfC = SurfaceBindingKey(windowID: "c", surfaceID: UUID(), bindingGeneration: 1, deviceID: cfg.deviceID)
            var ref = ReferencePermitModel(config: cfg)
            var real = RealDevicePermitStateMachineSubject(config: cfg)
            var tracker = StandaloneInvariantTracker(initialSnapshot: real.snapshot)
            var stepIndex = 0
            let t0 = ref.snapshot.nowNanoseconds
            let abaTrace: [RefPermitAction] = [
                .bindSurface(surfA, allowTrustedCancel: false),
                .advanceClock(nanoseconds: 100),
                .bindSurface(surfB, allowTrustedCancel: false),
                .bindSurface(surfA, allowTrustedCancel: false),
                .advanceClock(nanoseconds: 100),
                .acceptFrameWithGuards(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: size, expectedGeometryID: nil, expectedFreezeEpoch: 0, receivedAtNanoseconds: t0 + 50),
                .recordPresentation(RefPresentationReceipt(binding: surfA, sessionGeneration: 1, frameID: 1, geometryID: 1, producedAtNanoseconds: t0 + 50, presentedAtNanoseconds: t0 + 200))
            ]
            for op in abaTrace {
                let x = ref.apply(op)
                let y = real.apply(op)
                #expect(x == y, "空画布 ABA 第 \(stepIndex) 步参考模型与生产内核返回值必须一致")
                #expect(ref.snapshot.semanticallyMatches(real.snapshot), "空画布 ABA 第 \(stepIndex) 步快照必须完全一致")
                #expect(tracker.observeStep(subject: real, action: op, outcome: y, stepIndex: stepIndex) == nil)
                stepIndex += 1
            }
            #expect(real.snapshot.activePresentation == nil, "空画布 ABA 迟到旧帧呈现回执必须被拒绝")

            // 切至干净画布 surfC，将 2...4097 逐帧接入 ref / real / StandaloneInvariantTracker，验证第 4097 帧淘汰 1 号帧后三者完全一致：
            // 被淘汰帧 1 的呈现回执必须被拒绝，窗口内边界帧 2 与最新帧 4097 的呈现回执必须被接受。
            let bindC = RefPermitAction.bindSurface(surfC, allowTrustedCancel: false)
            let xBindC = ref.apply(bindC)
            let yBindC = real.apply(bindC)
            #expect(xBindC == yBindC)
            #expect(tracker.observeStep(subject: real, action: bindC, outcome: yBindC, stepIndex: stepIndex) == nil)
            stepIndex += 1

            for n in 2...4097 {
                let op = RefPermitAction.acceptFrame(sessionGeneration: 1, frameID: UInt64(n), orientation: .portrait0, sourceSize: size)
                let x = ref.apply(op)
                let y = real.apply(op)
                #expect(x == y)
                #expect(tracker.observeStep(subject: real, action: op, outcome: y, stepIndex: stepIndex) == nil, "独立追踪器必须在第 \(n) 帧与 4096 窗口淘汰完全同构")
                stepIndex += 1
                if n >= 4096 {
                    #expect(ref.snapshot.acceptedFrameProducedAtByID.count == 4096)
                    #expect(real.snapshot.acceptedFrameProducedAtByID.count == 4096)
                    #expect(ref.snapshot.semanticallyMatches(real.snapshot), "第 \(n) 帧环形淘汰窗口必须与参考模型完全一致")
                }
            }
            #expect(real.snapshot.acceptedFrameProducedAtByID[1] == nil, "4097 帧后第 1 帧必须已淘汰出窗口")
            #expect(real.snapshot.acceptedFrameProducedAtByID[2] != nil, "4097 帧后第 2 帧必须仍在窗口内")

            let geo = real.snapshot.geometryID
            let now = real.snapshot.nowNanoseconds
            let evictedReceipt = RefPermitAction.recordPresentation(
                RefPresentationReceipt(binding: surfC, sessionGeneration: 1, frameID: 1, geometryID: geo, producedAtNanoseconds: t0 + 50, presentedAtNanoseconds: now + 10)
            )
            // R5 P2-1 负向断言：模拟有缺陷主体违规接受已被淘汰的第 1 帧，独立追踪器必须直接捕获 INV-6-PresentationIntegrity，
            // 直接证明追踪器自身确实在 4097 帧窗口淘汰了帧 1。
            var negativeTracker = tracker
            let buggyAcceptFailure = negativeTracker.observeStep(
                subject: real,
                action: evictedReceipt,
                outcome: .boolResult(true),
                stepIndex: stepIndex
            )
            #expect(
                buggyAcceptFailure?.invariant == "INV-6-PresentationIntegrity",
                "独立追踪器必须在模拟违规接受淘汰帧 1 时直接报告 INV-6-PresentationIntegrity"
            )
            let xEvicted = ref.apply(evictedReceipt)
            let yEvicted = real.apply(evictedReceipt)
            #expect(xEvicted == .boolResult(false) && yEvicted == .boolResult(false), "被 4096 窗口淘汰的帧 1 呈现回执必须被拒绝")
            #expect(tracker.observeStep(subject: real, action: evictedReceipt, outcome: yEvicted, stepIndex: stepIndex) == nil)
            stepIndex += 1

            let inWindowReceipt = RefPermitAction.recordPresentation(
                RefPresentationReceipt(binding: surfC, sessionGeneration: 1, frameID: 2, geometryID: geo, producedAtNanoseconds: now, presentedAtNanoseconds: now + 20)
            )
            let xInWindow = ref.apply(inWindowReceipt)
            let yInWindow = real.apply(inWindowReceipt)
            #expect(xInWindow == .boolResult(true) && yInWindow == .boolResult(true), "窗口内边界帧 2 呈现回执必须被接受")
            #expect(tracker.observeStep(subject: real, action: inWindowReceipt, outcome: yInWindow, stepIndex: stepIndex) == nil)
            stepIndex += 1

            let latestReceipt = RefPermitAction.recordPresentation(
                RefPresentationReceipt(binding: surfC, sessionGeneration: 1, frameID: 4097, geometryID: geo, producedAtNanoseconds: now, presentedAtNanoseconds: now + 30)
            )
            let xLatest = ref.apply(latestReceipt)
            let yLatest = real.apply(latestReceipt)
            #expect(xLatest == .boolResult(true) && yLatest == .boolResult(true), "窗口内最新帧 4097 呈现回执必须被接受")
            #expect(tracker.observeStep(subject: real, action: latestReceipt, outcome: yLatest, stepIndex: stepIndex) == nil)
        }

        // 11. R3 锁非重入观测：SessionOrchestrationStore.updateRecord 在 lock 外执行外部 transform，并发读 currentSnapshot 立即完成不阻塞
        do {
            let s = DeviceSession(record: makeRec("锁安全"), authorizationPolicy: .explicitGrantRequired)
            let readCompleted = OSAllocatedUnfairLock<Bool>(initialState: false)
            await s.updateRecord { rec in
                rec.displayName = "更新中"
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = s.currentSnapshot
                    done.signal()
                }
                let ok = done.wait(timeout: .now() + 2.0) == .success
                readCompleted.withLock { $0 = ok }
            }
            #expect(readCompleted.withLock { $0 } == true, "updateRecord 外部闭包运行期间读取 currentSnapshot 绝不可阻塞或死锁")
            #expect(s.currentSnapshot.record.displayName == "更新中")
        }
    }

    @available(*, deprecated)
    @Test("PR #33 Round 4 专项回归（P0-1 ~ P0-4 / P1-1 ~ P1-5 / P2-1 与在途手势墓碑防竞态）")
    func round4AdversarialReviewRegressions() async throws {
        let size = PixelSize(width: 300, height: 600)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 600))
        let center = CGPoint(x: 150, y: 300)
        func makeRec(_ name: String = "R4回归") -> DeviceRecord {
            DeviceRecord(platform: .iOS, displayName: name, transport: .replay)
        }
        func sendHome(_ s: DeviceSession) -> InputDispatchResult {
            s.inputExecutor.dispatchSynchronously(
                InputIntent(context: s.permitStateMachine.currentInputContext(), sequence: 8, action: .home, enqueuedAtNanoseconds: 1)
            )
        }
        func makeLegacy(_ t: any SynchronousInputTransport, record: DeviceRecord = makeRec()) async -> DeviceSession {
            let s = DeviceSession(record: record, isViewOnly: false, initialCapabilities: .fullReplay, transport: t)
            _ = await s.acceptFrameMetadata(session: s.currentPermitSnapshot.session, frameID: 1, sourceSize: size, orientation: .portrait0)
            await s.updateControl(state: .ready)
            return s
        }
        func makeCanonical(_ c: ReplayControlConnection, clock: ManualClock = ManualClock(initialNanoseconds: 100)) -> DeviceSession {
            let s = DeviceSession(
                record: makeRec(),
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked,
                clock: clock,
                initialConnection: c
            )
            let k = s.permitStateMachine
            _ = k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0)
            _ = k.enableControl(expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch)
            return s
        }

        // 1. R4 P0-1：旧意图首次归属直接绑定于意图共享不可重置盒，提交 66,000 条其他旧意图后仍严禁跨重建实例重放（含首次写入失败场景）
        do {
            struct FailingLegacyError: Error {}
            final class FailingLegacyTransport: SynchronousInputTransport, @unchecked Sendable {
                var isConnected: Bool { true }
                func send(_ command: VerifiedInputCommand) throws { throw FailingLegacyError() }
            }
            let sharedRecord = makeRec("旧意图无淘汰")
            let transportA = FailingLegacyTransport()
            let transportB = ReplayInputTransport(connected: true)
            let u = DeviceSession(record: sharedRecord, isViewOnly: false, initialCapabilities: .fullReplay, transport: transportA)
            _ = await u.acceptFrameMetadata(session: u.currentPermitSnapshot.session, frameID: 1, sourceSize: size, orientation: .portrait0)
            await u.updateControl(state: .ready, capabilities: .fullReplay)
            let v = await makeLegacy(transportB, record: sharedRecord)

            let legacyX = InputIntent(
                session: u.currentPermitSnapshot.session,
                geometryID: 1,
                owner: .localUser,
                sequence: 1,
                action: .home,
                enqueuedAtNanoseconds: 1
            )
            #expect(u.inputExecutor.dispatchSynchronously(legacyX).wasDispatched == false)
            #expect(v.inputExecutor.dispatchSynchronously(legacyX).wasDispatched == false)
            for seq in UInt64(1)...66_000 {
                let filler = InputIntent(
                    session: v.currentPermitSnapshot.session,
                    geometryID: 999,
                    owner: .localUser,
                    sequence: seq,
                    action: .home,
                    enqueuedAtNanoseconds: seq
                )
                _ = v.inputExecutor.dispatchSynchronously(filler)
            }
            #expect(v.inputExecutor.dispatchSynchronously(legacyX).wasDispatched == false, "66,000 条其他旧意图后原始 legacyX 归属绝不可被淘汰")
            #expect(transportB.homePressCount == 0)
        }

        // 2. R4 P0-2：旧连接延迟探测期间并发挂载规范连接 B，释放探测后 setBindingProof / updateControl(.ready) / markRecovered 均中止，绝不把旧证明或控制权限装到 B
        do {
            final class GateTransport: SynchronousInputTransport, @unchecked Sendable {
                private let first = OSAllocatedUnfairLock<Bool>(initialState: true)
                let hit = DispatchSemaphore(value: 0)
                let go = DispatchSemaphore(value: 0)
                var isConnected: Bool {
                    if first.withLock({ flag in let wasFirst = flag; flag = false; return wasFirst }) {
                        return false
                    }
                    hit.signal()
                    _ = go.wait(timeout: .now() + 4.0)
                    return true
                }
                func send(_ command: VerifiedInputCommand) throws {}
            }
            for mode in ["proof", "ready", "recover"] {
                let t = GateTransport()
                let connB = ReplayControlConnection()
                let s = DeviceSession(
                    record: makeRec("R4-P0-2-\(mode)"),
                    isViewOnly: false,
                    bindingRequired: mode != "ready",
                    initialCapabilities: .fullReplay,
                    transport: t
                )
                let k = s.permitStateMachine
                _ = k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0)
                let proofA = BindingProof(connectionToken: "fromA", verifiedAtNanoseconds: 1)
                let task = Task.detached {
                    switch mode {
                    case "proof": await s.setBindingProof(proofA)
                    case "ready": await s.updateControl(state: .ready)
                    default: await s.markRecovered(bindingProof: proofA, controlReady: true)
                    }
                }
                let blocked = await withCheckedContinuation { cont in
                    DispatchQueue.global(qos: .userInitiated).async {
                        cont.resume(returning: t.hit.wait(timeout: .now() + 3.0) == .success)
                    }
                }
                #expect(blocked == true)
                #expect(s.attachControlConnection(connB) != nil)
                t.go.signal()
                await task.value
                #expect(k.activeConnectionID == connB.connectionID, "\(mode): 规范连接 B 必须保持挂载")
                #expect(k.snapshot().bindingProof == nil, "\(mode): 绝不可把旧连接 A 的同机证明安装到新连接 B")
                #expect(k.snapshot().controlReady == false, "\(mode): 绝不可把旧调用的控制就绪状态安装到新连接 B")
                #expect(sendHome(s).wasDispatched == false && connB.homePressCount == 0)
            }
        }

        // 3. R4 P0-3：写入抛错（.notSent）与未可信取消手势（channelTrusted: false）统一故障收口（撤权 + 要求新帧 + 禁旧垫片复活）
        do {
            final class FailOnceTransport: SynchronousInputTransport, @unchecked Sendable {
                let count = OSAllocatedUnfairLock<Int>(initialState: 0)
                var isConnected: Bool { true }
                func send(_ command: VerifiedInputCommand) throws {
                    let current = count.withLock { c -> Int in c += 1; return c }
                    if current == 1 {
                        throw NSError(domain: "FlynR4Test", code: 1)
                    }
                }
            }
            let failOnce = FailOnceTransport()
            let sFail = await makeLegacy(failOnce)
            #expect(sendHome(sFail).wasDispatched == false)
            #expect(sFail.currentPermitSnapshot.controlReady == false)
            #expect(sFail.currentPermitSnapshot.isInputAuthorized == false, "写入失败触发故障收口后必须同步撤权")
            #expect(sFail.currentPermitSnapshot.requiresFreshFrameForControl == true)
            await sFail.setViewOnly(true)
            await sFail.setViewOnly(false)
            await sFail.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(sendHome(sFail).wasDispatched == false)
            #expect(failOnce.count.withLock { $0 } == 1, "写入失败后切换仅投屏绝不可复活旧传输")

            let untrustedT = ReplayInputTransport(connected: true)
            let sUntrusted = await makeLegacy(untrustedT)
            let r = InputRouter()
            r.register(session: sUntrusted)
            #expect(r.beginGesture(on: sUntrusted.deviceID, viewPoint: center, viewport: viewport).gestureID != nil)
            r.cancelActiveGesture(channelTrusted: false)
            let afterUntrusted = sUntrusted.currentPermitSnapshot
            #expect(afterUntrusted.activeConnectionID == nil && afterUntrusted.isInputAuthorized == false && afterUntrusted.requiresFreshFrameForControl == true)
            await sUntrusted.setViewOnly(true)
            await sUntrusted.setViewOnly(false)
            await sUntrusted.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(sUntrusted.currentPermitSnapshot.connectionEpoch == afterUntrusted.connectionEpoch)
            #expect(sUntrusted.currentPermitSnapshot.latestFrame == nil)
            #expect(sendHome(sUntrusted).wasDispatched == false, "未可信释放活跃手势关闭污染连接后切换仅投屏绝不可复活")
        }

        // 4. R4 P0-4：InputRouter.beginGesture 清理前序手势期间发生换连接 / 撤权重授权 / 几何变更，绝不迁移第二次按下至新连接/新授权/新几何
        for change in ["epoch", "grant", "geometry"] {
            let connA = ReplayControlConnection()
            let connB = ReplayControlConnection()
            let s = makeCanonical(connA)
            let k = s.permitStateMachine
            let r = InputRouter()
            r.register(session: s)
            r.selectDevice(s.deviceID)
            #expect(r.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport).gestureID != nil)
            s.setBeforePublishSnapshotHook {
                s.setBeforePublishSnapshotHook(nil)
                switch change {
                case "epoch":
                    _ = s.attachControlConnection(connB)
                    _ = k.acceptFrameMetadata(session: k.currentSession, frameID: 2, sourceSize: size, orientation: .portrait0)
                    _ = k.enableControl(expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch)
                    _ = k.grantAuthorization(owner: .localUser, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch, expectedAuthorizationSequence: k.currentAuthorizationSequence)
                case "grant":
                    _ = s.revokeAuthorizationSynchronously()
                    _ = k.grantAuthorization(owner: .localUser, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch, expectedAuthorizationSequence: k.currentAuthorizationSequence)
                default:
                    _ = k.acceptFrameMetadata(session: k.currentSession, frameID: 2, sourceSize: size, orientation: .landscape90)
                }
            }
            let second = r.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport)
            #expect(second.gestureID == nil && !second.result.wasDispatched, "\(change): 前序清理期间发生变更，新按下绝不可迁移落盘")
            #expect(connA.committedRecords.count == 2, "\(change): 连接 A 仅应有原 touchDown + touchCancel")
            #expect(connB.committedRecords.isEmpty, "\(change): 连接 B 写入必须为 0")
        }

        // 5. R4 P1-1 & P2-1：在途 beginGesture/endGesture 被 select/cancel/unregister/replace/nilnil 取消时零误写，且健康连接上精确取消不误杀无关独立 Home 令牌；同时验证未进入 Phase 1 前取消的墓碑防护
        for mode in ["select", "cancel", "unregister", "replace", "nilnil", "endSwitch"] {
            let c = ReplayControlConnection()
            let s = makeCanonical(c)
            let r = InputRouter()
            r.register(session: s)
            if mode != "nilnil" { r.selectDevice(s.deviceID) }
            if mode == "endSwitch" {
                let g = try #require(r.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport).gestureID)
                s.inputExecutor.setBeforeCriticalSectionCheckHook { _ in r.selectDevice(nil) }
                let res = r.endGesture(gestureID: g, viewPoint: center, viewport: viewport)
                #expect(res.wasDispatched == false, "endSwitch: selectDevice(nil) 后绝不可再写出 touchUp")
                #expect(c.committedRecords.map(\.payload.action).last == .touchCancel)
                continue
            }
            s.inputExecutor.setBeforeCriticalSectionCheckHook { _ in
                switch mode {
                case "cancel": r.cancelActiveGesture(channelTrusted: false)
                case "unregister": r.unregister(deviceID: s.deviceID)
                case "replace": r.register(session: DeviceSession(record: s.currentSnapshot.record, authorizationPolicy: .explicitGrantRequired))
                default: r.selectDevice(nil)
                }
            }
            let z = r.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport)
            #expect(z.gestureID == nil && !z.result.wasDispatched, "\(mode): 在途按下取消必须返回拒绝")
            #expect(s.permitStateMachine.hasActiveGesture == false)
            #expect(c.committedRecords.isEmpty, "\(mode): 在途按下取消后物理连接写入必须严格为 0")
        }
        do {
            let c = ReplayControlConnection()
            let s = makeCanonical(c)
            let k = s.permitStateMachine
            let r = InputRouter()
            r.register(session: s)
            // 墓碑防护：预先按 gestureID 取消后，同纪元再以该 gestureID 签发 touchDown 必须立即拒绝
            let doomedGestureID = UUID()
            k.cancelActiveGestureIfMatches(gestureID: doomedGestureID, channelTrusted: true)
            let doomedIntent = InputIntent(context: k.currentInputContext(), gestureID: doomedGestureID, sequence: 5, action: .touchDown(NormalizedPoint(u: 0.5, v: 0.5)), enqueuedAtNanoseconds: 1)
            #expect(k.issuePermitToken(for: doomedIntent) == .failure(.gestureMismatch))

            // P2-1：健康连接上精确取消手势不误杀无关独立 Home 令牌
            #expect(r.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport).gestureID != nil)
            let homeTok = try k.issuePermitToken(for: InputIntent(context: k.currentInputContext(), sequence: 7, action: .home, enqueuedAtNanoseconds: 1)).get()
            r.cancelActiveGesture(channelTrusted: true)
            #expect(k.consumeAndCommit(homeTok).wasCommitted == true, "健康连接上精确取消手势不得误杀无关非手势令牌")
        }

        // 6. R4 P1-2：OfflineWorkspaceController 首帧自动启控在并发显式 disableControl 下绝不覆盖为 .ready（锁内原子核对等待态与版本）
        for _ in 0..<5 {
            let clock = ManualClock(initialNanoseconds: 100)
            let workspace = await OfflineWorkspaceController(clock: clock)
            await workspace.bootstrapSessions()
            let d = await workspace.devices[0]
            let s = d.session
            let k = s.permitStateMachine
            let b = await workspace.bindSurface(windowID: .main, surfaceID: UUID(), bindingGeneration: 1, deviceID: d.id)
            await workspace.simulateDisconnect(deviceID: d.id)
            _ = await workspace.simulateRecover(deviceID: d.id, produceMetadataFrame: false)
            clock.set(nanoseconds: 200)
            let hit = DispatchSemaphore(value: 0)
            let done = DispatchSemaphore(value: 0)
            let disabledOk = OSAllocatedUnfairLock<Bool>(initialState: false)
            s.setBeforePublishSnapshotHook {
                s.setBeforePublishSnapshotHook(nil)
                Task.detached(priority: .high) {
                    hit.signal()
                    await s.updateRecord { _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
                            if case .awaitingBinding = k.snapshot().controlState {
                                let ok = k.disableControl(reason: "manual stop")
                                disabledOk.withLock { $0 = ok && !k.snapshot().controlReady }
                            }
                            done.signal()
                        }
                        _ = done.wait(timeout: .now() + 2.0)
                    }
                }
                _ = hit.wait(timeout: .now() + 2.0)
                _ = DispatchSemaphore(value: 0).wait(timeout: .now() + 0.005)
            }
            let f = try #require(await workspace.ingestGeneratedFrame(for: d.id))
            #expect(disabledOk.withLock { $0 } == true)
            #expect(k.snapshot().controlReady == false, "并发显式禁控后首帧自动恢复绝不可覆写为 .ready")
            let presented = await workspace.receivePresentationReceipt(
                PresentationReceipt(binding: b, session: f.session, frameID: f.frameID, geometryID: f.geometryID, producedAtNanoseconds: 200, presentedAtNanoseconds: 201)
            )
            #expect(presented == true)
            #expect(k.grantAuthorization(owner: .localUser, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch, expectedAuthorizationSequence: k.currentAuthorizationSequence) == nil)
            #expect(sendHome(s).wasDispatched == false)
        }

        // 7. R4 P1-3：重连生产时间下界在首个新帧后持久生效，绝不接受更早生产的迟到旧帧（等于下界的帧允许）
        do {
            let clock = ManualClock(initialNanoseconds: 100)
            let s = DeviceSession(
                record: makeRec("R4-P1-3"),
                isViewOnly: false,
                authorizationPolicy: .explicitGrantRequired,
                requiresPresentationEvidence: true,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked,
                clock: clock,
                initialConnection: ReplayControlConnection()
            )
            let k = s.permitStateMachine
            let surf = SurfaceBindingKey(windowID: "w", surfaceID: UUID(), bindingGeneration: 1, deviceID: s.deviceID)
            _ = k.bindSurface(surf)
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0, receivedAtNanoseconds: 100) != nil)
            clock.set(nanoseconds: 200)
            #expect(s.attachControlConnection(ReplayControlConnection()) != nil)
            clock.set(nanoseconds: 300)
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 2, sourceSize: size, orientation: .portrait0, receivedAtNanoseconds: 220) != nil)
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 3, sourceSize: size, orientation: .landscape90, receivedAtNanoseconds: 150) == nil, "首个新帧之后到达的早于重连下界的迟到旧帧必须拒收")
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 4, sourceSize: size, orientation: .landscape90, receivedAtNanoseconds: 200) != nil, "等于重连下界的新帧允许接收")
        }

        // 8. R4 P1-4：仅投屏期间收到旋转元数据后退出仅投屏并重连旧传输，正常恢复控制并保留新旋转几何
        for rotating in [false, true] {
            let t = ReplayInputTransport(connected: true)
            let s = await makeLegacy(t)
            t.setConnected(false)
            await s.setViewOnly(true)
            if rotating {
                let f = await s.acceptFrameMetadata(session: s.currentPermitSnapshot.session, frameID: 2, sourceSize: PixelSize(width: 600, height: 300), orientation: .landscape90)
                #expect(f != nil)
            }
            await s.setViewOnly(false)
            t.setConnected(true)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(s.currentPermitSnapshot.activeConnectionID != nil, "rotating=\(rotating): 退出仅投屏后同源连接应恢复挂载")
            if rotating {
                #expect(s.currentPermitSnapshot.latestFrame?.orientation == .landscape90, "必须保留仅投屏期间收到的真实旋转帧")
            }
            #expect(sendHome(s).wasDispatched == true)
        }

        // 9. R4 P1-5：兼容入口严禁绕过新帧要求（重连后 frameID:0 流头 / 旋转冻结后只读开关 / permitBox.update 换代后只读开关）
        do {
            // ① 重连清空末帧后 frameID:0 流头必须拒收
            let trZero = ReplayInputTransport(connected: true)
            let sZero = await makeLegacy(trZero)
            _ = await sZero.invalidateSessionAndBeginReconnect(reason: "lost", recoverable: true, keepVideoFrozen: false)
            #expect(await sZero.acceptFrameMetadata(session: sZero.currentPermitSnapshot.session, frameID: 0, sourceSize: size, orientation: .portrait0) == nil)
            await sZero.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(sZero.currentPermitSnapshot.latestFrame == nil && !sZero.currentPermitSnapshot.isInputAuthorized && !sendHome(sZero).wasDispatched)

            // ② 旋转冻结后只读开关不得借旧几何合成伪帧绕过
            let trFreeze = ReplayInputTransport(connected: true)
            let sFreeze = await makeLegacy(trFreeze)
            sFreeze.freezeVideoInputForGeometryTransition()
            await sFreeze.setViewOnly(true)
            await sFreeze.setViewOnly(false)
            await sFreeze.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(sFreeze.currentPermitSnapshot.latestFrame == nil && !sFreeze.currentPermitSnapshot.isInputAuthorized && !sendHome(sFreeze).wasDispatched)

            // ③ permitBox.update 推进代次后必须同步撤权、要求新帧，且只读开关不得恢复
            let trGen = ReplayInputTransport(connected: true)
            let sGen = await makeLegacy(trGen)
            sGen.permitBox.update { p in
                p = InputPermit(
                    session: p.session.nextGeneration(),
                    platform: p.platform,
                    isViewOnly: false,
                    videoReady: false,
                    controlState: p.controlState,
                    geometryID: p.geometryID,
                    sourceSize: p.sourceSize,
                    orientation: p.orientation,
                    activeCrop: p.activeCrop,
                    capabilities: p.capabilities,
                    bindingRequired: false,
                    bindingProof: nil,
                    activeOwner: .localUser
                )
            }
            #expect(sGen.currentPermitSnapshot.requiresFreshFrameForControl == true)
            #expect(sGen.currentPermitSnapshot.isInputAuthorized == false)
            await sGen.setViewOnly(true)
            await sGen.setViewOnly(false)
            await sGen.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(sGen.currentPermitSnapshot.requiresFreshFrameForControl == true && !sendHome(sGen).wasDispatched)
        }
    }

    @available(*, deprecated)
    @Test("PR #33 Round 5 专项回归（P0-1 ~ P0-4 / P1-1 ~ P1-5 / 越界第二次按下清理旧手势）")
    func round5AdversarialReviewRegressions() async throws {
        let size = PixelSize(width: 300, height: 600)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 600))
        let center = CGPoint(x: 150, y: 300)
        func makeRec(_ name: String = "R5回归") -> DeviceRecord {
            DeviceRecord(platform: .android, displayName: name, transport: .replay)
        }
        func sendHome(_ s: DeviceSession) -> Bool {
            s.inputExecutor.dispatchSynchronously(
                InputIntent(context: s.permitStateMachine.currentInputContext(), sequence: 9, action: .home, enqueuedAtNanoseconds: 1)
            ).wasDispatched
        }
        func makeLegacy(_ t: ReplayInputTransport, header: UInt64 = 1) async -> DeviceSession {
            let s = DeviceSession(record: makeRec(), isViewOnly: false, initialCapabilities: .fullReplay, transport: t)
            _ = await s.acceptFrameMetadata(session: s.currentPermitSnapshot.session, frameID: header, sourceSize: size, orientation: .portrait0)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            return s
        }
        func makeCanonical(_ c: ReplayControlConnection, clock: any MonotonicClock = ManualClock()) -> DeviceSession {
            let s = DeviceSession(
                record: makeRec(),
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked,
                clock: clock,
                initialConnection: c
            )
            let k = s.permitStateMachine
            _ = k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0)
            _ = k.enableControl(expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch)
            return s
        }

        // 1. R5 P0-1 & P1-5 & R6 P2-1：旧待启控请求绑定于权威内核（含 A 已连接真实登记缓存 + A 未连接双场景），绝不迁移至直接通过 permitStateMachine.attachControlConnection 挂载的新连接 B，也绝不覆盖显式 disableControl
        for mode in ["session", "kernel", "session-connected", "kernel-connected", "disable-before-frame"] {
            let a = ReplayInputTransport(connected: mode != "session" && mode != "kernel")
            let b = ReplayControlConnection()
            let s = DeviceSession(record: makeRec("P0-1-\(mode)"), isViewOnly: false, initialCapabilities: Capabilities(), transport: a)
            let k = s.permitStateMachine
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            if mode.hasPrefix("kernel") { _ = k.attachControlConnection(b) }
            if mode.hasPrefix("session") { _ = s.attachControlConnection(b) }
            if mode == "disable-before-frame" { _ = await s.disableControl(reason: "manual") }
            _ = await s.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0)
            #expect(k.snapshot().controlReady == false, "\(mode): 首帧到达绝不可启控新连接 B 或覆盖显式禁控")
            #expect(sendHome(s) == false && b.homePressCount == 0)
        }

        // 2. R5 P0-2：旧 setTransport(Flap) 二次探测失败时在同一权威锁内关闭并撤权原旧连接 A，绝不留活 A 继续收包
        do {
            final class FlapTransport: SynchronousInputTransport, @unchecked Sendable {
                private let calls = OSAllocatedUnfairLock<Int>(initialState: 0)
                var isConnected: Bool { calls.withLock { n in n += 1; return n == 1 } }
                func send(_ command: VerifiedInputCommand) throws {}
            }
            for mode in ["session", "executor"] {
                let oldT = ReplayInputTransport(connected: true)
                let s = await makeLegacy(oldT)
                let beforeConn = s.currentPermitSnapshot.activeConnectionID
                let flap = FlapTransport()
                if mode == "session" { await s.setTransport(flap) } else { s.inputExecutor.setTransport(flap) }
                #expect(s.currentPermitSnapshot.activeConnectionID != beforeConn, "\(mode): 替换失败必须关闭原连接 A")
                #expect(sendHome(s) == false && oldT.homePressCount == 0, "\(mode): 原连接 A 绝不可再收到 Home")
            }
        }

        // 3. R5 P0-3 & 显式 disableControl：enableControl 观测到断连或显式 disableControl 后，切换仅投屏绝不可复活旧连接
        for mode in ["failedProbe", "disable"] {
            let t = ReplayInputTransport(connected: true)
            let s = await makeLegacy(t, header: 0)
            let k = s.permitStateMachine
            if mode == "failedProbe" {
                t.setConnected(false)
                #expect(k.enableControl(expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == false)
                #expect(k.snapshot().activeConnectionID == nil && k.snapshot().requiresFreshFrameForControl == true && k.snapshot().isInputAuthorized == false)
            } else {
                _ = await s.disableControl(reason: "stop")
            }
            t.setConnected(mode == "failedProbe")
            await s.setViewOnly(true)
            await s.setViewOnly(false)
            t.setConnected(true)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(s.currentPermitSnapshot.activeConnectionID == nil, "\(mode): 故障或禁控后切换仅投屏绝不可复活旧传输")
            #expect(s.currentPermitSnapshot.requiresFreshFrameForControl == true)
            #expect(sendHome(s) == false && t.receivedCommands.isEmpty)
        }

        // 4. R5 P0-4 & P1-3：合成仅投屏恢复帧使用 frameID=0 绝不抢占 Android 延迟旋转元数据 frameID=1，且旋转帧在 before/between/after 三个时序下均保持正确横屏坐标
        do {
            let t = ReplayInputTransport(connected: true)
            let s = await makeLegacy(t, header: 0)
            let k = s.permitStateMachine
            t.setConnected(false)
            await s.setViewOnly(true)
            let producedDuringViewOnly = DispatchTime.now().uptimeNanoseconds
            await s.setViewOnly(false)
            t.setConnected(true)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            let accepted = await s.acceptFrameMetadata(
                session: k.currentSession,
                frameID: 1,
                sourceSize: PixelSize(width: 600, height: 300),
                orientation: .portrait0,
                receivedAtNanoseconds: producedDuringViewOnly
            )
            #expect(accepted != nil, "延迟到达的 Android 旋转元数据 frameID=1 绝不可被合成帧阻塞")
            let r = InputRouter()
            r.register(session: s)
            let tap = r.sendTap(
                to: s.deviceID,
                viewPoint: CGPoint(x: 300, y: 150),
                viewport: SurfaceViewport(boundsSize: CGSize(width: 600, height: 300))
            )
            #expect(tap.wasDispatched == true)
            let pixel = try #require(t.receivedCommands.last?.videoPixelPoint)
            #expect(pixel == VideoPixelPoint(x: 300, y: 150, videoWidth: 600, videoHeight: 300), "横屏中心像素坐标必须为 (300,150)@600x300，实际：\(pixel)")
        }
        for timing in ["before", "between", "after"] {
            let t = ReplayInputTransport(connected: true)
            let s = await makeLegacy(t, header: 0)
            t.setConnected(false)
            await s.setViewOnly(true)
            func sendRotate() async -> Bool {
                await s.acceptFrameMetadata(
                    session: s.currentPermitSnapshot.session,
                    frameID: 1,
                    sourceSize: PixelSize(width: 600, height: 300),
                    orientation: .landscape90
                ) != nil
            }
            if timing == "before" { #expect(await sendRotate() == true) }
            await s.setViewOnly(false)
            if timing == "between" { #expect(await sendRotate() == true) }
            t.setConnected(true)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            if timing == "after" { #expect(await sendRotate() == true) }
            let snap = s.currentPermitSnapshot
            #expect(snap.activeConnectionID != nil, "timing=\(timing): 退出仅投屏后同源连接应恢复挂载")
            #expect(snap.latestFrame?.orientation == .landscape90, "timing=\(timing): 必须保留旋转后的横屏方向")
            #expect(sendHome(s) == true)
        }

        // 5. R5 P1-1 & 越界第二次按下清理旧手势：等待首次许可快照期间被 selectDevice(nil) / cancelActiveGesture / A→nil→A 抢占时零落盘
        do {
            final class GateClock: MonotonicClock, @unchecked Sendable {
                let arm = OSAllocatedUnfairLock<Bool>(initialState: false)
                let hit = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                func nowNanoseconds() -> UInt64 {
                    if arm.withLock({ f in let was = f; f = false; return was }) {
                        hit.signal()
                        _ = release.wait(timeout: .now() + 3.0)
                    }
                    return 1_000
                }
            }
            for mode in ["nil", "cancel", "ABA"] {
                let clock = GateClock()
                let c = ReplayControlConnection()
                let s = makeCanonical(c, clock: clock)
                let k = s.permitStateMachine
                let r = InputRouter()
                r.register(session: s)
                r.selectDevice(s.deviceID)
                let started = DispatchSemaphore(value: 0)
                let done = DispatchSemaphore(value: 0)
                func waitSem(_ sem: DispatchSemaphore, seconds: Double) async -> DispatchTimeoutResult {
                    await withCheckedContinuation { cont in
                        DispatchQueue.global(qos: .userInitiated).async {
                            cont.resume(returning: sem.wait(timeout: .now() + seconds))
                        }
                    }
                }
                clock.arm.withLock { $0 = true }
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = k.enableControl(expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch)
                }
                #expect(await waitSem(clock.hit, seconds: 2.0) == .success)
                DispatchQueue.global(qos: .userInitiated).async {
                    started.signal()
                    _ = r.beginGesture(on: s.deviceID, viewPoint: center, viewport: viewport)
                    done.signal()
                }
                #expect(await waitSem(started, seconds: 2.0) == .success)
                #expect(await waitSem(done, seconds: 0.05) == .timedOut)
                if mode == "cancel" { r.cancelActiveGesture() } else { r.selectDevice(nil) }
                if mode == "ABA" { r.selectDevice(s.deviceID) }
                clock.release.signal()
                #expect(await waitSem(done, seconds: 2.0) == .success)
                #expect(c.committedRecords.isEmpty, "entry wait \(mode): 等待快照期间被取消后写入必须为 0")
                #expect(k.hasActiveGesture == false, "entry wait \(mode): 不得残留活跃手势")
            }

            // 越界第二次按下必须先安全清理前序活跃手势，旧手势 MOVE 不得继续写入
            let c2 = ReplayControlConnection()
            let s2 = makeCanonical(c2)
            let r2 = InputRouter()
            r2.register(session: s2)
            let firstG = try #require(r2.beginGesture(on: s2.deviceID, viewPoint: center, viewport: viewport).gestureID)
            let invalidSecond = r2.beginGesture(on: s2.deviceID, viewPoint: CGPoint(x: -2, y: 10), viewport: viewport)
            #expect(invalidSecond.gestureID == nil)
            #expect(s2.permitStateMachine.hasActiveGesture == false, "越界第二次按下必须先清理前序活跃手势")
            #expect(r2.updateGesture(gestureID: firstG, viewPoint: center, viewport: viewport).wasDispatched == false)
        }

        // 6. R5 P1-2 & R6 P2-2：同纪元手势墓碑永不环形淘汰（超过 4,096 次其他取消后仍拒绝；小上限溢出后 fail-closed 拒新按下、放行独立 Home、刷新几何纪元后恢复）
        for limit in [2, 65_536] {
            let c = ReplayControlConnection()
            let s = DeviceSession(
                record: makeRec("P1-2-\(limit)"),
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked,
                initialConnection: c,
                maxTrackedIntentsPerEpoch: limit
            )
            let k = s.permitStateMachine
            _ = k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: size, orientation: .portrait0)
            _ = k.enableControl(expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch)
            let g = UUID()
            func dispatchDown(_ gid: UUID) -> Bool {
                s.inputExecutor.dispatchSynchronously(
                    InputIntent(context: k.currentInputContext(), gestureID: gid, sequence: 1, action: .touchDown(NormalizedPoint(u: 0.5, v: 0.5)), enqueuedAtNanoseconds: 1)
                ).wasDispatched
            }
            k.cancelActiveGestureIfMatches(gestureID: g, channelTrusted: true)
            for _ in 0..<4_096 {
                k.cancelActiveGestureIfMatches(gestureID: UUID(), channelTrusted: true)
            }
            #expect(dispatchDown(g) == false, "limit=\(limit): 超过 4,096 次其他取消后原墓碑手势 G 仍必须被拒绝")
            if limit == 2 {
                #expect(dispatchDown(UUID()) == false, "limit=2: 墓碑溢出后同纪元新按下必须 fail-closed 拒绝")
                #expect(sendHome(s) == true, "limit=2: 墓碑溢出仅阻断新按下，不影响独立非手势动作 Home")
                #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 2, sourceSize: PixelSize(width: 600, height: 300), orientation: .portrait0) != nil)
            }
            #expect(dispatchDown(UUID()) == true, "limit=\(limit): 未溢出或刷新几何纪元后新按下应正常放行")
        }

        // 7. R5 P1-4：旧 setTransport 阻塞探测期间会话已从 G1 换代到 G2 并恢复授权，探测返回 false 绝不可误断 G2
        do {
            final class OfflineCandidate: SynchronousInputTransport, @unchecked Sendable {
                let started = DispatchSemaphore(value: 0)
                let resume = DispatchSemaphore(value: 0)
                var isConnected: Bool {
                    started.signal()
                    _ = resume.wait(timeout: .now() + 2.0)
                    return false
                }
                func send(_ command: VerifiedInputCommand) throws {}
            }
            for mode in ["session", "executor"] {
                let a = ReplayInputTransport(connected: true)
                let b = OfflineCandidate()
                let s = DeviceSession(record: makeRec("P1-4-\(mode)"), isViewOnly: false, initialCapabilities: .fullReplay, transport: a)
                let k = s.permitStateMachine
                let swapTask = Task.detached {
                    if mode == "session" { await s.setTransport(b) } else { s.inputExecutor.setTransport(b) }
                }
                let hit = await withCheckedContinuation { cont in
                    DispatchQueue.global(qos: .userInitiated).async {
                        cont.resume(returning: b.started.wait(timeout: .now() + 2.0) == .success)
                    }
                }
                #expect(hit == true)
                _ = k.invalidateSessionAndBeginReconnect(reason: "fixture", recoverable: true, keepVideoFrozen: false)
                let gen2 = k.currentSession
                let epoch1 = k.currentConnectionEpoch
                #expect(k.acceptFrameMetadata(session: gen2, frameID: 1, sourceSize: size, orientation: .portrait0) != nil)
                #expect(k.enableControl(expectedSession: gen2, expectedConnectionEpoch: epoch1) == true)
                #expect(k.grantAuthorization(owner: .localUser, expectedSession: gen2, expectedConnectionEpoch: epoch1, expectedAuthorizationSequence: k.currentAuthorizationSequence) != nil)
                b.resume.signal()
                await swapTask.value
                let after = k.snapshot()
                #expect(after.activeConnectionID != nil && after.isInputAuthorized == true && after.connectionEpoch == epoch1, "\(mode): 旧代次 G1 失败探测返回后绝不可误断已恢复的 G2")
            }
        }
    }

    @Test("PR #33 Round 6 专项回归（P0-1 ~ P0-5 / P1-1 ~ P1-2：永久锁闭旧兼容、仅投屏禁控、统一断连探针、待启控防覆盖、延迟旋转零错坐标、首次 setTransport 与接管归属保留）")
    @available(*, deprecated, message: "覆盖 PR 2 过渡兼容路径的 Round 6 回归，PR 3b 随旧垫片一并清理")
    func round6AdversarialRegressions() async throws {
        let portrait = PixelSize(width: 300, height: 600)
        let landscape = PixelSize(width: 600, height: 300)
        let landscapeViewport = SurfaceViewport(boundsSize: CGSize(width: 600, height: 300))
        let landscapeCenter = CGPoint(x: 300, y: 150)

        func makeRec(_ name: String = "R6") -> DeviceRecord {
            DeviceRecord(platform: .android, displayName: name, transport: .replay)
        }
        func sendHome(_ s: DeviceSession) -> Bool {
            s.inputExecutor.dispatchSynchronously(
                InputIntent(context: s.permitStateMachine.currentInputContext(), sequence: 9, action: .home, enqueuedAtNanoseconds: 1)
            ).wasDispatched
        }
        func makeLegacy(_ t: ReplayInputTransport, withFirstFrame: Bool = true) async -> DeviceSession {
            let s = DeviceSession(record: makeRec(), isViewOnly: false, initialCapabilities: .fullReplay, transport: t)
            if withFirstFrame {
                _ = await s.acceptFrameMetadata(session: s.currentPermitSnapshot.session, frameID: 0, sourceSize: portrait, orientation: .portrait0)
            }
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            return s
        }
        func toggleViewOnlyAndRestore(_ s: DeviceSession, _ t: ReplayInputTransport) async {
            await s.setViewOnly(false)
            t.setConnected(true)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
        }

        // 1. R6 P0-1：直挂规范连接 B 后即使 B 显式重授权并关闭，切换仅投屏绝不可复活旧传输 A 或借旧几何恢复 B；同源 A 内核直收旋转帧则正确保留横屏几何
        for op in ["geometryB", "returnToA", "returnToA-sessionFrame", "directRotation"] {
            let a = ReplayInputTransport(connected: true)
            let s = await makeLegacy(a)
            let k = s.permitStateMachine
            let b = ReplayControlConnection()
            if op != "directRotation" {
                #expect(k.attachControlConnection(b) != nil)
            }
            if op == "returnToA-sessionFrame" {
                #expect(await s.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: landscape, orientation: .portrait0) != nil)
            } else {
                #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: landscape, orientation: .portrait0) != nil)
            }
            #expect(k.enableControl(expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == true)
            #expect(k.grantAuthorization(owner: .localUser, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch, expectedAuthorizationSequence: k.currentAuthorizationSequence) != nil)
            if op.hasPrefix("returnToA") { b.close() }
            await s.setViewOnly(true)
            await toggleViewOnlyAndRestore(s, a)
            let r = InputRouter()
            r.register(session: s)
            let tap = r.sendTap(to: s.deviceID, viewPoint: landscapeCenter, viewport: landscapeViewport)
            if op == "directRotation" {
                #expect(tap.wasDispatched == true, "同源 A 直收旋转帧后退出仅投屏应保留横屏几何")
                #expect(a.receivedCommands.last?.videoPixelPoint == VideoPixelPoint(x: 300, y: 150, videoWidth: 600, videoHeight: 300))
            } else {
                #expect(tap.wasDispatched == false, "\(op): 挂载规范连接 B 后严禁复活旧传输 A 或伪造首帧恢复 B")
                #expect(a.receivedCommands.isEmpty && b.committedRecords.isEmpty)
            }
        }

        // 2. R6 P0-2 & P0-3（稳定断连）：仅投屏期间显式禁控/故障、断连后收旋转帧/待启控首帧/取消已签发令牌、markRecovered(controlReady: false)、clearPresentation 与仅投屏冻结均不可复活
        for op in ["disableDuring", "faultDuring", "disconnectGeometry", "disconnectPending", "cancelToken", "markFalse", "viewOnlyFreeze"] {
            let t = ReplayInputTransport(connected: true)
            let s = await makeLegacy(t, withFirstFrame: op != "disconnectPending")
            let k = s.permitStateMachine
            switch op {
            case "disconnectGeometry", "disconnectPending":
                t.setConnected(false)
                _ = await s.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: landscape, orientation: .portrait0)
                let snap = k.snapshot()
                #expect(snap.activeConnectionID == nil && snap.isInputAuthorized == false && snap.requiresFreshFrameForControl == true, "\(op): 帧路径观测断连必须立即故障收口")
            case "cancelToken":
                let gid = UUID()
                let intent = InputIntent(context: k.currentInputContext(), gestureID: gid, sequence: 1, action: .touchDown(NormalizedPoint(u: 0.5, v: 0.5)), enqueuedAtNanoseconds: 1)
                guard case .success = k.issuePermitToken(for: intent) else {
                    Issue.record("cancelToken 前置签发失败")
                    return
                }
                t.setConnected(false)
                k.cancelActiveGestureIfMatches(gestureID: gid, channelTrusted: true)
                let snap = k.snapshot()
                #expect(snap.activeConnectionID == nil && snap.isInputAuthorized == false && snap.requiresFreshFrameForControl == true, "cancelToken 观测断连必须立即故障收口")
            case "markFalse":
                #expect(k.markRecovered(controlReady: false, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == true)
            default:
                break
            }
            t.setConnected(false)
            await s.setViewOnly(true)
            if op == "disableDuring" { _ = await s.disableControl(reason: "manual") }
            if op == "faultDuring" { _ = await s.disableControl(reason: "lost", controlState: .fault(reason: "lost", recoverable: true)) }
            if op == "viewOnlyFreeze" { k.freezeVideoInputForGeometryTransition() }
            await toggleViewOnlyAndRestore(s, t)
            #expect(sendHome(s) == false && t.homePressCount == 0, "\(op): 严禁借仅投屏切换复活输入")
        }

        // clearPresentation / markRecovered(controlReady: false) 后直接 updateControl(.ready) 亦不可自动续权
        for op in ["clearPresentation", "markFalseDirect"] {
            let t = ReplayInputTransport(connected: true)
            let s = await makeLegacy(t)
            let k = s.permitStateMachine
            if op == "clearPresentation" {
                _ = k.clearPresentation()
            } else {
                _ = k.markRecovered(controlReady: false, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch)
            }
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(k.snapshot().isInputAuthorized == false && sendHome(s) == false && t.homePressCount == 0, "\(op): 撤权后严禁自动续权")
        }

        // 3. R6 P0-3（单次探针与活跃手势抖动断连故障收口）：claimOwnership / markRecovered / enableControl(降级 drag) 绝不残留半故障活跃连接或错误返回 true
        do {
            final class FlapTransport: SynchronousInputTransport, @unchecked Sendable {
                let countdown = OSAllocatedUnfairLock<Int>(initialState: 1_000)
                let writes = OSAllocatedUnfairLock<Int>(initialState: 0)
                var isConnected: Bool {
                    countdown.withLock { c in c -= 1; return c >= 0 }
                }
                func send(_ command: VerifiedInputCommand) throws {
                    writes.withLock { $0 += 1 }
                }
            }
            // (a) 首次探针即断连（countdown=0）或有活跃手势时清理写入遇断连（countdown=1）：全部强制故障收口并永久锁闭旧兼容复活
            for (op, withGesture, initialCount) in [
                ("claim-zero", false, 0),
                ("recover-zero", false, 0),
                ("enable-drop-zero", false, 0),
                ("claim-gesture-flap", true, 1),
                ("recover-gesture-flap", true, 1),
                ("enable-drop-gesture-flap", true, 1),
            ] {
                let t = FlapTransport()
                let s = DeviceSession(record: makeRec(op), isViewOnly: false, initialCapabilities: .fullReplay, transport: t)
                let k = s.permitStateMachine
                _ = await s.acceptFrameMetadata(session: k.currentSession, frameID: 0, sourceSize: portrait, orientation: .portrait0)
                await s.updateControl(state: .ready, capabilities: .fullReplay)
                if withGesture {
                    let r = InputRouter()
                    r.register(session: s)
                    #expect(r.beginGesture(on: s.deviceID, viewPoint: CGPoint(x: 150, y: 300), viewport: SurfaceViewport(boundsSize: CGSize(width: 300, height: 600))).gestureID != nil)
                }
                let writesBefore = t.writes.withLock { $0 }
                t.countdown.withLock { $0 = initialCount }
                var noDrag = Capabilities.fullReplay
                noDrag.drag = .unavailable(reason: "stop")
                if op.hasPrefix("claim") {
                    _ = k.claimOwnership(InputOwner(label: "new"))
                } else if op.hasPrefix("recover") {
                    let res = k.markRecovered(controlReady: true, capabilities: withGesture ? noDrag : nil, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch)
                    #expect(res == false, "\(op): 观测断连时 markRecovered 必须返回 false")
                } else {
                    let res = k.enableControl(capabilities: noDrag, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch)
                    #expect(res == false, "\(op): 观测断连时 enableControl 必须返回 false")
                }
                let snap = k.snapshot()
                #expect(snap.activeConnectionID == nil && snap.connectionEpoch > 1 && snap.requiresFreshFrameForControl == true && snap.isInputAuthorized == false, "\(op): 观测断连后必须彻底故障收口")
                await s.setViewOnly(true)
                await s.setViewOnly(false)
                t.countdown.withLock { $0 = 1_000 }
                await s.updateControl(state: .ready, capabilities: .fullReplay)
                #expect(sendHome(s) == false && t.writes.withLock { $0 } == writesBefore, "\(op): 故障收口后切换仅投屏绝不可复活")
            }

            // (b) 抖动自定义 ControlConnection（首次 isOpen=false，随后又翻回 true）：issuePermitToken 观测到 false 必须直接故障收口，绝不二次探针放过
            final class FlappingFalseThenTrueConnection: ControlConnection, @unchecked Sendable {
                let connectionID = UUID()
                private let state = OSAllocatedUnfairLock<(closed: Bool, probes: Int, armedFalseOnce: Bool)>(initialState: (false, 0, false))
                func armFalseOnce() { state.withLock { $0.armedFalseOnce = true } }
                var isOpen: Bool {
                    state.withLock { s in
                        if s.closed { return false }
                        s.probes += 1
                        if s.armedFalseOnce {
                            s.armedFalseOnce = false
                            return false
                        }
                        return true
                    }
                }
                func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome { .committed }
                func close() { state.withLock { $0.closed = true } }
            }
            let flapConn = FlappingFalseThenTrueConnection()
            let flapSession = DeviceSession(
                record: makeRec("flap-conn"),
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked,
                initialConnection: flapConn
            )
            let fk = flapSession.permitStateMachine
            #expect(fk.acceptFrameMetadata(session: fk.currentSession, frameID: 1, sourceSize: portrait, orientation: .portrait0) != nil)
            #expect(fk.enableControl(expectedSession: fk.currentSession, expectedConnectionEpoch: fk.currentConnectionEpoch) == true)
            flapConn.armFalseOnce()
            let issueRes = fk.issuePermitToken(for: InputIntent(context: fk.currentInputContext(), sequence: 1, action: .home, enqueuedAtNanoseconds: 1))
            if case .failure(.transportDisconnected) = issueRes {
                let after = fk.snapshot()
                #expect(after.activeConnectionID == nil && after.isInputAuthorized == false && after.requiresFreshFrameForControl == true && flapConn.isOpen == false)
            } else {
                Issue.record("抖动连接返回一次 isOpen=false 时必须失败并永久关闭，实际：\(issueRes)")
            }
        }

        // 4. R6 P0-4：首帧前旧待启控缓存绝不可覆盖后续同纪元 enableControl / markRecovered 窄化后的能力集或 controlReady=false
        for op in ["pre-narrow", "pre-recoverFalse", "pre-recoverNarrow"] {
            let t = ReplayInputTransport(connected: true)
            let s = await makeLegacy(t, withFirstFrame: false)
            let k = s.permitStateMachine
            var narrowed = Capabilities.fullReplay
            narrowed.home = .unavailable(reason: "forbidden")
            switch op {
            case "pre-narrow":
                #expect(k.enableControl(capabilities: narrowed, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == true)
            case "pre-recoverFalse":
                #expect(k.markRecovered(controlReady: false, capabilities: narrowed, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == true)
            default:
                #expect(k.markRecovered(controlReady: true, capabilities: narrowed, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == true)
            }
            #expect(k.snapshot().capabilities.home.isAvailable == false)
            #expect(await s.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: portrait, orientation: .portrait0) != nil)
            let post = k.snapshot()
            #expect(post.capabilities.home.isAvailable == false, "\(op): 首帧到达后绝不可被旧待启控缓存覆写恢复 home 能力")
            #expect(post.controlReady == false && sendHome(s) == false && t.homePressCount == 0)
        }

        // 5. R6 P0-5 & R8 P0-2：仅投屏期间经 revokePermitAndDrain 失效旧几何后，退出仅投屏至真实延迟旋转帧到达前的窗口必须阻断错坐标点击，且旋转通知前生产的旧元数据必被拒绝
        do {
            let t = ReplayInputTransport(connected: true)
            let s = await makeLegacy(t)
            let r = InputRouter()
            r.register(session: s)
            t.setConnected(false)
            await s.setViewOnly(true)
            let preSignalTS = DispatchTime.now().uptimeNanoseconds
            _ = s.inputExecutor.revokePermitAndDrain(endActiveGestureIfTrusted: true) { permit in
                #expect(permit.isViewOnly == true)
            }
            let generatedAfterSignal = DispatchTime.now().uptimeNanoseconds
            await toggleViewOnlyAndRestore(s, t)

            // 真实旋转帧尚未到达前：绝不合成旧竖屏伪帧，点击必须拒绝；且旋转通知前生产的旧元数据必被拒绝不得抵消旋转计数
            #expect(await s.acceptFrameMetadata(session: s.currentPermitSnapshot.session, frameID: 1, sourceSize: portrait, orientation: .portrait0, receivedAtNanoseconds: preSignalTS) == nil)
            let tapBeforeRealFrame = r.sendTap(to: s.deviceID, viewPoint: landscapeCenter, viewport: landscapeViewport)
            #expect(tapBeforeRealFrame.wasDispatched == false, "延迟旋转元数据到达前绝不可借旧竖屏伪帧发送错坐标点击")
            #expect(t.receivedCommands.isEmpty)

            // 延迟真实横屏帧（通知后生产）到达后：自动启控并精准命中横屏中心
            #expect(await s.acceptFrameMetadata(session: s.currentPermitSnapshot.session, frameID: 2, sourceSize: landscape, orientation: .portrait0, receivedAtNanoseconds: generatedAfterSignal) != nil)
            let tapAfterRealFrame = r.sendTap(to: s.deviceID, viewPoint: landscapeCenter, viewport: landscapeViewport)
            #expect(tapAfterRealFrame.wasDispatched == true)
            #expect(t.receivedCommands.last?.videoPixelPoint == VideoPixelPoint(x: 300, y: 150, videoWidth: 600, videoHeight: 300))
        }

        // 6. R6 P1-1：空传输构造的旧兼容会话首次通过 DeviceSession.setTransport / DeviceInputExecutor.setTransport 挂载时，保留首帧前 updateControl(.ready) 兼容启控路径
        for api in ["session", "executor", "initial"] {
            let t = ReplayInputTransport(connected: true)
            let s = DeviceSession(record: makeRec("P1-1-\(api)"), isViewOnly: false, initialCapabilities: .fullReplay, transport: api == "initial" ? t : nil)
            if api == "session" { await s.setTransport(t) }
            if api == "executor" { s.inputExecutor.setTransport(t) }
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(await s.acceptFrameMetadata(session: s.currentPermitSnapshot.session, frameID: 1, sourceSize: portrait, orientation: .portrait0) != nil)
            #expect(s.currentPermitSnapshot.controlReady == true, "\(api): 首次挂载后首帧到达应正常启控")
            #expect(sendHome(s) == true && t.homePressCount == 1)
        }

        // 7. R6 P1-2：人工接管（claimOwnership humanTakeover: true）后切换仅投屏并恢复控制，必须保留接管后的新操作者而非倒退回初始操作者
        do {
            let t = ReplayInputTransport(connected: true)
            let s = await makeLegacy(t)
            let k = s.permitStateMachine
            let newOwner = InputOwner(label: "human-takeover-operator")
            _ = k.claimOwnership(newOwner, humanTakeover: true)
            #expect(k.currentInputContext().owner.id == newOwner.id)
            await s.setViewOnly(true)
            await toggleViewOnlyAndRestore(s, t)
            #expect(k.currentInputContext().owner.id == newOwner.id, "仅投屏恢复授权后操作者必须保持人工接管后的新归属")
            #expect(k.currentInputContext().owner.label == "human-takeover-operator")
            #expect(sendHome(s) == true && t.homePressCount == 1)
        }
    }

    @Test("PR #33 Round 7 专项回归（P0-1 ~ P0-5 / P1-1：连续/排队仅投屏旋转计数、规范仅投屏冻结、规范连接域阻断全旧提权入口、待启控/仅投屏人工接管、activeOwner=nil 不捏造本地用户及重复 ready 幂等）")
    @available(*, deprecated, message: "覆盖 PR 2 过渡兼容路径与规范冻结的 Round 7 回归，PR 3b 随旧垫片一并清理")
    func round7AdversarialRegressions() async throws {
        let portrait = PixelSize(width: 300, height: 600)
        let landscape = PixelSize(width: 600, height: 300)
        let portraitViewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 600))
        let landscapeViewport = SurfaceViewport(boundsSize: CGSize(width: 600, height: 300))

        func makeRec(_ name: String = "R7") -> DeviceRecord {
            DeviceRecord(platform: .android, displayName: name, transport: .replay)
        }
        func sendHome(_ s: DeviceSession) -> Bool {
            s.inputExecutor.dispatchSynchronously(
                InputIntent(context: s.permitStateMachine.currentInputContext(), sequence: 5, action: .home, enqueuedAtNanoseconds: 1)
            ).wasDispatched
        }
        func makeLegacy(_ a: ReplayInputTransport) async -> DeviceSession {
            let s = DeviceSession(record: makeRec(), isViewOnly: false, initialCapabilities: .fullReplay, transport: a)
            _ = await s.acceptFrameMetadata(session: s.currentPermitSnapshot.session, frameID: 0, sourceSize: portrait, orientation: .portrait0)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            return s
        }

        // 1. R7 P0-1 & P1-1：仅投屏连续旋转（second）、排队双旋转（twoQueued）、重复 updateControl(.ready)（repeatedReady）及冻结后帧（freeze/freezeAfterFrame）
        for op in ["single", "second", "twoQueued", "freeze", "freezeAfterFrame", "repeatedReady"] {
            let a = ReplayInputTransport(connected: true)
            let s = await makeLegacy(a)
            let k = s.permitStateMachine
            let r = InputRouter()
            r.register(session: s)
            a.setConnected(false)
            await s.setViewOnly(true)
            func signalRotation() {
                _ = s.inputExecutor.revokePermitAndDrain(endActiveGestureIfTrusted: true) { _ in }
            }
            if op == "second" || op == "freezeAfterFrame" {
                signalRotation()
                #expect(await s.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: landscape, orientation: .portrait0) != nil)
            }
            if op == "twoQueued" {
                signalRotation()
            }
            if op.hasPrefix("freeze") {
                k.freezeVideoInputForGeometryTransition()
            } else {
                signalRotation()
            }
            await s.setViewOnly(false)
            a.setConnected(true)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            if op == "repeatedReady" {
                await s.updateControl(state: .ready, capabilities: .fullReplay)
            }
            if op == "twoQueued" {
                // 第一张横屏中间帧到达，但第二次旋转的竖屏帧尚未到达，仍必须拒绝点击
                #expect(await s.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: landscape, orientation: .portrait0) != nil)
            }
            let backToPortrait = ["second", "twoQueued", "freezeAfterFrame"].contains(op)
            let targetViewport = backToPortrait ? portraitViewport : landscapeViewport
            let targetPoint = backToPortrait ? CGPoint(x: 150, y: 300) : CGPoint(x: 300, y: 150)
            let beforeTap = r.sendTap(to: s.deviceID, viewPoint: targetPoint, viewport: targetViewport)
            #expect(beforeTap.wasDispatched == false, "\(op): 最新旋转帧到达前绝不可放行错误坐标点击")
            #expect(k.snapshot().controlReady == false && k.snapshot().isInputAuthorized == false)

            let finalFrame = await s.acceptFrameMetadata(
                session: k.currentSession,
                frameID: backToPortrait ? 2 : 1,
                sourceSize: backToPortrait ? portrait : landscape,
                orientation: .portrait0
            )
            #expect(finalFrame != nil)
            let afterTap = r.sendTap(to: s.deviceID, viewPoint: targetPoint, viewport: targetViewport)
            if op.hasPrefix("freeze") {
                #expect(afterTap.wasDispatched == false && a.receivedCommands.isEmpty, "\(op): 冻结阻断旧兼容重连后不得复活")
            } else {
                let expectedPixel = backToPortrait
                    ? VideoPixelPoint(x: 150, y: 300, videoWidth: 300, videoHeight: 600)
                    : VideoPixelPoint(x: 300, y: 150, videoWidth: 600, videoHeight: 300)
                #expect(afterTap.wasDispatched == true, "\(op): 最新旋转帧到达后应自动恢复输入（含重复 ready 幂等）")
                #expect(a.receivedCommands.count == 1 && a.receivedCommands.last?.videoPixelPoint == expectedPixel)
            }
        }

        // 2. R7 P0-2：规范会话在仅投屏期间调用 freezeVideoInputForGeometryTransition() 必须立即确立权威冻结与冻结代次，退出仅投屏后在新帧到达前拒绝授权与点击
        do {
            let b = ReplayControlConnection()
            let s = DeviceSession(
                record: makeRec("canonical-freeze"),
                isViewOnly: true,
                authorizationPolicy: .explicitGrantRequired,
                initialCapabilities: .fullReplay,
                initialScreenLockState: .unlocked,
                initialConnection: b
            )
            let k = s.permitStateMachine
            let r = InputRouter()
            r.register(session: s)
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: landscape, orientation: .portrait0) != nil)
            s.freezeVideoInputForGeometryTransition()
            let frozenSnap = k.snapshot()
            #expect(frozenSnap.isViewOnly == true && frozenSnap.videoInputFrozen == true && frozenSnap.geometryFreezeEpoch == 1)

            await s.setViewOnly(false)
            #expect(k.enableControl(capabilities: .fullReplay, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == true)
            #expect(k.grantAuthorization(owner: .localUser, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch, expectedAuthorizationSequence: k.currentAuthorizationSequence) == nil, "仅投屏冻结后未收新帧前绝不可授予输入授权")
            #expect(r.sendTap(to: s.deviceID, viewPoint: CGPoint(x: 150, y: 300), viewport: portraitViewport).wasDispatched == false)
            #expect(b.committedRecords.isEmpty)

            // 收到真实新方向帧解除冻结后才允许授权并按新竖屏坐标点击
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 2, sourceSize: portrait, orientation: .portrait0) != nil)
            #expect(k.snapshot().videoInputFrozen == false)
            #expect(k.grantAuthorization(owner: .localUser, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch, expectedAuthorizationSequence: k.currentAuthorizationSequence) != nil)
            #expect(r.sendTap(to: s.deviceID, viewPoint: CGPoint(x: 150, y: 300), viewport: portraitViewport).wasDispatched == true)
            #expect(b.committedRecords.last?.payload.videoPixelPoint == VideoPixelPoint(x: 150, y: 300, videoWidth: 300, videoHeight: 600))
        }

        // 3. R7 P0-3：一旦挂载规范连接 B，全部废弃无护栏旧入口（updateControl(.ready)、无护栏 markRecovered、无护栏 grantInputAuthorization、无护栏 setBindingProof、setTransport）均须在权威锁内拒绝，严禁覆盖 B 的证明或能力
        for op in ["ready", "recover", "noGuard", "noGuardAfterDisable"] {
            let a = ReplayInputTransport(connected: true)
            let s = await makeLegacy(a)
            let k = s.permitStateMachine
            let b = ReplayControlConnection()
            #expect(k.attachControlConnection(b) != nil)
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: landscape, orientation: .portrait0) != nil)
            var narrow = Capabilities.fullReplay
            narrow.home = .unavailable(reason: "Home not supported on B")
            if op == "ready" || op == "recover" {
                #expect(k.enableControl(capabilities: narrow, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == true)
                #expect(k.grantAuthorization(owner: .localUser, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch, expectedAuthorizationSequence: k.currentAuthorizationSequence) != nil)
            }
            if op == "noGuardAfterDisable" {
                _ = k.disableControl(reason: "manual")
            }
            if op == "recover" {
                await s.markRecovered(controlReady: true, capabilities: .fullReplay)
            } else {
                await s.updateControl(state: .ready, capabilities: .fullReplay)
            }
            if op.hasPrefix("noGuard") {
                #expect(await s.grantInputAuthorization() == nil, "\(op): 挂载规范连接 B 后废弃无护栏 grantInputAuthorization 必须拒绝")
            }
            #expect(sendHome(s) == false && a.homePressCount == 0 && b.homePressCount == 0, "\(op): 旧兼容入口绝不可绕过 B 的能力集或授权边界")
        }

        for op in ["sessionFirst", "kernelFirst", "sessionReplace", "kernelReplace"] {
            let a = ReplayInputTransport(connected: op.hasSuffix("Replace"))
            let s = DeviceSession(record: makeRec(op), isViewOnly: false, bindingRequired: true, initialCapabilities: .fullReplay, transport: a)
            let k = s.permitStateMachine
            let oldProof = BindingProof(connectionToken: "A", verifiedAtNanoseconds: 1)
            if op.hasSuffix("Replace") {
                await s.setBindingProof(oldProof)
            }
            let b = ReplayControlConnection()
            if op.hasPrefix("session") {
                #expect(s.attachControlConnection(b) != nil)
            } else {
                #expect(k.attachControlConnection(b) != nil)
            }
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: landscape, orientation: .portrait0) != nil)
            var currentProof: BindingProof?
            if op.hasSuffix("Replace") {
                let p = BindingProof(connectionToken: "B", verifiedAtNanoseconds: 2)
                currentProof = p
                #expect(k.setBindingProof(p, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == true)
                #expect(k.enableControl(expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == true)
                #expect(k.grantAuthorization(owner: .localUser, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch, expectedAuthorizationSequence: k.currentAuthorizationSequence) != nil)
            }
            await s.setBindingProof(oldProof)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(k.snapshot().bindingProof?.proofID != oldProof.proofID, "\(op): 严禁将连接 A 的旧证明装到规范连接 B")
            if let currentProof {
                #expect(k.snapshot().bindingProof?.proofID == currentProof.proofID)
            } else {
                #expect(sendHome(s) == false && b.homePressCount == 0)
            }
            // 旧 setTransport(nil) 亦绝不可断开已挂载规范连接 B
            await s.setTransport(nil)
            #expect(k.activeConnectionID == b.connectionID && b.isOpen == true)
        }

        // 4. R7 P0-4：仅投屏期间或待启控期间发生人工接管（claimOwnership humanTakeover: true），旧自动化操作者绝不可在首帧到达后恢复控制
        for op in ["claimBeforeViewOnly", "claimInViewOnly", "claimDuringPending"] {
            let a = ReplayInputTransport(connected: true)
            let s = await makeLegacy(a)
            let k = s.permitStateMachine
            let automation = InputOwner(label: "automation", isHumanOperator: false)
            await s.claimOwnership(automation)
            if op == "claimBeforeViewOnly" {
                await s.claimOwnership(.localUser, humanTakeover: true)
            }
            a.setConnected(false)
            await s.setViewOnly(true)
            if op == "claimInViewOnly" {
                await s.claimOwnership(.localUser, humanTakeover: true)
            }
            _ = s.inputExecutor.revokePermitAndDrain(endActiveGestureIfTrusted: true) { _ in }
            await s.setViewOnly(false)
            a.setConnected(true)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            if op == "claimDuringPending" {
                await s.claimOwnership(.localUser, humanTakeover: true)
            }
            #expect(await s.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: landscape, orientation: .portrait0) != nil)
            let oldAutoHome = s.inputExecutor.dispatchSynchronously(
                InputIntent(context: k.currentInputContext(owner: automation), sequence: 111, action: .home, enqueuedAtNanoseconds: 1)
            ).wasDispatched
            #expect(oldAutoHome == false, "\(op): 人工接管后旧自动化操作者绝不可恢复控制")
            if op == "claimBeforeViewOnly" {
                #expect(k.snapshot().isInputAuthorized == true && k.snapshot().authorizationState.activeOwner?.id == InputOwner.localUser.id)
                #expect(sendHome(s) == true && a.homePressCount == 1)
            } else {
                #expect(k.snapshot().isInputAuthorized == false && sendHome(s) == false && a.homePressCount == 0, "\(op): 撤权分支人工接管后必须保持撤权直至显式授权")
            }
        }

        // 5. R7 P0-5：旧构造器显式传入 activeOwner: nil 时，普通 updateControl(.ready) 严禁捏造本地操作者并自动授权
        do {
            let a = ReplayInputTransport(connected: true)
            let s = DeviceSession(record: makeRec("noOwner"), isViewOnly: false, initialCapabilities: .fullReplay, activeOwner: nil, transport: a)
            let k = s.permitStateMachine
            #expect(k.snapshot().isInputAuthorized == false)
            #expect(await s.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: portrait, orientation: .portrait0) != nil)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(k.snapshot().isInputAuthorized == false && k.snapshot().authorizationState.activeOwner == nil, "activeOwner=nil 的会话严禁自动授权给本地操作者")
            #expect(sendHome(s) == false && a.homePressCount == 0)
        }
    }

    @Test("PR #33 Round 8 专项回归（P0-1 ~ P0-4 / P1-1：退出后与连续有控旋转冻结、旋转前旧元数据拒收、markRecovered/grant 不可绕过待旋转门禁、升格规范连接关闭旧意图补齐与无几何重复 ready 幂等）")
    @available(*, deprecated, message: "覆盖 PR 2 过渡兼容路径的 Round 8 回归，PR 3b 随旧垫片一并清理")
    func round8AdversarialRegressions() async throws {
        let portrait = PixelSize(width: 300, height: 600)
        let landscape = PixelSize(width: 600, height: 300)

        func makeRec(_ name: String = "R8") -> DeviceRecord {
            DeviceRecord(platform: .android, displayName: name, transport: .replay)
        }
        func sendTap(_ s: DeviceSession, size: PixelSize) -> Bool {
            let r = InputRouter()
            r.register(session: s)
            let w = Double(size.width), h = Double(size.height)
            return r.sendTap(to: s.deviceID, viewPoint: CGPoint(x: w / 2, y: h / 2), viewport: SurfaceViewport(boundsSize: CGSize(width: w, height: h))).wasDispatched
        }
        func makeLegacy(_ a: ReplayInputTransport, clock: ManualClock, first: Bool = true) async -> DeviceSession {
            let s = DeviceSession(record: makeRec(), isViewOnly: false, initialCapabilities: .fullReplay, clock: clock, transport: a)
            if first {
                _ = await s.acceptFrameMetadata(session: s.currentPermitSnapshot.session, frameID: 0, sourceSize: portrait, orientation: .portrait0)
            }
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            return s
        }
        func rotateViaDriver(_ s: DeviceSession) {
            _ = s.inputExecutor.revokePermitAndDrain(endActiveGestureIfTrusted: true) { permit in
                guard !permit.isViewOnly else { return }
                permit = InputPermit(
                    session: permit.session,
                    platform: permit.platform,
                    isViewOnly: permit.isViewOnly,
                    videoReady: false,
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
                    isInputAuthorized: permit.isInputAuthorized,
                    authorizationSequence: permit.authorizationSequence,
                    requiresPresentationEvidence: permit.requiresPresentationEvidence,
                    expectedSurfaceBinding: permit.expectedSurfaceBinding,
                    activePresentation: nil
                )
            }
        }

        // 1. R8 P0-1：退出仅投屏后未重挂前旋转（rotateBetweenExitAndReady）及有控状态连续两次旋转（doubleActive）均独立建立冻结代次与生产时间下界
        do {
            let a1 = ReplayInputTransport(connected: true)
            let c1 = ManualClock(initialNanoseconds: 100)
            let s1 = await makeLegacy(a1, clock: c1)
            let k1 = s1.permitStateMachine
            a1.setConnected(false)
            await s1.setViewOnly(true)
            c1.set(nanoseconds: 130)
            await s1.setViewOnly(false)
            rotateViaDriver(s1)
            #expect(k1.snapshot().videoInputFrozen == true && k1.snapshot().geometryFreezeEpoch == 1)
            a1.setConnected(true)
            await s1.updateControl(state: .ready, capabilities: .fullReplay)
            #expect(sendTap(s1, size: landscape) == false && a1.receivedCommands.isEmpty)

            let a2 = ReplayInputTransport(connected: true)
            let c2 = ManualClock(initialNanoseconds: 100)
            let s2 = await makeLegacy(a2, clock: c2)
            let k2 = s2.permitStateMachine
            c2.set(nanoseconds: 110); rotateViaDriver(s2)
            c2.set(nanoseconds: 130); rotateViaDriver(s2)
            #expect(k2.snapshot().geometryFreezeEpoch == 2, "连续两次有控旋转必须递增冻结纪元至 2")
            #expect(k2.acceptFrameMetadata(session: k2.currentSession, frameID: 1, sourceSize: landscape, orientation: .portrait0, receivedAtNanoseconds: 120) == nil, "早于第二次旋转下界 130ns 的 120ns 中间帧必须拒绝")
            #expect(sendTap(s2, size: portrait) == false && a2.receivedCommands.isEmpty)
        }

        // 2. R8 P0-2：仅投屏旋转通知（130ns）后，过早生产的 115ns/120ns 元数据必被拒收且不得抵消计数，135ns/140ns 合法延迟元数据正常恢复
        for (staleTS, validTS) in [(UInt64(115), UInt64(140)), (UInt64(120), UInt64(135))] {
            let a = ReplayInputTransport(connected: true)
            let c = ManualClock(initialNanoseconds: 100)
            let s = await makeLegacy(a, clock: c)
            let k = s.permitStateMachine
            a.setConnected(false)
            await s.setViewOnly(true)
            c.set(nanoseconds: 130)
            rotateViaDriver(s)
            await s.setViewOnly(false)
            a.setConnected(true)
            await s.updateControl(state: .ready, capabilities: .fullReplay)
            c.set(nanoseconds: 140)
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: portrait, orientation: .portrait0, receivedAtNanoseconds: staleTS) == nil, "早于旋转通知时刻 130ns 的 \(staleTS)ns 旧元数据必须拒收")
            #expect(sendTap(s, size: landscape) == false && a.receivedCommands.isEmpty)
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 2, sourceSize: landscape, orientation: .portrait0, receivedAtNanoseconds: validTS) != nil)
            #expect(sendTap(s, size: landscape) == true)
            #expect(a.receivedCommands.last?.videoPixelPoint == VideoPixelPoint(x: 300, y: 150, videoWidth: 600, videoHeight: 300))
        }

        // 3. R8 P0-3：仅投屏待旋转期间（保留已连接传输），旧版与规范 markRecovered 及显式 grantAuthorization 均不可绕过待旋转门禁
        for canonicalRecovery in [false, true] {
            let a = ReplayInputTransport(connected: true)
            let c = ManualClock(initialNanoseconds: 100)
            let s = await makeLegacy(a, clock: c)
            let k = s.permitStateMachine
            await s.setViewOnly(true)
            c.set(nanoseconds: 110)
            rotateViaDriver(s)
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: landscape, orientation: .portrait0) != nil)
            c.set(nanoseconds: 130)
            rotateViaDriver(s)
            await s.setViewOnly(false)
            if canonicalRecovery {
                _ = k.markRecovered(controlReady: true, capabilities: .fullReplay, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch)
            } else {
                await s.markRecovered(controlReady: true, capabilities: .fullReplay)
            }
            #expect(k.snapshot().requiresFreshFrameForControl == true, "待旋转门禁期间必须保持 requiresFreshFrameForControl == true")
            #expect(k.grantAuthorization(owner: .localUser, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch, expectedAuthorizationSequence: k.currentAuthorizationSequence) == nil)
            #expect(sendTap(s, size: portrait) == false && a.receivedCommands.isEmpty)
        }

        // 4. R8 P0-4：旧会话经 DeviceSession 或内核 attachControlConnection 升格规范连接 B 后，永久关闭旧式 InputIntent(session:...) 自动补齐
        for promoteViaSession in [true, false] {
            let b = ReplayControlConnection()
            let c = ManualClock(initialNanoseconds: 100)
            let s = await makeLegacy(ReplayInputTransport(connected: true), clock: c)
            let k = s.permitStateMachine
            if promoteViaSession {
                #expect(s.attachControlConnection(b) != nil)
            } else {
                #expect(k.attachControlConnection(b) != nil)
            }
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 1, sourceSize: portrait, orientation: .portrait0) != nil)
            #expect(k.enableControl(capabilities: .fullReplay, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch) == true)
            #expect(k.grantAuthorization(owner: .localUser, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch, expectedAuthorizationSequence: k.currentAuthorizationSequence) != nil)
            let staleLegacyIntent = InputIntent(session: k.currentSession, geometryID: k.currentGeometryID, owner: .localUser, sequence: 77, action: .home, enqueuedAtNanoseconds: 100)
            let staleCanonicalIntent = InputIntent(context: k.currentInputContext(), sequence: 78, action: .home, enqueuedAtNanoseconds: 100)
            _ = k.revokeAuthorization()
            #expect(k.grantAuthorization(owner: .localUser, expectedSession: k.currentSession, expectedConnectionEpoch: k.currentConnectionEpoch, expectedAuthorizationSequence: k.currentAuthorizationSequence) != nil)
            #expect(s.inputExecutor.dispatchSynchronously(staleCanonicalIntent).wasDispatched == false)
            #expect(s.inputExecutor.dispatchSynchronously(staleLegacyIntent).wasDispatched == false, "升格规范连接 B 后绝不可为旧式 InputIntent 自动补齐新授权序号")
            #expect(b.homePressCount == 0)
        }

        // 5. R8 P1-1：无历史几何会话退出仅投屏后重复调用 updateControl(.ready) 保持幂等，首帧到达后正常恢复点击
        for repeatCount in [1, 2] {
            let a = ReplayInputTransport(connected: true)
            let c = ManualClock(initialNanoseconds: 100)
            let s = await makeLegacy(a, clock: c, first: false)
            let k = s.permitStateMachine
            a.setConnected(false)
            await s.setViewOnly(true)
            await s.setViewOnly(false)
            a.setConnected(true)
            for _ in 0..<repeatCount {
                await s.updateControl(state: .ready, capabilities: .fullReplay)
            }
            #expect(sendTap(s, size: landscape) == false && a.receivedCommands.isEmpty)
            #expect(k.acceptFrameMetadata(session: k.currentSession, frameID: 2, sourceSize: landscape, orientation: .portrait0, receivedAtNanoseconds: 140) != nil)
            #expect(sendTap(s, size: landscape) == true, "repeatCount=\(repeatCount): 无历史几何会话重复 ready 后首帧到达应正常恢复")
            #expect(a.receivedCommands.last?.videoPixelPoint == VideoPixelPoint(x: 300, y: 150, videoWidth: 600, videoHeight: 300))
        }
    }
}
