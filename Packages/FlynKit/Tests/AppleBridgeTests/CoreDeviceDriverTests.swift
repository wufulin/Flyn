@testable import AppleBridge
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

private final class MockCoreDeviceBridgeHandle: ManagedProcessHandle, @unchecked Sendable {
    let pid: Int32 = 4242
    let processGroupID: Int32 = 4242
    let startTimeUnixMicros: Int64 = 1_700_000_000_000_000

    private let lock = OSAllocatedUnfairLock(initialState: (running: true, failNextWriteStdin: false, receivedRequests: [BridgeRequestMessage]()))
    private let onStdoutLine: @Sendable (Data) -> Void
    private let onExit: @Sendable (Int32) -> Void
    private let onRequest: @Sendable (BridgeRequestMessage, @escaping @Sendable (BridgeResponseMessage) -> Void) -> Void

    init(
        onStdoutLine: @escaping @Sendable (Data) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void,
        onRequest: @escaping @Sendable (BridgeRequestMessage, @escaping @Sendable (BridgeResponseMessage) -> Void) -> Void
    ) {
        self.onStdoutLine = onStdoutLine
        self.onExit = onExit
        self.onRequest = onRequest
    }

    var isRunning: Bool { lock.withLock { $0.running } }

    var receivedRequests: [BridgeRequestMessage] {
        lock.withLock { $0.receivedRequests }
    }

    func setFailNextWriteStdin(_ shouldFail: Bool) {
        lock.withLock { $0.failNextWriteStdin = shouldFail }
    }

    func writeStdin(_ data: Data) throws {
        let shouldFail = lock.withLock { state -> Bool in
            guard state.running else { return true }
            if state.failNextWriteStdin {
                state.failNextWriteStdin = false
                return true
            }
            return false
        }
        guard !shouldFail else { throw ProcessSupervisorError.stdinUnavailable }
        let line = data.last == 0x0A ? data.dropLast() : data
        let req = try JSONDecoder().decode(BridgeRequestMessage.self, from: line)
        lock.withLock { $0.receivedRequests.append(req) }
        let emit: @Sendable (BridgeResponseMessage) -> Void = { [weak self] resp in
            guard let self, let encoded = try? BridgePipeCodec.encodeResponse(resp) else { return }
            let trimmed = encoded.last == 0x0A ? Data(encoded.dropLast()) : encoded
            self.onStdoutLine(trimmed)
        }
        onRequest(req, emit)
    }

    func closeStdin() {}

    func terminateGracefully() {
        lock.withLock { $0.running = false }
    }

    func killProcessGroup() {
        lock.withLock { $0.running = false }
    }

    func simulateCrash(exitCode: Int32) {
        lock.withLock { $0.running = false }
        onExit(exitCode)
    }
}

private final class MockCoreDeviceProcessBackend: ProcessExecutionBackend, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (specs: [ProcessLaunchSpec](), handles: [MockCoreDeviceBridgeHandle]()))
    private let onRequest: @Sendable (BridgeRequestMessage, @escaping @Sendable (BridgeResponseMessage) -> Void) -> Void

    init(onRequest: @escaping @Sendable (BridgeRequestMessage, @escaping @Sendable (BridgeResponseMessage) -> Void) -> Void) {
        self.onRequest = onRequest
    }

    var launchedSpecs: [ProcessLaunchSpec] { lock.withLock { $0.specs } }
    var lastHandle: MockCoreDeviceBridgeHandle? { lock.withLock { $0.handles.last } }

    func launch(
        spec: ProcessLaunchSpec,
        onStdoutLine: @escaping @Sendable (Data) -> Void,
        onStderrLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> any ManagedProcessHandle {
        let handle = MockCoreDeviceBridgeHandle(onStdoutLine: onStdoutLine, onExit: onExit, onRequest: onRequest)
        lock.withLock {
            $0.specs.append(spec)
            $0.handles.append(handle)
        }
        return handle
    }

    func processStartTimeUnixMicros(pid: Int32) -> Int64? { nil }
    func terminateOrphan(pid: Int32, processGroupID: Int32) -> Bool { false }
    func removeTempFile(atPath path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }
}

private enum OfflineVideoFixtureHelper {
    static func encodeOneH264Keyframe(size: PixelSize) -> Data? {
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
            state: .init(title: "Driver Test", subtitle: "AF_UNIX", sourceSize: size, frameIndex: 1)
        ) else {
            return nil
        }

        let outLock = OSAllocatedUnfairLock<Data?>(initialState: nil)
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
            var nalUnits: [Data] = []
            if let desc = CMSampleBufferGetFormatDescription(sampleBuffer) {
                var count = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, parameterSetIndex: idx, parameterSetPointerOut: &ptr, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                       let ptr, len > 0 {
                        nalUnits.append(Data(bytes: ptr, count: len))
                    }
                }
            }
            if let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                var totalLength = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(dataBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLength, dataPointerOut: &dataPointer) == kCMBlockBufferNoErr,
                   let dataPointer, totalLength > 0,
                   let slices = try? VideoBitstreamParser.splitLengthPrefixedNALUnits(Data(bytes: dataPointer, count: totalLength)) {
                    nalUnits.append(contentsOf: slices)
                }
            }
            guard !nalUnits.isEmpty else { return }
            let encoded = VideoBitstreamParser.makeLengthPrefixedData(from: nalUnits)
            outLock.withLock { $0 = encoded }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return outLock.withLock { $0 }
    }

    final class PersistentUnixVideoClient: @unchecked Sendable {
        private let fdLock = OSAllocatedUnfairLock<Int32>(initialState: -1)

        init?(path: String) {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            guard bytes.count < maxLen else {
                Darwin.close(fd)
                return nil
            }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dest in
                    for i in 0..<bytes.count { dest[i] = bytes[i] }
                    dest[bytes.count] = 0
                }
            }
            let connected = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else {
                Darwin.close(fd)
                return nil
            }
            fdLock.withLock { $0 = fd }
        }

        deinit {
            close()
        }

        @discardableResult
        func send(_ data: Data) -> Bool {
            fdLock.withLock { fd in
                guard fd >= 0 else { return false }
                return data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return false }
                    var sent = 0
                    while sent < data.count {
                        let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                        if n > 0 { sent += n } else if n < 0 && errno == EINTR { continue } else { return false }
                    }
                    return true
                }
            }
        }

        func close() {
            let fd = fdLock.withLock { current -> Int32 in
                let prev = current
                current = -1
                return prev
            }
            if fd >= 0 {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
            }
        }
    }

    static func sendPacketToUnixSocket(path: String, data: Data) -> Bool {
        guard let client = PersistentUnixVideoClient(path: path) else { return false }
        let ok = client.send(data)
        client.close()
        return ok
    }
}

@Suite("CoreDevice 真实驱动基础层离线测试")
struct CoreDeviceDriverTests {

    @Test("devicectl JSON 解析：过滤模拟器并提取物理 USB/Wi-Fi iPhone，脱敏标识")
    func parsesDeviceCtlJSONAndFiltersSimulators() throws {
        let json = """
        {
          "result": {
            "devices": [
              {
                "identifier": "UUID-1",
                "connectionProperties": { "pairingState": "paired", "transportType": "wired", "tunnelState": "disconnected" },
                "deviceProperties": { "name": "Test Phone A", "osVersionNumber": "27.2.1", "developerModeStatus": "enabled" },
                "hardwareProperties": { "platform": "iOS", "reality": "physical", "marketingName": "iPhone 15", "productType": "iPhone15,4", "udid": "00008120-0011223344556677" }
              },
              {
                "identifier": "UUID-2",
                "connectionProperties": { "pairingState": "paired", "transportType": "localNetwork", "tunnelState": "connected" },
                "deviceProperties": { "name": "Test Phone B", "osVersionNumber": "27.2.1", "developerModeStatus": "disabled" },
                "hardwareProperties": { "platform": "iOS", "reality": "physical", "marketingName": "iPhone 16", "productType": "iPhone17,3", "udid": "00008140-9988776655443322" }
              },
              {
                "identifier": "SIM-1",
                "connectionProperties": { "pairingState": "paired", "transportType": "sameMachine", "tunnelState": "disconnected" },
                "deviceProperties": { "name": "Simulator", "osVersionNumber": "27.2" },
                "hardwareProperties": { "platform": "iOS", "reality": "virtual", "marketingName": "iPhone 18 Pro", "productType": "iPhone18,2", "udid": "SIM-UDID" }
              }
            ]
          }
        }
        """

        let devices = try CoreDeviceDiscovery.parseDeviceCtlJSON(Data(json.utf8))
        #expect(devices.count == 2)
        #expect(devices[0].marketingName == "iPhone 15")
        #expect(devices[0].transport == .usb)
        #expect(devices[0].isPaired == true && devices[0].developerModeEnabled == true)
        #expect(!devices[0].id.contains("00008120"))

        #expect(devices[1].marketingName == "iPhone 16")
        #expect(devices[1].transport == .wifi)
        #expect(devices[1].developerModeEnabled == false)
    }

    @Test("私有视频通道 FLNV 封包：逐字节拆包、粘包、非法魔数与包长度限制")
    func videoFramingHandlesSplitStickyInvalidMagicAndSizeLimit() throws {
        let p1 = CoreDeviceVideoFramePacket(
            sessionGeneration: 2,
            orientation: .portrait0,
            unit: EncodedVideoUnit(
                codec: .hevc,
                framing: .lengthPrefixed4Byte,
                payload: Data([0x00, 0x00, 0x00, 0x03, 0x40, 0x01, 0xAA]),
                presentationTimestampNanoseconds: 16_666_667,
                isConfig: false,
                isKeyframe: true
            )
        )
        let p2 = CoreDeviceVideoFramePacket(
            sessionGeneration: 2,
            orientation: .landscape90,
            unit: EncodedVideoUnit(
                codec: .hevc,
                framing: .lengthPrefixed4Byte,
                payload: Data([0x00, 0x00, 0x00, 0x02, 0x02, 0xBB]),
                presentationTimestampNanoseconds: 33_333_334,
                isConfig: false,
                isKeyframe: false
            )
        )

        let combined = CoreDeviceVideoStreamDemuxer.encodePacket(p1) + CoreDeviceVideoStreamDemuxer.encodePacket(p2)

        var splitDemuxer = CoreDeviceVideoStreamDemuxer()
        var splitOut: [CoreDeviceVideoFramePacket] = []
        for byte in combined {
            splitOut.append(contentsOf: try splitDemuxer.feed(Data([byte])))
        }
        try splitDemuxer.checkCleanEOF()

        var stickyDemuxer = CoreDeviceVideoStreamDemuxer()
        let stickyOut = try stickyDemuxer.feed(combined)
        try stickyDemuxer.checkCleanEOF()

        #expect(splitOut == [p1, p2])
        #expect(stickyOut == [p1, p2])

        var badMagicDemuxer = CoreDeviceVideoStreamDemuxer()
        #expect(throws: CoreDeviceVideoFramingError.invalidMagic(0xDEADBEEF)) {
            _ = try badMagicDemuxer.feed(Data([0xDE, 0xAD, 0xBE, 0xEF] + Array(repeating: 0, count: 28)))
        }

