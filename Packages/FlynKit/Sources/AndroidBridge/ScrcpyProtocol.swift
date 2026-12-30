import DeviceCore
import Foundation
import Media

/// scrcpy 5.0.1 协议常量（升级版本时必须配套回归协议样本与真机测试）。
public enum ScrcpyProtocol {
    public static let supportedServerVersion = "5.0.1"
    public static let deviceNameHeaderLength = 64
    public static let videoCodecHeaderLength = 4
    public static let packetHeaderLength = 12

    public static let codecIDH264: UInt32 = 0x6832_3634 // "h264"
    public static let codecIDH265: UInt32 = 0x6832_3635 // "h265"

    /// scrcpy 5.0.1 统一 12 字节包头标志位：
    /// - bit 63 = 1：12 字节视频会话头包（包含 width / height，无负载）
    /// - bit 63 = 0：12 字节媒体帧头（bit 62 = config, bit 61 = keyframe, 低 61 位 = PTS µs）+ packetSize 负载
    public static let flagSessionPacket: UInt64 = 1 << 63
    public static let flagConfigPacket: UInt64 = 1 << 62
    public static let flagKeyframePacket: UInt64 = 1 << 61
    public static let ptsMask: UInt64 = ~(flagSessionPacket | flagConfigPacket | flagKeyframePacket)
}

public struct ScrcpyStreamHeader: Sendable, Equatable {
    public let deviceName: String
    public let codec: VideoCodecKind
    public let initialSize: PixelSize

    public init(deviceName: String, codec: VideoCodecKind, initialSize: PixelSize) {
        self.deviceName = deviceName
        self.codec = codec
        self.initialSize = initialSize
    }
}

public enum ScrcpyStreamEvent: Sendable, Equatable {
    case header(ScrcpyStreamHeader)
    case sessionSizeChanged(size: PixelSize, clientResized: Bool)
    case unit(EncodedVideoUnit)
}

public enum ScrcpyProtocolError: Error, Sendable, Equatable {
    case unsupportedCodec(UInt32)
    case invalidSessionDimensions(width: UInt32, height: UInt32)
    case expectedInitialSessionPacket
    case packetTooLarge(size: UInt32, limit: Int)
    case serverVersionMismatch(expected: String, actual: String)
    case unexpectedEOF(stage: String, pendingBytes: Int)
}

/// 增量解析 scrcpy 5.0.1 视频流：
/// 1. 64 字节设备名头；
/// 2. 4 字节 codec ID（`h264` / `h265`）；
/// 3. 12 字节视频会话头包（`bit 63 == 1`，给出当前捕获分辨率，旋转或折叠时也会重复下发）；
/// 4. 逐帧 12 字节媒体帧头（`bit 63 == 0`）+ 负载。
///
/// 完整处理短读（拆包）、粘包、超大外部包长度限制与意外 EOF。
public struct ScrcpyStreamDemuxer: Sendable {
    private enum Stage: Sendable {
        case awaitingDeviceName
        case awaitingCodecID(deviceName: String)
        case awaitingInitialSessionPacket(deviceName: String, codec: VideoCodecKind)
        case awaitingPacketHeader(codec: VideoCodecKind)
        case awaitingFramePayload(codec: VideoCodecKind, ptsMicros: UInt64, isConfig: Bool, isKeyframe: Bool, size: Int)
    }

    public let maxPacketBytes: Int
    private var stage: Stage = .awaitingDeviceName
    private var buffer = Data()

    public init(maxPacketBytes: Int = 16 * 1024 * 1024) {
        self.maxPacketBytes = max(1024, maxPacketBytes)
    }

    /// 核对服务端版本是否匹配固定基线。
    public static func validateServerVersion(_ version: String) throws {
        guard version == ScrcpyProtocol.supportedServerVersion else {
            throw ScrcpyProtocolError.serverVersionMismatch(
                expected: ScrcpyProtocol.supportedServerVersion,
                actual: version
            )
        }
    }

