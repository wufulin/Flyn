import DeviceCore
import Foundation

/// iPhone 视频与控制路线（ADR 0002）。
public enum IPhoneRouteKind: String, Sendable, Codable, Equatable {
    /// 路线 A / A′：AirPlay 画面 + CoreDevice Indigo HID 触控（要求持续同机核对）。
    case routeAAirPlayPlusCoreDevice
    /// 路线 B：同一 CoreDevice 会话提供 DisplayService 视频 + Indigo HID 控制。
    case routeBUnifiedCoreDevice
    /// 仅投屏：AirPlay 画面，完全禁用控制，无需开发者模式。
    case viewOnlyAirPlay
}

/// AirPlay 接收端握手中报告的发送端元数据（不得单独作为同机证明，仅用于候选过滤）。
public struct AirPlaySenderMetadata: Sendable, Equatable {
    public let receiverID: String
    public let connectionToken: String
    public let reportedName: String
    public let reportedModel: String?

    public init(
        receiverID: String,
        connectionToken: String,
        reportedName: String,
        reportedModel: String? = nil
    ) {
        self.receiverID = receiverID
        self.connectionToken = connectionToken
        self.reportedName = reportedName
        self.reportedModel = reportedModel
    }
}

/// 开发者会话（CoreDevice / RSD）侧的身份与画面特征。
public struct CoreDeviceIdentityProfile: Sendable, Equatable {
    public let verifiedIdentity: DeviceIdentityToken
    public let modelIdentifier: String
    public let displayName: String
    public let developerModeEnabled: Bool
    public let ddiMounted: Bool
    public let indigoHIDAvailable: Bool
    public let displayServiceAvailable: Bool

    public init(
        verifiedIdentity: DeviceIdentityToken,
        modelIdentifier: String,
        displayName: String,
        developerModeEnabled: Bool,
        ddiMounted: Bool,
        indigoHIDAvailable: Bool,
        displayServiceAvailable: Bool
    ) {
        self.verifiedIdentity = verifiedIdentity
        self.modelIdentifier = modelIdentifier
        self.displayName = displayName
        self.developerModeEnabled = developerModeEnabled
        self.ddiMounted = ddiMounted
        self.indigoHIDAvailable = indigoHIDAvailable
        self.displayServiceAvailable = displayServiceAvailable
    }
}

/// 路线 A′ 单次画面比对样本。
public struct CrossChannelBindingSample: Sendable, Equatable {
    public let airPlaySender: AirPlaySenderMetadata
    /// AirPlay 当前帧计算得到的感知指纹或一次性挑战码识别结果。
    public let airPlayFrameDigest: String?
    /// 开发者会话只读截图计算得到的感知指纹或一次性挑战码识别结果（若截图失败或被拒绝则为 nil）。
    public let developerScreenshotDigest: String?
    /// 画面是否过于静止而难以与其他设备区分（例如纯黑或相同静态画面）；为 true 时被动比对不得放行。
    public let isFrameIndistinguishable: Bool
    public let sampledAtNanoseconds: UInt64

    public init(
        airPlaySender: AirPlaySenderMetadata,
        airPlayFrameDigest: String?,
        developerScreenshotDigest: String?,
        isFrameIndistinguishable: Bool = false,
        sampledAtNanoseconds: UInt64
    ) {
        self.airPlaySender = airPlaySender
        self.airPlayFrameDigest = airPlayFrameDigest
        self.developerScreenshotDigest = developerScreenshotDigest
        self.isFrameIndistinguishable = isFrameIndistinguishable
        self.sampledAtNanoseconds = sampledAtNanoseconds
    }
}

public enum BindingVerificationOutcome: Sendable, Equatable {
    case verified(BindingProof)
    case rejected(BindingRejectionReason)
}

public enum BindingRejectionReason: Sendable, Equatable {
    case viewOnlyRoute
    case missingControlPrerequisites(String)
    case screenshotUnavailable
    case indistinguishableStaticFrame
    case noMatchingCandidate
    case ambiguousMultipleMatches(candidateCount: Int)
    case sampleExpired
    case connectionTokenChanged
    case identityMismatch

    public var userMessage: String {
        switch self {
        case .viewOnlyRoute:
            return "当前为 AirPlay 仅投屏模式，未开启控制"
        case .missingControlPrerequisites(let detail):
            return "未满足控制前提：\(detail)"
        case .screenshotUnavailable:
            return "只读截图不可用，无法确认同机，保持仅投屏"
        case .indistinguishableStaticFrame:
            return "画面过于静止或与候选重复，无法确认同机，请使用一次性挑战图案核对"
        case .noMatchingCandidate:
            return "AirPlay 画面与开发者会话不匹配，已阻断所有输入"
        case .ambiguousMultipleMatches(let count):
            return "有 \(count) 个候选画面同时匹配，无法证明唯一性，已阻断输入"
        case .sampleExpired:
            return "同机核对样本已过期，请重新核对"
        case .connectionTokenChanged:
            return "检测到接收端连接变化或换源，原绑定已失效"
        case .identityMismatch:
            return "设备身份与当前会话不一致，已阻断输入"
        }
    }
}

