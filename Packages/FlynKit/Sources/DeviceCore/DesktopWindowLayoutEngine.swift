import CoreGraphics
import Foundation

/// 单台独立无边框设备窗口在屏幕工作区中的真实顶层窗口与内部子区域几何（生产与无头测试共用）。
///
/// 关键不变量（严格对照用户原图与 `studio.css` / `layout.js` 几何校准）：
/// - 每台显示设备对应一个独立的顶层无边框 `NSWindow`（`windowFrame` 为屏幕工作区坐标，窗口之间露出真实 macOS 桌面）；
/// - `videoRectInWindow` 始终位于窗口顶部 `(0, 0)`，严格按设备真实宽高比贴合，内部 0 徽标覆盖；
/// - `dragCaptionStripRectInWindow` 位于视频正下方 `6 pt` 处，高 `24 pt`（画外底部总计严格 `30 pt`，专用于拖窗与短签显名，不侵占画内触控手势）；
/// - 窗口内绝不常驻额外 44 pt Option 透明占位区（不压小画面，不拦截真实桌面点击）；
///   Option 坐标读数改由外部独立浮动 HUD 窗口（`DesktopWindowLayout.precisionHUDFrame`）与控制台内联读数承载，
///   确保显名显隐与 Option 开关对每台设备视频矩形的位移严格为 `0 pt`。
public struct DeviceWindowLayoutFrame: Sendable, Equatable {
    public let deviceID: UUID
    public let windowFrame: CGRect
    public let videoRectInWindow: CGRect
    public let captionRectInWindow: CGRect
    public let isFocused: Bool
    public let captionOpacity: Double

    public init(
        deviceID: UUID,
        windowFrame: CGRect,
        videoRectInWindow: CGRect,
        captionRectInWindow: CGRect,
        isFocused: Bool,
        captionOpacity: Double
    ) {
        self.deviceID = deviceID
        self.windowFrame = windowFrame
        self.videoRectInWindow = videoRectInWindow
        self.captionRectInWindow = captionRectInWindow
        self.isFocused = isFocused
        self.captionOpacity = captionOpacity
    }

    /// 视频矩形在屏幕工作区中的绝对位置。
    public var videoRectOnScreen: CGRect {
        videoRectInWindow.offsetBy(dx: windowFrame.minX, dy: windowFrame.minY)
    }

    /// 画外底部短签与拖窗区在屏幕工作区中的绝对位置。
    public var captionRectOnScreen: CGRect {
        captionRectInWindow.offsetBy(dx: windowFrame.minX, dy: windowFrame.minY)
    }
}

/// 触发桌面全量窗口重排的权威结构签名（生产 `DesktopWindowManager` 与无头回归共用）：
/// - 刻意不包含 `showsCoordinateLine` / `captionsVisible`，确保开关 Option、悬停坐标或切换显名绝不触发重排；
/// - 包含 `explicitLayoutActionRevision`（仅在用户显式点击 `平铺`/`聚焦`/`总览`、按键重排或恢复全部时递增），
///   彻底修复「已处于平铺 → 手动拖离 → 再次点击平铺」因 `mode` 未变而跳过重排的缺陷。
public struct DesktopWindowLayoutSignature: Sendable, Equatable {
    public let mode: WorkspaceLayoutMode
    public let focusedDeviceID: UUID?
    public let isConsoleCollapsed: Bool
    public let openDeviceIDs: [UUID]
    public let orientations: [Int]
    public let displaySizes: [PixelSize]
    public let screenRect: CGRect
    public let explicitLayoutActionRevision: UInt64

    public init(
        mode: WorkspaceLayoutMode,
        focusedDeviceID: UUID?,
        isConsoleCollapsed: Bool,
        openDeviceIDs: [UUID],
        orientations: [Int],
        displaySizes: [PixelSize] = [],
        screenRect: CGRect,
        explicitLayoutActionRevision: UInt64
    ) {
        self.mode = mode
        self.focusedDeviceID = focusedDeviceID
        self.isConsoleCollapsed = isConsoleCollapsed
        self.openDeviceIDs = openDeviceIDs
        self.orientations = orientations
        self.displaySizes = displaySizes
        self.screenRect = screenRect
        self.explicitLayoutActionRevision = explicitLayoutActionRevision
    }
}

/// 控制台瞬态状态提示的单调版本状态（`DeviceCore` 生产与 `WorkspaceViewModel` / 无头回归共用）：
/// - 每次发布或显式清除均严格递增 `revision`；
/// - 迟到异步回调须校验 `expectedRevision`，过期自动消失定时器须校验 `ifMatchingRevision`，
///   严禁旧回调覆写新消息，也严禁旧定时器误清后续同文案新提示。
public struct ConsoleStatusBannerState: Sendable, Equatable {
    public let message: String?
    public let revision: UInt64

    public init(message: String? = nil, revision: UInt64 = 0) {
        self.message = message
        self.revision = revision
    }
}

