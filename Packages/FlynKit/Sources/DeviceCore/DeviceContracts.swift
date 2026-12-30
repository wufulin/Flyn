import Foundation
import os

/// 平台类型。
public enum DevicePlatform: String, Sendable, Codable, Hashable {
    case android
    case iOS
}

/// 传输方式。
public enum TransportKind: String, Sendable, Codable, Hashable {
    case usb
    case wifi
    case airPlay
    case replay
}

/// 受保护的设备硬件标识。默认日志输出脱敏，避免泄露真实序列号或 UDID。
public struct DeviceIdentityToken: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    private let rawValue: String

    public init(verifiedIdentifier: String) {
        self.rawValue = verifiedIdentifier
    }

    /// 供进程内严格比对使用的原始值，禁止直接写入日志。
    public var unsafeRawValue: String {
        rawValue
    }

    /// 脱敏摘要，可用于诊断时间线展示。
    public var redactedFingerprint: String {
        var hash: UInt64 = 14695981039346656037
        for byte in rawValue.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "dev-%08x", UInt32(truncatingIfNeeded: hash))
    }

    public var description: String { redactedFingerprint }
    public var debugDescription: String { "DeviceIdentityToken(\(redactedFingerprint))" }
}

/// 受保护的文本输入负载，日志永远只暴露字节长度，不泄露输入或剪贴板原文。
public struct RedactedTextPayload: Sendable, Equatable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    private let rawText: String

    public init(_ text: String) {
        self.rawText = text
    }

    public var utf8ByteCount: Int { rawText.utf8.count }
    public var characterCount: Int { rawText.count }

    /// 仅在通过输入临界区后由传输层读取。
    public var unsafeRawText: String { rawText }

    public var description: String { "<redacted-text chars=\(characterCount) bytes=\(utf8ByteCount)>" }
    public var debugDescription: String { description }
}

/// 设备注册记录。内部 UUID 稳定，禁止按设备名称或列表位置合并候选设备。
public struct DeviceRecord: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let platform: DevicePlatform
    public var verifiedIdentity: DeviceIdentityToken?
    public var displayName: String
    public var userAlias: String?
    public var transport: TransportKind
    public var displayGroupID: String

    public init(
        id: UUID = UUID(),
        platform: DevicePlatform,
        verifiedIdentity: DeviceIdentityToken? = nil,
        displayName: String,
        userAlias: String? = nil,
        transport: TransportKind,
        displayGroupID: String = DisplayGroup.mainDisplayID
    ) {
        self.id = id
        self.platform = platform
        self.verifiedIdentity = verifiedIdentity
        self.displayName = displayName
        self.userAlias = userAlias
        self.transport = transport
        self.displayGroupID = displayGroupID
    }

    public var effectiveName: String {
        if let userAlias, !userAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return userAlias
        }
        return displayName
    }
}

/// 会话代次键。重连、换源、解绑、撤权或全局传输重启时必须递增 generation。
public struct SessionKey: Sendable, Hashable, Codable {
    public let deviceID: UUID
    public let generation: UInt64

    public init(deviceID: UUID, generation: UInt64) {
        self.deviceID = deviceID
        self.generation = generation
    }

    public func nextGeneration() -> SessionKey {
        SessionKey(deviceID: deviceID, generation: generation &+ 1)
    }
}

/// 像素尺寸。
public struct PixelSize: Sendable, Equatable, Hashable, Codable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var isValid: Bool {
        width > 0 && height > 0
    }

    public var aspectRatio: Double {
        guard height > 0 else { return 1.0 }
        return Double(width) / Double(height)
    }

    public var swapped: PixelSize {
        PixelSize(width: height, height: width)
    }
}

/// 显示方向（从原始视频帧顺时针旋转到屏幕展示方向的角度）。
/// 方向未知时禁止发送输入。
public enum VideoOrientation: Int, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case portrait0 = 0
    case landscape90 = 90
    case portrait180 = 180
    case landscape270 = 270
    case unknown = -1

    public var isKnown: Bool {
        self != .unknown
    }

    public var isLandscapeRotation: Bool {
        self == .landscape90 || self == .landscape270
    }

    public var nextClockwise: VideoOrientation {
        switch self {
        case .portrait0: return .landscape90
        case .landscape90: return .portrait180
        case .portrait180: return .landscape270
        case .landscape270: return .portrait0
        case .unknown: return .portrait0
        }
    }
}

/// 归一化矩形（左上原点，[0, 1] 范围），描述原始视频帧中已知的有效画面区域。
public struct NormalizedRect: Sendable, Equatable, Hashable, Codable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public static let full = NormalizedRect(x: 0, y: 0, width: 1, height: 1)

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isValid: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite &&
        x >= 0 && y >= 0 && width > 0 && height > 0 &&
        (x + width) <= 1.000_001 && (y + height) <= 1.000_001
    }
}

/// 归一化坐标点（左上原点，[0, 1)）。
public struct NormalizedPoint: Sendable, Equatable, Hashable, Codable {
    public let u: Double
    public let v: Double

    public init(u: Double, v: Double) {
        self.u = u
        self.v = v
    }

    public var isStrictlyInBounds: Bool {
        u.isFinite && v.isFinite && u >= 0.0 && u < 1.0 && v >= 0.0 && v < 1.0
    }
}

/// 整数视频像素坐标（用于 Android scrcpy 等像素协议）。
public struct VideoPixelPoint: Sendable, Equatable, Hashable, Codable {
    public let x: Int
    public let y: Int
    public let videoWidth: Int
    public let videoHeight: Int

