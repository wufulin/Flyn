import AppKit
import DeviceCore
import SwiftUI

/// 单台设备的独立顶层无边框原生窗口：
/// - 彻底无系统标题栏与共享画布容器，窗口之间露出真实 macOS 桌面；
/// - 重写 `canBecomeKey` / `canBecomeMain` 以保证无边框窗口真实接收焦点、失焦与快捷键；
/// - `isMovableByWindowBackground = false`，保证画面内手势 100% 保留给手机触控，拖窗仅由画外底部 ~30 pt 拖窗区触发；
/// - `collectionBehavior` 仅指定 `.managed` 与 `.participatesInCycle`（无互斥标志冲突）。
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
        let minShortSide = min(
            DesktopWindowLayoutEngine.minimumVideoWidth,
            DesktopWindowLayoutEngine.minimumVideoHeight
        )
        self.minSize = NSSize(
            width: minShortSide,
            height: minShortSide + DesktopWindowLayoutEngine.bottomDragStripHeight
        )
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 独立浅色半透明紧凑控制台浮窗（1 个）：
/// - 独立于所有手机屏幕窗口，可自由移动、折叠与恢复；
/// - 支持背景拖动并保持高对比浅色外观；
/// - `collectionBehavior` 仅指定 `.managed`、`.participatesInCycle` 与 `.moveToActiveSpace`（无互斥标志冲突）。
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
/// - 仅在 Option/M 激活且产生悬停坐标时按需延迟创建并展示，关闭时完全隐藏；
/// - 严格遵守 `NSWindow.h:104`（`.managed` / `.transient` / `.stationary` 三选一互斥）：
///   仅保留 `[.transient, .ignoresCycle]`，彻底消除互斥标志冲突；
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
        self.collectionBehavior = [.transient, .ignoresCycle]
        self.isReleasedWhenClosed = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 独立多窗口宿主视图构造器（生产绑定 SwiftUI 承载视图，离线无头测试注入零副作用占位控制器且不展示实窗）。
struct DesktopWindowContentBuilders {
    let makeConsoleViewController: @MainActor (WorkspaceViewModel) -> NSViewController
    let makeDeviceViewController: @MainActor (WorkspaceViewModel, UUID) -> NSViewController
    let makePrecisionHUDViewController: @MainActor (WorkspaceViewModel) -> NSViewController

    static let headlessPlaceholder = DesktopWindowContentBuilders(
        makeConsoleViewController: { _ in NSViewController() },
        makeDeviceViewController: { _, _ in NSViewController() },
        makePrecisionHUDViewController: { _ in NSViewController() }
    )
}

/// 原生 AppKit 多窗口管理器：
/// - 管理 1 个独立浅色控制台浮窗 + 每台在线设备 1 个独立顶层无边框 `NSWindow` + 1 个按需创建的外部非激活 Option HUD 窗；
/// - 使用 `DeviceCore.DesktopWindowLifecycleGate` 实施登记先行、delegate 后置、嵌套程序化隔离与单通道防重入同步，
///   彻底消除冷启 `setContentViewController:` 触发同步 `windowDidResize:` 引起的栈溢出递归崩溃（P0）；
/// - 窗口几何缩放与用户内容缩放彻底分离（①），并持久化每个设备窗的手动拖动/缩放位置，开关 Option/显名绝不回位，
///   HUD 严格基于各实窗当前实时 `frame` 计算避让（③）。
@MainActor
final class DesktopWindowManager: NSObject, NSWindowDelegate {
    let viewModel: WorkspaceViewModel
    let lifecycleGate = DesktopWindowLifecycleGate()

    private let contentBuilders: DesktopWindowContentBuilders
    private let presentsWindowsOnScreen: Bool
    private let screenVisibleRectOverride: CGRect?
    private let animationsEnabledOverride: Bool?

    private(set) var consoleWindow: FloatingConsoleWindow?
    private(set) var deviceWindows: [UUID: BorderlessDeviceWindow] = [:]
    private(set) var precisionHUDWindow: PrecisionHUDWindow?

