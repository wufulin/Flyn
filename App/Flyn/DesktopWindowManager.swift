import AppKit
import DeviceCore
import SwiftUI

/// 单台设备的独立顶层无边框原生窗口：
/// - 彻底无系统标题栏与共享画布容器，窗口之间露出真实 macOS 桌面；
/// - 重写 `canBecomeKey` / `canBecomeMain` 以保证无边框窗口真实接收焦点、失焦与快捷键；
/// - `isMovableByWindowBackground = false`，保证画面内手势 100% 保留给手机触控，拖窗仅由画外底部 ~30 pt 拖窗区触发。
final class BorderlessDeviceWindow: NSWindow {
    let deviceID: UUID

    init(deviceID: UUID, contentRect: NSRect) {
        self.deviceID = deviceID
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.isMovableByWindowBackground = false
        self.level = .normal
        self.collectionBehavior = [.managed, .participatesInCycle]
        self.isReleasedWhenClosed = false
        self.minSize = NSSize(
            width: DesktopWindowLayoutEngine.minimumVideoWidth,
            height: DesktopWindowLayoutEngine.minimumVideoHeight + DesktopWindowLayoutEngine.bottomDragStripHeight
        )
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 独立浅色半透明紧凑控制台浮窗（1 个）：
/// - 独立于所有手机屏幕窗口，可自由移动、折叠与恢复；
/// - 支持背景拖动并保持高对比浅色外观。
final class FloatingConsoleWindow: NSWindow {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.isMovableByWindowBackground = true
        self.level = .floating
        self.collectionBehavior = [.managed, .participatesInCycle, .moveToActiveSpace]
        self.isReleasedWhenClosed = false
        self.appearance = NSAppearance(named: .aqua)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 独立非激活 Option / M 精准像素读数浮层窗：
/// - 仅在 Option/M 激活且产生悬停坐标时展示，关闭时完全隐藏；
/// - 避免在每屏设备窗内常驻额外 44 pt 透明占位，不拦截真实桌面点击，且开关时视频区位移严格为 0 pt。
final class PrecisionHUDWindow: NSWindow {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.level = .floating
        self.ignoresMouseEvents = true
        self.collectionBehavior = [.managed, .transient, .ignoresCycle]
        self.isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 原生 AppKit 多窗口管理器：
/// - 管理 1 个独立浅色控制台浮窗 + 每台在线设备 1 个独立顶层无边框 `NSWindow` + 1 个外部非激活精准坐标 HUD 窗；
/// - 使用 `DeviceCore.DesktopWindowLayoutEngine` 计算屏幕级排布（平铺 / 聚焦 / 总览）；
/// - 拖动或等比缩放单台设备窗时仅影响该窗口自身，严禁向回放发送控制命令，也绝不联动其他设备窗。
@MainActor
final class DesktopWindowManager: NSObject, NSWindowDelegate {
    let viewModel: WorkspaceViewModel

    private(set) var consoleWindow: FloatingConsoleWindow?
    private(set) var deviceWindows: [UUID: BorderlessDeviceWindow] = [:]
    private(set) var precisionHUDWindow: PrecisionHUDWindow?

    private var consoleCustomOrigin: CGPoint?
    private var isApplyingProgrammaticLayout: Bool = false
    private var lastAppliedLayoutSignature: LayoutSignature?
    private var lastBaseScreenWidthByDevice: [UUID: CGFloat] = [:]

    private struct LayoutSignature: Equatable {
        let mode: WorkspaceLayoutMode
        let focusedDeviceID: UUID?
        let isConsoleCollapsed: Bool
        let showsCoordinateLine: Bool
        let openDeviceIDs: [UUID]
        let orientations: [Int]
        let screenRect: CGRect
    }

    init(viewModel: WorkspaceViewModel) {
        self.viewModel = viewModel
        super.init()

        viewModel.onWorkspaceWindowsNeedSync = { [weak self] in
            self?.syncWindowsAndLayout(force: false)
        }
        viewModel.onPrecisionHUDNeedsSync = { [weak self] in
            self?.syncPrecisionHUD()
        }
        viewModel.onBringDeviceWindowToFront = { [weak self] deviceID in
            self?.orderDeviceWindowFrontWithoutStealingKey(deviceID)
        }
    }

    func launchWorkspace() {
        let screenRect = currentVisibleScreenRect()
        let layout = computeCurrentLayout(screenRect: screenRect)

        // 1. 创建独立浅色半透明控制台浮窗
        let consoleAppKitFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
            layout.consoleFrame,
            in: screenRect
        )
        let console = FloatingConsoleWindow(contentRect: consoleAppKitFrame)
        console.title = "Flyn · 控制台（离线演示）"
        console.delegate = self
        console.contentViewController = NSHostingController(
            rootView: FloatingConsoleContentView(viewModel: viewModel)
        )
        self.consoleWindow = console
        viewModel.registerWindow(console, as: .console)

        // 2. 为每台离线设备创建独立顶层无边框原生 NSWindow
        for entry in viewModel.devices {
            ensureDeviceWindowCreated(for: entry, initialLayout: layout, screenRect: screenRect)
        }

        // 3. 创建外部非激活 Option 精准坐标 HUD 窗（初始隐藏，0 占位）
        let initialHUDTopLeft = layout.precisionHUDFrame
            ?? CGRect(
                x: screenRect.minX + 24,
                y: screenRect.minY + 24,
                width: DesktopWindowLayoutEngine.precisionHUDSize.width,
                height: DesktopWindowLayoutEngine.precisionHUDSize.height
            )
        let hudFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
            initialHUDTopLeft,
            in: screenRect
        )
        let hud = PrecisionHUDWindow(contentRect: hudFrame)
        hud.contentViewController = NSHostingController(
            rootView: PrecisionHUDContentView(viewModel: viewModel)
        )
        self.precisionHUDWindow = hud

        applyLayoutFrames(layout, screenRect: screenRect, animated: false)
        lastAppliedLayoutSignature = currentLayoutSignature(screenRect: screenRect)

        // 依次呈现各独立无边框设备窗，并将焦点置于控制台（起始全局输入目标保持为空）。
        for entry in viewModel.devices where viewModel.isDeviceWindowOpen(entry.id) {
            deviceWindows[entry.id]?.orderFront(nil)
        }
        console.makeKeyAndOrderFront(nil)
        viewModel.handleWindowActivated(.console)
    }

    func shutdown() {
        if let consoleWindow {
            viewModel.unregisterWindow(consoleWindow)
            consoleWindow.delegate = nil
            consoleWindow.orderOut(nil)
        }
        for (_, win) in deviceWindows {
            viewModel.unregisterWindow(win)
            win.delegate = nil
            win.orderOut(nil)
        }
        precisionHUDWindow?.orderOut(nil)
        deviceWindows.removeAll()
        consoleWindow = nil
        precisionHUDWindow = nil
    }

    private func ensureDeviceWindowCreated(
        for entry: ManagedDeviceEntry,
        initialLayout: DesktopWindowLayout,
        screenRect: CGRect
    ) {
        guard deviceWindows[entry.id] == nil else { return }
        let targetTopLeft = initialLayout.deviceWindows.first(where: { $0.deviceID == entry.id })?.windowFrame
            ?? CGRect(x: 120, y: 120, width: 332, height: 740)
        let appKitFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
            targetTopLeft,
            in: screenRect
        )
        let win = BorderlessDeviceWindow(deviceID: entry.id, contentRect: appKitFrame)
        win.title = "Flyn · \(entry.shortName)"
        win.delegate = self
        win.contentViewController = NSHostingController(
            rootView: BorderlessDeviceWindowContentView(
                viewModel: viewModel,
                deviceID: entry.id
            )
        )
        deviceWindows[entry.id] = win
        viewModel.registerWindow(win, as: .device(entry.id))
    }

    func syncWindowsAndLayout(force: Bool) {
        let screenRect = currentVisibleScreenRect()
        let signature = currentLayoutSignature(screenRect: screenRect)

        // 先同步各独立设备窗的可见性（关闭 / 恢复），不重置任何会话与计数。
        let layout = computeCurrentLayout(screenRect: screenRect)
        for entry in viewModel.devices {
            let shouldBeOpen = viewModel.isDeviceWindowOpen(entry.id)
            if shouldBeOpen {
                ensureDeviceWindowCreated(for: entry, initialLayout: layout, screenRect: screenRect)
                if let win = deviceWindows[entry.id], !win.isVisible {
                    win.orderFront(nil)
                }
            } else if let win = deviceWindows[entry.id], win.isVisible {
                win.orderOut(nil)
            }
        }

        // 仅当布局模式、聚焦设备、折叠状态、开闭集合或设备旋转方向发生变化时才重新排布所有窗口；
        // 拖动或缩放单个设备窗时不会触发此处，确保其他设备窗绝不跟随移动。
        if force || signature != lastAppliedLayoutSignature {
            let shouldAnimate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !force
            applyLayoutFrames(layout, screenRect: screenRect, animated: shouldAnimate)
            lastAppliedLayoutSignature = signature
        } else {
            // 仍保持控制台自适应高度与外部 HUD 同步。
            syncConsoleSizeOnly(layout: layout, screenRect: screenRect)
        }
        syncPrecisionHUD()
    }

    func syncPrecisionHUD() {
        guard let hud = precisionHUDWindow else { return }
        guard viewModel.activePrecisionOverlay != nil else {
            if hud.isVisible {
                hud.orderOut(nil)
            }
            return
        }
        let screenRect = currentVisibleScreenRect()
        let layout = computeCurrentLayout(screenRect: screenRect)
        guard let hudTopLeft = layout.precisionHUDFrame else {
            if hud.isVisible {
                hud.orderOut(nil)
            }
            return
        }
        let hudAppKitFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
            hudTopLeft,
            in: screenRect
        )
        hud.setFrame(hudAppKitFrame, display: true)
        if !hud.isVisible {
            hud.orderFront(nil)
        }
    }