    public init(x: Int, y: Int, videoWidth: Int, videoHeight: Int) {
        self.x = x
        self.y = y
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
    }
}

/// 画布与窗口的绑定标识：唯一限定“本窗 + 本画布 + 本次绑定代次 + 本设备”。
public struct SurfaceBindingKey: Sendable, Hashable, Codable {
    public let windowID: String
    public let surfaceID: UUID
    public let bindingGeneration: UInt64
    public let deviceID: UUID

    public init(
        windowID: String,
        surfaceID: UUID,
        bindingGeneration: UInt64,
        deviceID: UUID
    ) {
        self.windowID = windowID
        self.surfaceID = surfaceID
        self.bindingGeneration = bindingGeneration
        self.deviceID = deviceID
    }
}

/// 真实呈现回执：明确区分生产（producedAt）、提交（submittedAt）与真实显示呈现（presentedAt）三时间戳。
///
/// 口径约束（FLYN-005 / FLYN-007 P1-1）：
/// - `producedAtNanoseconds`：帧生产/解码完成时间（统一单调时钟）；
/// - `submittedAtNanoseconds`：渲染提交时间（于 `commandBuffer.present(drawable)` 前记录，提交前为 `nil`）；
/// - `presentedAtNanoseconds`：真实显示呈现时间，严格源自 `MTLDrawable.presentedTime > 0` 换算到统一单调时钟域；
///   当 `presentedTime <= 0` 或不可用时必须保持 `nil`，严禁用回调到达时间冒充上屏时间；
/// - `callbackObservedAtNanoseconds`：仅记录呈现回调到达时刻作诊断参考，绝不充当 `presentedAt` 或上屏延迟。
public struct PresentationReceipt: Sendable, Equatable {
    public let binding: SurfaceBindingKey
    public let session: SessionKey
    public let frameID: UInt64
    public let geometryID: UInt64
    public let producedAtNanoseconds: UInt64
    public let submittedAtNanoseconds: UInt64?
    public let presentedAtNanoseconds: UInt64?
    public let callbackObservedAtNanoseconds: UInt64?
    public let presentationClearEpoch: UInt64?

    public var generatedAtNanoseconds: UInt64 { producedAtNanoseconds }

    public init(
        binding: SurfaceBindingKey,
        session: SessionKey,
        frameID: UInt64,
        geometryID: UInt64,
        producedAtNanoseconds: UInt64,
        submittedAtNanoseconds: UInt64? = nil,
        presentedAtNanoseconds: UInt64?,
        callbackObservedAtNanoseconds: UInt64? = nil,
        presentationClearEpoch: UInt64? = nil
    ) {
        self.binding = binding
        self.session = session
        self.frameID = frameID
        self.geometryID = geometryID
        self.producedAtNanoseconds = producedAtNanoseconds
        self.submittedAtNanoseconds = submittedAtNanoseconds
        self.presentedAtNanoseconds = presentedAtNanoseconds
        self.callbackObservedAtNanoseconds = callbackObservedAtNanoseconds
        self.presentationClearEpoch = presentationClearEpoch
    }

    public init(
        binding: SurfaceBindingKey,
        session: SessionKey,
        frameID: UInt64,
        geometryID: UInt64,
        generatedAtNanoseconds: UInt64,
        submittedAtNanoseconds: UInt64? = nil,
        presentedAtNanoseconds: UInt64?,
        callbackObservedAtNanoseconds: UInt64? = nil,
        presentationClearEpoch: UInt64? = nil
    ) {
        self.init(
            binding: binding,
            session: session,
            frameID: frameID,
            geometryID: geometryID,
            producedAtNanoseconds: generatedAtNanoseconds,
            submittedAtNanoseconds: submittedAtNanoseconds,
            presentedAtNanoseconds: presentedAtNanoseconds,
            callbackObservedAtNanoseconds: callbackObservedAtNanoseconds,
            presentationClearEpoch: presentationClearEpoch
        )
    }

    public var hasValidDisplayPresentationTimestamp: Bool {
        guard let presentedAtNanoseconds else { return false }
        return presentedAtNanoseconds > 0 && presentedAtNanoseconds >= producedAtNanoseconds
    }

    public var submitLatencyNanoseconds: UInt64? {
        guard let submittedAtNanoseconds, submittedAtNanoseconds >= producedAtNanoseconds else { return nil }
        return submittedAtNanoseconds - producedAtNanoseconds
    }

    public var presentationLatencyNanoseconds: UInt64? {
        guard let presentedAtNanoseconds,
              presentedAtNanoseconds > 0,
              presentedAtNanoseconds >= producedAtNanoseconds else {
            return nil
        }
        return presentedAtNanoseconds - producedAtNanoseconds
    }
}

/// 分开统计的单路帧生产、提交与真实上屏指标（按唯一帧去重）。
public struct FrameTimingMetrics: Sendable, Equatable {
    public var generatedFrameCount: UInt64
    public var lastGeneratedAtNanoseconds: UInt64?
    public var submittedFrameCount: UInt64
    public var lastSubmittedAtNanoseconds: UInt64?
    public var lastSubmitLatencyNanoseconds: UInt64?
    public var presentedFrameCount: UInt64
    public var lastPresentedAtNanoseconds: UInt64?
    public var lastPresentLatencyNanoseconds: UInt64?
    public var duplicatePresentationReceiptCount: UInt64
    public var missingDisplayTimestampReceiptCount: UInt64
    public var rejectedPresentationReceiptCount: UInt64

    public var producedFrameCount: UInt64 {
        get { generatedFrameCount }
        set { generatedFrameCount = newValue }
    }