/// 控制台状态提示在竖向排版中的承载方式（生产 `FloatingConsoleContentView` 与无头逻辑模型共用）。
public enum ConsoleStatusBannerPlacement: Sendable, Equatable {
    /// 旧版 `4382aa3` 行为：在 `VStack` 内条件插入独立横幅行（产生 `+height + sectionSpacing = +31 pt` 垂直高度增长）。
    case separateRow(height: CGFloat)
    /// 修复后行为：仅替换 `consoleStatusCapacityRow` 固定高度状态槽的左侧状态文本区，右侧「每页台数」Menu 始终保留原位（提示显隐高度差 `0 pt`、工具行位移 `0 pt`）。
    case inlineInStatusRowLeftSlot
}

/// 生产 `FloatingConsoleContentView` 竖向结构度量（单一真源：SwiftUI 视图与无头回归直接消费同一常量与核算方法）。
public struct ConsoleVerticalLayoutMetrics: Sendable, Equatable {
    public let padding: CGFloat
    public let sectionSpacing: CGFloat
    public let headerHeight: CGFloat
    public let modeBarHeight: CGFloat
    public let statusRowHeight: CGFloat
    public let deviceRowHeight: CGFloat
    public let deviceRowSpacing: CGFloat
    public let precisionRowHeight: CGFloat
    public let dividerHeight: CGFloat
    public let bottomActionsHeight: CGFloat
    public let bannerPlacement: ConsoleStatusBannerPlacement

    public init(
        padding: CGFloat,
        sectionSpacing: CGFloat,
        headerHeight: CGFloat,
        modeBarHeight: CGFloat,
        statusRowHeight: CGFloat,
        deviceRowHeight: CGFloat,
        deviceRowSpacing: CGFloat,
        precisionRowHeight: CGFloat,
        dividerHeight: CGFloat,
        bottomActionsHeight: CGFloat,
        bannerPlacement: ConsoleStatusBannerPlacement
    ) {
        self.padding = padding
        self.sectionSpacing = sectionSpacing
        self.headerHeight = headerHeight
        self.modeBarHeight = modeBarHeight
        self.statusRowHeight = statusRowHeight
        self.deviceRowHeight = deviceRowHeight
        self.deviceRowSpacing = deviceRowSpacing
        self.precisionRowHeight = precisionRowHeight
        self.dividerHeight = dividerHeight
        self.bottomActionsHeight = bottomActionsHeight
        self.bannerPlacement = bannerPlacement
    }

    /// 当前生产控制台使用的竖向结构度量（单源真值：仅替换 24 pt 状态槽左侧文本区，右侧每页台数 Menu 始终保留，提示显隐 0 pt 高度差与 0 pt 工具行位移）。
    public static let production = ConsoleVerticalLayoutMetrics(
        padding: DesktopWindowLayoutEngine.consolePadding,
        sectionSpacing: 8,
        headerHeight: 24,
        modeBarHeight: 34,
        statusRowHeight: 24,
        deviceRowHeight: 35,
        deviceRowSpacing: 4,
        precisionRowHeight: 22,
        dividerHeight: 1,
        bottomActionsHeight: 30,
        bannerPlacement: .inlineInStatusRowLeftSlot
    )
}

/// 控制台竖向排版与底部工具行坐标的离线几何模型核算结果（纯布局公式核算，不等同于真实 AppKit 窗口内 `NSHostingController` 实测）。
public struct ConsoleVerticalLayoutSnapshot: Sendable, Equatable {
    public let nominalWindowHeight: CGFloat
    public let contentRequiredHeight: CGFloat
    /// 布局公式核算的有效窗口高度：`max(nominalWindowHeight, contentRequiredHeight)`（纯公式下界估算，实窗行为仍须实窗复核）。
    public let effectiveWindowHeight: CGFloat
    public let statusRowMinY: CGFloat
    public let statusRowHeight: CGFloat
    public let preservesPageCapacityMenuSlot: Bool
    public let deviceListMinY: CGFloat
    public let bottomToolbarMinY: CGFloat

    public init(
        nominalWindowHeight: CGFloat,
        contentRequiredHeight: CGFloat,
        effectiveWindowHeight: CGFloat,
        statusRowMinY: CGFloat,
        statusRowHeight: CGFloat,
        preservesPageCapacityMenuSlot: Bool,
        deviceListMinY: CGFloat,
        bottomToolbarMinY: CGFloat
    ) {
        self.nominalWindowHeight = nominalWindowHeight
        self.contentRequiredHeight = contentRequiredHeight
        self.effectiveWindowHeight = effectiveWindowHeight
        self.statusRowMinY = statusRowMinY
        self.statusRowHeight = statusRowHeight
        self.preservesPageCapacityMenuSlot = preservesPageCapacityMenuSlot
        self.deviceListMinY = deviceListMinY
        self.bottomToolbarMinY = bottomToolbarMinY
    }
}

/// 完整桌面多窗口排版结果：1 个独立浅色半透明控制台窗口 + N 个独立无边框设备窗口 + 可选外部独立 Option HUD 浮窗。
public struct DesktopWindowLayout: Sendable, Equatable {
    public let screenVisibleRect: CGRect
    public let layoutMode: WorkspaceLayoutMode
    public let consoleFrame: CGRect
    public let consoleCornerRadius: CGFloat
    public let consolePadding: CGFloat
    public let isConsoleCollapsed: Bool
    public let deviceGap: CGFloat
    public let deviceWindows: [DeviceWindowLayoutFrame]
    /// 仅当 Option / M 开启时非 nil；以独立非激活 HUD 浮窗承载，绝不在设备窗内常驻额外透明占位区。
    public let precisionHUDFrame: CGRect?

