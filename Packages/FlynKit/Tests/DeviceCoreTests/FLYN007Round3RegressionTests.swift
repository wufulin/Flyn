import CoreGraphics
import DeviceCore
import Foundation
import Testing

/// FLYN-006 第三轮精准修复生产路径回归套件（零 `sleep`，全部直驱 `DeviceCore` 生产协调器，零替身）：
/// - ① 统一列表与画面选择撤权（严格区分发起窗 `sourceWindow` vs 设备展示窗 `deviceWindow`）；
/// - ② 按窗 + 按 `presentationID` + 按 `windowSessionGeneration` 的内存截图与弹层状态机（正反序关闭、同窗/副窗关开后迟到关闭与异步交付、同窗多弹层并存）；
/// - ③ 应用级系统模态（`isApplicationModalPresented`）与普通窗口 Sheet 严格分离 + 主窗 `M` 图标状态独立。
@Suite("FLYN-006 第三轮精准修复回归集（① 列表撤权 / ② 按窗按 ID 截图弹层 / ③ 应用级模态与主窗 M）")
struct FLYN007Round3RegressionTests {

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

    // MARK: - ① 统一列表与画面选择的撤权规则（sourceWindow vs deviceWindow）

    @Test("R3 ①A：主窗列表点副窗归属的 C 立即同步撤权 A、不伪造副窗激活、首点 A 仅重选 0 发、下一独立点击恰 +1")
    @MainActor
    func r3_item1_mainConsoleClickSecondaryC_revokesSynchronouslyAndKeepsMainActive() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coord = rig.coordinator
        let devA = ctrl.deviceA
        let devB = ctrl.deviceB
        let devC = ctrl.deviceC
        let center = CGPoint(x: 200, y: 320)

        // 1) 主窗活动且副窗已开，选定 A。
        #expect(ctrl.windowState(for: .secondary).isOpen == true)
        #expect(ctrl.activeWindowID == .main)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(devA.session.currentSnapshot.isInputAuthorized == true)

        // 2) 按 WorkspaceViewModel.selectDeviceFromConsole(C.id) 真实传参：deviceWindow = .secondary, sourceWindow = .main。
        coord.dispatchSelectDevice(devC.id, in: .secondary, from: .main)
        // 同步当下即已撤权，且绝不伪造 activeWindowID == .secondary！
        #expect(ctrl.activeWindowID == .main, "主窗列表点副窗 C 绝不能伪造副窗激活")
        #expect(ctrl.globalInputTargetID == nil, "入队当下即须同步撤权 A")
        #expect(devA.session.currentSnapshot.isInputAuthorized == false)
        await coord.drainPendingEvents()
        #expect(ctrl.activeWindowID == .main)
        #expect(ctrl.globalInputTargetID == nil)

        // 3) 重复点 C 仍保持干净撤销，不伪造激活副窗。
        coord.dispatchSelectDevice(devC.id, in: .secondary, from: .main)
        await coord.drainPendingEvents()
        #expect(ctrl.activeWindowID == .main)
        #expect(ctrl.globalInputTargetID == nil)

        // 4) 撤权后首击 A 仅重选（0 发），下一独立点击恰 +1。
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(devA.transport.receivedCommands.count == 0)

        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(devA.transport.receivedCommands.count == 1)

        // 5) 主窗列表切 B（sourceWindow=.main, deviceWindow=.main）与副窗激活严格分离；切 B 后正常点 B +1。
        coord.dispatchSelectDevice(devB.id, in: .main, from: .main)
        await coord.drainPendingEvents()
        #expect(ctrl.activeWindowID == .main)
        #expect(ctrl.globalInputTargetID == devB.id)
        #expect(devA.session.currentSnapshot.isInputAuthorized == false)
        await rig.click(window: .main, surface: rig.surfaceB, deviceID: devB.id, at: center)
        #expect(devB.transport.receivedCommands.count == 1)

