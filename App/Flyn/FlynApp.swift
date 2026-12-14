import AppKit
import DeviceCore
import SwiftUI

/// AppKit 窗口焦点、修饰键与焦点优先快捷键监管器（FLYN-004）。
///
/// 关键约束：
/// - 应用失焦立即撤销全局输入权，恢复焦点时不自动恢复；
/// - 焦点按钮、文本输入框及弹层/Sheet 始终优先于单键工作区快捷键；
/// - 快捷键仅作用于当前活动窗口。
@MainActor
final class FlynAppDelegate: NSObject, NSApplicationDelegate {
    weak var viewModel: WorkspaceViewModel?
    private var flagsMonitor: Any?
    private var keyDownMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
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
        // R3 ③：监听应用级窗口焦点切换以同步检测系统应用级模态（NSApp.modalWindow），
        // 与普通窗口 Sheet（activeModalsByWindow）严格分离；进入时同步全局撤权、退出绝不自动重授权。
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
                self?.viewModel?.updateModifierFlags(optionPressed: optionPressed, shiftPressed: shiftPressed)
            }
            return event
        }

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let vm = self.viewModel else { return event }
            return self.handleLocalKeyDown(event, viewModel: vm) ? nil : event
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let flagsMonitor {
            NSEvent.removeMonitor(flagsMonitor)
        }
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
        }
        viewModel?.shutdownOfflineProducers()
    }

    @objc private func handleAppDidResignActive() {
        viewModel?.handleApplicationResignedActive()
    }

    @objc private func handleAppDidBecomeActive() {
        viewModel?.handleApplicationDidBecomeActive()
        syncApplicationModalStateIfNeeded()
    }

    @objc private func handleAnyWindowKeyTransition() {
        syncApplicationModalStateIfNeeded()
    }

    private func syncApplicationModalStateIfNeeded() {
        guard let vm = viewModel else { return }
        let isSystemAppModal = (NSApp.modalWindow != nil)
        if isSystemAppModal != vm.controller.isApplicationModalPresented {
            vm.handleApplicationModalChanged(isSystemAppModal)
        }
    }

    private func currentFocusState(for window: NSWindow?, sourceWindowID: WorkspaceWindowID) -> ShortcutFocusState {
        syncApplicationModalStateIfNeeded()
        let isSystemAppModal = (NSApp.modalWindow != nil)
        let isModal = (window?.attachedSheet != nil)
            || isSystemAppModal
            || (window?.level != .normal && window != nil)
            || (viewModel?.controller.isApplicationModalPresented == true)
            || (viewModel?.controller.isModalPresented(in: sourceWindowID) == true)

        let isMenuOpen = (NSApp.mainMenu?.highlightedItem != nil)
        // 注：AppKit `firstResponder` 可可靠识别文本框、弹窗及开启全键盘访问后的按钮/控件；
        // SwiftUI 未启用全键盘访问时的焦点语义需在真实桌面实窗阶段人工核验。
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
        // ① 真实事件来源窗归属：严格从 event.window 在注册窗口表中解析来源窗；来源不能确认或已失效时直接忽略，绝不转交他窗。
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
    @State private var viewModel = WorkspaceViewModel()
    @State private var didAutoOpenSecondaryWindow = false
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        // P1-3：主窗与副窗均采用单实例 Window 场景，重复点击按钮或快捷键仅复用唯一实例，不另开副本。
        Window("Flyn · 翎幕（离线演示）", id: "main-workspace") {
            WorkspaceView(
                viewModel: viewModel,
                windowID: .main,
                showsConsole: true,
                onOpenSecondaryWindow: {
                    openWindow(id: "secondary-workspace")
                }
            )
            .frame(
                minWidth: WorkspaceLayoutMetrics.mainMinimumSize.width,
                minHeight: WorkspaceLayoutMetrics.mainMinimumSize.height
            )
            .onAppear {
                appDelegate.viewModel = viewModel
                if !didAutoOpenSecondaryWindow {
                    didAutoOpenSecondaryWindow = true
                    openWindow(id: "secondary-workspace")
                    // 冷启动打开副窗后将焦点归还主窗（不自动授予任何设备输入权）。
                    Task { @MainActor in
                        NSApp.windows.first(where: { $0.title.contains("主") || $0.title.contains("翎幕") })?.makeKeyAndOrderFront(nil)
                    }
                }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(
            width: WorkspaceLayoutMetrics.mainStandardSize.width,
            height: WorkspaceLayoutMetrics.mainStandardSize.height
        )
        .commands {
            CommandMenu("离线工作区") {
                Button("平铺视图 (1)") {
                    _ = viewModel.handleShortcut(.layoutTile, focus: .canvas, in: viewModel.activeWindowID)
                }
                Button("聚焦视图 (2)") {
                    _ = viewModel.handleShortcut(.layoutFocus, focus: .canvas, in: viewModel.activeWindowID)
                }
                Button("总览视图 (3)") {
                    _ = viewModel.handleShortcut(.layoutOverview, focus: .canvas, in: viewModel.activeWindowID)
                }

                Divider()

                Button("放大 / 还原当前活动窗 (Space)") {
                    _ = viewModel.handleShortcut(.toggleSolo, focus: .canvas, in: viewModel.activeWindowID)
                }
                Button("还原当前活动窗 (Esc)") {
                    _ = viewModel.handleShortcut(.escapeRestore, focus: .canvas, in: viewModel.activeWindowID)
                }
                Button("收起或展开控制台 (C)") {
                    _ = viewModel.handleShortcut(.toggleConsole, focus: .canvas, in: .main)
                }
                Button("视频像素坐标 (Option / M)") {
                    _ = viewModel.handleShortcut(.togglePrecision, focus: .canvas, in: viewModel.activeWindowID)
                }

                Divider()

                Button("打开或恢复副窗口（演示 C）") {
                    openWindow(id: "secondary-workspace")
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])

                Button("查看离线隔离边界状态…") {
                    viewModel.requestBlockedRealDeviceInfo(in: .main)
                }
            }
        }

        Window("Flyn · 副窗口（仅投屏）", id: "secondary-workspace") {
            WorkspaceView(
                viewModel: viewModel,
                windowID: .secondary,
                showsConsole: false,
                onOpenSecondaryWindow: {}
            )
            .frame(
                minWidth: WorkspaceLayoutMetrics.secondaryMinimumSize.width,
                minHeight: WorkspaceLayoutMetrics.secondaryMinimumSize.height
            )
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 760, height: 580)
    }
}
