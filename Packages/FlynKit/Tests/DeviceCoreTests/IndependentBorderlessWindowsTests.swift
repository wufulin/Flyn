import CoreGraphics
import DeviceCore
import Foundation
import Testing

@Suite("独立浅色控制台 + 每屏独立无边框原生窗口与原图几何校准回归集")
@MainActor
struct IndependentBorderlessWindowsTests {

    private func makeFourDeviceReferenceInputs() -> [DesktopWindowLayoutEngine.DeviceInput] {
        // 对照用户原图与原型 4 台设备典型宽高比（iPhone 15 Pro / Pixel 9 Pro / Galaxy S25 / iPhone Air）
        [
            DesktopWindowLayoutEngine.DeviceInput(id: UUID(), displayAspectRatio: 590.0 / 1278.0),
            DesktopWindowLayoutEngine.DeviceInput(id: UUID(), displayAspectRatio: 640.0 / 1428.0),
            DesktopWindowLayoutEngine.DeviceInput(id: UUID(), displayAspectRatio: 600.0 / 1300.0),
            DesktopWindowLayoutEngine.DeviceInput(id: UUID(), displayAspectRatio: 590.0 / 1278.0)
        ]
    }

    private func makeThreeDeviceRealInputs() -> [DesktopWindowLayoutEngine.DeviceInput] {
        // 首轮默认真实三路（A iPhone 15 Pro 590×1278 / B Pixel 9 Pro 640×1428 / C iPhone Air 仅投屏 630×1368）
        [
            DesktopWindowLayoutEngine.DeviceInput(id: UUID(), displayAspectRatio: 590.0 / 1278.0),
            DesktopWindowLayoutEngine.DeviceInput(id: UUID(), displayAspectRatio: 640.0 / 1428.0),
            DesktopWindowLayoutEngine.DeviceInput(id: UUID(), displayAspectRatio: 630.0 / 1368.0)
        ]
    }

    private func assertNoOverlapAndNoClipping(_ layout: DesktopWindowLayout, label: String) {
        let bounds = layout.screenVisibleRect
        #expect(bounds.contains(layout.consoleFrame), "\(label): 控制台超出屏幕工作区 \(layout.consoleFrame) vs \(bounds)")
        for item in layout.deviceWindows {
            #expect(bounds.contains(item.windowFrame), "\(label): 设备窗超出屏幕工作区 \(item.windowFrame) vs \(bounds)")
            #expect(!item.windowFrame.intersects(layout.consoleFrame), "\(label): 设备窗与控制台重叠 \(item.windowFrame) vs \(layout.consoleFrame)")
            // 视频与画外底部短签严格无重叠，底槽高严格 30 pt（6 pt 间距 + 24 pt 短签），无 44 pt 额外透明占位。
            #expect(item.videoRectInWindow.minY == 0)
            #expect(abs(item.captionRectInWindow.minY - (item.videoRectInWindow.maxY + 6.0)) < 0.001)
            #expect(abs(item.captionRectInWindow.height - 24.0) < 0.001)
            #expect(abs(item.windowFrame.height - (item.videoRectInWindow.height + 30.0)) < 0.001)
        }
        for i in 0..<layout.deviceWindows.count {
            for j in (i + 1)..<layout.deviceWindows.count {
                let a = layout.deviceWindows[i].windowFrame
                let b = layout.deviceWindows[j].windowFrame
                #expect(!a.intersects(b), "\(label): 设备窗 \(i) 与 \(j) 重叠 \(a) vs \(b)")
            }
        }
        if let hud = layout.precisionHUDFrame {
            #expect(bounds.contains(hud), "\(label): 外部 Option HUD 超出屏幕 \(hud)")
            #expect(!hud.intersects(layout.consoleFrame), "\(label): 外部 Option HUD 与控制台重叠")
            for item in layout.deviceWindows {
                #expect(!hud.intersects(item.windowFrame), "\(label): 外部 Option HUD 与设备窗重叠 \(hud) vs \(item.windowFrame)")
            }
        }
    }