        // 6) 失效/非活动来源窗发出的选择绝不能污染当前活动目标 B！
        coord.dispatchSelectDevice(devA.id, in: .main, from: .secondary)
        coord.dispatchSelectDevice(devC.id, in: .secondary, from: .secondary)
        await coord.drainPendingEvents()
        #expect(ctrl.globalInputTargetID == devB.id, "非活动副窗的过时选择不得污染主窗已授权目标 B")
        #expect(devB.session.currentSnapshot.isInputAuthorized == true)
    }

    @Test("R3 ①B：A 按住与挂起授权及排队点击跨越主窗列表点 C（含关副窗迁回主窗后）全部 0 漏发，恢复后新点击正常")
    @MainActor
    func r3_item1_armedAndPendingAndQueuedA_invalidatedByMainConsoleClickC() async {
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

        // 1) A 按住（.armed）期间主窗列表点副窗 C -> 原位抬起收 0！
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)

        coord.dispatchPointerDown(payloadA)
        await coord.drainPendingEvents() // 此时 A 处于 .armed
        coord.dispatchSelectDevice(devC.id, in: .secondary, from: .main)
        coord.dispatchPointerUp(payloadA)
        await coord.drainPendingEvents()
        #expect(ctrl.globalInputTargetID == nil)
        #expect(devA.transport.receivedCommands.isEmpty, "A 按住期间主窗列表点 C，抬起必须收 0")

        // 2) A 挂起在 onBeforeAuthorizationAwait + 滞留排队点击 A，期间主窗列表点副窗 C -> 0 授权 0 收包！
        var releaseGate1: CheckedContinuation<Void, Never>?
        ctrl.onBeforeAuthorizationAwait = {
            await withCheckedContinuation { cont in releaseGate1 = cont }
        }
        coord.dispatchPointerDown(payloadA)
        coord.dispatchPointerUp(payloadA)
        coord.dispatchPointerDown(payloadA)
        coord.dispatchPointerUp(payloadA)
        await Task.yield()
        #expect(releaseGate1 != nil)

        coord.dispatchSelectDevice(devC.id, in: .secondary, from: .main)
        ctrl.onBeforeAuthorizationAwait = nil
        releaseGate1?.resume()
        await coord.drainPendingEvents()

        #expect(ctrl.globalInputTargetID == nil)
        #expect(devA.session.currentSnapshot.isInputAuthorized == false)
        #expect(devA.transport.receivedCommands.isEmpty)

        // 3) 关副窗 C 迁回主窗后，同样测试挂起授权 + 主窗列表点 C（deviceWindow=.main, sourceWindow=.main）-> 0 授权 0 收包！
        coord.dispatchCloseSecondaryWindow()
        await coord.drainPendingEvents()
        #expect(ctrl.deviceC.displayGroupID == DisplayGroup.mainDisplayID)

        var releaseGate2: CheckedContinuation<Void, Never>?
        ctrl.onBeforeAuthorizationAwait = {
            await withCheckedContinuation { cont in releaseGate2 = cont }
        }
        coord.dispatchPointerDown(payloadA)
        coord.dispatchPointerUp(payloadA)
        coord.dispatchPointerDown(payloadA)
        coord.dispatchPointerUp(payloadA)
        await Task.yield()
        #expect(releaseGate2 != nil)

        coord.dispatchSelectDevice(devC.id, in: .main, from: .main)
        ctrl.onBeforeAuthorizationAwait = nil
        releaseGate2?.resume()
        await coord.drainPendingEvents()

        #expect(ctrl.globalInputTargetID == nil)
        #expect(devA.session.currentSnapshot.isInputAuthorized == false)
        #expect(devA.transport.receivedCommands.isEmpty)

        // 4) 恢复后的合法新输入不被吞：首击选 A（0），再击恰 +1。
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(devA.transport.receivedCommands.count == 0)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(devA.transport.receivedCommands.count == 1)
    }

    // MARK: - ② 按窗 + 按本次呈现标识（ID）匹配的内存截图、关闭操作与弹层阻断（生产代码直测）

    @Test("R3 ②A：双窗独立截图并存、正反序关闭、同窗多弹层共存均零串窗、零残留阻断")
    @MainActor
    func r3_item2_dualWindowScreenshots_forwardReverseDismiss_andMultiModalCoexistence() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coord = rig.coordinator
        let devA = ctrl.deviceA
        let devC = ctrl.deviceC
        let center = CGPoint(x: 200, y: 320)
        let snapA = try #require(devA.session.currentSnapshot.latestFrame)
        let snapC = try #require(devC.session.currentSnapshot.latestFrame)

        // 1) 主窗截 A + 副窗截 C 同时存在，零覆盖、零串窗。
        let pA1 = try #require(coord.dispatchPresentScreenshot(of: devA.id, snapshot: snapA, in: .main))
        let pC1 = try #require(coord.dispatchPresentScreenshot(of: devC.id, snapshot: snapC, in: .secondary))
        #expect(ctrl.screenshotPreview(in: .main)?.id == pA1.id)
        #expect(ctrl.screenshotPreview(in: .secondary)?.id == pC1.id)
        #expect(ctrl.isModalPresented(in: .main) == true)
        #expect(ctrl.isModalPresented(in: .secondary) == true)

        // 2) 正序关闭（先主后副）：关主窗后主窗可立即操作，副窗保持原图与阻断。
        #expect(coord.dispatchDismissScreenshot(in: .main, presentationID: pA1.id) == true)
        #expect(ctrl.screenshotPreview(in: .main) == nil)
        #expect(ctrl.isModalPresented(in: .main) == false)
        #expect(ctrl.screenshotPreview(in: .secondary)?.id == pC1.id)
        #expect(ctrl.isModalPresented(in: .secondary) == true)

        #expect(coord.dispatchDismissScreenshot(in: .secondary, presentationID: pC1.id) == true)
        #expect(ctrl.screenshotPreview(in: .secondary) == nil)
        #expect(ctrl.isModalPresented(in: .secondary) == false)

        // 3) 反序关闭（先副后主）：关副窗截图绝不清除主窗截图，再关主窗后零残留阻断、主窗恢复可点击。
        let pA2 = try #require(coord.dispatchPresentScreenshot(of: devA.id, snapshot: snapA, in: .main))
        let pC2 = try #require(coord.dispatchPresentScreenshot(of: devC.id, snapshot: snapC, in: .secondary))
        #expect(coord.dispatchDismissScreenshot(in: .secondary, presentationID: pC2.id) == true)
        #expect(ctrl.isModalPresented(in: .secondary) == false)
        #expect(ctrl.screenshotPreview(in: .main)?.id == pA2.id)
        #expect(ctrl.isModalPresented(in: .main) == true)

        #expect(coord.dispatchDismissScreenshot(in: .main, presentationID: pA2.id) == true)
        #expect(ctrl.isModalPresented(in: .main) == false)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(devA.transport.receivedCommands.count == 1)

        // 4) 同窗同时存在截图与 offlineBoundary 弹层：先关一项绝不误清另一项阻断，全关后才解除阻断。
        let pA3 = try #require(coord.dispatchPresentScreenshot(of: devA.id, snapshot: snapA, in: .main))
        coord.dispatchPresentOfflineBoundaryInfo(in: .main)
        #expect(ctrl.isModalPresented(in: .main) == true)

        #expect(coord.dispatchDismissScreenshot(in: .main, presentationID: pA3.id) == true)
        #expect(ctrl.screenshotPreview(in: .main) == nil)
        #expect(ctrl.isOfflineBoundaryPresented(in: .main) == true)
        #expect(ctrl.isModalPresented(in: .main) == true, "同窗仍有 offlineBoundary 时，关截图不得解除主窗阻断")

        coord.dispatchDismissOfflineBoundaryInfo(in: .main)
        #expect(ctrl.isModalPresented(in: .main) == false)
    }

    @Test("R3 ②B：同窗重开新图与副窗关开后，旧 presentationID 迟到关闭与旧异步截图完成均幂等忽略")
    @MainActor
    func r3_item2_staleDismissAndLateAsyncCompletion_idempotentlyIgnoredAcrossReopen() async throws {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coord = rig.coordinator
        let devA = ctrl.deviceA
        let devC = ctrl.deviceC
        let snapA = try #require(devA.session.currentSnapshot.latestFrame)
        let snapC = try #require(devC.session.currentSnapshot.latestFrame)

        // 1) 同窗先后发起两次异步截图：新请求完成后，旧请求异步迟到完成 & 旧 ID 迟到关闭均幂等忽略。
        let tokenOldA = try #require(coord.dispatchBeginScreenshotCapture(of: devA.id, in: .main))
        let tokenNewA = try #require(coord.dispatchBeginScreenshotCapture(of: devA.id, in: .main))
        let newPresA = try #require(coord.dispatchCompleteScreenshotCapture(tokenNewA, snapshot: snapA))
        #expect(ctrl.screenshotPreview(in: .main)?.id == newPresA.id)

        // 旧异步完成迟到 -> 拒绝（返回 nil），不覆盖新图。
        #expect(coord.dispatchCompleteScreenshotCapture(tokenOldA, snapshot: snapA) == nil)
        #expect(ctrl.screenshotPreview(in: .main)?.id == newPresA.id)
        #expect(ctrl.isModalPresented(in: .main) == true)

        // 旧 ID 迟到 onDismiss -> 返回 false，不关闭新图也不解除阻断！
        #expect(coord.dispatchDismissScreenshot(in: .main, presentationID: tokenOldA.presentationID) == false)
        #expect(ctrl.screenshotPreview(in: .main)?.id == newPresA.id)
        #expect(ctrl.isModalPresented(in: .main) == true)

        // 2) 副窗发起异步截图与打开预览后关闭副窗：仅清理 .secondary，绝不误伤 .main 的 newPresA！
        let preCloseTokenC = try #require(coord.dispatchBeginScreenshotCapture(of: devC.id, in: .secondary))
        let preClosePresC = try #require(coord.dispatchCompleteScreenshotCapture(preCloseTokenC, snapshot: snapC))
        let lateAsyncTokenC = try #require(coord.dispatchBeginScreenshotCapture(of: devC.id, in: .secondary))
        #expect(ctrl.isModalPresented(in: .secondary) == true)

        coord.dispatchCloseSecondaryWindow()
        await coord.drainPendingEvents()
        #expect(ctrl.screenshotPreview(in: .secondary) == nil)
        #expect(ctrl.isModalPresented(in: .secondary) == false)
        #expect(ctrl.screenshotPreview(in: .main)?.id == newPresA.id, "关闭副窗绝不误伤主窗截图")
        #expect(ctrl.isModalPresented(in: .main) == true)

        // 关闭副窗期间旧异步交付 -> 拒绝，绝不复活副窗阻断。
        #expect(coord.dispatchCompleteScreenshotCapture(lateAsyncTokenC, snapshot: snapC) == nil)
        #expect(ctrl.isModalPresented(in: .secondary) == false)

        // 重开副窗后再收到关窗前的异步完成与迟到关闭 -> 因 windowSessionGeneration 已推进，全部幂等拒绝！
        coord.dispatchReopenSecondaryWindow(isColdStart: false)
        await coord.drainPendingEvents()
        #expect(coord.dispatchCompleteScreenshotCapture(lateAsyncTokenC, snapshot: snapC) == nil)
        #expect(coord.dispatchDismissScreenshot(in: .secondary, presentationID: preClosePresC.id) == false)
        #expect(ctrl.screenshotPreview(in: .secondary) == nil)
        #expect(ctrl.isModalPresented(in: .secondary) == false)
        // 主窗新图依然完好，按正确 ID 关闭后恢复干净。
        #expect(coord.dispatchDismissScreenshot(in: .main, presentationID: newPresA.id) == true)
        #expect(ctrl.isModalPresented(in: .main) == false)
    }

    // MARK: - ③ 应用级系统模态与普通窗口 Sheet 分离 + 主窗 M 图标独立

    @Test("R3 ③A：App 保持激活态进入应用级模态同步全局撤权并作废挂起/排队点击，退出不自动重授权；与单窗 Sheet 严格隔离")
    @MainActor
    func r3_item3_applicationModalGlobalRevokeAndNoAutoReauth_vsWindowSheet() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coord = rig.coordinator
        let devA = ctrl.deviceA
        let center = CGPoint(x: 200, y: 320)
        let payloadA = OfflineWorkspaceEventCoordinator.PointerPayload(
            windowID: .main, surfaceID: rig.surfaceA, deviceID: devA.id, viewPoint: center, viewport: rig.viewport
        )

        // 1) App 保持激活态且 A 已授权 -> 进入应用级系统模态立即全局撤权，且阻断双窗指针与快捷键。
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.isApplicationActive == true)
        #expect(ctrl.globalInputTargetID == devA.id)

        coord.dispatchPointerDown(payloadA) // 排入待消费点击
        coord.dispatchPointerUp(payloadA)
        coord.dispatchApplicationModalChanged(true)
        #expect(ctrl.isApplicationActive == true)
        #expect(ctrl.isApplicationModalPresented == true)
        #expect(ctrl.globalInputTargetID == nil, "App 保持激活态进入应用级模态必须立即全局撤权")
        #expect(devA.session.currentSnapshot.isInputAuthorized == false)
        await coord.drainPendingEvents()
        #expect(devA.transport.receivedCommands.isEmpty, "进入应用级模态前排队的点击必须 0 发送")

        // 应用级模态期间快捷键与点击在全窗被阻断。
        var shortcutOutcome: ShortcutDispatchOutcome?
        coord.dispatchShortcut(.toggleSolo, focus: .canvas, in: .main) { shortcutOutcome = $0 }
        await coord.drainPendingEvents()
        #expect(shortcutOutcome == .ignoredForFocusedControl)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == nil)

        // 1b) 挂起中的 A 授权跨越应用级模态同样不得复活、滞留点击 0 收包。
        coord.dispatchApplicationModalChanged(false)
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
        coord.dispatchApplicationModalChanged(true)
        ctrl.onBeforeAuthorizationAwait = nil
        releaseGate?.resume()
        await coord.drainPendingEvents()
        #expect(ctrl.globalInputTargetID == nil, "挂起中的 A 授权跨越应用级模态严禁复活")
        #expect(devA.transport.receivedCommands.isEmpty)

        // 2) 退出应用级模态：清除标志但绝不自动重授权！需首击重选（0 发）、再独立点击恰 +1。
        coord.dispatchApplicationModalChanged(false)
        #expect(ctrl.isApplicationModalPresented == false)
        #expect(ctrl.globalInputTargetID == nil, "退出应用级模态绝不可自动重授权")
        #expect(devA.session.currentSnapshot.isInputAuthorized == false)

        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id)
        #expect(devA.transport.receivedCommands.count == 0)
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(devA.transport.receivedCommands.count == 1)

        // 3) 对照普通单窗 Sheet：副窗打开离线边界弹窗仅阻断副窗，绝不阻断主窗操作与快捷键！
        coord.dispatchPresentOfflineBoundaryInfo(in: .secondary)
        #expect(ctrl.isApplicationModalPresented == false)
        #expect(ctrl.isModalPresented(in: .secondary) == true)
        #expect(ctrl.isModalPresented(in: .main) == false)

        var mainShortcutOutcome: ShortcutDispatchOutcome?
        coord.dispatchShortcut(.toggleConsole, focus: .canvas, in: .main) { mainShortcutOutcome = $0 }
        await coord.drainPendingEvents()
        #expect(mainShortcutOutcome == .handled(windowID: .main), "副窗普通 Sheet 不得阻断主窗快捷键")
        await rig.click(window: .main, surface: rig.surfaceA, deviceID: devA.id, at: center)
        #expect(ctrl.globalInputTargetID == devA.id, "副窗普通 Sheet 不得阻断主窗重新选定 A")
        coord.dispatchDismissOfflineBoundaryInfo(in: .secondary)
    }

    @Test("R3 ③B：主窗 M 状态（isPrecisionActive(in: .main)）严格独立，不被副窗 M 污染且切焦点至副窗不假熄灭")
    @MainActor
    func r3_item3_mainWindowMStateIsolatedFromSecondaryWindow() async {
        let rig = await makeRig()
        await rig.bindAndPresentAll()
        let ctrl = rig.controller
        let coord = rig.coordinator

        // 1) 切副窗按 M：副窗激活，主窗保持关闭（零污染）。
        coord.dispatchWindowActivated(.secondary)
        coord.dispatchShortcut(.togglePrecision, focus: .canvas, in: .secondary)
        await coord.drainPendingEvents()
        #expect(ctrl.isPrecisionActive(in: .secondary) == true)
        #expect(ctrl.isPrecisionActive(in: .main) == false)

        // 2) 回主窗按 M，再切副窗关掉副窗 M：主窗仍保持激活（零假熄灭）。
        coord.dispatchWindowActivated(.main)
        coord.dispatchShortcut(.togglePrecision, focus: .canvas, in: .main)
        await coord.drainPendingEvents()
        #expect(ctrl.isPrecisionActive(in: .main) == true)

        coord.dispatchWindowActivated(.secondary)
        coord.dispatchShortcut(.togglePrecision, focus: .canvas, in: .secondary)
        await coord.drainPendingEvents()
        #expect(ctrl.isPrecisionActive(in: .secondary) == false)
        #expect(ctrl.isPrecisionActive(in: .main) == true)
    }
}
