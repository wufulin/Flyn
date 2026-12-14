import CoreGraphics
import DeviceCore
import Foundation
import Testing

/// FLYN-006 第四轮精准修复回归集（零 `sleep`，全部直驱 `DeviceCore` 生产路径）：
/// - ① `R4-A2`：消除同一选择在入队与消费阶段重复推进 `globalInteractionEpoch` 导致的快速重选丢击（含只读 C 与清空选择 `nil` 同源分支）；
/// - ② `R4-B`：生产级不可变截图回调句柄（`makeScreenshotSheetCallbacks`）跨副窗关重开与同窗换图零误关新图；
/// - ③ `R4-C1`：普通窗口 Sheet 仅限本窗作用域，不误撤持续激活主窗的 A，同时保留四类全局撤权不变。
@Suite("FLYN-006 第四轮精准修复回归集（R4-A2 / R4-B / R4-C1）")
struct FLYN007Round4RegressionTests {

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
        func click(window: WorkspaceWindowID, surface: UUID, deviceID: UUID, at point: CGPoint, clickCount: Int = 1) async {
            let p = OfflineWorkspaceEventCoordinator.PointerPayload(
                windowID: window,
                surfaceID: surface,
                deviceID: deviceID,
                viewPoint: point,
                viewport: viewport,
                clickCount: clickCount
            )
            coordinator.dispatchPointerDown(p)
            coordinator.dispatchPointerUp(p)
            await coordinator.drainPendingEvents()
        }
    }

    @MainActor
    private func makeRig() async -> Rig {
        let clock = ManualClock(initialNanoseconds: 30_000_000_000)
        let controller = OfflineWorkspaceController(
            runtimeMode: .offlineDemo,
            sideEffectGateway: OfflineZeroSideEffectGateway(),
            clock: clock
        )
        await controller.bootstrapSessions(produceInitialMetadata: true)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        return Rig(
            clock: clock,
            controller: controller,
            coordinator: coordinator,
            surfaceA: UUID(),
            surfaceB: UUID(),
            surfaceC: UUID(),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 400, height: 640))
        )
    }

    // MARK: - ① R4-A2：入队与消费仅推进一次 globalInteractionEpoch，选 C / 清空选择后立即重选 A 不丢击

    @Test("R4-A2：主窗列表点 C（副窗与归位主窗双拓扑）及清空选择(nil)未排空前立即点 A，旧点击 0 发、代次仅推进 1 次、立即重选成功、再点恰 +1")
    @MainActor
    func r4_a2_selectCAndClearSelection_noDoubleEpochBumpAndNoSwallowedImmediateReselect() async {
        let center = CGPoint(x: 200, y: 320)

        enum Topology: String, CaseIterable {
            case cInSecondary
            case cMigratedToMain
            case clearSelectionNil
        }

        for topology in Topology.allCases {
            let rig = await makeRig()
            await rig.bindAndPresentAll()
            let ctrl = rig.controller
            let coord = rig.coordinator
            let devA = ctrl.deviceA
            let devB = ctrl.deviceB
            let devC = ctrl.deviceC
            let payloadA = OfflineWorkspaceEventCoordinator.PointerPayload(
                windowID: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport
            )

            if topology == .cMigratedToMain {
                coord.dispatchCloseSecondaryWindow()
                await coord.drainPendingEvents()
                #expect(ctrl.deviceC.displayGroupID == DisplayGroup.mainDisplayID)
            }

            // 1) 主窗已选定授权 A。
            await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
            #expect(ctrl.globalInputTargetID == devA.id)
            #expect(devA.session.currentSnapshot.isInputAuthorized == true)
            let epochBefore = ctrl.globalInteractionEpoch

            // 2) 先排入一条选 C / 清空前的旧 A 点击（必须被入队撤权作废为 0 发送）。
            coord.dispatchPointerDown(payloadA)
            coord.dispatchPointerUp(payloadA)

            // 3) 发起主窗列表选 C 或清空选择（nil），验证入队同步撤权且 epoch 仅推进 +1。
            switch topology {
            case .cInSecondary:
                coord.dispatchSelectDevice(devC.id, in: .secondary, from: .main)
            case .cMigratedToMain:
                coord.dispatchSelectDevice(devC.id, in: .main, from: .main)
            case .clearSelectionNil:
                coord.dispatchSelectDevice(nil, in: .main, from: .main)
            }
            let epochAfterEnqueue = ctrl.globalInteractionEpoch
            #expect(epochAfterEnqueue == epochBefore + 1, "[\(topology.rawValue)] 入队同步撤权应推进 globalInteractionEpoch +1")
            #expect(ctrl.globalInputTargetID == nil)
            #expect(devA.session.currentSnapshot.isInputAuthorized == false)

            // 4) 关键边界（R4-A2）：在同一队列尚未排空前，立即独立入队一次 A 的重选点击（down/up），随后统一排空！
            coord.dispatchPointerDown(payloadA)
            coord.dispatchPointerUp(payloadA)
            await coord.drainPendingEvents()

            #expect(
                ctrl.globalInteractionEpoch == epochAfterEnqueue,
                "[\(topology.rawValue)] 消费阶段不得对同一选择重复推进 globalInteractionEpoch"
            )
            #expect(devA.transport.receivedCommands.count == 0, "[\(topology.rawValue)] 选前旧点击与首击重选均应为 0 发送")
            #expect(
                ctrl.globalInputTargetID == devA.id && devA.session.currentSnapshot.isInputAuthorized,
                "[\(topology.rawValue)] 排空后必须已完成 A 的重选授权，不能误吞立即重选点击"
            )

            // 5) 随后再独立点击 A 一次，必须恰收 1 笔！
            await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
            #expect(
                devA.transport.receivedCommands.count == 1,
                "[\(topology.rawValue)] 重选后的独立下一击必须恰收 1 笔（若前一次重选被吞则会变成 0）"
            )

            // 6) 对照排空后重选、正常 A/B 切换与失效来源不污染当前窗。
            switch topology {
            case .cInSecondary:
                coord.dispatchSelectDevice(devC.id, in: .secondary, from: .main)
            case .cMigratedToMain:
                coord.dispatchSelectDevice(devC.id, in: .main, from: .main)
            case .clearSelectionNil:
                coord.dispatchSelectDevice(nil, in: .main, from: .main)
            }
            await coord.drainPendingEvents()
            #expect(ctrl.globalInputTargetID == nil)
            await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
            #expect(ctrl.globalInputTargetID == devA.id)
            #expect(devA.transport.receivedCommands.count == 1)
            await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
            #expect(devA.transport.receivedCommands.count == 2)

            // 正常列表切 B，且失效来源（副窗）不得污染当前主窗 B。
            coord.dispatchSelectDevice(devB.id, in: .main, from: .main)
            await coord.drainPendingEvents()
            #expect(ctrl.globalInputTargetID == devB.id)
            coord.dispatchSelectDevice(devA.id, in: .main, from: .secondary)
            await coord.drainPendingEvents()
            #expect(ctrl.globalInputTargetID == devB.id)
        }
    }

    @Test("R4-A2 挂起授权补充：A 挂起在 onBeforeAuthorizationAwait 时点 C，旧挂起授权与旧点击 0 漏发，立即重选仍可用")
    @MainActor
    func r4_a2_pendingAuthOnA_invalidatedBySelectC_withoutDoubleEpochBump() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coord = rig.coordinator
        let devA = ctrl.deviceA
        let devC = ctrl.deviceC
        let center = CGPoint(x: 200, y: 320)
        let payloadA = OfflineWorkspaceEventCoordinator.PointerPayload(
            windowID: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport
        )

        var releaseGate: CheckedContinuation<Void, Never>?
        ctrl.onBeforeAuthorizationAwait = {
            await withCheckedContinuation { cont in releaseGate = cont }
        }
        coord.dispatchPointerDown(payloadA)
        coord.dispatchPointerUp(payloadA)
        coord.dispatchPointerDown(payloadA)
        coord.dispatchPointerUp(payloadA)
        await Task.yield()
        #expect(releaseGate != nil)

        coord.dispatchSelectDevice(devC.id, in: .secondary, from: .main)
        let epochAfterC = ctrl.globalInteractionEpoch
        // 放行旧挂起前立即排入新重选 A（捕获 epochAfterC）。
        coord.dispatchPointerDown(payloadA)
        coord.dispatchPointerUp(payloadA)

        ctrl.onBeforeAuthorizationAwait = nil
        releaseGate?.resume()
        await coord.drainPendingEvents()

        #expect(ctrl.globalInteractionEpoch == epochAfterC)
        #expect(devA.transport.receivedCommands.isEmpty, "挂起旧授权与旧排队点击均须为 0 发，新重选本身亦为 0 发")
        #expect(ctrl.globalInputTargetID == devA.id && devA.session.currentSnapshot.isInputAuthorized)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(devA.transport.receivedCommands.count == 1)
    }

    // MARK: - ② R4-B：生产不可变截图回调句柄（makeScreenshotSheetCallbacks）跨副窗关重开、同窗换图与双窗并存

    @Test("R4-B：通过生产回调生成器保留 C1/M1 的真实 setNil/onDismiss/closeButton，跨副窗关重开与同窗换图绝不误关 C2/M2，双窗正反序关闭零残留")
    @MainActor
    func r4_b_productionScreenshotCallbacks_immutableCaptureAcrossReopenAndReplaceAndDualWindow() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coord = rig.coordinator
        let devA = ctrl.deviceA
        let devC = ctrl.deviceC
        let snapA = try #require(devA.session.currentSnapshot.latestFrame)
        let snapC = try #require(devC.session.currentSnapshot.latestFrame)

        // 1) 副窗展示 C1 并通过生产回调生成器保留 C1 的真实 setNil / onDismiss / closeButton 回调。
        let presC1 = try #require(coord.dispatchPresentScreenshot(of: devC.id, snapshot: snapC, in: .secondary))
        let callbacksC1 = coord.makeScreenshotSheetCallbacks(for: .secondary, presentationID: presC1.id)
        #expect(ctrl.screenshotPreview(in: .secondary)?.id == presC1.id)
        #expect(ctrl.isModalPresented(in: .secondary) == true)

        // 2) 关副窗 -> 重开副窗 -> 展示新 C2 并生成 C2 回调。
        coord.dispatchCloseSecondaryWindow()
        await coord.drainPendingEvents()
        #expect(ctrl.screenshotPreview(in: .secondary) == nil)
        #expect(ctrl.isModalPresented(in: .secondary) == false)

        coord.dispatchReopenSecondaryWindow(isColdStart: false)
        await coord.drainPendingEvents()
        let presC2 = try #require(coord.dispatchPresentScreenshot(of: devC.id, snapshot: snapC, in: .secondary))
        let callbacksC2 = coord.makeScreenshotSheetCallbacks(for: .secondary, presentationID: presC2.id)
        #expect(presC2.id != presC1.id)
        #expect(ctrl.screenshotPreview(in: .secondary)?.id == presC2.id)
        #expect(ctrl.isModalPresented(in: .secondary) == true)

        // 3) 依次触发已保留的 C1 真实 setNil、onDismiss 与 closeButton -> 全部必须幂等返回 false，C2 与副窗阻断完好保留！
        #expect(callbacksC1.onBindingSetNil() == false, "C1 迟到 setNil 不得误关新图 C2")
        #expect(callbacksC1.onDismiss() == false, "C1 迟到 onDismiss 不得误关新图 C2")
        #expect(callbacksC1.onCloseButton() == false, "C1 迟到 closeButton 不得误关新图 C2")
        #expect(ctrl.screenshotPreview(in: .secondary)?.id == presC2.id)
        #expect(ctrl.isModalPresented(in: .secondary) == true)

        // 4) 触发 C2 的真实关闭回调 -> C2 关闭、无残留阻断，重复触发幂等。
        #expect(callbacksC2.onBindingSetNil() == true)
        #expect(callbacksC2.onDismiss() == false)
        #expect(ctrl.screenshotPreview(in: .secondary) == nil)
        #expect(ctrl.isModalPresented(in: .secondary) == false)

        // 5) 同窗换图（M1 -> M2）：保留 M1 回调，替换为 M2 后触发 M1 全部真实回调 -> M2 与主窗阻断完好，再关 M2 清零。
        let presM1 = try #require(coord.dispatchPresentScreenshot(of: devA.id, snapshot: snapA, in: .main))
        let callbacksM1 = coord.makeScreenshotSheetCallbacks(for: .main, presentationID: presM1.id)
        let presM2 = try #require(coord.dispatchPresentScreenshot(of: devA.id, snapshot: snapA, in: .main))
        let callbacksM2 = coord.makeScreenshotSheetCallbacks(for: .main, presentationID: presM2.id)
        #expect(presM2.id != presM1.id)
        #expect(ctrl.screenshotPreview(in: .main)?.id == presM2.id)

        #expect(callbacksM1.onBindingSetNil() == false, "同窗换图后 M1 迟到 setNil 不得误关 M2")
        #expect(callbacksM1.onDismiss() == false, "同窗换图后 M1 迟到 onDismiss 不得误关 M2")
        #expect(ctrl.screenshotPreview(in: .main)?.id == presM2.id)
        #expect(ctrl.isModalPresented(in: .main) == true)

        #expect(callbacksM2.onCloseButton() == true)
        #expect(ctrl.screenshotPreview(in: .main) == nil)
        #expect(ctrl.isModalPresented(in: .main) == false)

        // 6) 双窗并存（主窗 A + 副窗 C）正序关闭与反序关闭零串窗、零残留阻断。
        let dualMain1 = try #require(coord.dispatchPresentScreenshot(of: devA.id, snapshot: snapA, in: .main))
        let cbMain1 = coord.makeScreenshotSheetCallbacks(for: .main, presentationID: dualMain1.id)
        let dualSec1 = try #require(coord.dispatchPresentScreenshot(of: devC.id, snapshot: snapC, in: .secondary))
        let cbSec1 = coord.makeScreenshotSheetCallbacks(for: .secondary, presentationID: dualSec1.id)
        #expect(ctrl.screenshotPreview(in: .main)?.id == dualMain1.id)
        #expect(ctrl.screenshotPreview(in: .secondary)?.id == dualSec1.id)

        // 正序：先主后副
        #expect(cbMain1.onCloseButton() == true)
        #expect(ctrl.isModalPresented(in: .main) == false)
        #expect(ctrl.screenshotPreview(in: .secondary)?.id == dualSec1.id)
        #expect(ctrl.isModalPresented(in: .secondary) == true)
        #expect(cbSec1.onCloseButton() == true)
        #expect(ctrl.isModalPresented(in: .secondary) == false)

        // 反序：先副后主
        let dualMain2 = try #require(coord.dispatchPresentScreenshot(of: devA.id, snapshot: snapA, in: .main))
        let cbMain2 = coord.makeScreenshotSheetCallbacks(for: .main, presentationID: dualMain2.id)
        let dualSec2 = try #require(coord.dispatchPresentScreenshot(of: devC.id, snapshot: snapC, in: .secondary))
        let cbSec2 = coord.makeScreenshotSheetCallbacks(for: .secondary, presentationID: dualSec2.id)
        #expect(cbSec2.onBindingSetNil() == true)
        #expect(ctrl.isModalPresented(in: .secondary) == false)
        #expect(ctrl.screenshotPreview(in: .main)?.id == dualMain2.id)
        #expect(ctrl.isModalPresented(in: .main) == true)
        #expect(cbMain2.onBindingSetNil() == true)
        #expect(ctrl.isModalPresented(in: .main) == false)
    }

    // MARK: - ③ R4-C1：普通窗口 Sheet 仅限本窗作用域，不误撤持续激活主窗的 A；全局撤权四项不变

    @Test("R4-C1：主窗持续激活且 A 按住或排队点击时，副窗打开普通 Sheet 不得误撤或打断主窗 A；四项全局撤权仍同步撤权且无自动恢复")
    @MainActor
    func r4_c1_secondaryNormalSheetPreservesActiveMainA_whileGlobalPreemptionsStillRevoke() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coord = rig.coordinator
        let devA = ctrl.deviceA
        let devC = ctrl.deviceC
        let center = CGPoint(x: 200, y: 320)
        let snapC = try #require(devC.session.currentSnapshot.latestFrame)
        let payloadA = OfflineWorkspaceEventCoordinator.PointerPayload(
            windowID: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport
        )

        // 1) 主窗持续激活，选定 A 并按下（进入 .armed）。
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.activeWindowID == .main)
        #expect(ctrl.globalInputTargetID == devA.id)

        coord.dispatchPointerDown(payloadA)
        await coord.drainPendingEvents()

        // 2) 无切窗、无显式选 C：仅在副窗到达普通局部 Sheet（截图预览）。
        let presC = try #require(coord.dispatchPresentScreenshot(of: devC.id, snapshot: snapC, in: .secondary))
        #expect(ctrl.isModalPresented(in: .secondary) == true)
        #expect(ctrl.isModalPresented(in: .main) == false)
        #expect(ctrl.globalInputTargetID == devA.id, "副窗普通 Sheet 不得跨窗误撤持续激活主窗的 A")
        #expect(devA.session.currentSnapshot.isInputAuthorized == true)

        // A 原位抬起必须恰收 1 笔（手势未被副窗局部 Sheet 打断）！
        coord.dispatchPointerUp(payloadA)
        await coord.drainPendingEvents()
        #expect(devA.transport.receivedCommands.count == 1, "副窗普通 Sheet 不得打断主窗 A 正在进行的有效按压")

        // 3) 排队中的主窗 A 点击跨越副窗普通离线边界 Sheet 亦正常完成（恰 +1）。
        #expect(coord.dispatchDismissScreenshot(in: .secondary, presentationID: presC.id) == true)
        coord.dispatchPointerDown(payloadA)
        coord.dispatchPointerUp(payloadA)
        coord.dispatchPresentOfflineBoundaryInfo(in: .secondary)
        await coord.drainPendingEvents()
        #expect(ctrl.isModalPresented(in: .secondary) == true)
        #expect(ctrl.isModalPresented(in: .main) == false)
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(devA.transport.receivedCommands.count == 2, "副窗普通 Sheet 不得作废主窗排队有效点击")
        coord.dispatchDismissOfflineBoundaryInfo(in: .secondary)

        // 4) 对照四项全局撤权（全部仍同步撤权、推进 globalInteractionEpoch 且退出不自动恢复）：
        // 4a. 实际切窗至副窗
        coord.dispatchWindowActivated(.secondary)
        #expect(ctrl.globalInputTargetID == nil)
        #expect(devA.session.currentSnapshot.isInputAuthorized == false)
        coord.dispatchWindowActivated(.main)
        await coord.drainPendingEvents()
        #expect(ctrl.globalInputTargetID == nil, "回主窗不得自动恢复输入权")

        // 4b. 显式列表选 C
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        coord.dispatchSelectDevice(devC.id, in: .secondary, from: .main)
        #expect(ctrl.globalInputTargetID == nil)
        await coord.drainPendingEvents()
        #expect(ctrl.globalInputTargetID == nil)

        // 4c. 应用失焦
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        coord.dispatchApplicationActiveChanged(false)
        #expect(ctrl.globalInputTargetID == nil)
        coord.dispatchApplicationActiveChanged(true)
        await coord.drainPendingEvents()
        #expect(ctrl.globalInputTargetID == nil, "重获应用焦点不得自动恢复输入权")

        // 4d. 应用级系统模态
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        coord.dispatchApplicationModalChanged(true)
        #expect(ctrl.globalInputTargetID == nil)
        coord.dispatchApplicationModalChanged(false)
        await coord.drainPendingEvents()
        #expect(ctrl.globalInputTargetID == nil, "退出应用级系统模态不得自动恢复输入权")
    }
}
