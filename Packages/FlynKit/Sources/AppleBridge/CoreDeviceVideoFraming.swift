import DeviceCore
import Foundation
import Media

/// 私有 AF_UNIX 视频通道的二进制封包常量（Python 桥 → Swift VideoToolboxDecoder）。
///
/// 固定 32 字节大端帧头：
/// - bytes 0..<4:   magic = 0x464C4E56 ("FLNV")
/// - bytes 4..<12:  sessionGeneration (UInt64 BE)
/// - bytes 12..<20: ptsNanoseconds (UInt64 BE)
/// - bytes 20..<24: flags (UInt32 BE)
///     - bit 0 (0x01): codec (1 = HEVC, 0 = H.264)
///     - bit 1 (0x02): isKeyframe
///     - bit 2 (0x04): isConfig
///     - bit 3 (0x08): framing (1 = lengthPrefixed4Byte, 0 = annexB)
/// - bytes 24..<28: orientationDegrees (Int32 BE: 0, 90, 180, 270, or -1 unknown)
/// - bytes 28..<32: payloadLength (UInt32 BE)
public enum CoreDeviceVideoFraming {
    public static let magic: UInt32 = 0x464C_4E56 // "FLNV"
    public static let headerLength: Int = 32

    public static let flagCodecHEVC: UInt32 = 1 << 0
    public static let flagKeyframe: UInt32 = 1 << 1
    public static let flagConfig: UInt32 = 1 << 2
    public static let flagLengthPrefixed4Byte: UInt32 = 1 << 3
}

public struct CoreDeviceVideoFramePacket: Sendable, Equatable {
    public let sessionGeneration: UInt64
    public let orientation: VideoOrientation
    public let unit: EncodedVideoUnit

    public init(
        sessionGeneration: UInt64,
        orientation: VideoOrientation,
        unit: EncodedVideoUnit
    ) {
        self.sessionGeneration = sessionGeneration
        self.orientation = orientation
        self.unit = unit
    }
}

public enum CoreDeviceVideoFramingError: Error, Sendable, Equatable {
    case invalidMagic(UInt32)
    case packetTooLarge(size: UInt32, limit: Int)
    case unexpectedEOF(pendingBytes: Int)
}

/// 增量解析私有视频通道帧流，完整处理拆包（短读）、粘包、非法魔数与包长度限制。
public struct CoreDeviceVideoStreamDemuxer: Sendable {
    public let maxPacketBytes: Int
    private var buffer = Data()

    public init(maxPacketBytes: Int = 16 * 1024 * 1024) {
        self.maxPacketBytes = max(1024, maxPacketBytes)
    }

    public static func encodePacket(_ packet: CoreDeviceVideoFramePacket) -> Data {
        var flags: UInt32 = 0
        if packet.unit.codec == .hevc { flags |= CoreDeviceVideoFraming.flagCodecHEVC }
        if packet.unit.isKeyframe { flags |= CoreDeviceVideoFraming.flagKeyframe }
        if packet.unit.isConfig { flags |= CoreDeviceVideoFraming.flagConfig }
        if packet.unit.framing == .lengthPrefixed4Byte { flags |= CoreDeviceVideoFraming.flagLengthPrefixed4Byte }

        var data = Data(capacity: CoreDeviceVideoFraming.headerLength + packet.unit.payload.count)
        appendBE(CoreDeviceVideoFraming.magic, to: &data)
        appendBE(packet.sessionGeneration, to: &data)
        appendBE(packet.unit.presentationTimestampNanoseconds, to: &data)
        appendBE(flags, to: &data)
        appendBE(Int32(packet.orientation.rawValue), to: &data)
        appendBE(UInt32(packet.unit.payload.count), to: &data)
        data.append(packet.unit.payload)
        return data
    }

    public mutating func feed(_ chunk: Data) throws -> [CoreDeviceVideoFramePacket] {
        buffer.append(chunk)
        var packets: [CoreDeviceVideoFramePacket] = []

        while buffer.count >= CoreDeviceVideoFraming.headerLength {
            let magic = readUInt32BE(buffer, offset: 0)
            guard magic == CoreDeviceVideoFraming.magic else {
                throw CoreDeviceVideoFramingError.invalidMagic(magic)
            }

            let sessionGeneration = readUInt64BE(buffer, offset: 4)
            let ptsNanos = readUInt64BE(buffer, offset: 12)
            let flags = readUInt32BE(buffer, offset: 20)
            let orientationRaw = Int32(bitPattern: readUInt32BE(buffer, offset: 24))
            let payloadLength = readUInt32BE(buffer, offset: 28)

            guard Int(payloadLength) <= maxPacketBytes else {
                throw CoreDeviceVideoFramingError.packetTooLarge(size: payloadLength, limit: maxPacketBytes)
            }

            let totalSize = CoreDeviceVideoFraming.headerLength + Int(payloadLength)
            guard buffer.count >= totalSize else {
                break
            }

            let payloadStart = buffer.index(buffer.startIndex, offsetBy: CoreDeviceVideoFraming.headerLength)
            let payloadEnd = buffer.index(payloadStart, offsetBy: Int(payloadLength))
            let payload = Data(buffer[payloadStart..<payloadEnd])
            buffer.removeSubrange(buffer.startIndex..<payloadEnd)

            let codec: VideoCodecKind = (flags & CoreDeviceVideoFraming.flagCodecHEVC) != 0 ? .hevc : .h264
            let isKeyframe = (flags & CoreDeviceVideoFraming.flagKeyframe) != 0
            let isConfig = (flags & CoreDeviceVideoFraming.flagConfig) != 0
            let framing: BitstreamFraming = (flags & CoreDeviceVideoFraming.flagLengthPrefixed4Byte) != 0
                ? .lengthPrefixed4Byte
                : .annexB
            let orientation = VideoOrientation(rawValue: Int(orientationRaw)) ?? .unknown

            let unit = EncodedVideoUnit(
                codec: codec,
                framing: framing,
                payload: payload,
                presentationTimestampNanoseconds: ptsNanos,
                isConfig: isConfig,
                isKeyframe: isKeyframe
            )
            packets.append(
                CoreDeviceVideoFramePacket(
                    sessionGeneration: sessionGeneration,
                    orientation: orientation,
                    unit: unit
                )
            )
        }

        return packets
    }

    public func checkCleanEOF() throws {
        if !buffer.isEmpty {
            throw CoreDeviceVideoFramingError.unexpectedEOF(pendingBytes: buffer.count)
        }
    }

    private static func appendBE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, offset: offset))
        let lo = UInt64(readUInt32BE(data, offset: offset + 4))
        return (hi << 32) | lo
    }
}
