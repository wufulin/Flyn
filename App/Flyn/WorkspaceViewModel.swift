import AndroidBridge
import AppKit
import AppleBridge
import CoreGraphics
import DeviceCore
import Foundation
import Media
import Observation
import os

/// 本地回放设备的后台帧生产器（在独立串行队列运行，绝不阻塞主线程或进入 DeviceSession actor）。
///
/// 关键约束（FLYN-005 / Rune）：
/// - 生产帧时 `presentedAtNanoseconds` 必须保持 `nil`，严禁在生产路径伪造上屏时间；
/// - 模拟掉线时停止向帧槽推送新帧，使画面冻结在末帧，不影响其余设备。
final class LocalReplayProducer: @unchecked Sendable {
    private struct Config {
        var title: String
        var subtitle: String
        var watermarkID: String
        var sourceSize: PixelSize
        var orientation: VideoOrientation
        var isViewOnly: Bool
        var isFrozenDisconnected: Bool
        var session: SessionKey
        var controlConnection: ReplayControlConnection
        var archivedTapCount: Int = 0
        var frameID: UInt64 = 0
        var geometryID: UInt64 = 1
        var formatGeneration: UInt64 = 1
    }

    let deviceID: UUID
    let frameSlot: LatestFrameSlot

    private let queue: DispatchQueue
    private let clock: any MonotonicClock
    private let configLock: OSAllocatedUnfairLock<Config>
    private let onFrameProduced: (@Sendable (FrameSnapshot) -> Void)?
    private var timer: DispatchSourceTimer?

    init(
        deviceID: UUID,
        title: String,
        subtitle: String,
        watermarkID: String,
        sourceSize: PixelSize,
        orientation: VideoOrientation = .portrait0,
        isViewOnly: Bool,
        initialSession: SessionKey,
        frameSlot: LatestFrameSlot,
        controlConnection: ReplayControlConnection,
        clock: any MonotonicClock = SystemMonotonicClock(),
        onFrameProduced: (@Sendable (FrameSnapshot) -> Void)? = nil
    ) {
        self.deviceID = deviceID
        self.frameSlot = frameSlot
        self.clock = clock
        self.onFrameProduced = onFrameProduced
        self.queue = DispatchQueue(label: "com.flyn.replay.producer.\(deviceID.uuidString)", qos: .userInitiated)
        self.configLock = OSAllocatedUnfairLock(
            initialState: Config(
                title: title,
                subtitle: subtitle,
                watermarkID: watermarkID,
                sourceSize: sourceSize,
                orientation: orientation,
                isViewOnly: isViewOnly,
                isFrozenDisconnected: false,
                session: initialSession,
                controlConnection: controlConnection
            )
        )
    }

    func start(fps: Int = 15) {
        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            let intervalMs = max(16, 1000 / max(1, fps))
            let source = DispatchSource.makeTimerSource(queue: self.queue)
            source.schedule(deadline: .now(), repeating: .milliseconds(intervalMs))
            source.setEventHandler { [weak self] in
                self?.produceOneFrameIfActive()
            }
            self.timer = source
            source.resume()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
        }
    }

    func update(
        session: SessionKey? = nil,
        orientation: VideoOrientation? = nil,
        isViewOnly: Bool? = nil,
        isFrozenDisconnected: Bool? = nil,
        geometryID: UInt64? = nil,
        controlConnection: ReplayControlConnection? = nil,
        renderImmediately: Bool = true
    ) {
        configLock.withLock { cfg in
            if let session, session != cfg.session {
                cfg.session = session
                cfg.formatGeneration &+= 1
            }
            if let orientation {
                cfg.orientation = orientation
            }
            if let isViewOnly {
                cfg.isViewOnly = isViewOnly
            }
            if let isFrozenDisconnected {
                cfg.isFrozenDisconnected = isFrozenDisconnected
            }
            if let geometryID {
                cfg.geometryID = geometryID
            }
            if let controlConnection, controlConnection.connectionID != cfg.controlConnection.connectionID {
                let priorTaps = cfg.controlConnection.committedRecords.filter {
                    if case .tap = $0.payload.action { return true }
                    return false
                }.count
                cfg.archivedTapCount &+= priorTaps
                cfg.controlConnection = controlConnection
            }
        }
        if renderImmediately {
            queue.async { [weak self] in
                self?.produceOneFrame(forceEvenWhenFrozen: false)
            }
        }
    }

    func updateControlConnection(_ newConnection: ReplayControlConnection) {
        configLock.withLock { cfg in
            guard newConnection.connectionID != cfg.controlConnection.connectionID else { return }
            let priorTaps = cfg.controlConnection.committedRecords.filter {
                if case .tap = $0.payload.action { return true }
                return false
            }.count
            cfg.archivedTapCount &+= priorTaps
            cfg.controlConnection = newConnection
        }
    }

    func triggerImmediateRefresh() {
        queue.async { [weak self] in
            self?.produceOneFrameIfActive()
        }
    }

    private func produceOneFrameIfActive() {
        produceOneFrame(forceEvenWhenFrozen: false)
    }

    private func produceOneFrame(forceEvenWhenFrozen: Bool) {
        let current: Config? = configLock.withLock { cfg -> Config? in
            if cfg.isFrozenDisconnected && !forceEvenWhenFrozen {
                return nil
            }
            cfg.frameID &+= 1
            return cfg
        }
        guard let current else { return }

        let activeConnection = current.controlConnection
        let tapCount = current.archivedTapCount + activeConnection.committedRecords.filter {
            if case .tap = $0.payload.action { return true }
            return false
        }.count

        let visual = SyntheticFrameGenerator.ReplayVisualState(
            title: current.title,
            subtitle: current.subtitle,
            sourceSize: current.sourceSize,
            frameIndex: current.frameID,
            accentIndex: current.watermarkID == "WM-B"
                ? (activeConnection.activeColorIndex + 2) % 6
                : (current.watermarkID == "WM-C" ? 3 : activeConnection.activeColorIndex),
            isViewOnly: current.isViewOnly,
            echoes: current.isViewOnly ? [] : activeConnection.recentEchoes,
            watermarkID: current.watermarkID,
            tapCount: current.isViewOnly ? 0 : tapCount,
            sessionGeneration: current.session.generation,
            isFrozenDisconnected: current.isFrozenDisconnected
        )
        guard let pb = SyntheticFrameGenerator.makeBGRAPixelBuffer(state: visual) else {
            return
        }

        let generatedAt = clock.nowNanoseconds()
        // 严禁在生产帧时填入 submittedAt 或 presentedAt；真实提交与显示时间仅由 Metal 呈现路径分别写入。
        let snapshot = FrameSnapshot(
            session: current.session,
            frameID: current.frameID,
            geometryID: current.geometryID,
            sourceSize: current.sourceSize,
            orientation: current.orientation,
            activeCrop: .full,
            frameTag: "\(current.watermarkID)#\(current.frameID)",
            receivedAtNanoseconds: generatedAt,
            submittedAtNanoseconds: nil,
            presentedAtNanoseconds: nil
        )
        let presented = PresentedFrame(
            pixelBuffer: pb,
            snapshot: snapshot,
            formatGeneration: current.formatGeneration
        )
        if frameSlot.publish(presented) {
            onFrameProduced?(snapshot)
        }
    }
}

