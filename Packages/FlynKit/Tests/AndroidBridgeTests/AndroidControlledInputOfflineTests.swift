@testable import AndroidBridge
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

// MARK: - 离线测试桩（绝不触碰真实 adb 或任何物理手机）

private final class ControlledMockAdbExecutor: AdbCommandExecuting, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [[String]]())

    var recordedCommands: [[String]] { lock.withLock { $0 } }

    func run(adbPath: String, arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String) {
        lock.withLock { $0.append(arguments) }
        return (0, "", "")
    }
}

private final class ControlledMockProcessHandle: ManagedProcessHandle, @unchecked Sendable {
    let pid: Int32 = 6262
    let processGroupID: Int32 = 6262
    let startTimeUnixMicros: Int64 = 1_700_000_000_000_000
    private let runningLock = OSAllocatedUnfairLock<Bool>(initialState: true)

    var isRunning: Bool { runningLock.withLock { $0 } }
    func terminateGracefully() { runningLock.withLock { $0 = false } }
    func killProcessGroup() { runningLock.withLock { $0 = false } }
}

private final class ControlledMockProcessBackend: ProcessExecutionBackend, @unchecked Sendable {
    private let onSpawn: @Sendable (ProcessLaunchSpec, @escaping @Sendable (Int32) -> Void) -> Void

    init(onSpawn: @escaping @Sendable (ProcessLaunchSpec, @escaping @Sendable (Int32) -> Void) -> Void) {
        self.onSpawn = onSpawn
    }

    func launch(
        spec: ProcessLaunchSpec,
        onStdoutLine: @escaping @Sendable (Data) -> Void,
        onStderrLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) throws -> any ManagedProcessHandle {
        onSpawn(spec, onExit)
        return ControlledMockProcessHandle()
    }

    func processStartTimeUnixMicros(pid: Int32) -> Int64? { nil }
    func terminateOrphan(pid: Int32, processGroupID: Int32) -> Bool { false }
    func removeTempFile(atPath path: String) {}
}

private enum ControlledOfflineFixture {
    static func makeScrcpy501Header(name: String, codec: UInt32, width: UInt32, height: UInt32) -> Data {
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
            state: .init(title: "PMW110 Offline", subtitle: "\(size.width)x\(size.height)", sourceSize: size, frameIndex: 1)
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
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    desc,
                    parameterSetIndex: 0,
                    parameterSetPointerOut: nil,
                    parameterSetSizeOut: nil,
                    parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: nil
                )
                for idx in 0..<count {
                    var ptr: UnsafePointer<UInt8>?
                    var len = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        desc,
                        parameterSetIndex: idx,
                        parameterSetPointerOut: &ptr,
                        parameterSetSizeOut: &len,
                        parameterSetCountOut: nil,
                        nalUnitHeaderLengthOut: nil
                    ) == noErr, let ptr, len > 0 {
                        paramNALs.append(Data(bytes: ptr, count: len))
                    }
                }
            }
            var sliceNALs: [Data] = []
            if let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                var totalLength = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                if CMBlockBufferGetDataPointer(
                    dataBuffer,
                    atOffset: 0,
                    lengthAtOffsetOut: nil,
                    totalLengthOut: &totalLength,
                    dataPointerOut: &dataPointer
                ) == kCMBlockBufferNoErr,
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

    @discardableResult
    static func sendAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}