/// iPhone 同机绑定核对器与能力探测决策（ADR 0002）。
///
/// 不变量：
/// - 路线 A′ 交换两条视频源、同名设备、同时投相同画面、截图失败、样本过期或接收端换源时，必须返回拒绝并确保触控发送数为 0；
/// - 仅投屏模式永不建立开发者控制绑定，在分发层完全关闭输入。
public struct DeviceBindingVerifier: Sendable {
    /// 路线 A′ 持续复核有效期窗口（默认 15 秒，W2 实测后可调）。
    public let reverifyWindowNanoseconds: UInt64
    /// 单次比对样本允许的最大陈旧时长（默认 3 秒）。
    public let maxSampleAgeNanoseconds: UInt64

    public init(
        reverifyWindowNanoseconds: UInt64 = 15_000_000_000,
        maxSampleAgeNanoseconds: UInt64 = 3_000_000_000
    ) {
        self.reverifyWindowNanoseconds = reverifyWindowNanoseconds
        self.maxSampleAgeNanoseconds = maxSampleAgeNanoseconds
    }

    /// 路线 A′ 候选过滤：排除机型明确冲突的 AirPlay 发送端，绝不将同名视为充分证明。
    public func filterCandidates(
        _ senders: [AirPlaySenderMetadata],
        for coreDevice: CoreDeviceIdentityProfile
    ) -> [AirPlaySenderMetadata] {
        senders.filter { sender in
            guard let reportedModel = sender.reportedModel, !reportedModel.isEmpty else {
                return true
            }
            return reportedModel == coreDevice.modelIdentifier
        }
    }

    /// 核对路线 A′ 跨通道同机绑定：在全部候选中必须有且仅有唯一一个清晰、未过期的匹配样本。
    public func verifyRouteABinding(
        coreDevice: CoreDeviceIdentityProfile,
        candidateSamples: [CrossChannelBindingSample],
        nowNanoseconds: UInt64
    ) -> BindingVerificationOutcome {
        if let missing = missingPrerequisiteReason(for: coreDevice, requiresDisplayService: false) {
            return .rejected(.missingControlPrerequisites(missing))
        }

        // 先按机型过滤掉明确冲突的候选，再逐项校验样本。
        let filtered = candidateSamples.filter { sample in
            if let reportedModel = sample.airPlaySender.reportedModel, !reportedModel.isEmpty {
                return reportedModel == coreDevice.modelIdentifier
            }
            return true
        }

        guard !filtered.isEmpty else {
            return .rejected(.noMatchingCandidate)
        }

        var matchedSamples: [CrossChannelBindingSample] = []
        var sawMissingScreenshot = false
        var sawIndistinguishable = false
        var sawExpired = false

        for sample in filtered {
            guard nowNanoseconds >= sample.sampledAtNanoseconds,
                  (nowNanoseconds - sample.sampledAtNanoseconds) <= maxSampleAgeNanoseconds else {
                sawExpired = true
                continue
            }
            guard let devDigest = sample.developerScreenshotDigest, !devDigest.isEmpty else {
                sawMissingScreenshot = true
                continue
            }
            guard !sample.isFrameIndistinguishable else {
                sawIndistinguishable = true
                continue
            }
            if let airPlayDigest = sample.airPlayFrameDigest, airPlayDigest == devDigest {
                matchedSamples.append(sample)
            }
        }

        if matchedSamples.count > 1 {
            return .rejected(.ambiguousMultipleMatches(candidateCount: matchedSamples.count))
        }
        if let unique = matchedSamples.first {
            // 若存在另一个未过期的候选样本具有完全相同的 AirPlay 画面指纹，说明两台手机正投相同画面，无法证明唯一性！
            let duplicateAirPlayDigestCount = filtered.filter {
                $0.airPlayFrameDigest == unique.airPlayFrameDigest && $0.airPlayFrameDigest != nil
            }.count
            if duplicateAirPlayDigestCount > 1 {
                return .rejected(.ambiguousMultipleMatches(candidateCount: duplicateAirPlayDigestCount))
            }

            let proof = BindingProof(
                connectionToken: unique.airPlaySender.connectionToken,
                verifiedAtNanoseconds: nowNanoseconds,
                validForNanoseconds: reverifyWindowNanoseconds
            )
            return .verified(proof)
        }

        if sawMissingScreenshot {
            return .rejected(.screenshotUnavailable)
        }
        if sawIndistinguishable {
            return .rejected(.indistinguishableStaticFrame)
        }
        if sawExpired {
            return .rejected(.sampleExpired)
        }
        return .rejected(.noMatchingCandidate)
    }

