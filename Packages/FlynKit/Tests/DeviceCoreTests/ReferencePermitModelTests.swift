import DeviceCore
import Foundation
import Testing
import os

@Suite("ReferencePermitModel 独立规格、符号反例缩减、线性化与 10 项强制变异自检", .serialized)
struct ReferencePermitModelTests {

    private static let testDeviceID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private static let ownerA = InputOwner.localUser.id
    private static let ownerB = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private static let surface1 = SurfaceBindingKey(
        windowID: "window.main",
        surfaceID: UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!,
        bindingGeneration: 1,
        deviceID: testDeviceID
    )
    private static let surface2 = SurfaceBindingKey(
        windowID: "window.main",
        surfaceID: UUID(uuidString: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")!,
        bindingGeneration: 2,
        deviceID: testDeviceID
    )

    /// 构造已就绪可控参考模型（明确解锁 + 已连 E1 + 已出帧 + 已控制就绪 + 已授权）。
    private func makeReadyModel(
        policy: RefAuthPolicy = .explicitGrantRequired,
        bindingRequired: Bool = false,
        requiresPresentation: Bool = false,
        maxTrackedIntentsPerEpoch: Int = 256
    ) -> (model: ReferencePermitModel, conn1: UUID) {
        let cfg = RefModelConfig(
            deviceID: Self.testDeviceID,
            initialOwnerID: Self.ownerA,
            isViewOnly: false,
            isPermanentlyViewOnly: false,
            authorizationPolicy: policy,
            bindingRequired: bindingRequired,
            requiresPresentationEvidence: requiresPresentation,
            initialScreenLockState: .unknown(reason: "初始未知"),
            maxTrackedIntentsPerEpoch: maxTrackedIntentsPerEpoch
        )
        var model = ReferencePermitModel(config: cfg)
        let conn1 = UUID(uuidString: "c0000001-0000-0000-0000-000000000001")!
        _ = model.apply(.attachNewConnection(connectionID: conn1))
        _ = model.apply(.setScreenLock(.unlocked))
        _ = model.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
        if bindingRequired {
            let proof = RefBindingProof(proofID: UUID(), verifiedAtNanoseconds: model.snapshot.nowNanoseconds, validForNanoseconds: 50_000_000)
            _ = model.apply(.setBindingProof(proof, expectedSession: 1, expectedConnectionEpoch: 1))
        }
        if requiresPresentation {
            _ = model.apply(.bindSurface(Self.surface1, allowTrustedCancel: false))
            let receipt = RefPresentationReceipt(
                binding: Self.surface1,
                sessionGeneration: 1,
                frameID: 1,
                geometryID: model.snapshot.geometryID,
                producedAtNanoseconds: model.snapshot.nowNanoseconds,
                presentedAtNanoseconds: model.snapshot.nowNanoseconds + 1_000_000
            )
            _ = model.apply(.recordPresentation(receipt))
        }
        _ = model.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
        if policy == .explicitGrantRequired || !model.snapshot.authorizationState.isAuthorized {
            _ = model.apply(.grantAuthorization(
                ownerID: Self.ownerA,
                expectedSession: 1,
                expectedConnectionEpoch: 1,
                expectedAuthSequence: model.snapshot.authorizationState.sequence
            ))
        }
        return (model, conn1)
    }

    // MARK: - 1. 评审核心反例与边界规格验证（覆盖全部 P0/P1/P2 红线）

    @Test("核心反例 1–33：跨设备同号令牌隔离、同纪元 gestureID 唯一性、活跃手势禁穿插 tap/hold、显式画布绑定呈现与全部 P0/P1/P2 红线")
    func coreCounterexamplesEnforcedByReferenceModel() throws {
        // (1) P0-1 + P1-5：E1 签发令牌后换到 E2，E1 令牌绝不能写入 E2，E1 关闭后不可重用；
        // 且 attachNewConnection(E2) 必须清空 controlReady、bindingProof、置 requiresFreshFrameForControl=true 并撤权！
        do {
            var (model, conn1) = makeReadyModel(policy: .authorizedUntilRevoked, bindingRequired: true)
            let intent1 = RefInputIntent(
                intentID: UUID(),
                context: model.snapshot.currentInputContext(),
                gestureID: nil,
                sequence: 1,
                action: .tap(u: 0.5, v: 0.5),
                enqueuedAtNanoseconds: model.snapshot.nowNanoseconds
            )
            guard case .issuedToken(.success(let tokE1)) = model.apply(.issueToken(intent1)) else {
                Issue.record("预期 E1 签发成功")
                return
            }
            let conn2 = UUID(uuidString: "c0000002-0000-0000-0000-000000000002")!
            _ = model.apply(.attachNewConnection(connectionID: conn2))
            #expect(model.allConnections[conn1]?.isOpen == false)
            #expect(model.snapshot.controlReady == false, "重连 E2 绝不能继承 E1 的 controlReady")
            #expect(model.snapshot.bindingProofID == nil, "重连 E2 绝不能继承 E1 的 bindingProof")
            #expect(model.snapshot.requiresFreshFrameForControl == true, "重连 E2 必须等待新画面核对")
            #expect(model.snapshot.authorizationState.isAuthorized == false, "重连 E2 必须撤权等待重新授权")
            #expect(model.apply(.consumeToken(tokE1)) == .dispatch(.rejected(.permitTokenRevokedOrUnknown)))
            #expect(model.allConnections[conn2]?.committedRecords.isEmpty == true)

            // 即使立即按 E2 上下文构造新操作，在未完成新帧 + 新绑定 + enableControl + 重新授权前也必须被拒。
            let premIntentE2 = RefInputIntent(
                intentID: UUID(),
                context: model.snapshot.currentInputContext(),
                gestureID: nil,
                sequence: 2,
                action: .tap(u: 0.5, v: 0.5),
                enqueuedAtNanoseconds: model.snapshot.nowNanoseconds
            )
            #expect(model.apply(.issueToken(premIntentE2)) == .issuedToken(.failure(.unauthorizedOrRevoked)))

            // 试图复用已关闭的 conn1 ID 必须被拒绝（不可重绑定）。
            let epochBefore = model.snapshot.connectionEpoch
            _ = model.apply(.attachNewConnection(connectionID: conn1))
            #expect(model.snapshot.connectionEpoch == epochBefore)
            #expect(model.snapshot.activeConnectionID == conn2)
        }

        // (2) P0-2：E1 上产生的 InputContext 即使在 E2 完成新帧、控制就绪并重新授权后才请求签发，仍必须被拒。
        do {
            var (model, _) = makeReadyModel(policy: .authorizedUntilRevoked)
            let intentFromE1 = RefInputIntent(
                intentID: UUID(),
                context: model.snapshot.currentInputContext(),
                gestureID: nil,
                sequence: 1,
                action: .tap(u: 0.4, v: 0.4),
                enqueuedAtNanoseconds: model.snapshot.nowNanoseconds
            )
            let conn2 = UUID(uuidString: "c0000003-0000-0000-0000-000000000003")!
            _ = model.apply(.attachNewConnection(connectionID: conn2))
            _ = model.apply(.acceptFrame(sessionGeneration: 1, frameID: 2, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = model.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 2))
            _ = model.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 2, expectedAuthSequence: model.snapshot.authorizationState.sequence))
            #expect(model.apply(.issueToken(intentFromE1)) == .issuedToken(.failure(.staleConnectionEpoch)))
            #expect(model.allConnections[conn2]?.committedRecords.isEmpty == true)
        }

