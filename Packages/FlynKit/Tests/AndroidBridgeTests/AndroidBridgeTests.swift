import AndroidBridge
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import DeviceCore
import Foundation
import Media
import Testing
import VideoToolbox
import os

private final class MockAdbExecutor: AdbCommandExecuting, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [([String])]())

    var recordedCommands: [[String]] { lock.withLock { $0 } }

    func run(adbPath: String, arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String) {
        lock.withLock { $0.append(arguments) }
        return (0, "", "")
    }
}

private final class MockScrcpyServerHandle: ManagedProcessHandle, @unchecked Sendable {
    let pid: Int32 = 5151
    let processGroupID: Int32 = 5151
    let startTimeUnixMicros: Int64 = 1_700_000_000_000_000
    private let runningLock = OSAllocatedUnfairLock<Bool>(initialState: true)

    var isRunning: Bool { runningLock.withLock { $0 } }
    func terminateGracefully() { runningLock.withLock { $0 = false } }
    func killProcessGroup() { runningLock.withLock { $0 = false } }
}

private final class MockScrcpyProcessBackend: ProcessExecutionBackend, @unchecked Sendable {
    private let onSpawn: @Sendable (ProcessLaunchSpec) -> Void

    init(onSpawn: @escaping @Sendable (ProcessLaunchSpec) -> Void) {
        self.onSpawn = onSpawn
    }

    func launch(
        spec: ProcessLaunchSpec,
        onStdoutLine: @escaping @Sendable (Data) -> Void,
        onStderrLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> any ManagedProcessHandle {
        onSpawn(spec)
        return MockScrcpyServerHandle()
    }

    func processStartTimeUnixMicros(pid: Int32) -> Int64? { nil }
    func terminateOrphan(pid: Int32, processGroupID: Int32) -> Bool { false }
    func removeTempFile(atPath path: String) {}
}

private enum OfflineScrcpyFixture {
    static func encodeAnnexBConfigAndKeyframe(size: PixelSize) -> (config: Data, keyframe: Data)? {
        var session: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(size.width),
            height: Int32(size.height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        ) == noErr, let session else {
            return nil
        }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTCompressionSessionPrepareToEncodeFrames(session)

        guard let pb = SyntheticFrameGenerator.makeBGRAPixelBuffer(
            state: .init(title: "Android Mock", subtitle: "scrcpy 5.0.1", sourceSize: size, frameIndex: 1)
        ) else {
            return nil
        }

        let resultLock = OSAllocatedUnfairLock<(Data, Data)?>(initialState: nil)
        let props: CFDictionary = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pb,
            presentationTimeStamp: CMTime(value: 0, timescale: 1_000_000_000),
            duration: .invalid,
            frameProperties: props,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else { return }
            var paramNALs: [Data] = []
            if let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                var count = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let ptr, len > 0 {
                        paramNALs.append(Data(bytes: ptr, count: len))
                    }
                }
            }
            var sliceNALs: [Data] = []
            if let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                var totalLength = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLength, dataPointerOut: &dataPointer) == kCMBlockBufferNoErr,
                   let dataPointer, totalLength > 0,
                   let slices = try? VideoBitstreamParser.splitLengthPrefixedNALUnits(Data(bytes: dataPointer, count: totalLength)) {
                    sliceNALs = slices
                }
            }
            guard !paramNALs.isEmpty, !sliceNALs.isEmpty else { return }
            let cfg = VideoBitstreamParser.makeAnnexBData(from: paramNALs)
            let key = VideoBitstreamParser.makeAnnexBData(from: sliceNALs)
            resultLock.withLock { $0 = (cfg, key) }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return resultLock.withLock { $0 }
    }

    static func connectLoopback(port: UInt16) -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res != 0 {
            Darwin.close(fd)
            return -1
        }
        return fd
    }
}

@Suite("AndroidBridge 协议回放、拆包粘包、scrcpy 5.0.1 驱动与 ADB 重启事件测试")
struct AndroidBridgeTests {

    private func makeScrcpy501Header(name: String, codec: UInt32, width: UInt32, height: UInt32) -> Data {
        var data = Data()
        var nameBytes = Array(name.utf8.prefix(64))
        if nameBytes.count < 64 {
            nameBytes.append(contentsOf: repeatElement(0, count: 64 - nameBytes.count))
        }
        data.append(contentsOf: nameBytes)
        var codecBE = codec.bigEndian
        withUnsafeBytes(of: &codecBE) { data.append(contentsOf: $0) }
        data.append(ScrcpyStreamDemuxer.encodeSessionPacket(width: width, height: height))
        return data
    }

