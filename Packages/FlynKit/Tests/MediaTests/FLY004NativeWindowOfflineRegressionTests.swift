import CoreGraphics
import CoreVideo
import DeviceCore
import Foundation
import Media
import Metal
import Testing

@Suite("FLY-004 原生窗口显示、缩放、设备切换、断线与关闭重开离线回归集")
@MainActor
struct FLY004NativeWindowOfflineRegressionTests {

    // MARK: - 确定性带标记模拟像素帧生成辅助（零 NSWindow，直接供 LatestFrameSlot 与 MetalVideoRenderer 消费）

    private struct RGBMarker: Equatable {
        let r: UInt8
        let g: UInt8
        let b: UInt8

        func matches(_ bgra: (b: UInt8, g: UInt8, r: UInt8, a: UInt8), tolerance: Int = 8) -> Bool {
            abs(Int(bgra.r) - Int(r)) <= tolerance
                && abs(Int(bgra.g) - Int(g)) <= tolerance
                && abs(Int(bgra.b) - Int(b)) <= tolerance
        }
    }

    /// Metal 渲染器默认清屏底色 MTLClearColor(red: 0.06, green: 0.09, blue: 0.14, alpha: 1.0) -> RGB(15, 23, 36)
    private static let rendererClearMarker = RGBMarker(r: 15, g: 23, b: 36)
    private static let markerDeviceAFirst = RGBMarker(r: 28, g: 132, b: 242)
    private static let markerDeviceALate = RGBMarker(r: 230, g: 56, b: 190)
    private static let markerDeviceBFirst = RGBMarker(r: 44, g: 204, b: 112)
    private static let markerPreCloseOld = RGBMarker(r: 232, g: 64, b: 52)
    private static let markerPostReopenNew = RGBMarker(r: 36, g: 196, b: 214)

