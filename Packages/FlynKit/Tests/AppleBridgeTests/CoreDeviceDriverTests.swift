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
