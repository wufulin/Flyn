import CoreGraphics
import Foundation
import os

// MARK: - 离线运行模式与零副作用边界（FLYN-006 / FLYN-007）

/// 工作区运行模式：首轮离线演示默认 `.offlineDemo`，硬隔离真机发现、外部驱动、真机输入与真实账本回收。
public enum WorkspaceRuntimeMode: String, Sendable, Codable, Equatable {
    case offlineDemo
    case liveDevices
}

/// 真机与外部进程副作用审计计数器。离线演示模式下所有 `executed*` 计数必须恒为 0。
public struct RealDeviceSideEffectCounters: Sendable, Equatable {
    public var executedRealDeviceDiscoveryCalls: Int = 0
    public var executedExternalDriverLaunchCalls: Int = 0
    public var executedRealDeviceInputCalls: Int = 0
    public var executedRealOrphanRecoveryCalls: Int = 0
    public var executedRealLedgerTouchCalls: Int = 0

    public var blockedRealDeviceDiscoveryAttempts: Int = 0
    public var blockedExternalDriverLaunchAttempts: Int = 0
    public var blockedRealDeviceInputAttempts: Int = 0
    public var blockedRealOrphanRecoveryAttempts: Int = 0
    public var blockedRealLedgerTouchAttempts: Int = 0

    public init() {}

    public var totalExecutedSideEffects: Int {
        executedRealDeviceDiscoveryCalls
            + executedExternalDriverLaunchCalls
            + executedRealDeviceInputCalls
            + executedRealOrphanRecoveryCalls
            + executedRealLedgerTouchCalls
    }
}

public enum OfflineBoundaryError: Error, Sendable, Equatable {
    case blockedInOfflineDemoMode(operation: String)
}

/// 真机副作用边界网关协议：通过依赖注入保证离线模式绝不触发真机枚举、外部驱动或真实会话账本读写。
public protocol RealDeviceSideEffectGateway: Sendable {
    var runtimeMode: WorkspaceRuntimeMode { get }
    var counters: RealDeviceSideEffectCounters { get }
    func requestRealDeviceDiscovery() throws
    func requestExternalDriverLaunch(toolName: String) throws
    func requestRealDeviceInput(deviceFingerprint: String) throws
    func requestRealOrphanRecovery() throws
    func requestRealLedgerAccess(path: String) throws
}

/// 离线演示专用零副作用网关：拦截全部真机与外部驱动入口，确保真实执行计数恒为 0 且不触碰真实账本文件。
public final class OfflineZeroSideEffectGateway: RealDeviceSideEffectGateway, @unchecked Sendable {
    public let runtimeMode: WorkspaceRuntimeMode = .offlineDemo
    private let lock = OSAllocatedUnfairLock(initialState: RealDeviceSideEffectCounters())

    public init() {}

    public var counters: RealDeviceSideEffectCounters {
        lock.withLock { $0 }
    }

    public func requestRealDeviceDiscovery() throws {
        lock.withLock { $0.blockedRealDeviceDiscoveryAttempts += 1 }
        throw OfflineBoundaryError.blockedInOfflineDemoMode(operation: "realDeviceDiscovery")
    }

    public func requestExternalDriverLaunch(toolName: String) throws {
        lock.withLock { $0.blockedExternalDriverLaunchAttempts += 1 }
        throw OfflineBoundaryError.blockedInOfflineDemoMode(operation: "externalDriverLaunch(\(toolName))")
    }

    public func requestRealDeviceInput(deviceFingerprint: String) throws {
        lock.withLock { $0.blockedRealDeviceInputAttempts += 1 }
        throw OfflineBoundaryError.blockedInOfflineDemoMode(operation: "realDeviceInput")
    }

    public func requestRealOrphanRecovery() throws {
        lock.withLock { $0.blockedRealOrphanRecoveryAttempts += 1 }
        throw OfflineBoundaryError.blockedInOfflineDemoMode(operation: "realOrphanRecovery")
    }

    public func requestRealLedgerAccess(path: String) throws {
        lock.withLock { $0.blockedRealLedgerTouchAttempts += 1 }
        throw OfflineBoundaryError.blockedInOfflineDemoMode(operation: "realLedgerAccess")
    }
}

// MARK: - 双窗口标识、快捷键与焦点优先级（FLYN-004）

public enum WorkspaceWindowID: String, Sendable, CaseIterable, Codable, Hashable {
    case main = "window.main"
    case secondary = "window.secondary"

    public var displayGroupID: String {
        switch self {
        case .main: return DisplayGroup.mainDisplayID
        case .secondary: return WorkspaceWindowID.secondaryDisplayID
        }
    }

    public static let secondaryDisplayID = "display.secondary"
}

/// 单个窗口独立的浏览/布局/缩放状态（主副窗各自独立，互不覆盖）。
public struct WindowViewportState: Sendable, Equatable {
    public let windowID: WorkspaceWindowID
    public var isOpen: Bool
    public var layoutMode: WorkspaceLayoutMode
    public var soloDeviceID: UUID?
    public var browsedDeviceID: UUID?
    public var zoomScale: Double

    public init(
        windowID: WorkspaceWindowID,
        isOpen: Bool = true,
        layoutMode: WorkspaceLayoutMode = .tile,
        soloDeviceID: UUID? = nil,
        browsedDeviceID: UUID? = nil,
        zoomScale: Double = 1.0
    ) {
        self.windowID = windowID
        self.isOpen = isOpen
        self.layoutMode = layoutMode
        self.soloDeviceID = soloDeviceID
        self.browsedDeviceID = browsedDeviceID
        self.zoomScale = zoomScale
    }

    public var isSoloMode: Bool {
        soloDeviceID != nil
    }
}

/// 快捷键触发前的焦点上下文：确保焦点按钮、文本输入框与弹层优先于工作区单键快捷键。
public struct ShortcutFocusState: Sendable, Equatable {
    public let isTextInputFocused: Bool
    public let isButtonOrControlFocused: Bool
    public let isModalOrPopoverPresented: Bool

    public static let canvas = ShortcutFocusState(
        isTextInputFocused: false,
        isButtonOrControlFocused: false,
        isModalOrPopoverPresented: false
    )

    public init(
        isTextInputFocused: Bool = false,
        isButtonOrControlFocused: Bool = false,
        isModalOrPopoverPresented: Bool = false
    ) {
        self.isTextInputFocused = isTextInputFocused
        self.isButtonOrControlFocused = isButtonOrControlFocused
        self.isModalOrPopoverPresented = isModalOrPopoverPresented
    }
}

public enum WorkspaceShortcutAction: String, Sendable, Equatable {
    case layoutTile
    case layoutFocus
    case layoutOverview
    case toggleSolo
    case escapeRestore
    case selectPrevious
    case selectNext
    case zoomIn
    case zoomOut
    case zoomReset
    case toggleConsole
    case togglePrecision
}

public enum ShortcutDispatchOutcome: Sendable, Equatable {
    case handled(windowID: WorkspaceWindowID)
    case ignoredForFocusedControl
    case ignoredWindowClosed
}

// MARK: - 确定性三档尺寸与零位移布局度量（FLYN-004 / Muse）

public struct TileLayoutFrame: Sendable, Equatable {
    public let deviceID: UUID
    public let tileRect: CGRect
    public let videoRect: CGRect
    public let captionRect: CGRect
}