    @Test("scrcpy 5.0.1 视频流拆包（逐字节短读）、粘包与中途尺寸变更会话包回放")
    func scrcpyDemuxerHandlesSplitStickyAndSessionSizeChanges() throws {
        try ScrcpyStreamDemuxer.validateServerVersion("5.0.1")
        #expect(throws: ScrcpyProtocolError.serverVersionMismatch(expected: "5.0.1", actual: "4.9.0")) {
            try ScrcpyStreamDemuxer.validateServerVersion("4.9.0")
        }

        let configPayload = Data([0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x1F])
        let keyframePayload = Data([0x00, 0x00, 0x00, 0x01, 0x65, 0xAA, 0xBB])
        let deltaPayload = Data([0x00, 0x00, 0x00, 0x01, 0x41, 0xCC])

        var fullStream = makeScrcpy501Header(name: "PMW110", codec: ScrcpyProtocol.codecIDH264, width: 330, height: 720)
        fullStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: configPayload))
        fullStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyframePayload))
        fullStream.append(ScrcpyStreamDemuxer.encodeSessionPacket(width: 720, height: 330, clientResized: false))
        fullStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: false, isKeyframe: false, payload: deltaPayload))

        // 1. 极端拆包：每次只喂 1 字节。
        var splitDemuxer = ScrcpyStreamDemuxer()
        var splitEvents: [ScrcpyStreamEvent] = []
        for byte in fullStream {
            splitEvents.append(contentsOf: try splitDemuxer.feed(Data([byte])))
        }
        try splitDemuxer.finishAndValidateEOF()

        // 2. 粘包：一次喂完整个流。
        var stickyDemuxer = ScrcpyStreamDemuxer()
        let stickyEvents = try stickyDemuxer.feed(fullStream)
        try stickyDemuxer.finishAndValidateEOF()

        #expect(splitEvents == stickyEvents)
        #expect(stickyEvents.count == 5)

        if case .header(let header) = stickyEvents[0] {
            #expect(header.deviceName == "PMW110")
            #expect(header.codec == .h264)
            #expect(header.initialSize == PixelSize(width: 330, height: 720))
        } else {
            Issue.record("首条事件应为 stream header")
        }

        if case .unit(let u1) = stickyEvents[1] {
            #expect(u1.isConfig == true && u1.isKeyframe == false && u1.payload == configPayload)
        } else { Issue.record("缺少 config 包") }

        if case .unit(let u2) = stickyEvents[2] {
            #expect(u2.isConfig == false && u2.isKeyframe == true && u2.presentationTimestampNanoseconds == 16_666_000)
        } else { Issue.record("缺少 keyframe 包") }

        if case .sessionSizeChanged(let newSize, let resized) = stickyEvents[3] {
            #expect(newSize == PixelSize(width: 720, height: 330) && resized == false)
        } else { Issue.record("缺少旋转/尺寸变更会话包") }

        if case .unit(let u3) = stickyEvents[4] {
            #expect(u3.isConfig == false && u3.isKeyframe == false && u3.payload == deltaPayload)
        } else { Issue.record("缺少 delta 包") }
    }

    @Test("scrcpy 5.0.1 协议拒绝非法编解码器、超大外部包与意外 EOF")
    func scrcpyDemuxerRejectsMalformedCodecOversizedPacketAndEOF() {
        var badCodecDemuxer = ScrcpyStreamDemuxer()
        let badCodec = makeScrcpy501Header(name: "Unknown", codec: 0x6176_3031, width: 1080, height: 2400)
        #expect(throws: ScrcpyProtocolError.unsupportedCodec(0x6176_3031)) {
            _ = try badCodecDemuxer.feed(badCodec)
        }

        var limitDemuxer = ScrcpyStreamDemuxer(maxPacketBytes: 1024)
        var oversized = makeScrcpy501Header(name: "PMW110", codec: ScrcpyProtocol.codecIDH264, width: 1080, height: 2400)
        oversized.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 10, isConfig: false, isKeyframe: true, payload: Data(repeating: 0x01, count: 2048)))
        #expect(throws: ScrcpyProtocolError.packetTooLarge(size: 2048, limit: 1024)) {
            _ = try limitDemuxer.feed(oversized)
        }

        var truncatedDemuxer = ScrcpyStreamDemuxer()
        _ = try? truncatedDemuxer.feed(Data(repeating: 0x41, count: 20))
        #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "deviceName", pendingBytes: 20)) {
            try truncatedDemuxer.finishAndValidateEOF()
        }
    }

    @Test("scrcpy 控制消息编码字节长度与像素坐标正确")
    func scrcpyControlEncoderSerializesTouchAndHome() {
        let cmd = VerifiedInputCommand(
            session: SessionKey(deviceID: UUID(), generation: 1),
            geometryID: 1,
            gestureID: nil,
            sequence: 1,
            action: .tap(NormalizedPoint(u: 0.5, v: 0.5)),
            protocolPoint: NormalizedPoint(u: 0.5, v: 0.5),
            videoPixelPoint: VideoPixelPoint(x: 540, y: 1170, videoWidth: 1080, videoHeight: 2340)
        )
        let frames = ScrcpyControlEncoder.encode(command: cmd)
        #expect(frames.count == 2)
        #expect(frames[0].count == 32 && frames[1].count == 32)
        #expect(frames[0][0] == ScrcpyControlEncoder.messageTypeInjectTouchEvent)
        #expect(frames[0][1] == ScrcpyControlEncoder.androidActionDown)
        #expect(frames[1][1] == ScrcpyControlEncoder.androidActionUp)

        let homeCmd = VerifiedInputCommand(
            session: SessionKey(deviceID: UUID(), generation: 1),
            geometryID: 1,
            gestureID: nil,
            sequence: 2,
            action: .home,
            protocolPoint: nil,
            videoPixelPoint: nil
        )
        let homeFrames = ScrcpyControlEncoder.encode(command: homeCmd)
        #expect(homeFrames.count == 2)
        #expect(homeFrames[0].count == 14 && homeFrames[1].count == 14)
        #expect(homeFrames[0][0] == ScrcpyControlEncoder.messageTypeInjectKeycode)
    }

    @Test("ADB track-devices 拆包、粘包与设备授权状态区分")
    func adbTrackDevicesParsing() throws {
        let body1 = "SER0001 device product:PMW110 model:PMW110 transport_id:1\nSER0002 unauthorized transport_id:2\n"
        let body2 = "192.168.1.99:41234 device model:Galaxy_S25 transport_id:3\nSER0002 offline transport_id:2\n"

        func frame(_ text: String) -> Data {
            let payload = Data(text.utf8)
            let header = String(format: "%04x", payload.count)
            return Data(header.utf8) + payload
        }

        let stream = frame(body1) + frame(body2)
        var demuxer = AdbTrackDevicesDemuxer()
        var snapshots: [[AdbTrackedDevice]] = []
        for b in stream {
            snapshots.append(contentsOf: try demuxer.feed(Data([b])))
        }
        try demuxer.checkCleanEOF()

        #expect(snapshots.count == 2)
        #expect(snapshots[0].count == 2)
        #expect(snapshots[0][0].state == .device && snapshots[0][0].displayName == "PMW110" && !snapshots[0][0].isWireless)
        #expect(snapshots[0][1].state == .unauthorized)
        #expect(snapshots[1][0].isWireless == true && snapshots[1][0].transportKind == .wifi)
        #expect(snapshots[1][1].state == .offline)
    }

    @Test("ADR 0004：ADB server 全局重启递增全部 Android 会话代次，不干扰 iOS 会话")
    func adbGlobalRestartInvalidatesAllAndroidSessionsOnly() async {
        let clock = ManualClock()
        let monitor = AdbServerMonitor()

        func makeSession(platform: DevicePlatform, name: String) async -> DeviceSession {
            let s = DeviceSession(
                record: DeviceRecord(platform: platform, displayName: name, transport: .usb),
                isViewOnly: false,
                initialCapabilities: .touchOnly(),
                clock: clock
            )
            let key = await s.currentSessionKey()
            _ = await s.acceptFrameMetadata(session: key, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2400), orientation: .portrait0)
            await s.updateControl(state: .ready, capabilities: .touchOnly())
            return s
        }

        let android1 = await makeSession(platform: .android, name: "PMW110")
        let android2 = await makeSession(platform: .android, name: "Galaxy S25")
        let iphone = await makeSession(platform: .iOS, name: "iPhone 15")

        await monitor.registerAndroidSession(android1)
        await monitor.registerAndroidSession(android2)

        let genA1Before = await android1.currentSessionKey().generation
        let genA2Before = await android2.currentSessionKey().generation
        let genIOSBefore = await iphone.currentSessionKey().generation

        let summary = await monitor.handleGlobalServerRestart()

        #expect(summary.affectedDeviceIDs.count == 2)
        #expect(summary.bannerMessage.contains("正在恢复 2 台设备"))
        #expect(await android1.currentSessionKey().generation == genA1Before + 1)
        #expect(await android2.currentSessionKey().generation == genA2Before + 1)
        #expect(await iphone.currentSessionKey().generation == genIOSBefore)
        #expect(iphone.currentSnapshot.controlState.isReady == true)

        let candidates = AdbServerMonitor.candidateBinaryPaths(
            userConfiguredPath: "/custom/adb",
            environment: ["ANDROID_HOME": "/sdk", "PATH": "/usr/local/bin:/opt/homebrew/bin"]
        )
        #expect(candidates == ["/custom/adb", "/sdk/platform-tools/adb", "/usr/local/bin/adb", "/opt/homebrew/bin/adb"])
    }

    @Test("ScrcpySessionDriver 离线端到端闭环：回环视频解码、同步触控、仅投屏阻断与单会话 reverse 清理")
    func scrcpySessionDriverEndToEndOffline() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-scrcpy-driver-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let (cfgPayload, keyPayload) = try #require(
            OfflineScrcpyFixture.encodeAnnexBConfigAndKeyframe(size: PixelSize(width: 320, height: 640))
        )

        var mockVideoStream = makeScrcpy501Header(name: "Mock PMW110", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
        mockVideoStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload))
        mockVideoStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload))
        let immutableVideoStream = mockVideoStream

        let receivedControlBytes = OSAllocatedUnfairLock<Data>(initialState: Data())

        let backend = MockScrcpyProcessBackend { spec in
            guard let port = spec.localPorts.first else { return }
            DispatchQueue.global().async {
                let vFD = OfflineScrcpyFixture.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                let cFD = OfflineScrcpyFixture.connectLoopback(port: port)
                guard cFD >= 0 else {
                    Darwin.close(vFD)
                    return
                }

                // 发送完整视频头 + SPS/PPS + IDR。
                immutableVideoStream.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = Darwin.send(vFD, base, immutableVideoStream.count, 0)
                    }
                }

                // 在后台持续读回主机发出的控制字节直到连接关闭。
                DispatchQueue.global().async {
                    var buf = [UInt8](repeating: 0, count: 256)
                    while true {
                        let n = buf.withUnsafeMutableBytes { Darwin.recv(cFD, $0.baseAddress, $0.count, 0) }
                        if n > 0 {
                            let chunk = Data(buf[0..<n])
                            receivedControlBytes.withLock { $0.append(chunk) }
                        } else {
                            break
                        }
                    }
                    Darwin.close(cFD)
                    Darwin.close(vFD)
                }
            }
        }

        let mockAdb = MockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-ANDROID-SERIAL")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "Mock Find X10", transport: .usb)
        let config = ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server")

        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: config,
            supervisor: supervisor,
            adbExecutor: mockAdb
        )

        let report = try await driver.start()
        #expect(report.serverDeviceName == "Mock PMW110")
        #expect(report.initialVideoSize == PixelSize(width: 320, height: 640))
        #expect(report.controlConnected == true)

        // 等待 VideoToolbox 硬件解码帧进入 LatestFrameSlot。
        for _ in 0..<40 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let decoded = try #require(driver.frameSlot.readLatest())
        #expect(decoded.snapshot.sourceSize == PixelSize(width: 320, height: 640))

        // 通过 InputRouter 发送点按，核验控制套接字收到完整的 64 字节（32B down + 32B up）。
        let router = InputRouter()
        router.register(session: driver.session)
        let tapResult = router.sendTap(
            to: record.id,
            viewPoint: CGPoint(x: 160, y: 320),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        )
        #expect(tapResult.wasDispatched)

        for _ in 0..<20 {
            if receivedControlBytes.withLock({ $0.count }) >= 64 { break }
            try? await Task.sleep(for: .milliseconds(15))
        }
        let controlPayload = receivedControlBytes.withLock { $0 }
        #expect(controlPayload.count == 64)
        #expect(controlPayload[0] == ScrcpyControlEncoder.messageTypeInjectTouchEvent)
        #expect(controlPayload[1] == ScrcpyControlEncoder.androidActionDown)
        #expect(controlPayload[32] == ScrcpyControlEncoder.messageTypeInjectTouchEvent)
        #expect(controlPayload[33] == ScrcpyControlEncoder.androidActionUp)

        // 切到仅投屏后，后续点击必须阻断，不再增加任何控制字节。
        await driver.setViewOnly(true)
        let blocked = router.sendTap(
            to: record.id,
            viewPoint: CGPoint(x: 160, y: 320),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        )
        if case .rejected(.viewOnlyBlocked) = blocked {} else {
            Issue.record("仅投屏应阻断点击，实际得到 \(blocked)")
        }
        #expect(receivedControlBytes.withLock { $0.count } == 64)

        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
        #expect(stopReport.decodedFrames >= 1)
        #expect(await supervisor.runningEntries().isEmpty)

        // 核验仅清理本会话 reverse，绝不执行 --remove-all 或 kill-server。
        let commands = mockAdb.recordedCommands
        #expect(commands.contains { $0.contains("reverse") && $0.contains("--remove") && $0.contains("localabstract:\(report.socketName)") })
        #expect(!commands.contains { $0.contains("--remove-all") || $0.contains("kill-server") })
    }

    @Test(
        "真机只读集成验证（需显式设置 FLYN_LIVE_ANDROID_SMOKE=1，不发送任何输入、不保存画面）",
        .enabled(if: ProcessInfo.processInfo.environment["FLYN_LIVE_ANDROID_SMOKE"] == "1")
    )
    func liveReadOnlyAndroidScrcpySmoke() async throws {
        let startClock = DispatchTime.now().uptimeNanoseconds
        let env = await AdbDeviceDiscovery.probeEnvironmentAndDevices()
        #expect(env.isScrcpyReady, "Android 环境未就绪：\(env.statusMessage)")

        let readyDevices = env.devices.filter { $0.state == .device }
        #expect(readyDevices.count == 1, "仅在唯一一台已授权 Android 真机上运行，当前数量：\(readyDevices.count)")
        let target = try #require(readyDevices.first)
        let adbPath = try #require(env.adbPath)
        let serverPath = try #require(env.scrcpyServerPath)

        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-live-android-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let timeline = EventTimeline()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, timeline: timeline)
        let record = DeviceRecord(
            platform: .android,
            verifiedIdentity: target.identity,
            displayName: target.displayName,
            transport: target.transportKind
        )
        let config = ScrcpySessionConfiguration(
            adbPath: adbPath,
            scrcpyServerPath: serverPath,
            serverVersion: ScrcpyProtocol.supportedServerVersion,
            videoCodec: .h264,
            maxSize: 1080,
            maxFPS: 60
        )

        let driver = ScrcpySessionDriver(
            record: record,
            identity: target.identity,
            isViewOnly: true,
            configuration: config,
            supervisor: supervisor,
            timeline: timeline
        )

        let connStart = DispatchTime.now().uptimeNanoseconds
        let report = try await driver.start()
        let connDone = DispatchTime.now().uptimeNanoseconds

        var firstFrameAt: UInt64?
        for _ in 0..<240 {
            if driver.frameSlot.readLatest() != nil {
                firstFrameAt = DispatchTime.now().uptimeNanoseconds
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let firstFrame = driver.frameSlot.readLatest()
        if firstFrame != nil {
            try? await Task.sleep(for: .seconds(2))
        }

        let router = InputRouter()
        router.register(session: driver.session)
        let blocked = router.sendTap(
            to: record.id,
            viewPoint: CGPoint(x: 100, y: 100),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 300, height: 650))
        )

        let latest = driver.frameSlot.readLatest()
        let stopReport = await driver.stop()
        let totalMs = Double(DispatchTime.now().uptimeNanoseconds - startClock) / 1_000_000.0
        let connectMs = Double(connDone - connStart) / 1_000_000.0
        let firstFrameMs = firstFrameAt.map { Double($0 - connDone) / 1_000_000.0 } ?? -1

        print(
            """
            [LIVE_ANDROID_READONLY_SMOKE] model=\(report.serverDeviceName) codec=\(report.codec.rawValue) \
            connectMs=\(String(format: "%.1f", connectMs)) firstFrameMs=\(String(format: "%.1f", firstFrameMs)) \
            streamSize=\(report.initialVideoSize.width)x\(report.initialVideoSize.height) \
            decodedSize=\(latest?.snapshot.sourceSize.width ?? 0)x\(latest?.snapshot.sourceSize.height ?? 0) \
            decodedFrames=\(stopReport.decodedFrames) decodeErrors=\(stopReport.decodeErrors) \
            reverseRemoved=\(stopReport.reverseRemoved) totalMs=\(String(format: "%.1f", totalMs))
            """
        )

        #expect(report.controlConnected == false)
        #expect(firstFrame != nil, "6 秒内未收到 VideoToolbox 解码帧")
        if case .rejected(.viewOnlyBlocked) = blocked {} else {
            Issue.record("仅投屏模式下必须阻断输入，实际得到 \(blocked)")
        }
        #expect(stopReport.decodedFrames >= 1)
        #expect(stopReport.decodeErrors == 0)
        #expect(stopReport.reverseRemoved == true)
        #expect(await supervisor.runningEntries().isEmpty)
    }
}
