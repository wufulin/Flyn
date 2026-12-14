import DeviceCore
import Foundation

/// 通过 `xcrun devicectl list devices --json-output -` 发现的物理 iPhone/iPad 候选。
public struct DiscoveredCoreDevice: Sendable, Equatable, Identifiable {
    public var id: String { identity.redactedFingerprint }
    public let identity: DeviceIdentityToken
    public let displayName: String
    public let marketingName: String
    public let modelIdentifier: String
    public let osVersion: String
    public let transport: TransportKind
    public let isPaired: Bool
    public let developerModeEnabled: Bool
    public let tunnelState: String

    public init(
        identity: DeviceIdentityToken,
        displayName: String,
        marketingName: String,
        modelIdentifier: String,
        osVersion: String,
        transport: TransportKind,
        isPaired: Bool,
        developerModeEnabled: Bool,
        tunnelState: String
    ) {
        self.identity = identity
        self.displayName = displayName
        self.marketingName = marketingName
        self.modelIdentifier = modelIdentifier
        self.osVersion = osVersion
        self.transport = transport
        self.isPaired = isPaired
        self.developerModeEnabled = developerModeEnabled
        self.tunnelState = tunnelState
    }

    public var readinessSummary: String {
        if !isPaired {
            return "未配对（请先在手机上信任此 Mac）"
        }
        if !developerModeEnabled {
            return "未开启开发者模式（仅投屏无需开启，控制需先开启）"
        }
        let link = transport == .usb ? "USB 有线" : "Wi-Fi 无线"
        return "\(link) · 已配对 · 开发者模式已开启"
    }
}

/// 外部桥接工具探测状态（ADR 0003：不写死本机路径，启动前核对版本）。
public struct BridgeToolStatus: Sendable, Equatable {
    public let uvxPath: String?
    public let pymobiledevice3Version: String?
    public let verification: ToolVerificationResult

    public init(
        uvxPath: String?,
        pymobiledevice3Version: String?,
        verification: ToolVerificationResult
    ) {
        self.uvxPath = uvxPath
        self.pymobiledevice3Version = pymobiledevice3Version
        self.verification = verification
    }

    public var isReady: Bool {
        uvxPath != nil && verification.isVerified
    }
}

public enum CoreDeviceDiscoveryError: Error, Sendable, Equatable {
    case commandFailed(String)
    case invalidJSON(String)
}

/// 物理 iPhone 发现与外部工具探测（所有阻塞进程调用均在后台执行，不暴露真实 UDID 到日志）。
public enum CoreDeviceDiscovery {
    private struct DeviceCtlRoot: Decodable {
        let result: DeviceCtlResult?
    }

    private struct DeviceCtlResult: Decodable {
        let devices: [DeviceCtlEntry]?
    }

    private struct DeviceCtlEntry: Decodable {
        let identifier: String?
        let connectionProperties: ConnectionProps?
        let deviceProperties: DeviceProps?
        let hardwareProperties: HardwareProps?

        struct ConnectionProps: Decodable {
            let pairingState: String?
            let transportType: String?
            let tunnelState: String?
        }

        struct DeviceProps: Decodable {
            let name: String?
            let osVersionNumber: String?
            let developerModeStatus: String?
        }

        struct HardwareProps: Decodable {
            let platform: String?
            let reality: String?
            let marketingName: String?
            let productType: String?
            let udid: String?
        }
    }

    /// 解析 `xcrun devicectl list devices --json-output -` 的 JSON 输出，仅保留物理 iOS/iPadOS 设备（过滤模拟器）。
    public static func parseDeviceCtlJSON(_ data: Data) throws -> [DiscoveredCoreDevice] {
        let root: DeviceCtlRoot
        do {
            root = try JSONDecoder().decode(DeviceCtlRoot.self, from: data)
        } catch {
            throw CoreDeviceDiscoveryError.invalidJSON(error.localizedDescription)
        }

        var devices: [DiscoveredCoreDevice] = []
        for entry in root.result?.devices ?? [] {
            let hw = entry.hardwareProperties
            let conn = entry.connectionProperties
            let props = entry.deviceProperties

            // 严格过滤模拟器（sameMachine 或 reality == virtual）。
            if let reality = hw?.reality?.lowercased(), reality != "physical" {
                continue
            }
            let transportType = conn?.transportType?.lowercased() ?? ""
            if transportType == "samemachine" || transportType.isEmpty {
                continue
            }

            let platform = hw?.platform?.lowercased() ?? ""
            guard platform == "ios" || platform == "ipados" else {
                continue
            }

            guard let rawUDID = hw?.udid ?? entry.identifier, !rawUDID.isEmpty else {
                continue
            }

            let transport: TransportKind
            switch transportType {
            case "wired":
                transport = .usb
            case "localnetwork":
                transport = .wifi
            default:
                continue
            }

            let marketing = hw?.marketingName ?? "iPhone"
            let model = hw?.productType ?? "Unknown"
            let name = props?.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveName = (name?.isEmpty == false) ? name! : marketing
            let isPaired = (conn?.pairingState?.lowercased() == "paired")
            let devMode = (props?.developerModeStatus?.lowercased() == "enabled")

            devices.append(
                DiscoveredCoreDevice(
                    identity: DeviceIdentityToken(verifiedIdentifier: rawUDID),
                    displayName: effectiveName,
                    marketingName: marketing,
                    modelIdentifier: model,
                    osVersion: props?.osVersionNumber ?? "未知版本",
                    transport: transport,
                    isPaired: isPaired,
                    developerModeEnabled: devMode,
                    tunnelState: conn?.tunnelState ?? "unknown"
                )
            )
        }

        return devices
    }

