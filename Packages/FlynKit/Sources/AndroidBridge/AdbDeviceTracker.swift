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

    /// 解析 `adb mdns services` 输出，严格区分 Android 11+ 无线调试的配对端口与连接端口，不回退传统 5555。
    public static func parseMdnsServices(_ output: String) -> [AdbMdnsService] {
        var services: [AdbMdnsService] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("List of ") else { continue }

            let columns: [String]
            if line.contains("\t") {
                columns = line
                    .split(separator: "\t", omittingEmptySubsequences: true)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
            } else {
                columns = line.split(whereSeparator: \.isWhitespace).map(String.init)
            }
            guard columns.count >= 3 else { continue }

            let instanceName = columns[0]
            let serviceType = columns[1]
            let endpoint = columns[2]
            guard !instanceName.isEmpty else { continue }

            let kind: AdbMdnsServiceKind
            if serviceType == "_adb-tls-pairing._tcp" || serviceType.hasPrefix("_adb-tls-pairing._tcp.") {
                kind = .pairing
            } else if serviceType == "_adb-tls-connect._tcp" || serviceType.hasPrefix("_adb-tls-connect._tcp.") {
                kind = .connect
            } else {
                continue
            }

            guard let (host, port) = parseHostPort(endpoint), port > 0 else { continue }
            services.append(
                AdbMdnsService(
                    instanceName: instanceName,
                    kind: kind,
                    host: host,
                    port: port
                )
            )
        }
        return services
    }

    private static func parseHostPort(_ endpoint: String) -> (String, UInt16)? {
        func parseStrictPort(_ portStr: String) -> UInt16? {
            guard !portStr.isEmpty,
                  portStr.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port = UInt16(portStr),
                  port > 0 else {
                return nil
            }
            return port
        }

        if endpoint.hasPrefix("[") {
            guard let closeIdx = endpoint.firstIndex(of: "]") else { return nil }
            let host = String(endpoint[endpoint.index(after: endpoint.startIndex)..<closeIdx])
            let afterBracket = endpoint.index(after: closeIdx)
            guard afterBracket < endpoint.endIndex, endpoint[afterBracket] == ":" else { return nil }
            let portStr = String(endpoint[endpoint.index(after: afterBracket)...])
            guard !host.isEmpty,
                  host.contains(":"),
                  !host.hasPrefix("-"),
                  host.allSatisfy({ ch in
                      ch.isASCII && (ch.isHexDigit || ch == ":" || ch == "." || ch == "%")
                  }),
                  let port = parseStrictPort(portStr) else {
                return nil
            }
            return (host, port)
        }
        guard let colonIdx = endpoint.lastIndex(of: ":") else { return nil }
        let host = String(endpoint[..<colonIdx])
        let portStr = String(endpoint[endpoint.index(after: colonIdx)...])
        guard !host.isEmpty,
              !host.contains(":"),
              !host.hasPrefix("-"),
              host.allSatisfy({ ch in
                  ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "-")
              }),
              let port = parseStrictPort(portStr) else {
            return nil
        }
        return (host, port)
    }
}

/// Android 11+ 无线调试 mDNS 服务类型（严格分离配对端口与日常连接端口）。
public enum AdbMdnsServiceKind: Sendable, Equatable, Hashable {
    case pairing
    case connect
}

/// 从 `adb mdns services` 解析出的无线调试服务端点。
public struct AdbMdnsService: Sendable, Equatable, Hashable {
    public let instanceName: String
    public let kind: AdbMdnsServiceKind
    public let host: String
    public let port: UInt16

    public init(instanceName: String, kind: AdbMdnsServiceKind, host: String, port: UInt16) {
        self.instanceName = instanceName
        self.kind = kind
        self.host = host
        self.port = port
    }

    public var formattedEndpoint: String {
        if host.contains(":") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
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
