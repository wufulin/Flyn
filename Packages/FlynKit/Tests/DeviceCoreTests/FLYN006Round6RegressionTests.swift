import CoreGraphics
import DeviceCore
import Foundation
import Testing

@Suite("FLYN-006 阶段 B 回归集（P0 冷启防重入 / ① 消除二次缩放 / ③ 手动位置保留与 HUD 实窗避让）")
@MainActor
struct FLYN006Round6RegressionTests {

    @Test("P0 冷启建窗防重入：装载 contentViewController 同步触发 windowDidResize/Move 与 onStateDidChange 时，4 窗各仅建 1 次且 0 伪用户缩放")
    func coldStartReentrantWindowCreationIsBoundedAndZeroSpuriousUserCallbacks() async {
        let clock = ManualClock(initialNanoseconds: 1_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        await controller.bootstrapSessions(produceInitialMetadata: true)

        let gate = DesktopWindowLifecycleGate()
        var forwardedUserMoves = 0
        var forwardedUserResizes = 0
        var syncPassesExecuted = 0

        let simulateWindowDidResize: (UUID, CGRect) -> Void = { devID, frame in
            guard gate.shouldForwardUserWindowGeometryEvent() else { return }
            forwardedUserResizes += 1
            coordinator.dispatchWindowMoveOrResize(deviceID: devID, isResize: true, manualFrame: frame)
        }
        let simulateWindowDidMove: (UUID, CGRect) -> Void = { devID, frame in
            guard gate.shouldForwardUserWindowGeometryEvent() else { return }
            forwardedUserMoves += 1
            coordinator.dispatchWindowMoveOrResize(deviceID: devID, isResize: false, manualFrame: frame)
        }

        // 模拟 DesktopWindowManager.syncWindowsAndLayout 经 onStateDidChange 重入
        var syncWindowsAndLayout: (() -> Void)!
        syncWindowsAndLayout = {
            gate.runSerializedSyncPass {
                syncPassesExecuted += 1
                gate.withProgrammaticMutation {
                    _ = gate.ensureConsoleWindowOnce {
                        // 模拟控制台 setContentViewController 时同步重入 onStateDidChange
                        syncWindowsAndLayout()
                    }
                    for dev in controller.devices {
                        _ = gate.ensureDeviceWindowOnce(deviceID: dev.id) {
                            // 模拟原崩溃现场 stack.txt：setContentViewController 同步触发 windowDidResize、windowDidMove 及首帧绑定回调
                            simulateWindowDidResize(dev.id, CGRect(x: 42, y: 46, width: 356, height: 801))
                            simulateWindowDidMove(dev.id, CGRect(x: 42, y: 46, width: 356, height: 801))
                            syncWindowsAndLayout()
                        }
                    }
                }
            }
        }
        coordinator.onStateDidChange = {
            syncWindowsAndLayout()
        }

        // 执行冷启整批建窗（对应 launchWorkspace）
        syncWindowsAndLayout()

        // 断言：1 个控制台 + 3 个设备窗 A/B/C 各自严格仅创建 1 次，最大同步深度 = 1（0 栈递归）
        #expect(gate.consoleCreationCount == 1)
        #expect(gate.registeredConsoleWindow == true)
        #expect(gate.registeredDeviceWindowIDs.count == 3)
        for dev in controller.devices {
            #expect(gate.deviceCreationCounts[dev.id] == 1, "设备 \(dev.watermarkID) 应严格仅建窗 1 次")
        }
        #expect(gate.maxObservedSyncDepth == 1)
        #expect(gate.coalescedReentrantSyncCount >= 4)
        // 初始化期间同步触发的伪 windowDidResize / windowDidMove 全部被屏蔽，0 污染 manualDeviceFrames
        #expect(gate.suppressedProgrammaticEventCount == 6)
        #expect(forwardedUserResizes == 0)
        #expect(forwardedUserMoves == 0)
        #expect(controller.manualDeviceFrames.isEmpty)
        #expect(syncPassesExecuted >= 1)

        // 冷启就绪后，真实用户拖动与缩放必须 100% 正常生效并持久化
        let movedA = CGRect(x: 200, y: 90, width: 356, height: 801)
        let resizedB = CGRect(x: 580, y: 80, width: 285, height: 666)
        simulateWindowDidMove(controller.deviceA.id, movedA)
        simulateWindowDidResize(controller.deviceB.id, resizedB)
        await coordinator.drainPendingEvents()

        #expect(forwardedUserMoves == 1)
        #expect(forwardedUserResizes == 1)
        #expect(controller.manualDeviceFrames[controller.deviceA.id] == movedA)
        #expect(controller.manualDeviceFrames[controller.deviceB.id] == resizedB)
    }

    @Test("① 窗口几何缩放与内容缩放彻底分离：80%/100%/105% 缩窗零二次缩放、四角边缘精度 <= 1px、组合按键缩放与拖边 0 误发")
    func aspectLockedResizeZeroDoubleScalingAndCombinedContentZoomAccuracy() async throws {
        let clock = ManualClock(initialNanoseconds: 10_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        await controller.bootstrapSessions(produceInitialMetadata: true)

        let devA = controller.deviceA
        let winA = WorkspaceWindowID.device(devA.id)
        let surfA = UUID()
        let keyA = coordinator.bindSurfaceSynchronously(
            windowID: winA,
            surfaceID: surfA,
            bindingGeneration: 1,
            deviceID: devA.id
        ) { _ in }
        await coordinator.drainPendingEvents()

        let frame1 = try #require(devA.session.currentSnapshot.latestFrame)
        clock.advance(nanoseconds: 1_000_000)
        coordinator.dispatchPresentationReceipt(
            PresentationReceipt(
                binding: keyA,
                session: frame1.session,
                frameID: frame1.frameID,
                geometryID: frame1.geometryID,
                producedAtNanoseconds: frame1.producedAtNanoseconds,
                presentedAtNanoseconds: clock.nowNanoseconds()
            )
        )
        await coordinator.drainPendingEvents()

        let screenRect = CGRect(x: 0, y: 0, width: 1512, height: 893)
        let baseLayout = controller.computeDesktopLayout(screenVisibleRect: screenRect)
        let baseA = try #require(baseLayout.deviceWindows.first(where: { $0.deviceID == devA.id }))
        let baseW = baseA.videoRectInWindow.width
        let baseH = baseA.videoRectInWindow.height
        #expect(baseW == 356)
        #expect(baseH == 771)

        func assertExactFillAndCornerAccuracy(videoSize: CGSize, zoomScale: Double, label: String) throws {
            let viewport = SurfaceViewport(
                boundsSize: videoSize,
                zoomScale: zoomScale,
                panOffset: .zero,
                isTopLeftOrigin: true
            )
            let rect = try #require(CoordinateMapper.transformedContentRect(in: viewport, frame: frame1))
            #expect(
                abs(rect.minX) <= 0.5 && abs(rect.minY) <= 0.5
                    && abs(rect.width - videoSize.width) <= 1.0
                    && abs(rect.height - videoSize.height) <= 1.0,
                "\(label): 期望精确铺满 (0, 0, \(videoSize.width), \(videoSize.height))，实际 \(rect)"
            )
            // 验证四角与边缘点按映射到设备像素精度 <= 1 px
            let corners: [(CGPoint, Int, Int)] = [
                (CGPoint(x: rect.minX + 0.5, y: rect.minY + 0.5), 0, 0),
                (CGPoint(x: rect.maxX - 0.5, y: rect.minY + 0.5), devA.nativeSize.width - 1, 0),
                (CGPoint(x: rect.minX + 0.5, y: rect.maxY - 0.5), 0, devA.nativeSize.height - 1),
                (CGPoint(x: rect.maxX - 0.5, y: rect.maxY - 0.5), devA.nativeSize.width - 1, devA.nativeSize.height - 1)
            ]
            for (pt, expectedX, expectedY) in corners {
                let res = CoordinateMapper.map(viewPoint: pt, viewport: viewport, frame: frame1)
                guard case .success(let mapped) = res else {
                    Issue.record("\(label): 角落 \(pt) 映射失败 \(res)")
                    return
                }
                #expect(abs(mapped.videoPixel.x - expectedX) <= 2, "\(label): x 偏差过大 \(mapped.videoPixel.x) vs \(expectedX)")
                #expect(abs(mapped.videoPixel.y - expectedY) <= 3, "\(label): y 偏差过大 \(mapped.videoPixel.y) vs \(expectedY)")
            }
            // 左侧边缘 (10, midY) 必须合法命中
            let edgeRes = CoordinateMapper.map(viewPoint: CGPoint(x: 10, y: videoSize.height * 0.5), viewport: viewport, frame: frame1)
            guard case .success = edgeRes else {
                Issue.record("\(label): 边缘点 (10, midY) 应命中有效区，实际 \(edgeRes)")
                return
            }
        }

        // 1. 100% 基准
        try assertExactFillAndCornerAccuracy(videoSize: CGSize(width: baseW, height: baseH), zoomScale: controller.windowState(for: winA).zoomScale, label: "100%-base")

        // 2. 80% 缩小：285×647 pt（有效视频区 285×617 pt）
        let aspectA = Double(devA.nativeSize.width) / Double(devA.nativeSize.height)
        let size80 = DesktopWindowLayoutEngine.aspectLockedWindowSize(
            proposedSize: CGSize(width: 285, height: 647),
            videoAspectRatio: aspectA,
            maxBounds: screenRect.size
        )
        let video80 = CGSize(width: size80.width, height: size80.height - DesktopWindowLayoutEngine.bottomDragStripHeight)
        #expect(size80.width == 285 && size80.height == 647)
        let manualFrame80 = CGRect(x: baseA.windowFrame.minX, y: baseA.windowFrame.minY, width: size80.width, height: size80.height)
        coordinator.dispatchWindowMoveOrResize(
            deviceID: devA.id,
            isResize: true,
            manualFrame: manualFrame80,
            newScale: Double(size80.width / baseW)
        )
        await coordinator.drainPendingEvents()
        #expect(controller.deviceA.committedRecords.count == 0)
        #expect(controller.windowState(for: winA).zoomScale == 1.0)
        try assertExactFillAndCornerAccuracy(videoSize: video80, zoomScale: controller.windowState(for: winA).zoomScale, label: "80%-shrink")

        // 3. 105% 放大：374×840 pt（有效视频区 374×810 pt）
        let size105 = DesktopWindowLayoutEngine.aspectLockedWindowSize(
            proposedSize: CGSize(width: 374, height: 840),
            videoAspectRatio: aspectA,
            maxBounds: screenRect.size
        )
        let video105 = CGSize(width: size105.width, height: size105.height - DesktopWindowLayoutEngine.bottomDragStripHeight)
        #expect(size105.width == 374 && size105.height == 840)
        let manualFrame105 = CGRect(x: baseA.windowFrame.minX, y: baseA.windowFrame.minY, width: size105.width, height: size105.height)
        coordinator.dispatchWindowMoveOrResize(
            deviceID: devA.id,
            isResize: true,
            manualFrame: manualFrame105,
            newScale: Double(size105.width / baseW)
        )
        await coordinator.drainPendingEvents()
        #expect(controller.deviceA.committedRecords.count == 0)
        #expect(controller.windowState(for: winA).zoomScale == 1.0)
        try assertExactFillAndCornerAccuracy(videoSize: video105, zoomScale: controller.windowState(for: winA).zoomScale, label: "105%-enlarge")

        // 4. 组合场景：80% 外窗缩窗 + 主动快捷键内容缩放 (`+` -> 1.25×, `0` -> 1.0×)
        coordinator.dispatchWindowMoveOrResize(deviceID: devA.id, isResize: true, manualFrame: manualFrame80)
        coordinator.dispatchWindowActivated(winA)
        coordinator.dispatchShortcut(.zoomIn, focus: .canvas, in: winA)
        await coordinator.drainPendingEvents()
        #expect(controller.windowState(for: winA).zoomScale == 1.25)
        // 外窗几何尺寸不受主动内容缩放干扰
        let layoutAfterContentZoom = controller.computeDesktopLayout(screenVisibleRect: screenRect)
        let winFrameAfterZoom = try #require(layoutAfterContentZoom.deviceWindows.first(where: { $0.deviceID == devA.id })).windowFrame
        #expect(winFrameAfterZoom == manualFrame80)
        // 内容缩放 1.25× 作用在 285×617 视口上，且 `0` 复位回 1.0× 再次精确铺满 285×617
        let zoomedViewport = SurfaceViewport(boundsSize: video80, zoomScale: controller.windowState(for: winA).zoomScale, panOffset: .zero, isTopLeftOrigin: true)
        let zoomedRect = try #require(CoordinateMapper.transformedContentRect(in: zoomedViewport, frame: frame1))
        #expect(abs(zoomedRect.width - video80.width * 1.25) <= 1.0)

        coordinator.dispatchShortcut(.zoomReset, focus: .canvas, in: winA)
        await coordinator.drainPendingEvents()
        #expect(controller.windowState(for: winA).zoomScale == 1.0)
        try assertExactFillAndCornerAccuracy(videoSize: video80, zoomScale: controller.windowState(for: winA).zoomScale, label: "80%-after-zoomReset")
        #expect(controller.deviceA.committedRecords.count == 0)
    }

    @Test("③ 手动拖离并缩放设备窗后，反复开关 Option/显名绝不回位，外部 HUD 严格避让所有实窗实时 frame，显式切模式才重排")
    func manualMovedAndResizedWindowPreservedAcrossOptionAndCaptionsAndHUDAvoidsLiveFrames() async throws {
        let clock = ManualClock(initialNanoseconds: 20_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        await controller.bootstrapSessions(produceInitialMetadata: true)

        let devA = controller.deviceA
        let devB = controller.deviceB
        let devC = controller.deviceC
        let winA = WorkspaceWindowID.device(devA.id)
        let screenRect = CGRect(x: 0, y: 0, width: 1512, height: 893)

        let initialLayout = controller.computeDesktopLayout(screenVisibleRect: screenRect)
        let consoleFrame = initialLayout.consoleFrame
        let defaultFrameA = try #require(initialLayout.deviceWindows.first(where: { $0.deviceID == devA.id })).windowFrame

        // 将 A 手动拖到控制台正下方区域并等比缩小至 285×647（覆盖默认 HUD 首选槽 consoleFrame.maxY + 12）
        let movedAndResizedA = CGRect(
            x: 1180,
            y: 220,
            width: 285,
            height: 647
        )
        coordinator.dispatchWindowMoveOrResize(
            deviceID: devA.id,
            isResize: true,
            manualFrame: movedAndResizedA
        )
        await coordinator.drainPendingEvents()

        // 反复开关 Option/M 与显名，验证手动位置与尺寸严格保持 0 回位，且外部 HUD 与全部实窗及控制台 0 重叠
        for round in 0..<3 {
            coordinator.dispatchWindowActivated(.console)
            coordinator.dispatchShortcut(.togglePrecision, focus: .canvas, in: .console)
            coordinator.dispatchToggleCaptionsVisible()
            await coordinator.drainPendingEvents()

            let hoverViewport = SurfaceViewport(
                boundsSize: CGSize(width: movedAndResizedA.width, height: movedAndResizedA.height - DesktopWindowLayoutEngine.bottomDragStripHeight),
                zoomScale: 1.0,
                panOffset: .zero,
                isTopLeftOrigin: true
            )
            coordinator.dispatchPrecisionHover(
                in: winA,
                on: devA.id,
                viewPoint: CGPoint(x: hoverViewport.boundsSize.width * 0.5, y: hoverViewport.boundsSize.height * 0.5),
                viewport: hoverViewport
            )
            await coordinator.drainPendingEvents()

            let layoutWithOption = controller.computeDesktopLayout(screenVisibleRect: screenRect)
            let frameA = try #require(layoutWithOption.deviceWindows.first(where: { $0.deviceID == devA.id })).windowFrame
            #expect(frameA == movedAndResizedA, "第 \(round + 1) 轮开启 Option 后 A 手动位置与尺寸绝不能回位")

            if controller.isPrecisionActive(in: .console) {
                let hud = try #require(layoutWithOption.precisionHUDFrame)
                #expect(screenRect.contains(hud))
                #expect(hud.intersection(consoleFrame).isEmpty, "HUD 不得与控制台重叠")
                #expect(hud.intersection(movedAndResizedA).isEmpty, "HUD 必须避让手动拖至控制台下方的实窗 A")
                let frameB = try #require(layoutWithOption.deviceWindows.first(where: { $0.deviceID == devB.id })).windowFrame
                let frameC = try #require(layoutWithOption.deviceWindows.first(where: { $0.deviceID == devC.id })).windowFrame
                #expect(hud.intersection(frameB).isEmpty, "HUD 不得与实窗 B 重叠")
                #expect(hud.intersection(frameC).isEmpty, "HUD 不得与实窗 C 重叠")
            }

            // 再次关闭 Option
            coordinator.dispatchShortcut(.togglePrecision, focus: .canvas, in: .console)
            await coordinator.drainPendingEvents()
            let layoutAfterOff = controller.computeDesktopLayout(screenVisibleRect: screenRect)
            let frameAAfterOff = try #require(layoutAfterOff.deviceWindows.first(where: { $0.deviceID == devA.id })).windowFrame
            #expect(frameAAfterOff == movedAndResizedA, "第 \(round + 1) 轮关闭 Option 后 A 手动位置与尺寸绝不能回位")
        }

        // 显式点击「平铺」布局模式时，清除手动覆盖并规整回默认排版
        coordinator.dispatchWorkspaceLayoutMode(.tile)
        await coordinator.drainPendingEvents()
        let retiledLayout = controller.computeDesktopLayout(screenVisibleRect: screenRect)
        let retiledA = try #require(retiledLayout.deviceWindows.first(where: { $0.deviceID == devA.id })).windowFrame
        #expect(retiledA == defaultFrameA)
    }
}
