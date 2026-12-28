@testable import AndroidBridge
import CoreGraphics
import CoreMedia
import DeviceCore
import Foundation
import Media
import Metal
import Testing
import os

/// FLY-005 离线验收与风险反例回归套件（严格离线：0 真机连接、0 桌面弹窗、0 共享 adb server 重启）。
///
/// 逐条对应冻结验收契约：
/// - AC-01：USB 设备发现与授权分流，未授权设备零启动且状态轨迹绝不短暂进入投屏；
/// - AC-02：已授权设备首帧主线程送达并显示在对应绑定原生视图，离屏 Metal 渲染像素与样本一致；
/// - AC-03：连续回放竖屏与横屏流中旋转画面，原生视图有效内容显示区域宽高比及离屏渲染边界与画面严格一致；
/// - AC-04：同一设备 USB 断线重连递增代次，新首帧前、后注入的旧会话迟到帧均被拦截，不污染渲染记录与新画面；
/// - AC-05：退出投屏按会话代次精确释放独占资源（逐笔核对零重复释放、阻断未知/异主释放），共享资源与其他会话持续可用。
@Suite("FLY-005 Android USB 投屏原生客户端离线接入与离屏渲染验收")
struct AndroidUsbNativeIntegrationOfflineTests {

    // MARK: - 颜色断言与主线程排空辅助

    private static let clearBackgroundExpected = OffscreenRGBAColor(r: 15, g: 23, b: 36)