    public var lastProducedAtNanoseconds: UInt64? {
        get { lastGeneratedAtNanoseconds }
        set { lastGeneratedAtNanoseconds = newValue }
    }

    public init(
        generatedFrameCount: UInt64 = 0,
        lastGeneratedAtNanoseconds: UInt64? = nil,
        submittedFrameCount: UInt64 = 0,
        lastSubmittedAtNanoseconds: UInt64? = nil,
        lastSubmitLatencyNanoseconds: UInt64? = nil,
        presentedFrameCount: UInt64 = 0,
        lastPresentedAtNanoseconds: UInt64? = nil,
        lastPresentLatencyNanoseconds: UInt64? = nil,
        duplicatePresentationReceiptCount: UInt64 = 0,
        missingDisplayTimestampReceiptCount: UInt64 = 0,
        rejectedPresentationReceiptCount: UInt64 = 0
    ) {
        self.generatedFrameCount = generatedFrameCount
        self.lastGeneratedAtNanoseconds = lastGeneratedAtNanoseconds
        self.submittedFrameCount = submittedFrameCount
        self.lastSubmittedAtNanoseconds = lastSubmittedAtNanoseconds
        self.lastSubmitLatencyNanoseconds = lastSubmitLatencyNanoseconds
        self.presentedFrameCount = presentedFrameCount
        self.lastPresentedAtNanoseconds = lastPresentedAtNanoseconds
        self.lastPresentLatencyNanoseconds = lastPresentLatencyNanoseconds
        self.duplicatePresentationReceiptCount = duplicatePresentationReceiptCount
        self.missingDisplayTimestampReceiptCount = missingDisplayTimestampReceiptCount
        self.rejectedPresentationReceiptCount = rejectedPresentationReceiptCount
    }
}

/// 与渲染纹理共同发布的不可变帧元数据快照。
public struct FrameSnapshot: Sendable, Equatable {
    public let session: SessionKey
    public let frameID: UInt64
    public let geometryID: UInt64
    public let sourceSize: PixelSize
    public let orientation: VideoOrientation
    public let activeCrop: NormalizedRect
    public let frameTag: String?
    public let receivedAtNanoseconds: UInt64
    public let submittedAtNanoseconds: UInt64?
    public let presentedAtNanoseconds: UInt64?

    public var producedAtNanoseconds: UInt64 { receivedAtNanoseconds }

    public init(
        session: SessionKey,
        frameID: UInt64,
        geometryID: UInt64,
        sourceSize: PixelSize,
        orientation: VideoOrientation = .portrait0,
        activeCrop: NormalizedRect = .full,
        frameTag: String? = nil,
        receivedAtNanoseconds: UInt64,
        submittedAtNanoseconds: UInt64? = nil,
        presentedAtNanoseconds: UInt64? = nil
    ) {
        self.session = session
        self.frameID = frameID
        self.geometryID = geometryID
        self.sourceSize = sourceSize
        self.orientation = orientation
        self.activeCrop = activeCrop
        self.frameTag = frameTag
        self.receivedAtNanoseconds = receivedAtNanoseconds
        self.submittedAtNanoseconds = submittedAtNanoseconds
        self.presentedAtNanoseconds = presentedAtNanoseconds
    }

    /// 展示坐标系下的有效像素宽高（已扣除已知裁剪并应用方向旋转）。
    public var displayContentPixelSize: PixelSize {
        let croppedWidth = max(1, Int((Double(sourceSize.width) * activeCrop.width).rounded()))
        let croppedHeight = max(1, Int((Double(sourceSize.height) * activeCrop.height).rounded()))
        let base = PixelSize(width: croppedWidth, height: croppedHeight)
        return orientation.isLandscapeRotation ? base.swapped : base
    }

    public var isGeometryValidForInput: Bool {
        sourceSize.isValid && orientation.isKnown && activeCrop.isValid
    }

    public func withPresentationTimestamps(
        submittedAtNanoseconds: UInt64?,
        presentedAtNanoseconds: UInt64?
    ) -> FrameSnapshot {
        FrameSnapshot(
            session: session,
            frameID: frameID,
            geometryID: geometryID,
            sourceSize: sourceSize,
            orientation: orientation,
            activeCrop: activeCrop,
            frameTag: frameTag,
            receivedAtNanoseconds: receivedAtNanoseconds,
            submittedAtNanoseconds: submittedAtNanoseconds ?? self.submittedAtNanoseconds,
            presentedAtNanoseconds: presentedAtNanoseconds ?? self.presentedAtNanoseconds
        )
    }

    public func withPresentedAt(_ presentedAtNanoseconds: UInt64) -> FrameSnapshot {
        withPresentationTimestamps(submittedAtNanoseconds: submittedAtNanoseconds, presentedAtNanoseconds: presentedAtNanoseconds)
    }
}

/// 独立判断的单项能力名称。
public enum CapabilityName: String, Sendable, CaseIterable, Hashable, Codable {
    case video
    case capture
    case tap
    case drag
    case hold
    case home
    case back
    case keyboard
    case text
}

/// 单项能力的可用状态、禁用原因与建议恢复动作。
public enum CapabilityState: Sendable, Equatable, Hashable {
    case available
    case unavailable(reason: String, recoveryAction: String? = nil)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var reason: String? {
        if case .unavailable(let reason, _) = self { return reason }
        return nil
    }

    public var recoveryAction: String? {
        if case .unavailable(_, let action) = self { return action }
        return nil
    }
}