    public init(
        screenVisibleRect: CGRect,
        layoutMode: WorkspaceLayoutMode,
        consoleFrame: CGRect,
        consoleCornerRadius: CGFloat = DesktopWindowLayoutEngine.consoleCornerRadius,
        consolePadding: CGFloat = DesktopWindowLayoutEngine.consolePadding,
        isConsoleCollapsed: Bool,
        deviceGap: CGFloat,
        deviceWindows: [DeviceWindowLayoutFrame],
        precisionHUDFrame: CGRect?
    ) {
        self.screenVisibleRect = screenVisibleRect
        self.layoutMode = layoutMode
        self.consoleFrame = consoleFrame
        self.consoleCornerRadius = consoleCornerRadius
        self.consolePadding = consolePadding
        self.isConsoleCollapsed = isConsoleCollapsed
        self.deviceGap = deviceGap
        self.deviceWindows = deviceWindows
        self.precisionHUDFrame = precisionHUDFrame
    }
}

/// 屏幕级真实多窗口排版引擎（`DeviceCore` 生产模块，AppKit 窗口管理器与无头回归共用）。
///
/// 布局参数严格校准自原型 `studio.css:7, 28–46, 51–93` 与 `layout.js:118–153`：
/// - 控制台宽度：`clamp(screenW * 0.188, 248, 306)`，圆角 `23 pt`，内边距 `12 pt`，右侧垂直居中且高度随设备行数自适应；
/// - 画外底部拖窗短签槽：`captionSpacing (6 pt) + captionSlotHeight (24 pt) = 30 pt`（0 额外 44 pt Option 透明占位）；
/// - 屏间距与屏宽在 `1881×826 pt`（4 台对照）下自然贴近原图 `332–338 pt` 屏宽与 `27–30 pt` 间距，
///   并在 `1512×893 pt` 与 `1920×1080 pt`（3 台与 4 台）自适应零重叠、零裁切。
public enum DesktopWindowLayoutEngine {
    public struct DeviceInput: Sendable, Equatable {
        public let id: UUID
        public let displayAspectRatio: Double
        public let isOpen: Bool
        public let userScale: Double

        public init(
            id: UUID,
            displayAspectRatio: Double,
            isOpen: Bool = true,
            userScale: Double = 1.0
        ) {
            self.id = id
            self.displayAspectRatio = displayAspectRatio
            self.isOpen = isOpen
            self.userScale = userScale
        }
    }

    // MARK: - 控制台与画外底部短签常量（对齐 studio.css）

    public static let consoleWidthRatio: CGFloat = 0.188
    public static let consoleMinWidth: CGFloat = 248
    public static let consoleMaxWidth: CGFloat = 306
    public static let consoleCornerRadius: CGFloat = 23
    public static let consolePadding: CGFloat = 12
    public static let consoleCollapsedSize = CGSize(width: 246, height: 44)

    /// 单设备独立窗口画外底部短签与拖窗区：视频下 `6 pt` + 短签高 `24 pt` = 严格 `30 pt`（无额外 44 pt 透明区）。
    public static let captionSpacing: CGFloat = 6
    public static let captionSlotHeight: CGFloat = 24
    public static let bottomDragStripHeight: CGFloat = captionSpacing + captionSlotHeight // 30 pt

    public static let precisionHUDSize = CGSize(width: 272, height: 42)
    public static let minimumVideoWidth: CGFloat = 120
    public static let minimumVideoHeight: CGFloat = 180

    /// 按设备列表行数计算紧凑自适应控制台高度（严格单行列表项 `38 pt`，对齐 `studio.css:56–87`）。
    public static func consoleAdaptiveHeight(
        deviceCount: Int,
        showsCoordinateLine: Bool,
        maxScreenHeight: CGFloat
    ) -> CGFloat {
        let visibleRows = min(max(1, deviceCount), 6)
        let headerH: CGFloat = 54
        let modeBarH: CGFloat = 33
        let statusRowH: CGFloat = 32
        let listH = CGFloat(visibleRows) * 39
        let coordH: CGFloat = showsCoordinateLine ? 24 : 0
        let toolsH: CGFloat = 50
        let total = headerH + modeBarH + statusRowH + listH + coordH + toolsH + 10
        return min(max(248, total), max(248, maxScreenHeight - 42)).rounded()
    }