public struct WindowLayoutGeometry: Sendable, Equatable {
    public let windowSize: CGSize
    public let stageRect: CGRect
    public let consoleRect: CGRect?
    public let tiles: [TileLayoutFrame]
}

/// 纯几何布局计算器：用于校验主窗 960×620 / 1280×800 / 1440×900 与副窗 720×540
/// 无裁切、无重叠，且名称区显隐对视频画面位置位移严格为 0 pt。
public enum WorkspaceLayoutMetrics {
    public static let mainMinimumSize = CGSize(width: 960, height: 620)
    public static let mainStandardSize = CGSize(width: 1280, height: 800)
    public static let mainLargeSize = CGSize(width: 1440, height: 900)
    public static let secondaryMinimumSize = CGSize(width: 720, height: 540)

    public static let captionSlotHeight: CGFloat = 28
    public static let captionSpacing: CGFloat = 8
    public static let consoleWidth: CGFloat = 268
    public static let stagePaddingHorizontal: CGFloat = 24
    public static let stagePaddingVertical: CGFloat = 22
    public static let stageConsoleGap: CGFloat = 20
    public static let tileSpacing: CGFloat = 20

    public static func computeLayout(
        windowSize: CGSize,
        showsConsole: Bool,
        isConsoleCollapsed: Bool,
        devices: [(id: UUID, displayAspectRatio: Double)],
        captionsVisible: Bool
    ) -> WindowLayoutGeometry {
        _ = captionsVisible // 名称区始终占据固定高度槽位，显隐仅改透明度，视频矩形位移恒为 0 pt。

        let outerWidth = max(0, windowSize.width - stagePaddingHorizontal * 2)
        let outerHeight = max(0, windowSize.height - stagePaddingVertical * 2)

        let consoleRect: CGRect?
        let stageWidth: CGFloat
        if showsConsole && !isConsoleCollapsed {
            let cWidth = min(consoleWidth, outerWidth * 0.34)
            stageWidth = max(0, outerWidth - cWidth - stageConsoleGap)
            consoleRect = CGRect(
                x: stagePaddingHorizontal + stageWidth + stageConsoleGap,
                y: stagePaddingVertical,
                width: cWidth,
                height: outerHeight
            )
        } else {
            stageWidth = outerWidth
            consoleRect = nil
        }

        let stageRect = CGRect(
            x: stagePaddingHorizontal,
            y: stagePaddingVertical,
            width: stageWidth,
            height: outerHeight
        )

        guard !devices.isEmpty, stageRect.width > 0, stageRect.height > 0 else {
            return WindowLayoutGeometry(windowSize: windowSize, stageRect: stageRect, consoleRect: consoleRect, tiles: [])
        }

        let count = CGFloat(devices.count)
        let totalGap = tileSpacing * max(0, count - 1)
        let slotWidth = max(0, (stageRect.width - totalGap) / count)
        let maxVideoHeight = max(0, stageRect.height - captionSlotHeight - captionSpacing)

        var frames: [TileLayoutFrame] = []
        for (index, item) in devices.enumerated() {
            let aspect = CGFloat(max(0.25, min(4.0, item.displayAspectRatio)))
            let slotX = stageRect.minX + CGFloat(index) * (slotWidth + tileSpacing)

            let videoW: CGFloat
            let videoH: CGFloat
            if slotWidth / max(1, maxVideoHeight) > aspect {
                videoH = maxVideoHeight
                videoW = videoH * aspect
            } else {
                videoW = slotWidth
                videoH = videoW / aspect
            }

            let totalTileHeight = videoH + captionSpacing + captionSlotHeight
            let tileTop = stageRect.minY + (stageRect.height - totalTileHeight) * 0.5
            let videoX = slotX + (slotWidth - videoW) * 0.5
            let videoRect = CGRect(x: videoX, y: tileTop, width: videoW, height: videoH)
            let captionRect = CGRect(
                x: slotX,
                y: videoRect.maxY + captionSpacing,
                width: slotWidth,
                height: captionSlotHeight
            )
            let tileRect = CGRect(
                x: slotX,
                y: tileTop,
                width: slotWidth,
                height: totalTileHeight
            )
            frames.append(
                TileLayoutFrame(
                    deviceID: item.id,
                    tileRect: tileRect,
                    videoRect: videoRect,
                    captionRect: captionRect
                )
            )
        }

        return WindowLayoutGeometry(
            windowSize: windowSize,
            stageRect: stageRect,
            consoleRect: consoleRect,
            tiles: frames
        )
    }
}

// MARK: - 离线演示设备模型与核心双窗口工作区控制器

public enum DemoDeviceRole: String, Sendable, CaseIterable, Codable {
    case deviceA
    case deviceB
    case deviceC
}

/// 离线演示单台设备的确定性实体，持有独立的 Session、回放收包端（真实断言源）与元数据。
public struct OfflineDemoDevice: Sendable, Identifiable {
    public let id: UUID
    public let role: DemoDeviceRole
    public let watermarkID: String
    public let displayName: String
    public let subtitle: String
    public let platform: DevicePlatform
    public let nativeSize: PixelSize
    public let isPermanentlyViewOnly: Bool
    public let session: DeviceSession
    public let transport: ReplayInputTransport
    public var orientation: VideoOrientation
    public var displayGroupID: String
    public var isSimulatedDisconnected: Bool
    public var nextFrameID: UInt64

    public init(
        id: UUID,
        role: DemoDeviceRole,
        watermarkID: String,
        displayName: String,
        subtitle: String,
        platform: DevicePlatform,
        nativeSize: PixelSize,
        isPermanentlyViewOnly: Bool,
        session: DeviceSession,
        transport: ReplayInputTransport,
        orientation: VideoOrientation = .portrait0,
        displayGroupID: String,
        isSimulatedDisconnected: Bool = false,
        nextFrameID: UInt64 = 1
    ) {
        self.id = id
        self.role = role
        self.watermarkID = watermarkID
        self.displayName = displayName
        self.subtitle = subtitle
        self.platform = platform
        self.nativeSize = nativeSize
        self.isPermanentlyViewOnly = isPermanentlyViewOnly
        self.session = session
        self.transport = transport
        self.orientation = orientation
        self.displayGroupID = displayGroupID
        self.isSimulatedDisconnected = isSimulatedDisconnected
        self.nextFrameID = nextFrameID
    }

    /// 真实回放收包端记录的有效输入计数（不依赖界面计数推断）。
    public var receivedTapCount: Int {
        transport.receivedCommands.filter {
            if case .tap = $0.action { return true }
            return false
        }.count
    }

    public var totalReceivedCommandCount: Int {
        transport.receivedCommands.count
    }
}

/// 指针事件序列的处理结果（便于离屏回归精确断言每次按下、拖动与抬起）。
public enum PointerEventOutcome: Sendable, Equatable {
    case ignoredLetterbox
    case overviewNavigated(UUID)
    case blockedViewOnly(UUID)
    case blockedNotReady(UUID, reason: String)
    case selectedOnly(UUID, authorizationSequence: UInt64)
    case armedForInput(UUID, authorizationSequence: UInt64)
    case dispatched(UUID, InputDispatchResult)
    case rejected(UUID, InputRejectionReason)
    case noActivePress
}