    public mutating func feed(_ chunk: Data) throws -> [ScrcpyStreamEvent] {
        buffer.append(chunk)
        var events: [ScrcpyStreamEvent] = []

        while true {
            switch stage {
            case .awaitingDeviceName:
                guard buffer.count >= ScrcpyProtocol.deviceNameHeaderLength else { return events }
                let rawName = consume(ScrcpyProtocol.deviceNameHeaderLength)
                let trimmed = rawName.prefix { $0 != 0 }
                let name = String(decoding: trimmed, as: UTF8.self)
                stage = .awaitingCodecID(deviceName: name)

            case .awaitingCodecID(let deviceName):
                guard buffer.count >= ScrcpyProtocol.videoCodecHeaderLength else { return events }
                let rawCodec = consume(ScrcpyProtocol.videoCodecHeaderLength)
                let codecID = readUInt32BE(rawCodec, offset: 0)
                let codec: VideoCodecKind
                switch codecID {
                case ScrcpyProtocol.codecIDH264:
                    codec = .h264
                case ScrcpyProtocol.codecIDH265:
                    codec = .hevc
                default:
                    throw ScrcpyProtocolError.unsupportedCodec(codecID)
                }
                stage = .awaitingInitialSessionPacket(deviceName: deviceName, codec: codec)

            case .awaitingInitialSessionPacket(let deviceName, let codec):
                guard buffer.count >= ScrcpyProtocol.packetHeaderLength else { return events }
                let header = consume(ScrcpyProtocol.packetHeaderLength)
                let firstWord = readUInt32BE(header, offset: 0)
                guard (firstWord & 0x8000_0000) != 0 else {
                    throw ScrcpyProtocolError.expectedInitialSessionPacket
                }
                let width = readUInt32BE(header, offset: 4)
                let height = readUInt32BE(header, offset: 8)
                guard width > 0, height > 0, width <= 16384, height <= 16384 else {
                    throw ScrcpyProtocolError.invalidSessionDimensions(width: width, height: height)
                }

                let streamHeader = ScrcpyStreamHeader(
                    deviceName: deviceName,
                    codec: codec,
                    initialSize: PixelSize(width: Int(width), height: Int(height))
                )
                stage = .awaitingPacketHeader(codec: codec)
                events.append(.header(streamHeader))

            case .awaitingPacketHeader(let codec):
                guard buffer.count >= ScrcpyProtocol.packetHeaderLength else { return events }
                let header = consume(ScrcpyProtocol.packetHeaderLength)
                let firstWord = readUInt32BE(header, offset: 0)

                // bit 63 == 1：中途旋转、折叠或尺寸变更下发的 12 字节会话头包。
                if (firstWord & 0x8000_0000) != 0 {
                    let clientResized = (firstWord & 0x0000_0001) != 0
                    let width = readUInt32BE(header, offset: 4)
                    let height = readUInt32BE(header, offset: 8)
                    guard width > 0, height > 0, width <= 16384, height <= 16384 else {
                        throw ScrcpyProtocolError.invalidSessionDimensions(width: width, height: height)
                    }
                    events.append(.sessionSizeChanged(
                        size: PixelSize(width: Int(width), height: Int(height)),
                        clientResized: clientResized
                    ))
                    continue
                }

                let ptsAndFlags = readUInt64BE(header, offset: 0)
                let packetSize = readUInt32BE(header, offset: 8)

                guard Int(packetSize) <= maxPacketBytes else {
                    throw ScrcpyProtocolError.packetTooLarge(size: packetSize, limit: maxPacketBytes)
                }

                let isConfig = (ptsAndFlags & ScrcpyProtocol.flagConfigPacket) != 0
                let isKeyframe = (ptsAndFlags & ScrcpyProtocol.flagKeyframePacket) != 0
                let ptsMicros = ptsAndFlags & ScrcpyProtocol.ptsMask

                stage = .awaitingFramePayload(
                    codec: codec,
                    ptsMicros: ptsMicros,
                    isConfig: isConfig,
                    isKeyframe: isKeyframe,
                    size: Int(packetSize)
                )

            case .awaitingFramePayload(let codec, let ptsMicros, let isConfig, let isKeyframe, let size):
                guard buffer.count >= size else { return events }
                let payload = consume(size)
                stage = .awaitingPacketHeader(codec: codec)
                let unit = EncodedVideoUnit(
                    codec: codec,
                    framing: .annexB,
                    payload: payload,
                    presentationTimestampNanoseconds: ptsMicros &* 1_000,
                    isConfig: isConfig,
                    isKeyframe: isKeyframe
                )
                events.append(.unit(unit))
            }
        }
    }

