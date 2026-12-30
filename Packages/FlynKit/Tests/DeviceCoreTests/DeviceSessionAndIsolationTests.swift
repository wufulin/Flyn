import CoreGraphics
import DeviceCore
import Foundation
import Testing

@Suite("DeviceSession、输入临界区与多机隔离测试")
struct DeviceSessionAndIsolationTests {

    private func makeControllableSession(
        name: String,
        platform: DevicePlatform = .iOS,
        clock: ManualClock = ManualClock(),
        bindingRequired: Bool = false
    ) async -> (DeviceSession, ReplayControlConnection) {
        let record = DeviceRecord(
            platform: platform,
            verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "TEST-\(UUID().uuidString)"),
            displayName: name,
            transport: .replay
        )
        let connection = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let session = DeviceSession(
            record: record,
            isViewOnly: false,
            bindingRequired: bindingRequired,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: .touchOnly(),
            initialScreenLockState: .unlocked,
            clock: clock,
            initialConnection: connection
        )
        let key = await session.currentSessionKey()
        let epoch = await session.currentConnectionEpoch()
        _ = await session.acceptFrameMetadata(
            session: key,
            frameID: 1,
            sourceSize: PixelSize(width: 1080, height: 2340),
            orientation: .portrait0
        )
        if bindingRequired {
            _ = await session.setBindingProof(
                BindingProof(
                    connectionToken: "conn-1",
                    verifiedAtNanoseconds: clock.nowNanoseconds(),
                    validForNanoseconds: 10_000_000_000
                ),
                expectedSession: key,
                expectedConnectionEpoch: epoch
            )
        }
        _ = await session.enableControl(
            capabilities: .touchOnly(),
            expectedSession: key,
            expectedConnectionEpoch: epoch
        )
        return (session, connection)
    }

    @Test("仅投屏在操作分发层阻断所有输入，但仍允许查看与截图")
    func viewOnlyBlocksAllInputButAllowsCapture() async {
        let clock = ManualClock()
        let record = DeviceRecord(platform: .iOS, displayName: "AirPlay 仅投屏", transport: .airPlay)
        let connection = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let session = DeviceSession(
            record: record,
            isViewOnly: true,
            authorizationPolicy: .explicitGrantRequired,
            initialScreenLockState: .unlocked,
            clock: clock,
            initialConnection: connection
        )

        let key = await session.currentSessionKey()
        _ = await session.acceptFrameMetadata(
            session: key,
            frameID: 1,
            sourceSize: PixelSize(width: 1179, height: 2556),
            orientation: .portrait0
        )

        let snap = session.currentSnapshot
        #expect(snap.isViewOnly == true)
        #expect(snap.canCaptureScreenshot == true)
        #expect(snap.canAcceptTouchControl == false)

        let router = InputRouter(clock: clock)
        router.register(session: session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 650))

        let tapResult = router.sendTap(to: record.id, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport)
        let homeResult = router.sendAction(.home, to: record.id)

        if case .rejected(.viewOnlyBlocked) = tapResult {} else {
            Issue.record("预期仅投屏阻断 tap，实际得到 \(tapResult)")
        }
        if case .rejected(.viewOnlyBlocked) = homeResult {} else {
            Issue.record("预期仅投屏阻断 home，实际得到 \(homeResult)")
        }
        #expect(connection.committedRecords.isEmpty)
    }

    @Test("乱序旧代次帧与旧会话输入全部被丢弃")
    func rejectsStaleFramesAndStaleInputs() async {
        let clock = ManualClock()
        let (session, connection) = await makeControllableSession(name: "手机 A", clock: clock)
        let oldContext = session.currentPermitSnapshot.currentInputContext(owner: .localUser)
        let oldKey = oldContext.session

        // 模拟重连导致会话代次递增。
        _ = await session.invalidateSessionAndBeginReconnect(reason: "无线闪断", recoverable: true)
        let newKey = await session.currentSessionKey()
        #expect(newKey.generation == oldKey.generation + 1)

        // 乱序到达的旧代次帧必须被忽略。
        let staleFrame = await session.acceptFrameMetadata(
            session: oldKey,
            frameID: 99,
            sourceSize: PixelSize(width: 1080, height: 2340),
            orientation: .portrait0
        )
        #expect(staleFrame == nil)

        // 恢复新会话、发送新帧并显式受护栏重新授权。
        _ = await session.acceptFrameMetadata(
            session: newKey,
            frameID: 100,
            sourceSize: PixelSize(width: 1080, height: 2340),
            orientation: .portrait0
        )
        let recoverSnap = session.currentPermitSnapshot
        _ = await session.markRecovered(
            controlReady: true,
            capabilities: .touchOnly(),
            expectedSession: newKey,
            expectedConnectionEpoch: recoverSnap.connectionEpoch
        )
        let authSnap = session.currentPermitSnapshot
        _ = await session.grantInputAuthorization(
            owner: .localUser,
            expectedSession: newKey,
            expectedConnectionEpoch: authSnap.connectionEpoch,
            expectedAuthorizationSequence: authSnap.authorizationSequence
        )

        // 用旧会话代次构造的输入必须被拒绝，发送数为 0。
        let staleIntent = InputIntent(
            context: oldContext,
            sequence: 1,
            action: .tap(NormalizedPoint(u: 0.5, v: 0.5)),
            enqueuedAtNanoseconds: clock.nowNanoseconds()
        )
        let result = session.inputExecutor.dispatchSynchronously(staleIntent)
        #expect(result == .rejected(.staleSession(expected: newKey.generation, actual: oldKey.generation)))
        #expect(connection.committedRecords.isEmpty)
    }

    @Test("ADR 0006 交错测试：校验前瞬间会话代次变化，临界区同步阻断旧输入")
    func criticalSectionRejectsWhenGenerationChangesRightBeforeCheck() async {
        let clock = ManualClock()
        let (session, connection) = await makeControllableSession(name: "手机 A", clock: clock)
        let oldKey = await session.currentSessionKey()

        // 模拟在一次性令牌签发后、进入原子消费临界区前的一瞬间，会话代次已被原子递增（并主动销毁待消费令牌）。
        session.inputExecutor.setBeforeCriticalSectionCheckHook { _ in
            _ = session.permitStateMachine.invalidateSessionAndBeginReconnect(
                reason: "交错代次推进",
                recoverable: true
            )
        }

        let intent = InputIntent(
            intentID: UUID(),
            context: session.currentPermitSnapshot.currentInputContext(owner: .localUser),
            gestureID: nil,
            sequence: 7,
            action: .tap(NormalizedPoint(u: 0.5, v: 0.5)),
            enqueuedAtNanoseconds: clock.nowNanoseconds()
        )
        let result = session.inputExecutor.dispatchSynchronously(intent)
        if case .rejected(.permitTokenRevokedOrUnknown) = result {} else {
            Issue.record("预期会话代次变化主动销毁一次性令牌，实际得到 \(result)")
        }
        #expect(session.currentPermitSnapshot.session.generation == oldKey.generation + 1)
        #expect(session.currentPermitSnapshot.outstandingTokenCount == 0)
        #expect(connection.committedRecords.isEmpty)
    }

    @Test("切换目标时原设备安全结束手势，绝不向新设备发送抬起事件")
    func targetSwitchEndsGestureOnOriginalDeviceWithoutLeakingToNewDevice() async {
        let clock = ManualClock()
        let (sessionA, connectionA) = await makeControllableSession(name: "iPhone A", clock: clock)
        let (sessionB, connectionB) = await makeControllableSession(name: "iPhone B", clock: clock)

        let router = InputRouter(clock: clock)
        router.register(session: sessionA)
        router.register(session: sessionB)
        router.selectDevice(sessionA.deviceID)

        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 650))
        let (gestureID, beginResult) = router.beginGesture(
            on: sessionA.deviceID,
            viewPoint: CGPoint(x: 150, y: 200),
            viewport: viewport
        )
        #expect(beginResult.wasDispatched)
        #expect(gestureID != nil)

        // 拖动过程中突然切换到设备 B。
        router.selectDevice(sessionB.deviceID)

        // 原设备 A 收到 touchDown + touchCancel（通道可信时安全结束），新设备 B 收到 0 条命令！
        #expect(connectionA.committedRecords.count == 2)
        if case .touchDown = connectionA.committedRecords[0].payload.action {} else {
            Issue.record("预期 A 先收到 touchDown")
        }
        #expect(connectionA.committedRecords[1].payload.action == .touchCancel)
        #expect(connectionB.committedRecords.isEmpty)

        // 原手势后续的 move / up 全部被拒绝，绝不会落到 B。
        if let gestureID {
            let lateMove = router.updateGesture(gestureID: gestureID, viewPoint: CGPoint(x: 160, y: 240), viewport: viewport)
            let lateUp = router.endGesture(gestureID: gestureID, viewPoint: CGPoint(x: 170, y: 280), viewport: viewport)
            #expect(lateMove == .rejected(.gestureMismatch))
            #expect(lateUp == .rejected(.gestureMismatch))
        }
        #expect(connectionB.committedRecords.isEmpty)
    }

    @Test("同一拖动合并未发送的中间 touchMove，绝不丢弃 touchDown 与 touchUp")
    func coalescesIntermediateDragMovesPreservingStartAndEnd() async {
        let clock = ManualClock()
        let (session, connection) = await makeControllableSession(name: "拖动测试机", clock: clock)
        let ctx = session.currentPermitSnapshot.currentInputContext(owner: .localUser)
        let gestureID = UUID()

        // 确定性双向屏障（P1-7）：精确等待首个 touchDown 停在消费临界区前，再批量入队 5 条 touchMove + touchUp 并放行，消除定时抖动。
        let enteredDownHook = DispatchSemaphore(value: 0)
        let releaseDownGate = DispatchSemaphore(value: 0)
        let gateTimedOutLock = OSAllocatedUnfairLock<Bool>(initialState: false)
        session.inputExecutor.setBeforeCriticalSectionCheckHook { intent in
            if case .touchDown = intent.action {
                enteredDownHook.signal()
                if releaseDownGate.wait(timeout: .now() + 10.0) == .timedOut {
                    gateTimedOutLock.withLock { $0 = true }
                }
            }
        }
        defer {
            session.inputExecutor.setBeforeCriticalSectionCheckHook(nil)
        }

        let resultsLock = OSAllocatedUnfairLock<[InputDispatchResult]>(initialState: [])
        let recordResult: @Sendable (InputDispatchResult) -> Void = { res in
            resultsLock.withLock { $0.append(res) }
        }

        session.inputExecutor.enqueue(
            InputIntent(context: ctx, gestureID: gestureID, sequence: 1, action: .touchDown(NormalizedPoint(u: 0.2, v: 0.2)), enqueuedAtNanoseconds: 1),
            completion: recordResult
        )

        // 在独立线程等待信号量，不阻塞 Swift 并发协作线程池。
        let enteredBarrier: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enteredDownHook.wait(timeout: .now() + 10.0) == .success)
            }
        }
        #expect(enteredBarrier, "首个 touchDown 应在 10 秒内到达消费临界区入口屏障")

        for i in 2...6 {
            let p = NormalizedPoint(u: 0.2 + Double(i) * 0.05, v: 0.3)
            session.inputExecutor.enqueue(
                InputIntent(context: ctx, gestureID: gestureID, sequence: UInt64(i), action: .touchMove(p), enqueuedAtNanoseconds: UInt64(i)),
                completion: recordResult
            )
        }
        session.inputExecutor.enqueue(
            InputIntent(context: ctx, gestureID: gestureID, sequence: 7, action: .touchUp(NormalizedPoint(u: 0.6, v: 0.4)), enqueuedAtNanoseconds: 7),
            completion: recordResult
        )

        releaseDownGate.signal()
        session.inputExecutor.flush()

        #expect(gateTimedOutLock.withLock { $0 } == false, "屏障放行不应超时")
        let commands = connection.committedRecords.map(\.payload)
        #expect(commands.count == 3) // touchDown + 合并后的最后一个 touchMove(seq 6) + touchUp(seq 7)
        #expect(commands[0].sequence == 1)
        #expect(commands[1].sequence == 6)
        #expect(commands[2].sequence == 7)

        let coalescedCount = resultsLock.withLock { list in
            list.filter { if case .coalesced = $0 { return true } else { return false } }.count
        }
        #expect(coalescedCount == 4)
    }

    @Test("迟到的 touchMove 绝不跨越已入队的 touchUp 与前段移动合并重排（P1-7）")
    func enqueueDoesNotCoalesceLateTouchMoveAcrossTouchUp() async {
        let clock = ManualClock()
        let (session, connection) = await makeControllableSession(name: "拖动防重排测试机", clock: clock)
        let ctx = session.currentPermitSnapshot.currentInputContext(owner: .localUser)
        let gestureID = UUID()

        let enteredDownHook = DispatchSemaphore(value: 0)
        let releaseDownGate = DispatchSemaphore(value: 0)
        session.inputExecutor.setBeforeCriticalSectionCheckHook { intent in
            if case .touchDown = intent.action {
                enteredDownHook.signal()
                _ = releaseDownGate.wait(timeout: .now() + 10.0)
            }
        }
        defer {
            session.inputExecutor.setBeforeCriticalSectionCheckHook(nil)
        }

        let seq4ResultLock = OSAllocatedUnfairLock<InputDispatchResult?>(initialState: nil)
        session.inputExecutor.enqueue(
            InputIntent(context: ctx, gestureID: gestureID, sequence: 1, action: .touchDown(NormalizedPoint(u: 0.2, v: 0.2)), enqueuedAtNanoseconds: 1)
        )
        let enteredBarrier: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: enteredDownHook.wait(timeout: .now() + 10.0) == .success)
            }
        }
        #expect(enteredBarrier)

        session.inputExecutor.enqueue(
            InputIntent(context: ctx, gestureID: gestureID, sequence: 2, action: .touchMove(NormalizedPoint(u: 0.3, v: 0.3)), enqueuedAtNanoseconds: 2)
        )
        session.inputExecutor.enqueue(
            InputIntent(context: ctx, gestureID: gestureID, sequence: 3, action: .touchUp(NormalizedPoint(u: 0.5, v: 0.5)), enqueuedAtNanoseconds: 3)
        )
        // 紧随 touchUp(3) 之后入队的迟到 touchMove(4)：严禁越过 touchUp(3) 覆盖 touchMove(2)！
        session.inputExecutor.enqueue(
            InputIntent(context: ctx, gestureID: gestureID, sequence: 4, action: .touchMove(NormalizedPoint(u: 0.9, v: 0.9)), enqueuedAtNanoseconds: 4)
        ) { res in
            seq4ResultLock.withLock { $0 = res }
        }

        releaseDownGate.signal()
        session.inputExecutor.flush()

        let seqs = connection.committedRecords.map(\.payload.sequence)
        #expect(seqs == [1, 2, 3], "迟到的 touchMove(4) 严禁跨过 touchUp(3) 被提前重排，实际序列：\(seqs)")
        #expect(seq4ResultLock.withLock { $0 } == .rejected(.gestureMismatch))
    }

    @Test("并发压测：交替切换目标、断线重建与高频拖动，旧代次发送数为 0")
    func concurrentStressYieldsZeroStaleDispatches() async {
        let clock = ManualClock()
        let (sessionA, connectionA) = await makeControllableSession(name: "压测 A", clock: clock)
        let (sessionB, connectionB) = await makeControllableSession(name: "压测 B", clock: clock)

        let staleDispatches = OSAllocatedUnfairLock<Int>(initialState: 0)

        await withTaskGroup(of: Void.self) { group in
            // 协程 1：高频发送给 A，记录任何发送成功时的代次核对。
            group.addTask {
                for seq in UInt64(1)...200 {
                    let permit = sessionA.currentPermitSnapshot
                    guard permit.latestFrame != nil else { continue }
                    let intent = InputIntent(
                        context: permit.currentInputContext(owner: .localUser),
                        sequence: seq,
                        action: .tap(NormalizedPoint(u: 0.5, v: 0.5)),
                        enqueuedAtNanoseconds: clock.nowNanoseconds()
                    )
                    _ = sessionA.inputExecutor.dispatchSynchronously(intent)
                }
            }

            // 协程 2：高频切换会话代次与重连恢复。
            group.addTask {
                for round in UInt64(1)...20 {
                    _ = await sessionA.invalidateSessionAndBeginReconnect(reason: "压测断线 \(round)", recoverable: true)
                    let key = await sessionA.currentSessionKey()
                    _ = await sessionA.acceptFrameMetadata(
                        session: key,
                        frameID: round + 10,
                        sourceSize: PixelSize(width: 1080, height: 2340),
                        orientation: .portrait0
                    )
                    let recSnap = sessionA.currentPermitSnapshot
                    _ = await sessionA.markRecovered(
                        controlReady: true,
                        capabilities: .touchOnly(),
                        expectedSession: key,
                        expectedConnectionEpoch: recSnap.connectionEpoch
                    )
                    let grantSnap = sessionA.currentPermitSnapshot
                    _ = await sessionA.grantInputAuthorization(
                        owner: .localUser,
                        expectedSession: key,
                        expectedConnectionEpoch: grantSnap.connectionEpoch,
                        expectedAuthorizationSequence: grantSnap.authorizationSequence
                    )
                }
            }

            // 协程 3：验证设备 B 独立工作不受 A 震荡影响。
            group.addTask {
                for seq in UInt64(1)...50 {
                    let permit = sessionB.currentPermitSnapshot
                    guard permit.latestFrame != nil else { continue }
                    let intent = InputIntent(
                        context: permit.currentInputContext(owner: .localUser),
                        sequence: seq,
                        action: .tap(NormalizedPoint(u: 0.3, v: 0.7)),
                        enqueuedAtNanoseconds: clock.nowNanoseconds()
                    )
                    let res = sessionB.inputExecutor.dispatchSynchronously(intent)
                    if !res.wasDispatched {
                        staleDispatches.withLock { $0 += 1 }
                    }
                }
            }
        }

        // B 的 50 次点击全部成功，且 A 收到的全部命令代次必然单调不倒退。
        #expect(staleDispatches.withLock { $0 } == 0)
        #expect(connectionB.committedRecords.count == 50)
        #expect(connectionB.committedRecords.allSatisfy { $0.payload.session.deviceID == sessionB.deviceID })

        var maxSeenGen: UInt64 = 0
        for rec in connectionA.committedRecords {
            #expect(rec.payload.session.deviceID == sessionA.deviceID)
            #expect(rec.payload.session.generation >= maxSeenGen)
            maxSeenGen = rec.payload.session.generation
        }
    }

    @Test("人工接管撤销旧持有者并清空其排队输入后，才开放给新操作者")
    func humanTakeoverRevokesPreviousOwnerBeforeGrantingNewOwner() async {
        let clock = ManualClock()
        let (session, connection) = await makeControllableSession(name: "接管测试", clock: clock)
        let automationOwner = InputOwner(label: "测试脚本", isHumanOperator: false)
        await session.claimOwnership(automationOwner, humanTakeover: false)

        let automationCtx = session.currentPermitSnapshot.currentInputContext(owner: automationOwner)

        // 人工接管。
        await session.claimOwnership(.localUser, humanTakeover: true)

        // 旧持有者再发输入必须被拒绝（授权序号与操作者双失效）。
        let oldOwnerResult = session.inputExecutor.dispatchSynchronously(
            InputIntent(context: automationCtx, sequence: 1, action: .tap(NormalizedPoint(u: 0.5, v: 0.5)), enqueuedAtNanoseconds: 1)
        )
        #expect(!oldOwnerResult.wasDispatched)
        // 即使旧持有者拼装最新授权序号也必被 ownerMismatch 阻断。
        let forgedOwnerCtx = session.currentPermitSnapshot.currentInputContext(owner: automationOwner)
        let forgedOwnerResult = session.inputExecutor.dispatchSynchronously(
            InputIntent(context: forgedOwnerCtx, sequence: 2, action: .tap(NormalizedPoint(u: 0.5, v: 0.5)), enqueuedAtNanoseconds: 1)
        )
        #expect(forgedOwnerResult == .rejected(.ownerMismatch))
        #expect(connection.committedRecords.isEmpty)

        // 新操作者发送成功。
        let humanCtx = session.currentPermitSnapshot.currentInputContext(owner: .localUser)
        let humanResult = session.inputExecutor.dispatchSynchronously(
            InputIntent(context: humanCtx, sequence: 3, action: .tap(NormalizedPoint(u: 0.5, v: 0.5)), enqueuedAtNanoseconds: 2)
        )
        #expect(humanResult.wasDispatched)
        #expect(connection.committedRecords.count == 1)
    }

    @Test("1/2/4 秒指数退避重连，3 次失败转为手动恢复；不可恢复错误直接转手动")
    func reconnectBackoffAndImmediateManualFallback() async {
        let (session, _) = await makeControllableSession(name: "退避测试")

        let s1 = await session.invalidateSessionAndBeginReconnect(reason: "网络中断", recoverable: true)
        let s2 = await session.invalidateSessionAndBeginReconnect(reason: "网络中断", recoverable: true)
        let s3 = await session.invalidateSessionAndBeginReconnect(reason: "网络中断", recoverable: true)
        let s4 = await session.invalidateSessionAndBeginReconnect(reason: "网络中断", recoverable: true)

        #expect(s1 == .scheduled(attempt: 1, delaySeconds: 1.0, reason: "网络中断"))
        #expect(s2 == .scheduled(attempt: 2, delaySeconds: 2.0, reason: "网络中断"))
        #expect(s3 == .scheduled(attempt: 3, delaySeconds: 4.0, reason: "网络中断"))
        if case .manualRecoveryRequired = s4 {} else {
            Issue.record("第 4 次失败应转为手动恢复，实际为 \(s4)")
        }

        let (authSession, _) = await makeControllableSession(name: "未授权测试")
        let nonRecoverable = await authSession.invalidateSessionAndBeginReconnect(reason: "手机拒绝调试授权", recoverable: false)
        #expect(nonRecoverable == .manualRecoveryRequired(reason: "手机拒绝调试授权"))
    }

    @Test("ADR 0007：正在操作或未满空闲窗口时禁止降档，空闲后允许降档")
    func qualityTierDowngradeDeferredUntilIdle() async {
        let clock = ManualClock(initialNanoseconds: 10_000_000_000)
        let (session, _) = await makeControllableSession(name: "档位测试", clock: clock)
        _ = await session.requestQualityTier(.control)

        let ctx = session.currentPermitSnapshot.currentInputContext(owner: .localUser)

        // 执行一次点击后立即尝试降档，应被拒绝。
        _ = session.inputExecutor.dispatchSynchronously(
            InputIntent(context: ctx, sequence: 1, action: .tap(NormalizedPoint(u: 0.5, v: 0.5)), enqueuedAtNanoseconds: clock.nowNanoseconds())
        )
        let immediateDowngrade = await session.requestQualityTier(.overview, idleThresholdNanoseconds: 3_000_000_000)
        #expect(immediateDowngrade == false)

        // 推进假时钟超过 3 秒空闲阈值后允许降档。
        clock.advance(seconds: 3.1)
        let idleDowngrade = await session.requestQualityTier(.overview, idleThresholdNanoseconds: 3_000_000_000)
        #expect(idleDowngrade == true)
        #expect(session.currentSnapshot.qualityTier == .overview)
    }

    @Test("FLYN-004 / FLYN-005 / ADR 0009 修订：首击只选中、已选即发无漏发、总览只导航")
    func tapAndDoubleClickPolicyMatchesADR0009() {
        let id = UUID()

        // 1. 未选中设备：首击（含同一连击 clickCount>=2）只选中，绝不透传点击，也不以画面双击放大。
        #expect(InputInteractionPolicy.decide(PointerClickContext(
            deviceID: id, isSelected: false, isSoloMode: false, layoutMode: .tile,
            isViewOnly: false, isControlReady: true, clickCount: 1
        )) == .selectOnly(id))
        #expect(InputInteractionPolicy.decide(PointerClickContext(
            deviceID: id, isSelected: false, isSoloMode: false, layoutMode: .tile,
            isViewOnly: false, isControlReady: true, clickCount: 2
        )) == .selectOnly(id))

        // 2. 已选中且可控制：单击与连续快速点按（clickCount>=2）全部立即下发，无 315 ms 等待或漏发；
        //    画面外名称区仅选中不下发（放大由 Space 或显式按钮触发）。
        #expect(InputInteractionPolicy.decide(PointerClickContext(
            deviceID: id, isSelected: true, isSoloMode: false, layoutMode: .tile,
            isViewOnly: false, isControlReady: true, clickCount: 1
        )) == .forwardTapImmediately(id))
        #expect(InputInteractionPolicy.decide(PointerClickContext(
            deviceID: id, isSelected: true, isSoloMode: false, layoutMode: .tile,
            isViewOnly: false, isControlReady: true, clickCount: 2, commandKeyPressed: false
        )) == .forwardTapImmediately(id))
        #expect(InputInteractionPolicy.decide(PointerClickContext(
            deviceID: id, isSelected: true, isSoloMode: false, layoutMode: .tile,
            isViewOnly: false, isControlReady: true, clickCount: 2, clickedCaptionLabel: true
        )) == .selectOnly(id))

        // 3. 仅投屏：无论单击或连击均阻断并提示，绝不透传或双击放大。
        if case .blockAndExplain(id, _) = InputInteractionPolicy.decide(PointerClickContext(
            deviceID: id, isSelected: true, isSoloMode: false, layoutMode: .tile,
            isViewOnly: true, isControlReady: false, clickCount: 1
        )) {} else {
            Issue.record("仅投屏单击应返回 blockAndExplain")
        }
        if case .blockAndExplain(id, _) = InputInteractionPolicy.decide(PointerClickContext(
            deviceID: id, isSelected: true, isSoloMode: false, layoutMode: .tile,
            isViewOnly: true, isControlReady: false, clickCount: 2
        )) {} else {
            Issue.record("仅投屏连击应返回 blockAndExplain")
        }

        // 4. 总览模式：全程只导航，不下发点击。
        #expect(InputInteractionPolicy.decide(PointerClickContext(
            deviceID: id, isSelected: true, isSoloMode: false, layoutMode: .overview,
            isViewOnly: false, isControlReady: true, clickCount: 1
        )) == .selectOnly(id))
        #expect(InputInteractionPolicy.decide(PointerClickContext(
            deviceID: id, isSelected: true, isSoloMode: false, layoutMode: .overview,
            isViewOnly: false, isControlReady: true, clickCount: 2
        )) == .selectOnly(id))

        // 5. 单机模式：单击与连击直接交给设备。
        #expect(InputInteractionPolicy.decide(PointerClickContext(
            deviceID: id, isSelected: true, isSoloMode: true, layoutMode: .tile,
            isViewOnly: false, isControlReady: true, clickCount: 2
        )) == .forwardTapImmediately(id))
    }

    @Test("设备注册表禁止按同名合并，并支持副屏断开后按原顺序迁回主屏")
    func registryNeverMergesSameNameWithoutIdentityAndMigratesDisplays() async {
        let registry = DeviceRegistry()
        await registry.upsertDisplay(id: "display.studio", name: "Studio Display", isMain: false)

        // 两台同名且未核实身份的候选设备必须保持独立 UUID。
        let first = await registry.registerOrUpdate(
            candidate: DiscoveredDeviceCandidate(platform: .iOS, verifiedIdentity: nil, displayName: "iPhone 15", transport: .airPlay),
            preferredDisplayID: "display.studio"
        )
        let second = await registry.registerOrUpdate(
            candidate: DiscoveredDeviceCandidate(platform: .iOS, verifiedIdentity: nil, displayName: "iPhone 15", transport: .airPlay),
            preferredDisplayID: "display.studio"
        )
        #expect(first.isNew && second.isNew)
        #expect(first.record.id != second.record.id)

        // 拥有相同已核实硬件标识的设备切换 USB -> Wi-Fi 时复用同一内部 UUID。
        let token = DeviceIdentityToken(verifiedIdentifier: "VERIFIED-PIXEL-9")
        let usb = await registry.registerOrUpdate(
            candidate: DiscoveredDeviceCandidate(platform: .android, verifiedIdentity: token, displayName: "Pixel 9", transport: .usb)
        )
        let wifi = await registry.registerOrUpdate(
            candidate: DiscoveredDeviceCandidate(platform: .android, verifiedIdentity: token, displayName: "Pixel 9", transport: .wifi)
        )
        #expect(usb.record.id == wifi.record.id)
        #expect(wifi.isNew == false)
        #expect(wifi.record.transport == .wifi)

        // 断开副屏时按原顺序迁回主屏。
        let migrated = await registry.handleDisplayDisconnected(displayID: "display.studio")
        #expect(migrated == [first.record.id, second.record.id])
        let mainDevices = await registry.devices(inDisplay: DisplayGroup.mainDisplayID)
        #expect(mainDevices.map(\.id) == [usb.record.id, first.record.id, second.record.id])
    }
}

import os