/// 双窗口三路离线演示的唯一权威状态机（FLYN-003 / FLYN-004 / FLYN-005 / FLYN-006）。
///
/// 主线程（MainActor）直接驱动 SwiftUI/AppKit 窗口，也完全支持在 `swift test` 中离屏确定性回归。
@MainActor
public final class OfflineWorkspaceController {
    private enum ActivePressMode {
        case ignoredLetterbox
        case overviewNavigate(deviceID: UUID)
        case blockedViewOnly(deviceID: UUID)
        case blockedNotReady(deviceID: UUID, reason: String)
        case selectionOnly(deviceID: UUID)
        case armed(ArmedPress)
    }

    private struct ArmedPress {
        let deviceID: UUID
        let windowID: WorkspaceWindowID
        let binding: SurfaceBindingKey
        let session: SessionKey
        let geometryID: UInt64
        let owner: InputOwner
        let authorizationSequence: UInt64
        let downPoint: CGPoint
        let downViewport: SurfaceViewport
        var activeDragGestureID: UUID?
    }

    public let runtimeMode: WorkspaceRuntimeMode
    public let sideEffectGateway: any RealDeviceSideEffectGateway
    public let registry: DeviceRegistry
    public let inputRouter: InputRouter
    public let timeline: EventTimeline
    public let clock: any MonotonicClock

    public private(set) var devices: [OfflineDemoDevice]
    public private(set) var windows: [WorkspaceWindowID: WindowViewportState]
    public private(set) var activeWindowID: WorkspaceWindowID = .main
    public private(set) var isApplicationActive: Bool = true
    public private(set) var globalInputTargetID: UUID? = nil
    public private(set) var isConsoleCollapsed: Bool = false
    public var isPrecisionPinned: Bool = false
    public var isOptionPressed: Bool = false
    public var isShiftPressed: Bool = false
    public var activeInspection: PrecisionInspection? = nil
    public private(set) var lastStatusMessage: String? = nil

    private var surfaceBindingsByDevice: [UUID: SurfaceBindingKey] = [:]
    private var activePress: ActivePressMode? = nil
    private let dragThresholdPoints: CGFloat = 6.0

    public var isPrecisionActive: Bool {
        isPrecisionPinned || isOptionPressed
    }

    public var deviceA: OfflineDemoDevice { devices.first { $0.role == .deviceA }! }
    public var deviceB: OfflineDemoDevice { devices.first { $0.role == .deviceB }! }
    public var deviceC: OfflineDemoDevice { devices.first { $0.role == .deviceC }! }

    public var globalInputTargetDevice: OfflineDemoDevice? {
        guard let id = globalInputTargetID else { return nil }
        return devices.first { $0.id == id }
    }

    public var globalInputSummaryText: String {
        guard let target = globalInputTargetDevice else {
            return "输入目标：未选中"
        }
        return "输入目标：\(target.displayName)（可控 · 代次 #\(target.session.currentSnapshot.session.generation)）"
    }

    public init(
        runtimeMode: WorkspaceRuntimeMode = .offlineDemo,
        sideEffectGateway: any RealDeviceSideEffectGateway = OfflineZeroSideEffectGateway(),
        clock: any MonotonicClock = SystemMonotonicClock(),
        timeline: EventTimeline? = nil
    ) {
        self.runtimeMode = runtimeMode
        self.sideEffectGateway = sideEffectGateway
        self.clock = clock
        self.timeline = timeline ?? EventTimeline(clock: clock)
        self.registry = DeviceRegistry(mainDisplayName: "主窗口")
        self.inputRouter = InputRouter(clock: clock)

        let specs: [(role: DemoDeviceRole, watermark: String, name: String, subtitle: String, platform: DevicePlatform, size: PixelSize, viewOnly: Bool, display: String)] = [
            (.deviceA, "WM-A", "演示 A · iPhone 15 Pro", "可控回放 · 独立标靶 A", .iOS, PixelSize(width: 590, height: 1278), false, DisplayGroup.mainDisplayID),
            (.deviceB, "WM-B", "演示 B · Pixel 9 Pro", "可控回放 · 独立标靶 B", .android, PixelSize(width: 640, height: 1428), false, DisplayGroup.mainDisplayID),
            (.deviceC, "WM-C", "演示 C · 仅投屏样机", "常驻仅投屏 · 禁止控制", .iOS, PixelSize(width: 540, height: 960), true, WorkspaceWindowID.secondaryDisplayID)
        ]

        var created: [OfflineDemoDevice] = []
        for spec in specs {
            let record = DeviceRecord(
                platform: spec.platform,
                verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "OFFLINE-\(spec.watermark)"),
                displayName: spec.name,
                transport: spec.viewOnly ? .airPlay : .replay,
                displayGroupID: spec.display
            )
            let transport = ReplayInputTransport(connected: true, clock: clock)
            let session = DeviceSession(
                record: record,
                isViewOnly: spec.viewOnly,
                isPermanentlyViewOnly: spec.viewOnly,
                bindingRequired: false,
                initialCapabilities: spec.viewOnly ? .viewOnly() : .fullReplay,
                initialTier: .preview,
                activeOwner: .localUser,
                requiresExplicitAuthorization: true,
                requiresPresentationEvidence: true,
                clock: clock,
                transport: transport
            )
            inputRouter.register(session: session)
            created.append(
                OfflineDemoDevice(
                    id: record.id,
                    role: spec.role,
                    watermarkID: spec.watermark,
                    displayName: spec.name,
                    subtitle: spec.subtitle,
                    platform: spec.platform,
                    nativeSize: spec.size,
                    isPermanentlyViewOnly: spec.viewOnly,
                    session: session,
                    transport: transport,
                    orientation: .portrait0,
                    displayGroupID: spec.display
                )
            )
        }