    /// 核算 `FloatingConsoleContentView` 在有/无 `statusBanner` 下的真实垂直内容需求高度、托管窗高与底部工具行 Y 坐标。
    public static func consoleVerticalLayout(
        deviceCount: Int,
        showsCoordinateLine: Bool,
        hasStatusBanner: Bool,
        maxScreenHeight: CGFloat,
        metrics: ConsoleVerticalLayoutMetrics = .production
    ) -> ConsoleVerticalLayoutSnapshot {
        let visibleRows = min(max(1, deviceCount), 6)
        let nominal = consoleAdaptiveHeight(
            deviceCount: deviceCount,
            showsCoordinateLine: showsCoordinateLine,
            maxScreenHeight: maxScreenHeight
        )
        let spacing = metrics.sectionSpacing
        var y = metrics.padding
        y += metrics.headerHeight + spacing
        y += metrics.modeBarHeight + spacing
        let statusRowMinY = y
        y += metrics.statusRowHeight + spacing
        let deviceListMinY = y
        let deviceListHeight = CGFloat(visibleRows) * metrics.deviceRowHeight
            + CGFloat(max(0, visibleRows - 1)) * metrics.deviceRowSpacing
        y += deviceListHeight + spacing
        if showsCoordinateLine {
            y += metrics.precisionRowHeight + spacing
        }
        if hasStatusBanner {
            switch metrics.bannerPlacement {
            case .separateRow(let bannerHeight):
                y += bannerHeight + spacing
            case .inlineInStatusRowLeftSlot:
                break
            }
        }
        y += metrics.dividerHeight + spacing
        let bottomToolbarMinY = y
        y += metrics.bottomActionsHeight + metrics.padding
        let required = y.rounded()
        return ConsoleVerticalLayoutSnapshot(
            nominalWindowHeight: nominal,
            contentRequiredHeight: required,
            effectiveWindowHeight: max(nominal, required),
            statusRowMinY: statusRowMinY,
            statusRowHeight: metrics.statusRowHeight,
            preservesPageCapacityMenuSlot: true,
            deviceListMinY: deviceListMinY,
            bottomToolbarMinY: bottomToolbarMinY
        )
    }

    /// 计算 1 个独立浮窗控制台 + N 个独立无边框设备窗口 + 可选外部 Option HUD 在屏幕工作区中的真实 `frame`。
    /// - Parameter manualDeviceFrames: 用户手动拖动或等比缩放后的设备窗实时工作区坐标；若存在则优先保留其自定义位置与尺寸，
    ///   且外部 Option HUD 严格基于合并后的实时设备窗与控制台坐标计算避让位置。
    public static func computeLayout(
        screenVisibleRect: CGRect,
        layoutMode: WorkspaceLayoutMode,
        focusedDeviceID: UUID?,
        devices: [DeviceInput],
        isConsoleCollapsed: Bool,
        captionsVisible: Bool,
        precisionOverlayDeviceID: UUID? = nil,
        consoleCustomOrigin: CGPoint? = nil,
        manualDeviceFrames: [UUID: CGRect] = [:]
    ) -> DesktopWindowLayout {
        let screenW = max(640, screenVisibleRect.width)
        let screenH = max(480, screenVisibleRect.height)

        let marginX = clamp(screenW * 0.028, min: 24, max: 54).rounded()
        let marginY: CGFloat = 22
        let consoleGutter = clamp(screenW * 0.021, min: 18, max: 40).rounded()
        let expandedConsoleW = clamp(screenW * consoleWidthRatio, min: consoleMinWidth, max: consoleMaxWidth).rounded()
        let expandedConsoleH = consoleAdaptiveHeight(
            deviceCount: devices.count,
            showsCoordinateLine: precisionOverlayDeviceID != nil,
            maxScreenHeight: screenH
        )
        let consoleSize = isConsoleCollapsed
            ? consoleCollapsedSize
            : CGSize(width: expandedConsoleW, height: expandedConsoleH)

        // 1. 独立浅色半透明控制台窗口：右侧垂直居中（收起时右上紧凑浮条）。
        let defaultConsoleX = screenVisibleRect.minX + screenW - marginX - consoleSize.width
        let defaultConsoleY: CGFloat = isConsoleCollapsed
            ? (screenVisibleRect.minY + 14)
            : (screenVisibleRect.minY + max(marginY, (screenH - consoleSize.height) * 0.5)).rounded()

        let clampedConsoleOrigin: CGPoint
        if let custom = consoleCustomOrigin {
            let cx = min(max(screenVisibleRect.minX + 8, custom.x), screenVisibleRect.maxX - consoleSize.width - 8)
            let cy = min(max(screenVisibleRect.minY + 8, custom.y), screenVisibleRect.maxY - consoleSize.height - 8)
            clampedConsoleOrigin = CGPoint(x: cx.rounded(), y: cy.rounded())
        } else {
            clampedConsoleOrigin = CGPoint(x: defaultConsoleX.rounded(), y: defaultConsoleY.rounded())
        }
        let consoleFrame = CGRect(origin: clampedConsoleOrigin, size: consoleSize)

        // 2. 设备窗口工作区：严格避让右侧控制台。
        let workMinX = screenVisibleRect.minX + marginX
        let workMinY: CGFloat
        let workMaxX: CGFloat
        if isConsoleCollapsed {
            workMinY = max(screenVisibleRect.minY + marginY, consoleFrame.maxY + 12)
            workMaxX = screenVisibleRect.maxX - marginX
        } else {
            workMinY = screenVisibleRect.minY + marginY
            workMaxX = min(screenVisibleRect.maxX - marginX, consoleFrame.minX - consoleGutter)
        }
        let workMaxY = screenVisibleRect.maxY - marginY
        let workRect = CGRect(
            x: workMinX,
            y: workMinY,
            width: max(200, workMaxX - workMinX),
            height: max(240, workMaxY - workMinY)
        )

        let openDevices = devices.filter(\.isOpen)
        let baseGap = clamp(workRect.width * 0.020, min: 14, max: 30).rounded()

        guard !openDevices.isEmpty else {
            return DesktopWindowLayout(
                screenVisibleRect: screenVisibleRect,
                layoutMode: layoutMode,
                consoleFrame: consoleFrame,
                isConsoleCollapsed: isConsoleCollapsed,
                deviceGap: baseGap,
                deviceWindows: [],
                precisionHUDFrame: nil
            )
        }

        let captionOpacity: Double = captionsVisible ? 1.0 : 0.0
        let resolvedFocusID: UUID = {
            if let focusedDeviceID, openDevices.contains(where: { $0.id == focusedDeviceID }) {
                return focusedDeviceID
            }
            return openDevices[0].id
        }()

        let computedFrames: [DeviceWindowLayoutFrame]
        let actualGap: CGFloat
        switch layoutMode {
        case .tile:
            actualGap = baseGap
            computedFrames = layoutTiled(
                openDevices: openDevices,
                in: workRect,
                gapX: actualGap,
                captionOpacity: captionOpacity
            )
        case .focus:
            actualGap = min(baseGap, 24)
            computedFrames = layoutFocused(
                openDevices: openDevices,
                focusedID: resolvedFocusID,
                in: workRect,
                gap: actualGap,
                captionOpacity: captionOpacity
            )
        case .overview:
            actualGap = clamp(workRect.width * 0.016, min: 12, max: 24).rounded()
            computedFrames = layoutOverview(
                openDevices: openDevices,
                in: workRect,
                gap: actualGap,
                captionOpacity: 1.0
            )
        }

        // 合并用户手动拖动/缩放后的自定义设备窗几何（③：开关 Option、切换显名或刷新时绝不重置手动位置与尺寸）。
        let frames: [DeviceWindowLayoutFrame] = computedFrames.map { item in
            guard let manual = manualDeviceFrames[item.deviceID] else {
                return item
            }
            let clampedOriginX = min(
                max(screenVisibleRect.minX, manual.minX),
                max(screenVisibleRect.minX, screenVisibleRect.maxX - manual.width)
            )
            let clampedOriginY = min(
                max(screenVisibleRect.minY, manual.minY),
                max(screenVisibleRect.minY, screenVisibleRect.maxY - manual.height)
            )
            let preserved = CGRect(
                x: clampedOriginX.rounded(),
                y: clampedOriginY.rounded(),
                width: manual.width.rounded(),
                height: manual.height.rounded()
            )
            return makeDeviceWindowFrame(
                deviceID: item.deviceID,
                windowFrame: preserved,
                isFocused: item.isFocused,
                captionOpacity: item.captionOpacity
            )
        }

        // 3. 外部独立 Option 浮窗 HUD：仅开启 Option/M 时按实时设备窗与控制台坐标计算避让，绝不改写设备窗 frame（0 pt 位移）。
        let hudFrame: CGRect? = precisionOverlayDeviceID.flatMap { _ in
            computeExternalPrecisionHUDFrame(
                screenVisibleRect: screenVisibleRect,
                consoleFrame: consoleFrame,
                deviceWindowFrames: frames.map(\.windowFrame),
                isConsoleCollapsed: isConsoleCollapsed
            )
        }

        return DesktopWindowLayout(
            screenVisibleRect: screenVisibleRect,
            layoutMode: layoutMode,
            consoleFrame: consoleFrame,
            isConsoleCollapsed: isConsoleCollapsed,
            deviceGap: actualGap,
            deviceWindows: frames,
            precisionHUDFrame: hudFrame
        )
    }

