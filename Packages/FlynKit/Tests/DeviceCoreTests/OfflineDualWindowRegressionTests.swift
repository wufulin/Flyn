import CoreGraphics
import DeviceCore
import Foundation
import Testing
import os
import os

@Suite("FLYN-003 / FLYN-004 / FLYN-005 / FLYN-007 离线双窗口三路完整回归套件")
struct OfflineDualWindowRegressionTests {

    private struct DemoRig {
        let clock: ManualClock
        let gateway: OfflineZeroSideEffectGateway
        let controller: OfflineWorkspaceController
        let surfaceA: UUID
        let surfaceB: UUID
        let surfaceC: UUID
        let viewport: SurfaceViewport

        @MainActor
        func bindAndPresentAll(bindingGen: UInt64 = 1) async {
            let devA = controller.deviceA
            let devB = controller.deviceB
            let devC = controller.deviceC

            let bA = await controller.bindSurface(windowID: .main, surfaceID: surfaceA, bindingGeneration: bindingGen, deviceID: devA.id)
            let bB = await controller.bindSurface(windowID: .main, surfaceID: surfaceB, bindingGeneration: bindingGen, deviceID: devB.id)
            let bC = await controller.bindSurface(windowID: .secondary, surfaceID: surfaceC, bindingGeneration: bindingGen, deviceID: devC.id)

            clock.advance(seconds: 0.008)
            await presentCurrentFrame(for: devA.id, binding: bA)
            await presentCurrentFrame(for: devB.id, binding: bB)
            await presentCurrentFrame(for: devC.id, binding: bC)
        }

        @MainActor
        @discardableResult
        func presentCurrentFrame(for deviceID: UUID, binding: SurfaceBindingKey) async -> Bool {
            guard let dev = controller.device(withID: deviceID),
                  let frame = dev.session.currentSnapshot.latestFrame else {
                return false
            }
            clock.advance(seconds: 0.004)
            let receipt = PresentationReceipt(
                binding: binding,
                session: dev.session.currentSnapshot.session,
                frameID: frame.frameID,
                geometryID: frame.geometryID,
                generatedAtNanoseconds: frame.receivedAtNanoseconds,
                presentedAtNanoseconds: clock.nowNanoseconds()
            )
            return await controller.receivePresentationReceipt(receipt)
        }

        @MainActor
        func click(
            window: WorkspaceWindowID,
            surface: UUID,
            deviceID: UUID,
            at point: CGPoint,
            clickCount: Int = 1
        ) async -> (down: PointerEventOutcome, up: PointerEventOutcome) {
            let down = await controller.pointerDown(
                in: window,
                surfaceID: surface,
                deviceID: deviceID,
                viewPoint: point,
                viewport: viewport,
                clickCount: clickCount
            )
            let up = controller.pointerUp(
                in: window,
                surfaceID: surface,
                deviceID: deviceID,
                viewPoint: point,
                viewport: viewport
            )
            return (down, up)
        }
    }

