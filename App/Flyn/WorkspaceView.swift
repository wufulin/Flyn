import AppKit
import DeviceCore
import Media
import SwiftUI

/// 监听宿主 NSWindow 的注册、激活与关闭事件，不覆盖窗口原有 delegate。
private struct WindowLifecycleObserver: NSViewRepresentable {
    let windowID: WorkspaceWindowID
    let onWindowRegistered: (NSWindow) -> Void
    let onWindowUnregistered: (NSWindow) -> Void
    let onBecameKey: () -> Void
    let onWillClose: () -> Void

    @MainActor
    final class Coordinator: NSObject {
        var onWindowRegistered: (NSWindow) -> Void
        var onWindowUnregistered: (NSWindow) -> Void
        var onBecameKey: () -> Void
        var onWillClose: () -> Void
        weak var observedWindow: NSWindow?

        init(
            onWindowRegistered: @escaping (NSWindow) -> Void,
            onWindowUnregistered: @escaping (NSWindow) -> Void,
            onBecameKey: @escaping () -> Void,
            onWillClose: @escaping () -> Void
        ) {
            self.onWindowRegistered = onWindowRegistered
            self.onWindowUnregistered = onWindowUnregistered
            self.onBecameKey = onBecameKey
            self.onWillClose = onWillClose
        }

        func attach(to window: NSWindow?) {
            guard observedWindow !== window else { return }
            detach()
            guard let window else { return }
            observedWindow = window
            onWindowRegistered(window)
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleDidBecomeKey),
                name: NSWindow.didBecomeKeyNotification,
                object: window
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleWillClose),
                name: NSWindow.willCloseNotification,
                object: window
            )
            if window.isKeyWindow {
                onBecameKey()
            }
        }

        func detach() {
            guard let observedWindow else { return }
            onWindowUnregistered(observedWindow)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: observedWindow)
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: observedWindow)
            self.observedWindow = nil
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        @objc private func handleDidBecomeKey() {
            onBecameKey()
        }

        @objc private func handleWillClose() {
            detach()
            onWillClose()
        }
    }

    final class ProbeView: NSView {
        var onWindowChanged: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChanged?(window)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onWindowRegistered: onWindowRegistered,
            onWindowUnregistered: onWindowUnregistered,
            onBecameKey: onBecameKey,
            onWillClose: onWillClose
        )
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        let coordinator = context.coordinator
        view.onWindowChanged = { window in
            coordinator.attach(to: window)
        }
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        context.coordinator.onWindowRegistered = onWindowRegistered
        context.coordinator.onWindowUnregistered = onWindowUnregistered
        context.coordinator.onBecameKey = onBecameKey
        context.coordinator.onWillClose = onWillClose
        context.coordinator.attach(to: nsView.window)
    }
}

/// 单台手机画布卡片：保持设备真实比例与方向；名称区固定高度确保显隐 0 pt 位移；
/// 仅投屏设备常驻锁图标与「仅投屏」标识且无任何可控入口。
struct DeviceTileView: View {
    let windowID: WorkspaceWindowID
    let entry: ManagedDeviceEntry
    let isGlobalInputTarget: Bool
    let isWindowBrowsed: Bool
    let isHovered: Bool
    let revealLabels: Bool
    let zoomScale: Double
    let isSolo: Bool
    let viewModel: WorkspaceViewModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showCaption: Bool = false
    @State private var hideCaptionTask: Task<Void, Never>?

    private var aspectRatio: CGFloat {
        let size = entry.snapshot.latestFrame?.displayContentPixelSize ?? entry.nativeSize
        return CGFloat(max(0.25, min(4.0, size.aspectRatio)))
    }

    private var strokeColor: Color {
        if isGlobalInputTarget {
            return Color(red: 0.30, green: 0.78, blue: 1.0)
        }
        if entry.isPermanentlyViewOnly || entry.snapshot.isViewOnly {
            return Color.orange.opacity(isWindowBrowsed ? 0.72 : 0.42)
        }
        if entry.isSimulatedDisconnected {
            return Color.red.opacity(0.68)
        }
        return Color.white.opacity(isWindowBrowsed ? 0.44 : 0.22)
    }