/// 每台设备的能力矩阵。截图、触控、键盘、文本必须分别探测、分别放行。
public struct Capabilities: Sendable, Equatable {
    public var video: CapabilityState
    public var capture: CapabilityState
    public var tap: CapabilityState
    public var drag: CapabilityState
    public var hold: CapabilityState
    public var home: CapabilityState
    public var back: CapabilityState
    public var keyboard: CapabilityState
    public var text: CapabilityState

    public init(
        video: CapabilityState = .unavailable(reason: "等待视频流"),
        capture: CapabilityState = .unavailable(reason: "尚未收到画面"),
        tap: CapabilityState = .unavailable(reason: "未启用控制"),
        drag: CapabilityState = .unavailable(reason: "未启用控制"),
        hold: CapabilityState = .unavailable(reason: "未启用控制"),
        home: CapabilityState = .unavailable(reason: "未启用控制"),
        back: CapabilityState = .unavailable(reason: "当前平台未启用返回键"),
        keyboard: CapabilityState = .unavailable(reason: "键盘尚未接入"),
        text: CapabilityState = .unavailable(reason: "文本输入尚未接入")
    ) {
        self.video = video
        self.capture = capture
        self.tap = tap
        self.drag = drag
        self.hold = hold
        self.home = home
        self.back = back
        self.keyboard = keyboard
        self.text = text
    }

    public subscript(_ capability: CapabilityName) -> CapabilityState {
        get {
            switch capability {
            case .video: return video
            case .capture: return capture
            case .tap: return tap
            case .drag: return drag
            case .hold: return hold
            case .home: return home
            case .back: return back
            case .keyboard: return keyboard
            case .text: return text
            }
        }
        set {
            switch capability {
            case .video: video = newValue
            case .capture: capture = newValue
            case .tap: tap = newValue
            case .drag: drag = newValue
            case .hold: hold = newValue
            case .home: home = newValue
            case .back: back = newValue
            case .keyboard: keyboard = newValue
            case .text: text = newValue
            }
        }
    }

    public static func viewOnly(
        reason: String = "仅投屏模式已关闭控制",
        recoveryAction: String? = "在控制台中配置控制权限"
    ) -> Capabilities {
        let blocked = CapabilityState.unavailable(reason: reason, recoveryAction: recoveryAction)
        return Capabilities(
            video: .available,
            capture: .available,
            tap: blocked,
            drag: blocked,
            hold: blocked,
            home: blocked,
            back: blocked,
            keyboard: blocked,
            text: blocked
        )
    }

    public static func touchOnly(
        back: CapabilityState = .unavailable(reason: "当前平台不提供通用返回键"),
        keyboardReason: String = "键盘输入尚未验证",
        textReason: String = "中文与文本输入尚未验证"
    ) -> Capabilities {
        Capabilities(
            video: .available,
            capture: .available,
            tap: .available,
            drag: .available,
            hold: .available,
            home: .available,
            back: back,
            keyboard: .unavailable(reason: keyboardReason),
            text: .unavailable(reason: textReason)
        )
    }

    public static func androidTouchOnly(
        keyboardReason: String = "Android UHID 键盘待 W7 验证",
        textReason: String = "Android 中文与组合文本输入待 P3 验收"
    ) -> Capabilities {
        touchOnly(
            back: .available,
            keyboardReason: keyboardReason,
            textReason: textReason
        )
    }

    public static var fullReplay: Capabilities {
        Capabilities(
            video: .available,
            capture: .available,
            tap: .available,
            drag: .available,
            hold: .available,
            home: .available,
            back: .available,
            keyboard: .available,
            text: .unavailable(reason: "本地回放暂未启用文本组合输入")
        )
    }
}

/// 视频通道状态（独立于控制状态维护）。
public enum VideoState: Sendable, Equatable {
    case waiting
    case ready
    case interrupted(reason: String, lastFrameAtNanoseconds: UInt64?)
    case stopped(reason: String)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    public var isInterrupted: Bool {
        if case .interrupted = self { return true }
        return false
    }

    public var isStopped: Bool {
        if case .stopped = self { return true }
        return false
    }
}

/// 控制通道状态（独立于视频状态维护）。
public enum ControlState: Sendable, Equatable {
    case disabled(reason: String)
    case awaitingAuthorization(reason: String)
    case awaitingBinding(reason: String)
    case ready
    case fault(reason: String, recoverable: Bool)

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

/// 同机绑定证明。
public struct BindingProof: Sendable, Equatable {
    public let proofID: UUID
    public let connectionToken: String
    public let verifiedAtNanoseconds: UInt64
    /// 若为 nil，表示同会话绑定（如 Android USB 或 iPhone 路线 B）；非 nil 表示需周期复核的有效期窗口（如路线 A′）。
    public let validForNanoseconds: UInt64?

    public init(
        proofID: UUID = UUID(),
        connectionToken: String,
        verifiedAtNanoseconds: UInt64,
        validForNanoseconds: UInt64? = nil
    ) {
        self.proofID = proofID
        self.connectionToken = connectionToken
        self.verifiedAtNanoseconds = verifiedAtNanoseconds
        self.validForNanoseconds = validForNanoseconds
    }

    public func isValid(at nowNanoseconds: UInt64) -> Bool {
        guard let validForNanoseconds else { return true }
        guard nowNanoseconds >= verifiedAtNanoseconds else { return false }
        return (nowNanoseconds - verifiedAtNanoseconds) <= validForNanoseconds
    }
}

/// 画质档位（ADR 0007）。
public enum QualityTier: String, Sendable, CaseIterable, Codable, Hashable {
    case control
    case preview
    case overview

