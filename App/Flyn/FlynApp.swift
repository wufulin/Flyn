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
    }

    private func currentFocusState(for window: NSWindow?) -> ShortcutFocusState {
        let isModal = (window?.attachedSheet != nil)
            || (NSApp.modalWindow != nil)
            || (window?.level != .normal && window != nil)
            || (viewModel?.isShowingOfflineBoundaryInfo == true)
            || (viewModel?.capturedScreenshot != nil)

        let responder = window?.firstResponder
        let isTextInput = (responder is NSTextView) || (responder is NSTextField)
        let isButtonOrControl = (responder is NSButton) || (responder is NSControl)
        return ShortcutFocusState(
            isTextInputFocused: isTextInput,
            isButtonOrControlFocused: isButtonOrControl,
            isModalOrPopoverPresented: isModal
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
        let focus = currentFocusState(for: event.window ?? NSApp.keyWindow)
        return viewModel.handleShortcut(action, focus: focus)
    }
}

@main
struct FlynApp: App {
    @NSApplicationDelegateAdaptor(FlynAppDelegate.self) private var appDelegate
    @State private var viewModel = WorkspaceViewModel()
    @State private var didAutoOpenSecondaryWindow = false
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup("Flyn · 翎幕（离线演示）", id: "main-workspace") {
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
                    _ = viewModel.handleShortcut(.layoutTile, focus: .canvas)
                }
                Button("聚焦视图 (2)") {
                    _ = viewModel.handleShortcut(.layoutFocus, focus: .canvas)
                }
                Button("总览视图 (3)") {
                    _ = viewModel.handleShortcut(.layoutOverview, focus: .canvas)
                }

                Divider()

                Button("放大 / 还原当前活动窗 (Space)") {
                    _ = viewModel.handleShortcut(.toggleSolo, focus: .canvas)
                }
                Button("还原当前活动窗 (Esc)") {
                    _ = viewModel.handleShortcut(.escapeRestore, focus: .canvas)
                }
                Button("收起或展开控制台 (C)") {
                    _ = viewModel.handleShortcut(.toggleConsole, focus: .canvas)
                }
                Button("视频像素坐标 (Option / M)") {
                    _ = viewModel.handleShortcut(.togglePrecision, focus: .canvas)
                }

                Divider()

                Button("打开或恢复副窗口（演示 C）") {
                    openWindow(id: "secondary-workspace")
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])

                Button("查看离线隔离边界状态…") {
                    viewModel.requestBlockedRealDeviceInfo()
                }
            }
        }

        WindowGroup("Flyn · 副窗口（仅投屏）", id: "secondary-workspace") {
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