/// 内存截图预览模型（不落盘；`id`、归属窗口与不可变关闭回调句柄均由 `DeviceCore` 生产路径生成）。
struct CapturedScreenshotItem: Identifiable {
    let id: UUID
    let ownerWindow: WorkspaceWindowID
    let deviceName: String
    let image: NSImage
    let snapshot: FrameSnapshot
    let sheetCallbacks: ScreenshotSheetBindingCallbacks
}

/// 单台设备（离线回放或 iPhone 投屏会话）的 UI 视图模型绑定项。
struct ManagedDeviceEntry: Identifiable {
    let id: UUID
    let role: DemoDeviceRole
    let watermarkID: String
    let shortName: String
    let session: DeviceSession
    let frameSlot: LatestFrameSlot
    let producer: LocalReplayProducer?
    let mirroringController: IPhoneMirroringSessionController?
    var controlConnection: ReplayControlConnection
    let nativeSize: PixelSize
    let isPermanentlyViewOnly: Bool
    var snapshot: SessionSnapshot
    var orientation: VideoOrientation
    var displayGroupID: String
    var recoveryPhase: DeviceRecoveryPhase
    var surfaceRebindEpoch: UInt64
    var receivedTapCount: Int
    var isWindowOpen: Bool

    var isSimulatedDisconnected: Bool {
        recoveryPhase.isFrozen || snapshot.videoState.isInterrupted
    }

    var isMirroringSessionStopped: Bool {
        mirroringController != nil && snapshot.videoState.isStopped
    }

    var isMirroringEffectiveViewOnly: Bool {
        isPermanentlyViewOnly || snapshot.isViewOnly || (mirroringController != nil && snapshot.isEffectiveViewOnly)
    }

    var effectiveOrientation: VideoOrientation {
        if let mirrorVisual = mirroringController?.currentSnapshot.visualOrientation, mirrorVisual.isKnown {
            return mirrorVisual
        }
        if let liveFrameOrientation = session.currentSnapshot.latestFrame?.orientation, liveFrameOrientation.isKnown {
            return liveFrameOrientation
        }
        if let snapOrientation = snapshot.latestFrame?.orientation, snapOrientation.isKnown {
            return snapOrientation
        }
        return orientation
    }

    var effectiveDisplayPixelSize: PixelSize {
        if let mirrorSize = mirroringController?.currentSnapshot.displayContentSize, mirrorSize.isValid {
            return mirrorSize
        }
        if let sessionSize = session.currentSnapshot.latestFrame?.displayContentPixelSize, sessionSize.isValid {
            return sessionSize
        }
        if let snapSize = snapshot.latestFrame?.displayContentPixelSize, snapSize.isValid {
            return snapSize
        }
        let w = max(1, nativeSize.width)
        let h = max(1, nativeSize.height)
        let resolvedOrientation = effectiveOrientation
        let swaps = (resolvedOrientation.rawValue == 90 || resolvedOrientation.rawValue == 270)
        return swaps ? PixelSize(width: h, height: w) : PixelSize(width: w, height: h)
    }

    var effectiveDisplayAspectRatio: Double {
        effectiveDisplayPixelSize.aspectRatio
    }
}

/// MainActor 工作区视图模型：通过 `OfflineWorkspaceEventCoordinator` 薄包装 `OfflineWorkspaceController`，
/// 严格运行在 `.offlineDemo` 零副作用模式。
///
/// 离线隔离与事件有序性保证：
/// - 启动、运行与退出全程不创建真实 `ProcessSupervisor` 账本、不执行孤儿进程回收、不调用真机枚举或外部驱动；
/// - 真机副作用计数器由 `OfflineZeroSideEffectGateway` 统一审计，恒为 0；
/// - 全部指针、窗口焦点、弹层守卫与画布重绑事件均经由与无头回归共用的 `OfflineWorkspaceEventCoordinator` 串行调度。
@MainActor
@Observable
final class WorkspaceViewModel {
    let controller: OfflineWorkspaceController
    let coordinator: OfflineWorkspaceEventCoordinator
    let androidUsbCoordinator: AndroidUsbCastingCoordinator

    var devices: [ManagedDeviceEntry] = []
    var hoveredDeviceID: UUID? = nil
    var globalInputTargetID: UUID? = nil
    var activeWindowID: WorkspaceWindowID = .console
    var mainWindowState: WindowViewportState = WindowViewportState(windowID: .main)
    var secondaryWindowState: WindowViewportState = WindowViewportState(windowID: .secondary)
    var workspaceLayoutMode: WorkspaceLayoutMode = .tile
    var focusedDeviceID: UUID? = nil
    var areCaptionsVisible: Bool = true
    var pageCapacity: Int = 4
    var isConsoleCollapsed: Bool = false
    var isPrecisionPinned: Bool = false
    var isOptionPressed: Bool = false
    var isShiftPressed: Bool = false
    var statusBanner: String? = nil
    private var syncedBannerRevision: UInt64 = 0
    var activeInspection: PrecisionInspection? = nil
    var activePrecisionOverlay: ActivePrecisionOverlay? = nil
    /// R3 ②：按窗口独立托管的截图预览（状态权威在 `DeviceCore.windowModalSlots`，此处仅附带按 `presentationID` 索引的图像）。
    var screenshotsByWindow: [WorkspaceWindowID: CapturedScreenshotItem] = [:]
    var offlineBoundaryWindows: Set<WorkspaceWindowID> = []

