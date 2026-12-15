import DeviceCore
import Foundation

/// ADB 设备授权与连接状态。
public enum AdbDeviceState: Sendable, Equatable, Hashable {
    case device
    case unauthorized
    case offline
    case recovery
    case unknown(String)

    public init(rawToken: String) {
        switch rawToken {
        case "device": self = .device
        case "unauthorized": self = .unauthorized
        case "offline": self = .offline
        case "recovery": self = .recovery
        default: self = .unknown(rawToken)
        }
    }
}

/// 从 `adb track-devices -l` 解析出的设备候选。
public struct AdbTrackedDevice: Sendable, Equatable {
    public let identity: DeviceIdentityToken
    public let state: AdbDeviceState
    public let model: String?
    public let product: String?
    public let transportID: String?
    public let isWireless: Bool

    public init(
        identity: DeviceIdentityToken,
        state: AdbDeviceState,
        model: String? = nil,
        product: String? = nil,
        transportID: String? = nil,
        isWireless: Bool = false
    ) {
        self.identity = identity
        self.state = state
        self.model = model
        self.product = product
        self.transportID = transportID
        self.isWireless = isWireless
    }

    public var displayName: String {
        if let model, !model.isEmpty {
            return model.replacingOccurrences(of: "_", with: " ")
        }
        return "Android (\(identity.redactedFingerprint))"
    }

    public var transportKind: TransportKind {
        isWireless ? .wifi : .usb
    }
}

public enum AdbTrackParseError: Error, Sendable, Equatable {
    case invalidFrameLengthHeader(String)
    case payloadExceedsLimit(Int)
    case unexpectedEOF(pendingBytes: Int)
}

/// 增量解析 ADB `host:track-devices-l` 协议（4 字节十六进制长度前缀 + UTF-8 设备列表）。
/// 支持拆包、粘包与异常长度拦截。
public struct AdbTrackDevicesDemuxer: Sendable {
    public let maxFrameBytes: Int
    private var buffer = Data()

    public init(maxFrameBytes: Int = 1_048_576) {
        self.maxFrameBytes = max(256, maxFrameBytes)
    }

    public mutating func feed(_ chunk: Data) throws -> [[AdbTrackedDevice]] {
        buffer.append(chunk)
        var snapshots: [[AdbTrackedDevice]] = []

        while buffer.count >= 4 {
            let headerData = buffer.prefix(4)
            let isHexHeader = headerData.allSatisfy { byte in
                (byte >= 0x30 && byte <= 0x39)
                    || (byte >= 0x41 && byte <= 0x46)
                    || (byte >= 0x61 && byte <= 0x66)
            }
            guard isHexHeader,
                  let headerStr = String(data: headerData, encoding: .ascii),
                  let payloadLength = Int(headerStr, radix: 16),
                  payloadLength >= 0 else {
                let bad = String(decoding: headerData, as: UTF8.self)
                throw AdbTrackParseError.invalidFrameLengthHeader(bad)
            }

            guard payloadLength <= maxFrameBytes else {
                throw AdbTrackParseError.payloadExceedsLimit(payloadLength)
            }

            let totalNeeded = 4 + payloadLength
            guard buffer.count >= totalNeeded else {
                break
            }

            let payloadStart = buffer.index(buffer.startIndex, offsetBy: 4)
            let payloadEnd = buffer.index(payloadStart, offsetBy: payloadLength)
            let payloadData = buffer[payloadStart..<payloadEnd]
            buffer.removeSubrange(buffer.startIndex..<payloadEnd)

            let payloadText = String(decoding: payloadData, as: UTF8.self)
            snapshots.append(Self.parseDeviceList(payloadText))
        }

        return snapshots
    }

    public func checkCleanEOF() throws {
        if !buffer.isEmpty {
            throw AdbTrackParseError.unexpectedEOF(pendingBytes: buffer.count)
        }
    }