    /// 调整单台设备独立无边框窗口尺寸时，严格保持其视频宽高比并保留 30 pt 画外底部短签拖窗区。
    public static func aspectLockedWindowSize(
        proposedSize: CGSize,
        videoAspectRatio: Double,
        maxBounds: CGSize
    ) -> CGSize {
        let aspect = CGFloat(max(0.25, min(4.0, videoAspectRatio)))
        let minVideoW = aspect >= 1.0 ? minimumVideoHeight : minimumVideoWidth
        let minVideoH = aspect >= 1.0 ? minimumVideoWidth : minimumVideoHeight
        let maxVideoW = max(minVideoW, maxBounds.width)
        let maxVideoH = max(minVideoH, maxBounds.height - bottomDragStripHeight)

        let proposedVideoW = max(minVideoW, min(maxVideoW, proposedSize.width))
        var videoH = proposedVideoW / aspect
        var videoW = proposedVideoW
        if videoH > maxVideoH {
            videoH = maxVideoH
            videoW = videoH * aspect
        }
        if videoH < minVideoH {
            videoH = minVideoH
            videoW = videoH * aspect
            if videoW > maxVideoW {
                videoW = maxVideoW
                videoH = videoW / aspect
            }
        }
        return CGSize(
            width: videoW.rounded(.toNearestOrAwayFromZero),
            height: (videoH + bottomDragStripHeight).rounded(.toNearestOrAwayFromZero)
        )
    }

    /// 将左上原点工作区矩形转换为 AppKit 左下原点屏幕坐标（用于设置 `NSWindow.setFrame`）。
    public static func toAppKitScreenFrame(_ topLeftRect: CGRect, in screenVisibleFrame: CGRect) -> CGRect {
        let appKitY = screenVisibleFrame.maxY - (topLeftRect.minY - screenVisibleFrame.minY) - topLeftRect.height
        return CGRect(
            x: topLeftRect.minX,
            y: appKitY,
            width: topLeftRect.width,
            height: topLeftRect.height
        )
    }

