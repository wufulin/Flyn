import AndroidBridge
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import DeviceCore
import Foundation
import Media
import Metal
import MetalKit
import Testing
import VideoToolbox
import os

private final class MockAdbExecutor: AdbCommandExecuting, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [([String])]())
    private let responder: (@Sendable ([String]) -> (status: Int32, stdout: String, stderr: String))?

    init(responder: (@Sendable ([String]) -> (status: Int32, stdout: String, stderr: String))? = nil) {
        self.responder = responder
    }

    var recordedCommands: [[String]] { lock.withLock { $0 } }

    func run(adbPath: String, arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String) {
        lock.withLock { $0.append(arguments) }
        if let responder {
            return responder(arguments)
        }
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
    private let onSpawn: @Sendable (ProcessLaunchSpec, @escaping @Sendable (Int32) -> Void) -> Void

    init(onSpawn: @escaping @Sendable (ProcessLaunchSpec) -> Void) {
        self.onSpawn = { spec, _ in onSpawn(spec) }
    }

    init(onSpawnWithExit: @escaping @Sendable (ProcessLaunchSpec, @escaping @Sendable (Int32) -> Void) -> Void) {
        self.onSpawn = onSpawnWithExit
    }

    func launch(
        spec: ProcessLaunchSpec,
        onStdoutLine: @escaping @Sendable (Data) -> Void,
        onStderrLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> any ManagedProcessHandle {
        onSpawn(spec, onExit)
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

    @Test("scrcpy 5.0.1 覆盖 HEVC、跨包短读、非法尺寸、缺失初始会话包与全阶段断流 EOF")
    func scrcpyDemuxerCoversHevcShortReadsInvalidDimensionsAndAllStageEOFs() throws {
        // 1. HEVC + 不规则短读分片 + 空块 + clientResized=true
        var hevcStream = makeScrcpy501Header(name: "Test-HEVC", codec: ScrcpyProtocol.codecIDH265, width: 1080, height: 2400)
        hevcStream.append(ScrcpyStreamDemuxer.encodeSessionPacket(width: 2400, height: 1080, clientResized: true))
        hevcStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 42_000, isConfig: false, isKeyframe: true, payload: Data([0x00, 0x00, 0x00, 0x01, 0x26, 0x01])))

        var hevcDemuxer = ScrcpyStreamDemuxer()
        var events: [ScrcpyStreamEvent] = []
        #expect(try hevcDemuxer.feed(Data()).isEmpty)
        var offset = 0
        let chunkPattern = [5, 7, 11, 3, 13]
        var idx = 0
        while offset < hevcStream.count {
            let step = min(chunkPattern[idx % chunkPattern.count], hevcStream.count - offset)
            events.append(contentsOf: try hevcDemuxer.feed(hevcStream.subdata(in: offset..<(offset + step))))
            offset += step
            idx += 1
        }
        try hevcDemuxer.finishAndValidateEOF()

        #expect(events.count == 3)
        if case .header(let header) = events[0] {
            #expect(header.codec == .hevc && header.initialSize == PixelSize(width: 1080, height: 2400))
        } else {
            Issue.record("缺少 HEVC stream header")
        }
        if case .sessionSizeChanged(let size, let resized) = events[1] {
            #expect(size == PixelSize(width: 2400, height: 1080) && resized == true)
        } else {
            Issue.record("缺少 clientResized=true 会话尺寸变更包")
        }
        if case .unit(let unit) = events[2] {
            #expect(unit.codec == .hevc && unit.isKeyframe == true && unit.presentationTimestampNanoseconds == 42_000_000)
        } else {
            Issue.record("缺少 HEVC 关键帧")
        }

        // 2. 缺失 5.0.1 初始会话头包（bit 63 == 0）
        var missingSession = Data(repeating: 0x50, count: 64)
        var h264BE = ScrcpyProtocol.codecIDH264.bigEndian
        withUnsafeBytes(of: &h264BE) { missingSession.append(contentsOf: $0) }
        missingSession.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: Data([0x01])))
        var noSessionDemuxer = ScrcpyStreamDemuxer()
        #expect(throws: ScrcpyProtocolError.expectedInitialSessionPacket) {
            _ = try noSessionDemuxer.feed(missingSession)
        }

        // 3. 初始或中途会话尺寸非法（宽为 0 或超过 16384）
        var zeroDimDemuxer = ScrcpyStreamDemuxer()
        let zeroDim = makeScrcpy501Header(name: "BadDim", codec: ScrcpyProtocol.codecIDH264, width: 0, height: 1080)
        #expect(throws: ScrcpyProtocolError.invalidSessionDimensions(width: 0, height: 1080)) {
            _ = try zeroDimDemuxer.feed(zeroDim)
        }

        var hugeDimDemuxer = ScrcpyStreamDemuxer()
        var hugeDim = makeScrcpy501Header(name: "GoodInit", codec: ScrcpyProtocol.codecIDH264, width: 1080, height: 2400)
        hugeDim.append(ScrcpyStreamDemuxer.encodeSessionPacket(width: 20_000, height: 1080))
        #expect(throws: ScrcpyProtocolError.invalidSessionDimensions(width: 20_000, height: 1080)) {
            _ = try hugeDimDemuxer.feed(hugeDim)
        }

        // 4. 全阶段断流 EOF：codecID、initialSessionPacket、packetHeader、framePayload
        var codecEOFDemuxer = ScrcpyStreamDemuxer()
        _ = try codecEOFDemuxer.feed(Data(repeating: 0x42, count: 64) + Data([0x68, 0x32]))
        #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "codecID", pendingBytes: 2)) {
            try codecEOFDemuxer.finishAndValidateEOF()
        }

        var initSessionEOFDemuxer = ScrcpyStreamDemuxer()
        var partialInitSession = Data(repeating: 0x43, count: 64)
        withUnsafeBytes(of: &h264BE) { partialInitSession.append(contentsOf: $0) }
        partialInitSession.append(Data(repeating: 0x80, count: 5))
        _ = try initSessionEOFDemuxer.feed(partialInitSession)
        #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "initialSessionPacket", pendingBytes: 5)) {
            try initSessionEOFDemuxer.finishAndValidateEOF()
        }

        var headerEOFDemuxer = ScrcpyStreamDemuxer()
        let validHeader = makeScrcpy501Header(name: "TruncHdr", codec: ScrcpyProtocol.codecIDH264, width: 720, height: 1280)
        _ = try headerEOFDemuxer.feed(validHeader + Data(repeating: 0x00, count: 7))
        #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "packetHeader", pendingBytes: 7)) {
            try headerEOFDemuxer.finishAndValidateEOF()
        }

        var payloadEOFDemuxer = ScrcpyStreamDemuxer()
        let fullPacket = ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 100, isConfig: false, isKeyframe: true, payload: Data(repeating: 0xAB, count: 64))
        _ = try payloadEOFDemuxer.feed(validHeader + fullPacket.prefix(12 + 20))
        #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "framePayload", pendingBytes: 20)) {
            try payloadEOFDemuxer.finishAndValidateEOF()
        }
    }

    @Test("scrcpy 控制消息编码字节长度与像素坐标正确")
    func scrcpyControlEncoderSerializesTouchAndHome() {
        let cmd = InputCommandPayload(
            session: SessionKey(deviceID: UUID(), generation: 1),
            connectionEpoch: 1,
            geometryID: 1,
            authorizationSequence: 1,
            gestureID: nil,
            sequence: 1,
            action: .tap(NormalizedPoint(u: 0.5, v: 0.5)),
            protocolPoint: NormalizedPoint(u: 0.5, v: 0.5),
            videoPixelPoint: VideoPixelPoint(x: 540, y: 1170, videoWidth: 1080, videoHeight: 2340)
        )
        let frames = ScrcpyControlEncoder.encode(payload: cmd)
        #expect(frames.count == 2)
        #expect(frames[0].count == 32 && frames[1].count == 32)
        #expect(frames[0][0] == ScrcpyControlEncoder.messageTypeInjectTouchEvent)
        #expect(frames[0][1] == ScrcpyControlEncoder.androidActionDown)
        #expect(frames[1][1] == ScrcpyControlEncoder.androidActionUp)

        let homeCmd = InputCommandPayload(
            session: SessionKey(deviceID: UUID(), generation: 1),
            connectionEpoch: 1,
            geometryID: 1,
            authorizationSequence: 1,
            gestureID: nil,
            sequence: 2,
            action: .home,
            protocolPoint: nil,
            videoPixelPoint: nil
        )
        let homeFrames = ScrcpyControlEncoder.encode(payload: homeCmd)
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

        // 粘包（一次喂完）与逐字节拆包输出完全一致。
        var stickyDemuxer = AdbTrackDevicesDemuxer()
        let stickySnapshots = try stickyDemuxer.feed(stream)
        try stickyDemuxer.checkCleanEOF()
        #expect(stickySnapshots == snapshots)

        // 非法长度头、超长负载与意外 EOF 必须拦截。
        var badHeaderDemuxer = AdbTrackDevicesDemuxer()
        #expect(throws: AdbTrackParseError.invalidFrameLengthHeader("ZZZZ")) {
            _ = try badHeaderDemuxer.feed(Data("ZZZZ".utf8))
        }

        var limitDemuxer = AdbTrackDevicesDemuxer(maxFrameBytes: 256)
        #expect(throws: AdbTrackParseError.payloadExceedsLimit(512)) {
            _ = try limitDemuxer.feed(Data("0200".utf8))
        }

        var truncatedAdbDemuxer = AdbTrackDevicesDemuxer()
        _ = try truncatedAdbDemuxer.feed(Data("0010SER0001".utf8))
        #expect(throws: AdbTrackParseError.unexpectedEOF(pendingBytes: 11)) {
            try truncatedAdbDemuxer.checkCleanEOF()
        }
    }

    @Test("ADR 0004：ADB server 全局重启递增全部 Android 会话代次，不干扰 iOS 会话")
    func adbGlobalRestartInvalidatesAllAndroidSessionsOnly() async {
        let clock = ManualClock()
        let monitor = AdbServerMonitor()

        func makeSession(platform: DevicePlatform, name: String) async -> DeviceSession {
            let conn = ReplayControlConnection(initiallyOpen: true, clock: clock)
            let s = DeviceSession(
                record: DeviceRecord(platform: platform, displayName: name, transport: .usb),
                isViewOnly: false,
                authorizationPolicy: .authorizedUntilRevoked,
                initialCapabilities: .touchOnly(),
                initialScreenLockState: .unlocked,
                clock: clock,
                initialConnection: conn
            )
            let key = await s.currentSessionKey()
            let epoch = await s.currentConnectionEpoch()
            _ = await s.acceptFrameMetadata(session: key, frameID: 1, sourceSize: PixelSize(width: 1080, height: 2400), orientation: .portrait0)
            _ = await s.enableControl(capabilities: .touchOnly(), expectedSession: key, expectedConnectionEpoch: epoch)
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
            adbExecutor: mockAdb,
            initialScreenLockState: .unlocked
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
        #expect(stopReport.remoteServerCleaned == true)
        #expect(stopReport.decodedFrames >= 1)
        #expect(await supervisor.runningEntries().isEmpty)

        // 核验仅清理本会话 reverse 与本会话专属临时 jar，绝不执行 --remove-all、kill-server 或通配符删除。
        let commands = mockAdb.recordedCommands
        #expect(report.remoteServerPath.hasPrefix("/data/local/tmp/flyn-scrcpy-server-"))
        #expect(report.remoteServerPath.hasSuffix(".jar"))
        #expect(commands.contains { $0.contains("push") && $0.last == report.remoteServerPath })
        #expect(commands.contains { $0.contains("reverse") && $0.contains("--remove") && $0.contains("localabstract:\(report.socketName)") })
        #expect(commands.contains { $0 == ["-s", "MOCK-ANDROID-SERIAL", "shell", "rm", "-f", report.remoteServerPath] })
        #expect(!commands.contains { $0.contains("--remove-all") || $0.contains("kill-server") || $0.joined(separator: " ").contains("*") })
    }

    @Test("快速连续重连按会话隔离远端临时 jar，启动中途失败回滚且拦截非法远端路径")
    func perSessionRemoteJarIsolationRollbackAndValidation() async throws {
        // 1. 非法远端路径（越出 /data/local/tmp/、目录穿越、空段、shell 元字符）必须在执行任何 adb 命令前拦截。
        let badPaths = [
            "relative/path.jar",
            "/sdcard/user.bin",
            "/data/local/tmp",
            "/data/local/tmp/.",
            "/data/local/tmp//a.jar",
            "/data/local/tmp/../evil.jar",
            "/data/local/tmp/a;rm -rf /.jar",
            "/data/local/tmp/with space.jar",
            "/data/local/tmp/"
        ]
        for badPath in badPaths {
            let badConfig = ScrcpySessionConfiguration(
                adbPath: "/usr/bin/mock-adb",
                scrcpyServerPath: "/tmp/mock-scrcpy-server",
                remoteServerPath: badPath
            )
            let mockAdb = MockAdbExecutor()
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-bad-path-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: MockScrcpyProcessBackend { _ in })
            let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-BAD-PATH")
            let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "Bad Path", transport: .usb)
            let driver = ScrcpySessionDriver(
                record: record,
                identity: identity,
                isViewOnly: true,
                configuration: badConfig,
                supervisor: supervisor,
                adbExecutor: mockAdb
            )
            do {
                _ = try await driver.start()
                Issue.record("非法路径应被拦截：\(badPath)")
            } catch {
                #expect(mockAdb.recordedCommands.isEmpty)
            }
        }

        // 2. 启动中途失败（push 成功但 adb reverse 失败）必须回滚清理已推送的本会话专属 jar。
        do {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-rollback-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

            let failingAdb = MockAdbExecutor { args in
                if args.contains("reverse") && !args.contains("--remove") {
                    return (1, "", "error: closed")
                }
                return (0, "", "")
            }
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: MockScrcpyProcessBackend { _ in })
            let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-ROLLBACK")
            let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "Rollback", transport: .usb)
            let config = ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server")
            let driver = ScrcpySessionDriver(
                record: record,
                identity: identity,
                isViewOnly: true,
                configuration: config,
                supervisor: supervisor,
                adbExecutor: failingAdb
            )

            do {
                _ = try await driver.start()
                Issue.record("adb reverse 失败应抛出错误")
            } catch let err as ScrcpyDriverError {
                if case .adbCommandFailed(let step, _) = err {
                    #expect(step == "adb reverse")
                } else {
                    Issue.record("错误类型不符：\(err)")
                }
            }

            let cmds = failingAdb.recordedCommands
            let pushedPath = try #require(cmds.first(where: { $0.contains("push") })?.last)
            #expect(pushedPath.hasPrefix("/data/local/tmp/flyn-scrcpy-server-"))
            #expect(cmds.contains { $0 == ["-s", "MOCK-ROLLBACK", "shell", "rm", "-f", pushedPath] })
            #expect(await supervisor.runningEntries().isEmpty)
        }

        // 3. 快速连续重连两次：两次会话必须使用不同 scid 与不同远端临时 jar，CLASSPATH 与单文件清理一一对应。
        do {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-rapid-reconnect-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

            let (cfgPayload, keyPayload) = try #require(
                OfflineScrcpyFixture.encodeAnnexBConfigAndKeyframe(size: PixelSize(width: 320, height: 640))
            )
            var stream = makeScrcpy501Header(name: "Rapid", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
            stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload))
            stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload))
            let immutableStream = stream

            let launchedShellArgs = OSAllocatedUnfairLock<[String]>(initialState: [])
            let backend = MockScrcpyProcessBackend { spec in
                if let shellCmd = spec.arguments.last {
                    launchedShellArgs.withLock { $0.append(shellCmd) }
                }
                guard let port = spec.localPorts.first else { return }
                DispatchQueue.global().async {
                    let vFD = OfflineScrcpyFixture.connectLoopback(port: port)
                    guard vFD >= 0 else { return }
                    immutableStream.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            _ = Darwin.send(vFD, base, immutableStream.count, 0)
                        }
                    }
                    var buf = [UInt8](repeating: 0, count: 16)
                    while Darwin.recv(vFD, &buf, buf.count, 0) > 0 {}
                    Darwin.close(vFD)
                }
            }

            let mockAdb = MockAdbExecutor()
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
            let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-RAPID-SERIAL")
            let config = ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server")

            var reports: [ScrcpyStartReport] = []
            for _ in 0..<2 {
                let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "Rapid", transport: .usb)
                let driver = ScrcpySessionDriver(
                    record: record,
                    identity: identity,
                    isViewOnly: true,
                    configuration: config,
                    supervisor: supervisor,
                    adbExecutor: mockAdb
                )
                let rep = try await driver.start()
                reports.append(rep)
                let stopRep = await driver.stop()
                #expect(stopRep.reverseRemoved == true)
                #expect(stopRep.remoteServerCleaned == true)
            }

            #expect(reports.count == 2)
            #expect(reports[0].socketName != reports[1].socketName)
            #expect(reports[0].remoteServerPath != reports[1].remoteServerPath)

            let shellCmds = launchedShellArgs.withLock { $0 }
            #expect(shellCmds.count == 2)
            #expect(shellCmds[0].contains("CLASSPATH=\(reports[0].remoteServerPath)"))
            #expect(shellCmds[1].contains("CLASSPATH=\(reports[1].remoteServerPath)"))
        }

        // 4. 启动中途（push 挂起期）并发调用 stop() 必须立即回滚已推送的远端 jar，且绝不继续建 reverse 或启动服务端；
        //    同时重复 start() 必须被拒绝。
        do {
            final class BlockingPushAdbExecutor: AdbCommandExecuting, @unchecked Sendable {
                private let cmdsLock = OSAllocatedUnfairLock<[[String]]>(initialState: [])
                private let pushEntered = DispatchSemaphore(value: 0)
                private let allowPushFinish = DispatchSemaphore(value: 0)

                var recordedCommands: [[String]] { cmdsLock.withLock { $0 } }

                func waitUntilPushEntered() { _ = pushEntered.wait(timeout: .now() + 2.0) }
                func releasePush() { allowPushFinish.signal() }

                func run(adbPath: String, arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String) {
                    cmdsLock.withLock { $0.append(arguments) }
                    if arguments.contains("push") {
                        pushEntered.signal()
                        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                            DispatchQueue.global().async {
                                _ = self.allowPushFinish.wait(timeout: .now() + 2.0)
                                cont.resume()
                            }
                        }
                    }
                    return (0, "", "")
                }
            }

            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-concurrent-stop-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

            let blockingAdb = BlockingPushAdbExecutor()
            let spawnedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            let supervisor = ProcessSupervisor(
                ledgerURL: ledgerURL,
                backend: MockScrcpyProcessBackend { _ in spawnedCount.withLock { $0 += 1 } }
            )
            let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-CONCURRENT-STOP")
            let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "ConcurrentStop", transport: .usb)
            let config = ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server")
            let driver = ScrcpySessionDriver(
                record: record,
                identity: identity,
                isViewOnly: true,
                configuration: config,
                supervisor: supervisor,
                adbExecutor: blockingAdb
            )

            let startTask = Task { try await driver.start() }
            blockingAdb.waitUntilPushEntered()

            // 处于 starting 状态时重复调用 start() 必须被拒绝。
            do {
                _ = try await driver.start()
                Issue.record("starting 期间重复 start() 应被拒绝")
            } catch let err as ScrcpyDriverError {
                if case .protocolFailure = err {} else { Issue.record("错误类型不符：\(err)") }
            }

            // 在 push 尚未返回前并发调用 stop()，随后放行 push。
            let stopTask = Task { await driver.stop() }
            try? await Task.sleep(for: .milliseconds(20))
            blockingAdb.releasePush()

            _ = await stopTask.value
            do {
                _ = try await startTask.value
                Issue.record("并发 stop() 后的 start() 应取消并回滚")
            } catch is CancellationError {
                // 预期取消
            } catch let err as ScrcpyDriverError {
                if case .protocolFailure = err {} else {
                    Issue.record("错误类型不符：\(err)")
                }
            }

            let cmds = blockingAdb.recordedCommands
            let pushedPath = try #require(cmds.first(where: { $0.contains("push") })?.last)
            #expect(cmds.contains { $0 == ["-s", "MOCK-CONCURRENT-STOP", "shell", "rm", "-f", pushedPath] })
            #expect(!cmds.contains { $0.contains("reverse") })
            #expect(spawnedCount.withLock { $0 } == 0)
            #expect(await supervisor.runningEntries().isEmpty)
        }
    }

    @Test("ADR 0004：双 Android 会话并行隔离（单机停止不干扰另一台）与共享 ADB server 全局重启保护")
    func adr0004DualAndroidIsolationAndGlobalRestartOffline() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-adr0004-dual-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let (cfgPayload, keyPayload) = try #require(
            OfflineScrcpyFixture.encodeAnnexBConfigAndKeyframe(size: PixelSize(width: 320, height: 640))
        )
        var stream = makeScrcpy501Header(name: "Dual", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload))
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload))
        let immutableStream = stream

        let controlCountsByPort = OSAllocatedUnfairLock<[UInt16: Int]>(initialState: [:])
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
                immutableStream.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = Darwin.send(vFD, base, immutableStream.count, 0)
                    }
                }
                var buf = [UInt8](repeating: 0, count: 256)
                while true {
                    let n = buf.withUnsafeMutableBytes { Darwin.recv(cFD, $0.baseAddress, $0.count, 0) }
                    if n > 0 {
                        controlCountsByPort.withLock { $0[port, default: 0] += n }
                    } else {
                        break
                    }
                }
                Darwin.close(cFD)
                Darwin.close(vFD)
            }
        }

        let mockAdb = MockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let monitor = AdbServerMonitor()
        let config = ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server")

        let id1 = DeviceIdentityToken(verifiedIdentifier: "SER-ANDROID-01")
        let id2 = DeviceIdentityToken(verifiedIdentifier: "SER-ANDROID-02")
        let rec1 = DeviceRecord(platform: .android, verifiedIdentity: id1, displayName: "Android 1", transport: .usb)
        let rec2 = DeviceRecord(platform: .android, verifiedIdentity: id2, displayName: "Android 2", transport: .usb)

        let driver1 = ScrcpySessionDriver(
            record: rec1, identity: id1, isViewOnly: false,
            configuration: config, supervisor: supervisor, adbExecutor: mockAdb, adbMonitor: monitor,
            initialScreenLockState: .unlocked
        )
        let driver2 = ScrcpySessionDriver(
            record: rec2, identity: id2, isViewOnly: false,
            configuration: config, supervisor: supervisor, adbExecutor: mockAdb, adbMonitor: monitor,
            initialScreenLockState: .unlocked
        )

        let rep1 = try await driver1.start()
        let rep2 = try await driver2.start()
        #expect(rep1.localPort != rep2.localPort)
        #expect(rep1.socketName != rep2.socketName)
        #expect(rep1.remoteServerPath != rep2.remoteServerPath)

        for _ in 0..<40 {
            if driver1.frameSlot.readLatest() != nil && driver2.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let router = InputRouter()
        router.register(session: driver1.session)
        router.register(session: driver2.session)

        // 并行运行一条 iOS 会话以核验零干扰。
        let iosRecord = DeviceRecord(platform: .iOS, displayName: "iPhone 15", transport: .usb)
        let iosConn = ReplayControlConnection(initiallyOpen: true)
        let iosSession = DeviceSession(
            record: iosRecord,
            isViewOnly: false,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: .touchOnly(),
            initialScreenLockState: .unlocked,
            initialConnection: iosConn
        )
        let iosKey = await iosSession.currentSessionKey()
        let iosEpoch = await iosSession.currentConnectionEpoch()
        _ = await iosSession.acceptFrameMetadata(session: iosKey, frameID: 1, sourceSize: PixelSize(width: 1179, height: 2556), orientation: .portrait0)
        _ = await iosSession.enableControl(capabilities: .touchOnly(), expectedSession: iosKey, expectedConnectionEpoch: iosEpoch)
        router.register(session: iosSession)

        // 1. 触发共享 ADB server 全局重启事件：两台 Android 代次递增且控制输入被阻断，iOS 不受影响。
        let gen1Before = await driver1.session.currentSessionKey().generation
        let gen2Before = await driver2.session.currentSessionKey().generation
        let genIOSBefore = await iosSession.currentSessionKey().generation

        let restartSummary = await monitor.handleGlobalServerRestart(reason: "另一版本 adb 重启了共享 server")
        #expect(Set(restartSummary.affectedDeviceIDs) == Set([rec1.id, rec2.id]))
        #expect(restartSummary.bannerMessage.contains("正在恢复 2 台设备"))
        #expect(await driver1.session.currentSessionKey().generation == gen1Before + 1)
        #expect(await driver2.session.currentSessionKey().generation == gen2Before + 1)
        #expect(await iosSession.currentSessionKey().generation == genIOSBefore)
        #expect(iosSession.currentSnapshot.controlState.isReady == true)

        // 旧代次或尚未重新核对画面的 Android 输入必须全部被拒绝，控制套接字收到 0 字节。
        let vp = SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        let blocked1 = router.sendTap(to: rec1.id, viewPoint: CGPoint(x: 160, y: 320), viewport: vp)
        let blocked2 = router.sendTap(to: rec2.id, viewPoint: CGPoint(x: 160, y: 320), viewport: vp)
        #expect(!blocked1.wasDispatched)
        #expect(!blocked2.wasDispatched)
        #expect(controlCountsByPort.withLock { $0[rep1.localPort] ?? 0 } == 0)
        #expect(controlCountsByPort.withLock { $0[rep2.localPort] ?? 0 } == 0)

        // 2. 停止设备 1 仅清理设备 1 的 reverse 与远端 jar，不移除设备 2 的资源。
        let stop1 = await driver1.stop()
        #expect(stop1.reverseRemoved == true)
        #expect(stop1.remoteServerCleaned == true)
        #expect(mockAdb.recordedCommands.contains { $0 == ["-s", "SER-ANDROID-01", "reverse", "--remove", "localabstract:\(rep1.socketName)"] })
        #expect(!mockAdb.recordedCommands.contains { $0 == ["-s", "SER-ANDROID-02", "reverse", "--remove", "localabstract:\(rep2.socketName)"] })

        let stop2 = await driver2.stop()
        #expect(stop2.reverseRemoved == true)
        #expect(stop2.remoteServerCleaned == true)
        #expect(await supervisor.runningEntries().isEmpty)
        #expect(!mockAdb.recordedCommands.contains { $0.contains("--remove-all") || $0.contains("kill-server") })
    }

    @Test("Android 11+ 无线调试 mDNS 服务解析：严格区分配对端口与连接端口，拦截裸 IPv6 与非法端点")
    func androidWirelessMdnsServiceParsing() {
        let sample = """
        List of discovered mdns services
        adb-TESTSERIAL-a1b2c3\t_adb-tls-pairing._tcp\t192.168.1.42:37891
        My Phone Name\t_adb-tls-connect._tcp.\t192.168.1.42:41289
        adb-IPV6DEV-9988\t_adb-tls-connect._tcp\t[fe80::1234:5678]:42001
        adb-LEGACY-0001\t_adb._tcp\t192.168.1.42:5555
        adb-BARE-IPV6\t_adb-tls-connect._tcp\tfe80::1234
        adb-DASH-HOST\t_adb-tls-connect._tcp\t-evil:41289
        adb-SHELL-HOST\t_adb-tls-connect._tcp\t192.168.1.1;rm:41289
        adb-BAD-BRACKET\t_adb-tls-connect._tcp\t[fe80::1[bad]:42001
        adb-PLUS-PORT\t_adb-tls-connect._tcp\t192.168.1.1:+41289
        adb-FAKE-TYPE\t_adb-tls-pairing._tcp_fake\t192.168.1.42:39000
        """
        let parsed = AdbTrackDevicesDemuxer.parseMdnsServices(sample)
        #expect(parsed.count == 3)
        #expect(parsed[0] == AdbMdnsService(instanceName: "adb-TESTSERIAL-a1b2c3", kind: .pairing, host: "192.168.1.42", port: 37891))
        #expect(parsed[1] == AdbMdnsService(instanceName: "My Phone Name", kind: .connect, host: "192.168.1.42", port: 41289))
        #expect(parsed[2] == AdbMdnsService(instanceName: "adb-IPV6DEV-9988", kind: .connect, host: "fe80::1234:5678", port: 42001))
        #expect(parsed[2].formattedEndpoint == "[fe80::1234:5678]:42001")
        // 传统非 TLS 5555、裸 IPv6、前导连字符主机、带 + 端口与伪造服务类型均被严格过滤。
        #expect(!parsed.contains { $0.port == 5555 || $0.port == 1234 || $0.port == 39000 })
    }

    @Test(
        "真机只读 20 次正式建连与原生桌面实窗 Metal 上屏时序验收（需显式设置 FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE=1，不发任何真机输入）",
        .enabled(if: ProcessInfo.processInfo.environment["FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE"] == "1")
    )
    func liveAndroidUSB20RoundsDesktopMetalFormalAcceptance() async throws {
        let requestedRounds = max(1, Int(ProcessInfo.processInfo.environment["FLYN_LIVE_ANDROID_ROUNDS"] ?? "20") ?? 20)
        let env = await AdbDeviceDiscovery.probeEnvironmentAndDevices()
        #expect(env.isScrcpyReady, "Android 环境未就绪：\(env.statusMessage)")

        let readyDevices = env.devices.filter { $0.state == .device && !$0.isWireless }
        #expect(readyDevices.count == 1, "仅在唯一一台已授权 USB Android 真机上运行，当前数量：\(readyDevices.count)")
        let target = try #require(readyDevices.first)
        let adbPath = try #require(env.adbPath)
        let serverPath = try #require(env.scrcpyServerPath)

        let mtlDevice = try #require(MTLCreateSystemDefaultDevice(), "系统无可用 Metal 设备")
        let clock = SystemMonotonicClock()

        // 在主线程创建非激活、不抢占焦点、忽略鼠键事件的原生无边框实窗与 MTKView，20 轮复用窗口并按轮次重绑 MetalVideoRenderer。
        @MainActor
        final class DesktopMetalWindowHost {
            let app: NSApplication
            let window: NSWindow
            let mtkView: MTKView
            let renderer: MetalVideoRenderer
            let receiptsLock = OSAllocatedUnfairLock<[PresentationReceipt]>(initialState: [])

            init(device: MTLDevice, initialSlot: LatestFrameSlot, initialBinding: SurfaceBindingKey, clock: any MonotonicClock) throws {
                let app = NSApplication.shared
                app.setActivationPolicy(.accessory)
                self.app = app

                let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 100, y: 100, width: 1200, height: 800)
                let winSize = NSSize(width: 248, height: 540)
                let winOrigin = NSPoint(
                    x: screenFrame.maxX - winSize.width - 40,
                    y: screenFrame.minY + 40
                )
                let win = NSWindow(
                    contentRect: NSRect(origin: winOrigin, size: winSize),
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                win.isOpaque = false
                win.backgroundColor = .clear
                win.hasShadow = false
                win.level = .floating
                win.collectionBehavior = [.canJoinAllSpaces, .transient]
                win.ignoresMouseEvents = true
                win.isReleasedWhenClosed = false

                let lock = receiptsLock
                let r = try MetalVideoRenderer(
                    device: device,
                    frameSlot: initialSlot,
                    bindingKey: initialBinding,
                    clock: clock
                ) { receipt in
                    lock.withLock { $0.append(receipt) }
                }

                let view = MTKView(frame: NSRect(origin: .zero, size: winSize), device: device)
                view.colorPixelFormat = .bgra8Unorm
                view.preferredFramesPerSecond = 60
                view.enableSetNeedsDisplay = false
                view.delegate = r
                view.isPaused = true

                win.contentView = view
                win.orderFrontRegardless()
                win.displayIfNeeded()
                CATransaction.flush()

                self.window = win
                self.mtkView = view
                self.renderer = r

                // 预热窗口首次 CoreAnimation 合成上屏（不调用 app.finishLaunching()，避免抢占 swift-testing 主循环）。
                for _ in 0..<4 {
                    view.draw()
                    RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.025))
                }
            }

            func bind(slot: LatestFrameSlot, binding: SurfaceBindingKey) {
                mtkView.isPaused = true
                receiptsLock.withLock { $0.removeAll() }
                let lock = receiptsLock
                renderer.rebind(frameSlot: slot, bindingKey: binding) { receipt in
                    lock.withLock { $0.append(receipt) }
                }
                mtkView.delegate = renderer
            }

            func pause() {
                mtkView.isPaused = true
            }

            func pumpUntilFirstPresented(timeoutSeconds: Double) -> PresentationReceipt? {
                let deadline = Date(timeIntervalSinceNow: timeoutSeconds)
                while Date() < deadline {
                    mtkView.draw()
                    RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.016))
                    if let first = receiptsLock.withLock({ $0.first(where: { $0.presentedAtNanoseconds != nil }) }) {
                        return first
                    }
                }
                return nil
            }

            func close() {
                mtkView.isPaused = true
                mtkView.delegate = nil
                window.orderOut(nil)
                window.close()
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
            }
        }

        let placeholderID = UUID()
        let host = try await MainActor.run {
            try DesktopMetalWindowHost(
                device: mtlDevice,
                initialSlot: LatestFrameSlot(deviceID: placeholderID),
                initialBinding: SurfaceBindingKey(windowID: "desktop.formal", surfaceID: UUID(), bindingGeneration: 0, deviceID: placeholderID),
                clock: clock
            )
        }

        struct RoundSample {
            let round: Int
            let passed: Bool
            let connectMs: Double
            let headerToDecodeMs: Double
            let decodeToSubmitMs: Double
            let submitToPresentMs: Double
            let decodeToPresentMs: Double
            let headerToWindowPresentMs: Double
            let startToWindowPresentMs: Double
            let decodedFrames: UInt64
            let decodeErrors: UInt64
            let reverseRemoved: Bool
            let remoteJarCleaned: Bool
            let viewOnlyBlocked: Bool
            let missingDisplayTs: UInt64
            let streamSize: String
            let remoteJarBasename: String
            let failureDetail: String?
        }

        var samples: [RoundSample] = []
        let sharedSurfaceID = UUID()

        for round in 1...requestedRounds {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-live-formal-r\(round)-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

            let timeline = EventTimeline()
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, timeline: timeline)
            let record = DeviceRecord(
                platform: .android,
                verifiedIdentity: target.identity,
                displayName: target.displayName,
                transport: .usb
            )
            let config = ScrcpySessionConfiguration(
                adbPath: adbPath,
                scrcpyServerPath: serverPath,
                serverVersion: ScrcpyProtocol.supportedServerVersion,
                usePerSessionRemotePath: true,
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
                timeline: timeline,
                clock: clock
            )

            let binding = SurfaceBindingKey(
                windowID: "desktop.formal",
                surfaceID: sharedSurfaceID,
                bindingGeneration: UInt64(round),
                deviceID: record.id
            )
            await MainActor.run {
                host.bind(slot: driver.frameSlot, binding: binding)
            }

            let tStart = clock.nowNanoseconds()
            do {
                let report = try await driver.start()
                let tHeader = clock.nowNanoseconds()

                let firstReceipt = await MainActor.run {
                    host.pumpUntilFirstPresented(timeoutSeconds: 6.0)
                }

                // 验证仅投屏阻断（不向真机发任何触控）。
                let router = InputRouter()
                router.register(session: driver.session)
                let tapRes = router.sendTap(
                    to: record.id,
                    viewPoint: CGPoint(x: 120, y: 240),
                    viewport: SurfaceViewport(boundsSize: CGSize(width: 248, height: 540))
                )
                let viewOnlyBlocked: Bool
                if case .rejected(.viewOnlyBlocked) = tapRes {
                    viewOnlyBlocked = true
                } else {
                    viewOnlyBlocked = false
                }

                await MainActor.run { host.pause() }
                let slotMetrics = driver.frameSlot.timingMetrics
                let stopReport = await driver.stop()
                let runningLeft = await supervisor.runningEntries().count

                if let r = firstReceipt,
                   let presentedAt = r.presentedAtNanoseconds,
                   let submittedAt = r.submittedAtNanoseconds,
                   report.controlConnected == false,
                   viewOnlyBlocked,
                   stopReport.decodeErrors == 0,
                   stopReport.reverseRemoved,
                   stopReport.remoteServerCleaned,
                   runningLeft == 0,
                   slotMetrics.presentedFrameCount >= 1 {
                    let connectMs = Double(tHeader - tStart) / 1_000_000.0
                    let headerToDecodeMs = r.producedAtNanoseconds >= tHeader
                        ? Double(r.producedAtNanoseconds - tHeader) / 1_000_000.0
                        : 0.0
                    let decodeToSubmitMs = Double(submittedAt - r.producedAtNanoseconds) / 1_000_000.0
                    let submitToPresentMs = presentedAt >= submittedAt
                        ? Double(presentedAt - submittedAt) / 1_000_000.0
                        : 0.0
                    let decodeToPresentMs = presentedAt >= r.producedAtNanoseconds
                        ? Double(presentedAt - r.producedAtNanoseconds) / 1_000_000.0
                        : 0.0
                    let headerToWindowMs = presentedAt >= tHeader
                        ? Double(presentedAt - tHeader) / 1_000_000.0
                        : decodeToPresentMs
                    let startToWindowMs = presentedAt >= tStart
                        ? Double(presentedAt - tStart) / 1_000_000.0
                        : 0.0
                    let jarName = (report.remoteServerPath as NSString).lastPathComponent

                    let sample = RoundSample(
                        round: round,
                        passed: true,
                        connectMs: connectMs,
                        headerToDecodeMs: headerToDecodeMs,
                        decodeToSubmitMs: decodeToSubmitMs,
                        submitToPresentMs: submitToPresentMs,
                        decodeToPresentMs: decodeToPresentMs,
                        headerToWindowPresentMs: headerToWindowMs,
                        startToWindowPresentMs: startToWindowMs,
                        decodedFrames: stopReport.decodedFrames,
                        decodeErrors: stopReport.decodeErrors,
                        reverseRemoved: stopReport.reverseRemoved,
                        remoteJarCleaned: stopReport.remoteServerCleaned,
                        viewOnlyBlocked: viewOnlyBlocked,
                        missingDisplayTs: slotMetrics.missingDisplayTimestampReceiptCount,
                        streamSize: "\(report.initialVideoSize.width)x\(report.initialVideoSize.height)",
                        remoteJarBasename: jarName,
                        failureDetail: nil
                    )
                    samples.append(sample)
                    print(
                        """
                        [ANDROID_USB_FORMAL_ROUND] round=\(round)/\(requestedRounds) status=PASS \
                        connectMs=\(String(format: "%.1f", connectMs)) headerToDecodeMs=\(String(format: "%.1f", headerToDecodeMs)) \
                        decodeToSubmitMs=\(String(format: "%.2f", decodeToSubmitMs)) submitToPresentMs=\(String(format: "%.2f", submitToPresentMs)) \
                        decodeToPresentMs=\(String(format: "%.2f", decodeToPresentMs)) headerToWindowMs=\(String(format: "%.1f", headerToWindowMs)) \
                        startToWindowMs=\(String(format: "%.1f", startToWindowMs)) streamSize=\(sample.streamSize) \
                        decodedFrames=\(stopReport.decodedFrames) decodeErrors=\(stopReport.decodeErrors) \
                        reverseRemoved=\(stopReport.reverseRemoved) jarCleaned=\(stopReport.remoteServerCleaned) \
                        missingDisplayTs=\(slotMetrics.missingDisplayTimestampReceiptCount) jar=\(jarName)
                        """
                    )
                } else {
                    let displayAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
                    let detail = "receipt=\(firstReceipt != nil) displayAsleep=\(displayAsleep) control=\(report.controlConnected) viewOnly=\(viewOnlyBlocked) decFrames=\(stopReport.decodedFrames) decErr=\(stopReport.decodeErrors) rev=\(stopReport.reverseRemoved) jar=\(stopReport.remoteServerCleaned) left=\(runningLeft) missTs=\(slotMetrics.missingDisplayTimestampReceiptCount)"
                    samples.append(
                        RoundSample(
                            round: round, passed: false,
                            connectMs: Double(tHeader - tStart) / 1_000_000.0,
                            headerToDecodeMs: -1, decodeToSubmitMs: -1, submitToPresentMs: -1,
                            decodeToPresentMs: -1, headerToWindowPresentMs: -1, startToWindowPresentMs: -1,
                            decodedFrames: stopReport.decodedFrames, decodeErrors: stopReport.decodeErrors,
                            reverseRemoved: stopReport.reverseRemoved, remoteJarCleaned: stopReport.remoteServerCleaned,
                            viewOnlyBlocked: viewOnlyBlocked, missingDisplayTs: slotMetrics.missingDisplayTimestampReceiptCount,
                            streamSize: "\(report.initialVideoSize.width)x\(report.initialVideoSize.height)",
                            remoteJarBasename: (report.remoteServerPath as NSString).lastPathComponent,
                            failureDetail: detail
                        )
                    )
                    print("[ANDROID_USB_FORMAL_ROUND] round=\(round)/\(requestedRounds) status=FAIL detail=\(detail)")
                }
            } catch {
                await MainActor.run { host.pause() }
                _ = await driver.stop()
                samples.append(
                    RoundSample(
                        round: round, passed: false,
                        connectMs: -1, headerToDecodeMs: -1, decodeToSubmitMs: -1, submitToPresentMs: -1,
                        decodeToPresentMs: -1, headerToWindowPresentMs: -1, startToWindowPresentMs: -1,
                        decodedFrames: 0, decodeErrors: 0,
                        reverseRemoved: false, remoteJarCleaned: false,
                        viewOnlyBlocked: false, missingDisplayTs: 0,
                        streamSize: "unknown", remoteJarBasename: "unknown",
                        failureDetail: "\(error)"
                    )
                )
                print("[ANDROID_USB_FORMAL_ROUND] round=\(round)/\(requestedRounds) status=ERROR error=\(error)")
            }
        }

        await MainActor.run { host.close() }

        let passed = samples.filter(\.passed)
        func pct(_ values: [Double], _ p: Double) -> Double {
            let s = values.sorted()
            guard !s.isEmpty else { return -1 }
            let idx = min(s.count - 1, max(0, Int(ceil(Double(s.count) * p)) - 1))
            return s[idx]
        }

        let uniqueJars = Set(passed.map(\.remoteJarBasename)).count
        print(
            """
            [ANDROID_USB_FORMAL_SUMMARY] passed=\(passed.count)/\(requestedRounds) uniqueJars=\(uniqueJars) \
            connectP50Ms=\(String(format: "%.1f", pct(passed.map(\.connectMs), 0.50))) connectP95Ms=\(String(format: "%.1f", pct(passed.map(\.connectMs), 0.95))) \
            headerToDecodeP50Ms=\(String(format: "%.1f", pct(passed.map(\.headerToDecodeMs), 0.50))) headerToDecodeP95Ms=\(String(format: "%.1f", pct(passed.map(\.headerToDecodeMs), 0.95))) \
            decodeToSubmitP50Ms=\(String(format: "%.2f", pct(passed.map(\.decodeToSubmitMs), 0.50))) decodeToSubmitP95Ms=\(String(format: "%.2f", pct(passed.map(\.decodeToSubmitMs), 0.95))) \
            submitToPresentP50Ms=\(String(format: "%.2f", pct(passed.map(\.submitToPresentMs), 0.50))) submitToPresentP95Ms=\(String(format: "%.2f", pct(passed.map(\.submitToPresentMs), 0.95))) \
            decodeToPresentP50Ms=\(String(format: "%.2f", pct(passed.map(\.decodeToPresentMs), 0.50))) decodeToPresentP95Ms=\(String(format: "%.2f", pct(passed.map(\.decodeToPresentMs), 0.95))) \
            headerToWindowP50Ms=\(String(format: "%.1f", pct(passed.map(\.headerToWindowPresentMs), 0.50))) headerToWindowP95Ms=\(String(format: "%.1f", pct(passed.map(\.headerToWindowPresentMs), 0.95))) \
            startToWindowP50Ms=\(String(format: "%.1f", pct(passed.map(\.startToWindowPresentMs), 0.50))) startToWindowP95Ms=\(String(format: "%.1f", pct(passed.map(\.startToWindowPresentMs), 0.95))) \
            startToWindowMaxMs=\(String(format: "%.1f", passed.map(\.startToWindowPresentMs).max() ?? -1))
            """
        )

        #expect(passed.count == requestedRounds, "正式建连与桌面 Metal 上屏应全部通过，实际 \(passed.count)/\(requestedRounds)")
        #expect(uniqueJars == requestedRounds, "每轮应使用独立的按会话远端临时 jar 文件名")
        #expect(pct(passed.map(\.startToWindowPresentMs), 0.95) <= 5000.0, "首帧呈现 P95 必须 ≤ 5000 ms")
    }

    @Test("ScrcpySessionDriver 协议版本不匹配时提前拦截且不触发任何 ADB 命令")
    func scrcpySessionDriverRejectsVersionMismatchBeforeTouchingAdb() async {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-scrcpy-ver-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let mockAdb = MockAdbExecutor()
        let backend = MockScrcpyProcessBackend { _ in
            Issue.record("协议版本不匹配时不应启动任何子进程")
        }
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-VERSION-MISMATCH")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "Mock Android", transport: .usb)
        let badConfig = ScrcpySessionConfiguration(
            adbPath: "/usr/bin/mock-adb",
            scrcpyServerPath: "/tmp/mock-scrcpy-server",
            serverVersion: "4.9.0"
        )

        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: true,
            configuration: badConfig,
            supervisor: supervisor,
            adbExecutor: mockAdb
        )

        await #expect(throws: ScrcpyProtocolError.serverVersionMismatch(expected: "5.0.1", actual: "4.9.0")) {
            _ = try await driver.start()
        }
        #expect(mockAdb.recordedCommands.isEmpty)
        #expect(await supervisor.runningEntries().isEmpty)
    }

    @Test("ScrcpySessionDriver 首部前断流自动回收本会话 reverse，且仅投屏启动参数关闭控制")
    func scrcpySessionDriverCleansUpReverseOnPrematureHeaderEOF() async {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-scrcpy-eof-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let capturedShellArg = OSAllocatedUnfairLock<String?>(initialState: nil)
        let backend = MockScrcpyProcessBackend { spec in
            capturedShellArg.withLock { $0 = spec.arguments.last }
            guard let port = spec.localPorts.first else { return }
            DispatchQueue.global().async {
                let vFD = OfflineScrcpyFixture.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                // 仅发送 20 字节残缺设备名后立即断流（触发首部前 EOF）。
                let partial = Data(repeating: 0x41, count: 20)
                partial.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = Darwin.send(vFD, base, partial.count, 0)
                    }
                }
                Darwin.close(vFD)
            }
        }

        let mockAdb = MockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-EOF-SERIAL")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "Mock EOF", transport: .usb)
        let config = ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server")

        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: true,
            configuration: config,
            supervisor: supervisor,
            adbExecutor: mockAdb
        )

        await #expect(throws: ScrcpyDriverError.protocolFailure("视频流在收到首部前断开")) {
            _ = try await driver.start()
        }

        let shellCmd = capturedShellArg.withLock { $0 } ?? ""
        #expect(shellCmd.contains("control=false"))
        #expect(shellCmd.contains("audio=false"))
        #expect(shellCmd.contains("cleanup=true"))

        let commands = mockAdb.recordedCommands
        let addedReverse = commands.first { $0.contains("reverse") && !$0.contains("--remove") }
        let removedReverse = commands.first { $0.contains("reverse") && $0.contains("--remove") }
        #expect(addedReverse != nil)
        #expect(removedReverse != nil)
        if let addedSpec = addedReverse?.first(where: { $0.hasPrefix("localabstract:scrcpy_") }),
           let removedSpec = removedReverse?.first(where: { $0.hasPrefix("localabstract:scrcpy_") }) {
            #expect(addedSpec == removedSpec)
        } else {
            Issue.record("未记录匹配的本会话 reverse 规则清理命令")
        }
        #expect(!commands.contains { $0.contains("--remove-all") || $0.contains("kill-server") })
        #expect(await supervisor.runningEntries().isEmpty)
    }

    @Test("ScrcpySessionDriver 服务端异常退出时递增代次、解绑控制并拒绝后续输入")
    func scrcpySessionDriverInvalidatesSessionOnUnexpectedServerExit() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-scrcpy-exit-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let (cfgPayload, keyPayload) = try #require(
            OfflineScrcpyFixture.encodeAnnexBConfigAndKeyframe(size: PixelSize(width: 320, height: 640))
        )
        var mockVideoStream = makeScrcpy501Header(name: "Mock Crash", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
        mockVideoStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload))
        mockVideoStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload))
        let immutableVideoStream = mockVideoStream

        let exitCallbackLock = OSAllocatedUnfairLock<(@Sendable (Int32) -> Void)?>(initialState: nil)
        let backend = MockScrcpyProcessBackend { spec, onExit in
            exitCallbackLock.withLock { $0 = onExit }
            guard let port = spec.localPorts.first else { return }
            DispatchQueue.global().async {
                let vFD = OfflineScrcpyFixture.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                let cFD = OfflineScrcpyFixture.connectLoopback(port: port)
                guard cFD >= 0 else {
                    Darwin.close(vFD)
                    return
                }
                immutableVideoStream.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = Darwin.send(vFD, base, immutableVideoStream.count, 0)
                    }
                }
                // 保持套接字打开直到驱动停止
                var buf = [UInt8](repeating: 0, count: 64)
                while Darwin.recv(cFD, &buf, buf.count, 0) > 0 {}
                Darwin.close(cFD)
                Darwin.close(vFD)
            }
        }

        let mockAdb = MockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-EXIT-SERIAL")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "Mock Exit", transport: .usb)
        let config = ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server")

        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: config,
            supervisor: supervisor,
            adbExecutor: mockAdb,
            initialScreenLockState: .unlocked
        )

        let report = try await driver.start()
        for _ in 0..<40 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.isControlConnected == true)

        let genBefore = await driver.session.currentSessionKey().generation
        let onExit = try #require(exitCallbackLock.withLock { $0 })
        onExit(137)

        for _ in 0..<40 {
            let currentGen = await driver.session.currentSessionKey().generation
            if currentGen > genBefore && !driver.isControlConnected {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let genAfter = await driver.session.currentSessionKey().generation
        #expect(genAfter == genBefore + 1)
        #expect(driver.isControlConnected == false)
        #expect(driver.session.currentSnapshot.controlState.isReady == false)

        let router = InputRouter()
        router.register(session: driver.session)
        let tapAfterExit = router.sendTap(
            to: record.id,
            viewPoint: CGPoint(x: 160, y: 320),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        )
        #expect(!tapAfterExit.wasDispatched)

        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
        #expect(mockAdb.recordedCommands.contains { $0.contains("reverse") && $0.contains("--remove") && $0.contains("localabstract:\(report.socketName)") })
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