    private static func assertColorMatches(
        _ actual: OffscreenRGBAColor?,
        expected: OffscreenRGBAColor,
        tolerance: Int = 38,
        label: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard let actual else {
            Issue.record("离屏像素采样为空：\(label)", sourceLocation: sourceLocation)
            return
        }
        let dr = abs(Int(actual.r) - Int(expected.r))
        let dg = abs(Int(actual.g) - Int(expected.g))
        let db = abs(Int(actual.b) - Int(expected.b))
        #expect(
            dr <= tolerance && dg <= tolerance && db <= tolerance,
            "\(label) 像素不匹配：实际=(\(actual.r),\(actual.g),\(actual.b)) 期望=(\(expected.r),\(expected.g),\(expected.b)) 容差=\(tolerance)",
            sourceLocation: sourceLocation
        )
    }

    @MainActor
    private static func waitUntilCommitsReach(
        on view: NativeVideoSurfaceView,
        minimumCount: Int,
        maxAttempts: Int = 40
    ) async {
        for _ in 0..<maxAttempts {
            if view.renderCommitRecords.count >= minimumCount {
                return
            }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private static func settleMainActorQueue(cycles: Int = 5) async {
        for _ in 0..<cycles {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    // MARK: - AC-01：USB 设备发现、授权状态区分与未授权零启动门禁

    @Test("AC-01：发现混合未授权与已授权 USB 设备样本，区分授权状态，未授权设备全程不启动视频会话且状态轨迹零投屏")
    @MainActor
    func ac01_usbDiscoveryDistinguishesAuthorizationAndBlocksUnauthorizedWithoutTransientLaunch() async throws {
        let clock = ManualClock(initialNanoseconds: 1_000_000_000)
        let resourceTracker = AndroidUsbResourceTracker(registerDefaultSharedResources: true, clock: clock)
        let transportSpawnedForTags = OSAllocatedUnfairLock<[String]>(initialState: [])

        let coordinator = AndroidUsbCastingCoordinator(
            resourceTracker: resourceTracker,
            clock: clock
        ) { deviceID, deviceTag, session, scidHex in
            transportSpawnedForTags.withLock { $0.append(deviceTag) }
            return ReplayScrcpyUsbStreamTransport(
                deviceID: deviceID,
                session: session,
                scidHex: scidHex,
                clock: clock
            )
        }

        let unauthIdentity = DeviceIdentityToken(verifiedIdentifier: "MOCK-USB-UNAUTH-001")
        let authIdentity = DeviceIdentityToken(verifiedIdentifier: "MOCK-USB-AUTH-002")
        let offlineIdentity = DeviceIdentityToken(verifiedIdentifier: "MOCK-USB-OFFLINE-003")
        coordinator.setDeviceTag("USB-UNAUTH-01", for: unauthIdentity)
        coordinator.setDeviceTag("USB-AUTH-02", for: authIdentity)
        coordinator.setDeviceTag("USB-OFFLINE-03", for: offlineIdentity)

        // 注入包含未授权 USB、已授权 USB、离线 USB 以及无线设备（应被 USB 发现过滤）的脱敏 track-devices 协议包。
        let mixedWirePacket = AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
            "MOCK-USB-UNAUTH-001 unauthorized product:mock_unauth model:Pixel_Unauth transport_id:11",
            "MOCK-USB-AUTH-002 device product:mock_auth model:Pixel_Auth transport_id:12",
            "MOCK-USB-OFFLINE-003 offline product:mock_off model:Pixel_Offline transport_id:13",
            "192.168.50.88:41555 device model:Wireless_Ignored transport_id:14"
        ])

        let discovered = try await coordinator.ingestAdbTrackDevicesWireChunk(
            mixedWirePacket,
            autoStartAuthorized: false
        )

        // 1. 仅纳入 3 台 USB 设备，无线设备不混入 USB 投屏列表。
        #expect(discovered.count == 3)
        let unauthEntry = try #require(discovered.first { $0.deviceTag == "USB-UNAUTH-01" })
        let authEntry = try #require(discovered.first { $0.deviceTag == "USB-AUTH-02" })
        let offlineEntry = try #require(discovered.first { $0.deviceTag == "USB-OFFLINE-03" })

        #expect(unauthEntry.deviceID != authEntry.deviceID)
        #expect(unauthEntry.authorizationState == .unauthorized)
        #expect(unauthEntry.castingPhase == .blockedUnauthorized)
        #expect(authEntry.authorizationState == .authorized)
        #expect(authEntry.castingPhase == .discovered)
        #expect(offlineEntry.authorizationState == .unavailable(.offline))

        // 2. 显式尝试对未授权与离线设备发起投屏：必须前置拦截，0 传输实例、0 资源申请、0 启动记录。
        let unauthStart = try await coordinator.startCasting(for: unauthEntry.deviceID)
        #expect(unauthStart == .blockedUnauthorized(deviceID: unauthEntry.deviceID))

        let offlineStart = try await coordinator.startCasting(for: offlineEntry.deviceID)
        if case .blockedUnavailable(let blockedID, _) = offlineStart {
            #expect(blockedID == offlineEntry.deviceID)
        } else {
            Issue.record("离线 USB 设备应被阻断启动，实际结果：\(offlineStart)")
        }

        // 风险 1 防护：检查完整历史状态变迁轨迹，未授权设备在任意时刻均未进入过 .starting 或 .casting。
        let unauthTrajectory = coordinator.stateTransitions.filter { $0.deviceID == unauthEntry.deviceID }
        #expect(!unauthTrajectory.isEmpty)
        #expect(unauthTrajectory.allSatisfy { !$0.toPhase.isEnteringOrActiveCasting })
        #expect(coordinator.sessionLaunchRecords.filter { $0.deviceID == unauthEntry.deviceID }.isEmpty)
        #expect(transportSpawnedForTags.withLock { $0 }.isEmpty)
        #expect(coordinator.deviceSession(for: unauthEntry.deviceID)?.currentSnapshot.videoState == .waiting)

        // 3. 启动已授权 USB 设备：成功建立第 1 代次会话，未授权设备依旧保持 0 启动记录与 blockedUnauthorized。
        let authStart = try await coordinator.startCasting(for: authEntry.deviceID)
        if case .started(let startedSession, _) = authStart {
            #expect(startedSession == SessionKey(deviceID: authEntry.deviceID, generation: 1))
        } else {
            Issue.record("已授权 USB 设备应成功进入投屏，实际结果：\(authStart)")
        }

        #expect(coordinator.sessionLaunchRecords.count == 1)
        #expect(coordinator.sessionLaunchRecords[0].deviceID == authEntry.deviceID)
        #expect(transportSpawnedForTags.withLock { $0 } == ["USB-AUTH-02"])
        #expect(coordinator.deviceEntry(for: unauthEntry.deviceID)?.castingPhase == .blockedUnauthorized)
        #expect(coordinator.deviceEntry(for: unauthEntry.deviceID)?.activeSession == nil)

        // 4. 动态授权状态变迁：原先未授权设备在手机确认授权后复用同一内部 deviceID 并允许启动；
        //    而已投屏设备若中途被撤销授权（unauthorized），立即使会话失效并退出投屏态。
        let updatedWirePacket = AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
            "MOCK-USB-UNAUTH-001 device product:mock_unauth model:Pixel_Unauth transport_id:11",
            "MOCK-USB-AUTH-002 unauthorized product:mock_auth model:Pixel_Auth transport_id:12"
        ])
        _ = try await coordinator.ingestAdbTrackDevicesWireChunk(updatedWirePacket, autoStartAuthorized: false)

        let promotedEntry = try #require(coordinator.deviceEntry(for: unauthEntry.deviceID))
        #expect(promotedEntry.deviceID == unauthEntry.deviceID)
        #expect(promotedEntry.authorizationState == .authorized)
        #expect(promotedEntry.castingPhase == .discovered)

        let revokedEntry = try #require(coordinator.deviceEntry(for: authEntry.deviceID))
        #expect(revokedEntry.authorizationState == .unauthorized)
        #expect(revokedEntry.castingPhase == .blockedUnauthorized)
        #expect(revokedEntry.activeSession == nil)

        let promotedStart = try await coordinator.startCasting(for: promotedEntry.deviceID)
        if case .started(let promotedSession, _) = promotedStart {
            #expect(promotedSession.deviceID == unauthEntry.deviceID)
        } else {
            Issue.record("确认授权后的 USB 设备应可正常启动投屏")
        }

        _ = await coordinator.stopCasting(for: promotedEntry.deviceID)
    }

    // MARK: - AC-02：已授权设备首帧主线程渲染至对应绑定原生视图

    @Test("AC-02：向已授权 USB 设备送入可识别测试首帧，离屏核对对应原生视图渲染像素与设备绑定")
    @MainActor
    func ac02_authorizedDeviceFirstFrameRendersInBoundNativeViewOffscreen() async throws {
        let mtlDevice = try #require(MTLCreateSystemDefaultDevice(), "当前主机缺少 Metal 设备")
        let clock = ManualClock(initialNanoseconds: 2_000_000_000)
        let coordinator = AndroidUsbCastingCoordinator(clock: clock, metalDevice: mtlDevice)

        let idA = DeviceIdentityToken(verifiedIdentifier: "MOCK-USB-VIEW-A")
        let idB = DeviceIdentityToken(verifiedIdentifier: "MOCK-USB-VIEW-B")
        coordinator.setDeviceTag("USB-DEV-A", for: idA)
        coordinator.setDeviceTag("USB-DEV-B", for: idB)

        let packet = AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
            "MOCK-USB-VIEW-A device model:Phone_A transport_id:21",
            "MOCK-USB-VIEW-B device model:Phone_B transport_id:22"
        ])
        let discovered = try await coordinator.ingestAdbTrackDevicesWireChunk(packet, autoStartAuthorized: true)
        let devA = try #require(discovered.first { $0.deviceTag == "USB-DEV-A" })
        let devB = try #require(discovered.first { $0.deviceTag == "USB-DEV-B" })

        let viewA = coordinator.nativeView(for: devA.deviceID, viewportSize: CGSize(width: 360, height: 640))
        let viewB = coordinator.nativeView(for: devB.deviceID, viewportSize: CGSize(width: 360, height: 640))

        // 核对原生视图绑定关系及跨设备误绑拦截。
        #expect(viewA !== viewB)
        #expect(viewA.boundDeviceID == devA.deviceID)
        #expect(viewB.boundDeviceID == devB.deviceID)
        #expect(viewA.currentBindingKey.deviceID == devA.deviceID)
        #expect(viewB.currentBindingKey.deviceID == devB.deviceID)
        #expect(coordinator.bindNativeView(viewB, for: devA.deviceID) == false)

        // 为设备 A、设备 B 分别构造四象限颜色截然不同的 scrcpy 5.0.1 H.264 首帧样本。
        let paletteA = DirectionalQuadrantPalette(
            topLeft: OffscreenRGBAColor(r: 235, g: 35, b: 35),     // 红
            topRight: OffscreenRGBAColor(r: 35, g: 220, b: 55),    // 绿
            bottomLeft: OffscreenRGBAColor(r: 35, g: 80, b: 240),  // 蓝
            bottomRight: OffscreenRGBAColor(r: 240, g: 220, b: 35) // 黄
        )
        let paletteB = DirectionalQuadrantPalette(
            topLeft: OffscreenRGBAColor(r: 225, g: 40, b: 220),    // 品红
            topRight: OffscreenRGBAColor(r: 30, g: 220, b: 230),   // 青
            bottomLeft: OffscreenRGBAColor(r: 240, g: 145, b: 25), // 橙
            bottomRight: OffscreenRGBAColor(r: 235, g: 235, b: 235)// 白
        )

        let sizePortrait = PixelSize(width: 360, height: 640)
        let streamA = try #require(
            AndroidOfflineScrcpySampleBuilder.makeInitialScrcpyStreamChunk(
                deviceName: "Phone_A",
                size: sizePortrait,
                palette: paletteA
            )
        )
        let streamB = try #require(
            AndroidOfflineScrcpySampleBuilder.makeInitialScrcpyStreamChunk(
                deviceName: "Phone_B",
                size: sizePortrait,
                palette: paletteB
            )
        )

        let transportA = try #require(coordinator.activeTransport(for: devA.deviceID) as? ReplayScrcpyUsbStreamTransport)
        let transportB = try #require(coordinator.activeTransport(for: devB.deviceID) as? ReplayScrcpyUsbStreamTransport)

        let decodedB = try #require(
            try transportB.feedScrcpyStreamChunkSynchronously(streamB, frameTag: "devB-first-frame")
        )
        _ = try transportA.feedScrcpyStreamChunkSynchronously(streamA, frameTag: "devA-first-frame")

        await Self.waitUntilCommitsReach(on: viewA, minimumCount: 1)
        await Self.waitUntilCommitsReach(on: viewB, minimumCount: 1)

        #expect(viewA.renderCommitRecords.count == 1)
        #expect(viewA.renderCommitRecords[0].deviceID == devA.deviceID)
        #expect(viewA.renderCommitRecords[0].frameTag == "devA-first-frame")
        #expect(viewB.renderCommitRecords.count == 1)
        #expect(viewB.renderCommitRecords[0].deviceID == devB.deviceID)
        #expect(viewB.renderCommitRecords[0].frameTag == "devB-first-frame")

        // 反例校验：尝试将设备 B 的帧错投到设备 A 的原生视图，必须在最终提交前被拒绝且不污染 viewA。
        let crossDeviceAccepted = viewA.submitFrameOnMainThread(
            decodedB,
            originDeviceID: devB.deviceID,
            originSession: decodedB.snapshot.session,
            frameTag: "wrong-device-frame"
        )
        #expect(crossDeviceAccepted == false)
        #expect(viewA.renderCommitRecords.count == 1)
        #expect(viewA.droppedSubmissions.count == 1)
        if case .deviceMismatch(let expected, let actual) = viewA.droppedSubmissions[0].reason {
            #expect(expected == devA.deviceID && actual == devB.deviceID)
        } else {
            Issue.record("异机帧应记录为 deviceMismatch")
        }

        // 离屏 GPU 渲染读回：分别核对 viewA 与 viewB 的四象限颜色与生成图像尺寸，证明零错投与方向准确。
        let renderedA = try viewA.renderOffscreenSnapshot(scaleFactor: 1.0)
        let cgImageA = try #require(renderedA.makeCGImage())
        #expect(cgImageA.width == 360 && cgImageA.height == 640)
        Self.assertColorMatches(renderedA.colorInContent(normalizedU: 0.25, normalizedV: 0.25), expected: paletteA.topLeft, label: "viewA 左上象限")
        Self.assertColorMatches(renderedA.colorInContent(normalizedU: 0.75, normalizedV: 0.25), expected: paletteA.topRight, label: "viewA 右上象限")
        Self.assertColorMatches(renderedA.colorInContent(normalizedU: 0.25, normalizedV: 0.75), expected: paletteA.bottomLeft, label: "viewA 左下象限")
        Self.assertColorMatches(renderedA.colorInContent(normalizedU: 0.75, normalizedV: 0.75), expected: paletteA.bottomRight, label: "viewA 右下象限")

        let renderedB = try viewB.renderOffscreenSnapshot(scaleFactor: 1.0)
        Self.assertColorMatches(renderedB.colorInContent(normalizedU: 0.25, normalizedV: 0.25), expected: paletteB.topLeft, label: "viewB 左上象限")
        Self.assertColorMatches(renderedB.colorInContent(normalizedU: 0.75, normalizedV: 0.25), expected: paletteB.topRight, label: "viewB 右上象限")
        Self.assertColorMatches(renderedB.colorInContent(normalizedU: 0.25, normalizedV: 0.75), expected: paletteB.bottomLeft, label: "viewB 左下象限")
        Self.assertColorMatches(renderedB.colorInContent(normalizedU: 0.75, normalizedV: 0.75), expected: paletteB.bottomRight, label: "viewB 右下象限")

        _ = await coordinator.stopCasting(for: devA.deviceID)
        _ = await coordinator.stopCasting(for: devB.deviceID)
    }

    // MARK: - AC-03：设备旋转后原生视图按旋转后宽高比更新内容显示区域

    @Test("AC-03：连续回放竖屏与横屏画面，核对原生视图视频内容显示区域宽高比及离屏渲染黑边边界")
    @MainActor
    func ac03_rotationUpdatesNativeViewContentAspectRatioAndRenderedBoundaries() async throws {
        let mtlDevice = try #require(MTLCreateSystemDefaultDevice(), "当前主机缺少 Metal 设备")
        let clock = ManualClock(initialNanoseconds: 3_000_000_000)
        let coordinator = AndroidUsbCastingCoordinator(clock: clock, metalDevice: mtlDevice)

        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-USB-ROTATE-01")
        coordinator.setDeviceTag("USB-ROTATE-01", for: identity)

        let discovered = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-USB-ROTATE-01 device model:Pixel_Rotate transport_id:31"
            ]),
            autoStartAuthorized: true
        )
        let dev = try #require(discovered.first)

        // 使用 480×480 正方形视口承载视图，使竖屏（左右柱状留白 pillarbox）与横屏（上下信箱留白 letterbox）的内容边界均可独立测量。
        let view = coordinator.nativeView(for: dev.deviceID, viewportSize: CGSize(width: 480, height: 480))
        let transport = try #require(coordinator.activeTransport(for: dev.deviceID) as? ReplayScrcpyUsbStreamTransport)

        let portraitSize = PixelSize(width: 360, height: 640)   // 9:16 = 0.5625
        let landscapeSize = PixelSize(width: 640, height: 360)  // 16:9 = 1.777777...

        let portraitPalette = DirectionalQuadrantPalette(
            topLeft: OffscreenRGBAColor(r: 235, g: 35, b: 35),
            topRight: OffscreenRGBAColor(r: 35, g: 220, b: 55),
            bottomLeft: OffscreenRGBAColor(r: 35, g: 80, b: 240),
            bottomRight: OffscreenRGBAColor(r: 240, g: 220, b: 35)
        )
        let landscapePalette = DirectionalQuadrantPalette(
            topLeft: OffscreenRGBAColor(r: 30, g: 220, b: 230),
            topRight: OffscreenRGBAColor(r: 225, g: 40, b: 220),
            bottomLeft: OffscreenRGBAColor(r: 240, g: 140, b: 25),
            bottomRight: OffscreenRGBAColor(r: 235, g: 235, b: 235)
        )
        let portraitReturnPalette = DirectionalQuadrantPalette(
            topLeft: OffscreenRGBAColor(r: 40, g: 225, b: 60),
            topRight: OffscreenRGBAColor(r: 235, g: 40, b: 40),
            bottomLeft: OffscreenRGBAColor(r: 240, g: 220, b: 35),
            bottomRight: OffscreenRGBAColor(r: 40, g: 85, b: 240)
        )

        // 1. 回放竖屏 360×640 首帧：有效内容区域应为 (x: 105, y: 0, width: 270, height: 480)，宽高比 9:16 = 0.5625。
        let portraitStream = try #require(
            AndroidOfflineScrcpySampleBuilder.makeInitialScrcpyStreamChunk(
                deviceName: "Pixel_Rotate",
                size: portraitSize,
                palette: portraitPalette,
                ptsMicros: 16_666
            )
        )
        _ = try transport.feedScrcpyStreamChunkSynchronously(portraitStream, frameTag: "portrait-initial")
        await Self.waitUntilCommitsReach(on: view, minimumCount: 1)

        let portraitAspect = try #require(view.displayedContentAspectRatio)
        #expect(abs(portraitAspect - portraitSize.aspectRatio) < 0.0001)
        #expect(abs(view.videoContentRect.minX - 105.0) < 0.5)
        #expect(abs(view.videoContentRect.minY - 0.0) < 0.5)
        #expect(abs(view.videoContentRect.width - 270.0) < 0.5)
        #expect(abs(view.videoContentRect.height - 480.0) < 0.5)

        let portraitRender = try view.renderOffscreenSnapshot(scaleFactor: 1.0)
        Self.assertColorMatches(portraitRender.colorInContent(normalizedU: 0.25, normalizedV: 0.25), expected: portraitPalette.topLeft, label: "竖屏左上象限")
        Self.assertColorMatches(portraitRender.colorInContent(normalizedU: 0.75, normalizedV: 0.75), expected: portraitPalette.bottomRight, label: "竖屏右下象限")
        // 左右留白区（x=40 与 x=440）必须为背景清屏色。
        Self.assertColorMatches(portraitRender.colorAtViewPoint(CGPoint(x: 40, y: 240)), expected: Self.clearBackgroundExpected, tolerance: 8, label: "竖屏左侧留白")
        Self.assertColorMatches(portraitRender.colorAtViewPoint(CGPoint(x: 440, y: 240)), expected: Self.clearBackgroundExpected, tolerance: 8, label: "竖屏右侧留白")

        // 2. 连续回放旋转后横屏 640×360（scrcpy sessionSizeChanged + 新 SPS/PPS + IDR）：
        // 有效内容区域应切换为 (x: 0, y: 105, width: 480, height: 270)，宽高比 16:9 = 1.7778。
        let landscapeStream = try #require(
            AndroidOfflineScrcpySampleBuilder.makeRotatedScrcpyStreamChunk(
                newSize: landscapeSize,
                palette: landscapePalette,
                ptsMicros: 33_333
            )
        )
        _ = try transport.feedScrcpyStreamChunkSynchronously(landscapeStream, frameTag: "landscape-rotated")
        await Self.waitUntilCommitsReach(on: view, minimumCount: 2)

        let landscapeAspect = try #require(view.displayedContentAspectRatio)
        #expect(abs(landscapeAspect - landscapeSize.aspectRatio) < 0.0001)
        #expect(abs(view.videoContentRect.minX - 0.0) < 0.5)
        #expect(abs(view.videoContentRect.minY - 105.0) < 0.5)
        #expect(abs(view.videoContentRect.width - 480.0) < 0.5)
        #expect(abs(view.videoContentRect.height - 270.0) < 0.5)

        let landscapeRender = try view.renderOffscreenSnapshot(scaleFactor: 1.0)
        // 核对横屏四象限（含原先竖屏左右留白所在的 x=40 / x=440 区域现已填满横屏画面）。
        Self.assertColorMatches(landscapeRender.colorAtViewPoint(CGPoint(x: 40, y: 160)), expected: landscapePalette.topLeft, label: "横屏左翼展开区")
        Self.assertColorMatches(landscapeRender.colorAtViewPoint(CGPoint(x: 440, y: 160)), expected: landscapePalette.topRight, label: "横屏右翼展开区")
        Self.assertColorMatches(landscapeRender.colorInContent(normalizedU: 0.25, normalizedV: 0.75), expected: landscapePalette.bottomLeft, label: "横屏左下象限")
        Self.assertColorMatches(landscapeRender.colorInContent(normalizedU: 0.75, normalizedV: 0.75), expected: landscapePalette.bottomRight, label: "横屏右下象限")
        // 上下留白区（y=40 与 y=440，原先竖屏有色区域）必须干净清除为背景色，零旧尺寸画面残留（风险 2 防护）。
        Self.assertColorMatches(landscapeRender.colorAtViewPoint(CGPoint(x: 240, y: 40)), expected: Self.clearBackgroundExpected, tolerance: 8, label: "横屏顶部留白无残留")
        Self.assertColorMatches(landscapeRender.colorAtViewPoint(CGPoint(x: 240, y: 440)), expected: Self.clearBackgroundExpected, tolerance: 8, label: "横屏底部留白无残留")

        // 3. 再次旋转回竖屏 360×640：确认连续旋转双向收敛。
        let portraitBackStream = try #require(
            AndroidOfflineScrcpySampleBuilder.makeRotatedScrcpyStreamChunk(
                newSize: portraitSize,
                palette: portraitReturnPalette,
                ptsMicros: 50_000
            )
        )
        _ = try transport.feedScrcpyStreamChunkSynchronously(portraitBackStream, frameTag: "portrait-returned")
        await Self.waitUntilCommitsReach(on: view, minimumCount: 3)

        let returnedAspect = try #require(view.displayedContentAspectRatio)
        #expect(abs(returnedAspect - portraitSize.aspectRatio) < 0.0001)
        let returnedRender = try view.renderOffscreenSnapshot(scaleFactor: 1.0)
        Self.assertColorMatches(returnedRender.colorInContent(normalizedU: 0.25, normalizedV: 0.25), expected: portraitReturnPalette.topLeft, label: "回竖屏左上象限")
        Self.assertColorMatches(returnedRender.colorAtViewPoint(CGPoint(x: 40, y: 240)), expected: Self.clearBackgroundExpected, tolerance: 8, label: "回竖屏左侧留白无横屏残留")

        // 4. 覆盖方向元数据旋转路径（源像素尺寸保持 360×640，orientation 变为 .landscape90）：
        //    顺时针旋转 90° 后有效内容区域同样切换为 16:9 横屏，且源左下象限旋转至展示左上象限。
        let currentSession = try #require(coordinator.deviceEntry(for: dev.deviceID)?.activeSession)
        let metaRotatedPB = try #require(
            AndroidOfflineScrcpySampleBuilder.makeQuadrantPixelBuffer(
                size: portraitSize,
                palette: portraitPalette
            )
        )
        let metaRotatedSnapshot = FrameSnapshot(
            session: currentSession,
            frameID: 99,
            geometryID: 99,
            sourceSize: portraitSize,
            orientation: .landscape90,
            activeCrop: .full,
            receivedAtNanoseconds: clock.nowNanoseconds()
        )
        let metaRotatedFrame = PresentedFrame(
            pixelBuffer: metaRotatedPB,
            snapshot: metaRotatedSnapshot,
            formatGeneration: 99
        )
        let metaAccepted = await coordinator.handleTransportFrameCallback(
            metaRotatedFrame,
            originDeviceID: dev.deviceID,
            originSession: currentSession,
            frameTag: "orientation-metadata-landscape90"
        )
        #expect(metaAccepted == true)
        let metaLandscapeAspect = try #require(view.displayedContentAspectRatio)
        #expect(abs(metaLandscapeAspect - landscapeSize.aspectRatio) < 0.0001)
        let metaLandscapeRender = try view.renderOffscreenSnapshot(scaleFactor: 1.0)
        // 顺时针旋转 90°：源左下（蓝）→ 展示左上，源左上（红）→ 展示右上。
        Self.assertColorMatches(metaLandscapeRender.colorInContent(normalizedU: 0.25, normalizedV: 0.25), expected: portraitPalette.bottomLeft, tolerance: 12, label: "90°旋转后展示左上象限为源左下色")
        Self.assertColorMatches(metaLandscapeRender.colorInContent(normalizedU: 0.75, normalizedV: 0.25), expected: portraitPalette.topLeft, tolerance: 12, label: "90°旋转后展示右上象限为源左上色")

        _ = await coordinator.stopCasting(for: dev.deviceID)
    }

    // MARK: - AC-04：USB 断线重连后显示新会话画面，新首帧前与新首帧后的迟到旧帧均被丢弃

    @Test("AC-04：模拟同一 USB 设备断线重连，在新会话首帧前、后分别注入可识别旧帧，核对渲染记录仅接收新会话帧且新画面未被覆盖")
    @MainActor
    func ac04_usbDisconnectReconnectDisplaysNewSessionAndDropsStaleFramesBeforeAndAfterNewFirstFrame() async throws {
        let mtlDevice = try #require(MTLCreateSystemDefaultDevice(), "当前主机缺少 Metal 设备")
        let clock = ManualClock(initialNanoseconds: 4_000_000_000)
        let coordinator = AndroidUsbCastingCoordinator(clock: clock, metalDevice: mtlDevice)

        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-USB-RECONNECT-01")
        coordinator.setDeviceTag("USB-RECONNECT-01", for: identity)

        let discovered = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-USB-RECONNECT-01 device model:Pixel_Reconnect transport_id:41"
            ]),
            autoStartAuthorized: true
        )
        let dev = try #require(discovered.first)
        let deviceID = dev.deviceID
        let gen1Session = try #require(dev.activeSession)
        #expect(gen1Session == SessionKey(deviceID: deviceID, generation: 1))

        let view = coordinator.nativeView(for: deviceID, viewportSize: CGSize(width: 360, height: 640))
        let transportGen1 = try #require(coordinator.activeTransport(for: deviceID) as? ReplayScrcpyUsbStreamTransport)
        let frameSize = PixelSize(width: 360, height: 640)

        let gen1InitialPalette = DirectionalQuadrantPalette(
            topLeft: OffscreenRGBAColor(r: 80, g: 90, b: 110),
            topRight: OffscreenRGBAColor(r: 80, g: 90, b: 110),
            bottomLeft: OffscreenRGBAColor(r: 80, g: 90, b: 110),
            bottomRight: OffscreenRGBAColor(r: 80, g: 90, b: 110)
        )
        // 旧会话可识别污染帧（高饱和纯红/纯黄），一旦误提交即可在渲染记录与离屏像素中立即检出。
        let gen1StalePoisonPalette = DirectionalQuadrantPalette(
            topLeft: OffscreenRGBAColor(r: 250, g: 20, b: 20),
            topRight: OffscreenRGBAColor(r: 250, g: 230, b: 20),
            bottomLeft: OffscreenRGBAColor(r: 250, g: 20, b: 20),
            bottomRight: OffscreenRGBAColor(r: 250, g: 230, b: 20)
        )
        // 新会话（Gen 2）可识别首帧图案（绿 / 蓝 / 品红 / 青）。
        let gen2FreshPalette = DirectionalQuadrantPalette(
            topLeft: OffscreenRGBAColor(r: 30, g: 225, b: 60),
            topRight: OffscreenRGBAColor(r: 35, g: 85, b: 245),
            bottomLeft: OffscreenRGBAColor(r: 225, g: 40, b: 220),
            bottomRight: OffscreenRGBAColor(r: 30, g: 220, b: 230)
        )

        // 1. Gen 1 正常显示首帧，并在断线前预先解码一帧旧代次污染帧，同时捕获绕过接收端开关的已排队回调闭包（风险 3 场景）。
        let gen1InitChunk = try #require(
            AndroidOfflineScrcpySampleBuilder.makeInitialScrcpyStreamChunk(
                deviceName: "Pixel_Reconnect",
                size: frameSize,
                palette: gen1InitialPalette,
                ptsMicros: 10_000
            )
        )
        _ = try transportGen1.feedScrcpyStreamChunkSynchronously(gen1InitChunk, frameTag: "gen1-initial")
        await Self.waitUntilCommitsReach(on: view, minimumCount: 1)
        #expect(view.renderCommitRecords.map(\.frameTag) == ["gen1-initial"])

        let (_, staleKeyPkt) = try #require(
            AndroidOfflineScrcpySampleBuilder.encodeH264ConfigAndKeyframe(
                size: frameSize,
                palette: gen1StalePoisonPalette,
                ptsMicros: 25_000
            )
        )
        let staleDecodedFrame = try #require(
            try transportGen1.feedScrcpyStreamChunkSynchronously(
                staleKeyPkt,
                frameTag: "gen1-stale-prepared",
                deliverToReceiver: false
            )
        )
        #expect(staleDecodedFrame.snapshot.session == gen1Session)

        let lateCallbackBeforeNewFirst = try #require(
            transportGen1.makeQueuedLateCallback(for: staleDecodedFrame, frameTag: "gen1-stale-before-gen2-first")
        )
        let lateCallbackAfterNewFirst = try #require(
            transportGen1.makeQueuedLateCallback(for: staleDecodedFrame, frameTag: "gen1-stale-after-gen2-first")
        )

        // 2. 模拟 USB 物理拔线（设备列表变空）→ 再重插同一设备并重连（复用同一 deviceID，创建 Gen 2）。
        _ = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [])
        )
        if case .disconnected(let lastSess, _) = coordinator.deviceEntry(for: deviceID)?.castingPhase {
            #expect(lastSess == gen1Session)
        } else {
            Issue.record("拔线后应处于 disconnected 状态")
        }

        _ = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-USB-RECONNECT-01 device model:Pixel_Reconnect transport_id:42"
            ]),
            autoStartAuthorized: false
        )
        let reconnectOutcome = try await coordinator.reconnectCasting(for: deviceID)
        let gen2Session: SessionKey
        if case .started(let s, _) = reconnectOutcome {
            gen2Session = s
        } else {
            Issue.record("重连应创建新会话代次，实际结果：\(reconnectOutcome)")
            return
        }
        #expect(gen2Session.deviceID == deviceID)
        #expect(gen2Session.generation == 2)

        let commitCountAtReconnectStart = view.renderCommitRecords.count
        #expect(commitCountAtReconnectStart == 1)

        // 3. 在 Gen 2 首帧到达【之前】注入 Gen 1 迟到旧帧（覆盖传输异步队列回调与主线程直接提交两条路径）：
        // 必须 100% 被拦截，绝不出现新首帧前的短暂错投（风险 3 核心断言）。
        lateCallbackBeforeNewFirst()
        await Self.settleMainActorQueue()
        let directBeforeAccepted = await coordinator.handleTransportFrameCallback(
            staleDecodedFrame,
            originDeviceID: deviceID,
            originSession: gen1Session,
            frameTag: "gen1-direct-before-gen2-first"
        )
        #expect(directBeforeAccepted == false)
        #expect(view.renderCommitRecords.count == commitCountAtReconnectStart)
        #expect(view.droppedSubmissions.count == 2)

        // 新首帧到达前立即离屏渲染核验：画布不得出现旧会话污染帧或残留帧（纯清屏背景，snapshot == nil）。
        let preFirstFrameRender = try view.renderOffscreenSnapshot(scaleFactor: 1.0)
        #expect(preFirstFrameRender.snapshot == nil)
        Self.assertColorMatches(
            preFirstFrameRender.colorAtViewPoint(CGPoint(x: 90, y: 160)),
            expected: Self.clearBackgroundExpected,
            tolerance: 8,
            label: "新首帧前离屏画面零旧帧错投"
        )

        // 4. 送入 Gen 2 的新会话首帧：必须正常提交并在离屏渲染中完整呈现。
        let transportGen2 = try #require(coordinator.activeTransport(for: deviceID) as? ReplayScrcpyUsbStreamTransport)
        #expect(transportGen2 !== transportGen1)
        let gen2InitChunk = try #require(
            AndroidOfflineScrcpySampleBuilder.makeInitialScrcpyStreamChunk(
                deviceName: "Pixel_Reconnect",
                size: frameSize,
                palette: gen2FreshPalette,
                ptsMicros: 16_666
            )
        )
        _ = try transportGen2.feedScrcpyStreamChunkSynchronously(gen2InitChunk, frameTag: "gen2-first-frame")
        await Self.waitUntilCommitsReach(on: view, minimumCount: 2)

        #expect(view.renderCommitRecords.count == 2)
        #expect(view.renderCommitRecords.last?.session == gen2Session)
        #expect(view.renderCommitRecords.last?.frameTag == "gen2-first-frame")

        // 5. 在 Gen 2 首帧显示【之后】再次注入 Gen 1 迟到旧帧：必须被丢弃且新画面绝不被覆盖。
        lateCallbackAfterNewFirst()
        await Self.settleMainActorQueue()
        let directAfterAccepted = await coordinator.handleTransportFrameCallback(
            staleDecodedFrame,
            originDeviceID: deviceID,
            originSession: gen1Session,
            frameTag: "gen1-direct-after-gen2-first"
        )
        #expect(directAfterAccepted == false)

        // 重连后的渲染提交记录仅包含 Gen 2 帧，零旧代次帧混入。
        let postReconnectCommits = Array(view.renderCommitRecords.dropFirst(commitCountAtReconnectStart))
        #expect(postReconnectCommits.count == 1)
        #expect(postReconnectCommits.allSatisfy { $0.session == gen2Session })
        #expect(view.droppedSubmissions.count == 4)

        // 离屏 GPU 渲染像素核验：四象限完全保持 Gen 2 图案，未被旧会话红黄污染帧覆盖。
        let renderedAfterLateStale = try view.renderOffscreenSnapshot(scaleFactor: 1.0)
        Self.assertColorMatches(renderedAfterLateStale.colorInContent(normalizedU: 0.25, normalizedV: 0.25), expected: gen2FreshPalette.topLeft, label: "重连后左上象限保持 Gen2")
        Self.assertColorMatches(renderedAfterLateStale.colorInContent(normalizedU: 0.75, normalizedV: 0.25), expected: gen2FreshPalette.topRight, label: "重连后右上象限保持 Gen2")
        Self.assertColorMatches(renderedAfterLateStale.colorInContent(normalizedU: 0.25, normalizedV: 0.75), expected: gen2FreshPalette.bottomLeft, label: "重连后左下象限保持 Gen2")
        Self.assertColorMatches(renderedAfterLateStale.colorInContent(normalizedU: 0.75, normalizedV: 0.75), expected: gen2FreshPalette.bottomRight, label: "重连后右下象限保持 Gen2")

        _ = await coordinator.stopCasting(for: deviceID)
    }

    // MARK: - AC-05：退出投屏仅释放本会话独占资源，保留共享资源与其他活跃会话资源

    @Test("AC-05：退出目标投屏会话仅按归属单次释放其独占资源，阻断越权释放，共享资源与其他会话资源保持可用")
    @MainActor
    func ac05_stopCastingReleasesOnlyOwnedSessionResourcesAndPreservesSharedAndOtherSessionResources() async throws {
        let mtlDevice = try #require(MTLCreateSystemDefaultDevice(), "当前主机缺少 Metal 设备")
        let clock = ManualClock(initialNanoseconds: 5_000_000_000)
        let resourceTracker = AndroidUsbResourceTracker(registerDefaultSharedResources: true, clock: clock)
        let externalReleaseCallbackLog = OSAllocatedUnfairLock<[(id: String, session: SessionKey)]>(initialState: [])

        let coordinator = AndroidUsbCastingCoordinator(
            resourceTracker: resourceTracker,
            clock: clock,
            metalDevice: mtlDevice
        ) { deviceID, _, session, scidHex in
            ReplayScrcpyUsbStreamTransport(
                deviceID: deviceID,
                session: session,
                scidHex: scidHex,
                clock: clock
            ) { releasedID, _, ownerSession in
                externalReleaseCallbackLog.withLock { $0.append((releasedID, ownerSession)) }
            }
        }

        let id1 = DeviceIdentityToken(verifiedIdentifier: "MOCK-USB-RES-01")
        let id2 = DeviceIdentityToken(verifiedIdentifier: "MOCK-USB-RES-02")
        coordinator.setDeviceTag("USB-TARGET-01", for: id1)
        coordinator.setDeviceTag("USB-PEER-02", for: id2)

        let discovered = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-USB-RES-01 device model:Phone_Target transport_id:51",
                "MOCK-USB-RES-02 device model:Phone_Peer transport_id:52"
            ]),
            autoStartAuthorized: false
        )
        let targetDev = try #require(discovered.first { $0.deviceTag == "USB-TARGET-01" })
        let peerDev = try #require(discovered.first { $0.deviceTag == "USB-PEER-02" })

        // 启动前按预期会话代次预设独占资源归属清单（PM ① / ⑤）。
        let expectedTargetSession = SessionKey(deviceID: targetDev.deviceID, generation: 1)
        let expectedPeerSession = SessionKey(deviceID: peerDev.deviceID, generation: 1)
        for item in ReplayScrcpyUsbStreamTransport.standardResourceIDs(for: expectedTargetSession, scidHex: "10050001") {
            resourceTracker.presetExclusiveOwnership(resourceID: item.id, expectedOwner: expectedTargetSession)
        }
        for item in ReplayScrcpyUsbStreamTransport.standardResourceIDs(for: expectedPeerSession, scidHex: "10050002") {
            resourceTracker.presetExclusiveOwnership(resourceID: item.id, expectedOwner: expectedPeerSession)
        }

        let start1 = try await coordinator.startCasting(for: targetDev.deviceID)
        let start2 = try await coordinator.startCasting(for: peerDev.deviceID)
        guard case .started(let targetSession, _) = start1,
              case .started(let peerSession, _) = start2 else {
            Issue.record("两台已授权会话均应成功启动")
            return
        }
        #expect(targetSession == expectedTargetSession)
        #expect(peerSession == expectedPeerSession)

        let targetOwnedIDs = resourceTracker.ownedResourceIDs(for: targetSession)
        let peerOwnedIDs = resourceTracker.ownedResourceIDs(for: peerSession)
        #expect(targetOwnedIDs.count == 5)
        #expect(peerOwnedIDs.count == 5)
        #expect(Set(targetOwnedIDs).isDisjoint(with: Set(peerOwnedIDs)))

        let sharedIDs = [
            AndroidUsbResourceTracker.defaultSharedAdbServerID,
            AndroidUsbResourceTracker.defaultSharedUsbTrackerID,
            AndroidUsbResourceTracker.defaultSharedMetalDeviceID
        ]
        #expect(resourceTracker.borrowedSharedResourceIDs(for: targetSession) == sharedIDs)
        #expect(resourceTracker.borrowedSharedResourceIDs(for: peerSession) == sharedIDs)

        // 1. 退出目标会话（USB-TARGET-01），逐笔核对有序释放调用（不用 Set 去重掩盖重复释放 · 风险 4）。
        let releasedCalls = await coordinator.stopCasting(for: targetDev.deviceID)
        #expect(releasedCalls.count == targetOwnedIDs.count)
        #expect(releasedCalls.map(\.resourceID) == targetOwnedIDs)
        #expect(resourceTracker.releaseCallLog.count == targetOwnedIDs.count)
        #expect(resourceTracker.releaseCallLog.map(\.resourceID) == targetOwnedIDs)
        #expect(externalReleaseCallbackLog.withLock { $0.map(\.id) } == targetOwnedIDs)

        // 重复调用退出或重复释放旧代次不得产生二次释放调用。
        let duplicateStopCalls = await coordinator.stopCasting(for: targetDev.deviceID)
        #expect(duplicateStopCalls.isEmpty)
        _ = resourceTracker.releaseResourcesOwned(by: targetSession)
        #expect(resourceTracker.releaseCallLog.count == targetOwnedIDs.count)
        #expect(externalReleaseCallbackLog.withLock { $0.count } == targetOwnedIDs.count)

        // 目标会话已释放资源不可继续使用。
        for targetResID in targetOwnedIDs {
            let snap = try #require(resourceTracker.snapshot(for: targetResID))
            #expect(snap.isAvailable == false)
            #expect(snap.releaseCount == 1)
            #expect(throws: AndroidResourceError.resourceUnavailable(targetResID)) {
                _ = try resourceTracker.useResource(id: targetResID)
            }
        }

        // 2. 风险 4 反例核验：旧会话延迟清理尝试释放归属不明资源、共享资源或另一会话资源时必须立即停止并记录。
        #expect(resourceTracker.releaseSingleResourceIfOwned(id: "unknown.orphan.resource", requestedBy: targetSession) == false)
        #expect(resourceTracker.releaseSingleResourceIfOwned(id: AndroidUsbResourceTracker.defaultSharedAdbServerID, requestedBy: targetSession) == false)
        #expect(resourceTracker.releaseSingleResourceIfOwned(id: peerOwnedIDs[0], requestedBy: targetSession) == false)
        #expect(resourceTracker.releaseCallLog.count == targetOwnedIDs.count)

        // 3. 验证共享资源仍然全部可用（零释放调用，且共享 USB 跟踪仍可继续处理发现流）。
        for sharedID in sharedIDs {
            let snap = try #require(resourceTracker.snapshot(for: sharedID))
            #expect(snap.isAvailable == true)
            #expect(snap.releaseCount == 0)
            #expect(snap.activeBorrowers == [peerSession])
            _ = try resourceTracker.useResource(id: sharedID)
        }

        // 4. 验证另一活跃会话（USB-PEER-02）的全部资源与视频投屏视图仍正常可用。
        for peerResID in peerOwnedIDs {
            let snap = try #require(resourceTracker.snapshot(for: peerResID))
            #expect(snap.isAvailable == true)
            #expect(snap.releaseCount == 0)
            _ = try resourceTracker.useResource(id: peerResID)
        }

        let peerView = coordinator.nativeView(for: peerDev.deviceID, viewportSize: CGSize(width: 360, height: 640))
        let peerTransport = try #require(coordinator.activeTransport(for: peerDev.deviceID) as? ReplayScrcpyUsbStreamTransport)
        let peerPalette = DirectionalQuadrantPalette(
            topLeft: OffscreenRGBAColor(r: 35, g: 220, b: 60),
            topRight: OffscreenRGBAColor(r: 235, g: 35, b: 35),
            bottomLeft: OffscreenRGBAColor(r: 35, g: 85, b: 245),
            bottomRight: OffscreenRGBAColor(r: 240, g: 220, b: 35)
        )
        let peerStream = try #require(
            AndroidOfflineScrcpySampleBuilder.makeInitialScrcpyStreamChunk(
                deviceName: "Phone_Peer",
                size: PixelSize(width: 360, height: 640),
                palette: peerPalette
            )
        )
        _ = try peerTransport.feedScrcpyStreamChunkSynchronously(peerStream, frameTag: "peer-alive-after-target-exit")
        await Self.waitUntilCommitsReach(on: peerView, minimumCount: 1)

        let peerRendered = try peerView.renderOffscreenSnapshot(scaleFactor: 1.0)
        Self.assertColorMatches(peerRendered.colorInContent(normalizedU: 0.25, normalizedV: 0.25), expected: peerPalette.topLeft, label: "留存会话左上象限仍正常渲染")
        Self.assertColorMatches(peerRendered.colorInContent(normalizedU: 0.75, normalizedV: 0.75), expected: peerPalette.bottomRight, label: "留存会话右下象限仍正常渲染")

        // 最后核验同一设备重连新代次后，旧代次的延迟清理绝不误释放新代次资源（风险 4 核心反例），再停止全部会话。
        let reconnectTarget = try await coordinator.reconnectCasting(for: targetDev.deviceID)
        guard case .started(let targetGen2Session, _) = reconnectTarget else {
            Issue.record("targetDev 重新启动投屏应进入新代次")
            return
        }
        #expect(targetGen2Session.generation > targetSession.generation)
        let targetGen2OwnedIDs = resourceTracker.ownedResourceIDs(for: targetGen2Session)
        #expect(targetGen2OwnedIDs.count == 5)
        // 旧代次延迟清理既不能通过批量释放影响新代次，也不能单笔释放新代次资源。
        #expect(resourceTracker.releaseResourcesOwned(by: targetSession).isEmpty)
        #expect(resourceTracker.releaseSingleResourceIfOwned(id: targetGen2OwnedIDs[0], requestedBy: targetSession) == false)
        for gen2ResID in targetGen2OwnedIDs {
            #expect(resourceTracker.snapshot(for: gen2ResID)?.isAvailable == true)
            #expect(resourceTracker.snapshot(for: gen2ResID)?.releaseCount == 0)
        }

        let targetGen2Released = await coordinator.stopCasting(for: targetDev.deviceID)
        #expect(targetGen2Released.map(\.resourceID) == targetGen2OwnedIDs)
        let peerReleased = await coordinator.stopCasting(for: peerDev.deviceID)
        #expect(peerReleased.map(\.resourceID) == peerOwnedIDs)
        for sharedID in sharedIDs {
            #expect(resourceTracker.snapshot(for: sharedID)?.isAvailable == true)
            #expect(resourceTracker.snapshot(for: sharedID)?.releaseCount == 0)
        }
    }

    // MARK: - 返工反例回归（F-005 / F-006 / F-013 / F-019 / F-022 / F-023 / F-024 / F-027 / F-033）

    @Test("F-019：并发发现快照按接收顺序串行应用，暂停旧快照注册 B 期间提交 A 撤权快照，完成后 A 保持未授权阻断且零新增启动")
    @MainActor
    func rework_f019_concurrentDiscoverySnapshotsPreserveLatestRevocationOrder() async throws {
        let clock = ManualClock(initialNanoseconds: 6_000_000_000)
        let coordinator = AndroidUsbCastingCoordinator(clock: clock)

        let idA = DeviceIdentityToken(verifiedIdentifier: "MOCK-F019-A")
        let idB = DeviceIdentityToken(verifiedIdentifier: "MOCK-F019-B")
        coordinator.setDeviceTag("USB-F019-A", for: idA)
        coordinator.setDeviceTag("USB-F019-B", for: idB)

        // 先让 A 处于已授权投屏中（1 条初始启动记录），便于同时验证“撤权生效并终止投屏”与“旧快照不把 A 改回 authorized”。
        _ = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-F019-A device model:Phone_A transport_id:61"
            ]),
            autoStartAuthorized: true
        )
        let devA = try #require(coordinator.discoveredDevices.first { $0.deviceTag == "USB-F019-A" })
        #expect(coordinator.sessionLaunchRecords.count == 1)

        var bRegistrationEnteredContinuation: CheckedContinuation<Void, Never>?
        var allowBRegistrationResumeContinuation: CheckedContinuation<Void, Never>?
        var didPauseOnce = false

        coordinator.onBeforeDeviceRegistration = { identity in
            guard identity == idB, !didPauseOnce else { return }
            didPauseOnce = true
            bRegistrationEnteredContinuation?.resume()
            bRegistrationEnteredContinuation = nil
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                allowBRegistrationResumeContinuation = cont
            }
        }

        // 旧快照依次列出已授权 B 与已授权 A，并开启 autoStartAuthorized。
        let oldSnapshotTask = Task { @MainActor in
            await coordinator.ingestTrackedDevices(
                [
                    AdbTrackedDevice(identity: idB, state: .device, model: "Phone_B", transportID: "62", isWireless: false),
                    AdbTrackedDevice(identity: idA, state: .device, model: "Phone_A", transportID: "61", isWireless: false)
                ],
                autoStartAuthorized: true
            )
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if didPauseOnce {
                cont.resume()
            } else {
                bRegistrationEnteredContinuation = cont
            }
        }

        // 在旧快照仍暂停在 B 的注册处时，通过文本发现入口提交仅含未授权 A 的新撤权快照（共用同一串行处理队列）。
        coordinator.onDiscoveryBatchEnqueued = {
            allowBRegistrationResumeContinuation?.resume()
            allowBRegistrationResumeContinuation = nil
        }
        let newerRevokeTask = Task { @MainActor in
            await coordinator.ingestAdbDeviceListOutput(
                "List of devices attached\nMOCK-F019-A unauthorized model:Phone_A transport_id:61\n",
                autoStartAuthorized: true
            )
        }

        _ = await oldSnapshotTask.value
        _ = await newerRevokeTask.value
        coordinator.onDiscoveryBatchEnqueued = nil
        let finalDevices = coordinator.discoveredDevices
        coordinator.onBeforeDeviceRegistration = nil

        let finalA = try #require(finalDevices.first { $0.deviceID == devA.deviceID })
        #expect(finalA.authorizationState == .unauthorized)
        #expect(finalA.castingPhase == .blockedUnauthorized)
        #expect(finalA.activeSession == nil)

        // 撤权生效后 A 不得产生任何新的启动记录（保持初始的 1 条），再次显式请求启动亦被阻断。
        #expect(coordinator.sessionLaunchRecords.filter { $0.deviceID == devA.deviceID }.count == 1)
        let retryA = try await coordinator.startCasting(for: devA.deviceID)
        #expect(retryA == .blockedUnauthorized(deviceID: devA.deviceID))
        #expect(coordinator.sessionLaunchRecords.filter { $0.deviceID == devA.deviceID }.count == 1)
    }

    @Test("F-005 / F-006 / F-022：启动挂起等待期间收到未授权快照立即作废启动（零传输启动、零进入 starting/casting），且失步帧回调 fail-closed 硬性拒绝")
    @MainActor
    func rework_f005_f006_f022_revocationDuringPendingStartCancelsLaunchAndFailClosedRejectsFrames() async throws {
        let clock = ManualClock(initialNanoseconds: 7_000_000_000)
        let transportCreatedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let transportStartedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let coordinator = AndroidUsbCastingCoordinator(clock: clock) { deviceID, _, session, scidHex in
            transportCreatedCount.withLock { $0 += 1 }
            return CountingTransport(
                deviceID: deviceID,
                session: session,
                scidHex: scidHex,
                startedCounter: transportStartedCount
            )
        }

        let idA = DeviceIdentityToken(verifiedIdentifier: "MOCK-F022-A")
        coordinator.setDeviceTag("USB-F022-A", for: idA)

        let discovered = await coordinator.ingestTrackedDevices([
            AdbTrackedDevice(identity: idA, state: .device, model: "Phone_F022", transportID: "71", isWireless: false)
        ])
        let devA = try #require(discovered.first)

        var startSuspendedContinuation: CheckedContinuation<Void, Never>?
        var resumeStartContinuation: CheckedContinuation<Void, Never>?
        var didEnterStartHook = false

        coordinator.onBeforeStartSessionPreparation = { targetID in
            guard targetID == devA.deviceID else { return }
            didEnterStartHook = true
            startSuspendedContinuation?.resume()
            startSuspendedContinuation = nil
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                resumeStartContinuation = cont
            }
        }

        let pendingStartTask = Task { @MainActor in
            try await coordinator.startCasting(for: devA.deviceID)
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if didEnterStartHook {
                cont.resume()
            } else {
                startSuspendedContinuation = cont
            }
        }

        // 在启动挂起期间穿插注入未授权快照，随后放行挂起的启动请求。
        _ = await coordinator.ingestTrackedDevices([
            AdbTrackedDevice(identity: idA, state: .unauthorized, model: "Phone_F022", transportID: "71", isWireless: false)
        ])
        resumeStartContinuation?.resume()
        resumeStartContinuation = nil

        let outcome = try await pendingStartTask.value
        coordinator.onBeforeStartSessionPreparation = nil

        #expect(outcome == .blockedUnauthorized(deviceID: devA.deviceID))
        #expect(transportCreatedCount.withLock { $0 } == 0)
        #expect(transportStartedCount.withLock { $0 } == 0)
        #expect(coordinator.sessionLaunchRecords.isEmpty)
        let trajectory = coordinator.stateTransitions.filter { $0.deviceID == devA.deviceID }
        #expect(trajectory.allSatisfy { !$0.toPhase.isEnteringOrActiveCasting })

        // F-006 fail-closed 验证：即便外部人为把原生视图绑定到某个会话键，只要协调器侧处于未授权/无活跃会话，
        // handleTransportFrameCallback 必须硬性返回 false、失效视图绑定且零提交。
        let forgedSession = SessionKey(deviceID: devA.deviceID, generation: 1)
        let view = coordinator.nativeView(for: devA.deviceID, viewportSize: CGSize(width: 360, height: 640))
        view.bindToSession(forgedSession, clearDisplayedFrame: true)
        view.needsDisplay = false

        let palette = DirectionalQuadrantPalette(
            topLeft: OffscreenRGBAColor(r: 240, g: 30, b: 30),
            topRight: OffscreenRGBAColor(r: 30, g: 240, b: 30),
            bottomLeft: OffscreenRGBAColor(r: 30, g: 30, b: 240),
            bottomRight: OffscreenRGBAColor(r: 240, g: 240, b: 30)
        )
        let pb = try #require(
            AndroidOfflineScrcpySampleBuilder.makeQuadrantPixelBuffer(
                size: PixelSize(width: 360, height: 640),
                palette: palette
            )
        )
        let forgedFrame = PresentedFrame(
            pixelBuffer: pb,
            snapshot: FrameSnapshot(
                session: forgedSession,
                frameID: 1,
                geometryID: 1,
                sourceSize: PixelSize(width: 360, height: 640),
                orientation: .portrait0,
                receivedAtNanoseconds: clock.nowNanoseconds()
            ),
            formatGeneration: 1
        )

        let accepted = await coordinator.handleTransportFrameCallback(
            forgedFrame,
            originDeviceID: devA.deviceID,
            originSession: forgedSession,
            frameTag: "f006-unauthorized-desynced-frame"
        )
        #expect(accepted == false)
        #expect(view.renderCommitRecords.isEmpty)
        #expect(view.expectedSession == nil)
        #expect(view.needsDisplay == false)
        #expect(view.droppedSubmissions.count == 1)
    }

    @Test("F-023：投屏中拔线（空快照）同步将设备更新为离线，缺席期间拒绝重启，仅重新出现并授权后允许启动新会话")
    @MainActor
    func rework_f023_unpluggedCastingDeviceMarkedOfflineBlocksRestartUntilReauthorized() async throws {
        let clock = ManualClock(initialNanoseconds: 8_000_000_000)
        let coordinator = AndroidUsbCastingCoordinator(clock: clock)

        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-F023-UNPLUG")
        coordinator.setDeviceTag("USB-F023", for: identity)

        // 1. 已授权并进入投屏（Gen 1）。
        let initial = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-F023-UNPLUG device model:Pixel_Unplug transport_id:81"
            ]),
            autoStartAuthorized: true
        )
        let dev = try #require(initial.first)
        let gen1 = try #require(dev.activeSession)
        #expect(gen1.generation == 1)
        #expect(coordinator.sessionLaunchRecords.count == 1)

        // 2. 空快照（模拟投屏中途物理拔线）：adbState 与 authorizationState 必须同步更新为离线。
        _ = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [])
        )
        let afterUnplug = try #require(coordinator.deviceEntry(for: dev.deviceID))
        #expect(afterUnplug.adbState == .offline)
        #expect(afterUnplug.authorizationState == .unavailable(.offline))
        #expect(afterUnplug.activeSession == nil)

        // 3. 设备缺席期间尝试 startCasting 与 reconnectCasting：均必须被离线门禁拦截，零新会话启动。
        let prematureStart = try await coordinator.startCasting(for: dev.deviceID)
        if case .blockedUnavailable(let id, _) = prematureStart {
            #expect(id == dev.deviceID)
        } else {
            Issue.record("拔线缺席期间 startCasting 应被阻断，实际：\(prematureStart)")
        }

        let prematureReconnect = try await coordinator.reconnectCasting(for: dev.deviceID)
        if case .blockedUnavailable(let id, _) = prematureReconnect {
            #expect(id == dev.deviceID)
        } else {
            Issue.record("拔线缺席期间 reconnectCasting 应被阻断，实际：\(prematureReconnect)")
        }
        #expect(coordinator.sessionLaunchRecords.count == 1)
        #expect(coordinator.deviceEntry(for: dev.deviceID)?.castingPhase.isEnteringOrActiveCasting == false)

        // 4. 设备重新插入但处于未授权：依然不允许启动。
        _ = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-F023-UNPLUG unauthorized model:Pixel_Unplug transport_id:82"
            ])
        )
        #expect(try await coordinator.reconnectCasting(for: dev.deviceID) == .blockedUnauthorized(deviceID: dev.deviceID))
        #expect(coordinator.sessionLaunchRecords.count == 1)

        // 5. 设备重新出现且已授权：最后一步允许启动新代次会话（Gen 2）。
        _ = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-F023-UNPLUG device model:Pixel_Unplug transport_id:82"
            ])
        )
        let validReconnect = try await coordinator.reconnectCasting(for: dev.deviceID)
        if case .started(let gen2, _) = validReconnect {
            #expect(gen2.deviceID == dev.deviceID)
            #expect(gen2.generation == 2)
        } else {
            Issue.record("重新上线并授权后应允许启动新会话，实际：\(validReconnect)")
        }
        #expect(coordinator.sessionLaunchRecords.count == 2)

        _ = await coordinator.stopCasting(for: dev.deviceID)
    }

    @Test("F-024：同设备并发启动请求合并复用唯一会话与传输，仅启动一次，退出时仅停止一次且无遗留资源")
    @MainActor
    func rework_f024_concurrentStartRequestsOnSameDeviceCoalesceToSingleSessionAndTransport() async throws {
        let clock = ManualClock(initialNanoseconds: 9_000_000_000)
        let resourceTracker = AndroidUsbResourceTracker(registerDefaultSharedResources: true, clock: clock)
        let createdCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let startedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let stoppedCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        final class AuditedTransport: AndroidUsbStreamTransport, @unchecked Sendable {
            let deviceID: UUID
            let session: SessionKey
            let scidHex: String
            let startedCounter: OSAllocatedUnfairLock<Int>
            let stoppedCounter: OSAllocatedUnfairLock<Int>

            init(
                deviceID: UUID,
                session: SessionKey,
                scidHex: String,
                startedCounter: OSAllocatedUnfairLock<Int>,
                stoppedCounter: OSAllocatedUnfairLock<Int>
            ) {
                self.deviceID = deviceID
                self.session = session
                self.scidHex = scidHex
                self.startedCounter = startedCounter
                self.stoppedCounter = stoppedCounter
            }

            func exclusiveResourceSpecs() -> [AndroidExclusiveResourceSpec] {
                ReplayScrcpyUsbStreamTransport.standardResourceIDs(for: session, scidHex: scidHex).map {
                    AndroidExclusiveResourceSpec(resourceID: $0.id, kind: $0.kind, label: $0.label)
                }
            }

            func start(
                onFrameDecoded: @escaping @Sendable (PresentedFrame, String?) -> Void,
                onStreamInterrupted: @escaping @Sendable (String) -> Void
            ) throws {
                startedCounter.withLock { $0 += 1 }
            }

            func stop() {
                stoppedCounter.withLock { $0 += 1 }
            }
        }

        let coordinator = AndroidUsbCastingCoordinator(
            resourceTracker: resourceTracker,
            clock: clock
        ) { deviceID, _, session, scidHex in
            createdCount.withLock { $0 += 1 }
            return AuditedTransport(
                deviceID: deviceID,
                session: session,
                scidHex: scidHex,
                startedCounter: startedCount,
                stoppedCounter: stoppedCount
            )
        }

        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-F024-COALESCE")
        coordinator.setDeviceTag("USB-F024", for: identity)
        let discovered = await coordinator.ingestTrackedDevices([
            AdbTrackedDevice(identity: identity, state: .device, model: "Pixel_Coalesce", transportID: "91", isWireless: false)
        ])
        let dev = try #require(discovered.first)

        var enteredBarrier: CheckedContinuation<Void, Never>?
        var releaseBarrier: CheckedContinuation<Void, Never>?
        var didEnter = false

        coordinator.onBeforeStartSessionPreparation = { _ in
            didEnter = true
            enteredBarrier?.resume()
            enteredBarrier = nil
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                releaseBarrier = cont
            }
        }

        let firstStart = Task { @MainActor in
            try await coordinator.startCasting(for: dev.deviceID)
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if didEnter {
                cont.resume()
            } else {
                enteredBarrier = cont
            }
        }

        // 在首次启动挂起期间发起同设备第二个并发启动请求。
        let secondStart = Task { @MainActor in
            try await coordinator.startCasting(for: dev.deviceID)
        }
        await Task.yield()

        releaseBarrier?.resume()
        releaseBarrier = nil

        let outcome1 = try await firstStart.value
        let outcome2 = try await secondStart.value
        coordinator.onBeforeStartSessionPreparation = nil

        #expect(outcome1 == outcome2)
        guard case .started(let session, _) = outcome1 else {
            Issue.record("并发启动应返回成功会话，实际：\(outcome1)")
            return
        }

        #expect(createdCount.withLock { $0 } == 1)
        #expect(startedCount.withLock { $0 } == 1)
        #expect(coordinator.sessionLaunchRecords.count == 1)

        let owned = resourceTracker.ownedResourceIDs(for: session)
        #expect(owned.count == 5)

        let released = await coordinator.stopCasting(for: dev.deviceID)
        #expect(stoppedCount.withLock { $0 } == 1)
        #expect(released.map(\.resourceID) == owned)
        #expect(resourceTracker.releaseCallLog.count == 5)
        #expect(resourceTracker.allSnapshots.filter { $0.ownership != .shared }.allSatisfy { !$0.isAvailable && $0.releaseCount == 1 })
        #expect(resourceTracker.allSnapshots.filter { $0.ownership == .shared }.allSatisfy { $0.isAvailable && $0.activeBorrowers.isEmpty })
    }

    @Test("F-027：由两个非连续内存段组成且 NAL 跨段的 CMBlockBuffer 提取结果与连续样本严格一致")
    func rework_f027_nonContiguousMultiSegmentCMBlockBufferExtractsIdenticalNALUnits() throws {
        let nal1 = Data([0x65, 0x88, 0x84, 0x21, 0xA0, 0xB1, 0xC2, 0xD3, 0xE4])
        let nal2 = Data([0x41, 0x9A, 0x11, 0x22, 0x33, 0x44, 0x55])
        let contiguousAVCC = VideoBitstreamParser.makeLengthPrefixedData(from: [nal1, nal2])

        // 1. 构造单段连续 CMBlockBuffer 基准样本。
        var singleBlock: CMBlockBuffer?
        let statusSingle = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: contiguousAVCC.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: contiguousAVCC.count,
            flags: 0,
            blockBufferOut: &singleBlock
        )
        #expect(statusSingle == kCMBlockBufferNoErr)
        let unwrappedSingle = try #require(singleBlock)
        let replaceSingle = contiguousAVCC.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: unwrappedSingle,
                offsetIntoDestination: 0,
                dataLength: contiguousAVCC.count
            )
        }
        #expect(replaceSingle == kCMBlockBufferNoErr)

        // 2. 在第二个 NAL 的 4 字节长度前缀中间切开（splitIndex = 4 + nal1.count + 2 = 15），
        //    分别用独立分配的两块 CMBlockBuffer 通过 AppendBufferReference 拼成非连续多段 CMBlockBuffer。
        let splitIndex = 4 + nal1.count + 2
        let part1 = Data(contiguousAVCC.prefix(splitIndex))
        let part2 = Data(contiguousAVCC.suffix(from: splitIndex))

        func makeIsolatedSegment(_ bytes: Data) throws -> CMBlockBuffer {
            var seg: CMBlockBuffer?
            let st1 = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: bytes.count,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: bytes.count,
                flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &seg
            )
            #expect(st1 == kCMBlockBufferNoErr)
            let unwrapped = try #require(seg)
            let st2 = bytes.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return kCMBlockBufferBadPointerParameterErr }
                return CMBlockBufferReplaceDataBytes(
                    with: base,
                    blockBuffer: unwrapped,
                    offsetIntoDestination: 0,
                    dataLength: bytes.count
                )
            }
            #expect(st2 == kCMBlockBufferNoErr)
            return unwrapped
        }

        let seg1 = try makeIsolatedSegment(part1)
        // 中间故意分配一块填充缓冲以隔开堆地址，确保 seg1 与 seg2 物理地址不相邻。
        let spacer = try makeIsolatedSegment(Data(repeating: 0xFF, count: 4096))
        let seg2 = try makeIsolatedSegment(part2)
        withExtendedLifetime(spacer) {}

        var multiSegment: CMBlockBuffer?
        #expect(CMBlockBufferCreateEmpty(allocator: kCFAllocatorDefault, capacity: 2, flags: 0, blockBufferOut: &multiSegment) == kCMBlockBufferNoErr)
        let unwrappedMulti = try #require(multiSegment)
        #expect(CMBlockBufferAppendBufferReference(unwrappedMulti, targetBBuf: seg1, offsetToData: 0, dataLength: part1.count, flags: 0) == kCMBlockBufferNoErr)
        #expect(CMBlockBufferAppendBufferReference(unwrappedMulti, targetBBuf: seg2, offsetToData: 0, dataLength: part2.count, flags: 0) == kCMBlockBufferNoErr)

        #expect(CMBlockBufferGetDataLength(unwrappedMulti) == contiguousAVCC.count)
        #expect(CMBlockBufferIsRangeContiguous(unwrappedMulti, atOffset: 0, length: contiguousAVCC.count) == false)

        let extractedContiguous = try #require(AndroidOfflineScrcpySampleBuilder.extractLengthPrefixedNALUnits(from: unwrappedSingle))
        let extractedMultiSegment = try #require(AndroidOfflineScrcpySampleBuilder.extractLengthPrefixedNALUnits(from: unwrappedMulti))

        #expect(extractedContiguous == [nal1, nal2])
        #expect(extractedMultiSegment == extractedContiguous)
    }

    @Test("F-013 / F-033：按需绘制的 NativeVideoSurfaceView 在首帧、旋转帧、视口/缩放变更及清空画面时请求重绘，旧代次帧不触发重绘")
    @MainActor
    func rework_f013_f033_onDemandNativeViewRequestsDisplayOnValidCommitsAndSuppressesStaleRedraws() throws {
        let mtlDevice = try #require(MTLCreateSystemDefaultDevice(), "当前主机缺少 Metal 设备")
        let clock = ManualClock(initialNanoseconds: 10_000_000_000)
        let deviceID = UUID()
        let gen1 = SessionKey(deviceID: deviceID, generation: 1)
        let gen2 = SessionKey(deviceID: deviceID, generation: 2)

        let view = NativeVideoSurfaceView(
            deviceID: deviceID,
            initialExpectedSession: gen2,
            viewportSize: CGSize(width: 360, height: 640),
            metalDevice: mtlDevice,
            clock: clock
        )
        #expect(view.isPaused == true)
        #expect(view.enableSetNeedsDisplay == true)

        let palette = DirectionalQuadrantPalette(
            topLeft: OffscreenRGBAColor(r: 230, g: 40, b: 40),
            topRight: OffscreenRGBAColor(r: 40, g: 220, b: 50),
            bottomLeft: OffscreenRGBAColor(r: 40, g: 80, b: 240),
            bottomRight: OffscreenRGBAColor(r: 240, g: 220, b: 40)
        )
        let portraitPB = try #require(
            AndroidOfflineScrcpySampleBuilder.makeQuadrantPixelBuffer(
                size: PixelSize(width: 360, height: 640),
                palette: palette
            )
        )
        let landscapePB = try #require(
            AndroidOfflineScrcpySampleBuilder.makeQuadrantPixelBuffer(
                size: PixelSize(width: 640, height: 360),
                palette: palette
            )
        )

        // 1. 先清除初始重绘标志，验证旧代次帧（Gen 1）被拒绝且绝不触发重绘。
        view.needsDisplay = false
        #expect(view.needsDisplay == false)

        let staleFrame = PresentedFrame(
            pixelBuffer: portraitPB,
            snapshot: FrameSnapshot(
                session: gen1,
                frameID: 1,
                geometryID: 1,
                sourceSize: PixelSize(width: 360, height: 640),
                orientation: .portrait0,
                receivedAtNanoseconds: clock.nowNanoseconds()
            ),
            formatGeneration: 1
        )
        #expect(view.submitFrameOnMainThread(staleFrame, originDeviceID: deviceID, originSession: gen1, frameTag: "stale-gen1") == false)
        #expect(view.needsDisplay == false)

        // 2. 提交有效首帧（Gen 2 竖屏）：必须主动请求重绘（needsDisplay == true）。
        let firstFrame = PresentedFrame(
            pixelBuffer: portraitPB,
            snapshot: FrameSnapshot(
                session: gen2,
                frameID: 1,
                geometryID: 1,
                sourceSize: PixelSize(width: 360, height: 640),
                orientation: .portrait0,
                receivedAtNanoseconds: clock.nowNanoseconds()
            ),
            formatGeneration: 1
        )
        #expect(view.submitFrameOnMainThread(firstFrame, originDeviceID: deviceID, originSession: gen2, frameTag: "gen2-first") == true)
        #expect(view.needsDisplay == true)

        // 3. 清除重绘标志后再次注入旧代次帧：仍不触发重绘；随后提交旋转横屏帧：必须主动请求重绘。
        view.needsDisplay = false
        #expect(view.submitFrameOnMainThread(staleFrame, originDeviceID: deviceID, originSession: gen1, frameTag: "stale-after-first") == false)
        #expect(view.needsDisplay == false)

        let rotatedFrame = PresentedFrame(
            pixelBuffer: landscapePB,
            snapshot: FrameSnapshot(
                session: gen2,
                frameID: 2,
                geometryID: 2,
                sourceSize: PixelSize(width: 640, height: 360),
                orientation: .portrait0,
                receivedAtNanoseconds: clock.nowNanoseconds()
            ),
            formatGeneration: 2
        )
        #expect(view.submitFrameOnMainThread(rotatedFrame, originDeviceID: deviceID, originSession: gen2, frameTag: "gen2-rotated") == true)
        #expect(view.needsDisplay == true)

        // 4. zoomScale 变更、setViewportSize 变更以及清空已有已提交画面均触发按需重绘。
        view.needsDisplay = false
        view.zoomScale = 1.25
        #expect(view.needsDisplay == true)

        view.needsDisplay = false
        view.setViewportSize(CGSize(width: 480, height: 480))
        #expect(view.needsDisplay == true)

        view.needsDisplay = false
        view.invalidateSessionGeneration(upToAndIncluding: 2, freezeLastFrame: false, clearDisplayedFrame: true)
        #expect(view.needsDisplay == true)
    }

    @Test("F-044：单协议块粘连多帧快照一次性批量入队，同块[device, unauthorized]开启 autoStartAuthorized 零启动，且首帧挂起期并发插入新撤权不被旧块后续帧覆盖")
    @MainActor
    func rework2_f044_multiFrameWireChunkBatchEnqueuesWithoutPrematureAutoStartOrStaleOverwrite() async throws {
        let clock = ManualClock(initialNanoseconds: 11_000_000_000)

        // 场景 1：单个协议字节块同时包含 [已授权, 未授权] 两帧快照且开启 autoStartAuthorized: true，
        // 必须先按序完整应用同块两帧快照，不得在第二帧撤权入队前提前触发自动启动。
        do {
            let coordinator = AndroidUsbCastingCoordinator(clock: clock)
            let idSameChunk = DeviceIdentityToken(verifiedIdentifier: "MOCK-F044-STICKY")
            coordinator.setDeviceTag("USB-F044-STICKY", for: idSameChunk)

            let frame1 = AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-F044-STICKY device model:Pixel_Sticky transport_id:101"
            ])
            let frame2 = AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-F044-STICKY unauthorized model:Pixel_Sticky transport_id:101"
            ])
            let stickyChunk = frame1 + frame2

            let result = try await coordinator.ingestAdbTrackDevicesWireChunk(
                stickyChunk,
                autoStartAuthorized: true
            )
            let entry = try #require(result.first)
            #expect(entry.authorizationState == .unauthorized)
            #expect(entry.castingPhase == .blockedUnauthorized)
            #expect(entry.activeSession == nil)
            #expect(coordinator.sessionLaunchRecords.isEmpty)
            #expect(coordinator.stateTransitions.allSatisfy { !$0.toPhase.isEnteringOrActiveCasting })
        }

        // 场景 2：单个协议字节块包含两帧旧授权快照 [frameA(B,A=device), frameB(B,A=device)]，
        // 在首帧注册 B 挂起期间，外部并发插入新撤权快照 [A=unauthorized]；
        // 由于同块两帧已在首个挂起点前原子入队，新撤权快照严格排在旧块全部帧之后执行，最终 A 保持未授权且零启动。
        do {
            let coordinator = AndroidUsbCastingCoordinator(clock: clock)
            let idA = DeviceIdentityToken(verifiedIdentifier: "MOCK-F044-A")
            let idB = DeviceIdentityToken(verifiedIdentifier: "MOCK-F044-B")
            coordinator.setDeviceTag("USB-F044-A", for: idA)
            coordinator.setDeviceTag("USB-F044-B", for: idB)

            var bPausedContinuation: CheckedContinuation<Void, Never>?
            var resumeBContinuation: CheckedContinuation<Void, Never>?
            var didPauseBOnce = false

            coordinator.onBeforeDeviceRegistration = { identity in
                guard identity == idB, !didPauseBOnce else { return }
                didPauseBOnce = true
                bPausedContinuation?.resume()
                bPausedContinuation = nil
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    resumeBContinuation = cont
                }
            }

            let oldFrame1 = AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-F044-B device model:Phone_B transport_id:102",
                "MOCK-F044-A device model:Phone_A transport_id:103"
            ])
            let oldFrame2 = AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-F044-B device model:Phone_B transport_id:102",
                "MOCK-F044-A device model:Phone_A transport_id:103"
            ])
            let multiFrameOldChunk = oldFrame1 + oldFrame2

            let oldChunkTask = Task { @MainActor in
                try await coordinator.ingestAdbTrackDevicesWireChunk(
                    multiFrameOldChunk,
                    autoStartAuthorized: true
                )
            }

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if didPauseBOnce {
                    cont.resume()
                } else {
                    bPausedContinuation = cont
                }
            }

            // 首帧挂起期间并发提交 A 的最新撤权快照。
            coordinator.onDiscoveryBatchEnqueued = {
                resumeBContinuation?.resume()
                resumeBContinuation = nil
            }
            let concurrentRevokeTask = Task { @MainActor in
                await coordinator.ingestTrackedDevices(
                    [
                        AdbTrackedDevice(identity: idB, state: .device, model: "Phone_B", transportID: "102", isWireless: false),
                        AdbTrackedDevice(identity: idA, state: .unauthorized, model: "Phone_A", transportID: "103", isWireless: false)
                    ],
                    autoStartAuthorized: false
                )
            }

            _ = try await oldChunkTask.value
            _ = await concurrentRevokeTask.value
            coordinator.onDiscoveryBatchEnqueued = nil
            let finalDevices = coordinator.discoveredDevices
            coordinator.onBeforeDeviceRegistration = nil

            let id = try #require(finalDevices.first { $0.deviceTag == "USB-F044-A" }?.deviceID)
            let entryA = try #require(coordinator.deviceEntry(for: id))
            #expect(entryA.authorizationState == .unauthorized)
            #expect(entryA.castingPhase == .blockedUnauthorized)
            #expect(entryA.activeSession == nil)
            #expect(coordinator.sessionLaunchRecords.filter { $0.deviceID == entryA.deviceID }.isEmpty)
            #expect(
                coordinator.stateTransitions
                    .filter { $0.deviceID == entryA.deviceID }
                    .allSatisfy { !$0.toPhase.isEnteringOrActiveCasting }
            )

            if let entryB = finalDevices.first(where: { $0.deviceTag == "USB-F044-B" }) {
                _ = await coordinator.stopCasting(for: entryB.deviceID)
            }
        }
    }

    @Test("F-056：断线前已出队挂起的旧授权快照在 handleUsbDisconnected 完成后恢复执行，不回写恢复旧授权且缺席期阻断重启，新授权快照到来后正常重连")
    @MainActor
    func rework2_f056_inFlightPreDisconnectAuthorizedSnapshotDoesNotResurrectDisconnectedDevice() async throws {
        let clock = ManualClock(initialNanoseconds: 12_000_000_000)
        let coordinator = AndroidUsbCastingCoordinator(clock: clock)

        let idA = DeviceIdentityToken(verifiedIdentifier: "MOCK-F056-DEV")
        coordinator.setDeviceTag("USB-F056", for: idA)

        // 1. 设备已授权并启动第 1 代次投屏。
        let initial = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-F056-DEV device model:Pixel_F056 transport_id:111"
            ]),
            autoStartAuthorized: true
        )
        let dev = try #require(initial.first)
        #expect(dev.activeSession == SessionKey(deviceID: dev.deviceID, generation: 1))
        #expect(coordinator.sessionLaunchRecords.count == 1)

        // 2. 启动一条断线前的旧授权快照，并用 onBeforeDeviceRegistration 将其挂起在注册阶段。
        var snapshotPausedContinuation: CheckedContinuation<Void, Never>?
        var resumeSnapshotContinuation: CheckedContinuation<Void, Never>?
        var shouldIntercept = true
        var isPaused = false

        coordinator.onBeforeDeviceRegistration = { identity in
            guard shouldIntercept, identity == idA else { return }
            shouldIntercept = false
            isPaused = true
            snapshotPausedContinuation?.resume()
            snapshotPausedContinuation = nil
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                resumeSnapshotContinuation = cont
            }
        }

        let staleAuthorizedSnapshotTask = Task { @MainActor in
            await coordinator.ingestTrackedDevices(
                [AdbTrackedDevice(identity: idA, state: .device, model: "Pixel_F056", transportID: "111", isWireless: false)],
                autoStartAuthorized: false
            )
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if isPaused {
                cont.resume()
            } else {
                snapshotPausedContinuation = cont
            }
        }

        // 3. 在旧授权快照挂起期间，触发并等待 handleUsbDisconnected 完成，然后再恢复旧授权快照。
        await coordinator.handleUsbDisconnected(for: dev.deviceID, reason: "传输流检测到 USB 拔线中断")

        resumeSnapshotContinuation?.resume()
        resumeSnapshotContinuation = nil
        _ = await staleAuthorizedSnapshotTask.value
        coordinator.onBeforeDeviceRegistration = nil

        // 4. 断言旧授权快照未覆盖断线后的离线态，startCasting 与 reconnectCasting 均被阻断且启动记录数不变。
        let afterStaleResume = try #require(coordinator.deviceEntry(for: dev.deviceID))
        #expect(afterStaleResume.adbState == .offline)
        #expect(afterStaleResume.authorizationState == .unavailable(.offline))
        #expect(afterStaleResume.activeSession == nil)

        if case .blockedUnavailable(let blockedID, _) = try await coordinator.startCasting(for: dev.deviceID) {
            #expect(blockedID == dev.deviceID)
        } else {
            Issue.record("断线后未被新快照确认上线前 startCasting 必须被阻断")
        }

        if case .blockedUnavailable(let blockedID, _) = try await coordinator.reconnectCasting(for: dev.deviceID) {
            #expect(blockedID == dev.deviceID)
        } else {
            Issue.record("断线后未被新快照确认上线前 reconnectCasting 必须被阻断")
        }
        #expect(coordinator.sessionLaunchRecords.count == 1)

        // 5. 注入断线之后的新授权快照：设备恢复在线授权并可正常重连至第 2 代次。
        _ = try await coordinator.ingestAdbTrackDevicesWireChunk(
            AndroidOfflineScrcpySampleBuilder.makeAdbTrackDevicesPacket(lines: [
                "MOCK-F056-DEV device model:Pixel_F056 transport_id:112"
            ]),
            autoStartAuthorized: false
        )
        let reconnectOutcome = try await coordinator.reconnectCasting(for: dev.deviceID)
        if case .started(let gen2, _) = reconnectOutcome {
            #expect(gen2 == SessionKey(deviceID: dev.deviceID, generation: 2))
        } else {
            Issue.record("新授权快照到达后应允许重连至新代次，实际：\(reconnectOutcome)")
        }
        #expect(coordinator.sessionLaunchRecords.count == 2)

        _ = await coordinator.stopCasting(for: dev.deviceID)
    }

    final class CountingTransport: AndroidUsbStreamTransport, @unchecked Sendable {
        let deviceID: UUID
        let session: SessionKey
        let scidHex: String
        let startedCounter: OSAllocatedUnfairLock<Int>

        init(deviceID: UUID, session: SessionKey, scidHex: String, startedCounter: OSAllocatedUnfairLock<Int>) {
            self.deviceID = deviceID
            self.session = session
            self.scidHex = scidHex
            self.startedCounter = startedCounter
        }

        func exclusiveResourceSpecs() -> [AndroidExclusiveResourceSpec] {
            ReplayScrcpyUsbStreamTransport.standardResourceIDs(for: session, scidHex: scidHex).map {
                AndroidExclusiveResourceSpec(resourceID: $0.id, kind: $0.kind, label: $0.label)
            }
        }

        func start(
            onFrameDecoded: @escaping @Sendable (PresentedFrame, String?) -> Void,
            onStreamInterrupted: @escaping @Sendable (String) -> Void
        ) throws {
            startedCounter.withLock { $0 += 1 }
        }

        func stop() {}
    }

    @MainActor
    private final class Gate {
        private let entered = AsyncStream<Void>.makeStream()
        private var release: CheckedContinuation<Void, Never>?

        func pause() async {
            await withCheckedContinuation { continuation in
                release = continuation
                entered.continuation.yield()
            }
        }

        func waitForEntry() async {
            for await _ in entered.stream { return }
        }

        func open() {
            release?.resume()
            release = nil
        }
    }

    @Test("F-080：撤权已出队但仍在注册，旧自动启动、手动启动和重连均不得放行 B")
    @MainActor
    func f080_revocationApplyingBlocksEveryStartPath() async throws {
        let bStarts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let coordinator = AndroidUsbCastingCoordinator(clock: ManualClock(initialNanoseconds: 0)) { id, tag, key, scid in
            CountingTransport(deviceID: id, session: key, scidHex: scid,
                              startedCounter: tag == "B" ? bStarts : OSAllocatedUnfairLock(initialState: 0))
        }
        let b = DeviceIdentityToken(verifiedIdentifier: "MOCK-B")
        coordinator.setDeviceTag("B", for: b)
        let authorized = "MOCK-A device model:A\nMOCK-B device model:B"
        let devices = await coordinator.ingestAdbDeviceListOutput(authorized)
        let aID = try #require(devices.first { $0.deviceTag != "B" }?.deviceID)
        let bID = try #require(devices.first { $0.deviceTag == "B" }?.deviceID)
        let preparing = Gate()
        let registering = Gate()
        coordinator.onBeforeStartSessionPreparation = { id in
            if id == aID { await preparing.pause() }
        }
        let first = Task { await coordinator.ingestAdbDeviceListOutput(authorized, autoStartAuthorized: true) }
        await preparing.waitForEntry()
        coordinator.onBeforeDeviceRegistration = { identity in
            if identity == b { await registering.pause() }
        }
        let revoke = Task {
            await coordinator.ingestAdbDeviceListOutput("MOCK-A device model:A\nMOCK-B unauthorized model:B")
        }
        await registering.waitForEntry()
        preparing.open()
        _ = await first.value
        #expect(coordinator.sessionLaunchRecords.isEmpty)
        #expect(bStarts.withLock { $0 } == 0)
        let manual = try await coordinator.startCasting(for: bID)
        let reconnect = try await coordinator.reconnectCasting(for: bID)
        registering.open()
        _ = await revoke.value
        #expect(manual == .blockedUnauthorized(deviceID: bID))
        #expect(reconnect == .blockedUnauthorized(deviceID: bID))
        #expect(bStarts.withLock { $0 } == 0)
        #expect(coordinator.sessionLaunchRecords.allSatisfy { $0.deviceID != bID })
        #expect(coordinator.stateTransitions.filter { $0.deviceID == bID }.allSatisfy { !$0.toPhase.isEnteringOrActiveCasting })
        #expect(coordinator.deviceEntry(for: bID)?.authorizationState == .unauthorized)
        _ = await coordinator.stopCasting(for: aID)
    }

    @Test("F-056：旧注册恢复不能覆盖已入队撤权、离线或缺席，重复授权不重启 A",
          arguments: ["MOCK-B unauthorized", "MOCK-B offline", ""])
    @MainActor
    func f056_queuedRevocationFencesRegistrationAndPreservesPeer(_ sample: String) async throws {
        let coordinator = AndroidUsbCastingCoordinator(clock: ManualClock(initialNanoseconds: 0))
        let b = DeviceIdentityToken(verifiedIdentifier: "MOCK-B")
        coordinator.setDeviceTag("B", for: b)
        let both = "MOCK-A device\nMOCK-B device"
        let initial = await coordinator.ingestAdbDeviceListOutput(both)
        let aID = try #require(initial.first { $0.deviceTag != "B" }?.deviceID)
        let bID = try #require(initial.first { $0.deviceTag == "B" }?.deviceID)
        _ = try await coordinator.startCasting(for: aID)
        let active = try #require(coordinator.deviceEntry(for: aID)?.activeSession)
        let oldRegistration = Gate()
        let newRegistration = Gate()
        coordinator.onBeforeDeviceRegistration = { identity in
            if identity == b { await oldRegistration.pause() }
        }
        let old = Task { await coordinator.ingestAdbDeviceListOutput(both, autoStartAuthorized: true) }
        await oldRegistration.waitForEntry()
        let expected: AndroidUsbAuthorizationState = sample.contains("unauthorized") ? .unauthorized : .unavailable(.offline)
        coordinator.onBeforeDeviceRegistration = { _ in
            coordinator.onBeforeDeviceRegistration = nil
            await newRegistration.pause()
        }
        coordinator.onDiscoveryBatchEnqueued = {
            #expect(coordinator.deviceEntry(for: bID)?.authorizationState == expected)
            oldRegistration.open()
        }
        let newer = Task { await coordinator.ingestAdbDeviceListOutput("MOCK-A device\n" + sample) }
        await newRegistration.waitForEntry()
        coordinator.onDiscoveryBatchEnqueued = nil
        #expect(coordinator.deviceEntry(for: bID)?.authorizationState == expected)
        newRegistration.open()
        _ = await old.value
        _ = await newer.value
        #expect(coordinator.deviceEntry(for: bID)?.authorizationState == expected)
        #expect(coordinator.deviceEntry(for: aID)?.activeSession == active)
        #expect(coordinator.sessionLaunchRecords.map(\.deviceID) == [aID])
        #expect(coordinator.stateTransitions.filter { $0.deviceID == bID }.allSatisfy { !$0.toPhase.isEnteringOrActiveCasting })
        _ = await coordinator.stopCasting(for: aID)
    }
}