    public var targetMaxDimension: Int {
        switch self {
        case .control: return 1920
        case .preview: return 1080
        case .overview: return 720
        }
    }

    public var targetFPS: Int {
        switch self {
        case .control: return 60
        case .preview: return 30
        case .overview: return 15
        }
    }

    public var displayName: String {
        switch self {
        case .control: return "操控档"
        case .preview: return "预览档"
        case .overview: return "总览档"
        }
    }
}

/// 当前持有设备输入控制权的操作者。
public struct InputOwner: Sendable, Equatable, Hashable {
    public let id: UUID
    public let label: String
    public let isHumanOperator: Bool

    public init(id: UUID = UUID(), label: String, isHumanOperator: Bool = true) {
        self.id = id
        self.label = label
        self.isHumanOperator = isHumanOperator
    }

    public static let localUser = InputOwner(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        label: "本地操作者",
        isHumanOperator: true
    )
}

/// 规范化的输入动作。
public enum InputAction: Sendable, Equatable, Hashable {
    case touchDown(NormalizedPoint)
    case touchMove(NormalizedPoint)
    case touchUp(NormalizedPoint)
    case touchCancel
    case tap(NormalizedPoint)
    case hold(NormalizedPoint, durationMilliseconds: Int)
    case home
    case back
    case keyDown(usage: UInt32)
    case keyUp(usage: UInt32)
    case commitText(RedactedTextPayload)

    public var requiredCapability: CapabilityName {
        switch self {
        case .touchDown, .touchMove, .touchUp, .touchCancel:
            return .drag
        case .tap:
            return .tap
        case .hold:
            return .hold
        case .home:
            return .home
        case .back:
            return .back
        case .keyDown, .keyUp:
            return .keyboard
        case .commitText:
            return .text
        }
    }

    public var normalizedPoint: NormalizedPoint? {
        switch self {
        case .touchDown(let p), .touchMove(let p), .touchUp(let p), .tap(let p), .hold(let p, _):
            return p
        case .touchCancel, .home, .back, .keyDown, .keyUp, .commitText:
            return nil
        }
    }

    public var isGestureLifecycleBoundary: Bool {
        switch self {
        case .touchDown, .touchUp, .touchCancel:
            return true
        default:
            return false
        }
    }

    public var isCoalesceableMove: Bool {
        if case .touchMove = self { return true }
        return false
    }
}

/// PR 2 过渡期废弃旧版 `InputIntent(session:...)` 一次性不可重置归属盒（PR 3b 随旧构造器一并移除）：
/// 归属状态直接挂在原始旧 `InputIntent` 共享的不可重置引用盒上，所有值拷贝共享同一首次归属，
/// 既零全局淘汰边界（即使提交百万条其他意图永不淘汰，彻底阻断 R4 P0-1），又随 `InputIntent` 销毁自动释放零泄漏。
@available(*, deprecated, message: "PR 3b 随旧版 InputIntent(session:...) 一并移除")
internal final class LegacyIntentOwnershipPin: @unchecked Sendable {
    struct Binding: Sendable, Equatable {
        let stateMachineInstanceID: UUID
        let connectionEpoch: UInt64
        let authorizationSequence: UInt64
    }

    private let lock = OSAllocatedUnfairLock<Binding?>(initialState: nil)

    func pinOnce(_ candidate: Binding) -> Binding {
        lock.withLock { existing in
            if let existing {
                return existing
            }
            existing = candidate
            return candidate
        }
    }
}

/// 输入意图：由界面层或路由器在操作产生瞬间构造，钉死不可变 `InputContext` 并携带唯一 `intentID`。
public struct InputIntent: Sendable, Equatable {
    public let intentID: UUID
    public let context: InputContext
    public let gestureID: UUID?
    public let sequence: UInt64
    public let action: InputAction
    public let enqueuedAtNanoseconds: UInt64

    /// PR 2 过渡期标记：仅当通过旧兼容构造器未显式钉死连接纪元或授权序号时记录（PR 3b 随旧构造器删除）。
    internal let hasExplicitConnectionEpoch: Bool
    internal let hasExplicitAuthorizationSequence: Bool
    @available(*, deprecated, message: "PR 3b 随旧版 InputIntent(session:...) 一并移除")
    internal let legacyOwnershipPin: LegacyIntentOwnershipPin?

    public static func == (lhs: InputIntent, rhs: InputIntent) -> Bool {
        lhs.intentID == rhs.intentID
            && lhs.context == rhs.context
            && lhs.gestureID == rhs.gestureID
            && lhs.sequence == rhs.sequence
            && lhs.action == rhs.action
            && lhs.enqueuedAtNanoseconds == rhs.enqueuedAtNanoseconds
            && lhs.hasExplicitConnectionEpoch == rhs.hasExplicitConnectionEpoch
            && lhs.hasExplicitAuthorizationSequence == rhs.hasExplicitAuthorizationSequence
    }

    public var session: SessionKey { context.session }
    public var geometryID: UInt64 { context.geometryID }
    public var owner: InputOwner { context.owner }
    public var expectedBinding: SurfaceBindingKey? { context.binding }
    public var authorizationSequence: UInt64? {
        hasExplicitAuthorizationSequence ? context.authorizationSequence : nil
    }
    public var connectionEpoch: UInt64? {
        hasExplicitConnectionEpoch ? context.connectionEpoch : nil
    }

