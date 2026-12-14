import CoreMedia
import Foundation

/// 支持的视频压缩编码格式。
public enum VideoCodecKind: String, Sendable, Codable, Hashable {
    case h264
    case hevc
}

/// 码流封装格式。
public enum BitstreamFraming: Sendable, Equatable {
    case annexB
    case lengthPrefixed4Byte
}

/// 协议适配器还原后的通用编码单元。
public struct EncodedVideoUnit: Sendable, Equatable {
    public let codec: VideoCodecKind
    public let framing: BitstreamFraming
    public let payload: Data
    public let presentationTimestampNanoseconds: UInt64
    public let isConfig: Bool
    public let isKeyframe: Bool

    public init(
        codec: VideoCodecKind,
        framing: BitstreamFraming = .annexB,
        payload: Data,
        presentationTimestampNanoseconds: UInt64,
        isConfig: Bool = false,
        isKeyframe: Bool = false
    ) {
        self.codec = codec
        self.framing = framing
        self.payload = payload
        self.presentationTimestampNanoseconds = presentationTimestampNanoseconds
        self.isConfig = isConfig
        self.isKeyframe = isKeyframe
    }
}

/// 从 H.264 / HEVC 码流中提取的参数集。
public struct ExtractedParameterSets: Sendable, Equatable {
    public var vps: [Data] = []
    public var sps: [Data] = []
    public var pps: [Data] = []

    public init(vps: [Data] = [], sps: [Data] = [], pps: [Data] = []) {
        self.vps = vps
        self.sps = sps
        self.pps = pps
    }

    public func isComplete(for codec: VideoCodecKind) -> Bool {
        switch codec {
        case .h264:
            return !sps.isEmpty && !pps.isEmpty
        case .hevc:
            return !vps.isEmpty && !sps.isEmpty && !pps.isEmpty
        }
    }
}

public enum BitstreamParseError: Error, Sendable, Equatable {
    case emptyPayload
    case truncatedLengthPrefix
    case invalidNALUnitLength
    case unsupportedFormatDescription(OSStatus)
}

/// Annex B 与 4 字节长前缀（AVCC/HVCC）NAL 单元解析与转换工具。
public enum VideoBitstreamParser {
    /// 将 Annex B（3 字节 0x000001 或 4 字节 0x00000001 起始码）拆分为独立 NAL 单元（不含起始码）。
    public static func splitAnnexBNALUnits(_ data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        let bytes = Array(data)
        let count = bytes.count
        var nalRanges: [Range<Int>] = []

        var i = 0
        var currentStart: Int?

        while i < count {
            if let prefixLen = startCodeLength(in: bytes, at: i) {
                if let start = currentStart, start < i {
                    nalRanges.append(start..<i)
                }
                i += prefixLen
                currentStart = i
            } else {
                i += 1
            }
        }

        if let start = currentStart, start < count {
            nalRanges.append(start..<count)
        } else if nalRanges.isEmpty {
            // 若输入本身不含起始码，保留空列表以防把脏数据误当成完整 NAL。
            return []
        }

        return nalRanges.compactMap { range in
            guard !range.isEmpty else { return nil }
            return Data(bytes[range])
        }
    }