    /// 供 `DesktopWindowManager` 订阅的窗口排布、独立 HUD 与前移通知回调。
    @ObservationIgnored var onWorkspaceWindowsNeedSync: (() -> Void)?
    @ObservationIgnored var onPrecisionHUDNeedsSync: (() -> Void)?
    @ObservationIgnored var onBringDeviceWindowToFront: ((UUID) -> Void)?

    private var screenshotImagesByID: [UUID: NSImage] = [:]
    private var snapshotTasks: [UUID: Task<Void, Never>] = [:]
    private var bannerClearTask: Task<Void, Never>?
    private var hasCompletedColdStartSecondaryOpen: Bool = false
    /// ① 真实来源窗映射表：由 `DesktopWindowManager` 维护 `[NSWindow -> WorkspaceWindowID]`。
    private var registeredWindowIDs: [ObjectIdentifier: WorkspaceWindowID] = [:]

    var runtimeMode: WorkspaceRuntimeMode { controller.runtimeMode }
    var sideEffectCounters: RealDeviceSideEffectCounters { controller.sideEffectGateway.counters }

    var onlineCountSummaryText: String { controller.onlineCountSummaryText }
    var closedDeviceWindowCount: Int { controller.closedDeviceWindowCount }

    func isDeviceWindowOpen(_ deviceID: UUID) -> Bool {
        controller.isDeviceWindowOpen(deviceID)
    }

    func effectiveVideoAspectRatio(for deviceID: UUID) -> Double {
        let slotFrame = devices.first(where: { $0.id == deviceID })?.frameSlot.readLatest()?.snapshot
        return controller.effectiveVideoAspectRatio(for: deviceID, displayedFrame: slotFrame)
    }

    func windowPresentationState(for deviceID: UUID) -> DeviceWindowPresentationState? {
        if let entry = devices.first(where: { $0.id == deviceID }) {
            let slotSnapshot = entry.frameSlot.readLatest()?.snapshot
            return controller.windowPresentationState(
                for: deviceID,
                slotFrame: slotSnapshot,
                hasExplicitSlotSnapshot: true
            )
        }
        return controller.windowPresentationState(for: deviceID)
    }

    func isOfflineBoundaryPresented(in windowID: WorkspaceWindowID) -> Bool {
        offlineBoundaryWindows.contains(windowID)
    }

    func screenshot(in windowID: WorkspaceWindowID) -> CapturedScreenshotItem? {
        screenshotsByWindow[windowID]
    }

    func isPrecisionActive(in windowID: WorkspaceWindowID) -> Bool {
        controller.isPrecisionActive(in: windowID)
    }

    func registerWindow(_ window: NSWindow, as windowID: WorkspaceWindowID) {
        registeredWindowIDs[ObjectIdentifier(window)] = windowID
    }

    func unregisterWindow(_ window: NSWindow) {
        registeredWindowIDs.removeValue(forKey: ObjectIdentifier(window))
    }

    func windowID(for window: NSWindow?) -> WorkspaceWindowID? {
        guard let window else { return nil }
        return registeredWindowIDs[ObjectIdentifier(window)]
    }

    var globalInputSummaryText: String {
        controller.globalInputSummaryText
    }

    var selectedDevice: ManagedDeviceEntry? {
        guard let globalInputTargetID else { return nil }
        return devices.first { $0.id == globalInputTargetID }
    }

    init(
        controller: OfflineWorkspaceController = OfflineWorkspaceController(
            runtimeMode: .offlineDemo,
            sideEffectGateway: OfflineZeroSideEffectGateway()
        ),
        androidUsbCoordinator: AndroidUsbCastingCoordinator? = nil
    ) {
        self.controller = controller
        self.coordinator = OfflineWorkspaceEventCoordinator(controller: controller)
        self.androidUsbCoordinator = androidUsbCoordinator ?? AndroidUsbCastingCoordinator(
            timeline: controller.timeline,
            clock: controller.clock
        )
        self.coordinator.onStateDidChange = { [weak self] in
            self?.syncPublishedStateFromController()
        }
        bootstrapOfflineEntries()
    }

    // MARK: - Android USB 离线回放与原生视图接入（FLY-005，默认零真机副作用）

    var discoveredAndroidUsbDevices: [AndroidUsbDiscoveredDevice] {
        androidUsbCoordinator.discoveredDevices
    }

    @discardableResult
    func ingestOfflineAndroidUsbDiscoveryChunk(
        _ chunk: Data,
        autoStartAuthorized: Bool = false
    ) async throws -> [AndroidUsbDiscoveredDevice] {
        try await androidUsbCoordinator.ingestAdbTrackDevicesWireChunk(
            chunk,
            autoStartAuthorized: autoStartAuthorized
        )
    }

    @discardableResult
    func startAndroidUsbCasting(for deviceID: UUID) async throws -> AndroidUsbStartOutcome {
        try await androidUsbCoordinator.startCasting(for: deviceID)
    }

    @discardableResult
    func stopAndroidUsbCasting(for deviceID: UUID) async -> [AndroidResourceReleaseCall] {
        await androidUsbCoordinator.stopCasting(for: deviceID)
    }

    func androidUsbNativeView(
        for deviceID: UUID,
        viewportSize: CGSize = CGSize(width: 360, height: 640)
    ) -> NativeVideoSurfaceView {
        androidUsbCoordinator.nativeView(for: deviceID, viewportSize: viewportSize)
    }