        // (3) P1-1：6 步 Down-1 / Down-2 序列 — Down-2 首次被拒即永久销毁，Up-1 后再次消费 Down-2 严禁复活！
        do {
            var (model, _) = makeReadyModel()
            let ctx = model.snapshot.currentInputContext()
            let g1 = UUID()
            let g2 = UUID()
            let down1Intent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: g1, sequence: 1, action: .touchDown(u: 0.2, v: 0.2), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            let down2Intent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: g2, sequence: 2, action: .touchDown(u: 0.6, v: 0.6), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let down1Tok)) = model.apply(.issueToken(down1Intent)),
                  case .issuedToken(.success(let down2Tok)) = model.apply(.issueToken(down2Intent)) else {
                Issue.record("预期两枚 Down 令牌在无手势时均可签发")
                return
            }
            if case .dispatch(.committed) = model.apply(.consumeToken(down1Tok)) {} else {
                Issue.record("预期 Down-1 成功")
            }
            #expect(model.apply(.consumeToken(down2Tok)) == .dispatch(.rejected(.gestureMismatch)))
            let up1Intent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: g1, sequence: 3, action: .touchUp(u: 0.3, v: 0.3), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let up1Tok)) = model.apply(.issueToken(up1Intent)) else {
                Issue.record("预期 Up-1 签发成功")
                return
            }
            if case .dispatch(.committed) = model.apply(.consumeToken(up1Tok)) {} else {
                Issue.record("预期 Up-1 提交成功")
            }
            #expect(model.apply(.consumeToken(down2Tok)) == .dispatch(.rejected(.permitTokenRevokedOrUnknown)))
            #expect(model.globalCommittedRecords.count == 2)
        }

        // (4) P1-2 + P1-9：同纪元 intentID 去重绝不依赖调用方时间戳静默淘汰；满额 fail-closed 返回 .permitCapacityExceeded，刷新纪元后清空。
        do {
            var (model, _) = makeReadyModel(maxTrackedIntentsPerEpoch: 4)
            let ctx = model.snapshot.currentInputContext()
            let firstID = UUID()
            for idx in 1...4 {
                let id = idx == 1 ? firstID : UUID()
                let intent = RefInputIntent(intentID: id, context: ctx, gestureID: nil, sequence: UInt64(idx), action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: 100 + UInt64(idx))
                if case .issuedToken(.success(let tok)) = model.apply(.issueToken(intent)) {
                    _ = model.apply(.consumeToken(tok))
                } else {
                    Issue.record("第 \(idx) 条应成功签发")
                }
            }
            // 同纪元内重放第一条 ID（即使伪造极大的 enqueuedAtNanoseconds）仍必须被判 .duplicateIntent！
            let replayFirst = RefInputIntent(intentID: firstID, context: ctx, gestureID: nil, sequence: 5, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: UInt64.max - 1)
            #expect(model.apply(.issueToken(replayFirst)) == .issuedToken(.failure(.duplicateIntent)))
            // 第 5 条不同 ID 超过容量上限 -> fail-closed 返回 .permitCapacityExceeded（绝不静默淘汰 firstID）！
            let fifthNew = RefInputIntent(intentID: UUID(), context: ctx, gestureID: nil, sequence: 6, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: 999_999)
            #expect(model.apply(.issueToken(fifthNew)) == .issuedToken(.failure(.permitCapacityExceeded)))

            // 撤权并重新授权（刷新纪元）后，去重表重置，新纪元意图可正常签发，旧纪元意图因 authSeq 过期被拒。
            _ = model.apply(.revokeAuthorization(allowTrustedCancel: false, reason: "刷新纪元"))
            _ = model.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: model.snapshot.authorizationState.sequence))
            #expect(model.apply(.issueToken(fifthNew)) == .issuedToken(.failure(.unauthorizedOrRevoked)))
            let freshCtx = model.snapshot.currentInputContext()
            let newEpochIntent = RefInputIntent(intentID: UUID(), context: freshCtx, gestureID: nil, sequence: 7, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            if case .issuedToken(.success) = model.apply(.issueToken(newEpochIntent)) {} else {
                Issue.record("新纪元意图应可成功签发")
            }
        }

        // (5) P0-4 + P1-6：持久撤权 + 全套非可选预期护栏 + markRecovered(controlReady: false) 权威降级。
        do {
            var (model, _) = makeReadyModel(policy: .authorizedUntilRevoked)
            // markRecovered(controlReady: false) 必须明确关闭控制并撤权，不可悄悄保持 controlReady == true。
            let downgraded = model.apply(.markRecovered(controlReady: false, bindingProof: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            #expect(downgraded == .boolResult(true))
            #expect(model.snapshot.controlReady == false)
            #expect(model.snapshot.authorizationState.isAuthorized == false)

            // 即使读取撤权后的最新 authorizationSequence，仍必须被拒！
            let intentAfterRevoke = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: nil, sequence: 2, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            #expect(model.apply(.issueToken(intentAfterRevoke)) == .issuedToken(.failure(.unauthorizedOrRevoked)))

            // 推进会话代次后，旧 session=1 的迟到 enableControl / setBindingProof / markRecovered / grantAuthorization 全部被拒。
            _ = model.apply(.invalidateSessionAndBeginReconnect(keepVideoFrozen: true))
            #expect(model.snapshot.sessionGeneration == 2)
            #expect(model.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1)) == .boolResult(false))
            #expect(model.apply(.setBindingProof(RefBindingProof(proofID: UUID(), verifiedAtNanoseconds: 1, validForNanoseconds: nil), expectedSession: 1, expectedConnectionEpoch: 1)) == .boolResult(false))
            #expect(model.apply(.markRecovered(controlReady: true, bindingProof: nil, expectedSession: 1, expectedConnectionEpoch: 1)) == .boolResult(false))
            #expect(model.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: model.snapshot.authorizationState.sequence)) == .optionalUInt64Result(nil))
            #expect(model.snapshot.controlReady == false)
        }

        // (6) P1-7：单项能力严格按 action.requiredCapability 核验（无 override 旁路）。
        do {
            var (model, _) = makeReadyModel()
            _ = model.apply(.enableControl(capabilities: [.video, .capture, .tap], expectedSession: 1, expectedConnectionEpoch: 1))
            let ctx = model.snapshot.currentInputContext()
            let homeIntent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: nil, sequence: 1, action: .home, enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            #expect(model.apply(.issueToken(homeIntent)) == .issuedToken(.failure(.capabilityUnavailable(.home))))
            let tapIntent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: nil, sequence: 2, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            if case .issuedToken(.success) = model.apply(.issueToken(tapIntent)) {} else {
                Issue.record("已开放的 .tap 能力应正常通过")
            }
        }

        // (7) 锁屏 fail-closed + P1-8：初始 .unknown 阻断；锁屏时禁止发 touchCancel 且关闭受污染连接防后续重叠。
        do {
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .authorizedUntilRevoked, initialScreenLockState: .unknown(reason: "未知"))
            var model = ReferencePermitModel(config: cfg)
            let conn1 = UUID()
            _ = model.apply(.attachNewConnection(connectionID: conn1))
            _ = model.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = model.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            let intentWhileUnknown = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: nil, sequence: 1, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            #expect(model.apply(.issueToken(intentWhileUnknown)) == .issuedToken(.failure(.screenLocked)))

            _ = model.apply(.setScreenLock(.unlocked))
            let g1 = UUID()
            let downIntent = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: g1, sequence: 2, action: .touchDown(u: 0.3, v: 0.3), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let downTok)) = model.apply(.issueToken(downIntent)) else {
                Issue.record("解锁后应可签发")
                return
            }
            _ = model.apply(.consumeToken(downTok))
            // 锁屏 -> 严禁发 touchCancel，且因为有未释放远端手势，物理连接 conn1 被污染关闭、connectionEpoch 递增！
            _ = model.apply(.setScreenLock(.locked(reason: "侧边键锁屏")))
            #expect(model.allConnections[conn1]?.committedRecords.count == 1)
            #expect(model.allConnections[conn1]?.isOpen == false, "存在未释放手势时锁屏必须关闭受污染物理连接")
            #expect(model.snapshot.connectionEpoch == 2)
            #expect(model.snapshot.activeGesture == nil)
        }

        // (8) P1-8：cancelActiveGesture(channelTrusted: false) 存在活跃手势时不发 touchCancel，但必须关闭受污染连接防同连接手势重叠。
        do {
            var (model, conn1) = makeReadyModel()
            let g1 = UUID()
            let downIntent = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: g1, sequence: 1, action: .touchDown(u: 0.3, v: 0.3), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let downTok)) = model.apply(.issueToken(downIntent)) else {
                Issue.record("预期签发成功")
                return
            }
            _ = model.apply(.consumeToken(downTok))
            _ = model.apply(.cancelActiveGesture(channelTrusted: false))
            #expect(model.allConnections[conn1]?.committedRecords.count == 1)
            #expect(model.allConnections[conn1]?.isOpen == false)
            #expect(model.snapshot.activeConnectionID == nil)
            #expect(model.snapshot.connectionEpoch == 2)
        }

        // (9) P1-4：deliveryUnknown 永久关闭连接并禁重放；额外验证阴险重试变体（重试仍失败且关连接）被独立不变量与差分双捕获！
        do {
            var (model, conn1) = makeReadyModel()
            let intent = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: nil, sequence: 1, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let tok)) = model.apply(.issueToken(intent)) else {
                Issue.record("预期签发成功")
                return
            }
            _ = model.apply(.setNextWriteOutcome(.deliveryUnknown(reason: "ACTION_UP 写入中断")))
            let res = model.apply(.consumeToken(tok))
            if case .dispatch(.deliveryUnknown(sequence: 1, connectionID: conn1, reason: _)) = res {} else {
                Issue.record("预期 deliveryUnknown，实际：\(res)")
            }
            #expect(model.allConnections[conn1]?.isOpen == false)
            #expect(model.allConnections[conn1]?.writeAttemptCount == 1)
            #expect(model.snapshot.connectionEpoch == 2)
            #expect(model.snapshot.controlReady == false)
            #expect(model.apply(.consumeToken(tok)) == .dispatch(.rejected(.permitTokenAlreadyConsumed)))

            // 阴险变体：retryAndStillFailClosed（重试后依然返回 deliveryUnknown 且关闭连接、committedRecords 为空）
            let sneakySteps: [SymbolicPermitStep] = [
                .attachNewConnection(connTag: 1),
                .setScreenLock(.unlocked),
                .acceptFrame(useStaleSession: false, frameOffset: 0, orientation: .portrait0),
                .enableControl(capPreset: 0, staleSessionGuard: false, staleConnGuard: false),
                .grantAuthorization(ownerIndex: 0, staleSessionGuard: false, staleConnGuard: false, staleAuthGuard: false),
                .issueToken(tokenSlot: 1, intentTag: 1, kind: .tapInBounds, ctxOverride: SymbolicContextOverride()),
                .setNextWriteOutcome(.deliveryUnknown(reason: "部分写入")),
                .consumeTokenSlot(tokenSlot: 1)
            ]
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .explicitGrantRequired, initialScreenLockState: .unknown(reason: "初始"))
            let cleanFail = SymbolicTraceRunner.runStandaloneInvariants(config: cfg, steps: sneakySteps) {
                MutantPermitModel(config: $0, mutation: nil, extraRetryMode: .none)
            }
            #expect(cleanFail == nil)
            let sneakyStandalone = SymbolicTraceRunner.runStandaloneInvariants(config: cfg, steps: sneakySteps) {
                MutantPermitModel(config: $0, mutation: nil, extraRetryMode: .retryAndStillFailClosed)
            }
            #expect(sneakyStandalone?.invariant == "INV-2-NoRetryAfterDeliveryUnknown", "独立不变量必须捕获阴险失败重试，实际：\(String(describing: sneakyStandalone))")
            let sneakyDiff = SymbolicTraceRunner.runDifferential(config: cfg, steps: sneakySteps) {
                MutantPermitModel(config: $0, mutation: nil, extraRetryMode: .retryAndStillFailClosed)
            }
            #expect(sneakyDiff != nil)

            // 单独直接验证 allConnections 差异（不依赖 StandaloneInvariantTracker 先行拦截）
            var directRef = ReferencePermitModel(config: cfg)
            var directSneaky = MutantPermitModel(config: cfg, mutation: nil, extraRetryMode: .retryAndStillFailClosed)
            let directConn = UUID()
            let directSetup: [RefPermitAction] = [
                .attachNewConnection(connectionID: directConn),
                .setScreenLock(.unlocked),
                .acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)),
                .enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1),
                .grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: 0)
            ]
            for act in directSetup {
                _ = directRef.apply(act)
                _ = directSneaky.apply(act)
            }
            let directIntent = RefInputIntent(intentID: UUID(), context: directRef.snapshot.currentInputContext(), gestureID: nil, sequence: 1, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: directRef.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let refTok)) = directRef.apply(.issueToken(directIntent)),
                  case .issuedToken(.success(let sneakyTok)) = directSneaky.apply(.issueToken(directIntent)) else {
                Issue.record("预期签发成功")
                return
            }
            _ = directRef.apply(.setNextWriteOutcome(.deliveryUnknown(reason: "部分写入")))
            _ = directSneaky.apply(.setNextWriteOutcome(.deliveryUnknown(reason: "部分写入")))
            let directRefOut = directRef.apply(.consumeToken(refTok))
            let directSneakyOut = directSneaky.apply(.consumeToken(sneakyTok))
            #expect(directRefOut == directSneakyOut, "阴险变体故意返回完全相同的 .deliveryUnknown")
            #expect(directRef.globalCommittedRecords == directSneaky.globalCommittedRecords)
            #expect(directRef.allConnections[directConn]?.writeAttemptCount == 1)
            #expect(directSneaky.allConnections[directConn]?.writeAttemptCount == 2)
            #expect(directRef.allConnections != directSneaky.allConnections, "allConnections 差分必须暴露阴险二次写入尝试")
        }

        // (10) P1-5 + P2-5：撤销 .drag 能力时允许对可信通道发清理 touchCancel；若清理写入遇 deliveryUnknown，enableControl 不得把 controlReady 写回 true！
        do {
            var (model, conn1) = makeReadyModel()
            let g1 = UUID()
            let downIntent = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: g1, sequence: 1, action: .touchDown(u: 0.3, v: 0.3), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let downTok)) = model.apply(.issueToken(downIntent)) else {
                Issue.record("预期签发成功")
                return
            }
            _ = model.apply(.consumeToken(downTok))
            #expect(model.apply(.enableControl(capabilities: [.video, .capture, .tap, .home], expectedSession: 1, expectedConnectionEpoch: 1)) == .boolResult(true))
            let recs = model.allConnections[conn1]?.committedRecords ?? []
            #expect(recs.count == 2)
            #expect(recs[1].action == .touchCancel && recs[1].isCleanupCancel == true)
        }
        do {
            var (model, conn1) = makeReadyModel()
            let g1 = UUID()
            let downIntent = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: g1, sequence: 1, action: .touchDown(u: 0.3, v: 0.3), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let downTok)) = model.apply(.issueToken(downIntent)) else {
                Issue.record("预期签发成功")
                return
            }
            _ = model.apply(.consumeToken(downTok))
            _ = model.apply(.setNextWriteOutcome(.deliveryUnknown(reason: "清理取消写入中断")))
            let res = model.apply(.enableControl(capabilities: [.video, .capture, .tap, .home], expectedSession: 1, expectedConnectionEpoch: 1))
            #expect(res == .boolResult(false), "清理取消触发连接故障时 enableControl 必须返回 false")
            #expect(model.allConnections[conn1]?.isOpen == false)
            #expect(model.snapshot.activeConnectionID == nil)
            #expect(model.snapshot.controlReady == false, "连接故障后绝不可把 controlReady 覆盖为 true")
        }

        // (11) P2-1：重复 attachNewConnection(existingID) 属于 no-op，即使仍有未消费令牌也不误报 INV-4。
        do {
            let steps: [SymbolicPermitStep] = [
                .attachNewConnection(connTag: 1),
                .setScreenLock(.unlocked),
                .acceptFrame(useStaleSession: false, frameOffset: 0, orientation: .portrait0),
                .enableControl(capPreset: 0, staleSessionGuard: false, staleConnGuard: false),
                .grantAuthorization(ownerIndex: 0, staleSessionGuard: false, staleConnGuard: false, staleAuthGuard: false),
                .issueToken(tokenSlot: 1, intentTag: 1, kind: .tapInBounds, ctxOverride: SymbolicContextOverride()),
                .attachNewConnection(connTag: 1) // no-op 重复 attach
            ]
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .explicitGrantRequired, initialScreenLockState: .unknown(reason: "初始"))
            #expect(SymbolicTraceRunner.runStandaloneInvariants(config: cfg, steps: steps) { ReferencePermitModel(config: $0) } == nil)
        }

        // (12) P2-3：呈现门禁拒绝虚构未来帧号、拒绝空 context.binding，且冻结恢复后的新帧递增 geometryID 拒绝旧呈现回执。
        do {
            var (model, _) = makeReadyModel(requiresPresentation: true)
            let futureReceipt = RefPresentationReceipt(
                binding: Self.surface1,
                sessionGeneration: 1,
                frameID: 999,
                geometryID: model.snapshot.geometryID,
                producedAtNanoseconds: model.snapshot.nowNanoseconds,
                presentedAtNanoseconds: model.snapshot.nowNanoseconds + 5_000_000
            )
            #expect(model.apply(.recordPresentation(futureReceipt)) == .boolResult(false), "虚构未来帧号必须被拒")

            var nilBindingCtx = model.snapshot.currentInputContext()
            nilBindingCtx = RefInputContext(
                deviceID: nilBindingCtx.deviceID,
                sessionGeneration: nilBindingCtx.sessionGeneration,
                connectionEpoch: nilBindingCtx.connectionEpoch,
                authorizationSequence: nilBindingCtx.authorizationSequence,
                geometryID: nilBindingCtx.geometryID,
                ownerID: nilBindingCtx.ownerID,
                binding: nil
            )
            let missingBindingIntent = RefInputIntent(intentID: UUID(), context: nilBindingCtx, gestureID: nil, sequence: 1, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            #expect(model.apply(.issueToken(missingBindingIntent)) == .issuedToken(.failure(.presentationPendingOrMismatch)))

            // 冻结后收到同分辨率新帧也会推进 geometryID，杜绝冻结前旧几何回执复用。
            let oldGeo = model.snapshot.geometryID
            _ = model.apply(.freezeVideoForRotation(allowTrustedCancel: false))
            _ = model.apply(.acceptFrame(sessionGeneration: 1, frameID: 2, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            #expect(model.snapshot.geometryID > oldGeo)
            let staleGeoReceipt = RefPresentationReceipt(
                binding: Self.surface1,
                sessionGeneration: 1,
                frameID: 2,
                geometryID: oldGeo,
                producedAtNanoseconds: model.snapshot.nowNanoseconds,
                presentedAtNanoseconds: model.snapshot.nowNanoseconds + 10_000_000
            )
            #expect(model.apply(.recordPresentation(staleGeoReceipt)) == .boolResult(false))
        }

        // (13) P2-4：Gen 1 帧号到达 50 后重建会话进入 Gen 2（keepVideoFrozen: true），Gen 2 新帧从 frameID=1 起算必须被接受！
        do {
            var (model, _) = makeReadyModel()
            #expect(model.apply(.acceptFrame(sessionGeneration: 1, frameID: 50, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))) == .boolResult(true))
            _ = model.apply(.invalidateSessionAndBeginReconnect(keepVideoFrozen: true))
            #expect(model.snapshot.sessionGeneration == 2)
            #expect(model.apply(.acceptFrame(sessionGeneration: 2, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))) == .boolResult(true))
            #expect(model.snapshot.videoReady == true)
            #expect(model.snapshot.latestFrameID == 1)
            #expect(model.snapshot.latestFrameSessionGeneration == 2)
        }

        // (14) P2-6：260 次令牌消费后重放 token #1，ReferencePermitModel 与无变异 MutantPermitModel 行为 100% 一致（共享 256 诊断环）。
        do {
            let cfg = RefModelConfig(
                deviceID: Self.testDeviceID,
                authorizationPolicy: .explicitGrantRequired,
                initialScreenLockState: .unlocked,
                maxTrackedIntentsPerEpoch: 300
            )
            var refModel = ReferencePermitModel(config: cfg)
            var mutModel = MutantPermitModel(config: cfg, mutation: nil)
            let conn1 = UUID()
            let setup: [RefPermitAction] = [
                .attachNewConnection(connectionID: conn1),
                .acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)),
                .enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1),
                .grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: 0)
            ]
            for act in setup {
                #expect(refModel.apply(act) == mutModel.apply(act))
            }
            var firstToken: RefPermitToken?
            for idx in 1...260 {
                let intent = RefInputIntent(intentID: UUID(), context: refModel.snapshot.currentInputContext(), gestureID: nil, sequence: UInt64(idx), action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: refModel.snapshot.nowNanoseconds)
                let r1 = refModel.apply(.issueToken(intent))
                let r2 = mutModel.apply(.issueToken(intent))
                #expect(r1 == r2)
                if case .issuedToken(.success(let tok)) = r1 {
                    if idx == 1 { firstToken = tok }
                    #expect(refModel.apply(.consumeToken(tok)) == mutModel.apply(.consumeToken(tok)))
                }
            }
            let tok1 = try #require(firstToken)
            let replayRef = refModel.apply(.consumeToken(tok1))
            let replayMut = mutModel.apply(.consumeToken(tok1))
            #expect(replayRef == .dispatch(.rejected(.permitTokenRevokedOrUnknown)))
            #expect(replayRef == replayMut)
        }

        // (15) P2-8：RefActiveGesture 的 Equatable 与 Hashable 满足 0.0 == -0.0 => hashValue 相等契约。
        do {
            let gid = UUID()
            let gPos = RefActiveGesture(gestureID: gid, sessionGeneration: 1, connectionEpoch: 1, geometryID: 1, ownerID: Self.ownerA, authorizationSequence: 1, binding: nil, lastPoint: (0.0, -0.0))
            let gNeg = RefActiveGesture(gestureID: gid, sessionGeneration: 1, connectionEpoch: 1, geometryID: 1, ownerID: Self.ownerA, authorizationSequence: 1, binding: nil, lastPoint: (-0.0, 0.0))
            #expect(gPos == gNeg)
            #expect(gPos.hashValue == gNeg.hashValue)
        }

        // (16) R2 P1-1：重连与旋转冻结期间重放同代重复帧 5 绝不能解除 requiresFreshFrameForControl 或 videoInputFrozen（须严格递增到帧 6）。
        do {
            var (model, _) = makeReadyModel()
            #expect(model.apply(.acceptFrame(sessionGeneration: 1, frameID: 5, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))) == .boolResult(true))
            let conn2 = UUID()
            _ = model.apply(.attachNewConnection(connectionID: conn2))
            #expect(model.snapshot.requiresFreshFrameForControl == true)
            // 重放同代帧 5 必须被拒绝
            #expect(model.apply(.acceptFrame(sessionGeneration: 1, frameID: 5, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))) == .boolResult(false))
            #expect(model.snapshot.requiresFreshFrameForControl == true)
            // 严格推进到帧 6 方可解除等待新帧
            #expect(model.apply(.acceptFrame(sessionGeneration: 1, frameID: 6, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))) == .boolResult(true))
            #expect(model.snapshot.requiresFreshFrameForControl == false)
        }
        do {
            var (model, _) = makeReadyModel()
            #expect(model.apply(.acceptFrame(sessionGeneration: 1, frameID: 5, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))) == .boolResult(true))
            _ = model.apply(.freezeVideoForRotation(allowTrustedCancel: false))
            #expect(model.snapshot.videoInputFrozen == true)
            // 重放同代帧 5 绝不能解除旋转冻结
            #expect(model.apply(.acceptFrame(sessionGeneration: 1, frameID: 5, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))) == .boolResult(false))
            #expect(model.snapshot.videoInputFrozen == true)
            // 严格递增到帧 6 才解除冻结
            #expect(model.apply(.acceptFrame(sessionGeneration: 1, frameID: 6, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))) == .boolResult(true))
            #expect(model.snapshot.videoInputFrozen == false)
        }

        // (17) R2 P1-2：会话换代（invalidateBinding / setViewOnly(true)->false）后未收到新代次画面前，绝不允许沿用 Gen 1 画面授权或提交输入。
        do {
            var (model, _) = makeReadyModel(bindingRequired: true, requiresPresentation: false)
            _ = model.apply(.invalidateBinding)
            #expect(model.snapshot.sessionGeneration == 2)
            #expect(model.snapshot.videoReady == false)
            #expect(model.snapshot.requiresFreshFrameForControl == true)
            let gen2Proof = RefBindingProof(proofID: UUID(), verifiedAtNanoseconds: model.snapshot.nowNanoseconds, validForNanoseconds: nil)
            #expect(model.apply(.setBindingProof(gen2Proof, expectedSession: 2, expectedConnectionEpoch: 1)) == .boolResult(true))
            _ = model.apply(.enableControl(capabilities: nil, expectedSession: 2, expectedConnectionEpoch: 1))
            #expect(model.snapshot.controlReady == false, "未收到 Gen 2 新帧前 controlReady 必须保持 false")
            #expect(model.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 2, expectedConnectionEpoch: 1, expectedAuthSequence: model.snapshot.authorizationState.sequence)) == .optionalUInt64Result(nil))
        }
        do {
            var (model, _) = makeReadyModel(policy: .authorizedUntilRevoked, bindingRequired: false, requiresPresentation: false)
            #expect(model.apply(.setViewOnly(true)) == .boolResult(true))
            #expect(model.snapshot.sessionGeneration == 2)
            #expect(model.snapshot.videoReady == false)
            #expect(model.apply(.setViewOnly(false)) == .boolResult(true))
            _ = model.apply(.enableControl(capabilities: [.video, .capture, .tap], expectedSession: 2, expectedConnectionEpoch: 1))
            #expect(model.snapshot.controlReady == false)
            #expect(model.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 2, expectedConnectionEpoch: 1, expectedAuthSequence: model.snapshot.authorizationState.sequence)) == .optionalUInt64Result(nil))
        }

        // (18) R2 P1-3：markRecovered 无论控制之前是否就绪，凡降级或因证明过期未能启用控制，都必须撤销旧授权。
        do {
            // 场景 A：显式授权 + 同机证明过期后 markRecovered(true, nil) 与 markRecovered(false, nil)
            var (model, _) = makeReadyModel(policy: .explicitGrantRequired, bindingRequired: true)
            #expect(model.snapshot.authorizationState.isAuthorized == true)
            _ = model.apply(.advanceClock(nanoseconds: 100_000_000)) // 超过 50ms TTL
            #expect(model.apply(.markRecovered(controlReady: true, bindingProof: nil, expectedSession: 1, expectedConnectionEpoch: 1)) == .boolResult(true))
            #expect(model.snapshot.controlReady == false)
            #expect(model.snapshot.authorizationState.isAuthorized == false, "证明过期导致控制降级时必须同步撤权")
            let authSeqAfterExpiry = model.snapshot.authorizationState.sequence
            #expect(model.apply(.markRecovered(controlReady: false, bindingProof: nil, expectedSession: 1, expectedConnectionEpoch: 1)) == .boolResult(true))
            #expect(model.snapshot.authorizationState.sequence > authSeqAfterExpiry)
            let freshProof = RefBindingProof(proofID: UUID(), verifiedAtNanoseconds: model.snapshot.nowNanoseconds, validForNanoseconds: nil)
            #expect(model.apply(.setBindingProof(freshProof, expectedSession: 1, expectedConnectionEpoch: 1)) == .boolResult(true))
            #expect(model.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1)) == .boolResult(true))
            // 未重新显式授权前，绝不可直接提交！
            let intentWithoutRegrant = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: nil, sequence: 1, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            #expect(model.apply(.issueToken(intentWithoutRegrant)) == .issuedToken(.failure(.unauthorizedOrRevoked)))
        }
        do {
            // 场景 B：authorizedUntilRevoked 初始 controlReady==false 时调用 markRecovered(false) 也必须撤权
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .authorizedUntilRevoked, initialScreenLockState: .unlocked)
            var model = ReferencePermitModel(config: cfg)
            _ = model.apply(.attachNewConnection(connectionID: UUID()))
            _ = model.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            #expect(model.snapshot.controlReady == false)
            #expect(model.snapshot.authorizationState.isAuthorized == true)
            #expect(model.apply(.markRecovered(controlReady: false, bindingProof: nil, expectedSession: 1, expectedConnectionEpoch: 1)) == .boolResult(true))
            #expect(model.snapshot.authorizationState.isAuthorized == false, "初始控制未就绪时显式降级也必须撤销已有授权")
            #expect(model.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1)) == .boolResult(true))
            let intentAfterDowngrade = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: nil, sequence: 1, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            #expect(model.apply(.issueToken(intentAfterDowngrade)) == .issuedToken(.failure(.unauthorizedOrRevoked)))
        }

        // (19) R2 P2-1：呈现回执拒绝未真实接收过的历史帧号（仅收帧 5 时拒帧 2）以及 clearPresentation 后重放同一帧 5 回执。
        do {
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .explicitGrantRequired, requiresPresentationEvidence: true, initialScreenLockState: .unlocked)
            var model = ReferencePermitModel(config: cfg)
            var tracker = StandaloneInvariantTracker(initialSnapshot: model.snapshot)
            let conn1 = UUID()
            let s0: [(RefPermitAction)] = [
                .attachNewConnection(connectionID: conn1),
                .acceptFrame(sessionGeneration: 1, frameID: 5, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)),
                .bindSurface(Self.surface1, allowTrustedCancel: false)
            ]
            for (idx, act) in s0.enumerated() {
                let out = model.apply(act)
                #expect(tracker.observeStep(subject: model, action: act, outcome: out, stepIndex: idx) == nil)
            }
            // 仅收过帧 5，虚构的历史帧 2 必须被拒！
            let fabricatedPast = RefPresentationReceipt(binding: Self.surface1, sessionGeneration: 1, frameID: 2, geometryID: model.snapshot.geometryID, producedAtNanoseconds: model.snapshot.nowNanoseconds, presentedAtNanoseconds: model.snapshot.nowNanoseconds + 1_000_000)
            #expect(model.apply(.recordPresentation(fabricatedPast)) == .boolResult(false))

            // 真实帧 5 首次呈现成功
            let realFrame5 = RefPresentationReceipt(binding: Self.surface1, sessionGeneration: 1, frameID: 5, geometryID: model.snapshot.geometryID, producedAtNanoseconds: model.snapshot.nowNanoseconds, presentedAtNanoseconds: model.snapshot.nowNanoseconds + 2_000_000)
            let outPres5 = model.apply(.recordPresentation(realFrame5))
            #expect(outPres5 == .boolResult(true))
            #expect(tracker.observeStep(subject: model, action: .recordPresentation(realFrame5), outcome: outPres5, stepIndex: 3) == nil)

            // clearPresentation(clearExpectedBinding: false) 后重放完全相同的帧 5 回执（即使调大时间戳）也必须被拒！
            let outClear = model.apply(.clearPresentation(clearExpectedBinding: false, allowTrustedCancel: false))
            #expect(tracker.observeStep(subject: model, action: .clearPresentation(clearExpectedBinding: false, allowTrustedCancel: false), outcome: outClear, stepIndex: 4) == nil)
            #expect(model.apply(.recordPresentation(realFrame5)) == .boolResult(false))
            let bumpedTsFrame5 = RefPresentationReceipt(binding: Self.surface1, sessionGeneration: 1, frameID: 5, geometryID: model.snapshot.geometryID, producedAtNanoseconds: model.snapshot.nowNanoseconds, presentedAtNanoseconds: model.snapshot.nowNanoseconds + 9_000_000)
            #expect(model.apply(.recordPresentation(bumpedTsFrame5)) == .boolResult(false))

            // 收到新帧 6 后，帧 6 回执可正常接受！
            let outFrame6 = model.apply(.acceptFrame(sessionGeneration: 1, frameID: 6, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            #expect(outFrame6 == .boolResult(true))
            #expect(tracker.observeStep(subject: model, action: .acceptFrame(sessionGeneration: 1, frameID: 6, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)), outcome: outFrame6, stepIndex: 5) == nil)
            let realFrame6 = RefPresentationReceipt(binding: Self.surface1, sessionGeneration: 1, frameID: 6, geometryID: model.snapshot.geometryID, producedAtNanoseconds: model.snapshot.nowNanoseconds, presentedAtNanoseconds: model.snapshot.nowNanoseconds + 10_000_000)
            let outPres6 = model.apply(.recordPresentation(realFrame6))
            #expect(outPres6 == .boolResult(true))
            #expect(tracker.observeStep(subject: model, action: .recordPresentation(realFrame6), outcome: outPres6, stepIndex: 6) == nil)
        }

        // (20) R2 P2-2：跨授权纪元复用同一 intentID，参考模型与 StandaloneInvariantTracker 均应一致放行（0 误报），同纪元重复仍拒绝。
        do {
            var (model, _) = makeReadyModel()
            var tracker = StandaloneInvariantTracker(initialSnapshot: model.snapshot)
            let reusedID = UUID()
            let i1 = RefInputIntent(intentID: reusedID, context: model.snapshot.currentInputContext(), gestureID: nil, sequence: 1, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            let o1 = model.apply(.issueToken(i1))
            #expect(tracker.observeStep(subject: model, action: .issueToken(i1), outcome: o1, stepIndex: 0) == nil)
            guard case .issuedToken(.success(let t1)) = o1 else {
                Issue.record("纪元 1 首次签发应成功")
                return
            }
            let c1 = model.apply(.consumeToken(t1))
            #expect(tracker.observeStep(subject: model, action: .consumeToken(t1), outcome: c1, stepIndex: 1) == nil)

            // 撤权并重新授权进入新授权纪元
            let r1 = model.apply(.revokeAuthorization(allowTrustedCancel: false, reason: "切换纪元"))
            #expect(tracker.observeStep(subject: model, action: .revokeAuthorization(allowTrustedCancel: false, reason: "切换纪元"), outcome: r1, stepIndex: 2) == nil)
            let gAct = RefPermitAction.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: model.snapshot.authorizationState.sequence)
            let g1 = model.apply(gAct)
            #expect(tracker.observeStep(subject: model, action: gAct, outcome: g1, stepIndex: 3) == nil)

            // 新纪元使用同一 intentID 应正常提交且独立追踪器 0 误报！
            let i2 = RefInputIntent(intentID: reusedID, context: model.snapshot.currentInputContext(), gestureID: nil, sequence: 2, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            let o2 = model.apply(.issueToken(i2))
            #expect(tracker.observeStep(subject: model, action: .issueToken(i2), outcome: o2, stepIndex: 4) == nil)
            guard case .issuedToken(.success(let t2)) = o2 else {
                Issue.record("新授权纪元复用 intentID 应成功")
                return
            }
            let c2 = model.apply(.consumeToken(t2))
            #expect(tracker.observeStep(subject: model, action: .consumeToken(t2), outcome: c2, stepIndex: 5) == nil)
            #expect(model.globalCommittedRecords.count == 2)
        }

        // (21) R2 P1-4：StandaloneInvariantTracker 杜绝第 0 步漏报盲区（单步违规在第 0 步即被直接捕获）。
        do {
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .explicitGrantRequired, initialScreenLockState: .unlocked)
            var mutant = MutantPermitModel(config: cfg, mutation: .ignoreExpectedGuardOnControlRestore)
            _ = mutant.apply(.attachNewConnection(connectionID: UUID()))
            var tracker = StandaloneInvariantTracker(initialSnapshot: mutant.snapshot)
            // 仅执行第 0 步：在 sessionGeneration=1 下传错护栏 expectedSession=99，变异体错误接受 -> 必须在 stepIndex == 0 被立刻捕获！
            let staleGuardAct = RefPermitAction.setBindingProof(
                RefBindingProof(proofID: UUID(), verifiedAtNanoseconds: mutant.snapshot.nowNanoseconds, validForNanoseconds: nil),
                expectedSession: 99,
                expectedConnectionEpoch: 99
            )
            let out = mutant.apply(staleGuardAct)
            let fail = tracker.observeStep(subject: mutant, action: staleGuardAct, outcome: out, stepIndex: 0)
            #expect(fail?.stepIndex == 0)
            #expect(fail?.invariant == "INV-6-ExpectedGuardEnforced", "第 0 步违规必须零盲区捕获，实际：\(String(describing: fail))")
        }

        // (22) R3 P1-1：全部 5 种会话换代路径（setViewOnly(true)、invalidateBinding、invalidateSessionAndBeginReconnect、stopMirroring、disconnect）
        // 必须同时清空 bindingProof 与 expectedSurfaceBinding，绝不允许 G2 沿用 G1 同机证明或 G1 画布绑定。
        do {
            let genBumpActions: [(name: String, action: RefPermitAction, needsReattach: Bool, needsLeaveViewOnly: Bool)] = [
                ("setViewOnly(true)", .setViewOnly(true), false, true),
                ("invalidateBinding", .invalidateBinding, false, false),
                ("invalidateSessionAndBeginReconnect", .invalidateSessionAndBeginReconnect(keepVideoFrozen: true), false, false),
                ("stopMirroring", .stopMirroring, true, false),
                ("disconnect", .disconnect, true, false)
            ]

            for entry in genBumpActions {
                // 分支 A：给新证明但不重新绑定画布 -> G1 旧画布呈现回执必被拒，无法授权。
                do {
                    var (model, _) = makeReadyModel(policy: .explicitGrantRequired, bindingRequired: true, requiresPresentation: true)
                    var tracker = StandaloneInvariantTracker(initialSnapshot: model.snapshot)
                    let outBump = model.apply(entry.action)
                    #expect(tracker.observeStep(subject: model, action: entry.action, outcome: outBump, stepIndex: 0) == nil)
                    #expect(model.snapshot.sessionGeneration == 2, "\(entry.name) 应推进到 G2")
                    #expect(model.snapshot.bindingProofID == nil, "\(entry.name) 换代必须清空旧同机证明")
                    #expect(model.snapshot.expectedSurfaceBinding == nil, "\(entry.name) 换代必须移除旧画布绑定")

                    if entry.needsLeaveViewOnly {
                        _ = model.apply(.setViewOnly(false))
                    }
                    if entry.needsReattach {
                        _ = model.apply(.attachNewConnection(connectionID: UUID()))
                    }
                    let connEpoch = model.snapshot.connectionEpoch
                    #expect(model.apply(.acceptFrame(sessionGeneration: 2, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))) == .boolResult(true))
                    let freshProof = RefBindingProof(proofID: UUID(), verifiedAtNanoseconds: model.snapshot.nowNanoseconds, validForNanoseconds: nil)
                    #expect(model.apply(.setBindingProof(freshProof, expectedSession: 2, expectedConnectionEpoch: connEpoch)) == .boolResult(true))
                    // 未调用 bindSurface，直接提交 G1 旧画布回执必须被拒！
                    let oldSurfaceReceipt = RefPresentationReceipt(
                        binding: Self.surface1,
                        sessionGeneration: 2,
                        frameID: 1,
                        geometryID: model.snapshot.geometryID,
                        producedAtNanoseconds: model.snapshot.nowNanoseconds,
                        presentedAtNanoseconds: model.snapshot.nowNanoseconds + 5_000_000
                    )
                    #expect(model.apply(.recordPresentation(oldSurfaceReceipt)) == .boolResult(false), "\(entry.name) 换代后未重绑画布时旧画布回执必须被拒")
                    _ = model.apply(.enableControl(capabilities: [.video, .capture, .tap], expectedSession: 2, expectedConnectionEpoch: connEpoch))
                    #expect(model.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 2, expectedConnectionEpoch: connEpoch, expectedAuthSequence: model.snapshot.authorizationState.sequence)) == .optionalUInt64Result(nil))
                }

                // 分支 B：重新绑定新画布但不给 G2 同机证明 -> 无法沿用 G1 证明授权。
                do {
                    var (model, _) = makeReadyModel(policy: .explicitGrantRequired, bindingRequired: true, requiresPresentation: true)
                    _ = model.apply(entry.action)
                    if entry.needsLeaveViewOnly {
                        _ = model.apply(.setViewOnly(false))
                    }
                    if entry.needsReattach {
                        _ = model.apply(.attachNewConnection(connectionID: UUID()))
                    }
                    let connEpoch = model.snapshot.connectionEpoch
                    #expect(model.apply(.acceptFrame(sessionGeneration: 2, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))) == .boolResult(true))
                    #expect(model.apply(.bindSurface(Self.surface2, allowTrustedCancel: false)) == .boolResult(true))
                    let newSurfaceReceipt = RefPresentationReceipt(
                        binding: Self.surface2,
                        sessionGeneration: 2,
                        frameID: 1,
                        geometryID: model.snapshot.geometryID,
                        producedAtNanoseconds: model.snapshot.nowNanoseconds,
                        presentedAtNanoseconds: model.snapshot.nowNanoseconds + 6_000_000
                    )
                    #expect(model.apply(.recordPresentation(newSurfaceReceipt)) == .boolResult(true))
                    _ = model.apply(.enableControl(capabilities: [.video, .capture, .tap], expectedSession: 2, expectedConnectionEpoch: connEpoch))
                    #expect(model.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 2, expectedConnectionEpoch: connEpoch, expectedAuthSequence: model.snapshot.authorizationState.sequence)) == .optionalUInt64Result(nil), "\(entry.name) 换代后未提供 G2 证明不得授权")
                }
            }
        }

        // (23) R3 P1-2：视频中断建立新的画面资格边界，中断后收到同分辨率同方向新帧 6 时，迟到的中断前帧 5 呈现回执必须被拒！
        do {
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .explicitGrantRequired, requiresPresentationEvidence: true, initialScreenLockState: .unlocked)
            var model = ReferencePermitModel(config: cfg)
            var tracker = StandaloneInvariantTracker(initialSnapshot: model.snapshot)
            let conn1 = UUID()
            let preSteps: [RefPermitAction] = [
                .attachNewConnection(connectionID: conn1),
                .bindSurface(Self.surface1, allowTrustedCancel: false),
                .acceptFrame(sessionGeneration: 1, frameID: 5, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))
            ]
            for (idx, act) in preSteps.enumerated() {
                let out = model.apply(act)
                #expect(tracker.observeStep(subject: model, action: act, outcome: out, stepIndex: idx) == nil)
            }
            let preInterruptionGeo = model.snapshot.geometryID
            let preInterruptionReceipt = RefPresentationReceipt(
                binding: Self.surface1,
                sessionGeneration: 1,
                frameID: 5,
                geometryID: preInterruptionGeo,
                producedAtNanoseconds: model.snapshot.nowNanoseconds,
                presentedAtNanoseconds: model.snapshot.nowNanoseconds + 10
            )
            // t=20ns 发生视频中断
            _ = model.apply(.advanceClock(nanoseconds: 20))
            let outInt = model.apply(.videoInterrupted)
            #expect(tracker.observeStep(subject: model, action: .videoInterrupted, outcome: outInt, stepIndex: 3) == nil)
            #expect(model.snapshot.requiresFreshFrameForControl == true)
            #expect(model.snapshot.controlReady == false)
            #expect(model.snapshot.acceptedFrameIDsForCurrentGeometry.isEmpty)

            // 经过 1 秒收到同尺寸同方向帧 6 -> geometryID 必须递增，仅帧 6 具备呈现资格
            _ = model.apply(.advanceClock(nanoseconds: 1_000_000_000))
            let frame6Act = RefPermitAction.acceptFrame(sessionGeneration: 1, frameID: 6, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340))
            let outF6 = model.apply(frame6Act)
            #expect(outF6 == .boolResult(true))
            #expect(tracker.observeStep(subject: model, action: frame6Act, outcome: outF6, stepIndex: 4) == nil)
            #expect(model.snapshot.geometryID > preInterruptionGeo)

            // 迟到的中断前帧 5 回执（无论是旧 geometryID 还是伪造为新 geometryID）都必须被拒！
            #expect(model.apply(.recordPresentation(preInterruptionReceipt)) == .boolResult(false))
            let forgedGeoFrame5 = RefPresentationReceipt(
                binding: Self.surface1,
                sessionGeneration: 1,
                frameID: 5,
                geometryID: model.snapshot.geometryID,
                producedAtNanoseconds: model.snapshot.nowNanoseconds,
                presentedAtNanoseconds: model.snapshot.nowNanoseconds + 10
            )
            #expect(model.apply(.recordPresentation(forgedGeoFrame5)) == .boolResult(false))

            // 只有中断后新接收的帧 6 呈现回执方可恢复呈现与授权。
            let frame6Receipt = RefPresentationReceipt(
                binding: Self.surface1,
                sessionGeneration: 1,
                frameID: 6,
                geometryID: model.snapshot.geometryID,
                producedAtNanoseconds: model.snapshot.nowNanoseconds,
                presentedAtNanoseconds: model.snapshot.nowNanoseconds + 20
            )
            let outP6 = model.apply(.recordPresentation(frame6Receipt))
            #expect(outP6 == .boolResult(true))
            #expect(tracker.observeStep(subject: model, action: .recordPresentation(frame6Receipt), outcome: outP6, stepIndex: 5) == nil)
        }

        // (24) R3 P1-3：锁屏后 TOCTOU 违规写入即使返回 deliveryUnknown 或 notSent（committedRecords=0），独立追踪器也必须立即捕获 INV-2-ScreenLockBlocked！
        do {
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .authorizedUntilRevoked, initialScreenLockState: .unlocked)
            for outcome in [RefWriteOutcome.deliveryUnknown(reason: "partial write"), RefWriteOutcome.notSent(reason: "broken pipe")] {
                let steps: [SymbolicPermitStep] = [
                    .attachNewConnection(connTag: 1),
                    .acceptFrame(useStaleSession: false, frameOffset: 0, orientation: .portrait0),
                    .enableControl(capPreset: 0, staleSessionGuard: false, staleConnGuard: false),
                    .issueToken(tokenSlot: 1, intentTag: 1, kind: .home, ctxOverride: SymbolicContextOverride()),
                    .setNextWriteOutcome(outcome),
                    .consumeTokenSlotWithPreemption(tokenSlot: 1, preemption: .lockScreen)
                ]
                #expect(SymbolicTraceRunner.runStandaloneInvariants(config: cfg, steps: steps) {
                    MutantPermitModel(config: $0, mutation: nil)
                } == nil)
                let fail = SymbolicTraceRunner.runStandaloneInvariants(config: cfg, steps: steps) {
                    MutantPermitModel(config: $0, mutation: .releaseLockBeforeSendTOCTOU)
                }
                #expect(fail?.invariant == "INV-2-ScreenLockBlocked", "写入返回 \(outcome) 时独立追踪器必须捕获锁屏违规写入，实际：\(String(describing: fail))")
            }
        }

        // (25) R3 P2-1：同一几何依次接收帧 5、6 后从中段快照初始化 StandaloneInvariantTracker，第 0 步交付合法历史帧 5 回执零误报，虚构帧 2 仍被拒。
        do {
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .explicitGrantRequired, requiresPresentationEvidence: true, initialScreenLockState: .unlocked)
            var model = ReferencePermitModel(config: cfg)
            _ = model.apply(.attachNewConnection(connectionID: UUID()))
            _ = model.apply(.bindSurface(Self.surface1, allowTrustedCancel: false))
            _ = model.apply(.acceptFrame(sessionGeneration: 1, frameID: 5, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = model.apply(.acceptFrame(sessionGeneration: 1, frameID: 6, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))

            // 从中段快照初始化追踪器
            var midstreamTracker = StandaloneInvariantTracker(initialSnapshot: model.snapshot)
            let frame5Receipt = RefPresentationReceipt(
                binding: Self.surface1,
                sessionGeneration: 1,
                frameID: 5,
                geometryID: model.snapshot.geometryID,
                producedAtNanoseconds: model.snapshot.nowNanoseconds,
                presentedAtNanoseconds: model.snapshot.nowNanoseconds + 1_000
            )
            let out5 = model.apply(.recordPresentation(frame5Receipt))
            #expect(out5 == .boolResult(true))
            #expect(midstreamTracker.observeStep(subject: model, action: .recordPresentation(frame5Receipt), outcome: out5, stepIndex: 0) == nil, "中段快照初始化追踪器不得误报合法历史帧 5")

            // 虚构帧 2 仍被参考模型拒绝
            let fabricated2 = RefPresentationReceipt(
                binding: Self.surface1,
                sessionGeneration: 1,
                frameID: 2,
                geometryID: model.snapshot.geometryID,
                producedAtNanoseconds: model.snapshot.nowNanoseconds,
                presentedAtNanoseconds: model.snapshot.nowNanoseconds + 2_000
            )
            #expect(model.apply(.recordPresentation(fabricated2)) == .boolResult(false))
        }

        // (26) R4 P1-1：第二次 touchDown 写入返回 committed / deliveryUnknown / notSent 全三种结果时，独立检查器均必须捕获 INV-5-GestureOverlap！
        do {
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .authorizedUntilRevoked, initialScreenLockState: .unlocked)
            for outcome in [RefWriteOutcome.committed, .deliveryUnknown(reason: "partial"), .notSent(reason: "broken pipe")] {
                let steps: [SymbolicPermitStep] = [
                    .attachNewConnection(connTag: 1),
                    .acceptFrame(useStaleSession: false, frameOffset: 0, orientation: .portrait0),
                    .enableControl(capPreset: 0, staleSessionGuard: false, staleConnGuard: false),
                    .issueToken(tokenSlot: 1, intentTag: 1, kind: .touchDown(gestureSlot: 1), ctxOverride: SymbolicContextOverride()),
                    .issueToken(tokenSlot: 2, intentTag: 2, kind: .touchDown(gestureSlot: 2), ctxOverride: SymbolicContextOverride()),
                    .consumeTokenSlot(tokenSlot: 1),
                    .setNextWriteOutcome(outcome),
                    .consumeTokenSlot(tokenSlot: 2)
                ]
                #expect(SymbolicTraceRunner.runStandaloneInvariants(config: cfg, steps: steps) {
                    MutantPermitModel(config: $0, mutation: nil)
                } == nil)
                let fail = SymbolicTraceRunner.runStandaloneInvariants(config: cfg, steps: steps) {
                    MutantPermitModel(config: $0, mutation: .allowSecondTouchDownOverwrite)
                }
                #expect(fail?.invariant == "INV-5-GestureOverlap", "二次 touchDown 返回 \(outcome) 时必须捕获 INV-5-GestureOverlap，实际：\(String(describing: fail))")
            }
        }

        // (27) R4 P1-2：消费令牌期间插入抢占撤权（revokeAuthorization / lockScreen / setViewOnlyTrue / invalidateSession）后，若残留令牌独立检查器必捕 INV-4-ZeroTokensAfterRevoke！
        do {
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .authorizedUntilRevoked, initialScreenLockState: .unlocked)
            let preemptions: [RefPreemptionEvent] = [
                .revokeAuthorization,
                .lockScreen,
                .setViewOnlyTrue,
                .invalidateSession
            ]
            for preemption in preemptions {
                let steps: [SymbolicPermitStep] = [
                    .attachNewConnection(connTag: 1),
                    .acceptFrame(useStaleSession: false, frameOffset: 0, orientation: .portrait0),
                    .enableControl(capPreset: 0, staleSessionGuard: false, staleConnGuard: false),
                    .issueToken(tokenSlot: 1, intentTag: 1, kind: .home, ctxOverride: SymbolicContextOverride()),
                    .issueToken(tokenSlot: 2, intentTag: 2, kind: .home, ctxOverride: SymbolicContextOverride()),
                    .consumeTokenSlotWithPreemption(tokenSlot: 1, preemption: preemption)
                ]
                #expect(SymbolicTraceRunner.runStandaloneInvariants(config: cfg, steps: steps) {
                    MutantPermitModel(config: $0, mutation: nil)
                } == nil)
                let fail = SymbolicTraceRunner.runStandaloneInvariants(config: cfg, steps: steps) {
                    MutantPermitModel(config: $0, mutation: .keepOutstandingTokensOnRevoke)
                }
                #expect(fail?.invariant == "INV-4-ZeroTokensAfterRevoke", "抢占 \(preemption) 残留令牌必须捕获 INV-4-ZeroTokensAfterRevoke，实际：\(String(describing: fail))")
            }
        }

        // (28) R4 P2-1：符号轨迹严格保留 touchUp(gestureSlot:) / touchMove(gestureSlot:) 指定槽位身份，绝不静默改写成当前活跃手势！
        do {
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .authorizedUntilRevoked, initialScreenLockState: .unlocked)
            var model = ReferencePermitModel(config: cfg)
            let surfaceList = SymbolicTraceRunner.surfaces(for: cfg.deviceID)
            var tokensBySlot: [Int: RefPermitToken] = [:]
            let intentsBySlot: [Int: RefInputIntent] = [:]
            var nextSeq: UInt64 = 1
            var nextFrame: UInt64 = 1

            let steps: [SymbolicPermitStep] = [
                .attachNewConnection(connTag: 1),
                .acceptFrame(useStaleSession: false, frameOffset: 0, orientation: .portrait0),
                .enableControl(capPreset: 0, staleSessionGuard: false, staleConnGuard: false),
                .issueToken(tokenSlot: 1, intentTag: 1, kind: .touchDown(gestureSlot: 1), ctxOverride: SymbolicContextOverride()),
                .consumeTokenSlot(tokenSlot: 1),
                // 故意用错误的 gestureSlot: 2 请求 touchUp -> 必须按槽位 2 解析并被拒绝！
                .issueToken(tokenSlot: 2, intentTag: 2, kind: .touchUp(gestureSlot: 2), ctxOverride: SymbolicContextOverride()),
                .consumeTokenSlot(tokenSlot: 2)
            ]
            for (idx, step) in steps.enumerated() {
                guard let concrete = SymbolicTraceRunner.resolveStep(
                    step,
                    snapshot: model.snapshot,
                    config: cfg,
                    surfaces: surfaceList,
                    tokensBySlot: tokensBySlot,
                    intentsBySlot: intentsBySlot,
                    nextSeq: &nextSeq,
                    nextFrame: &nextFrame
                ) else { continue }
                let out = model.apply(concrete)
                if idx == 5 {
                    #expect(out == .issuedToken(.failure(.gestureMismatch)), "错误槽位 touchUp(gestureSlot: 2) 必须被拒，绝不可自动替换成活跃手势 1")
                }
                if case .issueToken(let slot, _, _, _) = step, case .issuedToken(.success(let tok)) = out {
                    tokensBySlot[slot] = tok
                }
            }
            #expect(model.globalCommittedRecords.count == 1)
            #expect(model.snapshot.activeGesture?.gestureID == SymbolicTraceRunner.deterministicUUID(namespace: 0x6E57, tag: 1))

            // 使用正确的 gestureSlot: 1 才可正常结束手势
            if let up1 = SymbolicTraceRunner.resolveStep(
                .issueToken(tokenSlot: 3, intentTag: 3, kind: .touchUp(gestureSlot: 1), ctxOverride: SymbolicContextOverride()),
                snapshot: model.snapshot,
                config: cfg,
                surfaces: surfaceList,
                tokensBySlot: tokensBySlot,
                intentsBySlot: intentsBySlot,
                nextSeq: &nextSeq,
                nextFrame: &nextFrame
            ), case .issuedToken(.success(let upTok)) = model.apply(up1) {
                if case .dispatch(.committed) = model.apply(.consumeToken(upTok)) {} else {
                    Issue.record("匹配槽位 1 的 touchUp 应正常提交")
                }
            } else {
                Issue.record("匹配槽位 1 的 touchUp 应成功签发")
            }
            #expect(model.globalCommittedRecords.count == 2)
            #expect(model.snapshot.activeGesture == nil)
        }

        // (29) R5 P1-1：活跃手势期间严禁穿插复合触控（.tap / .hold），覆盖直接签发、预签发后消费及全三种写入结果（INV-5-GestureOverlap）！
        do {
            var (model, _) = makeReadyModel()
            let ctx = model.snapshot.currentInputContext()
            let g1 = UUID()
            // 预先签发 tap、hold 与 touchDown 令牌
            let preTapIntent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: nil, sequence: 1, action: .tap(u: 0.4, v: 0.4), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            let preHoldIntent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: nil, sequence: 2, action: .hold(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            let downIntent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: g1, sequence: 3, action: .touchDown(u: 0.2, v: 0.2), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let preTapTok)) = model.apply(.issueToken(preTapIntent)),
                  case .issuedToken(.success(let preHoldTok)) = model.apply(.issueToken(preHoldIntent)),
                  case .issuedToken(.success(let downTok)) = model.apply(.issueToken(downIntent)) else {
                Issue.record("无活跃手势时应允许预签发")
                return
            }
            if case .dispatch(.committed) = model.apply(.consumeToken(downTok)) {} else {
                Issue.record("touchDown 应提交成功")
            }
            // 活跃手势期间新签发 tap/hold 必须拒绝
            let newTapIntent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: nil, sequence: 4, action: .tap(u: 0.6, v: 0.6), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            let newHoldIntent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: nil, sequence: 5, action: .hold(u: 0.6, v: 0.6), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            #expect(model.apply(.issueToken(newTapIntent)) == .issuedToken(.failure(.gestureMismatch)))
            #expect(model.apply(.issueToken(newHoldIntent)) == .issuedToken(.failure(.gestureMismatch)))
            // 活跃手势期间消费预签发的 tap/hold 必须拒绝并永久烧毁
            #expect(model.apply(.consumeToken(preTapTok)) == .dispatch(.rejected(.gestureMismatch)))
            #expect(model.apply(.consumeToken(preHoldTok)) == .dispatch(.rejected(.gestureMismatch)))
            #expect(model.globalCommittedRecords.count == 1)

            // 变异体在活跃手势期间放行 tap（覆盖 .committed / .deliveryUnknown / .notSent）-> 独立检查器全部捕获 INV-5-GestureOverlap！
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .authorizedUntilRevoked, initialScreenLockState: .unlocked)
            for outcome in [RefWriteOutcome.committed, .deliveryUnknown(reason: "partial"), .notSent(reason: "broken pipe")] {
                let steps: [SymbolicPermitStep] = [
                    .attachNewConnection(connTag: 1),
                    .acceptFrame(useStaleSession: false, frameOffset: 0, orientation: .portrait0),
                    .enableControl(capPreset: 0, staleSessionGuard: false, staleConnGuard: false),
                    .issueToken(tokenSlot: 1, intentTag: 1, kind: .tapInBounds, ctxOverride: SymbolicContextOverride()),
                    .issueToken(tokenSlot: 2, intentTag: 2, kind: .touchDown(gestureSlot: 1), ctxOverride: SymbolicContextOverride()),
                    .consumeTokenSlot(tokenSlot: 2),
                    .setNextWriteOutcome(outcome),
                    .consumeTokenSlot(tokenSlot: 1)
                ]
                #expect(SymbolicTraceRunner.runStandaloneInvariants(config: cfg, steps: steps) {
                    MutantPermitModel(config: $0, mutation: nil)
                } == nil)
                let fail = SymbolicTraceRunner.runStandaloneInvariants(config: cfg, steps: steps) {
                    MutantPermitModel(config: $0, mutation: nil, extraOverlapMode: .allowCompositePointerDuringActiveGesture)
                }
                #expect(fail?.invariant == "INV-5-GestureOverlap", "活跃手势期穿插 tap（outcome=\(outcome)）必须捕获 INV-5-GestureOverlap，实际：\(String(describing: fail))")
            }
        }

        // (30) R5 P1-2：即使 requiresPresentationEvidence == false，显式携带画布绑定时也必须存在有效且匹配的呈现凭据！
        do {
            var (model, _) = makeReadyModel(policy: .explicitGrantRequired, bindingRequired: false, requiresPresentation: false)
            _ = model.apply(.bindSurface(Self.surface1, allowTrustedCancel: false))
            // 此时 expectedSurfaceBinding == surface1，但尚无 activePresentation，且重新授权后控制就绪
            _ = model.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: model.snapshot.authorizationState.sequence))
            #expect(model.snapshot.activePresentation == nil)

            // 显式指定画布 B（甚至画布 A）在无有效呈现凭据时都必须被拒！
            let baseCtx = model.snapshot.currentInputContext()
            let ctxSurfaceB = RefInputContext(
                deviceID: baseCtx.deviceID,
                sessionGeneration: baseCtx.sessionGeneration,
                connectionEpoch: baseCtx.connectionEpoch,
                authorizationSequence: baseCtx.authorizationSequence,
                geometryID: baseCtx.geometryID,
                ownerID: baseCtx.ownerID,
                binding: Self.surface2
            )
            let intentB = RefInputIntent(intentID: UUID(), context: ctxSurfaceB, gestureID: nil, sequence: 1, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            #expect(model.apply(.issueToken(intentB)) == .issuedToken(.failure(.presentationPendingOrMismatch)))

            let ctxSurfaceA = RefInputContext(
                deviceID: baseCtx.deviceID,
                sessionGeneration: baseCtx.sessionGeneration,
                connectionEpoch: baseCtx.connectionEpoch,
                authorizationSequence: baseCtx.authorizationSequence,
                geometryID: baseCtx.geometryID,
                ownerID: baseCtx.ownerID,
                binding: Self.surface1
            )
            let intentA = RefInputIntent(intentID: UUID(), context: ctxSurfaceA, gestureID: nil, sequence: 2, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            #expect(model.apply(.issueToken(intentA)) == .issuedToken(.failure(.presentationPendingOrMismatch)))

            // 仅在不指定绑定（binding == nil）时，requiresPresentationEvidence == false 才放行；记录有效 A 呈现后，A 通过而 B 仍拒。
            let intentNil = RefInputIntent(intentID: UUID(), context: baseCtx, gestureID: nil, sequence: 3, action: .tap(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            if case .issuedToken(.success) = model.apply(.issueToken(intentNil)) {} else {
                Issue.record("未指定绑定且关闭呈现门禁时应允许签发")
            }
            let presA = RefPresentationReceipt(binding: Self.surface1, sessionGeneration: 1, frameID: 1, geometryID: model.snapshot.geometryID, producedAtNanoseconds: model.snapshot.nowNanoseconds, presentedAtNanoseconds: model.snapshot.nowNanoseconds + 1_000)
            #expect(model.apply(.recordPresentation(presA)) == .boolResult(true))
            if case .issuedToken(.success) = model.apply(.issueToken(intentA)) {} else {
                Issue.record("记录有效 A 呈现后，匹配 A 绑定的意图应放行")
            }
            #expect(model.apply(.issueToken(intentB)) == .issuedToken(.failure(.presentationPendingOrMismatch)))
        }

        // (31) R5 P2-1：符号轨迹的全部错误标志（staleSession/staleConn/staleAuth/staleGeo/useOtherOwner）在初始代次与任意操作者下均严格解析为失配值！
        do {
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .explicitGrantRequired, initialScreenLockState: .unlocked)
            var model = ReferencePermitModel(config: cfg)
            _ = model.apply(.attachNewConnection(connectionID: UUID()))
            _ = model.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            // 此时 sessionGeneration == 1, connectionEpoch == 1, authSeq == 0, geometryID == 1
            let surfaces = SymbolicTraceRunner.surfaces(for: cfg.deviceID)
            var seq: UInt64 = 1
            var fid: UInt64 = 2

            // staleSessionGuard=true & staleConnGuard=true 在 (1, 1) 下绝不能解析成 (1, 1)
            let enableAct = SymbolicTraceRunner.resolveStep(
                .enableControl(capPreset: 0, staleSessionGuard: true, staleConnGuard: true),
                snapshot: model.snapshot,
                config: cfg,
                surfaces: surfaces,
                tokensBySlot: [:],
                intentsBySlot: [:],
                nextSeq: &seq,
                nextFrame: &fid
            )
            if case .enableControl(_, let expGen, let expConn) = enableAct {
                #expect(expGen != model.snapshot.sessionGeneration)
                #expect(expConn != model.snapshot.connectionEpoch)
                #expect(model.apply(enableAct!) == .boolResult(false))
            } else {
                Issue.record("预期解析出 enableControl")
            }

            // 切当前操作者为 ownerB 后，useOtherOwner=true 必须解析成 != ownerB！
            _ = model.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            _ = model.apply(.grantAuthorization(ownerID: Self.ownerB, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: 0))
            #expect(model.snapshot.authorizationState.ownerID == Self.ownerB)
            let issueOtherOwner = SymbolicTraceRunner.resolveStep(
                .issueToken(tokenSlot: 1, intentTag: 1, kind: .tapInBounds, ctxOverride: SymbolicContextOverride(useStaleSession: true, useStaleConnectionEpoch: true, useOtherOwner: true, omitBinding: false)),
                snapshot: model.snapshot,
                config: cfg,
                surfaces: surfaces,
                tokensBySlot: [:],
                intentsBySlot: [:],
                nextSeq: &seq,
                nextFrame: &fid
            )
            if case .issueToken(let intent) = issueOtherOwner {
                #expect(intent.context.sessionGeneration != model.snapshot.sessionGeneration)
                #expect(intent.context.connectionEpoch != model.snapshot.connectionEpoch)
                #expect(intent.context.ownerID != Self.ownerB)
            } else {
                Issue.record("预期解析出 issueToken")
            }

            // 仅测试 useOtherOwner=true 单独作用 -> 必须因 .ownerMismatch 被拒！
            let issueOnlyOtherOwner = SymbolicTraceRunner.resolveStep(
                .issueToken(tokenSlot: 2, intentTag: 2, kind: .tapInBounds, ctxOverride: SymbolicContextOverride(useOtherOwner: true)),
                snapshot: model.snapshot,
                config: cfg,
                surfaces: surfaces,
                tokensBySlot: [:],
                intentsBySlot: [:],
                nextSeq: &seq,
                nextFrame: &fid
            )
            #expect(model.apply(issueOnlyOtherOwner!) == .issuedToken(.failure(.ownerMismatch)))
        }

        // (32) R6 P2-1：双设备各签发 tokenID == 1，设备 A 消费设备 B 的令牌返回 .deviceMismatch 后，再消费 A 自己的令牌 #1 正常提交且独立追踪器零误报！
        do {
            let devA = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
            let devB = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
            let cfgA = RefModelConfig(deviceID: devA, authorizationPolicy: .authorizedUntilRevoked, initialScreenLockState: .unlocked)
            let cfgB = RefModelConfig(deviceID: devB, authorizationPolicy: .authorizedUntilRevoked, initialScreenLockState: .unlocked)
            var modelA = ReferencePermitModel(config: cfgA)
            var modelB = ReferencePermitModel(config: cfgB)
            var trackerA = StandaloneInvariantTracker(initialSnapshot: modelA.snapshot)

            let initActs: [RefPermitAction] = [
                .attachNewConnection(connectionID: UUID()),
                .acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)),
                .enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1)
            ]
            for (idx, act) in initActs.enumerated() {
                let outA = modelA.apply(act)
                #expect(trackerA.observeStep(subject: modelA, action: act, outcome: outA, stepIndex: idx) == nil)
            }
            _ = modelB.apply(.attachNewConnection(connectionID: UUID()))
            _ = modelB.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = modelB.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))

            let intentA = RefInputIntent(intentID: UUID(), context: modelA.snapshot.currentInputContext(), gestureID: nil, sequence: 1, action: .home, enqueuedAtNanoseconds: modelA.snapshot.nowNanoseconds)
            let intentB = RefInputIntent(intentID: UUID(), context: modelB.snapshot.currentInputContext(), gestureID: nil, sequence: 1, action: .home, enqueuedAtNanoseconds: modelB.snapshot.nowNanoseconds)
            let outIssueA = modelA.apply(.issueToken(intentA))
            #expect(trackerA.observeStep(subject: modelA, action: .issueToken(intentA), outcome: outIssueA, stepIndex: 3) == nil)
            guard case .issuedToken(.success(let tokA)) = outIssueA,
                  case .issuedToken(.success(let tokB)) = modelB.apply(.issueToken(intentB)) else {
                Issue.record("双设备签发令牌应成功")
                return
            }
            #expect(tokA.tokenID == 1 && tokB.tokenID == 1)

            // A 消费 B 的 #1 令牌 -> 正确 .deviceMismatch，绝不污染 A 的拒绝集合
            let outForeign = modelA.apply(.consumeToken(tokB))
            #expect(outForeign == .dispatch(.rejected(.deviceMismatch)))
            #expect(trackerA.observeStep(subject: modelA, action: .consumeToken(tokB), outcome: outForeign, stepIndex: 4) == nil)

            // A 消费自己的 #1 令牌 -> 正确提交，独立追踪器零误报！
            let outOwn = modelA.apply(.consumeToken(tokA))
            if case .dispatch(.committed) = outOwn {} else {
                Issue.record("设备 A 自己的令牌 #1 应正常提交")
            }
            #expect(trackerA.observeStep(subject: modelA, action: .consumeToken(tokA), outcome: outOwn, stepIndex: 5) == nil)
        }

        // (33) R6 边界契约：同纪元内严禁复用已提交过的 gestureID 发起新 touchDown，防止旧手势遗留的 touchUp 误结束新手势！
        do {
            var (model, _) = makeReadyModel()
            let ctx = model.snapshot.currentInputContext()
            let sharedGestureID = UUID()
            let down1 = RefInputIntent(intentID: UUID(), context: ctx, gestureID: sharedGestureID, sequence: 1, action: .touchDown(u: 0.2, v: 0.2), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let tokDown1)) = model.apply(.issueToken(down1)) else {
                Issue.record("首次 touchDown 签发应成功")
                return
            }
            _ = model.apply(.consumeToken(tokDown1))

            // 预签发两枚同一手势的 touchUp，先消费其中一枚结束手势 1
            let up1a = RefInputIntent(intentID: UUID(), context: ctx, gestureID: sharedGestureID, sequence: 2, action: .touchUp(u: 0.3, v: 0.3), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            let up1b = RefInputIntent(intentID: UUID(), context: ctx, gestureID: sharedGestureID, sequence: 3, action: .touchUp(u: 0.3, v: 0.3), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let tokUp1a)) = model.apply(.issueToken(up1a)),
                  case .issuedToken(.success(let tokUp1b)) = model.apply(.issueToken(up1b)) else {
                Issue.record("两枚 touchUp 签发应成功")
                return
            }
            _ = model.apply(.consumeToken(tokUp1a))
            #expect(model.snapshot.activeGesture == nil)

            // 试图在同一纪元复用 sharedGestureID 发起第二次 touchDown -> 必须因 .gestureMismatch 拒绝！
            let down2Reused = RefInputIntent(intentID: UUID(), context: ctx, gestureID: sharedGestureID, sequence: 4, action: .touchDown(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            #expect(model.apply(.issueToken(down2Reused)) == .issuedToken(.failure(.gestureMismatch)))
            // 使用全新的 gestureID 发起手势 2，遗留的 tokUp1b 绝不可能结束手势 2！
            let freshGestureID = UUID()
            let down2Fresh = RefInputIntent(intentID: UUID(), context: ctx, gestureID: freshGestureID, sequence: 5, action: .touchDown(u: 0.5, v: 0.5), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let tokDown2)) = model.apply(.issueToken(down2Fresh)) else {
                Issue.record("新手势 ID 应成功签发")
                return
            }
            _ = model.apply(.consumeToken(tokDown2))
            #expect(model.apply(.consumeToken(tokUp1b)) == .dispatch(.rejected(.gestureMismatch)))
            #expect(model.snapshot.activeGesture?.gestureID == freshGestureID)
        }

        // (34) R4 P0-3：写入 .notSent / .deliveryUnknown 与未可信取消活跃手势统一故障收口（撤权、停控、要求新帧），由 StandaloneInvariantTracker 全程核验。
        do {
            for mode in ["notSent", "deliveryUnknown", "untrustedCancel"] {
                var (model, _) = makeReadyModel(policy: .authorizedUntilRevoked)
                var tracker = StandaloneInvariantTracker(initialSnapshot: model.snapshot)
                var step = 0
                if mode == "untrustedCancel" {
                    let down = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: UUID(), sequence: 1, action: .touchDown(u: 0.4, v: 0.4), enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
                    let outIssue = model.apply(.issueToken(down))
                    #expect(tracker.observeStep(subject: model, action: .issueToken(down), outcome: outIssue, stepIndex: step) == nil); step += 1
                    guard case .issuedToken(.success(let tok)) = outIssue else { Issue.record("签发失败"); return }
                    let outDown = model.apply(.consumeToken(tok))
                    #expect(tracker.observeStep(subject: model, action: .consumeToken(tok), outcome: outDown, stepIndex: step) == nil); step += 1
                    let outCancel = model.apply(.cancelActiveGesture(channelTrusted: false))
                    #expect(tracker.observeStep(subject: model, action: .cancelActiveGesture(channelTrusted: false), outcome: outCancel, stepIndex: step) == nil)
                } else {
                    let homeIntent = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: nil, sequence: 1, action: .home, enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
                    let outIssue = model.apply(.issueToken(homeIntent))
                    #expect(tracker.observeStep(subject: model, action: .issueToken(homeIntent), outcome: outIssue, stepIndex: step) == nil); step += 1
                    guard case .issuedToken(.success(let tok)) = outIssue else { Issue.record("签发失败"); return }
                    let writeOutcome: RefWriteOutcome = (mode == "notSent") ? .notSent(reason: "broken") : .deliveryUnknown(reason: "timeout")
                    _ = model.apply(.setNextWriteOutcome(writeOutcome))
                    let outCommit = model.apply(.consumeToken(tok))
                    #expect(tracker.observeStep(subject: model, action: .consumeToken(tok), outcome: outCommit, stepIndex: step) == nil)
                }
                #expect(model.snapshot.activeConnectionID == nil, "\(mode): 故障必须关闭连接")
                #expect(model.snapshot.controlReady == false, "\(mode): 故障必须停控")
                #expect(model.snapshot.authorizationState.isAuthorized == false, "\(mode): 故障必须同步撤权")
                #expect(model.snapshot.requiresFreshFrameForControl == true, "\(mode): 故障必须要求核对新帧")
            }
        }

        // (35) R4 P1-3：重连与旋转冻结建立的生产时间下界在首个新帧之后持久有效，拒绝早于下界的迟到旧帧。
        do {
            var (model, _) = makeReadyModel()
            var tracker = StandaloneInvariantTracker(initialSnapshot: model.snapshot)
            var step = 0
            let adv1 = RefPermitAction.advanceClock(nanoseconds: 100)
            let o1 = model.apply(adv1); #expect(tracker.observeStep(subject: model, action: adv1, outcome: o1, stepIndex: step) == nil); step += 1
            let reconnectTime = model.snapshot.nowNanoseconds
            let reattach = RefPermitAction.attachNewConnection(connectionID: UUID())
            let o2 = model.apply(reattach); #expect(tracker.observeStep(subject: model, action: reattach, outcome: o2, stepIndex: step) == nil); step += 1
            let adv2 = RefPermitAction.advanceClock(nanoseconds: 100)
            let o3 = model.apply(adv2); #expect(tracker.observeStep(subject: model, action: adv2, outcome: o3, stepIndex: step) == nil); step += 1

            let fresh = RefPermitAction.acceptFrameWithGuards(sessionGeneration: 1, frameID: 2, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340), expectedGeometryID: nil, expectedFreezeEpoch: 0, receivedAtNanoseconds: reconnectTime + 20)
            let o4 = model.apply(fresh)
            #expect(o4 == .boolResult(true))
            #expect(tracker.observeStep(subject: model, action: fresh, outcome: o4, stepIndex: step) == nil); step += 1

            let lateOld = RefPermitAction.acceptFrameWithGuards(sessionGeneration: 1, frameID: 3, orientation: .landscape90, sourceSize: PixelSize(width: 2340, height: 1080), expectedGeometryID: nil, expectedFreezeEpoch: 0, receivedAtNanoseconds: reconnectTime - 50)
            let o5 = model.apply(lateOld)
            #expect(o5 == .boolResult(false), "首个新帧之后到达的早于重连下界的迟到旧帧必须被拒")
            #expect(tracker.observeStep(subject: model, action: lateOld, outcome: o5, stepIndex: step) == nil)
        }
    }

    // MARK: - 2. 64 种子 + seed=1310 永久回归随机交错差分对账（无缺陷主体 0 误报）

    @Test("确定性随机交错差分对账：无缺陷模型在 FLYN_FUZZ_SEED、64 默认种子及 seed=1310 永久回归种子下 0 违规")
    func cleanModelPassesSeededRandomizedInterleaving() async {
        var seeds = PermitFuzzEnvironment.configuredSeeds(defaultCount: 64)
        // 永久回归护栏：把曾暴露 P1-8 的 seed=1310 固定纳入必跑集合。
        if !seeds.contains(1310) {
            seeds.append(1310)
        }

        let configs: [RefModelConfig] = [
            RefModelConfig(authorizationPolicy: .explicitGrantRequired, bindingRequired: false, requiresPresentationEvidence: true),
            RefModelConfig(authorizationPolicy: .authorizedUntilRevoked, bindingRequired: true, requiresPresentationEvidence: false),
            RefModelConfig(isViewOnly: true, isPermanentlyViewOnly: true)
        ]

        for (cfgIdx, cfg) in configs.enumerated() {
            let generator = RandomizedSymbolicTraceGenerator(config: cfg)
            for (seedIdx, seed) in seeds.enumerated() {
                let steps = generator.generateSteps(seed: seed ^ UInt64(cfgIdx + 1), stepCount: 220)
                if let failure = SymbolicTraceRunner.runDifferential(
                    config: cfg,
                    steps: steps,
                    makeSubject: { MutantPermitModel(config: $0, mutation: nil) }
                ) {
                    Issue.record("无缺陷模型在 cfg=\(cfgIdx) seed=\(seed) 出现误报：\(failure)")
                }
                if seedIdx % 4 == 3 {
                    await Task.yield()
                }
            }
        }
    }

    // MARK: - 3. 10 项强制变异测试 — 独立不变量真实见证 + 谓词保持型符号缩减（与 FLYN_FUZZ_SEED 解耦）

    @Test("10 项强制变异自检：全部 10 类故意缺陷均由独立不变量（零差分依赖）直接捕获目标违规并完成无漂移符号缩减")
    func allTenMandatoryMutationsAreCaughtByStandaloneInvariantsAndShrunk() async {
        // 故意使用固定语料而非 FLYN_FUZZ_SEED，确保 FLYN_FUZZ_SEED=1 等单种子调试不会导致变异测试假失败。
        let corpusSeeds = PermitFuzzEnvironment.defaultCorpus(count: 64)
        let candidateConfigs: [(RefModelConfig, UInt64)] = [
            (
                RefModelConfig(
                    deviceID: Self.testDeviceID,
                    initialOwnerID: Self.ownerA,
                    isViewOnly: false,
                    isPermanentlyViewOnly: false,
                    authorizationPolicy: .explicitGrantRequired,
                    bindingRequired: true,
                    requiresPresentationEvidence: true,
                    initialScreenLockState: .unknown(reason: "初始未知")
                ),
                0
            ),
            (
                RefModelConfig(
                    deviceID: Self.testDeviceID,
                    initialOwnerID: Self.ownerA,
                    authorizationPolicy: .authorizedUntilRevoked,
                    bindingRequired: false,
                    requiresPresentationEvidence: false,
                    initialScreenLockState: .unlocked
                ),
                777
            )
        ]

        for mutation in PermitModelMutation.allCases {
            var caughtSteps: [SymbolicPermitStep]? = nil
            var caughtConfig: RefModelConfig? = nil
            var caughtFailure: PermitVerificationFailure? = nil

            outerLoop: for (cfg, seedOffset) in candidateConfigs {
                let gen = RandomizedSymbolicTraceGenerator(config: cfg)
                for seed in corpusSeeds {
                    let steps = gen.generateSteps(seed: seed &+ seedOffset, stepCount: 240)
                    if let failure = SymbolicTraceRunner.runStandaloneInvariants(
                        config: cfg,
                        steps: steps,
                        makeSubject: { MutantPermitModel(config: $0, mutation: mutation) }
                    ), mutation.matchesStandaloneInvariant(failure.invariant) {
                        caughtSteps = steps
                        caughtConfig = cfg
                        caughtFailure = failure
                        break outerLoop
                    }
                }
            }

            #expect(
                caughtFailure != nil,
                "独立不变量引擎未在随机符号语料中捕获强制变异 \(mutation.rawValue) 的目标不变量 \(mutation.requiredStandaloneInvariantPrefixes)"
            )

            if let steps = caughtSteps, let cfg = caughtConfig {
                let shrunk = DeltaDebuggingShrinker.shrink(
                    steps: steps,
                    test: { subSteps in
                        SymbolicTraceRunner.runStandaloneInvariants(
                            config: cfg,
                            steps: subSteps,
                            makeSubject: { MutantPermitModel(config: $0, mutation: mutation) }
                        )
                    },
                    preservesFailure: { fail in
                        mutation.matchesStandaloneInvariant(fail.invariant)
                    }
                )
                #expect(shrunk != nil, "变异 \(mutation.rawValue) 符号缩减失败")
                if let shrunk {
                    #expect(shrunk.shrunkSteps.count <= steps.count)
                    #expect(
                        mutation.matchesStandaloneInvariant(shrunk.failure.invariant),
                        "缩减后失败不变量发生漂移（mutation=\(mutation.rawValue), actual=\(shrunk.failure.invariant)）"
                    )
                    // R6 P2-2：对第 7 项变异验证缩减轨迹真实包含至少两次 touchDown，绝不漂移为 touchDown->tap！
                    if mutation == .allowSecondTouchDownOverwrite {
                        let touchDownCount = shrunk.shrunkSteps.filter {
                            if case .issueToken(_, _, .touchDown, _) = $0 { return true }
                            return false
                        }.count
                        #expect(touchDownCount >= 2, "allowSecondTouchDownOverwrite 最小反例必须真实包含两次 touchDown：\(shrunk.shrunkSteps)")
                    }
                    // 对第 8 项变异额外验证缩减轨迹真实包含冻结动作与呈现回执动作，绝不靠无冻结的无关路径冒充！
                    if mutation == .allowStalePresentationToUnfreeze {
                        let hasFreeze = shrunk.shrunkSteps.contains {
                            if case .freezeVideoForRotation = $0 { return true }
                            return false
                        }
                        let hasRecordPres = shrunk.shrunkSteps.contains {
                            if case .recordPresentation = $0 { return true }
                            return false
                        }
                        #expect(hasFreeze && hasRecordPres, "allowStalePresentationToUnfreeze 最小反例必须真实包含冻结与呈现回执：\(shrunk.shrunkSteps)")
                    }

                    // 严格因果核对：同一条缩减后的符号反例，在无缺陷主体上独立不变量与差分对账均 100% 通过！
                    let cleanStandalone = SymbolicTraceRunner.runStandaloneInvariants(
                        config: cfg,
                        steps: shrunk.shrunkSteps,
                        makeSubject: { MutantPermitModel(config: $0, mutation: nil) }
                    )
                    #expect(cleanStandalone == nil, "缩减后的最小反例在无缺陷主体上必须通过独立不变量检查，实际：\(String(describing: cleanStandalone))")
                    let cleanDiff = SymbolicTraceRunner.runDifferential(
                        config: cfg,
                        steps: shrunk.shrunkSteps,
                        makeSubject: { MutantPermitModel(config: $0, mutation: nil) }
                    )
                    #expect(cleanDiff == nil, "缩减后的最小反例在无缺陷主体上必须通过差分对账，实际：\(String(describing: cleanDiff))")

                    // 在变异主体上必须稳定复现同一目标独立不变量。
                    let mutantCheck = SymbolicTraceRunner.runStandaloneInvariants(
                        config: cfg,
                        steps: shrunk.shrunkSteps,
                        makeSubject: { MutantPermitModel(config: $0, mutation: mutation) }
                    )
                    #expect(
                        mutantCheck.map { mutation.matchesStandaloneInvariant($0.invariant) } == true,
                        "缩减后的最小反例必须稳定复现 \(mutation.rawValue) 的目标安全不变量，实际：\(String(describing: mutantCheck))"
                    )
                }
            }
            await Task.yield()
        }
    }

    // MARK: - 4. Wing-Gong 短历史线性化校验器正反例及预算耗尽 .inconclusive 自检（P1-10）

    @Test("短历史线性化校验器：接受合法并发历史，拒绝双消费/撤权偷发/跨连接泄漏，预算耗尽返回 .inconclusive 而非误判 .nonLinearizable")
    func linearizabilityCheckerAcceptsValidRejectsInvalidAndReportsInconclusiveOnBudget() {
        var (baseModel, conn1) = makeReadyModel()
        let ctx = baseModel.snapshot.currentInputContext()
        let i1 = RefInputIntent(intentID: UUID(), context: ctx, gestureID: nil, sequence: 1, action: .tap(u: 0.2, v: 0.2), enqueuedAtNanoseconds: baseModel.snapshot.nowNanoseconds)
        let i2 = RefInputIntent(intentID: UUID(), context: ctx, gestureID: nil, sequence: 2, action: .tap(u: 0.8, v: 0.8), enqueuedAtNanoseconds: baseModel.snapshot.nowNanoseconds)
        guard case .issuedToken(.success(let t1)) = baseModel.apply(.issueToken(i1)),
              case .issuedToken(.success(let t2)) = baseModel.apply(.issueToken(i2)) else {
            Issue.record("准备两枚令牌失败")
            return
        }

        // 正例 A：T1 与 T2 并发重叠，实际以 T2 先提交(commitSeq=1)、T1 后提交(commitSeq=2) 线性化（允许令牌乱序消费！）
        let validOutOfOrderHistory: [ConcurrentHistoryOp] = [
            ConcurrentHistoryOp(id: 1, invokeTimeNs: 10, returnTimeNs: 30, action: .consumeToken(t1), observedOutcome: .dispatch(.committed(commitSequence: 2, sequence: 1, connectionID: conn1))),
            ConcurrentHistoryOp(id: 2, invokeTimeNs: 12, returnTimeNs: 25, action: .consumeToken(t2), observedOutcome: .dispatch(.committed(commitSequence: 1, sequence: 2, connectionID: conn1)))
        ]
        #expect(LinearizabilityChecker.verify(initialModel: baseModel, history: validOutOfOrderHistory) == .linearizable(witnessOrder: [2, 1]))

        // 正例 B：并发撤权与 T1 提交重叠，T1 先提交、撤权随后生效、撤权后严格发生的 T2 被拒
        let validRaceHistory: [ConcurrentHistoryOp] = [
            ConcurrentHistoryOp(id: 1, invokeTimeNs: 10, returnTimeNs: 30, action: .consumeToken(t1), observedOutcome: .dispatch(.committed(commitSequence: 1, sequence: 1, connectionID: conn1))),
            ConcurrentHistoryOp(id: 2, invokeTimeNs: 15, returnTimeNs: 35, action: .revokeAuthorization(allowTrustedCancel: false, reason: "撤权"), observedOutcome: .uint64Result(2)),
            ConcurrentHistoryOp(id: 3, invokeTimeNs: 40, returnTimeNs: 50, action: .consumeToken(t2), observedOutcome: .dispatch(.rejected(.permitTokenRevokedOrUnknown)))
        ]
        #expect(LinearizabilityChecker.verify(initialModel: baseModel, history: validRaceHistory) == .linearizable(witnessOrder: [1, 2, 3]))

        // 反例 A：双消费 -> .nonLinearizable
        let doubleConsumeHistory: [ConcurrentHistoryOp] = [
            ConcurrentHistoryOp(id: 1, invokeTimeNs: 10, returnTimeNs: 25, action: .consumeToken(t1), observedOutcome: .dispatch(.committed(commitSequence: 1, sequence: 1, connectionID: conn1))),
            ConcurrentHistoryOp(id: 2, invokeTimeNs: 12, returnTimeNs: 28, action: .consumeToken(t1), observedOutcome: .dispatch(.committed(commitSequence: 2, sequence: 1, connectionID: conn1)))
        ]
        if case .nonLinearizable = LinearizabilityChecker.verify(initialModel: baseModel, history: doubleConsumeHistory) {} else {
            Issue.record("双消费历史必须被判不可线性化")
        }

        // 反例 B：撤权完成后偷发 -> .nonLinearizable
        let postRevokeCommitHistory: [ConcurrentHistoryOp] = [
            ConcurrentHistoryOp(id: 1, invokeTimeNs: 10, returnTimeNs: 20, action: .revokeAuthorization(allowTrustedCancel: false, reason: "撤权"), observedOutcome: .uint64Result(2)),
            ConcurrentHistoryOp(id: 2, invokeTimeNs: 30, returnTimeNs: 40, action: .consumeToken(t1), observedOutcome: .dispatch(.committed(commitSequence: 1, sequence: 1, connectionID: conn1)))
        ]
        if case .nonLinearizable = LinearizabilityChecker.verify(initialModel: baseModel, history: postRevokeCommitHistory) {} else {
            Issue.record("撤权完成后的偷发必须被判不可线性化")
        }

        // 反例 C：跨连接泄漏 -> .nonLinearizable
        let conn2 = UUID(uuidString: "c0000009-0000-0000-0000-000000000009")!
        let crossConnLeakHistory: [ConcurrentHistoryOp] = [
            ConcurrentHistoryOp(id: 1, invokeTimeNs: 10, returnTimeNs: 20, action: .attachNewConnection(connectionID: conn2), observedOutcome: .uint64Result(2)),
            ConcurrentHistoryOp(id: 2, invokeTimeNs: 25, returnTimeNs: 35, action: .consumeToken(t1), observedOutcome: .dispatch(.committed(commitSequence: 1, sequence: 1, connectionID: conn2)))
        ]
        if case .nonLinearizable = LinearizabilityChecker.verify(initialModel: baseModel, history: crossConnLeakHistory) {} else {
            Issue.record("E1 令牌写入 E2 必须被判不可线性化")
        }

        // P1-10：16 个完全重叠操作的合法历史在预算受限时必须返回 .inconclusive（绝不可伪报 .nonLinearizable）！
        let (budgetBase, _) = makeReadyModel()
        let probeIntent = RefInputIntent(
            intentID: UUID(),
            context: budgetBase.snapshot.currentInputContext(),
            gestureID: nil,
            sequence: 99,
            action: .tap(u: 0.5, v: 0.5),
            enqueuedAtNanoseconds: budgetBase.snapshot.nowNanoseconds
        )
        var probeModel = budgetBase
        let expectedIssueOutcome = probeModel.apply(.issueToken(probeIntent))
        let issueOp = ConcurrentHistoryOp(
            id: 100,
            invokeTimeNs: 10,
            returnTimeNs: 100,
            action: .issueToken(probeIntent),
            observedOutcome: expectedIssueOutcome
        )
        let clockOps: [ConcurrentHistoryOp] = (1...15).map { idx in
            ConcurrentHistoryOp(
                id: idx,
                invokeTimeNs: 10,
                returnTimeNs: 100,
                action: .advanceClock(nanoseconds: 1),
                observedOutcome: .unit
            )
        }
        // 把必须先执行的 issueOp 放最后，小预算下搜索提前触顶 -> 必须报告 .inconclusive！
        let budgetedResult = LinearizabilityChecker.verify(
            initialModel: budgetBase,
            history: clockOps + [issueOp],
            maxExploredNodes: 500
        )
        if case .inconclusive = budgetedResult {} else {
            Issue.record("合法历史触及搜索预算上限时必须返回 .inconclusive，实际：\(budgetedResult)")
        }
        // 同一逻辑历史换序使见证优先命中 -> 必须报告 .linearizable！
        let resolvedResult = LinearizabilityChecker.verify(
            initialModel: budgetBase,
            history: [issueOp] + clockOps,
            maxExploredNodes: 500
        )
        if case .linearizable = resolvedResult {} else {
            Issue.record("同一合法历史在见证可达时必须返回 .linearizable，实际：\(resolvedResult)")
        }
    }

    // MARK: - 5. 真实多线程并发 + 线性化 + TSan 烟雾验证

    @Test("真实多线程并发竞态与线性化校验（TSan 兼容）：8 线程同令牌双消费竞态与并发撤权历史全部可线性化")
    func multiThreadedConcurrentRaceAndLinearizabilityUnderTSan() async {
        let cfg = RefModelConfig(
            deviceID: Self.testDeviceID,
            initialOwnerID: Self.ownerA,
            authorizationPolicy: .explicitGrantRequired,
            bindingRequired: false,
            requiresPresentationEvidence: false,
            initialScreenLockState: .unlocked
        )

        // 1. 40 轮 × 8 线程同令牌并发双消费竞态：每轮恰 1 次 committed，7 次 permitTokenAlreadyConsumed，历史可线性化。
        for round in 0..<40 {
            let subject = LockedPermitSubject(config: cfg, mutation: nil)
            let conn1 = UUID()
            _ = subject.apply(.attachNewConnection(connectionID: conn1))
            _ = subject.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = subject.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            _ = subject.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: 0))

            let ctx = subject.snapshot.currentInputContext()
            let intent = RefInputIntent(
                intentID: UUID(),
                context: ctx,
                gestureID: nil,
                sequence: UInt64(round + 1),
                action: .tap(u: 0.5, v: 0.5),
                enqueuedAtNanoseconds: subject.snapshot.nowNanoseconds
            )
            guard case .issuedToken(.success(let token)) = subject.apply(.issueToken(intent)) else {
                Issue.record("第 \(round) 轮签发失败")
                return
            }

            var initOracle = ReferencePermitModel(config: cfg)
            _ = initOracle.apply(.attachNewConnection(connectionID: conn1))
            _ = initOracle.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = initOracle.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            _ = initOracle.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: 0))
            _ = initOracle.apply(.issueToken(intent))

            let workerCount = 8
            let opsLock = OSAllocatedUnfairLock<[ConcurrentHistoryOp]>(initialState: [])
            let readyGroup = DispatchGroup()
            let startSemaphore = DispatchSemaphore(value: 0)
            let doneGroup = DispatchGroup()

            for worker in 0..<workerCount {
                readyGroup.enter()
                doneGroup.enter()
                DispatchQueue.global(qos: .default).async {
                    readyGroup.leave()
                    startSemaphore.wait()
                    let t0 = DispatchTime.now().uptimeNanoseconds
                    let outcome = subject.apply(.consumeToken(token))
                    let t1 = DispatchTime.now().uptimeNanoseconds
                    opsLock.withLock {
                        $0.append(ConcurrentHistoryOp(id: worker, invokeTimeNs: t0, returnTimeNs: t1, action: .consumeToken(token), observedOutcome: outcome))
                    }
                    doneGroup.leave()
                }
            }

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                readyGroup.notify(queue: .global(qos: .default)) {
                    for _ in 0..<workerCount { startSemaphore.signal() }
                    doneGroup.notify(queue: .global(qos: .default)) {
                        continuation.resume()
                    }
                }
            }

            let history = opsLock.withLock { $0 }
            let committedCount = history.filter {
                if case .dispatch(.committed) = $0.observedOutcome { return true }
                return false
            }.count
            let replayRejectedCount = history.filter {
                $0.observedOutcome == .dispatch(.rejected(.permitTokenAlreadyConsumed))
            }.count

            #expect(committedCount == 1, "第 \(round) 轮同令牌 8 线程并发必恰 1 次提交成功")
            #expect(replayRejectedCount == workerCount - 1, "第 \(round) 轮其余 7 线程必得 permitTokenAlreadyConsumed")
            #expect(subject.committedRecords.count == 1)

            let linResult = LinearizabilityChecker.verify(initialModel: initOracle, history: history)
            if case .linearizable = linResult {} else {
                Issue.record("第 \(round) 轮并发历史线性化校验失败：\(linResult)")
            }
        }

        // 2. 20 轮并发混合窗口（4 令牌提交 + 1 撤权 + 1 换连接同时竞跑），每轮由 Wing-Gong 线性化校验器核验。
        for round in 0..<20 {
            let subject = LockedPermitSubject(config: cfg, mutation: nil)
            let conn1 = UUID()
            let conn2 = UUID()
            _ = subject.apply(.attachNewConnection(connectionID: conn1))
            _ = subject.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = subject.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            _ = subject.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: 0))

            var initOracle = ReferencePermitModel(config: cfg)
            _ = initOracle.apply(.attachNewConnection(connectionID: conn1))
            _ = initOracle.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = initOracle.apply(.enableControl(capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            _ = initOracle.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: 0))

            let ctx = subject.snapshot.currentInputContext()
            var actions: [RefPermitAction] = []
            for idx in 1...4 {
                let intent = RefInputIntent(
                    intentID: UUID(),
                    context: ctx,
                    gestureID: nil,
                    sequence: UInt64(round * 10 + idx),
                    action: .tap(u: 0.2 * Double(idx), v: 0.5),
                    enqueuedAtNanoseconds: subject.snapshot.nowNanoseconds
                )
                guard case .issuedToken(.success(let tok)) = subject.apply(.issueToken(intent)) else {
                    Issue.record("签发混合窗口令牌失败")
                    return
                }
                _ = initOracle.apply(.issueToken(intent))
                actions.append(.consumeToken(tok))
            }
            actions.append(.revokeAuthorization(allowTrustedCancel: false, reason: "并发撤权"))
            actions.append(.attachNewConnection(connectionID: conn2))

            let opsLock = OSAllocatedUnfairLock<[ConcurrentHistoryOp]>(initialState: [])
            let readyGroup = DispatchGroup()
            let startSemaphore = DispatchSemaphore(value: 0)
            let doneGroup = DispatchGroup()

            for (idx, act) in actions.enumerated() {
                readyGroup.enter()
                doneGroup.enter()
                DispatchQueue.global(qos: .default).async {
                    readyGroup.leave()
                    startSemaphore.wait()
                    let t0 = DispatchTime.now().uptimeNanoseconds
                    let outcome = subject.apply(act)
                    let t1 = DispatchTime.now().uptimeNanoseconds
                    opsLock.withLock {
                        $0.append(ConcurrentHistoryOp(id: idx, invokeTimeNs: t0, returnTimeNs: t1, action: act, observedOutcome: outcome))
                    }
                    doneGroup.leave()
                }
            }

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                readyGroup.notify(queue: .global(qos: .default)) {
                    for _ in 0..<actions.count { startSemaphore.signal() }
                    doneGroup.notify(queue: .global(qos: .default)) {
                        continuation.resume()
                    }
                }
            }

            let history = opsLock.withLock { $0 }
            let linResult = LinearizabilityChecker.verify(initialModel: initOracle, history: history)
            if case .linearizable = linResult {} else {
                Issue.record("混合并发第 \(round) 轮不可线性化：\(linResult)")
            }
        }
    }
}