    /// 核对路线 B 同会话绑定（同一 CoreDevice RSD 会话内同时提供 DisplayService 与 Indigo HID）。
    public func verifyRouteBBinding(
        coreDevice: CoreDeviceIdentityProfile,
        expectedIdentity: DeviceIdentityToken,
        rsdSessionToken: String,
        nowNanoseconds: UInt64
    ) -> BindingVerificationOutcome {
        guard coreDevice.verifiedIdentity == expectedIdentity else {
            return .rejected(.identityMismatch)
        }
        if let missing = missingPrerequisiteReason(for: coreDevice, requiresDisplayService: true) {
            return .rejected(.missingControlPrerequisites(missing))
        }
        let proof = BindingProof(
            connectionToken: rsdSessionToken,
            verifiedAtNanoseconds: nowNanoseconds,
            validForNanoseconds: nil
        )
        return .verified(proof)
    }

    /// 按探测结果生成每台 iPhone 的独立能力矩阵（触控、截图、键盘、文本分别判断）。
    public func buildCapabilities(
        route: IPhoneRouteKind,
        profile: CoreDeviceIdentityProfile?,
        hasVerifiedBinding: Bool,
        keyboardProbePassed: Bool = false,
        textProbePassed: Bool = false
    ) -> Capabilities {
        switch route {
        case .viewOnlyAirPlay:
            return Capabilities.viewOnly(
                reason: "AirPlay 仅投屏模式已关闭控制",
                recoveryAction: "如需控制请在控制台中配置开发者连接"
            )

        case .routeAAirPlayPlusCoreDevice:
            guard let profile else {
                return Capabilities.viewOnly(reason: "未检测到开发者会话，保持仅投屏")
            }
            guard hasVerifiedBinding, profile.indigoHIDAvailable else {
                let reason = hasVerifiedBinding ? "Indigo HID 服务不可用" : "尚未通过同机核对，保持仅投屏"
                return Capabilities.viewOnly(reason: reason)
            }
            // ADR 0008：路线 A 下禁止为文本输入隐式启动第二条媒体会话，暂不开放键盘与文本。
            return Capabilities(
                video: .available,
                capture: .available,
                tap: .available,
                drag: .available,
                hold: .available,
                home: .available,
                keyboard: .unavailable(reason: "路线 A 不隐式启动开发者媒体流，暂不开放键盘"),
                text: .unavailable(reason: "路线 A 暂不开放文本输入")
            )

        case .routeBUnifiedCoreDevice:
            guard let profile else {
                return Capabilities(video: .unavailable(reason: "等待 CoreDevice 会话"))
            }
            let touchAvailable = hasVerifiedBinding && profile.indigoHIDAvailable
            let touchState: CapabilityState = touchAvailable
                ? .available
                : .unavailable(reason: "等待核对同机与 Indigo HID 服务")
            return Capabilities(
                video: profile.displayServiceAvailable ? .available : .unavailable(reason: "DisplayService 不可用"),
                capture: profile.displayServiceAvailable ? .available : .unavailable(reason: "尚未收到画面"),
                tap: touchState,
                drag: touchState,
                hold: touchState,
                home: touchState,
                keyboard: (touchAvailable && keyboardProbePassed)
                    ? .available
                    : .unavailable(reason: "CoreDevice HID 键盘待真机验收"),
                text: (touchAvailable && textProbePassed)
                    ? .available
                    : .unavailable(reason: "中文与组合文本输入待 P3 验收")
            )
        }
    }

    /// 当 AirPlay 连接发生 RTSP 重连、换源或接收端重启时，使目标会话的绑定立即失效。
    public func handleAirPlayConnectionChanged(
        newConnectionToken: String,
        session: DeviceSession
    ) async {
        let current = session.currentSnapshot
        if let existingProof = current.bindingProof, existingProof.connectionToken == newConnectionToken {
            return
        }
        await session.invalidateBinding(reason: BindingRejectionReason.connectionTokenChanged.userMessage)
    }

    private func missingPrerequisiteReason(
        for profile: CoreDeviceIdentityProfile,
        requiresDisplayService: Bool
    ) -> String? {
        if !profile.developerModeEnabled {
            return "手机未开启开发者模式"
        }
        if !profile.ddiMounted {
            return "开发者磁盘映像（DDI）不可用"
        }
        if !profile.indigoHIDAvailable {
            return "Indigo HID 服务未就绪"
        }
        if requiresDisplayService && !profile.displayServiceAvailable {
            return "DisplayService 视频服务未就绪"
        }
        return nil
    }
}
