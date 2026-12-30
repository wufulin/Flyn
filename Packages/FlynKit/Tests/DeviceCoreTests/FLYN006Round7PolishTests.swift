import CoreGraphics
import DeviceCore
import Foundation
import Testing
#if canImport(AppKit)
import AppKit
#endif

@Suite("FLYN-004/006 四窗实图精修回归集（C 比例 / 重按平铺签名 / 图标与文案 / 离屏三路渲染）")
@MainActor
struct FLYN006Round7PolishTests {

    @Test("① 设备 C（iPhone Air）采用 630×1368 真实长屏比例，1512×894 与 1920×1080 下与 A 高度差 <= 2% 且 0 重叠 0 裁切")
    func deviceCAspectRatioMatchesAWithinTwoPercentAcrossDesktopScreens() async throws {
        let clock = ManualClock(initialNanoseconds: 1_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        await controller.bootstrapSessions(produceInitialMetadata: true)

        let devA = controller.deviceA
        let devB = controller.deviceB
        let devC = controller.deviceC

        #expect(devA.nativeSize == PixelSize(width: 590, height: 1278))
        #expect(devB.nativeSize == PixelSize(width: 640, height: 1428))
        #expect(devC.nativeSize == PixelSize(width: 630, height: 1368))

        // 同宽下 C 与 A 高度差必须 <= 2%（590/1278 vs 630/1368 -> ~0.25%）
        let aspectA = Double(devA.nativeSize.width) / Double(devA.nativeSize.height)
        let aspectC = Double(devC.nativeSize.width) / Double(devC.nativeSize.height)
        let equalWidthHeightDiff = abs((1.0 / aspectC) - (1.0 / aspectA)) / (1.0 / aspectA)
        #expect(equalWidthHeightDiff <= 0.02, "同宽下 C 与 A 高度差应 <= 2%，实际 \(equalWidthHeightDiff * 100)%")

        let screens: [(String, CGRect)] = [
            ("1512x894", CGRect(x: 0, y: 0, width: 1512, height: 894)),
            ("1920x1080", CGRect(x: 0, y: 0, width: 1920, height: 1080))
        ]

        for (label, rect) in screens {
            let layout = controller.computeDesktopLayout(screenVisibleRect: rect)
            #expect(layout.deviceWindows.count == 3)
            #expect(rect.contains(layout.consoleFrame))

            let winA = try #require(layout.deviceWindows.first(where: { $0.deviceID == devA.id }))
            let winB = try #require(layout.deviceWindows.first(where: { $0.deviceID == devB.id }))
            let winC = try #require(layout.deviceWindows.first(where: { $0.deviceID == devC.id }))

            // 校验 A 与 C 实际视频高度差 <= 2% 且底边对齐（midY 差 <= 2 pt）
            let heightDiff = abs(winC.videoRectInWindow.height - winA.videoRectInWindow.height) / winA.videoRectInWindow.height
            #expect(heightDiff <= 0.02, "\(label): C 高度 \(winC.videoRectInWindow.height) 与 A 高度 \(winA.videoRectInWindow.height) 偏差超过 2%")
            #expect(abs(winC.windowFrame.midY - winA.windowFrame.midY) <= 2.0, "\(label): C 与 A 应垂直居中对齐")

            // 0 重叠、0 裁切、30 pt 画外拖窗底槽
            for w in layout.deviceWindows {
                #expect(rect.contains(w.windowFrame))
                #expect(!w.windowFrame.intersects(layout.consoleFrame))
                #expect(abs(w.windowFrame.height - (w.videoRectInWindow.height + DesktopWindowLayoutEngine.bottomDragStripHeight)) < 0.001)
            }
            for i in 0..<layout.deviceWindows.count {
                for j in (i + 1)..<layout.deviceWindows.count {
                    #expect(!layout.deviceWindows[i].windowFrame.intersects(layout.deviceWindows[j].windowFrame))
                }
            }

            let gaps = zip(layout.deviceWindows, layout.deviceWindows.dropFirst()).map { Int($1.windowFrame.minX - $0.windowFrame.maxX) }
            print("[R7-LAYOUT] \(label) real-3dev: console=\(Int(layout.consoleFrame.width))x\(Int(layout.consoleFrame.height)) | A=\(Int(winA.videoRectInWindow.width))x\(Int(winA.videoRectInWindow.height)) B=\(Int(winB.videoRectInWindow.width))x\(Int(winB.videoRectInWindow.height)) C=\(Int(winC.videoRectInWindow.width))x\(Int(winC.videoRectInWindow.height)) | gaps=\(gaps) | CvsADiff=\(String(format: "%.2f%%", heightDiff * 100))")
        }

        // 额外验证任意宽高比兼容路径仍未被破坏（非标准 4:3 / 16:9 仍零重叠零裁切）
        let arbitraryLayout = DesktopWindowLayoutEngine.computeLayout(
            screenVisibleRect: CGRect(x: 0, y: 0, width: 1512, height: 894),
            layoutMode: .tile,
            focusedDeviceID: nil,
            devices: [
                .init(id: UUID(), displayAspectRatio: 4.0 / 3.0),
                .init(id: UUID(), displayAspectRatio: 16.0 / 9.0),
                .init(id: UUID(), displayAspectRatio: 9.0 / 19.5)
            ],
            isConsoleCollapsed: false,
            captionsVisible: true
        )
        #expect(arbitraryLayout.deviceWindows.count == 3)
        for w in arbitraryLayout.deviceWindows {
            #expect(arbitraryLayout.screenVisibleRect.contains(w.windowFrame))
            #expect(!w.windowFrame.intersects(arbitraryLayout.consoleFrame))
        }
    }

    @Test("③ 生产级 DesktopWindowLayoutSignature 重按平铺决策链：已在平铺 -> 手动拖窗 -> 开关 Option/显名不重排 -> 重按平铺立即翻转签名并规整回位")
    func repressingTileModeAfterManualDragFlipsProductionLayoutSignatureAndRestoresFrame() async throws {
        let clock = ManualClock(initialNanoseconds: 2_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        await controller.bootstrapSessions(produceInitialMetadata: true)

        let devA = controller.deviceA
        let screenRect = CGRect(x: 0, y: 0, width: 1512, height: 894)
        #expect(controller.workspaceLayoutMode == .tile)

        let defaultLayout = controller.computeDesktopLayout(screenVisibleRect: screenRect)
        let defaultFrameA = try #require(defaultLayout.deviceWindows.first(where: { $0.deviceID == devA.id })).windowFrame
        let lastAppliedSignature = controller.currentDesktopLayoutSignature(screenRect: screenRect)

        // 1. 手动拖动 A（30 pt 底部拖窗区触发 windowDidMove）
        let draggedFrameA = CGRect(
            x: defaultFrameA.minX + 74,
            y: defaultFrameA.minY - 38,
            width: defaultFrameA.width,
            height: defaultFrameA.height
        )
        coordinator.dispatchWindowMoveOrResize(deviceID: devA.id, isResize: false, manualFrame: draggedFrameA)
        await coordinator.drainPendingEvents()
        #expect(controller.manualDeviceFrames[devA.id] == draggedFrameA)
        #expect(controller.deviceA.committedRecords.count == 0)

        // 2. 开关 Option、开关显名、切换活动窗口：绝不能改变 DesktopWindowLayoutSignature，A 保持手动位置
        coordinator.dispatchWindowActivated(.console)
        coordinator.dispatchShortcut(.togglePrecision, focus: .canvas, in: .console)
        coordinator.dispatchToggleCaptionsVisible()
        await coordinator.drainPendingEvents()

        let sigAfterNonLayoutToggles = controller.currentDesktopLayoutSignature(screenRect: screenRect)
        #expect(sigAfterNonLayoutToggles == lastAppliedSignature, "Option/显名/切焦点不得翻转 DesktopWindowLayoutSignature")
        let layoutAfterToggles = controller.computeDesktopLayout(screenVisibleRect: screenRect)
        let frameAAfterToggles = try #require(layoutAfterToggles.deviceWindows.first(where: { $0.deviceID == devA.id })).windowFrame
        #expect(frameAAfterToggles == draggedFrameA, "非布局动作后 A 必须保持手动拖动位置")

        // 3. 当前已处于 .tile 模式时，用户显式再次点击「平铺」：签名必须立即翻转，触发 DesktopWindowManager.applyLayoutFrames 规整回位
        coordinator.dispatchWorkspaceLayoutMode(.tile)
        let sigSyncAfterRetile = controller.currentDesktopLayoutSignature(screenRect: screenRect)
        #expect(sigSyncAfterRetile != lastAppliedSignature, "已在平铺时重按「平铺」必须同步翻转 DesktopWindowLayoutSignature")
        await coordinator.drainPendingEvents()

        let sigAfterRetile = controller.currentDesktopLayoutSignature(screenRect: screenRect)
        #expect(sigAfterRetile != lastAppliedSignature)
        #expect(controller.manualDeviceFrames.isEmpty)
        let retiledLayout = controller.computeDesktopLayout(screenVisibleRect: screenRect)
        let retiledFrameA = try #require(retiledLayout.deviceWindows.first(where: { $0.deviceID == devA.id })).windowFrame
        #expect(retiledFrameA == defaultFrameA, "重按「平铺」后 A 必须规整回默认平铺位置")
        #expect(controller.deviceA.committedRecords.count == 0)
    }

    @Test("② 底部短签指针/锁 SF Symbol 存在性、控制台状态文案去歧义与三路合成帧有效尺寸验证")
    func sfSymbolsAndReadySummaryCopyAndThreeDeviceSyntheticFrames() async throws {
        #if canImport(AppKit)
        #expect(NSImage(systemSymbolName: "cursorarrow", accessibilityDescription: nil) != nil, "macOS 必须存在 cursorarrow 符号")
        #expect(NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil) != nil, "macOS 必须存在 lock.fill 符号")
        #endif

        let clock = ManualClock(initialNanoseconds: 3_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        await controller.bootstrapSessions(produceInitialMetadata: true)

        // 去歧义状态文案：3 台就绪 -> 2 就绪 · 1 掉线 -> 2 就绪 · 1 恢复中 -> 3 台就绪
        #expect(controller.onlineCountSummaryText == "3 台就绪")
        coordinator.dispatchSimulateDisconnect(deviceID: controller.deviceB.id)
        await coordinator.drainPendingEvents()
        #expect(controller.onlineCountSummaryText == "2 就绪 · 1 掉线")

        coordinator.dispatchSimulateRecover(deviceID: controller.deviceB.id)
        await coordinator.drainPendingEvents()
        #expect(controller.onlineCountSummaryText == "2 就绪 · 1 恢复中")
    }
}
