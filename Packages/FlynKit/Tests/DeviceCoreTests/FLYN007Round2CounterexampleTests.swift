import CoreGraphics
import DeviceCore
import Foundation
import os
import Testing

/// FLYN-007 第二轮返工反例回归集（合并 Phase A 4 组反例 + Trace 新增探针 P0-R2-1 / P1-R2-2 / P1-R2-3 / P2-R2-4）。
/// 阶段 B 严格遵守先红后绿：先在未改动产品代码的 966f300 上实跑记录全部 FAIL 证据，再落地修复转绿。
@Suite("FLYN-007 第二轮反例验证集（Phase A + Trace 探针）")
struct FLYN007Round2CounterexampleTests {

    private struct Rig {
        let clock: ManualClock
        let controller: OfflineWorkspaceController
        let coordinator: OfflineWorkspaceEventCoordinator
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
            let submitNS = clock.nowNanoseconds()
            clock.advance(seconds: 0.004)
            let presentNS = clock.nowNanoseconds()
            return await controller.receivePresentationReceipt(
                PresentationReceipt(
                    binding: binding,
                    session: dev.session.currentSnapshot.session,
                    frameID: frame.frameID,
                    geometryID: frame.geometryID,
                    producedAtNanoseconds: frame.producedAtNanoseconds,
                    submittedAtNanoseconds: submitNS,
                    presentedAtNanoseconds: presentNS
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
        let clock = ManualClock(initialNanoseconds: 30_000_000_000)
        let ctrl = OfflineWorkspaceController(runtimeMode: .offlineDemo, sideEffectGateway: OfflineZeroSideEffectGateway(), clock: clock)
        await ctrl.bootstrapSessions(produceInitialMetadata: true)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: ctrl)
        return Rig(
            clock: clock,
            controller: ctrl,
            coordinator: coordinator,
            surfaceA: UUID(),
            surfaceB: UUID(),
            surfaceC: UUID(),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 400, height: 640))
        )
    }

    // MARK: - 1. 反例 ①：队列激活副窗未消费即按 → + 主→副→主来回切换失效守卫

    @Test("反例 ① 同一队列激活副窗尚未消费即按 → 与主→副→主来回交错不得让后台 B 获权，失焦异步返回后全局目标仍为空")
    @MainActor
    func r2_group1_pendingSecondaryActivationThenRightArrowMustNotArmBackgroundB() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coordinator = rig.coordinator
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let center = CGPoint(x: 200, y: 320)

        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(ctrl.activeWindowID == .main)

        // 1. 激活副窗刚入队尚未消费完成，按真实 App 路径读取当时 activeWindowID 并派发 →。
        coordinator.dispatchWindowActivated(.secondary)
        let capturedWindow = ctrl.activeWindowID
        coordinator.dispatchShortcut(.selectNext, focus: .canvas, in: capturedWindow)
        await coordinator.drainPendingEvents()

        #expect(ctrl.activeWindowID == .secondary)
        #expect(ctrl.globalInputTargetID == nil, "副窗激活后按 → 绝不能让后台主窗 B 获得全局输入权")
        #expect(devB.session.currentSnapshot.isInputAuthorized == false, "后台 B 绝不能被授予输入授权")

        // 2. 主→副→主快速来回交错：在主窗入队的旧 → 跨越了切副窗再切回主窗，仍须作废不得复活授权。
        coordinator.dispatchWindowActivated(.main)
        await coordinator.drainPendingEvents()
        coordinator.dispatchShortcut(.selectNext, focus: .canvas, in: .main)
        coordinator.dispatchWindowActivated(.secondary)
        coordinator.dispatchWindowActivated(.main)
        await coordinator.drainPendingEvents()

        #expect(ctrl.activeWindowID == .main)
        #expect(ctrl.globalInputTargetID == nil, "跨越 主→副→主 来回切换的旧快捷键不得复活授权")
        #expect(devA.session.currentSnapshot.isInputAuthorized == false)
        #expect(devB.session.currentSnapshot.isInputAuthorized == false)

        // 3. 失焦发生在显式切目标挂起授权期间 -> 放行后全局输入目标必为空且 B 未获权。
        var arrived: CheckedContinuation<Void, Never>?
        var release: CheckedContinuation<Void, Never>?
        let waitArrived = Task { @MainActor in
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in arrived = c }
        }
        ctrl.onBeforeAuthorizationAwait = {
            arrived?.resume()
            arrived = nil
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in release = c }
        }

        coordinator.dispatchShortcut(.selectNext, focus: .canvas, in: .main)
        await waitArrived.value
        coordinator.dispatchApplicationActiveChanged(false)
        release?.resume()
        release = nil
        ctrl.onBeforeAuthorizationAwait = nil
        await coordinator.drainPendingEvents()

        #expect(ctrl.globalInputTargetID == nil, "失焦后异步授权返回全局输入目标必须为空")
        #expect(devB.session.currentSnapshot.isInputAuthorized == false)
    }

    // MARK: - 2. 反例 ②A：跨路手势隔离（B 断线/恢复/旋转不打断 A）

    @Test("反例 ②A 跨路手势隔离：A 按下期间仅 B 断线/恢复/旋转均不得打断 A，A 原位抬起每次恰收 1 且状态不变")
    @MainActor
    func r2_group2a_bDisconnectRecoverRotateMustNotInterruptArmedA() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let center = CGPoint(x: 200, y: 320)

        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        let aSessionBefore = devA.session.currentSnapshot.session
        let aGeoBefore = devA.session.currentSnapshot.latestFrame?.geometryID

        // 1) A 按下武装期间，仅 B 模拟断线 -> A 原位抬起必恰收 1！
        let down1 = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport)
        if case .armedForInput(devA.id, _) = down1 {} else { Issue.record("A 应处于 armed，实际 \(down1)") }
        await ctrl.simulateDisconnect(deviceID: devB.id)
        let up1 = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport)
        #expect(devA.transport.receivedCommands.count == 1, "B 断线期间 A 原位抬起必须恰收 1，实际 up=\(up1), count=\(devA.transport.receivedCommands.count)")
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(devA.session.currentSnapshot.session == aSessionBefore)
        #expect(devA.session.currentSnapshot.latestFrame?.geometryID == aGeoBefore)

        // 2) A 按下武装期间，仅 B 模拟恢复 -> A 原位抬起必累计 2！
        _ = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport)
        _ = await ctrl.simulateRecover(deviceID: devB.id)
        let up2 = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport)
        #expect(devA.transport.receivedCommands.count == 2, "B 恢复期间 A 原位抬起必须累计 2，实际 up=\(up2), count=\(devA.transport.receivedCommands.count)")
        #expect(ctrl.globalInputTargetID == devA.id)

        // 3) A 按下武装期间，仅 B 旋转 90° -> A 原位抬起必累计 3！
        _ = await ctrl.pointerDown(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport)
        _ = await ctrl.rotateDevice(devB.id)
        let up3 = ctrl.pointerUp(in: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport)
        #expect(devA.transport.receivedCommands.count == 3, "B 旋转期间 A 原位抬起必须累计 3，实际 up=\(up3), count=\(devA.transport.receivedCommands.count)")
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(devA.session.currentSnapshot.session == aSessionBefore)
        #expect(devA.session.currentSnapshot.latestFrame?.geometryID == aGeoBefore)
        #expect(devB.transport.receivedCommands.isEmpty)
    }

    // MARK: - 3. 反例 ②B：快速 A→B→A SwiftUI 合并刷新同槽重绑

    @Test("反例 ②B 快速 A→B→A 合并刷新同槽重绑：同 deviceID/windowID/frameSlot 下仍须触发新代次重绑、拒旧回执并恢复可选中")
    @MainActor
    func r2_group2b_rapidABACoalescedSameSlotRebindMustRebindAndRejectStaleReceipt() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coordinator = rig.coordinator
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let center = CGPoint(x: 200, y: 320)

        await ctrl.toggleSolo(in: .main, deviceID: devA.id)
        let soloSurfaceID = UUID()
        let initialEpoch = ctrl.surfaceRebindEpoch(for: devA.id)
        let gen1Descriptor = SurfaceRebindDescriptor(windowID: .main, deviceID: devA.id, frameSlotID: nil, rebindEpoch: initialEpoch)
        let gen1Key = coordinator.bindSurfaceSynchronously(windowID: .main, surfaceID: soloSurfaceID, bindingGeneration: 1, deviceID: devA.id) { _ in }
        await coordinator.drainPendingEvents()
        #expect(await rig.present(devA.id, binding: gen1Key) == true)

        // 快速 A → B → A（SwiftUI 合并刷新为同 windowID=.main, 同 deviceID=A, 同 frameSlot）。
        await ctrl.selectDeviceExplicitly(devB.id, in: .main)
        await ctrl.selectDeviceExplicitly(devA.id, in: .main)
        #expect(ctrl.currentSurfaceBinding(for: devA.id) == nil)
        #expect(devA.session.currentSnapshot.expectedSurfaceBinding == nil)

        // 生产判定器 SurfaceRebindTracker.needsRebind 结合 surfaceRebindEpoch 必须判为 true！
        let nextEpoch = ctrl.surfaceRebindEpoch(for: devA.id)
        #expect(nextEpoch > initialEpoch)
        let coalescedDescriptor = SurfaceRebindDescriptor(windowID: .main, deviceID: devA.id, frameSlotID: nil, rebindEpoch: nextEpoch)
        #expect(SurfaceRebindTracker.needsRebind(current: gen1Descriptor, next: coalescedDescriptor) == true)

        // 执行同槽新代次重绑（gen=2）：旧 gen=1 迟到回执被拒绝，新 gen=2 回执通过并恢复选中与点按 +1！
        let gen2Key = coordinator.bindSurfaceSynchronously(windowID: .main, surfaceID: soloSurfaceID, bindingGeneration: 2, deviceID: devA.id) { _ in }
        await coordinator.drainPendingEvents()

        #expect(await rig.present(devA.id, binding: gen1Key) == false, "迟到的旧 gen=1 回执必须被拒绝")
        #expect(await rig.present(devA.id, binding: gen2Key) == true, "新 gen=2 呈现回执必须被接受")

        await rig.click(window: .main, surface: soloSurfaceID, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(devA.transport.receivedCommands.isEmpty)
        await rig.click(window: .main, surface: soloSurfaceID, deviceID: devA.id, at: center)
        #expect(devA.transport.receivedCommands.count == 1)
    }

    // MARK: - 4. 反例 ③：Option 坐标框全 13 档零交集 + 显隐 Option 0 pt 位移

    @Test("反例 ③ Option 坐标框与视频内容区、设备显名区、输入摘要/控制台/顶栏在全 13 档均严格 0 交集且显隐 Option 位移 0 pt")
    func r2_group3_optionPrecisionOverlayGeometryIntersectionsAcrossAllSizes() throws {
        let a = UUID()
        let b = UUID()
        let c = UUID()

        let configs: [(label: String, size: CGSize, showsConsole: Bool, collapsed: Bool, secHeader: Bool, devices: [(UUID, Double)])] = [
            ("主窗 960×620 展开 2列[A,B]", WorkspaceLayoutMetrics.mainMinimumSize, true, false, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0)]),
            ("主窗 960×620 收起 2列[A,B]", WorkspaceLayoutMetrics.mainMinimumSize, true, true, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0)]),
            ("主窗 960×620 展开 3列[A,B,C]", WorkspaceLayoutMetrics.mainMinimumSize, true, false, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0), (c, 540.0 / 960.0)]),
            ("主窗 960×620 收起 3列[A,B,C]", WorkspaceLayoutMetrics.mainMinimumSize, true, true, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0), (c, 540.0 / 960.0)]),
            ("主窗 1280×800 展开 2列[A,B]", WorkspaceLayoutMetrics.mainStandardSize, true, false, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0)]),
            ("主窗 1280×800 收起 2列[A,B]", WorkspaceLayoutMetrics.mainStandardSize, true, true, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0)]),
            ("主窗 1280×800 展开 3列[A,B,C]", WorkspaceLayoutMetrics.mainStandardSize, true, false, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0), (c, 540.0 / 960.0)]),
            ("主窗 1280×800 收起 3列[A,B,C]", WorkspaceLayoutMetrics.mainStandardSize, true, true, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0), (c, 540.0 / 960.0)]),
            ("主窗 1440×900 展开 2列[A,B]", WorkspaceLayoutMetrics.mainLargeSize, true, false, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0)]),
            ("主窗 1440×900 收起 2列[A,B]", WorkspaceLayoutMetrics.mainLargeSize, true, true, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0)]),
            ("主窗 1440×900 展开 3列[A,B,C]", WorkspaceLayoutMetrics.mainLargeSize, true, false, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0), (c, 540.0 / 960.0)]),
            ("主窗 1440×900 收起 3列[A,B,C]", WorkspaceLayoutMetrics.mainLargeSize, true, true, false, [(a, 590.0 / 1278.0), (b, 640.0 / 1428.0), (c, 540.0 / 960.0)]),
            ("副窗 720×540 1列[C]", WorkspaceLayoutMetrics.secondaryMinimumSize, false, true, true, [(c, 540.0 / 960.0)])
        ]

        for cfg in configs {
            let bounds = CGRect(origin: .zero, size: cfg.size)
            let withoutOption = WorkspaceLayoutMetrics.computeLayout(
                windowSize: cfg.size,
                showsConsole: cfg.showsConsole,
                isConsoleCollapsed: cfg.collapsed,
                devices: cfg.devices,
                captionsVisible: true,
                showsSecondaryHeader: cfg.secHeader,
                isSoloMode: false,
                showsPrecisionOverlay: false
            )
            let withOption = WorkspaceLayoutMetrics.computeLayout(
                windowSize: cfg.size,
                showsConsole: cfg.showsConsole,
                isConsoleCollapsed: cfg.collapsed,
                devices: cfg.devices,
                captionsVisible: true,
                showsSecondaryHeader: cfg.secHeader,
                isSoloMode: false,
                showsPrecisionOverlay: true
            )

            let pRect = try #require(withOption.precisionOverlayRect)
            #expect(bounds.contains(pRect), "\(cfg.label) Option 浮层越界")
            var hitDetails: [String] = []
            for (idx, tile) in withOption.tiles.enumerated() {
                #expect(tile.videoRect == withoutOption.tiles[idx].videoRect, "\(cfg.label) 显隐 Option 不得引起视频位移")
                #expect(tile.captionRect == withoutOption.tiles[idx].captionRect, "\(cfg.label) 显隐 Option 不得引起显名位移")
                let vInter = pRect.intersection(tile.videoRect)
                if !vInter.isNull && vInter.width > 0 && vInter.height > 0 {
                    hitDetails.append("tile[\(idx)].video 交集 h=\(String(format: "%.1f", vInter.height))")
                }
                let cInter = pRect.intersection(tile.captionRect)
                if !cInter.isNull && cInter.width > 0 && cInter.height > 0 {
                    hitDetails.append("tile[\(idx)].caption 交集 h=\(String(format: "%.1f", cInter.height))")
                }
            }
            if let consoleRect = withOption.consoleRect, pRect.intersects(consoleRect) {
                hitDetails.append("console 交集")
            }
            if let pillRect = withOption.collapsedConsolePillRect, pRect.intersects(pillRect) {
                hitDetails.append("collapsedPill 交集")
            }
            if let secHeader = withOption.secondaryHeaderRect, pRect.intersects(secHeader) {
                hitDetails.append("secondaryHeader 交集")
            }
            #expect(hitDetails.isEmpty, "\(cfg.label) Option 浮层布局冲突: \(hitDetails.joined(separator: "; "))")
        }
    }

    // MARK: - 5. 反例 ④：窗口作用域隔离（M 键 / 坐标读数 / 局部弹层）+ B 重复恢复幂等

    @Test("反例 ④ 副窗 M 键与坐标读数不得跨窗串扰主窗，副窗局部弹层不阻断主窗，B 等待新帧期间重复恢复幂等")
    @MainActor
    func r2_group4_windowScopeAndBRecoveryIdempotency() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devB = ctrl.deviceB
        let center = CGPoint(x: 200, y: 320)

        await ctrl.activateWindow(.secondary)
        #expect(await ctrl.handleShortcut(.togglePrecision, focus: .canvas) == .handled(windowID: .secondary))
        ctrl.updatePrecisionHover(in: .secondary, on: ctrl.deviceC.id, viewPoint: center, viewport: rig.viewport)
        #expect(ctrl.activePrecisionOverlay?.windowID == .secondary)
        let mainWindowLeakedSecondaryReadout = (ctrl.activeInspection != nil && ctrl.activePrecisionOverlay?.windowID == .secondary)
        #expect(mainWindowLeakedSecondaryReadout == false, "主窗控制台直接读取全局 activeInspection 会串显副窗 C 坐标读数")

        ctrl.setModalPresentation(ActiveModalPresentation(ownerWindow: .secondary, kind: .popover))
        let mainShortcutWhileSecondaryHasPopover = await ctrl.handleShortcut(.layoutFocus, focus: .canvas, in: .main)
        #expect(mainShortcutWhileSecondaryHasPopover == .handled(windowID: .main), "副窗局部弹层不应阻断主窗布局快捷键")
        ctrl.setModalPresentation(nil)

        await ctrl.activateWindow(.main)
        await ctrl.simulateDisconnect(deviceID: devB.id)
        let firstRecoverFrame = await ctrl.simulateRecover(deviceID: devB.id, produceMetadataFrame: true)
        #expect(firstRecoverFrame != nil)
        let frameIDAfterFirstRecover = devB.session.currentSnapshot.latestFrame?.frameID
        let timelineCountAfterFirstRecover = ctrl.timeline.events().count

        let duplicateRecoverFrame = await ctrl.simulateRecover(deviceID: devB.id, produceMetadataFrame: true)
        #expect(duplicateRecoverFrame == nil, "B 已处于 recoveringAwaitingPresentation 时重复恢复必须幂等返回 nil")
        #expect(devB.session.currentSnapshot.latestFrame?.frameID == frameIDAfterFirstRecover)
        #expect(ctrl.timeline.events().count == timelineCountAfterFirstRecover)
    }

    // MARK: - 6. Trace Probe 1 [P0-R2-1]：队列内待处理指针跨 5 种抢占撤权 + 弹层 + 快速来回

    @Test("Trace 探针 [P0-R2-1] 队列滞留指针跨越失焦/切副窗/总览/单机/缩放/弹层及主→副→主全部 0 授权 0 补发，撤权后新点击正常 +1")
    @MainActor
    func r2_traceProbe1_p0_r2_1_queuedPointersInvalidatedAcrossAllPreemptions() async {
        let center = CGPoint(x: 200, y: 320)

        enum PreemptionCase: String, CaseIterable {
            case resignActive
            case activateSecondary
            case overview
            case toggleSolo
            case zoomChange
            case openModal
        }

        for scenario in PreemptionCase.allCases {
            let rig = await makeRig()
            await rig.bindAndPresentAll()
            let ctrl = rig.controller
            let coordinator = rig.coordinator
            let devA = ctrl.deviceA
            let devB = ctrl.deviceB

            if scenario == .zoomChange {
                // 先选中 A，使后续滞留队列中的 A 点击本来会直接发 tap。
                await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
                #expect(ctrl.globalInputTargetID == devA.id)
                let pA = OfflineWorkspaceEventCoordinator.PointerPayload(
                    windowID: .main,
                    surfaceID: rig.surfaceA,
                    deviceID: devA.id,
                    viewPoint: center,
                    viewport: rig.viewport,
                    clickCount: 1
                )
                coordinator.dispatchPointerDown(pA)
                coordinator.dispatchPointerUp(pA)
                coordinator.dispatchZoomAdjusted(delta: 0.25, in: .main)
                await coordinator.drainPendingEvents()

                #expect(devA.transport.receivedCommands.isEmpty, "[\(scenario.rawValue)] 缩放变更前入队的旧视口点击必须 0 发送")
                continue
            }

            // 两组 B 点击（第 1 组首击选中 + 第 2 组触发 tap）同时滞留在 FIFO 队列尚未消费！
            let pB = OfflineWorkspaceEventCoordinator.PointerPayload(
                windowID: .main,
                surfaceID: rig.surfaceB,
                deviceID: devB.id,
                viewPoint: center,
                viewport: rig.viewport,
                clickCount: 1
            )
            coordinator.dispatchPointerDown(pB)
            coordinator.dispatchPointerUp(pB)
            coordinator.dispatchPointerDown(pB)
            coordinator.dispatchPointerUp(pB)

            // 同步触发抢占撤权！
            switch scenario {
            case .resignActive:
                coordinator.dispatchApplicationActiveChanged(false)
            case .activateSecondary:
                coordinator.dispatchWindowActivated(.secondary)
            case .overview:
                coordinator.dispatchLayoutMode(.overview, in: .main)
            case .toggleSolo:
                coordinator.dispatchToggleSolo(in: .main)
            case .openModal:
                coordinator.dispatchModalPresentationChanged(ActiveModalPresentation(ownerWindow: .main, kind: .onboarding))
            case .zoomChange:
                break
            }

            await coordinator.drainPendingEvents()
            #expect(ctrl.globalInputTargetID == nil, "[\(scenario.rawValue)] 抢占后队列内旧点击不得复活授权")
            #expect(devB.transport.receivedCommands.isEmpty, "[\(scenario.rawValue)] 抢占后队列内旧点击必须 0 补发，实际=\(devB.transport.receivedCommands.count)")
        }

        // 补充验证：主→副→主 & 失焦→重聚焦 快速来回后，旧滞留点击仍 0 补发；而之后新入队的合法选择+点击必须正常 +1！
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coordinator = rig.coordinator
        let devB = ctrl.deviceB
        let pB = OfflineWorkspaceEventCoordinator.PointerPayload(
            windowID: .main,
            surfaceID: rig.surfaceB,
            deviceID: devB.id,
            viewPoint: center,
            viewport: rig.viewport,
            clickCount: 1
        )

        coordinator.dispatchPointerDown(pB)
        coordinator.dispatchPointerUp(pB)
        coordinator.dispatchPointerDown(pB)
        coordinator.dispatchPointerUp(pB)
        coordinator.dispatchWindowActivated(.secondary)
        coordinator.dispatchWindowActivated(.main)
        await coordinator.drainPendingEvents()
        #expect(ctrl.globalInputTargetID == nil, "主→副→主快速来回后，旧滞留点击不得复活授权")
        #expect(devB.transport.receivedCommands.isEmpty, "主→副→主快速来回后，旧滞留点击必须 0 补发")

        // 撤权与恢复就绪后的合法新操作不得被吞：先首击选 B（0 发），再独立点击 B（恰 +1）。
        coordinator.dispatchPointerDown(pB)
        coordinator.dispatchPointerUp(pB)
        coordinator.dispatchPointerDown(pB)
        coordinator.dispatchPointerUp(pB)
        await coordinator.drainPendingEvents()
        // 补充验证：失焦→重聚焦快速来回后旧滞留点击仍 0 补发；仅 B 断线期间不误清 A 的合法队列！
        coordinator.dispatchPointerDown(pB)
        coordinator.dispatchPointerUp(pB)
        coordinator.dispatchApplicationActiveChanged(false)
        coordinator.dispatchApplicationActiveChanged(true)
        await coordinator.drainPendingEvents()
        #expect(ctrl.globalInputTargetID == nil)
        #expect(devB.transport.receivedCommands.count == 1)

        // 合法选择 A 后，A 队列中排入点击同时仅 B 模拟断线 -> 精准作用域失效绝不误清 A 的有效点击！
        let pA = OfflineWorkspaceEventCoordinator.PointerPayload(
            windowID: .main,
            surfaceID: rig.surfaceA,
            deviceID: ctrl.deviceA.id,
            viewPoint: center,
            viewport: rig.viewport,
            clickCount: 1
        )
        coordinator.dispatchPointerDown(pA)
        coordinator.dispatchPointerUp(pA)
        await coordinator.drainPendingEvents()
        #expect(ctrl.globalInputTargetID == ctrl.deviceA.id)

        coordinator.dispatchPointerDown(pA)
        coordinator.dispatchPointerUp(pA)
        coordinator.dispatchSimulateDisconnect(deviceID: devB.id)
        await coordinator.drainPendingEvents()
        #expect(ctrl.deviceA.transport.receivedCommands.count == 1, "仅 B 断线绝不得误清 A 队列中的合法点击")
    }

    // MARK: - 7. Trace Probe 2 [P1-R2-2]：双向 C 跨窗迁移挂起期间新窗口绑定不得被抹除

    @Test("Trace 探针 [P1-R2-2] 关副窗与重开副窗双向迁移：过渡期新窗口绑定与首帧回执完整保留，A/B 零中断且 C 永久只读")
    @MainActor
    func r2_traceProbe2_p1_r2_2_bidirectionalCMigrationPreservesNewWindowBinding() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let devC = ctrl.deviceC
        let center = CGPoint(x: 200, y: 320)

        // 先在 A 上点 1 次建立基线计数。
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        let aGenBefore = devA.session.currentSnapshot.session.generation
        let bGenBefore = devB.session.currentSnapshot.session.generation
        #expect(devA.transport.receivedCommands.count == 1)

        // 方向 1：关副窗（.secondary -> .main），在 closeSecondaryWindow 的 await 挂起窗口内，主窗立即建立新绑定！
        let closeTask = Task { @MainActor in
            await ctrl.closeSecondaryWindow()
        }
        await Task.yield()
        #expect(ctrl.deviceC.displayGroupID == DisplayGroup.mainDisplayID)
        let mainSurfaceForC = UUID()
        let newMainBinding = ctrl.bindSurfaceSynchronously(windowID: .main, surfaceID: mainSurfaceForC, bindingGeneration: 2, deviceID: devC.id)
        await closeTask.value

        #expect(ctrl.currentSurfaceBinding(for: devC.id) == newMainBinding, "关副窗迁移完成时不得抹除主窗已建立的新绑定")
        #expect(devC.session.currentSnapshot.expectedSurfaceBinding == newMainBinding)
        #expect(await rig.present(devC.id, binding: newMainBinding) == true)

        // 方向 2：重开副窗（.main -> .secondary），在 reopenSecondaryWindow 的 await 挂起窗口内，副窗立即建立新绑定！
        let reopenTask = Task { @MainActor in
            await ctrl.reopenSecondaryWindow(isColdStart: false)
        }
        await Task.yield()
        #expect(ctrl.deviceC.displayGroupID == WorkspaceWindowID.secondaryDisplayID)
        let secSurfaceForC = UUID()
        let newSecBinding = ctrl.bindSurfaceSynchronously(windowID: .secondary, surfaceID: secSurfaceForC, bindingGeneration: 3, deviceID: devC.id)
        await reopenTask.value

        #expect(ctrl.currentSurfaceBinding(for: devC.id) == newSecBinding, "重开副窗迁移完成时不得抹除副窗已建立的新绑定")
        #expect(devC.session.currentSnapshot.expectedSurfaceBinding == newSecBinding)
        #expect(await rig.present(devC.id, binding: newSecBinding) == true)

        // A/B 代次与计数零中断，C 全程永久只读。
        #expect(devA.session.currentSnapshot.session.generation == aGenBefore)
        #expect(devB.session.currentSnapshot.session.generation == bGenBefore)
        #expect(devA.transport.receivedCommands.count == 1)
        #expect(devC.isPermanentlyViewOnly == true)
        #expect(devC.session.currentSnapshot.isViewOnly == true)
    }

    // MARK: - 8. Trace Probe 3 [P1-R2-3]：旋转后在途旧方向帧不得反翻方向或推高 geometryID 锁死门禁

    @Test("Trace 探针 [P1-R2-3] 旋转后在途旧方向帧被拒收，生产者与会话 geometryID 保持一致，新方向帧可正常呈现解锁")
    @MainActor
    func r2_traceProbe3_p1_r2_3_inFlightOldOrientationFrameAfterRotationMustNotLockGeometryID() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let devA = ctrl.deviceA
        let bindingA = try #require(ctrl.currentSurfaceBinding(for: devA.id))
        let sessionKey = devA.session.currentSnapshot.session
        let preRotateGeo = try #require(devA.session.currentSnapshot.latestFrame?.geometryID)

        // 1. 旋转 A 至 landscape90 -> 会话 geometryID 推进至 preRotateGeo + 1。
        let rotatedFrame = try #require(await ctrl.rotateDevice(devA.id))
        let producerTargetGeo = rotatedFrame.geometryID
        #expect(producerTargetGeo == preRotateGeo + 1)
        #expect(rotatedFrame.orientation == .landscape90)

        // 2. 模拟旋转前已发出、晚到的旧方向（portrait0）在途帧回调抵达 DeviceSession.acceptFrameMetadata！
        //    （在 966f300 上，这帧会把 orientation 翻回 portrait0 并把 geometryID 推高到 3，随后新方向帧又推高到 4，永久失配 producerTargetGeo=2！）
        rig.clock.advance(seconds: 0.005)
        _ = await devA.session.acceptFrameMetadata(
            session: sessionKey,
            frameID: rotatedFrame.frameID - 1, // 旋转前发出的落后帧号
            sourceSize: devA.nativeSize,
            orientation: .portrait0,
            receivedAtNanoseconds: rig.clock.nowNanoseconds()
        )

        // 3. 生产者按新方向 landscape90 与 producerTargetGeo 产出下一帧并送达元数据 + 呈现回执。
        rig.clock.advance(seconds: 0.01)
        let freshFrame = try #require(await devA.session.acceptFrameMetadata(
            session: sessionKey,
            frameID: rotatedFrame.frameID + 1,
            sourceSize: devA.nativeSize,
            orientation: .landscape90,
            receivedAtNanoseconds: rig.clock.nowNanoseconds()
        ))

        #expect(freshFrame.geometryID == producerTargetGeo, "在途旧方向帧不得推高会话 geometryID（producerGeo=\(producerTargetGeo), sessionGeo=\(freshFrame.geometryID)）")
        #expect(freshFrame.orientation == .landscape90)

        rig.clock.advance(seconds: 0.004)
        let submitNS = rig.clock.nowNanoseconds()
        rig.clock.advance(seconds: 0.004)
        let presentNS = rig.clock.nowNanoseconds()
        let receipt = PresentationReceipt(
            binding: bindingA,
            session: sessionKey,
            frameID: freshFrame.frameID,
            geometryID: producerTargetGeo,
            producedAtNanoseconds: freshFrame.producedAtNanoseconds,
            submittedAtNanoseconds: submitNS,
            presentedAtNanoseconds: presentNS
        )
        #expect(await ctrl.receivePresentationReceipt(receipt) == true, "匹配新方向与 producerTargetGeo 的呈现回执必须被接受")
        #expect(devA.session.currentSnapshot.hasValidPresentationForCurrentSession == true)

        // 旋转呈现完成后，重新首击选定并独立点击，仅新几何操作生效。
        let center = CGPoint(x: 200, y: 320)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(devA.transport.receivedCommands.isEmpty)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(devA.transport.receivedCommands.count == 1)
        #expect(devA.transport.receivedCommands.last?.geometryID == producerTargetGeo)
    }

    // MARK: - 9. Trace [P2-R2-4]：UI 快照单调性（旧授权快照绝不覆盖更新的同步撤权快照）

    @Test("Trace [P2-R2-4] DeviceSession.publishSnapshotOnly 单调性：较旧授权快照绝不覆盖更新的同步撤权快照")
    @MainActor
    func r2_traceProbe4_p2_r2_4_snapshotMonotonicityAgainstConcurrentSyncRevoke() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let devA = rig.controller.deviceA

        // 确定性注入：在 grantInputAuthorization 释放 permitBox 锁之后、写 snapshotLock 之前，
        // 同步执行 revokeAuthorizationSynchronously（推进 authorizationSequence 且置 isInputAuthorized = false）。
        let hookState = OSAllocatedUnfairLock(initialState: (didInject: false, revokedSeq: UInt64(0)))
        devA.session.setBeforePublishSnapshotHook {
            let shouldInject = hookState.withLock { state -> Bool in
                guard !state.didInject else { return false }
                state.didInject = true
                return true
            }
            guard shouldInject else { return }
            let seq = devA.session.revokeAuthorizationSynchronously(endActiveGestureIfTrusted: false)
            hookState.withLock { $0.revokedSeq = seq }
        }

        let preGrant = devA.session.currentPermitSnapshot
        let grantedSeq = try #require(await devA.session.grantInputAuthorization(
            owner: .localUser,
            expectedSession: preGrant.session,
            expectedConnectionEpoch: preGrant.connectionEpoch,
            expectedAuthorizationSequence: preGrant.authorizationSequence
        ))
        devA.session.setBeforePublishSnapshotHook(nil)

        let (didInjectRevoke, revokedSeq) = hookState.withLock { ($0.didInject, $0.revokedSeq) }
        #expect(didInjectRevoke == true)
        #expect(revokedSeq > grantedSeq)
        let snap = devA.session.currentSnapshot
        #expect(snap.isInputAuthorized == false, "旧授权快照（isInputAuthorized=true）绝不能覆盖更新的同步撤权快照")
        #expect(snap.authorizationSequence == revokedSeq, "快照授权序号必须单调保持最新撤权水位")
    }
}