    @MainActor
    private func makeRig() async -> DemoRig {
        let clock = ManualClock(initialNanoseconds: 10_000_000_000)
        let gateway = OfflineZeroSideEffectGateway()
        let controller = OfflineWorkspaceController(
            runtimeMode: .offlineDemo,
            sideEffectGateway: gateway,
            clock: clock
        )
        await controller.bootstrapSessions(produceInitialMetadata: true)
        return DemoRig(
            clock: clock,
            gateway: gateway,
            controller: controller,
            surfaceA: UUID(),
            surfaceB: UUID(),
            surfaceC: UUID(),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 400, height: 640))
        )
    }

    // MARK: - 1. 离线硬隔离与零副作用断言

    @Test("离线隔离断言：真机枚举、外部驱动、真实输入与真实账本回收调用均为 0")
    @MainActor
    func offlineBoundaryGuaranteesZeroRealSideEffects() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()

        #expect(rig.controller.runtimeMode == .offlineDemo)
        #expect(rig.gateway.counters.totalExecutedSideEffects == 0)

        // 显式尝试触发所有真机与外部工具入口，均应被拦截且执行计数恒为 0。
        let r1 = rig.controller.attemptRealDeviceDiscoveryGuarded()
        let r2 = rig.controller.attemptExternalDriverLaunchGuarded(toolName: "adb")
        let r3 = rig.controller.attemptExternalDriverLaunchGuarded(toolName: "scrcpy")
        let r4 = rig.controller.attemptExternalDriverLaunchGuarded(toolName: "devicectl")
        let r5 = rig.controller.attemptOrphanRecoveryGuarded()
        let r6: Result<Void, Error> = Result { try rig.gateway.requestRealDeviceInput(deviceFingerprint: "dev-fake") }
        let r7: Result<Void, Error> = Result { try rig.gateway.requestRealLedgerAccess(path: "/Users/fake/process-ledger.json") }

        if case .failure(.blockedInOfflineDemoMode) = r1 {} else { Issue.record("真机发现未被离线边界阻断") }
        if case .failure(.blockedInOfflineDemoMode) = r2 {} else { Issue.record("adb 启动未被离线边界阻断") }
        if case .failure(.blockedInOfflineDemoMode) = r3 {} else { Issue.record("scrcpy 启动未被离线边界阻断") }
        if case .failure(.blockedInOfflineDemoMode) = r4 {} else { Issue.record("devicectl 启动未被离线边界阻断") }
        if case .failure(.blockedInOfflineDemoMode) = r5 {} else { Issue.record("孤儿回收未被离线边界阻断") }
        if case .failure = r6 {} else { Issue.record("真实输入未被离线边界阻断") }
        if case .failure = r7 {} else { Issue.record("真实账本读写未被离线边界阻断") }

        let c = rig.gateway.counters
        #expect(c.executedRealDeviceDiscoveryCalls == 0)
        #expect(c.executedExternalDriverLaunchCalls == 0)
        #expect(c.executedRealDeviceInputCalls == 0)
        #expect(c.executedRealOrphanRecoveryCalls == 0)
        #expect(c.executedRealLedgerTouchCalls == 0)
        #expect(c.totalExecutedSideEffects == 0)
        #expect(c.blockedRealDeviceDiscoveryAttempts == 1)
        #expect(c.blockedExternalDriverLaunchAttempts == 3)
        #expect(c.blockedRealOrphanRecoveryAttempts == 1)
        #expect(c.blockedRealDeviceInputAttempts == 1)
        #expect(c.blockedRealLedgerTouchAttempts == 1)
    }

    // MARK: - 2. FLYN-003 / FLYN-004 完整交互序列、快捷键与只读边界

    @Test("FLYN-003 / FLYN-004 鼠标键盘完整序列：起始空目标、首击只选含拖动连击、已选即发、黑边与只读 0 发送")
    @MainActor
    func fullMuseMouseKeyboardAndReadOnlySequence() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let devC = ctrl.deviceC
        let center = CGPoint(x: 200, y: 320)

        // 1. 起始状态：主窗 A/B，副窗 C，全局输入目标必须为空！
        #expect(ctrl.globalInputTargetID == nil)
        #expect(ctrl.devices(in: .main).map(\.id) == [devA.id, devB.id])
        #expect(ctrl.devices(in: .secondary).map(\.id) == [devC.id])
        #expect(devC.isPermanentlyViewOnly == true)

        // 2. 黑边点击不选不发（400x640 视口下 590x1278 竖屏有效宽约 295.46，x=10 在左侧黑边）。
        let lb = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: CGPoint(x: 10, y: 320))
        #expect(lb.down == .ignoredLetterbox)
        #expect(ctrl.globalInputTargetID == nil)
        #expect(ctrl.deviceA.committedRecords.isEmpty)

        // 3. 首击 A（真实连击序列 down/up(1) -> down/up(2) + 拖动抬起）：整段只选中 A，绝不发送输入！
        let firstDownA = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport, clickCount: 1)
        if case .selectedOnly(devA.id, _) = firstDownA {} else { Issue.record("首击 A 应仅选中，得到 \(firstDownA)") }
        _ = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport)
        let secondClickInFirstChain = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport, clickCount: 2)
        if case .selectedOnly(devA.id, _) = secondClickInFirstChain {} else { Issue.record("首击同连击 clickCount=2 仍应仅选中，得到 \(secondClickInFirstChain)") }
        _ = ctrl.pointerDragged(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: CGPoint(x: 220, y: 360), viewport: rig.viewport)
        _ = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: CGPoint(x: 220, y: 360), viewport: rig.viewport)
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(ctrl.deviceA.committedRecords.isEmpty)

        // 4. 下一次独立点击 A 及连续快速连击（clickCount 1..5）：全部立即下发，零漏发！
        for c in 1...5 {
            let (_, up) = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center, clickCount: c)
            if case .dispatched(devA.id, .dispatched) = up {} else {
                Issue.record("已选 A 第 \(c) 次快速点按应立即下发，得到 \(up)")
            }
        }
        #expect(ctrl.deviceA.committedRecords.count == 5)
        #expect(ctrl.deviceB.committedRecords.isEmpty)

        // 5. 切到 B：首击只选中 B 且撤销 A，拖动抬起 0 发送；第二次点击 B 才 +1。
        _ = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceB, deviceID: devB.id, viewPoint: center, viewport: rig.viewport, clickCount: 1)
        _ = ctrl.pointerDragged(in: .main, surfaceID: rig.surfaceB, deviceID: devB.id, viewPoint: CGPoint(x: 230, y: 350), viewport: rig.viewport)
        _ = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceB, deviceID: devB.id, viewPoint: CGPoint(x: 230, y: 350), viewport: rig.viewport)
        #expect(ctrl.globalInputTargetID == devB.id)
        #expect(ctrl.deviceB.committedRecords.isEmpty)
        #expect(devA.session.currentSnapshot.isInputAuthorized == false)

        _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
        #expect(ctrl.deviceB.committedRecords.count == 1)

        // 6. 切到副窗并点击/拖动 C：立即撤权，回主窗不自动恢复，C 永远只读 0 发送。
        _ = await ctrl.pointerDown(in: .secondary, surfaceID: rig.surfaceC, deviceID: devC.id, viewPoint: center, viewport: rig.viewport)
        _ = ctrl.pointerDragged(in: .secondary, surfaceID: rig.surfaceC, deviceID: devC.id, viewPoint: CGPoint(x: 240, y: 360), viewport: rig.viewport)
        _ = ctrl.pointerUp(in: .secondary, surfaceID: rig.surfaceC, deviceID: devC.id, viewPoint: CGPoint(x: 240, y: 360), viewport: rig.viewport)
        #expect(ctrl.globalInputTargetID == nil)
        #expect(ctrl.deviceC.committedRecords.isEmpty)

        // 试图关闭 C 的仅投屏必须永久无效，直接绕过 UI 发给 router 也被分发层阻断。
        await devC.session.setViewOnly(false)
        #expect(devC.session.currentSnapshot.isViewOnly == true)
        let directC = ctrl.inputRouter.sendTap(to: devC.id, viewPoint: center, viewport: rig.viewport)
        if case .rejected(.viewOnlyBlocked) = directC {} else { Issue.record("C 必须在分发层阻断输入") }
        #expect(ctrl.deviceC.committedRecords.isEmpty)

        // 回到主窗：绝不自动恢复先前输入目标 B。
        await ctrl.activateWindow(.main)
        #expect(ctrl.globalInputTargetID == nil)

        // 7. 总览模式：进入即撤权，总览内点击和拖动全程只导航，0 发送。
        _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        _ = await ctrl.handleShortcut(.layoutOverview, focus: .canvas)
        #expect(ctrl.globalInputTargetID == nil)
        _ = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport)
        _ = ctrl.pointerDragged(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: CGPoint(x: 230, y: 360), viewport: rig.viewport)
        _ = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: CGPoint(x: 230, y: 360), viewport: rig.viewport)
        #expect(ctrl.deviceA.committedRecords.count == 5) // 零新增

        // Esc 还原退出总览。
        _ = await ctrl.handleShortcut(.escapeRestore, focus: .canvas)
        #expect(ctrl.windowState(for: .main).layoutMode == .tile)

        // 8. 快捷键限活动窗 + Space/Esc 独立缩放 + 焦点按钮/文本/弹层优先。
        await ctrl.activateWindow(.secondary)
        #expect(await ctrl.handleShortcut(.toggleSolo, focus: .canvas) == .handled(windowID: .secondary))
        #expect(ctrl.windowState(for: .secondary).isSoloMode == true)
        #expect(ctrl.windowState(for: .main).isSoloMode == false)
        #expect(await ctrl.handleShortcut(.escapeRestore, focus: .canvas) == .handled(windowID: .secondary))
        #expect(ctrl.windowState(for: .secondary).isSoloMode == false)

        // 焦点优先断言：文本输入、弹层、焦点按钮均阻止画布劫持快捷键。
        #expect(await ctrl.handleShortcut(.toggleSolo, focus: ShortcutFocusState(isTextInputFocused: true)) == .ignoredForFocusedControl)
        #expect(await ctrl.handleShortcut(.escapeRestore, focus: ShortcutFocusState(isModalOrPopoverPresented: true)) == .ignoredForFocusedControl)
        #expect(await ctrl.handleShortcut(.toggleSolo, focus: ShortcutFocusState(isButtonOrControlFocused: true)) == .ignoredForFocusedControl)
        #expect(await ctrl.handleShortcut(.selectNext, focus: ShortcutFocusState(isButtonOrControlFocused: true)) == .ignoredForFocusedControl)

        // 9. 应用失焦立即撤权，恢复焦点不自动恢复。
        await ctrl.activateWindow(.main)
        _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        await ctrl.setApplicationActive(false)
        #expect(ctrl.globalInputTargetID == nil)
        await ctrl.setApplicationActive(true)
        #expect(ctrl.globalInputTargetID == nil)

        // 10. Option 视频坐标检查。
        ctrl.isOptionPressed = true
        ctrl.updatePrecisionHover(on: devA.id, viewPoint: center, viewport: rig.viewport)
        #expect(ctrl.activeInspection != nil)
        ctrl.isOptionPressed = false
    }

    // MARK: - 3. FLYN-005 Rune 串行临界区与预检屏障双交错（各 10 轮）

    @Test("FLYN-005 屏障交错 10 轮：先撤权生效再放行实际收包 0，先收包后撤权恰 1 且后续 0，旧授权序号不可复用")
    @MainActor
    func flny005CriticalSectionBarrierInterleavingsTenRounds() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let bindingA = try #require(rig.controller.currentSurfaceBinding(for: devA.id))
        var seenAuthSequences: Set<UInt64> = []

        // 交错场景 1（10 轮）：预检通过 -> 在进临界区前设屏障（不持锁） -> 另一线程撤权生效 -> 放行 -> 回放收包端实际增量必为 0。
        for round in 1...10 {
            let preGrant = devA.session.currentPermitSnapshot
            let authSeq = try #require(await devA.session.grantInputAuthorization(
                owner: .localUser,
                expectedSession: preGrant.session,
                expectedConnectionEpoch: preGrant.connectionEpoch,
                expectedAuthorizationSequence: preGrant.authorizationSequence
            ))
            #expect(seenAuthSequences.insert(authSeq).inserted, "授权序号必须严格单调不可复用")

            let snap = devA.session.currentSnapshot
            let geo = try #require(snap.latestFrame?.geometryID)
            let beforeCount = ctrl.deviceA.committedRecords.count

            let enteredBarrier = DispatchSemaphore(value: 0)
            let releaseBarrier = DispatchSemaphore(value: 0)
            devA.session.inputExecutor.setBeforeCriticalSectionCheckHook { _ in
                enteredBarrier.signal()
                _ = releaseBarrier.wait(timeout: .now() + 2.0)
            }

            let intent = InputIntent(
                intentID: UUID(),
                context: InputContext(
                    deviceID: devA.id,
                    stateMachineInstanceID: devA.session.permitStateMachine.instanceID,
                    session: snap.session,
                    connectionEpoch: snap.connectionEpoch,
                    authorizationSequence: authSeq,
                    geometryID: geo,
                    owner: .localUser,
                    binding: bindingA
                ),
                gestureID: nil,
                sequence: UInt64(round),
                action: .tap(NormalizedPoint(u: 0.5, v: 0.5)),
                enqueuedAtNanoseconds: rig.clock.nowNanoseconds()
            )

            let sendTask = Task.detached {
                devA.session.inputExecutor.dispatchSynchronously(intent)
            }

            // 等待发送线程通过预检并停在临界区入口屏障（在独立线程等待，不阻塞 Swift 并发协作线程池）。
            let barrierReached = await Self.waitForSemaphore(enteredBarrier, timeoutSeconds: 2.0)
            #expect(barrierReached)

            // 撤权在屏障期间完成并生效！
            let revokedSeq = devA.session.revokeAuthorizationSynchronously(endActiveGestureIfTrusted: false)
            #expect(seenAuthSequences.insert(revokedSeq).inserted)

            // 放行发送线程进入临界区做最终校验。
            releaseBarrier.signal()
            let result = await sendTask.value
            devA.session.inputExecutor.setBeforeCriticalSectionCheckHook(nil)

            if case .rejected(.permitTokenRevokedOrUnknown) = result {} else {
                Issue.record("第 \(round) 轮撤权先于消费临界区生效，已签发一次性令牌必须被主动销毁拒绝，实际得到 \(result)")
            }
            // 以真实回放收包端为唯一断言依据！
            #expect(ctrl.deviceA.committedRecords.count == beforeCount)
        }

        // 交错场景 2（10 轮真正并发屏障）：并发发送线程先在临界区完成首笔收包（增量恰 1）-> 通知并发撤权线程立即撤权 ->
        // 撤权落地后放行并发发送线程继续发送同旧授权后续请求 -> 增量必为 0，且逐笔校验收包序号！
        for round in 1...10 {
            let preGrant = devA.session.currentPermitSnapshot
            let authSeq = try #require(await devA.session.grantInputAuthorization(
                owner: .localUser,
                expectedSession: preGrant.session,
                expectedConnectionEpoch: preGrant.connectionEpoch,
                expectedAuthorizationSequence: preGrant.authorizationSequence
            ))
            #expect(seenAuthSequences.insert(authSeq).inserted)

            let snap = devA.session.currentSnapshot
            let geo = try #require(snap.latestFrame?.geometryID)
            let beforeCount = ctrl.deviceA.committedRecords.count
            let firstSeq = UInt64(100 + round * 2)
            let secondSeq = UInt64(100 + round * 2 + 1)

            let ctx = InputContext(
                deviceID: devA.id,
                stateMachineInstanceID: devA.session.permitStateMachine.instanceID,
                session: snap.session,
                connectionEpoch: snap.connectionEpoch,
                authorizationSequence: authSeq,
                geometryID: geo,
                owner: .localUser,
                binding: bindingA
            )
            let firstIntent = InputIntent(
                intentID: UUID(),
                context: ctx,
                gestureID: nil,
                sequence: firstSeq,
                action: .tap(NormalizedPoint(u: 0.5, v: 0.5)),
                enqueuedAtNanoseconds: rig.clock.nowNanoseconds()
            )
            let secondIntent = InputIntent(
                intentID: UUID(),
                context: ctx,
                gestureID: nil,
                sequence: secondSeq,
                action: .tap(NormalizedPoint(u: 0.5, v: 0.5)),
                enqueuedAtNanoseconds: rig.clock.nowNanoseconds()
            )

            let (firstResult, secondResult, revokedSeq) = await Self.runConcurrentFirstThenRevoke(
                session: devA.session,
                firstIntent: firstIntent,
                secondIntent: secondIntent
            )
            #expect(seenAuthSequences.insert(revokedSeq).inserted)
            #expect(firstResult.wasDispatched)
            if case .rejected(.unauthorizedOrRevoked) = secondResult {} else {
                Issue.record("撤权后复用旧授权应拒绝，实际得到 \(secondResult)")
            }
            #expect(ctrl.deviceA.committedRecords.count == beforeCount + 1)
            #expect(ctrl.deviceA.committedRecords.last?.payload.sequence == firstSeq)
        }
    }

    @Test("FLYN-005 正常同几何进帧不取消进行中手势")
    @MainActor
    func normalSameGeometryFrameProgressionDoesNotCancelActiveGesture() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let bindingA = try #require(ctrl.currentSurfaceBinding(for: devA.id))

        // 首击选中 A。
        _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: CGPoint(x: 200, y: 260))
        #expect(ctrl.deviceA.committedRecords.isEmpty)

        // 开始拖动 A。
        let down = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: CGPoint(x: 200, y: 260), viewport: rig.viewport)
        if case .armedForInput = down {} else { Issue.record("预期进入 armedForInput") }
        _ = ctrl.pointerDragged(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: CGPoint(x: 200, y: 310), viewport: rig.viewport)

        // 手势进行中：持续推进 5 帧同几何新帧并真实呈现，手势绝不能被取消。
        for _ in 1...5 {
            let newFrame = await ctrl.ingestGeneratedFrame(for: devA.id)
            #expect(newFrame?.presentedAtNanoseconds == nil)
            #expect(await rig.presentCurrentFrame(for: devA.id, binding: bindingA))
        }

        _ = ctrl.pointerDragged(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: CGPoint(x: 200, y: 360), viewport: rig.viewport)
        let up = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: CGPoint(x: 200, y: 400), viewport: rig.viewport)
        if case .dispatched(devA.id, .dispatched) = up {} else {
            Issue.record("同几何进帧后手势应正常抬起完成，得到 \(up)")
        }

        // 回放收包端收到 touchDown + touchMove + touchMove + touchUp，无 touchCancel。
        let actions = ctrl.deviceA.committedRecords.map(\.payload.action)
        #expect(actions.count == 4)
        #expect(!actions.contains(.touchCancel))
        if case .touchDown = actions[0] {} else { Issue.record("首条应为 touchDown") }
        if case .touchUp = actions[3] {} else { Issue.record("末条应为 touchUp") }
    }

    // MARK: - 4. FLYN-005 延迟 B 呈现 + 旧 A / 异窗 B 回执 + 按住跨过首帧再抬起（10 轮）

    @Test("FLYN-005 延迟 B 呈现 10 轮：拒绝旧 A / 异窗 B / 倒退回执，按住跨首帧抬起 0，呈现后须重选再点击仅 B +1")
    @MainActor
    func delayedBPresentationForeignReceiptsAndHoldAcrossFirstFrameTenRounds() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll(bindingGen: 1)
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let center = CGPoint(x: 200, y: 320)

        for round in UInt64(2)...11 {
            let beforeA = ctrl.deviceA.committedRecords.count
            let beforeB = ctrl.deviceB.committedRecords.count
            let beforeC = ctrl.deviceC.committedRecords.count

            // 1. 重绑 B（清空旧呈现凭据，延迟新帧呈现）。
            let bindingB = await ctrl.bindSurface(windowID: .main, surfaceID: rig.surfaceB, bindingGeneration: round, deviceID: devB.id)
            let frameB = try #require(await ctrl.ingestGeneratedFrame(for: devB.id))
            #expect(frameB.presentedAtNanoseconds == nil, "帧生成时严禁伪造 presentedAt")
            #expect(devB.session.currentSnapshot.hasValidPresentationForCurrentSession == false)

            // 2. 注入旧 A 回执、异窗 B 回执、旧绑定代次 B 回执与非法 0 时间回执：全部拒绝！
            rig.clock.advance(seconds: 0.005)
            let staleAReceipt = PresentationReceipt(
                binding: SurfaceBindingKey(windowID: WorkspaceWindowID.main.rawValue, surfaceID: rig.surfaceA, bindingGeneration: 1, deviceID: devA.id),
                session: devA.session.currentSnapshot.session,
                frameID: 1,
                geometryID: devA.session.currentSnapshot.latestFrame?.geometryID ?? 1,
                generatedAtNanoseconds: 1,
                presentedAtNanoseconds: 2
            )
            let foreignWindowBReceipt = PresentationReceipt(
                binding: SurfaceBindingKey(windowID: WorkspaceWindowID.secondary.rawValue, surfaceID: rig.surfaceB, bindingGeneration: round, deviceID: devB.id),
                session: devB.session.currentSnapshot.session,
                frameID: frameB.frameID,
                geometryID: frameB.geometryID,
                generatedAtNanoseconds: frameB.receivedAtNanoseconds,
                presentedAtNanoseconds: rig.clock.nowNanoseconds()
            )
            let oldBindingGenBReceipt = PresentationReceipt(
                binding: SurfaceBindingKey(windowID: WorkspaceWindowID.main.rawValue, surfaceID: rig.surfaceB, bindingGeneration: round - 1, deviceID: devB.id),
                session: devB.session.currentSnapshot.session,
                frameID: frameB.frameID,
                geometryID: frameB.geometryID,
                generatedAtNanoseconds: frameB.receivedAtNanoseconds,
                presentedAtNanoseconds: rig.clock.nowNanoseconds()
            )
            let fakeZeroTimeReceipt = PresentationReceipt(
                binding: bindingB,
                session: devB.session.currentSnapshot.session,
                frameID: frameB.frameID,
                geometryID: frameB.geometryID,
                generatedAtNanoseconds: frameB.receivedAtNanoseconds,
                presentedAtNanoseconds: 0
            )
            #expect(await ctrl.receivePresentationReceipt(staleAReceipt) == false)
            #expect(await ctrl.receivePresentationReceipt(foreignWindowBReceipt) == false)
            #expect(await ctrl.receivePresentationReceipt(oldBindingGenBReceipt) == false)
            #expect(await ctrl.receivePresentationReceipt(fakeZeroTimeReceipt) == false)
            #expect(devB.session.currentSnapshot.hasValidPresentationForCurrentSession == false)

            // 3. 在 B 首帧呈现前按下并按住，跨过 B 真实首帧呈现再抬起 -> 实际收包必为 0！
            let downBeforePresent = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceB, deviceID: devB.id, viewPoint: center, viewport: rig.viewport)
            if case .blockedNotReady(devB.id, _) = downBeforePresent {} else {
                Issue.record("第 \(round) 轮 B 呈现前按下应被阻断，得到 \(downBeforePresent)")
            }

            // 按住期间，本窗本画布本次绑定的真实首帧回执到达。
            #expect(await rig.presentCurrentFrame(for: devB.id, binding: bindingB) == true)
            #expect(devB.session.currentSnapshot.hasValidPresentationForCurrentSession == true)

            // 倒退帧回执必须被拒绝。
            let regressiveFrameReceipt = PresentationReceipt(
                binding: bindingB,
                session: devB.session.currentSnapshot.session,
                frameID: frameB.frameID > 1 ? frameB.frameID - 1 : 0,
                geometryID: frameB.geometryID,
                generatedAtNanoseconds: frameB.receivedAtNanoseconds,
                presentedAtNanoseconds: rig.clock.nowNanoseconds() + 100
            )
            if frameB.frameID > 1 {
                #expect(await ctrl.receivePresentationReceipt(regressiveFrameReceipt) == false)
            }

            // 此时抬起先前按住的手指：严禁触发选中或发送！
            let upAfterPresent = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceB, deviceID: devB.id, viewPoint: center, viewport: rig.viewport)
            if case .blockedNotReady(devB.id, _) = upAfterPresent {} else {
                Issue.record("按住跨过首帧再抬起应维持阻断，得到 \(upAfterPresent)")
            }
            #expect(ctrl.deviceB.committedRecords.count == beforeB)
            #expect(ctrl.globalInputTargetID != devB.id)

            // 4. 呈现后须重新显式首击选中 B（仍 0 发送），再下一次独立点击 -> 仅 B +1！
            _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
            #expect(ctrl.globalInputTargetID == devB.id)
            #expect(ctrl.deviceB.committedRecords.count == beforeB)

            _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
            #expect(ctrl.deviceB.committedRecords.count == beforeB + 1)
            #expect(ctrl.deviceA.committedRecords.count == beforeA)
            #expect(ctrl.deviceC.committedRecords.count == beforeC)
        }
    }

    // MARK: - 5. 异常与恢复各 ≥10 轮（B 掉线重连、旋转、关副窗重开）

    @Test("B 模拟掉线与恢复 10 轮：仅冻结 B 且代次递增、保持累计计数、空档与旧代次 0 发送、A 零中断")
    @MainActor
    func bDisconnectAndRecoverTenRoundsPreservesAAndCumulativeCounts() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let bindingB = try #require(ctrl.currentSurfaceBinding(for: devB.id))
        let center = CGPoint(x: 200, y: 320)

        let initialAGen = devA.session.currentSnapshot.session.generation

        for round in 1...10 {
            let prevBGen = devB.session.currentSnapshot.session.generation
            let prevBCount = ctrl.deviceB.committedRecords.count
            let prevACount = ctrl.deviceA.committedRecords.count
            let oldBKey = devB.session.currentSnapshot.session
            let oldBGeo = devB.session.currentSnapshot.latestFrame?.geometryID ?? 1

            // 模拟 B 掉线。
            await ctrl.simulateDisconnect(deviceID: devB.id, reason: "第 \(round) 轮模拟掉线")
            #expect(devB.session.currentSnapshot.session.generation == prevBGen + 1)
            #expect(devA.session.currentSnapshot.session.generation == initialAGen)

            // 掉线空档期内两次点击 B + 直接发送旧代次意图：必须全部 0 发送且不排队补发。
            _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
            _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
            let staleDirect = devB.session.inputExecutor.dispatchSynchronously(
                InputIntent(
                    intentID: UUID(),
                    context: InputContext(
                        deviceID: devB.id,
                        stateMachineInstanceID: devB.session.permitStateMachine.instanceID,
                        session: oldBKey,
                        connectionEpoch: devB.session.currentSnapshot.connectionEpoch,
                        authorizationSequence: devB.session.currentSnapshot.authorizationSequence,
                        geometryID: oldBGeo,
                        owner: .localUser,
                        binding: bindingB
                    ),
                    gestureID: nil,
                    sequence: UInt64(round),
                    action: .tap(NormalizedPoint(u: 0.5, v: 0.5)),
                    enqueuedAtNanoseconds: rig.clock.nowNanoseconds()
                )
            )
            #expect(!staleDirect.wasDispatched)
            #expect(ctrl.deviceB.committedRecords.count == prevBCount)

            // B 掉线期间 A 完全不受中断：切回 A 并独立点击 -> A 计数 +1。
            if ctrl.globalInputTargetID != devA.id {
                _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
            }
            _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
            #expect(ctrl.deviceA.committedRecords.count == prevACount + 1)
            #expect(devA.session.currentSnapshot.session.generation == initialAGen)

            // 恢复 B：新帧呈现前点击仍为 0；真实呈现匹配新帧后不自动恢复输入权，重选再点击 -> B 累计计数 +1。
            _ = await ctrl.simulateRecover(deviceID: devB.id, produceMetadataFrame: true)
            _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
            #expect(ctrl.deviceB.committedRecords.count == prevBCount)

            #expect(await rig.presentCurrentFrame(for: devB.id, binding: bindingB) == true)
            // 未重选前旧代次仍拒绝。
            #expect(ctrl.globalInputTargetID != devB.id)
            _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center) // 重选 B
            #expect(ctrl.deviceB.committedRecords.count == prevBCount)
            _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center) // 独立点击 B
            #expect(ctrl.deviceB.committedRecords.count == prevBCount + 1)
        }

        // 10 轮结束后：A/B 累计计数完整保留，A 代次始终未重建。
        #expect(ctrl.deviceA.committedRecords.count == 10)
        #expect(ctrl.deviceB.committedRecords.count == 10)
        #expect(devA.session.currentSnapshot.session.generation == initialAGen)
    }

    @Test("旋转 10 轮：每次旋转清呈现凭据并递增几何版本，呈现前 0 发送，呈现后仅响应新操作")
    @MainActor
    func rotationTenRoundsClearsPresentationAndRequiresFreshPresentedFrame() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let bindingA = try #require(ctrl.currentSurfaceBinding(for: devA.id))
        let center = CGPoint(x: 200, y: 320)

        _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)

        for round in 1...10 {
            let prevGeo = devA.session.currentSnapshot.latestFrame?.geometryID ?? 0
            let prevCount = ctrl.deviceA.committedRecords.count

            let rotatedFrame = try #require(await ctrl.rotateDevice(devA.id))
            #expect(rotatedFrame.geometryID == prevGeo + 1)
            #expect(devA.session.currentSnapshot.hasValidPresentationForCurrentSession == false)

            // 旋转后未呈现新帧前点击 -> 0 发送。
            _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
            #expect(ctrl.deviceA.committedRecords.count == prevCount)

            // 新几何帧真实呈现后 -> 新点击生效 (+1)。
            #expect(await rig.presentCurrentFrame(for: devA.id, binding: bindingA) == true)
            _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
            #expect(ctrl.deviceA.committedRecords.count == prevCount + 1)
            #expect(ctrl.deviceA.committedRecords.last?.payload.geometryID == rotatedFrame.geometryID, "第 \(round) 轮应使用新几何版本")
        }
    }

    @Test("关闭与重开副窗口 10 轮：C 只读归主窗末并显式移回同一 C，A/B 会话与计数绝不重置")
    @MainActor
    func secondaryWindowCloseAndReopenTenRoundsPreservesABAndReadOnlyC() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let originalCID = ctrl.deviceC.id
        let center = CGPoint(x: 200, y: 320)

        // 先给 A、B 各自建立初始计数。
        _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
        _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
        let genA = devA.session.currentSnapshot.session.generation
        let genB = devB.session.currentSnapshot.session.generation
        #expect(ctrl.deviceA.committedRecords.count == 1)
        #expect(ctrl.deviceB.committedRecords.count == 1)

        var cBindingGen: UInt64 = 10
        for _ in 1...10 {
            let countABefore = ctrl.deviceA.committedRecords.count
            let countBBefore = ctrl.deviceB.committedRecords.count

            // 1. 关闭副窗口：C 保持只读迁至主窗末尾。
            await ctrl.closeSecondaryWindow()
            #expect(ctrl.windowState(for: .secondary).isOpen == false)
            #expect(ctrl.devices(in: .secondary).isEmpty)
            let mainIDs = ctrl.devices(in: .main).map(\.id)
            #expect(mainIDs == [devA.id, devB.id, originalCID])
            #expect(ctrl.deviceC.isPermanentlyViewOnly == true)
            #expect(ctrl.deviceC.session.currentSnapshot.isViewOnly == true)

            // 主窗中的 C 点击依然阻断，0 发送。
            cBindingGen += 1
            let mainCBinding = await ctrl.bindSurface(windowID: .main, surfaceID: rig.surfaceC, bindingGeneration: cBindingGen, deviceID: originalCID)
            _ = await rig.presentCurrentFrame(for: originalCID, binding: mainCBinding)
            _ = await rig.click(window: .main, surface: rig.surfaceC, deviceID: originalCID, at: center)
            #expect(ctrl.deviceC.committedRecords.isEmpty)

            // 2. 重开副窗口：显式将同一设备 C 移回副窗口。
            await ctrl.reopenSecondaryWindow()
            #expect(ctrl.windowState(for: .secondary).isOpen == true)
            #expect(ctrl.devices(in: .secondary).map(\.id) == [originalCID])
            #expect(ctrl.devices(in: .main).map(\.id) == [devA.id, devB.id])
            #expect(ctrl.deviceC.id == originalCID)
            #expect(ctrl.deviceC.session.currentSnapshot.isViewOnly == true)

            // A/B 实例、代次与累计计数完全未被重置，且仍可继续计数。
            #expect(ctrl.deviceA.id == devA.id)
            #expect(ctrl.deviceB.id == devB.id)
            #expect(devA.session.currentSnapshot.session.generation == genA)
            #expect(devB.session.currentSnapshot.session.generation == genB)
            #expect(ctrl.deviceA.committedRecords.count == countABefore)
            #expect(ctrl.deviceB.committedRecords.count == countBBefore)

            _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
            _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
            #expect(ctrl.deviceA.committedRecords.count == countABefore + 1)
        }

        #expect(ctrl.deviceA.committedRecords.count == 11)
        #expect(ctrl.deviceB.committedRecords.count == 1)
        #expect(ctrl.deviceC.committedRecords.isEmpty)
    }

    // MARK: - 6. 目标归属与精度（每路 ≥100 次有效点按 + ≥100 轮跨窗切换 + 横竖 5×5 网格与黑边）

    @Test("目标归属审计：每路可控 ≥100 次点按 + 100 轮跨窗切换，错发、漏发、重复与只读误发均为 0")
    @MainActor
    func hundredTapsPerControllableDeviceAndHundredCrossWindowSwitches() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let devC = ctrl.deviceC
        let center = CGPoint(x: 200, y: 320)

        for round in 1...100 {
            // 1. 切到主窗选 A 并点按 1 次。
            await ctrl.activateWindow(.main)
            _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
            _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)

            // 2. 切到副窗点 C（只读 0 发且撤权）。
            _ = await rig.click(window: .secondary, surface: rig.surfaceC, deviceID: devC.id, at: center)
            #expect(ctrl.globalInputTargetID == nil)

            // 3. 切回主窗选 B 并点按 1 次。
            _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
            _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)

            #expect(ctrl.deviceA.committedRecords.count == round)
            #expect(ctrl.deviceB.committedRecords.count == round)
            #expect(ctrl.deviceC.committedRecords.isEmpty)
        }

        // 逐条核对真实回放收包端与回显归属：错发、漏发、重复、只读误发均为 0。
        let cmdsA = ctrl.deviceA.committedRecords.map(\.payload)
        let cmdsB = ctrl.deviceB.committedRecords.map(\.payload)
        #expect(cmdsA.count == 100)
        #expect(cmdsB.count == 100)
        #expect(ctrl.deviceC.committedRecords.isEmpty)
        #expect(cmdsA.allSatisfy { $0.session.deviceID == devA.id })
        #expect(cmdsB.allSatisfy { $0.session.deviceID == devB.id })
        #expect(Set(cmdsA.map(\.sequence)).count == 100)
        #expect(Set(cmdsB.map(\.sequence)).count == 100)
        #expect(Set(cmdsA.map(\.sequence)).isDisjoint(with: Set(cmdsB.map(\.sequence))))
    }

    @Test("点击精度与留白：横竖屏各 5×5 网格、四角映射误差 ≤1 视频像素，黑边发送 0")
    func fiveByFiveGridCornersAndLetterboxPortraitAndLandscape() throws {
        let deviceID = UUID()
        let orientations: [VideoOrientation] = [.portrait0, .landscape90, .landscape270]
        let sizes = [PixelSize(width: 590, height: 1278), PixelSize(width: 640, height: 1428)]
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 500, height: 500), isTopLeftOrigin: true)

        for size in sizes {
            for orientation in orientations {
                let frame = FrameSnapshot(
                    session: SessionKey(deviceID: deviceID, generation: 1),
                    frameID: 1,
                    geometryID: 1,
                    sourceSize: size,
                    orientation: orientation,
                    activeCrop: .full,
                    receivedAtNanoseconds: 1_000
                )
                let rect = try #require(CoordinateMapper.fittedContentRect(in: viewport.boundsSize, frame: frame))

                // 5×5 网格（含内部均匀采样点）。
                for gx in 0..<5 {
                    for gy in 0..<5 {
                        let u = (Double(gx) + 0.5) / 5.0
                        let v = (Double(gy) + 0.5) / 5.0
                        let pt = CGPoint(x: rect.minX + CGFloat(u) * rect.width, y: rect.minY + CGFloat(v) * rect.height)
                        let mapped = try CoordinateMapper.map(viewPoint: pt, viewport: viewport, frame: frame).get()
                        let expectedProto = try #require(CoordinateMapper.mapDisplayToProtocol(displayPoint: NormalizedPoint(u: u, v: v), orientation: orientation, activeCrop: .full))
                        let expectedX = Int(floor(expectedProto.u * Double(size.width)))
                        let expectedY = Int(floor(expectedProto.v * Double(size.height)))
                        #expect(abs(mapped.videoPixel.x - expectedX) <= 1)
                        #expect(abs(mapped.videoPixel.y - expectedY) <= 1)
                    }
                }

                // 四角（微内缩避免精确命中上界 1.0）。
                let eps: CGFloat = 0.01
                let corners = [
                    CGPoint(x: rect.minX + eps, y: rect.minY + eps),
                    CGPoint(x: rect.maxX - eps, y: rect.minY + eps),
                    CGPoint(x: rect.minX + eps, y: rect.maxY - eps),
                    CGPoint(x: rect.maxX - eps, y: rect.maxY - eps)
                ]
                for corner in corners {
                    let mapped = try CoordinateMapper.map(viewPoint: corner, viewport: viewport, frame: frame).get()
                    #expect(mapped.videoPixel.x >= 0 && mapped.videoPixel.x < size.width)
                    #expect(mapped.videoPixel.y >= 0 && mapped.videoPixel.y < size.height)
                }

                // 黑边留白点必须全部返回 .outOfBounds。
                let letterboxPoints = [
                    CGPoint(x: rect.minX - 1.0, y: rect.midY),
                    CGPoint(x: rect.maxX + 1.0, y: rect.midY),
                    CGPoint(x: rect.midX, y: rect.minY - 1.0),
                    CGPoint(x: rect.midX, y: rect.maxY + 1.0),
                    CGPoint(x: rect.maxX, y: rect.midY),
                    CGPoint(x: rect.midX, y: rect.maxY)
                ]
                for lb in letterboxPoints {
                    #expect(CoordinateMapper.map(viewPoint: lb, viewport: viewport, frame: frame) == .failure(.outOfBounds))
                }
            }
        }
    }

    // MARK: - 7. 三档窗口尺寸、零位移名称区与脱敏日志审计

    @Test("无头布局模型契约（不替代实窗目视验收）：三档主窗与副窗尺寸无裁切重叠，名称显隐视频画面位移严格为 0 pt")
    func layoutMetricsAcrossThreeMainSizesAndSecondaryMinimumWithZeroCaptionShift() {
        let a = UUID()
        let b = UUID()
        let c = UUID()

        let mainSizes = [
            WorkspaceLayoutMetrics.mainMinimumSize,  // 960×620
            WorkspaceLayoutMetrics.mainStandardSize, // 1280×800
            WorkspaceLayoutMetrics.mainLargeSize     // 1440×900
        ]
        let mainDevices: [(UUID, Double)] = [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0)]

        for size in mainSizes {
            for collapsed in [false, true] {
                let hidden = WorkspaceLayoutMetrics.computeLayout(
                    windowSize: size,
                    showsConsole: true,
                    isConsoleCollapsed: collapsed,
                    devices: mainDevices,
                    captionsVisible: false
                )
                let shown = WorkspaceLayoutMetrics.computeLayout(
                    windowSize: size,
                    showsConsole: true,
                    isConsoleCollapsed: collapsed,
                    devices: mainDevices,
                    captionsVisible: true
                )

                #expect(hidden.tiles.count == 2)
                let bounds = CGRect(origin: .zero, size: size)

                for i in 0..<2 {
                    // 名称显隐位移严格为 0 pt。
                    #expect(hidden.tiles[i].videoRect == shown.tiles[i].videoRect)
                    // 无裁切。
                    #expect(bounds.contains(hidden.tiles[i].tileRect))
                    #expect(hidden.tiles[i].videoRect.width > 80 && hidden.tiles[i].videoRect.height > 150)
                    // 与控制台无重叠。
                    if let consoleRect = hidden.consoleRect {
                        #expect(bounds.contains(consoleRect))
                        #expect(!hidden.tiles[i].tileRect.intersects(consoleRect))
                    }
                }
                // 两台设备卡片之间无重叠。
                #expect(!hidden.tiles[0].tileRect.intersects(hidden.tiles[1].tileRect))
            }
        }

        // 副窗最小 720×540 pt：无裁切重叠且名称显隐位移为 0 pt。
        let secHidden = WorkspaceLayoutMetrics.computeLayout(
            windowSize: WorkspaceLayoutMetrics.secondaryMinimumSize,
            showsConsole: false,
            isConsoleCollapsed: true,
            devices: [(c, 540.0 / 960.0)],
            captionsVisible: false
        )
        let secShown = WorkspaceLayoutMetrics.computeLayout(
            windowSize: WorkspaceLayoutMetrics.secondaryMinimumSize,
            showsConsole: false,
            isConsoleCollapsed: true,
            devices: [(c, 540.0 / 960.0)],
            captionsVisible: true
        )
        #expect(secHidden.tiles.count == 1)
        #expect(secHidden.tiles[0].videoRect == secShown.tiles[0].videoRect)
        #expect(CGRect(origin: .zero, size: WorkspaceLayoutMetrics.secondaryMinimumSize).contains(secHidden.tiles[0].tileRect))
    }

    @Test("时间线日志记录手势与会话代次且不包含私人画面或敏感标识")
    @MainActor
    func timelineLogsGesturesAndGenerationsWithoutPrivateData() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let center = CGPoint(x: 200, y: 320)

        _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: ctrl.deviceA.id, at: center)
        _ = await rig.click(window: .main, surface: rig.surfaceA, deviceID: ctrl.deviceA.id, at: center)
        await ctrl.simulateDisconnect(deviceID: ctrl.deviceB.id)

        let events = ctrl.timeline.events()
        #expect(!events.isEmpty)
        #expect(events.contains { $0.category == "Gesture" && $0.sessionGeneration != nil })
        #expect(events.contains { $0.category == "FaultInjection" && $0.sessionGeneration == 2 })
        // 确保不含任何原始硬件标识或画面像素数据。
        for event in events {
            #expect(!event.message.contains("OFFLINE-WM-A"))
            #expect(!event.message.contains("pixelBuffer"))
            #expect(!event.message.contains("CVPixelBuffer"))
        }
    }

    private static func runConcurrentFirstThenRevoke(
        session: DeviceSession,
        firstIntent: InputIntent,
        secondIntent: InputIntent
    ) async -> (InputDispatchResult, InputDispatchResult, UInt64) {
        await withCheckedContinuation { continuation in
            let firstDispatched = DispatchSemaphore(value: 0)
            let revokeCompleted = DispatchSemaphore(value: 0)
            let group = DispatchGroup()
            let resultsLock = OSAllocatedUnfairLock<(InputDispatchResult?, InputDispatchResult?, UInt64?)>(
                initialState: (nil, nil, nil)
            )

            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                let firstResult = session.inputExecutor.dispatchSynchronously(firstIntent)
                firstDispatched.signal()
                _ = revokeCompleted.wait(timeout: .now() + 2.0)
                let secondResult = session.inputExecutor.dispatchSynchronously(secondIntent)
                resultsLock.withLock { state in
                    state.0 = firstResult
                    state.1 = secondResult
                }
                group.leave()
            }

            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                _ = firstDispatched.wait(timeout: .now() + 2.0)
                let seq = session.revokeAuthorizationSynchronously(endActiveGestureIfTrusted: false)
                revokeCompleted.signal()
                resultsLock.withLock { state in
                    state.2 = seq
                }
                group.leave()
            }

            group.notify(queue: DispatchQueue.global(qos: .userInteractive)) {
                let tuple = resultsLock.withLock { ($0.0!, $0.1!, $0.2!) }
                continuation.resume(returning: tuple)
            }
        }
    }

    @Test("PR #36 P2-2 回归：拖动中途掉线退役污染连接，恢复换新连接后新点击精确写入新连接并更新回显与色相")
    @MainActor
    func midDragDisconnectThenRecoverSwapsReplayConnectionAndEchoesNewTaps() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devB = ctrl.deviceB
        let bindingB = try #require(ctrl.currentSurfaceBinding(for: devB.id))
        let initialConnection = devB.controlConnection
        let center = CGPoint(x: 200, y: 320)

        // 选中 B 并开启一次拖动（按下并拖动但未抬起）。
        await ctrl.activateWindow(.main)
        _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
        #expect(ctrl.globalInputTargetID == devB.id)

        _ = await ctrl.pointerDown(
            in: .main,
            surfaceID: rig.surfaceB,
            deviceID: devB.id,
            viewPoint: center,
            viewport: rig.viewport
        )
        _ = ctrl.pointerDragged(
            in: .main,
            surfaceID: rig.surfaceB,
            deviceID: devB.id,
            viewPoint: CGPoint(x: 215, y: 340),
            viewport: rig.viewport
        )
        #expect(initialConnection.committedRecords.count >= 1)

        // 拖动中途模拟掉线：未闭合手势使旧连接被污染关闭。
        await ctrl.simulateDisconnect(deviceID: devB.id)
        #expect(initialConnection.isOpen == false)
        let archivedCountAtDisconnect = initialConnection.committedRecords.count

        // 恢复流：归档旧连接并挂载全新不可重绑定 ReplayControlConnection，真实呈现新代次首帧解锁输入。
        _ = try #require(await ctrl.simulateRecover(deviceID: devB.id, produceMetadataFrame: true))
        let newConnection = ctrl.deviceB.controlConnection
        #expect(newConnection.connectionID != initialConnection.connectionID)
        #expect(newConnection.isOpen == true)
        #expect(ctrl.deviceB.archivedControlConnections.contains { $0.connectionID == initialConnection.connectionID })

        #expect(await rig.presentCurrentFrame(for: devB.id, binding: bindingB) == true)

        // 恢复后首次点按选中 B，随后二次点按真实派发到新连接。
        _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
        #expect(ctrl.globalInputTargetID == devB.id)
        _ = await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)

        // 新点击只写入新连接，旧归档连接保持 0 新增；新连接回显与色相均正常更新。
        #expect(initialConnection.committedRecords.count == archivedCountAtDisconnect)
        #expect(newConnection.committedRecords.count == 1)
        #expect(newConnection.recentEchoes.count == 1)
        #expect(newConnection.activeColorIndex == 1)
        #expect(ctrl.deviceB.receivedTapCount == 1)
    }

    private static func waitForSemaphore(_ semaphore: DispatchSemaphore, timeoutSeconds: Double) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInteractive).async {
                let outcome = semaphore.wait(timeout: .now() + timeoutSeconds)
                continuation.resume(returning: outcome == .success)
            }
        }
    }
}