/// 可控的离线回环 scrcpy 模拟服务端，支持按需动态注入旋转包与新分辨率 H.264 关键帧，并持续录制控制字节。
private final class MockControlledScrcpyServer: @unchecked Sendable {
    private struct State {
        var videoFD: Int32 = -1
        var controlFD: Int32 = -1
        var controlBytes = Data()
        var launchSpec: ProcessLaunchSpec?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func makeBackend(initialStream: Data) -> ControlledMockProcessBackend {
        ControlledMockProcessBackend { [weak self] spec, _ in
            guard let self, let port = spec.localPorts.first else { return }
            self.lock.withLock { $0.launchSpec = spec }
            DispatchQueue.global().async {
                let vFD = ControlledOfflineFixture.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                let cFD = ControlledOfflineFixture.connectLoopback(port: port)
                guard cFD >= 0 else {
                    Darwin.close(vFD)
                    return
                }
                self.lock.withLock {
                    $0.videoFD = vFD
                    $0.controlFD = cFD
                }
                _ = ControlledOfflineFixture.sendAll(fd: vFD, data: initialStream)

                DispatchQueue.global().async {
                    var buf = [UInt8](repeating: 0, count: 1024)
                    while true {
                        let n = buf.withUnsafeMutableBytes { Darwin.recv(cFD, $0.baseAddress, $0.count, 0) }
                        if n > 0 {
                            let chunk = Data(buf[0..<n])
                            self.lock.withLock { $0.controlBytes.append(chunk) }
                        } else if n < 0 && errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                    Darwin.close(cFD)
                    Darwin.close(vFD)
                    self.lock.withLock {
                        $0.controlFD = -1
                        $0.videoFD = -1
                    }
                }
            }
        }
    }

    var launchSpec: ProcessLaunchSpec? {
        lock.withLock { $0.launchSpec }
    }

    var controlByteCount: Int {
        lock.withLock { $0.controlBytes.count }
    }

    func snapshotControlBytes() -> Data {
        lock.withLock { $0.controlBytes }
    }

    func resetControlBytes() {
        lock.withLock { $0.controlBytes.removeAll(keepingCapacity: true) }
    }

    func pushVideoChunk(_ data: Data) -> Bool {
        let fd = lock.withLock { $0.videoFD }
        guard fd >= 0 else { return false }
        return ControlledOfflineFixture.sendAll(fd: fd, data: data)
    }

    func waitForControlBytes(atLeast count: Int, timeoutMs: Int = 1000) async -> Data {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
        while DispatchTime.now().uptimeNanoseconds < deadline {
            let current = snapshotControlBytes()
            if current.count >= count {
                return current
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return snapshotControlBytes()
    }
}

@Suite("Android 有控输入（control=true）离线闭环、流中旋转与 5×5 坐标准确度测试")
struct AndroidControlledInputOfflineTests {

    @Test("scrcpy 控制编解码往返：通用手指触控、Home、Back 与平台能力隔离")
    func scrcpyControlEncoderAndDecoderRoundTripTouchHomeBackAndPlatformCapabilities() async throws {
        let sessionKey = SessionKey(deviceID: UUID(), generation: 1)
        let pixel = VideoPixelPoint(x: 248, y: 540, videoWidth: 496, videoHeight: 1080)

        var wire = Data()
        for action: InputAction in [
            .touchDown(NormalizedPoint(u: 0.5, v: 0.5)),
            .touchMove(NormalizedPoint(u: 0.5, v: 0.5)),
            .touchUp(NormalizedPoint(u: 0.5, v: 0.5)),
            .touchCancel,
            .tap(NormalizedPoint(u: 0.5, v: 0.5)),
            .home,
            .back
        ] {
            let cmd = InputCommandPayload(
                session: sessionKey,
                connectionEpoch: 1,
                geometryID: 1,
                authorizationSequence: 1,
                gestureID: nil,
                sequence: 1,
                action: action,
                protocolPoint: action.normalizedPoint,
                videoPixelPoint: (action == .home || action == .back) ? nil : pixel
            )
            for packet in ScrcpyControlEncoder.encode(payload: cmd) {
                wire.append(packet)
            }
        }

        // 4 条单触控 + 2 条 tap + 2 条 home + 2 条 back = 6×32 + 4×14 = 248 字节
        #expect(wire.count == 248)
        let decoded = try ScrcpyControlDecoder.decodeAll(wire)
        #expect(decoded.count == 10)

        // 校验通用手指 pointerID (-2) 与 actionButton/buttons=0。
        #expect(decoded[0] == .injectTouch(
            action: ScrcpyControlEncoder.androidActionDown,
            pointerID: ScrcpyControlEncoder.pointerIDGenericFinger,
            point: pixel,
            pressure: 0xFFFF,
            actionButton: 0,
            buttons: 0
        ))
        #expect(decoded[1] == .injectTouch(
            action: ScrcpyControlEncoder.androidActionMove,
            pointerID: ScrcpyControlEncoder.pointerIDGenericFinger,
            point: pixel,
            pressure: 0xFFFF,
            actionButton: 0,
            buttons: 0
        ))
        #expect(decoded[2] == .injectTouch(
            action: ScrcpyControlEncoder.androidActionUp,
            pointerID: ScrcpyControlEncoder.pointerIDGenericFinger,
            point: pixel,
            pressure: 0,
            actionButton: 0,
            buttons: 0
        ))
        #expect(decoded[3] == .injectTouch(
            action: ScrcpyControlEncoder.androidActionCancel,
            pointerID: ScrcpyControlEncoder.pointerIDGenericFinger,
            point: pixel,
            pressure: 0,
            actionButton: 0,
            buttons: 0
        ))
        // Home = keycode 3，Back = keycode 4（显式使用 INJECT_KEYCODE，不使用 BACK_OR_SCREEN_ON）。
        #expect(decoded[6] == .injectKeycode(action: ScrcpyControlEncoder.androidActionDown, keycode: 3, repeatCount: 0, metaState: 0))
        #expect(decoded[7] == .injectKeycode(action: ScrcpyControlEncoder.androidActionUp, keycode: 3, repeatCount: 0, metaState: 0))
        #expect(decoded[8] == .injectKeycode(action: ScrcpyControlEncoder.androidActionDown, keycode: 4, repeatCount: 0, metaState: 0))
        #expect(decoded[9] == .injectKeycode(action: ScrcpyControlEncoder.androidActionUp, keycode: 4, repeatCount: 0, metaState: 0))

        // 解码器拒绝截断与未知类型。
        #expect(throws: ScrcpyControlDecodeError.truncatedPacket(messageType: 0x02, expectedBytes: 32, actualBytes: 10)) {
            _ = try ScrcpyControlDecoder.decodeAll(Data([0x02] + [UInt8](repeating: 0, count: 9)))
        }
        #expect(throws: ScrcpyControlDecodeError.unknownMessageType(0x7F)) {
            _ = try ScrcpyControlDecoder.decodeAll(Data([0x7F, 0x00]))
        }

        // 能力隔离：iPhone 默认 .touchOnly() 拒绝 .back；Android .androidTouchOnly() 允许 .back 且保留 keyboard/text 禁用。
        let iosCaps = Capabilities.touchOnly()
        #expect(iosCaps.home.isAvailable == true)
        #expect(iosCaps.back.isAvailable == false)

        let androidCaps = Capabilities.androidTouchOnly()
        #expect(androidCaps.tap.isAvailable && androidCaps.drag.isAvailable && androidCaps.hold.isAvailable)
        #expect(androidCaps.home.isAvailable && androidCaps.back.isAvailable)
        #expect(!androidCaps.keyboard.isAvailable && !androidCaps.text.isAvailable)

        let viewOnlyCaps = Capabilities.viewOnly()
        #expect(!viewOnlyCaps.back.isAvailable && !viewOnlyCaps.home.isAvailable && !viewOnlyCaps.tap.isAvailable)
    }

    @Test("control=true 离线回环闭环：点按、750ms 长按、四向滑动、Home/返回与切只读阻断")
    func androidControlledLoopbackCoversTapLongPressSwipeHomeAndBack() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-android-ctrl-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let portraitSize = PixelSize(width: 496, height: 1080)
        let (cfgPayload, keyPayload) = try #require(
            ControlledOfflineFixture.encodeAnnexBConfigAndKeyframe(size: portraitSize)
        )
        var initialStream = ControlledOfflineFixture.makeScrcpy501Header(
            name: "PMW110-Mock",
            codec: ScrcpyProtocol.codecIDH264,
            width: UInt32(portraitSize.width),
            height: UInt32(portraitSize.height)
        )
        initialStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload))
        initialStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload))

        let mockServer = MockControlledScrcpyServer()
        let mockAdb = ControlledMockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: initialStream))
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-PMW110-CTRL")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "PMW110", transport: .usb)
        let config = ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server", maxSize: 1080)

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
        #expect(report.controlConnected == true)
        #expect(report.isViewOnly == false)
        #expect(report.initialVideoSize == portraitSize)

        let launchArgs = try #require(mockServer.launchSpec?.arguments.joined(separator: " "))
        #expect(launchArgs.contains("control=true"))
        #expect(launchArgs.contains("audio=false"))
        #expect(launchArgs.contains("cleanup=true"))

        for _ in 0..<40 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.frameSlot.readLatest()?.snapshot.sourceSize == portraitSize)

        let router = InputRouter()
        router.register(session: driver.session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 496, height: 1080))
        let recordedSleeps = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        let virtualSleeper: AndroidControlSequencer.AsyncSleeper = { nanos in
            recordedSleeps.withLock { $0.append(nanos) }
        }

        // 1. 定时单指点按（50 ms 接触时长）
        mockServer.resetControlBytes()
        let tapResult = try await AndroidControlSequencer.performTap(
            router: router,
            deviceID: record.id,
            viewPoint: CGPoint(x: 248, y: 540),
            viewport: viewport,
            contactMilliseconds: 50,
            sleeper: virtualSleeper
        )
        #expect(tapResult.wasFullyDispatched)
        #expect(recordedSleeps.withLock { $0 } == [50_000_000])

        let tapBytes = await mockServer.waitForControlBytes(atLeast: 64)
        let tapMsgs = try ScrcpyControlDecoder.decodeAll(tapBytes)
        #expect(tapMsgs.count == 2)
        if case .injectTouch(let a0, let pid0, let pt0, let p0, let ab0, let b0) = tapMsgs[0],
           case .injectTouch(let a1, let pid1, let pt1, let p1, let ab1, let b1) = tapMsgs[1] {
            #expect(a0 == ScrcpyControlEncoder.androidActionDown && a1 == ScrcpyControlEncoder.androidActionUp)
            #expect(pid0 == ScrcpyControlEncoder.pointerIDGenericFinger && pid1 == ScrcpyControlEncoder.pointerIDGenericFinger)
            #expect(pt0 == VideoPixelPoint(x: 248, y: 540, videoWidth: 496, videoHeight: 1080))
            #expect(pt1 == pt0)
            #expect(p0 == 0xFFFF && p1 == 0 && ab0 == 0 && b0 == 0 && ab1 == 0 && b1 == 0)
        } else {
            Issue.record("点按控制帧解码异常：\(tapMsgs)")
        }

        // 2. 长按（750 ms 停留）：验证停留期间已发 DOWN、停留结束后才发 UP。
        mockServer.resetControlBytes()
        let downCountDuringHold = OSAllocatedUnfairLock<Int>(initialState: 0)
        let holdSleepRecorded = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        let holdResult = try await AndroidControlSequencer.performLongPress(
            router: router,
            session: driver.session,
            viewPoint: CGPoint(x: 149, y: 756),
            viewport: viewport,
            durationMilliseconds: 750
        ) { nanos in
            holdSleepRecorded.withLock { $0 = nanos }
            let midBytes = await mockServer.waitForControlBytes(atLeast: 32)
            downCountDuringHold.withLock { $0 = midBytes.count }
        }
        #expect(holdResult.wasFullyDispatched)
        #expect(holdSleepRecorded.withLock { $0 } == 750_000_000)
        #expect(downCountDuringHold.withLock { $0 } == 32)

        let holdBytes = await mockServer.waitForControlBytes(atLeast: 64)
        let holdMsgs = try ScrcpyControlDecoder.decodeAll(holdBytes)
        #expect(holdMsgs.count == 2)
        if case .injectTouch(let a0, _, let pt0, _, _, _) = holdMsgs[0],
           case .injectTouch(let a1, _, let pt1, _, _, _) = holdMsgs[1] {
            #expect(a0 == ScrcpyControlEncoder.androidActionDown && a1 == ScrcpyControlEncoder.androidActionUp)
            #expect(pt0 == VideoPixelPoint(x: 149, y: 756, videoWidth: 496, videoHeight: 1080))
            #expect(pt1 == pt0)
        } else {
            Issue.record("长按控制帧解码异常：\(holdMsgs)")
        }

        // 3. 四向滑动（上/下/左/右），各 6 步移动（每向 1 DOWN + 6 MOVE + 1 UP = 8 包）。
        let swipes: [(String, CGPoint, CGPoint)] = [
            ("up", CGPoint(x: 248, y: 800), CGPoint(x: 248, y: 280)),
            ("down", CGPoint(x: 248, y: 280), CGPoint(x: 248, y: 800)),
            ("left", CGPoint(x: 400, y: 540), CGPoint(x: 96, y: 540)),
            ("right", CGPoint(x: 96, y: 540), CGPoint(x: 400, y: 540))
        ]
        for (dir, startPt, endPt) in swipes {
            mockServer.resetControlBytes()
            let swipeRes = try await AndroidControlSequencer.performSwipe(
                router: router,
                deviceID: record.id,
                from: startPt,
                to: endPt,
                viewport: viewport,
                steps: 6,
                durationMilliseconds: 350,
                sleeper: virtualSleeper
            )
            #expect(swipeRes.wasFullyDispatched, "滑动方向 \(dir) 应完整下发")
            let swipeBytes = await mockServer.waitForControlBytes(atLeast: 8 * 32)
            let swipeMsgs = try ScrcpyControlDecoder.decodeAll(swipeBytes)
            #expect(swipeMsgs.count == 8)

            var xs: [Int] = []
            var ys: [Int] = []
            for (idx, msg) in swipeMsgs.enumerated() {
                guard case .injectTouch(let act, _, let pt, _, _, _) = msg else {
                    Issue.record("滑动包类型异常")
                    continue
                }
                if idx == 0 {
                    #expect(act == ScrcpyControlEncoder.androidActionDown)
                } else if idx == swipeMsgs.count - 1 {
                    #expect(act == ScrcpyControlEncoder.androidActionUp)
                } else {
                    #expect(act == ScrcpyControlEncoder.androidActionMove)
                }
                #expect(pt.videoWidth == 496 && pt.videoHeight == 1080)
                xs.append(pt.x)
                ys.append(pt.y)
            }
            #expect(xs.first == Int(startPt.x) && ys.first == Int(startPt.y))
            #expect(xs.last == Int(endPt.x) && ys.last == Int(endPt.y))
            if dir == "up" { #expect(ys == ys.sorted(by: >)) }
            if dir == "down" { #expect(ys == ys.sorted(by: <)) }
            if dir == "left" { #expect(xs == xs.sorted(by: >)) }
            if dir == "right" { #expect(xs == xs.sorted(by: <)) }
        }

        // 4. Home 与 返回键（INJECT_KEYCODE 3 与 4）。
        mockServer.resetControlBytes()
        #expect(AndroidControlSequencer.performHome(router: router, deviceID: record.id).wasDispatched)
        #expect(AndroidControlSequencer.performBack(router: router, deviceID: record.id).wasDispatched)
        let keyBytes = await mockServer.waitForControlBytes(atLeast: 4 * 14)
        let keyMsgs = try ScrcpyControlDecoder.decodeAll(keyBytes)
        #expect(keyMsgs == [
            .injectKeycode(action: ScrcpyControlEncoder.androidActionDown, keycode: ScrcpyControlEncoder.androidKeycodeHome, repeatCount: 0, metaState: 0),
            .injectKeycode(action: ScrcpyControlEncoder.androidActionUp, keycode: ScrcpyControlEncoder.androidKeycodeHome, repeatCount: 0, metaState: 0),
            .injectKeycode(action: ScrcpyControlEncoder.androidActionDown, keycode: ScrcpyControlEncoder.androidKeycodeBack, repeatCount: 0, metaState: 0),
            .injectKeycode(action: ScrcpyControlEncoder.androidActionUp, keycode: ScrcpyControlEncoder.androidKeycodeBack, repeatCount: 0, metaState: 0)
        ])

        // 5. 切回仅投屏后，点按、长按、滑动、Home、返回必须全部被分发层阻断，0 字节外发。
        await driver.setViewOnly(true)
        mockServer.resetControlBytes()

        let roTap = try await AndroidControlSequencer.performTap(
            router: router, deviceID: record.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport, sleeper: virtualSleeper
        )
        let roHold = try await AndroidControlSequencer.performLongPress(
            router: router, session: driver.session, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport, sleeper: virtualSleeper
        )
        let roSwipe = try await AndroidControlSequencer.performSwipe(
            router: router, deviceID: record.id, from: CGPoint(x: 248, y: 700), to: CGPoint(x: 248, y: 300), viewport: viewport, sleeper: virtualSleeper
        )
        let roHome = AndroidControlSequencer.performHome(router: router, deviceID: record.id)
        let roBack = AndroidControlSequencer.performBack(router: router, deviceID: record.id)

        for reason in [roTap.firstRejection, roHold.firstRejection, roSwipe.firstRejection] {
            if case .viewOnlyBlocked = reason {} else {
                Issue.record("仅投屏应返回 .viewOnlyBlocked，实际 \(String(describing: reason))")
            }
        }
        if case .rejected(.viewOnlyBlocked) = roHome {} else { Issue.record("仅投屏应阻断 Home") }
        if case .rejected(.viewOnlyBlocked) = roBack {} else { Issue.record("仅投屏应阻断 Back") }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(mockServer.controlByteCount == 0)

        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
        #expect(stopReport.decodeErrors == 0)
        #expect(await supervisor.runningEntries().isEmpty)
        #expect(!mockAdb.recordedCommands.contains { $0.contains("--remove-all") || $0.contains("kill-server") })
    }

    @Test("长按与滑动中途切仅投屏立即中止，绝不泄漏后续 MOVE 或 UP")
    func androidMidGestureRevocationInterruptsLongPressAndSwipeSafely() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-android-mid-revoke-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let size = PixelSize(width: 496, height: 1080)
        let (cfg, key) = try #require(ControlledOfflineFixture.encodeAnnexBConfigAndKeyframe(size: size))
        var stream = ControlledOfflineFixture.makeScrcpy501Header(name: "PMW110-Revoke", codec: ScrcpyProtocol.codecIDH264, width: 496, height: 1080)
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfg))
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: key))

        let mockServer = MockControlledScrcpyServer()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: stream))
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-PMW110-REVOKE")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "PMW110", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
            supervisor: supervisor,
            adbExecutor: ControlledMockAdbExecutor(),
            initialScreenLockState: .unlocked
        )
        _ = try await driver.start()
        for _ in 0..<40 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let router = InputRouter()
        router.register(session: driver.session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 496, height: 1080))

        // 长按中途切仅投屏：只发出 DOWN，UP 被拒绝，0 后续包泄漏。
        let holdRes = try await AndroidControlSequencer.performLongPress(
            router: router,
            session: driver.session,
            viewPoint: CGPoint(x: 248, y: 540),
            viewport: viewport,
            durationMilliseconds: 750
        ) { _ in
            _ = await mockServer.waitForControlBytes(atLeast: 32, timeoutMs: 3000)
            await driver.setViewOnly(true)
        }
        #expect(holdRes.downResult.wasDispatched == true)
        #expect(holdRes.wasFullyDispatched == false)
        #expect(holdRes.upResult?.wasDispatched == false)
        try? await Task.sleep(for: .milliseconds(30))
        let holdMsgs = try ScrcpyControlDecoder.decodeAll(mockServer.snapshotControlBytes())
        #expect(holdMsgs.count == 1)
        if case .injectTouch(let action, _, _, _, _, _) = holdMsgs[0] {
            #expect(action == ScrcpyControlEncoder.androidActionDown)
        } else {
            Issue.record("预期仅包含 1 条 DOWN")
        }

        // 活跃长按期间不可信切仅投屏后，底层 controlFD 存在未闭合 DOWN 已被污染，严禁在同一驱动上借 setViewOnly(false) 复用写出 DOWN->DOWN->UP。
        await driver.setViewOnly(false)
        #expect(driver.isControlConnected == false)
        #expect(mockServer.pushVideoChunk(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: false, isKeyframe: true, payload: key)))
        try? await Task.sleep(for: .milliseconds(80))
        #expect(driver.isControlConnected == false)
        #expect(!router.sendTap(to: record.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport).wasDispatched)
        #expect(mockServer.snapshotControlBytes().count == 32)
        _ = await driver.stop()

        // 另建全新控制会话验证滑动中途撤权（第 3 步前切仅投屏），同样不泄漏后续 MOVE 或 UP 且退役污染通道。
        let ledgerURL2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-android-mid-revoke-swipe-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL2.deletingLastPathComponent()) }
        let mockServer2 = MockControlledScrcpyServer()
        let supervisor2 = ProcessSupervisor(ledgerURL: ledgerURL2, backend: mockServer2.makeBackend(initialStream: stream))
        let identity2 = DeviceIdentityToken(verifiedIdentifier: "MOCK-PMW110-REVOKE-SWIPE")
        let record2 = DeviceRecord(platform: .android, verifiedIdentity: identity2, displayName: "PMW110-Swipe", transport: .usb)
        let driver2 = ScrcpySessionDriver(
            record: record2,
            identity: identity2,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
            supervisor: supervisor2,
            adbExecutor: ControlledMockAdbExecutor(),
            initialScreenLockState: .unlocked
        )
        _ = try await driver2.start()
        for _ in 0..<40 {
            if driver2.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        router.register(session: driver2.session)
        let stepCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let swipeRes = try await AndroidControlSequencer.performSwipe(
            router: router,
            deviceID: record2.id,
            from: CGPoint(x: 248, y: 800),
            to: CGPoint(x: 248, y: 200),
            viewport: viewport,
            steps: 8,
            durationMilliseconds: 360
        ) { _ in
            let current = stepCounter.withLock { c -> Int in
                c += 1
                return c
            }
            if current == 3 {
                await driver2.setViewOnly(true)
            }
        }
        #expect(swipeRes.downResult.wasDispatched == true)
        #expect(swipeRes.wasFullyDispatched == false)
        #expect(swipeRes.upResult == nil)
        #expect(swipeRes.moveResults.count == 3)
        #expect(swipeRes.moveResults[0].wasDispatched && swipeRes.moveResults[1].wasDispatched)
        #expect(!swipeRes.moveResults[2].wasDispatched)

        _ = await mockServer2.waitForControlBytes(atLeast: 96, timeoutMs: 3000)
        try? await Task.sleep(for: .milliseconds(30))
        let swipeMsgs = try ScrcpyControlDecoder.decodeAll(mockServer2.snapshotControlBytes())
        // 仅含 1 DOWN + 2 MOVE = 3 条，无后续 MOVE 或 UP。
        #expect(swipeMsgs.count == 3)

        _ = await driver2.stop()
    }

    @Test("流中旋转（竖屏 496×1080 ↔ 横屏 1080×496）：自动取消在途手势、递增几何代次并切换坐标系")
    func androidInStreamRotationCancelsActiveGestureAndUpdatesCoordinateSystem() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-android-rotate-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let portraitSize = PixelSize(width: 496, height: 1080)
        let landscapeSize = PixelSize(width: 1080, height: 496)

        let (pCfg, pKey) = try #require(ControlledOfflineFixture.encodeAnnexBConfigAndKeyframe(size: portraitSize))
        let (lCfg, lKey) = try #require(ControlledOfflineFixture.encodeAnnexBConfigAndKeyframe(size: landscapeSize))

        var initialStream = ControlledOfflineFixture.makeScrcpy501Header(
            name: "PMW110-Rotate",
            codec: ScrcpyProtocol.codecIDH264,
            width: UInt32(portraitSize.width),
            height: UInt32(portraitSize.height)
        )
        initialStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: pCfg))
        initialStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: pKey))

        let mockServer = MockControlledScrcpyServer()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: initialStream))
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-PMW110-ROT")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "PMW110", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
            supervisor: supervisor,
            adbExecutor: ControlledMockAdbExecutor(),
            initialScreenLockState: .unlocked
        )
        _ = try await driver.start()

        for _ in 0..<40 {
            if driver.frameSlot.readLatest()?.snapshot.sourceSize == portraitSize { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.frameSlot.readLatest()?.snapshot.sourceSize == portraitSize)

        let router = InputRouter()
        router.register(session: driver.session)
        let portraitViewport = SurfaceViewport(boundsSize: CGSize(width: 496, height: 1080))
        let geoBeforeRotate = try #require(driver.session.currentSnapshot.latestFrame?.geometryID)

        // 1. 竖屏开启拖动（保持按下），先仅注入 12 字节横屏旋转会话包（尚未发送横屏 IDR），
        // 验证：a) 进行中的竖屏手势立即收到原尺寸 496×1080 的 ACTION_CANCEL；
        //      b) 过渡窗口内新点按立即被 permitStateMachine 同步冻结（.videoNotReady），绝不以旧方向坐标误发。
        let (pinnedGestureID, downRes) = router.beginGesture(
            on: record.id,
            viewPoint: CGPoint(x: 248, y: 540),
            viewport: portraitViewport
        )
        #expect(downRes.wasDispatched)
        let activeGestureID = try #require(pinnedGestureID)
        _ = await mockServer.waitForControlBytes(atLeast: 32)

        let rotateHeaderOnly = ScrcpyStreamDemuxer.encodeSessionPacket(
            width: UInt32(landscapeSize.width),
            height: UInt32(landscapeSize.height),
            clientResized: false
        )
        #expect(mockServer.pushVideoChunk(rotateHeaderOnly))

        // 校验：进行中的竖屏手势自动收到携旧尺寸 496×1080 的 ACTION_CANCEL（绝非 1×1）。
        let cancelBytes = await mockServer.waitForControlBytes(atLeast: 64)
        let cancelMsgs = try ScrcpyControlDecoder.decodeAll(cancelBytes)
        #expect(cancelMsgs.count == 2)
        if case .injectTouch(let action, _, let pt, _, _, _) = cancelMsgs[1] {
            #expect(action == ScrcpyControlEncoder.androidActionCancel)
            #expect(pt == VideoPixelPoint(x: 248, y: 540, videoWidth: 496, videoHeight: 1080))
        } else {
            Issue.record("旋转时应向原方向发送 ACTION_CANCEL，实际：\(cancelMsgs)")
        }

        // 过渡期（横屏 IDR 尚未解码）：新点按必须被同步冻结拒绝，0 新增控制字节。
        let frozenTap = router.sendTap(to: record.id, viewPoint: CGPoint(x: 100, y: 100), viewport: portraitViewport)
        if case .rejected(.videoNotReady) = frozenTap {} else {
            Issue.record("旋转过渡期新关键帧到达前必须冻结输入，实际：\(frozenTap)")
        }
        #expect(mockServer.controlByteCount == 64)

        // 再推送横屏 SPS/PPS + IDR，等待会话元数据与解码槽位同时收敛到横屏 1080×496。
        var landscapeFrameChunk = ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: true, isKeyframe: false, payload: lCfg)
        landscapeFrameChunk.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 50_000, isConfig: false, isKeyframe: true, payload: lKey))
        #expect(mockServer.pushVideoChunk(landscapeFrameChunk))

        for _ in 0..<60 {
            let sessionSize = driver.session.currentSnapshot.latestFrame?.sourceSize
            let decodedSize = driver.frameSlot.readLatest()?.snapshot.sourceSize
            if sessionSize == landscapeSize && decodedSize == landscapeSize { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let geoAfterLandscape = try #require(driver.session.currentSnapshot.latestFrame?.geometryID)
        #expect(driver.session.currentSnapshot.latestFrame?.sourceSize == landscapeSize)
        #expect(driver.frameSlot.readLatest()?.snapshot.sourceSize == landscapeSize)
        #expect(geoAfterLandscape > geoBeforeRotate)

        // 旧竖屏手势的后续 update/end 必须被拒绝。
        let staleMove = router.updateGesture(gestureID: activeGestureID, viewPoint: CGPoint(x: 260, y: 500), viewport: portraitViewport)
        #expect(!staleMove.wasDispatched)
        let staleEnd = router.endGesture(gestureID: activeGestureID, viewPoint: CGPoint(x: 260, y: 500), viewport: portraitViewport)
        #expect(!staleEnd.wasDispatched)

        // 2. 横屏下发点按，校验控制包携带横屏 1080×496 坐标系。
        mockServer.resetControlBytes()
        let landscapeViewport = SurfaceViewport(boundsSize: CGSize(width: 1080, height: 496))
        let landscapeTap = router.sendTap(
            to: record.id,
            viewPoint: CGPoint(x: 810, y: 124),
            viewport: landscapeViewport
        )
        #expect(landscapeTap.wasDispatched)
        let lTapBytes = await mockServer.waitForControlBytes(atLeast: 64)
        let lTapMsgs = try ScrcpyControlDecoder.decodeAll(lTapBytes)
        #expect(lTapMsgs.count == 2)
        if case .injectTouch(_, _, let pt, _, _, _) = lTapMsgs[0] {
            #expect(pt == VideoPixelPoint(x: 810, y: 124, videoWidth: 1080, videoHeight: 496))
        } else {
            Issue.record("横屏点按解码异常")
        }

        // 3. 流中旋转回竖屏 496×1080，校验几何与输入可往返恢复。
        var rotateBackToPortrait = ScrcpyStreamDemuxer.encodeSessionPacket(
            width: UInt32(portraitSize.width),
            height: UInt32(portraitSize.height),
            clientResized: false
        )
        rotateBackToPortrait.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 66_666, isConfig: true, isKeyframe: false, payload: pCfg))
        rotateBackToPortrait.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 83_333, isConfig: false, isKeyframe: true, payload: pKey))
        #expect(mockServer.pushVideoChunk(rotateBackToPortrait))

        for _ in 0..<60 {
            let sessionSize = driver.session.currentSnapshot.latestFrame?.sourceSize
            let decodedSize = driver.frameSlot.readLatest()?.snapshot.sourceSize
            if sessionSize == portraitSize && decodedSize == portraitSize { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let geoAfterPortraitReturn = try #require(driver.session.currentSnapshot.latestFrame?.geometryID)
        #expect(geoAfterPortraitReturn > geoAfterLandscape)

        mockServer.resetControlBytes()
        #expect(router.sendTap(to: record.id, viewPoint: CGPoint(x: 100, y: 900), viewport: portraitViewport).wasDispatched)
        let pBackBytes = await mockServer.waitForControlBytes(atLeast: 64)
        let pBackMsgs = try ScrcpyControlDecoder.decodeAll(pBackBytes)
        if case .injectTouch(_, _, let pt, _, _, _) = pBackMsgs[0] {
            #expect(pt == VideoPixelPoint(x: 100, y: 900, videoWidth: 496, videoHeight: 1080))
        } else {
            Issue.record("旋回竖屏后点按解码异常")
        }

        let stopReport = await driver.stop()
        #expect(stopReport.decodeErrors == 0)
        #expect(stopReport.reverseRemoved == true)
    }

    @Test("5×5 坐标准确度离线回环验收（横竖屏各 25 点×3 次 = 150 点，含留白拒点、AppKit 左下原点与边缘点单列）")
    func android5x5CoordinateAccuracyOfflinePortraitLandscapeAndLetterbox() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-android-grid5x5-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let portraitSize = PixelSize(width: 496, height: 1080)
        let landscapeSize = PixelSize(width: 1080, height: 496)
        let (pCfg, pKey) = try #require(ControlledOfflineFixture.encodeAnnexBConfigAndKeyframe(size: portraitSize))
        let (lCfg, lKey) = try #require(ControlledOfflineFixture.encodeAnnexBConfigAndKeyframe(size: landscapeSize))

        var initialStream = ControlledOfflineFixture.makeScrcpy501Header(
            name: "PMW110-Grid",
            codec: ScrcpyProtocol.codecIDH264,
            width: UInt32(portraitSize.width),
            height: UInt32(portraitSize.height)
        )
        initialStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: pCfg))
        initialStream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: pKey))

        let mockServer = MockControlledScrcpyServer()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: initialStream))
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-PMW110-GRID")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "PMW110", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
            supervisor: supervisor,
            adbExecutor: ControlledMockAdbExecutor(),
            initialScreenLockState: .unlocked
        )
        _ = try await driver.start()

        for _ in 0..<40 {
            if driver.frameSlot.readLatest()?.snapshot.sourceSize == portraitSize { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let router = InputRouter()
        router.register(session: driver.session)
        let grid = CoordinateAccuracyGrid.standard5x5
        let plan = grid.expandedPlan(repeatsPerPoint: 3)
        #expect(grid.points.count == 25)
        #expect(grid.points.filter(\.isEdgePoint).count == 16)
        #expect(grid.points.filter { !$0.isEdgePoint }.count == 9)
        #expect(plan.count == 75)

        func runGridOrientation(
            label: String,
            expectedSize: PixelSize,
            viewport: SurfaceViewport,
            outOfBoundsPoints: [CGPoint]
        ) async throws -> CoordinateAccuracyReport {
            let frame = try #require(driver.session.currentSnapshot.latestFrame)
            #expect(frame.sourceSize == expectedSize)

            // 1. 先验证留白/黑边区点击全部拒绝，0 字节发出。
            mockServer.resetControlBytes()
            var oobDispatched = 0
            for pt in outOfBoundsPoints {
                let res = router.sendTap(to: record.id, viewPoint: pt, viewport: viewport)
                if res.wasDispatched { oobDispatched += 1 }
            }
            try? await Task.sleep(for: .milliseconds(25))
            #expect(oobDispatched == 0)
            #expect(mockServer.controlByteCount == 0)

            // 2. 逐点执行 5×5 × 3 次点按并从回环控制套接字解码回读像素坐标。
            var samples: [CoordinateAccuracySample] = []
            samples.reserveCapacity(plan.count)
            for (gridPoint, repeatIdx) in plan {
                mockServer.resetControlBytes()
                let viewPt = try #require(
                    CoordinateAccuracyGrid.viewPoint(for: gridPoint.normalized, viewport: viewport, frame: frame)
                )
                let tapRes = router.sendTap(to: record.id, viewPoint: viewPt, viewport: viewport)
                #expect(tapRes.wasDispatched, "\(label) \(gridPoint.label)#\(repeatIdx) 应下发")

                let bytes = await mockServer.waitForControlBytes(atLeast: 64)
                let msgs = try ScrcpyControlDecoder.decodeAll(bytes)
                #expect(msgs.count == 2)
                guard case .injectTouch(let downAction, _, let sentPixel, _, _, _) = msgs[0] else {
                    Issue.record("缺少 DOWN 控制帧")
                    continue
                }
                #expect(downAction == ScrcpyControlEncoder.androidActionDown)
                #expect(sentPixel.videoWidth == expectedSize.width && sentPixel.videoHeight == expectedSize.height)

                // 与理想连续目标像素 (u * W, v * H) 对比，验证纯映射取整误差严格 ≤ 1 像素（含上下界收敛）。
                let idealX = gridPoint.normalized.u * Double(expectedSize.width)
                let idealY = gridPoint.normalized.v * Double(expectedSize.height)
                samples.append(
                    CoordinateAccuracySample(
                        gridPoint: gridPoint,
                        repeatIndex: repeatIdx,
                        expectedX: idealX,
                        expectedY: idealY,
                        observedX: Double(sentPixel.x),
                        observedY: Double(sentPixel.y),
                        videoSize: expectedSize
                    )
                )
            }

            return CoordinateAccuracyEvaluator.evaluate(
                orientationLabel: label,
                videoSize: expectedSize,
                plannedSamples: plan.count,
                samples: samples,
                outOfBoundsDispatches: oobDispatched
            )
        }

        // 竖屏：宽视口产生左右 pillarbox 留白（有效区约宽 298.5 pt，居中在 460×650 中）。
        let portraitViewport = SurfaceViewport(boundsSize: CGSize(width: 460, height: 650), isTopLeftOrigin: true)
        let portraitOOB = [
            CGPoint(x: 10, y: 325),
            CGPoint(x: 79, y: 100),
            CGPoint(x: 382, y: 325),
            CGPoint(x: 455, y: 500)
        ]
        let portraitReport = try await runGridOrientation(
            label: "portrait",
            expectedSize: portraitSize,
            viewport: portraitViewport,
            outOfBoundsPoints: portraitOOB
        )
        #expect(portraitReport.passesPureMappingGate == true)
        #expect(portraitReport.passesLiveAccuracyGate == true)
        #expect(portraitReport.interior.count == 27)
        #expect(portraitReport.edge.count == 48)
        #expect(portraitReport.overall.maxPixelError <= 1.0)
        #expect(portraitReport.edge.p95ShortSidePercent <= 1.0)

        // 触发流中旋转至横屏 1080×496。
        var rotateChunk = ScrcpyStreamDemuxer.encodeSessionPacket(width: 1080, height: 496)
        rotateChunk.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: true, isKeyframe: false, payload: lCfg))
        rotateChunk.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 50_000, isConfig: false, isKeyframe: true, payload: lKey))
        #expect(mockServer.pushVideoChunk(rotateChunk))

        for _ in 0..<60 {
            if driver.session.currentSnapshot.latestFrame?.sourceSize == landscapeSize,
               driver.frameSlot.readLatest()?.snapshot.sourceSize == landscapeSize {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }

        // 横屏：高视口产生上下 letterbox 留白，且使用 AppKit 左下原点（isTopLeftOrigin = false）。
        let landscapeViewport = SurfaceViewport(boundsSize: CGSize(width: 650, height: 500), isTopLeftOrigin: false)
        let landscapeOOB = [
            CGPoint(x: 325, y: 10),
            CGPoint(x: 325, y: 95),
            CGPoint(x: 325, y: 405),
            CGPoint(x: 325, y: 495)
        ]
        let landscapeReport = try await runGridOrientation(
            label: "landscape",
            expectedSize: landscapeSize,
            viewport: landscapeViewport,
            outOfBoundsPoints: landscapeOOB
        )
        #expect(landscapeReport.passesPureMappingGate == true)
        #expect(landscapeReport.passesLiveAccuracyGate == true)
        #expect(landscapeReport.interior.count == 27)
        #expect(landscapeReport.edge.count == 48)
        #expect(landscapeReport.overall.maxPixelError <= 1.0)
        #expect(landscapeReport.edge.p95ShortSidePercent <= 1.0)

        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
        #expect(stopReport.decodeErrors == 0)
    }

    @Test("真机有控输入双门控校验：缺授权、非回环地址或设备指纹不符时强制拒绝")
    func androidLiveControlGateRefusesMissingAuthorizationOrNonLoopbackCollector() throws {
        // 1. 即使开启了只读烟雾开关，也绝不放行有控真机输入。
        #expect(
            AndroidLiveControlGate.evaluate(environment: ["FLYN_LIVE_ANDROID_SMOKE": "1"])
                == .failure(.authorizationEnvMissing)
        )

        // 2. 拒绝非回环或非 http 的采集地址，防止外泄测试事件。
        #expect(
            AndroidLiveControlGate.evaluate(environment: [
                "FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED": "1",
                "FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR": "http://192.168.1.20:18765",
                "FLYN_LIVE_ANDROID_TARGET_FINGERPRINT": "dev-12345678"
            ]) == .failure(.collectorURLMissingOrNotLoopback)
        )

        // 3. 缺少目标设备脱敏指纹时拒绝。
        #expect(
            AndroidLiveControlGate.evaluate(environment: [
                "FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED": "1",
                "FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR": "http://127.0.0.1:18765"
            ]) == .failure(.targetFingerprintMissing)
        )

        // 4. 全部满足时通过门控，且仍强制核对唯一真机指纹。
        let identity = DeviceIdentityToken(verifiedIdentifier: "AUTH-TEST-SERIAL")
        let gate = try AndroidLiveControlGate.evaluate(environment: [
            "FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED": "1",
            "FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR": "http://127.0.0.1:18765",
            "FLYN_LIVE_ANDROID_TARGET_FINGERPRINT": identity.redactedFingerprint
        ]).get()
        try gate.verifyTargetDevice(identity)

        let otherIdentity = DeviceIdentityToken(verifiedIdentifier: "OTHER-SERIAL")
        #expect(throws: AndroidLiveControlGate.GateRejection.deviceFingerprintMismatch(
            expected: identity.redactedFingerprint,
            actual: otherIdentity.redactedFingerprint
        )) {
            try gate.verifyTargetDevice(otherIdentity)
        }
    }

    @Test("反例回归：拖出画面松手、任务取消、滑动越界均发有效尺寸 ACTION_CANCEL，且切仅投屏后视频持续解码不冻结")
    func androidCounterexampleRegressionCancelDimensionsTaskCancelAndViewOnlyVideoContinuity() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-android-counterex-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let size = PixelSize(width: 496, height: 1080)
        let (cfg, key) = try #require(ControlledOfflineFixture.encodeAnnexBConfigAndKeyframe(size: size))
        var stream = ControlledOfflineFixture.makeScrcpy501Header(name: "PMW110-Reg", codec: ScrcpyProtocol.codecIDH264, width: 496, height: 1080)
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfg))
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: key))

        let mockServer = MockControlledScrcpyServer()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: stream))
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-PMW110-REG")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "PMW110", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
            supervisor: supervisor,
            adbExecutor: ControlledMockAdbExecutor(),
            initialScreenLockState: .unlocked
        )
        _ = try await driver.start()
        for _ in 0..<40 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }

        let router = InputRouter()
        router.register(session: driver.session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 496, height: 1080))

        // 1. 拖出有效画面外松手（InputRouter.endGesture 产生 .touchCancel）必须携带真实尺寸 496×1080，绝不退化为 1×1。
        mockServer.resetControlBytes()
        let (dragID, dragDown) = router.beginGesture(on: record.id, viewPoint: CGPoint(x: 200, y: 300), viewport: viewport)
        #expect(dragDown.wasDispatched)
        let activeDrag = try #require(dragID)
        #expect(router.updateGesture(gestureID: activeDrag, viewPoint: CGPoint(x: 240, y: 360), viewport: viewport).wasDispatched)
        #expect(router.endGesture(gestureID: activeDrag, viewPoint: CGPoint(x: 600, y: 360), viewport: viewport).wasDispatched)

        let dragBytes = await mockServer.waitForControlBytes(atLeast: 96)
        let dragMsgs = try ScrcpyControlDecoder.decodeAll(dragBytes)
        #expect(dragMsgs.count == 3)
        if case .injectTouch(let act, _, let pt, _, _, _) = dragMsgs[2] {
            #expect(act == ScrcpyControlEncoder.androidActionCancel)
            #expect(pt == VideoPixelPoint(x: 240, y: 360, videoWidth: 496, videoHeight: 1080))
        } else {
            Issue.record("拖出边界松手应发出有效尺寸 ACTION_CANCEL，实际：\(dragMsgs)")
        }

        // 2. 长按停留中途收到 CancellationError：自动发 ACTION_CANCEL 并清理手势状态，不留按下态。
        mockServer.resetControlBytes()
        do {
            _ = try await AndroidControlSequencer.performLongPress(
                router: router,
                session: driver.session,
                viewPoint: CGPoint(x: 180, y: 420),
                viewport: viewport,
                durationMilliseconds: 750
            ) { _ in
                throw CancellationError()
            }
            Issue.record("预期抛出 CancellationError")
        } catch is CancellationError {
            // expected
        }
        let cancelHoldBytes = await mockServer.waitForControlBytes(atLeast: 64)
        let cancelHoldMsgs = try ScrcpyControlDecoder.decodeAll(cancelHoldBytes)
        #expect(cancelHoldMsgs.count == 2)
        if case .injectTouch(let a1, _, let pt1, _, _, _) = cancelHoldMsgs[1] {
            #expect(a1 == ScrcpyControlEncoder.androidActionCancel)
            #expect(pt1 == VideoPixelPoint(x: 180, y: 420, videoWidth: 496, videoHeight: 1080))
        } else {
            Issue.record("取消长按应发出 ACTION_CANCEL，实际：\(cancelHoldMsgs)")
        }
        #expect(driver.session.inputExecutor.hasActiveGesture == false)

        // 3. 滑动中途坐标越界：立即中止并发送 ACTION_CANCEL，避免真机手指卡在按下态。
        mockServer.resetControlBytes()
        let oobSwipe = try await AndroidControlSequencer.performSwipe(
            router: router,
            deviceID: record.id,
            from: CGPoint(x: 248, y: 540),
            to: CGPoint(x: 900, y: 540),
            viewport: viewport,
            steps: 4,
            durationMilliseconds: 200,
            sleeper: { _ in }
        )
        #expect(oobSwipe.downResult.wasDispatched)
        #expect(!oobSwipe.wasFullyDispatched)
        #expect(driver.session.inputExecutor.hasActiveGesture == false)
        // 第一步仍在画面内，第二步越界。等齐 DOWN、MOVE、CANCEL，避免只读到前两包。
        let oobSwipeBytes = await mockServer.waitForControlBytes(atLeast: 3 * ScrcpyControlEncoder.touchEventPacketLength)
        let oobSwipeMsgs = try ScrcpyControlDecoder.decodeAll(oobSwipeBytes)
        #expect(oobSwipeMsgs.count == 3)
        if case .injectTouch(let lastAct, _, let lastPt, _, _, _) = oobSwipeMsgs.last {
            #expect(lastAct == ScrcpyControlEncoder.androidActionCancel)
            #expect(lastPt.videoWidth == 496 && lastPt.videoHeight == 1080)
        } else {
            Issue.record("滑动越界中止后末包应为 ACTION_CANCEL，实际：\(oobSwipeMsgs)")
        }

        // 4. 切换仅投屏（递增 session.generation）后，新到达的视频帧仍持续硬件解码不冻结，且切回可控后正常恢复。
        let framesBeforeViewOnly = driver.decoder.metrics.decodedFrames
        await driver.setViewOnly(true)
        let genAfterViewOnly = await driver.session.currentSessionKey().generation
        #expect(mockServer.pushVideoChunk(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: false, isKeyframe: true, payload: key)))

        for _ in 0..<40 {
            if driver.decoder.metrics.decodedFrames > framesBeforeViewOnly,
               driver.frameSlot.readLatest()?.snapshot.session.generation == genAfterViewOnly {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.decoder.metrics.decodedFrames > framesBeforeViewOnly)
        #expect(driver.frameSlot.readLatest()?.snapshot.session.generation == genAfterViewOnly)

        await driver.setViewOnly(false)
        // 新控制连接挂载后必须先收到当前连接纪元的真实新帧，未核对新帧前点击必须拒绝。
        #expect(!router.sendTap(to: record.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport).wasDispatched)
        #expect(mockServer.pushVideoChunk(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 50_000, isConfig: false, isKeyframe: true, payload: key)))
        for _ in 0..<40 {
            let permit = driver.session.currentPermitSnapshot
            if permit.controlState.isReady && permit.isInputAuthorized { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        mockServer.resetControlBytes()
        #expect(router.sendTap(to: record.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport).wasDispatched)
        let resumedBytes = await mockServer.waitForControlBytes(atLeast: 64)
        #expect(resumedBytes.count == 64)

        let stopReport = await driver.stop()
        #expect(stopReport.decodeErrors == 0)
        #expect(stopReport.reverseRemoved == true)
    }

    @Test("PR 3a 安全门禁：ScrcpySessionDriver 默认锁屏态 .unknown fail-closed，显式解锁后放行、锁屏立即阻断")
    func androidDriverDefaultsToUnknownScreenLockFailClosed() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-android-lock-default-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let size = PixelSize(width: 496, height: 1080)
        let (cfg, key) = try #require(ControlledOfflineFixture.encodeAnnexBConfigAndKeyframe(size: size))
        var stream = ControlledOfflineFixture.makeScrcpy501Header(name: "PMW110-Lock", codec: ScrcpyProtocol.codecIDH264, width: 496, height: 1080)
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfg))
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: key))

        let mockServer = MockControlledScrcpyServer()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: stream))
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-PMW110-LOCK")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "PMW110", transport: .usb)

        // 不传 initialScreenLockState：默认必须为 .unknown（fail-closed）
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
            supervisor: supervisor,
            adbExecutor: ControlledMockAdbExecutor()
        )
        _ = try await driver.start()
        for _ in 0..<40 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.session.currentPermitSnapshot.screenLockState == .defaultUnknown)

        let router = InputRouter()
        router.register(session: driver.session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 496, height: 1080))

        // 1. .unknown 态必须阻断点按，控制套接字收到 0 字节
        let blockedUnknown = router.sendTap(to: record.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport)
        #expect(blockedUnknown == .rejected(.screenLocked(state: .defaultUnknown)))
        try? await Task.sleep(for: .milliseconds(20))
        #expect(mockServer.snapshotControlBytes().isEmpty)

        // 2. 显式报告 .unlocked 后，点击正常发送 64 字节
        driver.session.setScreenLockState(.unlocked)
        let okTap = router.sendTap(to: record.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport)
        #expect(okTap.wasDispatched)
        let bytes = await mockServer.waitForControlBytes(atLeast: 64)
        #expect(bytes.count == 64)

        // 3. 切回 .locked 后立即撤权并阻断，0 新增字节
        driver.session.setScreenLockState(.locked(reason: "测试锁屏"))
        let blockedLocked = router.sendTap(to: record.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport)
        #expect(!blockedLocked.wasDispatched)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(mockServer.snapshotControlBytes().count == 64)

        _ = await driver.stop()
    }

    @Test("PR 3a 控制连接三态语义：ScrcpyControlConnection 区分 .committed / .notSent / .deliveryUnknown 且故障后永久关闭")
    func scrcpyControlConnectionThreeStateOutcomeAndOneWayClose() async throws {
        // 1. 真实 AF_UNIX socketpair：正常发送返回 .committed，对端关闭后 0 字节失败归类为 .notSent 并永久关闭
        var pair: [Int32] = [-1, -1]
        try #require(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer {
            if pair[0] >= 0 { Darwin.close(pair[0]) }
            if pair[1] >= 0 { Darwin.close(pair[1]) }
        }

        let conn1 = ScrcpyControlConnection(fileDescriptor: pair[0], sendTimeoutMilliseconds: 50)
        let record = DeviceRecord(platform: .android, displayName: "SocketPair", transport: .usb)
        let session = DeviceSession(
            record: record,
            isViewOnly: false,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: .androidTouchOnly(),
            initialScreenLockState: .unlocked,
            initialConnection: conn1
        )
        let key = await session.currentSessionKey()
        let epoch1 = await session.currentConnectionEpoch()
        _ = await session.acceptFrameMetadata(session: key, frameID: 1, sourceSize: PixelSize(width: 496, height: 1080), orientation: .portrait0)
        #expect(await session.enableControl(capabilities: .androidTouchOnly(), expectedSession: key, expectedConnectionEpoch: epoch1))

        let router = InputRouter()
        router.register(session: session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 496, height: 1080))
        try #require(router.sendTap(to: record.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport).wasDispatched)

        var recvTimeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = Darwin.setsockopt(pair[1], SOL_SOCKET, SO_RCVTIMEO, &recvTimeout, socklen_t(MemoryLayout<timeval>.size))
        var recvBuf = [UInt8](repeating: 0, count: 64)
        var totalReceived = 0
        while totalReceived < 64 {
            let n = recvBuf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(pair[1], base.advanced(by: totalReceived), 64 - totalReceived, 0)
            }
            if n > 0 {
                totalReceived += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        #expect(totalReceived == 64)

        // 关闭对端后再次点按：0 字节写出触发 EPIPE -> .notSent -> 连接永久关闭、撤权并进入故障态
        Darwin.close(pair[1])
        pair[1] = -1
        let failNotSent = router.sendTap(to: record.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport)
        #expect(!failNotSent.wasDispatched)
        #expect(conn1.isOpen == false)
        #expect(session.currentPermitSnapshot.activeConnectionID == nil)
        #expect(session.currentPermitSnapshot.isInputAuthorized == false)
        #expect(session.currentPermitSnapshot.connectionEpoch > epoch1)

        // 2. 中途部分/跨包写入失败（第 1 包 32B 已写出、第 2 包 EAGAIN/ETIMEDOUT）-> .deliveryUnknown 并永久关闭
        var pair2: [Int32] = [-1, -1]
        try #require(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair2) == 0)
        defer {
            if pair2[0] >= 0 { Darwin.close(pair2[0]) }
            if pair2[1] >= 0 { Darwin.close(pair2[1]) }
        }
        let callIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
        let partialConn = ScrcpyControlConnection(fileDescriptor: pair2[0], sendTimeoutMilliseconds: 50) { _, _, len in
            let step = callIndex.withLock { c -> Int in
                c += 1
                return c
            }
            if step == 1 {
                // 模拟第 1 包仅成功写出前 16 字节后遭遇中断
                return min(16, len)
            }
            errno = EPIPE
            return -1
        }
        let epoch2 = try #require(session.attachControlConnection(partialConn))
        _ = await session.acceptFrameMetadata(session: key, frameID: 2, sourceSize: PixelSize(width: 496, height: 1080), orientation: .portrait0)
        #expect(await session.enableControl(capabilities: .androidTouchOnly(), expectedSession: key, expectedConnectionEpoch: epoch2))
        let preGrant = session.currentPermitSnapshot
        #expect(await session.grantInputAuthorization(
            owner: .localUser,
            expectedSession: preGrant.session,
            expectedConnectionEpoch: preGrant.connectionEpoch,
            expectedAuthorizationSequence: preGrant.authorizationSequence
        ) != nil)

        let partialRes = router.sendTap(to: record.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport)
        if case .deliveryUnknown(_, let connID, let msg) = partialRes {
            #expect(connID == partialConn.connectionID)
            #expect(msg.contains("16"))
        } else {
            Issue.record("部分写入中断预期触发 .deliveryUnknown，实际：\(partialRes)")
        }
        #expect(partialConn.isOpen == false)
        #expect(session.currentPermitSnapshot.activeConnectionID == nil)
        #expect(session.currentPermitSnapshot.isInputAuthorized == false)
        #expect(session.currentPermitSnapshot.connectionEpoch > epoch2)
        if case .fault = session.currentPermitSnapshot.controlState {} else {
            Issue.record("部分写入中断后控制态应进入 .fault，实际：\(session.currentPermitSnapshot.controlState)")
        }
    }

    @Test("PR #35 Round 1 回归（P0-1 / P1-1）：显式撤权、显式禁控及锁屏污染后严禁借新帧或 setViewOnly(false) 复活控制")
    func pr35Round1RevokeDisableAndLockContaminationNeverResurrect() async throws {
        let size = PixelSize(width: 496, height: 1080)
        let (cfg, key) = try #require(ControlledOfflineFixture.encodeAnnexBConfigAndKeyframe(size: size))
        var stream = ControlledOfflineFixture.makeScrcpy501Header(name: "PMW110-R1", codec: ScrcpyProtocol.codecIDH264, width: 496, height: 1080)
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfg))
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: key))
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 496, height: 1080))

        // 场景 A（P0-1-1）：setViewOnly(true -> false) 后显式 revokeInputAuthorization，新关键帧到达后绝不重新授权
        do {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-r1-p01a-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }
            let mockServer = MockControlledScrcpyServer()
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: stream))
            let id = DeviceIdentityToken(verifiedIdentifier: "MOCK-R1-P01A")
            let rec = DeviceRecord(platform: .android, verifiedIdentity: id, displayName: "P01A", transport: .usb)
            let driver = ScrcpySessionDriver(
                record: rec, identity: id, isViewOnly: false,
                configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
                supervisor: supervisor, adbExecutor: ControlledMockAdbExecutor(), initialScreenLockState: .unlocked
            )
            _ = try await driver.start()
            for _ in 0..<40 { if driver.frameSlot.readLatest() != nil { break }; try? await Task.sleep(for: .milliseconds(25)) }

            await driver.setViewOnly(true)
            await driver.setViewOnly(false)
            let revokedSeq = await driver.session.revokeInputAuthorization()
            mockServer.resetControlBytes()
            #expect(mockServer.pushVideoChunk(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: false, isKeyframe: true, payload: key)))
            try? await Task.sleep(for: .milliseconds(120))

            let permit = driver.session.currentPermitSnapshot
            #expect(permit.isInputAuthorized == false)
            #expect(permit.authorizationSequence == revokedSeq)
            let router = InputRouter()
            router.register(session: driver.session)
            #expect(!router.sendTap(to: rec.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport).wasDispatched)
            #expect(mockServer.snapshotControlBytes().isEmpty)
            _ = await driver.stop()
        }

        // 场景 B（P0-1-2）：启动期间控制通道已接通、流头尚未到达前显式 disableControl，流头到达后严禁覆盖禁控
        do {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-r1-p01b-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }
            let headerOnly = ControlledOfflineFixture.makeScrcpy501Header(name: "PMW110-Boot", codec: ScrcpyProtocol.codecIDH264, width: 496, height: 1080)
            let sendHeaderSem = DispatchSemaphore(value: 0)
            let keepOpenSem = DispatchSemaphore(value: 0)
            defer { sendHeaderSem.signal(); keepOpenSem.signal() }
            let receivedControl = OSAllocatedUnfairLock<Data>(initialState: Data())

            final class BootMockBackend: ProcessExecutionBackend, @unchecked Sendable {
                let onLaunch: @Sendable (UInt16) -> Void
                init(onLaunch: @escaping @Sendable (UInt16) -> Void) { self.onLaunch = onLaunch }
                func launch(
                    spec: ProcessLaunchSpec,
                    onStdoutLine: @escaping @Sendable (Data) -> Void,
                    onStderrLine: @escaping @Sendable (String) -> Void,
                    onExit: @escaping @Sendable (Int32) -> Void
                ) throws -> any ManagedProcessHandle {
                    if let port = spec.localPorts.first { onLaunch(port) }
                    final class H: ManagedProcessHandle, @unchecked Sendable {
                        let pid: Int32 = 9101; let processGroupID: Int32 = 9101; let startTimeUnixMicros: Int64 = 1
                        var isRunning: Bool { true }
                        func writeStdin(_ data: Data) throws {}
                        func closeStdin() {}
                        func terminateGracefully() {}
                        func killProcessGroup() {}
                    }
                    return H()
                }
                func processStartTimeUnixMicros(pid: Int32) -> Int64? { nil }
                func terminateOrphan(pid: Int32, processGroupID: Int32) -> Bool { false }
                func removeTempFile(atPath path: String) {}
            }

            let backend = BootMockBackend { port in
                DispatchQueue.global().async {
                    func dial(_ p: UInt16) -> Int32 {
                        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
                        var addr = sockaddr_in()
                        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                        addr.sin_family = sa_family_t(AF_INET)
                        addr.sin_port = p.bigEndian
                        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
                        let ok = withUnsafePointer(to: &addr) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                        if ok != 0 { Darwin.close(fd); return -1 }
                        return fd
                    }
                    let vFD = dial(port)
                    let cFD = dial(port)
                    guard vFD >= 0, cFD >= 0 else { return }
                    DispatchQueue.global().async {
                        var buf = [UInt8](repeating: 0, count: 256)
                        while true {
                            let n = buf.withUnsafeMutableBytes { Darwin.recv(cFD, $0.baseAddress, $0.count, 0) }
                            if n > 0 {
                                let chunk = Data(buf[0..<n])
                                receivedControl.withLock { $0.append(chunk) }
                            } else {
                                break
                            }
                        }
                        Darwin.close(cFD)
                    }
                    _ = sendHeaderSem.wait(timeout: .now() + 5)
                    _ = headerOnly.withUnsafeBytes { Darwin.send(vFD, $0.baseAddress, headerOnly.count, 0) }
                    _ = keepOpenSem.wait(timeout: .now() + 5)
                    Darwin.close(vFD)
                }
            }

            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
            let id = DeviceIdentityToken(verifiedIdentifier: "MOCK-R1-P01B")
            let rec = DeviceRecord(platform: .android, verifiedIdentity: id, displayName: "P01B", transport: .usb)
            let driver = ScrcpySessionDriver(
                record: rec, identity: id, isViewOnly: false,
                configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
                supervisor: supervisor, adbExecutor: ControlledMockAdbExecutor(), initialScreenLockState: .unlocked
            )
            let startTask = Task { try await driver.start() }
            for _ in 0..<80 {
                if driver.isControlConnected { break }
                try? await Task.sleep(for: .milliseconds(15))
            }
            #expect(driver.isControlConnected == true)
            _ = await driver.session.disableControl(reason: "启动前人工禁控")
            sendHeaderSem.signal()
            _ = try await startTask.value

            #expect(driver.session.currentPermitSnapshot.controlState.isReady == false)
            #expect(driver.session.currentPermitSnapshot.isInputAuthorized == false)
            let router = InputRouter()
            router.register(session: driver.session)
            #expect(!router.sendTap(to: rec.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport).wasDispatched)
            try? await Task.sleep(for: .milliseconds(30))
            #expect(receivedControl.withLock { $0.isEmpty })
            keepOpenSem.signal()
            _ = await driver.stop()
        }

        // 场景 C（P0-1-3 & P1-1）：显式禁控后切仅投屏再恢复、以及手势期间锁屏污染关闭连接后解锁再 setViewOnly(false) 均不得复活控制通道
        do {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-r1-p11-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }
            let mockServer = MockControlledScrcpyServer()
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: stream))
            let id = DeviceIdentityToken(verifiedIdentifier: "MOCK-R1-P11")
            let rec = DeviceRecord(platform: .android, verifiedIdentity: id, displayName: "P11", transport: .usb)
            let driver = ScrcpySessionDriver(
                record: rec, identity: id, isViewOnly: false,
                configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
                supervisor: supervisor, adbExecutor: ControlledMockAdbExecutor(), initialScreenLockState: .unlocked
            )
            _ = try await driver.start()
            for _ in 0..<40 { if driver.frameSlot.readLatest() != nil { break }; try? await Task.sleep(for: .milliseconds(25)) }

            let router = InputRouter()
            router.register(session: driver.session)
            // 按下建立活跃手势，随后锁屏触发内核污染关闭连接
            let (_, downRes) = router.beginGesture(on: rec.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport)
            #expect(downRes.wasDispatched)
            _ = await mockServer.waitForControlBytes(atLeast: 32)
            driver.session.setScreenLockState(.locked(reason: "手势期间锁屏"))
            #expect(driver.isControlConnected == false)

            // 解锁后调用 setViewOnly(false) 并推入新帧：被污染的底层 FD 必须永久退役，绝不重新挂载或继续写入
            driver.session.setScreenLockState(.unlocked)
            await driver.setViewOnly(false)
            #expect(driver.isControlConnected == false)
            #expect(mockServer.pushVideoChunk(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: false, isKeyframe: true, payload: key)))
            try? await Task.sleep(for: .milliseconds(100))
            #expect(driver.isControlConnected == false)
            #expect(!router.sendTap(to: rec.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport).wasDispatched)
            #expect(mockServer.snapshotControlBytes().count == 32)
            _ = await driver.stop()
        }

        // 场景 D（P0-1-3）：显式 disableControl 后执行 setViewOnly(true -> false) + 新帧也不得复活
        do {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-r1-p01c-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }
            let mockServer = MockControlledScrcpyServer()
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: stream))
            let id = DeviceIdentityToken(verifiedIdentifier: "MOCK-R1-P01C")
            let rec = DeviceRecord(platform: .android, verifiedIdentity: id, displayName: "P01C", transport: .usb)
            let driver = ScrcpySessionDriver(
                record: rec, identity: id, isViewOnly: false,
                configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
                supervisor: supervisor, adbExecutor: ControlledMockAdbExecutor(), initialScreenLockState: .unlocked
            )
            _ = try await driver.start()
            for _ in 0..<40 { if driver.frameSlot.readLatest() != nil { break }; try? await Task.sleep(for: .milliseconds(25)) }

            _ = await driver.session.disableControl(reason: "显式禁控")
            await driver.setViewOnly(true)
            await driver.setViewOnly(false)
            mockServer.resetControlBytes()
            #expect(mockServer.pushVideoChunk(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: false, isKeyframe: true, payload: key)))
            try? await Task.sleep(for: .milliseconds(100))

            let router = InputRouter()
            router.register(session: driver.session)
            #expect(driver.isControlConnected == false)
            #expect(!router.sendTap(to: rec.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport).wasDispatched)
            #expect(mockServer.snapshotControlBytes().isEmpty)
            _ = await driver.stop()
        }

        // 场景 E（Round 2 P0-A）：进入仅投屏期间执行外部 revokeInputAuthorization 或 disableControl，退出仅投屏 + 新帧严禁恢复授权
        for disableInsteadOfRevoke in [false, true] {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-r2-p0a-\(disableInsteadOfRevoke)-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }
            let mockServer = MockControlledScrcpyServer()
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: stream))
            let id = DeviceIdentityToken(verifiedIdentifier: "MOCK-R2-P0A-\(disableInsteadOfRevoke)")
            let rec = DeviceRecord(platform: .android, verifiedIdentity: id, displayName: "P0A", transport: .usb)
            let driver = ScrcpySessionDriver(
                record: rec, identity: id, isViewOnly: false,
                configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
                supervisor: supervisor, adbExecutor: ControlledMockAdbExecutor(), initialScreenLockState: .unlocked
            )
            _ = try await driver.start()
            for _ in 0..<40 { if driver.frameSlot.readLatest() != nil { break }; try? await Task.sleep(for: .milliseconds(25)) }

            await driver.setViewOnly(true)
            if disableInsteadOfRevoke {
                _ = await driver.session.disableControl(reason: "仅投屏期间人工禁控")
            } else {
                _ = await driver.session.revokeInputAuthorization()
            }
            await driver.setViewOnly(false)
            mockServer.resetControlBytes()
            #expect(mockServer.pushVideoChunk(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: false, isKeyframe: true, payload: key)))
            try? await Task.sleep(for: .milliseconds(100))

            let router = InputRouter()
            router.register(session: driver.session)
            #expect(driver.isControlConnected == false)
            #expect(driver.session.currentPermitSnapshot.isInputAuthorized == false)
            #expect(!router.sendTap(to: rec.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport).wasDispatched)
            #expect(mockServer.snapshotControlBytes().isEmpty)
            _ = await driver.stop()
        }

        // 场景 F（Round 2 P1-B）：DOWN -> setViewOnly(true) -> 锁屏 -> 解锁 -> setViewOnly(false) + 新帧，绝不复用未闭合 FD
        do {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-r2-p1b-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }
            let mockServer = MockControlledScrcpyServer()
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: stream))
            let id = DeviceIdentityToken(verifiedIdentifier: "MOCK-R2-P1B")
            let rec = DeviceRecord(platform: .android, verifiedIdentity: id, displayName: "P1B", transport: .usb)
            let driver = ScrcpySessionDriver(
                record: rec, identity: id, isViewOnly: false,
                configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
                supervisor: supervisor, adbExecutor: ControlledMockAdbExecutor(), initialScreenLockState: .unlocked
            )
            _ = try await driver.start()
            for _ in 0..<40 { if driver.frameSlot.readLatest() != nil { break }; try? await Task.sleep(for: .milliseconds(25)) }

            let router = InputRouter()
            router.register(session: driver.session)
            let (_, downRes) = router.beginGesture(on: rec.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport)
            #expect(downRes.wasDispatched)
            _ = await mockServer.waitForControlBytes(atLeast: 32, timeoutMs: 3000)
            await driver.setViewOnly(true)
            driver.session.setScreenLockState(.locked(reason: "仅投屏期间锁屏"))
            driver.session.setScreenLockState(.unlocked)
            await driver.setViewOnly(false)
            #expect(mockServer.pushVideoChunk(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: false, isKeyframe: true, payload: key)))
            try? await Task.sleep(for: .milliseconds(100))

            #expect(driver.isControlConnected == false)
            #expect(!router.sendTap(to: rec.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport).wasDispatched)
            #expect(mockServer.snapshotControlBytes().count == 32)
            _ = await driver.stop()
        }

        // 场景 G（PR 3b 收口原 PR #35 Round 3 P1）：重复 setViewOnly(true) 保持幂等可恢复，期间夹杂外部撤权仍必阻断
        for revokeBetweenDuplicates in [false, true] {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-r3-dupvo-\(revokeBetweenDuplicates)-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }
            let mockServer = MockControlledScrcpyServer()
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: stream))
            let id = DeviceIdentityToken(verifiedIdentifier: "MOCK-R3-DUPVO-\(revokeBetweenDuplicates ? "1" : "0")")
            let rec = DeviceRecord(platform: .android, verifiedIdentity: id, displayName: "DupVO-Android", transport: .usb)
            let driver = ScrcpySessionDriver(
                record: rec, identity: id, isViewOnly: false,
                configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
                supervisor: supervisor, adbExecutor: ControlledMockAdbExecutor(), initialScreenLockState: .unlocked
            )
            _ = try await driver.start()
            for _ in 0..<40 {
                if driver.frameSlot.readLatest() != nil && driver.session.currentPermitSnapshot.isInputAuthorized { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            #expect(driver.session.currentPermitSnapshot.isInputAuthorized == true)

            await driver.setViewOnly(true)
            let genAfterFirst = await driver.session.currentSessionKey().generation
            let authAfterFirst = driver.session.currentPermitSnapshot.authorizationSequence
            if revokeBetweenDuplicates {
                _ = await driver.session.revokeInputAuthorization()
            }
            // 第二次重复进入仅投屏：必须幂等，不推进代次与内部授权序号，也不误伤健康暂停资格
            await driver.setViewOnly(true)
            #expect(await driver.session.currentSessionKey().generation == genAfterFirst)
            if !revokeBetweenDuplicates {
                #expect(driver.session.currentPermitSnapshot.authorizationSequence == authAfterFirst)
            }

            await driver.setViewOnly(false)
            #expect(mockServer.pushVideoChunk(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: false, isKeyframe: true, payload: key)))
            for _ in 0..<40 {
                if !revokeBetweenDuplicates && driver.session.currentPermitSnapshot.isInputAuthorized { break }
                try? await Task.sleep(for: .milliseconds(25))
            }

            let router = InputRouter()
            router.register(session: driver.session)
            let tapRes = router.sendTap(to: rec.id, viewPoint: CGPoint(x: 248, y: 540), viewport: viewport)
            if revokeBetweenDuplicates {
                #expect(driver.isControlConnected == false)
                #expect(driver.session.currentPermitSnapshot.isInputAuthorized == false)
                #expect(!tapRes.wasDispatched)
                #expect(mockServer.snapshotControlBytes().isEmpty)
            } else {
                #expect(driver.isControlConnected == true)
                #expect(driver.session.currentPermitSnapshot.isInputAuthorized == true)
                #expect(tapRes.wasDispatched)
                let bytes = await mockServer.waitForControlBytes(atLeast: 64)
                #expect(bytes.count == 64)
            }
            _ = await driver.stop()
        }
    }

    @Test("PR #35 Round 1 回归（P0-2）：同数据块中紧跟竖屏关键帧的横屏旋转通知绝不被排队旧方向帧解冻")
    func pr35Round1QueuedPortraitFrameCannotUnfreezeLandscapeRotation() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-r1-p02-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let portraitSize = PixelSize(width: 496, height: 1080)
        let landscapeSize = PixelSize(width: 1080, height: 496)
        let (pCfg, pKey) = try #require(ControlledOfflineFixture.encodeAnnexBConfigAndKeyframe(size: portraitSize))
        let (lCfg, lKey) = try #require(ControlledOfflineFixture.encodeAnnexBConfigAndKeyframe(size: landscapeSize))

        // 同一初始数据块内紧跟竖屏配置+关键帧立即发送横屏尺寸通知，但不发送横屏关键帧！
        var initialChunk = ControlledOfflineFixture.makeScrcpy501Header(name: "PMW110-RotRace", codec: ScrcpyProtocol.codecIDH264, width: 496, height: 1080)
        initialChunk.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: pCfg))
        initialChunk.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: pKey))
        initialChunk.append(ScrcpyStreamDemuxer.encodeSessionPacket(width: 1080, height: 496, clientResized: false))

        let mockServer = MockControlledScrcpyServer()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: mockServer.makeBackend(initialStream: initialChunk))
        let id = DeviceIdentityToken(verifiedIdentifier: "MOCK-R1-P02")
        let rec = DeviceRecord(platform: .android, verifiedIdentity: id, displayName: "RotRace", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: rec, identity: id, isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-scrcpy-server"),
            supervisor: supervisor, adbExecutor: ControlledMockAdbExecutor(), initialScreenLockState: .unlocked
        )
        _ = try await driver.start()
        try? await Task.sleep(for: .milliseconds(150))

        // 在真实横屏关键帧到达前，必须保持冻结状态，点击绝不得按旧竖屏 496×1080 写出任何字节！
        let frozenSnap = driver.session.currentPermitSnapshot
        #expect(frozenSnap.geometryFreezeEpoch >= 1)
        #expect(frozenSnap.videoInputFrozen == true)

        let router = InputRouter()
        router.register(session: driver.session)
        let blocked = router.sendTap(
            to: rec.id,
            viewPoint: CGPoint(x: 248, y: 540),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 496, height: 1080))
        )
        #expect(!blocked.wasDispatched)
        #expect(mockServer.snapshotControlBytes().isEmpty)

        // 真正推入横屏关键帧后才解冻并按 1080×496 坐标系精确写入
        var landscapeChunk = Data()
        landscapeChunk.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: true, isKeyframe: false, payload: lCfg))
        landscapeChunk.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 50_000, isConfig: false, isKeyframe: true, payload: lKey))
        #expect(mockServer.pushVideoChunk(landscapeChunk))
        for _ in 0..<60 {
            let snap = driver.session.currentPermitSnapshot
            if !snap.videoInputFrozen
                && snap.controlState.isReady
                && snap.latestFrame?.sourceSize == landscapeSize { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.session.currentPermitSnapshot.videoInputFrozen == false)
        #expect(driver.session.currentPermitSnapshot.controlState.isReady == true)
        #expect(driver.session.currentPermitSnapshot.latestFrame?.sourceSize == landscapeSize)
        #expect(router.sendTap(
            to: rec.id,
            viewPoint: CGPoint(x: 540, y: 248),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 1080, height: 496))
        ).wasDispatched)
        let bytes = await mockServer.waitForControlBytes(atLeast: 64)
        let decoded = try ScrcpyControlDecoder.decodeAll(bytes)
        if case .injectTouch(_, _, let pt, _, _, _) = decoded.first {
            #expect(pt.videoWidth == 1080 && pt.videoHeight == 496)
        } else {
            Issue.record("预期横屏点按解码为 1080×496，实际：\(decoded)")
        }

        _ = await driver.stop()
    }

    /// 真机有控输入验证入口（默认严格关闭；须同时提供用户明确授权开关、本机回环测试页采集器与目标设备脱敏指纹，
    /// 且在发送任何真机输入前先通过 `/api/status` 核验无敏感测试页已处于手机前台可见）。
    @Test(
        "真机有控输入验证（默认关闭：需用户明确授权 + 无敏感测试页前台就绪 + 唯一目标设备指纹匹配）",
        .enabled(if:
            ProcessInfo.processInfo.environment["FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED"] == "1"
            && ProcessInfo.processInfo.environment["FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR"] != nil
            && ProcessInfo.processInfo.environment["FLYN_LIVE_ANDROID_TARGET_FINGERPRINT"] != nil
        )
    )
    func liveControlledAndroidInputValidationPreflightAndHarness() async throws {
        let gate = try AndroidLiveControlGate.evaluate().get()

        // 1. 探测本地环境与唯一已授权真机，核对脱敏指纹（所有前置门禁均使用 try #require 强制终止，严禁失败后继续下发）。
        let env = await AdbDeviceDiscovery.probeEnvironmentAndDevices()
        try #require(env.isScrcpyReady, "Android 环境未就绪：\(env.statusMessage)")
        let readyDevices = env.devices.filter { $0.state == .device }
        try #require(readyDevices.count == 1, "仅允许连接唯一一台授权测试机，当前数量：\(readyDevices.count)")
        let target = try #require(readyDevices.first)
        try gate.verifyTargetDevice(target.identity)

        // 2. 启动任何有控连接前，先核验无敏感测试页正在手机前台运行且心跳新鲜。
        let statusURL = gate.collectorBaseURL.appendingPathComponent("api/status")
        let (statusData, statusResp) = try await URLSession.shared.data(from: statusURL)
        let httpResp = try #require(statusResp as? HTTPURLResponse)
        try #require(httpResp.statusCode == 200, "采集器状态查询失败：HTTP \(httpResp.statusCode)")
        let statusJSON = try #require(JSONSerialization.jsonObject(with: statusData) as? [String: Any])
        let pageReady = (statusJSON["ready"] as? Bool) == true
        let pageVisible = (statusJSON["visible"] as? Bool) == true
        try #require(pageReady && pageVisible, "未检测到无敏感测试页在前台就绪，拒绝向真机发送任何输入")

        let adbPath = try #require(env.adbPath)
        let serverPath = try #require(env.scrcpyServerPath)
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-live-android-ctrl-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL)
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
            isViewOnly: false,
            configuration: config,
            supervisor: supervisor,
            initialScreenLockState: .unlocked
        )

        let startReport = try await driver.start()
        do {
            try #require(startReport.controlConnected == true, "scrcpy 控制通道未建连，拒绝发送输入")

            for _ in 0..<240 {
                if driver.frameSlot.readLatest() != nil { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let firstFrame = try #require(driver.frameSlot.readLatest(), "6 秒内未收到 VideoToolbox 首帧")
            let videoSize = firstFrame.snapshot.sourceSize
            let viewport = SurfaceViewport(boundsSize: CGSize(width: videoSize.width, height: videoSize.height))
            let router = InputRouter()
            router.register(session: driver.session)

            // 仅执行单次中心点按探针以核对控制链路贯通；完整 20 次核心动作、流中旋转与 5×5×3 网格按验证方案分阶段执行。
            let centerPt = CGPoint(x: Double(videoSize.width) * 0.5, y: Double(videoSize.height) * 0.5)
            let tapResult = try await AndroidControlSequencer.performTap(
                router: router,
                deviceID: record.id,
                viewPoint: centerPt,
                viewport: viewport,
                contactMilliseconds: 60
            )
            #expect(tapResult.wasFullyDispatched)
        } catch {
            _ = await driver.stop()
            throw error
        }

        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
        #expect(stopReport.decodeErrors == 0)
        #expect(await supervisor.runningEntries().isEmpty)
    }

    /// 真机有控输入全量验证（T1–T9：点按 20×、长按 20× + 中途撤权、四向滑动 20×、返回 10×、Home 10×、流中旋转 3 轮含拖动中旋转、横竖屏 5×5×3 精度 = 150 点 + 16 留白拒点）。
    /// 默认严格关闭：除三项门控环境变量外，还须显式设置 `FLYN_LIVE_ANDROID_RUN_FULL_SUITE=1`。
    @Test(
        "真机有控输入全量实测（T1–T9，默认关闭：需用户授权 + 无敏感测试页前台就绪 + 显式开启 FULL_SUITE）",
        .enabled(if:
            ProcessInfo.processInfo.environment["FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED"] == "1"
            && ProcessInfo.processInfo.environment["FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR"] != nil
            && ProcessInfo.processInfo.environment["FLYN_LIVE_ANDROID_TARGET_FINGERPRINT"] != nil
            && ProcessInfo.processInfo.environment["FLYN_LIVE_ANDROID_RUN_FULL_SUITE"] == "1"
        )
    )
    func liveControlledAndroidFullValidationSuite() async throws {
        let gate = try AndroidLiveControlGate.evaluate().get()

        // 1. 严格预检（全部 try #require，不通过立即终止）。
        let env = await AdbDeviceDiscovery.probeEnvironmentAndDevices()
        try #require(env.isScrcpyReady, "Android 环境未就绪：\(env.statusMessage)")
        let readyDevices = env.devices.filter { $0.state == .device }
        try #require(readyDevices.count == 1, "仅允许连接唯一一台授权测试机，当前数量：\(readyDevices.count)")
        let target = try #require(readyDevices.first)
        try gate.verifyTargetDevice(target.identity)

        let adbPath = try #require(env.adbPath)
        let serverPath = try #require(env.scrcpyServerPath)
        let adbExec = ProcessAdbCommandExecutor()
        let serial = target.identity.unsafeRawValue

        func fetchStatus() async throws -> [String: Any] {
            let (data, resp) = try await URLSession.shared.data(from: gate.collectorBaseURL.appendingPathComponent("api/status"))
            let http = try #require(resp as? HTTPURLResponse)
            try #require(http.statusCode == 200)
            return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        func resetEvents() async throws {
            var req = URLRequest(url: gate.collectorBaseURL.appendingPathComponent("api/reset"))
            req.httpMethod = "POST"
            let (_, resp) = try await URLSession.shared.data(for: req)
            let http = try #require(resp as? HTTPURLResponse)
            try #require(http.statusCode == 200)
        }

        func fetchEvents(since seq: Int = 0) async throws -> [[String: Any]] {
            var comps = URLComponents(url: gate.collectorBaseURL.appendingPathComponent("api/events"), resolvingAgainstBaseURL: false)!
            comps.queryItems = [URLQueryItem(name: "since", value: "\(seq)")]
            let (data, resp) = try await URLSession.shared.data(from: comps.url!)
            let http = try #require(resp as? HTTPURLResponse)
            try #require(http.statusCode == 200)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return (json["events"] as? [[String: Any]]) ?? []
        }

        func waitForEvent(since seq: Int, kind: String, timeoutMs: Int = 2500) async throws -> [String: Any]? {
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
            while DispatchTime.now().uptimeNanoseconds < deadline {
                let events = try await fetchEvents(since: seq)
                if let match = events.first(where: { ($0["kind"] as? String) == kind }) {
                    return match
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            return nil
        }

        func waitForPageReady(expectedOrientation: String? = nil, timeoutMs: Int = 5000) async throws -> [String: Any] {
            let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
            var last: [String: Any] = [:]
            while DispatchTime.now().uptimeNanoseconds < deadline {
                if let st = try? await fetchStatus() {
                    last = st
                    let ready = (st["ready"] as? Bool) == true
                    let visible = (st["visible"] as? Bool) == true
                    let vp = st["viewport"] as? [String: Any]
                    let orient = vp?["orientation"] as? String
                    if ready && visible && (expectedOrientation == nil || orient == expectedOrientation) {
                        return st
                    }
                }
                try? await Task.sleep(for: .milliseconds(60))
            }
            return last
        }

        let initialStatus = try await fetchStatus()
        try #require((initialStatus["ready"] as? Bool) == true && (initialStatus["visible"] as? Bool) == true, "测试页未在前台就绪，拒绝启动")

        // 记录原始旋转设置以便无论成功或失败均恢复。
        let origAccRot = (try? await adbExec.run(adbPath: adbPath, arguments: ["-s", serial, "shell", "settings", "get", "system", "accelerometer_rotation"]))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? "1"
        let origUsrRot = (try? await adbExec.run(adbPath: adbPath, arguments: ["-s", serial, "shell", "settings", "get", "system", "user_rotation"]))?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"

        func restoreRotationSettings() async {
            _ = try? await adbExec.run(adbPath: adbPath, arguments: ["-s", serial, "shell", "settings", "put", "system", "user_rotation", origUsrRot])
            _ = try? await adbExec.run(adbPath: adbPath, arguments: ["-s", serial, "shell", "settings", "put", "system", "accelerometer_rotation", origAccRot])
        }

        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-live-android-full-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL)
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
            isViewOnly: false,
            configuration: config,
            supervisor: supervisor,
            initialScreenLockState: .unlocked
        )

        struct PageCalibration {
            let videoSize: PixelSize
            let innerWidth: Double
            let innerHeight: Double
            let sx: Double
            let sy: Double
            let originVideoX: Double
            let originVideoY: Double

            func videoNormalized(uPage: Double, vPage: Double) -> NormalizedPoint {
                let vx = originVideoX + uPage * innerWidth * sx
                let vy = originVideoY + vPage * innerHeight * sy
                return NormalizedPoint(
                    u: min(max(vx / Double(videoSize.width), 0.0), 1.0 - 1e-6),
                    v: min(max(vy / Double(videoSize.height), 0.0), 1.0 - 1e-6)
                )
            }

            func observedVideoPixel(clientX: Double, clientY: Double) -> (x: Double, y: Double) {
                (originVideoX + clientX * sx, originVideoY + clientY * sy)
            }
        }

        let connStart = DispatchTime.now().uptimeNanoseconds
        let startReport = try await driver.start()
        let connDone = DispatchTime.now().uptimeNanoseconds

        var summaryLines: [String] = []
        func logMetric(_ line: String) {
            summaryLines.append(line)
            print("[LIVE_ANDROID_CONTROL_REPORT] \(line)")
            fflush(stdout)
        }
        do {
            try #require(startReport.controlConnected == true, "控制通道未建连")

            var firstFrameAt: UInt64?
            for _ in 0..<240 {
                if driver.frameSlot.readLatest() != nil {
                    firstFrameAt = DispatchTime.now().uptimeNanoseconds
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let firstFrame = try #require(driver.frameSlot.readLatest(), "6 秒内未收到首帧")
            let connectMs = Double(connDone - connStart) / 1_000_000.0
            let firstFrameMs = Double((firstFrameAt ?? connDone) - connDone) / 1_000_000.0
            logMetric("T0_START model=\(startReport.serverDeviceName) codec=\(startReport.codec.rawValue) initialSize=\(firstFrame.snapshot.sourceSize.width)x\(firstFrame.snapshot.sourceSize.height) connectMs=\(String(format: "%.1f", connectMs)) firstFrameMs=\(String(format: "%.1f", firstFrameMs))")

            let router = InputRouter()
            router.register(session: driver.session)

            func calibrateActiveWebPage(expectedOrientation: String, p1: (Double, Double), p2: (Double, Double)) async throws -> PageCalibration {
                let frame = try #require(driver.session.currentSnapshot.latestFrame)
                let vSize = frame.sourceSize
                let vp = SurfaceViewport(boundsSize: CGSize(width: vSize.width, height: vSize.height))
                try await resetEvents()

                let pt1 = CGPoint(x: p1.0 * Double(vSize.width), y: p1.1 * Double(vSize.height))
                let r1 = try await AndroidControlSequencer.performTap(router: router, deviceID: record.id, viewPoint: pt1, viewport: vp, contactMilliseconds: 60)
                try #require(r1.wasFullyDispatched)
                let e1 = try #require(try await waitForEvent(since: 0, kind: "pointerup"), "校准点 1 未收到测试页回读")
                let seq1 = (e1["seq"] as? Int) ?? 0
                try? await Task.sleep(for: .milliseconds(100))

                let pt2 = CGPoint(x: p2.0 * Double(vSize.width), y: p2.1 * Double(vSize.height))
                let r2 = try await AndroidControlSequencer.performTap(router: router, deviceID: record.id, viewPoint: pt2, viewport: vp, contactMilliseconds: 60)
                try #require(r2.wasFullyDispatched)
                let e2 = try #require(try await waitForEvent(since: seq1, kind: "pointerup"), "校准点 2 未收到测试页回读")

                let cx1 = try #require(e1["clientX"] as? Double)
                let cy1 = try #require(e1["clientY"] as? Double)
                let cx2 = try #require(e2["clientX"] as? Double)
                let cy2 = try #require(e2["clientY"] as? Double)
                let vpInfo = try #require(e2["viewport"] as? [String: Any])
                let innerW = try #require(vpInfo["innerWidth"] as? Double)
                let innerH = try #require(vpInfo["innerHeight"] as? Double)
                let orient = (vpInfo["orientation"] as? String) ?? ""
                try #require(orient == expectedOrientation, "校准方向不符：期望 \(expectedOrientation)，实际 \(orient)")

                let x1 = floor(p1.0 * Double(vSize.width))
                let y1 = floor(p1.1 * Double(vSize.height))
                let x2 = floor(p2.0 * Double(vSize.width))
                let y2 = floor(p2.1 * Double(vSize.height))

                let sx = (x2 - x1) / (cx2 - cx1)
                let sy = (y2 - y1) / (cy2 - cy1)
                let originX = x1 - cx1 * sx
                let originY = y1 - cy1 * sy
                try #require(sx > 0.5 && sx < 4.0 && sy > 0.5 && sy < 4.0, "校准缩放异常 sx=\(sx) sy=\(sy)")

                return PageCalibration(
                    videoSize: vSize,
                    innerWidth: innerW,
                    innerHeight: innerH,
                    sx: sx,
                    sy: sy,
                    originVideoX: originX,
                    originVideoY: originY
                )
            }

            // T1: 动态校准测试页有效区域（兼容正常浏览器栏偏移与全屏模式，绝不硬编码偏移）
            let portraitCal = try await calibrateActiveWebPage(expectedOrientation: "portrait", p1: (0.35, 0.40), p2: (0.65, 0.65))
            logMetric("T1_CAL_PORTRAIT video=\(portraitCal.videoSize.width)x\(portraitCal.videoSize.height) inner=\(Int(portraitCal.innerWidth))x\(Int(portraitCal.innerHeight)) sx=\(String(format: "%.4f", portraitCal.sx)) sy=\(String(format: "%.4f", portraitCal.sy)) origin=(\(String(format: "%.1f", portraitCal.originVideoX)),\(String(format: "%.1f", portraitCal.originVideoY)))")

            // T2: 点按 × 20（竖屏）
            try await resetEvents()
            var lastSeq = 0
            let portraitViewport = SurfaceViewport(boundsSize: CGSize(width: portraitCal.videoSize.width, height: portraitCal.videoSize.height))
            var tapPassed = 0
            var tapDurations: [Double] = []
            var tapMaxDisp = 0.0
            for i in 0..<20 {
                let uPage = 0.20 + 0.60 * (Double(i % 5) / 4.0)
                let vPage = 0.20 + 0.60 * (Double(i / 5) / 3.0)
                let vNorm = portraitCal.videoNormalized(uPage: uPage, vPage: vPage)
                let viewPt = CGPoint(x: vNorm.u * Double(portraitCal.videoSize.width), y: vNorm.v * Double(portraitCal.videoSize.height))
                let res = try await AndroidControlSequencer.performTap(router: router, deviceID: record.id, viewPoint: viewPt, viewport: portraitViewport, contactMilliseconds: 60)
                if res.wasFullyDispatched, let ev = try await waitForEvent(since: lastSeq, kind: "pointerup") {
                    lastSeq = (ev["seq"] as? Int) ?? lastSeq
                    let dur = (ev["durationMs"] as? Double) ?? -1
                    let disp = (ev["displacementPx"] as? Double) ?? 999
                    let pType = (ev["pointerType"] as? String) ?? ""
                    tapDurations.append(dur)
                    tapMaxDisp = max(tapMaxDisp, disp)
                    if pType == "touch" && dur >= 0 && dur < 300 && disp < 5.0 {
                        tapPassed += 1
                    }
                }
                try? await Task.sleep(for: .milliseconds(90))
            }
            let sortedTapDurs = tapDurations.sorted()
            logMetric("T2_TAP passed=\(tapPassed)/20 durMinMs=\(String(format: "%.1f", sortedTapDurs.first ?? -1)) durMaxMs=\(String(format: "%.1f", sortedTapDurs.last ?? -1)) maxDispPx=\(String(format: "%.2f", tapMaxDisp))")

            // T3: 长按 × 20（750 ms）+ 中途切仅投屏撤权 1 次
            try await resetEvents()
            lastSeq = 0
            var holdPassed = 0
            var holdDurations: [Double] = []
            var holdMaxDisp = 0.0
            for i in 0..<20 {
                let uPage = 0.25 + 0.50 * (Double(i % 4) / 3.0)
                let vPage = 0.25 + 0.50 * (Double(i / 4) / 4.0)
                let vNorm = portraitCal.videoNormalized(uPage: uPage, vPage: vPage)
                let viewPt = CGPoint(x: vNorm.u * Double(portraitCal.videoSize.width), y: vNorm.v * Double(portraitCal.videoSize.height))
                let res = try await AndroidControlSequencer.performLongPress(router: router, session: driver.session, viewPoint: viewPt, viewport: portraitViewport, durationMilliseconds: 750)
                if res.wasFullyDispatched, let ev = try await waitForEvent(since: lastSeq, kind: "pointerup", timeoutMs: 2500) {
                    lastSeq = (ev["seq"] as? Int) ?? lastSeq
                    let dur = (ev["durationMs"] as? Double) ?? -1
                    let disp = (ev["displacementPx"] as? Double) ?? 999
                    let pType = (ev["pointerType"] as? String) ?? ""
                    holdDurations.append(dur)
                    holdMaxDisp = max(holdMaxDisp, disp)
                    if pType == "touch" && dur >= 500 && dur <= 1400 && disp < 5.0 {
                        holdPassed += 1
                    }
                }
                try? await Task.sleep(for: .milliseconds(120))
            }
            let sortedHoldDurs = holdDurations.sorted()

            // 中途切仅投屏撤权 + 只读态全动作阻断 + 恢复控制
            let midNorm = portraitCal.videoNormalized(uPage: 0.50, vPage: 0.50)
            let midPt = CGPoint(x: midNorm.u * Double(portraitCal.videoSize.width), y: midNorm.v * Double(portraitCal.videoSize.height))
            let midRevokeRes = try await AndroidControlSequencer.performLongPress(
                router: router,
                session: driver.session,
                viewPoint: midPt,
                viewport: portraitViewport,
                durationMilliseconds: 750
            ) { _ in
                try await Task.sleep(for: .milliseconds(150))
                await driver.setViewOnly(true)
            }
            let roTapBlocked = !router.sendTap(to: record.id, viewPoint: midPt, viewport: portraitViewport).wasDispatched
            let roBackBlocked = !AndroidControlSequencer.performBack(router: router, deviceID: record.id).wasDispatched
            let roHomeBlocked = !AndroidControlSequencer.performHome(router: router, deviceID: record.id).wasDispatched
            let midRevokeOK = midRevokeRes.downResult.wasDispatched && !midRevokeRes.wasFullyDispatched && roTapBlocked && roBackBlocked && roHomeBlocked
            await driver.setViewOnly(false)
            // 发一次短按将手机侧之前被静默撤权中断的触控状态复位。
            _ = try await AndroidControlSequencer.performTap(router: router, deviceID: record.id, viewPoint: midPt, viewport: portraitViewport, contactMilliseconds: 50)
            try? await Task.sleep(for: .milliseconds(150))
            logMetric("T3_HOLD passed=\(holdPassed)/20 durMinMs=\(String(format: "%.1f", sortedHoldDurs.first ?? -1)) durMaxMs=\(String(format: "%.1f", sortedHoldDurs.last ?? -1)) maxDispPx=\(String(format: "%.2f", holdMaxDisp)) midRevokeBlocked=\(midRevokeOK)")

            // T4: 四向滑动 × 20（上下左右各 5 次，12 步，360 ms）
            try await resetEvents()
            lastSeq = 0
            let swipeDefs: [(String, (Double, Double), (Double, Double))] = [
                ("up", (0.50, 0.78), (0.50, 0.22)),
                ("down", (0.50, 0.22), (0.50, 0.78)),
                ("left", (0.82, 0.50), (0.18, 0.50)),
                ("right", (0.18, 0.50), (0.82, 0.50))
            ]
            var swipePassed = 0
            var swipeMinMoves = Int.max
            var swipeDurations: [Double] = []
            for (dir, fromP, toP) in swipeDefs {
                let sNorm = portraitCal.videoNormalized(uPage: fromP.0, vPage: fromP.1)
                let eNorm = portraitCal.videoNormalized(uPage: toP.0, vPage: toP.1)
                let sPt = CGPoint(x: sNorm.u * Double(portraitCal.videoSize.width), y: sNorm.v * Double(portraitCal.videoSize.height))
                let ePt = CGPoint(x: eNorm.u * Double(portraitCal.videoSize.width), y: eNorm.v * Double(portraitCal.videoSize.height))
                for _ in 0..<5 {
                    let res = try await AndroidControlSequencer.performSwipe(
                        router: router,
                        deviceID: record.id,
                        from: sPt,
                        to: ePt,
                        viewport: portraitViewport,
                        steps: 12,
                        durationMilliseconds: 360
                    )
                    if res.wasFullyDispatched, let ev = try await waitForEvent(since: lastSeq, kind: "pointerup", timeoutMs: 2500) {
                        lastSeq = (ev["seq"] as? Int) ?? lastSeq
                        let dur = (ev["durationMs"] as? Double) ?? -1
                        let moves = (ev["moveCount"] as? Int) ?? 0
                        let su = (ev["startU"] as? Double) ?? 0
                        let sv = (ev["startV"] as? Double) ?? 0
                        let eu = (ev["u"] as? Double) ?? 0
                        let evV = (ev["v"] as? Double) ?? 0
                        swipeMinMoves = min(swipeMinMoves, moves)
                        swipeDurations.append(dur)
                        let dirOK: Bool
                        switch dir {
                        case "up": dirOK = (sv - evV) > 0.30
                        case "down": dirOK = (evV - sv) > 0.30
                        case "left": dirOK = (su - eu) > 0.30
                        case "right": dirOK = (eu - su) > 0.30
                        default: dirOK = false
                        }
                        if dirOK && moves >= 6 && dur >= 100 && dur <= 900 {
                            swipePassed += 1
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(140))
                }
            }
            let sortedSwipeDurs = swipeDurations.sorted()
            logMetric("T4_SWIPE passed=\(swipePassed)/20 minMoves=\(swipeMinMoves) durMinMs=\(String(format: "%.1f", sortedSwipeDurs.first ?? -1)) durMaxMs=\(String(format: "%.1f", sortedSwipeDurs.last ?? -1))")

            // T7: 流中旋转 × 3 完整往返（含第 1 轮拖动中旋转触发 ACTION_CANCEL + geometryID 递增 + 旋转后点击命中）
            _ = try? await adbExec.run(adbPath: adbPath, arguments: ["-s", serial, "shell", "settings", "put", "system", "accelerometer_rotation", "0"])

            func waitForVideoOrientation(landscape: Bool, timeoutMs: Int = 5000) async -> PixelSize? {
                let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutMs) * 1_000_000
                while DispatchTime.now().uptimeNanoseconds < deadline {
                    if let sSize = driver.session.currentSnapshot.latestFrame?.sourceSize,
                       let dSize = driver.frameSlot.readLatest()?.snapshot.sourceSize,
                       sSize == dSize,
                       (landscape ? sSize.width > sSize.height : sSize.height > sSize.width) {
                        return sSize
                    }
                    try? await Task.sleep(for: .milliseconds(40))
                }
                return nil
            }

            var rotationCyclesPassed = 0
            var midDragRejectedAfterRotate = false
            var landscapeVideoSize: PixelSize?
            for cycle in 1...3 {
                let geoBefore = driver.session.currentSnapshot.latestFrame?.geometryID ?? 0
                var pinnedGesture: UUID?
                if cycle == 1 {
                    let frameNow = try #require(driver.session.currentSnapshot.latestFrame)
                    let vpNow = SurfaceViewport(boundsSize: CGSize(width: frameNow.sourceSize.width, height: frameNow.sourceSize.height))
                    let (gid, dRes) = router.beginGesture(on: record.id, viewPoint: CGPoint(x: Double(frameNow.sourceSize.width) * 0.5, y: Double(frameNow.sourceSize.height) * 0.5), viewport: vpNow)
                    if dRes.wasDispatched { pinnedGesture = gid }
                }

                // 旋至横屏
                _ = try? await adbExec.run(adbPath: adbPath, arguments: ["-s", serial, "shell", "settings", "put", "system", "user_rotation", "1"])
                let lSize = await waitForVideoOrientation(landscape: true)
                _ = try await waitForPageReady(expectedOrientation: "landscape", timeoutMs: 4000)
                try? await Task.sleep(for: .milliseconds(600))
                let geoLandscape = driver.session.currentSnapshot.latestFrame?.geometryID ?? 0

                if cycle == 1, let gid = pinnedGesture {
                    let staleMove = router.updateGesture(gestureID: gid, viewPoint: CGPoint(x: 200, y: 200), viewport: portraitViewport)
                    let staleEnd = router.endGesture(gestureID: gid, viewPoint: CGPoint(x: 200, y: 200), viewport: portraitViewport)
                    midDragRejectedAfterRotate = !staleMove.wasDispatched && !staleEnd.wasDispatched
                }

                var lTapHit = false
                if let lSize {
                    landscapeVideoSize = lSize
                    try await resetEvents()
                    let lVP = SurfaceViewport(boundsSize: CGSize(width: lSize.width, height: lSize.height))
                    let tapL = try await AndroidControlSequencer.performTap(
                        router: router,
                        deviceID: record.id,
                        viewPoint: CGPoint(x: Double(lSize.width) * 0.5, y: Double(lSize.height) * 0.60),
                        viewport: lVP,
                        contactMilliseconds: 60
                    )
                    if tapL.wasFullyDispatched, let _ = try await waitForEvent(since: 0, kind: "pointerup") {
                        lTapHit = true
                    }
                }

                // 旋回竖屏
                _ = try? await adbExec.run(adbPath: adbPath, arguments: ["-s", serial, "shell", "settings", "put", "system", "user_rotation", "0"])
                let pSize = await waitForVideoOrientation(landscape: false)
                _ = try await waitForPageReady(expectedOrientation: "portrait", timeoutMs: 4000)
                try? await Task.sleep(for: .milliseconds(600))
                let geoPortrait = driver.session.currentSnapshot.latestFrame?.geometryID ?? 0

                var pTapHit = false
                if let pSize {
                    try await resetEvents()
                    let pVP = SurfaceViewport(boundsSize: CGSize(width: pSize.width, height: pSize.height))
                    let tapP = try await AndroidControlSequencer.performTap(
                        router: router,
                        deviceID: record.id,
                        viewPoint: CGPoint(x: Double(pSize.width) * 0.5, y: Double(pSize.height) * 0.50),
                        viewport: pVP,
                        contactMilliseconds: 60
                    )
                    if tapP.wasFullyDispatched, let _ = try await waitForEvent(since: 0, kind: "pointerup") {
                        pTapHit = true
                    }
                }

                if lSize != nil && pSize != nil && geoLandscape > geoBefore && geoPortrait > geoLandscape && lTapHit && pTapHit {
                    rotationCyclesPassed += 1
                }
            }
            logMetric("T7_ROTATION cycles=\(rotationCyclesPassed)/3 midDragRejected=\(midDragRejectedAfterRotate) landscapeSize=\(landscapeVideoSize.map { "\($0.width)x\($0.height)" } ?? "nil") decodeErrors=\(driver.decoder.metrics.decodeErrors)")

            // T8: 5 × 5 坐标准确度（竖屏 75 次 + 横屏 75 次 = 150 次 + 每方向 8 次留白/黑边拒点）
            let grid = CoordinateAccuracyGrid.standard5x5
            let gridPlan = grid.expandedPlan(repeatsPerPoint: 3)

            func runLive5x5(
                label: String,
                cal: PageCalibration,
                viewport: SurfaceViewport,
                oobPoints: [CGPoint]
            ) async throws -> CoordinateAccuracyReport {
                let frame = try #require(driver.session.currentSnapshot.latestFrame)
                try #require(frame.sourceSize == cal.videoSize)
                try await resetEvents()
                var seqCursor = 0

                // 1) 8 次留白/黑边点击必须全部在本地被 CoordinateMapper 拒绝，0 到达设备。
                var oobDispatched = 0
                for pt in oobPoints {
                    if router.sendTap(to: record.id, viewPoint: pt, viewport: viewport).wasDispatched {
                        oobDispatched += 1
                    }
                }
                try? await Task.sleep(for: .milliseconds(120))
                let oobEvents = try await fetchEvents(since: seqCursor)
                try #require(oobDispatched == 0 && oobEvents.isEmpty, "\(label) 留白区存在误发")

                // 2) 25 点 × 3 次 = 75 次真机点按回读。
                var samples: [CoordinateAccuracySample] = []
                samples.reserveCapacity(gridPlan.count)
                for (gp, repeatIdx) in gridPlan {
                    let vNorm = cal.videoNormalized(uPage: gp.normalized.u, vPage: gp.normalized.v)
                    let viewPt = try #require(CoordinateAccuracyGrid.viewPoint(for: vNorm, viewport: viewport, frame: frame))
                    let expectedX = vNorm.u * Double(cal.videoSize.width)
                    let expectedY = vNorm.v * Double(cal.videoSize.height)

                    let tapRes = try await AndroidControlSequencer.performTap(
                        router: router,
                        deviceID: record.id,
                        viewPoint: viewPt,
                        viewport: viewport,
                        contactMilliseconds: 55
                    )
                    if tapRes.wasFullyDispatched, let ev = try await waitForEvent(since: seqCursor, kind: "pointerup", timeoutMs: 2000) {
                        seqCursor = (ev["seq"] as? Int) ?? seqCursor
                        if let cx = ev["clientX"] as? Double, let cy = ev["clientY"] as? Double {
                            let obs = cal.observedVideoPixel(clientX: cx, clientY: cy)
                            samples.append(
                                CoordinateAccuracySample(
                                    gridPoint: gp,
                                    repeatIndex: repeatIdx,
                                    expectedX: expectedX,
                                    expectedY: expectedY,
                                    observedX: obs.x,
                                    observedY: obs.y,
                                    videoSize: cal.videoSize
                                )
                            )
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(70))
                }

                return CoordinateAccuracyEvaluator.evaluate(
                    orientationLabel: label,
                    videoSize: cal.videoSize,
                    plannedSamples: gridPlan.count,
                    samples: samples,
                    outOfBoundsDispatches: oobDispatched
                )
            }

            // 竖屏 5×5（宽视口 460×650 产生左右 pillarbox）
            let pCal8 = try await calibrateActiveWebPage(expectedOrientation: "portrait", p1: (0.35, 0.40), p2: (0.65, 0.65))
            let pViewport8 = SurfaceViewport(boundsSize: CGSize(width: 460, height: 650), isTopLeftOrigin: true)
            let pOOB = [
                CGPoint(x: 5, y: 100), CGPoint(x: 50, y: 325), CGPoint(x: 78, y: 550), CGPoint(x: 10, y: 600),
                CGPoint(x: 382, y: 100), CGPoint(x: 410, y: 325), CGPoint(x: 445, y: 550), CGPoint(x: 458, y: 640)
            ]
            let pReport = try await runLive5x5(label: "portrait", cal: pCal8, viewport: pViewport8, oobPoints: pOOB)
            logMetric(
                """
                T8_GRID_PORTRAIT observed=\(pReport.observedSamples)/\(pReport.plannedSamples) oob=\(pReport.outOfBoundsDispatches) \
                overallP50Px=\(String(format: "%.2f", pReport.overall.p50PixelError)) overallP95Px=\(String(format: "%.2f", pReport.overall.p95PixelError)) overallMaxPx=\(String(format: "%.2f", pReport.overall.maxPixelError)) \
                overallP95Pct=\(String(format: "%.3f", pReport.overall.p95ShortSidePercent))% \
                interiorP95Px=\(String(format: "%.2f", pReport.interior.p95PixelError)) (\(String(format: "%.3f", pReport.interior.p95ShortSidePercent))%) \
                edgeP95Px=\(String(format: "%.2f", pReport.edge.p95PixelError)) (\(String(format: "%.3f", pReport.edge.p95ShortSidePercent))%) edgeMaxPx=\(String(format: "%.2f", pReport.edge.maxPixelError)) \
                pass=\(pReport.passesLiveAccuracyGate)
                """
            )

            // 横屏 5×5（高视口 650×500 + AppKit 左下原点，产生上下 letterbox）
            _ = try? await adbExec.run(adbPath: adbPath, arguments: ["-s", serial, "shell", "settings", "put", "system", "user_rotation", "1"])
            _ = try #require(await waitForVideoOrientation(landscape: true), "切至横屏进行 5×5 精度测试超时")
            _ = try await waitForPageReady(expectedOrientation: "landscape", timeoutMs: 4000)
            try? await Task.sleep(for: .milliseconds(700))

            let lCal8 = try await calibrateActiveWebPage(expectedOrientation: "landscape", p1: (0.35, 0.50), p2: (0.65, 0.75))
            logMetric("T8_CAL_LANDSCAPE video=\(lCal8.videoSize.width)x\(lCal8.videoSize.height) inner=\(Int(lCal8.innerWidth))x\(Int(lCal8.innerHeight)) sx=\(String(format: "%.4f", lCal8.sx)) sy=\(String(format: "%.4f", lCal8.sy)) origin=(\(String(format: "%.1f", lCal8.originVideoX)),\(String(format: "%.1f", lCal8.originVideoY)))")
            let lViewport8 = SurfaceViewport(boundsSize: CGSize(width: 650, height: 500), isTopLeftOrigin: false)
            let lOOB = [
                CGPoint(x: 100, y: 5), CGPoint(x: 325, y: 40), CGPoint(x: 550, y: 95), CGPoint(x: 325, y: 100),
                CGPoint(x: 100, y: 402), CGPoint(x: 325, y: 430), CGPoint(x: 550, y: 470), CGPoint(x: 325, y: 498)
            ]
            let lReport = try await runLive5x5(label: "landscape", cal: lCal8, viewport: lViewport8, oobPoints: lOOB)
            logMetric(
                """
                T8_GRID_LANDSCAPE observed=\(lReport.observedSamples)/\(lReport.plannedSamples) oob=\(lReport.outOfBoundsDispatches) \
                overallP50Px=\(String(format: "%.2f", lReport.overall.p50PixelError)) overallP95Px=\(String(format: "%.2f", lReport.overall.p95PixelError)) overallMaxPx=\(String(format: "%.2f", lReport.overall.maxPixelError)) \
                overallP95Pct=\(String(format: "%.3f", lReport.overall.p95ShortSidePercent))% \
                interiorP95Px=\(String(format: "%.2f", lReport.interior.p95PixelError)) (\(String(format: "%.3f", lReport.interior.p95ShortSidePercent))%) \
                edgeP95Px=\(String(format: "%.2f", lReport.edge.p95PixelError)) (\(String(format: "%.3f", lReport.edge.p95ShortSidePercent))%) edgeMaxPx=\(String(format: "%.2f", lReport.edge.maxPixelError)) \
                pass=\(lReport.passesLiveAccuracyGate)
                """
            )

            // 恢复竖屏与系统原旋转设置后再做 T5 返回键与 T6 Home 键。
            await restoreRotationSettings()
            _ = await waitForVideoOrientation(landscape: false)
            _ = try await waitForPageReady(expectedOrientation: "portrait", timeoutMs: 5000)
            let plainTestPageURL = "\(gate.collectorBaseURL.absoluteString)/"
            try? await Task.sleep(for: .milliseconds(300))

            // T5: 返回键 × 10（INJECT_KEYCODE 4；按 Chromium 历史干预规范，每次 Back 前在页面中心轻点以授予手势栈权限，再测 popstate 捕获）
            let backGuardFrame = try #require(driver.session.currentSnapshot.latestFrame)
            let backGuardVP = SurfaceViewport(boundsSize: CGSize(width: backGuardFrame.sourceSize.width, height: backGuardFrame.sourceSize.height))
            let backGuardPt = CGPoint(x: Double(backGuardFrame.sourceSize.width) * 0.5, y: Double(backGuardFrame.sourceSize.height) * 0.5)
            var backPassed = 0
            for _ in 0..<10 {
                try await resetEvents()
                _ = try await AndroidControlSequencer.performTap(
                    router: router,
                    deviceID: record.id,
                    viewPoint: backGuardPt,
                    viewport: backGuardVP,
                    contactMilliseconds: 40
                )
                _ = try await waitForEvent(since: 0, kind: "pointerup", timeoutMs: 1500)
                try? await Task.sleep(for: .milliseconds(80))
                try await resetEvents()
                let res = AndroidControlSequencer.performBack(router: router, deviceID: record.id)
                if res.wasDispatched, let _ = try await waitForEvent(since: 0, kind: "back", timeoutMs: 2000) {
                    backPassed += 1
                }
                try? await Task.sleep(for: .milliseconds(160))
            }
            let statusAfterBack = try await fetchStatus()
            let stayedVisibleAfterBack = (statusAfterBack["ready"] as? Bool) == true && (statusAfterBack["visible"] as? Bool) == true
            logMetric("T5_BACK passed=\(backPassed)/10 stayedVisible=\(stayedVisibleAfterBack)")

            // T6: Home 键 × 10（INJECT_KEYCODE 3 → 每轮清空采集器避免新标签页 seq 重置，核验 visibilitychange=hidden 且前台已离开浏览器，再拉回测试页）
            var homePassed = 0
            for _ in 0..<10 {
                try await resetEvents()
                let res = AndroidControlSequencer.performHome(router: router, deviceID: record.id)
                if res.wasDispatched {
                    let deadline = DispatchTime.now().uptimeNanoseconds + 2_500_000_000
                    var sawHidden = false
                    while DispatchTime.now().uptimeNanoseconds < deadline {
                        let evs = try await fetchEvents(since: 0)
                        if evs.contains(where: { ($0["kind"] as? String) == "visibility" && ($0["visibilityState"] as? String) == "hidden" }) {
                            sawHidden = true
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    let topAct = (try? await adbExec.run(adbPath: adbPath, arguments: ["-s", serial, "shell", "dumpsys", "activity", "activities"]))?.stdout ?? ""
                    let leftBrowser = topAct
                        .split(whereSeparator: \.isNewline)
                        .first { $0.contains("topResumedActivity") }
                        .map { !$0.contains("browser") } ?? false
                    if sawHidden && leftBrowser {
                        homePassed += 1
                    }
                }
                _ = try? await adbExec.run(adbPath: adbPath, arguments: ["-s", serial, "shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", plainTestPageURL])
                _ = try await waitForPageReady(expectedOrientation: "portrait", timeoutMs: 5000)
                try? await Task.sleep(for: .milliseconds(250))
            }
            logMetric("T6_HOME passed=\(homePassed)/10")

            #expect(tapPassed == 20)
            #expect(holdPassed == 20)
            #expect(midRevokeOK == true)
            #expect(swipePassed == 20)
            #expect(backPassed == 10 && stayedVisibleAfterBack)
            #expect(homePassed == 10)
            #expect(rotationCyclesPassed == 3 && midDragRejectedAfterRotate)
            #expect(pReport.passesLiveAccuracyGate)
            #expect(lReport.passesLiveAccuracyGate)
        } catch {
            await restoreRotationSettings()
            _ = await driver.stop()
            throw error
        }

        let stopReport = await driver.stop()
        logMetric("T9_STOP reverseRemoved=\(stopReport.reverseRemoved) decodedFrames=\(stopReport.decodedFrames) decodeErrors=\(stopReport.decodeErrors)")
        #expect(stopReport.reverseRemoved == true)
        #expect(stopReport.decodeErrors == 0)
        #expect(await supervisor.runningEntries().isEmpty)
    }
}