    /// 在后台调用 `xcrun devicectl` 发现已连接的物理 iPhone。
    public static func discoverPhysicalDevices() async throws -> [DiscoveredCoreDevice] {
        let output = try await runProcessCapture(
            executablePath: "/usr/bin/xcrun",
            arguments: ["devicectl", "list", "devices", "--json-output", "-"]
        )
        return try parseDeviceCtlJSON(output)
    }

    /// 按用户配置或环境变量 `PATH` 查找可执行文件（避免写死本机路径）。
    public static func resolveExecutable(
        named name: String,
        userOverridePath: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let fm = FileManager.default
        if let override = userOverridePath, !override.isEmpty, fm.isExecutableFile(atPath: override) {
            return override
        }

        var searchDirs: [String] = []
        if let pathEnv = environment["PATH"] {
            searchDirs.append(contentsOf: pathEnv.split(separator: ":").map(String.init))
        }
        // macOS GUI App 从 Finder 启动时 PATH 往往精简，补充常见标准安装目录作为回退（不写死特定用户目录）。
        for standardDir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
            if !searchDirs.contains(standardDir) {
                searchDirs.append(standardDir)
            }
        }

        for dir in searchDirs where !dir.isEmpty {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// 探测外部桥接依赖（ADR 0003：`uvx` + `pymobiledevice3==11.69.0`）。
    public static func probeBridgeTool(
        requirement: ExternalBridgeToolRequirement = .pymobiledevice3Baseline,
        userUvxPath: String? = nil
    ) async -> BridgeToolStatus {
        guard let uvxPath = resolveExecutable(named: "uvx", userOverridePath: userUvxPath) else {
            return BridgeToolStatus(
                uvxPath: nil,
                pymobiledevice3Version: nil,
                verification: .missingTool(name: "uvx / \(requirement.name)")
            )
        }

        do {
            let data = try await runProcessCapture(
                executablePath: uvxPath,
                arguments: ["--python", "3.12", "\(requirement.name)==\(requirement.expectedVersion)", "version"]
            )
            let version = String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isNewline)
                .last
                .map(String.init)
            let verification = BridgeToolVerifier.verify(
                requirement: requirement,
                detectedVersion: version
            )
            return BridgeToolStatus(
                uvxPath: uvxPath,
                pymobiledevice3Version: version,
                verification: verification
            )
        } catch {
            return BridgeToolStatus(
                uvxPath: uvxPath,
                pymobiledevice3Version: nil,
                verification: .missingTool(name: requirement.name)
            )
        }
    }

    /// 获取 AppleBridge 资源包内嵌的桥接脚本路径。
    public static func bundledBridgeScriptURL() -> URL? {
        Bundle.module.url(forResource: "flyn_iphone_bridge", withExtension: "py")
    }

    private static func runProcessCapture(
        executablePath: String,
        arguments: [String]
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executablePath)
                proc.arguments = arguments

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                do {
                    try proc.run()
                } catch {
                    continuation.resume(throwing: CoreDeviceDiscoveryError.commandFailed(error.localizedDescription))
                    return
                }

                let stdoutData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                if proc.terminationStatus == 0 {
                    continuation.resume(returning: stdoutData)
                } else {
                    let msg = String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(throwing: CoreDeviceDiscoveryError.commandFailed(msg.isEmpty ? "exit \(proc.terminationStatus)" : msg))
                }
            }
        }
    }
}