    /// 规范构造器：在操作产生瞬间钉死完整不可变 `InputContext`（含会话代次、连接纪元与授权序号）。
    public init(
        intentID: UUID = UUID(),
        context: InputContext,
        gestureID: UUID? = nil,
        sequence: UInt64,
        action: InputAction,
        enqueuedAtNanoseconds: UInt64
    ) {
        self.intentID = intentID
        self.context = context
        self.gestureID = gestureID
        self.sequence = sequence
        self.action = action
        self.enqueuedAtNanoseconds = enqueuedAtNanoseconds
        self.hasExplicitConnectionEpoch = true
        self.hasExplicitAuthorizationSequence = true
        self.legacyOwnershipPin = nil
    }

    @available(*, deprecated, message: "PR 3b 将移除；请使用携带完整不可变 InputContext 的 init(intentID:context:gestureID:sequence:action:enqueuedAtNanoseconds:)")
    public init(
        session: SessionKey,
        geometryID: UInt64,
        owner: InputOwner,
        gestureID: UUID? = nil,
        sequence: UInt64,
        action: InputAction,
        enqueuedAtNanoseconds: UInt64,
        expectedBinding: SurfaceBindingKey? = nil,
        authorizationSequence: UInt64? = nil
    ) {
        self.intentID = UUID()
        self.context = InputContext(
            deviceID: session.deviceID,
            session: session,
            connectionEpoch: 0,
            authorizationSequence: authorizationSequence ?? 0,
            geometryID: geometryID,
            owner: owner,
            binding: expectedBinding
        )
        self.gestureID = gestureID
        self.sequence = sequence
        self.action = action
        self.enqueuedAtNanoseconds = enqueuedAtNanoseconds
        self.hasExplicitConnectionEpoch = false
        self.hasExplicitAuthorizationSequence = (authorizationSequence != nil)
        self.legacyOwnershipPin = LegacyIntentOwnershipPin()
    }

    @available(*, deprecated, message: "PR 3b 将移除；仅用于旧版无 InputContext 的兼容意图入口")
    internal func withResolvedLegacyContext(
        stateMachineInstanceID resolvedInstanceID: UUID,
        connectionEpoch resolvedEpoch: UInt64,
        authorizationSequence resolvedAuth: UInt64
    ) -> InputIntent {
        guard !hasExplicitConnectionEpoch || !hasExplicitAuthorizationSequence else {
            return self
        }
        return InputIntent(
            intentID: intentID,
            context: InputContext(
                deviceID: context.deviceID,
                stateMachineInstanceID: resolvedInstanceID,
                session: context.session,
                connectionEpoch: hasExplicitConnectionEpoch ? context.connectionEpoch : resolvedEpoch,
                authorizationSequence: hasExplicitAuthorizationSequence ? context.authorizationSequence : resolvedAuth,
                geometryID: context.geometryID,
                owner: context.owner,
                binding: context.binding
            ),
            gestureID: gestureID,
            sequence: sequence,
            action: action,
            enqueuedAtNanoseconds: enqueuedAtNanoseconds
        )
    }
}

/// 输入被拒绝的原因。
public enum InputRejectionReason: Error, Sendable, Equatable {
    case deviceMismatch(expected: UUID, actual: UUID)
    case staleSession(expected: UInt64, actual: UInt64)
    case staleConnectionEpoch(expected: UInt64, actual: UInt64)
    case viewOnlyBlocked(reason: String)
    case screenLocked(state: ScreenLockState)
    case unauthorizedOrRevoked(expected: UInt64, actual: UInt64?)
    case presentationPendingOrMismatch
    case videoNotReady
    case controlNotReady(reason: String)
    case geometryMismatch(expected: UInt64, actual: UInt64)
    case unknownGeometry
    case outOfBounds
    case bindingMissingOrExpired
    case capabilityUnavailable(capability: CapabilityName, reason: String)
    case ownerMismatch
    case gestureMismatch
    case transportDisconnected
    case queueDrained
    case duplicateIntent(intentID: UUID)
    case permitCapacityExceeded
    case permitTokenAlreadyConsumed(tokenID: UInt64)
    case permitTokenRevokedOrUnknown(tokenID: UInt64)

    public var userMessage: String {
        switch self {
        case .deviceMismatch:
            return "操作目标设备不匹配，已拦截"
        case .staleSession:
            return "会话已更新，已丢弃过期操作"
        case .staleConnectionEpoch:
            return "控制连接已重建，已丢弃旧连接操作"
        case .viewOnlyBlocked(let reason):
            return reason
        case .screenLocked(let state):
            return state.userMessage
        case .unauthorizedOrRevoked:
            return "当前设备输入授权已撤销，请重新选中后再操作"
        case .presentationPendingOrMismatch:
            return "画面尚未完成本窗有效呈现，已冻结输入"
        case .videoNotReady:
            return "画面尚未就绪或已中断，已暂停输入"
        case .controlNotReady(let reason):
            return reason
        case .geometryMismatch, .unknownGeometry:
            return "画面尺寸或方向已变化，已丢弃旧坐标操作"
        case .outOfBounds:
            return "点击位于有效画面外，已忽略"
        case .bindingMissingOrExpired:
            return "尚未确认画面与控制来自同一台设备，禁止发送输入"
        case .capabilityUnavailable(_, let reason):
            return reason
        case .ownerMismatch:
            return "当前控制权已转移，已拒绝旧操作者输入"
        case .gestureMismatch:
            return "手势会话已结束，已阻止跨会话操作"
        case .transportDisconnected:
            return "控制连接已断开，操作未发送"
        case .queueDrained:
            return "控制权变更，排队操作已清空"
        case .duplicateIntent:
            return "重复输入意图已被拦截"
        case .permitCapacityExceeded:
            return "当前许可纪元配额已满，请重新核对授权后再操作"
        case .permitTokenAlreadyConsumed:
            return "一次性许可令牌已消耗，禁止重复发送"
        case .permitTokenRevokedOrUnknown:
            return "许可令牌已随撤权或会话变更作废"
        }
    }
}

/// 输入分发结果。
public enum InputDispatchResult: Sendable, Equatable {
    case dispatched(sequence: UInt64)
    case coalesced(sequence: UInt64)
    case rejected(InputRejectionReason)
    case deliveryUnknown(sequence: UInt64, connectionID: UUID, reason: String)