    private var consoleCustomOrigin: CGPoint?
    private var lastAppliedLayoutSignature: DesktopWindowLayoutSignature?

    init(
        viewModel: WorkspaceViewModel,
        contentBuilders: DesktopWindowContentBuilders = .headlessPlaceholder,
        presentsWindowsOnScreen: Bool = true,
        screenVisibleRectOverride: CGRect? = nil,
        animationsEnabledOverride: Bool? = nil
    ) {
        self.viewModel = viewModel
        self.contentBuilders = contentBuilders
        self.presentsWindowsOnScreen = presentsWindowsOnScreen
        self.screenVisibleRectOverride = screenVisibleRectOverride
        self.animationsEnabledOverride = animationsEnabledOverride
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
        lifecycleGate.runSerializedSyncPass {
            lifecycleGate.withProgrammaticMutation {
                let screenRect = currentVisibleScreenRect()
                let layout = computeCurrentLayout(screenRect: screenRect)

                // 1. 先登记、后挂载内容视图、最后挂接 delegate 创建独立浅色半透明控制台浮窗
                ensureConsoleWindowCreated(initialLayout: layout, screenRect: screenRect)

                // 2. 为每台离线设备创建独立顶层无边框原生 NSWindow（A / B / C 共 3 个，各自严格创建 1 次）
                for entry in viewModel.devices {
                    ensureDeviceWindowCreated(for: entry, initialLayout: layout, screenRect: screenRect)
                }

                // 3. 外部 Option HUD 窗按需延迟至首次实际展示时创建（不在冷启路径提前分配）
                applyLayoutFrames(layout, screenRect: screenRect, animated: false)
                lastAppliedLayoutSignature = currentLayoutSignature(screenRect: screenRect)

                // 依次呈现各独立无边框设备窗，并将焦点置于控制台（起始全局输入目标保持为空）。
                if presentsWindowsOnScreen {
                    for entry in viewModel.devices where viewModel.isDeviceWindowOpen(entry.id) {
                        deviceWindows[entry.id]?.orderFront(nil)
                    }
                    consoleWindow?.makeKeyAndOrderFront(nil)
                }
            }
        }
        viewModel.handleWindowActivated(.console)
    }

    func shutdown() {
        lifecycleGate.withProgrammaticMutation {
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
            lifecycleGate.resetAll()
        }
    }