        var smallLimitDemuxer = CoreDeviceVideoStreamDemuxer(maxPacketBytes: 1024)
        let huge = CoreDeviceVideoFramePacket(
            sessionGeneration: 1,
            orientation: .portrait0,
            unit: EncodedVideoUnit(codec: .hevc, payload: Data(repeating: 1, count: 2048), presentationTimestampNanoseconds: 0)
        )
        #expect(throws: CoreDeviceVideoFramingError.packetTooLarge(size: 2048, limit: 1024)) {
            _ = try smallLimitDemuxer.feed(CoreDeviceVideoStreamDemuxer.encodePacket(huge))
        }
    }

    @Test("CoreDeviceDriver 离线端到端闭环：AF_UNIX 视频解码、同步触控、仅投屏阻断与崩溃恢复")
    func coreDeviceDriverEndToEndWithMockBridge() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-driver-test-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let keyframePayload = try #require(OfflineVideoFixtureHelper.encodeOneH264Keyframe(size: PixelSize(width: 320, height: 640)))
        let secretUDID = "00008120-00AABBCCDDEEFF00"
        let videoClientLock = OSAllocatedUnfairLock<OfflineVideoFixtureHelper.PersistentUnixVideoClient?>(initialState: nil)
        defer { videoClientLock.withLock { $0?.close(); $0 = nil } }

        let backend = MockCoreDeviceProcessBackend { req, reply in
            switch req.method {
            case "connect":
                reply(BridgeResponseMessage(
                    requestID: req.requestID,
                    deviceID: req.deviceID,
                    sessionGeneration: req.sessionGeneration,
                    ok: true,
                    payload: [
                        "productType": "iPhone15,4",
                        "displayServiceAvailable": "true",
                        "indigoHIDAvailable": "true",
                        "indigoConnected": "true",
                        "width": "320",
                        "height": "640",
                        "rsdSessionToken": "rsd-mock-1"
                    ]
                ))
            case "start_video":
                let sockPath = req.parameters["videoSocketPath"] ?? ""
                let framePacket = CoreDeviceVideoFramePacket(
                    sessionGeneration: req.sessionGeneration,
                    orientation: .portrait0,
                    unit: EncodedVideoUnit(
                        codec: .h264,
                        framing: .lengthPrefixed4Byte,
                        payload: keyframePayload,
                        presentationTimestampNanoseconds: 1_000_000,
                        isConfig: false,
                        isKeyframe: true
                    )
                )
                let rawPacket = CoreDeviceVideoStreamDemuxer.encodePacket(framePacket)
                DispatchQueue.global().async {
                    if let client = OfflineVideoFixtureHelper.PersistentUnixVideoClient(path: sockPath) {
                        videoClientLock.withLock { $0 = client }
                        _ = client.send(rawPacket)
                    }
                }
                reply(BridgeResponseMessage(
                    requestID: req.requestID,
                    deviceID: req.deviceID,
                    sessionGeneration: req.sessionGeneration,
                    ok: true,
                    payload: ["streamStarted": "true"]
                ))
            case "stop_video":
                videoClientLock.withLock { $0?.close(); $0 = nil }
                reply(BridgeResponseMessage(
                    requestID: req.requestID,
                    deviceID: req.deviceID,
                    sessionGeneration: req.sessionGeneration,
                    ok: true,
                    payload: ["activeSessionsAfterStop": "0", "rtpPacketsReceived": "12", "accessUnitsSent": "1"]
                ))
            default:
                reply(BridgeResponseMessage(
                    requestID: req.requestID,
                    deviceID: req.deviceID,
                    sessionGeneration: req.sessionGeneration,
                    ok: true
                ))
            }
        }

        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: secretUDID)
        let record = DeviceRecord(platform: .iOS, verifiedIdentity: identity, displayName: "Mock iPhone 15", transport: .usb)

        let driver = CoreDeviceDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            supervisor: supervisor,
            launchOptions: CoreDeviceBridgeLaunchOptions(executablePath: "/usr/bin/mock-bridge", arguments: ["--stdio"]),
            initialScreenLockState: .unlocked
        )

        let connReport = try await driver.start(startVideo: true)
        #expect(connReport.videoStarted == true)
        #expect(connReport.indigoConnected == true)
        #expect(driver.isControlConnected == true)

        // 核验：真实 UDID 绝不出现在命令行参数中（防止 ps aux 泄露）。
        let spec = try #require(backend.launchedSpecs.first)
        #expect(!spec.arguments.joined(separator: " ").contains(secretUDID))

        // 等待 AF_UNIX 视频帧完成 VideoToolbox 硬件解码、元数据同步并完成受护栏启控。
        for _ in 0..<40 {
            if driver.frameSlot.readLatest() != nil
                && driver.session.currentSnapshot.latestFrame != nil
                && driver.session.currentSnapshot.controlState.isReady {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let decodedFrame = try #require(driver.frameSlot.readLatest())
        #expect(decodedFrame.snapshot.sourceSize == PixelSize(width: 320, height: 640))
        #expect(driver.session.currentSnapshot.latestFrame != nil)
        #expect(driver.session.currentSnapshot.controlState.isReady == true)

        // 通过 InputRouter 发送点击，核验同步写入到桥接 stdin。
        let router = InputRouter()
        router.register(session: driver.session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        let tapResult = router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport)
        #expect(tapResult.wasDispatched)

        let handle = try #require(backend.lastHandle)
        let tapRequests = handle.receivedRequests.filter { $0.method == "tap" }
        #expect(tapRequests.count == 1)
        #expect(tapRequests[0].parameters["u"] == "0.500000")
        #expect(tapRequests[0].parameters["v"] == "0.500000")

        // 切换为仅投屏模式后，点击必须在 Swift 分发层被阻断，桥接 stdin 收到 0 条新 tap！
        await driver.setViewOnly(true)
        let blockedTap = router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport)
        if case .rejected(.viewOnlyBlocked) = blockedTap {} else {
            Issue.record("仅投屏应阻断点击，实际得到 \(blockedTap)")
        }
        #expect(handle.receivedRequests.filter { $0.method == "tap" }.count == 1)

        // 停止驱动：释放媒体会话并清空 ProcessSupervisor 账本。
        let stopReport = await driver.stop()
        #expect(stopReport.activeMediaSessionsAfterStop == 0)
        #expect(stopReport.decodedFrames >= 1)
        #expect(await supervisor.runningEntries().isEmpty)
    }

    @Test("PR 3a 安全门禁：CoreDeviceDriver 默认锁屏态 .unknown fail-closed，写入故障按 .deliveryUnknown 永久关闭连接并撤权")
    func coreDeviceDriverDefaultUnknownLockStateAndWriteFailureFailClosed() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-driver-lock-fail-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let keyframePayload = try #require(OfflineVideoFixtureHelper.encodeOneH264Keyframe(size: PixelSize(width: 320, height: 640)))
        let videoClientLock = OSAllocatedUnfairLock<OfflineVideoFixtureHelper.PersistentUnixVideoClient?>(initialState: nil)
        defer { videoClientLock.withLock { $0?.close(); $0 = nil } }
        let backend = MockCoreDeviceProcessBackend { req, reply in
            switch req.method {
            case "connect":
                reply(BridgeResponseMessage(
                    requestID: req.requestID,
                    deviceID: req.deviceID,
                    sessionGeneration: req.sessionGeneration,
                    ok: true,
                    payload: [
                        "productType": "iPhone15,4",
                        "displayServiceAvailable": "true",
                        "indigoHIDAvailable": "true",
                        "indigoConnected": "true",
                        "width": "320",
                        "height": "640",
                        "rsdSessionToken": "rsd-mock-lock"
                    ]
                ))
            case "start_video":
                let sockPath = req.parameters["videoSocketPath"] ?? ""
                let framePacket = CoreDeviceVideoFramePacket(
                    sessionGeneration: req.sessionGeneration,
                    orientation: .portrait0,
                    unit: EncodedVideoUnit(
                        codec: .h264,
                        framing: .lengthPrefixed4Byte,
                        payload: keyframePayload,
                        presentationTimestampNanoseconds: 1_000_000,
                        isConfig: false,
                        isKeyframe: true
                    )
                )
                let rawPacket = CoreDeviceVideoStreamDemuxer.encodePacket(framePacket)
                DispatchQueue.global().async {
                    if let client = OfflineVideoFixtureHelper.PersistentUnixVideoClient(path: sockPath) {
                        videoClientLock.withLock { $0 = client }
                        _ = client.send(rawPacket)
                    }
                }
                reply(BridgeResponseMessage(
                    requestID: req.requestID,
                    deviceID: req.deviceID,
                    sessionGeneration: req.sessionGeneration,
                    ok: true,
                    payload: ["streamStarted": "true"]
                ))
            case "stop_video":
                videoClientLock.withLock { $0?.close(); $0 = nil }
                reply(BridgeResponseMessage(
                    requestID: req.requestID,
                    deviceID: req.deviceID,
                    sessionGeneration: req.sessionGeneration,
                    ok: true
                ))
            default:
                reply(BridgeResponseMessage(
                    requestID: req.requestID,
                    deviceID: req.deviceID,
                    sessionGeneration: req.sessionGeneration,
                    ok: true
                ))
            }
        }

        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "00008120-00LOCKFAIL000001")
        let record = DeviceRecord(platform: .iOS, verifiedIdentity: identity, displayName: "Mock iPhone Lock", transport: .usb)

        // 不传 initialScreenLockState：默认必须为 .unknown（fail-closed）
        let driver = CoreDeviceDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            supervisor: supervisor,
            launchOptions: CoreDeviceBridgeLaunchOptions(executablePath: "/usr/bin/mock-bridge", arguments: ["--stdio"])
        )
        _ = try await driver.start(startVideo: true)
        for _ in 0..<40 {
            if driver.session.currentSnapshot.latestFrame != nil && driver.session.currentSnapshot.controlState.isReady {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.session.currentPermitSnapshot.screenLockState == .defaultUnknown)

        let router = InputRouter()
        router.register(session: driver.session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        let handle = try #require(backend.lastHandle)

        // 1. .unknown 态阻断点击，stdin 收到 0 条 tap
        let unknownTap = router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport)
        #expect(unknownTap == .rejected(.screenLocked(state: .defaultUnknown)))
        #expect(handle.receivedRequests.filter { $0.method == "tap" }.isEmpty)

        // 2. 显式报告 .unlocked 后，点击正常发送 1 条 tap
        driver.session.setScreenLockState(.unlocked)
        #expect(router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport).wasDispatched)
        #expect(handle.receivedRequests.filter { $0.method == "tap" }.count == 1)

        // 3. 模拟桥接 stdin 写入故障：归类为 .deliveryUnknown、连接永久关闭、撤权、进入 .fault；即使进程仍 isRunning，后续点击也必须继续拒绝
        let epochBeforeFail = driver.session.currentPermitSnapshot.connectionEpoch
        handle.setFailNextWriteStdin(true)
        let failedTap = router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport)
        #expect(failedTap.isDeliveryUnknown)
        #expect(driver.isControlConnected == false)
        #expect(driver.session.currentPermitSnapshot.isInputAuthorized == false)
        #expect(driver.session.currentPermitSnapshot.connectionEpoch > epochBeforeFail)
        if case .fault = driver.session.currentPermitSnapshot.controlState {} else {
            Issue.record("写入故障后控制态应进入 .fault，实际：\(driver.session.currentPermitSnapshot.controlState)")
        }
        #expect(!router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport).wasDispatched)
        #expect(handle.receivedRequests.filter { $0.method == "tap" }.count == 1)

        _ = await driver.stop()
    }

    @Test("PR #35 Round 1 回归（P0-4）：AF_UNIX 视频通道意外 EOF 立即中断会话、摘除控制连接并阻断后续触控")
    func pr35Round1CoreDeviceVideoSocketEOFInterruptsSessionAndBlocksTap() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-driver-eof-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let keyframePayload = try #require(OfflineVideoFixtureHelper.encodeOneH264Keyframe(size: PixelSize(width: 320, height: 640)))
        let videoClientLock = OSAllocatedUnfairLock<OfflineVideoFixtureHelper.PersistentUnixVideoClient?>(initialState: nil)
        defer { videoClientLock.withLock { $0?.close(); $0 = nil } }

        let backend = MockCoreDeviceProcessBackend { req, reply in
            switch req.method {
            case "connect":
                reply(BridgeResponseMessage(
                    requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                    payload: [
                        "productType": "iPhone15,4", "displayServiceAvailable": "true",
                        "indigoHIDAvailable": "true", "indigoConnected": "true",
                        "width": "320", "height": "640", "rsdSessionToken": "rsd-eof-1"
                    ]
                ))
            case "start_video":
                let sockPath = req.parameters["videoSocketPath"] ?? ""
                let framePacket = CoreDeviceVideoFramePacket(
                    sessionGeneration: req.sessionGeneration, orientation: .portrait0,
                    unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 1_000_000, isConfig: false, isKeyframe: true)
                )
                let rawPacket = CoreDeviceVideoStreamDemuxer.encodePacket(framePacket)
                DispatchQueue.global().async {
                    if let client = OfflineVideoFixtureHelper.PersistentUnixVideoClient(path: sockPath) {
                        videoClientLock.withLock { $0 = client }
                        _ = client.send(rawPacket)
                    }
                }
                reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true, payload: ["streamStarted": "true"]))
            default:
                reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true))
            }
        }

        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "00008120-00VIDEOEOF00001")
        let record = DeviceRecord(platform: .iOS, verifiedIdentity: identity, displayName: "Mock EOF", transport: .usb)
        let driver = CoreDeviceDriver(
            record: record, identity: identity, isViewOnly: false, supervisor: supervisor,
            launchOptions: CoreDeviceBridgeLaunchOptions(executablePath: "/usr/bin/mock-bridge", arguments: ["--stdio"]),
            initialScreenLockState: .unlocked
        )
        _ = try await driver.start(startVideo: true)
        for _ in 0..<40 {
            if driver.session.currentSnapshot.latestFrame != nil && driver.session.currentSnapshot.controlState.isReady { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let router = InputRouter()
        router.register(session: driver.session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        let handle = try #require(backend.lastHandle)

        // 视频通道打开时点击正常发出
        #expect(router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport).wasDispatched)
        #expect(handle.receivedRequests.filter { $0.method == "tap" }.count == 1)

        // 保持桥接进程运行，仅关闭 AF_UNIX 视频套接字模拟视频断流 EOF
        videoClientLock.withLock { $0?.close(); $0 = nil }
        for _ in 0..<60 {
            if !driver.session.currentSnapshot.videoState.isReady && !driver.isControlConnected { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(driver.session.currentSnapshot.videoState.isReady == false)
        #expect(driver.isControlConnected == false)
        #expect(driver.session.currentPermitSnapshot.isInputAuthorized == false)
        #expect(!router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport).wasDispatched)
        #expect(handle.receivedRequests.filter { $0.method == "tap" }.count == 1)

        _ = await driver.stop()
    }

    @Test("PR #35 Round 1 回归（P1-3）：仅投屏切换保持只读视频连续解码，退出仅投屏未重建 HID 时不得挂载无证明连接，重建核验后等新帧恢复")
    func pr35Round1CoreDeviceViewOnlyTogglePreservesVideoAndRequiresHIDReverify() async throws {
        let keyframePayload = try #require(OfflineVideoFixtureHelper.encodeOneH264Keyframe(size: PixelSize(width: 320, height: 640)))
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))

        // 子场景 A：进入仅投屏后视频仍以旧流代次持续解码不冻屏；退出仅投屏若桥接未重建 HID，绝不挂载控制连接或放行点击
        do {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-driver-vo-nohid-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }
            let videoClientLock = OSAllocatedUnfairLock<OfflineVideoFixtureHelper.PersistentUnixVideoClient?>(initialState: nil)
            defer { videoClientLock.withLock { $0?.close(); $0 = nil } }

            let bridgeGenLock = OSAllocatedUnfairLock<UInt64>(initialState: 1)
            let backend = MockCoreDeviceProcessBackend { req, reply in
                switch req.method {
                case "connect":
                    bridgeGenLock.withLock { $0 = req.sessionGeneration }
                    reply(BridgeResponseMessage(
                        requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                        payload: [
                            "productType": "iPhone15,4", "displayServiceAvailable": "true",
                            "indigoHIDAvailable": "true", "indigoConnected": "true",
                            "width": "320", "height": "640", "rsdSessionToken": "rsd-vo-1"
                        ]
                    ))
                case "start_video":
                    let sockPath = req.parameters["videoSocketPath"] ?? ""
                    let raw = CoreDeviceVideoStreamDemuxer.encodePacket(CoreDeviceVideoFramePacket(
                        sessionGeneration: bridgeGenLock.withLock { $0 }, orientation: .portrait0,
                        unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 1_000_000, isConfig: false, isKeyframe: true)
                    ))
                    DispatchQueue.global().async {
                        if let client = OfflineVideoFixtureHelper.PersistentUnixVideoClient(path: sockPath) {
                            videoClientLock.withLock { $0 = client }
                            _ = client.send(raw)
                        }
                    }
                    reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true, payload: ["streamStarted": "true"]))
                case "set_view_only":
                    // 对齐真实 flyn_iphone_bridge.py：更新桥接侧 session_generation 但模拟未重建 HID
                    bridgeGenLock.withLock { if req.sessionGeneration > $0 { $0 = req.sessionGeneration } }
                    reply(BridgeResponseMessage(
                        requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                        payload: ["viewOnly": req.parameters["viewOnly"] ?? "true", "indigoConnected": "false"]
                    ))
                default:
                    reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true))
                }
            }
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
            let identity = DeviceIdentityToken(verifiedIdentifier: "00008120-00VONOHID0001")
            let record = DeviceRecord(platform: .iOS, verifiedIdentity: identity, displayName: "VO-NoHID", transport: .usb)
            let driver = CoreDeviceDriver(
                record: record, identity: identity, isViewOnly: false, supervisor: supervisor,
                launchOptions: CoreDeviceBridgeLaunchOptions(executablePath: "/usr/bin/mock-bridge", arguments: ["--stdio"]),
                initialScreenLockState: .unlocked
            )
            _ = try await driver.start(startVideo: true)
            for _ in 0..<40 {
                if driver.session.currentSnapshot.latestFrame != nil && driver.session.currentSnapshot.controlState.isReady { break }
                try? await Task.sleep(for: .milliseconds(25))
            }

            await driver.setViewOnly(true)
            let gen2 = await driver.session.currentSessionKey().generation
            #expect(bridgeGenLock.withLock { $0 } == gen2)
            let decodedBefore = driver.decoder.metrics.decodedFrames
            // 桥接按最新代次 gen2 发送视频包，仅投屏只读视频持续解码不冻屏
            let pktDuringVO = CoreDeviceVideoStreamDemuxer.encodePacket(CoreDeviceVideoFramePacket(
                sessionGeneration: gen2, orientation: .portrait0,
                unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 34_000_000, isConfig: false, isKeyframe: true)
            ))
            #expect(videoClientLock.withLock { $0?.send(pktDuringVO) ?? false })
            for _ in 0..<40 {
                if driver.decoder.metrics.decodedFrames > decodedBefore
                    && driver.session.currentSnapshot.videoState.isReady
                    && driver.session.currentSnapshot.latestFrame?.session.generation == gen2 { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            #expect(driver.decoder.metrics.decodedFrames > decodedBefore)
            #expect(driver.session.currentSnapshot.videoState.isReady == true)

            // 退出仅投屏但桥接报告 indigoConnected=false：严禁挂载幽灵控制连接
            await driver.setViewOnly(false)
            #expect(driver.isControlConnected == false)
            #expect(driver.session.currentPermitSnapshot.bindingProof == nil)
            let router = InputRouter()
            router.register(session: driver.session)
            #expect(!router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport).wasDispatched)
            _ = await driver.stop()
        }

        // 子场景 B：桥接重建 HID 并返回新同机令牌后，须等新连接纪元真实新帧到达才恢复控制与授权
        do {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-driver-vo-rehid-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }
            let videoClientLock = OSAllocatedUnfairLock<OfflineVideoFixtureHelper.PersistentUnixVideoClient?>(initialState: nil)
            defer { videoClientLock.withLock { $0?.close(); $0 = nil } }

            let backend = MockCoreDeviceProcessBackend { req, reply in
                switch req.method {
                case "connect":
                    reply(BridgeResponseMessage(
                        requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                        payload: [
                            "productType": "iPhone15,4", "displayServiceAvailable": "true",
                            "indigoHIDAvailable": "true", "indigoConnected": "true",
                            "width": "320", "height": "640", "rsdSessionToken": "rsd-vo-init"
                        ]
                    ))
                case "start_video":
                    let sockPath = req.parameters["videoSocketPath"] ?? ""
                    let raw = CoreDeviceVideoStreamDemuxer.encodePacket(CoreDeviceVideoFramePacket(
                        sessionGeneration: req.sessionGeneration, orientation: .portrait0,
                        unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 1_000_000, isConfig: false, isKeyframe: true)
                    ))
                    DispatchQueue.global().async {
                        if let client = OfflineVideoFixtureHelper.PersistentUnixVideoClient(path: sockPath) {
                            videoClientLock.withLock { $0 = client }
                            _ = client.send(raw)
                        }
                    }
                    reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true, payload: ["streamStarted": "true"]))
                case "set_view_only":
                    let vo = req.parameters["viewOnly"] == "true"
                    reply(BridgeResponseMessage(
                        requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                        payload: vo
                            ? ["viewOnly": "true", "indigoConnected": "false"]
                            : ["viewOnly": "false", "indigoConnected": "true", "rsdSessionToken": "rsd-vo-rebound-2"]
                    ))
                default:
                    reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true))
                }
            }
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
            let identity = DeviceIdentityToken(verifiedIdentifier: "00008120-00VOREHID001")
            let record = DeviceRecord(platform: .iOS, verifiedIdentity: identity, displayName: "VO-ReHID", transport: .usb)
            let driver = CoreDeviceDriver(
                record: record, identity: identity, isViewOnly: false, supervisor: supervisor,
                launchOptions: CoreDeviceBridgeLaunchOptions(executablePath: "/usr/bin/mock-bridge", arguments: ["--stdio"]),
                initialScreenLockState: .unlocked
            )
            _ = try await driver.start(startVideo: true)
            for _ in 0..<40 {
                if driver.session.currentSnapshot.latestFrame != nil && driver.session.currentSnapshot.controlState.isReady { break }
                try? await Task.sleep(for: .milliseconds(25))
            }

            let router = InputRouter()
            router.register(session: driver.session)
            await driver.setViewOnly(true)
            await driver.setViewOnly(false)
            #expect(driver.isControlConnected == true)
            #expect(driver.session.currentPermitSnapshot.bindingProof?.connectionToken == "rsd-vo-rebound-2")
            // 尚未收到新连接纪元的当前代次新帧前，点击必须被拒绝；且重放旧代次 gen=1 视频包严禁满足新帧门禁（Round 2 P0-B）
            #expect(!router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport).wasDispatched)
            let staleGen1Pkt = CoreDeviceVideoStreamDemuxer.encodePacket(CoreDeviceVideoFramePacket(
                sessionGeneration: 1, orientation: .portrait0,
                unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 1_000_000, isConfig: false, isKeyframe: true)
            ))
            #expect(videoClientLock.withLock { $0?.send(staleGen1Pkt) ?? false })
            try? await Task.sleep(for: .milliseconds(100))
            #expect(driver.session.currentPermitSnapshot.isInputAuthorized == false)
            #expect(!router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport).wasDispatched)

            // 推入第 2 代真实新帧后，控制与授权自动恢复且点击成功发送
            let gen2 = await driver.session.currentSessionKey().generation
            let postResumePkt = CoreDeviceVideoStreamDemuxer.encodePacket(CoreDeviceVideoFramePacket(
                sessionGeneration: gen2, orientation: .portrait0,
                unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 67_000_000, isConfig: false, isKeyframe: true)
            ))
            #expect(videoClientLock.withLock { $0?.send(postResumePkt) ?? false })
            for _ in 0..<40 {
                let permit = driver.session.currentPermitSnapshot
                if permit.controlState.isReady && permit.isInputAuthorized { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            #expect(router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport).wasDispatched)
            let handle = try #require(backend.lastHandle)
            #expect(handle.receivedRequests.filter { $0.method == "tap" }.count == 1)
            _ = await driver.stop()
        }

        // 子场景 C（Round 2 P0-A）：仅投屏期间或退出仅投屏 RPC 在途期间发生外部撤权，返回成功 + 新帧严禁恢复授权
        for revokeDuringInFlightRPC in [false, true] {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-driver-r2-p0a-\(revokeDuringInFlightRPC)-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }
            let videoClientLock = OSAllocatedUnfairLock<OfflineVideoFixtureHelper.PersistentUnixVideoClient?>(initialState: nil)
            defer { videoClientLock.withLock { $0?.close(); $0 = nil } }
            let rpcEntered = DispatchSemaphore(value: 0)
            let releaseRPC = DispatchSemaphore(value: 0)
            defer { rpcEntered.signal(); releaseRPC.signal() }

            let backend = MockCoreDeviceProcessBackend { req, reply in
                switch req.method {
                case "connect":
                    reply(BridgeResponseMessage(
                        requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                        payload: [
                            "productType": "iPhone15,4", "displayServiceAvailable": "true",
                            "indigoHIDAvailable": "true", "indigoConnected": "true",
                            "width": "320", "height": "640", "rsdSessionToken": "rsd-p0a-init"
                        ]
                    ))
                case "start_video":
                    let sockPath = req.parameters["videoSocketPath"] ?? ""
                    let raw = CoreDeviceVideoStreamDemuxer.encodePacket(CoreDeviceVideoFramePacket(
                        sessionGeneration: req.sessionGeneration, orientation: .portrait0,
                        unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 1_000_000, isConfig: false, isKeyframe: true)
                    ))
                    DispatchQueue.global().async {
                        if let client = OfflineVideoFixtureHelper.PersistentUnixVideoClient(path: sockPath) {
                            videoClientLock.withLock { $0 = client }
                            _ = client.send(raw)
                        }
                    }
                    reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true, payload: ["streamStarted": "true"]))
                case "set_view_only":
                    let vo = req.parameters["viewOnly"] == "true"
                    if !vo && revokeDuringInFlightRPC {
                        DispatchQueue.global().async {
                            rpcEntered.signal()
                            _ = releaseRPC.wait(timeout: .now() + 5)
                            reply(BridgeResponseMessage(
                                requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                                payload: ["viewOnly": "false", "indigoConnected": "true", "rsdSessionToken": "rsd-p0a-late"]
                            ))
                        }
                    } else {
                        reply(BridgeResponseMessage(
                            requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                            payload: vo
                                ? ["viewOnly": "true", "indigoConnected": "false"]
                                : ["viewOnly": "false", "indigoConnected": "true", "rsdSessionToken": "rsd-p0a-rebound"]
                        ))
                    }
                default:
                    reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true))
                }
            }

            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
            let identity = DeviceIdentityToken(verifiedIdentifier: "00008120-00P0AREVOKE\(revokeDuringInFlightRPC ? "1" : "0")")
            let record = DeviceRecord(platform: .iOS, verifiedIdentity: identity, displayName: "P0A-iOS", transport: .usb)
            let driver = CoreDeviceDriver(
                record: record, identity: identity, isViewOnly: false, supervisor: supervisor,
                launchOptions: CoreDeviceBridgeLaunchOptions(executablePath: "/usr/bin/mock-bridge", arguments: ["--stdio"]),
                initialScreenLockState: .unlocked
            )
            _ = try await driver.start(startVideo: true)
            for _ in 0..<40 {
                if driver.session.currentSnapshot.latestFrame != nil && driver.session.currentSnapshot.controlState.isReady { break }
                try? await Task.sleep(for: .milliseconds(25))
            }

            await driver.setViewOnly(true)
            let gen2 = await driver.session.currentSessionKey().generation
            if revokeDuringInFlightRPC {
                let exitTask = Task { await driver.setViewOnly(false) }
                await withCheckedContinuation { cont in
                    DispatchQueue.global(qos: .userInitiated).async {
                        _ = rpcEntered.wait(timeout: .now() + 5)
                        cont.resume()
                    }
                }
                _ = await driver.session.revokeInputAuthorization()
                releaseRPC.signal()
                await exitTask.value
            } else {
                _ = await driver.session.revokeInputAuthorization()
                await driver.setViewOnly(false)
            }

            let freshGen2Pkt = CoreDeviceVideoStreamDemuxer.encodePacket(CoreDeviceVideoFramePacket(
                sessionGeneration: gen2, orientation: .portrait0,
                unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 80_000_000, isConfig: false, isKeyframe: true)
            ))
            #expect(videoClientLock.withLock { $0?.send(freshGen2Pkt) ?? false })
            try? await Task.sleep(for: .milliseconds(100))

            let router = InputRouter()
            router.register(session: driver.session)
            #expect(driver.isControlConnected == false)
            #expect(driver.session.currentPermitSnapshot.isInputAuthorized == false)
            #expect(!router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport).wasDispatched)
            let handle = try #require(backend.lastHandle)
            #expect(handle.receivedRequests.filter { $0.method == "tap" }.isEmpty)
            _ = await driver.stop()
        }
    }

    @Test("PR 3b 回归（原 PR #35 Round 3 P1）：重复 setViewOnly(true) 保持幂等可恢复，但期间若夹杂外部撤权仍必阻断")
    func duplicateSetViewOnlyTrueIsIdempotentWhileExternalRevokeStillBlocks() async throws {
        let keyframePayload = try #require(OfflineVideoFixtureHelper.encodeOneH264Keyframe(
            size: PixelSize(width: 320, height: 640)
        ))
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))

        for revokeBetweenDuplicates in [false, true] {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-dup-vo-ios-\(revokeBetweenDuplicates)-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

            let videoClientLock = OSAllocatedUnfairLock<OfflineVideoFixtureHelper.PersistentUnixVideoClient?>(initialState: nil)
            defer { videoClientLock.withLock { $0?.close(); $0 = nil } }

            let backend = MockCoreDeviceProcessBackend { req, reply in
                switch req.method {
                case "connect":
                    reply(BridgeResponseMessage(
                        requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                        payload: [
                            "connected": "true", "productType": "iPhone16,1", "osVersion": "18.4",
                            "displayServiceAvailable": "true", "indigoHIDAvailable": "true", "indigoConnected": "true",
                            "width": "320", "height": "640", "rsdSessionToken": "rsd-dup-vo-1"
                        ]
                    ))
                case "start_video":
                    let sockPath = req.parameters["videoSocketPath"] ?? ""
                    let raw = CoreDeviceVideoStreamDemuxer.encodePacket(CoreDeviceVideoFramePacket(
                        sessionGeneration: req.sessionGeneration, orientation: .portrait0,
                        unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 10_000_000, isConfig: false, isKeyframe: true)
                    ))
                    DispatchQueue.global().async {
                        if let client = OfflineVideoFixtureHelper.PersistentUnixVideoClient(path: sockPath) {
                            videoClientLock.withLock { $0 = client }
                            _ = client.send(raw)
                        }
                    }
                    reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true, payload: ["streamStarted": "true"]))
                case "set_view_only":
                    let vo = req.parameters["viewOnly"] == "true"
                    reply(BridgeResponseMessage(
                        requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                        payload: vo
                            ? ["viewOnly": "true", "indigoConnected": "false"]
                            : ["viewOnly": "false", "indigoConnected": "true", "rsdSessionToken": "rsd-dup-vo-2"]
                    ))
                default:
                    reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true))
                }
            }

            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
            let identity = DeviceIdentityToken(verifiedIdentifier: "00008120-00DUPVO\(revokeBetweenDuplicates ? "1" : "0")")
            let record = DeviceRecord(platform: .iOS, verifiedIdentity: identity, displayName: "DupVO-iOS", transport: .usb)
            let driver = CoreDeviceDriver(
                record: record, identity: identity, isViewOnly: false, supervisor: supervisor,
                launchOptions: CoreDeviceBridgeLaunchOptions(executablePath: "/usr/bin/mock-bridge", arguments: ["--stdio"]),
                initialScreenLockState: .unlocked
            )
            _ = try await driver.start(startVideo: true)
            for _ in 0..<40 {
                if driver.session.currentSnapshot.latestFrame != nil && driver.session.currentSnapshot.controlState.isReady { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            #expect(driver.session.currentPermitSnapshot.isInputAuthorized == true)

            // 第一次进入仅投屏
            await driver.setViewOnly(true)
            let genAfterFirst = driver.session.currentPermitSnapshot.session.generation
            let authAfterFirst = driver.session.currentPermitSnapshot.authorizationSequence

            if revokeBetweenDuplicates {
                _ = await driver.session.revokeInputAuthorization()
            }

            // 重复调用 setViewOnly(true)：必须保持幂等（不重复推进代次，也不误伤合法暂停资格）
            await driver.setViewOnly(true)
            #expect(driver.session.currentPermitSnapshot.session.generation == genAfterFirst)
            if !revokeBetweenDuplicates {
                #expect(driver.session.currentPermitSnapshot.authorizationSequence == authAfterFirst)
            }

            // 退出仅投屏并送入对应新代次关键帧
            await driver.setViewOnly(false)
            let activeGen = driver.session.currentPermitSnapshot.session.generation
            let freshPkt = CoreDeviceVideoStreamDemuxer.encodePacket(CoreDeviceVideoFramePacket(
                sessionGeneration: activeGen, orientation: .portrait0,
                unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 90_000_000, isConfig: false, isKeyframe: true)
            ))
            #expect(videoClientLock.withLock { $0?.send(freshPkt) ?? false })
            for _ in 0..<40 {
                if !revokeBetweenDuplicates && driver.session.currentPermitSnapshot.isInputAuthorized { break }
                try? await Task.sleep(for: .milliseconds(25))
            }

            let router = InputRouter()
            router.register(session: driver.session)
            let tapRes = router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport)
            let handle = try #require(backend.lastHandle)
            let tapCalls = handle.receivedRequests.filter { $0.method == "tap" }
            if revokeBetweenDuplicates {
                #expect(driver.session.currentPermitSnapshot.isInputAuthorized == false)
                #expect(!tapRes.wasDispatched)
                #expect(tapCalls.isEmpty)
            } else {
                #expect(driver.session.currentPermitSnapshot.isInputAuthorized == true)
                #expect(tapRes.wasDispatched)
                #expect(tapCalls.count == 1)
            }
            _ = await driver.stop()
        }
    }

    @Test("PR 3b 回归（原 PR #35 Round 3 P0-1）：Python 桥严禁将跨代次 HEVC 分片或残缺 AU 重新标为新代次输出")
    func pythonBridgeDropsCrossGenerationHEVCFragmentsAndStraddlingAUs() throws {
        let scriptURL = try #require(CoreDeviceDiscovery.bundledBridgeScriptURL())
        let pyScript = """
import asyncio, contextlib, importlib.util, socket, struct, sys, types

bridge_path = sys.argv[1]
pkgs = [
    "pymobiledevice3",
    "pymobiledevice3.remote",
    "pymobiledevice3.remote.core_device",
    "pymobiledevice3.remote.core_device.device_info",
    "pymobiledevice3.remote.core_device.display_service",
    "pymobiledevice3.remote.core_device.hid_service",
    "pymobiledevice3.remote.core_device.rtp",
    "pymobiledevice3.remote.core_device.screen_stream",
    "pymobiledevice3.remote.native_tunnel",
]
for name in pkgs:
    m = types.ModuleType(name)
    m.__path__ = []
    if name == "pymobiledevice3":
        m.__version__ = "offline-stub"
    sys.modules[name] = m

class DummyService:
    SERVICE_NAME = "dummy"

sys.modules["pymobiledevice3.remote.core_device.device_info"].DeviceInfoService = DummyService
sys.modules["pymobiledevice3.remote.core_device.display_service"].DisplayService = DummyService
hid = sys.modules["pymobiledevice3.remote.core_device.hid_service"]
hid.DIGITIZER_EVENT_END = 0
hid.DIGITIZER_EVENT_POSITION = 1
hid.DIGITIZER_EVENT_START = 2
hid.HID_BUTTON_STATE_DOWN = 1
hid.HID_BUTTON_STATE_UP = 0
hid.IndigoHIDService = DummyService

rtp = sys.modules["pymobiledevice3.remote.core_device.rtp"]
def rtp_payload(data: bytes):
    if len(data) < 12:
        return None
    pt = data[1] & 0x7F
    if 64 <= pt <= 95:
        return None
    cc = data[0] & 0x0F
    off = 12 + cc * 4
    return data[off:] if off <= len(data) else None
rtp.rtp_payload = rtp_payload
rtp.extend_sequence = lambda high, seq: seq
rtp.rtcp_pli = lambda a, b: b""
rtp.rtcp_receiver_report = lambda *a, **k: b""
rtp.rtcp_sdes = lambda *a, **k: b""

ss = sys.modules["pymobiledevice3.remote.core_device.screen_stream"]
def depacketize_hevc(payload: bytes, fu_buffer: bytearray, nals: list):
    if len(payload) < 2:
        return
    nt = (payload[0] >> 1) & 0x3F
    if nt == 49:
        if len(payload) < 3:
            return
        fh = payload[2]
        s = (fh & 0x80) != 0
        e = (fh & 0x40) != 0
        inner_nt = fh & 0x3F
        if s:
            fu_buffer.clear()
            h0 = (payload[0] & 0x81) | (inner_nt << 1)
            fu_buffer.extend([h0, payload[1]])
            fu_buffer.extend(payload[3:])
        else:
            if not fu_buffer:
                return
            fu_buffer.extend(payload[3:])
        if e and fu_buffer:
            nals.append(bytes(fu_buffer))
            fu_buffer.clear()
    else:
        nals.append(payload)
ss.depacketize_hevc = depacketize_hevc
ss.open_media_receiver = lambda *a, **k: None
sys.modules["pymobiledevice3.remote.native_tunnel"].NativeRemotedTunnel = DummyService

spec = importlib.util.spec_from_file_location("flyn_iphone_bridge", bridge_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

def make_rtp(seq: int, rtp_ts: int, marker: bool, payload: bytes, ssrc: int = 0x11223344) -> bytes:
    return struct.pack(">BBHII", 0x80, (0x80 if marker else 0x00) | 96, seq & 0xFFFF, rtp_ts & 0xFFFFFFFF, ssrc) + payload

def hevc_nal(nal_type: int, body: bytes) -> bytes:
    return bytes([(nal_type & 0x3F) << 1, 0x01]) + body

def make_fu(nal_type: int, start: bool, end: bool, frag: bytes) -> bytes:
    return bytes([(49 << 1), 0x01, (0x80 if start else 0) | (0x40 if end else 0) | (nal_type & 0x3F)]) + frag

class ScriptedTransport:
    def __init__(self, steps):
        self._steps = list(steps)
        self._idx = 0
    async def recv(self, size: int) -> bytes:
        while self._idx < len(self._steps):
            item = self._steps[self._idx]
            self._idx += 1
            if callable(item):
                item()
                continue
            return item
        await asyncio.sleep(5)
        return b""
    async def sendto(self, data: bytes, ip: str, port: int) -> None:
        pass

async def main():
    bridge = mod.FlynCoreDeviceBridge()
    bridge.video_active = True
    bridge.video_stream_id = 1
    bridge.session_generation = 1
    bridge.remote_ssrc = 0x11223344
    s_bridge, s_reader = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    s_bridge.setblocking(False)
    s_reader.setblocking(False)
    bridge.video_unix_sock = s_bridge

    vps = hevc_nal(32, b"\\xaa\\x01")
    sps = hevc_nal(33, b"\\xbb\\x02")
    pps = hevc_nal(34, b"\\xcc\\x03")

    def bump2(): bridge.session_generation = 2
    def bump3(): bridge.session_generation = 3
    def stop(): bridge.video_active = False

    steps = [
        make_rtp(1, 1000, False, vps),
        make_rtp(2, 1000, False, sps),
        make_rtp(3, 1000, False, pps),
        make_rtp(4, 1000, True, hevc_nal(19, b"\\x11\\x22\\x33\\x44")),
        # Cross-gen FU split (gen 1 -> gen 2): must drop completely
        make_rtp(5, 2000, False, vps),
        make_rtp(6, 2000, False, sps),
        make_rtp(7, 2000, False, pps),
        make_rtp(8, 2000, False, make_fu(19, True, False, b"\\x01\\x02\\x03\\x04\\x05\\x06")),
        bump2,
        make_rtp(9, 2000, True, make_fu(19, False, True, b"\\x07\\x08\\x09\\x0a")),
        # Clean complete gen-2 IDR: must emit gen=2
        make_rtp(10, 3000, True, hevc_nal(19, b"\\xde\\xad\\xbe\\xef\\x11\\x22")),
        # Cross-gen standalone NAL split (gen 2 -> gen 3): must drop completely
        make_rtp(11, 4000, False, vps),
        make_rtp(12, 4000, False, sps),
        bump3,
        make_rtp(13, 4000, True, hevc_nal(19, b"\\xfe\\xed\\xfa\\xce")),
        # Clean complete gen-3 IDR: must emit gen=3
        make_rtp(14, 5000, True, hevc_nal(19, b"\\x99\\x88\\x77\\x66")),
        stop,
        make_rtp(15, 6000, True, hevc_nal(19, b"\\x00\\x00")),
    ]
    await bridge._video_recv_loop(ScriptedTransport(steps), stream_id=1)
    s_bridge.close()
    raw = bytearray()
    while True:
        try:
            c = s_reader.recv(65536)
            if not c: break
            raw.extend(c)
        except BlockingIOError:
            break
    s_reader.close()

    gens, pts_list = [], []
    pos = 0
    while pos + 32 <= len(raw):
        magic, gen, pts, flags, orient, plen = struct.unpack(">IQQIiI", raw[pos:pos+32])
        assert magic == mod.FLNV_MAGIC
        gens.append(gen)
        pts_list.append(pts)
        pos += 32 + plen
    assert pos == len(raw)
    assert gens == [1, 2, 3], f"unexpected gens={gens}"
    assert int((2000 * 1_000_000_000) // 24_000) not in pts_list
    assert int((4000 * 1_000_000_000) // 24_000) not in pts_list
    assert bridge.aus_sent == 3

    # PR #36 P0-1：真实 UDP 回环套接字在换代前已入队的完整旧代次关键帧，经 set_view_only 换代后必被排空丢弃（0 输出），
    # 随后新代次完整帧（严格递增 RTP 时间戳）可无误输出。
    bridge_q = mod.FlynCoreDeviceBridge()
    bridge_q.video_active = True
    bridge_q.video_stream_id = 1
    bridge_q.session_generation = 1
    bridge_q.remote_ssrc = 0x11223344
    tx_q, rx_q = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    tx_q.setblocking(False)
    rx_q.setblocking(False)
    bridge_q.video_unix_sock = tx_q
    udp_q = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp_q.bind(("127.0.0.1", 0))
    udp_q.setblocking(False)
    src_q = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    recv_task_q = asyncio.create_task(bridge_q._video_recv_loop(types.SimpleNamespace(_sock=udp_q), stream_id=1))
    await asyncio.sleep(0)
    src_q.sendto(make_rtp(1, 2160, False, vps), udp_q.getsockname())
    src_q.sendto(make_rtp(2, 2160, False, sps), udp_q.getsockname())
    src_q.sendto(make_rtp(3, 2160, False, pps), udp_q.getsockname())
    src_q.sendto(make_rtp(4, 2160, True, hevc_nal(19, b"\\xaa\\xbb\\xcc\\xdd")), udp_q.getsockname())
    assert len(udp_q.recv(65535, socket.MSG_PEEK)) > 0
    await bridge_q.handle_request('{"version":1,"requestID":"q1","deviceID":"d","sessionGeneration":2,"method":"set_view_only","parameters":{"viewOnly":"true"}}')
    await asyncio.sleep(0.05)
    assert bridge_q.aus_sent == 0, f"queued pre-bump frame must not emit, aus_sent={bridge_q.aus_sent}"
    # 随后到达的新代次完整关键帧必须正常放行并标为 gen=2。
    src_q.sendto(make_rtp(5, 3000, False, vps), udp_q.getsockname())
    src_q.sendto(make_rtp(6, 3000, False, sps), udp_q.getsockname())
    src_q.sendto(make_rtp(7, 3000, False, pps), udp_q.getsockname())
    src_q.sendto(make_rtp(8, 3000, True, hevc_nal(19, b"\\x11\\x22\\x33\\x44")), udp_q.getsockname())
    hdr_q = await asyncio.wait_for(asyncio.get_running_loop().sock_recv(rx_q, 65535), 1.0)
    recv_task_q.cancel()
    with contextlib.suppress(asyncio.CancelledError):
        await recv_task_q
    tx_q.close(); rx_q.close(); udp_q.close(); src_q.close()
    magic_q, gen_q, pts_q, _, _, plen_q = struct.unpack(">IQQIiI", hdr_q[:32])
    assert magic_q == mod.FLNV_MAGIC and gen_q == 2
    assert pts_q == int((3000 * 1_000_000_000) // 24_000)
    assert bridge_q.aus_sent == 1

    # PR #36 P0-2：丢包后无条件更新损坏 AU 时间戳，且未闭合 AU 严禁污染 cached_vps/sps/pps；换代后同时间戳 IDR 必须整帧丢弃。
    bridge_g = mod.FlynCoreDeviceBridge()
    bridge_g.video_active = True
    bridge_g.video_stream_id = 1
    bridge_g.session_generation = 1
    bridge_g.remote_ssrc = 0x11223344
    tx_g, rx_g = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    tx_g.setblocking(False)
    rx_g.setblocking(False)
    bridge_g.video_unix_sock = tx_g
    udp_g = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp_g.bind(("127.0.0.1", 0))
    udp_g.setblocking(False)
    src_g = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    recv_task_g = asyncio.create_task(bridge_g._video_recv_loop(types.SimpleNamespace(_sock=udp_g), stream_id=1))
    await asyncio.sleep(0)
    src_g.sendto(make_rtp(1, 1200, False, vps), udp_g.getsockname())
    src_g.sendto(make_rtp(2, 1200, False, sps), udp_g.getsockname())
    src_g.sendto(make_rtp(3, 1200, False, pps), udp_g.getsockname())
    # 丢弃 seq 4、5，送入时间戳 2160 的 SEI（seq=6）
    src_g.sendto(make_rtp(6, 2160, False, hevc_nal(39, b"\\x01\\x02")), udp_g.getsockname())
    while bridge_g.rtp_packets_received < 4:
        await asyncio.sleep(0.002)
    assert bridge_g.cached_vps is None and bridge_g.cached_sps is None and bridge_g.cached_pps is None
    await bridge_g.handle_request('{"version":1,"requestID":"g1","deviceID":"d","sessionGeneration":2,"method":"set_view_only","parameters":{"viewOnly":"true"}}')
    # 补齐旧时间戳 2160 的 IDR 分片（marker=True）：必须 0 输出且缓存仍为空。
    src_g.sendto(make_rtp(7, 2160, False, make_fu(19, True, False, b"\\x01\\x02\\x03")), udp_g.getsockname())
    src_g.sendto(make_rtp(8, 2160, True, make_fu(19, False, True, b"\\x04\\x05\\x06")), udp_g.getsockname())
    while bridge_g.rtp_packets_received < 6:
        await asyncio.sleep(0.002)
    await asyncio.sleep(0.05)
    recv_task_g.cancel()
    with contextlib.suppress(asyncio.CancelledError):
        await recv_task_g
    tx_g.close()
    leaked = b""
    try:
        leaked = rx_g.recv(65535)
    except BlockingIOError:
        pass
    rx_g.close(); udp_g.close(); src_g.close()
    assert leaked == b"", f"corrupt cross-gen AU must emit 0 bytes, got {len(leaked)}"
    assert bridge_g.aus_sent == 0
    assert bridge_g.cached_vps is None and bridge_g.cached_sps is None and bridge_g.cached_pps is None

    # PR #36 Round 2 P0-1：8 MiB 接收缓冲区预排入 4,200 个旧代次包（超过 4,096）后触发换代屏障，
    # 必须完整排空且 0 旧帧泄漏，随后新代次完整帧可正常输出为 gen=2。
    bridge_ov = mod.FlynCoreDeviceBridge()
    bridge_ov.video_active = True
    bridge_ov.video_stream_id = 1
    bridge_ov.session_generation = 1
    bridge_ov.remote_ssrc = 0x11223344
    tx_ov, rx_ov = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    tx_ov.setblocking(False)
    rx_ov.setblocking(False)
    bridge_ov.video_unix_sock = tx_ov
    udp_ov = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    for rcvbuf in (8 * 1024 * 1024, 4 * 1024 * 1024, 2 * 1024 * 1024):
        try:
            udp_ov.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
            break
        except OSError:
            continue
    udp_ov.bind(("127.0.0.1", 0))
    udp_ov.setblocking(False)
    src_ov = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    recv_task_ov = asyncio.create_task(bridge_ov._video_recv_loop(types.SimpleNamespace(_sock=udp_ov), stream_id=1))
    await asyncio.sleep(0)
    ov_seq = 0
    for fidx in range(210):
        ts = 1000 + fidx * 400
        for pidx in range(19):
            ov_seq += 1
            src_ov.sendto(make_rtp(ov_seq, ts, False, vps if pidx == 0 else (sps if pidx == 1 else pps)), udp_ov.getsockname())
        ov_seq += 1
        src_ov.sendto(make_rtp(ov_seq, ts, True, hevc_nal(19, b"\\xaa\\xbb\\xcc\\xdd")), udp_ov.getsockname())
    assert ov_seq == 4200
    peek_ov = udp_ov.recv(65535, socket.MSG_PEEK)
    assert int.from_bytes(peek_ov[2:4], "big") == 1
    await bridge_ov.handle_request('{"version":1,"requestID":"ov1","deviceID":"d","sessionGeneration":2,"method":"set_view_only","parameters":{"viewOnly":"true"}}')
    await asyncio.sleep(0.05)
    assert bridge_ov.aus_sent == 0, f"4200 queued old packets must emit 0 AUs, got {bridge_ov.aus_sent}"
    # 验证内核队列已彻底排空
    still_queued = False
    try:
        udp_ov.recv(65535, socket.MSG_PEEK)
        still_queued = True
    except BlockingIOError:
        pass
    assert not still_queued, "UDP receive queue must be fully drained after barrier"
    # 送入严格递增时间戳的新 gen=2 完整关键帧必须正常输出。
    fresh_ts_ov = 1000 + 210 * 400 + 400
    ov_seq += 1; src_ov.sendto(make_rtp(ov_seq, fresh_ts_ov, False, vps), udp_ov.getsockname())
    ov_seq += 1; src_ov.sendto(make_rtp(ov_seq, fresh_ts_ov, False, sps), udp_ov.getsockname())
    ov_seq += 1; src_ov.sendto(make_rtp(ov_seq, fresh_ts_ov, False, pps), udp_ov.getsockname())
    ov_seq += 1; src_ov.sendto(make_rtp(ov_seq, fresh_ts_ov, True, hevc_nal(19, b"\\x12\\x34\\x56\\x78")), udp_ov.getsockname())
    hdr_ov = await asyncio.wait_for(asyncio.get_running_loop().sock_recv(rx_ov, 65535), 1.0)
    recv_task_ov.cancel()
    with contextlib.suppress(asyncio.CancelledError):
        await recv_task_ov
    tx_ov.close(); rx_ov.close(); udp_ov.close(); src_ov.close()
    magic_ov, gen_ov, pts_ov, _, _, _ = struct.unpack(">IQQIiI", hdr_ov[:32])
    assert magic_ov == mod.FLNV_MAGIC and gen_ov == 2
    assert pts_ov == int((fresh_ts_ov * 1_000_000_000) // 24_000)
    assert bridge_ov.aus_sent == 1

    # PR #36 Round 2 P0-1（触及同步排空上限的 fail-closed 续排分支）：
    # 令单次同步排空上限低于预排入包数，验证 _video_barrier_drain_pending=True 并在排空完毕前 0 泄漏，随后新帧正常通过。
    bridge_cap = mod.FlynCoreDeviceBridge()
    bridge_cap.video_active = True
    bridge_cap.video_stream_id = 1
    bridge_cap.session_generation = 1
    bridge_cap.remote_ssrc = 0x11223344
    bridge_cap._video_barrier_sync_drain_limit = 64
    tx_c, rx_c = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    tx_c.setblocking(False)
    rx_c.setblocking(False)
    bridge_cap.video_unix_sock = tx_c
    udp_c = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp_c.bind(("127.0.0.1", 0))
    udp_c.setblocking(False)
    src_c = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    recv_task_c = asyncio.create_task(bridge_cap._video_recv_loop(types.SimpleNamespace(_sock=udp_c), stream_id=1))
    await asyncio.sleep(0)
    c_seq = 0
    for fidx in range(200):
        ts = 1000 + fidx * 400
        # 单包完整关键帧（marker=True），故意测试第 65 包（紧接同步排空上限 64 之后）绝不会从 awaiting 唤醒旁路泄漏。
        c_seq += 1
        src_c.sendto(make_rtp(c_seq, ts, True, hevc_nal(19, b"\\xaa\\xbb")), udp_c.getsockname())
    assert c_seq == 200
    await bridge_cap.handle_request('{"version":1,"requestID":"c1","deviceID":"d","sessionGeneration":2,"method":"set_view_only","parameters":{"viewOnly":"true"}}')
    assert bridge_cap._video_barrier_drain_pending is True
    await asyncio.sleep(0.05)
    assert bridge_cap._video_barrier_drain_pending is False
    assert bridge_cap.aus_sent == 0
    fresh_ts_c = 1000 + 200 * 400 + 400
    c_seq += 1; src_c.sendto(make_rtp(c_seq, fresh_ts_c, False, vps), udp_c.getsockname())
    c_seq += 1; src_c.sendto(make_rtp(c_seq, fresh_ts_c, False, sps), udp_c.getsockname())
    c_seq += 1; src_c.sendto(make_rtp(c_seq, fresh_ts_c, False, pps), udp_c.getsockname())
    c_seq += 1; src_c.sendto(make_rtp(c_seq, fresh_ts_c, True, hevc_nal(19, b"\\xde\\xad")), udp_c.getsockname())
    hdr_c = await asyncio.wait_for(asyncio.get_running_loop().sock_recv(rx_c, 65535), 1.0)
    recv_task_c.cancel()
    with contextlib.suppress(asyncio.CancelledError):
        await recv_task_c
    tx_c.close(); rx_c.close(); udp_c.close(); src_c.close()
    magic_c, gen_c, pts_c, _, _, _ = struct.unpack(">IQQIiI", hdr_c[:32])
    assert magic_c == mod.FLNV_MAGIC and gen_c == 2
    assert pts_c == int((fresh_ts_c * 1_000_000_000) // 24_000)
    assert bridge_cap.aus_sent == 1

    # PR #36 Round 2 P1：首次屏障排空到序号 21，随后正常推流推进序号至 33,700（跨越 16 位半程 0x8000），
    # 触发第二次屏障（空队列）后，后续 4 个完整新代次关键帧必须全部正常输出、绝不冻屏。
    bridge_w = mod.FlynCoreDeviceBridge()
    bridge_w.video_active = True
    bridge_w.video_stream_id = 1
    bridge_w.session_generation = 1
    bridge_w.remote_ssrc = 0x11223344
    tx_w, rx_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    tx_w.setblocking(False)
    rx_w.setblocking(False)
    bridge_w.video_unix_sock = tx_w
    udp_w = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp_w.bind(("127.0.0.1", 0))
    udp_w.setblocking(False)
    src_w = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    recv_task_w = asyncio.create_task(bridge_w._video_recv_loop(types.SimpleNamespace(_sock=udp_w), stream_id=1))
    await asyncio.sleep(0)
    # 屏障 1 排空 seq 1..21
    for s in range(1, 22):
        src_w.sendto(make_rtp(s, 1000, s == 21, hevc_nal(19, b"\\x01\\x02")), udp_w.getsockname())
    await bridge_w.handle_request('{"version":1,"requestID":"w1","deviceID":"d","sessionGeneration":2,"method":"set_view_only","parameters":{"viewOnly":"true"}}')
    assert bridge_w.aus_sent == 0
    # 正常推进至 seq=33,700（采用轻量化单包 AU 推进序列号超过 0x8000），同步排空 unix 读取端防背压
    w_seq = 21
    w_ts = 2000
    for batch in range(337):
        for _ in range(100):
            w_seq += 1
            w_ts += 10
            src_w.sendto(make_rtp(w_seq, w_ts, True, hevc_nal(19, b"\\x55\\x66")), udp_w.getsockname())
        batch_deadline = asyncio.get_running_loop().time() + 5.0
        while bridge_w.rtp_packets_received < w_seq:
            assert asyncio.get_running_loop().time() < batch_deadline, (
                f"timed out waiting for batch {batch}: received={bridge_w.rtp_packets_received}, expected={w_seq}"
            )
            await asyncio.sleep(0.001)
            while True:
                try:
                    if not rx_w.recv(65536): break
                except BlockingIOError:
                    break
    while True:
        try:
            if not rx_w.recv(65536): break
        except BlockingIOError:
            break
    assert w_seq == 33721
    # 屏障 2（空队列推进至 gen=3）
    await bridge_w.handle_request('{"version":1,"requestID":"w2","deviceID":"d","sessionGeneration":3,"method":"set_view_only","parameters":{"viewOnly":"true"}}')
    aus_before_post = bridge_w.aus_sent
    for k in range(4):
        w_ts += 400
        w_seq += 1; src_w.sendto(make_rtp(w_seq, w_ts, False, vps), udp_w.getsockname())
        w_seq += 1; src_w.sendto(make_rtp(w_seq, w_ts, False, sps), udp_w.getsockname())
        w_seq += 1; src_w.sendto(make_rtp(w_seq, w_ts, False, pps), udp_w.getsockname())
        w_seq += 1; src_w.sendto(make_rtp(w_seq, w_ts, True, hevc_nal(19, b"\\x77\\x88\\x99\\xaa")), udp_w.getsockname())
    deadline = asyncio.get_running_loop().time() + 2.0
    while bridge_w.aus_sent < aus_before_post + 4 and asyncio.get_running_loop().time() < deadline:
        await asyncio.sleep(0.005)
    recv_task_w.cancel()
    with contextlib.suppress(asyncio.CancelledError):
        await recv_task_w
    tx_w.close(); rx_w.close(); udp_w.close(); src_w.close()
    assert bridge_w.aus_sent == aus_before_post + 4, f"expected 4 post-wraparound AUs, got {bridge_w.aus_sent - aus_before_post}"

asyncio.run(main())
"""
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", "-B", "-c", pyScript, scriptURL.path]
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        try proc.run()
        proc.waitUntilExit()
        let errText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0, "Python 桥跨代 HEVC 分片回归失败：\(errText)")
    }

    @Test("PR #36 Round 1 回归（P1-1）：退出仅投屏 RPC 挂起期间并发切回仅投屏保留健康资格，若夹杂外部撤权仍永久阻断")
    func concurrentSetViewOnlyTrueDuringInFlightExitPreservesHealthyQualificationWhileExternalRevokeStillBlocks() async throws {
        let keyframePayload = try #require(OfflineVideoFixtureHelper.encodeOneH264Keyframe(
            size: PixelSize(width: 320, height: 640)
        ))
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))

        for revokeDuringInFlightExit in [false, true] {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-p1-1-ios-\(revokeDuringInFlightExit)-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

            let videoClientLock = OSAllocatedUnfairLock<OfflineVideoFixtureHelper.PersistentUnixVideoClient?>(initialState: nil)
            defer { videoClientLock.withLock { $0?.close(); $0 = nil } }

            let exitCountLock = OSAllocatedUnfairLock<Int>(initialState: 0)
            let firstExitEntered = DispatchSemaphore(value: 0)
            let releaseFirstExit = DispatchSemaphore(value: 0)
            let releaseOnceLock = OSAllocatedUnfairLock<Bool>(initialState: false)
            let releaseFirstExitOnce: @Sendable () -> Void = {
                if releaseOnceLock.withLock({ done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }) {
                    releaseFirstExit.signal()
                }
            }
            defer { releaseFirstExitOnce() }

            let backend = MockCoreDeviceProcessBackend { req, reply in
                switch req.method {
                case "connect":
                    reply(BridgeResponseMessage(
                        requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                        payload: [
                            "connected": "true", "productType": "iPhone16,1", "osVersion": "18.4",
                            "displayServiceAvailable": "true", "indigoHIDAvailable": "true", "indigoConnected": "true",
                            "width": "320", "height": "640", "rsdSessionToken": "rsd-p11-0"
                        ]
                    ))
                case "start_video":
                    let sockPath = req.parameters["videoSocketPath"] ?? ""
                    let raw = CoreDeviceVideoStreamDemuxer.encodePacket(CoreDeviceVideoFramePacket(
                        sessionGeneration: req.sessionGeneration, orientation: .portrait0,
                        unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 10_000_000, isConfig: false, isKeyframe: true)
                    ))
                    DispatchQueue.global().async {
                        if let client = OfflineVideoFixtureHelper.PersistentUnixVideoClient(path: sockPath) {
                            videoClientLock.withLock { $0 = client }
                            _ = client.send(raw)
                        }
                    }
                    reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true, payload: ["streamStarted": "true"]))
                case "set_view_only":
                    let vo = req.parameters["viewOnly"] == "true"
                    if !vo {
                        let n = exitCountLock.withLock { c -> Int in
                            c += 1
                            return c
                        }
                        if n == 1 {
                            DispatchQueue.global(qos: .userInitiated).async {
                                firstExitEntered.signal()
                                _ = releaseFirstExit.wait(timeout: .now() + 15)
                                reply(BridgeResponseMessage(
                                    requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                                    payload: ["viewOnly": "false", "indigoConnected": "true", "rsdSessionToken": "rsd-p11-exit-1"]
                                ))
                            }
                            return
                        }
                        reply(BridgeResponseMessage(
                            requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                            payload: ["viewOnly": "false", "indigoConnected": "true", "rsdSessionToken": "rsd-p11-exit-\(n)"]
                        ))
                    } else {
                        reply(BridgeResponseMessage(
                            requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true,
                            payload: ["viewOnly": "true", "indigoConnected": "false"]
                        ))
                    }
                default:
                    reply(BridgeResponseMessage(requestID: req.requestID, deviceID: req.deviceID, sessionGeneration: req.sessionGeneration, ok: true))
                }
            }

            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
            let identity = DeviceIdentityToken(verifiedIdentifier: "00008120-00P11CONC\(revokeDuringInFlightExit ? "1" : "0")")
            let record = DeviceRecord(platform: .iOS, verifiedIdentity: identity, displayName: "P11-iOS", transport: .usb)
            let driver = CoreDeviceDriver(
                record: record, identity: identity, isViewOnly: false, supervisor: supervisor,
                launchOptions: CoreDeviceBridgeLaunchOptions(executablePath: "/usr/bin/mock-bridge", arguments: ["--stdio"]),
                initialScreenLockState: .unlocked
            )
            _ = try await driver.start(startVideo: true)
            for _ in 0..<40 {
                if driver.session.currentSnapshot.latestFrame != nil && driver.session.currentSnapshot.controlState.isReady { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            #expect(driver.session.currentPermitSnapshot.isInputAuthorized == true)

            // 序列：true → false（RPC 挂起）→ [可选外部撤权] → true → RPC 返回 → false → 新帧
            await driver.setViewOnly(true)
            let firstExitTask = Task { await driver.setViewOnly(false) }
            await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = firstExitEntered.wait(timeout: .now() + 15)
                    cont.resume()
                }
            }
            if revokeDuringInFlightExit {
                _ = await driver.session.revokeInputAuthorization()
            }
            let reenterTask = Task { await driver.setViewOnly(true) }
            try? await Task.sleep(for: .milliseconds(25))
            releaseFirstExitOnce()
            await firstExitTask.value
            await reenterTask.value
            #expect(driver.session.currentPermitSnapshot.isViewOnly == true)

            await driver.setViewOnly(false)
            let finalGen = driver.session.currentPermitSnapshot.session.generation
            let freshPkt = CoreDeviceVideoStreamDemuxer.encodePacket(CoreDeviceVideoFramePacket(
                sessionGeneration: finalGen, orientation: .portrait0,
                unit: EncodedVideoUnit(codec: .h264, framing: .lengthPrefixed4Byte, payload: keyframePayload, presentationTimestampNanoseconds: 120_000_000, isConfig: false, isKeyframe: true)
            ))
            #expect(videoClientLock.withLock { $0?.send(freshPkt) ?? false })
            for _ in 0..<40 {
                if !revokeDuringInFlightExit && driver.session.currentPermitSnapshot.isInputAuthorized { break }
                try? await Task.sleep(for: .milliseconds(25))
            }

            let router = InputRouter()
            router.register(session: driver.session)
            let tapRes = router.sendTap(to: record.id, viewPoint: CGPoint(x: 160, y: 320), viewport: viewport)
            let handle = try #require(backend.lastHandle)
            let tapCalls = handle.receivedRequests.filter { $0.method == "tap" }
            if revokeDuringInFlightExit {
                #expect(driver.session.currentPermitSnapshot.isInputAuthorized == false)
                #expect(!tapRes.wasDispatched)
                #expect(tapCalls.isEmpty)
            } else {
                #expect(driver.session.currentPermitSnapshot.isInputAuthorized == true)
                #expect(tapRes.wasDispatched)
                #expect(tapCalls.count == 1)
            }
            _ = await driver.stop()
        }
    }

    @Test("桥接脚本已打包在 AppleBridge 资源包内")
    func bridgeScriptResourceIsBundled() {
        let url = CoreDeviceDiscovery.bundledBridgeScriptURL()
        #expect(url != nil)
        if let url {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test(
        "真机只读集成验证（需显式设置 FLYN_LIVE_IPHONE_SMOKE=1，不发送任何输入、不保存画面）",
        .enabled(if: ProcessInfo.processInfo.environment["FLYN_LIVE_IPHONE_SMOKE"] == "1")
    )
    func liveReadOnlyIPhoneDriverSmoke() async throws {
        let startClock = DispatchTime.now().uptimeNanoseconds
        let tool = await CoreDeviceDiscovery.probeBridgeTool()
        #expect(tool.isReady, "外部桥接工具未就绪：\(tool)")

        let discovered = try await CoreDeviceDiscovery.discoverPhysicalDevices()
        let readyPhones = discovered.filter { $0.isPaired && $0.developerModeEnabled }
        #expect(readyPhones.count == 1, "仅在唯一一台已配对且开启开发者模式的授权真机上运行，当前数量：\(readyPhones.count)")
        let target = try #require(readyPhones.first)

        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-live-smoke-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let timeline = EventTimeline()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, timeline: timeline)
        let launchOptions = try CoreDeviceBridgeLaunchOptions.defaultUvxLaunch(userUvxPath: tool.uvxPath)
        let record = DeviceRecord(
            platform: .iOS,
            verifiedIdentity: target.identity,
            displayName: target.marketingName,
            transport: target.transport
        )

        let driver = CoreDeviceDriver(
            record: record,
            identity: target.identity,
            isViewOnly: true,
            supervisor: supervisor,
            launchOptions: launchOptions,
            timeline: timeline
        )

        let connStart = DispatchTime.now().uptimeNanoseconds
        let connReport = try await driver.start(startVideo: true)
        let connDone = DispatchTime.now().uptimeNanoseconds

        // 等待首个解码帧到达（限时 8 秒），无论成功或失败均确保调用 driver.stop() 释放媒体会话。
        var firstFrameAt: UInt64?
        for _ in 0..<320 {
            if driver.frameSlot.readLatest() != nil {
                firstFrameAt = DispatchTime.now().uptimeNanoseconds
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let firstFrame = driver.frameSlot.readLatest()
        if firstFrame != nil {
            try? await Task.sleep(for: .seconds(3))
        }

        // 确认仅投屏分发层阻断输入。
        let router = InputRouter()
        router.register(session: driver.session)
        let blocked = router.sendTap(
            to: record.id,
            viewPoint: CGPoint(x: 100, y: 100),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 300, height: 650))
        )

        let metricsBeforeStop = driver.decoder.metrics
        let latest = driver.frameSlot.readLatest()
        let stopReport = await driver.stop()
        let totalMs = Double(DispatchTime.now().uptimeNanoseconds - startClock) / 1_000_000.0
        let connectMs = Double(connDone - connStart) / 1_000_000.0
        let firstFrameMs = firstFrameAt.map { Double($0 - connDone) / 1_000_000.0 } ?? -1

        for event in timeline.events() {
            print("[TIMELINE][\(event.category)] \(event.message)")
        }

        // 打印脱敏指标摘要（不含 UDID、不含画面像素）。
        print(
            """
            [LIVE_READONLY_SMOKE] product=\(connReport.productType) os=\(target.osVersion) transport=\(target.transport.rawValue) \
            connectMs=\(String(format: "%.1f", connectMs)) firstFrameMs=\(String(format: "%.1f", firstFrameMs)) \
            decodedSize=\(latest?.snapshot.sourceSize.width ?? 0)x\(latest?.snapshot.sourceSize.height ?? 0) \
            decodedFrames=\(stopReport.decodedFrames) receivedUnits=\(metricsBeforeStop.receivedUnits) decodeErrors=\(metricsBeforeStop.decodeErrors) \
            rtpPackets=\(stopReport.rtpPacketsReceived) ausSent=\(stopReport.accessUnitsSent) \
            activeMediaAfterStop=\(stopReport.activeMediaSessionsAfterStop) totalMs=\(String(format: "%.1f", totalMs)) \
            firstFrameID=\(firstFrame?.snapshot.frameID ?? 0)
            """
        )

        #expect(connReport.displayServiceAvailable == true)
        #expect(connReport.indigoHIDAvailable == true)
        #expect(connReport.indigoConnected == false)
        #expect(connReport.videoStarted == true)
        #expect(firstFrame != nil, "8 秒内未收到 VideoToolbox 解码帧")
        if case .rejected(.viewOnlyBlocked) = blocked {} else {
            Issue.record("仅投屏模式下必须阻断输入，实际得到 \(blocked)")
        }
        #expect(stopReport.decodedFrames >= 10)
        #expect(metricsBeforeStop.decodeErrors == 0)
        #expect(stopReport.activeMediaSessionsAfterStop == 0)
        #expect(await supervisor.runningEntries().isEmpty)
    }
}
