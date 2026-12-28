import AppKit
import DeviceCore
import Media
import SwiftUI

// MARK: - 共享视觉基础组件

/// 浅色半透明毛玻璃背景（强制 Aqua 浅色外观，对齐原型与用户原图浮窗控制台质感）。
private struct LightGlassBackground: NSViewRepresentable {
    let cornerRadius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .aqua)
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.appearance = NSAppearance(named: .aqua)
        nsView.layer?.cornerRadius = cornerRadius
    }
}

/// 画外底部 ~30 pt 拖窗手柄：仅在该区域拦截左键拖动并调用 `window.performDrag(with:)`，
/// 确保手机画内 100% 留给设备触控手势、拖窗 0 控制发送且不联动其他设备窗。
private struct WindowDragHandleRepresentable: NSViewRepresentable {
    final class DragHandleNSView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            true
        }
    }

    func makeNSView(context: Context) -> DragHandleNSView {
        DragHandleNSView()
    }

    func updateNSView(_ nsView: DragHandleNSView, context: Context) {}
}

/// 翎幕 Flyn 叠翼品牌图标：优先复用仓库打包的 `FlynMark.png` 原生品牌素材，仅在无资源包预览环境回退矢量叠翼。
struct FlynStackedWingIcon: View {
    let size: CGFloat

    @MainActor
    private static let bundledMarkImage: NSImage? = {
        guard let url = Bundle.main.url(forResource: "FlynMark", withExtension: "png") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }()