    private func ensureConsoleWindowCreated(
        initialLayout: DesktopWindowLayout,
        screenRect: CGRect
    ) {
        guard consoleWindow == nil else { return }
        lifecycleGate.ensureConsoleWindowOnce {
            let consoleAppKitFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
                initialLayout.consoleFrame,
                in: screenRect
            )
            let console = FloatingConsoleWindow(contentRect: consoleAppKitFrame)
            console.title = "Flyn · 控制台（离线演示）"
            // P0：登记先行，绝不在未登记前挂接 delegate 或装载 contentViewController。
            self.consoleWindow = console
            viewModel.registerWindow(console, as: .console)
            console.contentViewController = contentBuilders.makeConsoleViewController(viewModel)
            console.setFrame(consoleAppKitFrame, display: false, animate: false)
            console.delegate = self
        }
    }

    static func fallbackDeviceWindowTopLeftFrame(
        for entry: ManagedDeviceEntry,
        in screenRect: CGRect
    ) -> CGRect {
        let aspect = entry.effectiveDisplayAspectRatio
        let preferredVideoWidth: CGFloat = aspect >= 1.0 ? 520 : 332
        let proposedSize = CGSize(
            width: preferredVideoWidth,
            height: (preferredVideoWidth / CGFloat(max(0.25, aspect))) + DesktopWindowLayoutEngine.bottomDragStripHeight
        )
        let size = DesktopWindowLayoutEngine.aspectLockedWindowSize(
            proposedSize: proposedSize,
            videoAspectRatio: aspect,
            maxBounds: screenRect.size
        )
        let originX = (screenRect.minX + min(120, max(24, (screenRect.width - size.width) * 0.5))).rounded()
        let originY = (screenRect.minY + min(120, max(22, (screenRect.height - size.height) * 0.5))).rounded()
        return CGRect(origin: CGPoint(x: originX, y: originY), size: size)
    }

    private func ensureDeviceWindowCreated(
        for entry: ManagedDeviceEntry,
        initialLayout: DesktopWindowLayout,
        screenRect: CGRect
    ) {
        guard deviceWindows[entry.id] == nil else { return }
        lifecycleGate.ensureDeviceWindowOnce(deviceID: entry.id) {
            let targetTopLeft = initialLayout.deviceWindows.first(where: { $0.deviceID == entry.id })?.windowFrame
                ?? Self.fallbackDeviceWindowTopLeftFrame(for: entry, in: screenRect)
            let appKitFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
                targetTopLeft,
                in: screenRect
            )
            let win = BorderlessDeviceWindow(deviceID: entry.id, contentRect: appKitFrame)
            win.title = "Flyn · \(entry.shortName)"
            // P0：先写入 deviceWindows 并注册窗口身份，再装载 NSHostingController，最后才挂载 delegate。
            self.deviceWindows[entry.id] = win
            viewModel.registerWindow(win, as: .device(entry.id))
            win.contentViewController = contentBuilders.makeDeviceViewController(viewModel, entry.id)
            win.setFrame(appKitFrame, display: false, animate: false)
            win.delegate = self
        }
    }

    private func ensurePrecisionHUDWindowCreated(initialAppKitFrame: CGRect) -> PrecisionHUDWindow {
        if let existing = precisionHUDWindow {
            return existing
        }
        return lifecycleGate.withProgrammaticMutation {
            let hud = PrecisionHUDWindow(contentRect: initialAppKitFrame)
            self.precisionHUDWindow = hud
            hud.contentViewController = contentBuilders.makePrecisionHUDViewController(viewModel)
            hud.setFrame(initialAppKitFrame, display: false, animate: false)
            return hud
        }
    }

    func syncWindowsAndLayout(force: Bool) {
        lifecycleGate.runSerializedSyncPass {
            let screenRect = currentVisibleScreenRect()
            let signature = currentLayoutSignature(screenRect: screenRect)
            let layout = computeCurrentLayout(screenRect: screenRect)

            // 先同步各独立设备窗的创建与可见性（关闭 / 恢复），不重置任何会话与计数。
            lifecycleGate.withProgrammaticMutation {
                ensureConsoleWindowCreated(initialLayout: layout, screenRect: screenRect)
                for entry in viewModel.devices {
                    let shouldBeOpen = viewModel.isDeviceWindowOpen(entry.id)
                    let presentation = viewModel.windowPresentationState(for: entry.id)
                    if shouldBeOpen {
                        ensureDeviceWindowCreated(for: entry, initialLayout: layout, screenRect: screenRect)
                        if let win = deviceWindows[entry.id] {
                            if let presentation, win.title != presentation.windowTitle {
                                win.title = presentation.windowTitle
                            }
                            if presentsWindowsOnScreen, !win.isVisible {
                                win.orderFront(nil)
                            }
                        }
                    } else if let win = deviceWindows[entry.id] {
                        if let presentation, win.title != presentation.windowTitle {
                            win.title = presentation.windowTitle
                        }
                        if win.isVisible {
                            win.orderOut(nil)
                        }
                    }
                }
            }

            // 仅当显式布局结构签名变化（模式/聚焦/折叠/开闭集合/旋转/屏幕尺寸）或强制刷新时才应用排版；
            // 开关 Option、悬停坐标或切换显名绝不会命中此处，只通过 syncConsoleSizeOnly 微调控制台自身高度。
            if force || signature != lastAppliedLayoutSignature {
                let defaultAnimate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && !force && presentsWindowsOnScreen
                let shouldAnimate = animationsEnabledOverride ?? defaultAnimate
                applyLayoutFrames(layout, screenRect: screenRect, animated: shouldAnimate)
                lastAppliedLayoutSignature = signature
            } else {
                syncConsoleSizeOnly(layout: layout, screenRect: screenRect)
            }
            syncPrecisionHUD()
        }
    }

    func syncPrecisionHUD() {
        guard viewModel.activePrecisionOverlay != nil else {
            if let hud = precisionHUDWindow, hud.isVisible {
                hud.orderOut(nil)
            }
            return
        }
        let screenRect = currentVisibleScreenRect()

        // ③ 实时采集当前控制台与所有可见设备窗的真实屏幕坐标（含手动拖动与缩放后的最新 frame）计算避让位置。
        let liveConsoleTopLeft: CGRect = {
            if let consoleWindow {
                return DesktopWindowLayoutEngine.fromAppKitScreenFrame(consoleWindow.frame, in: screenRect)
            }
            return computeCurrentLayout(screenRect: screenRect).consoleFrame
        }()
        let liveDeviceFrames: [CGRect] = viewModel.devices.compactMap { entry in
            guard viewModel.isDeviceWindowOpen(entry.id),
                  let win = deviceWindows[entry.id] else { return nil }
            return DesktopWindowLayoutEngine.fromAppKitScreenFrame(win.frame, in: screenRect)
        }

        let hudTopLeft = DesktopWindowLayoutEngine.computeExternalPrecisionHUDFrame(
            screenVisibleRect: screenRect,
            consoleFrame: liveConsoleTopLeft,
            deviceWindowFrames: liveDeviceFrames,
            isConsoleCollapsed: viewModel.isConsoleCollapsed
        )
        let hudAppKitFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
            hudTopLeft,
            in: screenRect
        )
        let hud = ensurePrecisionHUDWindowCreated(initialAppKitFrame: hudAppKitFrame)
        lifecycleGate.withProgrammaticMutation {
            hud.setFrame(hudAppKitFrame, display: presentsWindowsOnScreen)
            if presentsWindowsOnScreen, !hud.isVisible {
                hud.orderFront(nil)
            }
        }
    }

    private func orderDeviceWindowFrontWithoutStealingKey(_ deviceID: UUID) {
        guard presentsWindowsOnScreen,
              let win = deviceWindows[deviceID],
              viewModel.isDeviceWindowOpen(deviceID) else { return }
        win.orderFront(nil)
    }

    private func syncConsoleSizeOnly(layout: DesktopWindowLayout, screenRect: CGRect) {
        guard let consoleWindow else { return }
        let currentTopLeft = DesktopWindowLayoutEngine.fromAppKitScreenFrame(
            consoleWindow.frame,
            in: screenRect
        )
        let targetWidth = layout.consoleFrame.width
        let targetHeight = layout.consoleFrame.height
        if abs(currentTopLeft.width - targetWidth) > 0.5
            || abs(currentTopLeft.height - targetHeight) > 0.5 {
            // 仅调整控制台自身尺寸并保持其当前自定义位置，绝不触碰任何设备窗。
            let clampedX = min(max(screenRect.minX + 8, currentTopLeft.minX), max(screenRect.minX + 8, screenRect.maxX - targetWidth - 8))
            let clampedY = min(max(screenRect.minY + 8, currentTopLeft.minY), max(screenRect.minY + 8, screenRect.maxY - targetHeight - 8))
            let resizedTopLeft = CGRect(x: clampedX.rounded(), y: clampedY.rounded(), width: targetWidth, height: targetHeight)
            let targetFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(resizedTopLeft, in: screenRect)
            lifecycleGate.withProgrammaticMutation {
                consoleWindow.setFrame(targetFrame, display: presentsWindowsOnScreen, animate: false)
            }
        }
    }

    private func applyLayoutFrames(
        _ layout: DesktopWindowLayout,
        screenRect: CGRect,
        animated: Bool
    ) {
        lifecycleGate.withProgrammaticMutation {
            if let consoleWindow {
                let consoleFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
                    layout.consoleFrame,
                    in: screenRect
                )
                consoleWindow.setFrame(consoleFrame, display: presentsWindowsOnScreen, animate: animated)
            }

            for item in layout.deviceWindows {
                guard let win = deviceWindows[item.deviceID],
                      viewModel.isDeviceWindowOpen(item.deviceID) else { continue }
                let appKitFrame = DesktopWindowLayoutEngine.toAppKitScreenFrame(
                    item.windowFrame,
                    in: screenRect
                )
                if abs(win.frame.minX - appKitFrame.minX) > 0.5
                    || abs(win.frame.minY - appKitFrame.minY) > 0.5
                    || abs(win.frame.width - appKitFrame.width) > 0.5
                    || abs(win.frame.height - appKitFrame.height) > 0.5 {
                    win.setFrame(appKitFrame, display: presentsWindowsOnScreen, animate: animated)
                }
            }
        }
    }

    private func computeCurrentLayout(screenRect: CGRect) -> DesktopWindowLayout {
        viewModel.computeDesktopLayout(
            screenVisibleRect: screenRect,
            consoleCustomOrigin: consoleCustomOrigin
        )
    }

    private func currentVisibleScreenRect() -> CGRect {
        if let screenVisibleRectOverride {
            return screenVisibleRectOverride
        }
        if let screen = consoleWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first {
            return screen.visibleFrame
        }
        return CGRect(x: 0, y: 0, width: 1512, height: 893)
    }

    private func currentLayoutSignature(screenRect: CGRect) -> DesktopWindowLayoutSignature {
        viewModel.currentDesktopLayoutSignature(screenRect: screenRect)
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
        guard lifecycleGate.shouldForwardUserWindowGeometryEvent() else { return }
        let screenRect = currentVisibleScreenRect()
        if let devWindow = notification.object as? BorderlessDeviceWindow {
            let topLeft = DesktopWindowLayoutEngine.fromAppKitScreenFrame(
                devWindow.frame,
                in: screenRect
            )
            // ③ 持久化手动拖窗坐标，0 控制发送，绝不联动其他设备窗；并即时更新 HUD 避让。
            viewModel.notifyWindowMoved(deviceID: devWindow.deviceID, manualFrame: topLeft)
            syncPrecisionHUD()
        } else if let console = notification.object as? FloatingConsoleWindow {
            let topLeft = DesktopWindowLayoutEngine.fromAppKitScreenFrame(
                console.frame,
                in: screenRect
            )
            consoleCustomOrigin = topLeft.origin
            syncPrecisionHUD()
        }
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let devWindow = sender as? BorderlessDeviceWindow,
              viewModel.devices.contains(where: { $0.id == devWindow.deviceID }) else {
            return frameSize
        }
        let aspect = viewModel.effectiveVideoAspectRatio(for: devWindow.deviceID)
        let locked = DesktopWindowLayoutEngine.aspectLockedWindowSize(
            proposedSize: frameSize,
            videoAspectRatio: aspect,
            maxBounds: currentVisibleScreenRect().size
        )
        return NSSize(width: locked.width, height: locked.height)
    }

    func windowDidResize(_ notification: Notification) {
        guard lifecycleGate.shouldForwardUserWindowGeometryEvent(),
              let devWindow = notification.object as? BorderlessDeviceWindow else { return }
        let screenRect = currentVisibleScreenRect()
        let topLeft = DesktopWindowLayoutEngine.fromAppKitScreenFrame(
            devWindow.frame,
            in: screenRect
        )
        // ① & ③ 仅持久化手动缩放后的窗口几何，0 控制发送、绝不改写内容 zoomScale、绝不联动他窗；并即时更新 HUD 避让。
        viewModel.notifyWindowResized(deviceID: devWindow.deviceID, manualFrame: topLeft)
        syncPrecisionHUD()
    }
}