    public func finishAndValidateEOF() throws {
        switch stage {
        case .awaitingPacketHeader where buffer.isEmpty:
            return
        case .awaitingDeviceName:
            throw ScrcpyProtocolError.unexpectedEOF(stage: "deviceName", pendingBytes: buffer.count)
        case .awaitingCodecID:
            throw ScrcpyProtocolError.unexpectedEOF(stage: "codecID", pendingBytes: buffer.count)
        case .awaitingInitialSessionPacket:
            throw ScrcpyProtocolError.unexpectedEOF(stage: "initialSessionPacket", pendingBytes: buffer.count)
        case .awaitingPacketHeader:
            throw ScrcpyProtocolError.unexpectedEOF(stage: "packetHeader", pendingBytes: buffer.count)
        case .awaitingFramePayload:
            throw ScrcpyProtocolError.unexpectedEOF(stage: "framePayload", pendingBytes: buffer.count)
        }
    }

    /// 构造 12 字节 scrcpy 5.0.1 视频会话头包（供测试和回放使用）。
    public static func encodeSessionPacket(width: UInt32, height: UInt32, clientResized: Bool = false) -> Data {
        var data = Data(capacity: 12)
        let flags: UInt32 = 0x8000_0000 | (clientResized ? 1 : 0)
        for v in [flags, width, height] {
            var be = v.bigEndian
            withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// 构造 12 字节 scrcpy 5.0.1 媒体帧头 + 负载（供测试和回放使用）。
    public static func encodeMediaPacket(ptsMicros: UInt64, isConfig: Bool, isKeyframe: Bool, payload: Data) -> Data {
        var flags = ptsMicros & ScrcpyProtocol.ptsMask
        if isConfig { flags |= ScrcpyProtocol.flagConfigPacket }
        if isKeyframe { flags |= ScrcpyProtocol.flagKeyframePacket }

        var data = Data(capacity: 12 + payload.count)
        var ptsBE = flags.bigEndian
        var sizeBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &ptsBE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &sizeBE) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    private mutating func consume(_ count: Int) -> Data {
        let end = buffer.index(buffer.startIndex, offsetBy: count)
        let slice = Data(buffer[buffer.startIndex..<end])
        buffer.removeSubrange(buffer.startIndex..<end)
        return slice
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

/// scrcpy 5.0.1 控制消息二进制编码器。
public enum ScrcpyControlEncoder {
    public static let messageTypeInjectKeycode: UInt8 = 0x00
    public static let messageTypeInjectTouchEvent: UInt8 = 0x02

    public static let androidActionDown: UInt8 = 0x00
    public static let androidActionUp: UInt8 = 0x01
    public static let androidActionMove: UInt8 = 0x02
    public static let androidActionCancel: UInt8 = 0x03

    public static let androidKeycodeHome: Int32 = 3
    public static let androidKeycodeBack: Int32 = 4

    /// scrcpy 触控指针 ID：
    /// - `pointerIDMouse` (`-1`)：映射为 Android `SOURCE_MOUSE`；
    /// - `pointerIDGenericFinger` (`-2`)：映射为 Android `SOURCE_TOUCHSCREEN` / `TOOL_TYPE_FINGER`，
    ///   用于单指点按、长按与滑动，避免在触控测试页或移动端应用中退化为桌面鼠标悬停/右键菜单。
    public static let pointerIDMouse: UInt64 = UInt64(bitPattern: -1)
    public static let pointerIDGenericFinger: UInt64 = UInt64(bitPattern: -2)

    public static let touchEventPacketLength = 32
    public static let keycodeEventPacketLength = 14

    /// 编码 scrcpy 触控事件（固定 32 字节大端格式）。
    public static func encodeTouchEvent(
        action: UInt8,
        pointerID: UInt64 = pointerIDGenericFinger,
        point: VideoPixelPoint,
        pressure: UInt16 = 0xFFFF,
        actionButton: UInt32 = 0,
        buttons: UInt32 = 0
    ) -> Data {
        var data = Data(capacity: touchEventPacketLength)
        data.append(messageTypeInjectTouchEvent)
        data.append(action)
        appendBigEndian(pointerID, to: &data)
        appendBigEndian(Int32(point.x), to: &data)
        appendBigEndian(Int32(point.y), to: &data)
        appendBigEndian(UInt16(clamping: point.videoWidth), to: &data)
        appendBigEndian(UInt16(clamping: point.videoHeight), to: &data)
        appendBigEndian(pressure, to: &data)
        appendBigEndian(actionButton, to: &data)
        appendBigEndian(buttons, to: &data)
        return data
    }

    /// 编码 scrcpy 按键事件（固定 14 字节大端格式）。
    public static func encodeKeycodeEvent(
        action: UInt8,
        keycode: Int32,
        repeatCount: UInt32 = 0,
        metaState: UInt32 = 0
    ) -> Data {
        var data = Data(capacity: keycodeEventPacketLength)
        data.append(messageTypeInjectKeycode)
        data.append(action)
        appendBigEndian(keycode, to: &data)
        appendBigEndian(repeatCount, to: &data)
        appendBigEndian(metaState, to: &data)
        return data
    }

    /// 将已通过权威许可内核校验并授予写入凭据的 `InputCommandPayload` 转为一条或多条 scrcpy 控制帧。
    /// 注：Android 长按由上层经手势生命周期（`touchDown` → 锁外等待 → `touchUp`）驱动，严禁在同步临界区内睡眠（ADR 0006）。
    public static func encode(payload: InputCommandPayload) -> [Data] {
        switch payload.action {
        case .touchDown:
            guard let pixel = payload.videoPixelPoint else { return [] }
            return [encodeTouchEvent(action: androidActionDown, pointerID: pointerIDGenericFinger, point: pixel, pressure: 0xFFFF, actionButton: 0, buttons: 0)]
        case .touchMove:
            guard let pixel = payload.videoPixelPoint else { return [] }
            return [encodeTouchEvent(action: androidActionMove, pointerID: pointerIDGenericFinger, point: pixel, pressure: 0xFFFF, actionButton: 0, buttons: 0)]
        case .touchUp:
            guard let pixel = payload.videoPixelPoint else { return [] }
            return [encodeTouchEvent(action: androidActionUp, pointerID: pointerIDGenericFinger, point: pixel, pressure: 0, actionButton: 0, buttons: 0)]
        case .touchCancel:
            let fallback = payload.videoPixelPoint ?? VideoPixelPoint(x: 0, y: 0, videoWidth: 1, videoHeight: 1)
            return [encodeTouchEvent(action: androidActionCancel, pointerID: pointerIDGenericFinger, point: fallback, pressure: 0, actionButton: 0, buttons: 0)]
        case .tap:
            guard let pixel = payload.videoPixelPoint else { return [] }
            return [
                encodeTouchEvent(action: androidActionDown, pointerID: pointerIDGenericFinger, point: pixel, pressure: 0xFFFF, actionButton: 0, buttons: 0),
                encodeTouchEvent(action: androidActionUp, pointerID: pointerIDGenericFinger, point: pixel, pressure: 0, actionButton: 0, buttons: 0)
            ]
        case .home:
            return [
                encodeKeycodeEvent(action: androidActionDown, keycode: androidKeycodeHome),
                encodeKeycodeEvent(action: androidActionUp, keycode: androidKeycodeHome)
            ]
        case .back:
            // 使用标准 INJECT_KEYCODE(AKEYCODE_BACK=4)，显式不使用 BACK_OR_SCREEN_ON，避免意外唤醒锁屏设备。
            return [
                encodeKeycodeEvent(action: androidActionDown, keycode: androidKeycodeBack),
                encodeKeycodeEvent(action: androidActionUp, keycode: androidKeycodeBack)
            ]
        case .keyDown(let usage):
            return [encodeKeycodeEvent(action: androidActionDown, keycode: Int32(bitPattern: usage))]
        case .keyUp(let usage):
            return [encodeKeycodeEvent(action: androidActionUp, keycode: Int32(bitPattern: usage))]
        case .hold, .commitText:
            return []
        }
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }
}

/// 解码后的 scrcpy 控制消息（供离线协议回放校验与回环断言使用）。
public enum DecodedScrcpyControlMessage: Sendable, Equatable {
    case injectTouch(
        action: UInt8,
        pointerID: UInt64,
        point: VideoPixelPoint,
        pressure: UInt16,
        actionButton: UInt32,
        buttons: UInt32
    )
    case injectKeycode(
        action: UInt8,
        keycode: Int32,
        repeatCount: UInt32,
        metaState: UInt32
    )
}

public enum ScrcpyControlDecodeError: Error, Sendable, Equatable {
    case unknownMessageType(UInt8)
    case truncatedPacket(messageType: UInt8, expectedBytes: Int, actualBytes: Int)
}

/// scrcpy 5.0.1 控制消息二进制解码器，用于严格核验字节流中的触控坐标、视频尺寸与按键序列。
public enum ScrcpyControlDecoder {
    public static func decodeAll(_ data: Data) throws -> [DecodedScrcpyControlMessage] {
        var offset = data.startIndex
        var messages: [DecodedScrcpyControlMessage] = []

        while offset < data.endIndex {
            let msgType = data[offset]
            switch msgType {
            case ScrcpyControlEncoder.messageTypeInjectTouchEvent:
                let remaining = data.endIndex - offset
                guard remaining >= ScrcpyControlEncoder.touchEventPacketLength else {
                    throw ScrcpyControlDecodeError.truncatedPacket(
                        messageType: msgType,
                        expectedBytes: ScrcpyControlEncoder.touchEventPacketLength,
                        actualBytes: remaining
                    )
                }
                let action = data[offset + 1]
                let pointerID = readUInt64BE(data, at: offset + 2)
                let x = Int(Int32(bitPattern: readUInt32BE(data, at: offset + 10)))
                let y = Int(Int32(bitPattern: readUInt32BE(data, at: offset + 14)))
                let width = Int(readUInt16BE(data, at: offset + 18))
                let height = Int(readUInt16BE(data, at: offset + 20))
                let pressure = readUInt16BE(data, at: offset + 22)
                let actionButton = readUInt32BE(data, at: offset + 24)
                let buttons = readUInt32BE(data, at: offset + 28)
                messages.append(
                    .injectTouch(
                        action: action,
                        pointerID: pointerID,
                        point: VideoPixelPoint(x: x, y: y, videoWidth: width, videoHeight: height),
                        pressure: pressure,
                        actionButton: actionButton,
                        buttons: buttons
                    )
                )
                offset += ScrcpyControlEncoder.touchEventPacketLength

            case ScrcpyControlEncoder.messageTypeInjectKeycode:
                let remaining = data.endIndex - offset
                guard remaining >= ScrcpyControlEncoder.keycodeEventPacketLength else {
                    throw ScrcpyControlDecodeError.truncatedPacket(
                        messageType: msgType,
                        expectedBytes: ScrcpyControlEncoder.keycodeEventPacketLength,
                        actualBytes: remaining
                    )
                }
                let action = data[offset + 1]
                let keycode = Int32(bitPattern: readUInt32BE(data, at: offset + 2))
                let repeatCount = readUInt32BE(data, at: offset + 6)
                let metaState = readUInt32BE(data, at: offset + 10)
                messages.append(
                    .injectKeycode(
                        action: action,
                        keycode: keycode,
                        repeatCount: repeatCount,
                        metaState: metaState
                    )
                )
                offset += ScrcpyControlEncoder.keycodeEventPacketLength

            default:
                throw ScrcpyControlDecodeError.unknownMessageType(msgType)
            }
        }
        return messages
    }

    private static func readUInt16BE(_ data: Data, at index: Int) -> UInt16 {
        (UInt16(data[index]) << 8) | UInt16(data[index + 1])
    }

    private static func readUInt32BE(_ data: Data, at index: Int) -> UInt32 {
        (UInt32(data[index]) << 24)
            | (UInt32(data[index + 1]) << 16)
            | (UInt32(data[index + 2]) << 8)
            | UInt32(data[index + 3])
    }

    private static func readUInt64BE(_ data: Data, at index: Int) -> UInt64 {
        (UInt64(readUInt32BE(data, at: index)) << 32) | UInt64(readUInt32BE(data, at: index + 4))
    }
}
