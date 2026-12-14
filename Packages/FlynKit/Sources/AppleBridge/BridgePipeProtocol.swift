import DeviceCore
import Foundation

/// iPhone 外部工具校验需求（ADR 0003：内部 Beta 不内置工具，启动前核对固定版本与校验和，不写死本机路径）。
public struct ExternalBridgeToolRequirement: Sendable, Equatable {
    public let name: String
    public let expectedVersion: String
    public let expectedSHA256: String?
    public let licenseSummary: String

    public init(
        name: String,
        expectedVersion: String,
        expectedSHA256: String? = nil,
        licenseSummary: String
    ) {
        self.name = name
        self.expectedVersion = expectedVersion
        self.expectedSHA256 = expectedSHA256
        self.licenseSummary = licenseSummary
    }

    public static let pymobiledevice3Baseline = ExternalBridgeToolRequirement(
        name: "pymobiledevice3",
        expectedVersion: "11.69.0",
        expectedSHA256: nil,
        licenseSummary: "GPLv3（用户自行安装，非内嵌分发）"
    )

    public static let uxPlayBaseline = ExternalBridgeToolRequirement(
        name: "UxPlay",
        expectedVersion: "1.73.7",
        expectedSHA256: nil,
        licenseSummary: "GPLv3（用户自行安装，仅用于 AirPlay 路线验证）"
    )
}

public enum ToolVerificationResult: Sendable, Equatable {
    case verified
    case versionMismatch(expected: String, actual: String)
    case checksumMismatch(expected: String, actual: String)
    case missingTool(name: String)

    public var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }
}

public enum BridgeToolVerifier {
    public static func verify(
        requirement: ExternalBridgeToolRequirement,
        detectedVersion: String?,
        detectedSHA256: String? = nil
    ) -> ToolVerificationResult {
        guard let detectedVersion, !detectedVersion.isEmpty else {
            return .missingTool(name: requirement.name)
        }
        guard detectedVersion == requirement.expectedVersion else {
            return .versionMismatch(expected: requirement.expectedVersion, actual: detectedVersion)
        }
        if let expectedHash = requirement.expectedSHA256 {
            guard let detectedSHA256, detectedSHA256.lowercased() == expectedHash.lowercased() else {
                return .checksumMismatch(expected: expectedHash, actual: detectedSHA256 ?? "<missing>")
            }
        }
        return .verified
    }
}

/// Flyn 与每台 iPhone 桥接长连接进程之间的版本化匿名管道协议（ADR 0003）。
/// 协议与具体实现解耦，后续将 Python 桥切换为原生 Swift 实现时上层接口保持不变。
public enum BridgePipeProtocol {
    public static let currentVersion: Int = 1
}

public struct BridgeRequestMessage: Sendable, Codable, Equatable {
    public let version: Int
    public let requestID: UUID
    public let deviceID: UUID
    public let sessionGeneration: UInt64
    public let deadlineEpochMillis: UInt64
    public let method: String
    public let parameters: [String: String]

    public init(
        version: Int = BridgePipeProtocol.currentVersion,
        requestID: UUID = UUID(),
        deviceID: UUID,
        sessionGeneration: UInt64,
        deadlineEpochMillis: UInt64,
        method: String,
        parameters: [String: String] = [:]
    ) {
        self.version = version
        self.requestID = requestID
        self.deviceID = deviceID
        self.sessionGeneration = sessionGeneration
        self.deadlineEpochMillis = deadlineEpochMillis
        self.method = method
        self.parameters = parameters
    }
}

public struct BridgeResponseMessage: Sendable, Codable, Equatable {
    public let version: Int
    public let requestID: UUID
    public let deviceID: UUID
    public let sessionGeneration: UInt64
    public let ok: Bool
    public let errorCode: String?
    public let errorMessage: String?
    public let payload: [String: String]

    public init(
        version: Int = BridgePipeProtocol.currentVersion,
        requestID: UUID,
        deviceID: UUID,
        sessionGeneration: UInt64,
        ok: Bool,
        errorCode: String? = nil,
        errorMessage: String? = nil,
        payload: [String: String] = [:]
    ) {
        self.version = version
        self.requestID = requestID
        self.deviceID = deviceID
        self.sessionGeneration = sessionGeneration
        self.ok = ok
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.payload = payload
    }
}

public enum BridgePipeCodecError: Error, Sendable, Equatable {
    case unsupportedProtocolVersion(expected: Int, actual: Int)
    case malformedFrame(String)
    case staleSessionGeneration(expected: UInt64, actual: UInt64)
    case requestIDMismatch(expected: UUID, actual: UUID)
    case deviceIDMismatch(expected: UUID, actual: UUID)
    case deadlineExceeded
}

/// NDJSON 匿名管道编解码器，强制校验协议版本、设备 ID、会话代次与请求 ID。
public enum BridgePipeCodec {
    public static func encodeRequest(_ message: BridgeRequestMessage) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(message)
        data.append(0x0A) // '\n'
        return data
    }

    public static func encodeResponse(_ message: BridgeResponseMessage) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(message)
        data.append(0x0A)
        return data
    }

    public static func decodeAndValidateResponse(
        from lineData: Data,
        expectedRequestID: UUID,
        expectedSession: SessionKey
    ) throws -> BridgeResponseMessage {
        let response: BridgeResponseMessage
        do {
            response = try JSONDecoder().decode(BridgeResponseMessage.self, from: lineData)
        } catch {
            throw BridgePipeCodecError.malformedFrame(error.localizedDescription)
        }

        guard response.version == BridgePipeProtocol.currentVersion else {
            throw BridgePipeCodecError.unsupportedProtocolVersion(
                expected: BridgePipeProtocol.currentVersion,
                actual: response.version
            )
        }
        guard response.deviceID == expectedSession.deviceID else {
            throw BridgePipeCodecError.deviceIDMismatch(
                expected: expectedSession.deviceID,
                actual: response.deviceID
            )
        }
        guard response.sessionGeneration == expectedSession.generation else {
            throw BridgePipeCodecError.staleSessionGeneration(
                expected: expectedSession.generation,
                actual: response.sessionGeneration
            )
        }
        guard response.requestID == expectedRequestID else {
            throw BridgePipeCodecError.requestIDMismatch(
                expected: expectedRequestID,
                actual: response.requestID
            )
        }
        return response
    }
}