    public static func parseDeviceList(_ payload: String) -> [AdbTrackedDevice] {
        var devices: [AdbTrackedDevice] = []
        for rawLine in payload.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { continue }

            let serial = parts[0]
            let state = AdbDeviceState(rawToken: parts[1])
            var model: String?
            var product: String?
            var transportID: String?

            for token in parts.dropFirst(2) {
                let kv = token.split(separator: ":", maxSplits: 1)
                guard kv.count == 2 else { continue }
                switch kv[0] {
                case "model": model = String(kv[1])
                case "product": product = String(kv[1])
                case "transport_id": transportID = String(kv[1])
                default: break
                }
            }

            let isWireless = serial.contains(":") || serial.contains("_adb-tls-connect._tcp")
            devices.append(
                AdbTrackedDevice(
                    identity: DeviceIdentityToken(verifiedIdentifier: serial),
                    state: state,
                    model: model,
                    product: product,
                    transportID: transportID,
                    isWireless: isWireless
                )
            )
        }
        return devices
    }
}

/// ADB 版本信息。
public struct AdbVersion: Sendable, Equatable, Comparable {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public static func < (lhs: AdbVersion, rhs: AdbVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }

    public static func parse(fromVersionOutput output: String) -> AdbVersion? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+)\.(\d+)\.(\d+)"#) else { return nil }
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        guard let match = regex.firstMatch(in: output, range: range),
              let r1 = Range(match.range(at: 1), in: output),
              let r2 = Range(match.range(at: 2), in: output),
              let r3 = Range(match.range(at: 3), in: output),
              let major = Int(output[r1]),
              let minor = Int(output[r2]),
              let patch = Int(output[r3]) else {
            return nil
        }
        return AdbVersion(major: major, minor: minor, patch: patch)
    }
}

/// ADB 全局事件监控器（ADR 0004）。
/// 当其他工具（如 Android Studio）因版本不一致重启共享 adb server 时，
/// 统一递增全部 Android 会话的代次、清空排队输入，并产出一条聚合提示，不影响 iOS 会话。
public actor AdbServerMonitor {
    public struct RestartImpactSummary: Sendable, Equatable {
        public let affectedDeviceIDs: [UUID]
        public let bannerMessage: String
    }

    public let minimumSupportedVersion: AdbVersion
    private var androidSessions: [UUID: DeviceSession] = [:]
    private let timeline: EventTimeline

    public init(
        minimumSupportedVersion: AdbVersion = AdbVersion(major: 1, minor: 0, patch: 41),
        timeline: EventTimeline = EventTimeline()
    ) {
        self.minimumSupportedVersion = minimumSupportedVersion
        self.timeline = timeline
    }

    /// 按 ADR 0004 优先级（用户设置 → Android SDK → PATH）返回候选 adb 路径列表。
    public static func candidateBinaryPaths(
        userConfiguredPath: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var paths: [String] = []
        if let userConfiguredPath, !userConfiguredPath.isEmpty {
            paths.append(userConfiguredPath)
        }
        if let sdkRoot = environment["ANDROID_HOME"] ?? environment["ANDROID_SDK_ROOT"], !sdkRoot.isEmpty {
            paths.append((sdkRoot as NSString).appendingPathComponent("platform-tools/adb"))
        }
        if let pathEnv = environment["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                paths.append((String(dir) as NSString).appendingPathComponent("adb"))
            }
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    public func isVersionSupported(_ version: AdbVersion) -> Bool {
        version >= minimumSupportedVersion
    }

    public func registerAndroidSession(_ session: DeviceSession) {
        androidSessions[session.deviceID] = session
    }

    public func unregisterAndroidSession(deviceID: UUID) {
        androidSessions.removeValue(forKey: deviceID)
    }

    /// 检测到 `track-devices` 中断或 adb server 进程变化时触发全局恢复事件。
    public func handleGlobalServerRestart(reason: String = "ADB 被其他工具重启") async -> RestartImpactSummary {
        var affected: [UUID] = []
        for (id, session) in androidSessions {
            _ = await session.invalidateSessionAndBeginReconnect(
                reason: reason,
                recoverable: true,
                keepVideoFrozen: true
            )
            affected.append(id)
        }

        let banner = affected.isEmpty
            ? "ADB 服务已重启"
            : "\(reason)，正在恢复 \(affected.count) 台设备"
        timeline.record(
            category: "AdbServerMonitor",
            level: .warning,
            message: banner
        )
        return RestartImpactSummary(affectedDeviceIDs: affected, bannerMessage: banner)
    }
}