    @Test("原图 1881×826（4 台对照）与实屏 1512×893 / 1920×1080（3 台与 4 台）生产布局几何校准与实测值")
    func layoutGeometryCalibrationAcrossReferenceAndDesktopScreens() {
        let fourDevs = makeFourDeviceReferenceInputs()
        let threeDevs = makeThreeDeviceRealInputs()

        // 1. 原图 1881×826 pt（4 台对照）
        let refRect = CGRect(x: 0, y: 0, width: 1881, height: 826)
        let ref4 = DesktopWindowLayoutEngine.computeLayout(
            screenVisibleRect: refRect,
            layoutMode: .tile,
            focusedDeviceID: nil,
            devices: fourDevs,
            isConsoleCollapsed: false,
            captionsVisible: true,
            precisionOverlayDeviceID: nil
        )
        assertNoOverlapAndNoClipping(ref4, label: "1881x826-4dev")
        #expect(ref4.consoleFrame.width == 306)
        #expect(ref4.consoleCornerRadius == 23)
        #expect(ref4.consolePadding == 12)
        // 控制台垂直居中于右侧
        #expect(abs(ref4.consoleFrame.midY - refRect.midY) <= 1.0)
        // 单屏宽贴近原图 332–338 pt，屏间距贴近 27–30 pt
        let ref4Widths = ref4.deviceWindows.map(\.videoRectInWindow.width)
        let ref4Heights = ref4.deviceWindows.map(\.videoRectInWindow.height)
        let ref4Gaps = zip(ref4.deviceWindows, ref4.deviceWindows.dropFirst()).map { $1.windowFrame.minX - $0.windowFrame.maxX }
        print("[LAYOUT-MEASURE] 1881x826 (4dev): console=\(Int(ref4.consoleFrame.width))x\(Int(ref4.consoleFrame.height)) r=\(Int(ref4.consoleCornerRadius)) pad=\(Int(ref4.consolePadding)) | widths=\(ref4Widths.map { Int($0) }) heights=\(ref4Heights.map { Int($0) }) | gaps=\(ref4Gaps.map { Int($0) }) | dragStrip=\(Int(DesktopWindowLayoutEngine.bottomDragStripHeight))")
        #expect(ref4Widths[0] >= 332 && ref4Widths[0] <= 338, "1881x826 4台首屏宽应落入 332–338 pt，实际 \(ref4Widths)")
        for g in ref4Gaps {
            #expect(g >= 27 && g <= 30, "1881x826 4台屏间距应落入 27–30 pt，实际 \(g)")
        }
        // Option 关闭时 0 外部 HUD、设备窗内 0 额外 44 pt 透明区
        #expect(ref4.precisionHUDFrame == nil)

        // 2. 1512×893 pt（3 台与 4 台）
        let mbpRect = CGRect(x: 0, y: 0, width: 1512, height: 893)
        let mbp3 = DesktopWindowLayoutEngine.computeLayout(
            screenVisibleRect: mbpRect,
            layoutMode: .tile,
            focusedDeviceID: nil,
            devices: threeDevs,
            isConsoleCollapsed: false,
            captionsVisible: true
        )
        let mbp4 = DesktopWindowLayoutEngine.computeLayout(
            screenVisibleRect: mbpRect,
            layoutMode: .tile,
            focusedDeviceID: nil,
            devices: fourDevs,
            isConsoleCollapsed: false,
            captionsVisible: true
        )
        assertNoOverlapAndNoClipping(mbp3, label: "1512x893-3dev")
        assertNoOverlapAndNoClipping(mbp4, label: "1512x893-4dev")
        #expect(mbp3.consoleFrame.width >= 248 && mbp3.consoleFrame.width <= 306)
        let mbp3Gaps = zip(mbp3.deviceWindows, mbp3.deviceWindows.dropFirst()).map { $1.windowFrame.minX - $0.windowFrame.maxX }
        let mbp4Gaps = zip(mbp4.deviceWindows, mbp4.deviceWindows.dropFirst()).map { $1.windowFrame.minX - $0.windowFrame.maxX }
        print("[LAYOUT-MEASURE] 1512x893 (3dev): console=\(Int(mbp3.consoleFrame.width))x\(Int(mbp3.consoleFrame.height)) | widths=\(mbp3.deviceWindows.map { Int($0.videoRectInWindow.width) }) heights=\(mbp3.deviceWindows.map { Int($0.videoRectInWindow.height) }) | gaps=\(mbp3Gaps.map { Int($0) })")
        print("[LAYOUT-MEASURE] 1512x893 (4dev): console=\(Int(mbp4.consoleFrame.width))x\(Int(mbp4.consoleFrame.height)) | widths=\(mbp4.deviceWindows.map { Int($0.videoRectInWindow.width) }) heights=\(mbp4.deviceWindows.map { Int($0.videoRectInWindow.height) }) | gaps=\(mbp4Gaps.map { Int($0) })")

        // 3. 1920×1080 pt（3 台与 4 台）
        let fhdRect = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let fhd3 = DesktopWindowLayoutEngine.computeLayout(
            screenVisibleRect: fhdRect,
            layoutMode: .tile,
            focusedDeviceID: nil,
            devices: threeDevs,
            isConsoleCollapsed: false,
            captionsVisible: true
        )
        let fhd4 = DesktopWindowLayoutEngine.computeLayout(
            screenVisibleRect: fhdRect,
            layoutMode: .tile,
            focusedDeviceID: nil,
            devices: fourDevs,
            isConsoleCollapsed: false,
            captionsVisible: true
        )
        assertNoOverlapAndNoClipping(fhd3, label: "1920x1080-3dev")
        assertNoOverlapAndNoClipping(fhd4, label: "1920x1080-4dev")
        #expect(fhd3.consoleFrame.width == 306)
        let fhd3Gaps = zip(fhd3.deviceWindows, fhd3.deviceWindows.dropFirst()).map { $1.windowFrame.minX - $0.windowFrame.maxX }
        let fhd4Gaps = zip(fhd4.deviceWindows, fhd4.deviceWindows.dropFirst()).map { $1.windowFrame.minX - $0.windowFrame.maxX }
        print("[LAYOUT-MEASURE] 1920x1080 (3dev): console=\(Int(fhd3.consoleFrame.width))x\(Int(fhd3.consoleFrame.height)) | widths=\(fhd3.deviceWindows.map { Int($0.videoRectInWindow.width) }) heights=\(fhd3.deviceWindows.map { Int($0.videoRectInWindow.height) }) | gaps=\(fhd3Gaps.map { Int($0) })")
        print("[LAYOUT-MEASURE] 1920x1080 (4dev): console=\(Int(fhd4.consoleFrame.width))x\(Int(fhd4.consoleFrame.height)) | widths=\(fhd4.deviceWindows.map { Int($0.videoRectInWindow.width) }) heights=\(fhd4.deviceWindows.map { Int($0.videoRectInWindow.height) }) | gaps=\(fhd4Gaps.map { Int($0) })")
    }

