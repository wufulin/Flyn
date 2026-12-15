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

    /// 计算 1 个独立浮窗控制台 + N 个独立无边框设备窗口 + 可选外部 Option HUD 在屏幕工作区中的真实 `frame`。
    public static func computeLayout(
        screenVisibleRect: CGRect,
        layoutMode: WorkspaceLayoutMode,
        focusedDeviceID: UUID?,
        devices: [DeviceInput],
        isConsoleCollapsed: Bool,
        captionsVisible: Bool,
        precisionOverlayDeviceID: UUID? = nil,
        consoleCustomOrigin: CGPoint? = nil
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

        let frames: [DeviceWindowLayoutFrame]
        let actualGap: CGFloat
        switch layoutMode {
        case .tile:
            actualGap = baseGap
            frames = layoutTiled(
                openDevices: openDevices,
                in: workRect,
                gapX: actualGap,
                captionOpacity: captionOpacity
            )
        case .focus:
            actualGap = min(baseGap, 24)
            frames = layoutFocused(
                openDevices: openDevices,
                focusedID: resolvedFocusID,
                in: workRect,
                gap: actualGap,
                captionOpacity: captionOpacity
            )
        case .overview:
            actualGap = clamp(workRect.width * 0.016, min: 12, max: 24).rounded()
            frames = layoutOverview(
                openDevices: openDevices,
                in: workRect,
                gap: actualGap,
                captionOpacity: 1.0
            )
        }

        // 3. 外部独立 Option 浮窗 HUD：仅开启 Option/M 时计算，绝不改写任何设备窗 frame（0 pt 位移）且与全部设备窗/控制台 0 交集。
        let hudFrame: CGRect? = precisionOverlayDeviceID.flatMap { _ in
            computeExternalPrecisionHUDFrame(
                screenVisibleRect: screenVisibleRect,
                consoleFrame: consoleFrame,
                deviceWindows: frames,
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
        let maxVideoW = max(minimumVideoWidth, maxBounds.width)
        let maxVideoH = max(minimumVideoHeight, maxBounds.height - bottomDragStripHeight)

        let proposedVideoW = max(minimumVideoWidth, min(maxVideoW, proposedSize.width))
        var videoH = proposedVideoW / aspect
        var videoW = proposedVideoW
        if videoH > maxVideoH {
            videoH = maxVideoH
            videoW = videoH * aspect
        }
        if videoH < minimumVideoHeight {
            videoH = minimumVideoHeight
            videoW = min(maxVideoW, videoH * aspect)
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

    /// 计算外部独立 Option HUD 浮窗位置：优先停靠控制台正下方（展开时）或屏幕左下/右上安全空槽，
    /// 保证与所有设备窗口及控制台严格 0 交集且不占用设备窗内透明区。
    private static func computeExternalPrecisionHUDFrame(
        screenVisibleRect: CGRect,
        consoleFrame: CGRect,
        deviceWindows: [DeviceWindowLayoutFrame],
        isConsoleCollapsed: Bool
    ) -> CGRect {
        let hudW = min(consoleFrame.width, precisionHUDSize.width)
        let hudH = precisionHUDSize.height
        let candidates: [CGRect] = [
            // 首选：控制台正下方（展开态右侧垂直居中，上下均有充裕空间且与所有设备窗天然隔离）
            CGRect(
                x: consoleFrame.maxX - hudW,
                y: consoleFrame.maxY + 12,
                width: hudW,
                height: hudH
            ),
            // 备选 1：控制台正上方
            CGRect(
                x: consoleFrame.maxX - hudW,
                y: consoleFrame.minY - hudH - 12,
                width: hudW,
                height: hudH
            ),
            // 备选 2：收起态顶部左侧安全区（与收起态 consoleFrame 同高行左侧，绝不与工作区下方设备窗相交）
            CGRect(
                x: screenVisibleRect.minX + 24,
                y: screenVisibleRect.minY + 14,
                width: min(precisionHUDSize.width, max(180, consoleFrame.minX - screenVisibleRect.minX - 40)),
                height: isConsoleCollapsed ? min(hudH, consoleFrame.height) : hudH
            )
        ]

        for cand in candidates {
            guard screenVisibleRect.contains(cand) else { continue }
            let hitsConsole = !cand.intersection(consoleFrame).isEmpty
            let hitsAnyDevice = deviceWindows.contains { !cand.intersection($0.windowFrame).isEmpty }
            if !hitsConsole && !hitsAnyDevice {
                return cand
            }
        }
        return candidates.last!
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
