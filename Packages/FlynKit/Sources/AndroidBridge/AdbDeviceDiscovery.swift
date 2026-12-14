import CryptoKit
import DeviceCore
import Foundation

/// Android 环境与设备探测状态（ADR 0004：不写死本机路径，不自动下载或全局重启 ADB）。
public struct AndroidDiscoverySnapshot: Sendable, Equatable {
    public let adbPath: String?
    public let adbVersion: AdbVersion?
    public let adbVersionSupported: Bool
    public let scrcpyVersion: String?
    public let scrcpyServerPath: String?
    public let scrcpyServerSHA256: String?
    public let scrcpyServerFound: Bool
    public let scrcpyVersionMatchesBaseline: Bool
    public let devices: [AdbTrackedDevice]
    public let statusMessage: String

    public init(
        adbPath: String?,
        adbVersion: AdbVersion?,
        adbVersionSupported: Bool,
        scrcpyVersion: String? = nil,
        scrcpyServerPath: String? = nil,
        scrcpyServerSHA256: String? = nil,
        scrcpyServerFound: Bool,
        scrcpyVersionMatchesBaseline: Bool = false,
        devices: [AdbTrackedDevice],
        statusMessage: String
    ) {
        self.adbPath = adbPath
        self.adbVersion = adbVersion
        self.adbVersionSupported = adbVersionSupported
        self.scrcpyVersion = scrcpyVersion
        self.scrcpyServerPath = scrcpyServerPath
        self.scrcpyServerSHA256 = scrcpyServerSHA256
        self.scrcpyServerFound = scrcpyServerFound
        self.scrcpyVersionMatchesBaseline = scrcpyVersionMatchesBaseline
        self.devices = devices
        self.statusMessage = statusMessage
    }

    public var isScrcpyReady: Bool {
        adbPath != nil && adbVersionSupported && scrcpyServerFound && scrcpyVersionMatchesBaseline
    }
}

/// 后台 Android ADB 与 scrcpy-server 探测工具（按 ADR 0004 顺序查找用户已安装的 adb 与 scrcpy，不写入真实序列号到日志）。
public enum AdbDeviceDiscovery {
    public static func probeEnvironmentAndDevices(
        userAdbPath: String? = nil,
        userScrcpyServerPath: String? = nil,
        minimumVersion: AdbVersion = AdbVersion(major: 1, minor: 0, patch: 41)
    ) async -> AndroidDiscoverySnapshot {
        let fm = FileManager.default
        var candidates = AdbServerMonitor.candidateBinaryPaths(userConfiguredPath: userAdbPath)
        for standardDir in ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"] where !candidates.contains(standardDir) {
            candidates.append(standardDir)
        }

        guard let adbPath = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            return AndroidDiscoverySnapshot(
                adbPath: nil,
                adbVersion: nil,
                adbVersionSupported: false,
                scrcpyServerFound: false,
                devices: [],
                statusMessage: "未检测到 adb，请先安装 Android platform-tools"
            )
        }

        let versionOut = (try? await runCapture(executablePath: adbPath, arguments: ["version"])) ?? ""
        let version = AdbVersion.parse(fromVersionOutput: versionOut)
        let supported = version.map { $0 >= minimumVersion } ?? false

        let (scrcpyBin, serverPath) = resolveScrcpyPaths(userServerOverride: userScrcpyServerPath)
        var detectedScrcpyVersion: String?
        if let scrcpyBin,
           let out = try? await runCapture(executablePath: scrcpyBin, arguments: ["--version"]),
           let firstLine = out.split(whereSeparator: \.isNewline).first {
            let parts = firstLine.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2 && parts[0] == "scrcpy" {
                detectedScrcpyVersion = String(parts[1])
            }
        }

        let sha256 = serverPath.flatMap { computeSHA256(filePath: $0) }
        let versionMatches = detectedScrcpyVersion == ScrcpyProtocol.supportedServerVersion

        let devicesOut = (try? await runCapture(executablePath: adbPath, arguments: ["devices", "-l"])) ?? ""
        let body = devicesOut
            .split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("List of devices") }
            .joined(separator: "\n")
        let parsed = AdbTrackDevicesDemuxer.parseDeviceList(body)

        let message: String
        if !supported {
            message = "adb 版本低于最低要求 \(minimumVersion.major).\(minimumVersion.minor).\(minimumVersion.patch)"
        } else if serverPath == nil {
            message = "未检测到 scrcpy-server，请先安装 scrcpy \(ScrcpyProtocol.supportedServerVersion)（每次连接按需推送至设备临时目录，不会在手机安装常驻应用）"
        } else if !versionMatches {
            message = "检测到 scrcpy \(detectedScrcpyVersion ?? "未知")，与 Flyn 基线 \(ScrcpyProtocol.supportedServerVersion) 不一致，已拦截启动"
        } else if parsed.isEmpty {
            message = "scrcpy \(ScrcpyProtocol.supportedServerVersion) 已就绪；未检测到已授权的 Android 设备，请在手机开启「USB 调试」"
        } else {
            message = "已发现 \(parsed.count) 台 Android 设备，scrcpy \(ScrcpyProtocol.supportedServerVersion) 就绪"
        }

        return AndroidDiscoverySnapshot(
            adbPath: adbPath,
            adbVersion: version,
            adbVersionSupported: supported,
            scrcpyVersion: detectedScrcpyVersion,
            scrcpyServerPath: serverPath,
            scrcpyServerSHA256: sha256,
            scrcpyServerFound: serverPath != nil,
            scrcpyVersionMatchesBaseline: versionMatches,
            devices: parsed,
            statusMessage: message
        )
    }

    /// 动态查找 `scrcpy` 可执行文件及配套的 `scrcpy-server`（解析符号链接，不写死本机路径）。
    public static func resolveScrcpyPaths(
        userServerOverride: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> (scrcpyBinary: String?, serverPath: String?) {
        let fm = FileManager.default

        var dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for fallback in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] where !dirs.contains(fallback) {
            dirs.append(fallback)
        }

        let scrcpyBinary = dirs
            .map { ($0 as NSString).appendingPathComponent("scrcpy") }
            .first { fm.isExecutableFile(atPath: $0) }

        if let override = userServerOverride, !override.isEmpty, fm.isReadableFile(atPath: override) {
            return (scrcpyBinary, override)
        }
        if let envServer = environment["SCRCPY_SERVER_PATH"], !envServer.isEmpty, fm.isReadableFile(atPath: envServer) {
            return (scrcpyBinary, envServer)
        }

        if let scrcpyBinary {
            let resolvedURL = URL(fileURLWithPath: scrcpyBinary).resolvingSymlinksInPath()
            let prefixURL = resolvedURL.deletingLastPathComponent().deletingLastPathComponent()
            let candidate = prefixURL.appendingPathComponent("share/scrcpy/scrcpy-server").path
            if fm.isReadableFile(atPath: candidate) {
                return (scrcpyBinary, candidate)
            }
        }

        for fallbackServer in [
            "/opt/homebrew/opt/scrcpy/share/scrcpy/scrcpy-server",
            "/usr/local/opt/scrcpy/share/scrcpy/scrcpy-server"
        ] where fm.isReadableFile(atPath: fallbackServer) {
            return (scrcpyBinary, fallbackServer)
        }

        return (scrcpyBinary, nil)
    }

    public static func computeSHA256(filePath: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)) else { return nil }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func runCapture(executablePath: String, arguments: [String]) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executablePath)
                proc.arguments = arguments
                let outPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = Pipe()
                do {
                    try proc.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                continuation.resume(returning: String(decoding: data, as: UTF8.self))
            }
        }
    }
}