    private func orderDeviceWindowFrontWithoutStealingKey(_ deviceID: UUID) {
        guard let win = deviceWindows[deviceID], viewModel.isDeviceWindowOpen(deviceID) else { return }
        win.orderFront(nil)
    }

    private func syncConsoleSizeOnly(layout: DesktopWindowLayout, screenRect: CGRect) {
        guard let consoleWindow else { return }
        let targetFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
            layout.consoleFrame,
            in: screenRect
        )
        if abs(consoleWindow.frame.width - targetFrame.width) > 0.5
            || abs(consoleWindow.frame.height - targetFrame.height) > 0.5 {
            isApplyingProgrammaticLayout = true
            defer { isApplyingProgrammaticLayout = false }
            consoleWindow.setFrame(targetFrame, display: true, animate: false)
        }
    }

    private func applyLayoutFrames(
        _ layout: DesktopWindowLayout,
        screenRect: CGRect,
        animated: Bool
    ) {
        isApplyingProgrammaticLayout = true
        defer { isApplyingProgrammaticLayout = false }

        if let consoleWindow {
            let consoleFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
                layout.consoleFrame,
                in: screenRect
            )
            consoleWindow.setFrame(consoleFrame, display: true, animate: animated)
        }

        for item in layout.deviceWindows {
            lastBaseScreenWidthByDevice[item.deviceID] = item.videoRectInWindow.width
            guard let win = deviceWindows[item.deviceID],
                  viewModel.isDeviceWindowOpen(item.deviceID) else { continue }
            let appKitFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
                item.windowFrame,
                in: screenRect
            )
            win.setFrame(appKitFrame, display: true, animate: animated)
        }
    }

    private func computeCurrentLayout(screenRect: CGRect) -> DesktopWindowLayout {
        viewModel.controller.computeDesktopLayout(
            screenVisibleRect: screenRect,
            consoleCustomOrigin: consoleCustomOrigin
        )
    }

    private func currentVisibleScreenRect() -> CGRect {
        if let screen = consoleWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first {
            return screen.visibleFrame
        }
        return CGRect(x: 0, y: 0, width: 1512, height: 893)
    }

    private func currentLayoutSignature(screenRect: CGRect) -> LayoutSignature {
        let openDevices = viewModel.devices.filter { viewModel.isDeviceWindowOpen($0.id) }
        return LayoutSignature(
            mode: viewModel.workspaceLayoutMode,
            focusedDeviceID: viewModel.focusedDeviceID,
            isConsoleCollapsed: viewModel.isConsoleCollapsed,
            showsCoordinateLine: viewModel.activePrecisionOverlay != nil || viewModel.isPrecisionActive(in: .console),
            openDeviceIDs: openDevices.map(\.id),
            orientations: openDevices.map { $0.orientation.rawValue },
            screenRect: screenRect.integral
        )
    }

    // MARK: - NSWindowDelegate

    func windowDidBecomeKey(_ notification: Notification) {
        guard let win = notification.object as? NSWindow,
              let winID = viewModel.windowID(for: win) else { return }
        viewModel.handleWindowActivated(winID)
    }

    func windowWillClose(_ notification: Notification) {
        guard let devWindow = notification.object as? BorderlessDeviceWindow else { return }
        viewModel.handleDeviceWindowClosed(devWindow.deviceID)
    }

    func windowDidMove(_ notification: Notification) {
        guard !isApplyingProgrammaticLayout else { return }
        if let devWindow = notification.object as? BorderlessDeviceWindow {
            // 仅通知该设备窗自身移动，0 控制发送，绝不联动其他设备窗。
            viewModel.notifyWindowMoved(deviceID: devWindow.deviceID)
        } else if let console = notification.object as? FloatingConsoleWindow {
            let screenRect = currentVisibleScreenRect()
            let topLeft = DesktopWindowLayoutEngine.fromAppKitScreenFrame(
                console.frame,
                in: screenRect
            )
            consoleCustomOrigin = topLeft.origin
        }
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let devWindow = sender as? BorderlessDeviceWindow,
              let entry = viewModel.devices.first(where: { $0.id == devWindow.deviceID }) else {
            return frameSize
        }
        let w = Double(max(1, entry.nativeSize.width))
        let h = Double(max(1, entry.nativeSize.height))
        let swaps = (entry.orientation.rawValue == 90 || entry.orientation.rawValue == 270)
        let aspect = swaps ? (h / w) : (w / h)
        let locked = DesktopWindowLayoutEngine.aspectLockedWindowSize(
            proposedSize: frameSize,
            videoAspectRatio: aspect,
            maxBounds: currentVisibleScreenRect().size
        )
        return NSSize(width: locked.width, height: locked.height)
    }

    func windowDidResize(_ notification: Notification) {
        guard !isApplyingProgrammaticLayout,
              let devWindow = notification.object as? BorderlessDeviceWindow else { return }
        let baseW = lastBaseScreenWidthByDevice[devWindow.deviceID] ?? devWindow.frame.width
        let newScale = baseW > 1 ? Double(devWindow.frame.width / baseW) : 1.0
        // 仅通知该设备窗自身缩放，0 控制发送，绝不联动其他设备窗。
        viewModel.notifyWindowResized(deviceID: devWindow.deviceID, newScale: newScale)
    }
}