    private func bootstrapOfflineEntries() {
        var entries: [ManagedDeviceEntry] = []
        for dev in controller.devices {
            let slot = LatestFrameSlot(deviceID: dev.id)
            let session = dev.session
            let producer = LocalReplayProducer(
                deviceID: dev.id,
                title: dev.displayName,
                subtitle: dev.subtitle,
                watermarkID: dev.watermarkID,
                sourceSize: dev.nativeSize,
                orientation: dev.orientation,
                isViewOnly: dev.isPermanentlyViewOnly,
                initialSession: dev.session.currentSnapshot.session,
                frameSlot: slot,
                controlConnection: dev.controlConnection,
                clock: controller.clock,
                onFrameProduced: { snapshot in
                    // P1-1 / P1-R2-3：同步每次生产帧至 DeviceSession，并携带 expectedGeometryID 拒收旋转前在途旧方向帧。
                    Task {
                        _ = await session.acceptFrameMetadata(
                            session: snapshot.session,
                            frameID: snapshot.frameID,
                            sourceSize: snapshot.sourceSize,
                            orientation: snapshot.orientation,
                            activeCrop: snapshot.activeCrop,
                            expectedGeometryID: snapshot.geometryID,
                            receivedAtNanoseconds: snapshot.producedAtNanoseconds
                        )
                    }
                }
            )
            entries.append(
                ManagedDeviceEntry(
                    id: dev.id,
                    role: dev.role,
                    watermarkID: dev.watermarkID,
                    shortName: dev.shortName,
                    session: dev.session,
                    frameSlot: slot,
                    producer: producer,
                    mirroringController: nil,
                    controlConnection: dev.controlConnection,
                    nativeSize: dev.nativeSize,
                    isPermanentlyViewOnly: dev.isPermanentlyViewOnly,
                    snapshot: dev.session.currentSnapshot,
                    orientation: dev.orientation,
                    displayGroupID: dev.displayGroupID,
                    recoveryPhase: dev.recoveryPhase,
                    surfaceRebindEpoch: controller.surfaceRebindEpoch(for: dev.id),
                    receivedTapCount: 0,
                    isWindowOpen: controller.isDeviceWindowOpen(dev.id)
                )
            )
        }
        self.devices = entries
        syncPublishedStateFromController()

        Task { [weak self] in
            guard let self else { return }
            await self.controller.bootstrapSessions(produceInitialMetadata: true)
            for item in self.devices {
                let snap = item.session.currentSnapshot
                item.producer?.update(
                    session: snap.session,
                    orientation: item.orientation,
                    isViewOnly: item.isPermanentlyViewOnly,
                    isFrozenDisconnected: false,
                    geometryID: snap.latestFrame?.geometryID ?? 1,
                    renderImmediately: true
                )
                item.producer?.start(fps: 15)
                self.observeSnapshots(for: item.session)
            }
            self.syncPublishedStateFromController()
        }
    }

    /// 接入一台 iPhone 投屏会话控制器到原生客户端工作区（复用同一套无边框设备窗口、`LatestFrameSlot`、`InputRouter` 与快照观察链，不启动任何外部子进程）。
    /// 离线回归 IPhoneMirroringClientIntegrationTests.workspaceRendersFirstFrameAndClearsWhilePaused
    /// 调用此入口，按独立窗取回绑定帧槽，送入 A1，逐项核对 Metal 读回的会话、帧号和方向标记。
    func attachIPhoneMirroringSession(
        _ mirroring: IPhoneMirroringSessionController,
        shortName: String? = nil,
        watermarkID: String = "MIRROR-IOS",
        nativeSize: PixelSize = PixelSize(width: 590, height: 1278),
        controlConnection: ReplayControlConnection? = nil
    ) {
        guard !devices.contains(where: { $0.id == mirroring.deviceID }) else { return }
        let snap = mirroring.session.currentSnapshot
        let resolvedConnection = controlConnection ?? ReplayControlConnection(initiallyOpen: false, clock: controller.clock)
        controller.inputRouter.register(session: mirroring.session)
        let entry = ManagedDeviceEntry(
            id: mirroring.deviceID,
            role: .deviceC,
            watermarkID: watermarkID,
            shortName: shortName ?? snap.record.effectiveName,
            session: mirroring.session,
            frameSlot: mirroring.frameSlot,
            producer: nil,
            mirroringController: mirroring,
            controlConnection: resolvedConnection,
            nativeSize: nativeSize,
            isPermanentlyViewOnly: snap.isPermanentlyViewOnly,
            snapshot: snap,
            orientation: snap.latestFrame?.orientation ?? .portrait0,
            displayGroupID: snap.record.displayGroupID,
            recoveryPhase: .live,
            surfaceRebindEpoch: controller.surfaceRebindEpoch(for: mirroring.deviceID),
            receivedTapCount: 0,
            isWindowOpen: true
        )
        devices.append(entry)
        observeSnapshots(for: mirroring.session)
        onWorkspaceWindowsNeedSync?()
    }

    func shutdownOfflineProducers() {
        for item in devices {
            item.producer?.stop()
        }
        for task in snapshotTasks.values {
            task.cancel()
        }
        snapshotTasks.removeAll()
        // 离线演示模式严禁触碰任何外部进程或真实 ProcessSupervisor 账本。
    }

    private func observeSnapshots(for session: DeviceSession) {
        let id = session.deviceID
        snapshotTasks[id]?.cancel()
        snapshotTasks[id] = Task { [weak self] in
            let stream = await session.snapshots()
            for await snapshot in stream {
                await MainActor.run {
                    guard let self, !Task.isCancelled, let idx = self.devices.firstIndex(where: { $0.id == id && $0.session === session }) else { return }
                    let previousDisplaySize = self.devices[idx].snapshot.latestFrame?.displayContentPixelSize
                    let previousOrientation = self.devices[idx].orientation
                    let previousVideoState = self.devices[idx].snapshot.videoState
                    self.devices[idx].snapshot = snapshot
                    if let mirrorVisual = self.devices[idx].mirroringController?.currentSnapshot.visualOrientation,
                       mirrorVisual.isKnown {
                        self.devices[idx].orientation = mirrorVisual
                    } else if let liveOrientation = snapshot.latestFrame?.orientation, liveOrientation.isKnown {
                        self.devices[idx].orientation = liveOrientation
                    }
                    self.devices[idx].receivedTapCount = self.controller.devices.first(where: { $0.id == id })?.receivedTapCount
                        ?? self.devices[idx].controlConnection.committedRecords.filter {
                            if case .tap = $0.payload.action { return true }
                            return false
                        }.count
                    let currentDisplaySize = snapshot.latestFrame?.displayContentPixelSize
                    let currentOrientation = self.devices[idx].orientation
                    if self.devices[idx].mirroringController != nil,
                       let currentDisplaySize,
                       currentDisplaySize.isValid,
                       (previousDisplaySize != currentDisplaySize || previousOrientation != currentOrientation) {
                        self.controller.clearManualDeviceFrame(for: id)
                    }
                    if previousDisplaySize != currentDisplaySize
                        || previousOrientation != currentOrientation
                        || previousVideoState != snapshot.videoState {
                        self.onWorkspaceWindowsNeedSync?()
                    }
                }
            }
        }
    }