    public var wasDispatched: Bool {
        if case .dispatched = self { return true }
        return false
    }

    public var isDeliveryUnknown: Bool {
        if case .deliveryUnknown = self { return true }
        return false
    }
}

/// 旧版输入许可快照类型（PR 2 保留作极薄兼容投影，PR 3b 彻底移除）。
@available(*, deprecated, message: "PR 3b 将移除；请改用 DevicePermitStateMachine 与 PermitStateSnapshot")
public struct InputPermit: Sendable, Equatable {
    public let session: SessionKey
    public let platform: DevicePlatform
    public let isViewOnly: Bool
    public let videoReady: Bool
    public let controlState: ControlState
    public let geometryID: UInt64
    public let sourceSize: PixelSize
    public let orientation: VideoOrientation
    public let activeCrop: NormalizedRect
    public let capabilities: Capabilities
    public let bindingRequired: Bool
    public let bindingProof: BindingProof?
    public let activeOwner: InputOwner?
    public let requiresExplicitAuthorization: Bool
    public let isInputAuthorized: Bool
    public let authorizationSequence: UInt64
    public let requiresPresentationEvidence: Bool
    public let expectedSurfaceBinding: SurfaceBindingKey?
    public let activePresentation: PresentationReceipt?

    public init(
        session: SessionKey,
        platform: DevicePlatform,
        isViewOnly: Bool,
        videoReady: Bool,
        controlState: ControlState,
        geometryID: UInt64,
        sourceSize: PixelSize,
        orientation: VideoOrientation,
        activeCrop: NormalizedRect,
        capabilities: Capabilities,
        bindingRequired: Bool,
        bindingProof: BindingProof?,
        activeOwner: InputOwner?,
        requiresExplicitAuthorization: Bool = false,
        isInputAuthorized: Bool = true,
        authorizationSequence: UInt64 = 1,
        requiresPresentationEvidence: Bool = false,
        expectedSurfaceBinding: SurfaceBindingKey? = nil,
        activePresentation: PresentationReceipt? = nil
    ) {
        self.session = session
        self.platform = platform
        self.isViewOnly = isViewOnly
        self.videoReady = videoReady
        self.controlState = controlState
        self.geometryID = geometryID
        self.sourceSize = sourceSize
        self.orientation = orientation
        self.activeCrop = activeCrop
        self.capabilities = capabilities
        self.bindingRequired = bindingRequired
        self.bindingProof = bindingProof
        self.activeOwner = activeOwner
        self.requiresExplicitAuthorization = requiresExplicitAuthorization
        self.isInputAuthorized = isInputAuthorized
        self.authorizationSequence = authorizationSequence
        self.requiresPresentationEvidence = requiresPresentationEvidence
        self.expectedSurfaceBinding = expectedSurfaceBinding
        self.activePresentation = activePresentation
    }
}

/// 退避重连状态。
public enum ReconnectStatus: Sendable, Equatable {
    case idle
    case scheduled(attempt: Int, delaySeconds: Double, reason: String)
    case manualRecoveryRequired(reason: String)
}

/// 面向 MainActor 界面的不可变会话快照（由 `DevicePermitStateMachine` 与 `SessionOrchestrationStore` 实时组合投影）。
public struct SessionSnapshot: Sendable, Equatable {
    public let record: DeviceRecord
    public let session: SessionKey
    public let connectionEpoch: UInt64
    public let activeConnectionID: UUID?
    public let isViewOnly: Bool
    public let isPermanentlyViewOnly: Bool
    public let screenLockState: ScreenLockState
    public let videoState: VideoState
    public let videoInputFrozen: Bool
    public let requiresFreshFrameForControl: Bool
    public let controlState: ControlState
    public let capabilities: Capabilities
    public let latestFrame: FrameSnapshot?
    public let bindingProof: BindingProof?
    public let bindingRequired: Bool
    public let qualityTier: QualityTier
    public let activeOwner: InputOwner?
    public let reconnectStatus: ReconnectStatus
    public let isOnline: Bool
    public let authorizationPolicy: InputAuthorizationPolicy
    public let authorizationState: InputAuthorizationState
    public let isInputAuthorized: Bool
    public let authorizationSequence: UInt64
    public let requiresPresentationEvidence: Bool
    public let expectedSurfaceBinding: SurfaceBindingKey?
    public let activePresentation: PresentationReceipt?
    public let timingMetrics: FrameTimingMetrics
    public let permitStateRevision: UInt64
    public let orchestrationRevision: UInt64

