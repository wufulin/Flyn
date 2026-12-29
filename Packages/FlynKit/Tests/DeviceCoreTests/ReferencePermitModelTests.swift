import DeviceCore
import Foundation
import Testing
import os

@Suite("ReferencePermitModel 独立规格、反例缩减、线性化与 10 项变异自检")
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
        requiresPresentation: Bool = false
    ) -> (model: ReferencePermitModel, conn1: UUID) {
        let cfg = RefModelConfig(
            deviceID: Self.testDeviceID,
            initialOwnerID: Self.ownerA,
            isViewOnly: false,
            isPermanentlyViewOnly: false,
            authorizationPolicy: policy,
            bindingRequired: bindingRequired,
            requiresPresentationEvidence: requiresPresentation,
            initialScreenLockState: .unknown(reason: "初始未知")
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
        _ = model.apply(.updateControl(ready: true, capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
        if policy == .explicitGrantRequired || !model.snapshot.authorizationState.isAuthorized {
            _ = model.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: nil))
        }
        return (model, conn1)
    }

    // MARK: - 1. 评审核心反例规格验证（9 类红线）

    @Test("核心反例 1–9：不可重绑连接、固定上下文、Burn-Before-Verify 不复活、持久撤权、护栏防迟到恢复、锁屏 fail-closed、deliveryUnknown 与清理取消策略")
    func coreCounterexamplesEnforcedByReferenceModel() throws {
        // (1) P0-1：E1 签发令牌后换到 E2，E1 令牌绝不能写入 E2，且 E1 关闭后不可重用同一 connectionID。
        do {
            var (model, conn1) = makeReadyModel()
            let intent1 = RefInputIntent(
                intentID: UUID(),
                context: model.snapshot.currentInputContext(),
                gestureID: nil,
                sequence: 1,
                action: .tap(u: 0.5, v: 0.5),
                requiredCapabilityOverride: nil,
                enqueuedAtNanoseconds: model.snapshot.nowNanoseconds
            )
            guard case .issuedToken(.success(let tokE1)) = model.apply(.issueToken(intent1)) else {
                Issue.record("预期 E1 签发成功")
                return
            }
            let conn2 = UUID(uuidString: "c0000002-0000-0000-0000-000000000002")!
            _ = model.apply(.attachNewConnection(connectionID: conn2))
            #expect(model.allConnections[conn1]?.isOpen == false)
            #expect(model.apply(.consumeToken(tokE1)) == .dispatch(.rejected(.permitTokenRevokedOrUnknown)))
            #expect(model.allConnections[conn2]?.committedRecords.isEmpty == true)

            // 试图复用已关闭的 conn1 ID 必须被拒绝（不可重绑定）。
            let epochBefore = model.snapshot.connectionEpoch
            _ = model.apply(.attachNewConnection(connectionID: conn1))
            #expect(model.snapshot.connectionEpoch == epochBefore)
            #expect(model.snapshot.activeConnectionID == conn2)
        }

        // (2) P0-2：E1 上产生的 InputContext 即使在 E2 恢复就绪后才请求签发，也必须被拒（绝不漂移到 E2）。
        do {
            var (model, _) = makeReadyModel(policy: .authorizedUntilRevoked)
            let intentFromE1 = RefInputIntent(
                intentID: UUID(),
                context: model.snapshot.currentInputContext(),
                gestureID: nil,
                sequence: 1,
                action: .tap(u: 0.4, v: 0.4),
                requiredCapabilityOverride: nil,
                enqueuedAtNanoseconds: model.snapshot.nowNanoseconds
            )
            let conn2 = UUID(uuidString: "c0000003-0000-0000-0000-000000000003")!
            _ = model.apply(.attachNewConnection(connectionID: conn2))
            let issueOnE2 = model.apply(.issueToken(intentFromE1))
            #expect(issueOnE2 == .issuedToken(.failure(.staleConnectionEpoch)))
            #expect(model.allConnections[conn2]?.committedRecords.isEmpty == true)
        }

        // (3) P1-1：6 步 Down-1 / Down-2 序列 — Down-2 首次被拒即永久销毁，Up-1 后再次消费 Down-2 严禁复活！
        do {
            var (model, _) = makeReadyModel()
            let ctx = model.snapshot.currentInputContext()
            let g1 = UUID()
            let g2 = UUID()
            let down1Intent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: g1, sequence: 1, action: .touchDown(u: 0.2, v: 0.2), requiredCapabilityOverride: nil, enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            let down2Intent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: g2, sequence: 2, action: .touchDown(u: 0.6, v: 0.6), requiredCapabilityOverride: nil, enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let down1Tok)) = model.apply(.issueToken(down1Intent)),
                  case .issuedToken(.success(let down2Tok)) = model.apply(.issueToken(down2Intent)) else {
                Issue.record("预期两枚 Down 令牌在无手势时均可签发")
                return
            }
            // Step 3: 消费 Down-1 成功
            if case .dispatch(.committed) = model.apply(.consumeToken(down1Tok)) {} else {
                Issue.record("预期 Down-1 成功")
            }
            // Step 4: 消费 Down-2 被拒绝（已有活跃手势），同时被 Burn-Before-Verify 永久销毁
            #expect(model.apply(.consumeToken(down2Tok)) == .dispatch(.rejected(.gestureMismatch)))
            // Step 5: 签发并消费 Up-1 结束手势
            let up1Intent = RefInputIntent(intentID: UUID(), context: ctx, gestureID: g1, sequence: 3, action: .touchUp(u: 0.3, v: 0.3), requiredCapabilityOverride: nil, enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let up1Tok)) = model.apply(.issueToken(up1Intent)) else {
                Issue.record("预期 Up-1 签发成功")
                return
            }
            if case .dispatch(.committed) = model.apply(.consumeToken(up1Tok)) {} else {
                Issue.record("预期 Up-1 提交成功")
            }
            // Step 6: 再次消费 Down-2 绝不允许复活！
            #expect(model.apply(.consumeToken(down2Tok)) == .dispatch(.rejected(.permitTokenRevokedOrUnknown)))
            #expect(model.globalCommittedRecords.count == 2)
        }

        // (4) P1-2：同一 intentID 禁止重复签发
        do {
            var (model, _) = makeReadyModel()
            let intent = RefInputIntent(
                intentID: UUID(),
                context: model.snapshot.currentInputContext(),
                gestureID: nil,
                sequence: 1,
                action: .tap(u: 0.5, v: 0.5),
                requiredCapabilityOverride: nil,
                enqueuedAtNanoseconds: model.snapshot.nowNanoseconds
            )
            if case .issuedToken(.success) = model.apply(.issueToken(intent)) {} else {
                Issue.record("首次签发应成功")
            }
            #expect(model.apply(.issueToken(intent)) == .issuedToken(.failure(.duplicateIntent)))
        }

        // (5) P0-4：即使在 authorizedUntilRevoked 模式下，撤权后仍持续禁控；迟到的旧 session/connectionEpoch 控制恢复被拒
        do {
            var (model, _) = makeReadyModel(policy: .authorizedUntilRevoked)
            _ = model.apply(.revokeAuthorization(allowTrustedCancel: false, reason: "显式撤权"))
            // 即使读取撤权后的最新 authorizationSequence，仍必须被拒！
            let intentAfterRevoke = RefInputIntent(
                intentID: UUID(),
                context: model.snapshot.currentInputContext(),
                gestureID: nil,
                sequence: 2,
                action: .tap(u: 0.5, v: 0.5),
                requiredCapabilityOverride: nil,
                enqueuedAtNanoseconds: model.snapshot.nowNanoseconds
            )
            #expect(model.apply(.issueToken(intentAfterRevoke)) == .issuedToken(.failure(.unauthorizedOrRevoked)))

            // 推进会话代次后，旧 session=1 的迟到 updateControl(ready: true) 必须被拒。
            _ = model.apply(.invalidateSessionAndBeginReconnect(keepVideoFrozen: true))
            #expect(model.snapshot.sessionGeneration == 2)
            #expect(model.apply(.updateControl(ready: true, capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1)) == .boolResult(false))
            #expect(model.snapshot.controlReady == false)
        }

        // (6) 锁屏 fail-closed：初始 .unknown 阻断，手动 .locked 阻断并清待消费令牌
        do {
            let cfg = RefModelConfig(deviceID: Self.testDeviceID, authorizationPolicy: .authorizedUntilRevoked, initialScreenLockState: .unknown(reason: "未知"))
            var model = ReferencePermitModel(config: cfg)
            _ = model.apply(.attachNewConnection(connectionID: UUID()))
            _ = model.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = model.apply(.updateControl(ready: true, capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            let intentWhileUnknown = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: nil, sequence: 1, action: .tap(u: 0.5, v: 0.5), requiredCapabilityOverride: nil, enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            #expect(model.apply(.issueToken(intentWhileUnknown)) == .issuedToken(.failure(.screenLocked)))

            _ = model.apply(.setScreenLock(.unlocked))
            let intentUnlocked = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: nil, sequence: 2, action: .tap(u: 0.5, v: 0.5), requiredCapabilityOverride: nil, enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let tok)) = model.apply(.issueToken(intentUnlocked)) else {
                Issue.record("解锁后应可签发")
                return
            }
            _ = model.apply(.setScreenLock(.locked(reason: "手动锁屏")))
            #expect(model.snapshot.outstandingTokenCount == 0)
            #expect(model.apply(.consumeToken(tok)) == .dispatch(.rejected(.permitTokenRevokedOrUnknown)))
        }

        // (7) P1-4：deliveryUnknown 永久关闭连接、递增纪元、清零令牌且禁止重放
        do {
            var (model, conn1) = makeReadyModel()
            let intent = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: nil, sequence: 1, action: .tap(u: 0.5, v: 0.5), requiredCapabilityOverride: nil, enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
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
        }

        // (8) P1-5：拖动中撤销 .drag 能力时允许对可信通道发清理 touchCancel；但锁屏时禁止发 touchCancel
        do {
            var (model, conn1) = makeReadyModel()
            let g1 = UUID()
            let downIntent = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: g1, sequence: 1, action: .touchDown(u: 0.3, v: 0.3), requiredCapabilityOverride: nil, enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let downTok)) = model.apply(.issueToken(downIntent)) else {
                Issue.record("预期签发成功")
                return
            }
            _ = model.apply(.consumeToken(downTok))
            // 撤掉 .drag 能力 -> 触发清理 touchCancel（共 2 条记录：touchDown + cleanup touchCancel）
            _ = model.apply(.updateControl(ready: true, capabilities: [.video, .capture, .tap, .home], expectedSession: 1, expectedConnectionEpoch: 1))
            let recs = model.allConnections[conn1]?.committedRecords ?? []
            #expect(recs.count == 2)
            #expect(recs[1].action == .touchCancel && recs[1].isCleanupCancel == true)
        }
        do {
            var (model, conn1) = makeReadyModel()
            let g1 = UUID()
            let downIntent = RefInputIntent(intentID: UUID(), context: model.snapshot.currentInputContext(), gestureID: g1, sequence: 1, action: .touchDown(u: 0.3, v: 0.3), requiredCapabilityOverride: nil, enqueuedAtNanoseconds: model.snapshot.nowNanoseconds)
            guard case .issuedToken(.success(let downTok)) = model.apply(.issueToken(downIntent)) else {
                Issue.record("预期签发成功")
                return
            }
            _ = model.apply(.consumeToken(downTok))
            // 锁屏 -> 严禁发 touchCancel（仍仅 1 条 touchDown，本地手势清空）
            _ = model.apply(.setScreenLock(.locked(reason: "侧边键锁屏")))
            #expect(model.allConnections[conn1]?.committedRecords.count == 1)
            #expect(model.snapshot.activeGesture == nil)
        }
    }

    // MARK: - 2. 64 种子随机交错差分对账（无缺陷主体 0 误报）

    @Test("确定性随机交错差分对账：无缺陷模型在全部种子与模式组合下 0 违规")
    func cleanModelPassesSeededRandomizedInterleaving() {
        let seeds = PermitFuzzEnvironment.configuredSeeds(defaultCount: 64)
        let configs: [RefModelConfig] = [
            RefModelConfig(authorizationPolicy: .explicitGrantRequired, bindingRequired: false, requiresPresentationEvidence: true),
            RefModelConfig(authorizationPolicy: .authorizedUntilRevoked, bindingRequired: true, requiresPresentationEvidence: false),
            RefModelConfig(isViewOnly: true, isPermanentlyViewOnly: true)
        ]

        for (cfgIdx, cfg) in configs.enumerated() {
            let generator = RandomizedTraceGenerator(config: cfg)
            let subset = cfgIdx == 0 ? seeds : Array(seeds.prefix(16))
            for seed in subset {
                let trace = generator.generateTrace(seed: seed ^ UInt64(cfgIdx + 1), stepCount: 200)
                if let failure = PermitOracleInvariantChecker.runDifferentialTrace(
                    config: cfg,
                    actions: trace,
                    makeSubject: { MutantPermitModel(config: $0, mutation: nil) }
                ) {
                    Issue.record("无缺陷模型在 seed=\(seed) 出现误报：\(failure)")
                }
            }
        }
    }

    // MARK: - 3. 10 项强制变异测试 + Delta-Debugging 自动缩减验证

    @Test("10 项强制变异自检：全部 10 类故意缺陷均被随机交错/反例引擎 100% 捕获并成功自动缩减")
    func allTenMandatoryMutationsAreCaughtAndShrunk() {
        let baseConfig = RefModelConfig(
            deviceID: Self.testDeviceID,
            initialOwnerID: Self.ownerA,
            isViewOnly: false,
            isPermanentlyViewOnly: false,
            authorizationPolicy: .explicitGrantRequired,
            bindingRequired: true,
            requiresPresentationEvidence: true,
            initialScreenLockState: .unknown(reason: "初始未知")
        )
        let probeSeeds = PermitFuzzEnvironment.configuredSeeds(defaultCount: 32)

        for mutation in PermitModelMutation.allCases {
            var caughtTrace: [RefPermitAction]? = nil
            var caughtConfig: RefModelConfig? = nil
            var caughtFailure: PermitVerificationFailure? = nil

            let candidateConfigs: [(RefModelConfig, UInt64)] = [
                (baseConfig, 0),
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

            outerLoop: for (cfg, seedOffset) in candidateConfigs {
                let gen = RandomizedTraceGenerator(config: cfg)
                for seed in probeSeeds {
                    let trace = gen.generateTrace(seed: seed &+ seedOffset, stepCount: 240)
                    if let failure = PermitOracleInvariantChecker.runDifferentialTrace(
                        config: cfg,
                        actions: trace,
                        makeSubject: { MutantPermitModel(config: $0, mutation: mutation) }
                    ) {
                        caughtTrace = trace
                        caughtConfig = cfg
                        caughtFailure = failure
                        break outerLoop
                    }
                }
            }

            #expect(caughtFailure != nil, "机器反例引擎未能捕获强制变异：\(mutation.rawValue)")
            if let trace = caughtTrace, let cfg = caughtConfig {
                let shrunk = DeltaDebuggingShrinker.shrink(actions: trace) { subTrace in
                    PermitOracleInvariantChecker.runDifferentialTrace(
                        config: cfg,
                        actions: subTrace,
                        makeSubject: { MutantPermitModel(config: $0, mutation: mutation) }
                    )
                }
                #expect(shrunk != nil, "变异 \(mutation.rawValue) 缩减失败")
                if let shrunk {
                    #expect(shrunk.shrunkActions.count <= trace.count)
                    // 严格因果核对：同一条缩减后的最小反例，在无缺陷主体上必须 100% 通过，在变异主体上必失败！
                    let cleanCheck = PermitOracleInvariantChecker.runDifferentialTrace(
                        config: cfg,
                        actions: shrunk.shrunkActions,
                        makeSubject: { MutantPermitModel(config: $0, mutation: nil) }
                    )
                    #expect(cleanCheck == nil, "缩减后的最小反例在无缺陷主体上必须通过（mutation=\(mutation.rawValue)），实际：\(String(describing: cleanCheck))")
                    let mutantCheck = PermitOracleInvariantChecker.runDifferentialTrace(
                        config: cfg,
                        actions: shrunk.shrunkActions,
                        makeSubject: { MutantPermitModel(config: $0, mutation: mutation) }
                    )
                    #expect(mutantCheck != nil, "缩减后的最小反例必须稳定复现变异 \(mutation.rawValue)")
                }
            }
        }
    }

    // MARK: - 4. Wing-Gong 短历史线性化校验器正反例自检

    @Test("短历史线性化校验器：接受合法乱序/并发历史，准确拒绝双消费、撤权后偷发与跨连接泄漏")
    func linearizabilityCheckerAcceptsValidAndRejectsNonLinearizableHistories() {
        var (baseModel, conn1) = makeReadyModel()
        let ctx = baseModel.snapshot.currentInputContext()
        let i1 = RefInputIntent(intentID: UUID(), context: ctx, gestureID: nil, sequence: 1, action: .tap(u: 0.2, v: 0.2), requiredCapabilityOverride: nil, enqueuedAtNanoseconds: baseModel.snapshot.nowNanoseconds)
        let i2 = RefInputIntent(intentID: UUID(), context: ctx, gestureID: nil, sequence: 2, action: .tap(u: 0.8, v: 0.8), requiredCapabilityOverride: nil, enqueuedAtNanoseconds: baseModel.snapshot.nowNanoseconds)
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

        // 反例 A：同一枚令牌 T1 被两个并发线程都声称提交成功（双消费）-> 必判不可线性化！
        let doubleConsumeHistory: [ConcurrentHistoryOp] = [
            ConcurrentHistoryOp(id: 1, invokeTimeNs: 10, returnTimeNs: 25, action: .consumeToken(t1), observedOutcome: .dispatch(.committed(commitSequence: 1, sequence: 1, connectionID: conn1))),
            ConcurrentHistoryOp(id: 2, invokeTimeNs: 12, returnTimeNs: 28, action: .consumeToken(t1), observedOutcome: .dispatch(.committed(commitSequence: 2, sequence: 1, connectionID: conn1)))
        ]
        if case .nonLinearizable = LinearizabilityChecker.verify(initialModel: baseModel, history: doubleConsumeHistory) {} else {
            Issue.record("双消费历史必须被判不可线性化")
        }

        // 反例 B：撤权在 t=20 已返回，之后 t=30 才开始调用的 T1 却报告 committed（违反实时偏序）-> 必判不可线性化！
        let postRevokeCommitHistory: [ConcurrentHistoryOp] = [
            ConcurrentHistoryOp(id: 1, invokeTimeNs: 10, returnTimeNs: 20, action: .revokeAuthorization(allowTrustedCancel: false, reason: "撤权"), observedOutcome: .uint64Result(2)),
            ConcurrentHistoryOp(id: 2, invokeTimeNs: 30, returnTimeNs: 40, action: .consumeToken(t1), observedOutcome: .dispatch(.committed(commitSequence: 1, sequence: 1, connectionID: conn1)))
        ]
        if case .nonLinearizable = LinearizabilityChecker.verify(initialModel: baseModel, history: postRevokeCommitHistory) {} else {
            Issue.record("撤权完成后的偷发必须被判不可线性化")
        }

        // 反例 C：换连接到 conn2 完成后，T1（E1 令牌）却声称提交到了 conn2（跨连接泄漏）-> 必判不可线性化！
        let conn2 = UUID(uuidString: "c0000009-0000-0000-0000-000000000009")!
        let crossConnLeakHistory: [ConcurrentHistoryOp] = [
            ConcurrentHistoryOp(id: 1, invokeTimeNs: 10, returnTimeNs: 20, action: .attachNewConnection(connectionID: conn2), observedOutcome: .uint64Result(2)),
            ConcurrentHistoryOp(id: 2, invokeTimeNs: 25, returnTimeNs: 35, action: .consumeToken(t1), observedOutcome: .dispatch(.committed(commitSequence: 1, sequence: 1, connectionID: conn2)))
        ]
        if case .nonLinearizable = LinearizabilityChecker.verify(initialModel: baseModel, history: crossConnLeakHistory) {} else {
            Issue.record("E1 令牌写入 E2 必须被判不可线性化")
        }
    }

    // MARK: - 5. 真实多线程并发 + 线性化 + TSan 烟雾验证

    @Test("真实多线程并发竞态与线性化校验（TSan 兼容）：8 线程同令牌双消费竞态与并发撤权历史全部可线性化")
    func multiThreadedConcurrentRaceAndLinearizabilityUnderTSan() {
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
            _ = subject.apply(.updateControl(ready: true, capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            _ = subject.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: nil))

            let ctx = subject.snapshot.currentInputContext()
            let intent = RefInputIntent(
                intentID: UUID(),
                context: ctx,
                gestureID: nil,
                sequence: UInt64(round + 1),
                action: .tap(u: 0.5, v: 0.5),
                requiredCapabilityOverride: nil,
                enqueuedAtNanoseconds: subject.snapshot.nowNanoseconds
            )
            guard case .issuedToken(.success(let token)) = subject.apply(.issueToken(intent)) else {
                Issue.record("第 \(round) 轮签发失败")
                return
            }

            // 构造对齐此初始状态的独立 ReferencePermitModel（准备完再并发抢同一枚令牌）。
            var initOracle = ReferencePermitModel(config: cfg)
            _ = initOracle.apply(.attachNewConnection(connectionID: conn1))
            _ = initOracle.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = initOracle.apply(.updateControl(ready: true, capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            _ = initOracle.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: nil))
            _ = initOracle.apply(.issueToken(intent))

            let workerCount = 8
            let opsLock = OSAllocatedUnfairLock<[ConcurrentHistoryOp]>(initialState: [])
            let readyGroup = DispatchGroup()
            let startSemaphore = DispatchSemaphore(value: 0)
            let doneGroup = DispatchGroup()

            for worker in 0..<workerCount {
                readyGroup.enter()
                doneGroup.enter()
                DispatchQueue.global(qos: .userInteractive).async {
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

            readyGroup.wait()
            for _ in 0..<workerCount { startSemaphore.signal() }
            doneGroup.wait()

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
            _ = subject.apply(.updateControl(ready: true, capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            _ = subject.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: nil))

            var initOracle = ReferencePermitModel(config: cfg)
            _ = initOracle.apply(.attachNewConnection(connectionID: conn1))
            _ = initOracle.apply(.acceptFrame(sessionGeneration: 1, frameID: 1, orientation: .portrait0, sourceSize: PixelSize(width: 1080, height: 2340)))
            _ = initOracle.apply(.updateControl(ready: true, capabilities: nil, expectedSession: 1, expectedConnectionEpoch: 1))
            _ = initOracle.apply(.grantAuthorization(ownerID: Self.ownerA, expectedSession: 1, expectedConnectionEpoch: 1, expectedAuthSequence: nil))

            let ctx = subject.snapshot.currentInputContext()
            var actions: [RefPermitAction] = []
            for idx in 1...4 {
                let intent = RefInputIntent(
                    intentID: UUID(),
                    context: ctx,
                    gestureID: nil,
                    sequence: UInt64(round * 10 + idx),
                    action: .tap(u: 0.2 * Double(idx), v: 0.5),
                    requiredCapabilityOverride: nil,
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
                DispatchQueue.global(qos: .userInteractive).async {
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

            readyGroup.wait()
            for _ in 0..<actions.count { startSemaphore.signal() }
            doneGroup.wait()

            let history = opsLock.withLock { $0 }
            let linResult = LinearizabilityChecker.verify(initialModel: initOracle, history: history)
            if case .linearizable = linResult {} else {
                Issue.record("混合并发第 \(round) 轮不可线性化：\(linResult)")
            }
        }
    }
}