    private var accessibilityStatusSummary: String {
        if entry.isPermanentlyViewOnly || entry.snapshot.isViewOnly {
            return "仅投屏只读 · 水印 \(entry.watermarkID) · 禁止控制"
        }
        switch entry.recoveryPhase {
        case .disconnectedFrozen:
            return "已掉线冻结 · 水印 \(entry.watermarkID) · 代次 #\(entry.snapshot.session.generation)"
        case .recoveringAwaitingPresentation:
            return "恢复中等待新帧 · 水印 \(entry.watermarkID) · 代次 #\(entry.snapshot.session.generation)"
        case .live:
            let targetState = isGlobalInputTarget ? "当前唯一输入目标" : "未选中"
            return "\(targetState) · 水印 \(entry.watermarkID) · 代次 #\(entry.snapshot.session.generation) · 计数 \(entry.receivedTapCount)"
        }
    }

    var body: some View {
        VStack(spacing: WorkspaceLayoutMetrics.captionSpacing) {
            DeviceMetalSurfaceView(
                windowID: windowID,
                deviceID: entry.id,
                frameSlot: entry.frameSlot,
                rebindEpoch: entry.surfaceRebindEpoch,
                zoomScale: zoomScale,
                onBindSurface: { binding, activateRenderer in
                    viewModel.handleSurfaceBind(binding, windowID: windowID, onRendererRebind: activateRenderer)
                },
                onFramePresented: { [viewModel] receipt in
                    viewModel.handleFramePresented(receipt)
                },
                onPointerDown: { surfaceID, point, viewport, clickCount in
                    viewModel.handlePointerDown(
                        windowID: windowID,
                        surfaceID: surfaceID,
                        deviceID: entry.id,
                        viewPoint: point,
                        viewport: viewport,
                        clickCount: clickCount
                    )
                },
                onPointerDragged: { surfaceID, point, viewport in
                    viewModel.handlePointerDragged(
                        windowID: windowID,
                        surfaceID: surfaceID,
                        deviceID: entry.id,
                        viewPoint: point,
                        viewport: viewport
                    )
                },
                onPointerUp: { surfaceID, point, viewport in
                    viewModel.handlePointerUp(
                        windowID: windowID,
                        surfaceID: surfaceID,
                        deviceID: entry.id,
                        viewPoint: point,
                        viewport: viewport
                    )
                },
                onHoverChanged: { hovered in
                    if hovered {
                        viewModel.hoveredDeviceID = entry.id
                    } else if viewModel.hoveredDeviceID == entry.id {
                        viewModel.hoveredDeviceID = nil
                    }
                },
                onPointerMoved: { point, viewport in
                    viewModel.updatePrecisionHover(in: windowID, on: entry.id, viewPoint: point, viewport: viewport)
                }
            )
            .aspectRatio(aspectRatio, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: isSolo ? 22 : 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: isSolo ? 22 : 16, style: .continuous)
                    .strokeBorder(strokeColor, lineWidth: isGlobalInputTarget ? 2.4 : 1.0)
            )
            .overlay(alignment: .topLeading) {
                // 常驻静态状态徽标（绝不挤压画面位置）：区分唯一输入目标、仅投屏常驻锁、离线冻结。
                HStack(spacing: 5) {
                    if entry.isPermanentlyViewOnly || entry.snapshot.isViewOnly {
                        Label("仅投屏", systemImage: "lock.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.88), in: Capsule())
                    } else if case .recoveringAwaitingPresentation = entry.recoveryPhase {
                        Label("恢复中 · 等待新帧", systemImage: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.88), in: Capsule())
                    } else if case .disconnectedFrozen = entry.recoveryPhase {
                        Label("已冻结 · 掉线", systemImage: "wifi.slash")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.red.opacity(0.86), in: Capsule())
                    } else if isGlobalInputTarget {
                        Label("当前输入目标 · \(entry.receivedTapCount)", systemImage: "cursorarrow.click.2")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color(red: 0.08, green: 0.54, blue: 0.96).opacity(0.92), in: Capsule())
                    }
                }
                .padding(8)
                .allowsHitTesting(false)
            }
            .shadow(
                color: isGlobalInputTarget
                    ? Color(red: 0.14, green: 0.62, blue: 1.0).opacity(0.38)
                    : Color.black.opacity(0.28),
                radius: isGlobalInputTarget ? 20 : 12,
                y: 6
            )
            .contextMenu {
                Button(isSolo ? "还原视图 (Esc)" : "单机放大 (Space)") {
                    viewModel.toggleSolo(in: windowID, deviceID: entry.id)
                }
                Button("旋转 90°") {
                    viewModel.rotateDevice(entry.id)
                }
                if !entry.isPermanentlyViewOnly {
                    switch entry.recoveryPhase {
                    case .disconnectedFrozen:
                        Button("恢复连接") {
                            viewModel.toggleSimulatedDisconnect(for: entry.id)
                        }
                    case .recoveringAwaitingPresentation:
                        Button("恢复中 · 等待新帧…") {}
                            .disabled(true)
                    case .live:
                        Button("模拟掉线冻结") {
                            viewModel.toggleSimulatedDisconnect(for: entry.id)
                        }
                    }
                }
                Button("内存截图") {
                    viewModel.captureScreenshot(of: entry.id, in: windowID)
                }
                // 仅投屏设备（C）严禁提供任何“切换为可控模式”入口。
            }

            // 画面外固定高度名称槽位：出现与隐藏对视频画面位置位移严格为 0 pt。
            ZStack {
                if isGlobalInputTarget && !showCaption && !isSolo {
                    Capsule()
                        .fill(Color(red: 0.30, green: 0.78, blue: 1.0))
                        .frame(width: 28, height: 3)
                }

                HStack(spacing: 5) {
                    if isGlobalInputTarget {
                        Image(systemName: "arrowtriangle.right.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(Color(red: 0.36, green: 0.82, blue: 1.0))
                    } else if entry.isPermanentlyViewOnly {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange)
                    }
                    Text(entry.snapshot.record.effectiveName)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    if entry.isPermanentlyViewOnly {
                        Text("仅投屏")
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.30), in: Capsule())
                    } else {
                        Text("#\(entry.receivedTapCount)")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color(red: 0.65, green: 0.90, blue: 1.0))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color(red: 0.06, green: 0.13, blue: 0.23).opacity(0.80), in: Capsule())
                .opacity((showCaption || entry.isPermanentlyViewOnly) ? 1 : 0)
            }
            .frame(height: WorkspaceLayoutMetrics.captionSlotHeight)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(entry.snapshot.record.effectiveName)
        .accessibilityValue(accessibilityStatusSummary)
        .accessibilityIdentifier("flyn.tile.\(entry.watermarkID)")
        .onChange(of: isHovered || revealLabels, initial: true) { _, shouldShow in
            hideCaptionTask?.cancel()
            if shouldShow {
                if reduceMotion {
                    showCaption = true
                } else {
                    withAnimation(.easeOut(duration: 0.12)) {
                        showCaption = true
                    }
                }
            } else {
                hideCaptionTask = Task {
                    try? await Task.sleep(for: .milliseconds(220))
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        if reduceMotion {
                            showCaption = false
                        } else {
                            withAnimation(.easeOut(duration: 0.16)) {
                                showCaption = false
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Flyn 叠翼图标（优先加载打包的 FlynMark.png）。
struct FlynBrandMarkView: View {
    let size: CGFloat

    var body: some View {
        if let url = Bundle.main.url(forResource: "FlynMark", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            Image(systemName: "square.stack.3d.up.fill")
                .font(.system(size: size * 0.72, weight: .semibold))
                .foregroundStyle(Color(red: 0.12, green: 0.56, blue: 0.98))
                .frame(width: size, height: size)
        }
    }
}

/// 可收起的小型离线工作台控制台面板。
/// 收起时依然保留品牌叠翼图标、离线演示标示与全局输入目标摘要。
struct ConsolePanelView: View {
    @Bindable var viewModel: WorkspaceViewModel
    let onOpenSecondaryWindow: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if viewModel.isConsoleCollapsed {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(viewModel.globalInputTargetID != nil ? Color(red: 0.24, green: 0.76, blue: 1.0) : Color.secondary)
                        .frame(width: 7, height: 7)
                    Text("离线演示 · \(viewModel.globalInputSummaryText)")
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8)
                )

                Button {
                    if reduceMotion {
                        viewModel.toggleConsoleCollapsed()
                    } else {
                        withAnimation(.spring(duration: 0.2)) {
                            viewModel.toggleConsoleCollapsed()
                        }
                    }
                } label: {
                    FlynBrandMarkView(size: 26)
                        .frame(width: 42, height: 42)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.35), lineWidth: 0.9)
                        )
                }
                .buttonStyle(.plain)
                .help("展开控制台 (C)")
                .accessibilityLabel("展开控制台")
                .accessibilityIdentifier("flyn.console.expand")
            }
            .shadow(color: Color.black.opacity(0.24), radius: 14, y: 6)
        } else {
            VStack(spacing: 10) {
                // 顶部品牌栏与离线演示标识。
                HStack(spacing: 6) {
                    Button {
                        if reduceMotion {
                            viewModel.toggleConsoleCollapsed()
                        } else {
                            withAnimation(.spring(duration: 0.2)) {
                                viewModel.toggleConsoleCollapsed()
                            }
                        }
                    } label: {
                        HStack(spacing: 7) {
                            FlynBrandMarkView(size: 24)
                            Text("Flyn")
                                .font(.system(size: 17, weight: .semibold))
                            Text("离线演示")
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.18), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("收起控制台 (C)")
                    .accessibilityLabel("收起控制台")
                    .accessibilityIdentifier("flyn.console.collapse")

                    Spacer()

                    Button {
                        onOpenSecondaryWindow()
                    } label: {
                        Image(systemName: "display.2")
                            .font(.system(size: 14, weight: .medium))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .help("打开或恢复副窗口（演示 C）")
                    .accessibilityLabel("打开或恢复副窗口")
                    .accessibilityIdentifier("flyn.console.openSecondary")

                    Button {
                        viewModel.requestBlockedRealDeviceInfo(in: .main)
                    } label: {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 14, weight: .medium))
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .help("查看离线隔离边界状态")
                    .accessibilityLabel("查看离线隔离边界状态")
                    .accessibilityIdentifier("flyn.console.offlineBoundary")
                }
                .padding(.top, 2)

                // 全局唯一输入目标摘要条。
                HStack(spacing: 6) {
                    Circle()
                        .fill(viewModel.globalInputTargetID != nil ? Color.green : Color.secondary)
                        .frame(width: 7, height: 7)
                    Text(viewModel.globalInputSummaryText)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                // 主窗口布局模式：平铺 / 聚焦 / 总览。
                HStack(spacing: 2) {
                    ForEach(WorkspaceLayoutMode.allCases, id: \.self) { mode in
                        let isActive = !viewModel.mainWindowState.isSoloMode && viewModel.mainWindowState.layoutMode == mode
                        Button {
                            viewModel.setLayoutMode(mode, in: .main)
                        } label: {
                            Text(mode.displayTitle)
                                .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(
                                    isActive ? Color.white.opacity(0.85) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                                .foregroundStyle(isActive ? Color.primary : Color.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Color.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                // 显式放大 / 还原 + 缩放比例。
                HStack(spacing: 6) {
                    Button {
                        viewModel.toggleSolo(in: .main)
                    } label: {
                        Label(
                            viewModel.mainWindowState.isSoloMode ? "还原 (Esc)" : "放大 (Space)",
                            systemImage: viewModel.mainWindowState.isSoloMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                        )
                        .font(.system(size: 11, weight: .medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Text("\(Int((viewModel.mainWindowState.zoomScale * 100).rounded()))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }

                // 设备列表（显示独立水印、代次、回放收包计数与 C 常驻锁）。
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(viewModel.devices) { entry in
                            let isTarget = viewModel.globalInputTargetID == entry.id
                            Button {
                                viewModel.selectDeviceFromConsole(entry.id)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: entry.isPermanentlyViewOnly ? "lock.fill" : (entry.snapshot.record.platform == .iOS ? "iphone" : "smartphone"))
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(entry.isPermanentlyViewOnly ? Color.orange : (isTarget ? Color.accentColor : Color.primary))
                                        .frame(width: 16)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(entry.snapshot.record.effectiveName)
                                            .font(.system(size: 12.5, weight: isTarget ? .semibold : .regular))
                                            .lineLimit(1)
                                        let location = entry.displayGroupID == WorkspaceWindowID.secondaryDisplayID ? "副窗" : "主窗"
                                        let stateText: String = {
                                            if entry.isPermanentlyViewOnly { return "常驻只读" }
                                            switch entry.recoveryPhase {
                                            case .disconnectedFrozen: return "已冻结"
                                            case .recoveringAwaitingPresentation: return "等待新帧"
                                            case .live: return "计数 \(entry.receivedTapCount)"
                                            }
                                        }()
                                        Text("\(location) · \(entry.watermarkID) · 代次 #\(entry.snapshot.session.generation) · \(stateText)")
                                            .font(.system(size: 10).monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 4)
                                    if entry.isPermanentlyViewOnly {
                                        Text("仅投屏")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.orange)
                                    } else if case .recoveringAwaitingPresentation = entry.recoveryPhase {
                                        Text("恢复中")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.orange)
                                    } else if case .disconnectedFrozen = entry.recoveryPhase {
                                        Text("掉线")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.red)
                                    } else {
                                        Circle()
                                            .fill(isTarget ? Color.accentColor : Color.green)
                                            .frame(width: 7, height: 7)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(
                                    isTarget ? Color.accentColor.opacity(0.18) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .onHover { hovering in
                                viewModel.hoveredDeviceID = hovering ? entry.id : nil
                            }
                        }
                    }
                }
                .frame(maxHeight: 190)

                // FLYN-003 快捷演示动作：B 模拟掉线 / 恢复（等待新帧呈现期间明确提示并禁用重复点击）。
                if let entryB = viewModel.devices.first(where: { $0.role == .deviceB }) {
                    let buttonMeta: (title: String, icon: String, tint: Color, disabled: Bool) = {
                        switch entryB.recoveryPhase {
                        case .disconnectedFrozen:
                            return ("恢复 B 连接（新代次）", "arrow.clockwise.circle", .green, false)
                        case .recoveringAwaitingPresentation:
                            return ("B 恢复中 · 等待新帧呈现…", "arrow.triangle.2.circlepath", .orange, true)
                        case .live:
                            return ("模拟 B 掉线冻结", "wifi.slash", .orange, false)
                        }
                    }()
                    Button {
                        viewModel.toggleSimulatedDisconnect(for: entryB.id)
                    } label: {
                        Label(buttonMeta.title, systemImage: buttonMeta.icon)
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(buttonMeta.tint)
                    .disabled(buttonMeta.disabled)
                }

                // Option 视频像素坐标（严格限定主窗读数，绝不串显副窗 C 坐标）。
                if viewModel.isPrecisionActive(in: .main) {
                    Group {
                        if let overlay = viewModel.activePrecisionOverlay, overlay.windowID == .main {
                            Text("视频像素 X \(overlay.inspection.mapped.videoPixel.x)  Y \(overlay.inspection.mapped.videoPixel.y)")
                        } else {
                            Text("Option 坐标 · 移动指针至主窗设备画面")
                        }
                    }
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.accentColor)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                Divider()

                // 底部快捷工具栏（无真机驱动或 C 解锁按钮）。
                HStack(spacing: 4) {
                    let selected = viewModel.selectedDevice
                    toolbarButton(systemName: "rotate.right", tip: "旋转当前目标 90°", identifier: "flyn.toolbar.rotate") {
                        if let id = selected?.id { viewModel.rotateDevice(id) }
                    }
                    .disabled(selected == nil)

                    toolbarButton(systemName: "camera.viewfinder", tip: "内存截图", identifier: "flyn.toolbar.screenshot") {
                        if let id = selected?.id { viewModel.captureScreenshot(of: id, in: .main) }
                    }
                    .disabled(selected?.snapshot.canCaptureScreenshot != true)

                    toolbarButton(
                        systemName: viewModel.isPrecisionActive(in: .main) ? "scope" : "viewfinder",
                        tip: "视频像素坐标 (Option / M)",
                        identifier: "flyn.toolbar.precision"
                    ) {
                        _ = viewModel.handleShortcut(.togglePrecision, focus: .canvas, in: .main)
                    }

                    toolbarButton(systemName: "minus.magnifyingglass", tip: "缩小 (-)", identifier: "flyn.toolbar.zoomOut") {
                        viewModel.adjustZoom(delta: -0.25, in: .main)
                    }

                    toolbarButton(systemName: "plus.magnifyingglass", tip: "放大 (=)", identifier: "flyn.toolbar.zoomIn") {
                        viewModel.adjustZoom(delta: 0.25, in: .main)
                    }

                    toolbarButton(systemName: "arrow.uturn.backward", tip: "还原视图 (Esc)", identifier: "flyn.toolbar.escape") {
                        viewModel.escapeRestore(in: .main)
                    }
                }
            }
            .padding(12)
            .frame(width: WorkspaceLayoutMetrics.consoleWidth)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.30), lineWidth: 0.9)
            )
            .shadow(color: Color.black.opacity(0.24), radius: 22, y: 10)
        }
    }

    private func toolbarButton(systemName: String, tip: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13.5, weight: .medium))
                .frame(maxWidth: .infinity)
                .frame(height: 28)
        }
        .buttonStyle(.plain)
        .help(tip)
        .accessibilityLabel(tip)
        .accessibilityIdentifier(identifier)
    }
}

/// 主/副工作区视图：接入 `WorkspaceLayoutMetrics` 生产布局几何模型，
/// 两个窗口拥有各自独立的布局、单机放大、缩放状态与归属弹层，全局只允许一个输入目标。
struct WorkspaceView: View {
    @Bindable var viewModel: WorkspaceViewModel
    let windowID: WorkspaceWindowID
    let showsConsole: Bool
    let onOpenSecondaryWindow: () -> Void
    /// 记录本窗最近呈现的截图 `presentationID`，确保迟到 `onDismiss` 仅按原 ID 请求关闭，绝不误伤新图。
    @State private var presentedScreenshotID: UUID? = nil

    private var windowState: WindowViewportState {
        viewModel.windowState(for: windowID)
    }

    private var visibleDevices: [ManagedDeviceEntry] {
        viewModel.devices(in: windowID)
    }

    private var activeWindowPrecisionOverlay: ActivePrecisionOverlay? {
        guard viewModel.isPrecisionActive(in: windowID) else { return nil }
        if let overlay = viewModel.activePrecisionOverlay, overlay.windowID == windowID {
            return overlay
        }
        return nil
    }

    private var shouldShowPrecisionHUD: Bool {
        viewModel.isPrecisionActive(in: windowID)
    }

    private var ownedScreenshotBinding: Binding<CapturedScreenshotItem?> {
        Binding(
            get: {
                viewModel.screenshot(in: windowID)
            },
            set: { newValue in
                if newValue == nil, let id = presentedScreenshotID ?? viewModel.screenshot(in: windowID)?.id {
                    viewModel.dismissScreenshot(in: windowID, presentationID: id)
                }
            }
        )
    }

    private var ownedOfflineBoundaryBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isOfflineBoundaryPresented(in: windowID) },
            set: { presented in
                if !presented {
                    viewModel.dismissOfflineBoundaryInfo(in: windowID)
                }
            }
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let layoutDevices: [(id: UUID, displayAspectRatio: Double)] = {
                if let soloID = windowState.soloDeviceID,
                   let solo = visibleDevices.first(where: { $0.id == soloID }) {
                    let size = solo.snapshot.latestFrame?.displayContentPixelSize ?? solo.nativeSize
                    return [(solo.id, size.aspectRatio)]
                }
                return visibleDevices.map { entry in
                    let size = entry.snapshot.latestFrame?.displayContentPixelSize ?? entry.nativeSize
                    return (entry.id, size.aspectRatio)
                }
            }()
            let layout = WorkspaceLayoutMetrics.computeLayout(
                windowSize: proxy.size,
                showsConsole: showsConsole,
                isConsoleCollapsed: viewModel.isConsoleCollapsed,
                devices: layoutDevices,
                captionsVisible: viewModel.isShiftPressed || viewModel.hoveredDeviceID != nil,
                showsSecondaryHeader: !showsConsole,
                isSoloMode: windowState.isSoloMode,
                showsPrecisionOverlay: shouldShowPrecisionHUD
            )

            ZStack(alignment: .topLeading) {
                LinearGradient(
                    colors: [
                        Color(red: 0.11, green: 0.19, blue: 0.34),
                        Color(red: 0.07, green: 0.13, blue: 0.23)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()

                if let headerRect = layout.secondaryHeaderRect {
                    // 副窗口独立顶部栏（由 WorkspaceLayoutMetrics 预留独立矩形，绝不压挡设备画面）。
                    HStack(spacing: 10) {
                        Label("副窗口 · 仅投屏只读", systemImage: "lock.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.orange.opacity(0.80), in: Capsule())

                        Text(viewModel.globalInputSummaryText)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.84))
                            .lineLimit(1)

                        Spacer()

                        Button(windowState.isSoloMode ? "还原 (Esc)" : "放大 (Space)") {
                            viewModel.toggleSolo(in: windowID)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel(windowState.isSoloMode ? "还原副窗口视图" : "放大副窗口设备")

                        Button("100%") {
                            viewModel.resetZoom(in: windowID)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("重置副窗口缩放至 100%")
                    }
                    .frame(width: headerRect.width, height: headerRect.height)
                    .offset(x: headerRect.minX, y: headerRect.minY)
                }

                stageView(layout: layout)
                    .frame(width: layout.stageRect.width, height: layout.stageRect.height)
                    .offset(x: layout.stageRect.minX, y: layout.stageRect.minY)

                if let consoleRect = layout.consoleRect {
                    ConsolePanelView(
                        viewModel: viewModel,
                        onOpenSecondaryWindow: onOpenSecondaryWindow
                    )
                    .frame(width: consoleRect.width, height: consoleRect.height, alignment: .top)
                    .offset(x: consoleRect.minX, y: consoleRect.minY)
                }

                if let pillRect = layout.collapsedConsolePillRect {
                    HStack {
                        Spacer(minLength: 0)
                        ConsolePanelView(
                            viewModel: viewModel,
                            onOpenSecondaryWindow: onOpenSecondaryWindow
                        )
                    }
                    .frame(width: pillRect.width, height: pillRect.height)
                    .offset(x: pillRect.minX, y: pillRect.minY)
                }

                if let soloRect = layout.soloRestorePillRect, showsConsole {
                    Button {
                        viewModel.escapeRestore(in: windowID)
                    } label: {
                        Label("还原视图 (Esc)", systemImage: "chevron.left")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("还原单机视图")
                    .accessibilityIdentifier("flyn.solo.restore")
                    .frame(width: soloRect.width, height: soloRect.height, alignment: .leading)
                    .offset(x: soloRect.minX, y: soloRect.minY)
                }

                // Muse ④：Option 就地坐标浮层（在当前活动窗口显示设备名、水印与视频像素坐标，收起控制台与副窗 C 悬停均可用）。
                if let precisionRect = layout.precisionOverlayRect, shouldShowPrecisionHUD {
                    inPlacePrecisionHUD
                        .frame(width: precisionRect.width, height: precisionRect.height, alignment: .leading)
                        .offset(x: precisionRect.minX, y: precisionRect.minY)
                        .allowsHitTesting(false)
                }

                if let banner = viewModel.statusBanner, showsConsole {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Text(banner)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.black.opacity(0.76), in: Capsule())
                            Spacer()
                        }
                        .padding(.bottom, 18)
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .allowsHitTesting(false)
                }
            }
        }
        .background(
            WindowLifecycleObserver(
                windowID: windowID,
                onWindowRegistered: { window in
                    viewModel.registerWindow(window, as: windowID)
                },
                onWindowUnregistered: { window in
                    viewModel.unregisterWindow(window)
                },
                onBecameKey: {
                    viewModel.handleWindowActivated(windowID)
                },
                onWillClose: {
                    if windowID == .secondary {
                        viewModel.handleSecondaryWindowClosed()
                    }
                }
            )
        )
        .onAppear {
            if windowID == .secondary {
                viewModel.handleSecondaryWindowOpened()
            }
        }
        .sheet(item: ownedScreenshotBinding, onDismiss: {
            if let id = presentedScreenshotID {
                presentedScreenshotID = nil
                viewModel.dismissScreenshot(in: windowID, presentationID: id)
            }
        }) { item in
            VStack(spacing: 14) {
                Text("\(item.deviceName) · 内存截图（帧 #\(item.snapshot.frameID)）")
                    .font(.headline)
                Image(nsImage: item.image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 400)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                Text("\(item.snapshot.sourceSize.width) × \(item.snapshot.sourceSize.height) px · 方向 \(item.snapshot.orientation.rawValue)°")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("关闭") {
                    viewModel.dismissScreenshot(in: windowID, presentationID: item.id)
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(20)
            .frame(minWidth: 340)
            .onAppear {
                presentedScreenshotID = item.id
            }
        }
        .sheet(isPresented: ownedOfflineBoundaryBinding, onDismiss: {
            viewModel.dismissOfflineBoundaryInfo(in: windowID)
        }) {
            AddDeviceSheet(viewModel: viewModel, windowID: windowID)
        }
    }

    @ViewBuilder
    private var inPlacePrecisionHUD: some View {
        HStack(spacing: 8) {
            Image(systemName: "scope")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color(red: 0.36, green: 0.82, blue: 1.0))
            if let overlay = activeWindowPrecisionOverlay {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(overlay.deviceName) · \(overlay.watermarkID)\(overlay.isViewOnly ? " · 仅投屏" : "")")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text("视频像素 X \(overlay.inspection.mapped.videoPixel.x)  Y \(overlay.inspection.mapped.videoPixel.y)")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color(red: 0.65, green: 0.90, blue: 1.0))
                }
            } else {
                Text("Option 坐标 · 移动指针至当前窗口设备画面")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(red: 0.05, green: 0.11, blue: 0.20).opacity(0.88), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.26), lineWidth: 0.8)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("视频像素坐标浮层")
        .accessibilityIdentifier("flyn.precision.hud.\(windowID.rawValue)")
    }

    @ViewBuilder
    private func stageView(layout: WindowLayoutGeometry) -> some View {
        if let soloID = windowState.soloDeviceID,
           let soloDevice = visibleDevices.first(where: { $0.id == soloID }) {
            let tileFrame = layout.tiles.first(where: { $0.deviceID == soloDevice.id })
            DeviceTileView(
                windowID: windowID,
                entry: soloDevice,
                isGlobalInputTarget: viewModel.globalInputTargetID == soloDevice.id,
                isWindowBrowsed: true,
                isHovered: viewModel.hoveredDeviceID == soloDevice.id,
                revealLabels: viewModel.isShiftPressed,
                zoomScale: windowState.zoomScale,
                isSolo: true,
                viewModel: viewModel
            )
            .frame(
                width: tileFrame?.tileRect.width,
                height: tileFrame?.tileRect.height
            )
        } else if visibleDevices.isEmpty {
            VStack(spacing: 10) {
                Text("当前工作区暂无设备")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.88))
                if windowID == .secondary {
                    Text("设备 C 将在打开副窗口时自动归位")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.65))
                }
            }
        } else {
            switch windowState.layoutMode {
            case .tile:
                let gap = visibleDevices.count >= 3 ? min(WorkspaceLayoutMetrics.tileSpacing, 14) : WorkspaceLayoutMetrics.tileSpacing
                HStack(spacing: gap) {
                    ForEach(visibleDevices) { entry in
                        let tileFrame = layout.tiles.first(where: { $0.deviceID == entry.id })
                        DeviceTileView(
                            windowID: windowID,
                            entry: entry,
                            isGlobalInputTarget: viewModel.globalInputTargetID == entry.id,
                            isWindowBrowsed: windowState.browsedDeviceID == entry.id,
                            isHovered: viewModel.hoveredDeviceID == entry.id,
                            revealLabels: viewModel.isShiftPressed,
                            zoomScale: windowState.zoomScale,
                            isSolo: false,
                            viewModel: viewModel
                        )
                        .frame(
                            width: tileFrame?.tileRect.width,
                            height: tileFrame?.tileRect.height
                        )
                    }
                }
            case .focus:
                HStack(spacing: WorkspaceLayoutMetrics.tileSpacing) {
                    ForEach(visibleDevices.prefix(2)) { entry in
                        DeviceTileView(
                            windowID: windowID,
                            entry: entry,
                            isGlobalInputTarget: viewModel.globalInputTargetID == entry.id,
                            isWindowBrowsed: windowState.browsedDeviceID == entry.id,
                            isHovered: viewModel.hoveredDeviceID == entry.id,
                            revealLabels: viewModel.isShiftPressed,
                            zoomScale: windowState.zoomScale,
                            isSolo: false,
                            viewModel: viewModel
                        )
                    }
                    if visibleDevices.count > 2 {
                        VStack(spacing: 12) {
                            ForEach(visibleDevices.dropFirst(2)) { entry in
                                DeviceTileView(
                                    windowID: windowID,
                                    entry: entry,
                                    isGlobalInputTarget: viewModel.globalInputTargetID == entry.id,
                                    isWindowBrowsed: windowState.browsedDeviceID == entry.id,
                                    isHovered: viewModel.hoveredDeviceID == entry.id,
                                    revealLabels: viewModel.isShiftPressed,
                                    zoomScale: 1.0,
                                    isSolo: false,
                                    viewModel: viewModel
                                )
                            }
                        }
                        .frame(maxWidth: 180)
                    }
                }
            case .overview:
                VStack(spacing: 8) {
                    Text("总览模式 · 全程仅导航，不发送控制")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.86))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.32), in: Capsule())

                    let columns = [GridItem(.adaptive(minimum: 170, maximum: 230), spacing: 16)]
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 16) {
                            ForEach(visibleDevices) { entry in
                                DeviceTileView(
                                    windowID: windowID,
                                    entry: entry,
                                    isGlobalInputTarget: false,
                                    isWindowBrowsed: windowState.browsedDeviceID == entry.id,
                                    isHovered: viewModel.hoveredDeviceID == entry.id,
                                    revealLabels: true,
                                    zoomScale: 1.0,
                                    isSolo: false,
                                    viewModel: viewModel
                                )
                                .frame(height: 320)
                            }
                        }
                        .padding(8)
                    }
                }
            }
        }
    }
}
