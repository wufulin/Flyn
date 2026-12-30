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

// MARK: - 独立控制台 + 每屏独立无边框设备窗口标识（兼顾既有安全回归兼容）

public enum WorkspaceWindowID: Hashable, Sendable, Codable {
    /// 独立浅色半透明浮窗控制台。
    case console
    /// 单台显示设备对应的独立顶层无边框原生窗口（按 `deviceID` 一一对应）。
    case device(UUID)
    /// 兼容既有跨窗/并发屏障测试的窗口标识。
    case main
    case secondary

    public var rawValue: String {
        switch self {
        case .console: return "window.console"
        case .device(let id): return "window.device.\(id.uuidString)"
        case .main: return "window.main"
        case .secondary: return "window.secondary"
        }
    }

    public var isDeviceWindow: Bool {
        if case .device = self { return true }
        return false
    }

    public var deviceID: UUID? {
        if case .device(let id) = self { return id }
        return nil
    }

    public var displayGroupID: String {
        switch self {
        case .console: return DisplayGroup.mainDisplayID
        case .device(let id): return "display.device.\(id.uuidString)"
        case .main: return DisplayGroup.mainDisplayID
        case .secondary: return WorkspaceWindowID.secondaryDisplayID
        }
    }

    public static let secondaryDisplayID = "display.secondary"
}

/// 单个窗口独立的浏览/布局/缩放/坐标钉住状态（主副窗各自独立，互不覆盖）。
public struct WindowViewportState: Sendable, Equatable {
    public let windowID: WorkspaceWindowID
    public var isOpen: Bool
    public var layoutMode: WorkspaceLayoutMode
    public var preSoloLayoutMode: WorkspaceLayoutMode?
    public var soloDeviceID: UUID?
    public var browsedDeviceID: UUID?
    public var zoomScale: Double
    public var isPrecisionPinned: Bool

    public init(
        windowID: WorkspaceWindowID,
        isOpen: Bool = true,
        layoutMode: WorkspaceLayoutMode = .tile,
        preSoloLayoutMode: WorkspaceLayoutMode? = nil,
        soloDeviceID: UUID? = nil,
        browsedDeviceID: UUID? = nil,
        zoomScale: Double = 1.0,
        isPrecisionPinned: Bool = false
    ) {
        self.windowID = windowID
        self.isOpen = isOpen
        self.layoutMode = layoutMode
        self.preSoloLayoutMode = preSoloLayoutMode
        self.soloDeviceID = soloDeviceID
        self.browsedDeviceID = browsedDeviceID
        self.zoomScale = zoomScale
        self.isPrecisionPinned = isPrecisionPinned
    }

    public var isSoloMode: Bool {
        soloDeviceID != nil
    }
}

/// 生产级画布重绑描述与判定器（②B）：供 `InteractiveMetalHostView.rebindIfNeeded` 与无头回归共用。
/// 除比对窗口、设备与帧槽实例标识外，强制核对单设备重绑令牌 `rebindEpoch`，
/// 防止快速 `A→B→A` 被 SwiftUI 合并刷新后因三要素相同而漏重绑导致设备永久失绑。
public struct SurfaceRebindDescriptor: Sendable, Equatable {
    public let windowID: WorkspaceWindowID
    public let deviceID: UUID
    public let frameSlotID: ObjectIdentifier?
    public let rebindEpoch: UInt64

    public init(
        windowID: WorkspaceWindowID,
        deviceID: UUID,
        frameSlotID: ObjectIdentifier? = nil,
        rebindEpoch: UInt64
    ) {
        self.windowID = windowID
        self.deviceID = deviceID
        self.frameSlotID = frameSlotID
        self.rebindEpoch = rebindEpoch
    }
}

public enum SurfaceRebindTracker {
    public static func needsRebind(
        current: SurfaceRebindDescriptor,
        next: SurfaceRebindDescriptor
    ) -> Bool {
        current.windowID != next.windowID
            || current.deviceID != next.deviceID
            || current.frameSlotID != next.frameSlotID
            || current.rebindEpoch != next.rebindEpoch
    }
}

/// 三层作用域交互令牌（① / ②A / P0-R2-1）：
/// - `globalEpoch`：应用失焦、切活跃窗、全局撤权等全局安全边界递增；
/// - `windowEpoch`：该窗口缩放、布局切换、单机切换、该窗弹层打开递增；
/// - `deviceEpoch`：单台设备断线、恢复、旋转、单设备重绑递增，绝不跨路打断其他设备手势。
public struct InteractionScopeToken: Sendable, Equatable {
    public let globalEpoch: UInt64
    public let windowID: WorkspaceWindowID
    public let windowEpoch: UInt64
    public let deviceID: UUID?
    public let deviceEpoch: UInt64

    public init(
        globalEpoch: UInt64,
        windowID: WorkspaceWindowID,
        windowEpoch: UInt64,
        deviceID: UUID? = nil,
        deviceEpoch: UInt64 = 0
    ) {
        self.globalEpoch = globalEpoch
        self.windowID = windowID
        self.windowEpoch = windowEpoch
        self.deviceID = deviceID
        self.deviceEpoch = deviceEpoch
    }
}

/// 快捷键触发前的焦点上下文：确保焦点按钮、文本输入框、菜单与弹层优先于工作区单键快捷键。
public struct ShortcutFocusState: Sendable, Equatable {
    public let isTextInputFocused: Bool
    public let isButtonOrControlFocused: Bool
    public let isModalOrPopoverPresented: Bool
    public let isMenuOpen: Bool

    public static let canvas = ShortcutFocusState(
        isTextInputFocused: false,
        isButtonOrControlFocused: false,
        isModalOrPopoverPresented: false,
        isMenuOpen: false
    )

    public init(
        isTextInputFocused: Bool = false,
        isButtonOrControlFocused: Bool = false,
        isModalOrPopoverPresented: Bool = false,
        isMenuOpen: Bool = false
    ) {
        self.isTextInputFocused = isTextInputFocused
        self.isButtonOrControlFocused = isButtonOrControlFocused
        self.isModalOrPopoverPresented = isModalOrPopoverPresented
        self.isMenuOpen = isMenuOpen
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
    case ignoredUnsupportedInWindow(windowID: WorkspaceWindowID)
}

/// 弹层/面板归属声明（P1-3）：明确每类弹层仅在单一归属窗口呈现，绝不双窗同弹。
public enum WorkspaceModalKind: String, Sendable, Equatable {
    case onboarding
    case popover
    case alert
}

public struct ActiveModalPresentation: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let ownerWindow: WorkspaceWindowID
    public let kind: WorkspaceModalKind

    public init(
        id: UUID = UUID(),
        ownerWindow: WorkspaceWindowID,
        kind: WorkspaceModalKind
    ) {
        self.id = id
        self.ownerWindow = ownerWindow
        self.kind = kind
    }
}

/// 内存截图预览元数据（按窗口 + 唯一呈现标识 + 窗口会话代次托管于 DeviceCore，App 仅按 presentationID 缓存图像）。
public struct ScreenshotPreviewPresentation: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let ownerWindow: WorkspaceWindowID
    public let windowSessionGeneration: UInt64
    public let deviceID: UUID
    public let deviceName: String
    public let snapshot: FrameSnapshot

    public init(
        id: UUID = UUID(),
        ownerWindow: WorkspaceWindowID,
        windowSessionGeneration: UInt64,
        deviceID: UUID,
        deviceName: String,
        snapshot: FrameSnapshot
    ) {
        self.id = id
        self.ownerWindow = ownerWindow
        self.windowSessionGeneration = windowSessionGeneration
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.snapshot = snapshot
    }
}

/// 异步截图请求令牌：绑定发起窗口、唯一呈现标识与窗口会话代次，用于过滤窗口关闭/重开或被新预览替代后的迟到完成。
public struct PendingScreenshotToken: Sendable, Equatable {
    public let presentationID: UUID
    public let ownerWindow: WorkspaceWindowID
    public let windowSessionGeneration: UInt64
    public let deviceID: UUID
    public let deviceName: String

    public init(
        presentationID: UUID = UUID(),
        ownerWindow: WorkspaceWindowID,
        windowSessionGeneration: UInt64,
        deviceID: UUID,
        deviceName: String
    ) {
        self.presentationID = presentationID
        self.ownerWindow = ownerWindow
        self.windowSessionGeneration = windowSessionGeneration
        self.deviceID = deviceID
        self.deviceName = deviceName
    }
}

/// 每窗口独立弹层槽位：独立追踪该窗的内存截图预览、离线边界说明与通用弹层；
/// 仅当该窗三者全部清空时才解除该窗弹层阻断，绝不串窗或遗留无弹层阻断。
public struct WindowModalSlot: Sendable, Equatable {
    public var screenshot: ScreenshotPreviewPresentation?
    public var activeScreenshotTokenID: UUID?
    public var isOfflineBoundaryPresented: Bool
    public var adHocModal: ActiveModalPresentation?

    public init(
        screenshot: ScreenshotPreviewPresentation? = nil,
        activeScreenshotTokenID: UUID? = nil,
        isOfflineBoundaryPresented: Bool = false,
        adHocModal: ActiveModalPresentation? = nil
    ) {
        self.screenshot = screenshot
        self.activeScreenshotTokenID = activeScreenshotTokenID
        self.isOfflineBoundaryPresented = isOfflineBoundaryPresented
        self.adHocModal = adHocModal
    }

    public var isBlocking: Bool {
        screenshot != nil || isOfflineBoundaryPresented || adHocModal != nil
    }
}

/// 当前活动窗口就地显示的 Option / 精准坐标覆盖层数据（控制栏收起与副窗悬停均可用）。
public struct ActivePrecisionOverlay: Sendable, Equatable {
    public let windowID: WorkspaceWindowID
    public let deviceID: UUID
    public let deviceName: String
    public let watermarkID: String
    public let isViewOnly: Bool
    public let inspection: PrecisionInspection

    public init(
        windowID: WorkspaceWindowID,
        deviceID: UUID,
        deviceName: String,
        watermarkID: String,
        isViewOnly: Bool,
        inspection: PrecisionInspection
    ) {
        self.windowID = windowID
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.watermarkID = watermarkID
        self.isViewOnly = isViewOnly
        self.inspection = inspection
    }
}

// MARK: - 确定性三档尺寸与零位移布局度量（FLYN-004 / Muse / P2-1：直接接入 WorkspaceView 生产渲染）

public struct TileLayoutFrame: Sendable, Equatable {
    public let deviceID: UUID
    public let tileRect: CGRect
    public let videoRect: CGRect
    public let captionRect: CGRect
}

public struct WindowLayoutGeometry: Sendable, Equatable {
    public let windowSize: CGSize
    public let secondaryHeaderRect: CGRect?
    public let stageRect: CGRect
    public let consoleRect: CGRect?
    public let collapsedConsolePillRect: CGRect?
    public let soloRestorePillRect: CGRect?
    public let precisionOverlayRect: CGRect?
    public let captionOpacity: Double
    public let tiles: [TileLayoutFrame]
}

/// 产品布局几何模型（供 `WorkspaceView` 与无头几何回归共同使用）：
/// - 覆盖主窗 960×620 / 1280×800 / 1440×900（2 列 A/B 与关副窗后 3 列 A/B/C）与副窗 720×540；
/// - 名称区显隐通过 `captionOpacity` 控制且保持固定槽位高度，视频画面位移严格为 0 pt；
/// - 仅证明无头布局模型契约，不替代真实 macOS 桌面实窗目视验收。
public enum WorkspaceLayoutMetrics {
    public static let mainMinimumSize = CGSize(width: 960, height: 620)
    public static let mainStandardSize = CGSize(width: 1280, height: 800)
    public static let mainLargeSize = CGSize(width: 1440, height: 900)
    public static let secondaryMinimumSize = CGSize(width: 720, height: 540)

    public static let captionSlotHeight: CGFloat = 28
    public static let captionSpacing: CGFloat = 8
    public static let consoleWidth: CGFloat = 268
    public static let secondaryHeaderHeight: CGFloat = 40
    public static let secondaryHeaderGap: CGFloat = 10
    public static let stagePaddingHorizontal: CGFloat = 24
    public static let stagePaddingVertical: CGFloat = 22
    public static let stageConsoleGap: CGFloat = 20
    public static let tileSpacing: CGFloat = 20
    public static let overlayMargin: CGFloat = 14
    /// 与 `WorkspaceView` 收起胶囊按钮实际渲染高度（42 pt）严格一致，消除视图与模型高度差。
    public static let collapsedConsolePillSize = CGSize(width: 312, height: 42)
    public static let soloRestorePillSize = CGSize(width: 156, height: 30)
    /// 底部常驻紧凑槽位：保证全 13 档中 Option 浮层与视频/显名/顶栏/摘要严格 0 交集，且显隐 Option 视频位移 0 pt。
    public static let bottomUtilityHeight: CGFloat = 44
    public static let bottomUtilityGap: CGFloat = 8
    public static let bottomUtilityMargin: CGFloat = 12
    public static let precisionOverlaySize = CGSize(width: 288, height: 44)