    /// 将 AppKit 左下原点窗口坐标反向转换为左上原点工作区坐标。
    public static func fromAppKitScreenFrame(_ appKitRect: CGRect, in screenVisibleFrame: CGRect) -> CGRect {
        let topY = screenVisibleFrame.minY + (screenVisibleFrame.maxY - appKitRect.maxY)
        return CGRect(
            x: appKitRect.minX,
            y: topY,
            width: appKitRect.width,
            height: appKitRect.height
        )
    }

    // MARK: - 平铺 / 聚焦 / 总览具体排布算法

    private static func layoutTiled(
        openDevices: [DeviceInput],
        in workRect: CGRect,
        gapX: CGFloat,
        captionOpacity: Double
    ) -> [DeviceWindowLayoutFrame] {
        let columns = openDevices.count <= 4 ? openDevices.count : Int(ceil(Double(openDevices.count) / 2.0))
        let rows = Int(ceil(Double(openDevices.count) / Double(max(1, columns))))
        let gapY: CGFloat = 20

        let cellW = max(minimumVideoWidth, (workRect.width - gapX * CGFloat(max(0, columns - 1))) / CGFloat(max(1, columns)))
        let cellH = max(minimumVideoHeight + bottomDragStripHeight, (workRect.height - gapY * CGFloat(max(0, rows - 1))) / CGFloat(max(1, rows)))

        var result: [DeviceWindowLayoutFrame] = []
        for row in 0..<rows {
            let startIdx = row * columns
            let endIdx = min(openDevices.count, startIdx + columns)
            let rowDevices = Array(openDevices[startIdx..<endIdx])
            let rowSizes = rowDevices.map { fittedWindowSize(for: $0, maxWidth: cellW, maxHeight: cellH) }
            let rowTotalW = rowSizes.reduce(0) { $0 + $1.width } + gapX * CGFloat(max(0, rowDevices.count - 1))
            let rowMaxH = rowSizes.map(\.height).max() ?? cellH
            var cursorX = workRect.minX + max(0, (workRect.width - rowTotalW) * 0.5)
            let rowBaseY = rows == 1
                ? workRect.minY + max(0, (workRect.height - rowMaxH) * 0.5)
                : workRect.minY + CGFloat(row) * (cellH + gapY) + max(0, (cellH - rowMaxH) * 0.5)

            for (idx, dev) in rowDevices.enumerated() {
                let winSize = rowSizes[idx]
                let winY = rowBaseY + (rowMaxH - winSize.height) * 0.5
                let frame = CGRect(x: cursorX.rounded(), y: winY.rounded(), width: winSize.width, height: winSize.height)
                result.append(makeDeviceWindowFrame(
                    deviceID: dev.id,
                    windowFrame: frame,
                    isFocused: false,
                    captionOpacity: captionOpacity
                ))
                cursorX += winSize.width + gapX
            }
        }
        return result
    }

    private static func layoutFocused(
        openDevices: [DeviceInput],
        focusedID: UUID,
        in workRect: CGRect,
        gap: CGFloat,
        captionOpacity: Double
    ) -> [DeviceWindowLayoutFrame] {
        guard let focusedDevice = openDevices.first(where: { $0.id == focusedID }) else {
            return layoutTiled(openDevices: openDevices, in: workRect, gapX: gap, captionOpacity: captionOpacity)
        }
        let others = openDevices.filter { $0.id != focusedID }

        if others.isEmpty {
            let winSize = fittedWindowSize(for: focusedDevice, maxWidth: workRect.width, maxHeight: workRect.height)
            let frame = CGRect(
                x: (workRect.minX + (workRect.width - winSize.width) * 0.5).rounded(),
                y: (workRect.minY + (workRect.height - winSize.height) * 0.5).rounded(),
                width: winSize.width,
                height: winSize.height
            )
            return [makeDeviceWindowFrame(
                deviceID: focusedDevice.id,
                windowFrame: frame,
                isFocused: true,
                captionOpacity: captionOpacity
            )]
        }

        let sideColumnMaxW = min(220, max(140, workRect.width * 0.26))
        let primaryMaxW = max(minimumVideoWidth, workRect.width - sideColumnMaxW - gap)
        let primarySize = fittedWindowSize(for: focusedDevice, maxWidth: primaryMaxW, maxHeight: workRect.height)

        let sideGap: CGFloat = 14
        let sideSlotH = max(
            minimumVideoHeight * 0.72 + bottomDragStripHeight,
            (workRect.height - sideGap * CGFloat(max(0, others.count - 1))) / CGFloat(others.count)
        )
        let sideSizes = others.map { fittedWindowSize(for: $0, maxWidth: sideColumnMaxW, maxHeight: sideSlotH, allowCompact: true) }
        let sideMaxW = sideSizes.map(\.width).max() ?? sideColumnMaxW
        let combinedW = primarySize.width + gap + sideMaxW
        let startX = workRect.minX + max(0, (workRect.width - combinedW) * 0.5)

        let primaryFrame = CGRect(
            x: startX.rounded(),
            y: (workRect.minY + max(0, (workRect.height - primarySize.height) * 0.5)).rounded(),
            width: primarySize.width,
            height: primarySize.height
        )

        var frames: [DeviceWindowLayoutFrame] = [
            makeDeviceWindowFrame(
                deviceID: focusedDevice.id,
                windowFrame: primaryFrame,
                isFocused: true,
                captionOpacity: captionOpacity
            )
        ]

        let sideTotalH = sideSizes.reduce(0) { $0 + $1.height } + sideGap * CGFloat(max(0, others.count - 1))
        var cursorY = workRect.minY + max(0, (workRect.height - sideTotalH) * 0.5)
        let sideOriginX = primaryFrame.maxX + gap
        for (idx, dev) in others.enumerated() {
            let sz = sideSizes[idx]
            let frame = CGRect(
                x: (sideOriginX + (sideMaxW - sz.width) * 0.5).rounded(),
                y: cursorY.rounded(),
                width: sz.width,
                height: sz.height
            )
            frames.append(makeDeviceWindowFrame(
                deviceID: dev.id,
                windowFrame: frame,
                isFocused: false,
                captionOpacity: captionOpacity
            ))
            cursorY += sz.height + sideGap
        }
        return frames
    }

