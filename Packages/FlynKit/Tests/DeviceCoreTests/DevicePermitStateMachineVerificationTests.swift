import CoreGraphics
import DeviceCore
import Foundation
import Testing
import os

// MARK: - 1. 真实 DevicePermitStateMachine 的 PermitModelSubject 适配器（零特判、零绕过）

/// 不可重绑定的测试记录控制连接：完整记录每次真实 `write(_:capability:)` 尝试与审计快照，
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
    private let auditProvider: @Sendable (InputCommandPayload, CommitWriteCapability) -> RefCommitAuditSnapshot
    private let onCommitted: @Sendable (RefDispatchRecord) -> Void

    init(
        connectionID: UUID,
        sharedNextWriteOutcome: OSAllocatedUnfairLock<ControlWriteOutcome>,
        auditProvider: @escaping @Sendable (InputCommandPayload, CommitWriteCapability) -> RefCommitAuditSnapshot,
        onCommitted: @escaping @Sendable (RefDispatchRecord) -> Void
    ) {
        self.connectionID = connectionID
        self.boundEpochBox = OSAllocatedUnfairLock(initialState: 0)
        self.sharedNextWriteOutcome = sharedNextWriteOutcome
        self.auditProvider = auditProvider
        self.onCommitted = onCommitted
    }

    var isOpen: Bool {
        lock.withLock { $0.open }
    }

    func setBoundEpoch(_ epoch: UInt64) {
        boundEpochBox.withLock { $0 = epoch }
    }

    func write(_ payload: InputCommandPayload, capability: CommitWriteCapability) -> ControlWriteOutcome {
        let audit = auditProvider(payload, capability)
        let refAction = Self.toRefAction(payload.action)
        let result: (ControlWriteOutcome, RefDispatchRecord?) = lock.withLock { state in
            guard state.open else {
                let outcome = ControlWriteOutcome.notSent(reason: "连接已关闭")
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

    private static func toRefWriteOutcome(_ outcome: ControlWriteOutcome) -> RefWriteOutcome {
        switch outcome {
        case .committed: return .committed
        case .notSent(let reason): return .notSent(reason: reason)
        case .deliveryUnknown(let reason): return .deliveryUnknown(reason: reason)
        }
    }

    private static func toRefAction(_ action: InputAction) -> RefInputAction {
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
    private let config: RefModelConfig
    private let clock: ManualClock
    private let machine: DevicePermitStateMachine
    private let globalLogLock = OSAllocatedUnfairLock<[RefDispatchRecord]>(initialState: [])
    private let preWriteSnapshotLock = OSAllocatedUnfairLock<PermitStateSnapshot?>(initialState: nil)
    private let sharedNextWriteOutcome = OSAllocatedUnfairLock<ControlWriteOutcome>(initialState: .committed)
    private var connections: [UUID: RecordingControlConnection] = [:]
    private var issuedRealTokens: [UInt64: InputPermitToken] = [:]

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
        // 每次可能触发写入的动作前先抓取权威快照，供 RecordingControlConnection 构造无死锁审计快照。
        let initialPreSnap = machine.snapshot()
        preWriteSnapshotLock.withLock { $0 = initialPreSnap }

        switch action {
        case .advanceClock(let delta):
            clock.advance(nanoseconds: delta)
            return .unit

        case .attachNewConnection(let connectionID):
            if let existing = connections[connectionID] {
                _ = machine.attachControlConnection(existing)
                return .uint64Result(machine.currentConnectionEpoch)
            }
            let preLock = preWriteSnapshotLock
            let logLock = globalLogLock
            let clockRef = clock
            let conn = RecordingControlConnection(
                connectionID: connectionID,
                sharedNextWriteOutcome: sharedNextWriteOutcome,
                auditProvider: { payload, cap in
                    let pre = preLock.withLock { $0 }!
                    let now = clockRef.nowNanoseconds()
                    let bindingOK = !pre.bindingRequired || (pre.bindingProof?.isValid(at: now) == true)
                    let presentationValid: Bool = {
                        guard let expected = pre.expectedSurfaceBinding,
                              let receipt = pre.activePresentation else { return false }
                        return receipt.binding == expected
                            && receipt.session == pre.session
                            && receipt.geometryID == pre.geometryID
                            && pre.geometryID != 0
                            && receipt.hasValidDisplayPresentationTimestamp
                    }()
                    let presentationOK: Bool = {
                        if pre.requiresPresentationEvidence {
                            return presentationValid && payload.binding != nil && payload.binding == pre.activePresentation?.binding
                        }
                        if let ctxBinding = payload.binding {
                            return presentationValid && ctxBinding == pre.activePresentation?.binding
                        }
                        return true
                    }()
                    return RefCommitAuditSnapshot(
                        stateRevision: cap.stateRevision,
                        sessionGeneration: pre.session.generation,
                        latestFrameSessionGeneration: pre.latestFrameSessionGeneration,
                        connectionEpoch: pre.connectionEpoch,
                        connectionID: cap.connectionID,
                        connectionWasOpenAtWrite: true,
                        connectionBoundEpoch: cap.connectionEpoch,
                        isViewOnly: pre.isViewOnly,
                        screenLockState: Self.toRefLockState(pre.screenLockState),
                        isAuthorized: pre.isInputAuthorized,
                        authorizationSequence: pre.authorizationSequence,
                        videoReady: pre.videoReady,
                        videoInputFrozen: pre.videoInputFrozen,
                        requiresFreshFrameForControl: pre.requiresFreshFrameForControl,
                        controlReady: pre.controlReady,
                        bindingSatisfied: bindingOK,
                        presentationSatisfied: presentationOK,
                        requiresPresentationEvidence: pre.requiresPresentationEvidence,
                        contextBindingPresent: payload.binding != nil,
                        geometryID: pre.geometryID,
                        capabilityAvailable: pre.capabilities[payload.action.requiredCapability].isAvailable,
                        isCleanupCancel: cap.isCleanupCancel
                    )
                },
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
                presentedAtNanoseconds: refReceipt.presentedAtNanoseconds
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
                issuedRealTokens[realToken.tokenID] = realToken
                let refToken = RefPermitToken(
                    tokenID: realToken.tokenID,
                    intentID: realToken.intentID,
                    context: refIntent.context,
                    bindingProofID: realToken.bindingProofID,
                    gestureID: realToken.gestureID,
                    action: refIntent.action,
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
            let postPreemptSnap = machine.snapshot()
            preWriteSnapshotLock.withLock { $0 = postPreemptSnap }
            return consumeRealToken(refToken)
        }
    }

    private mutating func consumeRealToken(_ refToken: RefPermitToken) -> RefActionOutcome {
        guard let realToken = issuedRealTokens[refToken.tokenID] else {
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
                presentedAtNanoseconds: $0.presentedAtNanoseconds
            )
        }
        var refWatermarks: [SurfaceBindingKey: RefPresentedFrameWaterMark] = [:]
        for (key, mark) in snap.highestPresentedFrameBySurface {
            refWatermarks[key] = RefPresentedFrameWaterMark(
                sessionGeneration: mark.sessionGeneration,
                frameID: mark.frameID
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
            requiresFreshFrameForControl: snap.requiresFreshFrameForControl,
            controlReady: snap.controlReady,
            geometryID: snap.geometryID,
            latestFrameID: snap.latestFrame?.frameID,
            latestFrameSessionGeneration: snap.latestFrameSessionGeneration,
            acceptedFrameIDsForCurrentGeometry: snap.acceptedFrameIDsForCurrentGeometry,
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

@Suite("DevicePermitStateMachine 真实单一权威许可内核对抗性验证与 TSan 套件", .serialized)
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
    func realKernelTargetedSecurityCounterexamples() {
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
        #expect(machine.acceptFrameMetadata(session: gen1, frameID: 2, sourceSize: PixelSize(width: 1080, height: 2340), orientation: .portrait0) != nil)
        clock.advance(nanoseconds: 5_000_000)
        #expect(machine.recordPresentation(PresentationReceipt(
            binding: surface1,
            session: gen1,
            frameID: 2,
            geometryID: machine.currentGeometryID,
            producedAtNanoseconds: 20_000_005_000,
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
}