    private static func makeTaggedBGRAPixelBuffer(size: PixelSize, marker: RGBMarker) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            size.width,
            size.height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        let pb = try #require(status == kCVReturnSuccess ? pixelBuffer : nil)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        let base = try #require(CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self))
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<size.height {
            let row = base.advanced(by: y * bytesPerRow)
            for x in 0..<size.width {
                let offset = x * 4
                row[offset + 0] = marker.b
                row[offset + 1] = marker.g
                row[offset + 2] = marker.r
                row[offset + 3] = 255
            }
        }
        return pb
    }

    // MARK: - AC-02：显示与缩放（横屏帧、竖屏帧 × 初显、放大、缩小共六个观察点 + 窗口边界锁定）

    @Test("AC-02 横屏与竖屏画面在初显、放大、缩小六个观察点及窗口尺寸调整后严格保持源帧原始宽高比")
    func ac02_landscapeAndPortraitPreserveAspectRatioAcrossSixObservationPoints() async throws {
        let clock = ManualClock(initialNanoseconds: 5_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        await controller.bootstrapSessions(produceInitialMetadata: false)

        let mtlDevice = try #require(MTLCreateSystemDefaultDevice())
        let dev = controller.deviceA
        let slot = LatestFrameSlot(deviceID: dev.id)
        let binding = controller.bindSurfaceSynchronously(
            windowID: .device(dev.id),
            surfaceID: UUID(),
            bindingGeneration: 1,
            deviceID: dev.id
        )
        let renderer = try MetalVideoRenderer(
            device: mtlDevice,
            frameSlot: slot,
            bindingKey: binding,
            clock: clock
        )

        // 选取与横屏（1920×1080 = 1.7778）及竖屏（1080×2340 = 0.4615）比例均不相同的三档可用区域：初显、放大、缩小
        let availableAreas: [(phase: String, size: CGSize)] = [
            ("初显", CGSize(width: 900, height: 700)),   // 比例 1.2857
            ("放大", CGSize(width: 1400, height: 1050)), // 比例 1.3333
            ("缩小", CGSize(width: 420, height: 350))    // 比例 1.2000
        ]

        let sourceSpecs: [(label: String, size: PixelSize, marker: RGBMarker, frameID: UInt64)] = [
            ("横屏帧", PixelSize(width: 1920, height: 1080), Self.markerDeviceAFirst, 1),
            ("竖屏帧", PixelSize(width: 1080, height: 2340), Self.markerDeviceBFirst, 2)
        ]

        var observedRecords: [String] = []

        for spec in sourceSpecs {
            let snapshot = try #require(
                await controller.ingestGeneratedFrame(
                    for: dev.id,
                    orientation: .portrait0,
                    sourceSize: spec.size,
                    frameTag: "\(spec.label)-\(spec.size.width)x\(spec.size.height)",
                    explicitFrameID: spec.frameID
                )
            )
            let pb = try Self.makeTaggedBGRAPixelBuffer(size: spec.size, marker: spec.marker)
            #expect(slot.publish(PresentedFrame(pixelBuffer: pb, snapshot: snapshot, formatGeneration: spec.frameID)) == true)

            // 校验动态帧到达后 effectiveVideoAspectRatio 实时跟随当前源帧比例（修复横屏源帧被静态 nativeSize 错锁）
            let liveAspect = controller.effectiveVideoAspectRatio(for: dev.id, displayedFrame: snapshot)
            #expect(abs(liveAspect - spec.size.aspectRatio) < 1e-9)

            let srcW = Double(snapshot.displayContentPixelSize.width)
            let srcH = Double(snapshot.displayContentPixelSize.height)

            for area in availableAreas {
                let viewport = SurfaceViewport(
                    boundsSize: area.size,
                    zoomScale: 1.0,
                    panOffset: .zero,
                    isTopLeftOrigin: true
                )
                let contentRect = try #require(CoordinateMapper.transformedContentRect(in: viewport, frame: snapshot))
                let uniforms = try #require(MetalVideoRenderer.makeUniforms(viewport: viewport, frame: snapshot, pixelBuffer: pb))

                // 1. 核对连续逻辑点画面矩形：宽×源高 与 高×源宽 精确一致，且与 Metal Uniforms 完全吻合
                let exactCrossDiff = abs(Double(contentRect.width) * srcH - Double(contentRect.height) * srcW)
                #expect(
                    exactCrossDiff < 1e-3,
                    "\(spec.label)-\(area.phase): 连续内容矩形 \(contentRect.size) 偏离源尺寸 \(spec.size)，差值 \(exactCrossDiff)"
                )

                let uniformW = Double(uniforms.viewportRect.z) * Double(area.size.width)
                let uniformH = Double(uniforms.viewportRect.w) * Double(area.size.height)
                #expect(abs(uniformW - Double(contentRect.width)) < 0.01)
                #expect(abs(uniformH - Double(contentRect.height)) < 0.01)

                // 2. 按 1 pt 布局单位处理整点取整后的画面矩形交叉乘积核对（每维最多 ±0.5 pt 舍入）
                let roundedW = Double(contentRect.width.rounded(.toNearestOrAwayFromZero))
                let roundedH = Double(contentRect.height.rounded(.toNearestOrAwayFromZero))
                let roundedCrossDiff = abs(roundedW * srcH - roundedH * srcW)
                let maxOnePointRoundingDiff = 0.5 * (srcW + srcH)
                #expect(
                    roundedCrossDiff <= maxOnePointRoundingDiff,
                    "\(spec.label)-\(area.phase): 取整尺寸 \(Int(roundedW))x\(Int(roundedH)) 超出 1pt 取整容差"
                )

                // 3. 画面完整位于可用区域内、至少一边贴合边界，且留白区点击被严格拒绝
                let availableBounds = CGRect(origin: .zero, size: area.size)
                #expect(availableBounds.insetBy(dx: -0.01, dy: -0.01).contains(contentRect))
                let touchesWidth = abs(contentRect.width - area.size.width) < 0.01
                let touchesHeight = abs(contentRect.height - area.size.height) < 0.01
                #expect(touchesWidth || touchesHeight)

                if !touchesWidth {
                    // 左右存在 pillarbox 留白
                    let pillarClick = CoordinateMapper.map(viewPoint: CGPoint(x: 2, y: area.size.height * 0.5), viewport: viewport, frame: snapshot)
                    #expect(pillarClick == .failure(.outOfBounds))
                }
                if !touchesHeight {
                    // 上下存在 letterbox 留白
                    let letterClick = CoordinateMapper.map(viewPoint: CGPoint(x: area.size.width * 0.5, y: 2), viewport: viewport, frame: snapshot)
                    #expect(letterClick == .failure(.outOfBounds))
                }

                // 4. 真实 GPU 离屏纹理光栅化验证：内容矩形内为源帧特征色，留白区为清屏背景色
                let rendered = try #require(renderer.renderOffscreen(viewportSize: area.size))
                let renderedRect = try #require(rendered.contentRect)
                #expect(rendered.drawnSnapshot?.frameID == snapshot.frameID)
                #expect(abs(renderedRect.width - contentRect.width) < 0.001)
                #expect(abs(renderedRect.height - contentRect.height) < 0.001)

                let centerPixel = try #require(
                    rendered.readBGRA(
                        x: Int(renderedRect.midX.rounded(.down)),
                        y: Int(renderedRect.midY.rounded(.down))
                    )
                )
                #expect(spec.marker.matches(centerPixel), "\(spec.label)-\(area.phase): 画面中心像素应为当前源帧标记色")

                let inset = 3
                let topLeftInner = try #require(rendered.readBGRA(x: Int(ceil(renderedRect.minX)) + inset, y: Int(ceil(renderedRect.minY)) + inset))
                let bottomRightInner = try #require(rendered.readBGRA(x: Int(floor(renderedRect.maxX)) - inset, y: Int(floor(renderedRect.maxY)) - inset))
                #expect(spec.marker.matches(topLeftInner))
                #expect(spec.marker.matches(bottomRightInner))

                if renderedRect.minX >= 4 {
                    let leftMarginPixel = try #require(rendered.readBGRA(x: 1, y: Int(area.size.height * 0.5)))
                    #expect(Self.rendererClearMarker.matches(leftMarginPixel), "\(spec.label)-\(area.phase): 左侧留白应为清屏底色")
                }
                if renderedRect.minY >= 4 {
                    let topMarginPixel = try #require(rendered.readBGRA(x: Int(area.size.width * 0.5), y: 1))
                    #expect(Self.rendererClearMarker.matches(topMarginPixel), "\(spec.label)-\(area.phase): 顶部留白应为清屏底色")
                }

                let record = "\(spec.label)(\(spec.size.width)x\(spec.size.height)) @ \(area.phase)可用区(\(Int(area.size.width))x\(Int(area.size.height))) -> 画面矩形(\(String(format: "%.2f", contentRect.width))x\(String(format: "%.2f", contentRect.height)), 整点 \(Int(roundedW))x\(Int(roundedH)))"
                observedRecords.append(record)
                print("[FLY-004 AC-02] \(record)")
            }

            // 5. 同时核对独立无边框窗口等比缩放锁定（含受限 maxBounds 边界缩小）
            for proposed in [CGSize(width: 200, height: 150), CGSize(width: 520, height: 420), CGSize(width: 960, height: 740)] {
                let locked = DesktopWindowLayoutEngine.aspectLockedWindowSize(
                    proposedSize: proposed,
                    videoAspectRatio: liveAspect,
                    maxBounds: CGSize(width: 280, height: 680)
                )
                let lockedVideoW = Double(locked.width)
                let lockedVideoH = Double(locked.height - DesktopWindowLayoutEngine.bottomDragStripHeight)
                let lockedDiff = abs(lockedVideoW * srcH - lockedVideoH * srcW)
                #expect(
                    lockedDiff <= 0.5 * (srcW + srcH),
                    "\(spec.label) 窗口等比锁定尺寸 \(lockedVideoW)x\(lockedVideoH) 偏离源帧比例，差值 \(lockedDiff)"
                )
            }
        }

        #expect(observedRecords.count == 6)
    }

    // MARK: - AC-03：设备切换（显示 A -> 切 B 暂缓 B 首帧 -> B 首帧前后分别安排 A 旧帧晚到）

    @Test("AC-03 从设备 A 切换到设备 B 后立即清除 A 画面，B 首帧前后 A 旧帧晚到均无回显，B 到达后稳定显示 B")
    func ac03_switchFromDeviceAToDeviceBClearsAAndIgnoresLateAFramesBeforeAndAfterBFirstFrame() async throws {
        let clock = ManualClock(initialNanoseconds: 10_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        await controller.bootstrapSessions(produceInitialMetadata: false)

        let mtlDevice = try #require(MTLCreateSystemDefaultDevice())
        let devA = controller.deviceA
        let devB = controller.deviceB
        let slotA = LatestFrameSlot(deviceID: devA.id)
        let slotB = LatestFrameSlot(deviceID: devB.id)
        let hostSurfaceID = UUID()
        let viewportSize = CGSize(width: 360, height: 780)

        // 1. 单机窗口首先绑定并显示设备 A（送入 MARK-A#1）
        coordinator.dispatchWindowActivated(.main)
        coordinator.dispatchToggleSolo(in: .main, deviceID: devA.id)
        await coordinator.drainPendingEvents()

        let renderer = try MetalVideoRenderer(device: mtlDevice, frameSlot: slotA, bindingKey: nil, clock: clock)
        let bindingA = coordinator.bindSurfaceSynchronously(
            windowID: .main,
            surfaceID: hostSurfaceID,
            bindingGeneration: 1,
            deviceID: devA.id
        ) { boundKey in
            renderer.rebind(frameSlot: slotA, bindingKey: boundKey, onPresented: nil)
        }
        await coordinator.drainPendingEvents()

        let frameA1 = try #require(
            await controller.ingestGeneratedFrame(
                for: devA.id,
                sourceSize: devA.nativeSize,
                frameTag: "MARK-A#1",
                explicitFrameID: 1
            )
        )
        let pbA1 = try Self.makeTaggedBGRAPixelBuffer(size: devA.nativeSize, marker: Self.markerDeviceAFirst)
        #expect(slotA.publish(PresentedFrame(pixelBuffer: pbA1, snapshot: frameA1, formatGeneration: 1)) == true)
        clock.advance(nanoseconds: 5_000_000)
        coordinator.dispatchPresentationReceipt(
            PresentationReceipt(
                binding: bindingA,
                session: frameA1.session,
                frameID: frameA1.frameID,
                geometryID: frameA1.geometryID,
                producedAtNanoseconds: frameA1.producedAtNanoseconds,
                presentedAtNanoseconds: clock.nowNanoseconds()
            )
        )
        await coordinator.drainPendingEvents()

        // 验证步骤 1：窗口正显示设备 A 的 MARK-A#1
        #expect(renderer.currentRenderableSnapshot?.session.deviceID == devA.id)
        #expect(renderer.currentRenderableSnapshot?.frameTag == "MARK-A#1")
        let passStep1 = try #require(renderer.renderOffscreen(viewportSize: viewportSize))
        #expect(passStep1.drawnSnapshot?.frameTag == "MARK-A#1")
        let centerStep1 = try #require(passStep1.readBGRA(x: 180, y: 390))
        #expect(Self.markerDeviceAFirst.matches(centerStep1))

        // 2. 从设备 A 切换到设备 B，主动暂缓（扣住）B 的首帧（slotB 为空）
        coordinator.dispatchSelectDevice(devB.id, in: .main, from: .main)
        await coordinator.drainPendingEvents()
        #expect(controller.windowState(for: .main).soloDeviceID == devB.id)
        #expect(controller.currentSurfaceBinding(for: devA.id) == nil, "切到 B 后设备 A 的旧窗口绑定必须立即失效")
        #expect(devA.session.currentSnapshot.activePresentation == nil)

        let bindingB = coordinator.bindSurfaceSynchronously(
            windowID: .main,
            surfaceID: hostSurfaceID,
            bindingGeneration: 2,
            deviceID: devB.id
        ) { boundKey in
            renderer.rebind(frameSlot: slotB, bindingKey: boundKey, onPresented: nil)
        }
        await coordinator.drainPendingEvents()

        // 验证步骤 2（等待 B 首帧期间）：窗口中 A 的画面已完全消失，渲染输出清屏底色
        #expect(slotB.readLatest() == nil)
        #expect(renderer.currentRenderableSnapshot == nil)
        let passStep2 = try #require(renderer.renderOffscreen(viewportSize: viewportSize))
        #expect(passStep2.drawnSnapshot == nil)
        #expect(passStep2.boundDeviceID == devB.id)
        let centerStep2 = try #require(passStep2.readBGRA(x: 180, y: 390))
        #expect(Self.rendererClearMarker.matches(centerStep2), "B 首帧到达前窗口必须清屏，不得残留 A 的像素")

        // 3. 在 B 首帧到达前，安排 A 旧帧（MARK-A-LATE-PRE-B#2）及旧绑定回执晚到
        let lateFrameA2 = try #require(
            await controller.ingestGeneratedFrame(
                for: devA.id,
                sourceSize: devA.nativeSize,
                frameTag: "MARK-A-LATE-PRE-B#2",
                explicitFrameID: 2
            )
        )
        let pbA2 = try Self.makeTaggedBGRAPixelBuffer(size: devA.nativeSize, marker: Self.markerDeviceALate)
        _ = slotA.publish(PresentedFrame(pixelBuffer: pbA2, snapshot: lateFrameA2, formatGeneration: 1))
        clock.advance(nanoseconds: 5_000_000)
        var latePreBAccepted: Bool?
        coordinator.dispatchPresentationReceipt(
            PresentationReceipt(
                binding: bindingA,
                session: lateFrameA2.session,
                frameID: lateFrameA2.frameID,
                geometryID: lateFrameA2.geometryID,
                producedAtNanoseconds: lateFrameA2.producedAtNanoseconds,
                presentedAtNanoseconds: clock.nowNanoseconds()
            )
        ) { accepted in
            latePreBAccepted = accepted
        }
        await coordinator.drainPendingEvents()

        // 验证步骤 3：B 首帧前 A 晚到帧绝不回显到窗口，且旧窗口回执被拒绝
        #expect(latePreBAccepted == false)
        #expect(renderer.currentRenderableSnapshot == nil)
        let passStep3 = try #require(renderer.renderOffscreen(viewportSize: viewportSize))
        #expect(passStep3.drawnSnapshot == nil)
        let centerStep3 = try #require(passStep3.readBGRA(x: 180, y: 390))
        #expect(Self.rendererClearMarker.matches(centerStep3), "B 首帧前 A 晚到帧不得在窗口产生任何回显")

        // 4. 释放设备 B 首帧（MARK-B#1）并完成呈现
        let frameB1 = try #require(
            await controller.ingestGeneratedFrame(
                for: devB.id,
                sourceSize: devB.nativeSize,
                frameTag: "MARK-B#1",
                explicitFrameID: 1
            )
        )
        let pbB1 = try Self.makeTaggedBGRAPixelBuffer(size: devB.nativeSize, marker: Self.markerDeviceBFirst)
        #expect(slotB.publish(PresentedFrame(pixelBuffer: pbB1, snapshot: frameB1, formatGeneration: 1)) == true)
        clock.advance(nanoseconds: 5_000_000)
        var bFirstAccepted: Bool?
        coordinator.dispatchPresentationReceipt(
            PresentationReceipt(
                binding: bindingB,
                session: frameB1.session,
                frameID: frameB1.frameID,
                geometryID: frameB1.geometryID,
                producedAtNanoseconds: frameB1.producedAtNanoseconds,
                presentedAtNanoseconds: clock.nowNanoseconds()
            )
        ) { accepted in
            bFirstAccepted = accepted
        }
        await coordinator.drainPendingEvents()

        // 验证步骤 4：B 首帧到达后正确显示 B 的画面与标记
        #expect(bFirstAccepted == true)
        #expect(renderer.currentRenderableSnapshot?.session.deviceID == devB.id)
        #expect(renderer.currentRenderableSnapshot?.frameTag == "MARK-B#1")
        let passStep4 = try #require(renderer.renderOffscreen(viewportSize: viewportSize))
        #expect(passStep4.drawnSnapshot?.session.deviceID == devB.id)
        #expect(passStep4.drawnSnapshot?.frameTag == "MARK-B#1")
        let centerStep4 = try #require(passStep4.readBGRA(x: 180, y: 390))
        #expect(Self.markerDeviceBFirst.matches(centerStep4), "B 首帧到达后窗口必须显示 B 的特征画面")

        // 5. 在 B 首帧到达后，再次安排 A 旧帧（MARK-A-LATE-POST-B#3）及旧绑定回执晚到
        let lateFrameA3 = try #require(
            await controller.ingestGeneratedFrame(
                for: devA.id,
                sourceSize: devA.nativeSize,
                frameTag: "MARK-A-LATE-POST-B#3",
                explicitFrameID: 3
            )
        )
        let pbA3 = try Self.makeTaggedBGRAPixelBuffer(size: devA.nativeSize, marker: Self.markerDeviceALate)
        _ = slotA.publish(PresentedFrame(pixelBuffer: pbA3, snapshot: lateFrameA3, formatGeneration: 1))
        clock.advance(nanoseconds: 5_000_000)
        var latePostBAccepted: Bool?
        coordinator.dispatchPresentationReceipt(
            PresentationReceipt(
                binding: bindingA,
                session: lateFrameA3.session,
                frameID: lateFrameA3.frameID,
                geometryID: lateFrameA3.geometryID,
                producedAtNanoseconds: lateFrameA3.producedAtNanoseconds,
                presentedAtNanoseconds: clock.nowNanoseconds()
            )
        ) { accepted in
            latePostBAccepted = accepted
        }
        await coordinator.drainPendingEvents()

        // 验证步骤 5：B 首帧后 A 晚到帧依然零回显，窗口稳定保持显示 B
        #expect(latePostBAccepted == false)
        #expect(renderer.currentRenderableSnapshot?.session.deviceID == devB.id)
        #expect(renderer.currentRenderableSnapshot?.frameTag == "MARK-B#1")
        let passStep5 = try #require(renderer.renderOffscreen(viewportSize: viewportSize))
        #expect(passStep5.drawnSnapshot?.session.deviceID == devB.id)
        #expect(passStep5.drawnSnapshot?.frameTag == "MARK-B#1")
        let centerStep5 = try #require(passStep5.readBGRA(x: 180, y: 390))
        #expect(Self.markerDeviceBFirst.matches(centerStep5))
    }

    // MARK: - AC-04：当前设备断线后，窗口明确显示该设备已断开且对应设备身份

    @Test("AC-04 当前已显示画面的设备触发断线后，窗口呈现明确指明当前设备身份的已断开状态且不影响他机")
    func ac04_currentDeviceDisconnectClearlyDisplaysDisconnectedIdentityInWindow() async throws {
        let clock = ManualClock(initialNanoseconds: 20_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        await controller.bootstrapSessions(produceInitialMetadata: false)

        let devA = controller.deviceA
        let devB = controller.deviceB
        let devC = controller.deviceC
        let winA = WorkspaceWindowID.device(devA.id)
        let winB = WorkspaceWindowID.device(devB.id)
        let surfA = UUID()
        let surfB = UUID()

        let bindingA = coordinator.bindSurfaceSynchronously(windowID: winA, surfaceID: surfA, bindingGeneration: 1, deviceID: devA.id) { _ in }
        let bindingB = coordinator.bindSurfaceSynchronously(windowID: winB, surfaceID: surfB, bindingGeneration: 1, deviceID: devB.id) { _ in }
        await coordinator.drainPendingEvents()

        let frameA1 = try #require(await controller.ingestGeneratedFrame(for: devA.id, frameTag: "MARK-A#1", explicitFrameID: 1))
        let frameB1 = try #require(await controller.ingestGeneratedFrame(for: devB.id, frameTag: "MARK-B#1", explicitFrameID: 1))
        clock.advance(nanoseconds: 5_000_000)
        coordinator.dispatchPresentationReceipt(
            PresentationReceipt(
                binding: bindingA,
                session: frameA1.session,
                frameID: frameA1.frameID,
                geometryID: frameA1.geometryID,
                producedAtNanoseconds: frameA1.producedAtNanoseconds,
                presentedAtNanoseconds: clock.nowNanoseconds()
            )
        )
        clock.advance(nanoseconds: 5_000_000)
        coordinator.dispatchPresentationReceipt(
            PresentationReceipt(
                binding: bindingB,
                session: frameB1.session,
                frameID: frameB1.frameID,
                geometryID: frameB1.geometryID,
                producedAtNanoseconds: frameB1.producedAtNanoseconds,
                presentedAtNanoseconds: clock.nowNanoseconds()
            )
        )
        await coordinator.drainPendingEvents()

        // 先选中设备 A 作为当前操控设备，并故意关闭常规名称签显示（检验断线后是否仍强制向用户展示设备身份与断开状态）
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 356, height: 771))
        coordinator.dispatchWindowActivated(winA)
        coordinator.dispatchPointerDown(.init(windowID: winA, surfaceID: surfA, deviceID: devA.id, viewPoint: CGPoint(x: 178, y: 385), viewport: viewport))
        coordinator.dispatchPointerUp(.init(windowID: winA, surfaceID: surfA, deviceID: devA.id, viewPoint: CGPoint(x: 178, y: 385), viewport: viewport))
        coordinator.dispatchToggleCaptionsVisible()
        await coordinator.drainPendingEvents()

        #expect(controller.globalInputTargetID == devA.id)
        #expect(controller.areCaptionsVisible == false)
        let beforeDisconnectA = try #require(controller.windowPresentationState(for: devA.id))
        #expect(beforeDisconnectA.connectionState == .live)
        #expect(beforeDisconnectA.showsDisconnectedOverlay == false)

        // 1. 当前设备 A 在已有画面显示时触发模拟断线
        coordinator.dispatchSimulateDisconnect(deviceID: devA.id)
        await coordinator.drainPendingEvents()

        let stateA = try #require(controller.windowPresentationState(for: devA.id))
        #expect(stateA.deviceID == devA.id)
        #expect(stateA.deviceShortName == "iPhone 15 Pro")
        #expect(stateA.connectionState == .disconnected)
        #expect(stateA.showsDisconnectedOverlay == true)
        #expect(stateA.disconnectOverlayTitle == "iPhone 15 Pro 已断开")
        #expect(stateA.statusBadgeText == "已断开")
        #expect(stateA.windowTitle == "Flyn · iPhone 15 Pro（已断开）")
        #expect(stateA.accessibilityStatusValue == "iPhone 15 Pro 已断开")
        #expect(stateA.isCaptionPillForcedVisible == true, "即使此前关闭了名称签，断线窗口也必须强制显示设备身份与已断开胶囊")
        #expect(controller.globalInputTargetID == nil, "当前设备断线后必须立即撤销输入目标")
        #expect(controller.onlineCountSummaryText == "2 就绪 · 1 掉线")

        // 核对未断线的设备 B 与仅投屏 C 窗口绝不误显示已断开
        let stateBWhileAOffline = try #require(controller.windowPresentationState(for: devB.id))
        #expect(stateBWhileAOffline.connectionState == .live)
        #expect(stateBWhileAOffline.showsDisconnectedOverlay == false)
        #expect(stateBWhileAOffline.disconnectOverlayTitle == nil)

        let stateC = try #require(controller.windowPresentationState(for: devC.id))
        #expect(stateC.connectionState == .viewOnly)
        #expect(stateC.showsDisconnectedOverlay == false)

        // 2. 设备 B 在已有画面显示时通过底层 DeviceSession 触发传输连接断开，同样必须明确指明 Pixel 9 Pro 已断开
        _ = await devB.session.invalidateSessionAndBeginReconnect(
            reason: "USB 传输连接已断开",
            recoverable: true,
            keepVideoFrozen: true
        )
        let stateBDisconnected = try #require(controller.windowPresentationState(for: devB.id))
        #expect(stateBDisconnected.deviceID == devB.id)
        #expect(stateBDisconnected.deviceShortName == "Pixel 9 Pro")
        #expect(stateBDisconnected.connectionState == .disconnected)
        #expect(stateBDisconnected.showsDisconnectedOverlay == true)
        #expect(stateBDisconnected.disconnectOverlayTitle == "Pixel 9 Pro 已断开")
        #expect(stateBDisconnected.disconnectOverlayDetail == "USB 传输连接已断开")
        #expect(stateBDisconnected.statusBadgeText == "已断开")
        #expect(stateBDisconnected.windowTitle == "Flyn · Pixel 9 Pro（已断开）")
        #expect(controller.onlineCountSummaryText == "1 就绪 · 2 掉线")
    }

    // MARK: - AC-05：关闭并重开同一设备窗口（新帧到达前无关闭前旧画面，新帧到达后显示本次画面）

    @Test("AC-05 关闭并重开同一设备窗口后，新帧到达前不显示关闭前旧标记画面，新帧到达后显示本次新标记画面")
    func ac05_closeAndReopenSameDeviceWindowShowsNoStaleFrameBeforeFreshFrameAndDisplaysNewFrameAfterArrival() async throws {
        let clock = ManualClock(initialNanoseconds: 30_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        await controller.bootstrapSessions(produceInitialMetadata: false)

        let mtlDevice = try #require(MTLCreateSystemDefaultDevice())
        let devA = controller.deviceA
        let winA = WorkspaceWindowID.device(devA.id)
        let slotA = LatestFrameSlot(deviceID: devA.id)
        let surfaceID = UUID()
        let viewportSize = CGSize(width: 356, height: 771)

        let renderer = try MetalVideoRenderer(device: mtlDevice, frameSlot: slotA, bindingKey: nil, clock: clock)

        // 1. 初始窗口绑定并送入带旧标记 MARK-A-OLD#10 的模拟帧
        let binding1 = coordinator.bindSurfaceSynchronously(
            windowID: winA,
            surfaceID: surfaceID,
            bindingGeneration: 1,
            deviceID: devA.id
        ) { boundKey in
            renderer.rebind(frameSlot: slotA, bindingKey: boundKey, onPresented: nil)
        }
        await coordinator.drainPendingEvents()

        let oldFrame = try #require(
            await controller.ingestGeneratedFrame(
                for: devA.id,
                sourceSize: devA.nativeSize,
                frameTag: "MARK-A-OLD#10",
                explicitFrameID: 10
            )
        )
        let oldPB = try Self.makeTaggedBGRAPixelBuffer(size: devA.nativeSize, marker: Self.markerPreCloseOld)
        #expect(slotA.publish(PresentedFrame(pixelBuffer: oldPB, snapshot: oldFrame, formatGeneration: 1)) == true)
        clock.advance(nanoseconds: 5_000_000)
        var oldPresented: Bool?
        coordinator.dispatchPresentationReceipt(
            PresentationReceipt(
                binding: binding1,
                session: oldFrame.session,
                frameID: oldFrame.frameID,
                geometryID: oldFrame.geometryID,
                producedAtNanoseconds: oldFrame.producedAtNanoseconds,
                presentedAtNanoseconds: clock.nowNanoseconds()
            )
        ) { accepted in
            oldPresented = accepted
        }
        await coordinator.drainPendingEvents()

        #expect(oldPresented == true)
        let stateBeforeClose = try #require(
            controller.windowPresentationState(for: devA.id, slotFrame: slotA.readLatest()?.snapshot, hasExplicitSlotSnapshot: true)
        )
        #expect(stateBeforeClose.isWindowOpen == true)
        #expect(stateBeforeClose.displayedFrame?.frameTag == "MARK-A-OLD#10")
        let passBeforeClose = try #require(renderer.renderOffscreen(viewportSize: viewportSize))
        #expect(passBeforeClose.drawnSnapshot?.frameTag == "MARK-A-OLD#10")
        let centerBeforeClose = try #require(passBeforeClose.readBGRA(x: 178, y: 385))
        #expect(Self.markerPreCloseOld.matches(centerBeforeClose))
        let generationBeforeClose = devA.session.currentSnapshot.session.generation

        // 2. 关闭设备 A 窗口（沿生产 WorkspaceViewModel.handleDeviceWindowClosed 同一路径清理帧槽）
        slotA.setRenderingPaused(true)
        slotA.clearForWindowCloseOrReopen()
        coordinator.dispatchCloseDeviceWindow(devA.id)
        await coordinator.drainPendingEvents()

        #expect(controller.isDeviceWindowOpen(devA.id) == false)
        #expect(slotA.readLatest() == nil)
        #expect(devA.session.currentSnapshot.session.generation == generationBeforeClose)

        // 3. 重开同一设备 A 窗口并重绑画布，主动扣住新帧（暂不送入 frameID > 10 的新帧）
        slotA.clearForWindowCloseOrReopen()
        slotA.setRenderingPaused(false)
        coordinator.dispatchReopenDeviceWindow(devA.id, isColdStart: false)
        await coordinator.drainPendingEvents()

        let binding2 = coordinator.bindSurfaceSynchronously(
            windowID: winA,
            surfaceID: surfaceID,
            bindingGeneration: 2,
            deviceID: devA.id
        ) { boundKey in
            renderer.rebind(frameSlot: slotA, bindingKey: boundKey, onPresented: nil)
        }
        await coordinator.drainPendingEvents()

        // 验证步骤 3a：重开后首次呈现（新帧到达前），帧槽、窗口呈现状态与 GPU 纹理均无关闭前旧画面
        #expect(controller.isDeviceWindowOpen(devA.id) == true)
        #expect(slotA.readLatest() == nil)
        #expect(renderer.currentRenderableSnapshot == nil)

        let stateBeforeFreshFrame = try #require(
            controller.windowPresentationState(for: devA.id, slotFrame: slotA.readLatest()?.snapshot, hasExplicitSlotSnapshot: true)
        )
        #expect(stateBeforeFreshFrame.displayedFrame == nil)
        #expect(stateBeforeFreshFrame.isAwaitingFreshFrame == true)
        // 即使不传显式 slotFrame，控制器自身门槛也识别出会话中的旧 frameID=10 属于关窗前旧帧，不作为重开后可见帧
        let stateFromSessionOnly = try #require(controller.windowPresentationState(for: devA.id))
        #expect(stateFromSessionOnly.displayedFrame == nil)
        #expect(stateFromSessionOnly.isAwaitingFreshFrame == true)

        let passAfterReopenBeforeFresh = try #require(renderer.renderOffscreen(viewportSize: viewportSize))
        #expect(passAfterReopenBeforeFresh.drawnSnapshot == nil)
        let centerBeforeFresh = try #require(passAfterReopenBeforeFresh.readBGRA(x: 178, y: 385))
        #expect(Self.rendererClearMarker.matches(centerBeforeFresh), "重开窗口后新帧到达前必须清屏，绝不显示关闭前的旧画面")

        // 验证步骤 3b：若关窗前的同帧号/落后帧号迟到帧尝试写入槽位或上报回执，一律拒绝
        let lateOldFrameAcceptedBySlot = slotA.publish(PresentedFrame(pixelBuffer: oldPB, snapshot: oldFrame, formatGeneration: 1))
        #expect(lateOldFrameAcceptedBySlot == false)
        clock.advance(nanoseconds: 5_000_000)
        var staleReceiptAccepted: Bool?
        coordinator.dispatchPresentationReceipt(
            PresentationReceipt(
                binding: binding2,
                session: oldFrame.session,
                frameID: oldFrame.frameID,
                geometryID: oldFrame.geometryID,
                producedAtNanoseconds: oldFrame.producedAtNanoseconds,
                presentedAtNanoseconds: clock.nowNanoseconds()
            )
        ) { accepted in
            staleReceiptAccepted = accepted
        }
        await coordinator.drainPendingEvents()
        #expect(staleReceiptAccepted == false)

        // 4. 释放带新标记 MARK-A-NEW#11 的本次新帧并完成呈现
        let newFrame = try #require(
            await controller.ingestGeneratedFrame(
                for: devA.id,
                sourceSize: devA.nativeSize,
                frameTag: "MARK-A-NEW#11",
                explicitFrameID: 11
            )
        )
        let newPB = try Self.makeTaggedBGRAPixelBuffer(size: devA.nativeSize, marker: Self.markerPostReopenNew)
        #expect(slotA.publish(PresentedFrame(pixelBuffer: newPB, snapshot: newFrame, formatGeneration: 1)) == true)
        clock.advance(nanoseconds: 5_000_000)
        var newReceiptAccepted: Bool?
        coordinator.dispatchPresentationReceipt(
            PresentationReceipt(
                binding: binding2,
                session: newFrame.session,
                frameID: newFrame.frameID,
                geometryID: newFrame.geometryID,
                producedAtNanoseconds: newFrame.producedAtNanoseconds,
                presentedAtNanoseconds: clock.nowNanoseconds()
            )
        ) { accepted in
            newReceiptAccepted = accepted
        }
        await coordinator.drainPendingEvents()

        // 验证步骤 4：新帧到达后，窗口正确显示本次新标记画面
        #expect(newReceiptAccepted == true)
        #expect(renderer.currentRenderableSnapshot?.frameTag == "MARK-A-NEW#11")
        let stateAfterFreshFrame = try #require(
            controller.windowPresentationState(for: devA.id, slotFrame: slotA.readLatest()?.snapshot, hasExplicitSlotSnapshot: true)
        )
        #expect(stateAfterFreshFrame.displayedFrame?.frameTag == "MARK-A-NEW#11")
        #expect(stateAfterFreshFrame.isAwaitingFreshFrame == false)

        let passAfterFresh = try #require(renderer.renderOffscreen(viewportSize: viewportSize))
        #expect(passAfterFresh.drawnSnapshot?.frameTag == "MARK-A-NEW#11")
        let centerAfterFresh = try #require(passAfterFresh.readBGRA(x: 178, y: 385))
        #expect(Self.markerPostReopenNew.matches(centerAfterFresh), "新帧到达后窗口必须显示本次新标记画面")
    }

    @Test("AC-05 跨会话代次重开守卫：关闭期间会话换代后，重开传入旧代显式快照被拒绝且保持等待态，新代首帧到达后正常显示")
    func ac05_crossGenerationCloseAndReopenRejectsStaleGenerationExplicitSlotSnapshotThenDisplaysNewGenerationFirstFrame() async throws {
        let clock = ManualClock(initialNanoseconds: 40_000_000_000)
        let controller = OfflineWorkspaceController(clock: clock)
        let coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        await controller.bootstrapSessions(produceInitialMetadata: false)

        let devA = controller.deviceA
        let winA = WorkspaceWindowID.device(devA.id)
        let surfaceID = UUID()

        // 将设备 A 推进至第 7 代并显示关闭前帧（gen=7, frameID=10）
        while devA.session.currentSnapshot.session.generation < 7 {
            _ = await devA.session.invalidateSessionAndBeginReconnect(
                reason: "预置推进会话代次",
                recoverable: true,
                keepVideoFrozen: false
            )
            let snap = devA.session.currentPermitSnapshot
            _ = await devA.session.markRecovered(
                controlReady: true,
                capabilities: .fullReplay,
                expectedSession: snap.session,
                expectedConnectionEpoch: snap.connectionEpoch
            )
        }
        #expect(devA.session.currentSnapshot.session.generation == 7)

        let bindingGen7 = coordinator.bindSurfaceSynchronously(
            windowID: winA,
            surfaceID: surfaceID,
            bindingGeneration: 1,
            deviceID: devA.id
        ) { _ in }
        await coordinator.drainPendingEvents()

        let gen7OldFrame = try #require(
            await controller.ingestGeneratedFrame(
                for: devA.id,
                sourceSize: devA.nativeSize,
                frameTag: "MARK-A-GEN7-OLD#10",
                explicitFrameID: 10
            )
        )
        #expect(gen7OldFrame.session.generation == 7)
        clock.advance(nanoseconds: 5_000_000)
        #expect(
            await controller.receivePresentationReceipt(
                PresentationReceipt(
                    binding: bindingGen7,
                    session: gen7OldFrame.session,
                    frameID: gen7OldFrame.frameID,
                    geometryID: gen7OldFrame.geometryID,
                    producedAtNanoseconds: gen7OldFrame.producedAtNanoseconds,
                    presentedAtNanoseconds: clock.nowNanoseconds()
                )
            ) == true
        )
        let stateGen7BeforeClose = try #require(
            controller.windowPresentationState(for: devA.id, slotFrame: gen7OldFrame, hasExplicitSlotSnapshot: true)
        )
        #expect(stateGen7BeforeClose.displayedFrame?.frameTag == "MARK-A-GEN7-OLD#10")

        // 1. 关闭窗口（记录第 7 代重开门槛），并在关闭期间模拟掉线与恢复使会话切换到第 8 代（扣住第 8 代首帧）
        coordinator.dispatchCloseDeviceWindow(devA.id)
        await coordinator.drainPendingEvents()
        #expect(controller.isDeviceWindowOpen(devA.id) == false)

        await controller.simulateDisconnect(deviceID: devA.id, reason: "关闭期间连接中断")
        _ = await controller.simulateRecover(deviceID: devA.id, produceMetadataFrame: false)
        #expect(devA.session.currentSnapshot.session.generation == 8)
        // 此时会话 latestFrame 仍停留在第 7 代冻结帧
        #expect(devA.session.currentSnapshot.latestFrame?.session.generation == 7)

        // 2. 重开窗口（门槛切换到第 8 代），把关闭前保存的第 7 代帧作为显式槽快照传入
        coordinator.dispatchReopenDeviceWindow(devA.id, isColdStart: false)
        await coordinator.drainPendingEvents()
        let bindingGen8 = coordinator.bindSurfaceSynchronously(
            windowID: winA,
            surfaceID: surfaceID,
            bindingGeneration: 2,
            deviceID: devA.id
        ) { _ in }
        await coordinator.drainPendingEvents()

        #expect(controller.isFrameEligibleForCurrentWindowSession(gen7OldFrame, deviceID: devA.id) == false)
        let stateWithStaleGen7ExplicitSlot = try #require(
            controller.windowPresentationState(
                for: devA.id,
                slotFrame: gen7OldFrame,
                hasExplicitSlotSnapshot: true
            )
        )
        #expect(stateWithStaleGen7ExplicitSlot.displayedFrame == nil, "关闭前第 7 代旧帧绝不能绕过第 8 代重开门槛显示")
        #expect(stateWithStaleGen7ExplicitSlot.isAwaitingFreshFrame == true)

        let stateFromSessionBeforeGen8Frame = try #require(controller.windowPresentationState(for: devA.id))
        #expect(stateFromSessionBeforeGen8Frame.displayedFrame == nil)
        #expect(stateFromSessionBeforeGen8Frame.isAwaitingFreshFrame == true)

        // 3. 随后收到第 8 代首帧（frameID = 1）并呈现，窗口立即通过校验并显示第 8 代新画面
        let gen8FirstFrame = try #require(
            await controller.ingestGeneratedFrame(
                for: devA.id,
                sourceSize: devA.nativeSize,
                frameTag: "MARK-A-GEN8-NEW#1",
                explicitFrameID: 1
            )
        )
        #expect(gen8FirstFrame.session.generation == 8)
        #expect(gen8FirstFrame.frameID == 1)

        // 关窗的同代帧号门槛不能拦住下一代从 1 开始的首帧，迟到的旧代清屏也不能清掉它。
        let slot = LatestFrameSlot(deviceID: devA.id)
        let pixels = try Self.makeTaggedBGRAPixelBuffer(size: devA.nativeSize, marker: Self.markerPostReopenNew)
        let old = PresentedFrame(pixelBuffer: pixels, snapshot: gen7OldFrame, formatGeneration: 2)
        #expect(slot.publish(old))
        slot.clearForWindowCloseOrReopen()
        #expect(!slot.publish(old))
        slot.invalidateSession(throughGeneration: 7)
        slot.clearForWindowCloseOrReopen()
        #expect(slot.publish(PresentedFrame(pixelBuffer: pixels, snapshot: gen8FirstFrame, formatGeneration: 1)))
        slot.invalidateSession(throughGeneration: 7)
        #expect(!slot.publish(old))
        #expect(slot.readLatest()?.snapshot == gen8FirstFrame)
        #expect(controller.isFrameEligibleForCurrentWindowSession(gen8FirstFrame, deviceID: devA.id) == true)
        clock.advance(nanoseconds: 5_000_000)
        #expect(
            await controller.receivePresentationReceipt(
                PresentationReceipt(
                    binding: bindingGen8,
                    session: gen8FirstFrame.session,
                    frameID: gen8FirstFrame.frameID,
                    geometryID: gen8FirstFrame.geometryID,
                    producedAtNanoseconds: gen8FirstFrame.producedAtNanoseconds,
                    presentedAtNanoseconds: clock.nowNanoseconds()
                )
            ) == true
        )

        let stateAfterGen8FirstFrame = try #require(
            controller.windowPresentationState(
                for: devA.id,
                slotFrame: gen8FirstFrame,
                hasExplicitSlotSnapshot: true
            )
        )
        #expect(stateAfterGen8FirstFrame.displayedFrame?.session.generation == 8)
        #expect(stateAfterGen8FirstFrame.displayedFrame?.frameTag == "MARK-A-GEN8-NEW#1")
        #expect(stateAfterGen8FirstFrame.isAwaitingFreshFrame == false)
    }

    // MARK: - F-092：NativeVideoSurfaceView 卸载后重绑必须恢复 MTKView.delegate（覆盖同代次关窗重开与跨代次重连）

    @Test("F-092 回归：NativeVideoSurfaceView 经 teardownSurface 卸载后，同代次重绑（不断线关窗重开）与跨代次重绑均须恢复 MTKView.delegate 并正常渲染新帧")
    func f092_nativeVideoSurfaceViewRestoresMTKViewDelegateAfterTeardownAndRebind() async throws {
        let clock = ManualClock(initialNanoseconds: 20_000_000_000)
        let deviceID = UUID()
        let viewport = CGSize(width: 360, height: 780)
        let surface = NativeVideoSurfaceView(
            windowID: "win-rebind-test",
            deviceID: deviceID,
            viewportSize: viewport,
            clock: clock
        )
        let renderer = try #require(surface.renderer)
        #expect(surface.delegate === renderer)

        // 1. 绑定第 1 代会话并提交首帧
        let gen1 = SessionKey(deviceID: deviceID, generation: 1)
        surface.bindToSession(gen1, windowID: "win-rebind-test", clearDisplayedFrame: true)
        let size = PixelSize(width: 540, height: 1170)
        let pb1 = try Self.makeTaggedBGRAPixelBuffer(size: size, marker: Self.markerPreCloseOld)
        let snap1 = FrameSnapshot(
            session: gen1,
            frameID: 1,
            geometryID: 1,
            sourceSize: size,
            orientation: .portrait0,
            frameTag: "GEN1-BEFORE-TEARDOWN",
            receivedAtNanoseconds: clock.nowNanoseconds()
        )
        #expect(surface.submitFrameOnMainThread(PresentedFrame(pixelBuffer: pb1, snapshot: snap1, formatGeneration: 1), frameTag: snap1.frameTag))
        #expect(surface.committedFrameSnapshot?.frameTag == "GEN1-BEFORE-TEARDOWN")

        // 2. 场景 A（不断线关窗重开 / 同代次重绑）：卸载视图后再次绑定同一个 gen1 会话
        surface.teardownSurface(clearDisplayedFrame: true)
        #expect(surface.isTornDown == true)
        #expect(surface.delegate == nil)
        #expect(surface.committedFrameSnapshot == nil)

        surface.bindToSession(gen1, windowID: "win-rebind-same-gen", clearDisplayedFrame: true)
        #expect(surface.isTornDown == false)
        #expect(surface.delegate === renderer, "同代次关窗重开重绑必须恢复 self.delegate === self.renderer")

        // 关窗前的旧帧号（frameID <= 1）迟到到达时必须被拦截
        let sameGenStaleRejected = surface.submitFrameOnMainThread(
            PresentedFrame(pixelBuffer: pb1, snapshot: snap1, formatGeneration: 1),
            frameTag: "GEN1-PRE-CLOSE-STALE"
        )
        #expect(sameGenStaleRejected == false, "关窗前同代次旧帧号迟到回调必须被拦截")

        // 重开窗口后的同代次新帧（gen1, frameID: 2, formatGeneration: 1）必须被正常接收并渲染，绝不可因 UInt64.max 水位线锁死而黑屏
        let pbSameGenReopen = try Self.makeTaggedBGRAPixelBuffer(size: size, marker: Self.markerDeviceBFirst)
        let snap1Frame2 = FrameSnapshot(
            session: gen1,
            frameID: 2,
            geometryID: 1,
            sourceSize: size,
            orientation: .portrait0,
            frameTag: "GEN1-AFTER-SAME-SESSION-REOPEN",
            receivedAtNanoseconds: clock.nowNanoseconds()
        )
        #expect(
            surface.submitFrameOnMainThread(
                PresentedFrame(pixelBuffer: pbSameGenReopen, snapshot: snap1Frame2, formatGeneration: 1),
                frameTag: snap1Frame2.frameTag
            ),
            "不断线关窗重开后，同会话代次的新帧必须正常提交上屏"
        )
        #expect(surface.committedFrameSnapshot?.frameTag == "GEN1-AFTER-SAME-SESSION-REOPEN")
        let renderedSameGen = try surface.renderOffscreenSnapshot()
        let rectSameGen = try #require(renderedSameGen.contentRectInPixels)
        let centerSameGen = try #require(renderedSameGen.colorAtPixel(x: Int(rectSameGen.midX), y: Int(rectSameGen.midY)))
        #expect(Self.markerDeviceBFirst.matches((b: centerSameGen.b, g: centerSameGen.g, r: centerSameGen.r, a: centerSameGen.a)))

        // 3. 场景 B（断线重连 / 跨代次重绑）：再次卸载并重绑第 2 代会话，必须恢复 delegate、拦截第 1 代旧帧并渲染第 2 代新帧
        surface.teardownSurface(clearDisplayedFrame: true)
        #expect(surface.isTornDown == true)
        #expect(surface.delegate == nil)

        let gen2 = SessionKey(deviceID: deviceID, generation: 2)
        surface.bindToSession(gen2, windowID: "win-rebind-test", clearDisplayedFrame: true)
        #expect(surface.isTornDown == false)
        #expect(surface.delegate === renderer, "teardownSurface 清空 delegate 后，bindToSession 必须重新绑定 self.delegate = self.renderer")

        let staleRejected = surface.submitFrameOnMainThread(
            PresentedFrame(pixelBuffer: pbSameGenReopen, snapshot: snap1Frame2, formatGeneration: 1),
            frameTag: "GEN1-STALE-AFTER-GEN2-REBIND"
        )
        #expect(staleRejected == false)

        let pb2 = try Self.makeTaggedBGRAPixelBuffer(size: size, marker: Self.markerPostReopenNew)
        let snap2 = FrameSnapshot(
            session: gen2,
            frameID: 1,
            geometryID: 2,
            sourceSize: size,
            orientation: .portrait0,
            frameTag: "GEN2-AFTER-REBIND",
            receivedAtNanoseconds: clock.nowNanoseconds()
        )
        #expect(surface.submitFrameOnMainThread(PresentedFrame(pixelBuffer: pb2, snapshot: snap2, formatGeneration: 2), frameTag: snap2.frameTag))
        #expect(surface.committedFrameSnapshot?.frameTag == "GEN2-AFTER-REBIND")

        let rendered = try surface.renderOffscreenSnapshot()
        let rect = try #require(rendered.contentRectInPixels)
        let center = try #require(rendered.colorAtPixel(x: Int(rect.midX), y: Int(rect.midY)))
        #expect(Self.markerPostReopenNew.matches((b: center.b, g: center.g, r: center.r, a: center.a)))
    }
}