    private static func layoutOverview(
        openDevices: [DeviceInput],
        in workRect: CGRect,
        gap: CGFloat,
        captionOpacity: Double
    ) -> [DeviceWindowLayoutFrame] {
        let count = openDevices.count
        let columns: Int = count <= 4 ? count : Int(ceil(sqrt(Double(count))))
        let rows = Int(ceil(Double(count) / Double(max(1, columns))))
        let cellW = max(120, (workRect.width - gap * CGFloat(max(0, columns - 1))) / CGFloat(max(1, columns)))
        let cellH = max(210, (workRect.height - gap * CGFloat(max(0, rows - 1))) / CGFloat(max(1, rows)))
        let overviewMaxH = max(minimumVideoHeight + bottomDragStripHeight, cellH * 0.84)

        var frames: [DeviceWindowLayoutFrame] = []
        for row in 0..<rows {
            let startIdx = row * columns
            let endIdx = min(count, startIdx + columns)
            let rowDevices = Array(openDevices[startIdx..<endIdx])
            let rowSizes = rowDevices.map { fittedWindowSize(for: $0, maxWidth: cellW, maxHeight: overviewMaxH, allowCompact: true) }
            let rowTotalW = rowSizes.reduce(0) { $0 + $1.width } + gap * CGFloat(max(0, rowDevices.count - 1))
            let rowMaxH = rowSizes.map(\.height).max() ?? overviewMaxH
            var cursorX = workRect.minX + max(0, (workRect.width - rowTotalW) * 0.5)
            let rowBaseY = rows == 1
                ? workRect.minY + max(0, (workRect.height - rowMaxH) * 0.5)
                : workRect.minY + CGFloat(row) * (cellH + gap) + max(0, (cellH - rowMaxH) * 0.5)

            for (idx, dev) in rowDevices.enumerated() {
                let sz = rowSizes[idx]
                let frame = CGRect(
                    x: cursorX.rounded(),
                    y: (rowBaseY + (rowMaxH - sz.height) * 0.5).rounded(),
                    width: sz.width,
                    height: sz.height
                )
                frames.append(makeDeviceWindowFrame(
                    deviceID: dev.id,
                    windowFrame: frame,
                    isFocused: false,
                    captionOpacity: captionOpacity
                ))
                cursorX += sz.width + gap
            }
        }
        return frames
    }