        self.devices = created
        self.windows = [
            .main: WindowViewportState(windowID: .main, isOpen: true, layoutMode: .tile, soloDeviceID: nil, browsedDeviceID: created[0].id, zoomScale: 1.0),
            .secondary: WindowViewportState(windowID: .secondary, isOpen: true, layoutMode: .tile, soloDeviceID: nil, browsedDeviceID: created[2].id, zoomScale: 1.0)
        ]
        // FLYN-004：起始全局输入目标必须为空，绝不自动选定或授权任何设备。
        self.globalInputTargetID = nil
        self.inputRouter.selectDevice(nil)
    }

    /// 异步初始化注册表与首帧元数据（仅写入生成时间，不伪造 presentedAt）。
    public func bootstrapSessions(produceInitialMetadata: Bool = true) async {
        await registry.upsertDisplay(id: WorkspaceWindowID.secondaryDisplayID, name: "副窗口", isMain: false)
        for index in devices.indices {
            let dev = devices[index]
            await registry.insert(dev.session.currentSnapshot.record)
            if produceInitialMetadata {
                let key = await dev.session.currentSessionKey()
                let fid = devices[index].nextFrameID
                devices[index].nextFrameID &+= 1
                _ = await dev.session.acceptFrameMetadata(
                    session: key,
                    frameID: fid,
                    sourceSize: dev.nativeSize,
                    orientation: dev.orientation
                )
            }
            if !dev.isPermanentlyViewOnly {
                await dev.session.updateControl(state: .ready, capabilities: .fullReplay)
            }
        }
        timeline.record(
            category: "OfflineWorkspace",
            level: .info,
            message: "离线演示工作区已初始化（主窗 A/B，副窗 C 仅投屏，全局输入目标为空）"
        )
    }

    public func device(withID id: UUID) -> OfflineDemoDevice? {
        devices.first { $0.id == id }
    }

    public func devices(in windowID: WorkspaceWindowID) -> [OfflineDemoDevice] {
        let displayID = windowID.displayGroupID
        return devices.filter { $0.displayGroupID == displayID }
    }

    public func windowState(for windowID: WorkspaceWindowID) -> WindowViewportState {
        windows[windowID] ?? WindowViewportState(windowID: windowID)
    }

    public func currentSurfaceBinding(for deviceID: UUID) -> SurfaceBindingKey? {
        surfaceBindingsByDevice[deviceID]
    }

    // MARK: - 画布绑定与真实呈现回执（FLYN-005）

    /// 绑定或重绑设备到具体窗口画布：清空旧呈现凭据、取消进行中手势并丢弃当前按压。
    public func bindSurface(
        windowID: WorkspaceWindowID,
        surfaceID: UUID,
        bindingGeneration: UInt64,
        deviceID: UUID
    ) async -> SurfaceBindingKey {
        let key = SurfaceBindingKey(
            windowID: windowID.rawValue,
            surfaceID: surfaceID,
            bindingGeneration: bindingGeneration,
            deviceID: deviceID
        )
        surfaceBindingsByDevice[deviceID] = key
        invalidateActivePressIfMatches(deviceID: deviceID)
        if let dev = device(withID: deviceID) {
            await dev.session.bindSurface(key)
            // 若当前全局输入目标发生重绑，需在新帧实际呈现后重新选定或等待有效呈现。
            if globalInputTargetID == deviceID {
                await revokeGlobalInputTarget(reason: "画布重绑，清空呈现凭据并撤销输入授权", endActiveGestureIfTrusted: true)
            }
        }
        return key
    }

    /// 接收真实绘制/上屏回调产生的呈现回执，严格核验本窗本画布本次绑定与单调帧序。
    @discardableResult
    public func receivePresentationReceipt(_ receipt: PresentationReceipt) async -> Bool {
        guard let dev = device(withID: receipt.binding.deviceID) else {
            return false
        }
        return await dev.session.recordPresentation(receipt)
    }

    /// 推送一帧新元数据（模拟后台帧生产，仅记录生成时间，严禁伪造 presentedAt）。
    @discardableResult
    public func ingestGeneratedFrame(
        for deviceID: UUID,
        orientation: VideoOrientation? = nil,
        sourceSize: PixelSize? = nil,
        activeCrop: NormalizedRect = .full,
        generatedAtNanoseconds: UInt64? = nil
    ) async -> FrameSnapshot? {
        guard let idx = devices.firstIndex(where: { $0.id == deviceID }) else { return nil }
        guard !devices[idx].isSimulatedDisconnected else { return nil }
        let dev = devices[idx]
        let key = await dev.session.currentSessionKey()
        let fid = devices[idx].nextFrameID
        devices[idx].nextFrameID &+= 1
        let targetOrientation = orientation ?? dev.orientation
        let targetSize = sourceSize ?? dev.nativeSize
        devices[idx].orientation = targetOrientation
        return await dev.session.acceptFrameMetadata(
            session: key,
            frameID: fid,
            sourceSize: targetSize,
            orientation: targetOrientation,
            activeCrop: activeCrop,
            receivedAtNanoseconds: generatedAtNanoseconds ?? clock.nowNanoseconds()
        )
    }

    // MARK: - 撤权、焦点与窗口生命周期（FLYN-004 / FLYN-005）

    /// 同步立即撤销当前全局输入目标授权（用于切副窗、点 C、进总览、应用失焦、掉线等场景）。
    public func revokeGlobalInputTargetSynchronously(
        reason: String,
        endActiveGestureIfTrusted: Bool = true
    ) {
        activePress = nil
        if let targetID = globalInputTargetID, let dev = device(withID: targetID) {
            inputRouter.cancelActiveGesture(forDevice: targetID, channelTrusted: endActiveGestureIfTrusted)
            let newAuthSeq = dev.session.revokeAuthorizationSynchronously(endActiveGestureIfTrusted: endActiveGestureIfTrusted)
            timeline.record(
                deviceID: targetID,
                sessionGeneration: dev.session.currentSnapshot.session.generation,
                category: "InputAuth",
                level: .info,
                message: "已撤权（\(reason)），授权水位推进至 #\(newAuthSeq)"
            )
        }
        globalInputTargetID = nil
        inputRouter.selectDevice(nil)
        activeInspection = nil
    }

    public func revokeGlobalInputTarget(
        reason: String,
        endActiveGestureIfTrusted: Bool = true
    ) async {
        activePress = nil
        if let targetID = globalInputTargetID, let dev = device(withID: targetID) {
            inputRouter.cancelActiveGesture(forDevice: targetID, channelTrusted: endActiveGestureIfTrusted)
            let newAuthSeq = await dev.session.revokeInputAuthorization(endActiveGestureIfTrusted: endActiveGestureIfTrusted)
            timeline.record(
                deviceID: targetID,
                sessionGeneration: dev.session.currentSnapshot.session.generation,
                category: "InputAuth",
                level: .info,
                message: "已撤权（\(reason)），授权水位推进至 #\(newAuthSeq)"
            )
        }
        globalInputTargetID = nil
        inputRouter.selectDevice(nil)
        activeInspection = nil
    }

    /// 窗口激活切换：切到副窗立即取消手势并撤权；回到主窗不自动恢复先前输入权。
    public func activateWindow(_ windowID: WorkspaceWindowID) async {
        let previous = activeWindowID
        activeWindowID = windowID
        if windowID == .secondary {
            await revokeGlobalInputTarget(reason: "切换至副窗口（仅投屏工作区）", endActiveGestureIfTrusted: true)
        } else if previous != windowID {
            // 回到主窗：绝不自动恢复先前输入目标，仅取消可能残留的按压。
            activePress = nil
        }
    }

    /// 应用失焦或重获焦点：失焦立即取消手势并撤权，重获焦点不自动恢复。
    public func setApplicationActive(_ active: Bool) async {
        isApplicationActive = active
        if !active {
            await revokeGlobalInputTarget(reason: "应用失焦", endActiveGestureIfTrusted: true)
        }
    }

    /// 关闭副窗口：将 C 保持仅投屏只读迁至主窗口末尾，A/B 会话代次与计数绝不重置。
    public func closeSecondaryWindow() async {
        var secondaryState = windowState(for: .secondary)
        guard secondaryState.isOpen else { return }
        secondaryState.isOpen = false
        secondaryState.soloDeviceID = nil
        windows[.secondary] = secondaryState

        if activeWindowID == .secondary {
            await revokeGlobalInputTarget(reason: "关闭副窗口", endActiveGestureIfTrusted: true)
            activeWindowID = .main
        }

        if let cIndex = devices.firstIndex(where: { $0.role == .deviceC }) {
            var cDevice = devices.remove(at: cIndex)
            cDevice.displayGroupID = DisplayGroup.mainDisplayID
            // 放在主窗口设备列表末尾。
            devices.append(cDevice)
            await registry.assign(deviceID: cDevice.id, toDisplay: DisplayGroup.mainDisplayID)
            await cDevice.session.setDisplayGroup(DisplayGroup.mainDisplayID)
            await cDevice.session.clearPresentationCredential(cancelGesture: true)
            surfaceBindingsByDevice.removeValue(forKey: cDevice.id)

            timeline.record(
                deviceID: cDevice.id,
                sessionGeneration: cDevice.session.currentSnapshot.session.generation,
                category: "WindowLifecycle",
                level: .info,
                message: "副窗口已关闭，设备 C 保持仅投屏迁回主窗口末尾（A/B 状态与计数未重置）"
            )
            lastStatusMessage = "副窗口已关闭：演示 C 已保持仅投屏移回主窗口末尾"
        }
    }

    /// 重新打开副窗口：显式将同一台设备 C 移回副窗口（仍保持仅投屏），A/B 会话与计数绝不重置。
    public func reopenSecondaryWindow() async {
        var secondaryState = windowState(for: .secondary)
        secondaryState.isOpen = true
        secondaryState.soloDeviceID = nil

        if let cIndex = devices.firstIndex(where: { $0.role == .deviceC }) {
            devices[cIndex].displayGroupID = WorkspaceWindowID.secondaryDisplayID
            let cDevice = devices[cIndex]
            secondaryState.browsedDeviceID = cDevice.id
            await registry.upsertDisplay(id: WorkspaceWindowID.secondaryDisplayID, name: "副窗口", isMain: false)
            await registry.assign(deviceID: cDevice.id, toDisplay: WorkspaceWindowID.secondaryDisplayID)
            await cDevice.session.setDisplayGroup(WorkspaceWindowID.secondaryDisplayID)
            await cDevice.session.clearPresentationCredential(cancelGesture: true)
            surfaceBindingsByDevice.removeValue(forKey: cDevice.id)

            if var mainState = windows[.main], mainState.soloDeviceID == cDevice.id {
                mainState.soloDeviceID = nil
                windows[.main] = mainState
            }

            timeline.record(
                deviceID: cDevice.id,
                sessionGeneration: cDevice.session.currentSnapshot.session.generation,
                category: "WindowLifecycle",
                level: .info,
                message: "副窗口已重开，同一设备 C 已移回副窗口并保持仅投屏（A/B 状态与计数未重置）"
            )
            lastStatusMessage = "副窗口已重开：演示 C 已移回副窗口（仅投屏）"
        }

        windows[.secondary] = secondaryState
    }

    // MARK: - 布局切换、缩放与快捷键（限活动窗 + 焦点优先）

    public func setLayoutMode(_ mode: WorkspaceLayoutMode, in windowID: WorkspaceWindowID) async {
        var state = windowState(for: windowID)
        state.layoutMode = mode
        state.soloDeviceID = nil
        windows[windowID] = state
        if mode == .overview {
            // 进入总览立即取消手势并撤销全局输入权。
            if windowID == .main || globalInputTargetDevice?.displayGroupID == windowID.displayGroupID {
                await revokeGlobalInputTarget(reason: "进入总览模式（全程只导航）", endActiveGestureIfTrusted: true)
            }
        }
    }

    public func toggleSolo(in windowID: WorkspaceWindowID, deviceID explicitDeviceID: UUID? = nil) async {
        var state = windowState(for: windowID)
        let windowDevices = devices(in: windowID)
        guard !windowDevices.isEmpty else { return }

        if state.soloDeviceID != nil && (explicitDeviceID == nil || explicitDeviceID == state.soloDeviceID) {
            state.soloDeviceID = nil
            windows[windowID] = state
            return
        }

        let targetID: UUID?
        if let explicitDeviceID, windowDevices.contains(where: { $0.id == explicitDeviceID }) {
            targetID = explicitDeviceID
        } else if let globalID = globalInputTargetID, windowDevices.contains(where: { $0.id == globalID }) {
            targetID = globalID
        } else if let browsed = state.browsedDeviceID, windowDevices.contains(where: { $0.id == browsed }) {
            targetID = browsed
        } else {
            targetID = windowDevices.first?.id
        }

        guard let targetID else { return }
        if state.layoutMode == .overview {
            state.layoutMode = .tile
        }
        state.soloDeviceID = targetID
        state.browsedDeviceID = targetID
        windows[windowID] = state
    }

    public func escapeRestore(in windowID: WorkspaceWindowID) {
        var state = windowState(for: windowID)
        if state.soloDeviceID != nil {
            state.soloDeviceID = nil
            windows[windowID] = state
        } else if state.layoutMode == .overview {
            state.layoutMode = .tile
            windows[windowID] = state
        } else if isPrecisionPinned {
            isPrecisionPinned = false
            activeInspection = nil
        } else if abs(state.zoomScale - 1.0) > 0.01 {
            state.zoomScale = 1.0
            windows[windowID] = state
        }
    }

    public func adjustZoom(delta: Double, in windowID: WorkspaceWindowID) {
        var state = windowState(for: windowID)
        state.zoomScale = min(3.0, max(0.5, state.zoomScale + delta))
        windows[windowID] = state
    }

    public func resetZoom(in windowID: WorkspaceWindowID) {
        var state = windowState(for: windowID)
        state.zoomScale = 1.0
        windows[windowID] = state
    }

    /// 显式切换输入/浏览目标（例如控制台点击列表项或键盘左右键）。
    public func selectDeviceExplicitly(_ deviceID: UUID?, in windowID: WorkspaceWindowID) async {
        guard let deviceID, let dev = device(withID: deviceID) else {
            await revokeGlobalInputTarget(reason: "清空目标选中", endActiveGestureIfTrusted: true)
            return
        }

        var win = windowState(for: windowID)
        win.browsedDeviceID = deviceID
        windows[windowID] = win

        // 总览模式、仅投屏设备或副窗口内绝不授予全局输入权。
        if win.layoutMode == .overview || dev.isPermanentlyViewOnly || dev.session.currentSnapshot.isViewOnly || windowID == .secondary {
            await revokeGlobalInputTarget(reason: "浏览非可控目标或处于总览模式", endActiveGestureIfTrusted: true)
            if dev.isPermanentlyViewOnly || dev.session.currentSnapshot.isViewOnly {
                lastStatusMessage = "仅投屏模式已阻断输入"
            }
            return
        }

        if globalInputTargetID == deviceID && dev.session.currentSnapshot.isInputAuthorized {
            return
        }

        await revokeGlobalInputTarget(reason: "切换全局输入目标", endActiveGestureIfTrusted: true)

        guard isApplicationActive,
              !dev.isSimulatedDisconnected,
              dev.session.currentSnapshot.canAcceptTouchControl else {
            lastStatusMessage = "目标设备尚未完成有效呈现或控制未就绪，暂未授予输入权"
            return
        }

        if let authSeq = await dev.session.grantInputAuthorization(owner: .localUser) {
            globalInputTargetID = deviceID
            inputRouter.selectDevice(deviceID)
            timeline.record(
                deviceID: deviceID,
                sessionGeneration: dev.session.currentSnapshot.session.generation,
                category: "InputAuth",
                level: .info,
                message: "已选定全局输入目标（授权 #\(authSeq)）"
            )
        }
    }

    /// 活动窗口作用域快捷键路由（焦点按钮、文本输入及弹层优先）。
    @discardableResult
    public func handleShortcut(
        _ action: WorkspaceShortcutAction,
        focus: ShortcutFocusState = .canvas,
        in explicitWindowID: WorkspaceWindowID? = nil
    ) async -> ShortcutDispatchOutcome {
        if focus.isTextInputFocused || focus.isModalOrPopoverPresented {
            return .ignoredForFocusedControl
        }
        if focus.isButtonOrControlFocused {
            switch action {
            case .toggleSolo, .selectPrevious, .selectNext:
                return .ignoredForFocusedControl
            default:
                break
            }
        }

        let targetWindow = explicitWindowID ?? activeWindowID
        let winState = windowState(for: targetWindow)
        guard winState.isOpen else {
            return .ignoredWindowClosed
        }

        switch action {
        case .layoutTile:
            await setLayoutMode(.tile, in: targetWindow)
        case .layoutFocus:
            await setLayoutMode(.focus, in: targetWindow)
        case .layoutOverview:
            await setLayoutMode(.overview, in: targetWindow)
        case .toggleSolo:
            await toggleSolo(in: targetWindow)
        case .escapeRestore:
            escapeRestore(in: targetWindow)
        case .selectPrevious:
            await stepDeviceSelection(step: -1, in: targetWindow)
        case .selectNext:
            await stepDeviceSelection(step: 1, in: targetWindow)
        case .zoomIn:
            adjustZoom(delta: 0.25, in: targetWindow)
        case .zoomOut:
            adjustZoom(delta: -0.25, in: targetWindow)
        case .zoomReset:
            resetZoom(in: targetWindow)
        case .toggleConsole:
            isConsoleCollapsed.toggle()
        case .togglePrecision:
            isPrecisionPinned.toggle()
            if !isPrecisionActive {
                activeInspection = nil
            }
        }
        return .handled(windowID: targetWindow)
    }

    private func stepDeviceSelection(step: Int, in windowID: WorkspaceWindowID) async {
        let list = devices(in: windowID)
        guard !list.isEmpty else { return }
        let currentID = globalInputTargetID.flatMap { id in list.contains(where: { $0.id == id }) ? id : nil }
            ?? windowState(for: windowID).browsedDeviceID
        let nextID: UUID
        if let currentID, let idx = list.firstIndex(where: { $0.id == currentID }) {
            nextID = list[(idx + step + list.count) % list.count].id
        } else {
            nextID = list[0].id
        }
        await selectDeviceExplicitly(nextID, in: windowID)
    }

    // MARK: - 完整指针事件序列（pointerDown / pointerDragged / pointerUp）

    /// 按下指针：
    /// 1. 黑边留白：不选不发；
    /// 2. 总览模式：只导航不发；
    /// 3. 仅投屏（C）：撤权、只浏览不发；
    /// 4. 未就绪或缺少本窗本画布本次绑定真实呈现：不选不发，按住跨过首帧再抬起仍为 0；
    /// 5. 未选中的就绪可控设备：首击只选中（含同一连击、拖动抬起均无发）；
    /// 6. 已选中的就绪可控设备：在按下时固定目标、绑定、代次、几何、操作者及授权序号。
    @discardableResult
    public func pointerDown(
        in windowID: WorkspaceWindowID,
        surfaceID: UUID,
        deviceID: UUID,
        viewPoint: CGPoint,
        viewport: SurfaceViewport,
        clickCount: Int = 1,
        owner: InputOwner = .localUser
    ) async -> PointerEventOutcome {
        _ = clickCount
        guard let dev = device(withID: deviceID) else {
            activePress = nil
            return .rejected(deviceID, .transportDisconnected)
        }

        // 若窗口切换，先执行窗口激活边界（切到副窗立即撤权；切回主窗不自动恢复）。
        if activeWindowID != windowID {
            await activateWindow(windowID)
        }

        let snapshot = dev.session.currentSnapshot

        // 1. 黑边与画面外判定：黑边不选、不改焦点、不发输入。
        guard let geometryFrame = snapshot.latestFrame,
              case .success = CoordinateMapper.map(viewPoint: viewPoint, viewport: viewport, frame: geometryFrame) else {
            activePress = .ignoredLetterbox
            return .ignoredLetterbox
        }

        let win = windowState(for: windowID)

        // 2. 总览模式：全程只导航，不授权也不发控制。
        if win.layoutMode == .overview {
            var updatedWin = win
            updatedWin.browsedDeviceID = deviceID
            windows[windowID] = updatedWin
            if globalInputTargetID != nil {
                await revokeGlobalInputTarget(reason: "总览模式导航", endActiveGestureIfTrusted: true)
            }
            activePress = .overviewNavigate(deviceID: deviceID)
            return .overviewNavigated(deviceID)
        }

        // 3. 仅投屏设备（如 C）：立即撤销先前设备的输入授权，只更新浏览标记，分发层阻断控制。
        if dev.isPermanentlyViewOnly || snapshot.isViewOnly {
            var updatedWin = win
            updatedWin.browsedDeviceID = deviceID
            windows[windowID] = updatedWin
            await revokeGlobalInputTarget(reason: "点击仅投屏设备", endActiveGestureIfTrusted: true)
            activePress = .blockedViewOnly(deviceID: deviceID)
            lastStatusMessage = "仅投屏模式已阻断输入"
            return .blockedViewOnly(deviceID)
        }

        // 4. 校验应用焦点、设备在线、控制就绪以及本窗本画布本次绑定的真实呈现凭据。
        guard isApplicationActive else {
            activePress = .blockedNotReady(deviceID: deviceID, reason: "应用未处于活动状态")
            return .blockedNotReady(deviceID, reason: "应用未处于活动状态")
        }
        guard !dev.isSimulatedDisconnected && snapshot.videoState.isReady && snapshot.controlState.isReady else {
            activePress = .blockedNotReady(deviceID: deviceID, reason: "设备已离线或控制未就绪")
            lastStatusMessage = "\(dev.displayName) 当前未就绪，已暂停输入"
            return .blockedNotReady(deviceID, reason: "设备已离线或控制未就绪")
        }
        guard let presentation = snapshot.activePresentation,
              let expectedBinding = surfaceBindingsByDevice[deviceID],
              expectedBinding.windowID == windowID.rawValue,
              expectedBinding.surfaceID == surfaceID,
              presentation.binding == expectedBinding,
              presentation.session == snapshot.session,
              presentation.geometryID == geometryFrame.geometryID,
              geometryFrame.geometryID != 0 else {
            activePress = .blockedNotReady(deviceID: deviceID, reason: "等待本窗画布真实呈现有效帧")
            lastStatusMessage = "\(dev.displayName) 正在等待新帧呈现，暂不接受输入"
            return .blockedNotReady(deviceID, reason: "等待本窗画布真实呈现有效帧")
        }

        // 5. 未选中该设备（或无有效授权）：首击只选中并授予新授权序号，本次按压（含拖动/抬起/同连击）绝不发输入。
        if globalInputTargetID != deviceID || !snapshot.isInputAuthorized {
            await revokeGlobalInputTarget(reason: "首击切换目标至 \(dev.watermarkID)", endActiveGestureIfTrusted: true)
            guard let authSeq = await dev.session.grantInputAuthorization(owner: owner) else {
                activePress = .blockedNotReady(deviceID: deviceID, reason: "无法授予输入权")
                return .blockedNotReady(deviceID, reason: "无法授予输入权")
            }
            globalInputTargetID = deviceID
            inputRouter.selectDevice(deviceID)
            var updatedWin = windowState(for: windowID)
            updatedWin.browsedDeviceID = deviceID
            windows[windowID] = updatedWin
            activePress = .selectionOnly(deviceID: deviceID)
            timeline.record(
                deviceID: deviceID,
                sessionGeneration: snapshot.session.generation,
                category: "Selection",
                level: .info,
                message: "首击仅选中 \(dev.watermarkID)（授权 #\(authSeq)），未下发输入"
            )
            return .selectedOnly(deviceID, authorizationSequence: authSeq)
        }

        // 6. 已选中且授权有效：在按下时固定目标、绑定、代次、几何、操作者及授权序号。
        let armed = ArmedPress(
            deviceID: deviceID,
            windowID: windowID,
            binding: presentation.binding,
            session: snapshot.session,
            geometryID: geometryFrame.geometryID,
            owner: owner,
            authorizationSequence: snapshot.authorizationSequence,
            downPoint: viewPoint,
            downViewport: viewport,
            activeDragGestureID: nil
        )
        activePress = .armed(armed)
        return .armedForInput(deviceID, authorizationSequence: snapshot.authorizationSequence)
    }

    /// 指针拖动：
    /// - 首击选中态 / 黑边 / 总览 / 仅投屏 / 未就绪态：严格不发送任何控制消息；
    /// - 已武装态：超过拖动阈值后使用按下时固定的全套凭据开启并更新手势。
    @discardableResult
    public func pointerDragged(
        in windowID: WorkspaceWindowID,
        surfaceID: UUID,
        deviceID: UUID,
        viewPoint: CGPoint,
        viewport: SurfaceViewport
    ) -> PointerEventOutcome {
        guard let press = activePress else { return .noActivePress }
        switch press {
        case .ignoredLetterbox:
            return .ignoredLetterbox
        case .overviewNavigate(let target):
            return .overviewNavigated(target)
        case .blockedViewOnly(let target):
            return .blockedViewOnly(target)
        case .blockedNotReady(let target, let reason):
            return .blockedNotReady(target, reason: reason)
        case .selectionOnly(let target):
            // FLYN-004 / FLYN-005：首击拖动不发送任何控制。
            return .selectedOnly(target, authorizationSequence: device(withID: target)?.session.currentSnapshot.authorizationSequence ?? 0)
        case .armed(var armed):
            guard armed.deviceID == deviceID && armed.windowID == windowID && armed.binding.surfaceID == surfaceID else {
                return .rejected(deviceID, .gestureMismatch)
            }

            if armed.activeDragGestureID == nil {
                let dist = hypot(viewPoint.x - armed.downPoint.x, viewPoint.y - armed.downPoint.y)
                guard dist > dragThresholdPoints else {
                    return .armedForInput(deviceID, authorizationSequence: armed.authorizationSequence)
                }
                let (gestureID, beginResult) = inputRouter.beginGesture(
                    on: armed.deviceID,
                    viewPoint: armed.downPoint,
                    viewport: armed.downViewport,
                    owner: armed.owner,
                    expectedBinding: armed.binding,
                    authorizationSequence: armed.authorizationSequence,
                    pinnedSession: armed.session,
                    pinnedGeometryID: armed.geometryID
                )
                guard let gestureID, beginResult.wasDispatched else {
                    activePress = nil
                    if case .rejected(let reason) = beginResult {
                        return .rejected(deviceID, reason)
                    }
                    return .dispatched(deviceID, beginResult)
                }
                armed.activeDragGestureID = gestureID
                activePress = .armed(armed)
                timeline.record(
                    deviceID: armed.deviceID,
                    sessionGeneration: armed.session.generation,
                    category: "Gesture",
                    level: .info,
                    message: "开始拖动 gesture=\(gestureID.uuidString.prefix(8)) auth=#\(armed.authorizationSequence)"
                )
            }

            guard let gestureID = armed.activeDragGestureID else {
                return .rejected(deviceID, .gestureMismatch)
            }
            let moveResult = inputRouter.updateGesture(gestureID: gestureID, viewPoint: viewPoint, viewport: viewport)
            return .dispatched(deviceID, moveResult)
        }
    }

    /// 指针抬起：
    /// - 首击选中态 / 黑边 / 总览 / 仅投屏 / 未就绪态（含按住跨过首帧再抬起）：严格 0 发送；
    /// - 已武装态：若未拖动则使用按下固定的全套凭据立即下发 tap；若已拖动则结束手势。
    @discardableResult
    public func pointerUp(
        in windowID: WorkspaceWindowID,
        surfaceID: UUID,
        deviceID: UUID,
        viewPoint: CGPoint,
        viewport: SurfaceViewport
    ) -> PointerEventOutcome {
        guard let press = activePress else { return .noActivePress }
        activePress = nil

        switch press {
        case .ignoredLetterbox:
            return .ignoredLetterbox
        case .overviewNavigate(let target):
            return .overviewNavigated(target)
        case .blockedViewOnly(let target):
            return .blockedViewOnly(target)
        case .blockedNotReady(let target, let reason):
            return .blockedNotReady(target, reason: reason)
        case .selectionOnly(let target):
            // FLYN-004 / FLYN-005：首击（含拖动抬起、同连击）只选中，绝不下发。
            return .selectedOnly(target, authorizationSequence: device(withID: target)?.session.currentSnapshot.authorizationSequence ?? 0)
        case .armed(let armed):
            guard armed.deviceID == deviceID && armed.windowID == windowID && armed.binding.surfaceID == surfaceID else {
                if let gid = armed.activeDragGestureID {
                    inputRouter.cancelActiveGesture(forDevice: armed.deviceID, channelTrusted: false)
                    _ = gid
                }
                return .rejected(deviceID, .gestureMismatch)
            }

            if let gestureID = armed.activeDragGestureID {
                let endResult = inputRouter.endGesture(gestureID: gestureID, viewPoint: viewPoint, viewport: viewport)
                timeline.record(
                    deviceID: armed.deviceID,
                    sessionGeneration: armed.session.generation,
                    category: "Gesture",
                    level: .info,
                    message: "结束拖动 gesture=\(gestureID.uuidString.prefix(8)) dispatched=\(endResult.wasDispatched)"
                )
                return .dispatched(deviceID, endResult)
            } else {
                let tapResult = inputRouter.sendTap(
                    to: armed.deviceID,
                    viewPoint: viewPoint,
                    viewport: viewport,
                    owner: armed.owner,
                    expectedBinding: armed.binding,
                    authorizationSequence: armed.authorizationSequence,
                    pinnedSession: armed.session,
                    pinnedGeometryID: armed.geometryID
                )
                if case .rejected(let reason) = tapResult {
                    lastStatusMessage = reason.userMessage
                    return .rejected(deviceID, reason)
                }
                timeline.record(
                    deviceID: armed.deviceID,
                    sessionGeneration: armed.session.generation,
                    category: "Gesture",
                    level: .info,
                    message: "已下发点按 gen=#\(armed.session.generation) auth=#\(armed.authorizationSequence)"
                )
                return .dispatched(deviceID, tapResult)
            }
        }
    }

    // MARK: - 模拟掉线/恢复、旋转与精准坐标检查

    /// 模拟设备掉线（如演示 B）：仅冻结目标设备、递增其会话代次、清空其呈现凭据并撤销授权，
    /// 保留累计计数，绝不影响其他设备（如 A）。
    public func simulateDisconnect(deviceID: UUID, reason: String = "模拟连接中断") async {
        guard let idx = devices.firstIndex(where: { $0.id == deviceID }) else { return }
        devices[idx].isSimulatedDisconnected = true
        invalidateActivePressIfMatches(deviceID: deviceID)
        if globalInputTargetID == deviceID {
            await revokeGlobalInputTarget(reason: reason, endActiveGestureIfTrusted: false)
        }
        let dev = devices[idx]
        _ = await dev.session.invalidateSessionAndBeginReconnect(
            reason: reason,
            recoverable: true,
            keepVideoFrozen: true
        )
        timeline.record(
            deviceID: deviceID,
            sessionGeneration: dev.session.currentSnapshot.session.generation,
            category: "FaultInjection",
            level: .warning,
            message: "\(dev.watermarkID) 模拟掉线并冻结画面（新代次 #\(dev.session.currentSnapshot.session.generation)）"
        )
        lastStatusMessage = "\(dev.displayName) 已模拟掉线并冻结，其余设备不受影响"
    }

    /// 模拟设备恢复（如演示 B）：使用新代次生产新帧元数据（不伪造 presentedAt），
    /// 恢复控制就绪状态，但不自动选中；需真实呈现匹配新帧后再由用户重新选定。
    @discardableResult
    public func simulateRecover(deviceID: UUID, produceMetadataFrame: Bool = true) async -> FrameSnapshot? {
        guard let idx = devices.firstIndex(where: { $0.id == deviceID }) else { return nil }
        devices[idx].isSimulatedDisconnected = false
        let dev = devices[idx]
        let newKey = await dev.session.currentSessionKey()
        var frame: FrameSnapshot? = nil
        if produceMetadataFrame {
            let fid = devices[idx].nextFrameID
            devices[idx].nextFrameID &+= 1
            frame = await dev.session.acceptFrameMetadata(
                session: newKey,
                frameID: fid,
                sourceSize: dev.nativeSize,
                orientation: dev.orientation,
                receivedAtNanoseconds: clock.nowNanoseconds()
            )
        }
        await dev.session.markRecovered(
            controlReady: !dev.isPermanentlyViewOnly,
            capabilities: dev.isPermanentlyViewOnly ? .viewOnly() : .fullReplay
        )
        timeline.record(
            deviceID: deviceID,
            sessionGeneration: newKey.generation,
            category: "FaultInjection",
            level: .info,
            message: "\(dev.watermarkID) 已恢复连接（代次 #\(newKey.generation)），等待本窗真实呈现后重新选定"
        )
        lastStatusMessage = "\(dev.displayName) 已恢复（代次 #\(newKey.generation)），新帧呈现后可重新选中"
        return frame
    }

    /// 旋转设备方向 90°：递增 geometryID、清空旧呈现凭据、取消进行中手势并撤销原按压。
    @discardableResult
    public func rotateDevice(_ deviceID: UUID) async -> FrameSnapshot? {
        guard let idx = devices.firstIndex(where: { $0.id == deviceID }) else { return nil }
        let nextOrientation = devices[idx].orientation.nextClockwise
        devices[idx].orientation = nextOrientation
        invalidateActivePressIfMatches(deviceID: deviceID)
        inputRouter.cancelActiveGesture(forDevice: deviceID, channelTrusted: true)

        let dev = devices[idx]
        let key = await dev.session.currentSessionKey()
        let fid = devices[idx].nextFrameID
        devices[idx].nextFrameID &+= 1
        let frame = await dev.session.acceptFrameMetadata(
            session: key,
            frameID: fid,
            sourceSize: dev.nativeSize,
            orientation: nextOrientation,
            receivedAtNanoseconds: clock.nowNanoseconds()
        )
        timeline.record(
            deviceID: deviceID,
            sessionGeneration: key.generation,
            category: "Geometry",
            level: .info,
            message: "\(dev.watermarkID) 旋转至 \(nextOrientation.rawValue)°，geometryID=#\(frame?.geometryID ?? 0)，旧呈现凭据已清空"
        )
        lastStatusMessage = "\(dev.displayName) 已旋转至 \(nextOrientation.rawValue)°"
        return frame
    }

    /// Option / 精准模式视频坐标检查（仅报告视频像素坐标，不声称光学放大镜或实机标定）。
    public func updatePrecisionHover(
        on deviceID: UUID,
        viewPoint: CGPoint?,
        viewport: SurfaceViewport
    ) {
        guard isPrecisionActive,
              let viewPoint,
              let dev = device(withID: deviceID),
              let frame = dev.session.currentSnapshot.latestFrame else {
            if activeInspection != nil {
                activeInspection = nil
            }
            return
        }
        activeInspection = CoordinateMapper.inspect(viewPoint: viewPoint, viewport: viewport, frame: frame)
    }

    /// 离线边界保护的真机操作拦截入口（用于测试与 UI 防御，证明所有真机副作用为 0）。
    @discardableResult
    public func attemptRealDeviceDiscoveryGuarded() -> Result<Void, OfflineBoundaryError> {
        do {
            try sideEffectGateway.requestRealDeviceDiscovery()
            return .success(())
        } catch let error as OfflineBoundaryError {
            lastStatusMessage = "离线演示模式：已隔离真机发现与外部驱动"
            return .failure(error)
        } catch {
            return .failure(.blockedInOfflineDemoMode(operation: "realDeviceDiscovery"))
        }
    }

    @discardableResult
    public func attemptExternalDriverLaunchGuarded(toolName: String) -> Result<Void, OfflineBoundaryError> {
        do {
            try sideEffectGateway.requestExternalDriverLaunch(toolName: toolName)
            return .success(())
        } catch let error as OfflineBoundaryError {
            lastStatusMessage = "离线演示模式：已禁止启动外部工具 \(toolName)"
            return .failure(error)
        } catch {
            return .failure(.blockedInOfflineDemoMode(operation: toolName))
        }
    }

    @discardableResult
    public func attemptOrphanRecoveryGuarded() -> Result<Void, OfflineBoundaryError> {
        do {
            try sideEffectGateway.requestRealOrphanRecovery()
            return .success(())
        } catch let error as OfflineBoundaryError {
            return .failure(error)
        } catch {
            return .failure(.blockedInOfflineDemoMode(operation: "realOrphanRecovery"))
        }
    }

    private func invalidateActivePressIfMatches(deviceID: UUID) {
        guard let press = activePress else { return }
        switch press {
        case .armed(let armed) where armed.deviceID == deviceID:
            if armed.activeDragGestureID != nil {
                inputRouter.cancelActiveGesture(forDevice: deviceID, channelTrusted: false)
            }
            activePress = nil
        case .selectionOnly(let id) where id == deviceID,
             .blockedNotReady(let id, _) where id == deviceID,
             .blockedViewOnly(let id) where id == deviceID:
            activePress = nil
        default:
            break
        }
    }
}