    var body: some View {
        Group {
            if let img = Self.bundledMarkImage {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                ZStack {
                    Path { p in
                        let s = size
                        p.move(to: CGPoint(x: s * 0.16, y: s * 0.72))
                        p.addLine(to: CGPoint(x: s * 0.54, y: s * 0.18))
                        p.addLine(to: CGPoint(x: s * 0.82, y: s * 0.34))
                        p.addLine(to: CGPoint(x: s * 0.44, y: s * 0.80))
                        p.closeSubpath()
                    }
                    .fill(Color(red: 0.06, green: 0.45, blue: 0.94))

                    Path { p in
                        let s = size
                        p.move(to: CGPoint(x: s * 0.30, y: s * 0.82))
                        p.addLine(to: CGPoint(x: s * 0.66, y: s * 0.38))
                        p.addLine(to: CGPoint(x: s * 0.86, y: s * 0.50))
                        p.addLine(to: CGPoint(x: s * 0.52, y: s * 0.88))
                        p.closeSubpath()
                    }
                    .fill(Color(red: 0.32, green: 0.72, blue: 1.0).opacity(0.85))
                }
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - 独立浅色半透明控制台浮窗视图

/// 独立顶层浅色半透明控制台（不与任何手机画布拼在同一容器窗内）：
/// - 对齐用户原图视觉与几何规范：宽 248–306 pt、圆角 23 pt、内边距 12 pt、单行紧凑设备列表；
/// - 高对比浅色外观（正文 ≥10:1，浅蓝选中行 + 清晰蓝字 ≥5.5:1）；
/// - 底部 6 个单色图标全部接入真实可用功能，绝无无效占位按钮。
struct FloatingConsoleContentView: View {
    @Bindable var viewModel: WorkspaceViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let inkPrimary = Color(red: 0.094, green: 0.129, blue: 0.204)
    private let inkSecondary = Color(red: 0.29, green: 0.35, blue: 0.46)
    private let selectedBlueInk = Color(red: 0.00, green: 0.34, blue: 0.78)
    private let selectedRowFill = Color(red: 0.79, green: 0.885, blue: 0.995)
    private let selectedRowStroke = Color(red: 0.56, green: 0.74, blue: 0.97)
    private let selectedBlueTop = Color(red: 0.047, green: 0.41, blue: 0.88)

    private func makeOwnedScreenshotBinding(for currentItem: CapturedScreenshotItem?) -> Binding<CapturedScreenshotItem?> {
        let callbacks = currentItem?.sheetCallbacks
        return Binding(
            get: { viewModel.screenshot(in: .console) },
            set: { newValue in
                if newValue == nil {
                    _ = callbacks?.onBindingSetNil()
                }
            }
        )
    }

    private var ownedOfflineBoundaryBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isOfflineBoundaryPresented(in: .console) },
            set: { newValue in
                if !newValue {
                    viewModel.dismissOfflineBoundaryInfo(in: .console)
                }
            }
        )
    }

    private var actionTargetDevice: ManagedDeviceEntry? {
        if let selected = viewModel.selectedDevice {
            return selected
        }
        if let activeDevID = viewModel.activeWindowID.deviceID,
           let dev = viewModel.devices.first(where: { $0.id == activeDevID }) {
            return dev
        }
        return viewModel.devices.first(where: { !$0.isPermanentlyViewOnly && $0.isWindowOpen })
            ?? viewModel.devices.first
    }

    private var deviceB: ManagedDeviceEntry? {
        viewModel.devices.first(where: { $0.role == .deviceB })
    }

    var body: some View {
        Group {
            if viewModel.isConsoleCollapsed {
                collapsedPillView
            } else {
                expandedConsoleCard
            }
        }
        .preferredColorScheme(.light)
        .sheet(item: makeOwnedScreenshotBinding(for: viewModel.screenshot(in: .console))) { item in
            ScreenshotPreviewSheetView(item: item)
        }
        .sheet(isPresented: ownedOfflineBoundaryBinding, onDismiss: {
            viewModel.dismissOfflineBoundaryInfo(in: .console)
        }) {
            AddDeviceSheet(viewModel: viewModel, windowID: .console)
        }
    }

    private var collapsedPillView: some View {
        HStack(spacing: 8) {
            FlynStackedWingIcon(size: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(viewModel.globalInputSummaryText)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(inkPrimary)
                    .lineLimit(1)
                Text("C 常驻仅投屏 · \(viewModel.onlineCountSummaryText)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(inkSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                viewModel.toggleConsoleCollapsed()
            } label: {
                Image(systemName: "chevron.down.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(selectedBlueTop)
            }
            .buttonStyle(.plain)
            .help("展开控制台 (C)")
            .accessibilityLabel("展开控制台")
            .accessibilityIdentifier("flyn.console.expand")
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            ZStack {
                LightGlassBackground(cornerRadius: 22)
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.white.opacity(0.68))
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.82), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 14, x: 0, y: 8)
    }

    private var consoleMetrics: ConsoleVerticalLayoutMetrics {
        .production
    }

    private var expandedConsoleCard: some View {
        VStack(alignment: .leading, spacing: consoleMetrics.sectionSpacing) {
            consoleHeaderRow
            consoleModeSegmentedBar
            consoleStatusCapacityRow

            // 4. 单行紧凑设备列表（按真实设备渲染，浅蓝胶囊高对比选中，仅投屏 C 绝不断词）
            VStack(spacing: consoleMetrics.deviceRowSpacing) {
                ForEach(viewModel.devices) { entry in
                    consoleDeviceRow(entry)
                }
            }

            consolePrecisionRow

            Divider()
                .frame(height: consoleMetrics.dividerHeight)
                .overlay(Color.black.opacity(0.08))

            consoleBottomActionsBar
        }
        .padding(consoleMetrics.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            ZStack {
                LightGlassBackground(cornerRadius: DesktopWindowLayoutEngine.consoleCornerRadius)
                RoundedRectangle(cornerRadius: DesktopWindowLayoutEngine.consoleCornerRadius, style: .continuous)
                    .fill(Color.white.opacity(0.66))
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesktopWindowLayoutEngine.consoleCornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.84), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 18, x: 0, y: 10)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: viewModel.globalInputTargetID)
    }

    private var consoleHeaderRow: some View {
        HStack(spacing: 7) {
            FlynStackedWingIcon(size: 22)
            Text("Flyn")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(inkPrimary)
            Text("本地回放")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color(red: 0.14, green: 0.30, blue: 0.56))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color(red: 0.85, green: 0.91, blue: 0.98), in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            if viewModel.closedDeviceWindowCount > 0 {
                Button {
                    viewModel.restoreAllDeviceWindows()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "macwindow.badge.plus")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("\(viewModel.closedDeviceWindowCount)")
                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                    }
                    .foregroundStyle(selectedBlueTop)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color(red: 0.86, green: 0.93, blue: 1.0), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("恢复已关闭的设备窗口")
                .accessibilityIdentifier("flyn.console.restoreWindows")
            }
            Button {
                viewModel.requestBlockedRealDeviceInfo(in: .console)
            } label: {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(inkSecondary)
                    .frame(width: 24, height: 24)
                    .background(Color.black.opacity(0.05), in: Circle())
            }
            .buttonStyle(.plain)
            .help("查看离线隔离与零副作用审计")
            .accessibilityLabel("离线隔离审计")
            .accessibilityIdentifier("flyn.console.offlineBoundary")
        }
        .frame(height: consoleMetrics.headerHeight)
    }

    private var consoleModeSegmentedBar: some View {
        HStack(spacing: 3) {
            ForEach(WorkspaceLayoutMode.allCases, id: \.self) { mode in
                modeSegmentButton(mode)
            }
        }
        .padding(3)
        .frame(height: consoleMetrics.modeBarHeight)
        .background(
            Color(red: 0.84, green: 0.87, blue: 0.92).opacity(0.78),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    private func modeTitle(_ mode: WorkspaceLayoutMode) -> String {
        switch mode {
        case .tile: return "平铺"
        case .focus: return "聚焦"
        case .overview: return "总览"
        }
    }

    private func modeSegmentButton(_ mode: WorkspaceLayoutMode) -> some View {
        let isSelected = (viewModel.workspaceLayoutMode == mode)
        return Button {
            viewModel.setWorkspaceLayoutMode(mode)
        } label: {
            Text(modeTitle(mode))
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? inkPrimary : Color(red: 0.24, green: 0.30, blue: 0.40))
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? Color.white : Color.clear)
                        .shadow(color: isSelected ? Color.black.opacity(0.09) : Color.clear, radius: 2, x: 0, y: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("flyn.console.mode.\(mode.rawValue)")
    }

    private var consoleStatusCapacityRow: some View {
        let hasDisconnected = viewModel.devices.contains(where: { $0.isSimulatedDisconnected })
        let dotColor = hasDisconnected
            ? Color(red: 0.85, green: 0.47, blue: 0.04)
            : Color(red: 0.09, green: 0.64, blue: 0.31)
        return HStack(spacing: 6) {
            if let banner = viewModel.statusBanner {
                // 仅原位替换左侧状态文本槽：右侧「3/4 台 / 页」Menu 始终保留原位不移除不位移，固定 24 pt 单行高，0 pt 高度/工具行位移。
                HStack(spacing: 5) {
                    Circle()
                        .fill(selectedBlueTop)
                        .frame(width: 6, height: 6)
                    Text(banner)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color(red: 0.08, green: 0.19, blue: 0.38))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 7)
                .frame(maxWidth: .infinity, minHeight: consoleMetrics.statusRowHeight, maxHeight: consoleMetrics.statusRowHeight, alignment: .leading)
                .background(
                    Color(red: 0.86, green: 0.92, blue: 0.995),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .help(banner)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("状态提示")
                .accessibilityValue(banner)
                .accessibilityIdentifier("flyn.console.statusBanner")
            } else {
                HStack(spacing: 5) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                    Text(viewModel.onlineCountSummaryText)
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(inkPrimary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 右侧每页台数 Menu 始终常驻，绝不随 statusBanner 显隐被移除、隐藏或推挤位移。
            Menu {
                Button("3 台 / 页") { viewModel.setPageCapacity(3) }
                Button("4 台 / 页") { viewModel.setPageCapacity(4) }
            } label: {
                HStack(spacing: 3) {
                    Text("\(viewModel.pageCapacity) 台 / 页")
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(inkSecondary)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(inkSecondary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityIdentifier("flyn.console.pageCapacity")
        }
        .frame(maxWidth: .infinity, minHeight: consoleMetrics.statusRowHeight, maxHeight: consoleMetrics.statusRowHeight)
    }

    @ViewBuilder
    private var consolePrecisionRow: some View {
        if let overlay = viewModel.activePrecisionOverlay {
            HStack(spacing: 6) {
                Image(systemName: "scope")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(selectedBlueTop)
                Text("\(overlay.deviceName) · \(overlay.inspection.mapped.videoPixel.x), \(overlay.inspection.mapped.videoPixel.y)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(inkPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: consoleMetrics.precisionRowHeight)
            .background(Color(red: 0.89, green: 0.94, blue: 1.0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else if viewModel.isPrecisionActive(in: .console) {
            HStack(spacing: 6) {
                Image(systemName: "scope")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(selectedBlueTop)
                Text("Option 坐标已就绪 · 悬停设备画面")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(inkSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: consoleMetrics.precisionRowHeight)
            .background(Color.black.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private var consoleBottomActionsBar: some View {
        let bDisconnected = deviceB?.isSimulatedDisconnected ?? false
        let bRecovering: Bool = {
            if case .recoveringAwaitingPresentation = deviceB?.recoveryPhase { return true }
            return false
        }()
        return HStack(spacing: 4) {
            consoleActionIconButton(
                systemName: "rotate.right",
                helpText: "旋转当前设备 90°",
                isActive: false,
                accessibilityID: "flyn.console.action.rotate"
            ) {
                if let target = actionTargetDevice {
                    viewModel.rotateDevice(target.id)
                }
            }

            consoleActionIconButton(
                systemName: bDisconnected ? "arrow.clockwise" : "wifi.exclamationmark",
                helpText: bRecovering ? "B 恢复中，等待新帧真实呈现" : (bDisconnected ? "恢复演示 B 画面流" : "模拟演示 B 掉线冻结"),
                isActive: bDisconnected,
                accessibilityID: "flyn.console.action.disconnectB"
            ) {
                if let b = deviceB {
                    viewModel.toggleSimulatedDisconnect(for: b.id)
                }
            }
            .disabled(bRecovering)

            consoleActionIconButton(
                systemName: "scope",
                helpText: "视频像素坐标 (Option / M)",
                isActive: viewModel.isPrecisionActive(in: .console),
                accessibilityID: "flyn.console.action.precision"
            ) {
                viewModel.togglePrecisionFromConsole()
            }

            consoleActionIconButton(
                systemName: "camera",
                helpText: "内存截图预览",
                isActive: false,
                accessibilityID: "flyn.console.action.screenshot"
            ) {
                if let target = actionTargetDevice {
                    viewModel.captureScreenshot(of: target.id, in: .console)
                }
            }

            consoleActionIconButton(
                systemName: viewModel.areCaptionsVisible ? "tag.fill" : "tag",
                helpText: viewModel.areCaptionsVisible ? "隐藏设备名签（视频 0 pt 位移）" : "显示设备名签（视频 0 pt 位移）",
                isActive: viewModel.areCaptionsVisible,
                accessibilityID: "flyn.console.action.captions"
            ) {
                viewModel.toggleCaptionsVisible()
            }

            consoleActionIconButton(
                systemName: "sidebar.right",
                helpText: "收起控制台 (C)",
                isActive: false,
                accessibilityID: "flyn.console.action.collapse"
            ) {
                viewModel.toggleConsoleCollapsed()
            }
        }
    }

    @ViewBuilder
    private func consoleDeviceRow(_ entry: ManagedDeviceEntry) -> some View {
        let isTarget = (viewModel.globalInputTargetID == entry.id) && !entry.isPermanentlyViewOnly
        let isHovered = (viewModel.hoveredDeviceID == entry.id)
        let statusDotColor: Color = {
            if !entry.isWindowOpen {
                return Color(red: 0.56, green: 0.62, blue: 0.70)
            }
            switch entry.recoveryPhase {
            case .disconnectedFrozen:
                return Color(red: 0.86, green: 0.19, blue: 0.19)
            case .recoveringAwaitingPresentation:
                return Color(red: 0.86, green: 0.49, blue: 0.05)
            case .live:
                return entry.isPermanentlyViewOnly
                    ? Color(red: 0.86, green: 0.51, blue: 0.06)
                    : Color(red: 0.09, green: 0.65, blue: 0.32)
            }
        }()

        Button {
            viewModel.selectDeviceFromConsole(entry.id)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: entry.snapshot.record.platform == .iOS ? "iphone" : "smartphone")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isTarget ? selectedBlueInk : inkSecondary)
                    .frame(width: 16)

                Text(entry.shortName)
                    .font(.system(size: 12.5, weight: isTarget ? .semibold : .medium))
                    .foregroundStyle(isTarget ? selectedBlueInk : inkPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                // 状态短标签：单行防折行，高对比配色（点击计数清晰保留在控制台行）
                if !entry.isWindowOpen {
                    Text("已关窗")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(inkSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.07), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                } else if entry.isMirroringSessionStopped {
                    Text("已停止")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(inkSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.07), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                } else if entry.isMirroringEffectiveViewOnly {
                    HStack(spacing: 3) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 8.5, weight: .bold))
                        Text("仅投屏")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(Color(red: 0.54, green: 0.27, blue: 0.0))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(red: 1.0, green: 0.94, blue: 0.82), in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)
                } else if case .disconnectedFrozen = entry.recoveryPhase {
                    Text("已掉线")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(red: 0.66, green: 0.11, blue: 0.11))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(red: 1.0, green: 0.90, blue: 0.90), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                } else if case .recoveringAwaitingPresentation = entry.recoveryPhase {
                    Text("恢复中")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(red: 0.56, green: 0.30, blue: 0.0))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(red: 1.0, green: 0.94, blue: 0.80), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                } else {
                    Text("#\(entry.receivedTapCount)")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(isTarget ? selectedBlueInk : Color(red: 0.18, green: 0.26, blue: 0.38))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            isTarget
                                ? Color.white.opacity(0.72)
                                : Color(red: 0.86, green: 0.90, blue: 0.96),
                            in: Capsule()
                        )
                        .fixedSize(horizontal: true, vertical: false)
                }

                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
            }
            .padding(.horizontal, 10)
            .frame(height: consoleMetrics.deviceRowHeight)
            .background(
                Group {
                    if isTarget {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(selectedRowFill)
                    } else if isHovered {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.black.opacity(0.055))
                    } else {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.clear)
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        isTarget ? selectedRowStroke : Color.clear,
                        lineWidth: 0.8
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            viewModel.hoveredDeviceID = hovering ? entry.id : (viewModel.hoveredDeviceID == entry.id ? nil : viewModel.hoveredDeviceID)
        }
        .contextMenu {
            if entry.isWindowOpen {
                Button("聚焦 / 还原 (Space)") {
                    viewModel.toggleFocusMode(for: entry.id)
                }
                Button("旋转 90°") {
                    viewModel.rotateDevice(entry.id)
                }
                if entry.role == .deviceB {
                    Button(entry.isSimulatedDisconnected ? "恢复模拟流" : "模拟掉线冻结") {
                        viewModel.toggleSimulatedDisconnect(for: entry.id)
                    }
                }
                Button("内存截图预览") {
                    viewModel.captureScreenshot(of: entry.id, in: .console)
                }
                Divider()
                Button("关闭该设备窗口") {
                    viewModel.handleDeviceWindowClosed(entry.id)
                }
            } else {
                Button("重新打开设备窗口") {
                    viewModel.reopenDeviceWindow(entry.id)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(entry.isPermanentlyViewOnly ? "仅投屏" : "已接收 \(entry.receivedTapCount) 次点击")
        .accessibilityIdentifier("flyn.console.device.\(entry.watermarkID)")
    }

    private func consoleActionIconButton(
        systemName: String,
        helpText: String,
        isActive: Bool,
        accessibilityID: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(isActive ? Color.white : Color(red: 0.16, green: 0.22, blue: 0.32))
                .frame(maxWidth: .infinity)
                .frame(height: consoleMetrics.bottomActionsHeight)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(isActive ? selectedBlueTop : Color.black.opacity(0.045))
                )
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(helpText)
        .accessibilityIdentifier(accessibilityID)
    }
}

// MARK: - 每屏独立无边框原生窗口视图

/// 单台设备的独立无边框屏幕内容视图：
/// - 上方为纯视频画面区（零角标遮挡、零调试浮字、100% 保留手机触控手势）；
/// - 画面正下方 6 pt 处为高 24 pt 的深底白字机型短签（总计 30 pt 画外拖窗区，拖窗 0 控制发送）；
/// - Option 关闭时窗内 0 额外透明占位，开关显名或 Option 时视频区位移严格 0 pt。
struct BorderlessDeviceWindowContentView: View {
    @Bindable var viewModel: WorkspaceViewModel
    let deviceID: UUID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHoveringWindow = false

    private var windowID: WorkspaceWindowID { .device(deviceID) }

    private var entry: ManagedDeviceEntry? {
        viewModel.devices.first(where: { $0.id == deviceID })
    }

    private func makeOwnedScreenshotBinding(for currentItem: CapturedScreenshotItem?) -> Binding<CapturedScreenshotItem?> {
        let callbacks = currentItem?.sheetCallbacks
        return Binding(
            get: { viewModel.screenshot(in: windowID) },
            set: { newValue in
                if newValue == nil {
                    _ = callbacks?.onBindingSetNil()
                }
            }
        )
    }

    private var ownedOfflineBoundaryBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isOfflineBoundaryPresented(in: windowID) },
            set: { newValue in
                if !newValue {
                    viewModel.dismissOfflineBoundaryInfo(in: windowID)
                }
            }
        )
    }

    var body: some View {
        Group {
            if let entry {
                let presentation = viewModel.windowPresentationState(for: entry.id)
                let isTarget = presentation?.isInputTarget ?? ((viewModel.globalInputTargetID == entry.id) && !entry.isPermanentlyViewOnly)
                let isFocusedWindow = (viewModel.activeWindowID == windowID)
                let winState = viewModel.windowState(for: windowID)

                let vm = viewModel
                GeometryReader { proxy in
                    let videoWidth = max(1, proxy.size.width)
                    let videoHeight = max(1, proxy.size.height - DesktopWindowLayoutEngine.bottomDragStripHeight)
                    let minSide = min(videoWidth, videoHeight)
                    let cornerRadius = min(
                        44,
                        max(18, minSide * (entry.snapshot.record.platform == .iOS ? 0.128 : 0.106))
                    )

                    VStack(spacing: 0) {
                        // 1. 纯手机屏幕画面区（0 内部角标/文字遮挡）
                        DeviceMetalSurfaceView(
                            windowID: windowID,
                            deviceID: entry.id,
                            frameSlot: entry.frameSlot,
                            rebindEpoch: entry.surfaceRebindEpoch,
                            zoomScale: winState.zoomScale,
                            onBindSurface: { binding, renderer, onRendererRebind in
                                vm.handleSurfaceBind(
                                    binding,
                                    windowID: windowID,
                                    renderer: renderer,
                                    onRendererRebind: onRendererRebind
                                )
                            },
                            onFramePresented: { receipt in
                                vm.handleFramePresented(receipt)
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
                                isHoveringWindow = hovered
                                viewModel.hoveredDeviceID = hovered ? entry.id : (viewModel.hoveredDeviceID == entry.id ? nil : viewModel.hoveredDeviceID)
                            },
                            onPointerMoved: { point, viewport in
                                viewModel.updatePrecisionHover(
                                    in: windowID,
                                    on: entry.id,
                                    viewPoint: point,
                                    viewport: viewport
                                )
                            }
                        )
                        // 换代移除旧 CAMetalLayer，已提交的旧 drawable 不得在恢复后重新显现。
                        .id(entry.mirroringController == nil ? nil : entry.snapshot.session)
                        .overlay {
                            if entry.mirroringController != nil && entry.snapshot.latestFrame == nil {
                                Color(red: 0.06, green: 0.09, blue: 0.14)
                            }
                        }
                        .frame(width: videoWidth, height: videoHeight)
                        .overlay {
                            if let presentation,
                               presentation.showsDisconnectedOverlay,
                               let title = presentation.disconnectOverlayTitle {
                                ZStack {
                                    Color(red: 0.05, green: 0.07, blue: 0.12).opacity(0.54)
                                    VStack(spacing: 6) {
                                        HStack(spacing: 6) {
                                            Image(systemName: "wifi.exclamationmark")
                                                .font(.system(size: 13, weight: .bold))
                                                .foregroundStyle(Color(red: 1.0, green: 0.52, blue: 0.52))
                                            Text(title)
                                                .font(.system(size: 13, weight: .bold))
                                                .foregroundStyle(Color.white)
                                                .lineLimit(1)
                                        }
                                        if let detail = presentation.disconnectOverlayDetail {
                                            Text(detail)
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundStyle(Color(red: 1.0, green: 0.84, blue: 0.84))
                                                .lineLimit(2)
                                                .multilineTextAlignment(.center)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .frame(maxWidth: min(videoWidth - 28, 250))
                                    .background(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .fill(Color(red: 0.10, green: 0.13, blue: 0.20).opacity(0.92))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(Color(red: 1.0, green: 0.44, blue: 0.44).opacity(0.82), lineWidth: 1.2)
                                    )
                                }
                                .allowsHitTesting(false)
                                .accessibilityIdentifier("flyn.device.disconnectedOverlay.\(entry.watermarkID)")
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .strokeBorder(
                                    isTarget
                                        ? Color(red: 0.14, green: 0.56, blue: 1.0).opacity(0.95)
                                        : (isFocusedWindow ? Color.white.opacity(0.55) : Color.white.opacity(0.28)),
                                    lineWidth: isTarget ? 2.2 : 1.0
                                )
                        )
                        .shadow(
                            color: Color.black.opacity(isTarget ? 0.34 : 0.25),
                            radius: isTarget ? 18 : 13,
                            x: 0,
                            y: 9
                        )

                        // 2. 画外底部整片 30 pt 拖窗与短签区（含 6 pt 顶留白 + 24 pt 短签，整片 30 pt 均可平稳拖窗且 0 控制发送）
                        outerCaptionDragStrip(entry: entry, presentation: presentation, isTarget: isTarget)
                            .frame(width: videoWidth, height: DesktopWindowLayoutEngine.bottomDragStripHeight)
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                }
            }
        }
        .background(Color.clear)
        .sheet(item: makeOwnedScreenshotBinding(for: viewModel.screenshot(in: windowID))) { item in
            ScreenshotPreviewSheetView(item: item)
        }
        .sheet(isPresented: ownedOfflineBoundaryBinding, onDismiss: {
            viewModel.dismissOfflineBoundaryInfo(in: windowID)
        }) {
            AddDeviceSheet(viewModel: viewModel, windowID: windowID)
        }
    }

    @ViewBuilder
    private func outerCaptionDragStrip(
        entry: ManagedDeviceEntry,
        presentation: DeviceWindowPresentationState?,
        isTarget: Bool
    ) -> some View {
        let isDisconnected = (presentation?.connectionState == .disconnected) || entry.isSimulatedDisconnected
        let shouldShowFullPill = (presentation?.isCaptionPillForcedVisible ?? viewModel.areCaptionsVisible)
            || isHoveringWindow
            || isTarget
            || entry.isPermanentlyViewOnly
            || isDisconnected
            || viewModel.isConsoleCollapsed
            || viewModel.isShiftPressed

        ZStack(alignment: .bottom) {
            // 整片 30 pt 画外底槽均承接拖窗，不挤占画内手势、0 控制发送
            WindowDragHandleRepresentable()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 5) {
                if isTarget {
                    // 使用本机 macOS 实证可用的 "cursorarrow"（"cursorarrow.fill" 在 macOS 返回 nil）
                    Image(systemName: "cursorarrow")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.white)
                } else if entry.isPermanentlyViewOnly {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(Color(red: 1.0, green: 0.80, blue: 0.32))
                } else if isDisconnected {
                    Circle()
                        .fill(Color(red: 0.98, green: 0.36, blue: 0.36))
                        .frame(width: 6, height: 6)
                }

                Text(entry.shortName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)

                if entry.isMirroringSessionStopped {
                    Text("已停止")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.76))
                        .fixedSize(horizontal: true, vertical: false)
                } else if let badgeText = presentation?.statusBadgeText {
                    let badgeColor: Color = (presentation?.connectionState == .disconnected)
                        ? Color(red: 1.0, green: 0.72, blue: 0.72)
                        : Color(red: 1.0, green: 0.86, blue: 0.48)
                    Text(badgeText)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(badgeColor)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 23)
            .background(
                Capsule()
                    .fill(
                        isTarget
                            ? Color(red: 0.06, green: 0.16, blue: 0.30).opacity(0.84)
                            : Color(red: 0.063, green: 0.133, blue: 0.231).opacity(0.74)
                    )
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isTarget ? Color.white.opacity(0.32) : Color.white.opacity(0.18),
                        lineWidth: 0.7
                    )
            )
            .padding(.top, DesktopWindowLayoutEngine.captionSpacing)
            .opacity(shouldShowFullPill ? 1.0 : 0.0)
            .allowsHitTesting(false)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: shouldShowFullPill)
        }
        .contextMenu {
            Button("聚焦 / 还原 (Space)") {
                viewModel.toggleFocusMode(for: entry.id)
            }
            Button("旋转 90°") {
                viewModel.rotateDevice(entry.id)
            }
            if !entry.isPermanentlyViewOnly {
                Button(entry.isSimulatedDisconnected ? "恢复模拟流" : "模拟断线") {
                    viewModel.toggleSimulatedDisconnect(for: entry.id)
                }
            }
            Button("内存截图预览") {
                viewModel.captureScreenshot(of: entry.id, in: windowID)
            }
            Divider()
            Button("关闭此设备窗口") {
                viewModel.handleDeviceWindowClosed(entry.id)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(entry.shortName) 拖窗与状态区")
        .accessibilityValue(
            presentation?.accessibilityStatusValue
                ?? (entry.isPermanentlyViewOnly ? "仅投屏" : "已接收 \(entry.receivedTapCount) 次点击")
        )
        .accessibilityIdentifier("flyn.device.caption.\(entry.watermarkID)")
    }
}

// MARK: - 独立非激活 Option 精准像素坐标 HUD 视图

struct PrecisionHUDContentView: View {
    @Bindable var viewModel: WorkspaceViewModel

    var body: some View {
        Group {
            if let overlay = viewModel.activePrecisionOverlay {
                HStack(spacing: 8) {
                    Image(systemName: "scope")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(red: 0.42, green: 0.85, blue: 1.0))
                    Text("\(overlay.deviceName) · \(overlay.watermarkID)\(overlay.isViewOnly ? " · 仅投屏" : "")")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text("X \(overlay.inspection.mapped.videoPixel.x)  Y \(overlay.inspection.mapped.videoPixel.y)")
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Color(red: 0.70, green: 0.92, blue: 1.0))
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    Capsule()
                        .fill(Color(red: 0.055, green: 0.118, blue: 0.208).opacity(0.88))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.22), radius: 10, x: 0, y: 5)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 共享内存截图预览弹窗（R4-B 不可变回调句柄）

private struct ScreenshotPreviewSheetView: View {
    let item: CapturedScreenshotItem

    var body: some View {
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
                _ = item.sheetCallbacks.onCloseButton()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(20)
        .frame(minWidth: 340)
        .onDisappear {
            _ = item.sheetCallbacks.onDismiss()
        }
    }
}