    /// 计算包含离线演示设备与已接入 iPhone 投屏会话在内的完整桌面窗口布局。
    func computeDesktopLayout(
        screenVisibleRect: CGRect,
        consoleCustomOrigin: CGPoint? = nil
    ) -> DesktopWindowLayout {
        guard devices.contains(where: { $0.mirroringController != nil }) else {
            return controller.computeDesktopLayout(
                screenVisibleRect: screenVisibleRect,
                consoleCustomOrigin: consoleCustomOrigin
            )
        }

        for entry in devices where entry.mirroringController != nil {
            if let manual = controller.manualDeviceFrames[entry.id] {
                let manualVideoH = max(1, manual.height - DesktopWindowLayoutEngine.bottomDragStripHeight)
                let manualAspect = Double(manual.width / manualVideoH)
                if abs(manualAspect - entry.effectiveDisplayAspectRatio) > 0.05 {
                    controller.clearManualDeviceFrame(for: entry.id)
                }
            }
        }

        let deviceInputs = devices.map { entry -> DesktopWindowLayoutEngine.DeviceInput in
            DesktopWindowLayoutEngine.DeviceInput(
                id: entry.id,
                displayAspectRatio: entry.effectiveDisplayAspectRatio,
                isOpen: isDeviceWindowOpen(entry.id),
                userScale: 1.0
            )
        }
        let precisionDeviceID: UUID? = {
            if let activeDeviceID = controller.activeWindowID.deviceID,
               controller.isPrecisionActive(in: .device(activeDeviceID)) {
                return activeDeviceID
            }
            if let pinned = devices.first(where: { controller.isPrecisionPinned(in: .device($0.id)) }) {
                return pinned.id
            }
            return controller.activePrecisionOverlay?.deviceID
        }()
        return DesktopWindowLayoutEngine.computeLayout(
            screenVisibleRect: screenVisibleRect,
            layoutMode: controller.workspaceLayoutMode,
            focusedDeviceID: controller.focusedDeviceID ?? controller.globalInputTargetID,
            devices: deviceInputs,
            isConsoleCollapsed: controller.isConsoleCollapsed,
            captionsVisible: controller.areCaptionsVisible || controller.isShiftPressed,
            precisionOverlayDeviceID: precisionDeviceID,
            consoleCustomOrigin: consoleCustomOrigin,
            manualDeviceFrames: controller.manualDeviceFrames
        )
    }

    /// 生成包含离线演示设备与已接入 iPhone 投屏会话在内的桌面重排结构签名。
    func currentDesktopLayoutSignature(screenRect: CGRect) -> DesktopWindowLayoutSignature {
        guard devices.contains(where: { $0.mirroringController != nil }) else {
            return controller.currentDesktopLayoutSignature(screenRect: screenRect)
        }
        let openEntries = devices.filter { isDeviceWindowOpen($0.id) }
        return DesktopWindowLayoutSignature(
            mode: controller.workspaceLayoutMode,
            focusedDeviceID: controller.focusedDeviceID,
            isConsoleCollapsed: controller.isConsoleCollapsed,
            openDeviceIDs: openEntries.map(\.id),
            orientations: openEntries.map { $0.effectiveOrientation.rawValue },
            displaySizes: openEntries.map(\.effectiveDisplayPixelSize),
            screenRect: screenRect.integral,
            explicitLayoutActionRevision: controller.explicitLayoutActionRevision
        )
    }

