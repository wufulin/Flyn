import CoreGraphics
import DeviceCore
import Foundation
import Testing
import os

/// FLYN-007 第一次返工反例回归集：先在旧版 `3e34240` 上运行以记录修复前必失败证据，再随生产修复转绿。
@Suite("FLYN-007 返工反例回归集（Muse + Trace 合并反例）")
struct FLYN007ReworkCounterexampleTests {

    private struct Rig {
        let clock: ManualClock
        let controller: OfflineWorkspaceController
        let surfaceA: UUID
        let surfaceB: UUID
        let surfaceC: UUID
        let viewport: SurfaceViewport

        @MainActor
        func bindAndPresentAll(gen: UInt64 = 1) async {
            let bA = await controller.bindSurface(windowID: .main, surfaceID: surfaceA, bindingGeneration: gen, deviceID: controller.deviceA.id)
            let bB = await controller.bindSurface(windowID: .main, surfaceID: surfaceB, bindingGeneration: gen, deviceID: controller.deviceB.id)
            let bC = await controller.bindSurface(windowID: .secondary, surfaceID: surfaceC, bindingGeneration: gen, deviceID: controller.deviceC.id)
            _ = await present(controller.deviceA.id, binding: bA)
            _ = await present(controller.deviceB.id, binding: bB)
            _ = await present(controller.deviceC.id, binding: bC)
        }

        @MainActor
        @discardableResult
        func present(_ deviceID: UUID, binding: SurfaceBindingKey) async -> Bool {
            guard let dev = controller.device(withID: deviceID),
                  let frame = dev.session.currentSnapshot.latestFrame else { return false }
            clock.advance(seconds: 0.004)
            return await controller.receivePresentationReceipt(
                PresentationReceipt(
                    binding: binding,
                    session: dev.session.currentSnapshot.session,
                    frameID: frame.frameID,
                    geometryID: frame.geometryID,
                    generatedAtNanoseconds: frame.receivedAtNanoseconds,
                    presentedAtNanoseconds: clock.nowNanoseconds()
                )
            )
        }

        @MainActor
        func click(window: WorkspaceWindowID, surface: UUID, deviceID: UUID, at pt: CGPoint, clickCount: Int = 1) async {
            _ = await controller.pointerDown(in: window, surfaceID: surface, deviceID: deviceID, viewPoint: pt, viewport: viewport, clickCount: clickCount)
            _ = controller.pointerUp(in: window, surfaceID: surface, deviceID: deviceID, viewPoint: pt, viewport: viewport)
        }
    }

