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

private final class ReplayMockAdbExecutor: AdbCommandExecuting, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [([String])]())

    var recordedCommands: [[String]] { lock.withLock { $0 } }

    func run(adbPath: String, arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String) {
        lock.withLock { $0.append(arguments) }
        return (0, "", "")
    }
}

private final class ReplayMockProcessHandle: ManagedProcessHandle, @unchecked Sendable {
    let pid: Int32 = 6262
    let processGroupID: Int32 = 6262
    let startTimeUnixMicros: Int64 = 1_700_000_000_000_000
    private let runningLock = OSAllocatedUnfairLock<Bool>(initialState: true)

    var isRunning: Bool { runningLock.withLock { $0 } }
    func terminateGracefully() { runningLock.withLock { $0 = false } }
    func killProcessGroup() { runningLock.withLock { $0 = false } }
}

private final class ReplayMockProcessBackend: ProcessExecutionBackend, @unchecked Sendable {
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
        return ReplayMockProcessHandle()
    }

    func processStartTimeUnixMicros(pid: Int32) -> Int64? { nil }
    func terminateOrphan(pid: Int32, processGroupID: Int32) -> Bool { false }
    func removeTempFile(atPath path: String) {}
}

private enum ReplayStreamHelpers {
    static func makeDeviceNameHeader(_ rawBytes: [UInt8]) -> Data {
        var bytes = Array(rawBytes.prefix(ScrcpyProtocol.deviceNameHeaderLength))
        if bytes.count < ScrcpyProtocol.deviceNameHeaderLength {
            bytes.append(contentsOf: repeatElement(0, count: ScrcpyProtocol.deviceNameHeaderLength - bytes.count))
        }
        return Data(bytes)
    }

    static func makeDeviceNameHeader(_ name: String) -> Data {
        makeDeviceNameHeader(Array(name.utf8))
    }

    static func makeCodecHeader(_ codec: UInt32) -> Data {
        var be = codec.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }

    static func makeFullHeader(
        name: String,
        codec: UInt32 = ScrcpyProtocol.codecIDH264,
        width: UInt32,
        height: UInt32,
        clientResized: Bool = false
    ) -> Data {
        var data = Data()
        data.append(makeDeviceNameHeader(name))
        data.append(makeCodecHeader(codec))
        data.append(ScrcpyStreamDemuxer.encodeSessionPacket(width: width, height: height, clientResized: clientResized))
        return data
    }

    static func makeRawMediaPacketHeader(ptsAndFlags: UInt64, declaredSize: UInt32) -> Data {
        var data = Data(capacity: 12)
        var ptsBE = ptsAndFlags.bigEndian
        var sizeBE = declaredSize.bigEndian
        withUnsafeBytes(of: &ptsBE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &sizeBE) { data.append(contentsOf: $0) }
        return data
    }

    static func makeAdbFrame(_ payload: String) -> Data {
        let body = Data(payload.utf8)
        let header = String(format: "%04x", body.count)
        return Data(header.utf8) + body
    }

    static func readUInt16BE(_ data: Data, offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return (UInt16(data[base]) << 8) | UInt16(data[base + 1])
    }

    static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    static func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, offset: offset))
        let lo = UInt64(readUInt32BE(data, offset: offset + 4))
        return (hi << 32) | lo
    }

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
            state: .init(title: "Replay Android", subtitle: "scrcpy 5.0.1", sourceSize: size, frameIndex: 1)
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
}

@Suite("AndroidBridge 离线协议回放与边界回归测试（拆包、粘包、短读、超读/超限、断流、版本不匹配）")
struct AndroidProtocolReplayTests {

