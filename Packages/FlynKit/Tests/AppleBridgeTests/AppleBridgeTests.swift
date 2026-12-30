import AppleBridge
import CoreGraphics
import DeviceCore
import Foundation
import Testing

@Suite("AppleBridge 同机绑定、换源零误控与管道协议测试")
struct AppleBridgeTests {

    private func makeCoreProfile(
        id: String,
        model: String = "iPhone15,4",
        name: String = "iPhone 15",
        developerMode: Bool = true,
        ddiMounted: Bool = true,
        hidAvailable: Bool = true,
        displayAvailable: Bool = true
    ) -> CoreDeviceIdentityProfile {
        CoreDeviceIdentityProfile(
            verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: id),
            modelIdentifier: model,
            displayName: name,
            developerModeEnabled: developerMode,
            ddiMounted: ddiMounted,
            indigoHIDAvailable: hidAvailable,
            displayServiceAvailable: displayAvailable
        )
    }

    @Test("交换两台同名 iPhone 视频源、同屏、截图失败时，触控发送数为 0")
    func swappingVideoSourcesOrAmbiguousFramesSendsZeroTouches() async {
        let clock = ManualClock(initialNanoseconds: 50_000_000_000)
        let verifier = DeviceBindingVerifier(reverifyWindowNanoseconds: 10_000_000_000)

        let devAProfile = makeCoreProfile(id: "UDID-A", name: "iPhone 15")
        let connectionA = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let sessionA = DeviceSession(
            record: DeviceRecord(platform: .iOS, verifiedIdentity: devAProfile.verifiedIdentity, displayName: "iPhone 15", transport: .airPlay),
            isViewOnly: false,
            bindingRequired: true,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: .touchOnly(),
            initialScreenLockState: .unlocked,
            clock: clock,
            initialConnection: connectionA
        )
        let keyA = await sessionA.currentSessionKey()
        _ = await sessionA.acceptFrameMetadata(session: keyA, frameID: 1, sourceSize: PixelSize(width: 1179, height: 2556), orientation: .portrait0)

        let router = InputRouter(clock: clock)
        router.register(session: sessionA)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 650))

        // 场景 1：交换视频源（AirPlay 收到手机 B 的画面，与手机 A 的只读截图不一致）。
        let swappedSample = CrossChannelBindingSample(
            airPlaySender: AirPlaySenderMetadata(receiverID: "Flyn-1", connectionToken: "rtsp-B", reportedName: "iPhone 15", reportedModel: "iPhone15,4"),
            airPlayFrameDigest: "digest-phone-B",
            developerScreenshotDigest: "digest-phone-A",
            sampledAtNanoseconds: clock.nowNanoseconds()
        )
        let swappedOutcome = verifier.verifyRouteABinding(
            coreDevice: devAProfile,
            candidateSamples: [swappedSample],
            nowNanoseconds: clock.nowNanoseconds()
        )
        #expect(swappedOutcome == .rejected(.noMatchingCandidate))
        let res1 = router.sendTap(to: sessionA.deviceID, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport)
        #expect(!res1.wasDispatched)

        // 场景 2：两台同名手机同时投射完全相同的画面（无法证明唯一性）。
        let duplicateSamples = [
            CrossChannelBindingSample(
                airPlaySender: AirPlaySenderMetadata(receiverID: "Flyn-1", connectionToken: "rtsp-1", reportedName: "iPhone 15", reportedModel: "iPhone15,4"),
                airPlayFrameDigest: "same-wallpaper-digest",
                developerScreenshotDigest: "same-wallpaper-digest",
                sampledAtNanoseconds: clock.nowNanoseconds()
            ),
            CrossChannelBindingSample(
                airPlaySender: AirPlaySenderMetadata(receiverID: "Flyn-2", connectionToken: "rtsp-2", reportedName: "iPhone 15", reportedModel: "iPhone15,4"),
                airPlayFrameDigest: "same-wallpaper-digest",
                developerScreenshotDigest: "same-wallpaper-digest",
                sampledAtNanoseconds: clock.nowNanoseconds()
            )
        ]
        #expect(
            verifier.verifyRouteABinding(
                coreDevice: devAProfile,
                candidateSamples: duplicateSamples,
                nowNanoseconds: clock.nowNanoseconds()
            ) == .rejected(.ambiguousMultipleMatches(candidateCount: 2))
        )

        // 场景 3：画面过于静止难以区分。
        let staticSample = CrossChannelBindingSample(
            airPlaySender: AirPlaySenderMetadata(receiverID: "Flyn-1", connectionToken: "rtsp-1", reportedName: "iPhone 15"),
            airPlayFrameDigest: "black-screen",
            developerScreenshotDigest: "black-screen",
            isFrameIndistinguishable: true,
            sampledAtNanoseconds: clock.nowNanoseconds()
        )
        #expect(
            verifier.verifyRouteABinding(
                coreDevice: devAProfile,
                candidateSamples: [staticSample],
                nowNanoseconds: clock.nowNanoseconds()
            ) == .rejected(.indistinguishableStaticFrame)
        )

        // 场景 4：开发者只读截图失败。
        let noShotSample = CrossChannelBindingSample(
            airPlaySender: AirPlaySenderMetadata(receiverID: "Flyn-1", connectionToken: "rtsp-1", reportedName: "iPhone 15"),
            airPlayFrameDigest: "digest-phone-A",
            developerScreenshotDigest: nil,
            sampledAtNanoseconds: clock.nowNanoseconds()
        )
        #expect(
            verifier.verifyRouteABinding(
                coreDevice: devAProfile,
                candidateSamples: [noShotSample],
                nowNanoseconds: clock.nowNanoseconds()
            ) == .rejected(.screenshotUnavailable)
        )

        #expect(connectionA.committedRecords.isEmpty)
    }

    @Test("路线 A′ 有效期内允许触控，过期或接收端换源后立即失效并阻断触控")
    func routeABindingExpiresAndInvalidatesOnConnectionChange() async {
        let clock = ManualClock(initialNanoseconds: 100_000_000_000)
        let verifier = DeviceBindingVerifier(reverifyWindowNanoseconds: 10_000_000_000)
        let profile = makeCoreProfile(id: "UDID-VALID")

        let connection = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let session = DeviceSession(
            record: DeviceRecord(platform: .iOS, verifiedIdentity: profile.verifiedIdentity, displayName: "iPhone 15", transport: .airPlay),
            isViewOnly: false,
            bindingRequired: true,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: verifier.buildCapabilities(route: .routeAAirPlayPlusCoreDevice, profile: profile, hasVerifiedBinding: true),
            initialScreenLockState: .unlocked,
            clock: clock,
            initialConnection: connection
        )
        let key = await session.currentSessionKey()
        let epoch = await session.currentConnectionEpoch()
        _ = await session.acceptFrameMetadata(session: key, frameID: 1, sourceSize: PixelSize(width: 1179, height: 2556), orientation: .portrait0)

        let uniqueSample = CrossChannelBindingSample(
            airPlaySender: AirPlaySenderMetadata(receiverID: "Flyn-1", connectionToken: "rtsp-orig", reportedName: "iPhone 15", reportedModel: "iPhone15,4"),
            airPlayFrameDigest: "challenge-9812",
            developerScreenshotDigest: "challenge-9812",
            sampledAtNanoseconds: clock.nowNanoseconds()
        )
        let outcome = verifier.verifyRouteABinding(coreDevice: profile, candidateSamples: [uniqueSample], nowNanoseconds: clock.nowNanoseconds())
        guard case .verified(let proof) = outcome else {
            Issue.record("唯一清晰匹配应核对通过，实际：\(outcome)")
            return
        }

        #expect(await session.setBindingProof(proof, expectedSession: key, expectedConnectionEpoch: epoch))
        #expect(await session.enableControl(expectedSession: key, expectedConnectionEpoch: epoch))

        let router = InputRouter(clock: clock)
        router.register(session: session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 650))

        // 有效期内点击成功。
        #expect(router.sendTap(to: session.deviceID, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport).wasDispatched)
        #expect(connection.committedRecords.count == 1)

        // 超过复核窗口后自动被临界区拒绝。
        clock.advance(seconds: 11)
        let expiredTap = router.sendTap(to: session.deviceID, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport)
        #expect(expiredTap == .rejected(.bindingMissingOrExpired))
        #expect(connection.committedRecords.count == 1)

        // 重新绑定后，模拟 AirPlay 接收端换源（connectionToken 变化）-> 绑定立即失效且代次递增。
        let freshProof = BindingProof(connectionToken: "rtsp-orig", verifiedAtNanoseconds: clock.nowNanoseconds(), validForNanoseconds: 10_000_000_000)
        #expect(await session.setBindingProof(freshProof, expectedSession: key, expectedConnectionEpoch: epoch))
        #expect(await session.enableControl(expectedSession: key, expectedConnectionEpoch: epoch))
        let genBeforeSwap = await session.currentSessionKey().generation

        await verifier.handleAirPlayConnectionChanged(newConnectionToken: "rtsp-swapped", session: session)
        #expect(await session.currentSessionKey().generation == genBeforeSwap + 1)

        let afterSwapTap = router.sendTap(to: session.deviceID, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport)
        #expect(!afterSwapTap.wasDispatched)
        #expect(connection.committedRecords.count == 1)
    }

    @Test("路线 B 同会话绑定校验身份与前提，仅投屏严格禁控")
    func routeBUnifiedBindingAndViewOnlyCapabilities() {
        let verifier = DeviceBindingVerifier()
        let profile = makeCoreProfile(id: "UDID-B")

        let ok = verifier.verifyRouteBBinding(
            coreDevice: profile,
            expectedIdentity: DeviceIdentityToken(verifiedIdentifier: "UDID-B"),
            rsdSessionToken: "rsd-session-1",
            nowNanoseconds: 1_000
        )
        if case .verified(let proof) = ok {
            #expect(proof.validForNanoseconds == nil)
        } else {
            Issue.record("预期路线 B 绑定成功")
        }

        let mismatch = verifier.verifyRouteBBinding(
            coreDevice: profile,
            expectedIdentity: DeviceIdentityToken(verifiedIdentifier: "UDID-OTHER"),
            rsdSessionToken: "rsd-session-1",
            nowNanoseconds: 1_000
        )
        #expect(mismatch == .rejected(.identityMismatch))

        let viewOnlyCaps = verifier.buildCapabilities(route: .viewOnlyAirPlay, profile: nil, hasVerifiedBinding: false)
        #expect(viewOnlyCaps.video.isAvailable && viewOnlyCaps.capture.isAvailable)
        #expect(!viewOnlyCaps.tap.isAvailable && !viewOnlyCaps.home.isAvailable && !viewOnlyCaps.keyboard.isAvailable)
    }

    @Test("版本化匿名管道协议与外部工具版本校验（ADR 0003）")
    func bridgePipeCodecAndToolVerification() throws {
        let deviceID = UUID()
        let session = SessionKey(deviceID: deviceID, generation: 3)
        let request = BridgeRequestMessage(
            deviceID: deviceID,
            sessionGeneration: session.generation,
            deadlineEpochMillis: 1_800_000_000_000,
            method: "indigo.tap",
            parameters: ["u": "0.5", "v": "0.5"]
        )
        let encodedReq = try BridgePipeCodec.encodeRequest(request)
        #expect(encodedReq.last == 0x0A)

        let validResp = BridgeResponseMessage(
            requestID: request.requestID,
            deviceID: deviceID,
            sessionGeneration: 3,
            ok: true,
            payload: ["status": "ok"]
        )
        let encodedResp = try BridgePipeCodec.encodeResponse(validResp)
        let decoded = try BridgePipeCodec.decodeAndValidateResponse(
            from: encodedResp,
            expectedRequestID: request.requestID,
            expectedSession: session
        )
        #expect(decoded == validResp)

        // 旧代次回包必须拒绝。
        let staleResp = BridgeResponseMessage(requestID: request.requestID, deviceID: deviceID, sessionGeneration: 2, ok: true)
        let staleData = try BridgePipeCodec.encodeResponse(staleResp)
        #expect(throws: BridgePipeCodecError.staleSessionGeneration(expected: 3, actual: 2)) {
            _ = try BridgePipeCodec.decodeAndValidateResponse(from: staleData, expectedRequestID: request.requestID, expectedSession: session)
        }

        // 版本不匹配必须拒绝。
        let badVersion = BridgeResponseMessage(version: 99, requestID: request.requestID, deviceID: deviceID, sessionGeneration: 3, ok: true)
        let badVersionData = try BridgePipeCodec.encodeResponse(badVersion)
        #expect(throws: BridgePipeCodecError.unsupportedProtocolVersion(expected: 1, actual: 99)) {
            _ = try BridgePipeCodec.decodeAndValidateResponse(from: badVersionData, expectedRequestID: request.requestID, expectedSession: session)
        }

        // 外部工具版本漂移拦截。
        #expect(BridgeToolVerifier.verify(requirement: .pymobiledevice3Baseline, detectedVersion: "11.69.0") == .verified)
        #expect(
            BridgeToolVerifier.verify(requirement: .pymobiledevice3Baseline, detectedVersion: "12.0.0")
                == .versionMismatch(expected: "11.69.0", actual: "12.0.0")
        )
    }
}
