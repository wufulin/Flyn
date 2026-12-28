import AppKit
import DeviceCore
import SwiftUI

/// AppKit 独立多窗口（独立浅色控制台 + 每屏独立无边框原生 NSWindow）生命周期、焦点与快捷键监管器。
///
/// 关键约束：
/// - 启动时直接由 `DesktopWindowManager` 创建 1 个浅色半透明控制台浮窗 + 3 个独立顶层无边框设备窗口（A、B、C），
///   绝不创建共享深色画布容器窗口，窗口之间露出真实 macOS 桌面；
/// - 应用失焦立即撤销全局输入权，恢复焦点时不自动恢复；
/// - 焦点按钮、文本输入框及弹层/Sheet 始终优先于单键工作区快捷键；
/// - 快捷键严格绑定真实事件来源窗口，不因 `FloatingConsoleWindow` 处于 `.floating` 层级而误判为系统模态。
@MainActor
final class FlynAppDelegate: NSObject, NSApplicationDelegate {
    let viewModel = WorkspaceViewModel()
    private(set) var windowManager: DesktopWindowManager?
    private var flagsMonitor: Any?
    private var keyDownMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let manager = DesktopWindowManager(
            viewModel: viewModel,
            contentBuilders: DesktopWindowContentBuilders(
                makeConsoleViewController: { vm in
                    NSHostingController(rootView: FloatingConsoleContentView(viewModel: vm))
                },
                makeDeviceViewController: { vm, deviceID in
                    NSHostingController(rootView: BorderlessDeviceWindowContentView(viewModel: vm, deviceID: deviceID))
                },
                makePrecisionHUDViewController: { vm in
                    NSHostingController(rootView: PrecisionHUDContentView(viewModel: vm))
                }
            )
        )
        self.windowManager = manager
        manager.launchWorkspace()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidResignActive),
            name: NSApplication.didResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        // R3 ③：监听系统应用级模态（NSApp.modalWindow），与单窗 Sheet 严格分离；进入即同步全局撤权、退出绝不自动重授权。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAnyWindowKeyTransition),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAnyWindowKeyTransition),
            name: NSWindow.didResignKeyNotification,
            object: nil
        )

        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let optionPressed = event.modifierFlags.contains(.option)
            let shiftPressed = event.modifierFlags.contains(.shift)
            Task { @MainActor [weak self] in
                self?.viewModel.updateModifierFlags(optionPressed: optionPressed, shiftPressed: shiftPressed)
            }
            return event
        }

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalKeyDown(event, viewModel: self.viewModel) ? nil : event
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
        }
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
        }
        windowManager?.shutdown()
        viewModel.shutdownOfflineProducers()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    @objc private func handleAppDidResignActive() {
        viewModel.handleApplicationResignedActive()
    }

    @objc private func handleAppDidBecomeActive() {
        viewModel.handleApplicationDidBecomeActive()
        syncApplicationModalStateIfNeeded()
    }

    @objc private func handleAnyWindowKeyTransition() {
        syncApplicationModalStateIfNeeded()
    }

    private func syncApplicationModalStateIfNeeded() {
        let isSystemAppModal = (NSApp.modalWindow != nil)
        if isSystemAppModal != viewModel.controller.isApplicationModalPresented {
            viewModel.handleApplicationModalChanged(isSystemAppModal)
        }
    }

    private func currentFocusState(for window: NSWindow?, sourceWindowID: WorkspaceWindowID) -> ShortcutFocusState {
        syncApplicationModalStateIfNeeded()
        let isSystemAppModal = (NSApp.modalWindow != nil)
        // 注意：仅将未注册到本工作区的浮动/面板窗口视为外部模态，绝不将已注册的 `.console` 浮窗误判为模态阻断。
        let isUnregisteredElevatedWindow = (window != nil)
            && (viewModel.windowID(for: window) == nil)
            && (window?.level != .normal)
        let isModal = (window?.attachedSheet != nil)
            || isSystemAppModal
            || isUnregisteredElevatedWindow
            || viewModel.controller.isApplicationModalPresented
            || viewModel.controller.isModalPresented(in: sourceWindowID)

        let isMenuOpen = (NSApp.mainMenu?.highlightedItem != nil)
        let responder = window?.firstResponder
        let isTextInput = (responder is NSTextView) || (responder is NSTextField)
        let isButtonOrControl = (responder is NSButton) || (responder is NSControl)
        return ShortcutFocusState(
            isTextInputFocused: isTextInput,
            isButtonOrControlFocused: isButtonOrControl,
            isModalOrPopoverPresented: isModal,
            isMenuOpen: isMenuOpen
        )
    }

    private func handleLocalKeyDown(_ event: NSEvent, viewModel: WorkspaceViewModel) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        guard modifiers.isEmpty else { return false }

        let action: WorkspaceShortcutAction?
        switch event.keyCode {
        case 49: // Space
            action = .toggleSolo
        case 53: // Esc
            action = .escapeRestore
        case 123: // Left arrow
            action = .selectPrevious
        case 124: // Right arrow
            action = .selectNext
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "1": action = .layoutTile
            case "2": action = .layoutFocus
            case "3": action = .layoutOverview
            case "c": action = .toggleConsole
            case "m": action = .togglePrecision
            case "=", "+": action = .zoomIn
            case "-": action = .zoomOut
            case "0": action = .zoomReset
            default: action = nil
            }
        }

        guard let action else { return false }
        // ① 真实事件来源窗归属：严格从 event.window 在注册窗口表中解析来源窗；来源不能确认或已失效时直接忽略。
        guard let sourceWindow = event.window,
              let sourceWindowID = viewModel.windowID(for: sourceWindow) else {
            return false
        }
        let focus = currentFocusState(for: sourceWindow, sourceWindowID: sourceWindowID)
        return viewModel.handleShortcut(action, focus: focus, in: sourceWindowID)
    }
}

@main
struct FlynApp: App {
    @NSApplicationDelegateAdaptor(FlynAppDelegate.self) private var appDelegate

    var body: some Scene {
        // 使用空 Settings 场景承载菜单命令，避免 SwiftUI 自动生成多余的容器主窗；
        // 全部独立无边框设备窗与浅色控制台浮窗均由 `DesktopWindowManager` 原生托管。
        Settings {
            EmptyView()
        }
        .commands {
            CommandMenu("离线工作区") {
                Button("平铺布局 (1)") {
                    appDelegate.viewModel.setWorkspaceLayoutMode(.tile)
                }
                Button("聚焦布局 (2)") {
                    appDelegate.viewModel.setWorkspaceLayoutMode(.focus)
                }
                Button("总览布局 (3)") {
                    appDelegate.viewModel.setWorkspaceLayoutMode(.overview)
                }

                Divider()

                Button("聚焦 / 还原当前设备窗 (Space)") {
                    appDelegate.viewModel.toggleFocusMode(for: appDelegate.viewModel.activeWindowID.deviceID)
                }
                Button("还原布局 (Esc)") {
                    appDelegate.viewModel.escapeRestoreWorkspace()
                }
                Button("收起或展开控制台 (C)") {
                    appDelegate.viewModel.toggleConsoleCollapsed()
                }
                Button("视频像素坐标 (Option / M)") {
                    appDelegate.viewModel.togglePrecisionFromConsole()
                }

                Divider()

                Button("恢复全部已关闭设备窗口") {
                    appDelegate.viewModel.restoreAllDeviceWindows()
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])

                Button("查看离线隔离边界状态…") {
                    appDelegate.viewModel.requestBlockedRealDeviceInfo(in: .console)
                }
            }
        }
    }
}