    public static func computeLayout(
        windowSize: CGSize,
        showsConsole: Bool,
        isConsoleCollapsed: Bool,
        devices: [(id: UUID, displayAspectRatio: Double)],
        captionsVisible: Bool,
        showsSecondaryHeader: Bool = false,
        isSoloMode: Bool = false,
        showsPrecisionOverlay: Bool = false
    ) -> WindowLayoutGeometry {
        let captionOpacity: Double = captionsVisible ? 1.0 : 0.0
        let outerWidth = max(0, windowSize.width - stagePaddingHorizontal * 2)

        let secondaryHeaderRect: CGRect?
        let stageTopY: CGFloat
        if showsSecondaryHeader {
            let headerRect = CGRect(
                x: stagePaddingHorizontal,
                y: stagePaddingVertical,
                width: outerWidth,
                height: secondaryHeaderHeight
            )
            secondaryHeaderRect = headerRect
            stageTopY = headerRect.maxY + secondaryHeaderGap
        } else {
            secondaryHeaderRect = nil
            stageTopY = stagePaddingVertical
        }

        let outerHeight = max(0, windowSize.height - stageTopY - stagePaddingVertical)

        let consoleRect: CGRect?
        let stageWidth: CGFloat
        if showsConsole && !isConsoleCollapsed {
            let cWidth = min(consoleWidth, outerWidth * 0.34)
            stageWidth = max(0, outerWidth - cWidth - stageConsoleGap)
            consoleRect = CGRect(
                x: stagePaddingHorizontal + stageWidth + stageConsoleGap,
                y: stageTopY,
                width: cWidth,
                height: outerHeight
            )
        } else {
            stageWidth = outerWidth
            consoleRect = nil
        }

        // 收起控制台时在顶部安全区预留只读摘要与展开按钮槽位，避免压挡设备画面顶部。
        let topOverlayReserve: CGFloat
        let collapsedConsolePillRect: CGRect?
        let soloRestorePillRect: CGRect?

        if showsConsole && isConsoleCollapsed {
            let pillWidth = min(collapsedConsolePillSize.width, max(160, stageWidth * 0.55))
            collapsedConsolePillRect = CGRect(
                x: max(stagePaddingHorizontal, stagePaddingHorizontal + stageWidth - pillWidth),
                y: overlayMargin,
                width: pillWidth,
                height: collapsedConsolePillSize.height
            )
        } else {
            collapsedConsolePillRect = nil
        }

        if isSoloMode {
            let pillWidth = min(soloRestorePillSize.width, max(120, stageWidth * 0.35))
            soloRestorePillRect = CGRect(
                x: stagePaddingHorizontal,
                y: showsSecondaryHeader ? (stageTopY) : overlayMargin,
                width: pillWidth,
                height: soloRestorePillSize.height
            )
        } else {
            soloRestorePillRect = nil
        }

        if collapsedConsolePillRect != nil || (soloRestorePillRect != nil && !showsSecondaryHeader) {
            topOverlayReserve = max(collapsedConsolePillRect?.maxY ?? 0, soloRestorePillRect?.maxY ?? 0) + 10 - stageTopY
        } else {
            topOverlayReserve = 0
        }

        let effectiveStageTopY = stageTopY + max(0, topOverlayReserve)
        // 底部常驻预留紧凑工具底槽（64 pt），无论 Option 是否开启均不改变 stageRect 高度，
        // 保证全 13 档 0 交集且开关 Option 对视频与显名位移严格 0 pt。
        let bottomUtilityReserve = bottomUtilityHeight + bottomUtilityGap + bottomUtilityMargin
        let effectiveStageHeight = max(0, windowSize.height - effectiveStageTopY - bottomUtilityReserve)

        let stageRect = CGRect(
            x: stagePaddingHorizontal,
            y: effectiveStageTopY,
            width: stageWidth,
            height: effectiveStageHeight
        )

        let precisionOverlayRect: CGRect?
        if showsPrecisionOverlay {
            let overlayWidth = min(precisionOverlaySize.width, max(180, stageWidth))
            precisionOverlayRect = CGRect(
                x: stagePaddingHorizontal,
                y: max(effectiveStageTopY, windowSize.height - bottomUtilityMargin - precisionOverlaySize.height),
                width: overlayWidth,
                height: precisionOverlaySize.height
            )
        } else {
            precisionOverlayRect = nil
        }

        guard !devices.isEmpty, stageRect.width > 0, stageRect.height > 0 else {
            return WindowLayoutGeometry(
                windowSize: windowSize,
                secondaryHeaderRect: secondaryHeaderRect,
                stageRect: stageRect,
                consoleRect: consoleRect,
                collapsedConsolePillRect: collapsedConsolePillRect,
                soloRestorePillRect: soloRestorePillRect,
                precisionOverlayRect: precisionOverlayRect,
                captionOpacity: captionOpacity,
                tiles: []
            )
        }

        let count = CGFloat(devices.count)
        let gap = devices.count >= 3 ? min(tileSpacing, 14) : tileSpacing
        let totalGap = gap * max(0, count - 1)
        let slotWidth = max(0, (stageRect.width - totalGap) / count)
        let maxVideoHeight = max(0, stageRect.height - captionSlotHeight - captionSpacing)

        var frames: [TileLayoutFrame] = []
        for (index, item) in devices.enumerated() {
            let aspect = CGFloat(max(0.25, min(4.0, item.displayAspectRatio)))
            let slotX = stageRect.minX + CGFloat(index) * (slotWidth + gap)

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
            secondaryHeaderRect: secondaryHeaderRect,
            stageRect: stageRect,
            consoleRect: consoleRect,
            collapsedConsolePillRect: collapsedConsolePillRect,
            soloRestorePillRect: soloRestorePillRect,
            precisionOverlayRect: precisionOverlayRect,
            captionOpacity: captionOpacity,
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

/// 设备掉线与恢复冻结状态机（P1-1 / Muse ④）：
/// 模拟恢复后仍保持冻结，必须等待匹配新代次与当前画布绑定的新帧真实呈现后才解除冻结。
public enum DeviceRecoveryPhase: Sendable, Equatable {
    case live
    case disconnectedFrozen
    case recoveringAwaitingPresentation(targetGeneration: UInt64)

    public var isFrozen: Bool {
        switch self {
        case .live:
            return false
        case .disconnectedFrozen, .recoveringAwaitingPresentation:
            return true
        }
    }
}

/// 原生设备窗口呈现的连接与只读分类状态（生产窗口与无头回归共用）。
public enum DeviceWindowConnectionState: String, Sendable, Equatable {
    case live
    case viewOnly
    case disconnected
    case recovering
}

/// 原生设备窗口单一真源呈现状态投影（`BorderlessDeviceWindowContentView`、`DesktopWindowManager` 与离线回归共用）：
/// 统一关联当前窗口所属设备身份、当前可见画面帧来源与明确可识别的断线/恢复/等待首帧状态。
public struct DeviceWindowPresentationState: Sendable, Equatable {
    public let windowID: WorkspaceWindowID
    public let deviceID: UUID
    public let deviceDisplayName: String
    public let deviceShortName: String
    public let watermarkID: String
    public let isWindowOpen: Bool
    public let isInputTarget: Bool
    public let connectionState: DeviceWindowConnectionState
    public let displayedFrame: FrameSnapshot?
    public let isAwaitingFreshFrame: Bool
    public let showsDisconnectedOverlay: Bool
    public let disconnectOverlayTitle: String?
    public let disconnectOverlayDetail: String?
    public let statusBadgeText: String?
    public let windowTitle: String
    public let isCaptionPillForcedVisible: Bool
    public let accessibilityStatusValue: String

    public init(
        windowID: WorkspaceWindowID,
        deviceID: UUID,
        deviceDisplayName: String,
        deviceShortName: String,
        watermarkID: String,
        isWindowOpen: Bool,
        isInputTarget: Bool,
        connectionState: DeviceWindowConnectionState,
        displayedFrame: FrameSnapshot?,
        isAwaitingFreshFrame: Bool,
        showsDisconnectedOverlay: Bool,
        disconnectOverlayTitle: String?,
        disconnectOverlayDetail: String?,
        statusBadgeText: String?,
        windowTitle: String,
        isCaptionPillForcedVisible: Bool,
        accessibilityStatusValue: String
    ) {
        self.windowID = windowID
        self.deviceID = deviceID
        self.deviceDisplayName = deviceDisplayName
        self.deviceShortName = deviceShortName
        self.watermarkID = watermarkID
        self.isWindowOpen = isWindowOpen
        self.isInputTarget = isInputTarget
        self.connectionState = connectionState
        self.displayedFrame = displayedFrame
        self.isAwaitingFreshFrame = isAwaitingFreshFrame
        self.showsDisconnectedOverlay = showsDisconnectedOverlay
        self.disconnectOverlayTitle = disconnectOverlayTitle
        self.disconnectOverlayDetail = disconnectOverlayDetail
        self.statusBadgeText = statusBadgeText
        self.windowTitle = windowTitle
        self.isCaptionPillForcedVisible = isCaptionPillForcedVisible
        self.accessibilityStatusValue = accessibilityStatusValue
    }
}

/// 离线演示单台设备的确定性实体，持有独立的 Session、回放收包端（真实断言源）与元数据。
public struct OfflineDemoDevice: Sendable, Identifiable {
    public let id: UUID
    public let role: DemoDeviceRole
    public let watermarkID: String
    public let displayName: String
    public let shortName: String
    public let subtitle: String
    public let platform: DevicePlatform
    public let nativeSize: PixelSize
    public let isPermanentlyViewOnly: Bool
    public let session: DeviceSession
    /// 当前绑定的不可重绑定本地回放控制连接（只读观察连接状态与当次连接提交记录）。
    public var controlConnection: ReplayControlConnection
    /// PR 2 过渡期只读观察镜像（由 `controlConnection` 的 `onCommittedRecord` 回调单向镜像，供未修改的 `App/Flyn` 与既有测试读取累计回显，绝不作为发送路径；PR 3b 清理）。
    @available(*, deprecated, message: "PR 3b 将移除；请读取 controlConnection.committedRecords")
    public let transport: ReplayInputTransport
    public var orientation: VideoOrientation
    public var displayGroupID: String
    public var recoveryPhase: DeviceRecoveryPhase
    public var nextFrameID: UInt64
    /// 仅在初始化未产首帧或断线恢复未产首帧时为 `true`，确保仅在等待首帧的恢复流程中按既有已批准能力完成就绪，绝不借普通新帧覆盖显式 `disableControl`（P1-6 / P2-2）。
    internal var awaitingAutoControlEnableOnFirstFrame: Bool = false

    /// 是否处于冻结态（包含已掉线冻结与恢复中等待匹配新帧真实呈现两阶段）。
    public var isSimulatedDisconnected: Bool {
        get { recoveryPhase.isFrozen }
        set { recoveryPhase = newValue ? .disconnectedFrozen : .live }
    }

    public init(
        id: UUID,
        role: DemoDeviceRole,
        watermarkID: String,
        displayName: String,
        shortName: String? = nil,
        subtitle: String,
        platform: DevicePlatform,
        nativeSize: PixelSize,
        isPermanentlyViewOnly: Bool,
        session: DeviceSession,
        controlConnection: ReplayControlConnection,
        transport: ReplayInputTransport,
        orientation: VideoOrientation = .portrait0,
        displayGroupID: String,
        recoveryPhase: DeviceRecoveryPhase = .live,
        nextFrameID: UInt64 = 1
    ) {
        self.id = id
        self.role = role
        self.watermarkID = watermarkID
        self.displayName = displayName
        self.shortName = shortName ?? displayName
        self.subtitle = subtitle
        self.platform = platform
        self.nativeSize = nativeSize
        self.isPermanentlyViewOnly = isPermanentlyViewOnly
        self.session = session
        self.controlConnection = controlConnection
        self.transport = transport
        self.orientation = orientation
        self.displayGroupID = displayGroupID
        self.recoveryPhase = recoveryPhase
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
        let connectionEpoch: UInt64
        let geometryID: UInt64
        let owner: InputOwner
        let authorizationSequence: UInt64
        let scopeToken: InteractionScopeToken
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
    /// 应用级系统模态标志（与单窗 `activeModalsByWindow` 严格分离）：进入时同步全局撤权，退出时不自动恢复。
    public private(set) var isApplicationModalPresented: Bool = false
    public private(set) var globalInputTargetID: UUID? = nil
    public private(set) var isConsoleCollapsed: Bool = false
    /// 全局屏幕级窗口排布模式（`.tile` / `.focus` / `.overview`），直接驱动每屏独立无边框 `NSWindow.frame`。
    public private(set) var workspaceLayoutMode: WorkspaceLayoutMode = .tile
    public private(set) var focusedDeviceID: UUID? = nil
    public private(set) var preFocusLayoutMode: WorkspaceLayoutMode? = nil
    /// 画外底部设备名称胶囊显隐（仅改变透明度，视频位移严格 0 pt）。
    public private(set) var areCaptionsVisible: Bool = true
    /// 控制台每页排版容量配置（支持 3 或 4 台/页，绝不伪造不存在的设备）。
    public private(set) var pageCapacity: Int = 4
    /// 用户手动拖动或等比缩放后保留的设备窗实时工作区几何（③：开关 Option/显名/切焦点绝不重置，仅显式切布局模式或重排时清除）。
    public private(set) var manualDeviceFrames: [UUID: CGRect] = [:]
    /// 显式布局重排版本号（仅由用户主动点击/快捷键触发平铺/聚焦/总览/恢复全部时递增，绝不由 Option、显名或普通状态刷新触发）。
    public private(set) var explicitLayoutActionRevision: UInt64 = 0
    public private(set) var activeModalsByWindow: [WorkspaceWindowID: ActiveModalPresentation] = [:]
    public private(set) var windowModalSlots: [WorkspaceWindowID: WindowModalSlot] = [
        .console: WindowModalSlot(),
        .main: WindowModalSlot(),
        .secondary: WindowModalSlot()
    ]
    public private(set) var windowSessionGenerations: [WorkspaceWindowID: UInt64] = [
        .console: 1,
        .main: 1,
        .secondary: 1
    ]
    public private(set) var activePrecisionOverlay: ActivePrecisionOverlay? = nil
    public private(set) var globalInteractionEpoch: UInt64 = 0
    public private(set) var windowInteractionEpochs: [WorkspaceWindowID: UInt64] = [.console: 0, .main: 0, .secondary: 0]
    public private(set) var deviceInteractionEpochs: [UUID: UInt64] = [:]
    public private(set) var surfaceRebindEpochs: [UUID: UInt64] = [:]
    public var isOptionPressed: Bool = false
    public var isShiftPressed: Bool = false
    public var activeInspection: PrecisionInspection? = nil
    /// 控制台瞬态状态提示的单调版本权威状态（`WorkspaceViewModel` 与无头回归共用，严防旧回调/旧定时器覆写或误清）。
    public private(set) var consoleStatusBanner = ConsoleStatusBannerState()
    private var isSyncingConsoleBanner: Bool = false
    public private(set) var lastStatusMessage: String? = nil {
        didSet {
            guard !isSyncingConsoleBanner else { return }
            if let message = lastStatusMessage {
                let nextRevision = consoleStatusBanner.revision &+ 1
                consoleStatusBanner = ConsoleStatusBannerState(message: message, revision: nextRevision)
            } else if consoleStatusBanner.message != nil {
                let nextRevision = consoleStatusBanner.revision &+ 1
                consoleStatusBanner = ConsoleStatusBannerState(message: nil, revision: nextRevision)
            }
        }
    }

    /// 发布控制台状态提示并严格递增单调序号；若携带 `expectedRevision` 与当前序号不一致，拒绝迟到旧回调覆写。
    @discardableResult
    public func publishConsoleStatusBanner(
        _ message: String,
        expectedRevision: UInt64? = nil
    ) -> UInt64? {
        if let expectedRevision, expectedRevision != consoleStatusBanner.revision {
            return nil
        }
        let nextRevision = consoleStatusBanner.revision &+ 1
        isSyncingConsoleBanner = true
        consoleStatusBanner = ConsoleStatusBannerState(message: message, revision: nextRevision)
        lastStatusMessage = message
        isSyncingConsoleBanner = false
        return nextRevision
    }

    /// 清除控制台状态提示；若携带 `ifMatchingRevision` 与当前序号不一致，拒绝过期定时器误清后续新提示。
    @discardableResult
    public func clearConsoleStatusBanner(ifMatchingRevision revision: UInt64? = nil) -> Bool {
        if let revision, revision != consoleStatusBanner.revision {
            return false
        }
        guard consoleStatusBanner.message != nil || lastStatusMessage != nil else {
            return false
        }
        let nextRevision = consoleStatusBanner.revision &+ 1
        isSyncingConsoleBanner = true
        consoleStatusBanner = ConsoleStatusBannerState(message: nil, revision: nextRevision)
        lastStatusMessage = nil
        isSyncingConsoleBanner = false
        return true
    }

    /// 在「恢复全部」入队瞬间同步清理过时「已关闭」提示，消除关闭后立即恢复的残留帧。
    public func prepareRestoreAllDeviceWindowsSynchronously() {
        if let current = consoleStatusBanner.message, current.contains("已关闭") {
            _ = clearConsoleStatusBanner()
        }
    }

    /// 仅供无头并发屏障测试在 `grantInputAuthorization` 异步挂起点注入确定性屏障；生产环境保持 nil。
    public var onBeforeAuthorizationAwait: (@MainActor @Sendable () async -> Void)? = nil

    private var surfaceBindingsByDevice: [UUID: SurfaceBindingKey] = [:]
    /// 关闭并重开单设备窗口时记录的最小新帧门槛 `(sessionGeneration, minimumFrameID)`，确保重开后新帧到达前不显示或接受关闭前的旧画面。
    private var windowReopenFrameThresholds: [UUID: (sessionGeneration: UInt64, minimumFrameID: UInt64)] = [:]
    private var activePress: ActivePressMode? = nil
    private var selectionClickChainSuppression: (deviceID: UUID, authorizationSequence: UInt64)? = nil
    private let dragThresholdPoints: CGFloat = 6.0

    public var interactionEpoch: UInt64 {
        globalInteractionEpoch
    }

    public var activeModal: ActiveModalPresentation? {
        activeModalsByWindow[activeWindowID] ?? activeModalsByWindow.values.first
    }

    public var isModalOrPopoverPresented: Bool {
        isApplicationModalPresented || !activeModalsByWindow.isEmpty
    }

    /// 仅判断指定窗口自身的普通窗口弹层（Sheet / Popover），不与应用级系统模态混为一谈。
    public func isModalPresented(in windowID: WorkspaceWindowID) -> Bool {
        activeModalsByWindow[windowID] != nil
    }

    /// 指定窗口当前是否因应用失焦、应用级系统模态或本窗弹层而阻断交互。
    public func isInteractionBlocked(in windowID: WorkspaceWindowID) -> Bool {
        !isApplicationActive || isApplicationModalPresented || isModalPresented(in: windowID)
    }

    public func screenshotPreview(in windowID: WorkspaceWindowID) -> ScreenshotPreviewPresentation? {
        windowModalSlots[windowID]?.screenshot
    }

    public func isOfflineBoundaryPresented(in windowID: WorkspaceWindowID) -> Bool {
        windowModalSlots[windowID]?.isOfflineBoundaryPresented ?? false
    }

    public func windowSessionGeneration(for windowID: WorkspaceWindowID) -> UInt64 {
        windowSessionGenerations[windowID] ?? 1
    }

    public var isPrecisionPinned: Bool {
        get { windows[activeWindowID]?.isPrecisionPinned ?? false }
        set {
            var win = windowState(for: activeWindowID)
            win.isPrecisionPinned = newValue
            windows[activeWindowID] = win
        }
    }

    public func isPrecisionPinned(in windowID: WorkspaceWindowID) -> Bool {
        windows[windowID]?.isPrecisionPinned ?? false
    }

    public func isPrecisionActive(in windowID: WorkspaceWindowID) -> Bool {
        switch windowID {
        case .device:
            return isPrecisionPinned(in: windowID)
                || isPrecisionPinned(in: .console)
                || (isOptionPressed && (activeWindowID == windowID || activeWindowID == .console))
        case .console:
            return isPrecisionPinned(in: .console) || (isOptionPressed && activeWindowID == .console)
        case .main, .secondary:
            return isPrecisionPinned(in: windowID) || (isOptionPressed && activeWindowID == windowID)
        }
    }

    public var isPrecisionActive: Bool {
        isPrecisionActive(in: activeWindowID) || isPrecisionPinned(in: .console)
    }

    public func windowInteractionEpoch(for windowID: WorkspaceWindowID) -> UInt64 {
        windowInteractionEpochs[windowID] ?? 0
    }

    public func deviceInteractionEpoch(for deviceID: UUID) -> UInt64 {
        deviceInteractionEpochs[deviceID] ?? 0
    }

    public func surfaceRebindEpoch(for deviceID: UUID) -> UInt64 {
        surfaceRebindEpochs[deviceID] ?? 0
    }

    public func captureScopeToken(windowID: WorkspaceWindowID, deviceID: UUID? = nil) -> InteractionScopeToken {
        InteractionScopeToken(
            globalEpoch: globalInteractionEpoch,
            windowID: windowID,
            windowEpoch: windowInteractionEpoch(for: windowID),
            deviceID: deviceID,
            deviceEpoch: deviceID.map { deviceInteractionEpoch(for: $0) } ?? 0
        )
    }

    public func isScopeTokenValid(_ token: InteractionScopeToken) -> Bool {
        guard token.globalEpoch == globalInteractionEpoch else { return false }
        guard token.windowEpoch == windowInteractionEpoch(for: token.windowID) else { return false }
        if let deviceID = token.deviceID {
            guard token.deviceEpoch == deviceInteractionEpoch(for: deviceID) else { return false }
        }
        return true
    }

    public func clearPrecisionOverlayIfInactive() {
        if let overlay = activePrecisionOverlay, !isPrecisionActive(in: overlay.windowID) {
            activePrecisionOverlay = nil
            if overlay.windowID == .main || overlay.windowID == .console || overlay.windowID.isDeviceWindow {
                activeInspection = nil
            }
        }
        if !isPrecisionActive(in: .main) && !isPrecisionActive(in: .console) && activePrecisionOverlay == nil {
            activeInspection = nil
        }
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
            return "输入：未选中"
        }
        return "输入：\(target.shortName) · #\(target.receivedTapCount)"
    }

    /// 统一判定单台设备当前是否处于已断开状态（同时覆盖模拟掉线与底层 `DeviceSession` 连接/视频中断）。
    public func isDeviceDisconnected(_ dev: OfflineDemoDevice) -> Bool {
        if case .recoveringAwaitingPresentation = dev.recoveryPhase {
            return false
        }
        if dev.recoveryPhase == .disconnectedFrozen {
            return true
        }
        let snap = dev.session.currentSnapshot
        if !snap.isOnline {
            return true
        }
        if case .interrupted = snap.videoState {
            return true
        }
        return false
    }

    public func disconnectReason(for dev: OfflineDemoDevice) -> String? {
        guard isDeviceDisconnected(dev) else { return nil }
        let snap = dev.session.currentSnapshot
        if case .interrupted(let reason, _) = snap.videoState, !reason.isEmpty {
            return reason
        }
        if case .fault(let reason, _) = snap.controlState, !reason.isEmpty {
            return reason
        }
        if case .disabled(let reason) = snap.controlState, !snap.isOnline, !reason.isEmpty {
            return reason
        }
        return "连接已中断 · 等待恢复"
    }

    /// 控制台真实就绪/掉线设备计数摘要（本地回放语义无歧义，绝不伪造多余设备或虚假在线数）。
    public var onlineCountSummaryText: String {
        let disconnected = devices.filter { isDeviceDisconnected($0) }.count
        let recovering = devices.filter {
            if case .recoveringAwaitingPresentation = $0.recoveryPhase { return true }
            return false
        }.count
        let ready = devices.count - disconnected - recovering
        if disconnected == 0 && recovering == 0 {
            return "\(ready) 台就绪"
        }
        var parts: [String] = ["\(ready) 就绪"]
        if disconnected > 0 { parts.append("\(disconnected) 掉线") }
        if recovering > 0 { parts.append("\(recovering) 恢复中") }
        return parts.joined(separator: " · ")
    }

    public var closedDeviceWindowCount: Int {
        devices.filter { !isDeviceWindowOpen($0.id) }.count
    }

    public func isDeviceWindowOpen(_ deviceID: UUID) -> Bool {
        windows[.device(deviceID)]?.isOpen ?? true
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
        self.registry = DeviceRegistry(mainDisplayName: "主屏幕")
        self.inputRouter = InputRouter(clock: clock)

        let specs: [(role: DemoDeviceRole, watermark: String, name: String, shortName: String, subtitle: String, platform: DevicePlatform, size: PixelSize, viewOnly: Bool, display: String)] = [
            (.deviceA, "WM-A", "iPhone 15 Pro", "iPhone 15 Pro", "可控回放 · 演示 A", .iOS, PixelSize(width: 590, height: 1278), false, DisplayGroup.mainDisplayID),
            (.deviceB, "WM-B", "Pixel 9 Pro", "Pixel 9 Pro", "可控回放 · 演示 B", .android, PixelSize(width: 640, height: 1428), false, DisplayGroup.mainDisplayID),
            // ① 与原型 phones.js:6（iPhone Air 1260×2736）严格等比的半尺寸 630×1368，同宽下与 A 高差约 0.25%（≤ 2%）。
            (.deviceC, "WM-C", "iPhone Air（仅投屏）", "iPhone Air", "常驻仅投屏 · 演示 C", .iOS, PixelSize(width: 630, height: 1368), true, WorkspaceWindowID.secondaryDisplayID)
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
            let transportMirror = ReplayInputTransport(connected: true, clock: clock)
            let replayConnection = ReplayControlConnection(
                initiallyOpen: true,
                clock: clock,
                mirrorTarget: transportMirror
            )
            let session = DeviceSession(
                record: record,
                isViewOnly: spec.viewOnly,
                isPermanentlyViewOnly: spec.viewOnly,
                bindingRequired: false,
                authorizationPolicy: .explicitGrantRequired,
                requiresPresentationEvidence: true,
                initialCapabilities: spec.viewOnly ? .viewOnly() : .fullReplay,
                initialTier: .preview,
                activeOwner: .localUser,
                initialScreenLockState: .unlocked,
                clock: clock,
                initialConnection: replayConnection
            )
            inputRouter.register(session: session)
            created.append(
                OfflineDemoDevice(
                    id: record.id,
                    role: spec.role,
                    watermarkID: spec.watermark,
                    displayName: spec.name,
                    shortName: spec.shortName,
                    subtitle: spec.subtitle,
                    platform: spec.platform,
                    nativeSize: spec.size,
                    isPermanentlyViewOnly: spec.viewOnly,
                    session: session,
                    controlConnection: replayConnection,
                    transport: transportMirror,
                    orientation: .portrait0,
                    displayGroupID: spec.display
                )
            )
        }

        self.devices = created
        var initialWindows: [WorkspaceWindowID: WindowViewportState] = [
            .console: WindowViewportState(windowID: .console, isOpen: true, layoutMode: .tile, soloDeviceID: nil, browsedDeviceID: created[0].id, zoomScale: 1.0),
            .main: WindowViewportState(windowID: .main, isOpen: true, layoutMode: .tile, soloDeviceID: nil, browsedDeviceID: created[0].id, zoomScale: 1.0),
            .secondary: WindowViewportState(windowID: .secondary, isOpen: true, layoutMode: .tile, soloDeviceID: nil, browsedDeviceID: created[2].id, zoomScale: 1.0)
        ]
        for dev in created {
            let winID = WorkspaceWindowID.device(dev.id)
            initialWindows[winID] = WindowViewportState(windowID: winID, isOpen: true, layoutMode: .tile, soloDeviceID: nil, browsedDeviceID: dev.id, zoomScale: 1.0)
            self.windowModalSlots[winID] = WindowModalSlot()
            self.windowSessionGenerations[winID] = 1
            self.windowInteractionEpochs[winID] = 0
        }
        self.windows = initialWindows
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
                let permitSnap = dev.session.currentPermitSnapshot
                _ = await dev.session.enableControl(
                    capabilities: nil,
                    expectedSession: permitSnap.session,
                    expectedConnectionEpoch: permitSnap.connectionEpoch
                )
                devices[index].awaitingAutoControlEnableOnFirstFrame = !dev.session.currentPermitSnapshot.controlReady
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
        switch windowID {
        case .console:
            return devices
        case .device(let id):
            return devices.filter { $0.id == id }
        case .main, .secondary:
            let displayID = windowID.displayGroupID
            return devices.filter { $0.displayGroupID == displayID }
        }
    }

    /// 计算单台设备窗口当前有效视频宽高比（优先使用实时显示帧或会话最新帧尺寸，回退至结合旋转方向的原生分辨率）。
    public func effectiveVideoAspectRatio(
        for deviceID: UUID,
        displayedFrame: FrameSnapshot? = nil
    ) -> Double {
        if let displayedFrame, displayedFrame.session.deviceID == deviceID, displayedFrame.sourceSize.isValid {
            return displayedFrame.displayContentPixelSize.aspectRatio
        }
        guard let dev = device(withID: deviceID) else { return 1.0 }
        if let latest = dev.session.currentSnapshot.latestFrame, latest.sourceSize.isValid {
            return latest.displayContentPixelSize.aspectRatio
        }
        let fallbackSize = dev.orientation.isLandscapeRotation ? dev.nativeSize.swapped : dev.nativeSize
        return fallbackSize.aspectRatio
    }

    /// 校验候选帧是否满足该设备窗口当前会话代次与关闭重开后的新帧门槛。
    public func isFrameEligibleForCurrentWindowSession(_ frame: FrameSnapshot, deviceID: UUID) -> Bool {
        guard let dev = device(withID: deviceID) else { return false }
        let currentSession = dev.session.currentSnapshot.session
        guard frame.session == currentSession else {
            return false
        }
        if let threshold = windowReopenFrameThresholds[deviceID] {
            if frame.session.generation < threshold.sessionGeneration {
                return false
            }
            if frame.session.generation == threshold.sessionGeneration,
               frame.frameID < threshold.minimumFrameID {
                return false
            }
        }
        return true
    }

    /// 生成原生设备窗口实际使用的呈现状态投影（关联设备身份、可见帧来源及断线/恢复/等待首帧提示）。
    public func windowPresentationState(
        for deviceID: UUID,
        slotFrame: FrameSnapshot? = nil,
        hasExplicitSlotSnapshot: Bool = false
    ) -> DeviceWindowPresentationState? {
        guard let dev = device(withID: deviceID) else { return nil }
        let winID = WorkspaceWindowID.device(deviceID)
        let isOpen = isDeviceWindowOpen(deviceID)
        let snap = dev.session.currentSnapshot
        let isTarget = (globalInputTargetID == dev.id) && !dev.isPermanentlyViewOnly && !snap.isViewOnly

        let connectionState: DeviceWindowConnectionState
        if case .recoveringAwaitingPresentation = dev.recoveryPhase {
            connectionState = .recovering
        } else if isDeviceDisconnected(dev) {
            connectionState = .disconnected
        } else if dev.isPermanentlyViewOnly || snap.isViewOnly {
            connectionState = .viewOnly
        } else {
            connectionState = .live
        }

        let candidateFrame: FrameSnapshot? = hasExplicitSlotSnapshot ? slotFrame : snap.latestFrame
        let visibleFrame: FrameSnapshot?
        if isOpen, let candidateFrame, isFrameEligibleForCurrentWindowSession(candidateFrame, deviceID: deviceID) {
            visibleFrame = candidateFrame
        } else {
            visibleFrame = nil
        }
        let awaitingFresh = isOpen && (visibleFrame == nil) && (connectionState != .disconnected)

        let showsDisconnected = isOpen && (connectionState == .disconnected)
        let overlayTitle: String? = showsDisconnected ? "\(dev.shortName) 已断开" : nil
        let overlayDetail: String? = showsDisconnected ? disconnectReason(for: dev) : nil

        let badgeText: String?
        let winTitle: String
        let a11yValue: String
        switch connectionState {
        case .disconnected:
            badgeText = "已断开"
            winTitle = "Flyn · \(dev.shortName)（已断开）"
            a11yValue = "\(dev.shortName) 已断开"
        case .recovering:
            badgeText = "恢复中"
            winTitle = "Flyn · \(dev.shortName)（恢复中）"
            a11yValue = "\(dev.shortName) 恢复中"
        case .viewOnly:
            badgeText = "仅投屏"
            winTitle = "Flyn · \(dev.shortName)（仅投屏）"
            a11yValue = "仅投屏"
        case .live:
            badgeText = nil
            winTitle = "Flyn · \(dev.shortName)"
            a11yValue = "已接收 \(dev.receivedTapCount) 次点击"
        }

        let forcedCaption = areCaptionsVisible
            || isTarget
            || connectionState == .viewOnly
            || connectionState == .disconnected
            || connectionState == .recovering
            || isConsoleCollapsed
            || isShiftPressed

        return DeviceWindowPresentationState(
            windowID: winID,
            deviceID: dev.id,
            deviceDisplayName: dev.displayName,
            deviceShortName: dev.shortName,
            watermarkID: dev.watermarkID,
            isWindowOpen: isOpen,
            isInputTarget: isTarget,
            connectionState: connectionState,
            displayedFrame: visibleFrame,
            isAwaitingFreshFrame: awaitingFresh,
            showsDisconnectedOverlay: showsDisconnected,
            disconnectOverlayTitle: overlayTitle,
            disconnectOverlayDetail: overlayDetail,
            statusBadgeText: badgeText,
            windowTitle: winTitle,
            isCaptionPillForcedVisible: forcedCaption,
            accessibilityStatusValue: a11yValue
        )
    }

    /// 计算当前工作区在给定屏幕可见工作区中的真实多窗口布局（1 独立浮窗控制台 + N 独立无边框设备窗）。
    /// - 注意（① & ③）：
    ///   - 窗口几何与用户内容缩放彻底分离：`DeviceInput.userScale` 恒为 `1.0`，内容缩放绝不反推外窗尺寸；
    ///   - 自动合并 `manualDeviceFrames`，确保开关 Option、切换显名或状态刷新绝不重置手动拖放/缩窗位置，
    ///     且外部 Option HUD 基于合并后的实时设备窗坐标计算避让。
    public func computeDesktopLayout(
        screenVisibleRect: CGRect,
        consoleCustomOrigin: CGPoint? = nil
    ) -> DesktopWindowLayout {
        let deviceInputs = devices.map { dev -> DesktopWindowLayoutEngine.DeviceInput in
            let winState = windowState(for: .device(dev.id))
            return DesktopWindowLayoutEngine.DeviceInput(
                id: dev.id,
                displayAspectRatio: effectiveVideoAspectRatio(for: dev.id),
                isOpen: winState.isOpen,
                userScale: 1.0
            )
        }
        let precisionDeviceID: UUID? = {
            if let activeDeviceID = activeWindowID.deviceID, isPrecisionActive(in: .device(activeDeviceID)) {
                return activeDeviceID
            }
            if let pinned = devices.first(where: { isPrecisionPinned(in: .device($0.id)) }) {
                return pinned.id
            }
            return activePrecisionOverlay?.deviceID
        }()
        return DesktopWindowLayoutEngine.computeLayout(
            screenVisibleRect: screenVisibleRect,
            layoutMode: workspaceLayoutMode,
            focusedDeviceID: focusedDeviceID ?? globalInputTargetID,
            devices: deviceInputs,
            isConsoleCollapsed: isConsoleCollapsed,
            captionsVisible: areCaptionsVisible || isShiftPressed,
            precisionOverlayDeviceID: precisionDeviceID,
            consoleCustomOrigin: consoleCustomOrigin,
            manualDeviceFrames: manualDeviceFrames
        )
    }

    public func windowState(for windowID: WorkspaceWindowID) -> WindowViewportState {
        windows[windowID] ?? WindowViewportState(windowID: windowID)
    }

    public func currentSurfaceBinding(for deviceID: UUID) -> SurfaceBindingKey? {
        surfaceBindingsByDevice[deviceID]
    }

    // MARK: - 画布绑定与真实呈现回执（FLYN-005 / P0-3 / P1-1）

    /// 同步原子绑定或重绑设备到具体窗口画布（P0-3）：
    /// 必须在 `MetalVideoRenderer.rebind(...)` 与开启 `MTKView` 绘制之前同步调用，
    /// 立即使旧呈现凭据、旧授权与旧按压失效，并写入新 `SurfaceBindingKey`。
    @discardableResult
    public func bindSurfaceSynchronously(
        windowID: WorkspaceWindowID,
        surfaceID: UUID,
        bindingGeneration: UInt64,
        deviceID: UUID
    ) -> SurfaceBindingKey {
        // 仅递增单设备代次（②A），避免重绑设备 B 或 C 误打断设备 A 的活跃按压。
        deviceInteractionEpochs[deviceID, default: 0] &+= 1
        let key = SurfaceBindingKey(
            windowID: windowID.rawValue,
            surfaceID: surfaceID,
            bindingGeneration: bindingGeneration,
            deviceID: deviceID
        )
        surfaceBindingsByDevice[deviceID] = key
        invalidateActivePressIfMatches(deviceID: deviceID)
        if let dev = device(withID: deviceID) {
            if globalInputTargetID == deviceID {
                revokeGlobalInputTargetSynchronously(
                    reason: "画布同步重绑，清空呈现凭据并撤销输入授权",
                    endActiveGestureIfTrusted: true
                )
            }
            dev.session.bindSurfaceSynchronously(key)
        }
        return key
    }

    /// 绑定或重绑设备到具体窗口画布（先同步失效再对齐 actor 状态）。
    @discardableResult
    public func bindSurface(
        windowID: WorkspaceWindowID,
        surfaceID: UUID,
        bindingGeneration: UInt64,
        deviceID: UUID
    ) async -> SurfaceBindingKey {
        let key = bindSurfaceSynchronously(
            windowID: windowID,
            surfaceID: surfaceID,
            bindingGeneration: bindingGeneration,
            deviceID: deviceID
        )
        if let dev = device(withID: deviceID) {
            await dev.session.bindSurface(key)
        }
        return key
    }

    /// 接收真实绘制/上屏回调产生的呈现回执，严格核验本窗本画布本次绑定、真实 `presentedAt` 与单调帧序。
    /// 若设备正处于 `.recoveringAwaitingPresentation(targetGeneration:)`，仅当匹配新代次与当前绑定的新帧真实呈现后才解除冻结。
    @discardableResult
    public func receivePresentationReceipt(_ receipt: PresentationReceipt) async -> Bool {
        guard let idx = devices.firstIndex(where: { $0.id == receipt.binding.deviceID }) else {
            return false
        }
        let dev = devices[idx]
        if let threshold = windowReopenFrameThresholds[dev.id] {
            if receipt.session.generation < threshold.sessionGeneration {
                return false
            }
            if receipt.session.generation == threshold.sessionGeneration,
               receipt.frameID < threshold.minimumFrameID {
                return false
            }
        }
        guard surfaceBindingsByDevice[dev.id] == receipt.binding else {
            _ = await dev.session.recordPresentation(receipt)
            return false
        }
        let accepted = await dev.session.recordPresentation(receipt)
        if accepted,
           case .recoveringAwaitingPresentation(let targetGeneration) = devices[idx].recoveryPhase,
           receipt.session.generation == targetGeneration {
            devices[idx].recoveryPhase = .live
            timeline.record(
                deviceID: dev.id,
                sessionGeneration: targetGeneration,
                category: "FaultInjection",
                level: .info,
                message: "\(dev.watermarkID) 新代次 #\(targetGeneration) 真实呈现完成，已解除冻结（需重新点击选定）"
            )
            lastStatusMessage = "\(dev.displayName) 新帧已真实呈现并解除冻结，请重新点击选定"
        }
        return accepted
    }

    /// 推送一帧新元数据（模拟后台帧生产，仅记录生产时间，严禁伪造 presentedAt）。
    /// 当设备处于 `.disconnectedFrozen` 时拒收旧代次帧；处于 `.recoveringAwaitingPresentation` 时允许推送新代次帧以完成解冻呈现。
    @discardableResult
    public func ingestGeneratedFrame(
        for deviceID: UUID,
        orientation: VideoOrientation? = nil,
        sourceSize: PixelSize? = nil,
        activeCrop: NormalizedRect = .full,
        frameTag: String? = nil,
        explicitFrameID: UInt64? = nil,
        generatedAtNanoseconds: UInt64? = nil
    ) async -> FrameSnapshot? {
        guard let idx = devices.firstIndex(where: { $0.id == deviceID }) else { return nil }
        guard devices[idx].recoveryPhase != .disconnectedFrozen else { return nil }
        let dev = devices[idx]
        let key = await dev.session.currentSessionKey()
        let fid: UInt64
        if let explicitFrameID {
            fid = explicitFrameID
            if explicitFrameID >= devices[idx].nextFrameID {
                devices[idx].nextFrameID = explicitFrameID &+ 1
            }
        } else {
            fid = devices[idx].nextFrameID
            devices[idx].nextFrameID &+= 1
        }
        let targetOrientation = orientation ?? dev.orientation
        let targetSize = sourceSize ?? dev.nativeSize
        devices[idx].orientation = targetOrientation
        let accepted = await dev.session.acceptFrameMetadata(
            session: key,
            frameID: fid,
            sourceSize: targetSize,
            orientation: targetOrientation,
            activeCrop: activeCrop,
            frameTag: frameTag,
            receivedAtNanoseconds: generatedAtNanoseconds ?? clock.nowNanoseconds()
        )
        if accepted != nil,
           !dev.isPermanentlyViewOnly,
           devices[idx].awaitingAutoControlEnableOnFirstFrame {
            let permitSnap = dev.session.currentPermitSnapshot
            // R3 P1-5 / R4 P1-2：在权威锁内原子核对控制态仍为 `.awaitingBinding` 且 `stateRevision` 未被并发 `disableControl` 推进；
            // 若等待期间已被显式 `disableControl` 切入 `.disabled`、进入 `.fault` 或已经 `.ready`，绝不覆盖并清除等待标记。
            if case .awaitingBinding = permitSnap.controlState {
                let applied: Bool
                if case .recoveringAwaitingPresentation = devices[idx].recoveryPhase {
                    applied = await dev.session.markRecovered(
                        controlReady: true,
                        capabilities: nil,
                        expectedSession: permitSnap.session,
                        expectedConnectionEpoch: permitSnap.connectionEpoch,
                        expectedStateRevision: permitSnap.stateRevision,
                        requireAwaitingBinding: true
                    )
                } else {
                    applied = await dev.session.enableControl(
                        capabilities: nil,
                        expectedSession: permitSnap.session,
                        expectedConnectionEpoch: permitSnap.connectionEpoch,
                        expectedStateRevision: permitSnap.stateRevision,
                        requireAwaitingBinding: true
                    )
                }
                if applied || dev.session.currentPermitSnapshot.controlReady {
                    devices[idx].awaitingAutoControlEnableOnFirstFrame = false
                } else if case .awaitingBinding = dev.session.currentPermitSnapshot.controlState {
                    // 仍处于等待核对态（例如因其它并发非禁控变更导致版本推进），保持等待标记。
                } else {
                    devices[idx].awaitingAutoControlEnableOnFirstFrame = false
                }
            } else {
                devices[idx].awaitingAutoControlEnableOnFirstFrame = false
            }
        }
        return accepted
    }

    // MARK: - 撤权、弹层归属、焦点与窗口生命周期（FLYN-004 / FLYN-005 / P0-R2-1 / P1-R2-2）

    /// 设置或关闭单窗通用弹层/面板（按窗口隔离归属）：
    /// - 打开弹层时同步推进该窗口代次、撤销全局输入权并阻断该归属窗的画布指针与快捷键；
    /// - 关闭时不自动恢复输入权；传 `nil` 清空全部单窗弹层（或用 `dismissModal(in:)` 仅关闭单窗弹层）。
    public func setModalPresentation(_ modal: ActiveModalPresentation?) {
        if let modal {
            var slot = windowModalSlots[modal.ownerWindow] ?? WindowModalSlot()
            slot.adHocModal = modal
            windowModalSlots[modal.ownerWindow] = slot
            syncWindowModalState(for: modal.ownerWindow)
            enterWindowModalSideEffects(in: modal.ownerWindow, reason: "打开弹层（\(modal.kind.rawValue) · \(modal.ownerWindow.rawValue)）")
        } else {
            windowModalSlots[.main] = WindowModalSlot()
            windowModalSlots[.secondary] = WindowModalSlot()
            activeModalsByWindow.removeAll()
        }
    }

    public func dismissModal(in windowID: WorkspaceWindowID) {
        var slot = windowModalSlots[windowID] ?? WindowModalSlot()
        slot.adHocModal = nil
        windowModalSlots[windowID] = slot
        syncWindowModalState(for: windowID)
    }

    /// 发起按窗口 + 唯一呈现标识的内存截图请求（R3 ②）：
    /// 绑定当前 `windowSessionGeneration`，以便在窗口关闭/重开或被新请求替换后过滤迟到异步完成。
    public func beginScreenshotCapture(
        of deviceID: UUID,
        in windowID: WorkspaceWindowID,
        presentationID: UUID = UUID()
    ) -> PendingScreenshotToken? {
        if (windowID == .secondary || windowID.isDeviceWindow) && !windowState(for: windowID).isOpen {
            return nil
        }
        guard let dev = device(withID: deviceID) else { return nil }
        let gen = windowSessionGeneration(for: windowID)
        var slot = windowModalSlots[windowID] ?? WindowModalSlot()
        slot.activeScreenshotTokenID = presentationID
        windowModalSlots[windowID] = slot
        return PendingScreenshotToken(
            presentationID: presentationID,
            ownerWindow: windowID,
            windowSessionGeneration: gen,
            deviceID: deviceID,
            deviceName: dev.displayName
        )
    }

    /// 完成并呈现内存截图预览（R3 ②）：
    /// 严格校验窗口仍开、窗口会话代次未变且仍是当前最新请求令牌；过时/迟到完成幂等丢弃，绝不覆写新图或复活旧阻断。
    @discardableResult
    public func completeScreenshotCapture(
        _ token: PendingScreenshotToken,
        snapshot: FrameSnapshot
    ) -> ScreenshotPreviewPresentation? {
        if (token.ownerWindow == .secondary || token.ownerWindow.isDeviceWindow) && !windowState(for: token.ownerWindow).isOpen {
            return nil
        }
        guard windowSessionGeneration(for: token.ownerWindow) == token.windowSessionGeneration else {
            return nil
        }
        var slot = windowModalSlots[token.ownerWindow] ?? WindowModalSlot()
        guard slot.activeScreenshotTokenID == token.presentationID else {
            return nil
        }
        let presentation = ScreenshotPreviewPresentation(
            id: token.presentationID,
            ownerWindow: token.ownerWindow,
            windowSessionGeneration: token.windowSessionGeneration,
            deviceID: token.deviceID,
            deviceName: token.deviceName,
            snapshot: snapshot
        )
        slot.screenshot = presentation
        windowModalSlots[token.ownerWindow] = slot
        syncWindowModalState(for: token.ownerWindow)
        enterWindowModalSideEffects(in: token.ownerWindow, reason: "打开内存截图预览（\(token.ownerWindow.rawValue)）")
        return presentation
    }

    /// 同步一步呈现内存截图预览（复用 `beginScreenshotCapture` + `completeScreenshotCapture` 同一生产状态机）。
    @discardableResult
    public func presentScreenshot(
        of deviceID: UUID,
        snapshot: FrameSnapshot,
        in windowID: WorkspaceWindowID,
        presentationID: UUID = UUID()
    ) -> ScreenshotPreviewPresentation? {
        guard let token = beginScreenshotCapture(of: deviceID, in: windowID, presentationID: presentationID) else {
            return nil
        }
        return completeScreenshotCapture(token, snapshot: snapshot)
    }

    /// 按窗口 + 本次呈现标识（`presentationID`）关闭内存截图预览（R3 ②）：
    /// 迟到关闭、重复关闭或 ID 不匹配时严格幂等忽略，绝不误伤同窗新预览、同窗其他弹层或另一窗口。
    @discardableResult
    public func dismissScreenshot(in windowID: WorkspaceWindowID, presentationID: UUID) -> Bool {
        var slot = windowModalSlots[windowID] ?? WindowModalSlot()
        var didChange = false
        if slot.screenshot?.id == presentationID {
            slot.screenshot = nil
            didChange = true
        }
        if slot.activeScreenshotTokenID == presentationID {
            slot.activeScreenshotTokenID = nil
            didChange = true
        }
        guard didChange else { return false }
        windowModalSlots[windowID] = slot
        syncWindowModalState(for: windowID)
        return true
    }

    /// 按窗口打开离线边界说明弹窗（与同窗截图槽位独立并存）。
    public func presentOfflineBoundaryInfo(in windowID: WorkspaceWindowID) {
        if (windowID == .secondary || windowID.isDeviceWindow) && !windowState(for: windowID).isOpen {
            return
        }
        var slot = windowModalSlots[windowID] ?? WindowModalSlot()
        slot.isOfflineBoundaryPresented = true
        windowModalSlots[windowID] = slot
        syncWindowModalState(for: windowID)
        enterWindowModalSideEffects(in: windowID, reason: "打开离线隔离边界说明（\(windowID.rawValue)）")
    }

    /// 按窗口关闭离线边界说明弹窗：若同窗仍有截图预览，不误清截图弹层阻断。
    public func dismissOfflineBoundaryInfo(in windowID: WorkspaceWindowID) {
        var slot = windowModalSlots[windowID] ?? WindowModalSlot()
        guard slot.isOfflineBoundaryPresented else { return }
        slot.isOfflineBoundaryPresented = false
        windowModalSlots[windowID] = slot
        syncWindowModalState(for: windowID)
    }

    /// 设置系统应用级模态状态（R3 ③，与普通窗口 Sheet 严格分离）：
    /// - 进入应用级模态（即便 `isApplicationActive == true`）立即同步全局撤权并推进 `globalInteractionEpoch`；
    /// - 退出应用级模态时清除标志并推进代次，绝不自动恢复输入权。
    public func setApplicationModalPresentedSynchronously(_ presented: Bool) {
        let changed = (isApplicationModalPresented != presented)
        isApplicationModalPresented = presented
        if presented {
            revokeGlobalInputTargetSynchronously(
                reason: "进入应用级系统模态",
                endActiveGestureIfTrusted: true,
                bumpGlobalEpoch: true
            )
        } else if changed {
            globalInteractionEpoch &+= 1
        }
    }

    /// 普通窗口 Sheet 副作用（R4-C1，严格限定在所属窗口作用域）：
    /// - 仅递增 `windowInteractionEpochs[windowID]`（绝不递增 `globalInteractionEpoch`）；
    /// - 仅取消属于 `windowID` 的按压；
    /// - 仅当当前全局输入目标属于 `windowID` 或当前活动窗正是 `windowID` 时才撤销该目标授权（且 `bumpGlobalEpoch: false`），
    ///   绝不在主窗持续激活且无切窗/无显式选 C 时因副窗局部 Sheet 跨窗误撤主窗 A。
    private func enterWindowModalSideEffects(in windowID: WorkspaceWindowID, reason: String) {
        windowInteractionEpochs[windowID, default: 0] &+= 1
        cancelActivePress(in: windowID)
        let targetBelongsToWindow: Bool = {
            switch windowID {
            case .device(let id):
                return globalInputTargetID == id
            case .console:
                return activeWindowID == .console
            case .main, .secondary:
                return globalInputTargetDevice?.displayGroupID == windowID.displayGroupID
            }
        }()
        if targetBelongsToWindow || activeWindowID == windowID {
            revokeGlobalInputTargetSynchronously(
                reason: reason,
                endActiveGestureIfTrusted: true,
                bumpGlobalEpoch: false
            )
        }
        if activePrecisionOverlay?.windowID == windowID {
            activePrecisionOverlay = nil
            if windowID == .main || windowID == .console {
                activeInspection = nil
            }
        }
    }

    private func syncWindowModalState(for windowID: WorkspaceWindowID) {
        let slot = windowModalSlots[windowID] ?? WindowModalSlot()
        if let screenshot = slot.screenshot {
            activeModalsByWindow[windowID] = ActiveModalPresentation(
                id: screenshot.id,
                ownerWindow: windowID,
                kind: .popover
            )
        } else if slot.isOfflineBoundaryPresented {
            activeModalsByWindow[windowID] = ActiveModalPresentation(
                ownerWindow: windowID,
                kind: .onboarding
            )
        } else if let adHoc = slot.adHocModal {
            activeModalsByWindow[windowID] = adHoc
        } else {
            activeModalsByWindow.removeValue(forKey: windowID)
        }
    }

    /// 同步立即撤销当前全局输入目标授权（用于切副窗、点 C、进总览、打开弹层、应用失焦、掉线、单机切目标等场景）。
    /// - Parameter bumpGlobalEpoch: 外部/抢占撤权传 `true` 以作废队列中所有抢占前入队的旧事件；
    ///   正常队列内首击切目标时传 `false`（仅撤销旧设备许可并递增旧设备单路代次，不误杀同序列合法后续抬起/点击）。
    public func revokeGlobalInputTargetSynchronously(
        reason: String,
        endActiveGestureIfTrusted: Bool = true,
        bumpGlobalEpoch: Bool = true
    ) {
        if bumpGlobalEpoch {
            globalInteractionEpoch &+= 1
        }
        activePress = nil
        selectionClickChainSuppression = nil
        let targetID = globalInputTargetID
        globalInputTargetID = nil
        inputRouter.selectDevice(nil)
        activeInspection = nil
        activePrecisionOverlay = nil
        if let targetID, let dev = device(withID: targetID) {
            deviceInteractionEpochs[targetID, default: 0] &+= 1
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
    }

    public func revokeGlobalInputTarget(
        reason: String,
        endActiveGestureIfTrusted: Bool = true
    ) async {
        revokeGlobalInputTargetSynchronously(
            reason: reason,
            endActiveGestureIfTrusted: endActiveGestureIfTrusted
        )
    }

    /// 同步更新活动窗口（① / P0-R2-1 / 独立无边框窗口模型）：
    /// - 切换至 `.secondary`、仅投屏设备窗（`.device(C)`）或另一台不同设备的独立窗时，立即同步撤权旧目标并推进 `globalInteractionEpoch`；
    /// - 切换至独立控制台窗 `.console` 时取消未完成按压并推进 `globalInteractionEpoch`，保留目标引用供控制台操作按钮（旋转/截图/聚焦）响应，
    ///   绝不自动授予新输入权。
    public func setActiveWindowSynchronously(_ windowID: WorkspaceWindowID) {
        let previous = activeWindowID
        if previous != windowID {
            globalInteractionEpoch &+= 1
        }
        activeWindowID = windowID
        switch windowID {
        case .secondary:
            revokeGlobalInputTargetSynchronously(reason: "切换至副窗口（仅投屏工作区）", endActiveGestureIfTrusted: true)
        case .device(let deviceID):
            if let dev = device(withID: deviceID), (dev.isPermanentlyViewOnly || dev.session.currentSnapshot.isViewOnly) {
                revokeGlobalInputTargetSynchronously(reason: "切换至仅投屏设备窗口（\(dev.shortName)）", endActiveGestureIfTrusted: true)
            } else if let currentTarget = globalInputTargetID, currentTarget != deviceID {
                revokeGlobalInputTargetSynchronously(reason: "切换至另一台独立设备窗口", endActiveGestureIfTrusted: true)
            } else if previous != windowID {
                activePress = nil
            }
            if activePrecisionOverlay?.windowID != windowID {
                activePrecisionOverlay = nil
            }
        case .console:
            if previous != windowID {
                activePress = nil
                if activePrecisionOverlay?.windowID != windowID {
                    activePrecisionOverlay = nil
                }
            }
        case .main:
            if previous != windowID {
                activePress = nil
                if activePrecisionOverlay?.windowID != windowID {
                    activePrecisionOverlay = nil
                }
                if !isPrecisionActive(in: .main) {
                    activeInspection = nil
                }
            }
        }
    }

    /// 窗口激活切换：切到副窗立即同步取消手势并撤权；回到主窗不自动恢复先前输入权。
    public func activateWindow(_ windowID: WorkspaceWindowID) async {
        setActiveWindowSynchronously(windowID)
    }

    /// 同步更新应用激活态（① / P0-R2-1）：失焦瞬间置 `isApplicationActive = false` 并撤权；
    /// 失焦再重聚焦时亦推进 `globalInteractionEpoch`，防止失焦前入队的旧事件复活。
    public func setApplicationActiveSynchronously(_ active: Bool) {
        let changed = (isApplicationActive != active)
        isApplicationActive = active
        if !active {
            revokeGlobalInputTargetSynchronously(reason: "应用失焦", endActiveGestureIfTrusted: true)
        } else if changed {
            globalInteractionEpoch &+= 1
        }
    }

    /// 应用失焦或重获焦点：失焦立即同步取消手势并撤权，重获焦点不自动恢复。
    public func setApplicationActive(_ active: Bool) async {
        setApplicationActiveSynchronously(active)
    }

    /// 供协调器同步抢占入口在入队瞬间立即失效旧指针/旧快捷键（P0-R2-1）。
    public func prepareLayoutModeSynchronously(_ mode: WorkspaceLayoutMode, in windowID: WorkspaceWindowID) {
        windowInteractionEpochs[windowID, default: 0] &+= 1
        cancelActivePress(in: windowID)
        if mode == .overview {
            var state = windowState(for: windowID)
            state.layoutMode = .overview
            state.soloDeviceID = nil
            state.preSoloLayoutMode = nil
            windows[windowID] = state
            if windowID == .main || globalInputTargetDevice?.displayGroupID == windowID.displayGroupID {
                revokeGlobalInputTargetSynchronously(reason: "进入总览模式（同步抢占撤权）", endActiveGestureIfTrusted: true)
            }
        }
    }

    /// 供协调器单机切换同步抢占入口立即推进该窗代次并撤权（P0-R2-1）。
    public func prepareToggleSoloSynchronously(in windowID: WorkspaceWindowID) {
        windowInteractionEpochs[windowID, default: 0] &+= 1
        cancelActivePress(in: windowID)
        revokeGlobalInputTargetSynchronously(reason: "单机放大切换（同步抢占撤权）", endActiveGestureIfTrusted: true)
    }

    // MARK: - 独立无边框单设备窗口生命周期与全局屏幕排布（平铺 / 聚焦 / 总览）

    /// 关闭单台设备的独立无边框原生窗口：
    /// - 仅关闭该设备窗、清空其弹层与画布绑定凭据并递增其会话窗代次；
    /// - 若该设备是当前全局输入目标则同步撤权；
    /// - 绝不重置任何设备（含被关设备自身与其余设备）的会话、代次或累计计数。
    public func closeDeviceWindow(_ deviceID: UUID) async {
        let winID = WorkspaceWindowID.device(deviceID)
        var state = windowState(for: winID)
        guard state.isOpen else { return }

        windowInteractionEpochs[winID, default: 0] &+= 1
        windowSessionGenerations[winID, default: 1] &+= 1
        state.isOpen = false
        state.soloDeviceID = nil
        state.preSoloLayoutMode = nil
        windows[winID] = state

        windowModalSlots[winID] = WindowModalSlot()
        activeModalsByWindow.removeValue(forKey: winID)
        if activePrecisionOverlay?.windowID == winID {
            activePrecisionOverlay = nil
        }

        if globalInputTargetID == deviceID {
            revokeGlobalInputTargetSynchronously(reason: "关闭当前目标设备窗口", endActiveGestureIfTrusted: true)
        }
        advanceWindowReopenFrameThreshold(for: deviceID)
        clearDevicePresentationForRebindSynchronously(deviceID)

        if focusedDeviceID == deviceID {
            focusedDeviceID = devices.first(where: { $0.id != deviceID && isDeviceWindowOpen($0.id) })?.id
            if focusedDeviceID == nil && workspaceLayoutMode == .focus {
                workspaceLayoutMode = preFocusLayoutMode ?? .tile
                preFocusLayoutMode = nil
            }
        }
        if activeWindowID == winID {
            setActiveWindowSynchronously(.console)
        }

        if let dev = device(withID: deviceID) {
            timeline.record(
                deviceID: dev.id,
                sessionGeneration: dev.session.currentSnapshot.session.generation,
                category: "WindowLifecycle",
                level: .info,
                message: "独立设备窗已关闭（\(dev.shortName)），会话代次与累计计数均未重置"
            )
            lastStatusMessage = "已关闭 \(dev.shortName) 窗口，可在控制台随时恢复"
        }
    }

    /// 重新打开单台设备的独立无边框原生窗口：
    /// - 递增窗口会话代次并清理关闭前的旧绑定/旧弹层，拒收关窗前迟到回执与迟到截图；
    /// - 绝不重置任何设备会话、代次或累计计数，也绝不自动授予输入权。
    public func reopenDeviceWindow(_ deviceID: UUID, isColdStart: Bool = false) async {
        let winID = WorkspaceWindowID.device(deviceID)
        var state = windowState(for: winID)
        if state.isOpen {
            if !isColdStart, let current = consoleStatusBanner.message, current.contains("已关闭") {
                _ = clearConsoleStatusBanner()
            }
            return
        }

        windowInteractionEpochs[winID, default: 0] &+= 1
        windowSessionGenerations[winID, default: 1] &+= 1
        windowModalSlots[winID] = WindowModalSlot()
        activeModalsByWindow.removeValue(forKey: winID)
        state.isOpen = true
        windows[winID] = state

        advanceWindowReopenFrameThreshold(for: deviceID)
        clearDevicePresentationForRebindSynchronously(deviceID)

        if let dev = device(withID: deviceID), !isColdStart {
            timeline.record(
                deviceID: dev.id,
                sessionGeneration: dev.session.currentSnapshot.session.generation,
                category: "WindowLifecycle",
                level: .info,
                message: "独立设备窗已恢复（\(dev.shortName)），会话代次与计数保持连续"
            )
            lastStatusMessage = "已恢复 \(dev.shortName) 独立窗口"
        }
    }

    /// 生成当前生产级桌面重排签名（与 `DesktopWindowManager` 完全同源，便于无头回归覆盖真实重按平铺决策链）。
    public func currentDesktopLayoutSignature(screenRect: CGRect) -> DesktopWindowLayoutSignature {
        let openDevices = devices.filter { isDeviceWindowOpen($0.id) }
        return DesktopWindowLayoutSignature(
            mode: workspaceLayoutMode,
            focusedDeviceID: focusedDeviceID,
            isConsoleCollapsed: isConsoleCollapsed,
            openDeviceIDs: openDevices.map(\.id),
            orientations: openDevices.map {
                ($0.session.currentSnapshot.latestFrame?.orientation ?? $0.orientation).rawValue
            },
            displaySizes: openDevices.map {
                $0.session.currentSnapshot.latestFrame?.displayContentPixelSize ?? $0.nativeSize
            },
            screenRect: screenRect.integral,
            explicitLayoutActionRevision: explicitLayoutActionRevision
        )
    }

    /// 恢复所有已关闭的独立设备窗口（控制台顶部按钮），并清除旧手动覆盖以重新规整排布。
    public func restoreAllDeviceWindows() async {
        clearManualDeviceFrames()
        explicitLayoutActionRevision &+= 1
        var restoredNames: [String] = []
        for dev in devices where !isDeviceWindowOpen(dev.id) {
            await reopenDeviceWindow(dev.id, isColdStart: false)
            restoredNames.append(dev.shortName)
        }
        if restoredNames.count == 1 {
            _ = publishConsoleStatusBanner("已恢复 \(restoredNames[0]) 独立窗口")
        } else if restoredNames.count > 1 {
            _ = publishConsoleStatusBanner("已恢复 \(restoredNames.count) 个独立窗口")
        } else if let current = consoleStatusBanner.message, current.contains("已关闭") {
            _ = clearConsoleStatusBanner()
        }
    }

    /// 清除所有设备窗手动位置/尺寸覆盖（仅在用户显式切布局模式、聚焦/还原或重排时调用）。
    public func clearManualDeviceFrames() {
        manualDeviceFrames.removeAll()
    }

    /// 清除单台设备窗的手动位置/尺寸覆盖（例如设备方向或源画面宽高比切换时释放旧比例外框，不影响其余设备窗）。
    public func clearManualDeviceFrame(for deviceID: UUID) {
        manualDeviceFrames.removeValue(forKey: deviceID)
    }

    /// 拖窗或等比缩放独立设备窗口时的同步保护（① 窗口几何与内容缩放彻底分离 + ③ 持久化手动位置与尺寸）：
    /// - 立即取消该设备窗口未完成按压并推进本窗代次，保证拖窗、缩放与导航期间 0 控制写入；
    /// - 若提供 `manualFrame`，持久化该设备窗的自定义位置与尺寸；
    /// - **绝不改写 `WindowViewportState.zoomScale`（内容缩放）**：窗口几何变化时画面应按 `contentZoomScale`（默认 `1.0`）
    ///   精确铺满新视口，杜绝 80% 缩小二次缩成内框或 105% 放大边缘裁切。
    public func notifyWindowMoveOrResize(
        deviceID: UUID,
        isResize: Bool,
        manualFrame: CGRect? = nil,
        newScale: Double? = nil
    ) {
        let winID = WorkspaceWindowID.device(deviceID)
        windowInteractionEpochs[winID, default: 0] &+= 1
        cancelActivePress(in: winID)
        if let manualFrame {
            manualDeviceFrames[deviceID] = manualFrame
        }
        // 注：保留 `newScale` 参数仅作调用签名兼容，但窗口拖边几何缩放严格禁止写入内容 `zoomScale`（①）。
        _ = newScale
        if isResize {
            if let dev = device(withID: deviceID) {
                dev.session.clearPresentationCredentialSynchronously(clearExpectedBinding: false, cancelGesture: true)
            }
            if globalInputTargetID == deviceID {
                revokeGlobalInputTargetSynchronously(
                    reason: "缩放独立设备窗口",
                    endActiveGestureIfTrusted: true,
                    bumpGlobalEpoch: false
                )
            }
        }
    }

    /// 同步准备全局屏幕级窗口排布模式（`.tile` / `.focus` / `.overview`）。
    public func prepareWorkspaceLayoutModeSynchronously(_ mode: WorkspaceLayoutMode) {
        globalInteractionEpoch &+= 1
        activePress = nil
        clearManualDeviceFrames()
        explicitLayoutActionRevision &+= 1
        if mode == .overview {
            workspaceLayoutMode = .overview
            preFocusLayoutMode = nil
            focusedDeviceID = nil
            revokeGlobalInputTargetSynchronously(reason: "进入总览布局（全程只导航）", endActiveGestureIfTrusted: true, bumpGlobalEpoch: false)
        }
    }

    /// 切换全局屏幕级窗口排布模式（驱动所有独立无边框设备窗的 `NSWindow.frame`）。
    public func setWorkspaceLayoutMode(_ mode: WorkspaceLayoutMode) async {
        clearManualDeviceFrames()
        explicitLayoutActionRevision &+= 1
        let previous = workspaceLayoutMode
        workspaceLayoutMode = mode
        switch mode {
        case .tile:
            preFocusLayoutMode = nil
            focusedDeviceID = nil
        case .focus:
            if preFocusLayoutMode == nil && previous != .focus {
                preFocusLayoutMode = previous
            }
            if focusedDeviceID == nil || !isDeviceWindowOpen(focusedDeviceID!) {
                focusedDeviceID = activeWindowID.deviceID
                    ?? globalInputTargetID
                    ?? devices.first(where: { isDeviceWindowOpen($0.id) })?.id
            }
            revokeGlobalInputTargetSynchronously(reason: "切换至聚焦布局", endActiveGestureIfTrusted: true, bumpGlobalEpoch: false)
        case .overview:
            preFocusLayoutMode = nil
            focusedDeviceID = nil
            revokeGlobalInputTargetSynchronously(reason: "进入总览布局（全程只导航）", endActiveGestureIfTrusted: true, bumpGlobalEpoch: false)
            lastStatusMessage = "总览模式：全程只导航，不发送控制"
        }
        for dev in devices {
            let winID = WorkspaceWindowID.device(dev.id)
            var state = windowState(for: winID)
            state.layoutMode = mode
            windows[winID] = state
        }
    }

    /// 切换聚焦（`Space`）：从平铺或总览进入聚焦指定设备，再次触发则还原进入前布局。
    public func toggleFocusMode(for deviceID: UUID? = nil) async {
        let targetID = deviceID
            ?? activeWindowID.deviceID
            ?? globalInputTargetID
            ?? devices.first(where: { isDeviceWindowOpen($0.id) })?.id
        guard let targetID else { return }

        if workspaceLayoutMode == .focus && focusedDeviceID == targetID {
            let restore = preFocusLayoutMode ?? .tile
            preFocusLayoutMode = nil
            focusedDeviceID = nil
            await setWorkspaceLayoutMode(restore)
            clearDevicePresentationForRebindSynchronously(targetID)
            return
        }

        let previousFocusedID = focusedDeviceID
        if workspaceLayoutMode != .focus {
            preFocusLayoutMode = workspaceLayoutMode
        }
        focusedDeviceID = targetID
        await setWorkspaceLayoutMode(.focus)
        if let previousFocusedID, previousFocusedID != targetID {
            clearDevicePresentationForRebindSynchronously(previousFocusedID)
        }
        if let dev = device(withID: targetID) {
            clearDevicePresentationForRebindSynchronously(targetID)
            lastStatusMessage = "已聚焦 \(dev.shortName) 独立窗口"
        }
    }

    /// `Esc` 还原：聚焦退回进入前布局（总览或平铺），或关闭精准坐标钉住。
    public func escapeRestoreWorkspace() async {
        if workspaceLayoutMode == .focus {
            let restore = preFocusLayoutMode ?? .tile
            preFocusLayoutMode = nil
            focusedDeviceID = nil
            await setWorkspaceLayoutMode(restore)
            return
        }
        if workspaceLayoutMode == .overview {
            await setWorkspaceLayoutMode(.tile)
            return
        }
        if isPrecisionPinned(in: activeWindowID) {
            var state = windowState(for: activeWindowID)
            state.isPrecisionPinned = false
            windows[activeWindowID] = state
            clearPrecisionOverlayIfInactive()
        }
    }

    public func toggleCaptionsVisible() {
        areCaptionsVisible.toggle()
    }

    public func toggleConsoleCollapsed() {
        isConsoleCollapsed.toggle()
    }

    public func setPageCapacity(_ capacity: Int) {
        pageCapacity = max(1, min(8, capacity))
    }

    /// 关闭副窗口：将 C 保持仅投屏只读迁至主窗口末尾，A/B 会话代次与计数绝不重置。
    /// P1-R2-2：必须在改写 `displayGroupID` 与任何 `await` 之前清空旧窗绑定并递增 `surfaceRebindEpochs[C]`，
    /// 绝不在 `await` 恢复后抹除新窗口已注册的 `SurfaceBindingKey`。
    public func closeSecondaryWindow() async {
        var secondaryState = windowState(for: .secondary)
        guard secondaryState.isOpen else { return }
        windowInteractionEpochs[.secondary, default: 0] &+= 1
        windowSessionGenerations[.secondary, default: 1] &+= 1
        secondaryState.isOpen = false
        secondaryState.soloDeviceID = nil
        secondaryState.preSoloLayoutMode = nil
        windows[.secondary] = secondaryState

        windowModalSlots[.secondary] = WindowModalSlot()
        activeModalsByWindow.removeValue(forKey: .secondary)
        if activePrecisionOverlay?.windowID == .secondary {
            activePrecisionOverlay = nil
        }
        if activeWindowID == .secondary {
            setActiveWindowSynchronously(.main)
        }

        if let cIndex = devices.firstIndex(where: { $0.role == .deviceC }) {
            let cID = devices[cIndex].id
            // P1-R2-2：先在修改 displayGroupID 与 await 前同步清理旧副窗绑定，绝不在 await 后误清主窗新绑定！
            clearDevicePresentationForRebindSynchronously(cID)

            var cDevice = devices.remove(at: cIndex)
            cDevice.displayGroupID = DisplayGroup.mainDisplayID
            // 放在主窗口设备列表末尾。
            devices.append(cDevice)
            await registry.assign(deviceID: cDevice.id, toDisplay: DisplayGroup.mainDisplayID)
            await cDevice.session.setDisplayGroup(DisplayGroup.mainDisplayID)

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

    /// 重新打开副窗口：显式将同一台设备 C 移回副窗口（仍保持仅投屏），
    /// 清除主窗中已不可见的 C 浏览/单机引用与残留浮层，A/B 会话与计数绝不重置。
    /// P1-R2-2：在改写 `displayGroupID` 与任何 `await` 之前清空旧主窗绑定，绝不在 `await` 恢复后抹除新副窗绑定。
    public func reopenSecondaryWindow(isColdStart: Bool = false) async {
        var secondaryState = windowState(for: .secondary)
        let cCurrentlyInSecondary = deviceC.displayGroupID == WorkspaceWindowID.secondaryDisplayID

        // 若副窗已开且 C 已位于副窗（例如冷启动 onAppear 或重复点开窗），保持幂等不刷横幅、不重置 A/B。
        if secondaryState.isOpen && cCurrentlyInSecondary {
            if secondaryState.browsedDeviceID == nil {
                secondaryState.browsedDeviceID = deviceC.id
                windows[.secondary] = secondaryState
            }
            return
        }

        windowInteractionEpochs[.secondary, default: 0] &+= 1
        windowSessionGenerations[.secondary, default: 1] &+= 1
        windowModalSlots[.secondary] = WindowModalSlot()
        activeModalsByWindow.removeValue(forKey: .secondary)
        secondaryState.isOpen = true
        secondaryState.soloDeviceID = nil
        secondaryState.preSoloLayoutMode = nil

        if let cIndex = devices.firstIndex(where: { $0.role == .deviceC }) {
            let cID = devices[cIndex].id
            // P1-R2-2：先在修改 displayGroupID 与 await 前同步清理旧主窗绑定，保留过渡期新副窗绑定！
            clearDevicePresentationForRebindSynchronously(cID)

            devices[cIndex].displayGroupID = WorkspaceWindowID.secondaryDisplayID
            let cDevice = devices[cIndex]
            secondaryState.browsedDeviceID = cDevice.id
            windows[.secondary] = secondaryState

            if var mainState = windows[.main] {
                var mainChanged = false
                if mainState.soloDeviceID == cDevice.id {
                    mainState.soloDeviceID = nil
                    if let prev = mainState.preSoloLayoutMode {
                        mainState.layoutMode = prev
                        mainState.preSoloLayoutMode = nil
                    }
                    mainChanged = true
                }
                // 清除主窗中指向已移出 C 的不可见浏览目标。
                if mainState.browsedDeviceID == cDevice.id {
                    mainState.browsedDeviceID = nil
                    mainChanged = true
                }
                if mainChanged {
                    windows[.main] = mainState
                }
            }

            if activePrecisionOverlay?.windowID == .main && activePrecisionOverlay?.deviceID == cDevice.id {
                activePrecisionOverlay = nil
                activeInspection = nil
            }

            await registry.upsertDisplay(id: WorkspaceWindowID.secondaryDisplayID, name: "副窗口", isMain: false)
            await registry.assign(deviceID: cDevice.id, toDisplay: WorkspaceWindowID.secondaryDisplayID)
            await cDevice.session.setDisplayGroup(WorkspaceWindowID.secondaryDisplayID)

            if !isColdStart {
                timeline.record(
                    deviceID: cDevice.id,
                    sessionGeneration: cDevice.session.currentSnapshot.session.generation,
                    category: "WindowLifecycle",
                    level: .info,
                    message: "副窗口已重开，同一设备 C 已移回副窗口并保持仅投屏（A/B 状态与计数未重置）"
                )
                lastStatusMessage = "副窗口已重开：演示 C 已移回副窗口（仅投屏）"
            }
        } else {
            windows[.secondary] = secondaryState
        }
    }

    // MARK: - 布局切换、缩放与快捷键（限活动窗 + 焦点优先 + Muse ②）

    public func setLayoutMode(_ mode: WorkspaceLayoutMode, in windowID: WorkspaceWindowID) async {
        windowInteractionEpochs[windowID, default: 0] &+= 1
        var state = windowState(for: windowID)
        let previousSolo = state.soloDeviceID
        state.layoutMode = mode
        state.soloDeviceID = nil
        state.preSoloLayoutMode = nil
        windows[windowID] = state
        if let previousSolo {
            clearDevicePresentationForRebindSynchronously(previousSolo)
        }
        if mode == .overview {
            if windowID == .main || globalInputTargetDevice?.displayGroupID == windowID.displayGroupID {
                revokeGlobalInputTargetSynchronously(reason: "进入总览模式（全程只导航）", endActiveGestureIfTrusted: true)
            }
        }
    }

    public func toggleSolo(in windowID: WorkspaceWindowID, deviceID explicitDeviceID: UUID? = nil) async {
        var state = windowState(for: windowID)
        let windowDevices = devices(in: windowID)
        guard !windowDevices.isEmpty else { return }

        if let currentSolo = state.soloDeviceID,
           explicitDeviceID == nil || explicitDeviceID == currentSolo {
            windowInteractionEpochs[windowID, default: 0] &+= 1
            if let prevLayout = state.preSoloLayoutMode {
                state.layoutMode = prevLayout
                state.preSoloLayoutMode = nil
            }
            state.soloDeviceID = nil
            windows[windowID] = state
            revokeGlobalInputTargetSynchronously(reason: "退出单机放大，等待平铺绑定新帧呈现", endActiveGestureIfTrusted: true)
            clearDevicePresentationForRebindSynchronously(currentSolo)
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
        let previousSoloID = state.soloDeviceID
        windowInteractionEpochs[windowID, default: 0] &+= 1
        if state.soloDeviceID == nil {
            state.preSoloLayoutMode = state.layoutMode
        }
        if state.layoutMode == .overview {
            state.layoutMode = .tile
        }
        state.soloDeviceID = targetID
        state.browsedDeviceID = targetID
        windows[windowID] = state

        revokeGlobalInputTargetSynchronously(reason: "单机放大目标切换，等待新画布绑定真实呈现", endActiveGestureIfTrusted: true)
        if let previousSoloID, previousSoloID != targetID {
            clearDevicePresentationForRebindSynchronously(previousSoloID)
        }
        clearDevicePresentationForRebindSynchronously(targetID)
    }

    public func escapeRestore(in windowID: WorkspaceWindowID) {
        var state = windowState(for: windowID)
        if let exitedSolo = state.soloDeviceID {
            windowInteractionEpochs[windowID, default: 0] &+= 1
            state.soloDeviceID = nil
            if let prevLayout = state.preSoloLayoutMode {
                state.layoutMode = prevLayout
                state.preSoloLayoutMode = nil
            }
            windows[windowID] = state
            revokeGlobalInputTargetSynchronously(reason: "Esc 退出单机放大还原原布局", endActiveGestureIfTrusted: true)
            clearDevicePresentationForRebindSynchronously(exitedSolo)
        } else if state.layoutMode == .overview {
            windowInteractionEpochs[windowID, default: 0] &+= 1
            state.layoutMode = .tile
            windows[windowID] = state
        } else if state.isPrecisionPinned {
            state.isPrecisionPinned = false
            windows[windowID] = state
            clearPrecisionOverlayIfInactive()
        } else if abs(state.zoomScale - 1.0) > 0.01 {
            resetZoom(in: windowID)
        }
    }

    public func adjustZoom(delta: Double, in windowID: WorkspaceWindowID) {
        windowInteractionEpochs[windowID, default: 0] &+= 1
        cancelActivePress(in: windowID)
        var state = windowState(for: windowID)
        state.zoomScale = min(3.0, max(0.5, state.zoomScale + delta))
        windows[windowID] = state
    }

    public func resetZoom(in windowID: WorkspaceWindowID) {
        windowInteractionEpochs[windowID, default: 0] &+= 1
        cancelActivePress(in: windowID)
        var state = windowState(for: windowID)
        state.zoomScale = 1.0
        windows[windowID] = state
    }

    /// 供协调器在显式选择入队瞬间同步校验来源窗口并执行必要撤权（R3 ①）：
    /// - 严格区分发起窗口（`sourceWindow`）与设备展示窗口（`deviceWindow`）；
    /// - 发起窗口若非当前活动窗、应用失焦、应用级模态或该窗有弹层，直接拒绝（返回 `false`），绝不污染当前活动目标；
    /// - 若发起窗为当前活动窗，且选中的是仅投屏/副窗设备、总览态或正在切换离当前已授权目标，立即同步撤权并推进 `globalInteractionEpoch`，
    ///   绝不伪造 `activeWindowID` 切换。
    @discardableResult
    public func prepareSelectDeviceSynchronously(
        _ deviceID: UUID?,
        in deviceWindow: WorkspaceWindowID,
        from sourceWindow: WorkspaceWindowID? = nil
    ) -> Bool {
        let originWindow = sourceWindow ?? deviceWindow
        guard originWindow == activeWindowID,
              isApplicationActive,
              !isApplicationModalPresented,
              !isModalPresented(in: originWindow) else {
            return false
        }

        guard let deviceID, let dev = device(withID: deviceID) else {
            revokeGlobalInputTargetSynchronously(reason: "清空目标选中（同步）", endActiveGestureIfTrusted: true)
            return true
        }

        let targetWin = windowState(for: deviceWindow)
        let isConsoleSelectingOpenDevice = (originWindow == .console && deviceWindow == .device(deviceID) && targetWin.isOpen)
        let isOverviewActive = (targetWin.layoutMode == .overview) || (deviceWindow.isDeviceWindow && workspaceLayoutMode == .overview)
        let isNonControllableSelection = dev.isPermanentlyViewOnly
            || dev.session.currentSnapshot.isViewOnly
            || deviceWindow == .secondary
            || (!isConsoleSelectingOpenDevice && deviceWindow != originWindow)
            || isOverviewActive
            || isModalPresented(in: deviceWindow)
            || !targetWin.isOpen

        if isNonControllableSelection {
            revokeGlobalInputTargetSynchronously(
                reason: "列表选择非可控或仅投屏目标 \(dev.watermarkID)",
                endActiveGestureIfTrusted: true,
                bumpGlobalEpoch: true
            )
            if dev.isPermanentlyViewOnly || dev.session.currentSnapshot.isViewOnly {
                lastStatusMessage = "仅投屏模式已阻断输入"
            }
            return true
        }

        if let currentTarget = globalInputTargetID, currentTarget != deviceID {
            revokeGlobalInputTargetSynchronously(
                reason: "列表切换输入目标至 \(dev.watermarkID)",
                endActiveGestureIfTrusted: true,
                bumpGlobalEpoch: true
            )
        } else if activePress != nil && globalInputTargetID != deviceID {
            revokeGlobalInputTargetSynchronously(
                reason: "列表切换清除未完成按压",
                endActiveGestureIfTrusted: true,
                bumpGlobalEpoch: true
            )
        }
        return true
    }

    /// 显式切换输入/浏览目标（例如控制台点击列表项或键盘左右键）。
    /// R3 ① / R4-A2：显式区分发起窗口（`sourceWindow`）与设备所属窗口（`deviceWindow`）：
    /// - 失效/非活动来源窗发出的选择绝不污染当前活动目标；
    /// - 活动窗选择仅投屏设备（无论位于主窗还是副窗）或清空选择时撤权当前目标且绝不伪造 `activeWindowID`；
    /// - 当经由协调器 `prepareSelectDeviceSynchronously` 已完成入队同步撤权与推进 `globalInteractionEpoch` 时，
    ///   消费阶段传入 `alreadyPreparedSynchronously: true`，绝不重复推进 `globalInteractionEpoch` 导致紧随其后的快速重选被误吞。
    public func selectDeviceExplicitly(
        _ deviceID: UUID?,
        in deviceWindow: WorkspaceWindowID,
        from sourceWindow: WorkspaceWindowID? = nil,
        alreadyPreparedSynchronously: Bool = false
    ) async {
        let originWindow = sourceWindow ?? deviceWindow
        guard originWindow == activeWindowID,
              isApplicationActive,
              !isApplicationModalPresented,
              !isModalPresented(in: originWindow) else {
            return
        }

        guard let deviceID, let dev = device(withID: deviceID) else {
            revokeGlobalInputTargetSynchronously(
                reason: "清空目标选中",
                endActiveGestureIfTrusted: true,
                bumpGlobalEpoch: !alreadyPreparedSynchronously
            )
            return
        }

        var win = windowState(for: deviceWindow)
        let previousSoloID = win.soloDeviceID
        let switchingSoloTarget = win.isSoloMode && win.soloDeviceID != deviceID
        win.browsedDeviceID = deviceID
        if switchingSoloTarget {
            win.soloDeviceID = deviceID
        }
        windows[deviceWindow] = win

        if switchingSoloTarget {
            windowInteractionEpochs[deviceWindow, default: 0] &+= 1
            revokeGlobalInputTargetSynchronously(
                reason: "单机模式切换目标至 \(dev.watermarkID)，等待新画布绑定真实呈现",
                endActiveGestureIfTrusted: true,
                bumpGlobalEpoch: !alreadyPreparedSynchronously
            )
            if let previousSoloID, previousSoloID != deviceID {
                clearDevicePresentationForRebindSynchronously(previousSoloID)
            }
            clearDevicePresentationForRebindSynchronously(deviceID)
            lastStatusMessage = "已切换单机画面至 \(dev.displayName)，等待新帧呈现后再选定控制"
            return
        }

        let isConsoleSelectingOpenDevice = (originWindow == .console && deviceWindow == .device(deviceID) && win.isOpen)
        let isOverviewActive = (win.layoutMode == .overview) || (deviceWindow.isDeviceWindow && workspaceLayoutMode == .overview)

        // 若处于全局聚焦布局且从控制台切换设备，同步更新聚焦窗并清空旧呈现凭据等待新窗口呈现。
        if deviceWindow.isDeviceWindow && workspaceLayoutMode == .focus && focusedDeviceID != deviceID && win.isOpen {
            let previousFocusedID = focusedDeviceID
            focusedDeviceID = deviceID
            windowInteractionEpochs[deviceWindow, default: 0] &+= 1
            revokeGlobalInputTargetSynchronously(
                reason: "聚焦模式切换目标至 \(dev.shortName)，等待新帧呈现",
                endActiveGestureIfTrusted: true,
                bumpGlobalEpoch: !alreadyPreparedSynchronously
            )
            if let previousFocusedID, previousFocusedID != deviceID {
                clearDevicePresentationForRebindSynchronously(previousFocusedID)
            }
            clearDevicePresentationForRebindSynchronously(deviceID)
            lastStatusMessage = "已聚焦 \(dev.shortName) 窗口"
            return
        }

        // 总览模式、仅投屏设备、弹层打开、应用级模态、副窗口、关闭窗口或设备所属窗非当前活动窗绝不授予全局输入权，
        // 且因已校验 originWindow == activeWindowID，必须撤销当前主窗输入目标（绝不遗漏控制台点 C）。
        if isOverviewActive
            || !win.isOpen
            || isModalPresented(in: deviceWindow)
            || isApplicationModalPresented
            || (!isConsoleSelectingOpenDevice && activeWindowID != deviceWindow)
            || dev.isPermanentlyViewOnly
            || dev.session.currentSnapshot.isViewOnly
            || deviceWindow == .secondary {
            revokeGlobalInputTargetSynchronously(
                reason: "浏览非可控目标、仅投屏设备、总览或异窗设备",
                endActiveGestureIfTrusted: true,
                bumpGlobalEpoch: !alreadyPreparedSynchronously
            )
            if dev.isPermanentlyViewOnly || dev.session.currentSnapshot.isViewOnly {
                lastStatusMessage = "仅投屏模式已阻断输入"
            }
            return
        }

        if globalInputTargetID == deviceID && dev.session.currentSnapshot.isInputAuthorized {
            return
        }

        revokeGlobalInputTargetSynchronously(reason: "切换全局输入目标", endActiveGestureIfTrusted: true, bumpGlobalEpoch: false)
        let scopeBeforeGrant = captureScopeToken(windowID: originWindow, deviceID: deviceID)

        guard isApplicationActive,
              !isApplicationModalPresented,
              (isConsoleSelectingOpenDevice || activeWindowID == deviceWindow),
              activeWindowID == originWindow,
              !isModalPresented(in: deviceWindow),
              !dev.recoveryPhase.isFrozen,
              dev.session.currentSnapshot.canAcceptTouchControl else {
            lastStatusMessage = "目标设备尚未完成有效呈现或控制未就绪，暂未授予输入权"
            return
        }

        let permitBeforeGrant = dev.session.currentPermitSnapshot
        if let hook = onBeforeAuthorizationAwait {
            await hook()
        }
        guard isScopeTokenValid(scopeBeforeGrant),
              isApplicationActive,
              !isApplicationModalPresented,
              (isConsoleSelectingOpenDevice || activeWindowID == deviceWindow),
              activeWindowID == originWindow,
              !isModalPresented(in: deviceWindow),
              !dev.recoveryPhase.isFrozen else {
            return
        }

        if let authSeq = await dev.session.grantInputAuthorization(
            owner: .localUser,
            expectedSession: permitBeforeGrant.session,
            expectedConnectionEpoch: permitBeforeGrant.connectionEpoch,
            expectedAuthorizationSequence: permitBeforeGrant.authorizationSequence
        ) {
            guard isScopeTokenValid(scopeBeforeGrant),
                  isApplicationActive,
                  !isApplicationModalPresented,
                  (isConsoleSelectingOpenDevice || activeWindowID == deviceWindow),
                  activeWindowID == originWindow,
                  !isModalPresented(in: deviceWindow),
                  !dev.recoveryPhase.isFrozen else {
                _ = dev.session.revokeAuthorizationSynchronously(endActiveGestureIfTrusted: false)
                return
            }
            globalInputTargetID = deviceID
            selectionClickChainSuppression = nil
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

    /// 活动窗口作用域快捷键路由（按窗弹层/焦点按钮/文本/菜单优先；主副窗 `M` 键独立；副窗 `C` 键不得改变主窗）。
    @discardableResult
    public func handleShortcut(
        _ action: WorkspaceShortcutAction,
        focus: ShortcutFocusState = .canvas,
        in explicitWindowID: WorkspaceWindowID? = nil
    ) async -> ShortcutDispatchOutcome {
        let targetWindow = explicitWindowID ?? activeWindowID
        if focus.isTextInputFocused || focus.isModalOrPopoverPresented || focus.isMenuOpen || isApplicationModalPresented || isModalPresented(in: targetWindow) {
            return .ignoredForFocusedControl
        }
        if focus.isButtonOrControlFocused {
            switch action {
            case .toggleSolo, .selectPrevious, .selectNext, .layoutTile, .layoutFocus, .layoutOverview, .toggleConsole, .togglePrecision:
                return .ignoredForFocusedControl
            default:
                break
            }
        }

        let winState = windowState(for: targetWindow)
        guard winState.isOpen else {
            return .ignoredWindowClosed
        }

        let isDesktopMultiWindow = (targetWindow == .console || targetWindow.isDeviceWindow)

        switch action {
        case .layoutTile:
            if isDesktopMultiWindow {
                await setWorkspaceLayoutMode(.tile)
            } else {
                await setLayoutMode(.tile, in: targetWindow)
            }
        case .layoutFocus:
            if isDesktopMultiWindow {
                await setWorkspaceLayoutMode(.focus)
            } else {
                await setLayoutMode(.focus, in: targetWindow)
            }
        case .layoutOverview:
            if isDesktopMultiWindow {
                await setWorkspaceLayoutMode(.overview)
            } else {
                await setLayoutMode(.overview, in: targetWindow)
            }
        case .toggleSolo:
            if isDesktopMultiWindow {
                await toggleFocusMode(for: targetWindow.deviceID)
            } else {
                await toggleSolo(in: targetWindow)
            }
        case .escapeRestore:
            if isDesktopMultiWindow {
                await escapeRestoreWorkspace()
            } else {
                escapeRestore(in: targetWindow)
            }
        case .selectPrevious:
            await stepDeviceSelection(step: -1, in: targetWindow)
        case .selectNext:
            await stepDeviceSelection(step: 1, in: targetWindow)
        case .zoomIn:
            if let devID = targetWindow.deviceID ?? globalInputTargetID, isDesktopMultiWindow {
                // ① 主动按键内容缩放仅修改内容 zoomScale，不改动窗口几何尺寸。
                adjustZoom(delta: 0.25, in: .device(devID))
            } else {
                adjustZoom(delta: 0.25, in: targetWindow)
            }
        case .zoomOut:
            if let devID = targetWindow.deviceID ?? globalInputTargetID, isDesktopMultiWindow {
                adjustZoom(delta: -0.25, in: .device(devID))
            } else {
                adjustZoom(delta: -0.25, in: targetWindow)
            }
        case .zoomReset:
            if let devID = targetWindow.deviceID ?? globalInputTargetID, isDesktopMultiWindow {
                resetZoom(in: .device(devID))
            } else {
                resetZoom(in: targetWindow)
            }
        case .toggleConsole:
            // 副窗（旧双容器兼容）无控制台；独立多窗模式下控制台与各设备窗均可触发控制台折叠/展开。
            guard targetWindow != .secondary else {
                return .ignoredUnsupportedInWindow(windowID: targetWindow)
            }
            isConsoleCollapsed.toggle()
        case .togglePrecision:
            // ④：M 键仅切换当前目标窗口自身的 isPrecisionPinned，绝不跨窗串扰。
            var updated = windowState(for: targetWindow)
            updated.isPrecisionPinned.toggle()
            windows[targetWindow] = updated
            clearPrecisionOverlayIfInactive()
        }
        return .handled(windowID: targetWindow)
    }

    private func stepDeviceSelection(step: Int, in windowID: WorkspaceWindowID) async {
        if windowID == .console || windowID.isDeviceWindow {
            let openList = devices.filter { isDeviceWindowOpen($0.id) }
            guard !openList.isEmpty else { return }
            let currentID = focusedDeviceID ?? globalInputTargetID ?? windowID.deviceID
            let nextID: UUID
            if let currentID, let idx = openList.firstIndex(where: { $0.id == currentID }) {
                nextID = openList[(idx + step + openList.count) % openList.count].id
            } else {
                nextID = openList[0].id
            }
            await selectDeviceExplicitly(nextID, in: .device(nextID), from: windowID)
            return
        }
        let list = devices(in: windowID)
        guard !list.isEmpty else { return }
        let win = windowState(for: windowID)
        let currentID = win.soloDeviceID
            ?? globalInputTargetID.flatMap { id in list.contains(where: { $0.id == id }) ? id : nil }
            ?? win.browsedDeviceID
        let nextID: UUID
        if let currentID, let idx = list.firstIndex(where: { $0.id == currentID }) {
            nextID = list[(idx + step + list.count) % list.count].id
        } else {
            nextID = list[0].id
        }
        await selectDeviceExplicitly(nextID, in: windowID)
    }

    // MARK: - 完整指针事件序列（pointerDown / pointerDragged / pointerUp · P0-1 / P0-2）

    /// 按下指针：
    /// 0. 弹层打开：同步阻断画布输入；
    /// 1. 黑边留白：不选不发；
    /// 2. 总览模式：只导航不发；
    /// 3. 仅投屏（C）：撤权、只浏览不发；
    /// 4. 未就绪、冻结中或缺少本窗本画布本次绑定真实呈现：不选不发，按住跨过首帧再抬起仍为 0；
    /// 5. 未选中的就绪可控设备：首击只选中并记录首击连击抑制（含同一连击 `clickCount > 1`、拖动抬起均 0 发送）；
    ///    挂起授权期间若发生失焦/切窗/弹层/缩放/重绑（`interactionEpoch` 变化），严禁复活授权；
    /// 6. 已选中的就绪可控设备（独立新击或已选正常连击）：在按下时固定目标、绑定、代次、几何、操作者、授权序号与交互代次。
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
        guard let dev = device(withID: deviceID) else {
            activePress = nil
            return .rejected(deviceID, .transportDisconnected)
        }

        // 0. 应用级系统模态或该窗口弹层打开时分发层直接阻断指针输入（P1-3 / R3 ③）。
        if isApplicationModalPresented || isModalPresented(in: windowID) {
            activePress = .blockedNotReady(deviceID: deviceID, reason: isApplicationModalPresented ? "应用级系统模态已打开，已阻断画布输入" : "弹层已打开，已阻断画布输入")
            return .blockedNotReady(deviceID, reason: isApplicationModalPresented ? "应用级系统模态已打开，已阻断画布输入" : "弹层已打开，已阻断画布输入")
        }

        // 若窗口切换，先执行窗口激活边界（切到副窗立即撤权；切回主窗不自动恢复）。
        if activeWindowID != windowID {
            setActiveWindowSynchronously(windowID)
        }

        let snapshot = dev.session.currentSnapshot

        // 1. 黑边与画面外判定：黑边不选、不改焦点、不发输入。
        guard let geometryFrame = snapshot.latestFrame,
              case .success = CoordinateMapper.map(viewPoint: viewPoint, viewport: viewport, frame: geometryFrame) else {
            activePress = .ignoredLetterbox
            return .ignoredLetterbox
        }

        let win = windowState(for: windowID)

        // 2. 总览模式（且非单机/聚焦放大）：全程只导航，不授权也不发控制。
        let inOverviewMode = (!win.isSoloMode && win.layoutMode == .overview)
            || (windowID.isDeviceWindow && workspaceLayoutMode == .overview)
        if inOverviewMode {
            var updatedWin = win
            updatedWin.browsedDeviceID = deviceID
            windows[windowID] = updatedWin
            if globalInputTargetID != nil {
                revokeGlobalInputTargetSynchronously(reason: "总览模式导航", endActiveGestureIfTrusted: true)
            }
            activePress = .overviewNavigate(deviceID: deviceID)
            return .overviewNavigated(deviceID)
        }

        // 3. 仅投屏设备（如 C）：立即撤销先前设备的输入授权，只更新浏览标记，分发层阻断控制。
        if dev.isPermanentlyViewOnly || snapshot.isViewOnly {
            var updatedWin = win
            updatedWin.browsedDeviceID = deviceID
            windows[windowID] = updatedWin
            revokeGlobalInputTargetSynchronously(reason: "点击仅投屏设备", endActiveGestureIfTrusted: true)
            activePress = .blockedViewOnly(deviceID: deviceID)
            lastStatusMessage = "仅投屏模式已阻断输入"
            return .blockedViewOnly(deviceID)
        }

        // 4. 校验应用焦点、设备在线（含恢复等待呈现冻结期）、控制就绪以及本窗本画布本次绑定的真实呈现凭据。
        guard isApplicationActive else {
            activePress = .blockedNotReady(deviceID: deviceID, reason: "应用未处于活动状态")
            return .blockedNotReady(deviceID, reason: "应用未处于活动状态")
        }
        guard !dev.recoveryPhase.isFrozen && snapshot.videoState.isReady && snapshot.controlState.isReady else {
            activePress = .blockedNotReady(deviceID: deviceID, reason: "设备已离线、冻结中或控制未就绪")
            lastStatusMessage = "\(dev.displayName) 当前未就绪，已暂停输入"
            return .blockedNotReady(deviceID, reason: "设备已离线、冻结中或控制未就绪")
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

        // 5. 未选中该设备（或无有效授权）：首击只选中并授予新授权序号，记录同连击抑制（clickCount > 1 仍只选不发）。
        if globalInputTargetID != deviceID || !snapshot.isInputAuthorized {
            revokeGlobalInputTargetSynchronously(reason: "首击切换目标至 \(dev.watermarkID)", endActiveGestureIfTrusted: true, bumpGlobalEpoch: false)
            let scopeBeforeGrant = captureScopeToken(windowID: windowID, deviceID: deviceID)
            let permitBeforeGrant = dev.session.currentPermitSnapshot

            if let hook = onBeforeAuthorizationAwait {
                await hook()
            }
            guard isScopeTokenValid(scopeBeforeGrant),
                  isApplicationActive,
                  !isApplicationModalPresented,
                  !isModalPresented(in: windowID),
                  activeWindowID == windowID,
                  !dev.recoveryPhase.isFrozen,
                  surfaceBindingsByDevice[deviceID] == expectedBinding else {
                activePress = .blockedNotReady(deviceID: deviceID, reason: "首击授权挂起期间状态已撤权或变化")
                return .blockedNotReady(deviceID, reason: "首击授权挂起期间状态已撤权或变化")
            }

            guard let authSeq = await dev.session.grantInputAuthorization(
                owner: owner,
                expectedSession: permitBeforeGrant.session,
                expectedConnectionEpoch: permitBeforeGrant.connectionEpoch,
                expectedAuthorizationSequence: permitBeforeGrant.authorizationSequence
            ) else {
                activePress = .blockedNotReady(deviceID: deviceID, reason: "无法授予输入权")
                return .blockedNotReady(deviceID, reason: "无法授予输入权")
            }

            // 异步授予返回后再次核对三层作用域代次与边界，严禁在失焦/切窗/弹层/缩放/重绑后复活授权（P0-2 / P0-R2-1）。
            guard isScopeTokenValid(scopeBeforeGrant),
                  isApplicationActive,
                  !isApplicationModalPresented,
                  !isModalPresented(in: windowID),
                  activeWindowID == windowID,
                  !dev.recoveryPhase.isFrozen,
                  surfaceBindingsByDevice[deviceID] == expectedBinding else {
                _ = dev.session.revokeAuthorizationSynchronously(endActiveGestureIfTrusted: false)
                activePress = .blockedNotReady(deviceID: deviceID, reason: "授权返回前已被撤权或切窗，已阻止复活")
                return .blockedNotReady(deviceID, reason: "授权返回前已被撤权或切窗，已阻止复活")
            }

            globalInputTargetID = deviceID
            selectionClickChainSuppression = (deviceID: deviceID, authorizationSequence: authSeq)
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

        // 5b. P0-1 / Muse ①：若仍在首击同一连击序列内（clickCount > 1），整段只选不发；
        // 直到下一次独立手势（clickCount <= 1）才解除抑制并立即下发；已选设备上的正常连击则不受抑制。
        if let suppressed = selectionClickChainSuppression,
           suppressed.deviceID == deviceID,
           suppressed.authorizationSequence == snapshot.authorizationSequence {
            if clickCount > 1 {
                activePress = .selectionOnly(deviceID: deviceID)
                timeline.record(
                    deviceID: deviceID,
                    sessionGeneration: snapshot.session.generation,
                    category: "Selection",
                    level: .info,
                    message: "首击同连击（clickCount=\(clickCount)）仅维持选中 \(dev.watermarkID)，未下发输入"
                )
                return .selectedOnly(deviceID, authorizationSequence: snapshot.authorizationSequence)
            } else {
                selectionClickChainSuppression = nil
            }
        }

        // 6. 已选中且授权有效：在按下时固定目标、绑定、代次、连接纪元、几何、操作者、授权序号与三层作用域令牌。
        let armed = ArmedPress(
            deviceID: deviceID,
            windowID: windowID,
            binding: presentation.binding,
            session: snapshot.session,
            connectionEpoch: snapshot.connectionEpoch,
            geometryID: geometryFrame.geometryID,
            owner: owner,
            authorizationSequence: snapshot.authorizationSequence,
            scopeToken: captureScopeToken(windowID: windowID, deviceID: deviceID),
            downPoint: viewPoint,
            downViewport: viewport,
            activeDragGestureID: nil
        )
        activePress = .armed(armed)
        return .armedForInput(deviceID, authorizationSequence: snapshot.authorizationSequence)
    }

    /// 指针拖动：
    /// - 首击选中态 / 黑边 / 总览 / 仅投屏 / 未就绪态：严格不发送任何控制消息；
    /// - 已武装态：若缩放/视口/交互代次变化或弹层打开则立即取消手势；否则超过拖动阈值后使用按下时固定的全套凭据开启并更新手势。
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
            // FLYN-004 / FLYN-005：首击（含同连击拖动）不发送任何控制。
            return .selectedOnly(target, authorizationSequence: device(withID: target)?.session.currentSnapshot.authorizationSequence ?? 0)
        case .armed(var armed):
            guard !isApplicationModalPresented,
                  !isModalPresented(in: armed.windowID),
                  isScopeTokenValid(armed.scopeToken),
                  armed.downViewport == viewport else {
                if armed.activeDragGestureID != nil {
                    inputRouter.cancelActiveGesture(forDevice: armed.deviceID, channelTrusted: false)
                }
                activePress = nil
                let currentGeometry = device(withID: armed.deviceID)?.session.currentSnapshot.latestFrame?.geometryID ?? 0
                return .rejected(deviceID, .geometryMismatch(expected: armed.geometryID, actual: currentGeometry))
            }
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
                    pinnedGeometryID: armed.geometryID,
                    pinnedConnectionEpoch: armed.connectionEpoch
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
    /// - 已武装态：若缩放/视口/交互代次变化或弹层打开则取消且 0 发送；否则未拖动时下发 tap、已拖动时结束手势。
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
            guard !isApplicationModalPresented,
                  !isModalPresented(in: armed.windowID),
                  isScopeTokenValid(armed.scopeToken),
                  armed.downViewport == viewport else {
                if armed.activeDragGestureID != nil {
                    inputRouter.cancelActiveGesture(forDevice: armed.deviceID, channelTrusted: false)
                }
                let currentGeometry = device(withID: armed.deviceID)?.session.currentSnapshot.latestFrame?.geometryID ?? 0
                return .rejected(deviceID, .geometryMismatch(expected: armed.geometryID, actual: currentGeometry))
            }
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
                    pinnedGeometryID: armed.geometryID,
                    pinnedConnectionEpoch: armed.connectionEpoch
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

    // MARK: - 模拟掉线/恢复、旋转与精准坐标检查（②A 跨路隔离 + ④ 恢复幂等 + P1-R2-3）

    /// 模拟设备掉线（如演示 B）：仅递增目标设备单路代次、冻结目标设备、递增其会话代次、清空其呈现凭据，
    /// 仅当全局目标为该设备时撤权；绝不递增全局 `globalInteractionEpoch`，绝不打断其他设备（如 A）的活跃手势。
    public func simulateDisconnect(deviceID: UUID, reason: String = "模拟连接中断") async {
        guard let idx = devices.firstIndex(where: { $0.id == deviceID }) else { return }
        deviceInteractionEpochs[deviceID, default: 0] &+= 1
        devices[idx].recoveryPhase = .disconnectedFrozen
        invalidateActivePressIfMatches(deviceID: deviceID)
        if globalInputTargetID == deviceID {
            revokeGlobalInputTargetSynchronously(reason: reason, endActiveGestureIfTrusted: false, bumpGlobalEpoch: false)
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

    /// 模拟设备恢复（如演示 B）：仅允许从 `.disconnectedFrozen` 发起恢复（④ 防重复点击恢复幂等空操作）；
    /// 仅递增该设备单路代次，保持 `.recoveringAwaitingPresentation(targetGeneration:)` 冻结态直至匹配新代次与当前绑定的新帧实际呈现后才解除冻结。
    @discardableResult
    public func simulateRecover(deviceID: UUID, produceMetadataFrame: Bool = true) async -> FrameSnapshot? {
        guard let idx = devices.firstIndex(where: { $0.id == deviceID }) else { return nil }
        guard case .disconnectedFrozen = devices[idx].recoveryPhase else {
            return nil
        }
        deviceInteractionEpochs[deviceID, default: 0] &+= 1
        let dev = devices[idx]
        let newKey = await dev.session.currentSessionKey()
        devices[idx].recoveryPhase = .recoveringAwaitingPresentation(targetGeneration: newKey.generation)
        // 若掉线放弃手势时关闭了受污染连接，恢复期重新建立一条全新的不可重绑定回放控制连接。
        if !dev.isPermanentlyViewOnly && dev.session.currentPermitSnapshot.activeConnectionID == nil {
            let mirror = dev.transport
            let freshConn = ReplayControlConnection(
                initiallyOpen: true,
                clock: clock,
                mirrorTarget: mirror
            )
            _ = dev.session.attachControlConnection(freshConn)
            devices[idx].controlConnection = freshConn
        }
        // 换代已按架构边界清空旧画布绑定；恢复流时为仍在打开的宿主窗口重新建立本代次画布绑定。
        if let activeSurfaceBinding = surfaceBindingsByDevice[deviceID] {
            dev.session.bindSurfaceSynchronously(activeSurfaceBinding)
        }
        var frame: FrameSnapshot? = nil
        if produceMetadataFrame {
            let minNextFrameID = (dev.session.currentSnapshot.latestFrame?.frameID ?? 0) &+ 1
            let fid = max(devices[idx].nextFrameID, minNextFrameID)
            devices[idx].nextFrameID = fid &+ 1
            frame = await dev.session.acceptFrameMetadata(
                session: newKey,
                frameID: fid,
                sourceSize: dev.nativeSize,
                orientation: dev.orientation,
                receivedAtNanoseconds: clock.nowNanoseconds()
            )
        }
        let recoverSnap = dev.session.currentPermitSnapshot
        _ = await dev.session.markRecovered(
            controlReady: !dev.isPermanentlyViewOnly,
            capabilities: nil,
            expectedSession: recoverSnap.session,
            expectedConnectionEpoch: recoverSnap.connectionEpoch
        )
        devices[idx].awaitingAutoControlEnableOnFirstFrame = !dev.isPermanentlyViewOnly
            && !dev.session.currentPermitSnapshot.controlReady
        timeline.record(
            deviceID: deviceID,
            sessionGeneration: newKey.generation,
            category: "FaultInjection",
            level: .info,
            message: "\(dev.watermarkID) 恢复流已重建（代次 #\(newKey.generation)），保持冻结直至本窗真实呈现匹配新帧"
        )
        lastStatusMessage = "\(dev.displayName) 已恢复流（代次 #\(newKey.generation)），等待匹配新帧呈现后解除冻结"
        return frame
    }

    /// 旋转设备方向 90°：仅递增目标设备单路代次与会话 geometryID、清空该设备旧呈现凭据与手势，
    /// 绝不递增全局代次打断其他设备（如 A）的活跃按压（②A / P1-R2-3）。
    @discardableResult
    public func rotateDevice(_ deviceID: UUID) async -> FrameSnapshot? {
        guard let idx = devices.firstIndex(where: { $0.id == deviceID }) else { return nil }
        deviceInteractionEpochs[deviceID, default: 0] &+= 1
        // 旋转改变单台设备宽高比，仅清除该设备自身的手动外框覆盖，其余设备手动位置保持不变。
        manualDeviceFrames.removeValue(forKey: deviceID)
        let nextOrientation = devices[idx].orientation.nextClockwise
        devices[idx].orientation = nextOrientation
        invalidateActivePressIfMatches(deviceID: deviceID)
        inputRouter.cancelActiveGesture(forDevice: deviceID, channelTrusted: true)

        let dev = devices[idx]
        let key = await dev.session.currentSessionKey()
        // P1-R2-3：确保旋转元数据帧号严格大于会话当前最新帧号，使旋转前在途旧帧必因 frameID/geometryID 落后被拒收。
        let minNextFrameID = (dev.session.currentSnapshot.latestFrame?.frameID ?? 0) &+ 1
        let fid = max(devices[idx].nextFrameID, minNextFrameID)
        devices[idx].nextFrameID = fid &+ 1
        let frame = await dev.session.acceptFrameMetadata(
            session: key,
            frameID: fid,
            sourceSize: dev.nativeSize,
            orientation: nextOrientation,
            expectedGeometryID: nil,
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

    /// Option / 精准模式在当前窗口就地显示视频坐标（按窗口隔离作用域，副窗 C 坐标绝不串显到主窗控制台）。
    public func updatePrecisionHover(
        in windowID: WorkspaceWindowID,
        on deviceID: UUID,
        viewPoint: CGPoint?,
        viewport: SurfaceViewport
    ) {
        guard isPrecisionActive(in: windowID),
              !isModalPresented(in: windowID),
              let viewPoint,
              let dev = device(withID: deviceID),
              deviceMatchesWindow(dev, windowID: windowID),
              let frame = dev.session.currentSnapshot.latestFrame,
              let inspection = CoordinateMapper.inspect(viewPoint: viewPoint, viewport: viewport, frame: frame) else {
            if activePrecisionOverlay?.windowID == windowID {
                activePrecisionOverlay = nil
            }
            if windowID == .main || windowID == .console || windowID.isDeviceWindow {
                activeInspection = nil
            }
            return
        }
        // ④：主窗控制台读数 `activeInspection` 在旧双容器下仅接受 `.main`（隔绝 `.secondary`）；
        // 独立多窗模式下接受独立设备窗 `.device(id)` 与 `.console` 读数。
        activeInspection = (windowID == .secondary) ? nil : inspection
        activePrecisionOverlay = ActivePrecisionOverlay(
            windowID: windowID,
            deviceID: dev.id,
            deviceName: dev.shortName,
            watermarkID: dev.watermarkID,
            isViewOnly: dev.isPermanentlyViewOnly || dev.session.currentSnapshot.isViewOnly,
            inspection: inspection
        )
    }

    private func deviceMatchesWindow(_ device: OfflineDemoDevice, windowID: WorkspaceWindowID) -> Bool {
        switch windowID {
        case .device(let winDevID):
            return winDevID == device.id
        case .console:
            return true
        case .main, .secondary:
            return device.displayGroupID == windowID.displayGroupID
        }
    }

    /// 兼容旧签名的精准坐标悬停入口，默认归属当前活动窗口。
    public func updatePrecisionHover(
        on deviceID: UUID,
        viewPoint: CGPoint?,
        viewport: SurfaceViewport
    ) {
        updatePrecisionHover(in: activeWindowID, on: deviceID, viewPoint: viewPoint, viewport: viewport)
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

    private func advanceWindowReopenFrameThreshold(for deviceID: UUID) {
        guard let dev = device(withID: deviceID) else { return }
        let snap = dev.session.currentSnapshot
        let gen = snap.session.generation
        let baseline: UInt64
        if let latest = snap.latestFrame, latest.session == snap.session {
            baseline = latest.frameID
        } else {
            baseline = 0
        }
        let requiredMin = baseline &+ 1
        if let existing = windowReopenFrameThresholds[deviceID],
           existing.sessionGeneration == gen {
            windowReopenFrameThresholds[deviceID] = (gen, max(existing.minimumFrameID, requiredMin))
        } else {
            windowReopenFrameThresholds[deviceID] = (gen, requiredMin)
        }
    }

    private func clearDevicePresentationForRebindSynchronously(_ deviceID: UUID) {
        surfaceBindingsByDevice.removeValue(forKey: deviceID)
        surfaceRebindEpochs[deviceID, default: 0] &+= 1
        deviceInteractionEpochs[deviceID, default: 0] &+= 1
        invalidateActivePressIfMatches(deviceID: deviceID)
        if let dev = device(withID: deviceID) {
            dev.session.clearPresentationCredentialSynchronously(clearExpectedBinding: true, cancelGesture: true)
        }
    }

    private func cancelActivePress(in windowID: WorkspaceWindowID) {
        guard let press = activePress else { return }
        switch press {
        case .armed(let armed) where armed.windowID == windowID:
            if armed.activeDragGestureID != nil {
                inputRouter.cancelActiveGesture(forDevice: armed.deviceID, channelTrusted: true)
            }
            activePress = nil
        default:
            if activeWindowID == windowID {
                activePress = nil
            }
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