    func devices(in windowID: WorkspaceWindowID) -> [ManagedDeviceEntry] {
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

    func windowState(for windowID: WorkspaceWindowID) -> WindowViewportState {
        controller.windowState(for: windowID)
    }

    // MARK: - 画布初始化/重绑与真实呈现回执（P0-3）

    func handleSurfaceBind(
        _ binding: SurfaceBindingKey,
        windowID: WorkspaceWindowID,
        renderer: MetalVideoRenderer? = nil,
        onRendererRebind: (SurfaceBindingKey) -> Void
    ) {
        if let mirror = devices.first(where: { $0.id == binding.deviceID })?.mirroringController {
            guard windowID == .device(mirror.deviceID), binding.windowID == windowID.rawValue else { return }
            mirror.attachRenderer(renderer)
            mirror.session.bindSurfaceSynchronously(binding)
            onRendererRebind(binding)
            return
        }
        _ = coordinator.bindSurfaceSynchronously(
            windowID: windowID,
            surfaceID: binding.surfaceID,
            bindingGeneration: binding.bindingGeneration,
            deviceID: binding.deviceID,
            onRendererRebind: onRendererRebind
        )
    }

    nonisolated func handleFramePresented(_ receipt: PresentationReceipt) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.routePresentation(receipt)
        }
    }

    func routePresentation(_ receipt: PresentationReceipt) async {
        if let mirror = devices.first(where: { $0.id == receipt.binding.deviceID })?.mirroringController {
            _ = await mirror.recordPresentation(receipt)
        } else {
            coordinator.dispatchPresentationReceipt(receipt)
        }
    }

    // MARK: - 指针交互序列（经由共享生产协调器 FIFO 串行调度 · P0-1 / P0-2）

    func handlePointerDown(
        windowID: WorkspaceWindowID,
        surfaceID: UUID,
        deviceID: UUID,
        viewPoint: CGPoint,
        viewport: SurfaceViewport,
        clickCount: Int
    ) {
        let payload = OfflineWorkspaceEventCoordinator.PointerPayload(
            windowID: windowID,
            surfaceID: surfaceID,
            deviceID: deviceID,
            viewPoint: viewPoint,
            viewport: viewport,
            clickCount: clickCount
        )
        coordinator.dispatchPointerDown(payload) { [weak self] outcome in
            self?.surfaceOutcomeBannerIfNeeded(outcome)
        }
    }

    func handlePointerDragged(
        windowID: WorkspaceWindowID,
        surfaceID: UUID,
        deviceID: UUID,
        viewPoint: CGPoint,
        viewport: SurfaceViewport
    ) {
        let payload = OfflineWorkspaceEventCoordinator.PointerPayload(
            windowID: windowID,
            surfaceID: surfaceID,
            deviceID: deviceID,
            viewPoint: viewPoint,
            viewport: viewport
        )
        coordinator.dispatchPointerDragged(payload) { [weak self] outcome in
            if case .dispatched(let id, let result) = outcome, result.wasDispatched {
                self?.refreshEntryCounterAndFrame(deviceID: id)
            }
        }
    }

    func handlePointerUp(
        windowID: WorkspaceWindowID,
        surfaceID: UUID,
        deviceID: UUID,
        viewPoint: CGPoint,
        viewport: SurfaceViewport
    ) {
        let payload = OfflineWorkspaceEventCoordinator.PointerPayload(
            windowID: windowID,
            surfaceID: surfaceID,
            deviceID: deviceID,
            viewPoint: viewPoint,
            viewport: viewport
        )
        coordinator.dispatchPointerUp(payload) { [weak self] outcome in
            if case .dispatched(let id, let result) = outcome, result.wasDispatched {
                self?.refreshEntryCounterAndFrame(deviceID: id)
            }
            self?.surfaceOutcomeBannerIfNeeded(outcome)
        }
    }

    private func refreshEntryCounterAndFrame(deviceID: UUID) {
        guard let idx = devices.firstIndex(where: { $0.id == deviceID }) else { return }
        devices[idx].receivedTapCount = controller.devices.first(where: { $0.id == deviceID })?.receivedTapCount
            ?? devices[idx].controlConnection.committedRecords.filter {
                if case .tap = $0.payload.action { return true }
                return false
            }.count
        devices[idx].producer?.triggerImmediateRefresh()
    }

    private func surfaceOutcomeBannerIfNeeded(_ outcome: PointerEventOutcome) {
        switch outcome {
        case .blockedViewOnly:
            showBanner("仅投屏模式已阻断输入")
        case .blockedNotReady(_, let reason):
            showBanner(reason)
        case .rejected(_, let reason):
            showBanner(reason.userMessage)
        default:
            break
        }
    }

    // MARK: - 窗口生命周期与焦点撤权（P0-2 / P1-3）

    func handleWindowActivated(_ windowID: WorkspaceWindowID) {
        coordinator.dispatchWindowActivated(windowID)
    }

    func handleApplicationResignedActive() {
        coordinator.dispatchApplicationActiveChanged(false)
    }

    func handleApplicationDidBecomeActive() {
        coordinator.dispatchApplicationActiveChanged(true)
    }

    func handleApplicationModalChanged(_ presented: Bool) {
        coordinator.dispatchApplicationModalChanged(presented)
    }

    func handleSecondaryWindowClosed() {
        // R3 ②：由 DeviceCore.closeSecondaryWindow 统一推进副窗会话代次并仅清理 `.secondary` 弹层/截图槽位，绝不触碰 `.main`。
        coordinator.dispatchCloseSecondaryWindow()
    }

    func handleSecondaryWindowOpened() {
        let isColdStart = !hasCompletedColdStartSecondaryOpen
        hasCompletedColdStartSecondaryOpen = true
        coordinator.dispatchReopenSecondaryWindow(isColdStart: isColdStart)
    }

    func handleDeviceWindowClosed(_ deviceID: UUID) {
        if let entry = devices.first(where: { $0.id == deviceID }) {
            entry.frameSlot.setRenderingPaused(true)
            entry.frameSlot.clearForWindowCloseOrReopen()
        }
        coordinator.dispatchCloseDeviceWindow(deviceID)
    }

    func reopenDeviceWindow(_ deviceID: UUID) {
        if let entry = devices.first(where: { $0.id == deviceID }) {
            entry.frameSlot.clearForWindowCloseOrReopen()
            entry.frameSlot.setRenderingPaused(false)
        }
        coordinator.dispatchReopenDeviceWindow(deviceID, isColdStart: false)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.coordinator.drainPendingEvents()
            if let entry = self.devices.first(where: { $0.id == deviceID }) {
                entry.producer?.triggerImmediateRefresh()
            }
            self.onBringDeviceWindowToFront?(deviceID)
        }
    }

    func restoreAllDeviceWindows() {
        let reopeningEntries = devices.filter { !isDeviceWindowOpen($0.id) }
        for entry in reopeningEntries {
            entry.frameSlot.clearForWindowCloseOrReopen()
            entry.frameSlot.setRenderingPaused(false)
        }
        coordinator.dispatchRestoreAllDeviceWindows()
        syncPublishedStateFromController()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.coordinator.drainPendingEvents()
            for entry in reopeningEntries {
                entry.producer?.triggerImmediateRefresh()
            }
        }
    }

    func notifyWindowMoved(deviceID: UUID, manualFrame: CGRect? = nil) {
        coordinator.dispatchWindowMoveOrResize(
            deviceID: deviceID,
            isResize: false,
            manualFrame: manualFrame,
            newScale: nil
        )
    }

    func notifyWindowResized(deviceID: UUID, manualFrame: CGRect? = nil) {
        // ① 窗口几何缩放与用户内容缩放彻底分离：仅持久化手动窗口几何并撤销旧呈现/输入权，绝不改写内容 zoomScale。
        coordinator.dispatchWindowMoveOrResize(
            deviceID: deviceID,
            isResize: true,
            manualFrame: manualFrame,
            newScale: nil
        )
    }

    func setWorkspaceLayoutMode(_ mode: WorkspaceLayoutMode) {
        coordinator.dispatchWorkspaceLayoutMode(mode)
    }

    func toggleFocusMode(for deviceID: UUID? = nil) {
        coordinator.dispatchToggleFocusMode(for: deviceID)
    }

    func escapeRestoreWorkspace() {
        coordinator.dispatchEscapeRestoreWorkspace()
    }

    func toggleCaptionsVisible() {
        coordinator.dispatchToggleCaptionsVisible()
    }

    func setPageCapacity(_ capacity: Int) {
        coordinator.dispatchSetPageCapacity(capacity)
    }

    func togglePrecisionFromConsole() {
        coordinator.dispatchShortcut(.togglePrecision, focus: .canvas, in: .console, requireActiveSourceWindow: false)
    }

    // MARK: - 快捷键与显式工作区操作

    @discardableResult
    func handleShortcut(
        _ action: WorkspaceShortcutAction,
        focus: ShortcutFocusState,
        in sourceWindowID: WorkspaceWindowID
    ) -> Bool {
        if focus.isTextInputFocused || focus.isModalOrPopoverPresented || focus.isMenuOpen || controller.isApplicationModalPresented || controller.isModalPresented(in: sourceWindowID) {
            return false
        }
        if focus.isButtonOrControlFocused {
            switch action {
            case .toggleSolo, .selectPrevious, .selectNext, .layoutTile, .layoutFocus, .layoutOverview, .toggleConsole, .togglePrecision:
                return false
            default:
                break
            }
        }
        if action == .toggleConsole && sourceWindowID == .secondary {
            return false
        }
        // ① 强守卫真实来源窗：来源窗若非当前活动窗直接丢弃，绝不转交或以新活动窗替换原来源。
        guard sourceWindowID == controller.activeWindowID else {
            return false
        }
        coordinator.dispatchShortcut(action, focus: focus, in: sourceWindowID, requireActiveSourceWindow: true)
        return true
    }

    func setLayoutMode(_ mode: WorkspaceLayoutMode, in windowID: WorkspaceWindowID) {
        if windowID == .console || windowID.isDeviceWindow {
            coordinator.dispatchWorkspaceLayoutMode(mode)
        } else {
            coordinator.dispatchLayoutMode(mode, in: windowID)
        }
    }

    func toggleSolo(in windowID: WorkspaceWindowID, deviceID: UUID? = nil) {
        if windowID == .console || windowID.isDeviceWindow {
            coordinator.dispatchToggleFocusMode(for: deviceID ?? windowID.deviceID)
        } else {
            coordinator.dispatchToggleSolo(in: windowID, deviceID: deviceID)
        }
    }

    func escapeRestore(in windowID: WorkspaceWindowID) {
        if windowID == .console || windowID.isDeviceWindow {
            coordinator.dispatchEscapeRestoreWorkspace()
        } else {
            coordinator.dispatchEscapeRestore(in: windowID)
        }
    }

    func adjustZoom(delta: Double, in windowID: WorkspaceWindowID) {
        coordinator.dispatchZoomAdjusted(delta: delta, in: windowID)
    }

    func resetZoom(in windowID: WorkspaceWindowID) {
        coordinator.dispatchZoomReset(in: windowID)
    }

    func toggleConsoleCollapsed() {
        coordinator.dispatchToggleConsoleCollapsed()
    }

    func selectDeviceFromConsole(_ deviceID: UUID) {
        guard devices.contains(where: { $0.id == deviceID }) else { return }
        if !isDeviceWindowOpen(deviceID) {
            coordinator.dispatchReopenDeviceWindow(deviceID, isColdStart: false)
        }
        // R3 ①：明确传入发起窗 `.console` 与设备所属独立窗 `.device(deviceID)`；
        // 点仅投屏 C 时立即同步撤权 A/B，绝不伪造其他窗口激活或授予 C 输入权。
        coordinator.dispatchSelectDevice(deviceID, in: .device(deviceID), from: .console)
        onBringDeviceWindowToFront?(deviceID)
    }

    func rotateDevice(_ deviceID: UUID) {
        // P1-R2-3：统一经由共享生产协调器串行执行旋转，并在权威 geometryID 返回后立即同步生产者，防止在途旧帧锁死门禁。
        coordinator.dispatchRotateDevice(deviceID: deviceID) { [weak self] frame in
            guard let self else { return }
            if let frame,
               let idx = self.devices.firstIndex(where: { $0.id == deviceID }) {
                let newOrientation = self.controller.device(withID: deviceID)?.orientation ?? self.devices[idx].orientation
                self.devices[idx].orientation = newOrientation
                self.devices[idx].producer?.update(
                    orientation: newOrientation,
                    geometryID: frame.geometryID,
                    renderImmediately: true
                )
            }
            self.syncPublishedStateFromController()
        }
    }

    func toggleSimulatedDisconnect(for deviceID: UUID) {
        guard let entry = devices.first(where: { $0.id == deviceID }) else { return }
        guard entry.producer != nil else { return }
        switch entry.recoveryPhase {
        case .recoveringAwaitingPresentation:
            // ④ 等待新帧呈现期间禁止重复点击恢复。
            return
        case .disconnectedFrozen:
            coordinator.dispatchSimulateRecover(deviceID: deviceID) { [weak self] frame in
                guard let self, let frame else { return }
                let latestConn = self.controller.device(withID: deviceID)?.controlConnection
                entry.frameSlot.setFrozenForDisconnect(false)
                entry.producer?.update(
                    session: frame.session,
                    isFrozenDisconnected: false,
                    geometryID: frame.geometryID,
                    controlConnection: latestConn,
                    renderImmediately: true
                )
                self.syncPublishedStateFromController()
            }
        case .live:
            entry.frameSlot.setFrozenForDisconnect(true)
            entry.producer?.update(isFrozenDisconnected: true, renderImmediately: false)
            coordinator.dispatchSimulateDisconnect(deviceID: deviceID) { [weak self] in
                guard let self else { return }
                self.syncPublishedStateFromController()
            }
        }
    }

    func captureScreenshot(of deviceID: UUID, in windowID: WorkspaceWindowID = .console) {
        guard let entry = devices.first(where: { $0.id == deviceID }) else { return }
        guard entry.snapshot.canCaptureScreenshot,
              let token = coordinator.dispatchBeginScreenshotCapture(of: deviceID, in: windowID),
              let captured = entry.frameSlot.captureCGImage() else {
            showBanner("当前画面不可截图")
            return
        }
        let nsImage = NSImage(
            cgImage: captured.image,
            size: NSSize(width: captured.image.width, height: captured.image.height)
        )
        guard let presentation = coordinator.dispatchCompleteScreenshotCapture(token, snapshot: captured.snapshot) else {
            return
        }
        screenshotImagesByID[presentation.id] = nsImage
        syncPublishedStateFromController()
    }

    func dismissScreenshot(in windowID: WorkspaceWindowID, presentationID: UUID) {
        _ = coordinator.dispatchDismissScreenshot(in: windowID, presentationID: presentationID)
        syncPublishedStateFromController()
    }

    func updateModifierFlags(optionPressed: Bool, shiftPressed: Bool) {
        isOptionPressed = optionPressed
        isShiftPressed = shiftPressed
        controller.isOptionPressed = optionPressed
        controller.isShiftPressed = shiftPressed
        controller.clearPrecisionOverlayIfInactive()
        syncPublishedStateFromController()
    }

    func updatePrecisionHover(
        in windowID: WorkspaceWindowID,
        on deviceID: UUID,
        viewPoint: CGPoint?,
        viewport: SurfaceViewport
    ) {
        coordinator.dispatchPrecisionHover(in: windowID, on: deviceID, viewPoint: viewPoint, viewport: viewport)
    }

    func requestBlockedRealDeviceInfo(in windowID: WorkspaceWindowID = .console) {
        _ = controller.attemptRealDeviceDiscoveryGuarded()
        coordinator.dispatchPresentOfflineBoundaryInfo(in: windowID)
        showBanner("离线演示模式：已隔离真机发现、外部驱动与真实账本")
    }

    func dismissOfflineBoundaryInfo(in windowID: WorkspaceWindowID) {
        coordinator.dispatchDismissOfflineBoundaryInfo(in: windowID)
    }

    func syncPublishedStateFromController() {
        globalInputTargetID = controller.globalInputTargetID
        activeWindowID = controller.activeWindowID
        mainWindowState = controller.windowState(for: .main)
        secondaryWindowState = controller.windowState(for: .secondary)
        workspaceLayoutMode = controller.workspaceLayoutMode
        focusedDeviceID = controller.focusedDeviceID
        areCaptionsVisible = controller.areCaptionsVisible
        pageCapacity = controller.pageCapacity
        isConsoleCollapsed = controller.isConsoleCollapsed
        isPrecisionPinned = controller.isPrecisionPinned(in: .console) || controller.isPrecisionPinned(in: activeWindowID)
        activeInspection = controller.activeInspection
        activePrecisionOverlay = controller.activePrecisionOverlay

        // 单调序号同步控制台瞬态提示：杜绝旧回调覆写与旧定时器误清。
        let latestBanner = controller.consoleStatusBanner
        if latestBanner.revision != syncedBannerRevision {
            syncedBannerRevision = latestBanner.revision
            statusBanner = latestBanner.message
            scheduleBannerAutoClear(for: latestBanner)
        }

        // R3 ②：按窗口同步 DeviceCore 托管的截图与离线边界弹层状态，并自动裁剪已失活的图像缓存。
        let trackedWindows: [WorkspaceWindowID] = [.console, .main, .secondary] + controller.devices.map { .device($0.id) }
        var activeIDs: Set<UUID> = []
        var syncedScreenshots: [WorkspaceWindowID: CapturedScreenshotItem] = [:]
        var syncedOfflineBoundary: Set<WorkspaceWindowID> = []
        for winID in trackedWindows {
            if controller.isOfflineBoundaryPresented(in: winID) {
                syncedOfflineBoundary.insert(winID)
            }
            if let pres = controller.screenshotPreview(in: winID),
               let img = screenshotImagesByID[pres.id] {
                activeIDs.insert(pres.id)
                let callbacks = screenshotsByWindow[winID]?.id == pres.id
                    ? screenshotsByWindow[winID]!.sheetCallbacks
                    : coordinator.makeScreenshotSheetCallbacks(for: pres.ownerWindow, presentationID: pres.id)
                syncedScreenshots[winID] = CapturedScreenshotItem(
                    id: pres.id,
                    ownerWindow: pres.ownerWindow,
                    deviceName: pres.deviceName,
                    image: img,
                    snapshot: pres.snapshot,
                    sheetCallbacks: callbacks
                )
            }
        }
        screenshotsByWindow = syncedScreenshots
        offlineBoundaryWindows = syncedOfflineBoundary
        screenshotImagesByID = screenshotImagesByID.filter { activeIDs.contains($0.key) }

        // 同步设备顺序、恢复阶段、窗口开闭与单设备重绑令牌（保持既有 producer/frameSlot，绝不重建 A/B）。
        var byID: [UUID: ManagedDeviceEntry] = [:]
        for entry in devices {
            byID[entry.id] = entry
        }
        var updated: [ManagedDeviceEntry] = []
        for dev in controller.devices {
            if var existing = byID[dev.id] {
                existing.displayGroupID = dev.displayGroupID
                existing.orientation = dev.orientation
                existing.recoveryPhase = dev.recoveryPhase
                existing.surfaceRebindEpoch = controller.surfaceRebindEpoch(for: dev.id)
                existing.controlConnection = dev.controlConnection
                existing.producer?.updateControlConnection(dev.controlConnection)
                existing.snapshot = dev.session.currentSnapshot
                existing.receivedTapCount = dev.receivedTapCount
                existing.isWindowOpen = controller.isDeviceWindowOpen(dev.id)
                updated.append(existing)
            }
        }
        for entry in devices where entry.mirroringController != nil && !updated.contains(where: { $0.id == entry.id }) {
            var preserved = entry
            preserved.snapshot = entry.session.currentSnapshot
            if let mirrorVisual = preserved.mirroringController?.currentSnapshot.visualOrientation,
               mirrorVisual.isKnown {
                preserved.orientation = mirrorVisual
            } else if let liveOrientation = preserved.snapshot.latestFrame?.orientation, liveOrientation.isKnown {
                preserved.orientation = liveOrientation
            }
            preserved.surfaceRebindEpoch = controller.surfaceRebindEpoch(for: entry.id)
            preserved.isWindowOpen = controller.isDeviceWindowOpen(entry.id)
            updated.append(preserved)
        }
        devices = updated
        onWorkspaceWindowsNeedSync?()
        onPrecisionHUDNeedsSync?()
    }

    func showBanner(_ message: String, expectedRevision: UInt64? = nil) {
        guard controller.publishConsoleStatusBanner(message, expectedRevision: expectedRevision) != nil else {
            return
        }
        syncPublishedStateFromController()
    }

    private func scheduleBannerAutoClear(for state: ConsoleStatusBannerState) {
        bannerClearTask?.cancel()
        bannerClearTask = nil
        guard state.message != nil else { return }
        let targetRevision = state.revision
        bannerClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                if self.controller.clearConsoleStatusBanner(ifMatchingRevision: targetRevision) {
                    self.syncPublishedStateFromController()
                }
            }
        }
    }
}