    @Test("scrcpy 5.0.1 HEVC 多粒度拆包、短读、空块、非零切片与粘包回放完全一致")
    func scrcpyDemuxerChunkMatrixAndHEVCFlagsConsistency() throws {
        let configPayload = Data([0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01])
        let keyPayload = Data([0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xAF, 0xDE, 0xAD])
        let deltaPayload = Data([0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0xBE, 0xEF])

        let ptsHigh: UInt64 = 0x0000_0001_2345_6789
        var stream = ReplayStreamHelpers.makeFullHeader(
            name: "Pixel_9_Pro_HEVC",
            codec: ScrcpyProtocol.codecIDH265,
            width: 1080,
            height: 2400
        )
        // config + keyframe 同置位（检验 flag 与 ptsMask 互不串扰）
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: ptsHigh, isConfig: true, isKeyframe: true, payload: configPayload))
        // 零字节媒体负载包（验证 size == 0 不阻塞、不超读后续字节）
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 500, isConfig: false, isKeyframe: false, payload: Data()))
        // 连续两次会话尺寸变更（一次 clientResized = true，一次 clientResized = false）
        stream.append(ScrcpyStreamDemuxer.encodeSessionPacket(width: 2400, height: 1080, clientResized: true))
        stream.append(ScrcpyStreamDemuxer.encodeSessionPacket(width: 1080, height: 2400, clientResized: false))
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_667, isConfig: false, isKeyframe: true, payload: keyPayload))
        stream.append(ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_334, isConfig: false, isKeyframe: false, payload: deltaPayload))

        // 粘包基准
        var baselineDemuxer = ScrcpyStreamDemuxer()
        let baseline = try baselineDemuxer.feed(stream)
        try baselineDemuxer.finishAndValidateEOF()

        #expect(baseline.count == 7)
        #expect(baseline[0] == .header(ScrcpyStreamHeader(
            deviceName: "Pixel_9_Pro_HEVC",
            codec: .hevc,
            initialSize: PixelSize(width: 1080, height: 2400)
        )))
        #expect(baseline[1] == .unit(EncodedVideoUnit(
            codec: .hevc,
            framing: .annexB,
            payload: configPayload,
            presentationTimestampNanoseconds: ptsHigh &* 1_000,
            isConfig: true,
            isKeyframe: true
        )))
        #expect(baseline[2] == .unit(EncodedVideoUnit(
            codec: .hevc,
            framing: .annexB,
            payload: Data(),
            presentationTimestampNanoseconds: 500_000,
            isConfig: false,
            isKeyframe: false
        )))
        #expect(baseline[3] == .sessionSizeChanged(size: PixelSize(width: 2400, height: 1080), clientResized: true))
        #expect(baseline[4] == .sessionSizeChanged(size: PixelSize(width: 1080, height: 2400), clientResized: false))
        #expect(baseline[5] == .unit(EncodedVideoUnit(
            codec: .hevc,
            framing: .annexB,
            payload: keyPayload,
            presentationTimestampNanoseconds: 16_667_000,
            isConfig: false,
            isKeyframe: true
        )))
        #expect(baseline[6] == .unit(EncodedVideoUnit(
            codec: .hevc,
            framing: .annexB,
            payload: deltaPayload,
            presentationTimestampNanoseconds: 33_334_000,
            isConfig: false,
            isKeyframe: false
        )))

        // 多步长短读矩阵（含质数步长、空块插槽与非零 startIndex 的 Data 切片）
        for chunkSize in [1, 2, 3, 5, 7, 11, 13, 29, 63, 64, 65, 80] {
            var demuxer = ScrcpyStreamDemuxer()
            var events: [ScrcpyStreamEvent] = []
            var offset = stream.startIndex
            while offset < stream.endIndex {
                // 在任意阶段插入空块必须保持幂等无副作用
                events.append(contentsOf: try demuxer.feed(Data()))
                let next = min(offset + chunkSize, stream.endIndex)
                let slice = stream[offset..<next] // 保留非零 startIndex
                events.append(contentsOf: try demuxer.feed(slice))
                offset = next
            }
            try demuxer.finishAndValidateEOF()
            #expect(events == baseline, "步长 \(chunkSize) 短读结果与粘包基准不一致")
        }
    }

    @Test("scrcpy 5.0.1 设备名头边界：64 字节无 NUL、内嵌 NUL 后带脏数据、全 NUL 空名")
    func scrcpyDemuxerDeviceNameHeaderBoundaries() throws {
        // 1. 恰好 64 字节无 NUL 终止符
        let full64 = String(repeating: "A", count: 64)
        var d1 = ScrcpyStreamDemuxer()
        let e1 = try d1.feed(ReplayStreamHelpers.makeFullHeader(name: full64, width: 720, height: 1280))
        try d1.finishAndValidateEOF()
        #expect(e1 == [.header(ScrcpyStreamHeader(deviceName: full64, codec: .h264, initialSize: PixelSize(width: 720, height: 1280)))])

        // 2. NUL 后残留脏字节应截断在第一个 NUL 之前
        var dirtyName = Array("Pixel9".utf8)
        dirtyName.append(0x00)
        dirtyName.append(contentsOf: Array("TRAILING_GARBAGE".utf8))
        var stream2 = ReplayStreamHelpers.makeDeviceNameHeader(dirtyName)
        stream2.append(ReplayStreamHelpers.makeCodecHeader(ScrcpyProtocol.codecIDH264))
        stream2.append(ScrcpyStreamDemuxer.encodeSessionPacket(width: 1080, height: 2400))
        var d2 = ScrcpyStreamDemuxer()
        let e2 = try d2.feed(stream2)
        try d2.finishAndValidateEOF()
        #expect(e2 == [.header(ScrcpyStreamHeader(deviceName: "Pixel9", codec: .h264, initialSize: PixelSize(width: 1080, height: 2400)))])

        // 3. 全 NUL 空设备名
        var d3 = ScrcpyStreamDemuxer()
        let e3 = try d3.feed(ReplayStreamHelpers.makeFullHeader(name: "", width: 16384, height: 16384))
        try d3.finishAndValidateEOF()
        #expect(e3 == [.header(ScrcpyStreamHeader(deviceName: "", codec: .h264, initialSize: PixelSize(width: 16384, height: 16384)))])
    }

    @Test("scrcpy 5.0.1 超读与超限边界：精确长度边界、UInt32.max 拦截与跨包残留不越界吞噬")
    func scrcpyDemuxerOverReadLimitsAndPacketBoundaryIsolation() throws {
        // 1. maxPacketBytes 下限钳制（< 1024 自动钳制为 1024）
        let clampedDemuxer = ScrcpyStreamDemuxer(maxPacketBytes: 128)
        #expect(clampedDemuxer.maxPacketBytes == 1024)

        let header = ReplayStreamHelpers.makeFullHeader(name: "BoundCheck", width: 1080, height: 2400)

        // 2. 恰好等于 maxPacketBytes（1024B）必须通过，多 1 字节（1025B）必须拦截
        var exactDemuxer = ScrcpyStreamDemuxer(maxPacketBytes: 1024)
        let exactPayload = Data((0..<1024).map { UInt8($0 & 0xFF) })
        let exactEvents = try exactDemuxer.feed(
            header + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 100, isConfig: false, isKeyframe: true, payload: exactPayload)
        )
        try exactDemuxer.finishAndValidateEOF()
        #expect(exactEvents.count == 2)
        if case .unit(let unit) = exactEvents[1] {
            #expect(unit.payload == exactPayload)
        } else {
            Issue.record("恰好等于 maxPacketBytes 的包应正常解析")
        }

        var overByOneDemuxer = ScrcpyStreamDemuxer(maxPacketBytes: 1024)
        _ = try overByOneDemuxer.feed(header)
        let overByOneHeader = ReplayStreamHelpers.makeRawMediaPacketHeader(ptsAndFlags: 100, declaredSize: 1025)
        #expect(throws: ScrcpyProtocolError.packetTooLarge(size: 1025, limit: 1024)) {
            _ = try overByOneDemuxer.feed(overByOneHeader)
        }

        // 3. UInt32.max 恶意声明长度在仅收到 12 字节帧头时即刻拦截，防止超读与内存放大
        var maxUInt32Demuxer = ScrcpyStreamDemuxer(maxPacketBytes: 4096)
        _ = try maxUInt32Demuxer.feed(header)
        let maliciousHeader = ReplayStreamHelpers.makeRawMediaPacketHeader(ptsAndFlags: 0, declaredSize: UInt32.max)
        #expect(throws: ScrcpyProtocolError.packetTooLarge(size: UInt32.max, limit: 4096)) {
            _ = try maxUInt32Demuxer.feed(maliciousHeader)
        }

        // 4. 跨包超读隔离：单次 feed 包含完整包 A + 包 B 前 5 字节头，包 A 不得吞噬包 B 的任何字节
        let payloadA = Data([0x11, 0x22, 0x33, 0x44, 0x55])
        let payloadB = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x01])
        let payloadC = Data([0x77, 0x88, 0x99])
        let packetA = ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 10, isConfig: true, isKeyframe: false, payload: payloadA)
        let packetB = ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 20, isConfig: false, isKeyframe: true, payload: payloadB)
        let packetC = ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 30, isConfig: false, isKeyframe: false, payload: payloadC)

        var isoDemuxer = ScrcpyStreamDemuxer()
        let firstBatch = try isoDemuxer.feed(header + packetA + packetB.prefix(5))
        #expect(firstBatch.count == 2)
        if case .unit(let uA) = firstBatch[1] {
            #expect(uA.payload == payloadA)
            #expect(uA.presentationTimestampNanoseconds == 10_000)
        } else {
            Issue.record("首批次应精确产出包 A")
        }

        // 第二批补完包 B 并粘连包 C 的 12 字节头 + 2 字节残余负载
        let secondBatch = try isoDemuxer.feed(packetB.dropFirst(5) + packetC.prefix(14))
        #expect(secondBatch.count == 1)
        if case .unit(let uB) = secondBatch[0] {
            #expect(uB.payload == payloadB)
            #expect(uB.presentationTimestampNanoseconds == 20_000)
        } else {
            Issue.record("第二批次应精确产出包 B 而不越界吞噬包 C")
        }

        // 若此时断流，必须报告 framePayload 残留 2 字节
        #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "framePayload", pendingBytes: 2)) {
            try isoDemuxer.finishAndValidateEOF()
        }

        // 补齐包 C 剩余 1 字节后完整收敛
        let thirdBatch = try isoDemuxer.feed(packetC.dropFirst(14))
        #expect(thirdBatch.count == 1)
        if case .unit(let uC) = thirdBatch[0] {
            #expect(uC.payload == payloadC)
            #expect(uC.presentationTimestampNanoseconds == 30_000)
        } else {
            Issue.record("第三批次应精确产出包 C")
        }
        try isoDemuxer.finishAndValidateEOF()
    }

    @Test("scrcpy 5.0.1 全阶段断流（EOF）与首包/中途非法尺寸及包型拦截")
    func scrcpyDemuxerEOFAllStagesAndMalformedSessionPackets() throws {
        // 1. 全阶段 EOF 矩阵
        do {
            let emptyDemuxer = ScrcpyStreamDemuxer()
            #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "deviceName", pendingBytes: 0)) {
                try emptyDemuxer.finishAndValidateEOF()
            }
        }
        do {
            var d = ScrcpyStreamDemuxer()
            _ = try d.feed(Data(repeating: 0x42, count: 63))
            #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "deviceName", pendingBytes: 63)) {
                try d.finishAndValidateEOF()
            }
        }
        do {
            var d = ScrcpyStreamDemuxer()
            _ = try d.feed(ReplayStreamHelpers.makeDeviceNameHeader("EOF-Test"))
            #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "codecID", pendingBytes: 0)) {
                try d.finishAndValidateEOF()
            }
        }
        do {
            var d = ScrcpyStreamDemuxer()
            _ = try d.feed(ReplayStreamHelpers.makeDeviceNameHeader("EOF-Test") + Data([0x68, 0x32]))
            #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "codecID", pendingBytes: 2)) {
                try d.finishAndValidateEOF()
            }
        }
        do {
            var d = ScrcpyStreamDemuxer()
            _ = try d.feed(
                ReplayStreamHelpers.makeDeviceNameHeader("EOF-Test")
                    + ReplayStreamHelpers.makeCodecHeader(ScrcpyProtocol.codecIDH264)
            )
            #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "initialSessionPacket", pendingBytes: 0)) {
                try d.finishAndValidateEOF()
            }
        }
        do {
            var d = ScrcpyStreamDemuxer()
            let partialSession = ScrcpyStreamDemuxer.encodeSessionPacket(width: 1080, height: 2400).prefix(11)
            _ = try d.feed(
                ReplayStreamHelpers.makeDeviceNameHeader("EOF-Test")
                    + ReplayStreamHelpers.makeCodecHeader(ScrcpyProtocol.codecIDH264)
                    + partialSession
            )
            #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "initialSessionPacket", pendingBytes: 11)) {
                try d.finishAndValidateEOF()
            }
        }
        do {
            // 仅完整首部、无后续帧时为合法干净 EOF
            var d = ScrcpyStreamDemuxer()
            let ev = try d.feed(ReplayStreamHelpers.makeFullHeader(name: "CleanEOF", width: 1080, height: 2400))
            #expect(ev.count == 1)
            try d.finishAndValidateEOF()
        }
        do {
            // 帧头中途断流（7 字节）
            var d = ScrcpyStreamDemuxer()
            let header = ReplayStreamHelpers.makeFullHeader(name: "MidHeaderEOF", width: 1080, height: 2400)
            let mediaHeader = ReplayStreamHelpers.makeRawMediaPacketHeader(ptsAndFlags: 42, declaredSize: 64)
            _ = try d.feed(header + mediaHeader.prefix(7))
            #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "packetHeader", pendingBytes: 7)) {
                try d.finishAndValidateEOF()
            }
        }
        do {
            // 媒体帧头刚到、0 字节负载即断流
            var d = ScrcpyStreamDemuxer()
            let header = ReplayStreamHelpers.makeFullHeader(name: "ZeroPayloadEOF", width: 1080, height: 2400)
            let mediaHeader = ReplayStreamHelpers.makeRawMediaPacketHeader(ptsAndFlags: 42, declaredSize: 100)
            _ = try d.feed(header + mediaHeader)
            #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "framePayload", pendingBytes: 0)) {
                try d.finishAndValidateEOF()
            }
        }
        do {
            // 媒体帧负载中途断流（声明 100 字节仅到 37 字节）
            var d = ScrcpyStreamDemuxer()
            let header = ReplayStreamHelpers.makeFullHeader(name: "MidPayloadEOF", width: 1080, height: 2400)
            let mediaHeader = ReplayStreamHelpers.makeRawMediaPacketHeader(ptsAndFlags: 42, declaredSize: 100)
            _ = try d.feed(header + mediaHeader + Data(repeating: 0xAA, count: 37))
            #expect(throws: ScrcpyProtocolError.unexpectedEOF(stage: "framePayload", pendingBytes: 37)) {
                try d.finishAndValidateEOF()
            }
        }

        // 2. 初始包缺少 session 标志位（bit 63 == 0）
        do {
            var d = ScrcpyStreamDemuxer()
            let fakeMediaInsteadOfSession = ReplayStreamHelpers.makeRawMediaPacketHeader(ptsAndFlags: 123, declaredSize: 16)
            let badStream = ReplayStreamHelpers.makeDeviceNameHeader("NoInitSession")
                + ReplayStreamHelpers.makeCodecHeader(ScrcpyProtocol.codecIDH264)
                + fakeMediaInsteadOfSession
            #expect(throws: ScrcpyProtocolError.expectedInitialSessionPacket) {
                _ = try d.feed(badStream)
            }
        }

        // 3. 初始会话包尺寸非法（0 或超 16384）
        for (w, h) in [(UInt32(0), UInt32(1080)), (UInt32(1080), UInt32(0)), (UInt32(16385), UInt32(1080)), (UInt32(1080), UInt32(16385))] {
            var d = ScrcpyStreamDemuxer()
            let badStream = ReplayStreamHelpers.makeFullHeader(name: "BadInitDim", width: w, height: h)
            #expect(throws: ScrcpyProtocolError.invalidSessionDimensions(width: w, height: h)) {
                _ = try d.feed(badStream)
            }
        }

        // 4. 中途旋转/尺寸变更会话包尺寸非法
        for (w, h) in [(UInt32(0), UInt32(720)), (UInt32(720), UInt32(16385))] {
            var d = ScrcpyStreamDemuxer()
            let validHeader = ReplayStreamHelpers.makeFullHeader(name: "BadMidDim", width: 1080, height: 2400)
            let badResize = ScrcpyStreamDemuxer.encodeSessionPacket(width: w, height: h, clientResized: true)
            #expect(throws: ScrcpyProtocolError.invalidSessionDimensions(width: w, height: h)) {
                _ = try d.feed(validHeader + badResize)
            }
        }
    }

    @Test("ADB track-devices 拆包、粘包、空列表、超限、非法长度头（含正负号）与断流回放")
    func adbTrackDevicesBoundaryReplay() throws {
        // 1. 空设备列表（0000）+ 大小写十六进制头 + mDNS 无线序列号 + recovery/unknown + 无 model 脱敏展示名
        let bodyA = "adb-SECRET01-abc._adb-tls-connect._tcp device model:Pixel_9_Pro transport_id:7\n"
            + "SERIAL_NO_MODEL recovery transport_id:8\n"
            + "SERIAL_AUTH authorizing transport_id:9\n"
            + "MALFORMED_SINGLE_TOKEN\n"
        let upperHexFrame = Data(String(format: "%04X", Data(bodyA.utf8).count).utf8) + Data(bodyA.utf8)
        let emptyListFrame = Data("0000".utf8)
        let combined = upperHexFrame + emptyListFrame + ReplayStreamHelpers.makeAdbFrame("USB001 device transport_id:10\n")

        // 粘包与多步长短读一致
        var stickyDemuxer = AdbTrackDevicesDemuxer()
        let sticky = try stickyDemuxer.feed(combined)
        try stickyDemuxer.checkCleanEOF()

        #expect(sticky.count == 3)
        #expect(sticky[0].count == 3)
        #expect(sticky[0][0].isWireless == true && sticky[0][0].transportKind == .wifi && sticky[0][0].displayName == "Pixel 9 Pro")
        #expect(sticky[0][1].state == .recovery)
        #expect(!sticky[0][1].displayName.contains("SERIAL_NO_MODEL"))
        #expect(sticky[0][1].displayName.hasPrefix("Android ("))
        #expect(sticky[0][2].state == .unknown("authorizing"))
        #expect(sticky[1].isEmpty)
        #expect(sticky[2].count == 1 && sticky[2][0].state == .device && !sticky[2][0].isWireless)

        for step in [1, 2, 3, 5, 11] {
            var d = AdbTrackDevicesDemuxer()
            var out: [[AdbTrackedDevice]] = []
            var idx = combined.startIndex
            while idx < combined.endIndex {
                let end = min(idx + step, combined.endIndex)
                out.append(contentsOf: try d.feed(combined[idx..<end]))
                idx = end
            }
            try d.checkCleanEOF()
            #expect(out == sticky)
        }

        // 2. maxFrameBytes 下限钳制与精确超限拦截
        let minClamped = AdbTrackDevicesDemuxer(maxFrameBytes: 64)
        #expect(minClamped.maxFrameBytes == 256)

        var exactLimit = AdbTrackDevicesDemuxer(maxFrameBytes: 256)
        let exactBody = String(repeating: " ", count: 256)
        let exactOut = try exactLimit.feed(ReplayStreamHelpers.makeAdbFrame(exactBody))
        try exactLimit.checkCleanEOF()
        #expect(exactOut == [[]])

        var overLimit = AdbTrackDevicesDemuxer(maxFrameBytes: 256)
        #expect(throws: AdbTrackParseError.payloadExceedsLimit(257)) {
            _ = try overLimit.feed(Data("0101".utf8))
        }

        // 3. 非法十六进制长度头拦截（含普通非 hex 以及 Swift Int(radix:16) 易误判的 +004 / -000）
        for badHeader in ["ZZZZ", "001g", "+004", "-000", " 004", "004 "] {
            var d = AdbTrackDevicesDemuxer()
            #expect(throws: AdbTrackParseError.invalidFrameLengthHeader(badHeader)) {
                _ = try d.feed(Data(badHeader.utf8))
            }
        }

        // 4. 断流（头残缺与负载残缺）
        do {
            var d = AdbTrackDevicesDemuxer()
            _ = try d.feed(Data("001".utf8))
            #expect(throws: AdbTrackParseError.unexpectedEOF(pendingBytes: 3)) {
                try d.checkCleanEOF()
            }
        }
        do {
            var d = AdbTrackDevicesDemuxer()
            // 声明 0x0020 (32 字节) 负载，但仅到 10 字节，缓冲内残留 4 + 10 = 14 字节
            _ = try d.feed(Data("00200123456789".utf8))
            #expect(throws: AdbTrackParseError.unexpectedEOF(pendingBytes: 14)) {
                try d.checkCleanEOF()
            }
        }
    }

    @Test("版本不匹配与环境就绪门禁：scrcpy 版本、ADB 版本与离线路径/哈希检查")
    func versionMismatchAndDiscoveryGates() async throws {
        // 1. scrcpy 服务端版本严格精确匹配 5.0.1
        try ScrcpyStreamDemuxer.validateServerVersion("5.0.1")
        for mismatched in ["3.3.1", "5.0.0", "5.0.2", "5.1.0", "", " 5.0.1", "v5.0.1", "5.0.1\n"] {
            #expect(throws: ScrcpyProtocolError.serverVersionMismatch(expected: "5.0.1", actual: mismatched)) {
                try ScrcpyStreamDemuxer.validateServerVersion(mismatched)
            }
        }

        // 2. ScrcpySessionDriver.start() 在版本不匹配时前置拦截：0 次 adb 调用、0 个子进程
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-version-mismatch-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let spawnCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let backend = ReplayMockProcessBackend { _, _ in
            spawnCount.withLock { $0 += 1 }
        }
        let mockAdb = ReplayMockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-VER-MISMATCH")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "Mock Android", transport: .usb)
        let mismatchConfig = ScrcpySessionConfiguration(
            adbPath: "/usr/bin/mock-adb",
            scrcpyServerPath: "/tmp/mock-scrcpy-server",
            serverVersion: "5.0.0"
        )
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: mismatchConfig,
            supervisor: supervisor,
            adbExecutor: mockAdb
        )

        await #expect(throws: ScrcpyProtocolError.serverVersionMismatch(expected: "5.0.1", actual: "5.0.0")) {
            _ = try await driver.start()
        }
        #expect(mockAdb.recordedCommands.isEmpty)
        #expect(spawnCount.withLock { $0 } == 0)
        #expect(await supervisor.runningEntries().isEmpty)

        // 3. AdbVersion 解析与最低版本拦截
        let parsed = AdbVersion.parse(fromVersionOutput: "Android Debug Bridge version 1.0.41\nVersion 35.0.2-12147458\n")
        #expect(parsed == AdbVersion(major: 1, minor: 0, patch: 41))
        #expect(AdbVersion.parse(fromVersionOutput: "") == nil)
        #expect(AdbVersion.parse(fromVersionOutput: "adb without semver") == nil)
        #expect(AdbVersion(major: 1, minor: 0, patch: 40) < AdbVersion(major: 1, minor: 0, patch: 41))
        #expect(AdbVersion(major: 1, minor: 1, patch: 0) > AdbVersion(major: 1, minor: 0, patch: 99))
        #expect(AdbVersion(major: 2, minor: 0, patch: 0) > AdbVersion(major: 1, minor: 9, patch: 9))

        let monitor = AdbServerMonitor(minimumSupportedVersion: AdbVersion(major: 1, minor: 0, patch: 41))
        #expect(await monitor.isVersionSupported(AdbVersion(major: 1, minor: 0, patch: 40)) == false)
        #expect(await monitor.isVersionSupported(AdbVersion(major: 1, minor: 0, patch: 41)) == true)
        #expect(await monitor.isVersionSupported(AdbVersion(major: 1, minor: 0, patch: 42)) == true)

        // 4. AndroidDiscoverySnapshot.isScrcpyReady 在版本不匹配或 adb 过低时为 false
        let versionMismatchSnapshot = AndroidDiscoverySnapshot(
            adbPath: "/usr/bin/adb",
            adbVersion: AdbVersion(major: 1, minor: 0, patch: 41),
            adbVersionSupported: true,
            scrcpyVersion: "4.9.0",
            scrcpyServerPath: "/tmp/scrcpy-server",
            scrcpyServerFound: true,
            scrcpyVersionMatchesBaseline: false,
            devices: [],
            statusMessage: "版本不一致"
        )
        #expect(versionMismatchSnapshot.isScrcpyReady == false)

        let readySnapshot = AndroidDiscoverySnapshot(
            adbPath: "/usr/bin/adb",
            adbVersion: AdbVersion(major: 1, minor: 0, patch: 41),
            adbVersionSupported: true,
            scrcpyVersion: "5.0.1",
            scrcpyServerPath: "/tmp/scrcpy-server",
            scrcpyServerFound: true,
            scrcpyVersionMatchesBaseline: true,
            devices: [],
            statusMessage: "就绪"
        )
        #expect(readySnapshot.isScrcpyReady == true)

        // 5. 离线路径解析优先级与 SHA256 计算
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-scrcpy-resolve-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let binDir = tempRoot.appendingPathComponent("bin")
        let shareDir = tempRoot.appendingPathComponent("share/scrcpy")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shareDir, withIntermediateDirectories: true)

        let mockScrcpyBin = binDir.appendingPathComponent("scrcpy")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: mockScrcpyBin)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockScrcpyBin.path)

        let siblingServer = shareDir.appendingPathComponent("scrcpy-server")
        let envServer = tempRoot.appendingPathComponent("env-scrcpy-server")
        let overrideServer = tempRoot.appendingPathComponent("override-scrcpy-server")
        try Data("sibling".utf8).write(to: siblingServer)
        try Data("env".utf8).write(to: envServer)
        try Data("override".utf8).write(to: overrideServer)

        let envOnlyPath = ["PATH": binDir.path]
        let resolvedFromSibling = AdbDeviceDiscovery.resolveScrcpyPaths(userServerOverride: nil, environment: envOnlyPath)
        #expect(resolvedFromSibling.scrcpyBinary == mockScrcpyBin.path)
        #expect(resolvedFromSibling.serverPath == siblingServer.resolvingSymlinksInPath().path)

        let resolvedFromEnv = AdbDeviceDiscovery.resolveScrcpyPaths(
            userServerOverride: nil,
            environment: ["PATH": binDir.path, "SCRCPY_SERVER_PATH": envServer.path]
        )
        #expect(resolvedFromEnv.serverPath == envServer.path)

        let resolvedFromOverride = AdbDeviceDiscovery.resolveScrcpyPaths(
            userServerOverride: overrideServer.path,
            environment: ["PATH": binDir.path, "SCRCPY_SERVER_PATH": envServer.path]
        )
        #expect(resolvedFromOverride.serverPath == overrideServer.path)

        // SHA256("override") 离线精确摘要核验
        #expect(
            AdbDeviceDiscovery.computeSHA256(filePath: overrideServer.path)
                == "ce603774135699e9abdfd65eb1f2733774da58af91782528e82ef5f9efdb8fba"
        )
        #expect(AdbDeviceDiscovery.computeSHA256(filePath: tempRoot.appendingPathComponent("missing").path) == nil)
    }

    @Test("scrcpy 控制消息编码全动作与大端字节布局验证")
    func scrcpyControlEncoderFullActionsAndBigEndianLayout() {
        let session = SessionKey(deviceID: UUID(), generation: 3)
        let pixel = VideoPixelPoint(x: 540, y: 1170, videoWidth: 1080, videoHeight: 2340)

        func makeCommand(_ action: InputAction, point: VideoPixelPoint?) -> InputCommandPayload {
            InputCommandPayload(
                session: session,
                connectionEpoch: 1,
                geometryID: 2,
                authorizationSequence: 1,
                gestureID: UUID(),
                sequence: 7,
                action: action,
                protocolPoint: point != nil ? NormalizedPoint(u: 0.5, v: 0.5) : nil,
                videoPixelPoint: point
            )
        }

        // touchDown 精确大端字节校验（使用通用手指 pointerIDGenericFinger = -2，actionButton/buttons = 0）
        let downFrames = ScrcpyControlEncoder.encode(payload: makeCommand(.touchDown(NormalizedPoint(u: 0.5, v: 0.5)), point: pixel))
        #expect(downFrames.count == 1)
        let down = downFrames[0]
        #expect(down.count == 32)
        #expect(down[0] == ScrcpyControlEncoder.messageTypeInjectTouchEvent)
        #expect(down[1] == ScrcpyControlEncoder.androidActionDown)
        #expect(ReplayStreamHelpers.readUInt64BE(down, offset: 2) == ScrcpyControlEncoder.pointerIDGenericFinger)
        #expect(ReplayStreamHelpers.readUInt32BE(down, offset: 10) == 540)
        #expect(ReplayStreamHelpers.readUInt32BE(down, offset: 14) == 1170)
        #expect(ReplayStreamHelpers.readUInt16BE(down, offset: 18) == 1080)
        #expect(ReplayStreamHelpers.readUInt16BE(down, offset: 20) == 2340)
        #expect(ReplayStreamHelpers.readUInt16BE(down, offset: 22) == 0xFFFF)
        #expect(ReplayStreamHelpers.readUInt32BE(down, offset: 24) == 0)
        #expect(ReplayStreamHelpers.readUInt32BE(down, offset: 28) == 0)

        // touchMove / touchUp / touchCancel（含无点位兜底）
        let moveFrames = ScrcpyControlEncoder.encode(payload: makeCommand(.touchMove(NormalizedPoint(u: 0.5, v: 0.5)), point: pixel))
        #expect(moveFrames.count == 1 && moveFrames[0][1] == ScrcpyControlEncoder.androidActionMove)
        #expect(ReplayStreamHelpers.readUInt64BE(moveFrames[0], offset: 2) == ScrcpyControlEncoder.pointerIDGenericFinger)
        #expect(ReplayStreamHelpers.readUInt32BE(moveFrames[0], offset: 24) == 0)
        #expect(ReplayStreamHelpers.readUInt32BE(moveFrames[0], offset: 28) == 0)

        let upFrames = ScrcpyControlEncoder.encode(payload: makeCommand(.touchUp(NormalizedPoint(u: 0.5, v: 0.5)), point: pixel))
        #expect(upFrames.count == 1 && upFrames[0][1] == ScrcpyControlEncoder.androidActionUp)
        #expect(ReplayStreamHelpers.readUInt16BE(upFrames[0], offset: 22) == 0)
        #expect(ReplayStreamHelpers.readUInt32BE(upFrames[0], offset: 28) == 0)

        let cancelFallback = ScrcpyControlEncoder.encode(payload: makeCommand(.touchCancel, point: nil))
        #expect(cancelFallback.count == 1 && cancelFallback[0].count == 32)
        #expect(cancelFallback[0][1] == ScrcpyControlEncoder.androidActionCancel)
        #expect(ReplayStreamHelpers.readUInt16BE(cancelFallback[0], offset: 18) == 1)
        #expect(ReplayStreamHelpers.readUInt16BE(cancelFallback[0], offset: 20) == 1)

        // keyDown / keyUp（如 Back = 4）
        let keyDown = ScrcpyControlEncoder.encode(payload: makeCommand(.keyDown(usage: UInt32(ScrcpyControlEncoder.androidKeycodeBack)), point: nil))
        #expect(keyDown.count == 1 && keyDown[0].count == 14)
        #expect(keyDown[0][0] == ScrcpyControlEncoder.messageTypeInjectKeycode)
        #expect(keyDown[0][1] == ScrcpyControlEncoder.androidActionDown)
        #expect(ReplayStreamHelpers.readUInt32BE(keyDown[0], offset: 2) == 4)

        let keyUp = ScrcpyControlEncoder.encode(payload: makeCommand(.keyUp(usage: UInt32(ScrcpyControlEncoder.androidKeycodeBack)), point: nil))
        #expect(keyUp.count == 1 && keyUp[0][1] == ScrcpyControlEncoder.androidActionUp)

        // 未启用动作与缺失像素坐标不产出脏控制帧
        #expect(ScrcpyControlEncoder.encode(payload: makeCommand(.touchDown(NormalizedPoint(u: 0.5, v: 0.5)), point: nil)).isEmpty)
        #expect(ScrcpyControlEncoder.encode(payload: makeCommand(.hold(NormalizedPoint(u: 0.5, v: 0.5), durationMilliseconds: 500), point: pixel)).isEmpty)
        #expect(ScrcpyControlEncoder.encode(payload: makeCommand(.commitText(RedactedTextPayload("你好")), point: nil)).isEmpty)
    }

    @Test("ScrcpySessionDriver 首部前断流与非法 codec 时立即报错并清理单会话 reverse 与子进程")
    func scrcpyDriverPreHeaderDisconnectAndBadCodecCleanup() async throws {
        // Case 1：首部前仅发 30 字节即断流
        do {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-preheader-eof-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

            let backend = ReplayMockProcessBackend { spec, _ in
                guard let port = spec.localPorts.first else { return }
                DispatchQueue.global().async {
                    let vFD = ReplayStreamHelpers.connectLoopback(port: port)
                    guard vFD >= 0 else { return }
                    let cFD = ReplayStreamHelpers.connectLoopback(port: port)
                    guard cFD >= 0 else {
                        Darwin.close(vFD)
                        return
                    }
                    _ = ReplayStreamHelpers.sendAll(fd: vFD, data: Data(repeating: 0x41, count: 30))
                    Darwin.close(vFD)
                    Darwin.close(cFD)
                }
            }

            let mockAdb = ReplayMockAdbExecutor()
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
            let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-PREHEADER-EOF")
            let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "PreHeaderEOF", transport: .usb)
            let driver = ScrcpySessionDriver(
                record: record,
                identity: identity,
                isViewOnly: false,
                configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-server"),
                supervisor: supervisor,
                adbExecutor: mockAdb
            )

            await #expect(throws: ScrcpyDriverError.protocolFailure("视频流在收到首部前断开")) {
                _ = try await driver.start()
            }
            #expect(await supervisor.runningEntries().isEmpty)
            let cmds = mockAdb.recordedCommands
            #expect(cmds.contains { $0.contains("reverse") && $0.contains("--remove") })
            #expect(!cmds.contains { $0.contains("--remove-all") || $0.contains("kill-server") })
        }

        // Case 2：首部阶段收到不支持的 codec（av01）
        do {
            let ledgerURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("flyn-preheader-badcodec-\(UUID().uuidString)")
                .appendingPathComponent("ledger.json")
            defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

            let badHeader = ReplayStreamHelpers.makeFullHeader(name: "BadCodecPhone", codec: 0x6176_3031, width: 1080, height: 2400)
            let backend = ReplayMockProcessBackend { spec, _ in
                guard let port = spec.localPorts.first else { return }
                DispatchQueue.global().async {
                    let vFD = ReplayStreamHelpers.connectLoopback(port: port)
                    guard vFD >= 0 else { return }
                    _ = ReplayStreamHelpers.sendAll(fd: vFD, data: badHeader)
                    Darwin.close(vFD)
                }
            }

            let mockAdb = ReplayMockAdbExecutor()
            let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
            let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-BAD-CODEC")
            let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "BadCodec", transport: .usb)
            let driver = ScrcpySessionDriver(
                record: record,
                identity: identity,
                isViewOnly: true,
                configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-server"),
                supervisor: supervisor,
                adbExecutor: mockAdb
            )

            await #expect(throws: ScrcpyProtocolError.unsupportedCodec(0x6176_3031)) {
                _ = try await driver.start()
            }
            #expect(await supervisor.runningEntries().isEmpty)
            let cmds = mockAdb.recordedCommands
            #expect(cmds.contains { $0.contains("reverse") && $0.contains("--remove") })
            #expect(!cmds.contains { $0.contains("--remove-all") || $0.contains("kill-server") })
        }
    }

    @Test("ScrcpySessionDriver 拆包首屏后中段截断断流：立即递增代次、解绑控制并阻断后续输入且不与进程退出重复递增")
    func scrcpyDriverMidStreamTruncatedEOFInvalidatesSessionAndBlocksInput() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-midstream-eof-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let (cfgPayload, keyPayload) = try #require(
            ReplayStreamHelpers.encodeAnnexBConfigAndKeyframe(size: PixelSize(width: 320, height: 640))
        )

        let initialStream = ReplayStreamHelpers.makeFullHeader(name: "SplitDropPhone", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload)

        let triggerDropSemaphore = DispatchSemaphore(value: 0)
        defer { triggerDropSemaphore.signal() }
        let exitCallbackLock = OSAllocatedUnfairLock<(@Sendable (Int32) -> Void)?>(initialState: nil)
        let receivedControlBytes = OSAllocatedUnfairLock<Data>(initialState: Data())

        let backend = ReplayMockProcessBackend { spec, onExit in
            exitCallbackLock.withLock { $0 = onExit }
            guard let port = spec.localPorts.first else { return }
            DispatchQueue.global().async {
                let vFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                let cFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard cFD >= 0 else {
                    Darwin.close(vFD)
                    return
                }

                // 故意按 17 字节小块拆包发送首部 + SPS/PPS + IDR
                var offset = initialStream.startIndex
                while offset < initialStream.endIndex {
                    let next = min(offset + 17, initialStream.endIndex)
                    _ = ReplayStreamHelpers.sendAll(fd: vFD, data: Data(initialStream[offset..<next]))
                    offset = next
                }

                // 后台记录收到的控制字节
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
                }

                // 等待测试触发中段截断断流：发声明 500B 负载但仅含 24B 后关闭视频 socket
                _ = triggerDropSemaphore.wait(timeout: .now() + 5)
                let truncatedPacket = ReplayStreamHelpers.makeRawMediaPacketHeader(ptsAndFlags: 33_333, declaredSize: 500)
                    + Data(repeating: 0xCC, count: 24)
                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: truncatedPacket)
                Darwin.close(vFD)
            }
        }

        let timeline = EventTimeline()
        let mockAdb = ReplayMockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-MIDSTREAM-DROP")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "MidDrop", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-server"),
            supervisor: supervisor,
            adbExecutor: mockAdb,
            timeline: timeline,
            initialScreenLockState: .unlocked
        )

        let report = try await driver.start()
        #expect(report.serverDeviceName == "SplitDropPhone")
        let initialGeneration = report.session.generation

        for _ in 0..<120 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.frameSlot.readLatest() != nil)

        let router = InputRouter()
        router.register(session: driver.session)
        let okTap = router.sendTap(
            to: record.id,
            viewPoint: CGPoint(x: 160, y: 320),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        )
        #expect(okTap.wasDispatched)

        for _ in 0..<40 {
            if receivedControlBytes.withLock({ $0.count }) >= 64 { break }
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(receivedControlBytes.withLock { $0.count } == 64)

        // 并发同时触发中段截断断流与服务端异常退出（回归 P0-1 Actor 重入竞态）
        triggerDropSemaphore.signal()
        if let onExit = exitCallbackLock.withLock({ $0 }) {
            onExit(1)
        }

        for _ in 0..<80 {
            let gen = await driver.session.currentSessionKey().generation
            let running = await supervisor.runningEntries()
            if gen > initialGeneration && running.isEmpty {
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        // 给两个并发路径充分收敛窗口后再验证仅递增 1 次
        try? await Task.sleep(for: .milliseconds(80))

        let postDropGen = await driver.session.currentSessionKey().generation
        #expect(postDropGen == initialGeneration + 1)
        #expect(driver.isControlConnected == false)
        #expect(driver.session.currentSnapshot.videoState.isReady == false)

        // 断流后输入必须被拦截，控制通道不得新增任何字节
        let rejectedAfterDrop = router.sendTap(
            to: record.id,
            viewPoint: CGPoint(x: 160, y: 320),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        )
        #expect(!rejectedAfterDrop.wasDispatched)
        #expect(receivedControlBytes.withLock { $0.count } == 64)

        // 事件时间线记录中段截断错误（等待 videoIOQueue 完成 EOF 校验）
        for _ in 0..<40 {
            if timeline.events(for: record.id).contains(where: { $0.message.contains("中段截断") || $0.message.contains("unexpectedEOF") }) {
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        let errorMessages = timeline.events(for: record.id).map(\.message)
        #expect(errorMessages.contains { $0.contains("中段截断") || $0.contains("unexpectedEOF") })

        // 再次确认会话代次严格只递增了一次
        #expect(await driver.session.currentSessionKey().generation == initialGeneration + 1)

        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
        #expect(await supervisor.runningEntries().isEmpty)
    }

    @Test("ScrcpySessionDriver 首部后收到超限包头（超读攻击）立即中断会话并阻断输入")
    func scrcpyDriverMidStreamOversizedPacketInvalidatesSession() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-midstream-oversized-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let (cfgPayload, keyPayload) = try #require(
            ReplayStreamHelpers.encodeAnnexBConfigAndKeyframe(size: PixelSize(width: 320, height: 640))
        )

        let initialStream = ReplayStreamHelpers.makeFullHeader(name: "OversizePhone", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload)

        let triggerOversizeSemaphore = DispatchSemaphore(value: 0)
        defer { triggerOversizeSemaphore.signal() }

        let backend = ReplayMockProcessBackend { spec, _ in
            guard let port = spec.localPorts.first else { return }
            DispatchQueue.global().async {
                let vFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                let cFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard cFD >= 0 else {
                    Darwin.close(vFD)
                    return
                }

                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: initialStream)
                _ = triggerOversizeSemaphore.wait(timeout: .now() + 5)

                // 发送声明 32 MiB 负载的非法帧头（超过默认 16 MiB 上限）
                let oversizedHeader = ReplayStreamHelpers.makeRawMediaPacketHeader(
                    ptsAndFlags: 50_000,
                    declaredSize: 32 * 1024 * 1024
                )
                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: oversizedHeader)
                Darwin.close(vFD)
                Darwin.close(cFD)
            }
        }

        let timeline = EventTimeline()
        let mockAdb = ReplayMockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-OVERSIZE")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "Oversize", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-server"),
            supervisor: supervisor,
            adbExecutor: mockAdb,
            timeline: timeline,
            initialScreenLockState: .unlocked
        )

        let report = try await driver.start()
        let genBefore = report.session.generation

        for _ in 0..<120 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.frameSlot.readLatest() != nil)

        // 触发中段超大包协议错误
        triggerOversizeSemaphore.signal()

        for _ in 0..<80 {
            if await driver.session.currentSessionKey().generation > genBefore { break }
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(await driver.session.currentSessionKey().generation == genBefore + 1)
        #expect(driver.isControlConnected == false)
        #expect(driver.session.currentSnapshot.videoState.isReady == false)

        let router = InputRouter()
        router.register(session: driver.session)
        let blocked = router.sendTap(
            to: record.id,
            viewPoint: CGPoint(x: 160, y: 320),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        )
        #expect(!blocked.wasDispatched)

        let messages = timeline.events(for: record.id).map(\.message)
        #expect(messages.contains { $0.contains("packetTooLarge") })

        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
        #expect(await supervisor.runningEntries().isEmpty)
    }

    @Test("ScrcpySessionDriver 中途会话尺寸变更同步更新元数据且过期代次不会误写新会话")
    func scrcpyDriverMidStreamSessionSizeChangeUpdatesMetadata() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-midstream-resize-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let (cfgPayload, keyPayload) = try #require(
            ReplayStreamHelpers.encodeAnnexBConfigAndKeyframe(size: PixelSize(width: 320, height: 640))
        )

        let initialStream = ReplayStreamHelpers.makeFullHeader(name: "RotatePhone", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload)
        let resizePacket = ScrcpyStreamDemuxer.encodeSessionPacket(width: 640, height: 320, clientResized: true)
        let staleResizePacket = ScrcpyStreamDemuxer.encodeSessionPacket(width: 1200, height: 800, clientResized: false)
        // 紧跟在 staleResizePacket 后的超大包仅用于作为确定性哨兵，证明 videoIOQueue 已完整消费完 staleResizePacket
        let sentinelErrorHeader = ReplayStreamHelpers.makeRawMediaPacketHeader(ptsAndFlags: 99_999, declaredSize: 32 * 1024 * 1024)

        let triggerResizeSemaphore = DispatchSemaphore(value: 0)
        let triggerStaleResizeSemaphore = DispatchSemaphore(value: 0)
        let keepOpenSemaphore = DispatchSemaphore(value: 0)
        defer {
            triggerResizeSemaphore.signal()
            triggerStaleResizeSemaphore.signal()
            keepOpenSemaphore.signal()
        }

        let backend = ReplayMockProcessBackend { spec, _ in
            guard let port = spec.localPorts.first else { return }
            DispatchQueue.global().async {
                let vFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: initialStream)
                _ = triggerResizeSemaphore.wait(timeout: .now() + 5)
                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: resizePacket)
                _ = triggerStaleResizeSemaphore.wait(timeout: .now() + 5)
                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: staleResizePacket + sentinelErrorHeader)
                _ = keepOpenSemaphore.wait(timeout: .now() + 5)
                Darwin.close(vFD)
            }
        }

        let timeline = EventTimeline()
        let mockAdb = ReplayMockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-RESIZE")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "RotatePhone", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: true,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-server"),
            supervisor: supervisor,
            adbExecutor: mockAdb,
            timeline: timeline
        )

        let report = try await driver.start()
        for _ in 0..<120 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.session.currentSnapshot.latestFrame?.sourceSize == PixelSize(width: 320, height: 640))

        // 触发旋转/尺寸变更会话包
        triggerResizeSemaphore.signal()
        for _ in 0..<80 {
            if driver.session.currentSnapshot.latestFrame?.sourceSize == PixelSize(width: 640, height: 320) {
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(driver.session.currentSnapshot.latestFrame?.sourceSize == PixelSize(width: 640, height: 320))

        // 推进会话代次后，旧连接晚到的 sessionSizeChanged 不得污染新代次或复活视频就绪态
        _ = await driver.session.invalidateSessionAndBeginReconnect(
            reason: "模拟代次推进检验旧尺寸包淘汰",
            recoverable: true,
            keepVideoFrozen: true
        )
        let invalidatedGen = await driver.session.currentSessionKey().generation
        #expect(invalidatedGen == report.session.generation + 1)

        triggerStaleResizeSemaphore.signal()
        // 确定性等待：直到哨兵 packetTooLarge 出现在 timeline，证明 staleResizePacket 已被 demuxer 消费并派发
        for _ in 0..<80 {
            if timeline.events(for: record.id).contains(where: { $0.message.contains("packetTooLarge") }) {
                break
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        // 等待 DeviceSession actor 队列排空
        _ = await driver.session.currentSessionKey()

        #expect(driver.session.currentSnapshot.latestFrame?.sourceSize == PixelSize(width: 640, height: 320))
        #expect(driver.session.currentSnapshot.videoState.isReady == false)
        #expect(await driver.session.currentSessionKey().generation == invalidatedGen)

        keepOpenSemaphore.signal()
        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
    }

    @Test("ScrcpySessionDriver 回归 P0-2：切换仅投屏再切回可控后，视频断流仍能立即失效会话并阻断输入")
    func scrcpyDriverViewOnlyTogglePreservesDisconnectProtection() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-viewonly-toggle-drop-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let (cfgPayload, keyPayload) = try #require(
            ReplayStreamHelpers.encodeAnnexBConfigAndKeyframe(size: PixelSize(width: 320, height: 640))
        )

        let initialStream = ReplayStreamHelpers.makeFullHeader(name: "ToggleDropPhone", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload)
        let postToggleKeyframe = ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: true, isKeyframe: false, payload: cfgPayload)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 50_000, isConfig: false, isKeyframe: true, payload: keyPayload)

        let triggerSecondKeyframe = DispatchSemaphore(value: 0)
        let triggerDropSemaphore = DispatchSemaphore(value: 0)
        defer {
            triggerSecondKeyframe.signal()
            triggerDropSemaphore.signal()
        }

        let receivedControlBytes = OSAllocatedUnfairLock<Data>(initialState: Data())
        let backend = ReplayMockProcessBackend { spec, _ in
            guard let port = spec.localPorts.first else { return }
            DispatchQueue.global().async {
                let vFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                let cFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard cFD >= 0 else {
                    Darwin.close(vFD)
                    return
                }

                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: initialStream)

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
                }

                _ = triggerSecondKeyframe.wait(timeout: .now() + 5)
                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: postToggleKeyframe)

                _ = triggerDropSemaphore.wait(timeout: .now() + 5)
                Darwin.close(vFD)
            }
        }

        let mockAdb = ReplayMockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-TOGGLE-DROP")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "ToggleDrop", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-server"),
            supervisor: supervisor,
            adbExecutor: mockAdb,
            initialScreenLockState: .unlocked
        )

        _ = try await driver.start()
        for _ in 0..<120 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.frameSlot.readLatest() != nil)

        // 切仅投屏（DeviceSession.generation 递增）再切回可控
        await driver.setViewOnly(true)
        let genInViewOnly = await driver.session.currentSessionKey().generation
        await driver.setViewOnly(false)
        #expect(driver.isControlConnected == true)

        // 切回后新代次关键帧仍能正常解码
        let framesBefore = driver.decoder.metrics.decodedFrames
        triggerSecondKeyframe.signal()
        for _ in 0..<120 {
            if driver.decoder.metrics.decodedFrames > framesBefore { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.decoder.metrics.decodedFrames > framesBefore)

        // 此时发生视频断流，驱动必须识别并立即失效会话、摘除控制传输、阻断输入
        triggerDropSemaphore.signal()
        for _ in 0..<80 {
            if await driver.session.currentSessionKey().generation > genInViewOnly { break }
            try? await Task.sleep(for: .milliseconds(20))
        }

        #expect(await driver.session.currentSessionKey().generation == genInViewOnly + 1)
        #expect(driver.isControlConnected == false)
        #expect(driver.session.currentSnapshot.videoState.isReady == false)

        let router = InputRouter()
        router.register(session: driver.session)
        let blocked = router.sendTap(
            to: record.id,
            viewPoint: CGPoint(x: 160, y: 320),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        )
        #expect(!blocked.wasDispatched)
        #expect(receivedControlBytes.withLock { $0.isEmpty })

        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
    }

    @Test("ScrcpySessionDriver 回归 P1-3：拒绝重复 start() 且 stop() 后不再复活已销毁解码器")
    func scrcpyDriverRejectsDuplicateStartAndRestartAfterStop() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-dup-start-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let header = ReplayStreamHelpers.makeFullHeader(name: "DupGuardPhone", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
        let keepOpenSemaphore = DispatchSemaphore(value: 0)
        defer { keepOpenSemaphore.signal() }

        let backend = ReplayMockProcessBackend { spec, _ in
            guard let port = spec.localPorts.first else { return }
            DispatchQueue.global().async {
                let vFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: header)
                _ = keepOpenSemaphore.wait(timeout: .now() + 5)
                Darwin.close(vFD)
            }
        }

        let mockAdb = ReplayMockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-DUP-START")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "DupGuard", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: true,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-server"),
            supervisor: supervisor,
            adbExecutor: mockAdb
        )

        _ = try await driver.start()

        // 运行中再次 start() 必须被拦截且不得污染原会话资源
        await #expect(throws: ScrcpyDriverError.protocolFailure("scrcpy 会话已在运行或已销毁，不支持重复启动")) {
            _ = try await driver.start()
        }
        #expect(await supervisor.runningEntries().count == 1)

        keepOpenSemaphore.signal()
        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
        #expect(await supervisor.runningEntries().isEmpty)

        // stop() 销毁解码器后再次 start() 必须明确失败
        await #expect(throws: ScrcpyDriverError.protocolFailure("scrcpy 会话已在运行或已销毁，不支持重复启动")) {
            _ = try await driver.start()
        }
    }

    @Test("ScrcpySessionDriver 回归 P1-A：并发交错切换 setViewOnly 与视频断流不会倒退代次或漏报失效")
    func scrcpyDriverConcurrentViewOnlyAndDisconnectMaintainsInvariants() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-concurrent-vo-drop-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let (cfgPayload, keyPayload) = try #require(
            ReplayStreamHelpers.encodeAnnexBConfigAndKeyframe(size: PixelSize(width: 320, height: 640))
        )
        let initialStream = ReplayStreamHelpers.makeFullHeader(name: "ConcurrentVO", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload)

        let triggerDropSemaphore = DispatchSemaphore(value: 0)
        defer { triggerDropSemaphore.signal() }

        let backend = ReplayMockProcessBackend { spec, _ in
            guard let port = spec.localPorts.first else { return }
            DispatchQueue.global().async {
                let vFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                let cFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard cFD >= 0 else {
                    Darwin.close(vFD)
                    return
                }
                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: initialStream)
                _ = triggerDropSemaphore.wait(timeout: .now() + 5)
                Darwin.close(vFD)
                Darwin.close(cFD)
            }
        }

        let mockAdb = ReplayMockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-CONCURRENT-VO")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "ConcurrentVO", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-server"),
            supervisor: supervisor,
            adbExecutor: mockAdb,
            initialScreenLockState: .unlocked
        )

        let report = try await driver.start()
        for _ in 0..<120 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.frameSlot.readLatest() != nil)

        // 并发交错切换 setViewOnly(true) / setViewOnly(false) / setViewOnly(true)，并同时触发视频断流
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await driver.setViewOnly(true) }
            group.addTask { await driver.setViewOnly(false) }
            group.addTask { await driver.setViewOnly(true) }
            group.addTask {
                triggerDropSemaphore.signal()
            }
        }

        for _ in 0..<80 {
            if !driver.session.currentSnapshot.videoState.isReady { break }
            try? await Task.sleep(for: .milliseconds(20))
        }

        // 无论时序如何交错：最终必须处于视频中断态、控制已摘除、代次单调递增且输入被阻断
        #expect(driver.session.currentSnapshot.videoState.isReady == false)
        #expect(driver.isControlConnected == false)
        #expect(await driver.session.currentSessionKey().generation > report.session.generation)

        let router = InputRouter()
        router.register(session: driver.session)
        let blocked = router.sendTap(
            to: record.id,
            viewPoint: CGPoint(x: 160, y: 320),
            viewport: SurfaceViewport(boundsSize: CGSize(width: 320, height: 640))
        )
        #expect(!blocked.wasDispatched)

        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
    }

    @Test("ScrcpySessionDriver 回归 P1-2：并发 setViewOnly(true) 紧跟 setViewOnly(false) 后新关键帧仍正常解码不冻屏")
    func scrcpyDriverConcurrentViewOnlyToggleResetsDecoderAndKeepsDecoding() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-concurrent-vo-decode-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let (cfgPayload, keyPayload) = try #require(
            ReplayStreamHelpers.encodeAnnexBConfigAndKeyframe(size: PixelSize(width: 320, height: 640))
        )
        let initialStream = ReplayStreamHelpers.makeFullHeader(name: "ConcurrentDecode", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload)
        let nextKeyframe = ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 33_333, isConfig: true, isKeyframe: false, payload: cfgPayload)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 50_000, isConfig: false, isKeyframe: true, payload: keyPayload)

        let triggerNextKeyframe = DispatchSemaphore(value: 0)
        let keepOpenSemaphore = DispatchSemaphore(value: 0)
        defer {
            triggerNextKeyframe.signal()
            keepOpenSemaphore.signal()
        }

        let backend = ReplayMockProcessBackend { spec, _ in
            guard let port = spec.localPorts.first else { return }
            DispatchQueue.global().async {
                let vFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                let cFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard cFD >= 0 else {
                    Darwin.close(vFD)
                    return
                }
                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: initialStream)
                _ = triggerNextKeyframe.wait(timeout: .now() + 5)
                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: nextKeyframe)
                _ = keepOpenSemaphore.wait(timeout: .now() + 5)
                Darwin.close(vFD)
                Darwin.close(cFD)
            }
        }

        let mockAdb = ReplayMockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-CONCURRENT-DECODE")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "ConcurrentDecode", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-server"),
            supervisor: supervisor,
            adbExecutor: mockAdb,
            initialScreenLockState: .unlocked
        )

        _ = try await driver.start()
        for _ in 0..<120 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.frameSlot.readLatest() != nil)

        // 并发发起 setViewOnly(true) 与 setViewOnly(false)，再显式收尾为可控态
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await driver.setViewOnly(true) }
            group.addTask { await driver.setViewOnly(false) }
        }
        await driver.setViewOnly(false)

        let decodedBefore = driver.decoder.metrics.decodedFrames
        triggerNextKeyframe.signal()
        for _ in 0..<120 {
            if driver.decoder.metrics.decodedFrames > decodedBefore { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.decoder.metrics.decodedFrames > decodedBefore)
        #expect(driver.isControlConnected == true)

        keepOpenSemaphore.signal()
        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
    }

    @Test("ScrcpySessionDriver 回归：start() 前调用 setViewOnly(true) 对齐解码器代次仍正常首屏解码")
    func scrcpyDriverPreStartSetViewOnlyStillDecodesFirstFrame() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-prestart-vo-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        let (cfgPayload, keyPayload) = try #require(
            ReplayStreamHelpers.encodeAnnexBConfigAndKeyframe(size: PixelSize(width: 320, height: 640))
        )
        let stream = ReplayStreamHelpers.makeFullHeader(name: "PreStartVO", codec: ScrcpyProtocol.codecIDH264, width: 320, height: 640)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 0, isConfig: true, isKeyframe: false, payload: cfgPayload)
            + ScrcpyStreamDemuxer.encodeMediaPacket(ptsMicros: 16_666, isConfig: false, isKeyframe: true, payload: keyPayload)

        let keepOpenSemaphore = DispatchSemaphore(value: 0)
        defer { keepOpenSemaphore.signal() }

        let backend = ReplayMockProcessBackend { spec, _ in
            guard let port = spec.localPorts.first else { return }
            DispatchQueue.global().async {
                let vFD = ReplayStreamHelpers.connectLoopback(port: port)
                guard vFD >= 0 else { return }
                _ = ReplayStreamHelpers.sendAll(fd: vFD, data: stream)
                _ = keepOpenSemaphore.wait(timeout: .now() + 5)
                Darwin.close(vFD)
            }
        }

        let mockAdb = ReplayMockAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-PRESTART-VO")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "PreStartVO", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: false,
            configuration: ScrcpySessionConfiguration(adbPath: "/usr/bin/mock-adb", scrcpyServerPath: "/tmp/mock-server"),
            supervisor: supervisor,
            adbExecutor: mockAdb,
            initialScreenLockState: .unlocked
        )

        // 在 start() 前切仅投屏，使 DeviceSession.generation 提前递增到 2
        await driver.setViewOnly(true)
        let report = try await driver.start()
        #expect(report.isViewOnly == true)
        #expect(report.controlConnected == false)

        for _ in 0..<120 {
            if driver.frameSlot.readLatest() != nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        #expect(driver.frameSlot.readLatest() != nil)

        keepOpenSemaphore.signal()
        let stopReport = await driver.stop()
        #expect(stopReport.reverseRemoved == true)
        #expect(stopReport.decodedFrames >= 1)
    }

    @Test("ScrcpySessionDriver 回归：accept 等待期调用 stop() 毫秒级唤醒并清理，且 stop() 挂起期并发 start() 被拒")
    func scrcpyDriverStopWakesBlockedAcceptImmediatelyAndBlocksConcurrentStart() async throws {
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("flyn-accept-stop-\(UUID().uuidString)")
            .appendingPathComponent("ledger.json")
        defer { try? FileManager.default.removeItem(at: ledgerURL.deletingLastPathComponent()) }

        // 模拟服务端已启动但从不连回本机回环端口，迫使 start() 阻塞在 accept(timeout=10s)
        let spawnedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
        let backend = ReplayMockProcessBackend { _, _ in
            spawnedFlag.withLock { $0 = true }
        }

        // 自定义 ADB 执行器：在 reverse --remove 阶段短暂挂起，制造 stop() 挂起窗口供并发 start() 撞击
        final class DelayedRemoveAdbExecutor: AdbCommandExecuting, @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock(initialState: [([String])]())
            var recordedCommands: [[String]] { lock.withLock { $0 } }
            func run(adbPath: String, arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String) {
                lock.withLock { $0.append(arguments) }
                if arguments.contains("--remove") {
                    try? await Task.sleep(for: .milliseconds(80))
                }
                return (0, "", "")
            }
        }

        let delayedAdb = DelayedRemoveAdbExecutor()
        let supervisor = ProcessSupervisor(ledgerURL: ledgerURL, backend: backend)
        let identity = DeviceIdentityToken(verifiedIdentifier: "MOCK-ACCEPT-STOP")
        let record = DeviceRecord(platform: .android, verifiedIdentity: identity, displayName: "AcceptStop", transport: .usb)
        let driver = ScrcpySessionDriver(
            record: record,
            identity: identity,
            isViewOnly: true,
            configuration: ScrcpySessionConfiguration(
                adbPath: "/usr/bin/mock-adb",
                scrcpyServerPath: "/tmp/mock-server",
                acceptTimeoutSeconds: 10.0
            ),
            supervisor: supervisor,
            adbExecutor: delayedAdb
        )

        let startTask = Task {
            try await driver.start()
        }

        // 等待服务端拉起并进入 accept() 阻塞
        for _ in 0..<100 {
            if spawnedFlag.withLock({ $0 }) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(spawnedFlag.withLock { $0 } == true)
        try? await Task.sleep(for: .milliseconds(40))

        let stopStartNs = DispatchTime.now().uptimeNanoseconds
        let stopTask = Task {
            await driver.stop()
        }
        // 在 stop() 挂起执行 reverse --remove 的窗口内并发调用 start()，必须立即被拒
        try? await Task.sleep(for: .milliseconds(15))
        await #expect(throws: ScrcpyDriverError.protocolFailure("scrcpy 会话已在运行或已销毁，不支持重复启动")) {
            _ = try await driver.start()
        }

        let _ = await stopTask.value
        var startThrew = false
        do {
            _ = try await startTask.value
        } catch {
            startThrew = true
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - stopStartNs) / 1_000_000.0

        #expect(startThrew == true)
        #expect(elapsedMs < 2_000.0, "stop() 应经自唤醒管道立即中止 accept()，不应卡到 10s 超时，实际耗时 \(elapsedMs) ms")
        #expect(await supervisor.runningEntries().isEmpty)
        let cmds = delayedAdb.recordedCommands
        // 外部 stop() 与 start() catch 内的 stop() 并发时，reverse --remove 恰好执行 1 次且不含全局清理
        #expect(cmds.filter { $0.contains("reverse") && $0.contains("--remove") }.count == 1)
        #expect(!cmds.contains { $0.contains("--remove-all") || $0.contains("kill-server") })
    }
}