    @Test("开关显名与开关 Option 外部 HUD 对所有设备视频矩形位移严格为 0 pt，且 1/2/3/4 台聚焦/总览均零重叠")
    func zeroShiftOnCaptionAndOptionTogglePlusFocusOverviewModes() {
        let rect = CGRect(x: 0, y: 0, width: 1512, height: 893)
        let threeDevs = makeThreeDeviceRealInputs()

        let base = DesktopWindowLayoutEngine.computeLayout(
            screenVisibleRect: rect,
            layoutMode: .tile,
            focusedDeviceID: nil,
            devices: threeDevs,
            isConsoleCollapsed: false,
            captionsVisible: true,
            precisionOverlayDeviceID: nil
        )
        let hiddenLabels = DesktopWindowLayoutEngine.computeLayout(
            screenVisibleRect: rect,
            layoutMode: .tile,
            focusedDeviceID: nil,
            devices: threeDevs,
            isConsoleCollapsed: false,
            captionsVisible: false,
            precisionOverlayDeviceID: nil
        )
        let withOptionHUD = DesktopWindowLayoutEngine.computeLayout(
            screenVisibleRect: rect,
            layoutMode: .tile,
            focusedDeviceID: nil,
            devices: threeDevs,
            isConsoleCollapsed: false,
            captionsVisible: true,
            precisionOverlayDeviceID: threeDevs[0].id
        )

        #expect(withOptionHUD.precisionHUDFrame != nil)
        assertNoOverlapAndNoClipping(withOptionHUD, label: "1512x893-optionHUD")

        for i in 0..<threeDevs.count {
            #expect(base.deviceWindows[i].windowFrame == hiddenLabels.deviceWindows[i].windowFrame)
            #expect(base.deviceWindows[i].videoRectOnScreen == hiddenLabels.deviceWindows[i].videoRectOnScreen)
            #expect(base.deviceWindows[i].windowFrame == withOptionHUD.deviceWindows[i].windowFrame)
            #expect(base.deviceWindows[i].videoRectOnScreen == withOptionHUD.deviceWindows[i].videoRectOnScreen)
        }

        // 1 / 2 / 3 / 4 台在平铺 / 聚焦 / 总览全部零重叠零裁切
        let fourDevs = makeFourDeviceReferenceInputs()
        for count in 1...4 {
            let slice = Array(fourDevs.prefix(count))
            for mode in WorkspaceLayoutMode.allCases {
                let layout = DesktopWindowLayoutEngine.computeLayout(
                    screenVisibleRect: rect,
                    layoutMode: mode,
                    focusedDeviceID: mode == .focus ? slice[0].id : nil,
                    devices: slice,
                    isConsoleCollapsed: false,
                    captionsVisible: true
                )
                assertNoOverlapAndNoClipping(layout, label: "count=\(count)-mode=\(mode.rawValue)")
                #expect(layout.deviceWindows.count == count)
            }
        }

        // 等比缩放锁定校验
        let aspect = 590.0 / 1278.0
        let locked = DesktopWindowLayoutEngine.aspectLockedWindowSize(
            proposedSize: CGSize(width: 400, height: 600),
            videoAspectRatio: aspect,
            maxBounds: rect.size
        )
        let videoH = locked.height - DesktopWindowLayoutEngine.bottomDragStripHeight
        #expect(abs((locked.width / videoH) - aspect) < 0.02)
    }