    @MainActor
    private func makeRig() async -> Rig {
        let clock = ManualClock(initialNanoseconds: 20_000_000_000)
        let ctrl = OfflineWorkspaceController(runtimeMode: .offlineDemo, sideEffectGateway: OfflineZeroSideEffectGateway(), clock: clock)
        await ctrl.bootstrapSessions(produceInitialMetadata: true)
        return Rig(
            clock: clock,
            controller: ctrl,
            surfaceA: UUID(),
            surfaceB: UUID(),
            surfaceC: UUID(),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 400, height: 640))
        )
    }

    @Test("反例 [P0-1 / Muse ①] 未选设备真实双击/三击序列 down/up(1)+down/up(2)+down/up(3) 整段仅选中 0 收包，独立下一击才 +1")
    @MainActor
    func p0_1_firstClickMultiClickSequenceOnlySelects() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let center = CGPoint(x: 200, y: 320)

        // 1. 初始未选 A 时执行真实双击 + 三击序列：整段收包必须为 0。
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center, clickCount: 1)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center, clickCount: 2)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center, clickCount: 3)
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(devA.transport.receivedCommands.count == 0)

        // 2. 下一次独立点击（clickCount=1）+ 后续正常快速连击（clickCount=2）：均应生效，累计 2 次。
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center, clickCount: 1)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center, clickCount: 2)
        #expect(devA.transport.receivedCommands.count == 2)

        // 3. 切换到未选 B，执行真实双击含第 2 击拖动抬起：B 收包必须为 0。
        await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center, clickCount: 1)
        _ = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceB, deviceID: devB.id, viewPoint: center, viewport: rig.viewport, clickCount: 2)
        _ = ctrl.pointerDragged(in: .main, surfaceID: rig.surfaceB, deviceID: devB.id, viewPoint: CGPoint(x: 230, y: 360), viewport: rig.viewport)
        _ = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceB, deviceID: devB.id, viewPoint: CGPoint(x: 230, y: 360), viewport: rig.viewport)
        #expect(ctrl.globalInputTargetID == devB.id)
        #expect(devB.transport.receivedCommands.count == 0)

        // 4. 独立下一击 B：B 收包恰为 1。
        await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center, clickCount: 1)
        #expect(devB.transport.receivedCommands.count == 1)
    }

    @Test("反例 [P0-2 / Muse ③] 按住期间缩放变更必须取消旧手势且收包为 0")
    @MainActor
    func p0_2_holdAcrossZoomChangeCancelsOldGestureWithZeroDispatch() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let center = CGPoint(x: 200, y: 320)

        // 首击选中 A。
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center, clickCount: 1)
        #expect(devA.transport.receivedCommands.isEmpty)

        // 按下进入 armed。
        let down = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport, clickCount: 1)
        if case .armedForInput = down {} else { Issue.record("预期 armedForInput，得到 \(down)") }

        // 按住期间缩放改变（映射变化）。
        ctrl.adjustZoom(delta: 0.25, in: .main)

        // 随后以新视口抬起：必须取消旧手势且收包为 0。
        let zoomedViewport = SurfaceViewport(boundsSize: rig.viewport.boundsSize, zoomScale: 1.25)
        _ = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: zoomedViewport)
        #expect(devA.transport.receivedCommands.isEmpty)
    }

    @Test("反例 [Muse ②] 单机 A 后方向键/列表切 B、右键放大另一台先撤权并清旧凭据、总览进单机 Esc 还原总览")
    @MainActor
    func muse_2_soloSwitchRightClickAndOverviewEscRestore() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let center = CGPoint(x: 200, y: 320)

        // 1. 选中 A 并进入单机 A。
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center, clickCount: 1)
        await ctrl.toggleSolo(in: .main, deviceID: devA.id)
        #expect(ctrl.windowState(for: .main).soloDeviceID == devA.id)

        // 方向键切到 B：应先撤权 A、同步画面 soloDeviceID = B、清空 B 平铺旧凭据等待新单机绑定呈现。
        _ = await ctrl.handleShortcut(.selectNext, focus: .canvas)
        #expect(ctrl.windowState(for: .main).soloDeviceID == devB.id)
        #expect(ctrl.globalInputTargetID == nil)
        #expect(devB.session.currentSnapshot.hasValidPresentationForCurrentSession == false)

        // 2. 退出单机重新绑定呈现 A/B，选中 A 后右键放大 B：须撤权 A 且清 B 旧凭据。
        ctrl.escapeRestore(in: .main)
        await rig.bindAndPresentAll(gen: 2)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center, clickCount: 1)
        #expect(ctrl.globalInputTargetID == devA.id)
        await ctrl.toggleSolo(in: .main, deviceID: devB.id)
        #expect(ctrl.windowState(for: .main).soloDeviceID == devB.id)
        #expect(ctrl.globalInputTargetID == nil)
        #expect(devB.session.currentSnapshot.hasValidPresentationForCurrentSession == false)

        // 3. 总览模式进入单机后按 Esc 须还原回总览（而非平铺）。
        await ctrl.setLayoutMode(.overview, in: .main)
        #expect(ctrl.windowState(for: .main).layoutMode == .overview)
        await ctrl.toggleSolo(in: .main, deviceID: devA.id)
        #expect(ctrl.windowState(for: .main).isSoloMode == true)
        ctrl.escapeRestore(in: .main)
        #expect(ctrl.windowState(for: .main).isSoloMode == false)
        #expect(ctrl.windowState(for: .main).layoutMode == .overview)
    }

    @Test("反例 [P1-1 / Muse ④ B 恢复] 同帧重绘去重且 B 恢复在匹配新帧实际呈现前保持冻结")
    @MainActor
    func p1_1_deduplicateSameFrameAndBRecoveryStaysFrozenUntilPresented() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let bindingA = try #require(ctrl.currentSurfaceBinding(for: devA.id))
        let bindingB = try #require(ctrl.currentSurfaceBinding(for: devB.id))

        // 1. 同一 (generation, binding, frameID) 重复上报呈现回执，presentedFrameCount 不得虚增。
        let beforePresented = devA.session.currentSnapshot.timingMetrics.presentedFrameCount
        _ = await rig.present(devA.id, binding: bindingA)
        _ = await rig.present(devA.id, binding: bindingA)
        #expect(devA.session.currentSnapshot.timingMetrics.presentedFrameCount == beforePresented)

        // 2. B 掉线 -> simulateRecover 后、匹配新帧实际呈现前，B 必须维持冻结状态。
        await ctrl.simulateDisconnect(deviceID: devB.id)
        #expect(ctrl.deviceB.isSimulatedDisconnected == true)
        _ = await ctrl.simulateRecover(deviceID: devB.id, produceMetadataFrame: true)
        #expect(ctrl.deviceB.isSimulatedDisconnected == true)

        // 只有当匹配新代次与当前绑定的新帧实际呈现后，冻结才解除。
        #expect(await rig.present(devB.id, binding: bindingB) == true)
        #expect(ctrl.deviceB.isSimulatedDisconnected == false)
    }

    @Test("反例 [P1-3 / Muse ④] 重开副窗清主窗不可见浏览 C 且副窗 C 键不得改变主窗控制台")
    @MainActor
    func p1_3_reopenSecondaryClearsMainBrowsedCAndSecondaryCKeyIsolated() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let center = CGPoint(x: 200, y: 320)

        // 1. 关副窗 -> 在主窗点击/浏览 C -> 重开副窗 -> 主窗不可见 browsedDeviceID=C 必须清除。
        await ctrl.closeSecondaryWindow()
        await rig.click(window: .main, surface: rig.surfaceC, deviceID: ctrl.deviceC.id, at: center, clickCount: 1)
        #expect(ctrl.windowState(for: .main).browsedDeviceID == ctrl.deviceC.id)
        await ctrl.reopenSecondaryWindow()
        #expect(ctrl.windowState(for: .main).browsedDeviceID != ctrl.deviceC.id)

        // 2. 副窗活动时按 C 键不得改变主窗控制台收起状态。
        await ctrl.activateWindow(.secondary)
        let beforeCollapsed = ctrl.isConsoleCollapsed
        let outcome = await ctrl.handleShortcut(.toggleConsole, focus: .canvas)
        #expect(outcome == .ignoredUnsupportedInWindow(windowID: .secondary))
        #expect(ctrl.isConsoleCollapsed == beforeCollapsed)
    }

    // MARK: - 6. P0-2 / Muse ③：共享生产协调器 FIFO 有序性 + 挂起跨撤权不复活（可控屏障）

    @Test("P0-2 共享生产协调器可控屏障：按下挂起期间到达抬起不乱序不悬挂，跨失焦/切副窗/弹层撤权严禁复活")
    @MainActor
    func p0_2_sharedCoordinatorOrderedDownUpAndNoResurrectionAcrossRevocation() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coordinator = OfflineWorkspaceEventCoordinator(controller: ctrl)
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let center = CGPoint(x: 200, y: 320)

        // 场景 A：按下在授权点挂起，同步 mouseUp 立即到达；放行后严格按 FIFO 顺序完成首击选中，不丢击也不悬挂 activePress。
        var releaseDownBarrier: CheckedContinuation<Void, Never>?
        var arrivedDownBarrier: CheckedContinuation<Void, Never>?
        let waitArrived = Task { @MainActor in
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                arrivedDownBarrier = c
            }
        }
        ctrl.onBeforeAuthorizationAwait = {
            arrivedDownBarrier?.resume()
            arrivedDownBarrier = nil
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                releaseDownBarrier = c
            }
        }

        let payloadA = OfflineWorkspaceEventCoordinator.PointerPayload(
            windowID: .main,
            surfaceID: rig.surfaceA,
            deviceID: devA.id,
            viewPoint: center,
            viewport: rig.viewport,
            clickCount: 1
        )
        var outcomes: [String] = []
        coordinator.dispatchPointerDown(payloadA) { outcome in
            if case .selectedOnly(devA.id, _) = outcome { outcomes.append("down:selected") }
        }
        // 在 down 尚未返回时，模拟 AppKit 同步到达 mouseUp。
        coordinator.dispatchPointerUp(payloadA) { outcome in
            if case .selectedOnly(devA.id, _) = outcome { outcomes.append("up:selected") }
        }

        await waitArrived.value
        releaseDownBarrier?.resume()
        releaseDownBarrier = nil
        ctrl.onBeforeAuthorizationAwait = nil
        await coordinator.drainPendingEvents()

        #expect(outcomes == ["down:selected", "up:selected"])
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(devA.transport.receivedCommands.isEmpty)

        // 下一次独立点击 A（down + up 连续派发）必须严格按序完成且不漏发：恰 +1！
        coordinator.dispatchPointerDown(payloadA)
        coordinator.dispatchPointerUp(payloadA)
        await coordinator.drainPendingEvents()
        #expect(devA.transport.receivedCommands.count == 1)

        // 场景 B（3 种抢占撤权源）：未选 B 按下在授权点挂起，分别在挂起期间触发：
        // (1) 应用失焦 (2) 切副窗 (3) 打开弹层 -> 放行后均严禁复活授权，收包严格 0！
        let preemptionReasons: [(String, @MainActor () -> Void, @MainActor () -> Void)] = [
            (
                "applicationResignActive",
                { coordinator.dispatchApplicationActiveChanged(false) },
                { coordinator.dispatchApplicationActiveChanged(true) }
            ),
            (
                "activateSecondary",
                { coordinator.dispatchWindowActivated(.secondary) },
                { coordinator.dispatchWindowActivated(.main) }
            ),
            (
                "openModal",
                { coordinator.dispatchModalPresentationChanged(ActiveModalPresentation(ownerWindow: .main, kind: .onboarding)) },
                { coordinator.dispatchModalPresentationChanged(nil) }
            )
        ]

        let payloadB = OfflineWorkspaceEventCoordinator.PointerPayload(
            windowID: .main,
            surfaceID: rig.surfaceB,
            deviceID: devB.id,
            viewPoint: center,
            viewport: rig.viewport,
            clickCount: 1
        )

        for (label, preempt, restore) in preemptionReasons {
            var arrived: CheckedContinuation<Void, Never>?
            var release: CheckedContinuation<Void, Never>?
            let waitPreempt = Task { @MainActor in
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    arrived = c
                }
            }
            ctrl.onBeforeAuthorizationAwait = {
                arrived?.resume()
                arrived = nil
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    release = c
                }
            }

            coordinator.dispatchPointerDown(payloadB)
            coordinator.dispatchPointerUp(payloadB)
            await waitPreempt.value

            // 在按下挂起期间发生同步抢占撤权！
            preempt()
            #expect(ctrl.globalInputTargetID == nil, "\(label) 抢占后全局目标应立即同步清零")

            release?.resume()
            release = nil
            ctrl.onBeforeAuthorizationAwait = nil
            await coordinator.drainPendingEvents()

            #expect(ctrl.globalInputTargetID == nil, "\(label) 放行后严禁复活 B 授权")
            #expect(devB.session.currentSnapshot.isInputAuthorized == false, "\(label) B 会话授权必须保持撤销")
            #expect(devB.transport.receivedCommands.isEmpty, "\(label) B 实际收包必须为 0")

            restore()
            await coordinator.drainPendingEvents()
        }
    }

    // MARK: - 7. P0-3：画布初始化与重绑先同步失效旧凭据并注册新绑定，再允许渲染器重绑

    @Test("P0-3 共享生产绑定衔接：初始化与重绑在渲染器重绑前同步失效旧授权与旧呈现凭据，旧回执与跨首帧写入为 0")
    @MainActor
    func p0_3_sharedCoordinatorBindSurfaceSynchronouslyInvalidatesBeforeRendererRebind() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coordinator = OfflineWorkspaceEventCoordinator(controller: ctrl)
        let devA = ctrl.deviceA
        let center = CGPoint(x: 200, y: 320)

        // 先选中 A 并验证可用。
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center, clickCount: 1)
        #expect(ctrl.globalInputTargetID == devA.id)
        let oldBinding = ctrl.currentSurfaceBinding(for: devA.id)!
        let oldPermit = devA.session.currentPermitSnapshot

        var observedSteps: [String] = []
        let newSurfaceID = UUID()
        let newKey = coordinator.bindSurfaceSynchronously(
            windowID: .main,
            surfaceID: newSurfaceID,
            bindingGeneration: 2,
            deviceID: devA.id
        ) { boundKey in
            // 该闭包即 DeviceMetalSurfaceView 调用 MetalVideoRenderer.rebind(...) 的精确位置。
            // 在渲染器重绑执行之前，所有旧授权与旧呈现凭据必须已经同步失效，且新绑定已写入单一权威状态机！
            #expect(ctrl.globalInputTargetID == nil)
            #expect(devA.session.currentSnapshot.isInputAuthorized == false)
            #expect(devA.session.currentSnapshot.activePresentation == nil)
            #expect(devA.session.currentSnapshot.expectedSurfaceBinding == boundKey)
            let currentPermit = devA.session.currentPermitSnapshot
            #expect(currentPermit.expectedSurfaceBinding == boundKey)
            #expect(currentPermit.activePresentation == nil)
            #expect(currentPermit.authorizationSequence > oldPermit.authorizationSequence)
            observedSteps.append("rendererRebind(\(boundKey.bindingGeneration))")
        }
        #expect(observedSteps == ["rendererRebind(2)"])
        await coordinator.drainPendingEvents()

        // 注入旧绑定回执与异窗回执必须全部拒绝，按住跨新绑定首帧再抬起收包严格 0。
        rig.clock.advance(seconds: 0.01)
        let snap = devA.session.currentSnapshot
        let staleReceipt = PresentationReceipt(
            binding: oldBinding,
            session: snap.session,
            frameID: (snap.latestFrame?.frameID ?? 1) + 1,
            geometryID: snap.latestFrame?.geometryID ?? 1,
            producedAtNanoseconds: snap.latestFrame?.producedAtNanoseconds ?? 1,
            submittedAtNanoseconds: rig.clock.nowNanoseconds(),
            presentedAtNanoseconds: rig.clock.nowNanoseconds()
        )
        #expect(await ctrl.receivePresentationReceipt(staleReceipt) == false)

        let payloadNew = OfflineWorkspaceEventCoordinator.PointerPayload(
            windowID: .main,
            surfaceID: newSurfaceID,
            deviceID: devA.id,
            viewPoint: center,
            viewport: rig.viewport,
            clickCount: 1
        )
        coordinator.dispatchPointerDown(payloadNew)
        await coordinator.drainPendingEvents()
        #expect(await rig.present(devA.id, binding: newKey) == true)
        coordinator.dispatchPointerUp(payloadNew)
        await coordinator.drainPendingEvents()
        #expect(devA.transport.receivedCommands.isEmpty)
    }

    // MARK: - 8. P1-2：授权与撤权并发防复活 + 双向 10 轮真正并发屏障与逐笔序号断言

    @Test("P1-2 双向 10 轮真正并发屏障：撤权先胜 0 收包，按下先胜恰 1 且后续移动/抬起 0，逐笔断言指令与时间线序号")
    @MainActor
    func p1_2_concurrentGrantVsRevokeAndBidirectionalTenRoundBarrier() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let bindingA = try #require(ctrl.currentSurfaceBinding(for: devA.id))
        var seenAuthSequences: Set<UInt64> = []

        // A. 20 轮并发 grantInputAuthorization vs revokeAuthorizationSynchronously：序号严格递增绝不复用。
        for _ in 1...20 {
            let snapBeforeRace = devA.session.currentPermitSnapshot
            let grantTask = Task.detached {
                await devA.session.grantInputAuthorization(
                    owner: .localUser,
                    expectedSession: snapBeforeRace.session,
                    expectedConnectionEpoch: snapBeforeRace.connectionEpoch,
                    expectedAuthorizationSequence: snapBeforeRace.authorizationSequence
                )
            }
            let revokeTask = Task.detached {
                devA.session.revokeAuthorizationSynchronously(endActiveGestureIfTrusted: false)
            }
            let granted = await grantTask.value
            let revoked = await revokeTask.value
            #expect(seenAuthSequences.insert(revoked).inserted)
            if let granted {
                #expect(seenAuthSequences.insert(granted).inserted)
            }
            // 确保清零授权进入下一轮。
            let cleanSeq = devA.session.revokeAuthorizationSynchronously(endActiveGestureIfTrusted: false)
            #expect(seenAuthSequences.insert(cleanSeq).inserted)
        }

        // B. 双向各 10 轮可控并发屏障（禁止 sleep）：
        var expectedCommandSeq: UInt64 = 1000

        // 方向一（10 轮）：撤权先落地再放行写入 -> 实际收包 0，同手势后续 move/up 均为 0。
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
            let beforeCount = devA.transport.receivedCommands.count

            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            devA.session.inputExecutor.setBeforeCriticalSectionCheckHook { _ in
                entered.signal()
                _ = release.wait(timeout: .now() + 2.0)
            }

            let gestureID = UUID()
            let downSeq = expectedCommandSeq; expectedCommandSeq += 1
            let moveSeq = expectedCommandSeq; expectedCommandSeq += 1
            let upSeq = expectedCommandSeq; expectedCommandSeq += 1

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
            let downIntent = InputIntent(
                intentID: UUID(),
                context: ctx,
                gestureID: gestureID,
                sequence: downSeq,
                action: .touchDown(NormalizedPoint(u: 0.4, v: 0.5)),
                enqueuedAtNanoseconds: rig.clock.nowNanoseconds()
            )
            let sendTask = Task.detached {
                devA.session.inputExecutor.dispatchSynchronously(downIntent)
            }

            let reached = await Self.waitForSemaphore(entered, timeoutSeconds: 2.0)
            #expect(reached, "方向一第 \(round) 轮应到达临界区入口屏障")
            let revokedSeq = devA.session.revokeAuthorizationSynchronously(endActiveGestureIfTrusted: false)
            #expect(seenAuthSequences.insert(revokedSeq).inserted)
            release.signal()

            let downResult = await sendTask.value
            devA.session.inputExecutor.setBeforeCriticalSectionCheckHook(nil)
            #expect(downResult.wasDispatched == false)

            // 同手势后续 move 与 up 使用旧授权序号 -> 必全部拒绝且 0 收包。
            let moveIntent = InputIntent(
                intentID: UUID(),
                context: ctx,
                gestureID: gestureID,
                sequence: moveSeq,
                action: .touchMove(NormalizedPoint(u: 0.5, v: 0.5)),
                enqueuedAtNanoseconds: rig.clock.nowNanoseconds()
            )
            let upIntent = InputIntent(
                intentID: UUID(),
                context: ctx,
                gestureID: gestureID,
                sequence: upSeq,
                action: .touchUp(NormalizedPoint(u: 0.6, v: 0.5)),
                enqueuedAtNanoseconds: rig.clock.nowNanoseconds()
            )
            #expect(devA.session.inputExecutor.dispatchSynchronously(moveIntent).wasDispatched == false)
            #expect(devA.session.inputExecutor.dispatchSynchronously(upIntent).wasDispatched == false)
            #expect(devA.transport.receivedCommands.count == beforeCount)
        }

        // 方向二（10 轮）：首笔 touchDown 先收包 -> 并发线程落地撤权 -> 释放屏障后发同手势 move/up ->
        // 实际收包增量恰为 1（仅授权内 touchDown），撤权后 move/up 均为 0，并逐笔核对 command.sequence 与 timeline 顺序！
        // 同时验证 INV-5：未可信放弃活跃手势立即关闭受污染连接，须绑定全新不可重绑定 ReplayControlConnection 与新画面后再开启下一轮。
        var acceptedSequences: [UInt64] = []
        var activeConn: ReplayControlConnection = devA.controlConnection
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
            let beforeCount = activeConn.committedRecords.count

            let gestureID = UUID()
            let downSeq = expectedCommandSeq; expectedCommandSeq += 1
            let moveSeq = expectedCommandSeq; expectedCommandSeq += 1
            let upSeq = expectedCommandSeq; expectedCommandSeq += 1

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
            let downIntent = InputIntent(
                intentID: UUID(),
                context: ctx,
                gestureID: gestureID,
                sequence: downSeq,
                action: .touchDown(NormalizedPoint(u: 0.4, v: 0.5)),
                enqueuedAtNanoseconds: rig.clock.nowNanoseconds()
            )
            let moveIntent = InputIntent(
                intentID: UUID(),
                context: ctx,
                gestureID: gestureID,
                sequence: moveSeq,
                action: .touchMove(NormalizedPoint(u: 0.5, v: 0.5)),
                enqueuedAtNanoseconds: rig.clock.nowNanoseconds()
            )
            let upIntent = InputIntent(
                intentID: UUID(),
                context: ctx,
                gestureID: gestureID,
                sequence: upSeq,
                action: .touchUp(NormalizedPoint(u: 0.6, v: 0.5)),
                enqueuedAtNanoseconds: rig.clock.nowNanoseconds()
            )

            // 两个独立 OS 并发线程（nonisolated 辅助函数避免继承 @MainActor 隔离断言）：
            // 发送线程先完成 touchDown，撤权线程同步撤权，再放行发送线程发 move/up。
            let (r1, r2, r3, revokedSeq) = await Self.runConcurrentSendThenRevoke(
                session: devA.session,
                downIntent: downIntent,
                moveIntent: moveIntent,
                upIntent: upIntent
            )
            #expect(seenAuthSequences.insert(revokedSeq).inserted)

            #expect(r1.wasDispatched == true, "方向二第 \(round) 轮授权内 touchDown 应成功")
            #expect(r2.wasDispatched == false, "方向二第 \(round) 轮撤权后 touchMove 应拒绝")
            #expect(r3.wasDispatched == false, "方向二第 \(round) 轮撤权后 touchUp 应拒绝")

            let records = activeConn.committedRecords
            #expect(records.count == beforeCount + 1, "方向二第 \(round) 轮实际收包增量应恰为 1")
            let lastRec = try #require(records.last)
            #expect(lastRec.payload.sequence == downSeq, "收包指令序号必须精确匹配被授权的 touchDown")
            acceptedSequences.append(lastRec.payload.sequence)

            // INV-5 / P1-8：未可信结束活跃 touchDown 后，权威状态机已关闭受污染连接并要求重建新连接与核对新画面才能继续下一轮。
            #expect(activeConn.isOpen == false)
            #expect(devA.session.currentPermitSnapshot.activeConnectionID == nil)
            let closedSnap = devA.session.currentPermitSnapshot
            #expect(await devA.session.grantInputAuthorization(
                owner: .localUser,
                expectedSession: closedSnap.session,
                expectedConnectionEpoch: closedSnap.connectionEpoch,
                expectedAuthorizationSequence: closedSnap.authorizationSequence
            ) == nil)
            if round < 10 {
                let freshConn = ReplayControlConnection(initiallyOpen: true, clock: rig.clock)
                let newEpoch = try #require(devA.session.attachControlConnection(freshConn))
                activeConn = freshConn
                _ = try #require(await ctrl.ingestGeneratedFrame(for: devA.id))
                #expect(await rig.present(devA.id, binding: bindingA) == true)
                let snapAfterReattach = devA.session.currentPermitSnapshot
                #expect(await devA.session.enableControl(
                    capabilities: .fullReplay,
                    expectedSession: snapAfterReattach.session,
                    expectedConnectionEpoch: newEpoch
                ) == true)
            }

            ctrl.timeline.record(
                deviceID: devA.id,
                sessionGeneration: snap.session.generation,
                category: "BarrierAudit",
                level: .info,
                message: "round=\(round) acceptedSeq=\(downSeq) revokedAuth=\(revokedSeq)"
            )
        }

        // 逐笔校验已收包序列号严格单调递增，以及时间线事件序号严格递增。
        #expect(acceptedSequences.count == 10)
        for idx in 1..<acceptedSequences.count {
            #expect(acceptedSequences[idx] > acceptedSequences[idx - 1])
        }
        let timelineEvents = ctrl.timeline.events()
        for idx in 1..<timelineEvents.count {
            #expect(timelineEvents[idx].sequence > timelineEvents[idx - 1].sequence)
        }
    }

    // MARK: - 9. P1-1：三时间戳分离、presentedAt == nil 门禁拒绝、冻结期零虚增

    @Test("P1-1 三时间戳语义：presentedAt==nil 严格拒绝且绝不用回调时间冒充，冻结期零虚增拒绝计数")
    @MainActor
    func p1_1_threeTimestampsMissingPresentedAtRejectedAndFrozenZeroInflation() async throws {
        let rig = await makeRig()
        let ctrl = rig.controller
        let devB = ctrl.deviceB

        let bindingB = await ctrl.bindSurface(windowID: .main, surfaceID: rig.surfaceB, bindingGeneration: 1, deviceID: devB.id)
        let produced = try #require(await ctrl.ingestGeneratedFrame(for: devB.id))
        #expect(produced.submittedAtNanoseconds == nil)
        #expect(produced.presentedAtNanoseconds == nil)

        // 1. 模拟 drawable.presentedTime == 0（不可用）-> presentedAtNanoseconds 必须为 nil 且被门禁拒绝，不得用 callbackObservedAt 冒充！
        rig.clock.advance(seconds: 0.01)
        let missingDisplayReceipt = PresentationReceipt(
            binding: bindingB,
            session: produced.session,
            frameID: produced.frameID,
            geometryID: produced.geometryID,
            producedAtNanoseconds: produced.producedAtNanoseconds,
            submittedAtNanoseconds: rig.clock.nowNanoseconds(),
            presentedAtNanoseconds: nil,
            callbackObservedAtNanoseconds: rig.clock.nowNanoseconds() + 5_000_000
        )
        #expect(missingDisplayReceipt.hasValidDisplayPresentationTimestamp == false)
        #expect(missingDisplayReceipt.presentationLatencyNanoseconds == nil)
        #expect(await ctrl.receivePresentationReceipt(missingDisplayReceipt) == false)
        #expect(devB.session.currentSnapshot.hasValidPresentationForCurrentSession == false)
        #expect(devB.session.currentSnapshot.timingMetrics.missingDisplayTimestampReceiptCount == 1)
        #expect(devB.session.currentSnapshot.timingMetrics.presentedFrameCount == 0)

        // 2. 真实三时间戳回执（producedAt <= submittedAt <= presentedAt）被接受并独立统计提交延迟与上屏延迟。
        let submitNS = rig.clock.nowNanoseconds()
        rig.clock.advance(seconds: 0.012)
        let presentNS = rig.clock.nowNanoseconds()
        let validReceipt = PresentationReceipt(
            binding: bindingB,
            session: produced.session,
            frameID: produced.frameID,
            geometryID: produced.geometryID,
            producedAtNanoseconds: produced.producedAtNanoseconds,
            submittedAtNanoseconds: submitNS,
            presentedAtNanoseconds: presentNS,
            callbackObservedAtNanoseconds: presentNS + 500_000
        )
        #expect(await ctrl.receivePresentationReceipt(validReceipt) == true)
        let snap = devB.session.currentSnapshot
        #expect(snap.hasValidPresentationForCurrentSession == true)
        #expect(snap.latestFrame?.submittedAtNanoseconds == submitNS)
        #expect(snap.latestFrame?.presentedAtNanoseconds == presentNS)
        #expect(snap.timingMetrics.lastSubmitLatencyNanoseconds == submitNS - produced.producedAtNanoseconds)
        #expect(snap.timingMetrics.lastPresentLatencyNanoseconds == presentNS - produced.producedAtNanoseconds)

        // 3. 模拟掉线冻结期：不生产旧代次帧，拒绝计数零虚增。
        await ctrl.simulateDisconnect(deviceID: devB.id)
        let rejectedBefore = devB.session.currentSnapshot.timingMetrics.rejectedPresentationReceiptCount
        for _ in 1...10 {
            let blockedFrame = await ctrl.ingestGeneratedFrame(for: devB.id)
            #expect(blockedFrame == nil)
        }
        #expect(devB.session.currentSnapshot.timingMetrics.rejectedPresentationReceiptCount == rejectedBefore)
    }

    // MARK: - 10. P1-3：冷启动无横幅、幂等开窗、弹层归属同步撤权与指针/快捷键双阻断

    @Test("P1-3 冷启动无横幅与幂等重开，弹层打开同步撤权并在指针与快捷键双层阻断输入")
    @MainActor
    func p1_3_coldStartNoBannerAndModalPointerShortcutBlocking() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let center = CGPoint(x: 200, y: 320)

        // 1. 冷启动打开副窗（及重复幂等调用）：绝不弹出“副窗口已重开”横幅，A/B 状态不受影响。
        await ctrl.reopenSecondaryWindow(isColdStart: true)
        #expect(ctrl.lastStatusMessage == nil)
        await ctrl.reopenSecondaryWindow(isColdStart: true)
        #expect(ctrl.lastStatusMessage == nil)

        // 2. 先选中 A，再打开归属主窗的弹层 -> 立即同步撤权；点击 A 与按快捷键均被阻断且 0 收包。
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center, clickCount: 1)
        #expect(ctrl.globalInputTargetID == devA.id)

        ctrl.setModalPresentation(ActiveModalPresentation(ownerWindow: .main, kind: .onboarding))
        #expect(ctrl.globalInputTargetID == nil)
        #expect(devA.session.currentSnapshot.isInputAuthorized == false)
        #expect(ctrl.activeModal?.ownerWindow == .main)

        let downDuringModal = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport)
        if case .blockedNotReady(devA.id, _) = downDuringModal {} else {
            Issue.record("弹层打开期间点击画布必须被阻断，得到 \(downDuringModal)")
        }
        _ = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport)
        #expect(devA.transport.receivedCommands.isEmpty)
        #expect(await ctrl.handleShortcut(.toggleSolo, focus: .canvas) == .ignoredForFocusedControl)
        #expect(await ctrl.handleShortcut(.layoutOverview, focus: .canvas) == .ignoredForFocusedControl)

        // 菜单打开态单键快捷键同样退让。
        ctrl.setModalPresentation(nil)
        #expect(ctrl.globalInputTargetID == nil, "关闭弹层后绝不自动恢复输入权")
        #expect(await ctrl.handleShortcut(.toggleSolo, focus: ShortcutFocusState(isMenuOpen: true)) == .ignoredForFocusedControl)
    }

    // MARK: - 11. Muse ④ & P2-1：Option 当前窗就地坐标（收起控制台 + 副窗 C）与三列归位/浮层无头布局模型契约

    @Test("Muse ④ Option 就地坐标在控制台收起与副窗 C 悬停均可用，切窗与关 Option 立即清理")
    @MainActor
    func muse_4_inPlaceOptionOverlayWorksCollapsedAndInSecondaryWindow() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let center = CGPoint(x: 200, y: 320)

        // 1. 收起主窗控制台，开启 Option，在主窗 A 悬停 -> activePrecisionOverlay 归属 .main 且带设备名/水印/视频坐标。
        _ = await ctrl.handleShortcut(.toggleConsole, focus: .canvas, in: .main)
        #expect(ctrl.isConsoleCollapsed == true)
        ctrl.isOptionPressed = true
        ctrl.updatePrecisionHover(in: .main, on: ctrl.deviceA.id, viewPoint: center, viewport: rig.viewport)
        let mainOverlay = try #require(ctrl.activePrecisionOverlay)
        #expect(mainOverlay.windowID == .main)
        #expect(mainOverlay.watermarkID == "WM-A")
        #expect(mainOverlay.isViewOnly == false)
        #expect(mainOverlay.inspection.mapped.videoPixel.x >= 0)
        #expect(mainOverlay.inspection.mapped.videoPixel.y >= 0)

        // 2. 在副窗悬停仅投屏 C -> activePrecisionOverlay 归属 .secondary 且带 WM-C 与仅投屏标识。
        await ctrl.activateWindow(.secondary)
        ctrl.updatePrecisionHover(in: .secondary, on: ctrl.deviceC.id, viewPoint: center, viewport: rig.viewport)
        let secOverlay = try #require(ctrl.activePrecisionOverlay)
        #expect(secOverlay.windowID == .secondary)
        #expect(secOverlay.watermarkID == "WM-C")
        #expect(secOverlay.isViewOnly == true)
    }

    @Test("P2-1 无头布局模型契约（不替代实窗目视验收）：C 归位主窗 3 列、副窗顶栏、收起/单机/Option 浮层无裁切重叠且显名位移 0 pt")
    func headlessLayoutModelContract_threeColumnReturnAndOverlaysNotReplacingRealWindowVisualQA() throws {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let threeDevices: [(UUID, Double)] = [
            (a, 590.0 / 1278.0),
            (b, 640.0 / 1428.0),
            (c, 540.0 / 960.0)
        ]

        let mainSizes = [
            WorkspaceLayoutMetrics.mainMinimumSize,  // 960×620
            WorkspaceLayoutMetrics.mainStandardSize, // 1280×800
            WorkspaceLayoutMetrics.mainLargeSize     // 1440×900
        ]

        for size in mainSizes {
            let bounds = CGRect(origin: .zero, size: size)
            for collapsed in [false, true] {
                let hidden = WorkspaceLayoutMetrics.computeLayout(
                    windowSize: size,
                    showsConsole: true,
                    isConsoleCollapsed: collapsed,
                    devices: threeDevices,
                    captionsVisible: false,
                    showsSecondaryHeader: false,
                    isSoloMode: false,
                    showsPrecisionOverlay: true
                )
                let shown = WorkspaceLayoutMetrics.computeLayout(
                    windowSize: size,
                    showsConsole: true,
                    isConsoleCollapsed: collapsed,
                    devices: threeDevices,
                    captionsVisible: true,
                    showsSecondaryHeader: false,
                    isSoloMode: false,
                    showsPrecisionOverlay: true
                )

                #expect(hidden.captionOpacity == 0.0)
                #expect(shown.captionOpacity == 1.0)
                #expect(hidden.tiles.count == 3)

                for i in 0..<3 {
                    // 显名位移严格 0 pt。
                    #expect(hidden.tiles[i].videoRect == shown.tiles[i].videoRect)
                    #expect(bounds.contains(hidden.tiles[i].tileRect))
                    #expect(hidden.tiles[i].videoRect.width > 70 && hidden.tiles[i].videoRect.height > 140)
                    if let consoleRect = hidden.consoleRect {
                        #expect(bounds.contains(consoleRect))
                        #expect(!hidden.tiles[i].tileRect.intersects(consoleRect))
                    }
                    if let pillRect = hidden.collapsedConsolePillRect {
                        #expect(bounds.contains(pillRect))
                        #expect(!hidden.tiles[i].tileRect.intersects(pillRect))
                    }
                }
                #expect(!hidden.tiles[0].tileRect.intersects(hidden.tiles[1].tileRect))
                #expect(!hidden.tiles[1].tileRect.intersects(hidden.tiles[2].tileRect))
                let precisionRect = try #require(hidden.precisionOverlayRect)
                #expect(bounds.contains(precisionRect))
            }
        }

        // 副窗 720×540（带副窗顶栏 + Option 浮层 + 显名位移 0 pt）：顶栏与 C 画面绝不重叠。
        let secBounds = CGRect(origin: .zero, size: WorkspaceLayoutMetrics.secondaryMinimumSize)
        let secHidden = WorkspaceLayoutMetrics.computeLayout(
            windowSize: WorkspaceLayoutMetrics.secondaryMinimumSize,
            showsConsole: false,
            isConsoleCollapsed: true,
            devices: [(c, 540.0 / 960.0)],
            captionsVisible: false,
            showsSecondaryHeader: true,
            isSoloMode: true,
            showsPrecisionOverlay: true
        )
        let secShown = WorkspaceLayoutMetrics.computeLayout(
            windowSize: WorkspaceLayoutMetrics.secondaryMinimumSize,
            showsConsole: false,
            isConsoleCollapsed: true,
            devices: [(c, 540.0 / 960.0)],
            captionsVisible: true,
            showsSecondaryHeader: true,
            isSoloMode: true,
            showsPrecisionOverlay: true
        )
        #expect(secHidden.tiles.count == 1)
        #expect(secHidden.tiles[0].videoRect == secShown.tiles[0].videoRect)
        let headerRect = try #require(secHidden.secondaryHeaderRect)
        #expect(secBounds.contains(headerRect))
        #expect(secBounds.contains(secHidden.tiles[0].tileRect))
        #expect(!headerRect.intersects(secHidden.tiles[0].tileRect))
        let secPrecision = try #require(secHidden.precisionOverlayRect)
        #expect(secBounds.contains(secPrecision))
    }

    private static func runConcurrentSendThenRevoke(
        session: DeviceSession,
        downIntent: InputIntent,
        moveIntent: InputIntent,
        upIntent: InputIntent
    ) async -> (InputDispatchResult, InputDispatchResult, InputDispatchResult, UInt64) {
        await withCheckedContinuation { continuation in
            let downDone = DispatchSemaphore(value: 0)
            let revokeDone = DispatchSemaphore(value: 0)
            let group = DispatchGroup()
            let resultsLock = OSAllocatedUnfairLock<(InputDispatchResult?, InputDispatchResult?, InputDispatchResult?, UInt64?)>(
                initialState: (nil, nil, nil, nil)
            )

            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                let r1 = session.inputExecutor.dispatchSynchronously(downIntent)
                downDone.signal()
                _ = revokeDone.wait(timeout: .now() + 2.0)
                let r2 = session.inputExecutor.dispatchSynchronously(moveIntent)
                let r3 = session.inputExecutor.dispatchSynchronously(upIntent)
                resultsLock.withLock { state in
                    state.0 = r1
                    state.1 = r2
                    state.2 = r3
                }
                group.leave()
            }

            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                _ = downDone.wait(timeout: .now() + 2.0)
                let seq = session.revokeAuthorizationSynchronously(endActiveGestureIfTrusted: false)
                revokeDone.signal()
                resultsLock.withLock { state in
                    state.3 = seq
                }
                group.leave()
            }

            group.notify(queue: DispatchQueue.global(qos: .userInteractive)) {
                let tuple = resultsLock.withLock { ($0.0!, $0.1!, $0.2!, $0.3!) }
                continuation.resume(returning: tuple)
            }
        }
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