    /// 将 4 字节大端长前缀码流拆分为独立 NAL 单元。
    public static func splitLengthPrefixedNALUnits(_ data: Data) throws -> [Data] {
        guard !data.isEmpty else { throw BitstreamParseError.emptyPayload }
        var units: [Data] = []
        var offset = data.startIndex
        let end = data.endIndex

        while offset < end {
            guard end - offset >= 4 else {
                throw BitstreamParseError.truncatedLengthPrefix
            }
            let b0 = UInt32(data[offset])
            let b1 = UInt32(data[offset + 1])
            let b2 = UInt32(data[offset + 2])
            let b3 = UInt32(data[offset + 3])
            let nalLength = Int((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
            offset += 4

            guard nalLength > 0, end - offset >= nalLength else {
                throw BitstreamParseError.invalidNALUnitLength
            }
            units.append(Data(data[offset..<(offset + nalLength)]))
            offset += nalLength
        }

        return units
    }

    /// 将独立 NAL 单元序列化为 4 字节大端长前缀缓冲（AVCC / HVCC）。
    public static func makeLengthPrefixedData(from nalUnits: [Data]) -> Data {
        let totalLength = nalUnits.reduce(0) { $0 + 4 + $1.count }
        var output = Data(capacity: totalLength)
        for nal in nalUnits where !nal.isEmpty {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { output.append(contentsOf: $0) }
            output.append(nal)
        }
        return output
    }

    /// 将独立 NAL 单元序列化为 4 字节 Annex B 码流（用于测试和协议互通）。
    public static func makeAnnexBData(from nalUnits: [Data]) -> Data {
        let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
        var output = Data()
        for nal in nalUnits where !nal.isEmpty {
            output.append(contentsOf: startCode)
            output.append(nal)
        }
        return output
    }

    /// 提取 H.264 的 SPS/PPS 或 HEVC 的 VPS/SPS/PPS，并返回非参数集的切片 NAL 单元及关键帧标记。
    public static func inspectNALUnits(
        _ nalUnits: [Data],
        codec: VideoCodecKind
    ) -> (parameterSets: ExtractedParameterSets, sliceNALUnits: [Data], containsKeyframe: Bool) {
        var params = ExtractedParameterSets()
        var slices: [Data] = []
        var hasKeyframe = false

        for nal in nalUnits where !nal.isEmpty {
            switch codec {
            case .h264:
                let nalType = nal[nal.startIndex] & 0x1F
                switch nalType {
                case 7:
                    params.sps.append(nal)
                case 8:
                    params.pps.append(nal)
                case 5:
                    hasKeyframe = true
                    slices.append(nal)
                case 6, 9:
                    // SEI / AUD 可跳过或按需忽略。
                    continue
                default:
                    slices.append(nal)
                }

            case .hevc:
                let nalType = (nal[nal.startIndex] >> 1) & 0x3F
                switch nalType {
                case 32:
                    params.vps.append(nal)
                case 33:
                    params.sps.append(nal)
                case 34:
                    params.pps.append(nal)
                case 19, 20, 21:
                    // IDR_W_RADL / IDR_N_LP / CRA_NUT
                    hasKeyframe = true
                    slices.append(nal)
                case 35, 39, 40:
                    // AUD / SEI
                    continue
                default:
                    slices.append(nal)
                }
            }
        }

        return (params, slices, hasKeyframe)
    }

    /// 由提取的参数集创建 VideoToolbox 所需的 CMVideoFormatDescription。
    public static func createFormatDescription(
        codec: VideoCodecKind,
        parameterSets: ExtractedParameterSets
    ) throws -> CMVideoFormatDescription {
        var formatDescription: CMVideoFormatDescription?
        let status: OSStatus

        switch codec {
        case .h264:
            let all = parameterSets.sps + parameterSets.pps
            status = withParameterSetPointers(all) { pointers, sizes in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDescription
                )
            }
        case .hevc:
            let all = parameterSets.vps + parameterSets.sps + parameterSets.pps
            status = withParameterSetPointers(all) { pointers, sizes in
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &formatDescription
                )
            }
        }

        guard status == noErr, let formatDescription else {
            throw BitstreamParseError.unsupportedFormatDescription(status)
        }
        return formatDescription
    }

    private static func withParameterSetPointers<R>(
        _ sets: [Data],
        _ body: ([UnsafePointer<UInt8>], [Int]) -> R
    ) -> R {
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        pointers.reserveCapacity(sets.count)
        sizes.reserveCapacity(sets.count)

        func recurse(index: Int) -> R {
            if index == sets.count {
                return body(pointers, sizes)
            }
            return sets[index].withUnsafeBytes { rawBuffer in
                let typed = rawBuffer.bindMemory(to: UInt8.self)
                pointers.append(typed.baseAddress!)
                sizes.append(sets[index].count)
                return recurse(index: index + 1)
            }
        }

        return recurse(index: 0)
    }

    private static func startCodeLength(in bytes: [UInt8], at index: Int) -> Int? {
        let count = bytes.count
        if index + 3 < count &&
            bytes[index] == 0x00 &&
            bytes[index + 1] == 0x00 &&
            bytes[index + 2] == 0x00 &&
            bytes[index + 3] == 0x01 {
            return 4
        }
        if index + 2 < count &&
            bytes[index] == 0x00 &&
            bytes[index + 1] == 0x00 &&
            bytes[index + 2] == 0x01 {
            return 3
        }
        return nil
    }
}