    /// 计算外部独立 Option HUD 浮窗位置（③ 实窗实时坐标避让）：
    /// 基于当前所有可见设备窗与控制台的实时 `frame`，在多组候选安全槽与边缘扫描中优先选取与所有窗口严格 0 交集的位置；
    /// 若整个屏幕被完全铺满则退回最小重叠面积候选，确保不遮挡被手动拖到任意位置的设备窗与控制台。
    public static func computeExternalPrecisionHUDFrame(
        screenVisibleRect: CGRect,
        consoleFrame: CGRect,
        deviceWindowFrames: [CGRect],
        isConsoleCollapsed: Bool
    ) -> CGRect {
        let hudW = min(max(220, consoleFrame.width), precisionHUDSize.width)
        let hudH = precisionHUDSize.height
        let pad: CGFloat = 12

        var candidates: [CGRect] = [
            // 1. 控制台正下方
            CGRect(x: consoleFrame.maxX - hudW, y: consoleFrame.maxY + pad, width: hudW, height: hudH),
            // 2. 控制台正上方
            CGRect(x: consoleFrame.maxX - hudW, y: consoleFrame.minY - hudH - pad, width: hudW, height: hudH),
            // 3. 屏幕左上安全区
            CGRect(x: screenVisibleRect.minX + 20, y: screenVisibleRect.minY + pad, width: hudW, height: hudH),
            // 4. 屏幕左下安全区
            CGRect(x: screenVisibleRect.minX + 20, y: screenVisibleRect.maxY - hudH - pad, width: hudW, height: hudH),
            // 5. 屏幕顶部居中
            CGRect(x: (screenVisibleRect.midX - hudW * 0.5).rounded(), y: screenVisibleRect.minY + pad, width: hudW, height: hudH),
            // 6. 屏幕底部居中
            CGRect(x: (screenVisibleRect.midX - hudW * 0.5).rounded(), y: screenVisibleRect.maxY - hudH - pad, width: hudW, height: hudH),
            // 7. 屏幕右上 / 右下安全区
            CGRect(x: screenVisibleRect.maxX - hudW - 20, y: screenVisibleRect.minY + pad, width: hudW, height: hudH),
            CGRect(x: screenVisibleRect.maxX - hudW - 20, y: screenVisibleRect.maxY - hudH - pad, width: hudW, height: hudH),
            // 8. 控制台左侧上下角
            CGRect(x: consoleFrame.minX - hudW - pad, y: consoleFrame.minY, width: hudW, height: hudH),
            CGRect(x: consoleFrame.minX - hudW - pad, y: consoleFrame.maxY - hudH, width: hudW, height: hudH)
        ]

        if isConsoleCollapsed {
            let collapsedSafeW = min(precisionHUDSize.width, max(180, consoleFrame.minX - screenVisibleRect.minX - 40))
            candidates.insert(
                CGRect(x: screenVisibleRect.minX + 24, y: screenVisibleRect.minY + 14, width: collapsedSafeW, height: min(hudH, consoleFrame.height)),
                at: 2
            )
        }

        // 9. 补充沿屏幕四边与中轴的确定性网格扫描候选，处理设备窗拖至任意位置的情况
        let xs: [CGFloat] = [
            screenVisibleRect.minX + 16,
            (screenVisibleRect.minX + screenVisibleRect.width * 0.25 - hudW * 0.5).rounded(),
            (screenVisibleRect.midX - hudW * 0.5).rounded(),
            (screenVisibleRect.minX + screenVisibleRect.width * 0.75 - hudW * 0.5).rounded(),
            screenVisibleRect.maxX - hudW - 16
        ]
        let ys: [CGFloat] = [
            screenVisibleRect.minY + 12,
            screenVisibleRect.maxY - hudH - 12,
            (screenVisibleRect.midY - hudH * 0.5).rounded()
        ]
        for y in ys {
            for x in xs {
                candidates.append(CGRect(x: x, y: y, width: hudW, height: hudH))
            }
        }

        let obstacles = [consoleFrame] + deviceWindowFrames
        var bestFallback = candidates[0]
        var bestOverlapArea = CGFloat.greatestFiniteMagnitude

        for cand in candidates {
            guard screenVisibleRect.contains(cand) else { continue }
            var overlapArea: CGFloat = 0
            for obs in obstacles {
                let inter = cand.intersection(obs)
                if !inter.isNull && !inter.isEmpty {
                    overlapArea += inter.width * inter.height
                }
            }
            if overlapArea == 0 {
                return cand
            }
            if overlapArea < bestOverlapArea {
                bestOverlapArea = overlapArea
                bestFallback = cand
            }
        }
        return bestFallback
    }

    private static func fittedWindowSize(
        for device: DeviceInput,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        allowCompact: Bool = false
    ) -> CGSize {
        let aspect = CGFloat(max(0.25, min(4.0, device.displayAspectRatio)))
        let availVideoH = max(allowCompact ? 110 : minimumVideoHeight, maxHeight - bottomDragStripHeight)
        let availVideoW = max(allowCompact ? 80 : minimumVideoWidth, maxWidth)

        var videoW: CGFloat
        var videoH: CGFloat
        if availVideoW / max(1, availVideoH) > aspect {
            videoH = availVideoH
            videoW = videoH * aspect
        } else {
            videoW = availVideoW
            videoH = videoW / aspect
        }

        let scale = CGFloat(max(0.65, min(1.35, device.userScale)))
        if scale != 1.0 {
            let scaledW = min(availVideoW, videoW * scale)
            let scaledH = scaledW / aspect
            if scaledH <= availVideoH {
                videoW = scaledW
                videoH = scaledH
            }
        }

        return CGSize(
            width: videoW.rounded(.toNearestOrAwayFromZero),
            height: (videoH + bottomDragStripHeight).rounded(.toNearestOrAwayFromZero)
        )
    }

    private static func makeDeviceWindowFrame(
        deviceID: UUID,
        windowFrame: CGRect,
        isFocused: Bool,
        captionOpacity: Double
    ) -> DeviceWindowLayoutFrame {
        let videoH = max(1, windowFrame.height - bottomDragStripHeight)
        let videoRect = CGRect(x: 0, y: 0, width: windowFrame.width, height: videoH)
        let captionRect = CGRect(
            x: 0,
            y: videoRect.maxY + captionSpacing,
            width: windowFrame.width,
            height: captionSlotHeight
        )
        return DeviceWindowLayoutFrame(
            deviceID: deviceID,
            windowFrame: windowFrame,
            videoRectInWindow: videoRect,
            captionRectInWindow: captionRect,
            isFocused: isFocused,
            captionOpacity: captionOpacity
        )
    }

    private static func clamp(_ value: CGFloat, min minVal: CGFloat, max maxVal: CGFloat) -> CGFloat {
        Swift.min(maxVal, Swift.max(minVal, value))
    }
}