    public init(
        record: DeviceRecord,
        session: SessionKey,
        connectionEpoch: UInt64 = 0,
        activeConnectionID: UUID? = nil,
        isViewOnly: Bool,
        isPermanentlyViewOnly: Bool = false,
        screenLockState: ScreenLockState = .defaultUnknown,
        videoState: VideoState,
        videoInputFrozen: Bool = false,
        requiresFreshFrameForControl: Bool = false,
        controlState: ControlState,
        capabilities: Capabilities,
        latestFrame: FrameSnapshot?,
        bindingProof: BindingProof?,
        bindingRequired: Bool,
        qualityTier: QualityTier,
        activeOwner: InputOwner?,
        reconnectStatus: ReconnectStatus,
        isOnline: Bool,
        authorizationPolicy: InputAuthorizationPolicy = .explicitGrantRequired,
        authorizationState: InputAuthorizationState? = nil,
        isInputAuthorized: Bool = true,
        authorizationSequence: UInt64 = 1,
        requiresPresentationEvidence: Bool = false,
        expectedSurfaceBinding: SurfaceBindingKey? = nil,
        activePresentation: PresentationReceipt? = nil,
        timingMetrics: FrameTimingMetrics = FrameTimingMetrics(),
        permitStateRevision: UInt64 = 1,
        orchestrationRevision: UInt64 = 1
    ) {
        self.record = record
        self.session = session
        self.connectionEpoch = connectionEpoch
        self.activeConnectionID = activeConnectionID
        self.isViewOnly = isViewOnly
        self.isPermanentlyViewOnly = isPermanentlyViewOnly
        self.screenLockState = screenLockState
        self.videoState = videoState
        self.videoInputFrozen = videoInputFrozen
        self.requiresFreshFrameForControl = requiresFreshFrameForControl
        self.controlState = controlState
        self.capabilities = capabilities
        self.latestFrame = latestFrame
        self.bindingProof = bindingProof
        self.bindingRequired = bindingRequired
        self.qualityTier = qualityTier
        self.activeOwner = activeOwner
        self.reconnectStatus = reconnectStatus
        self.isOnline = isOnline
        self.authorizationPolicy = authorizationPolicy
        if let authorizationState {
            self.authorizationState = authorizationState
            self.isInputAuthorized = authorizationState.isAuthorized
            self.authorizationSequence = authorizationState.sequence
        } else {
            if isInputAuthorized, let activeOwner {
                self.authorizationState = .authorized(sequence: authorizationSequence, owner: activeOwner)
            } else {
                self.authorizationState = .revoked(sequence: authorizationSequence, reason: "未授权")
            }
            self.isInputAuthorized = isInputAuthorized
            self.authorizationSequence = authorizationSequence
        }
        self.requiresPresentationEvidence = requiresPresentationEvidence
        self.expectedSurfaceBinding = expectedSurfaceBinding
        self.activePresentation = activePresentation
        self.timingMetrics = timingMetrics
        self.permitStateRevision = permitStateRevision
        self.orchestrationRevision = orchestrationRevision
    }

    public var hasValidPresentationForCurrentSession: Bool {
        guard let receipt = activePresentation,
              let expected = expectedSurfaceBinding,
              let frame = latestFrame else {
            return false
        }
        return receipt.binding == expected &&
            receipt.session == session &&
            receipt.geometryID == frame.geometryID &&
            frame.geometryID != 0 &&
            receipt.hasValidDisplayPresentationTimestamp
    }

    /// 是否处于有效仅投屏（只读）状态：包括显式仅投屏、控制通道未就绪，或要求同机绑定但尚未核实有效证明。
    public var isEffectiveViewOnly: Bool {
        isViewOnly || !controlState.isReady || (bindingRequired && bindingProof == nil)
    }

    public var canAcceptTouchControl: Bool {
        guard !isViewOnly,
              screenLockState.allowsRegularInput,
              videoState.isReady,
              !videoInputFrozen,
              !requiresFreshFrameForControl,
              controlState.isReady,
              activeConnectionID != nil,
              capabilities.tap.isAvailable else {
            return false
        }
        if requiresPresentationEvidence {
            return hasValidPresentationForCurrentSession
        }
        return true
    }

    public var canCaptureScreenshot: Bool {
        videoState.isReady && capabilities.capture.isAvailable && latestFrame != nil
    }
}

/// 显示器分组与布局偏好。
public struct DisplayGroup: Sendable, Equatable, Identifiable {
    public static let mainDisplayID = "display.main"

    public let id: String
    public var name: String
    public var isMain: Bool
    public var deviceOrder: [UUID]

    public init(id: String, name: String, isMain: Bool, deviceOrder: [UUID] = []) {
        self.id = id
        self.name = name
        self.isMain = isMain
        self.deviceOrder = deviceOrder
    }
}

/// 单调时钟抽象，支持生产环境与确定性离线单测。
public protocol MonotonicClock: Sendable {
    func nowNanoseconds() -> UInt64
}

public struct SystemMonotonicClock: MonotonicClock {
    public init() {}

    public func nowNanoseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }
}

import os

/// 可手动推进的假时钟，用于超时、退避、重连、绑定过期与空闲档位切换测试。
public final class ManualClock: MonotonicClock, @unchecked Sendable {
    private let storage: OSAllocatedUnfairLock<UInt64>

    public init(initialNanoseconds: UInt64 = 1_000_000_000) {
        self.storage = OSAllocatedUnfairLock(initialState: initialNanoseconds)
    }

    public func nowNanoseconds() -> UInt64 {
        storage.withLock { $0 }
    }

    public func advance(nanoseconds delta: UInt64) {
        storage.withLock { $0 &+= delta }
    }

    public func advance(seconds: Double) {
        let nanos = UInt64(max(0, seconds) * 1_000_000_000.0)
        advance(nanoseconds: nanos)
    }

    public func set(nanoseconds value: UInt64) {
        storage.withLock { $0 = value }
    }
}