    @Test("独立无边框多窗交互闭环：首击连击只选中、跨窗撤权、关窗恢复不重置计数、拖窗/缩放 0 控制、总览 0 控制与真实在线计数")
    func multiWindowLifecycleAndSafetyInvariants() async {
        let clock = ManualClock(initialNanoseconds: 5_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        await controller.bootstrapSessions(produceInitialMetadata: true)

        let devA = controller.deviceA
        let devB = controller.deviceB
        let devC = controller.deviceC
        let winA = WorkspaceWindowID.device(devA.id)
        let winB = WorkspaceWindowID.device(devB.id)
        let winC = WorkspaceWindowID.device(devC.id)

        // 默认 3 台真实设备（不伪造第 4 台或 11 在线），起始全局输入为空
        #expect(controller.devices.count == 3)
        #expect(controller.onlineCountSummaryText == "3 台就绪")
        #expect(controller.globalInputTargetID == nil)

        // 绑定三台独立设备窗口画布并注入真实呈现回执
        let surfA = UUID(), surfB = UUID(), surfC = UUID()
        let keyA = coordinator.bindSurfaceSynchronously(windowID: winA, surfaceID: surfA, bindingGeneration: 1, deviceID: devA.id) { _ in }
        let keyB = coordinator.bindSurfaceSynchronously(windowID: winB, surfaceID: surfB, bindingGeneration: 1, deviceID: devB.id) { _ in }
        let keyC = coordinator.bindSurfaceSynchronously(windowID: winC, surfaceID: surfC, bindingGeneration: 1, deviceID: devC.id) { _ in }
        await coordinator.drainPendingEvents()

        let snapA = devA.session.currentSnapshot.latestFrame!
        let snapB = devB.session.currentSnapshot.latestFrame!
        let snapC = devC.session.currentSnapshot.latestFrame!
        clock.advance(nanoseconds: 1_000_000)
        coordinator.dispatchPresentationReceipt(PresentationReceipt(binding: keyA, session: snapA.session, frameID: snapA.frameID, geometryID: snapA.geometryID, producedAtNanoseconds: snapA.producedAtNanoseconds, presentedAtNanoseconds: clock.nowNanoseconds()))
        clock.advance(nanoseconds: 1_000_000)
        coordinator.dispatchPresentationReceipt(PresentationReceipt(binding: keyB, session: snapB.session, frameID: snapB.frameID, geometryID: snapB.geometryID, producedAtNanoseconds: snapB.producedAtNanoseconds, presentedAtNanoseconds: clock.nowNanoseconds()))
        clock.advance(nanoseconds: 1_000_000)
        coordinator.dispatchPresentationReceipt(PresentationReceipt(binding: keyC, session: snapC.session, frameID: snapC.frameID, geometryID: snapC.geometryID, producedAtNanoseconds: snapC.producedAtNanoseconds, presentedAtNanoseconds: clock.nowNanoseconds()))
        await coordinator.drainPendingEvents()

        let viewport = SurfaceViewport(boundsSize: CGSize(width: 332, height: 720), zoomScale: 1.0, panOffset: .zero, isTopLeftOrigin: true)
        let center = CGPoint(x: 166, y: 360)

        // 1. 激活 A 独立窗，未选 A 时完整双击 down/up(1) + down/up(2) 仅选中 A、0 发送
        coordinator.dispatchWindowActivated(winA)
        coordinator.dispatchPointerDown(.init(windowID: winA, surfaceID: surfA, deviceID: devA.id, viewPoint: center, viewport: viewport, clickCount: 1))
        coordinator.dispatchPointerUp(.init(windowID: winA, surfaceID: surfA, deviceID: devA.id, viewPoint: center, viewport: viewport))
        coordinator.dispatchPointerDown(.init(windowID: winA, surfaceID: surfA, deviceID: devA.id, viewPoint: center, viewport: viewport, clickCount: 2))
        coordinator.dispatchPointerUp(.init(windowID: winA, surfaceID: surfA, deviceID: devA.id, viewPoint: center, viewport: viewport))
        await coordinator.drainPendingEvents()
        #expect(controller.globalInputTargetID == devA.id)
        #expect(controller.deviceA.committedRecords.count == 0)

        // 下一次独立点击 A 计数 +1
        coordinator.dispatchPointerDown(.init(windowID: winA, surfaceID: surfA, deviceID: devA.id, viewPoint: center, viewport: viewport, clickCount: 1))
        coordinator.dispatchPointerUp(.init(windowID: winA, surfaceID: surfA, deviceID: devA.id, viewPoint: center, viewport: viewport))
        await coordinator.drainPendingEvents()
        #expect(devA.receivedTapCount == 1)
        let genABefore = devA.session.currentSnapshot.session.generation

        // 2. 拖窗与缩放 A 独立窗期间严格 0 发送
        coordinator.dispatchWindowMoveOrResize(deviceID: devA.id, isResize: false)
        coordinator.dispatchWindowMoveOrResize(deviceID: devA.id, isResize: true, newScale: 1.15)
        await coordinator.drainPendingEvents()
        #expect(devA.receivedTapCount == 1)
        #expect(controller.globalInputTargetID == nil) // 缩放撤权

        // 3. 切到控制台并点仅投屏 C：同步撤权，C 始终 0 发送；随后立刻重选 A 仍可正常获权（无双倍代次误杀）
        coordinator.dispatchWindowActivated(.console)
        coordinator.dispatchSelectDevice(devC.id, in: winC, from: .console)
        #expect(controller.globalInputTargetID == nil)
        coordinator.dispatchSelectDevice(devA.id, in: winA, from: .console)
        await coordinator.drainPendingEvents()
        // A 此前缩放清空了呈现凭据，重新呈现后方可获权
        let snapA2 = await controller.ingestGeneratedFrame(for: devA.id)!
        clock.advance(nanoseconds: 1_000_000)
        coordinator.dispatchPresentationReceipt(PresentationReceipt(binding: keyA, session: snapA2.session, frameID: snapA2.frameID, geometryID: snapA2.geometryID, producedAtNanoseconds: snapA2.producedAtNanoseconds, presentedAtNanoseconds: clock.nowNanoseconds()))
        await coordinator.drainPendingEvents()
        coordinator.dispatchSelectDevice(devC.id, in: winC, from: .console)
        coordinator.dispatchSelectDevice(devA.id, in: winA, from: .console)
        await coordinator.drainPendingEvents()
        #expect(controller.globalInputTargetID == devA.id)
        #expect(controller.deviceC.committedRecords.count == 0)

        // 4. 关闭并恢复独立设备窗（A 与 C）：绝不重置任何设备会话代次与累计计数
        coordinator.dispatchCloseDeviceWindow(devA.id)
        coordinator.dispatchCloseDeviceWindow(devC.id)
        await coordinator.drainPendingEvents()
        #expect(!controller.isDeviceWindowOpen(devA.id))
        #expect(!controller.isDeviceWindowOpen(devC.id))
        #expect(controller.closedDeviceWindowCount == 2)
        #expect(controller.globalInputTargetID == nil)

        coordinator.dispatchRestoreAllDeviceWindows()
        await coordinator.drainPendingEvents()
        #expect(controller.isDeviceWindowOpen(devA.id))
        #expect(controller.isDeviceWindowOpen(devC.id))
        #expect(controller.closedDeviceWindowCount == 0)
        #expect(devA.receivedTapCount == 1)
        #expect(devA.session.currentSnapshot.session.generation == genABefore)

        // 5. 总览模式全程只导航 0 控制；Space 聚焦、Esc 还原总览
        coordinator.dispatchWindowActivated(.console)
        coordinator.dispatchWorkspaceLayoutMode(.overview)
        await coordinator.drainPendingEvents()
        #expect(controller.workspaceLayoutMode == WorkspaceLayoutMode.overview)
        coordinator.dispatchWindowActivated(winB)
        coordinator.dispatchPointerDown(.init(windowID: winB, surfaceID: surfB, deviceID: devB.id, viewPoint: center, viewport: viewport, clickCount: 1))
        coordinator.dispatchPointerUp(.init(windowID: winB, surfaceID: surfB, deviceID: devB.id, viewPoint: center, viewport: viewport))
        await coordinator.drainPendingEvents()
        #expect(controller.deviceB.committedRecords.count == 0)
        #expect(controller.globalInputTargetID == nil)

        coordinator.dispatchShortcut(.toggleSolo, focus: .canvas, in: winB)
        await coordinator.drainPendingEvents()
        #expect(controller.workspaceLayoutMode == WorkspaceLayoutMode.focus)
        #expect(controller.focusedDeviceID == devB.id)

        coordinator.dispatchShortcut(.escapeRestore, focus: .canvas, in: winB)
        await coordinator.drainPendingEvents()
        #expect(controller.workspaceLayoutMode == WorkspaceLayoutMode.overview)

        // 6. 模拟 B 掉线时控制台实时反映「2 就绪 · 1 掉线」，A 不受影响
        coordinator.dispatchSimulateDisconnect(deviceID: devB.id)
        await coordinator.drainPendingEvents()
        #expect(controller.onlineCountSummaryText == "2 就绪 · 1 掉线")
        #expect(controller.sideEffectGateway.counters.totalExecutedSideEffects == 0)
    }
}
